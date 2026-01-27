# Table of Contents
- [Overview](#overview)
- [Getting Started](#getting-started)
- [Usage](#usage)
- [Future Plans](#future-plans)

# Overview
A script to convert directories of mp3 files to a single m4b per directory and add metadata.

> [!WARNING]
> The script will fail if the file or directory name contains characters that ffpmeg does not like.
> 
> IE - ', ", `, Tab, &, #, * \, /, !
>

Features:
- Parse .json file from [audiobookshelf](https://www.audiobookshelf.org) if it exsits in the directory.
- If the ABS json file is not found
  - Pull tag data from the mp3 files if available.
  - Build chapter marker from mp3 file duration and tagging data.
  - If metadata is not available, the final filename will use the enclosing directory's names
- Add "Cover" to final file if cover.jpg or folder.jpg is found.
- Combine all mp3s in a directory, sorted by name.
- Convert combined mp3s into m4b file with found metadata.
- Clean up temp files & directory created after each book folder is processed and base temp directory when all directories are processed.

# Getting Started

## Requirements
- Dependencies:
  - ffmpeg
  - ffprobe
  - jq
  - bc
- Folder(s) of audiobook mp3s

# Usage
```shell
studio:~ user$ ./book-builder.sh

   WTF Book Builder v2.1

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
- [ ] Process m4a input files instead of skipping
- [ ] Check file and directory names for "bad" characters that ffmpeg will not like.
- [X] Add cleanup of old mp3 files after conversion is successful
- [X] Create a better cleanup function
- [X] Add cleanup of *.Dir.txt files
