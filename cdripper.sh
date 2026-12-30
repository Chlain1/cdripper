#!/bin/bash
# Automated CD ripping: detects inserted audio CDs, rips them to MP3, ejects, repeats.
#
# Usage: cdripper.sh [output-dir]      (default: current directory)
#   CDROM_DEVICE=/dev/sr1 cdripper.sh  (default: /dev/cdrom or /dev/sr0)
set -o pipefail

# dotnet global tools live here
export PATH="$PATH:$HOME/.dotnet/tools"

for tool in cdparanoia ffmpeg curl jq eject udevadm; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "$tool must be installed first!" >&2
        exit 1
    fi
done

if [[ -n "$CDROM_DEVICE" ]]; then
    DEVICE="$CDROM_DEVICE"
elif [[ -e /dev/cdrom ]]; then
    DEVICE=/dev/cdrom
else
    DEVICE=/dev/sr0
fi

OUTPUT_DIR="${1:-.}"
PART_FILE=""

trap '[[ -n "$PART_FILE" ]] && rm -f -- "$PART_FILE"' EXIT
trap 'echo; echo "Aborted."; exit 130' INT TERM

sanitize_filename() {
    printf '%s' "$1" \
    | sed -E 's/[<>:"|?*]//g; s/[\\/]/_/g; s/[[:space:]]+/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:cntrl:]]//g'
}

sanitize_metadata() {
    printf '%s' "$1" \
    | tr '\r\n' '  ' \
    | sed -E 's/[[:cntrl:]]//g; s/[[:space:]]+/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//'
}

# Prints $1$2, or "$1 (2)$2", "$1 (3)$2", ... if that already exists.
unique_path() {
    local candidate="$1$2" n=2
    while [[ -e "$candidate" ]]; do
        candidate="$1 ($n)$2"
        n=$((n + 1))
    done
    printf '%s' "$candidate"
}

# Media state comes from udev instead of opening the drive: a normal open()
# on an empty drive can pull the tray back in while the CD is being changed.
# Prints: none | audio | other
disc_state() {
    local props
    props="$(udevadm info --query=property --name="$DEVICE" 2>/dev/null)"
    if ! grep -q '^ID_CDROM_MEDIA=1$' <<< "$props"; then
        echo none
    elif grep -qE '^ID_CDROM_MEDIA_TRACK_COUNT_AUDIO=[1-9]' <<< "$props"; then
        echo audio
    else
        echo other
    fi
}

# Waits two seconds; typing 'q' + Enter meanwhile quits.
pause_or_quit() {
    local input=""
    if [[ -t 0 ]]; then
        read -r -t 2 input
        [[ "$input" == q ]] && exit 0
    else
        sleep 2
    fi
    if [[ ! -b "$DEVICE" ]]; then
        echo "CD drive $DEVICE not found!" >&2
        exit 1
    fi
}

wait_for_audio_cd() {
    local state
    echo
    echo "Waiting for an audio CD in $DEVICE ('q' + Enter or Ctrl+C to quit)..."
    while state="$(disc_state)"; [[ "$state" != audio ]]; do
        if [[ "$state" == other ]]; then
            echo "This is not an audio CD, please remove it."
            wait_for_removal
        fi
        pause_or_quit
    done
}

wait_for_removal() {
    while [[ "$(disc_state)" != none ]]; do
        pause_or_quit
    done
}

# Prints the numbers of all audio tracks. A fresh disc may need time to spin up.
list_audio_tracks() {
    local tracks
    for _ in 1 2 3 4 5; do
        tracks="$(cdparanoia -d "$DEVICE" -Q 2>&1 | sed -nE 's/^[[:space:]]*([0-9]+)\..*/\1/p')"
        if [[ -n "$tracks" ]]; then
            printf '%s\n' "$tracks"
            return 0
        fi
        sleep 2
    done
    return 1
}

