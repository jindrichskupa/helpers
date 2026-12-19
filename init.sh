# shellcheck shell=bash
# Main entrypoint for shell helpers (bash & zsh).
# Usage in ~/.zshrc or ~/.bashrc:
#   # Via Homebrew:
#   source "$(brew --prefix helpers)/init.sh"
#   # Or from a git clone:
#   source "/path/to/helpers/init.sh"

_helpers_resolve_init_file() {
  if [ -n "${ZSH_VERSION:-}" ]; then
    # :a normalizes to an absolute path WITHOUT resolving symlinks (e.g. keeps
    # /opt/homebrew/opt/helpers/init.sh stable across `brew upgrade`).
    # shellcheck disable=SC2296,SC2298
    printf '%s\n' "${${(%):-%x}:a}"
  elif [ -n "${BASH_VERSION:-}" ]; then
    local src="${BASH_SOURCE[0]}"
    local dir
    dir="$(cd -- "$(dirname -- "$src")" >/dev/null 2>&1 && pwd -L)" || return 1
    printf '%s/%s\n' "${dir%/}" "$(basename -- "$src")"
  else
    printf 'helpers: unsupported shell (requires bash or zsh)\n' >&2
    return 1
  fi
}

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
  local root init_file cfg_dir cfg_file
  root="$(_helpers_resolve_dir)" || return 1
  init_file="$(_helpers_resolve_init_file)" || return 1

  export HELPERS_DIR="$root"
  _HELPERS_INIT_FILE="$init_file"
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

  # 4. Register zsh completions if available (works both before and after compinit)
  if [ -n "${ZSH_VERSION:-}" ] && [ -d "$HELPERS_DIR/completions" ]; then
    case ":${FPATH:-}:" in
      *":$HELPERS_DIR/completions:"*) ;;
      *)
        # shellcheck disable=SC2206
        fpath=("$HELPERS_DIR/completions" $fpath)
        ;;
    esac
    if command -v compdef >/dev/null 2>&1 || typeset -f compdef >/dev/null 2>&1; then
      local comp_file comp_fn cmd_name
      setopt localoptions nullglob
      for comp_file in "$HELPERS_DIR"/completions/_*; do
        [ -f "$comp_file" ] || continue
        comp_fn="$(basename "$comp_file")"
        cmd_name="${comp_fn#_}"
        autoload -Uz "$comp_fn" 2>/dev/null || true
        compdef "$comp_fn" "$cmd_name" 2>/dev/null || true
      done
    fi
  fi

  if [ -d "$HELPERS_DIR/bin" ]; then
    case ":${PATH}:" in
      *":$HELPERS_DIR/bin:"*) ;;
      *) export PATH="$HELPERS_DIR/bin:$PATH" ;;
    esac
  fi
}

helpers_reload() {
  local target=""
  if [ -n "${_HELPERS_INIT_FILE:-}" ] && [ -f "$_HELPERS_INIT_FILE" ]; then
    target="$_HELPERS_INIT_FILE"
  elif [ -n "${HELPERS_DIR:-}" ] && [ -f "$HELPERS_DIR/init.sh" ]; then
    target="$HELPERS_DIR/init.sh"
  else
    printf 'helpers: could not locate init.sh to reload (HELPERS_DIR=%s)\n' "${HELPERS_DIR:-unset}" >&2
    return 1
  fi
  # shellcheck source=/dev/null
  . "$target"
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
    printf '  %-22s %s\n' "helpers doctor" "Check config, paths, and required/optional tools"
    printf '  %-22s %s\n' "helpers reload" "Reload all helper modules and config"
  fi
}

_helpers_doctor_check_cmd() {
  local cmd="$1"
  local level="$2" # core | optional
  local purpose="$3"
  local hint="$4"
  local path_found

  if path_found="$(command -v "$cmd" 2>/dev/null)"; then
    printf '  [OK]      %-24s %s (%s)\n' "$cmd" "$purpose" "$path_found"
    return 0
  elif [ "$level" = "core" ]; then
    printf '  [MISSING] %-24s %s — install: %s\n' "$cmd" "$purpose" "$hint"
    return 1
  else
    printf '  [opt]     %-24s %s — install: %s\n' "$cmd" "$purpose" "$hint"
    return 0
  fi
}

