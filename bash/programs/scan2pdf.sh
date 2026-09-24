#!/usr/bin/env bash
# scan2pdf.sh — Interactive page-by-page network scan, optional PDF output.
set -euo pipefail

DPI="${DPI:-300}"
MODE="${MODE:-Color}"          # Color | Gray | Lineart
FORMAT="${FORMAT:-png}"        # png | jpeg | tiff (final file format)
OUTPUT_DIR="${OUTPUT_DIR:-.}"
# WSD (airscan:w*) is often flaky on Brother; hide unless INCLUDE_WSD=1
INCLUDE_WSD="${INCLUDE_WSD:-0}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Interactively list SANE scanners, pick one, scan page by page, then
optionally assemble a PDF.

Options:
  -d DIR    Output directory (default: current directory)
  -r DPI    Resolution in DPI (default: ${DPI})
  -m MODE   Color mode: Color, Gray, or Lineart (default: ${MODE})
  -f FMT    Image format: png, jpeg, or tiff (default: ${FORMAT})
  -h        Show this help

Environment overrides: DPI, MODE, FORMAT, OUTPUT_DIR
  INCLUDE_LOCAL=1  also list USB/local scanners (default: network only)
  INCLUDE_WSD=1    also list airscan WSD devices (often unreliable)
EOF
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Error: required command '$1' not found." >&2
    echo "Install sane-utils (scanimage) and a PDF tool (img2pdf or ImageMagick convert)." >&2
    exit 1
  fi
}

ask_yes_no() {
  local prompt="$1" answer
  while true; do
    read -r -p "$prompt [y/n]: " answer
    case "${answer,,}" in
      y|yes) return 0 ;;
      n|no)  return 1 ;;
      *)     echo "Please answer y or n." ;;
    esac
  done
}

is_document_scanner() {
  local device="$1"
  case "$device" in
    v4l:*|test:*|pintl:*) return 1 ;;
  esac
  return 0
}

is_network_scanner() {
  local device="$1"
  case "$device" in
    escl:*|airscan:*|net:*|saned:*) return 0 ;;
  esac
  [[ "$device" == *"://"* ]] && return 0
  return 1
}

# Lower number = preferred. Prefer eSCL over WSD; prefer escl: backend.
scanner_priority() {
  local device="$1" desc="${2:-}"
  case "$device" in
    escl:*)      echo 10 ;;
    airscan:e*)  echo 20 ;;
    airscan:w*)  echo 80 ;;
    airscan:*)
      if [[ "${desc,,}" == *wsd* ]]; then
        echo 80
      else
        echo 30
      fi
      ;;
    *)           echo 50 ;;
  esac
}

