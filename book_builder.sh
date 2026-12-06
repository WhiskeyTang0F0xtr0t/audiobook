#!/bin/bash

######################################
# wtf-book-builder v4.1.2
#
# SPDX-AI-Disclosure: ai-generated
# SPDX-AI-Model: claude-sonnet
# SPDX-AI-Provider: Anthropic
# SPDX-AI-Scope: Dashboard UI and parallel --jobs/job-control code (v4.0) largely written by Claude Sonnet; v4.1 fixes AI-assisted. All prompted, reviewed and tested by hand. Remaining logic hand-written.
# SPDX-AI-Date: 2026-09-18
#
# Convert folders of mp3/m4a files into M4B audiobooks with embedded metadata,
# embed ABS metadata.json into existing M4B files (--embed-only),
# combine multiple M4B files into one (--combine-m4b),
# preview what would be processed without writing anything (--dry-run),
# or survey a path and report what each mode would find (--scan)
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
readonly SCRIPT_VERSION="4.1.2"

LOG_FILENAME=""
MODE="convert"
DRY_RUN=false
VERBOSE=false
BENCHMARK_MAX_JOBS=0
LOAD_LIMIT="0"
JOBS=1
PARALLEL_SLOT=""   # set in worker subshells; empty = main process

BOOKS_OK=0
BOOKS_FAIL=0
RUN_START_TIME=0
DRY_RUN_TOTAL_SECONDS=0
DRY_RUN_INDEX=0

INTERACTIVE=false
[[ -t 1 ]] && INTERACTIVE=true

#######################################
# Colours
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

SPINNER_FRAMES=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
SPINNER_PID=""

#######################################
# Slot file helpers
# All display state is stored in temp files so single-job and
# parallel jobs use identical code paths.
#
# slot_N.line1    — identity line built up as steps complete
# slot_N.stage    — current operation: "stage|detail|total_s"
# slot_N.progress — ffmpeg -progress output (encoding only)
# slot_N.result   — "ok" or "fail" written on completion
# slot_N.free     — "1"=free "0"=busy
# slot_N.pid      — background worker pid
#######################################

slot_set_stage() {
  # Usage: slot_set_stage "label" "detail" [total_seconds]
  [[ "${1}" == "done_fail" ]] && LAST_FAIL_REASON="${2}"
  [[ -z "${PARALLEL_SLOT}" ]] && return
  echo "${1}|${2}|${3:-0}" > "${TEMP_DIR}/slot_${PARALLEL_SLOT}.stage" 2>/dev/null || true
}

slot_set_line1_field() {
  # Usage: slot_set_line1_field <index 1-5> <value>
  # Replace one field of the pipe-delimited title|dur|files|meta|cover line
  # without a cat/cut-per-field subprocess chain.
  [[ -z "${PARALLEL_SLOT}" ]] && return
  local line1_file="${TEMP_DIR}/slot_${PARALLEL_SLOT}.line1"
  local cur; cur=$(cat "${line1_file}" 2>/dev/null || echo "")
  local IFS='|' f
  read -ra f <<< "${cur}||||"
  f[$1-1]="${2}"
  echo "${f[*]:0:5}" > "${line1_file}" 2>/dev/null || true
}

#######################################
# Duration formatting — pure bash arithmetic, no awk fork.
#######################################
format_mmss() {
  # Always "Xm YYs", e.g. "0m 04s" — used for short per-book elapsed times.
  local s="$1"
  printf "%dm %02ds" $(( s/60 )) $(( s%60 ))
}

format_hms() {
  # Cascading "Xh YYm ZZs" / "Xm YYs" / "Xs" — used for whole-run summaries.
  local s="$1" h m sec
  h=$(( s/3600 )); m=$(( (s%3600)/60 )); sec=$(( s%60 ))
  if   (( h > 0 )); then printf "%dh %02dm %02ds" "${h}" "${m}" "${sec}"
  elif (( m > 0 )); then printf "%dm %02ds" "${m}" "${sec}"
  else                   printf "%ds" "${sec}"
  fi
}

