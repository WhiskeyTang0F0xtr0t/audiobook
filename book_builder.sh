#!/bin/bash

###################################### 
# wtf-book-builder v2.1
#
# Convert folders of mp3 files into M4B audiobooks with embedded metadata
#
####################################### 

set -euo pipefail  # Exit on error, undefined vars, pipe failures
IFS=$'\n\t'        # Safer word splitting

####################################### 
# Configuration
####################################### 
readonly DEPENDENCY_LIST=("ffmpeg" "ffprobe" "jq" "bc")
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly FULL_FILENAME="$(basename -- "$0")"
readonly SHORT_FILENAME="${FULL_FILENAME%.*}"
readonly LOG_FILENAME="log-${SHORT_FILENAME}.log"
readonly TEMP_DIR="${TMPDIR:-/tmp}/book-builder"

# Output colors
readonly CYAN=$(tput setaf 6)
readonly GREEN=$(tput setaf 2)
readonly RED=$(tput setaf 1)
readonly SILVER=$(tput setaf 7)
readonly NC=$(tput sgr0)
readonly TICK="[${GREEN}✓${NC}]"
readonly CROSS="[${RED}✗${NC}]"
readonly INFO="[i]"

#######################################
# Cleanup on ERR INT TERM
####################################### 
cleanup_on_exit() {
  local exit_code=$?
  if [ "$exit_code" -ne 0 ]; then
    banner "Trap Triggered Cleanup - ${exit_code}"
    log I "Trap Triggered Cleanup - ${exit_code}"
  else
    banner "Cleaning up TEMP_DIR"
    log I "Cleaning up ${TEMP_DIR}"
  fi
  
  if rm -rf "${TEMP_DIR}" 1> /dev/null 2> >(log_stream) ; then
    output T "Cleanup" "${TEMP_DIR}"
    log I "Cleanup: ${TEMP_DIR}"
  else
    output C "Cleanup" "${TEMP_DIR}"
    log E "Cleanup: ${TEMP_DIR}"
  fi
  
  exit "${exit_code}"
}

trap cleanup_on_exit ERR INT TERM

#######################################
# Formatted message logger
####################################### 
log() {
    local flag="$1"
    shift
    local stamp
    stamp=$(date '+[%F %T]')
    
    case "${flag}" in
      I)   echo "${stamp} - INFO: ${*}" >> "${LOG_FILENAME}" ;;
      IF)  echo "${stamp} - INFO: Found - ${*}" >> "${LOG_FILENAME}" ;;
      IC)  echo "${stamp} - INFO: Created - ${*}" >> "${LOG_FILENAME}" ;;
      IP)  echo "${stamp} - INFO: Parsed - ${*}" >> "${LOG_FILENAME}" ;;
      E)   echo "${stamp} - ERROR: ${*}" >> "${LOG_FILENAME}" ;;
      ENF) echo "${stamp} - ERROR: Not found - ${*}" >> "${LOG_FILENAME}" ;;
      B)   echo "${stamp} - ${*}" >> "${LOG_FILENAME}" ;;
    esac
}

#######################################
# Formatted message logger for stream commands
####################################### 
log_stream() {
    local stream_line
    while IFS= read -r stream_line; do
      echo "$(date '+[%F %T]') - STREAM: ${stream_line}" >> "${LOG_FILENAME}"
    done
}

#######################################
# Display help
####################################### 
display_help() {
    cat <<EOF

   WTF Book Builder v2.1

   Syntax: ${CYAN}${FULL_FILENAME} <path_to_folder>${NC}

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

EOF
}

#######################################
# Show a formatted banner with message
####################################### 
banner() {
  local string="$1"
  printf "%b \e[4m%s\e[0m\\n" "${INFO}" "${string}"
  log B "*** ${string} ***"
}

#######################################
# Formats script terminal output
####################################### 
output() {
    local flag="$1"
    local category="$2"
    local string="$3"
    
    case "${flag}" in
      T)  printf "   %b  \e[1m%b\e[0m %s\\n" "${TICK}" "${category}:" "${GREEN}${string}${NC}" ;;
      TS) printf "   %b  \e[1m%b\e[0m %s\\n" "${TICK}" "${category}:" "${SILVER}${string}${NC}" ;;
      C)  printf "   %b  \e[1m%b\e[0m %s\\n" "${CROSS}" "${category}:" "${RED}${string}${NC}" ;;
      I)  printf "   %b  \e[1m%b\e[0m %s\\n" "${INFO}" "${category}:" "${NC}${string}${NC}" ;;
      IY) printf "   %b  \e[1m%b\e[0m %s\\n" "${INFO}" "${category}:" "${CYAN}${string}${NC}" ;;
    esac
}

