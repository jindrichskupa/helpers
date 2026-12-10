# shellcheck shell=bash
# Terraform / OpenTofu helper functions (bash & zsh compatible).
#
# @cmd tf - Direct wrapper for terraform
# @cmd otf - Direct wrapper for tofu
# @cmd tf_gl_init - Run terraform/tofu init against GitLab HTTP state via glab + gl_token
# @cmd tf_state - Interactive fzf browser over terraform/tofu state (show, rm, mv, print)
# @cmd tf_clean - Safely remove .terraform, .terragrunt-cache, .infracost, and *.tfplan caches

tf() {
  command terraform "$@"
}

otf() {
  command tofu "$@"
}

_tf_gl_init_usage() {
  cat <<'EOF'
Usage:
  tf_gl_init [options] [-- <terraform-init-args...>]

Initializes Terraform (or OpenTofu) against GitLab's HTTP state backend.
Automatically resolves the GitLab host and project ID from the current repo
via `glab`, acquires a short-lived token via `gl_token exec --for tf-state`
(auto-revoking PATs immediately after init finishes), and passes all required
`-backend-config` flags.

Options:
  -s, --state <name>       Terraform state name (default: $TERRAFORM_STATE or `default`)
  -p, --project <id>       GitLab numeric project ID (default: auto-detected via `glab api projects/:fullpath`)
  -H, --host <hostname>    GitLab hostname (default: auto-detected)
  -m, --mode <auto|pat|oauth> Token mode passed to `gl_token` (default: auto)
      --tofu               Use `tofu` instead of `terraform`
      --reconfigure        Pass `-reconfigure` to init
      --migrate-state      Pass `-migrate-state` to init
  -h, --help               Show this help

Examples:
  tf_gl_init                                  # Uses $TERRAFORM_STATE or `default`
  tf_gl_init --state prod --reconfigure
  tf_gl_init --tofu --state staging -- -upgrade
EOF
}

tf_gl_init() {
  _helpers_require_cmd glab || return 1

  local state_name="${TERRAFORM_STATE:-default}"
  local project_id=""
  local host=""
  local token_mode="auto"
  local tf_bin="terraform"
  local extra_flags=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _tf_gl_init_usage
        return 0
        ;;
      -s|--state)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        state_name="$2"
        shift 2
        ;;
      --state=*)
        state_name="${1#*=}"
        shift
        ;;
      -p|--project)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        project_id="$2"
        shift 2
        ;;
      --project=*)
        project_id="${1#*=}"
        shift
        ;;
      -H|--host)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        host="$2"
        shift 2
        ;;
      --host=*)
        host="${1#*=}"
        shift
        ;;
      -m|--mode)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        token_mode="$2"
        shift 2
        ;;
      --mode=*)
        token_mode="${1#*=}"
        shift
        ;;
      --tofu)
        tf_bin="tofu"
        shift
        ;;
      --reconfigure)
        extra_flags="${extra_flags} -reconfigure"
        shift
        ;;
      --migrate-state)
        extra_flags="${extra_flags} -migrate-state"
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (pass extra terraform init flags after --)"
        return 1
        ;;
      *)
        state_name="$1"
        shift
        ;;
    esac
  done

  _helpers_require_cmd "$tf_bin" || return 1

  if [ -z "$host" ]; then
    host="$(_gl_token_detect_host)"
  fi

  if [ -z "$project_id" ]; then
    local proj_json
    if ! proj_json="$(_gl_token_glab "" api --hostname "$host" projects/:fullpath 2>&1)"; then
      _helpers_log_error "could not resolve GitLab project ID for current repo (pass --project <id>)"
      printf '%s\n' "$proj_json" >&2
      return 1
    fi
    project_id="$(_gl_token_json_get "$proj_json" ".id")"
    if [ -z "$project_id" ]; then
      _helpers_log_error "could not parse project ID from GitLab API response"
      return 1
    fi
  fi

  local proto state_url
  proto="$(_gl_token_get_api_protocol "$host")"
  state_url="${proto}://${host}/api/v4/projects/${project_id}/terraform/state/${state_name}"

  _helpers_log_info "Initializing ${tf_bin} state '${state_name}' (project=${project_id}, host=${host})"

  # Build extra flags cleanly without relying on shell-specific array indexing
  set -- \
    "-backend-config=address=${state_url}" \
    "-backend-config=lock_address=${state_url}/lock" \
    "-backend-config=unlock_address=${state_url}/lock" \
    "-backend-config=lock_method=POST" \
    "-backend-config=unlock_method=DELETE" \
    "-backend-config=retry_wait_min=5" \
    "$@"

  case "$extra_flags" in
    *"-reconfigure"*) set -- -reconfigure "$@" ;;
  esac
  case "$extra_flags" in
    *"-migrate-state"*) set -- -migrate-state "$@" ;;
  esac

  gl_token exec --host "$host" --mode "$token_mode" --for tf-state -- "$tf_bin" init "$@"
}