#######################################
# Spinner — used only in scan/benchmark (not in dashboard processing)
#######################################
spinner_start() {
  [[ -n "${PARALLEL_SLOT}" ]] && return
  [[ "${INTERACTIVE}" == false ]] && {
    printf "   %b  %b%s%b\n" "${ICON_INFO}" "${C_BOLD}" "$1" "${C_RESET}"
    return
  }
  (
    local i=0
    while true; do
      printf "\r   ${C_CYAN}%s${C_RESET}  ${C_BOLD}%-20s${C_RESET}" \
        "${SPINNER_FRAMES[i]}" "$1"
      i=$(( (i+1) % ${#SPINNER_FRAMES[@]} ))
      sleep 0.1
    done
  ) &
  SPINNER_PID=$!
}

spinner_stop() {
  [[ -n "${PARALLEL_SLOT}" ]] && return
  if [[ -n "${SPINNER_PID}" ]]; then
    kill "${SPINNER_PID}" 2>/dev/null || true
    local i=0
    while kill -0 "${SPINNER_PID}" 2>/dev/null && [[ $i -lt 3 ]]; do
      sleep 0.1; i=$(( i+1 ))
    done
    kill -9 "${SPINNER_PID}" 2>/dev/null || true
    wait "${SPINNER_PID}" 2>/dev/null || true
    SPINNER_PID=""
  fi
  [[ "${INTERACTIVE}" == true ]] && printf "\r\e[K"
  return 0
}

#######################################
# Terminal output — used by verbose mode and scan/benchmark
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
# hr — fork-free horizontal rule (no seq/printf subshell)
#######################################
hr() {
  # Usage: hr <width> [char]           — prints to stdout, no trailing newline
  #        hr <width> [char] <outvar>  — assigns to outvar instead (no fork at all)
  local n="$1" ch="${2:-─}" s
  printf -v s '%*s' "${n}" ''
  s="${s// /${ch}}"
  if [[ -n "${3:-}" ]]; then printf -v "$3" '%s' "${s}"
  else printf '%s' "${s}"
  fi
}

#######################################
# Section / header / summary
#######################################
section() {
  local label="$1"
  printf "\n   ${C_DIM}── %s " "${label}"
  local pad=$(( 52 - ${#label} ))
  [[ "${pad}" -lt 1 ]] && pad=1
  hr "${pad}"
  printf "${C_RESET}\n"
  log B "=== ${label} ==="
}

pad_line() {
  # Usage: pad_line <inner_width> <text> [prefix] [suffix]
  local inner="$1" text="$2" prefix="$3" suffix="$4"
  local pad=$(( inner - ${#text} ))
  [[ "${pad}" -lt 0 ]] && pad=0
  printf "   \e[36m│\e[0m  %b%s%b%${pad}s\e[36m│\e[0m\n" \
    "${prefix}" "${text}" "${suffix}" ""
}

run_header() {
  local path_count="$1"
  local term_width; term_width=$(tput cols 2>/dev/null || echo 72)
  [[ "${term_width}" -gt 80 ]] && term_width=80
  local inner=$(( term_width - 7 ))
  local border; hr "$(( inner + 2 ))" "─" border

  local mode_str=""
  [[ "${MODE}"    == "embed"     ]] && mode_str="  ·  embed-only"
  [[ "${MODE}"    == "combine"   ]] && mode_str="  ·  combine-m4b"
  [[ "${MODE}"    == "scan"      ]] && mode_str="  ·  scan"
  [[ "${MODE}"    == "benchmark" ]] && mode_str="  ·  benchmark"
  [[ "${DRY_RUN}" == true        ]] && mode_str+="  ·  dry run"
  [[ "${VERBOSE}" == true        ]] && mode_str+="  ·  verbose"
  [[ "${JOBS}"    -gt 1          ]] && mode_str+="  ·  ${JOBS} jobs"

  local line1="WTF Book Builder v${SCRIPT_VERSION}"
  local line2="${path_count} path(s)${mode_str}"
  local line3="log: ${LOG_FILENAME}"

  printf "\n   ${C_CYAN}┌%s┐${C_RESET}\n" "${border}"
  pad_line "${inner}" "${line1}" "${C_BOLD}" "${C_RESET}"
  pad_line "${inner}" "${line2}" "" ""
  pad_line "${inner}" "${line3}" "${C_DIM}" "${C_RESET}"
  printf "   ${C_CYAN}└%s┘${C_RESET}\n\n" "${border}"
}

run_summary() {
  [[ "${MODE}" == "benchmark" ]] && return
  local elapsed; elapsed=$(format_hms $(( $(date +%s) - RUN_START_TIME )))

  local rule; hr 40 "─" rule
  printf "\n   ${C_DIM}── run summary %s${C_RESET}\n" "${rule}"

  if [[ "${MODE}" == "scan" ]]; then
    printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}no files were read or written${C_RESET}\n\n" \
      "${ICON_INFO}" "scan complete:"
    log B "=== Scan complete: found=${BOOKS_OK} ==="
    return
  elif [[ "${DRY_RUN}" == true ]]; then
    local total_dur=""
    if [[ "${DRY_RUN_TOTAL_SECONDS}" -gt 0 ]]; then
      local s="${DRY_RUN_TOTAL_SECONDS}" d h m
      d=$(( s/86400 )); h=$(( (s%86400)/3600 )); m=$(( (s%3600)/60 ))
      if   (( d > 0 )); then printf -v total_dur "%dd %dh %02dm" "${d}" "${h}" "${m}"
      elif (( h > 0 )); then printf -v total_dur "%dh %02dm" "${h}" "${m}"
      else                   printf -v total_dur "%dm" "${m}"
      fi
    fi
    printf "   %b  ${C_CYAN}%-20s${C_RESET} %s\n" "${ICON_INFO}" "would process:" "${BOOKS_OK}"
    [[ -n "${total_dur}" ]] && \
      printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}~%s total audio${C_RESET}\n" \
        "${ICON_INFO}" "estimated:" "${total_dur}"
    printf "   %b  ${C_AMBER}%-20s${C_RESET} %b%s%b\n" \
      "${ICON_WARN}" "dry run:" "${C_AMBER}" \
      "no files were written or deleted" "${C_RESET}"
    printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}%s${C_RESET}\n\n" \
      "${ICON_INFO}" "elapsed:" "${elapsed}"
    log B "=== Dry run complete: would_process=${BOOKS_OK} elapsed=${elapsed} ==="
  else
    [[ "${BOOKS_OK}"   -gt 0 ]] && \
      printf "   %b  ${C_GREEN}%-20s${C_RESET} %s\n" \
        "${ICON_OK}" "completed:" "${BOOKS_OK}"
    [[ "${BOOKS_FAIL}" -gt 0 ]] && \
      printf "   %b  ${C_RED}%-20s${C_RESET} %s\n" \
        "${ICON_FAIL}" "failed:" "${BOOKS_FAIL}"
    printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}%s${C_RESET}\n" \
      "${ICON_INFO}" "elapsed:" "${elapsed}"
    printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}%s${C_RESET}\n\n" \
      "${ICON_INFO}" "log:" "${LOG_FILENAME}"
    if [[ "${BOOKS_FAIL}" -gt 0 ]] && [[ -s "${TEMP_DIR}/failures.list" ]]; then
      printf "   ${C_DIM}── failed books %s${C_RESET}\n" "$(hr 36)"
      while IFS='|' read -r fname freason; do
        printf "   %b  ${C_RED}%-40s${C_RESET} ${C_DIM}%s${C_RESET}\n" \
          "${ICON_FAIL}" "${fname}" "${freason}"
      done < "${TEMP_DIR}/failures.list"
      printf "\n"
    fi
    log B "=== Run complete: ok=${BOOKS_OK} fail=${BOOKS_FAIL} elapsed=${elapsed} ==="
  fi
}

#######################################
# Dashboard column widths — shared by init_dashboard and draw_dashboard so
# the two can never drift out of sync with each other (they used to
# duplicate this calculation, which is exactly what caused the header vs.
# data column misalignment).
#######################################
compute_dashboard_widths() {
  # stty size reads directly from kernel — immune to stale COLUMNS env var
  local term_width
  term_width=$(stty size 2>/dev/null | awk '{print $2}') \
    || term_width=$(tput cols 2>/dev/null) \
    || term_width=80
  [[ -z "${term_width}" || "${term_width}" -lt 60 ]] && term_width=80
  local w_num=4 w_dur=9 w_files=5 w_meta=4 w_cover=5
  local avail=$(( term_width - w_num - w_dur - w_files - w_meta - w_cover - 3 - 10 ))
  local w_title="${avail}"
  [[ "${w_title}" -lt 20 ]] && w_title=20
  [[ "${w_title}" -gt 60 ]] && w_title=60
  local total_w=$(( w_num + w_title + w_dur + w_files + w_meta + w_cover + 10 ))
  [[ "${total_w}" -gt $(( term_width - 3 )) ]] && total_w=$(( term_width - 3 ))
  echo "${w_num}|${w_title}|${w_dur}|${w_files}|${w_meta}|${w_cover}|${total_w}"
}

#######################################
# Dashboard — fixed redraw block
#######################################
draw_dashboard() {
  local slot_count="$1"
  local books_ok="$2"
  local books_fail="$3"
  local books_total="$4"
  local queued="$5"
  local elapsed_str="$6"

  local w_num w_title w_dur w_files w_meta w_cover total_w
  IFS='|' read -r w_num w_title w_dur w_files w_meta w_cover total_w \
    < <(compute_dashboard_widths)

  # Block = top_rule + header_row + bottom_rule + (2*N slot lines) + footer
  # = 2*slot_count + 4 lines — must match init_dashboard
  local block_lines=$(( slot_count * 2 + 4 ))
  printf "\e[%dA" "${block_lines}"

  # ── Top rule ──────────────────────────────────────────────────────────────
  local rule; hr "${total_w}" "─" rule
  printf "\r\e[K   ${C_DIM}%s${C_RESET}\n" "${rule}"

  # ── Header row ────────────────────────────────────────────────────────────
  printf "\r\e[K   ${C_DIM}%-*s  %-*s  %-*s  %-*s  %-*s  %-*s${C_RESET}\n" \
    "${w_num}"   "#" \
    "${w_title}" "Title" \
    "${w_dur}"   "Duration" \
    "${w_files}" "Files" \
    "${w_meta}"  "Meta" \
    "${w_cover}" "Cover"

  # ── Bottom rule (1 line) — no appended text to avoid wrapping
  printf "\r\e[K   ${C_DIM}%s${C_RESET}\n" "${rule}"

  # ── Slot lines ────────────────────────────────────────────────────────────
  local slot
  for (( slot=1; slot<=slot_count; slot++ )); do
    local line1_file="${TEMP_DIR}/slot_${slot}.line1"
    local stage_file="${TEMP_DIR}/slot_${slot}.stage"
    local prog_file="${TEMP_DIR}/slot_${slot}.progress"

    # Parse stage|detail|total_s and title|dur|files|meta|cover directly
    # with the shell's own field splitting — no cat/cut/echo subshells,
    # since this runs every ~0.3s per slot for the life of the run.
    local stage="" detail="" total_s=""
    if [[ -f "${stage_file}" ]]; then
      IFS='|' read -r stage detail total_s < "${stage_file}" || true
    fi

    local l1_title="" l1_dur="" l1_files="" l1_meta="" l1_cover=""
    if [[ -f "${line1_file}" ]]; then
      IFS='|' read -r l1_title l1_dur l1_files l1_meta l1_cover < "${line1_file}" || true
    fi

    # Truncate title
    local short_title="${l1_title:0:${w_title}}"
    [[ "${#l1_title}" -gt "${w_title}" ]] && \
      short_title="${l1_title:0:$(( w_title - 1 ))}…"

    # Colour the slot number by state
    local num_colour="${C_CYAN}"
    [[ "${stage}" == "done_ok"   ]] && num_colour="${C_GREEN}"
    [[ "${stage}" == "done_fail" ]] && num_colour="${C_RED}"

    # Build padded plain strings first, then wrap in colour
    # This avoids escape-code bytes skewing %-*s width calculations
    local slot_str meta_char meta_col cover_char cover_col
    slot_str=$(printf "[%d]" "${slot}")

    case "${l1_meta:-}" in
      ok)   meta_char="✓"; meta_col="${C_GREEN}" ;;
      warn) meta_char="!"; meta_col="${C_AMBER}" ;;
      *)    meta_char="·"; meta_col="${C_DIM}"   ;;
    esac
    case "${l1_cover:-}" in
      ok) cover_char="✓"; cover_col="${C_GREEN}" ;;
      x)  cover_char="✗"; cover_col="${C_DIM}"  ;;
      *)  cover_char="·"; cover_col="${C_DIM}"  ;;
    esac

    local meta_pad;  meta_pad="${meta_char}$(printf '%*s' $(( w_meta - 1 )) '')"
    local cover_pad; cover_pad="${cover_char}$(printf '%*s' $(( w_cover - 1 )) '')"

    # ── Line 1: identity ──────────────────────────────────────────────────
    printf "\r\e[K   %b%-*s%b  %-*s  %-*s  %-*s  %b%s%b  %b%s%b\n" \
      "${num_colour}" "${w_num}" "${slot_str}" "${C_RESET}" \
      "${w_title}" "${short_title}" \
      "${w_dur}"   "${l1_dur:-·}" \
      "${w_files}" "${l1_files:-·}" \
      "${meta_col}"  "${meta_pad}"  "${C_RESET}" \
      "${cover_col}" "${cover_pad}" "${C_RESET}"

    # ── Line 2: current stage ─────────────────────────────────────────────
    printf "\r\e[K"
    case "${stage}" in
      encoding|combining|converting|muxing)
        local out_time_us total_size speed pct=0 bar="" empty="" i
        # Single awk pass over the progress file instead of three
        # grep|tail|cut|tr pipelines — this runs every ~0.3s during encoding.
        IFS='|' read -r out_time_us total_size speed < <(awk -F= '
          $1=="out_time_us" { o=$2 }
          $1=="total_size"  { s=$2 }
          $1=="speed"       { p=$2 }
          END {
            gsub(/[^0-9]/, "", o); gsub(/[^0-9]/, "", s); gsub(/ /, "", p)
            if (p ~ /^N/) p=""
            print o "|" s "|" p
          }' "${prog_file}" 2>/dev/null) || true

        if [[ "${total_s:-0}" -gt 0 ]] && [[ -n "${out_time_us}" ]] \
            && [[ "${out_time_us}" -gt 0 ]] 2>/dev/null; then
          pct=$(awk "BEGIN { p=int(${out_time_us}/1000000/${total_s}*100); \
            if(p>100)p=100; print p }")
        fi
        local bar_w=20
        local filled=$(( pct * bar_w / 100 ))
        for ((i=0; i<filled; i++));    do bar+="█"; done
        for ((i=filled; i<bar_w; i++)); do empty+="░"; done

        local size_mb=""
        [[ -n "${total_size}" ]] && \
          size_mb=$(awk "BEGIN { printf \"%.0fMB\", ${total_size}/1048576 }" 2>/dev/null || true)

        local eta_str=""
        if [[ "${total_s:-0}" -gt 0 ]] && [[ -n "${out_time_us}" ]] \
            && [[ "${out_time_us}" -gt 0 ]] && [[ -n "${speed}" ]] 2>/dev/null; then
          eta_str=$(awk "BEGIN {
            done_s=${out_time_us}/1000000; remain=${total_s}-done_s
            spd=\"${speed}\"; gsub(/x/,\"\",spd)
            if(spd>0 && remain>0){
              eta=remain/spd
              h=int(eta/3600);m=int((eta%3600)/60);s=int(eta%60)
              if(h>0) printf \" ETA %dh%02dm\",h,m
              else    printf \" ETA %dm%02ds\",m,s
            }
          }" 2>/dev/null || true)
        fi

        printf "        ${C_CYAN}⠸${C_RESET}  ${C_DIM}%-10s${C_RESET} [${C_GREEN}%s${C_DIM}%s${C_RESET}] %3d%%  ${C_DIM}%s  %s%s${C_RESET}\n" \
          "${stage}" "${bar}" "${empty}" "${pct}" "${size_mb}" "${speed}" "${eta_str}"
        ;;
      done_ok)
        printf "        ${C_GREEN}✓${C_RESET}  ${C_DIM}completed  %s${C_RESET}\n" "${detail}"
        ;;
      done_fail)
        printf "        ${C_RED}✗${C_RESET}  ${C_RED}failed — see log${C_RESET}\n"
        ;;
      warn)
        printf "        ${C_AMBER}!${C_RESET}  ${C_AMBER}%s${C_RESET}\n" "${detail}"
        ;;
      "")
        printf "        ${C_DIM}·  waiting...${C_RESET}\n"
        ;;
      *)
        printf "        ${C_CYAN}⠸${C_RESET}  ${C_DIM}%s${C_RESET}\n" "${stage}"
        ;;
    esac
  done

  # ── Footer — active/queued status + completion count
  local fail_note=""
  [[ "${books_fail}" -gt 0 ]] && \
    fail_note="  ${C_RED}✗ ${books_fail} failed${C_RESET}"
  # active = dispatched-so-far minus completed-so-far. (slot_count - queued
  # looks intuitive but is wrong whenever there are more books than slots:
  # it conflates "unused slots" with "queued books", so it undercounts —
  # e.g. 23 books / 6 slots / 9 done / 8 queued incorrectly showed 0 active
  # instead of 6.)
  local active=$(( (books_total - queued) - books_ok - books_fail ))
  [[ "${active}" -lt 0 ]] && active=0
  printf "\r\e[K   ${C_DIM}%d active · %d queued · ✓ %d of %d · %s%b${C_RESET}\n" \
    "${active}" "${queued}" "${books_ok}" "${books_total}" \
    "${elapsed_str}" "${fail_note}"
}