helpers_doctor() {
  local cfg_file cfg_dir missing_core=0
  cfg_dir="$(_helpers_config_dir)"
  cfg_file="$(_helpers_config_file)"

  printf 'Shell Helpers Doctor\n'
  printf '====================\n'
  printf '  Shell:          %s\n' "${ZSH_VERSION:+zsh $ZSH_VERSION}${BASH_VERSION:+bash $BASH_VERSION}"
  printf '  HELPERS_DIR:    %s\n' "${HELPERS_DIR:-unset}"
  if [ -f "$cfg_file" ]; then
    printf '  Config:         [OK] %s\n' "$cfg_file"
  else
    printf '  Config:         [missing] %s (run: helpers config init)\n' "$cfg_file"
  fi
  if [ -d "$cfg_dir/modules" ]; then
    printf '  User modules:   %s/modules\n' "$cfg_dir"
  fi

  printf '\nConfigured directories:\n'
  local src_dir="${HELPERS_SRC_DIR:-$HOME/Src}"
  local work_dir="${HELPERS_WORK_DIR:-$HOME/Work}"
  printf '  %-24s %s (%s)\n' "HELPERS_SRC_DIR" "$src_dir" "$([ -d "$src_dir" ] && printf 'exists' || printf 'missing')"
  printf '  %-24s %s (%s)\n' "HELPERS_WORK_DIR" "$work_dir" "$([ -d "$work_dir" ] && printf 'exists' || printf 'missing')"
  if [ -n "${HELPERS_SRC_OLD_DIR:-}" ]; then
    printf '  %-24s %s (%s)\n' "HELPERS_SRC_OLD_DIR" "$HELPERS_SRC_OLD_DIR" "$([ -d "$HELPERS_SRC_OLD_DIR" ] && printf 'exists' || printf 'missing')"
  fi

  printf '\nCore dependencies:\n'
  _helpers_doctor_check_cmd git core "git / clone / worktrees" "brew install git" || missing_core=$((missing_core + 1))
  _helpers_doctor_check_cmd fzf core "interactive pickers" "brew install fzf" || missing_core=$((missing_core + 1))
  _helpers_doctor_check_cmd jq core "JSON parsing (gitlab, aws, k8s)" "brew install jq" || missing_core=$((missing_core + 1))
  _helpers_doctor_check_cmd python3 optional "fast prj repo scan & URL decoding" "brew install python"

  printf '\nModule tools (optional):\n'
  _helpers_doctor_check_cmd glab optional "gitlab.sh (gl_token, gitlab2envs, gl_mr, gl_ci)" "brew install glab"
  _helpers_doctor_check_cmd aws optional "aws.sh (awspsql, awstunnel, awsp)" "brew install awscli"
  _helpers_doctor_check_cmd creds optional "aws.sh (creds_login / AWS Credential Daemon)" "install credsd"
  _helpers_doctor_check_cmd session-manager-plugin optional "aws.sh (awstunnel SSM port-forward)" "brew install --cask session-manager-plugin"
  _helpers_doctor_check_cmd psql optional "aws.sh (awspsql PostgreSQL client)" "brew install libpq"
  _helpers_doctor_check_cmd kubectl optional "k8s.sh (ksecret, klogs, kexec, kctx, kns, kpf, kevents)" "brew install kubernetes-cli"
  _helpers_doctor_check_cmd openssl optional "dev.sh (tls_cert)" "brew install openssl"
  _helpers_doctor_check_cmd terraform optional "terraform.sh (tf, tf_gl_init, tf_state)" "brew install terraform"
  _helpers_doctor_check_cmd tofu optional "terraform.sh (otf, --tofu)" "brew install opentofu"
  _helpers_doctor_check_cmd direnv optional "gitlab.sh (--direnv-allow)" "brew install direnv"
  _helpers_doctor_check_cmd "${HELPERS_EDITOR:-code}" optional "projects.sh (prjcode, workcode)" "install editor CLI"

  if [ -z "${HELPERS_AWSPSQL_USERS:-${AWSPSQL_USERS:-}}" ]; then
    printf '\nTip: HELPERS_AWSPSQL_USERS is not set (configure via: helpers config).\n'
  fi

  if [ "$missing_core" -gt 0 ]; then
    printf '\nResult: %d missing core dependency(ies).\n' "$missing_core"
    return 1
  fi
  printf '\nResult: all core dependencies present.\n'
  return 0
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
    doctor)
      shift
      helpers_doctor "$@"
      ;;
    list)
      shift
      helpers_list "$@"
      ;;
    -h|--help)
      printf 'Usage: helpers [list [filter] | config [edit|init|path|show] | doctor | reload | <filter>]\n'
      ;;
    *)
      helpers_list "$@"
      ;;
  esac
}

_helpers_init
