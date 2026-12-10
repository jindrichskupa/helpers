# shellcheck shell=bash
# Main entrypoint for shell helpers (bash & zsh).
# Usage in ~/.zshrc or ~/.bashrc:
#   # Via Homebrew:
#   source "$(brew --prefix helpers)/init.sh"
#   # Or from a git clone:
#   source "/path/to/helpers/init.sh"

_helpers_resolve_dir() {
  if [ -n "${ZSH_VERSION:-}" ]; then
    # shellcheck disable=SC2296,SC2298
    printf '%s\n' "${${(%):-%x}:A:h}"
  elif [ -n "${BASH_VERSION:-}" ]; then
    (
      cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P
    )
  else
    printf 'helpers: unsupported shell (requires bash or zsh)\n' >&2
    return 1
  fi
}

_helpers_config_dir() {
  printf '%s\n' "${HELPERS_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/helpers}"
}

_helpers_config_file() {
  printf '%s\n' "${HELPERS_CONFIG_FILE:-$(_helpers_config_dir)/config.sh}"
}

_helpers_source_dir() {
  local dir="$1"
  local file

  [ -d "$dir" ] || return 0

  if [ -n "${ZSH_VERSION:-}" ]; then
    setopt localoptions nullglob
  fi

  for file in "$dir"/*.sh; do
    [ -f "$file" ] || continue
    # shellcheck source=/dev/null
    . "$file"
  done
}

_helpers_init() {
  local root cfg_dir cfg_file
  root="$(_helpers_resolve_dir)" || return 1

  export HELPERS_DIR="$root"
  cfg_dir="$(_helpers_config_dir)"
  cfg_file="$(_helpers_config_file)"

  # 1. Load user configuration first (XDG config, then optional repo-local override)
  if [ -f "$cfg_file" ]; then
    # shellcheck source=/dev/null
    . "$cfg_file"
  fi
  if [ -f "$HELPERS_DIR/local.sh" ]; then
    # shellcheck source=/dev/null
    . "$HELPERS_DIR/local.sh"
  fi

  # 2. Load core libraries and built-in modules
  _helpers_source_dir "$HELPERS_DIR/lib"
  _helpers_source_dir "$HELPERS_DIR/modules"

  # 3. Load optional user-defined modules (e.g. company/private helpers outside brew cellar)
  _helpers_source_dir "$cfg_dir/modules"

  if [ -d "$HELPERS_DIR/bin" ]; then
    case ":${PATH}:" in
      *":$HELPERS_DIR/bin:"*) ;;
      *) export PATH="$HELPERS_DIR/bin:$PATH" ;;
    esac
  fi
}

helpers_reload() {
  if [ -z "${HELPERS_DIR:-}" ] || [ ! -f "$HELPERS_DIR/init.sh" ]; then
    printf 'helpers: HELPERS_DIR is not set\n' >&2
    return 1
  fi
  # shellcheck source=/dev/null
  . "$HELPERS_DIR/init.sh"
}

_helpers_list_from_dir() {
  local dir="$1"
  local filter="$2"
  local label_prefix="${3:-}"
  local file mod lines

  [ -d "$dir" ] || return 0

  if [ -n "${ZSH_VERSION:-}" ]; then
    setopt localoptions nullglob
  fi

  for file in "$dir"/*.sh; do
    [ -f "$file" ] || continue
    mod="$(basename "$file" .sh)"
    lines="$(awk -v flt="$filter" '
      /^# @cmd[[:space:]]+/ {
        sub(/^# @cmd[[:space:]]+/, "")
        split($0, parts, /[[:space:]]+-[[:space:]]+/)
        name = parts[1]
        desc = parts[2]
        if (flt == "" || index(tolower(name), tolower(flt)) > 0 || index(tolower(desc), tolower(flt)) > 0) {
          printf "  %-22s %s\n", name, desc
        }
      }
    ' "$file")"
    if [ -n "$lines" ]; then
      printf '[%s%s]\n%s\n\n' "$label_prefix" "$mod" "$lines"
    fi
  done
}

helpers_list() {
  local filter="${1:-}"
  local cfg_dir cfg_file
  cfg_dir="$(_helpers_config_dir)"
  cfg_file="$(_helpers_config_file)"

  printf 'HELPERS_DIR:    %s\n' "${HELPERS_DIR:-unset}"
  printf 'HELPERS_CONFIG: %s%s\n\n' "$cfg_file" "$([ -f "$cfg_file" ] || printf ' (not created yet; run: helpers config init)')"

  _helpers_list_from_dir "${HELPERS_DIR:-}/modules" "$filter" ""
  _helpers_list_from_dir "${cfg_dir}/modules" "$filter" "user:"

  if [ -z "$filter" ]; then
    printf '[core]\n'
    printf '  %-22s %s\n' "helpers [filter]" "Show this overview (or filter by keyword)"
    printf '  %-22s %s\n' "helpers config [cmd]" "Manage local config (edit | init | path | show)"
    printf '  %-22s %s\n' "helpers reload" "Reload all helper modules and config"
  fi
}

helpers_config() {
  local sub="${1:-edit}"
  local cfg_dir cfg_file tpl
  cfg_dir="$(_helpers_config_dir)"
  cfg_file="$(_helpers_config_file)"
  tpl="${HELPERS_DIR:-}/config.example.sh"

  case "$sub" in
    -h|--help|help)
      cat <<'EOF'
Usage:
  helpers config [edit]    Create config from template if missing, then open in $EDITOR
  helpers config init      Create ~/.config/helpers/config.sh from template (no overwrite)
  helpers config path      Print config file path
  helpers config show      Display active HELPERS_* configuration values
EOF
      return 0
      ;;
    path)
      printf '%s\n' "$cfg_file"
      return 0
      ;;
    init)
      if [ -f "$cfg_file" ]; then
        _helpers_log_info "Config already exists: $cfg_file"
        return 0
      fi
      mkdir -p -- "$(dirname -- "$cfg_file")" || return 1
      if [ -f "$tpl" ]; then
        cp -- "$tpl" "$cfg_file" || return 1
      else
        : > "$cfg_file" || return 1
      fi
      chmod 600 "$cfg_file" 2>/dev/null || true
      _helpers_log_ok "Created config template at $cfg_file"
      _helpers_log_info "Edit it with: helpers config"
      return 0
      ;;
    show)
      printf 'Config file:                  %s (%s)\n' "$cfg_file" "$([ -f "$cfg_file" ] && printf 'exists' || printf 'missing')"
      printf 'User modules dir:             %s/modules\n' "$cfg_dir"
      printf 'HELPERS_SRC_DIR:              %s\n' "${HELPERS_SRC_DIR:-$HOME/Src (default)}"
      printf 'HELPERS_SRC_DEPTH:            %s\n' "${HELPERS_SRC_DEPTH:-6 (default)}"
      printf 'HELPERS_SRC_OLD_DIR:          %s\n' "${HELPERS_SRC_OLD_DIR:-unset}"
      printf 'HELPERS_WORK_DIR:             %s\n' "${HELPERS_WORK_DIR:-$HOME/Work (default)}"
      printf 'HELPERS_WORK_DEPTH:           %s\n' "${HELPERS_WORK_DEPTH:-2 (default)}"
      printf 'HELPERS_EDITOR:               %s\n' "${HELPERS_EDITOR:-code (default)}"
      printf 'HELPERS_GIT_PROTECTED_BRANCHES: %s\n' "${HELPERS_GIT_PROTECTED_BRANCHES:-main:master:develop (default)}"
      printf 'HELPERS_AWSPSQL_USERS:        %s\n' "${HELPERS_AWSPSQL_USERS:-${AWSPSQL_USERS:-unset}}"
      printf 'HELPERS_AWS_DEFAULT_REGION:   %s\n' "${HELPERS_AWS_DEFAULT_REGION:-eu-west-1 (default)}"
      printf 'HELPERS_GITLAB_DEFAULT_MODE:  %s\n' "${HELPERS_GITLAB_DEFAULT_MODE:-auto (default)}"
      printf 'HELPERS_GITLAB_DEFAULT_FOR:   %s\n' "${HELPERS_GITLAB_DEFAULT_FOR:-gitlab (default)}"
      return 0
      ;;
    edit)
      if [ ! -f "$cfg_file" ]; then
        helpers_config init || return 1
      fi
      local editor_cmd="${EDITOR:-${VISUAL:-${HELPERS_EDITOR:-vi}}}"
      "$editor_cmd" "$cfg_file"
      ;;
    *)
      _helpers_log_error "unknown config subcommand: $sub (expected: edit, init, path, show)"
      return 1
      ;;
  esac
}

helpers() {
  case "${1:-}" in
    reload)
      helpers_reload
      ;;
    config)
      shift
      helpers_config "$@"
      ;;
    list)
      shift
      helpers_list "$@"
      ;;
    -h|--help)
      printf 'Usage: helpers [list [filter] | config [edit|init|path|show] | reload | <filter>]\n'
      ;;
    *)
      helpers_list "$@"
      ;;
  esac
}

_helpers_init
