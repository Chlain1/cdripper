# cdripper
Automation of extracting the Audio Files from a CD, ejecting the CD-Trace and waiting for another CD

## Requirenments
For the script to work, we need this dotnet tool, that calculates the hash of the MusicBrainz Disc ID
```bash
dotnet tool install -g MetaBrainz.MusicBrainz.dotnet-mbdiscid
```
Following Packages need to be installed for the script to work too
```
cdparanoia
ffmpeg
```

<<<<<<< HEAD
You also need `cdparanoia`, `ffmpeg`, `curl`, `jq`, `eject` and `udevadm` (part of systemd). `cd-info` is optional.

## Running the Script
```bash
bash cdripper.sh [output-dir]
```
Start it once, then just swap CDs. For every audio CD the script

1. detects the inserted CD by itself,
2. looks up album, artist and track names on MusicBrainz,
3. rips each track directly to a tagged MP3 (no WAV files on disk),
4. ejects the CD and waits for the next one.

Quit with `q` + Enter while it is waiting, or with Ctrl+C at any time.

Albums are saved in their own folder in `output-dir` (default: current directory). Existing folders are never overwritten, a second one gets the suffix ` (2)`.

To use another drive: `CDROM_DEVICE=/dev/sr1 bash cdripper.sh`

