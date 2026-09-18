#!/bin/bash

######################################
# wtf-book-builder v3.0
#
# Convert folders of mp3/m4a files into M4B audiobooks with embedded metadata
# or embed ABS metadata.json into existing M4B files (--embed-only)
#
#######################################

set -euo pipefail
IFS=$'\n\t'

#######################################
# Configuration
#######################################
readonly DEPENDENCY_LIST=("ffmpeg" "ffprobe" "jq")
readonly FULL_FILENAME="$(basename -- "$0")"
readonly SHORT_FILENAME="${FULL_FILENAME%.*}"
readonly TEMP_DIR="${TMPDIR:-/tmp}/book-builder"
readonly SCRIPT_VERSION="3.0"

# Log file initialised once in main()
LOG_FILENAME=""

# Run mode: "convert" (default) or "embed"
MODE="convert"

# Run-level counters
BOOKS_OK=0
BOOKS_FAIL=0
RUN_START_TIME=0

# Detect interactive terminal — controls spinner vs plain output
INTERACTIVE=false
[[ -t 1 ]] && INTERACTIVE=true

#######################################
# Colours — only set when outputting to a terminal
#######################################
if [[ "${INTERACTIVE}" == true ]]; then
  readonly C_GREEN="\e[32m"
  readonly C_RED="\e[31m"
  readonly C_AMBER="\e[33m"
  readonly C_CYAN="\e[36m"
  readonly C_DIM="\e[2m"
  readonly C_BOLD="\e[1m"
  readonly C_RESET="\e[0m"
else
  readonly C_GREEN="" C_RED="" C_AMBER="" C_CYAN="" C_DIM="" C_BOLD="" C_RESET=""
fi

readonly ICON_OK="${C_GREEN}✓${C_RESET}"
readonly ICON_FAIL="${C_RED}✗${C_RESET}"
readonly ICON_WARN="${C_AMBER}!${C_RESET}"
readonly ICON_INFO="${C_DIM}·${C_RESET}"

# Spinner state
SPINNER_PID=""
SPINNER_LABEL=""

#######################################
# Spinner — animates on a single line while a job runs
# Usage: spinner_start "label"   (before the job)
#        spinner_stop             (after — caller prints result line)
#######################################
SPINNER_FRAMES=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")