#######################################
# Check for dependencies 
####################################### 
check_dependency() {
  banner "Checking for dependencies"   
	local depMissing=()
	for dependency in "${DEPENDENCY_LIST[@]}"; do
		if command -v "$dependency" 1> /dev/null 2> >(log_stream); then
      output T "checkDependency" "${dependency}"
			log IF "checkDependency: $dependency"
		else
			depMissing+=("$dependency")
			log ENF "checkDependency: $dependency"
	  fi
  done
	if [ ${#depMissing[@]} -gt 0 ]; then
    banner "The following dependencies are missing:"
	    for missing_dep in "${depMissing[@]}"; do
				output C "checkDependency" "${missing_dep}"
	    done
		banner "Please install the missing dependencies and run the script again."
		return 1
	fi
}

#######################################
# Use ffprobe to get tag data from mp3 file
####################################### 
get_mp3_tag() {
    local tag="$1"
    local file="$2"
    
    ffprobe -v quiet -show_entries "format_tags=${tag}" -of default=noprint_wrappers=1:nokey=1 "${file}" 2>/dev/null || echo ""
}

#######################################
# Get duration of media file in seconds
####################################### 
get_duration() {
    local file="$1"
    
    ffprobe -v quiet -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "${file}" 2>/dev/null || echo "0"
}

#######################################
# Convert duration into m:ss.ss
####################################### 
convert_time() {
awk -v secs="$1" '
BEGIN {
    minutes = int(secs / 60);
    remaining_seconds = secs % 60;
    printf "%d:%05.2f", minutes, remaining_seconds;
}'
}

#######################################
# Process first mp3 file to get basic metadata info
####################################### 
create_metadata_from_files() {
  local md_file first_mp3
  
  banner "Pulling metadata from mp3 file"
  
  # Get first mp3 file
  first_mp3=$(head -n1 "${mp3_file_list}" | awk -F"'" '{print $2}')
  
  if [[ ! -f "${first_mp3}" ]]; then
    output C "Metadata" "No MP3 files found"
    return 1
  fi
  
  # Pull tags from mp3 file
  album=$(get_mp3_tag album "${first_mp3}")
  subtitle=$(get_mp3_tag subtitle "${first_mp3}")
  artist=$(get_mp3_tag artist "${first_mp3}")
  composer=$(get_mp3_tag composer "${first_mp3}")
  genre="Audiobook"
  date=$(get_mp3_tag date "${first_mp3}")
  comment=$(get_mp3_tag comment "${first_mp3}")
  description=$(get_mp3_tag description "${first_mp3}")
  
  # Display found tags
  output IY "title" "${album}"
  output IY "album" "${album}"
  output IY "contentgroup" "${subtitle}"
  output IY "artist" "${artist}"
  output IY "composer" "${composer}"
  output IY "genre" "${genre}"
  output IY "date" "${date}"
  
  log I "MP3tags: Writing tags to metadata file"

  cat > "${meta_file}" <<-EOF
;FFMETADATA1
title=${album}
album=${album}
contentgroup=${subtitle}
artist=${artist}
composer=${composer}
genre=${genre}
date=${date}
comment=${comment}
description=${description}
EOF

  output T "MP3tags" "$(basename "${meta_file}") updated"
  log I "MP3tags: ${meta_file} updated"
}

#######################################
# Process mp3 files to generate chapters based on duration
####################################### 
create_chapters_from_files() {
    local previous_seconds=0
    local chapter_line filename file_duration end_time
    
    banner "Generating chapters from mp3 files"
    
    while IFS= read -r chapter_line; do
      filename=$(basename "${chapter_line}")
      chapter_line=$(echo "${chapter_line}" | awk -F"'" '{print $2}')
              
      file_duration=$(get_duration "${chapter_line}")
      end_time=$(echo "${previous_seconds} + ${file_duration}" | bc -l)
  
      output IY "createChapters" "$(basename "${chapter_line}") $(convert_time "${file_duration}")"
      log I "createChapters: $(basename "${chapter_line}") $(convert_time "${file_duration}")"
      
      cat >> "${meta_file}" <<-EOF
[CHAPTER]
TIMEBASE=1/1
START=${previous_seconds}
END=${end_time}
title=$(get_mp3_tag title "${chapter_line}")
EOF
        
      previous_seconds="${end_time}"
    done < "${mp3_file_list}"
    
    output T "createChapters" "$(basename "${meta_file}") updated"
    log I "createChapters: ${meta_file} updated"
}

#######################################
# Create metadata for m4b file
####################################### 
create_metadata() {
  local meta_line metadata_json

  metadata_json="${folder_path}/metadata.json"
  echo ";FFMETADATA1" > "${meta_file}"

  if [[ -f "${metadata_json}" ]]; then
    banner "Parsing metadata from ABS json file"
    output T "parseABSmetadata" "metadata.json"
    log IF "parseABSmetadata: ${book_name}/metadata.json"

    # Pull tags from JSON
    album=$(jq -r '.title' "${metadata_json}")
    subtitle=$(jq -r '.subtitle' "${metadata_json}")
    artist=$(jq -r '.authors[]' "${metadata_json}")
    composer=$(jq -r '.narrators[]' "${metadata_json}")
    genre="Audiobook"
    date=$(jq -r '.publishedYear' "${metadata_json}")
    description=$(jq -r '.description' "${metadata_json}")
        
    cat >> "${meta_file}" <<-EOF
title=${album}
album=${album}
contentgroup=${subtitle}
artist=${artist}
composer=${composer}
genre=Audiobook
date=${date}
comment=${description}
description=${description}
EOF
        
    # Add chapters
    jq -r '.chapters[] | "\(.start),\(.end),\(.title)"' "${metadata_json}" | \
    while IFS= read -r meta_line; do
    cat >> "${meta_file}" <<-EOF
[CHAPTER]
TIMEBASE=1/1
START=$(echo "${meta_line}" | awk -F"," '{print $1}')
END=$(echo "${meta_line}" | awk -F"," '{print $2}')
title=$(echo "${meta_line}" | awk -F"," '{print $3}')
EOF
    done
    else
      output C "parseABSmetadata" "metadata.json not found"
      log ENF "parseABSmetadata: ${book_name}/metadata.json"
      output I "parseABSmetadata" "Will try to build from mp3 files"
      log I "parseABSmetadata: Will try to build from mp3 files"
        
      create_metadata_from_files
      create_chapters_from_files
    fi
}

#######################################
# Look for cover.jpg or folder.jpg in the book folder
####################################### 
check_for_cover() {
    cover_filename=""
    
    if [[ -f "${folder_path}/cover.jpg" ]]; then
      cover_filename="${folder_path}/cover.jpg"
      output T "Cover" "cover.jpg"
      log IF "Cover File: ${cover_filename}"
    elif [[ -f "${folder_path}/folder.jpg" ]]; then
      cover_filename="${folder_path}/folder.jpg"
      output T "Cover" "folder.jpg"
      log IF "Cover File: ${cover_filename}"
    else
      output C "Cover" "Cover file not found"
      log ENF "Cover File: ${cover_filename}"
    fi
}

#######################################
# Build list of mp3 files for book folder
####################################### 
build_file_list() {
    if [[ ! -d "${folder_path}" ]]; then
      output C "mp3FileList" "Directory not found: ${folder_path}"
      log E "mp3FileList: Directory not found: ${folder_path}"
      return 1
    fi
    
    find "${folder_path}" -type f -name "*.mp3" -print0 | \
      sort -z | \
      xargs -0 printf "file '%s'\n" > "${mp3_file_list}"
    
    if [[ -s "${mp3_file_list}" ]]; then
      output T "mp3FileList" "$(basename "${mp3_file_list}")"
      log IC "mp3FileList: ${mp3_file_list}"
    else
      output C "mp3FileList" "No MP3 files found"
      log E "mp3FileList: No MP3 files found"
      return 1
    fi
}

#######################################
# Use ffmpeg to concatenate sorted mp3 files
####################################### 
combine_mp3_files() {
    local line_count single_file
    
    output I "mp3Combine" "Source - $(basename "${mp3_file_list}")"
    log I "mp3Combine: Source - ${mp3_file_list}"
    output I "mp3Combine" "Target - $(basename "${mp3_combine}")"
    log I "mp3Combine: Target - ${mp3_combine}"
    
    line_count=$(wc -l < "${mp3_file_list}")
    
    if [[ "${line_count}" -gt 1 ]]; then
      if ffmpeg -hide_banner -y -v quiet -stats -f concat -safe 0 -i "${mp3_file_list}" -c copy "${mp3_combine}" 2>&1 | log_stream; then
        output T "mp3Combine" "$(basename "${mp3_combine}")"
        log IC "mp3Combine: ${mp3_combine}"
        
        combine_duration=$(ffprobe -v quiet -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 -sexagesimal "${mp3_combine}")
        output T "mp3Combine" "Duration - ${combine_duration}"
        log IC "mp3Combine: Duration - ${combine_duration}"
      else
        output C "mp3Combine" "Failed to combine MP3 files"
        log E "mp3Combine: ${mp3_combine}"
        return 1
      fi
    else
      output I "mp3Combine" "Single file - Cannot combine"
      log I "mp3Combine: Single file - Cannot combine"
      
      single_file=$(head -n1 "${mp3_file_list}" | awk -F"'" '{print $2}')
      mp3_combine="${single_file}"
      
      output T "mp3Combine" "$(basename "${mp3_combine}")"
      log IC "mp3Combine: ${mp3_combine}"
      
      combine_duration=$(ffprobe -v quiet -show_entries format=duration \
                        -of default=noprint_wrappers=1:nokey=1 -sexagesimal "${mp3_combine}")
      output T "mp3Combine" "Duration - ${combine_duration}"
      log IC "mp3Combine: Duration - ${combine_duration}"
    fi
}

#######################################
# Convert concatenated mp3 file to m4a
####################################### 
convert_mp4_file() {
    output I "mp4Convert" "Source - $(basename "${mp3_combine}")"
    log I "mp4Convert: Source - ${mp3_combine}"
    output I "mp4Convert" "Target - $(basename "${m4b_convert_filename}")"
    log I "mp4Convert: Target - ${m4b_convert_filename}"
    
    if [[ ! -f "${mp3_combine}" ]]; then
      output C "mp4Convert" "Source file not found"
      log E "mp4Convert: ${mp3_combine} not found"
      return 1
    fi
    
    if ffmpeg -hide_banner -y -v quiet -stats -i "${mp3_combine}" -c:a aac -b:a 64k -vn "${m4b_convert_filename}"; then
      output T "mp4Convert" "$(basename "${m4b_convert_filename}")"
      log IC "mp4Convert: ${m4b_convert_filename}"
    else
      output C "mp4Convert" "Conversion failed"
      log E "mp4Convert: ${m4b_convert_filename}"
      return 1
    fi
}

#######################################
# Embed metadata in m4b file
####################################### 
add_metadata() {
    if [[ -n "${album}" ]] && [[ -n "${artist}" ]]; then
      m4b_filename="${artist} - ${album}.m4b"
    else
      m4b_filename="${book_name}.m4b"
    fi
    
    # Sanitize filename
    m4b_filename="${m4b_filename//[\"\'\/]/}"
    m4b_filename="${book_temp_dir}/${m4b_filename}"

    output I "addMetadata" "metadata -> $(basename "${m4b_filename}")"
    log I "addMetadata: metadata -> ${m4b_filename}"
    
    if [ -n "${cover_filename}" ]; then
      if ffmpeg -y -v quiet -stats -i "${m4b_convert_filename}" -i "${meta_file}" -i "${cover_filename}" -map 0:a -map_metadata 1 -map 2:v -disposition:v:0 attached_pic -c copy -movflags +faststart "${m4b_filename}"; then
        output T "addMetadata" "$(basename "${m4b_filename}")"
        log IC "addMetadata: ${m4b_filename}"
      else
        output C "addMetadata" "Failed to add metadata with cover"
        output C "addMetadata" "${cover_filename}"
        log E "addMetadata: ${m4b_filename}"
        return 1
      fi
    else
      if ffmpeg -y -v quiet -stats -i "${m4b_convert_filename}" -i "${meta_file}" -map_metadata 1 -c copy -movflags +faststart "${m4b_filename}" 2>&1 | log_stream; then
        output T "addMetadata" "$(basename "${m4b_filename}")"
        log IC "addMetadata: ${m4b_filename}"
      else
        output C "addMetadata" "Failed to add metadata"
        log E "addMetadata: ${m4b_filename}"
        return 1
      fi
    fi
}

#######################################
# Copy completed m4b file to book folder
####################################### 
copy_m4b() {
    if [[ ! -f "${m4b_filename}" ]]; then
      output C "copyM4B" "File not found: $(basename "${m4b_filename}")"
      log E "copyM4B: ${m4b_filename} not found"
      return 1
    fi
    
    output I "copyM4B" "File - $(basename "${m4b_filename}")"
    log I "copyM4B: Source - ${m4b_filename}"
    output I "copyM4B" "Target - ${folder_path}"
    log I "copyM4B: Target - ${folder_path}"
    
    if cp "${m4b_filename}" "${folder_path}/"; then
      output T "copyM4B" "Successful"
      log I "Copied: ${folder_path}/${m4b_filename}"
    else
      output C "copyM4B" "Failed"
      log E "Copy failed: ${m4b_filename}"
      return 1
    fi
}

#######################################
# Cleanup all files used 
####################################### 
clean_up() {

    if rm -R ${book_temp_dir} 1> /dev/null 2> >(log_stream) ; then
      output T "Cleanup" "${book_temp_dir}"
      log I "Cleanup: ${book_temp_dir}"
    else
      output C "Cleanup" "${book_temp_dir}"
      log ENF "Cleanup: ${book_temp_dir}"
      return 1
    fi

    if find ${folder_path} \( -type f -name '*.mp3' -or -type f -name '*.sfv' -or -type f -name '*.nfo' \) -exec rm -v {} \; 1> /dev/null 2> >(log_stream) ; then
      output T "Cleanup" "Source files (mp3,sfv,nfo)"
      log I "Cleanup: Source files  (mp3,sfv,nfo)"
    else
      output C "Cleanup" "Source files (mp3,sfv,nfo)"
      log ENF "Cleanup: Source files  (mp3,sfv,nfo)"
      return 1
    fi

    if [[ -n "$cover_filename" ]]; then
        if rm -v ${cover_filename} 1> /dev/null 2> >(log_stream) ; then
          output T "Cleanup" "${cover_filename}"
          log I "Cleanup: ${cover_filename}"
        else
          output C "Cleanup" "${cover_filename}"
          log ENF "Cleanup: ${cover_filename}"
          return 1
        fi
    fi

}

#######################################
# Process book directory passed by process_dirs
####################################### 
process_books() {
    folder_path="${1}"
    book_name=$(basename "${folder_path}")
    book_name="${book_name//[\"\']/}"
    
    # Create temp directory for this book
    book_temp_dir="${TEMP_DIR}/${book_name}"
    mkdir -p "${book_temp_dir}"
    
    # Output files in temp directory
    mp3_file_list="${book_temp_dir}/${book_name}.files.txt"
    meta_file="${book_temp_dir}/${book_name}.meta"
    mp3_combine="${book_temp_dir}/${book_name}.combine.mp3"
    m4b_convert_filename="${book_temp_dir}/${book_name}.converted.m4a"
    
    banner "Starting conversion for: ${CYAN}${folder_path}${NC}"
    
    banner "Building File List.."
    build_file_list || return 1
    
    banner "Checking for Cover file.."
    check_for_cover
    
    banner "Generating metadata for ffmpeg.."
    create_metadata || return 1
    
    banner "Combining MP3 files.."
    combine_mp3_files || return 1
    
    banner "Converting to MP4.."
    convert_mp4_file || return 1
    
    banner "Adding metadata to file.."
    add_metadata || return 1
    
    banner "Copying M4B.."
    copy_m4b || return 1

    banner "Cleaning up files.."
    clean_up || return 1
}

#######################################
# Process base directory passed to script
####################################### 
process_dirs() {
    check_dependency
    raw_path="${1}"
    input_path=$(cd "$raw_path" && pwd)
    clean_dirs_file="${TEMP_DIR}/cleanDirs.txt"
    local clean_dir_count
    
    mkdir -p "${TEMP_DIR}"
    
    # Clear old log
    : > "${LOG_FILENAME}"
    
    banner "Processing Input Path: ${input_path}"
    
    find "${input_path}" -type d | while IFS= read -r dir; do
      if ls "${dir}"/*.mp3 >/dev/null 2>&1 && ! ls "${dir}"/*.m4b >/dev/null 2>&1; then
        echo "${dir}"
      fi
    done > "${clean_dirs_file}"
    
    clean_dir_count=$(wc -l < "${clean_dirs_file}")
    
    if [[ "${clean_dir_count}" -gt 0 ]]; then
      banner "Book directories to be processed: ${clean_dir_count}"
      
      IFS=$'\n'
  		for path in $(cat "$clean_dirs_file"); do	
  			banner "Processing directory: ${path}"
  			process_books "$path"
  		done
  		unset IFS
  
      cleanup_on_exit
  
      banner "All book directories processed"
    else
      output T "processDirs" "No directories to be processed"
      log I "processDirs: No directories to be processed"
      cleanup_on_exit
    fi
}

#######################################
## Main script
#######################################

main() {
    if [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
      display_help
      exit 0
    fi
    
    if [[ ! -d "${1:-}" ]]; then
      echo "Error: Invalid path specified."
      display_help
      exit 1
    fi
    
    process_dirs "$1"
}

main "$@"