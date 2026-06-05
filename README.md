# WTF Book Builder

## Table of Contents
- [Overview](#overview)
- [Getting Started](#getting-started)
- [Usage](#usage)
- [Changelog](#changelog)

## Overview

A bash script that converts directories of MP3/M4A audio files into a single M4B audiobook per directory with embedded metadata, chapters, and cover art.

**Features:**
- Accepts one or more input paths in a single run
- Parses metadata from an [Audiobookshelf](https://www.audiobookshelf.org) `metadata.json` if present, including chapters
- Falls back to reading tags directly from the audio files if no JSON is found, building chapter markers from file durations
- Embeds `cover.jpg` or `folder.jpg` as cover art if found
- Combines all MP3 and/or M4A files in a directory (sorted by name) and re-encodes to AAC 64k
- Remuxes combined audio with metadata and cover into a final `.m4b`
- `--embed-only` mode: re-embeds metadata from `metadata.json` into existing `.m4b` files without re-encoding
- Live progress bar during encoding showing percentage, size, and speed
- Interactive terminal UI with spinners, colour-coded status, and a run summary
- Single timestamped log file per run
- Cleans up source MP3s and temp files after each successful conversion

## Getting Started

### Requirements

- `ffmpeg`
- `ffprobe`
- `jq`

### Installation

```shell
curl -o book_builder.sh https://raw.githubusercontent.com/WhiskeyTang0F0xtr0t/audiobook/refs/heads/main/book_builder.sh
chmod +x book_builder.sh
```

## Usage

```shell
./book_builder.sh [--embed-only] <path> [path2 ...]
```

### Convert mode (default)

Scans each path recursively for directories containing MP3 or M4A files that do not yet have a `.m4b`. Converts each one.

```shell
./book_builder.sh /Volumes/Audiobooks/Terry\ Mancour
```

Multiple paths are supported:

```shell
./book_builder.sh /Volumes/Audiobooks/Terry\ Mancour /Volumes/Audiobooks/Morgan\ Rhodes
```

### Embed-only mode

Scans each path for directories that already contain a `.m4b` **and** a `metadata.json`. Re-embeds tags, chapters, and cover art without re-encoding the audio. Fast — stream copy only.

```shell
./book_builder.sh --embed-only /Volumes/Audiobooks/Terry\ Mancour
```

### Options

| Option | Description |
|---|---|
| `-h`, `--help` | Display help message |
| `--embed-only` | Re-embed metadata into existing `.m4b` files |

### Example output

```
   ┌────────────────────────────────────────────┐
   │  WTF Book Builder v3.0                     │
   │  2 path(s)                                 │
   │  log: log-book_builder-20260604-195143.log │
   └────────────────────────────────────────────┘

   ── dependencies ──────────────────────────────
   ✓  ffmpeg:               /usr/local/bin/ffmpeg
   ✓  ffprobe:              /usr/local/bin/ffprobe
   ✓  jq:                   /usr/bin/jq

   ── scanning /Volumes/Audiobooks/Terry Mancour
   ·  found:                12 book directories

   ── Book 1 of 12 ──────────────────────────────
   Terry Mancour - Spellmonger

   ✓  file list:            1 file(s) found
   ✓  cover:                cover.jpg
   ✓  metadata:             metadata.json  ·  18 chapter(s)
   ·  audio:                1 file(s)  ·  ~18h 22m 39s
   ⠸  converting            [████████████░░░░░░░░░░░░░░░░]  44%  412MB  18.4x
   ✓  converting:           1 Spellmonger.combine.m4a  ·  18:22:38
   ✓  muxing:               Terry Mancour - Spellmonger.m4b  ·  cover embedded
   ✓  copy:                 Terry Mancour - Spellmonger.m4b → 1 Spellmonger
   ✓  cleanup:              done

   ── run summary ───────────────────────────────
   ✓  completed:            12
   ·  elapsed:              1h 56m 05s
   ·  log:                  log-book_builder-20260604-195143.log
```

## Changelog

### v3.0
- Live progress bar during encoding (percentage, size, speed)
- Interactive spinner UI — all ffmpeg output contained to a single updating line
- `--embed-only` flag to re-embed metadata into existing M4B files without re-encoding
- Header box adapts to terminal width
- Book title updates after metadata is parsed (shows `Artist - Title`)
- Fixed stdin drain bug that caused only the first book in a directory to be processed
- Single log file per run (previously truncated on each directory)
- Removed `bc` dependency — awk handles all float arithmetic

### v2.x and earlier
- Multiple input paths supported in a single run
- Fixed ffmpeg exit code masking via pipe
- Fixed chapter titles with commas being truncated
- Fixed double `cleanup_on_exit` trap calls
- Replaced `for path in $(cat file)` with safe `while read` loop
- Removed unused variables and consolidated `bc`/`awk` arithmetic