# Table of Contents
- [Overview](#overview)
- [Getting Started](#getting-started)
- [Usage](#usage)
- [Future Plans](#future-plans)

# Overview
A bash script to convert directories of audio files(mp3/m4a) to a single m4b per directory and embed metadata.

Features:
- Parse .json file from [audiobookshelf](https://www.audiobookshelf.org) if it exsits in the directory.
- If the ABS json file is not found
  - Pull tag data from the mp3 files if available.
  - Build chapter marker from mp3 file duration and tagging data.
  - If metadata is not available, the final filename will use the enclosing directory's name
- Add "Cover" to final file if cover.jpg or folder.jpg is found.
- Combine all mp3 and/or m4a files in a directory, sorted by name, and encode to AAC/64k m4a file.
- Convert combined audio files to m4b file and embed found metadata.
- Clean up temp files & directory(TEMP_DIR) created after each book folder(book_temp_dir) is processed and base temp directory when all directories are processed.

# Getting Started

## Requirements
- Dependencies:
  - ffmpeg
  - ffprobe
  - jq
  - bc
- Folder(s) containing mp3 or m4a files

# Usage
```shell
studio:~ user$ ./book-builder.sh

   WTF Book Builder v2.6

   Syntax: book-builder.sh <path_to_folder>

   Options:
      -h, --help    Display this help message

   Description:
      Converts folders containing MP3 files into M4B audiobooks with
      embedded metadata, chapters, and cover art.

   Requirements:
      - ffmpeg
      - ffprobe
      - jq
      - bc

studio:~ user$ 
```
# Future Plans
- [X] Process m4a input files instead of skipping
- [X] Check file and directory names for "bad" characters that ffmpeg will not like.
- [X] Add cleanup of old mp3 files after conversion is successful
- [X] Create a better cleanup function
- [X] Add cleanup of temp files
