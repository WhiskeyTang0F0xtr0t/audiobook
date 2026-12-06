# WTF Book Builder

## Table of Contents
- [Overview](#overview)
- [Getting Started](#getting-started)
- [Usage](#usage)
  - [Convert mode (default)](#convert-mode-default)
  - [Embed-only mode](#embed-only-mode)
  - [Combine mode](#combine-mode)
  - [Scan mode](#scan-mode)
  - [Dry-run](#dry-run)
  - [Parallel jobs](#parallel-jobs)
  - [Benchmark mode](#benchmark-mode)
  - [Verbose mode](#verbose-mode)
  - [Options reference](#options-reference)
- [Example output](#example-output)
- [AI disclosure](#ai-disclosure)
- [Changelog](#changelog)

## Overview

A bash script that converts directories of MP3/M4A audio files into M4B audiobooks with embedded metadata, chapters, and cover art — or combines/re-tags existing M4B files — with a live multi-book dashboard and optional parallel encoding.

**Features:**
- Five modes in one tool: convert, `--embed-only`, `--combine-m4b`, `--scan`, and `--benchmark`
- Accepts one or more input paths in a single run, each recursively scanned
- Parses metadata from an [Audiobookshelf](https://www.audiobookshelf.org) `metadata.json` if present, including chapters and multi-author/narrator credits
- Falls back to reading tags directly from the audio files if no JSON is found, building chapter markers from file durations
- Embeds `cover.jpg` or `folder.jpg` as cover art if found
- `--jobs N` processes N books in parallel with a live per-slot dashboard — progress bar, size, and encode speed for each concurrently-running book
- `--benchmark` measures real encode throughput across 1–N parallel jobs on your hardware and recommends the best `--jobs` value
- `--dry-run` previews exactly what would be processed — file counts, estimated audio duration, metadata/cover status — without writing or deleting anything
- `--scan` surveys a path and reports what each mode would find (convert-needed, embed-ready, combine-needed, missing metadata, empty folders) without touching any files
- `--load-limit` throttles new jobs when system load average gets too high
- Cleans up source audio files, sidecar files (`.sfv`/`.nfo`), and leftover cover-art variants after each successful run — never touches the cover actually used
- Every run starts from a clean temp state, so a crashed or interrupted previous run can never affect the next one
- Single timestamped log file per run — kept clean on success; ffmpeg's raw output is only logged for books that actually fail
- Every run ends with a "failed books" list (name + reason) when anything fails, instead of having to search the log for it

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
./book_builder.sh [--embed-only|--combine-m4b|--scan] [--dry-run] [--verbose] [--jobs N] <path> [path2 ...]
./book_builder.sh --benchmark [--max-jobs N] [--load-limit R] <path>
```

Multiple paths are supported in any mode:

```shell
./book_builder.sh /Volumes/Audiobooks/Author\ 1 /Volumes/Audiobooks/Author\ 2
```

### Convert mode (default)

Scans each path for directories containing MP3 and/or M4A files with no `.m4b` yet. Combines them (sorted by name), re-encodes to AAC 64k, embeds metadata/chapters/cover, and removes the original source files on success.

```shell
./book_builder.sh /Volumes/Audiobooks/Author\ 1
```

### Embed-only mode

Scans each path for directories with a single `.m4b` **and** a `metadata.json`. Re-embeds tags, chapters, and cover art without re-encoding audio — stream copy only, so it's fast even on large files.

```shell
./book_builder.sh --embed-only /Volumes/Audiobooks/Author\ 1
```

### Combine mode

Scans each path for directories with **2 or more** `.m4b` files plus a `metadata.json` (e.g. a book split into parts). Combines them into a single `.m4b` using the metadata's chapter list, removing the original part files on success.

```shell
./book_builder.sh --combine-m4b /Volumes/Audiobooks/Author\ 1
```

### Scan mode

Read-only survey. Reports, per path, how many directories fall into each category — no files are read (beyond directory listings) or written.

```shell
./book_builder.sh --scan /Volumes/Audiobooks
```
```
   ·  convert-needed:          37   mp3/m4a present, no .m4b yet
   ·  embed-ready:             2033  single .m4b + metadata.json
   ·  combine-needed:          263  2+ .m4b files + metadata.json
   ·  missing metadata.json:   12   .m4b present but no metadata.json
   ·  no audio files:          597  empty or series/parent folder

   ── total: 2333 book(s) across all modes
```
Add `--verbose` to also list the individual directory paths under each category.

### Dry-run

Combine with any processing mode to preview exactly what would happen — file counts, estimated total audio duration, and metadata/cover status per book — without writing or deleting anything.

```shell
./book_builder.sh --dry-run --verbose /Volumes/Audiobooks/Author\ 1
```

### Parallel jobs

`--jobs N` processes up to N books at once, each shown as its own row in a live dashboard with an independent progress bar, size, and encode speed.

```shell
./book_builder.sh --jobs 3 /Volumes/Audiobooks/Author\ 1
```

Use `--load-limit R` alongside `--jobs` to pause starting new jobs whenever the system load average exceeds `R × CPU count` (e.g. `--load-limit 0.8`).

### Benchmark mode

Encodes a sample file at 1 through N parallel jobs, measuring real throughput at each level, and recommends the `--jobs` value that gets the best result on your machine.

```shell
./book_builder.sh --benchmark /Volumes/Audiobooks/Author\ 1
./book_builder.sh --benchmark --max-jobs 8 --load-limit 0.8 /Volumes/Audiobooks/Author\ 1
```

### Verbose mode

By default, `--jobs 1` (and higher) use the fixed dashboard UI. `--verbose` switches to the older scrolling, per-step output instead — useful for debugging or piping to a log you want to read top-to-bottom.

### Options reference

| Option | Description |
|---|---|
| `-h`, `--help` | Display help message |
| `--embed-only` | Re-embed metadata into existing `.m4b` files, no re-encoding |
| `--combine-m4b` | Combine multiple `.m4b` files in a folder into one |
| `--scan` | Survey paths and report what each mode would find |
| `--dry-run` | Preview processing without writing or deleting anything |
| `--verbose` | Show full per-step scrolling output instead of the dashboard |
| `--jobs N` | Process N books in parallel (default: 1) |
| `--benchmark` | Test encode throughput at 1–N parallel jobs |
| `--max-jobs N` | Override the benchmark's upper job limit |
| `--load-limit R` | Throttle new jobs when load avg exceeds `R × CPU count` |

`--embed-only`, `--combine-m4b`, and `--scan` are mutually exclusive.

## Example output

Dashboard mode, three books encoding in parallel:

```
   ┌───────────────────────────────────────────────────────────────────────────┐
   │  WTF Book Builder v4.0                                                    │
   │  1 path(s)  ·  3 jobs                                                     │
   │  log: log-book_builder-20260917-102249.log                                │
   └───────────────────────────────────────────────────────────────────────────┘

   ── scanning  /Volumes/Audiobooks/Author 1/Series 1 ────
   ✓  found:               5 book directories
   ─────────────────────────────────────────────────────────────────────────────
   #     Title                                                Duration   Files  Meta  Cover
   ─────────────────────────────────────────────────────────────────────────────
   [1]   Author 1 - Book 1                    17h 31m    9      ✓     ✓
         ⠸  combining  [███░░░░░░░░░░░░░░░░░]  16%  63MB  91.4x ETA 7m39s
   [2]   Author 1 - Book 2                    15h 09m    5      ✓     ✓
         ⠸  combining  [██░░░░░░░░░░░░░░░░░░]  10%  40MB  70.6x ETA 12m10s
   [3]   Author 1 - Book 3                  14h 25m    58     ✓     ✓
         ⠸  combining  [██░░░░░░░░░░░░░░░░░░]   9%  38MB  65.9x ETA 13m02s
   3 active · 2 queued · ✓ 0 of 5 · 1m 29s

   ── run summary ────────────────────────────────────────
   ✓  completed:            5
   ·  elapsed:              14m 21s
   ·  log:                  log-book_builder-20260917-102249.log
```

## AI disclosure

This project follows the [ai-disclosure convention](https://github.com/ggfevans/ai-disclosure). See [AI_DISCLOSURE.md](./AI_DISCLOSURE.md) for details; the script also carries an `SPDX-AI-Disclosure` header.

## Changelog

### v4.1.2
- Fixed source files being combined out of order when filenames use unpadded numbers (`Chapter 10` sorted before `Chapter 2`) — file lists now use natural/version sort (`sort -V`), for mp3/m4a conversion and for `.m4b` part combining

### v4.1.1
- Added AI disclosure: `SPDX-AI-*` header in the script, an `AI_DISCLOSURE.md` file, and this README section. No functional changes.

### v4.1
- Fixed the dashboard's "active" count under-reporting (even showing 0) whenever there were more books than `--jobs` slots — it was computing `slots − queued` instead of `dispatched − completed`
- Fixed each book's "completed" time (dashboard, `--verbose`, and now the log) showing how long the *whole run* had been going instead of how long that book itself took — misleading with `--jobs` > 1, where a book finishing late in a long run looked like it alone took the whole run's length. Each book's completion time is now logged too (`completed: <path> in <time>`), not just shown on screen
- Ran a full ShellCheck pass and fixed the two real findings: `--verbose` scan output could mis-trim a library path in its display if the path contained glob characters (`*`, `?`, `[`), and a leftover unused variable in chapter-building

### v4.0
- **New modes**: `--combine-m4b` (merge multi-part `.m4b` books using `metadata.json` chapters), `--scan` (read-only survey of what every mode would find), `--dry-run` (preview file counts/duration/metadata status without touching anything), `--benchmark` (measure real throughput across parallel job counts and recommend the best `--jobs`)
- **Parallel processing**: `--jobs N` runs N books at once with a live per-slot dashboard (progress bar, size, speed per book), plus `--load-limit` to throttle new jobs under system load
- New fixed-block dashboard UI replaces always-on scrolling output; `--verbose` brings back the old scrolling per-step view
- **Cleaner logs**: ffmpeg's raw stderr is no longer dumped into the log for every successful book — only for the ones that fail — and every run now ends with a consolidated "failed books" list (name + reason) instead of requiring a manual search through the log
- Fixed a bug where a failed step (e.g. a bad combine) didn't stop later steps from also running against the broken result — wasted an extra ffmpeg call and reported a misleading secondary failure reason instead of the real one
- Multi-author and multi-narrator `metadata.json` credits are now joined correctly instead of corrupting the embedded metadata
- Fixed a class of bugs where several processing steps (embedding, muxing, copying, cleanup) could silently report failure even after succeeding, when running in the default (non-verbose) dashboard mode
- Fixed a serious bug where, with `--jobs` processing more than one book, a worker finishing its book could wipe out the shared temp state out from under every other still-running book — intermittent, worse the more books were queued, and the root cause of "works the second time" reports
- Fixed a race that could crash a run right as a book entered encoding — reading its live progress before ffmpeg had created the progress file — more likely to surface the more jobs were running at once (e.g. on a network-mounted library)
- `--jobs N` now clamps down to the actual number of books found, instead of leaving unused dashboard rows permanently stuck at "waiting..."
- Fixed `--dry-run`'s summary always reporting "would process: 0" regardless of how many books were actually previewed
- Fixed combining/converting failing on filenames containing a curly apostrophe (’) or other multi-byte characters — the ffmpeg concat list is now built with ffmpeg's own quoting convention instead of bash's `%q`, which mishandles multi-byte UTF-8 on some bash builds
- A filename containing a literal embedded newline character (rare, but seen in the wild from corrupted metadata imports) now fails that one book with a clear "bad filename" reason instead of silently corrupting the file list and feeding garbage to ffmpeg
- File discovery (`.mp3`/`.m4a`/`.m4b`) now ignores macOS's hidden `._*` AppleDouble sidecar files — these are auto-created when copying to network shares (NFS/SMB) and were being picked up as if they were real audio files
- New `mixed` category: a folder containing **both** leftover mp3/m4a source files and an existing `.m4b` used to be silently classified purely off the `.m4b` (as embed-ready or combine-needed), ignoring the leftover source entirely — dangerous if that `.m4b` doesn't actually match the folder's content. `--scan` now flags these for manual review, and no processing mode will touch them
- Fixed a startup race that could crash the dashboard when a worker's status file hadn't been created yet
- Fixed a crash that could occur on non-interactive output (redirected to a file, piped, or run outside a terminal)
- Usage/argument errors (no path given, bad path, conflicting flags) now exit with the conventional code `2` and no longer print an alarming "trap triggered" message — that's now reserved for genuinely unexpected failures
- Source cleanup now matches whatever audio files were actually found (mp3 and/or m4a) instead of assuming mp3, and now also sweeps leftover cover-art variants (any image except the one actually embedded)
- Every run now clears leftover temp state at startup, so a crashed or interrupted prior run (or one from an older script version) can't affect the next run
- Per-book temp/working paths are now keyed by full path, not just folder name, so two same-named folders in different locations can no longer collide
- General performance cleanup: removed dozens of redundant subprocess forks (`cut`/`cat`/`awk`/`seq`) from the dashboard's live redraw loop and other hot paths in favor of native bash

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