_tf_state_usage() {
  cat <<'EOF'
Usage:
  tf_state [show|rm|mv|print] [options] [query]

Interactive fzf browser over `terraform state list` (with live `state show`
preview).

Actions:
  show   (default) Print `state show` for selected resource(s)
  rm               Remove selected resource(s) from state (prompts for confirmation)
  mv               Move selected resource to a new state address
  print            Print selected resource address(es) to stdout

Options:
      --tofu       Use `tofu` instead of `terraform`
  -y, --yes        Skip confirmation prompt for `rm`
  -h, --help       Show this help

Examples:
  tf_state                     # Browse state with live preview and show selected
  tf_state rm --tofu           # Pick resources via fzf -m and remove from tofu state
  tf_state mv                  # Pick a resource and enter its new address
EOF
}

tf_state() {
  local action="show"
  case "${1:-}" in
    show|rm|mv|print)
      action="$1"
      shift
      ;;
    -h|--help)
      _tf_state_usage
      return 0
      ;;
  esac

  local tf_bin="terraform"
  local auto_yes=0
  local query=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _tf_state_usage
        return 0
        ;;
      --tofu)
        tf_bin="tofu"
        shift
        ;;
      -y|--yes)
        auto_yes=1
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: tf_state --help)"
        return 1
        ;;
      *)
        query="${query:+${query} }$1"
        shift
        ;;
    esac
  done

  _helpers_require_cmd "$tf_bin" || return 1
  _helpers_require_cmd fzf || return 1

  local resources
  if ! resources="$("$tf_bin" state list 2>&1)"; then
    _helpers_log_error "${tf_bin} state list failed"
    printf '%s\n' "$resources" >&2
    return 1
  fi

  if [ -z "$resources" ]; then
    _helpers_log_info "Terraform state is empty."
    return 0
  fi

  local fzf_multi=""
  [ "$action" != "mv" ] && fzf_multi="-m"

  local selected
  if [ -n "$fzf_multi" ]; then
    # shellcheck disable=SC2016
    selected="$(
      printf '%s\n' "$resources" | _TF_BIN="$tf_bin" fzf -m \
        --prompt="${tf_bin} state ${action}> " \
        --query="$query" \
        --height=70% \
        --layout=reverse \
        --preview='"$_TF_BIN" state show {} 2>/dev/null' \
        --preview-window='right:55%:wrap'
    )" || return 0
  else
    # shellcheck disable=SC2016
    selected="$(
      printf '%s\n' "$resources" | _TF_BIN="$tf_bin" fzf \
        --prompt="${tf_bin} state mv> " \
        --query="$query" \
        --height=70% \
        --layout=reverse \
        --preview='"$_TF_BIN" state show {} 2>/dev/null' \
        --preview-window='right:55%:wrap'
    )" || return 0
  fi

  [ -n "$selected" ] || return 0

  local res
  case "$action" in
    print)
      printf '%s\n' "$selected"
      ;;
    show)
      while IFS= read -r res; do
        [ -n "$res" ] || continue
        "$tf_bin" state show "$res"
      done <<EOF