#######################################
# Print the initial blank dashboard block so first redraw has
# lines to overwrite. Must match draw_dashboard line count exactly.
#######################################
init_dashboard() {
  local slot_count="$1" books_total="$2"
  local w_num w_title w_dur w_files w_meta w_cover total_w
  IFS='|' read -r w_num w_title w_dur w_files w_meta w_cover total_w \
    < <(compute_dashboard_widths)
  local rule; hr "${total_w}" "─" rule

  # top rule (1 line)
  printf "   ${C_DIM}%s${C_RESET}\n" "${rule}"
  # header row (1 line)
  printf "   ${C_DIM}%-*s  %-*s  %-*s  %-*s  %-*s  %-*s${C_RESET}\n" \
    "${w_num}" "#" "${w_title}" "Title" "${w_dur}" "Duration" \
    "${w_files}" "Files" "${w_meta}" "Meta" "${w_cover}" "Cover"
  # bottom rule (1 line) — no appended text, must not exceed terminal width
  printf "   ${C_DIM}%s${C_RESET}\n" "${rule}"
  # slot lines: 2 per slot
  local s
  for (( s=1; s<=slot_count; s++ )); do
    printf "   ${C_DIM}[%d]  waiting...${C_RESET}\n" "${s}"     # identity line
    printf "        ${C_DIM}·  ...${C_RESET}\n"                  # stage line
  done
  # footer (1 line)
  printf "   ${C_DIM}0 active · %d queued · ✓ 0 of %d · 0m 00s${C_RESET}\n" \
    "${books_total}" "${books_total}"
}

#######################################
# Worker — runs process_books in a subshell, writes result file
#######################################
run_worker() {
  # This runs inside a backgrounded subshell ( run_worker ... ) & which
  # inherits the top-level `trap cleanup_on_exit EXIT ...`. Without clearing
  # it here, this worker's own normal exit re-fires cleanup_on_exit — which
  # does `rm -rf "${TEMP_DIR}"` — out from under every other still-running
  # worker and the main dispatcher. Only the main process should ever run it.
  trap - EXIT ERR INT TERM
  local slot="$1" path="$2"
  export PARALLEL_SLOT="${slot}"
  rm -f "${TEMP_DIR}/slot_${slot}."{stage,progress,result,line1} 2>/dev/null || true
  echo "" > "${TEMP_DIR}/slot_${slot}.line1"

  if process_books "${path}"; then
    echo "ok" > "${TEMP_DIR}/slot_${slot}.result" 2>/dev/null || true
  else
    echo "fail" > "${TEMP_DIR}/slot_${slot}.result" 2>/dev/null || true
  fi
}

#######################################
# Dispatcher — single-job and parallel share this loop
#######################################
run_dispatcher() {
  local all_paths=("$@")
  local total_books="${#all_paths[@]}"
  local max_slots="${JOBS}"
  # No point reserving more slots than there is work — avoids permanently
  # idle "waiting..." rows cluttering the dashboard.
  [[ "${max_slots}" -gt "${total_books}" ]] && max_slots="${total_books}"
  local cpu_count
  cpu_count=$(sysctl -n hw.logicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)

  # Initialise slot state files
  local s
  for (( s=1; s<=max_slots; s++ )); do
    echo "1" > "${TEMP_DIR}/slot_${s}.free"
    echo ""  > "${TEMP_DIR}/slot_${s}.pid"
    echo ""  > "${TEMP_DIR}/slot_${s}.line1"
  done

  init_dashboard "${max_slots}" "${total_books}"

  local books_ok=0 books_fail=0 book_idx=0 queued="${total_books}"
  local active_slots=0

  while true; do
    local elapsed_s=$(( $(date +%s) - RUN_START_TIME ))
    local elapsed_str; elapsed_str=$(format_mmss "${elapsed_s}")

    # ── Check for completed slots ─────────────────────────────────────────
    for (( s=1; s<=max_slots; s++ )); do
      local is_free; is_free=$(cat "${TEMP_DIR}/slot_${s}.free" 2>/dev/null || echo 1)
      [[ "${is_free}" == "1" ]] && continue
      local result_file="${TEMP_DIR}/slot_${s}.result"
      if [[ -f "${result_file}" ]]; then
        local result; result=$(cat "${result_file}")
        local slot_pid; slot_pid=$(cat "${TEMP_DIR}/slot_${s}.pid" 2>/dev/null || echo "")
        rm -f "${result_file}" "${TEMP_DIR}/slot_${s}.progress" 2>/dev/null || true

        # Per-book elapsed, not the whole run's — books run concurrently, so
        # "time since RUN_START_TIME" makes a book that just happened to
        # finish late in a long run look like it took the whole run's length.
        local slot_start; slot_start=$(cat "${TEMP_DIR}/slot_${s}.start" 2>/dev/null || echo "")
        local book_elapsed_str
        if [[ -n "${slot_start}" ]]; then
          book_elapsed_str=$(format_mmss $(( $(date +%s) - slot_start )))
        else
          book_elapsed_str="${elapsed_str}"
        fi

        if [[ "${result}" == "ok" ]]; then
          books_ok=$(( books_ok+1 )); BOOKS_OK=$(( BOOKS_OK+1 ))
          echo "done_ok|${book_elapsed_str}|0" > \
            "${TEMP_DIR}/slot_${s}.stage" 2>/dev/null || true
        else
          books_fail=$(( books_fail+1 )); BOOKS_FAIL=$(( BOOKS_FAIL+1 ))
          echo "done_fail||0" > \
            "${TEMP_DIR}/slot_${s}.stage" 2>/dev/null || true
        fi

        [[ -n "${slot_pid}" ]] && wait "${slot_pid}" 2>/dev/null || true
        echo "1" > "${TEMP_DIR}/slot_${s}.free"
        echo ""  > "${TEMP_DIR}/slot_${s}.pid"
        rm -f "${TEMP_DIR}/slot_${s}.start" 2>/dev/null || true
        active_slots=$(( active_slots-1 ))
      fi
    done

    # ── Fill free slots ───────────────────────────────────────────────────
    if [[ "${book_idx}" -lt "${total_books}" ]]; then
      for (( s=1; s<=max_slots; s++ )); do
        local is_free; is_free=$(cat "${TEMP_DIR}/slot_${s}.free" 2>/dev/null || echo 1)
        [[ "${is_free}" != "1" ]] && continue
        [[ "${book_idx}" -ge "${total_books}" ]] && break

        if [[ "${LOAD_LIMIT}" != "0" ]]; then
          local load_status; load_status=$(check_load "${cpu_count}")
          [[ "${load_status}" == "over" ]] && break
        fi

        local path="${all_paths[$book_idx]}"
        book_idx=$(( book_idx+1 ))
        queued=$(( queued-1 ))

        # Seed line1 with folder name until metadata is parsed
        local seed_title; seed_title=$(basename "${path}")
        echo "${seed_title}||||" > "${TEMP_DIR}/slot_${s}.line1"
        echo "0" > "${TEMP_DIR}/slot_${s}.free"
        date +%s > "${TEMP_DIR}/slot_${s}.start" 2>/dev/null || true
        active_slots=$(( active_slots+1 ))

        ( run_worker "${s}" "${path}" ) &
        echo "$!" > "${TEMP_DIR}/slot_${s}.pid"
      done
    fi

    # ── Redraw ────────────────────────────────────────────────────────────
    draw_dashboard "${max_slots}" \
      "${books_ok}" "${books_fail}" "${total_books}" \
      "${queued}" "${elapsed_str}"

    # ── Exit condition ────────────────────────────────────────────────────
    local all_free=true
    for (( s=1; s<=max_slots; s++ )); do
      local is_free; is_free=$(cat "${TEMP_DIR}/slot_${s}.free" 2>/dev/null || echo 1)
      [[ "${is_free}" != "1" ]] && { all_free=false; break; }
    done
    [[ "${all_free}" == true ]] && [[ "${book_idx}" -ge "${total_books}" ]] && break

    sleep 0.3
  done

  # Final redraw before cleanup
  local elapsed_s=$(( $(date +%s) - RUN_START_TIME ))
  local elapsed_str; elapsed_str=$(format_mmss "${elapsed_s}")
  draw_dashboard "${max_slots}" \
    "${books_ok}" "${books_fail}" "${total_books}" \
    "0" "${elapsed_str}"
  printf "\n"

  rm -f "${TEMP_DIR}"/slot_*.{free,pid,line1,stage,start} 2>/dev/null || true
}