fetch_musicbrainz() {
    if ! command -v dotnet >/dev/null 2>&1; then
        echo "dotnet (mbdiscid tool) not found, skipping MusicBrainz lookup"
        return
    fi

    local discid json medium
    discid="$(dotnet mbdiscid "$DEVICE" 2>/dev/null | sed -nE 's/^.*MusicBrainz Disc ID[[:space:]]*:[[:space:]]*([^[:space:]]+).*$/\1/p' | head -n 1)"
    if [[ -z "$discid" || "$discid" == "0" ]]; then
        echo "Could not determine the disc ID, skipping MusicBrainz lookup"
        return
    fi

    # MusicBrainz regularly answers 503 when busy, so retry
    if ! json="$(curl -fsSL --max-time 20 --retry 6 --retry-delay 2 -A 'cdripper/1.0' \
        "https://musicbrainz.org/ws/2/discid/${discid}?inc=recordings+artist-credits&fmt=json" 2>/dev/null)"; then
        echo "Disc $discid is not in MusicBrainz or the server is unreachable"
        return
    fi

    # Reduce to the first release and, for multi-disc sets, the disc in the drive
    medium="$(jq -c --arg id "$discid" '
        def artists: (. // []) | map(.name // .artist.name // empty) | map(select(length > 0)) | join(", ");
        .releases[0] // empty
        | (.media | map(select(any(.discs[]?; .id == $id))) | .[0]) as $m
        | {title, artist: (."artist-credit" | artists),
           disc: ($m.position // 1), discs: (.media | length),
           tracks: [$m.tracks[]? | {n: .position, title: (.title // .recording.title // ""),
                                    artist: (."artist-credit" // .recording."artist-credit" | artists)}]}
        ' <<< "$json" 2>/dev/null)"
    [[ -z "$medium" ]] && return

    local value num title artist
    value="$(jq -r '.title // empty' <<< "$medium")"
    [[ -n "$value" ]] && DISC_TITLE="$value"
    value="$(jq -r '.artist // empty' <<< "$medium")"
    [[ -n "$value" ]] && ALBUM_ARTIST="$value"
    DISC_NUMBER="$(jq -r '.disc' <<< "$medium")"
    DISC_COUNT="$(jq -r '.discs' <<< "$medium")"

    while IFS=$'\t' read -r num title artist; do
        [[ -n "$title" ]] && TRACK_NAMES[num]="$title"
        [[ -n "$artist" ]] && TRACK_ARTISTS[num]="$artist"
    done < <(jq -r '.tracks[] | select(.title != "") | "\(.n)\t\(.title | gsub("\\s+"; " "))\t\(.artist | gsub("\\s+"; " "))"' <<< "$medium")
}

fetch_metadata() {
    # reset, otherwise old entries from the previous CD can survive
    DISC_TITLE="Unknown Album"
    ALBUM_ARTIST="Unknown Artist"
    DISC_NUMBER=1
    DISC_COUNT=1
    TRACK_NAMES=()
    TRACK_ARTISTS=()

    fetch_musicbrainz

    if [[ "$DISC_TITLE" == "Unknown Album" ]] && command -v cd-info >/dev/null 2>&1; then
        local derived_title
        derived_title="$(cd-info "$DEVICE" 2>/dev/null | grep -E '^[[:space:]]*(Album|Disc|Title)[[:space:]]*:' | head -n 1 | sed -E 's/^[[:space:]]*(Album|Disc|Title)[[:space:]]*:[[:space:]]*//; s/[[:space:]]+$//')"
        [[ -n "$derived_title" ]] && DISC_TITLE="$derived_title"
    fi
}

# Rips one track straight into the encoder, so no WAV file is ever written.
rip_track() {
    local num="$1" dir="$2" title artist name target
    title="${TRACK_NAMES[num]:-Track $(printf '%02d' "$num")}"
    artist="${TRACK_ARTISTS[num]:-$ALBUM_ARTIST}"
    name="$(sanitize_filename "$title")"
    target="$(unique_path "$dir/${name:-Track $num}" .mp3)"

    PART_FILE="$dir/.track$num.part"
    if cdparanoia -d "$DEVICE" -w "$num" - \
        | ffmpeg -loglevel error -y -i pipe:0 -codec:a libmp3lame -q:a 2 \
            -id3v2_version 3 \
            -metadata title="$(sanitize_metadata "$title")" \
            -metadata album="$(sanitize_metadata "$DISC_TITLE")" \
            -metadata artist="$(sanitize_metadata "$artist")" \
            -metadata album_artist="$(sanitize_metadata "$ALBUM_ARTIST")" \
            -metadata track="$num" \
            -metadata disc="$DISC_NUMBER/$DISC_COUNT" \
            -f mp3 "$PART_FILE" \
        && mv -- "$PART_FILE" "$target"; then
        PART_FILE=""
        return 0
    fi
    rm -f -- "$PART_FILE"
    PART_FILE=""
    return 1
}

rip_disc() {
    local tracks num folder album_dir
    local -a failed=()

    if ! tracks="$(list_audio_tracks)"; then
        echo "Could not read the track list of this CD"
        return 1
    fi

    fetch_metadata

    folder="$(sanitize_filename "$DISC_TITLE")"
    [[ -z "$folder" || "$folder" == . || "$folder" == .. ]] && folder="Unknown Album"
    (( DISC_COUNT > 1 )) && folder+=" (CD $DISC_NUMBER)"
    album_dir="$(unique_path "$OUTPUT_DIR/$folder" "")"
    if ! mkdir -p -- "$album_dir"; then
        echo "Cannot create $album_dir" >&2
        exit 1
    fi

    echo "Ripping: $ALBUM_ARTIST - $DISC_TITLE"
    for num in $tracks; do
        rip_track "$num" "$album_dir" || failed+=("$num")
    done

    echo "Saved in $album_dir"
    if (( ${#failed[@]} > 0 )); then
        echo "WARNING: these tracks failed: ${failed[*]}"
        return 1
    fi
}

if [[ ! -b "$DEVICE" ]]; then
    echo "CD drive $DEVICE not found!" >&2
    exit 1
fi

while true; do
    wait_for_audio_cd
    rip_disc
    eject "$DEVICE" || echo "Could not eject, please remove the CD by hand."
    wait_for_removal
done