list_scanners() {
  # scanimage -L may dump unrelated HTML (e.g. Brother web UI) onto stdout.
  # Extract only: device `NAME' is a DESCRIPTION
  local raw entry device desc priority
  local -a devices=() descs=() priorities=()
  local i j tmp_d tmp_s tmp_p

  SCANNERS=()
  SCANNER_DESCS=()

  raw="$(scanimage -L 2>/dev/null || true)"

  while IFS= read -r entry; do
    [[ "$entry" =~ device\ \`([^\']+)\'\ is\ a\ (.*) ]] || continue
    device="${BASH_REMATCH[1]}"
    desc="${BASH_REMATCH[2]}"
    is_document_scanner "$device" || continue
    if [[ "${INCLUDE_LOCAL:-0}" != "1" ]] && ! is_network_scanner "$device"; then
      continue
    fi
    if [[ "$INCLUDE_WSD" != "1" ]]; then
      case "$device" in airscan:w*) continue ;; esac
      [[ "${desc,,}" == *wsd* ]] && continue
    fi
    priority="$(scanner_priority "$device" "$desc")"
    devices+=("$device")
    descs+=("$desc")
    priorities+=("$priority")
  done < <(grep -oE "device \`[^']+' is a .*" <<<"$raw" || true)

  # Sort by priority (stable bubble sort — few devices)
  for ((i = 0; i < ${#devices[@]}; i++)); do
    for ((j = i + 1; j < ${#devices[@]}; j++)); do
      if ((priorities[j] < priorities[i])); then
        tmp_d="${devices[i]}"; devices[i]="${devices[j]}"; devices[j]="$tmp_d"
        tmp_s="${descs[i]}"; descs[i]="${descs[j]}"; descs[j]="$tmp_s"
        tmp_p="${priorities[i]}"; priorities[i]="${priorities[j]}"; priorities[j]="$tmp_p"
      fi
    done
  done

  SCANNERS=("${devices[@]+"${devices[@]}"}")
  SCANNER_DESCS=("${descs[@]+"${descs[@]}"}")
}

# Return 0 if the device can be opened (probes options via --help).
probe_device() {
  local device="$1" err
  err="$(scanimage --device-name="$device" --help 2>&1 >/dev/null)" || true
  if grep -qiE 'open of device|failed:|Invalid argument|Device busy|Error during' <<<"$err"; then
    echo "$err" >&2
    return 1
  fi
  return 0
}

# Pick a format scanimage accepts for this device. Prefer pnm (universal).
resolve_scan_format() {
  local device="$1" help
  help="$(scanimage --device-name="$device" --help 2>/dev/null || true)"
  if grep -qE -- '--format.*(pnm|png|jpeg|tiff)' <<<"$help"; then
    if grep -q 'pnm' <<<"$help"; then
      echo pnm
    elif grep -q 'png' <<<"$help"; then
      echo png
    elif grep -q 'jpeg' <<<"$help"; then
      echo jpeg
    else
      echo pnm
    fi
  else
    echo pnm
  fi
}

# Closest supported resolution from device help, else requested DPI.
resolve_resolution() {
  local device="$1" want="$2" help val best=0
  help="$(scanimage --device-name="$device" --help 2>/dev/null || true)"
  # Typical: --resolution 75|100|150|200|300|600dpi [300]
  if [[ "$help" =~ --resolution[[:space:]]+([0-9|dpi\[\] ]+) ]]; then
    while IFS= read -r val; do
      [[ "$val" =~ ^[0-9]+$ ]] || continue
      if ((val == want)); then
        echo "$val"
        return
      fi
      if ((val <= want && val > best)); then
        best=$val
      fi
    done < <(grep -oE '[0-9]+' <<<"${BASH_REMATCH[1]}")
    if ((best > 0)); then
      echo "$best"
      return
    fi
  fi
  echo "$want"
}

pick_scanner() {
  local i choice
  list_scanners

  if ((${#SCANNERS[@]} == 0)); then
    echo "No network scanners found. Is the scanner powered on and reachable?" >&2
    echo "Tip: run 'scanimage -L' manually, or set INCLUDE_LOCAL=1 / INCLUDE_WSD=1." >&2
    exit 1
  fi

  echo
  echo "Available scanners:"
  for i in "${!SCANNERS[@]}"; do
    printf "  %d) %s\n      %s\n" "$((i + 1))" "${SCANNER_DESCS[$i]}" "${SCANNERS[$i]}"
  done
  echo

  while true; do
    read -r -p "Pick a scanner [1-${#SCANNERS[@]}]: " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] \
      && ((choice >= 1 && choice <= ${#SCANNERS[@]})); then
      DEVICE="${SCANNERS[$((choice - 1))]}"
      return
    fi
    echo "Invalid choice."
  done
}

convert_image() {
  local src="$1" dest="$2"
  if [[ "$src" == "$dest" ]]; then
    return 0
  fi
  if command -v magick >/dev/null 2>&1; then
    magick "$src" "$dest"
  elif command -v convert >/dev/null 2>&1; then
    convert "$src" "$dest"
  else
    # Keep native format if we cannot convert
    mv "$src" "${dest%.*}.${src##*.}"
    echo "Warning: ImageMagick not found; kept ${dest%.*}.${src##*.}" >&2
    return 1
  fi
  rm -f "$src"
  return 0
}

scan_page() {
  local page="$1"
  local outfile rawfile scan_fmt err rc
  printf -v outfile "%s/page-%03d.%s" "$WORKDIR" "$page" "$FORMAT"

  echo
  echo "Scanning page ${page} …"
  echo "  Place the page on the glass, then press Enter."
  read -r

  scan_fmt="$(resolve_scan_format "$DEVICE")"
  printf -v rawfile "%s/page-%03d.raw.%s" "$WORKDIR" "$page" "$scan_fmt"

  set +e
  err="$(scanimage \
    --device-name="$DEVICE" \
    --resolution="$EFFECTIVE_DPI" \
    --mode="$MODE" \
    --format="$scan_fmt" \
    2>&1 >"$rawfile")"
  rc=$?
  set -e

  if ((rc != 0)) || [[ ! -s "$rawfile" ]]; then
    rm -f "$rawfile"
    echo "Scan failed (exit $rc)." >&2
    [[ -n "$err" ]] && echo "$err" >&2
    echo >&2
    echo "Common fixes for Brother network scanners:" >&2
    echo "  • Wait until the printer is idle (not printing), then retry." >&2
    echo "  • Prefer an eSCL device (escl:… or airscan:e…) over WSD." >&2
    echo "  • Re-run and pick another entry if several are listed." >&2
    echo "  • Test: scanimage -d '$DEVICE' --format=png > /tmp/test.png" >&2
    if ask_yes_no "Retry this page?"; then
      scan_page "$page"
      return
    fi
    exit 1
  fi

  if [[ "$scan_fmt" == "$FORMAT" ]]; then
    mv "$rawfile" "$outfile"
  else
    if ! convert_image "$rawfile" "$outfile"; then
      outfile="${outfile%.*}.${scan_fmt}"
    fi
  fi

  echo "Saved: $outfile"
  PAGES+=("$outfile")
}

create_pdf() {
  local pdf="$1"
  shift
  local pages=("$@")

  if command -v img2pdf >/dev/null 2>&1; then
    img2pdf "${pages[@]}" -o "$pdf"
  elif command -v convert >/dev/null 2>&1; then
    convert "${pages[@]}" "$pdf"
  elif command -v magick >/dev/null 2>&1; then
    magick "${pages[@]}" "$pdf"
  else
    echo "Error: no PDF tool found (need img2pdf, convert, or magick)." >&2
    exit 1
  fi
}

# --- main ---

while getopts ":d:r:m:f:h" opt; do
  case "$opt" in
    d) OUTPUT_DIR="$OPTARG" ;;
    r) DPI="$OPTARG" ;;
    m) MODE="$OPTARG" ;;
    f) FORMAT="$OPTARG" ;;
    h) usage; exit 0 ;;
    :) echo "Option -$OPTARG requires an argument." >&2; usage; exit 1 ;;
    \?) echo "Unknown option: -$OPTARG" >&2; usage; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

require_cmd scanimage

case "$FORMAT" in
  png|jpeg|tiff) ;;
  jpg) FORMAT=jpeg ;;
  *) echo "Unsupported format: $FORMAT (use png, jpeg, or tiff)" >&2; exit 1 ;;
esac

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
WORKDIR="${OUTPUT_DIR}/scan-${TIMESTAMP}"
mkdir -p "$WORKDIR"

PAGES=()
DEVICE=""

pick_scanner

echo
echo "Probing device…"
if ! probe_device "$DEVICE"; then
  echo "Cannot open: $DEVICE" >&2
  echo "The scanner may be busy, offline, or this backend may be broken." >&2
  if ask_yes_no "Pick a different scanner?"; then
    pick_scanner
    if ! probe_device "$DEVICE"; then
      echo "Still cannot open: $DEVICE" >&2
      exit 1
    fi
  else
    exit 1
  fi
fi

EFFECTIVE_DPI="$(resolve_resolution "$DEVICE" "$DPI")"
if [[ "$EFFECTIVE_DPI" != "$DPI" ]]; then
  echo "Note: using ${EFFECTIVE_DPI} DPI (closest supported to ${DPI})."
fi

echo
echo "Using: $DEVICE"
echo "Output: $WORKDIR (${EFFECTIVE_DPI} DPI, ${MODE}, ${FORMAT})"

page=1
while true; do
  scan_page "$page"
  if ask_yes_no "Scan another page?"; then
    ((page++)) || true
  else
    break
  fi
done

echo
echo "Scanned ${#PAGES[@]} page(s) into $WORKDIR"

if ask_yes_no "Create a PDF from the scanned pages?"; then
  PDF_PATH="${OUTPUT_DIR}/scan-${TIMESTAMP}.pdf"
  create_pdf "$PDF_PATH" "${PAGES[@]}"
  echo "PDF created: $PDF_PATH"
else
  echo "Skipping PDF. Image files remain in: $WORKDIR"
fi