#######################################
# Log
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

#######################################
# Cleanup trap
#######################################
CLEANUP_DONE=false
cleanup_on_exit() {
  local exit_code=$?
  [[ "${CLEANUP_DONE}" == true ]] && exit "${exit_code}"
  CLEANUP_DONE=true
  spinner_stop
  [[ "${INTERACTIVE}" == true ]] && printf "\r\e[K\n"
  true
  local child
  for child in $(jobs -p 2>/dev/null); do
    kill "${child}" 2>/dev/null || true
    wait "${child}" 2>/dev/null || true
  done
  if [[ "${exit_code}" -eq 130 ]]; then
    printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}%s${C_RESET}\n" \
      "${ICON_INFO}" "cleanup:" "interrupted by user"
  elif [[ "${exit_code}" -eq 2 ]]; then
    : # usage/argument error — already explained above, nothing more to say
  elif [[ "${exit_code}" -ne 0 ]]; then
    printf "   %b  ${C_BOLD}%-20s${C_RESET} %b%s%b\n" \
      "${ICON_FAIL}" "cleanup:" "${C_RED}" \
      "trap triggered (exit ${exit_code})" "${C_RESET}"
  fi
  rm -rf "${TEMP_DIR}" 2>/dev/null || true
  exit "${exit_code}"
}
trap cleanup_on_exit EXIT ERR INT TERM

#######################################
# Display help
#######################################
display_help() {
  cat <<EOF

   WTF Book Builder ${SCRIPT_VERSION}

   Syntax: ${FULL_FILENAME} [--embed-only|--combine-m4b|--scan] [--dry-run] [--verbose] [--jobs N] <path> [path2 ...]
           ${FULL_FILENAME} --benchmark [--max-jobs N] [--load-limit R] <path>

   Options:
     -h, --help       Display this help message
     --embed-only     Re-embed metadata from metadata.json into
                      existing M4B files (no audio re-encoding)
     --combine-m4b    Combine multiple M4B files in a folder into
                      one, using metadata.json for tags and chapters
     --dry-run        Preview what would be processed without
                      writing or deleting any files
     --scan           Survey a path and show what each mode would
                      find, without processing anything
     --verbose        Show full per-step output (default: dashboard)
     --jobs N         Process N books in parallel (default: 1)
     --benchmark      Test encode throughput at 1–N parallel jobs
     --max-jobs N     Override benchmark upper job limit
     --load-limit R   Throttle when load avg exceeds R × CPU count
                      (e.g. 0.8)

   --embed-only, --combine-m4b, and --scan cannot be combined.

   Requirements:
     ffmpeg · ffprobe · jq

   Exit codes:
     0    success
     2    usage or setup error (bad args, missing dependency)
     130  interrupted (Ctrl-C)
     *    unexpected failure — see the log

EOF
}

#######################################
# Dry run — one line per book, no ffmpeg
#######################################
dry_run_book() {
  local file_count=0
  [[ -s "${audio_file_list}" ]] && \
    file_count=$(wc -l < "${audio_file_list}" | tr -d ' ')

  local proj_str=""
  if [[ "${VERBOSE}" == true ]] && [[ -s "${audio_file_list}" ]]; then
    local proj_seconds
    proj_seconds=$(while IFS= read -r f; do
      ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "${f}" 2>/dev/null || echo 0
    done < "${audio_file_list}" | awk '{ s+=$1 } END { printf "%.0f",s }')
    DRY_RUN_TOTAL_SECONDS=$(( DRY_RUN_TOTAL_SECONDS + proj_seconds ))
    proj_str=$(awk "BEGIN {
      s=${proj_seconds}; h=int(s/3600); m=int((s%3600)/60)
      if(h>0) printf \"  ~%dh %02dm\",h,m
      else    printf \"  ~%dm\",m
    }")
  fi

  local ftype="file"; [[ "${file_count}" -ne 1 ]] && ftype="files"
  [[ "${MODE}" == "combine" ]] && ftype="m4b ${ftype}"

  local meta_str="" cover_str=""
  if [[ "${VERBOSE}" == true ]]; then
    [[ -f "${folder_path}/metadata.json" ]] && meta_str="  ✓meta" || meta_str="  !meta"
    if [[ -f "${folder_path}/cover.jpg" ]] || [[ -f "${folder_path}/folder.jpg" ]]; then
      cover_str="  ✓cover"
    else
      cover_str="  ✗cover"
    fi
  fi

  DRY_RUN_INDEX=$(( DRY_RUN_INDEX+1 ))
  BOOKS_OK=$(( BOOKS_OK+1 ))
  local short_name="${book_name:0:36}"
  [[ "${#book_name}" -gt 36 ]] && short_name="${book_name:0:35}…"
  printf "   %b  [%2d]  %-38s  %s%s%s%s\n" \
    "${ICON_INFO}" "${DRY_RUN_INDEX}" "${short_name}" \
    "${file_count} ${ftype}" "${proj_str}" "${meta_str}" "${cover_str}"
  log I "dryRun: [${DRY_RUN_INDEX}] ${book_name}: ${file_count} ${ftype}${proj_str}"
}

