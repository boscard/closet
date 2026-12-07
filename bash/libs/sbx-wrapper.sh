# Source from ~/.bashrc:
#   source /path/to/sbx-wrapper.sh
#
# Default memory for new sandboxes when -m/--memory is omitted.
# Override per call:  SBX_DEFAULT_MEMORY=8g sbx run cursor
# Or permanently:     export SBX_DEFAULT_MEMORY=8g
SBX_DEFAULT_MEMORY="${SBX_DEFAULT_MEMORY:-4g}"

# Flags for run/create that take a following value (best-effort; used to find positionals).
_sbx_run_value_flags='|--cpus|--deny-network|--detach-keys|--env|--env-file|--image-ref|--kit|--kit-arg|--kit-args-file|--memory|--mount|--name|--on-timeout|--page-size|--platform|--publish|--pull|--skills|--static-mcp|--template|--ttl|--volume|--workdir|--allow-network|'
_sbx_run_value_shorts='|-e|-m|-p|-t|-v|-w|'

_sbx_sandbox_exists() {
  local name=$1
  local -a ls_args=()
  [[ -n ${2:-} ]] && ls_args+=(--cloud)
  local n
  while IFS= read -r n; do
    [[ $n == "$name" ]] && return 0
  done < <(command sbx "${ls_args[@]}" ls -q 2>/dev/null)
  return 1
}

# Decide whether to inject --memory. Prints nothing; status 0 = inject.
_sbx_should_set_memory() {
  local -a args=("$@")
  local i=0 cmd="" cloud="" has_new=0 has_memory=0
  local name="" agent="" workspace=""
  local seen_cmd=0 expecting=""

  while ((i < ${#args[@]})); do
    local a=${args[i]}
    case $a in
      --) break ;;
      --cloud) cloud=1 ;;
      --new) has_new=1 ;;
      -m | --memory)
        has_memory=1
        if ((i + 1 < ${#args[@]})) && [[ ${args[i + 1]} != -* ]]; then
          ((i++))
        fi
        ;;
      --memory=* | -m[!-]*)
        has_memory=1
        ;;
      --name)
        name=${args[i + 1]-}
        ((i++))
        ;;
      --name=*)
        name=${a#--name=}
        ;;
      --*=*)
        ;;
      -*)
        # Value-taking long/short flags: skip next token when it isn't another flag.
        if [[ $_sbx_run_value_flags == *"|${a}|"* || $_sbx_run_value_shorts == *"|${a}|"* ]]; then
          if ((i + 1 < ${#args[@]})) && [[ ${args[i + 1]} != -* ]]; then
            ((i++))
          fi
        fi
        ;;
      *)
        if (( ! seen_cmd)); then
          cmd=$a
          seen_cmd=1
        elif [[ -z $agent ]]; then
          agent=$a
        elif [[ -z $workspace ]]; then
          workspace=$a
        fi
        ;;
    esac
    ((i++))
  done

  ((has_memory)) && return 1

  case $cmd in
    create)
      return 0
      ;;
    run)
      ;;
    *)
      return 1
      ;;
  esac

  # Force-create path always needs sizing.
  ((has_new)) && return 0

  if [[ -n $name ]]; then
    if _sbx_sandbox_exists "$name" "$cloud"; then
      return 1
    fi
    return 0
  fi

  # Cloud without --name may prompt to reuse an existing sandbox — don't inject.
  [[ -n $cloud ]] && return 1

  # Local default name is "<agent>-<workspace-basename>" (e.g. cursor-tmp).
  if [[ -z $agent ]]; then
    return 1
  fi
  if [[ -z $workspace ]]; then
    workspace=$PWD
  fi
  local base
  base=$(basename -- "$(realpath -m -- "$workspace" 2>/dev/null || printf '%s' "$workspace")")
  name="${agent}-${base}"

  if _sbx_sandbox_exists "$name" "$cloud"; then
    return 1
  fi
  return 0
}

sbx() {
  local -a args=("$@")
  local i=0 cmd_idx=-1

  while ((i < ${#args[@]})); do
    case ${args[i]} in
      --) break ;;
      -*) ;;
      *)
        if ((cmd_idx < 0)); then
          cmd_idx=$i
          break
        fi
        ;;
    esac
    ((i++))
  done

  if _sbx_should_set_memory "${args[@]}"; then
    command sbx \
      "${args[@]:0:cmd_idx + 1}" \
      --memory "$SBX_DEFAULT_MEMORY" \
      "${args[@]:cmd_idx + 1}"
  else
    command sbx "${args[@]}"
  fi
}

# Keep Docker's sbx completions bound to the same name (works with the function).
if ! complete -p sbx &>/dev/null; then
  if command -v sbx >/dev/null 2>&1; then
    eval "$(command sbx completion bash 2>/dev/null)" || true
  fi
fi