$selected
EOF
      ;;
    rm)
      if [ "$auto_yes" -ne 1 ]; then
        printf 'Resources to remove from state:\n' >&2
        printf '%s\n' "$selected" | sed 's/^/  - /' >&2
        printf 'Proceed with %s state rm? [y/N] ' "$tf_bin" >&2
        local reply=""
        read -r reply || return 0
        case "$reply" in
          y|Y|yes|YES) ;;
          *) _helpers_log_info "Aborted."; return 0 ;;
        esac
      fi
      local failed=0
      while IFS= read -r res; do
        [ -n "$res" ] || continue
        "$tf_bin" state rm "$res" || failed=1
      done <<EOF
$selected
EOF
      return $failed
      ;;
    mv)
      local new_addr=""
      printf 'Move resource:\n  from: %s\n  to:   ' "$selected" >&2
      read -r new_addr || return 0
      [ -n "$new_addr" ] || { _helpers_log_info "Aborted (empty target)."; return 0; }
      "$tf_bin" state mv "$selected" "$new_addr"
      ;;
  esac
}

_tf_clean_usage() {
  cat <<'EOF'
Usage:
  tf_clean [options] [dir]

Safely removes local Terraform / OpenTofu / Terragrunt / Infracost cache
directories and plan files (`.terraform`, `.terragrunt-cache`, `.infracost`,
`*.tfplan`, `crash.log`). Shows sizes and asks for confirmation by default.

Options:
  -r, --recursive   Search recursively under target directory (prunes `.git` & `node_modules`)
  -n, --dry-run     List matching paths and sizes without deleting
  -y, --yes         Delete without confirmation prompt
  -h, --help        Show this help
EOF
}

tf_clean() {
  local recursive=0
  local dry_run=0
  local auto_yes=0
  local target_dir="."

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _tf_clean_usage
        return 0
        ;;
      -r|--recursive)
        recursive=1
        shift
        ;;
      -n|--dry-run)
        dry_run=1
        shift
        ;;
      -y|--yes)
        auto_yes=1
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: tf_clean --help)"
        return 1
        ;;
      *)
        target_dir="$1"
        shift
        ;;
    esac
  done

  if [ ! -d "$target_dir" ]; then
    _helpers_log_error "directory does not exist: $target_dir"
    return 1
  fi

  local matches=""
  if [ "$recursive" -eq 1 ]; then
    matches="$(find "$target_dir" \
      \( -name .git -o -name node_modules \) -prune -o \
      \( -type d \( -name .terraform -o -name .terragrunt-cache -o -name .infracost \) -print -prune \) -o \
      \( -type f \( -name '*.tfplan' -o -name 'crash.log' \) -print \) 2>/dev/null | sort)"
  else
    matches="$(find "$target_dir" -maxdepth 1 -mindepth 1 \
      \( -type d \( -name .terraform -o -name .terragrunt-cache -o -name .infracost \) -o \
         -type f \( -name '*.tfplan' -o -name 'crash.log' \) \) -print 2>/dev/null | sort)"
  fi

  if [ -z "$matches" ]; then
    _helpers_log_info "No Terraform/Terragrunt/Infracost caches found under ${target_dir}."
    return 0
  fi

  local item
  printf 'Found cache paths:\n' >&2
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    du -sh -- "$item" 2>/dev/null | sed 's/^/  /' >&2 || printf '  %s\n' "$item" >&2
  done <<EOF
$matches
EOF

  if [ "$dry_run" -eq 1 ]; then
    _helpers_log_info "[dry-run] Nothing deleted."
    return 0
  fi

  if [ "$auto_yes" -ne 1 ]; then
    printf 'Delete all listed items? [y/N] ' >&2
    local reply=""
    read -r reply || return 0
    case "$reply" in
      y|Y|yes|YES) ;;
      *) _helpers_log_info "Aborted."; return 0 ;;
    esac
  fi

  while IFS= read -r item; do
    [ -n "$item" ] || continue
    rm -rf -- "$item"
  done <<EOF
$matches
EOF

  _helpers_log_ok "Cleaned Terraform caches under ${target_dir}."
}