#######################################
# Dependency check
#######################################
check_dependency() {
  local dep_missing=()
  for dep in "${DEPENDENCY_LIST[@]}"; do
    if ! command -v "${dep}" >/dev/null 2>&1; then
      dep_missing+=("${dep}")
      log E "Missing dependency: ${dep}"
    fi
  done
  if [[ ${#dep_missing[@]} -gt 0 ]]; then
    printf "\n   Missing dependencies: %s\n   Install them and re-run.\n\n" \
      "${dep_missing[*]}"
    return 1
  fi
}

#######################################
# Audio helpers
#######################################
get_audio_tag() {
  ffprobe -v quiet -show_entries "format_tags=${1}" \
    -of default=noprint_wrappers=1:nokey=1 "${2}" 2>/dev/null || echo ""
}

get_duration() {
  ffprobe -v quiet -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "${1}" 2>/dev/null || echo "0"
}

convert_time() {
  awk -v secs="$1" 'BEGIN {
    h=int(secs/3600); m=int((secs-(h*3600))/60); s=secs%60
    printf "%02dh:%02dm:%02.0fs",h,m,s
  }'
}

#######################################
# ffmpeg runner
# In verbose mode: shows progress bar on terminal
# In dashboard mode: writes progress to slot file
#######################################
ffmpeg_run() {
  local label="$1" log_label="$2" total_seconds="${3:-0}"
  shift 3

  local tmp_log; tmp_log=$(mktemp)
  local tmp_progress; tmp_progress=$(mktemp)
  local ffmpeg_exit=0

  if [[ -n "${PARALLEL_SLOT}" ]]; then
    # Dashboard worker — write stage and progress to slot files
    slot_set_stage "${label}" "" "${total_seconds}"
    ffmpeg -progress "${TEMP_DIR}/slot_${PARALLEL_SLOT}.progress" \
      -nostats "$@" 2>"${tmp_log}" </dev/null &
    local ffmpeg_pid=$!
    wait "${ffmpeg_pid}" || ffmpeg_exit=$?

  elif [[ "${VERBOSE}" == true ]] || [[ "${INTERACTIVE}" == false ]]; then
    # Verbose / non-interactive — scrolling progress bar
    ffmpeg -progress "${tmp_progress}" -nostats "$@" \
      2>"${tmp_log}" </dev/null &
    local ffmpeg_pid=$!
    local frame_idx=0
    local start_ts; start_ts=$(date +%s)

    while kill -0 "${ffmpeg_pid}" 2>/dev/null; do
      local out_time_us total_size speed
      IFS='|' read -r out_time_us total_size speed < <(awk -F= '
        $1=="out_time_us" { o=$2 }
        $1=="total_size"  { s=$2 }
        $1=="speed"       { p=$2 }
        END {
          gsub(/[^0-9]/, "", o); gsub(/[^0-9]/, "", s); gsub(/ /, "", p)
          if (p ~ /^N/) p=""
          print o "|" s "|" p
        }' "${tmp_progress}" 2>/dev/null) || true

      local elapsed_s=$(( $(date +%s) - start_ts ))
      local elapsed_str; elapsed_str=$(format_mmss "${elapsed_s}")

      if [[ "${total_seconds}" -gt 0 ]] && [[ -n "${out_time_us}" ]] \
          && [[ "${out_time_us}" -gt 0 ]] 2>/dev/null; then
        local pct
        pct=$(awk "BEGIN { p=int(${out_time_us}/1000000/${total_seconds}*100); \
          if(p>100)p=100; print p }")
        local filled=$(( pct*28/100 ))
        local bar="" empty="" i
        for ((i=0;i<filled;i++));  do bar+="█"; done
        for ((i=filled;i<28;i++)); do empty+="░"; done
        local size_mb=""
        [[ -n "${total_size}" ]] && \
          size_mb=$(awk "BEGIN{printf \"%.0fMB\",${total_size}/1048576}" 2>/dev/null||true)
        local eta_str=""
        if [[ -n "${speed}" ]]; then
          eta_str=$(awk "BEGIN {
            done_s=${out_time_us}/1000000; remain=${total_seconds}-done_s
            spd=\"${speed}\"; gsub(/x/,\"\",spd)
            if(spd>0&&remain>0){
              eta=remain/spd; m=int(eta/60); s=int(eta%60)
              printf \" ETA %dm%02ds\",m,s
            }
          }" 2>/dev/null||true)
        fi
        printf "\r   ${C_CYAN}%s${C_RESET}  ${C_BOLD}%-12s${C_RESET} [${C_GREEN}%s${C_DIM}%s${C_RESET}] %3d%%  ${C_DIM}%s %s%s${C_RESET}     " \
          "${SPINNER_FRAMES[frame_idx]}" "${label}" "${bar}" "${empty}" \
          "${pct}" "${size_mb}" "${speed}" "${eta_str}"
      else
        printf "\r   ${C_CYAN}%s${C_RESET}  ${C_BOLD}%-20s${C_RESET} ${C_DIM}%s elapsed${C_RESET}     " \
          "${SPINNER_FRAMES[frame_idx]}" "${label}" "${elapsed_str}"
      fi
      frame_idx=$(( (frame_idx+1) % ${#SPINNER_FRAMES[@]} ))
      sleep 0.2
    done
    wait "${ffmpeg_pid}" || ffmpeg_exit=$?
    printf "\r\e[K"
  fi

  # Only keep ffmpeg's raw output when it actually failed — on success the
  # caller already logs a clean one-line summary, so dumping the full
  # ffmpeg banner/stream-mapping/progress noise every time just bloats the
  # log with nothing a passing run needs.
  if [[ "${ffmpeg_exit}" -ne 0 ]]; then
    log E "ffmpeg (${log_label}) exited ${ffmpeg_exit}:"
    cat "${tmp_log}" >> "${LOG_FILENAME}" 2>/dev/null || true
  fi
  rm -f "${tmp_log}" "${tmp_progress}"
  return "${ffmpeg_exit}"
}

#######################################
# Build file list
#######################################
build_file_list() {
  slot_set_stage "scanning" "" "0"
  if [[ ! -d "${folder_path}" ]]; then
    log E "audioFileList: directory not found: ${folder_path}"
    return 1
  fi

  if [[ "${MODE}" == "combine" ]] || [[ "${MODE}" == "embed" ]]; then
    find "${folder_path}" -maxdepth 1 -type f -name "*.m4b" ! -name '._*' -print0 \
      | sort -zV | tr '\0' '\n' > "${audio_file_list}"
  else
    # -V = natural/version sort, so unpadded numbers order correctly
    # (Chapter 2 before Chapter 10); plain lexical sort gives 1, 10, 2.
    { find "${folder_path}" -maxdepth 1 -type f -name "*.mp3" ! -name '._*' -print0
      find "${folder_path}" -maxdepth 1 -type f -name "*.m4a" ! -name '._*' -print0
    } | sort -zV | tr '\0' '\n' > "${audio_file_list}"
  fi

  # A filename containing a literal embedded newline byte (rare, but real —
  # seen from corrupted metadata imports) breaks this newline-delimited file
  # list: it silently splits into two bogus "files", each a nonexistent
  # path. Catch that here with a clear error instead of feeding a garbage
  # concat list to ffmpeg.
  if [[ -s "${audio_file_list}" ]]; then
    local check_line
    while IFS= read -r check_line; do
      if [[ ! -f "${check_line}" ]]; then
        log E "audioFileList: a filename in ${folder_path} appears to contain an embedded newline (splits into nonexistent path: ${check_line})"
        slot_set_stage "done_fail" "bad filename (embedded newline)" "0"
        return 1
      fi
    done < "${audio_file_list}"
  fi

  # Use ffmpeg's own concat-list quoting (wrap in '...', escape a literal
  # ' as '\''), not bash's %q — %q quotes for re-parsing by the shell, a
  # different (and on some bash builds, buggy for multi-byte UTF-8 like a
  # curly apostrophe) convention that ffmpeg's parser never asked for.
  local sq="'"
  while IFS= read -r line; do
    printf "file '%s'\n" "${line//${sq}/${sq}\\${sq}${sq}}"
  done < "${audio_file_list}" > "${ffmpeg_file_list}"

  if [[ -s "${ffmpeg_file_list}" ]]; then
    local file_count
    file_count=$(wc -l < "${audio_file_list}" | tr -d ' ')
    log IC "audioFileList: ${audio_file_list} (${file_count} files)"

    slot_set_line1_field 3 "${file_count}"

    if [[ "${VERBOSE}" == true ]]; then
      local ftype="file(s)"
      [[ "${MODE}" == "combine" || "${MODE}" == "embed" ]] && ftype="m4b file(s)"
      msg_ok "file list" "${file_count} ${ftype} found"
    fi
  else
    local err_type="MP3 or M4A"
    [[ "${MODE}" == "combine" || "${MODE}" == "embed" ]] && err_type="M4B"
    log E "audioFileList: no ${err_type} files found"
    [[ "${VERBOSE}" == true ]] && msg_fail "file list" "no ${err_type} files found"
    slot_set_stage "done_fail" "no audio files" "0"
    return 1
  fi
}

#######################################
# Cover check — updates slot line1 field 5
#######################################
check_for_cover() {
  cover_filename=""
  local cover_token="x"  # x=none, ok=found

  if [[ -f "${folder_path}/cover.jpg" ]]; then
    cover_filename="${folder_path}/cover.jpg"
    cover_token="ok"
    log IF "Cover: ${cover_filename}"
    [[ "${VERBOSE}" == true ]] && msg_ok "cover" "cover.jpg"
  elif [[ -f "${folder_path}/folder.jpg" ]]; then
    cover_filename="${folder_path}/folder.jpg"
    cover_token="ok"
    log IF "Cover: ${cover_filename}"
    [[ "${VERBOSE}" == true ]] && msg_ok "cover" "folder.jpg"
  else
    log ENF "Cover: not found in ${folder_path}"
    [[ "${VERBOSE}" == true ]] && msg_warn "cover" "not found — continuing without"
  fi

  slot_set_line1_field 5 "${cover_token}"
}

#######################################
# Metadata helpers
#######################################
create_metadata_from_files() {
  local first_audio; first_audio=$(head -n1 "${audio_file_list}")
  if [[ ! -f "${first_audio}" ]]; then
    log E "Metadata: could not read first audio file"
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

create_chapters_from_files() {
  local previous_seconds=0 file_duration_total=0.0
  local chapter_count=0
  local chapter_line file_duration end_time chapter_title

  while IFS= read -r chapter_line; do
    chapter_count=$(( chapter_count+1 ))
    file_duration=$(get_duration "${chapter_line}")
    file_duration_total=$(awk "BEGIN{printf \"%.6f\",${file_duration_total}+${file_duration}}")
    end_time=$(awk "BEGIN{printf \"%.6f\",${previous_seconds}+${file_duration}}")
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
  log IC "createChapters: ${chapter_count} chapters"
  echo "${chapter_count}"
}

create_metadata() {
  local metadata_json chapter_count=0
  metadata_json="${folder_path}/metadata.json"
  echo ";FFMETADATA1" > "${meta_file}"

  local meta_token="warn"  # warn=fallback ok=json

  if [[ -f "${metadata_json}" ]]; then
    slot_set_stage "metadata" "" "0"
    album=$(jq -r '.title'          "${metadata_json}")
    subtitle=$(jq -r '.subtitle'    "${metadata_json}")
    artist=$(jq -r '.authors   | join("; ")' "${metadata_json}")
    composer=$(jq -r '.narrators | join("; ")' "${metadata_json}")
    genre="Audiobook"
    date=$(jq -r '.publishedYear'   "${metadata_json}")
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
    local chapter_start chapter_end chapter_title
    while IFS=$'\t' read -r chapter_start chapter_end chapter_title; do
      chapter_count=$(( chapter_count+1 ))
      cat >> "${meta_file}" <<-EOF
[CHAPTER]
TIMEBASE=1/1
START=${chapter_start}
END=${chapter_end}
title=${chapter_title}
EOF
    done < <(jq -r '.chapters[]|"\(.start)\t\(.end)\t\(.title)"' "${metadata_json}")

    meta_token="ok"
    log IF "parseABSmetadata: ${metadata_json} (${chapter_count} chapters)"
    [[ "${VERBOSE}" == true ]] && \
      msg_ok "metadata" "metadata.json  ·  ${chapter_count} chapter(s)"
  else
    log ENF "parseABSmetadata: ${metadata_json}"
    [[ "${VERBOSE}" == true ]] && \
      msg_warn "metadata" "no metadata.json — reading from audio tags"
    create_metadata_from_files || { slot_set_stage "done_fail" "metadata read failed" "0"; return 1; }
    chapter_count=$(create_chapters_from_files)
    [[ "${VERBOSE}" == true ]] && \
      msg_ok "chapters" "${chapter_count} chapter(s) from file durations"
  fi

  # Update title and meta indicator in line1
  slot_set_line1_field 1 "${artist:+${artist} - }${album}"
  slot_set_line1_field 4 "${meta_token}"
}

#######################################
# Combine audio
#######################################
combine_audio_files() {
  local line_count; line_count=$(wc -l < "${audio_file_list}" | tr -d ' ')

  local total_seconds projected
  total_seconds=$(while IFS= read -r f; do
    ffprobe -v error -show_entries format=duration \
      -of default=noprint_wrappers=1:nokey=1 "${f}" 2>/dev/null || echo 0
  done < "${audio_file_list}" | awk '{ s+=$1 } END { printf "%.0f",s }')

  local proj_h=$(( total_seconds/3600 )) proj_m=$(( (total_seconds%3600)/60 )) proj_s=$(( total_seconds%60 ))
  if (( proj_h > 0 )); then printf -v projected "%dh %02dm" "${proj_h}" "${proj_m}"
  else                      printf -v projected "%dm %02ds" "${proj_m}" "${proj_s}"
  fi

  # Update line1 duration field
  slot_set_line1_field 2 "${projected}"

  log I "audioCombine: ${line_count} files, projected ${projected}"
  [[ "${VERBOSE}" == true ]] && \
    msg_info "audio" "${line_count} file(s)  ·  ~${projected}"

  local label="combining"
  [[ "${line_count}" -eq 1 ]] && label="converting"

  if [[ "${line_count}" -gt 1 ]]; then
    if ffmpeg_run "${label}" "audioCombine" "${total_seconds}" \
        -hide_banner -y \
        -f concat -safe 0 -i "${ffmpeg_file_list}" \
        -c:a aac -b:a 64k -vn "${audio_combine}"; then
      local duration
      duration=$(ffprobe -v quiet -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 -sexagesimal "${audio_combine}")
      log IC "audioCombine: ${audio_combine} (${duration})"
      [[ "${VERBOSE}" == true ]] && \
        msg_ok "combining" "$(basename "${audio_combine}")  ·  ${duration}"
    else
      log E "audioCombine: ${audio_combine}"
      slot_set_stage "done_fail" "combine failed" "0"
      return 1
    fi
  else
    local single_file; single_file=$(head -n1 "${audio_file_list}")
    if [[ "${single_file}" == *.m4a ]]; then
      cp "${single_file}" "${audio_combine}"
      log IC "audioCombine: single m4a copied"
      [[ "${VERBOSE}" == true ]] && msg_ok "audio" "single m4a — copied directly"
    else
      if ffmpeg_run "${label}" "audioCombine" "${total_seconds}" \
          -hide_banner -y \
          -i "${single_file}" -c:a aac -b:a 64k -vn "${audio_combine}"; then
        local duration
        duration=$(ffprobe -v quiet -show_entries format=duration \
          -of default=noprint_wrappers=1:nokey=1 -sexagesimal "${audio_combine}")
        log IC "audioCombine: ${audio_combine} (${duration})"
        [[ "${VERBOSE}" == true ]] && \
          msg_ok "converting" "$(basename "${audio_combine}")  ·  ${duration}"
      else
        slot_set_stage "done_fail" "convert failed" "0"
        return 1
      fi
    fi
  fi
  return 0
}

#######################################
# Mux to m4b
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

  local mux_ok=false
  slot_set_stage "muxing" "" "0"

  if [[ -n "${cover_filename}" ]]; then
    if ffmpeg_run "muxing" "addMetadata" 0 \
        -y \
        -i "${audio_combine}" -i "${meta_file}" -i "${cover_filename}" \
        -map 0:a -map_metadata 1 -map 2:v \
        -disposition:v:0 attached_pic \
        -c copy -movflags +faststart "${m4b_filename}"; then
      mux_ok=true
    fi
  else
    if ffmpeg_run "muxing" "addMetadata" 0 \
        -y \
        -i "${audio_combine}" -i "${meta_file}" \
        -map_metadata 1 -c copy -movflags +faststart "${m4b_filename}"; then
      mux_ok=true
    fi
  fi

  if [[ "${mux_ok}" == true ]]; then
    log IC "addMetadata: ${m4b_filename}"
    [[ "${VERBOSE}" == true ]] && \
      msg_ok "muxing" "$(basename "${m4b_filename}")"
  else
    log E "addMetadata: ${m4b_filename}"
    slot_set_stage "done_fail" "mux failed" "0"
    return 1
  fi
  return 0
}

#######################################
# Copy m4b to source folder
#######################################
copy_m4b() {
  if [[ ! -f "${m4b_filename}" ]]; then
    log E "copyM4B: not found: ${m4b_filename}"
    return 1
  fi
  slot_set_stage "copying" "" "0"
  if cp "${m4b_filename}" "${folder_path}/"; then
    log IC "Copied: ${folder_path}/$(basename "${m4b_filename}")"
    [[ "${VERBOSE}" == true ]] && \
      msg_ok "copy" "$(basename "${m4b_filename}") → $(basename "${folder_path}")"
  else
    log E "copyM4B: cp failed"
    slot_set_stage "done_fail" "copy failed" "0"
    return 1
  fi
  return 0
}

#######################################
# Cleanup functions
#######################################
clean_up() {
  slot_set_stage "cleanup" "" "0"
  local ok=true

  # Remove whatever source audio files were actually found (mp3 and/or m4a),
  # rather than assuming a specific extension. Must happen before book_temp_dir
  # is removed below, since audio_file_list lives inside it.
  if [[ -s "${audio_file_list}" ]]; then
    while IFS= read -r src; do
      rm -f "${src}" 2>/dev/null \
        || { ok=false; log ENF "Cleanup: could not remove ${src}"; }
      log I "Cleanup: removed source ${src}"
    done < "${audio_file_list}"
  fi

  rm -rf "${book_temp_dir}" 2>/dev/null || { ok=false; log ENF "Cleanup: ${book_temp_dir}"; }

  find "${folder_path}" -maxdepth 1 -type f \
    \( -name '*.sfv' -o -name '*.nfo' \) \
    -exec rm -f {} \; 2>/dev/null \
    || { ok=false; log ENF "Cleanup: sidecar files"; }

  # Sweep leftover cover art variants — anything image-shaped that isn't the
  # cover.jpg actually used for embedding (folder.jpg, back-cover.png, etc).
  find "${folder_path}" -maxdepth 1 -type f \
    \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.webp' \) \
    ! -iname 'cover.jpg' \
    -exec rm -f {} \; 2>/dev/null \
    || { ok=false; log ENF "Cleanup: leftover images"; }

  if [[ "${ok}" == true ]]; then
    log I "Cleanup: complete"
    [[ "${VERBOSE}" == true ]] && msg_ok "cleanup" "done"
  else
    log I "Cleanup: some files not removed"
    [[ "${VERBOSE}" == true ]] && msg_warn "cleanup" "some files could not be removed"
  fi
  return 0
}

clean_up_embed() {
  slot_set_stage "cleanup" "" "0"
  local original_m4b="${1}"
  local new_m4b; new_m4b="${folder_path}/$(basename "${m4b_filename}")"
  local ok=true
  rm -rf "${book_temp_dir}" 2>/dev/null || { ok=false; log ENF "Cleanup: ${book_temp_dir}"; }
  if [[ -f "${original_m4b}" ]] && [[ "${original_m4b}" != "${new_m4b}" ]]; then
    rm -f "${original_m4b}" 2>/dev/null \
      || { ok=false; log ENF "Cleanup: could not remove ${original_m4b}"; }
    log I "Cleanup: removed original ${original_m4b}"
  fi
  if [[ "${ok}" == true ]]; then
    log I "Cleanup: complete"
    [[ "${VERBOSE}" == true ]] && msg_ok "cleanup" "done"
  else
    [[ "${VERBOSE}" == true ]] && msg_warn "cleanup" "some files could not be removed"
  fi
  return 0
}

clean_up_combine() {
  slot_set_stage "cleanup" "" "0"
  local new_m4b; new_m4b="${folder_path}/$(basename "${m4b_filename}")"
  local ok=true
  while IFS= read -r src; do
    [[ "${src}" == "${new_m4b}" ]] && continue
    rm -f "${src}" 2>/dev/null \
      || { ok=false; log ENF "Cleanup: could not remove ${src}"; }
    log I "Cleanup: removed source ${src}"
  done < "${audio_file_list}"
  rm -rf "${book_temp_dir}" 2>/dev/null || { ok=false; log ENF "Cleanup: ${book_temp_dir}"; }
  if [[ "${ok}" == true ]]; then
    log I "Cleanup: complete"
    [[ "${VERBOSE}" == true ]] && msg_ok "cleanup" "done"
  else
    [[ "${VERBOSE}" == true ]] && msg_warn "cleanup" "some files could not be removed"
  fi
  return 0
}

#######################################
# embed-only helpers
#######################################
find_existing_m4b() {
  local found
  found=$(find "${folder_path}" -maxdepth 1 -type f -name "*.m4b" ! -name '._*' | head -1)
  if [[ -z "${found}" ]]; then
    log E "embedOnly: no .m4b found in ${folder_path}"
    [[ "${VERBOSE}" == true ]] && msg_fail "source m4b" "no .m4b file found"
    slot_set_stage "done_fail" "no .m4b found" "0"
    return 1
  fi
  audio_combine="${found}"
  log IF "embedOnly: source ${found}"
  [[ "${VERBOSE}" == true ]] && msg_ok "source m4b" "$(basename "${found}")"
  return 0
}

#######################################
# Process a single book directory
#######################################
process_books() {
  local book_start_ts; book_start_ts=$(date +%s)
  folder_path="${1}"
  book_name=$(basename "${folder_path}")
  book_name="${book_name//[\"\']/}"
  # Hash the full path (not just basename) so two differently-located
  # folders that happen to share a name (e.g. "Book 1" under two series)
  # never collide on the same temp dir / slot files.
  local path_hash; path_hash=$(printf '%s' "${folder_path}" | cksum | cut -d' ' -f1)
  book_temp_dir="${TEMP_DIR}/${book_name}-${path_hash}"
  audio_file_list="${book_temp_dir}/${book_name}.files.txt"
  ffmpeg_file_list="${book_temp_dir}/${book_name}.ffmpeg.txt"
  meta_file="${book_temp_dir}/${book_name}.meta"
  audio_combine="${book_temp_dir}/${book_name}.combine.m4a"
  m4b_filename="" album="" artist="" cover_filename=""

  mkdir -p "${book_temp_dir}"

  # Verbose mode: print book header
  if [[ "${VERBOSE}" == true ]]; then
    printf "\n   ${C_DIM}── %s${C_RESET}\n" "${book_name}"
    printf "   ${C_CYAN}${C_BOLD}%s${C_RESET}\n\n" "${book_name}"
  fi

  if [[ "${DRY_RUN}" == true ]]; then
    build_file_list || return 1
    dry_run_book
    return 0
  fi

  local book_ok=true

  if [[ "${MODE}" == "embed" ]]; then
    find_existing_m4b  || { book_ok=false; }
    if [[ "${book_ok}" == true ]]; then
      local original_m4b="${audio_combine}"
      check_for_cover
      create_metadata    || { book_ok=false; }
    fi
    if [[ "${book_ok}" == true ]]; then
      add_metadata && copy_m4b || book_ok=false
      [[ "${book_ok}" == true ]] && clean_up_embed "${original_m4b}"
    fi
  elif [[ "${MODE}" == "combine" ]]; then
    build_file_list     || { book_ok=false; }
    if [[ "${book_ok}" == true ]]; then
      check_for_cover
      create_metadata     || { book_ok=false; }
    fi
    if [[ "${book_ok}" == true ]]; then
      combine_audio_files && add_metadata && copy_m4b || book_ok=false
      [[ "${book_ok}" == true ]] && clean_up_combine
    fi
  else
    build_file_list     || { book_ok=false; }
    if [[ "${book_ok}" == true ]]; then
      check_for_cover
      create_metadata     || { book_ok=false; }
    fi
    if [[ "${book_ok}" == true ]]; then
      combine_audio_files && add_metadata && copy_m4b || book_ok=false
      [[ "${book_ok}" == true ]] && clean_up
    fi
  fi

  if [[ "${book_ok}" == false ]]; then
    log E "process_books: failed for ${folder_path}"
    echo "${book_name}|${LAST_FAIL_REASON:-unknown error}" \
      >> "${TEMP_DIR}/failures.list" 2>/dev/null || true
    return 1
  fi

  # Mark slot done_ok with this book's own elapsed time (not the whole
  # run's — books can run concurrently, so "time since RUN_START_TIME"
  # makes a book that just happened to finish late in a long run look
  # like it took the whole run's length).
  local elapsed_s=$(( $(date +%s) - book_start_ts ))
  local elapsed_str; elapsed_str=$(format_mmss "${elapsed_s}")
  slot_set_stage "done_ok" "${elapsed_str}" "0"
  log I "completed: ${folder_path} in ${elapsed_str}"

  if [[ "${VERBOSE}" == true ]]; then
    printf "   %b  ${C_BOLD}%-20s${C_RESET} %b%s%b\n" \
      "${ICON_OK}" "completed:" "${C_GREEN}" "${elapsed_str}" "${C_RESET}"
  fi
}

#######################################
# Classify directory
#######################################
classify_dir() {
  local dir="$1"
  local has_mp3_m4a=false has_m4b=false has_json=false m4b_count=0
  (ls "${dir}"/*.mp3 >/dev/null 2>&1 || ls "${dir}"/*.m4a >/dev/null 2>&1) \
    && has_mp3_m4a=true
  ls "${dir}"/*.m4b >/dev/null 2>&1 && has_m4b=true
  [[ -f "${dir}/metadata.json" ]] && has_json=true
  [[ "${has_m4b}" == true ]] && \
    m4b_count=$(find "${dir}" -maxdepth 1 -name "*.m4b" ! -name '._*' | wc -l | tr -d ' ')
  if [[ "${has_mp3_m4a}" == true ]] && [[ "${has_m4b}" == true ]]; then
    # Leftover source audio alongside an existing .m4b — could be a stale
    # partial conversion, or (as seen in practice) a misfiled/wrong .m4b
    # sitting next to the real, still-unconverted source. Don't guess;
    # flag it for a human to look at instead of silently re-tagging or
    # combining whatever .m4b happens to be there.
    echo "mixed"
  elif [[ "${has_mp3_m4a}" == true ]] && [[ "${has_m4b}" == false ]]; then
    echo "convert"
  elif [[ "${has_m4b}" == true ]] && [[ "${has_json}" == true ]] && [[ "${m4b_count}" -eq 1 ]]; then
    echo "embed"
  elif [[ "${has_m4b}" == true ]] && [[ "${has_json}" == true ]] && [[ "${m4b_count}" -ge 2 ]]; then
    echo "combine"
  elif [[ "${has_m4b}" == true ]] && [[ "${has_json}" == false ]]; then
    echo "no_json"
  else
    echo "no_audio"
  fi
}

#######################################
# print_scan_category — one line + optional verbose path listing for scan_path
#######################################
print_scan_category() {
  local icon="$1" label="$2" colour="$3" count="$4" desc="$5" input_path="$6"
  shift 6; local paths=("$@")
  printf "   %b  ${C_BOLD}%-24s${C_RESET} %b%-3s%b  %s\n" \
    "${icon}" "${label}" "${colour}" "${count}" "${C_RESET}" "${desc}"
  if [[ "${VERBOSE}" == true ]] && [[ "${#paths[@]}" -gt 0 ]]; then
    while IFS= read -r p; do
      printf "   ${C_DIM}       %s${C_RESET}\n" "${p#"${input_path}"/}"
    done < <(printf "%s\n" "${paths[@]}" | sort)
  fi
}

#######################################
# Scan mode
#######################################
scan_path() {
  local raw_path="$1"
  local input_path; input_path=$(cd "${raw_path}" && pwd)
  section "scanning  ${input_path}"

  local n_convert=0 n_embed=0 n_combine=0 n_mixed=0 n_no_json=0 n_no_audio=0
  local dirs_convert=() dirs_embed=() dirs_combine=() dirs_mixed=() dirs_no_json=() dirs_no_audio=()

  spinner_start "scanning directories"
  while IFS= read -r dir; do
    local category; category=$(classify_dir "${dir}")
    case "${category}" in
      convert)  n_convert=$(( n_convert+1 ));  dirs_convert+=("${dir}") ;;
      embed)    n_embed=$(( n_embed+1 ));       dirs_embed+=("${dir}") ;;
      combine)  n_combine=$(( n_combine+1 ));   dirs_combine+=("${dir}") ;;
      mixed)    n_mixed=$(( n_mixed+1 ));       dirs_mixed+=("${dir}") ;;
      no_json)  n_no_json=$(( n_no_json+1 ));  dirs_no_json+=("${dir}") ;;
      no_audio) n_no_audio=$(( n_no_audio+1 )); dirs_no_audio+=("${dir}") ;;
    esac
  done < <(find "${input_path}" -type d)
  spinner_stop

  local n_total=$(( n_convert+n_embed+n_combine ))

  [[ "${n_convert}"  -gt 0 ]] && print_scan_category "${ICON_INFO}" "convert-needed:" \
    "${C_GREEN}"  "${n_convert}"  "mp3/m4a present, no .m4b yet"    "${input_path}" "${dirs_convert[@]}"
  [[ "${n_embed}"    -gt 0 ]] && print_scan_category "${ICON_INFO}" "embed-ready:" \
    "${C_GREEN}"  "${n_embed}"    "single .m4b + metadata.json"      "${input_path}" "${dirs_embed[@]}"
  [[ "${n_combine}"  -gt 0 ]] && print_scan_category "${ICON_INFO}" "combine-needed:" \
    "${C_AMBER}"  "${n_combine}"  "2+ .m4b files + metadata.json"   "${input_path}" "${dirs_combine[@]}"
  [[ "${n_mixed}"    -gt 0 ]] && print_scan_category "${ICON_WARN}" "mixed — needs review:" \
    "${C_RED}"    "${n_mixed}"    "both mp3/m4a AND .m4b present — skipped by every mode" "${input_path}" "${dirs_mixed[@]}"
  [[ "${n_no_json}"  -gt 0 ]] && print_scan_category "${ICON_WARN}" "missing metadata.json:" \
    "${C_AMBER}"  "${n_no_json}"  ".m4b present but no metadata.json" "${input_path}" "${dirs_no_json[@]}"
  [[ "${n_no_audio}" -gt 0 ]] && print_scan_category "${ICON_INFO}" "no audio files:" \
    "${C_DIM}"    "${n_no_audio}" "empty or series/parent folder"    "${input_path}" "${dirs_no_audio[@]}"

  printf "\n   ${C_DIM}── total: %d book(s) across all modes %s${C_RESET}\n" \
    "${n_total}" "$(hr 20)"
  BOOKS_OK=$(( BOOKS_OK+n_total ))
  log B "scan: convert=${n_convert} embed=${n_embed} combine=${n_combine} mixed=${n_mixed} \
no_json=${n_no_json} no_audio=${n_no_audio} path=${input_path}"
}

#######################################
# Process one input path (scan + dispatch)
#######################################
process_input_path() {
  local raw_path="$1"
  local input_path; input_path=$(cd "${raw_path}" && pwd)
  local clean_dirs_file="${TEMP_DIR}/cleanDirs-$$.txt"
  mkdir -p "${TEMP_DIR}"

  section "scanning  ${input_path}"
  spinner_start "scanning directories"
  local category
  while IFS= read -r dir; do
    category=$(classify_dir "${dir}")
    [[ "${category}" == "${MODE}" ]] && echo "${dir}"
  done < <(find "${input_path}" -type d) > "${clean_dirs_file}"

  local total_books; total_books=$(wc -l < "${clean_dirs_file}" | tr -d ' ')

  if [[ "${total_books}" -eq 0 ]]; then
    spinner_stop
    local nothing_msg
    case "${MODE}" in
      embed)   nothing_msg="no directories with a single .m4b + metadata.json" ;;
      combine) nothing_msg="no directories with 2+ .m4b files + metadata.json" ;;
      *)       nothing_msg="no unprocessed directories" ;;
    esac
    msg_info "found" "${nothing_msg} in ${input_path}"
    rm -f "${clean_dirs_file}"
    return
  fi
  msg_ok "found" "${total_books} book director$([ "${total_books}" -eq 1 ] && echo y || echo ies)"
  log I "processDirs: ${total_books} directories in ${input_path}"

  # Dry run — process sequentially, no dashboard
  if [[ "${DRY_RUN}" == true ]]; then
    exec 3< "${clean_dirs_file}"
    while IFS= read -r path <&3; do
      process_books "${path}" || true
    done
    exec 3<&-
    rm -f "${clean_dirs_file}"
    return
  fi

  # Verbose — sequential, scrolling output, no dashboard
  if [[ "${VERBOSE}" == true ]]; then
    exec 3< "${clean_dirs_file}"
    local idx=0
    while IFS= read -r path <&3; do
      idx=$(( idx+1 ))
      if process_books "${path}"; then
        BOOKS_OK=$(( BOOKS_OK+1 ))
      else
        BOOKS_FAIL=$(( BOOKS_FAIL+1 ))
        msg_fail "skipped" "$(basename "${path}") — see log"
      fi
    done
    exec 3<&-
    rm -f "${clean_dirs_file}"
    return
  fi

  # Dashboard mode — single-job (JOBS=1) or parallel (JOBS>1)
  local all_paths=()
  while IFS= read -r p; do all_paths+=("${p}"); done < "${clean_dirs_file}"
  rm -f "${clean_dirs_file}"
  run_dispatcher "${all_paths[@]}"
}

#######################################
# Load average helpers
#######################################
get_load_avg() {
  local load
  load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{ print $2 }')
  [[ -z "${load}" ]] && load=$(awk '{ print $1 }' /proc/loadavg 2>/dev/null || echo 0)
  echo "${load:-0}"
}

check_load() {
  local cpu_count="$1"
  [[ "${LOAD_LIMIT}" == "0" ]] && { echo "ok"; return; }
  local load; load=$(get_load_avg)
  local threshold; threshold=$(awk "BEGIN{printf \"%.2f\",${cpu_count}*${LOAD_LIMIT}}")
  local over; over=$(awk "BEGIN{print(${load}>${threshold})?\"yes\":\"no\"}")
  [[ "${over}" == "yes" ]] && echo "over" || echo "ok"
}

#######################################
# Benchmark
#######################################
run_benchmark() {
  local input_path="$1"
  local bench_dir="${TEMP_DIR}/benchmark"
  mkdir -p "${bench_dir}"
  section "benchmark  ${input_path}"

  local sample=""
  while IFS= read -r f; do sample="${f}"; break
  done < <(find "${input_path}" -type f \
    \( -name "*.mp3" -o -name "*.m4a" -o -name "*.m4b" \) ! -name '._*' 2>/dev/null)

  if [[ -z "${sample}" ]]; then
    msg_fail "benchmark" "no audio files found in ${input_path}"
    return 1
  fi

  local sample_duration
  sample_duration=$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "${sample}" 2>/dev/null || echo 0)
  local sample_dur_str; sample_dur_str=$(format_hms "${sample_duration%.*}")
  msg_info "sample" "$(basename "${sample}")  ·  ${sample_dur_str}"

  local cpu_count
  cpu_count=$(sysctl -n hw.logicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)
  local max_jobs
  if [[ "${BENCHMARK_MAX_JOBS}" -gt 0 ]]; then
    max_jobs="${BENCHMARK_MAX_JOBS}"
  else
    max_jobs=$(( cpu_count > 8 ? 8 : cpu_count ))
  fi
  [[ "${max_jobs}" -gt "${cpu_count}" ]] && max_jobs="${cpu_count}"

  local load_note=""
  [[ "${LOAD_LIMIT}" != "0" ]] && \
    load_note="  ·  load limit ${LOAD_LIMIT} (≤$(awk "BEGIN{printf \"%.1f\",${cpu_count}*${LOAD_LIMIT}}") avg)"
  msg_info "host" "${cpu_count} logical CPUs  ·  testing 1–${max_jobs} parallel jobs${load_note}"
  printf "\n"

  # BSD date (macOS) doesn't support %N and just prints it literally —
  # detect real nanosecond support once instead of guessing per-timestamp.
  local nano_probe; nano_probe=$(date +%N 2>/dev/null)
  local has_nanoseconds=false
  [[ "${nano_probe}" =~ ^[0-9]+$ ]] && has_nanoseconds=true

  local best_jobs=1 best_throughput=0 prev_throughput=0
  local jobs
  for (( jobs=1; jobs<=max_jobs; jobs++ )); do
    local out_files=() j
    for (( j=1; j<=jobs; j++ )); do
      out_files+=("${bench_dir}/bench_${jobs}_${j}.m4a")
    done

    if [[ "${LOAD_LIMIT}" != "0" ]]; then
      local load_status; load_status=$(check_load "${cpu_count}")
      if [[ "${load_status}" == "over" ]]; then
        local cur_load; cur_load=$(get_load_avg)
        msg_warn "benchmark" "load avg ${cur_load} exceeds limit — stopping at jobs=${jobs}"
        break
      fi
    fi

    local start_ts
    if [[ "${has_nanoseconds}" == true ]]; then start_ts=$(date +%s%N)
    else start_ts=$(date +%s); fi
    local pids=()
    for out in "${out_files[@]}"; do
      ffmpeg -hide_banner -y -i "${sample}" -c:a aac -b:a 64k -vn "${out}" \
        </dev/null >/dev/null 2>&1 &
      pids+=($!)
    done

    spinner_start "jobs=${jobs}"
    for pid in "${pids[@]}"; do wait "${pid}" 2>/dev/null || true; done
    spinner_stop

    local end_ts
    if [[ "${has_nanoseconds}" == true ]]; then end_ts=$(date +%s%N)
    else end_ts=$(date +%s); fi
    local wall_s
    if [[ "${has_nanoseconds}" == true ]]; then
      wall_s=$(awk "BEGIN{printf \"%.2f\",(${end_ts}-${start_ts})/1000000000}")
    else
      wall_s=$(( end_ts - start_ts ))
    fi

    local total_audio; total_audio=$(awk "BEGIN{printf \"%.2f\",${sample_duration}*${jobs}}")
    local throughput; throughput=$(awk "BEGIN{printf \"%.1f\",${total_audio}/${wall_s}}")

    local efficiency=""
    if [[ "${jobs}" -eq 1 ]]; then
      best_throughput="${throughput}"; prev_throughput="${throughput}"
      efficiency="baseline"
    else
      efficiency=$(awk "BEGIN{printf \"+%.0f%%\",(${throughput}/${best_throughput}-1)*100}")
      local is_better
      is_better=$(awk "BEGIN{print(${throughput}>${best_throughput})?\"yes\":\"no\"}")
      [[ "${is_better}" == "yes" ]] && { best_throughput="${throughput}"; best_jobs="${jobs}"; }
    fi

    local colour="${C_GREEN}"
    if [[ "${jobs}" -gt 1 ]]; then
      local worse; worse=$(awk "BEGIN{print(${throughput}<${prev_throughput}*0.98)?\"yes\":\"no\"}")
      [[ "${worse}" == "yes" ]] && colour="${C_AMBER}"
    fi
    prev_throughput="${throughput}"

    printf "   %b  ${C_BOLD}%-20s${C_RESET} %b%-8s%b  %sx audio/s  %s\n" \
      "${ICON_INFO}" "jobs=${jobs}:" "${colour}" "${wall_s}s" "${C_RESET}" \
      "${throughput}" "${efficiency}"

    rm -f "${out_files[@]}" 2>/dev/null || true

    if [[ "${jobs}" -gt 2 ]]; then
      local declining
      declining=$(awk "BEGIN{print(${throughput}<${best_throughput}*0.90)?\"yes\":\"no\"}")
      if [[ "${declining}" == "yes" ]]; then
        msg_info "benchmark" "throughput declining — stopping early"
        break
      fi
    fi
  done

  rm -rf "${bench_dir}" 2>/dev/null || true
  printf "\n   ${C_DIM}── result %s${C_RESET}\n" "$(hr 44)"
  printf "   %b  ${C_BOLD}%-20s${C_RESET} %b%s%b\n" \
    "${ICON_OK}" "optimal jobs:" "${C_GREEN}" "${best_jobs}" "${C_RESET}"
  printf "   %b  ${C_DIM}%-20s${C_RESET} ${C_DIM}%sx audio/s at %d parallel job(s)${C_RESET}\n" \
    "${ICON_INFO}" "peak throughput:" "${best_throughput}" "${best_jobs}"
  local load_flag=""
  [[ "${LOAD_LIMIT}" != "0" ]] && load_flag=" --load-limit ${LOAD_LIMIT}"
  printf "\n   ${C_DIM}Run with:  %s --jobs %d%s <path>${C_RESET}\n\n" \
    "${FULL_FILENAME}" "${best_jobs}" "${load_flag}"
}

#######################################
# Main
#######################################
main() {
  if [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
    display_help; exit 0
  fi

  local flag_count=0
  for arg in "$@"; do
    [[ "${arg}" == "--embed-only"  ]] && (( flag_count++ )) || true
    [[ "${arg}" == "--combine-m4b" ]] && (( flag_count++ )) || true
    [[ "${arg}" == "--scan"        ]] && (( flag_count++ )) || true
  done
  if [[ "${flag_count}" -gt 1 ]]; then
    echo "Error: --embed-only, --combine-m4b, and --scan cannot be combined."
    display_help; exit 2
  fi

  while [[ "${1:-}" == --* ]]; do
    case "${1}" in
      --embed-only)   MODE="embed";     shift ;;
      --combine-m4b)  MODE="combine";   shift ;;
      --scan)         MODE="scan";      shift ;;
      --dry-run)      DRY_RUN=true;     shift ;;
      --verbose)      VERBOSE=true;     shift ;;
      --benchmark)    MODE="benchmark"; shift ;;
      --max-jobs)     BENCHMARK_MAX_JOBS="${2:-0}"; shift 2 ;;
      --load-limit)   LOAD_LIMIT="${2:-0}";         shift 2 ;;
      --jobs)         JOBS="${2:-1}";               shift 2 ;;
      *) break ;;
    esac
  done

  if [[ $# -eq 0 ]]; then
    echo "Error: no path specified."
    display_help; exit 2
  fi

  local invalid=0
  for arg in "$@"; do
    [[ ! -d "${arg}" ]] && { echo "Error: not a directory: ${arg}"; invalid=1; }
  done
  [[ "${invalid}" -ne 0 ]] && { display_help; exit 2; }

  if [[ "${DRY_RUN}" == true ]] || [[ "${MODE}" == "scan" ]] \
      || [[ "${MODE}" == "benchmark" ]]; then
    LOG_FILENAME="/dev/null"
  else
    LOG_FILENAME="log-${SHORT_FILENAME}-$(date '+%Y%m%d-%H%M%S').log"
    : > "${LOG_FILENAME}"
  fi
  RUN_START_TIME=$(date +%s)

  run_header "$#"
  log B "=== Run started: mode=${MODE} dry_run=${DRY_RUN} \
$(date '+%F %T') paths: $* ==="

  if [[ "${MODE}" != "scan" ]]; then
    check_dependency || exit 2
    # Always start from a clean slate — stale slot_N.*/book temp dirs left
    # behind by a crashed run (or an older version of this script, before
    # cleanup ran on every exit) can otherwise trip up the very next run.
    rm -rf "${TEMP_DIR}"
    mkdir -p "${TEMP_DIR}"
  fi

  for path in "$@"; do
    case "${MODE}" in
      scan)      scan_path "${path}" ;;
      benchmark) run_benchmark "${path}" ;;
      *)         process_input_path "${path}" ;;
    esac
  done

  run_summary
  exit 0
}

main "$@"