spinner_start() {
  SPINNER_LABEL="$1"
  if [[ "${INTERACTIVE}" == false ]]; then
    printf "   %b  %b%-20s%b\n" "${ICON_INFO}" "${C_BOLD}" "${SPINNER_LABEL}" "${C_RESET}"
    return
  fi
  (
    local i=0
    while true; do
      printf "\r   ${C_CYAN}%s${C_RESET}  ${C_BOLD}%-20s${C_RESET}" \
        "${SPINNER_FRAMES[i]}" "${SPINNER_LABEL}"
      i=$(( (i + 1) % ${#SPINNER_FRAMES[@]} ))
      sleep 0.1
    done
  ) &
  SPINNER_PID=$!
  disown "${SPINNER_PID}" 2>/dev/null || true
}

spinner_stop() {
  if [[ -n "${SPINNER_PID}" ]]; then
    kill "${SPINNER_PID}" 2>/dev/null || true
    wait "${SPINNER_PID}" 2>/dev/null || true
    SPINNER_PID=""
  fi
  # Clear the spinner line so the caller can write the result in-place
  [[ "${INTERACTIVE}" == true ]] && printf "\r\e[K"
}

#######################################
# Terminal output helpers
#
#  msg_ok    label  detail   — green tick,  always on a fresh line
#  msg_fail  label  detail   — red cross
#  msg_warn  label  detail   — amber !
#  msg_info  label  detail   — dim dot  (static, no spinner)
#######################################
msg_ok() {
  spinner_stop
  printf "   %b  ${C_BOLD}%-20s${C_RESET} %b%s%b\n" \
    "${ICON_OK}" "${1}:" "${C_GREEN}" "${2}" "${C_RESET}"
  log I "OK: ${1}: ${2}"
}

msg_fail() {
  spinner_stop
  printf "   %b  ${C_BOLD}%-20s${C_RESET} %b%s%b\n" \
    "${ICON_FAIL}" "${1}:" "${C_RED}" "${2}" "${C_RESET}"
  log E "FAIL: ${1}: ${2}"
}

msg_warn() {
  spinner_stop
  printf "   %b  ${C_BOLD}%-20s${C_RESET} %b%s%b\n" \
    "${ICON_WARN}" "${1}:" "${C_AMBER}" "${2}" "${C_RESET}"
  log I "WARN: ${1}: ${2}"
}

msg_info() {
  spinner_stop
  printf "   %b  ${C_BOLD}%-20s${C_RESET} %s\n" \
    "${ICON_INFO}" "${1}:" "${2}"
  log I "INFO: ${1}: ${2}"
}

#######################################
# Section divider — subtle ruled line with label
#######################################
section() {
  local label="$1"
  printf "\n   ${C_DIM}── %s " "${label}"
  # Pad to ~56 chars
  local pad=$(( 52 - ${#label} ))
  printf '%0.s─' $(seq 1 "${pad}")
  printf "${C_RESET}\n"
  log B "=== ${label} ==="
}

#######################################
# Book header — printed at the start of each book
#######################################
book_header() {
  local name="$1" index="$2" total="$3"
  local term_width; term_width=$(tput cols 2>/dev/null || echo 72)
  [[ "${term_width}" -gt 80 ]] && term_width=80
  local rule_len=$(( term_width - 18 - ${#index} - ${#total} ))
  [[ "${rule_len}" -lt 4 ]] && rule_len=4
  printf "\n   ${C_DIM}── Book %d of %d %s${C_RESET}\n" \
    "${index}" "${total}" "$(printf '%0.s─' $(seq 1 "${rule_len}"))"
  printf "   ${C_CYAN}${C_BOLD}%s${C_RESET}\n\n" "${name}"
  log B "=== Book ${index}/${total}: ${name} ==="
}

# Update the book title line after metadata has been parsed
book_title_update() {
  local title="$1"
  [[ -z "${title}" ]] && return
  printf "   ${C_CYAN}${C_BOLD}%s${C_RESET}\n\n" "${title}"
  log B "=== Title: ${title} ==="
}

#######################################
# Run header — printed once at script start
#######################################
run_header() {
  local path_count="$1"
  # Fit to terminal width (default 72 if not detectable, max 80)
  local term_width; term_width=$(tput cols 2>/dev/null || echo 72)
  [[ "${term_width}" -gt 80 ]] && term_width=80
  # Inner width = term_width minus 6 (3 indent + 2 box chars + 2 spaces padding)
  local inner=$(( term_width - 7 ))
  local border; border="$(printf '%0.s─' $(seq 1 $(( inner + 2 )) ))"

  local mode_str=""
  [[ "${MODE}" == "embed" ]] && mode_str="  ·  embed-only"
  local line1="WTF Book Builder v${SCRIPT_VERSION}"
  local line2="${path_count} path(s)${mode_str}"
  local line3="log: ${LOG_FILENAME}"

  # printf %-*s pads to visible length — colour codes add invisible bytes,
  # so we pad manually using printf and string length of the visible text
  pad_line() {
    local text="$1" prefix="$2" suffix="$3"
    local vis_len=${#text}
    local pad=$(( inner - vis_len ))
    [[ "${pad}" -lt 0 ]] && pad=0
    printf "   ${C_CYAN}│${C_RESET}  %b%s%b%$(printf '%d' "${pad}")s${C_CYAN}│${C_RESET}\n"       "${prefix}" "${text}" "${suffix}" ""
  }

  printf "\n   ${C_CYAN}┌%s┐${C_RESET}\n" "${border}"
  pad_line "${line1}" "${C_BOLD}" "${C_RESET}"
  pad_line "${line2}" "" ""
  pad_line "${line3}" "${C_DIM}" "${C_RESET}"
  printf "   ${C_CYAN}└%s┘${C_RESET}\n\n" "${border}"
}

#######################################
# Run summary — printed once at script end
#######################################
run_summary() {
  local elapsed
  elapsed=$(awk "BEGIN {
    t = $(date +%s) - ${RUN_START_TIME}
    h = int(t/3600); m = int((t%3600)/60); s = t%60
    if (h > 0) printf \"%dh %02dm %02ds\", h, m, s
    else if (m > 0) printf \"%dm %02ds\", m, s
    else printf \"%ds\", s
  }")

  printf "\n   ${C_DIM}── run summary %s${C_RESET}\n" "$(printf '%0.s─' $(seq 1 40))"
  if [[ "${BOOKS_OK}" -gt 0 ]]; then
    printf "   %b  ${C_GREEN}%-20s${C_RESET} %s\n" "${ICON_OK}" "completed:" "${BOOKS_OK}"
  fi
  if [[ "${BOOKS_FAIL}" -gt 0 ]]; then
    printf "   %b  ${C_RED}%-20s${C_RESET} %s\n" "${ICON_FAIL}" "failed:" "${BOOKS_FAIL}"
  fi
  printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}%s${C_RESET}\n" \
    "${ICON_INFO}" "elapsed:" "${elapsed}"
  printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}%s${C_RESET}\n\n" \
    "${ICON_INFO}" "log:" "${LOG_FILENAME}"
  log B "=== Run complete: ok=${BOOKS_OK} fail=${BOOKS_FAIL} elapsed=${elapsed} ==="
}

#######################################
# ffmpeg progress — runs ffmpeg with a live progress bar.
# Uses -progress for clean key=value output; no \r parsing.
#
# Usage: ffmpeg_run LABEL LOG_LABEL TOTAL_SECONDS ffmpeg_arg [...]
#######################################
ffmpeg_run() {
  local label="$1"
  local log_label="$2"
  local total_seconds="${3:-0}"
  shift 3

  local tmp_log; tmp_log=$(mktemp)
  local tmp_progress; tmp_progress=$(mktemp)
  local ffmpeg_exit=0

  if [[ "${INTERACTIVE}" == true ]]; then
    # -progress writes clean key=value lines to tmp_progress each frame
    # -nostats suppresses the verbose human-readable stderr stats block
    # </dev/null closes stdin so ffmpeg cannot read keypresses or drain fd 3
    ffmpeg -progress "${tmp_progress}" -nostats "$@" 2>"${tmp_log}" </dev/null &
    local ffmpeg_pid=$!

    local frame_idx=0
    local start_ts; start_ts=$(date +%s)

    while kill -0 "${ffmpeg_pid}" 2>/dev/null; do
      local out_time_us total_size speed
      # tr -dc strips "N/A" and other non-numeric values during ffmpeg startup
      out_time_us=$(grep '^out_time_us=' "${tmp_progress}" 2>/dev/null | tail -1 | cut -d= -f2 | tr -dc '0-9' || true)
      total_size=$(grep  '^total_size='  "${tmp_progress}" 2>/dev/null | tail -1 | cut -d= -f2 | tr -dc '0-9' || true)
      speed=$(grep        '^speed='      "${tmp_progress}" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d ' ' | grep -v '^N' || true)

      local elapsed_s=$(( $(date +%s) - start_ts ))
      local elapsed_str
      elapsed_str=$(awk "BEGIN { m=int(${elapsed_s}/60); s=${elapsed_s}%60; printf \"%dm %02ds\",m,s }")

      if [[ "${total_seconds}" -gt 0 ]] && [[ -n "${out_time_us}" ]] && [[ "${out_time_us}" -gt 0 ]] 2>/dev/null; then
        local pct
        pct=$(awk "BEGIN { p=int(${out_time_us}/1000000/${total_seconds}*100); if(p>100)p=100; print p }")
        local filled=$(( pct * 28 / 100 ))
        local bar="" empty="" i
        for ((i=0; i<filled; i++));  do bar+="█"; done
        for ((i=filled; i<28; i++)); do empty+="░"; done
        local size_mb; size_mb=$(awk "BEGIN { printf \"%.0fMB\", ${total_size}/1048576 }" 2>/dev/null || echo "")
        local spd_str="${speed:+  ${speed}}"
        printf "\r   ${C_CYAN}%s${C_RESET}  ${C_BOLD}%-12s${C_RESET} [${C_GREEN}%s${C_DIM}%s${C_RESET}] %3d%%  ${C_DIM}%s%s${C_RESET}     " \
          "${SPINNER_FRAMES[frame_idx]}" "${label}" "${bar}" "${empty}" "${pct}" "${size_mb}" "${spd_str}"
      else
        printf "\r   ${C_CYAN}%s${C_RESET}  ${C_BOLD}%-20s${C_RESET} ${C_DIM}%s elapsed${C_RESET}     " \
          "${SPINNER_FRAMES[frame_idx]}" "${label}" "${elapsed_str}"
      fi

      frame_idx=$(( (frame_idx + 1) % ${#SPINNER_FRAMES[@]} ))
      sleep 0.2
    done

    wait "${ffmpeg_pid}" || ffmpeg_exit=$?
    printf "\r\e[K"
  else
    ffmpeg "$@" </dev/null 2>"${tmp_log}" || ffmpeg_exit=$?
  fi

  # Only log the human-readable stderr — not the progress key=value data
  cat "${tmp_log}" >> "${LOG_FILENAME}" 2>/dev/null || true
  rm -f "${tmp_log}" "${tmp_progress}"

  return "${ffmpeg_exit}"
}

#######################################
# Progress bar — for loops where total is known upfront
# Usage: progress_bar CURRENT TOTAL LABEL
#######################################
progress_bar() {
  [[ "${INTERACTIVE}" == false ]] && return
  local current="$1" total="$2" label="$3"
  local filled=$(( current * 28 / total ))
  local bar="" empty=""
  local i
  for ((i=0; i<filled; i++));      do bar+="█"; done
  for ((i=filled; i<28; i++));     do empty+="░"; done
  printf "\r   ${C_CYAN}%s${C_RESET}  ${C_BOLD}%-20s${C_RESET} [${C_GREEN}%s${C_DIM}%s${C_RESET}] %d/%d  " \
    "⠿" "${label}" "${bar}" "${empty}" "${current}" "${total}"
}

#######################################
# Formatted message logger
#######################################
log() {
  local flag="$1"; shift
  [[ -z "${LOG_FILENAME}" ]] && return 0
  local stamp; stamp=$(date '+[%F %T]')
  case "${flag}" in
    I)   echo "${stamp} - INFO: ${*}"              >> "${LOG_FILENAME}" ;;
    IF)  echo "${stamp} - INFO: Found - ${*}"      >> "${LOG_FILENAME}" ;;
    IC)  echo "${stamp} - INFO: Created - ${*}"    >> "${LOG_FILENAME}" ;;
    E)   echo "${stamp} - ERROR: ${*}"             >> "${LOG_FILENAME}" ;;
    ENF) echo "${stamp} - ERROR: Not found - ${*}" >> "${LOG_FILENAME}" ;;
    B)   echo "${stamp} - ${*}"                    >> "${LOG_FILENAME}" ;;
  esac
}

log_stream() {
  local line
  while IFS= read -r line; do
    echo "$(date '+[%F %T]') - STREAM: ${line}" >> "${LOG_FILENAME}"
  done
}

#######################################
# Cleanup trap
#######################################
cleanup_on_exit() {
  local exit_code=$?
  spinner_stop
  if [[ "${exit_code}" -ne 0 ]]; then
    msg_fail "cleanup" "trap triggered (exit ${exit_code})"
  fi
  rm -rf "${TEMP_DIR}" 2>/dev/null || true
  log I "Cleanup: ${TEMP_DIR} removed"
  exit "${exit_code}"
}

trap cleanup_on_exit ERR INT TERM

#######################################
# Display help
#######################################
display_help() {
  cat <<EOF

   WTF Book Builder ${SCRIPT_VERSION}

   Syntax: ${FULL_FILENAME} [--embed-only] <path> [path2 ...]

   Options:
     -h, --help      Display this help message
     --embed-only    Re-embed metadata from metadata.json into
                     existing M4B files (no audio re-encoding)

   Description:
     Default: converts folders of MP3/M4A files into M4B audiobooks
     with embedded metadata, chapters, and cover art.

     --embed-only: for folders that already contain a .m4b and a
     metadata.json, remuxes with fresh tags, chapters, and cover.
     Fast — stream copy only, no re-encoding.

   Requirements:
     ffmpeg · ffprobe · jq

EOF
}

#######################################
# Check for dependencies
#######################################
check_dependency() {
  section "dependencies"
  local dep_missing=()
  for dep in "${DEPENDENCY_LIST[@]}"; do
    spinner_start "${dep}"
    if command -v "${dep}" >/dev/null 2>&1; then
      msg_ok "${dep}" "$(command -v "${dep}")"
    else
      dep_missing+=("${dep}")
      msg_fail "${dep}" "not found"
    fi
  done
  if [[ ${#dep_missing[@]} -gt 0 ]]; then
    printf "\n   Install missing dependencies and re-run.\n\n"
    return 1
  fi
}

#######################################
# Audio helpers
#######################################
get_audio_tag() {
  local tag="$1" file="$2"
  ffprobe -v quiet -show_entries "format_tags=${tag}" \
    -of default=noprint_wrappers=1:nokey=1 "${file}" 2>/dev/null || echo ""
}

get_duration() {
  ffprobe -v quiet -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "${1}" 2>/dev/null || echo "0"
}

convert_time() {
  awk -v secs="$1" 'BEGIN {
    h = int(secs/3600);
    m = int((secs-(h*3600))/60);
    s = secs % 60;
    printf "%02dh:%02dm:%02.0fs", h, m, s;
  }'
}

#######################################
# Build list of audio files
#######################################
build_file_list() {
  spinner_start "file list"

  if [[ ! -d "${folder_path}" ]]; then
    msg_fail "file list" "directory not found: ${folder_path}"
    return 1
  fi

  {
    find "${folder_path}" -maxdepth 1 -type f -name "*.mp3" -print0
    find "${folder_path}" -maxdepth 1 -type f -name "*.m4a" -print0
  } | sort -z | tr '\0' '\n' > "${audio_file_list}"

  while IFS= read -r line; do
    printf "file %q\n" "$line"
  done < "${audio_file_list}" > "${ffmpeg_file_list}"

  if [[ -s "${ffmpeg_file_list}" ]]; then
    local file_count
    file_count=$(wc -l < "${audio_file_list}" | tr -d ' ')
    msg_ok "file list" "${file_count} file(s) found"
    log IC "audioFileList: ${audio_file_list} (${file_count} files)"
  else
    msg_fail "file list" "no MP3 or M4A files found"
    return 1
  fi
}

#######################################
# Check for cover art
#######################################
check_for_cover() {
  cover_filename=""
  if [[ -f "${folder_path}/cover.jpg" ]]; then
    cover_filename="${folder_path}/cover.jpg"
    msg_ok "cover" "cover.jpg"
    log IF "Cover: ${cover_filename}"
  elif [[ -f "${folder_path}/folder.jpg" ]]; then
    cover_filename="${folder_path}/folder.jpg"
    msg_ok "cover" "folder.jpg"
    log IF "Cover: ${cover_filename}"
  else
    msg_warn "cover" "not found — continuing without"
    log ENF "Cover: not found in ${folder_path}"
  fi
}

#######################################
# Pull metadata tags from first audio file
#######################################
create_metadata_from_files() {
  local first_audio
  first_audio=$(head -n1 "${audio_file_list}")

  if [[ ! -f "${first_audio}" ]]; then
    msg_fail "metadata" "could not read first audio file"
    return 1
  fi

  album=$(get_audio_tag album "${first_audio}")
  subtitle=$(get_audio_tag subtitle "${first_audio}")
  artist=$(get_audio_tag artist "${first_audio}")
  composer=$(get_audio_tag composer "${first_audio}")
  genre="Audiobook"
  date=$(get_audio_tag date "${first_audio}")
  comment=$(get_audio_tag comment "${first_audio}")
  description=$(get_audio_tag description "${first_audio}")

  [[ -z "${album}" ]] && album="${book_name}"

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
  log IC "Audiotags written from mp3 tags"
}

#######################################
# Generate chapter entries from file durations
#######################################
create_chapters_from_files() {
  local previous_seconds=0
  local file_duration_total=0.0
  local chapter_line file_duration end_time chapter_title
  local chapter_count=0
  local total_files
  total_files=$(wc -l < "${audio_file_list}" | tr -d ' ')

  while IFS= read -r chapter_line; do
    chapter_count=$(( chapter_count + 1 ))
    progress_bar "${chapter_count}" "${total_files}" "chapters"

    file_duration=$(get_duration "${chapter_line}")
    file_duration_total=$(awk "BEGIN {printf \"%.6f\", ${file_duration_total} + ${file_duration}}")
    end_time=$(awk "BEGIN {printf \"%.6f\", ${previous_seconds} + ${file_duration}}")
    chapter_title=$(get_audio_tag title "${chapter_line}")

    cat >> "${meta_file}" <<-EOF
[CHAPTER]
TIMEBASE=1/1
START=${previous_seconds}
END=${end_time}
title=${chapter_title}
EOF
    previous_seconds="${end_time}"
    log I "Chapter: $(basename "${chapter_line}") $(convert_time "${file_duration}")"
  done < "${audio_file_list}"

  [[ "${INTERACTIVE}" == true ]] && printf "\r\e[K"
  log IC "createChapters: ${chapter_count} chapters written to ${meta_file}"
  echo "${chapter_count}"  # return value for caller
}

#######################################
# Build ffmetadata file from ABS json or audio tags
#######################################
create_metadata() {
  local metadata_json chapter_start chapter_end chapter_title
  local chapter_count=0
  metadata_json="${folder_path}/metadata.json"

  echo ";FFMETADATA1" > "${meta_file}"

  if [[ -f "${metadata_json}" ]]; then
    spinner_start "metadata"

    album=$(jq -r '.title'           "${metadata_json}")
    subtitle=$(jq -r '.subtitle'     "${metadata_json}")
    artist=$(jq -r '.authors[]'      "${metadata_json}")
    composer=$(jq -r '.narrators[]'  "${metadata_json}")
    genre="Audiobook"
    date=$(jq -r '.publishedYear'    "${metadata_json}")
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

    while IFS=$'\t' read -r chapter_start chapter_end chapter_title; do
      chapter_count=$(( chapter_count + 1 ))
      cat >> "${meta_file}" <<-EOF
[CHAPTER]
TIMEBASE=1/1
START=${chapter_start}
END=${chapter_end}
title=${chapter_title}
EOF
    done < <(jq -r '.chapters[] | "\(.start)\t\(.end)\t\(.title)"' "${metadata_json}")

    msg_ok "metadata" "metadata.json  ·  ${chapter_count} chapter(s)"
    log IF "parseABSmetadata: ${metadata_json} (${chapter_count} chapters)"

  else
    msg_warn "metadata" "no metadata.json — reading from audio tags"
    log ENF "parseABSmetadata: ${metadata_json}"

    spinner_start "reading tags"
    create_metadata_from_files || return 1
    msg_ok "reading tags" "${album:-${book_name}}"

    chapter_count=$(create_chapters_from_files)
    msg_ok "chapters" "${chapter_count} chapter(s) from file durations"
  fi
}

#######################################
# Combine audio files into a single M4A
#######################################
combine_audio_files() {
  local line_count single_file
  line_count=$(wc -l < "${audio_file_list}" | tr -d ' ')

  # Show projected duration
  # Sum durations for progress bar and display
  local total_seconds projected
  total_seconds=$(while IFS= read -r f; do
    ffprobe -v error -show_entries format=duration \
      -of default=noprint_wrappers=1:nokey=1 "${f}" 2>/dev/null || echo 0
  done < "${audio_file_list}" | awk '{ s += $1 } END { printf "%.0f", s }')
  projected=$(awk "BEGIN {
    s=${total_seconds}
    h=int(s/3600); m=int((s%3600)/60); sec=int(s%60)
    if (h>0) printf \"%dh %02dm %02ds\",h,m,sec
    else printf \"%dm %02ds\",m,sec
  }")
  msg_info "audio" "${line_count} file(s)  ·  ~${projected}"
  log I "audioCombine: ${line_count} files, projected ${projected}"

  if [[ "${line_count}" -gt 1 ]]; then
    if ffmpeg_run "combining" "audioCombine" "${total_seconds}" \
        -hide_banner -y \
        -f concat -safe 0 -i "${ffmpeg_file_list}" \
        -c:a aac -b:a 64k -vn "${audio_combine}"; then
      local duration
      duration=$(ffprobe -v quiet -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 -sexagesimal "${audio_combine}")
      msg_ok "combining" "$(basename "${audio_combine}")  ·  ${duration}"
      log IC "audioCombine: ${audio_combine} (${duration})"
    else
      msg_fail "combining" "ffmpeg failed — see log"
      log E "audioCombine: ${audio_combine}"
      return 1
    fi
  else
    single_file=$(head -n1 "${audio_file_list}")
    if [[ "${single_file}" == *.m4a ]]; then
      spinner_start "audio"
      cp "${single_file}" "${audio_combine}"
      msg_ok "audio" "single m4a — copied directly"
      log IC "audioCombine: single m4a copied"
    else
      if ffmpeg_run "converting" "audioCombine" "${total_seconds}" \
          -hide_banner -y \
          -i "${single_file}" -c:a aac -b:a 64k -vn "${audio_combine}"; then
        local duration
        duration=$(ffprobe -v quiet -show_entries format=duration \
          -of default=noprint_wrappers=1:nokey=1 -sexagesimal "${audio_combine}")
        msg_ok "converting" "$(basename "${audio_combine}")  ·  ${duration}"
        log IC "audioCombine: ${audio_combine} (${duration})"
      else
        msg_fail "converting" "ffmpeg failed — see log"
        return 1
      fi
    fi
  fi
}

#######################################
# Mux audio + metadata + cover into .m4b
#######################################
add_metadata() {
  if [[ -n "${album}" ]] && [[ -n "${artist}" ]]; then
    m4b_filename="${artist} - ${album}.m4b"
  else
    m4b_filename="${book_name}.m4b"
  fi
  m4b_filename="${m4b_filename//[\"\'\/]/}"
  m4b_filename="${book_temp_dir}/${m4b_filename}"
  log I "addMetadata: target ${m4b_filename}"

  local cover_note=""
  [[ -n "${cover_filename}" ]] && cover_note="  ·  cover embedded"

  if [[ -n "${cover_filename}" ]]; then
    if ffmpeg_run "muxing" "addMetadata" 0 \
        -y \
        -i "${audio_combine}" -i "${meta_file}" -i "${cover_filename}" \
        -map 0:a -map_metadata 1 -map 2:v \
        -disposition:v:0 attached_pic \
        -c copy -movflags +faststart "${m4b_filename}"; then
      msg_ok "muxing" "$(basename "${m4b_filename}")${cover_note}"
      log IC "addMetadata: ${m4b_filename}"
    else
      msg_fail "muxing" "ffmpeg failed — see log"
      return 1
    fi
  else
    if ffmpeg_run "muxing" "addMetadata" 0 \
        -y \
        -i "${audio_combine}" -i "${meta_file}" \
        -map_metadata 1 -c copy -movflags +faststart "${m4b_filename}"; then
      msg_ok "muxing" "$(basename "${m4b_filename}")"
      log IC "addMetadata: ${m4b_filename}"
    else
      msg_fail "muxing" "ffmpeg failed — see log"
      return 1
    fi
  fi
}

#######################################
# Copy finished .m4b to source folder
#######################################
copy_m4b() {
  if [[ ! -f "${m4b_filename}" ]]; then
    msg_fail "copy" "file not found: $(basename "${m4b_filename}")"
    return 1
  fi
  spinner_start "copy"
  if cp "${m4b_filename}" "${folder_path}/"; then
    msg_ok "copy" "$(basename "${m4b_filename}") → $(basename "${folder_path}")"
    log IC "Copied: ${folder_path}/$(basename "${m4b_filename}")"
  else
    msg_fail "copy" "cp failed"
    return 1
  fi
}

#######################################
# Clean up temp dir and source files
#######################################
clean_up() {
  spinner_start "cleanup"
  local ok=true

  rm -rf "${book_temp_dir}" 2>/dev/null || { ok=false; log ENF "Cleanup: ${book_temp_dir}"; }

  find "${folder_path}" -maxdepth 1 \
    \( -type f -name '*.mp3' \
    -o -type f -name '*.sfv' \
    -o -type f -name '*.nfo' \
    -o -type f -name 'folder.jpg' \) \
    -exec rm -f {} \; 2>/dev/null \
    || { ok=false; log ENF "Cleanup: source files in ${folder_path}"; }

  if [[ "${ok}" == true ]]; then
    msg_ok "cleanup" "done"
    log I "Cleanup: complete"
  else
    msg_warn "cleanup" "some files could not be removed — check log"
  fi
}

#######################################
# Locate the single existing .m4b in the folder (embed-only mode)
#######################################
find_existing_m4b() {
  local found
  found=$(find "${folder_path}" -maxdepth 1 -type f -name "*.m4b" | head -1)
  if [[ -z "${found}" ]]; then
    msg_fail "source m4b" "no .m4b file found in ${folder_path}"
    return 1
  fi
  audio_combine="${found}"
  msg_ok "source m4b" "$(basename "${found}")"
  log IF "embedOnly: source ${found}"
}

#######################################
# Embed-only cleanup — temp dir and original .m4b if renamed
#######################################
clean_up_embed() {
  spinner_start "cleanup"
  local ok=true
  local original_m4b="${1}"
  local new_m4b; new_m4b="${folder_path}/$(basename "${m4b_filename}")"

  rm -rf "${book_temp_dir}" 2>/dev/null || { ok=false; log ENF "Cleanup: ${book_temp_dir}"; }

  # Remove original only if the output was written under a different name
  if [[ -f "${original_m4b}" ]] && [[ "${original_m4b}" != "${new_m4b}" ]]; then
    rm -f "${original_m4b}" 2>/dev/null \
      || { ok=false; log ENF "Cleanup: could not remove ${original_m4b}"; }
    log I "Cleanup: removed original ${original_m4b}"
  fi

  if [[ "${ok}" == true ]]; then
    msg_ok "cleanup" "done"
    log I "Cleanup: complete"
  else
    msg_warn "cleanup" "some files could not be removed -- check log"
  fi
}

#######################################
# Process a single book directory
#######################################
process_books() {
  folder_path="${1}"
  local book_index="${2}"
  local book_total="${3}"

  book_name=$(basename "${folder_path}")
  book_name="${book_name//[\"\']/}"

  book_temp_dir="${TEMP_DIR}/${book_name}"
  audio_file_list="${book_temp_dir}/${book_name}.files.txt"
  ffmpeg_file_list="${book_temp_dir}/${book_name}.ffmpeg.txt"
  meta_file="${book_temp_dir}/${book_name}.meta"
  audio_combine="${book_temp_dir}/${book_name}.combine.m4a"
  m4b_filename=""
  album=""
  artist=""
  cover_filename=""

  mkdir -p "${book_temp_dir}"

  book_header "${book_name}" "${book_index}" "${book_total}"

  if [[ "${MODE}" == "embed" ]]; then
    local original_m4b
    find_existing_m4b || return 1
    original_m4b="${audio_combine}"
    check_for_cover
    create_metadata    || return 1
    book_title_update "${artist:+${artist} - }${album}"
    add_metadata       || return 1
    copy_m4b           || return 1
    clean_up_embed "${original_m4b}"
  else
    build_file_list     || return 1
    check_for_cover
    create_metadata     || return 1
    book_title_update "${artist:+${artist} - }${album}"
    combine_audio_files || return 1
    add_metadata        || return 1
    copy_m4b            || return 1
    clean_up
  fi
}

#######################################
# Scan one input path and process all book dirs found
#######################################
process_input_path() {
  local raw_path="$1"
  local input_path clean_dirs_file clean_dir_count

  input_path=$(cd "${raw_path}" && pwd)
  clean_dirs_file="${TEMP_DIR}/cleanDirs-$$.txt"
  mkdir -p "${TEMP_DIR}"

  section "scanning  ${input_path}"

  if [[ "${MODE}" == "embed" ]]; then
    find "${input_path}" -type d | while IFS= read -r dir; do
      if ls "${dir}"/*.m4b >/dev/null 2>&1 && [[ -f "${dir}/metadata.json" ]]; then
        echo "${dir}"
      fi
    done > "${clean_dirs_file}"
  else
    find "${input_path}" -type d | while IFS= read -r dir; do
      if (ls "${dir}"/*.mp3 >/dev/null 2>&1 || ls "${dir}"/*.m4a >/dev/null 2>&1) \
          && ! ls "${dir}"/*.m4b >/dev/null 2>&1; then
        echo "${dir}"
      fi
    done > "${clean_dirs_file}"
  fi

  clean_dir_count=$(wc -l < "${clean_dirs_file}" | tr -d ' ')

  if [[ "${clean_dir_count}" -gt 0 ]]; then
    msg_info "found" "${clean_dir_count} book director$([ "${clean_dir_count}" -eq 1 ] && echo y || echo ies)"
    log I "processDirs: ${clean_dir_count} directories in ${input_path}"

    local book_index=0
    # Use fd 3 so ffmpeg subprocesses cannot accidentally drain stdin
    exec 3< "${clean_dirs_file}"
    while IFS= read -r path <&3; do
      book_index=$(( book_index + 1 ))
      if process_books "${path}" "${book_index}" "${clean_dir_count}"; then
        BOOKS_OK=$(( BOOKS_OK + 1 ))
      else
        BOOKS_FAIL=$(( BOOKS_FAIL + 1 ))
        msg_fail "skipped" "$(basename "${path}") -- see log"
        log E "Failed: ${path}"
      fi
    done
    exec 3<&-
  else
    local nothing_msg
    [[ "${MODE}" == "embed" ]] && nothing_msg="no directories with .m4b + metadata.json" || nothing_msg="no unprocessed directories"
    msg_info "found" "${nothing_msg} in ${input_path}"
    log I "processDirs: nothing to do in ${input_path}"
  fi

  rm -f "${clean_dirs_file}"
}

#######################################
# Main
#######################################
main() {
  if [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
    display_help; exit 0
  fi

  # Parse --embed-only flag before path validation
  if [[ "${1:-}" == "--embed-only" ]]; then
    MODE="embed"
    shift
  fi

  if [[ $# -eq 0 ]]; then
    echo "Error: no path specified."
    display_help; exit 1
  fi

  local invalid=0
  for arg in "$@"; do
    [[ ! -d "${arg}" ]] && { echo "Error: not a directory: ${arg}"; invalid=1; }
  done
  [[ "${invalid}" -ne 0 ]] && { display_help; exit 1; }

  LOG_FILENAME="log-${SHORT_FILENAME}-$(date '+%Y%m%d-%H%M%S').log"
  : > "${LOG_FILENAME}"
  RUN_START_TIME=$(date +%s)

  run_header "$#"
  log B "=== Run started: mode=${MODE} $(date '+%F %T') paths: $* ==="

  check_dependency || exit 1
  mkdir -p "${TEMP_DIR}"

  for path in "$@"; do
    process_input_path "${path}"
  done

  run_summary
  exit 0
}

main "$@"