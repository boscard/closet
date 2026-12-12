#!/usr/bin/env bash
# Interactive TUI to load registered MCP servers into a Docker Sandbox.
# Requires: sbx, jq (optional but preferred for richer labels)
set -euo pipefail

SBX_BIN="${SBX_BIN:-sbx}"
CLOUD_ARGS=()
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: load-mcp-to-sandbox.sh [options]

Interactive wizard:
  1) Pick a Docker sandbox
  2) Pick one or more registered MCP servers
  3) Confirm, then run: sbx mcp load <name> --sandbox <sandbox>

Options:
  --cloud       Use Docker Cloud Sandboxes API (sbx --cloud ...)
  --dry-run      Print load commands without executing them
  -h, --help     Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cloud) CLOUD_ARGS=(--cloud); shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! command -v "$SBX_BIN" >/dev/null 2>&1; then
  echo "error: '$SBX_BIN' not found in PATH" >&2
  echo "Install Docker Sandboxes CLI, or set SBX_BIN to the binary path." >&2
  exit 1
fi

have_jq=0
command -v jq >/dev/null 2>&1 && have_jq=1

# --- terminal helpers -------------------------------------------------------

is_tty() { [[ -t 0 && -t 1 ]]; }

if is_tty && [[ -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
  C_INV=$'\033[7m'
else
  C_RESET= C_BOLD= C_DIM= C_CYAN= C_GREEN= C_YELLOW= C_RED= C_INV=
fi

clear_screen() {
  if is_tty; then
    printf '\033[2J\033[H'
  else
    printf '\n'
  fi
}

hide_cursor() { is_tty && printf '\033[?25l'; }
show_cursor() { is_tty && printf '\033[?25h'; }

cleanup() { show_cursor; }
trap cleanup EXIT

header() {
  local step="$1" title="$2"
  printf '%sDocker Sandboxes · MCP loader%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
  printf '%sStep %s%s — %s\n\n' "$C_DIM" "$step" "$C_RESET" "$title"
}

die() {
  show_cursor
  printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
  exit 1
}

sbx_cmd() {
  "$SBX_BIN" "${CLOUD_ARGS[@]}" "$@"
}

# --- data -------------------------------------------------------------------

list_sandbox_names() {
  sbx_cmd ls -q 2>/dev/null || true
}

list_mcp_names() {
  sbx_cmd mcp ls -q 2>/dev/null || true
}

SANDBOX_JSON=""
MCP_JSON=""

load_detail_json() {
  if [[ "$have_jq" -eq 1 ]]; then
    SANDBOX_JSON="$(sbx_cmd ls --json 2>/dev/null || true)"
    MCP_JSON="$(sbx_cmd mcp ls --json 2>/dev/null || true)"
  fi
}

sandbox_label() {
  local name="$1"
  if [[ "$have_jq" -eq 1 && -n "$SANDBOX_JSON" ]]; then
    local label
    label="$(jq -r --arg n "$name" '
      (if type == "array" then . else (.sandboxes // .items // .) end)
      | map(select((.name // .Name // .id // .ID) == $n))
      | .[0]
      | if . == null then empty else
          [
            (.agent // .Agent // "-"),
            (.status // .Status // "-"),
            (.workspace // .Workspace // .workdir // "-")
          ] | join(" · ")
        end
    ' <<<"$SANDBOX_JSON" 2>/dev/null || true)"
    if [[ -n "${label:-}" ]]; then
      printf '%s' "$label"
      return
    fi
  fi
  printf '%s' "$name"
}

mcp_label() {
  local name="$1"
  if [[ "$have_jq" -eq 1 && -n "$MCP_JSON" ]]; then
    local label
    label="$(jq -r --arg n "$name" '
      (if type == "array" then . else (.servers // .items // .) end)
      | map(select((.name // .Name // .id // .ID) == $n))
      | .[0]
      | if . == null then empty else
          [
            (.transport // .Transport // "-"),
            (.status // .Status // .state // "-"),
            (.gateway // .Gateway // "-")
          ] | join(" · ")
        end
    ' <<<"$MCP_JSON" 2>/dev/null || true)"
    if [[ -n "${label:-}" ]]; then
      printf '%s' "$label"
      return
    fi
  fi
  printf 'registered'
}

# --- TUI widgets ------------------------------------------------------------

# Render "name  (dim label)" for list rows.
row_line() {
  local name="$1" label="$2"
  if [[ -n "$label" && "$label" != "$name" ]]; then
    printf '%s  %s%s%s' "$name" "$C_DIM" "$label" "$C_RESET"
  else
    printf '%s' "$name"
  fi
}

# Single-select. Names in $1 (nameref), labels in $2 (nameref).
# Sets SELECTED_INDEX (0-based).
pick_one() {
  local step="$1" title="$2"
  local -n _names=$3
  local -n _labels=$4
  local n=${#_names[@]}
  local idx=0
  local key i

  [[ "$n" -gt 0 ]] || die "nothing to select"

  if ! is_tty; then
    printf '%s\n' "$title" >&2
    for i in "${!_names[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "$(row_line "${_names[$i]}" "${_labels[$i]}")" >&2
    done
    local choice
    read -r -p "Pick [1-$n]: " choice
    [[ "$choice" =~ ^[0-9]+$ ]] || die "invalid selection"
    ((choice >= 1 && choice <= n)) || die "selection out of range"
    SELECTED_INDEX=$((choice - 1))
    return
  fi

  hide_cursor
  while true; do
    clear_screen
    header "$step" "$title"
    printf '%s↑/↓ or j/k%s move · %sEnter%s select · %sq%s quit\n\n' \
      "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET"

    for i in "${!_names[@]}"; do
      local line
      line="$(row_line "${_names[$i]}" "${_labels[$i]}")"
      if [[ "$i" -eq "$idx" ]]; then
        printf '  %s▸%s %b\n' "$C_BOLD$C_CYAN" "$C_RESET" "$line"
      else
        printf '    %b\n' "$line"
      fi
    done

    IFS= read -rsn1 key || true
    case "$key" in
      q|Q)
        show_cursor
        echo "Cancelled."
        exit 130
        ;;
      '')
        SELECTED_INDEX=$idx
        show_cursor
        return
        ;;
      j)
        ((idx = (idx + 1) % n))
        ;;
      k)
        ((idx = (idx - 1 + n) % n))
        ;;
      $'\x1b')
        IFS= read -rsn2 -t 0.1 key || true
        case "$key" in
          '[A') ((idx = (idx - 1 + n) % n)) ;;
          '[B') ((idx = (idx + 1) % n)) ;;
        esac
        ;;
    esac
  done
}

# Multi-select. Names in $3 (nameref), labels in $4 (nameref).
# Sets SELECTED_INDICES as 0-based indexes.
pick_many() {
  local step="$1" title="$2"
  local -n _names=$3
  local -n _labels=$4
  local n=${#_names[@]}
  local idx=0
  local -a checked=()
  local i key
  for ((i = 0; i < n; i++)); do
    checked[i]=0
  done

  [[ "$n" -gt 0 ]] || die "nothing to select"

  if ! is_tty; then
    printf '%s\n' "$title" >&2
    for i in "${!_names[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "$(row_line "${_names[$i]}" "${_labels[$i]}")" >&2
    done
    local raw
    read -r -p "Pick numbers (comma/space separated): " raw
    SELECTED_INDICES=()
    local tok
    for tok in ${raw//,/ }; do
      [[ "$tok" =~ ^[0-9]+$ ]] || die "invalid selection: $tok"
      ((tok >= 1 && tok <= n)) || die "selection out of range: $tok"
      SELECTED_INDICES+=("$((tok - 1))")
    done
    [[ ${#SELECTED_INDICES[@]} -gt 0 ]] || die "select at least one MCP server"
    return
  fi

  hide_cursor
  while true; do
    clear_screen
    header "$step" "$title"
    printf '%s↑/↓%s move · %sSpace%s toggle · %sa%s all · %sn%s none · %sEnter%s continue · %sq%s quit\n\n' \
      "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET" \
      "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET"

    for i in "${!_names[@]}"; do
      local mark='[ ]'
      [[ "${checked[$i]}" -eq 1 ]] && mark="${C_GREEN}[x]${C_RESET}"
      local line
      line="$(row_line "${_names[$i]}" "${_labels[$i]}")"
      if [[ "$i" -eq "$idx" ]]; then
        printf '  %s▸%s %b %b\n' "$C_BOLD$C_CYAN" "$C_RESET" "$mark" "$line"
      else
        printf '    %b %b\n' "$mark" "$line"
      fi
    done

    IFS= read -rsn1 key || true
    case "$key" in
      q|Q)
        show_cursor
        echo "Cancelled."
        exit 130
        ;;
      ' ')
        if [[ "${checked[$idx]}" -eq 1 ]]; then
          checked[$idx]=0
        else
          checked[$idx]=1
        fi
        ;;
      a|A)
        for ((i = 0; i < n; i++)); do checked[i]=1; done
        ;;
      n|N)
        for ((i = 0; i < n; i++)); do checked[i]=0; done
        ;;
      '')
        SELECTED_INDICES=()
        for ((i = 0; i < n; i++)); do
          [[ "${checked[$i]}" -eq 1 ]] && SELECTED_INDICES+=("$i")
        done
        if [[ ${#SELECTED_INDICES[@]} -eq 0 ]]; then
          printf '\n%sSelect at least one MCP server%s (press any key)\n' "$C_YELLOW" "$C_RESET"
          read -rsn1 _ || true
          continue
        fi
        show_cursor
        return
        ;;
      j)
        ((idx = (idx + 1) % n))
        ;;
      k)
        ((idx = (idx - 1 + n) % n))
        ;;
      $'\x1b')
        IFS= read -rsn2 -t 0.1 key || true
        case "$key" in
          '[A') ((idx = (idx - 1 + n) % n)) ;;
          '[B') ((idx = (idx + 1) % n)) ;;
        esac
        ;;
    esac
  done
}

confirm_screen() {
  local sandbox="$1"
  shift
  local -a mcps=("$@")

  clear_screen
  header "3/3" "Confirm"
  printf 'Sandbox:  %s%s%s\n' "$C_BOLD" "$sandbox" "$C_RESET"
  printf 'MCP servers to load:\n'
  local m
  for m in "${mcps[@]}"; do
    printf '  %s•%s %s\n' "$C_GREEN" "$C_RESET" "$m"
  done
  printf '\n'

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '%s(dry-run)%s commands will be printed only\n\n' "$C_YELLOW" "$C_RESET"
  fi

  local ans
  if is_tty; then
    read -r -p "Proceed? [Y/n] " ans
  else
    read -r -p "Proceed? [Y/n] " ans
  fi
  case "${ans:-Y}" in
    Y|y|yes|YES|'') return 0 ;;
    *)
      echo "Cancelled."
      exit 130
      ;;
  esac
}

# --- main -------------------------------------------------------------------

mapfile -t SANDBOXES < <(list_sandbox_names | sed '/^$/d')
[[ ${#SANDBOXES[@]} -gt 0 ]] || die "no sandboxes found (sbx ls -q returned nothing)"

mapfile -t MCPS < <(list_mcp_names | sed '/^$/d')
[[ ${#MCPS[@]} -gt 0 ]] || die "no MCP servers registered (sbx mcp ls -q returned nothing). Register with: sbx mcp add ..."

load_detail_json

declare -a SANDBOX_LABELS=()
for s in "${SANDBOXES[@]}"; do
  SANDBOX_LABELS+=("$(sandbox_label "$s")")
done

pick_one "1/3" "Select a sandbox" SANDBOXES SANDBOX_LABELS
SANDBOX="${SANDBOXES[$SELECTED_INDEX]}"

declare -a MCP_LABELS=()
for m in "${MCPS[@]}"; do
  MCP_LABELS+=("$(mcp_label "$m")")
done

pick_many "2/3" "Select MCP servers to load into '${SANDBOX}'" MCPS MCP_LABELS

declare -a CHOSEN_MCPS=()
for i in "${SELECTED_INDICES[@]}"; do
  CHOSEN_MCPS+=("${MCPS[$i]}")
done

confirm_screen "$SANDBOX" "${CHOSEN_MCPS[@]}"

clear_screen
printf '%sLoading MCP servers…%s\n\n' "$C_BOLD" "$C_RESET"

failed=0
for m in "${CHOSEN_MCPS[@]}"; do
  cmd=("$SBX_BIN" "${CLOUD_ARGS[@]}" mcp load "$m" --sandbox "$SANDBOX")
  printf '%s→%s %s\n' "$C_CYAN" "$C_RESET" "${cmd[*]}"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    continue
  fi
  if "${cmd[@]}"; then
    printf '  %sok%s\n' "$C_GREEN" "$C_RESET"
  else
    printf '  %sfailed%s\n' "$C_RED" "$C_RESET"
    failed=1
  fi
done

printf '\n'
if [[ "$failed" -eq 0 ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '%sDry-run complete.%s\n' "$C_YELLOW" "$C_RESET"
  else
    printf '%sDone.%s Loaded %d server(s) into %s%s%s.\n' \
      "$C_GREEN" "$C_RESET" "${#CHOSEN_MCPS[@]}" "$C_BOLD" "$SANDBOX" "$C_RESET"
  fi
  exit 0
fi

die "one or more mcp load commands failed"
