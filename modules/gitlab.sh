# shellcheck shell=bash
# GitLab token helper powered by `glab` (bash & zsh compatible).
#
# @cmd gl_token - Get short-lived GitLab token via glab (export, .env/.envrc, or ephemeral exec)
# @cmd gitlab2envs - Export GitLab CI/CD variables for a scope to .env.gitlab and shell
# @cmd gl_vars - Alias for gitlab2envs
# @cmd gl_mr - Pick GitLab merge requests via fzf (checkout, view/web, create, list)
# @cmd gl_ci - Inspect GitLab CI pipeline for current branch (trace failed jobs, status, retry, view)

# Internal wrapper around `glab` isolated from exported GITLAB_TOKEN / git remote collisions.
# Usage: _gl_token_glab <host> <glab args...>
_gl_token_glab() {
  local host="$1"
  shift

  if [ -n "$host" ]; then
    (
      cd / || exit 1
      env \
        -u GITLAB_TOKEN \
        -u GITLAB_ACCESS_TOKEN \
        -u OAUTH_TOKEN \
        -u GITLAB_URI \
        -u GL_HOST \
        -u GIT_DIR \
        -u GIT_WORK_TREE \
        GITLAB_HOST="$host" \
        GLAB_CHECK_UPDATE=false \
        GLAB_SHOW_WHATS_NEW=false \
        NO_PROMPT=1 \
        glab "$@"
    )
  else
    env \
      -u GITLAB_TOKEN \
      -u GITLAB_ACCESS_TOKEN \
      -u OAUTH_TOKEN \
      GLAB_CHECK_UPDATE=false \
      GLAB_SHOW_WHATS_NEW=false \
      NO_PROMPT=1 \
      glab "$@"
  fi
}

_gl_token_validate_var_name() {
  local name="$1"
  case "$name" in
    ""|*[!A-Za-z0-9_]*|[0-9]*)
      _helpers_log_error "invalid environment variable name: $name"
      return 1
      ;;
  esac
  return 0
}

# Append a unique name to a newline-delimited list string (printed to stdout).
_gl_token_list_add() {
  local list="$1"
  local item="$2"
  local line

  while IFS= read -r line; do
    if [ "$line" = "$item" ]; then
      printf '%s' "$list"
      return 0
    fi
  done <<EOF
$list
EOF

  if [ -n "$list" ]; then
    printf '%s\n%s' "$list" "$item"
  else
    printf '%s' "$item"
  fi
}

_gl_token_list_join() {
  local list="$1"
  local out="" line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ -n "$out" ]; then
      out="${out}, ${line}"
    else
      out="$line"
    fi
  done <<EOF
$list
EOF
  printf '%s' "$out"
}

_gl_token_json_get() {
  local json="$1"
  local expr="$2"

  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" | jq -r "(${expr}) | if . == null then empty else . end" 2>/dev/null
    return $?
  fi

  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$json" | python3 -c '
import json, sys
key = sys.argv[1].lstrip(".")
data = json.load(sys.stdin)
val = data.get(key)
if isinstance(val, bool):
    print("true" if val else "false")
elif val is not None:
    print(val)
' "$expr" 2>/dev/null
    return $?
  fi

  _helpers_log_error "jq or python3 is required to parse JSON responses"
  return 1
}

_gl_token_extract_host_from_url() {
  local url="$1"
  local host=""

  case "$url" in
    http://*|https://*|ssh://*|git://*)
      # Strip scheme, optional userinfo@, path, and :port
      host="${url#*://}"
      host="${host%%/*}"
      host="${host#*@}"
      host="${host%%:*}"
      ;;
    *@*:*)
      # SCP-like syntax: git@gitlab.example.com:group/project.git
      host="${url#*@}"
      host="${host%%:*}"
      ;;
  esac

  printf '%s\n' "$host"
}

_gl_token_detect_host() {
  local remote_url host

  # 1. Git remote of current working tree (origin first, then first available remote)
  if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    remote_url="$(git remote get-url origin 2>/dev/null || true)"
    if [ -z "$remote_url" ]; then
      local first_remote
      first_remote="$(git remote 2>/dev/null | head -n 1)"
      if [ -n "$first_remote" ]; then
        remote_url="$(git remote get-url "$first_remote" 2>/dev/null || true)"
      fi
    fi
    if [ -n "$remote_url" ]; then
      host="$(_gl_token_extract_host_from_url "$remote_url")"
      if [ -n "$host" ]; then
        printf '%s\n' "$host"
        return 0
      fi
    fi
  fi

  # 2. Explicit GITLAB_HOST environment variable
  if [ -n "${GITLAB_HOST:-}" ]; then
    printf '%s\n' "$GITLAB_HOST"
    return 0
  fi

  # 3. Default host from glab config
  host="$(_gl_token_glab "" config get host 2>/dev/null | head -n 1 | tr -d '[:space:]')"
  if [ -n "$host" ]; then
    printf '%s\n' "$host"
    return 0
  fi

  # 4. Fallback
  printf 'gitlab.com\n'
}

_gl_token_get_api_protocol() {
  local host="$1"
  local proto
  proto="$(_gl_token_glab "$host" config get api_protocol --host "$host" 2>/dev/null | head -n 1 | tr -d '[:space:]')"
  if [ "$proto" = "http" ] || [ "$proto" = "https" ]; then
    printf '%s\n' "$proto"
  else
    printf 'https\n'
  fi
}

# Fetch current user JSON from GitLab; also triggers glab OAuth token refresh if expired.
_gl_token_fetch_user() {
  local host="$1"
  _gl_token_glab "$host" api --hostname "$host" /user
}

# Extract refreshed OAuth2 / stored token from glab (supports plaintext config and OS keyring).
_gl_token_extract_glab_token() {
  local host="$1"
  local tok status_out

  tok="$(_gl_token_glab "$host" config get token --host "$host" 2>/dev/null | head -n 1 | tr -d '\r\n')"
  if [ -n "$tok" ]; then
    printf '%s\n' "$tok"
    return 0
  fi

  # Fallback for keyring-backed storage where `config get token` may be empty.
  status_out="$(_gl_token_glab "$host" auth status --hostname "$host" --show-token 2>&1 || true)"
  tok="$(printf '%s\n' "$status_out" | sed -nE 's/.*Token[^:]*:[[:space:]]*([^[:space:]]+).*/\1/p' | head -n 1)"
  if [ -n "$tok" ]; then
    printf '%s\n' "$tok"
    return 0
  fi

  return 1
}

_gl_token_list_hosts() {
  local cfg_path
  cfg_path="$(_gl_token_glab "" config path 2>/dev/null | head -n 1 | tr -d '\r\n')"
  if [ -n "$cfg_path" ] && [ -r "$cfg_path" ]; then
    awk '
      /^hosts:/ { in_hosts = 1; next }
      in_hosts && /^[^[:space:]]/ { in_hosts = 0 }
      in_hosts && /^[[:space:]]{2,4}[^[:space:]#][^:]*:[[:space:]]*$/ {
        h = $1
        sub(/:$/, "", h)
        print h
      }
    ' "$cfg_path"
    return 0
  fi

  _gl_token_glab "" auth status --all 2>&1 | awk '/^[^[:space:]!✓xX]/ && /\./ { print $1 }'
}

_gl_token_print_presets() {
  cat <<'EOF'
Available presets (`--for <preset>`):
  gitlab       (default)            GITLAB_TOKEN
  tf-state     (aliases: tf, state) TF_HTTP_USERNAME, TF_HTTP_PASSWORD
  tf-provider  (alias: provider)    GITLAB_TOKEN, GITLAB_BASE_URL
  tf-all       (alias: terraform)   TF_HTTP_USERNAME, TF_HTTP_PASSWORD, GITLAB_TOKEN, GITLAB_BASE_URL
  tf-var       (alias: tfvar)       TF_VAR_gitlab_token

You can also set arbitrary variable names directly (without preset defaults):
  --var TF_PASSWORD                          # sets only TF_PASSWORD=<token>
  --var TF_PASSWORD --user-var TF_USERNAME   # sets TF_PASSWORD=<token> and TF_USERNAME=<user>
  --for tf-state --var TF_PASSWORD           # combines preset + extra variable
EOF
}

# Expand a preset name into _GL_PRESET_TOKEN_VARS / _GL_PRESET_USER_VARS / _GL_PRESET_URL_VARS.
_gl_token_apply_preset() {
  local preset="$1"
  case "$preset" in
    gitlab)
      _GL_PRESET_TOKEN_VARS="$(_gl_token_list_add "$_GL_PRESET_TOKEN_VARS" "GITLAB_TOKEN")"
      ;;
    tf-state|tf|state|terraform-state)
      _GL_PRESET_USER_VARS="$(_gl_token_list_add "$_GL_PRESET_USER_VARS" "TF_HTTP_USERNAME")"
      _GL_PRESET_TOKEN_VARS="$(_gl_token_list_add "$_GL_PRESET_TOKEN_VARS" "TF_HTTP_PASSWORD")"
      ;;
    tf-provider|provider|gitlab-provider)
      _GL_PRESET_TOKEN_VARS="$(_gl_token_list_add "$_GL_PRESET_TOKEN_VARS" "GITLAB_TOKEN")"
      _GL_PRESET_URL_VARS="$(_gl_token_list_add "$_GL_PRESET_URL_VARS" "GITLAB_BASE_URL")"
      ;;
    tf-all|terraform|tf-full)
      _GL_PRESET_USER_VARS="$(_gl_token_list_add "$_GL_PRESET_USER_VARS" "TF_HTTP_USERNAME")"
      _GL_PRESET_TOKEN_VARS="$(_gl_token_list_add "$_GL_PRESET_TOKEN_VARS" "TF_HTTP_PASSWORD")"
      _GL_PRESET_TOKEN_VARS="$(_gl_token_list_add "$_GL_PRESET_TOKEN_VARS" "GITLAB_TOKEN")"
      _GL_PRESET_URL_VARS="$(_gl_token_list_add "$_GL_PRESET_URL_VARS" "GITLAB_BASE_URL")"
      ;;
    tf-var|tfvar)
      _GL_PRESET_TOKEN_VARS="$(_gl_token_list_add "$_GL_PRESET_TOKEN_VARS" "TF_VAR_gitlab_token")"
      ;;
    *)
      _helpers_log_error "unknown preset: '$preset' (run 'gl_token presets' to see available presets)"
      return 1
      ;;
  esac
  return 0
}

_gl_token_usage() {
  cat <<'EOF'
Usage:
  gl_token [options]                        Export token env vars to current shell or write to file
  gl_token exec [options] -- <cmd...>       Run command with token env vars (auto-revokes PAT on exit)
  gl_token revoke [options] [name|id]       Revoke a PAT (default: last PAT created in shell)
  gl_token list [options]                   List active personal access tokens on host
  gl_token hosts                            List GitLab hosts configured in glab
  gl_token presets                          List available target env var presets (`--for`)
  gl_token status [options]                 Show detected host and current token env status
  gl_token unset                            Unset variables previously exported by gl_token

Options:
  -H, --host <hostname>       GitLab hostname (auto-detected from git remote / GITLAB_HOST / glab)
  -m, --mode <auto|pat|oauth> Token source (default: auto)
                                auto  : PAT if instance admin on host, else 2h OAuth2 token from glab
                                pat   : Create shortest-lived PAT via glab (next UTC midnight; admin needed for `api`)
                                oauth : Refresh & extract 2h OAuth2 token from glab (works everywhere)
  -t, --for <preset>          Target env var preset (repeatable; default: `gitlab` unless `--var` is given)
                                gitlab      : GITLAB_TOKEN
                                tf-state    : TF_HTTP_USERNAME, TF_HTTP_PASSWORD  (shorthand: --tf)
                                tf-provider : GITLAB_TOKEN, GITLAB_BASE_URL
                                tf-all      : TF_HTTP_USERNAME, TF_HTTP_PASSWORD, GITLAB_TOKEN, GITLAB_BASE_URL
                                tf-var      : TF_VAR_gitlab_token
      --tf, --tf-state        Shorthand for `--for tf-state`
      --var <NAME>            Env var name to store the token in (repeatable; omits default GITLAB_TOKEN if used alone)
      --user-var <NAME>       Env var name to store the username in (repeatable)
      --url-var <NAME>        Env var name to store https://<host>/api/v4 in (repeatable)
      --user <username>       Override username value (default: GitLab username for PAT, `oauth2` for OAuth)
      --base-url              Shorthand for `--url-var GITLAB_BASE_URL`
  -S, --scope <scope>         PAT scope(s), comma-separated or repeatable (default: api)
  -d, --days <N>              PAT lifetime in UTC days (default: 1 = next midnight UTC)
  -E, --expires-at <DATE>     Explicit PAT expiration date in YYYY-MM-DD (overrides --days)
  -n, --name <name>           PAT name (default: gl-helper-YYYYMMDD-HHMMSS)
      --env [FILE]            Write KEY=VALUE to dotenv file (default: .env)
      --envrc [FILE]          Write export KEY=VALUE to direnv file (default: .envrc)
      --append                Append to end of file instead of updating existing key in place
      --direnv-allow          Run `direnv allow` after writing --envrc
  -p, --print                 Print raw token to stdout only (no export / no file write)
  -q, --quiet                 Suppress informational messages on stderr
  -h, --help                  Show this help

Revoke options:
      --all-helpers           Revoke all active PATs named `gl-helper-*` on host

Examples:
  gl_token --for tf-state                      # Export only TF_HTTP_USERNAME + TF_HTTP_PASSWORD
  gl_token --tf --env .env.gitlab              # Write TF_HTTP_USERNAME + TF_HTTP_PASSWORD to .env.gitlab
  gl_token --var TF_PASSWORD                   # Export only TF_PASSWORD=<token>
  gl_token --var TF_PASSWORD --user-var TF_USERNAME --env .env
  gl_token --for tf-all --envrc --direnv-allow # Export TF state + GitLab provider vars to .envrc
  gl_token exec --tf -- terraform init         # Ephemeral PAT (revoked immediately after terraform exits)
  gl_token revoke                              # Revoke last PAT created in this shell
EOF
}

# Acquire a token and populate caller variables via _GL_ACQ_* globals.
# Caller must clear _GL_ACQ_* after reading.
_gl_token_acquire() {
  local host="$1"
  local mode="$2"
  local scopes="$3"
  local days="$4"
  local expires_at="$5"
  local token_name="$6"
  local quiet="$7"

  _GL_ACQ_TOKEN=""
  _GL_ACQ_MODE=""
  _GL_ACQ_USERNAME=""
  _GL_ACQ_PAT_ID=""
  _GL_ACQ_PAT_NAME=""
  _GL_ACQ_EXPIRES_AT=""

  local user_json
  if ! user_json="$(_gl_token_fetch_user "$host" 2>&1)"; then
    _helpers_log_error "glab auth check failed for '$host'. Try: glab auth login --hostname $host"
    [ -n "$user_json" ] && printf '%s\n' "$user_json" >&2
    return 1
  fi

  local username is_admin
  username="$(_gl_token_json_get "$user_json" ".username")"
  is_admin="$(_gl_token_json_get "$user_json" ".is_admin")"
  _GL_ACQ_USERNAME="$username"

  local resolved_mode="$mode"
  if [ "$resolved_mode" = "auto" ]; then
    if [ "$is_admin" = "true" ]; then
      resolved_mode="pat"
    else
      resolved_mode="oauth"
      if [ "$quiet" != "1" ]; then
        _helpers_log_info "Not instance admin on $host (user: ${username:-unknown}); using refreshed glab OAuth2 token (~2h lifetime)."
      fi
    fi
  fi

  if [ "$resolved_mode" = "oauth" ]; then
    local tok
    if ! tok="$(_gl_token_extract_glab_token "$host")"; then
      _helpers_log_error "could not extract token from glab for host '$host'"
      return 1
    fi
    _GL_ACQ_TOKEN="$tok"
    _GL_ACQ_MODE="oauth"
    return 0
  fi

  if [ "$resolved_mode" = "pat" ]; then
    if [ -z "$expires_at" ]; then
      expires_at="$(_helpers_date_offset_utc "$days")" || return 1
    fi
    if [ -z "$token_name" ]; then
      token_name="gl-helper-$(date -u +%Y%m%d-%H%M%S)"
    fi

    local pat_json pat_rc
    pat_json="$(_gl_token_glab "$host" token create \
      --user @me \
      --scope "$scopes" \
      --expires-at "$expires_at" \
      --description "Ephemeral token created by gl_token helper" \
      --output json \
      "$token_name" 2>&1)"
    pat_rc=$?

    if [ $pat_rc -ne 0 ]; then
      _helpers_log_error "failed to create PAT on $host (mode=pat, scopes=$scopes, expires_at=$expires_at)"
      printf '%s\n' "$pat_json" >&2
      if [ "$is_admin" != "true" ] && [ "$scopes" != "k8s_proxy" ]; then
        _helpers_log_warn "GitLab API only allows non-admin users to create PATs with scope 'k8s_proxy'."
        _helpers_log_warn "Use '--mode oauth' (or default '--mode auto') to reuse glab's 2h OAuth2 token instead."
      fi
      return 1
    fi

    local tok pat_id pat_exp
    tok="$(_gl_token_json_get "$pat_json" ".token")"
    pat_id="$(_gl_token_json_get "$pat_json" ".id")"
    pat_exp="$(_gl_token_json_get "$pat_json" ".expires_at")"

    if [ -z "$tok" ]; then
      _helpers_log_error "glab token create succeeded but returned no token value"
      return 1
    fi

    _GL_ACQ_TOKEN="$tok"
    _GL_ACQ_MODE="pat"
    _GL_ACQ_PAT_ID="$pat_id"
    _GL_ACQ_PAT_NAME="$token_name"
    _GL_ACQ_EXPIRES_AT="${pat_exp:-$expires_at}"
    return 0
  fi

  _helpers_log_error "invalid mode: $mode (expected: auto, pat, or oauth)"
  return 1
}

_gl_token_revoke_one() {
  local host="$1"
  local target="$2"
  local quiet="${3:-0}"

  local out rc
  out="$(_gl_token_glab "$host" token revoke --user @me "$target" 2>&1)"
  rc=$?
  if [ $rc -ne 0 ]; then
    _helpers_log_error "failed to revoke PAT '$target' on $host"
    [ -n "$out" ] && printf '%s\n' "$out" >&2
    return $rc
  fi

  if [ "$quiet" != "1" ]; then
    _helpers_log_ok "Revoked PAT '$target' on $host"
  fi
  return 0
}

# Read current value of an env var by name (bash & zsh portable).
_gl_token_get_env_value() {
  local name="$1"
  if [ -n "${ZSH_VERSION:-}" ]; then
    # shellcheck disable=SC2296
    printf '%s' "${(P)name:-}"
  else
    printf '%s' "${!name:-}"
  fi
}

gl_token() {
  _helpers_require_cmd glab || return 1

  local action="get"
  case "${1:-}" in
    exec|revoke|list|hosts|presets|status|unset|help)
      action="$1"
      shift
      ;;
    -h|--help)
      _gl_token_usage
      return 0
      ;;
  esac

  if [ "$action" = "help" ]; then
    _gl_token_usage
    return 0
  fi

  if [ "$action" = "presets" ]; then
    _gl_token_print_presets
    return 0
  fi

  if [ "$action" = "hosts" ]; then
    _gl_token_list_hosts
    return $?
  fi

  if [ "$action" = "unset" ]; then
    local to_unset="GITLAB_TOKEN
GITLAB_BASE_URL
TF_HTTP_USERNAME
TF_HTTP_PASSWORD
TF_VAR_gitlab_token"
    local v unset_list=""
    if [ -n "${_GL_TOKEN_EXPORTED_VARS:-}" ]; then
      while IFS= read -r v; do
        [ -n "$v" ] || continue
        to_unset="$(_gl_token_list_add "$to_unset" "$v")"
      done <<EOF
$_GL_TOKEN_EXPORTED_VARS
EOF
    fi
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      if [ -n "$(_gl_token_get_env_value "$v")" ]; then
        unset_list="$(_gl_token_list_add "$unset_list" "$v")"
      fi
      unset "$v"
    done <<EOF
$to_unset
EOF
    unset _GL_TOKEN_EXPORTED_VARS
    if [ -n "$unset_list" ]; then
      _helpers_log_ok "Unset $(_gl_token_list_join "$unset_list")"
    else
      _helpers_log_info "No tracked token variables were set."
    fi
    return 0
  fi

  # Common & action-specific options
  local host=""
  local mode="${HELPERS_GITLAB_DEFAULT_MODE:-auto}"
  local scopes=""
  local days="1"
  local expires_at=""
  local token_name=""
  local presets=""
  local custom_token_vars=""
  local custom_user_vars=""
  local custom_url_vars=""
  local user_override=""
  local output_mode="export" # export | env | envrc | print
  local output_file=""
  local write_mode="upsert"  # upsert | append
  local run_direnv_allow=0
  local quiet=0
  local revoke_all_helpers=0
  local revoke_target=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _gl_token_usage
        return 0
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
        mode="$2"
        shift 2
        ;;
      --mode=*)
        mode="${1#*=}"
        shift
        ;;
      -t|--for|--target|--preset)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        presets="$(_gl_token_list_add "$presets" "$2")"
        shift 2
        ;;
      --for=*|--target=*|--preset=*)
        presets="$(_gl_token_list_add "$presets" "${1#*=}")"
        shift
        ;;
      --tf|--tf-state)
        presets="$(_gl_token_list_add "$presets" "tf-state")"
        shift
        ;;
      --var)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        _gl_token_validate_var_name "$2" || return 1
        custom_token_vars="$(_gl_token_list_add "$custom_token_vars" "$2")"
        shift 2
        ;;
      --var=*)
        _gl_token_validate_var_name "${1#*=}" || return 1
        custom_token_vars="$(_gl_token_list_add "$custom_token_vars" "${1#*=}")"
        shift
        ;;
      --user-var)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        _gl_token_validate_var_name "$2" || return 1
        custom_user_vars="$(_gl_token_list_add "$custom_user_vars" "$2")"
        shift 2
        ;;
      --user-var=*)
        _gl_token_validate_var_name "${1#*=}" || return 1
        custom_user_vars="$(_gl_token_list_add "$custom_user_vars" "${1#*=}")"
        shift
        ;;
      --url-var)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        _gl_token_validate_var_name "$2" || return 1
        custom_url_vars="$(_gl_token_list_add "$custom_url_vars" "$2")"
        shift 2
        ;;
      --url-var=*)
        _gl_token_validate_var_name "${1#*=}" || return 1
        custom_url_vars="$(_gl_token_list_add "$custom_url_vars" "${1#*=}")"
        shift
        ;;
      --user|--tf-user)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        user_override="$2"
        shift 2
        ;;
      --user=*|--tf-user=*)
        user_override="${1#*=}"
        shift
        ;;
      --base-url)
        custom_url_vars="$(_gl_token_list_add "$custom_url_vars" "GITLAB_BASE_URL")"
        shift
        ;;
      -S|--scope)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        if [ -n "$scopes" ]; then
          scopes="${scopes},$2"
        else
          scopes="$2"
        fi
        shift 2
        ;;
      --scope=*)
        if [ -n "$scopes" ]; then
          scopes="${scopes},${1#*=}"
        else
          scopes="${1#*=}"
        fi
        shift
        ;;
      -d|--days)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        days="$2"
        shift 2
        ;;
      --days=*)
        days="${1#*=}"
        shift
        ;;
      -E|--expires-at)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        expires_at="$2"
        shift 2
        ;;
      --expires-at=*)
        expires_at="${1#*=}"
        shift
        ;;
      -n|--name)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        token_name="$2"
        shift 2
        ;;
      --name=*)
        token_name="${1#*=}"
        shift
        ;;
      --env)
        output_mode="env"
        if [ $# -ge 2 ] && [ "${2#-}" = "$2" ] && [ "$2" != "--" ]; then
          output_file="$2"
          shift 2
        else
          output_file=".env"
          shift
        fi
        ;;
      --env=*)
        output_mode="env"
        output_file="${1#*=}"
        shift
        ;;
      --envrc)
        output_mode="envrc"
        if [ $# -ge 2 ] && [ "${2#-}" = "$2" ] && [ "$2" != "--" ]; then
          output_file="$2"
          shift 2
        else
          output_file=".envrc"
          shift
        fi
        ;;
      --envrc=*)
        output_mode="envrc"
        output_file="${1#*=}"
        shift
        ;;
      --append)
        write_mode="append"
        shift
        ;;
      --direnv-allow)
        run_direnv_allow=1
        shift
        ;;
      -p|--print)
        output_mode="print"
        shift
        ;;
      -q|--quiet)
        quiet=1
        shift
        ;;
      --all-helpers)
        revoke_all_helpers=1
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: gl_token --help)"
        return 1
        ;;
      *)
        if [ "$action" = "revoke" ] && [ -z "$revoke_target" ]; then
          revoke_target="$1"
          shift
        elif [ "$action" = "exec" ]; then
          break
        else
          _helpers_log_error "unexpected argument: $1"
          return 1
        fi
        ;;
    esac
  done

  [ -n "$scopes" ] || scopes="api"

  case "$days" in
    ""|*[!0-9]*|0)
      _helpers_log_error "--days must be a positive integer (got: $days)"
      return 1
      ;;
  esac

  # Resolve target variable sets from presets + explicit --var / --user-var / --url-var.
  _GL_PRESET_TOKEN_VARS=""
  _GL_PRESET_USER_VARS=""
  _GL_PRESET_URL_VARS=""

  if [ -z "$presets" ] && [ -z "$custom_token_vars" ]; then
    presets="${HELPERS_GITLAB_DEFAULT_FOR:-gitlab}"
  fi

  if [ -n "$presets" ]; then
    local p
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      if ! _gl_token_apply_preset "$p"; then
        unset _GL_PRESET_TOKEN_VARS _GL_PRESET_USER_VARS _GL_PRESET_URL_VARS
        return 1
      fi
    done <<EOF
$presets
EOF
  fi

  local token_vars="$_GL_PRESET_TOKEN_VARS"
  local user_vars="$_GL_PRESET_USER_VARS"
  local url_vars="$_GL_PRESET_URL_VARS"
  unset _GL_PRESET_TOKEN_VARS _GL_PRESET_USER_VARS _GL_PRESET_URL_VARS

  local v
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    token_vars="$(_gl_token_list_add "$token_vars" "$v")"
  done <<EOF
$custom_token_vars
EOF

  while IFS= read -r v; do
    [ -n "$v" ] || continue
    user_vars="$(_gl_token_list_add "$user_vars" "$v")"
  done <<EOF
$custom_user_vars
EOF

  while IFS= read -r v; do
    [ -n "$v" ] || continue
    url_vars="$(_gl_token_list_add "$url_vars" "$v")"
  done <<EOF
$custom_url_vars
EOF

  if [ -z "$host" ]; then
    host="$(_gl_token_detect_host)"
  fi

  case "$action" in
    status)
      printf 'Host:             %s\n' "$host"
      local check_vars="GITLAB_TOKEN
GITLAB_BASE_URL
TF_HTTP_USERNAME
TF_HTTP_PASSWORD"
      if [ -n "${_GL_TOKEN_EXPORTED_VARS:-}" ]; then
        while IFS= read -r v; do
          [ -n "$v" ] || continue
          check_vars="$(_gl_token_list_add "$check_vars" "$v")"
        done <<EOF
$_GL_TOKEN_EXPORTED_VARS
EOF
      fi
      local val
      while IFS= read -r v; do
        [ -n "$v" ] || continue
        val="$(_gl_token_get_env_value "$v")"
        case "$v" in
          *USER*|*URL*|*HOST*)
            printf '%-17s %s\n' "${v}:" "${val:-unset}"
            ;;
          *)
            printf '%-17s %s\n' "${v}:" "$([ -n "$val" ] && printf 'set (%d chars)' "${#val}" || printf 'unset')"
            ;;
        esac
      done <<EOF
$check_vars
EOF
      if [ -n "${_GL_TOKEN_LAST_PAT_ID:-}" ]; then
        printf 'Last PAT:         %s (id=%s, host=%s)\n' \
          "${_GL_TOKEN_LAST_PAT_NAME:-?}" "$_GL_TOKEN_LAST_PAT_ID" "${_GL_TOKEN_LAST_PAT_HOST:-?}"
      fi
      printf '\n'
      _gl_token_glab "$host" auth status --hostname "$host"
      return $?
      ;;

    list)
      _gl_token_glab "$host" token list --user @me --active
      return $?
      ;;

    revoke)
      if [ "$revoke_all_helpers" -eq 1 ]; then
        local list_json ids id
        list_json="$(_gl_token_glab "$host" token list --user @me --active --output json 2>&1)" || {
          _helpers_log_error "failed to list active PATs on $host"
          printf '%s\n' "$list_json" >&2
          return 1
        }
        if command -v jq >/dev/null 2>&1; then
          ids="$(printf '%s' "$list_json" | jq -r '.[] | select(.name | startswith("gl-helper-")) | .id')"
        elif command -v python3 >/dev/null 2>&1; then
          ids="$(printf '%s' "$list_json" | python3 -c 'import json,sys; [print(t["id"]) for t in json.load(sys.stdin) if str(t.get("name","")).startswith("gl-helper-")]')"
        else
          _helpers_log_error "jq or python3 is required for --all-helpers"
          return 1
        fi

        if [ -z "$ids" ]; then
          [ "$quiet" != "1" ] && _helpers_log_info "No active gl-helper-* PATs found on $host"
          return 0
        fi

        local failed=0
        while IFS= read -r id; do
          [ -n "$id" ] || continue
          _gl_token_revoke_one "$host" "$id" "$quiet" || failed=1
        done <<EOF
$ids
EOF
        return $failed
      fi

      if [ -z "$revoke_target" ]; then
        if [ -n "${_GL_TOKEN_LAST_PAT_ID:-}" ]; then
          revoke_target="$_GL_TOKEN_LAST_PAT_ID"
          if [ -n "${_GL_TOKEN_LAST_PAT_HOST:-}" ]; then
            host="$_GL_TOKEN_LAST_PAT_HOST"
          fi
        else
          _helpers_log_error "no token specified and no PAT tracked in this shell (pass <name|id> or --all-helpers)"
          return 1
        fi
      fi

      if _gl_token_revoke_one "$host" "$revoke_target" "$quiet"; then
        if [ "$revoke_target" = "${_GL_TOKEN_LAST_PAT_ID:-}" ] || [ "$revoke_target" = "${_GL_TOKEN_LAST_PAT_NAME:-}" ]; then
          unset _GL_TOKEN_LAST_PAT_ID _GL_TOKEN_LAST_PAT_NAME _GL_TOKEN_LAST_PAT_HOST
        fi
        return 0
      fi
      return 1
      ;;

    exec)
      if [ $# -eq 0 ]; then
        _helpers_log_error "gl_token exec requires a command after -- (e.g. gl_token exec --tf -- terraform init)"
        return 1
      fi

      _gl_token_acquire "$host" "$mode" "$scopes" "$days" "$expires_at" "$token_name" "$quiet" || return 1

      local tok="$_GL_ACQ_TOKEN"
      local acq_mode="$_GL_ACQ_MODE"
      local username="$_GL_ACQ_USERNAME"
      local pat_id="$_GL_ACQ_PAT_ID"
      local pat_name="$_GL_ACQ_PAT_NAME"
      unset _GL_ACQ_TOKEN _GL_ACQ_MODE _GL_ACQ_USERNAME _GL_ACQ_PAT_ID _GL_ACQ_PAT_NAME _GL_ACQ_EXPIRES_AT

      local resolved_user=""
      if [ -n "$user_vars" ]; then
        if [ -n "$user_override" ]; then
          resolved_user="$user_override"
        elif [ "$acq_mode" = "oauth" ]; then
          resolved_user="oauth2"
        else
          resolved_user="${username:-gitlab-token}"
        fi
      fi

      local base_url=""
      if [ -n "$url_vars" ]; then
        local proto
        proto="$(_gl_token_get_api_protocol "$host")"
        base_url="${proto}://${host}/api/v4"
      fi

      if [ "$quiet" != "1" ]; then
        if [ "$acq_mode" = "pat" ]; then
          _helpers_log_info "Running command with ephemeral PAT '${pat_name}' (id=${pat_id}) on ${host}; will revoke on exit."
        else
          _helpers_log_info "Running command with glab OAuth2 token on ${host}."
        fi
      fi

      # Run in a subshell so traps and exported variables never leak into caller shell.
      (
        _gl_cleaned=0
        # shellcheck disable=SC2329
        _gl_exec_cleanup() {
          [ "$_gl_cleaned" -eq 1 ] && return 0
          _gl_cleaned=1
          if [ "$acq_mode" = "pat" ] && [ -n "$pat_id" ]; then
            _gl_token_revoke_one "$host" "$pat_id" "$quiet" || true
          fi
        }
        trap _gl_exec_cleanup EXIT
        trap '_gl_exec_cleanup; exit 130' INT
        trap '_gl_exec_cleanup; exit 143' TERM

        while IFS= read -r v; do
          [ -n "$v" ] || continue
          export "${v}=${resolved_user}"
        done <<EOF
$user_vars
EOF
        while IFS= read -r v; do
          [ -n "$v" ] || continue
          export "${v}=${tok}"
        done <<EOF
$token_vars
EOF
        while IFS= read -r v; do
          [ -n "$v" ] || continue
          export "${v}=${base_url}"
        done <<EOF
$url_vars
EOF

        "$@"
      )
      return $?
      ;;

    get)
      _gl_token_acquire "$host" "$mode" "$scopes" "$days" "$expires_at" "$token_name" "$quiet" || return 1

      local tok="$_GL_ACQ_TOKEN"
      local acq_mode="$_GL_ACQ_MODE"
      local username="$_GL_ACQ_USERNAME"
      local pat_id="$_GL_ACQ_PAT_ID"
      local pat_name="$_GL_ACQ_PAT_NAME"
      local pat_exp="$_GL_ACQ_EXPIRES_AT"
      unset _GL_ACQ_TOKEN _GL_ACQ_MODE _GL_ACQ_USERNAME _GL_ACQ_PAT_ID _GL_ACQ_PAT_NAME _GL_ACQ_EXPIRES_AT

      if [ "$acq_mode" = "pat" ] && [ -n "$pat_id" ]; then
        _GL_TOKEN_LAST_PAT_ID="$pat_id"
        _GL_TOKEN_LAST_PAT_NAME="$pat_name"
        _GL_TOKEN_LAST_PAT_HOST="$host"
      fi

      local resolved_user=""
      if [ -n "$user_vars" ]; then
        if [ -n "$user_override" ]; then
          resolved_user="$user_override"
        elif [ "$acq_mode" = "oauth" ]; then
          resolved_user="oauth2"
        else
          resolved_user="${username:-gitlab-token}"
        fi
      fi

      local base_url=""
      if [ -n "$url_vars" ]; then
        local proto
        proto="$(_gl_token_get_api_protocol "$host")"
        base_url="${proto}://${host}/api/v4"
      fi

      local all_written_vars=""
      while IFS= read -r v; do
        [ -n "$v" ] || continue
        all_written_vars="$(_gl_token_list_add "$all_written_vars" "$v")"
      done <<EOF
$user_vars
$token_vars
$url_vars
EOF

      case "$output_mode" in
        print)
          printf '%s\n' "$tok"
          ;;

        export)
          while IFS= read -r v; do
            [ -n "$v" ] || continue
            export "${v}=${resolved_user}"
            _GL_TOKEN_EXPORTED_VARS="$(_gl_token_list_add "${_GL_TOKEN_EXPORTED_VARS:-}" "$v")"
          done <<EOF
$user_vars
EOF
          while IFS= read -r v; do
            [ -n "$v" ] || continue
            export "${v}=${tok}"
            _GL_TOKEN_EXPORTED_VARS="$(_gl_token_list_add "${_GL_TOKEN_EXPORTED_VARS:-}" "$v")"
          done <<EOF
$token_vars
EOF
          while IFS= read -r v; do
            [ -n "$v" ] || continue
            export "${v}=${base_url}"
            _GL_TOKEN_EXPORTED_VARS="$(_gl_token_list_add "${_GL_TOKEN_EXPORTED_VARS:-}" "$v")"
          done <<EOF
$url_vars
EOF

          if [ "$quiet" != "1" ]; then
            local vars_msg
            vars_msg="$(_gl_token_list_join "$all_written_vars")"
            if [ "$acq_mode" = "pat" ]; then
              _helpers_log_ok "Exported ${vars_msg} (PAT '${pat_name}', id=${pat_id}, host=${host}, expires=${pat_exp} 00:00 UTC). Revoke with: gl_token revoke"
            else
              _helpers_log_ok "Exported ${vars_msg} (glab OAuth2 token, host=${host}, ~2h lifetime)."
            fi
          fi
          ;;

        env|envrc)
          local env_fmt="dotenv"
          [ "$output_mode" = "envrc" ] && env_fmt="export"

          while IFS= read -r v; do
            [ -n "$v" ] || continue
            _helpers_envfile_set "$output_file" "$v" "$resolved_user" "$env_fmt" "$write_mode" || return 1
          done <<EOF
$user_vars
EOF
          while IFS= read -r v; do
            [ -n "$v" ] || continue
            _helpers_envfile_set "$output_file" "$v" "$tok" "$env_fmt" "$write_mode" || return 1
          done <<EOF
$token_vars
EOF
          while IFS= read -r v; do
            [ -n "$v" ] || continue
            _helpers_envfile_set "$output_file" "$v" "$base_url" "$env_fmt" "$write_mode" || return 1
          done <<EOF
$url_vars
EOF

          if [ "$output_mode" = "envrc" ] && [ "$run_direnv_allow" -eq 1 ]; then
            if command -v direnv >/dev/null 2>&1; then
              direnv allow "$(dirname -- "$output_file")"
            else
              _helpers_log_warn "--direnv-allow requested but direnv is not installed"
            fi
          fi

          if [ "$quiet" != "1" ]; then
            local vars_msg
            vars_msg="$(_gl_token_list_join "$all_written_vars")"
            if [ "$acq_mode" = "pat" ]; then
              _helpers_log_ok "Wrote ${vars_msg} to ${output_file} (PAT '${pat_name}', id=${pat_id}, host=${host}, expires=${pat_exp} 00:00 UTC)."
            else
              _helpers_log_ok "Wrote ${vars_msg} to ${output_file} (glab OAuth2 token, host=${host}, ~2h lifetime)."
            fi
          fi
          ;;
      esac
      ;;
  esac
}

_gitlab2envs_usage() {
  cat <<'EOF'
Usage:
  gitlab2envs [options] [scope]
  gl_vars [options] [scope]

Exports GitLab CI/CD variables (matching scope `*` and `<scope>`, with `<scope>`
taking precedence over `*`) to `.env.gitlab` (chmod 600) and sources them into
the current shell.

Options:
  -s, --scope <scope>     Environment scope (default: $TERRAFORM_STATE or `default`)
  -i, --pick              Pick environment scope interactively via fzf
  -l, --list-scopes       List available environment scopes and exit
  -R, --repo <owner/repo> Target another GitLab repository
  -g, --group <group>     Export group variables instead of project variables
  -f, --file <path>       Output file path (default: .env.gitlab)
      --no-file           Export directly into current shell without writing a file
      --no-export         Write file only; do not export into current shell
      --dotenv            Write KEY=VALUE format (without `export`) to file
  -q, --quiet             Suppress informational messages
  -h, --help              Show this help

Examples:
  gitlab2envs                           # Uses $TERRAFORM_STATE (or `default`) -> .env.gitlab + source
  gitlab2envs production                # Scope `production` (+ `*`) -> .env.gitlab + source
  gitlab2envs --pick                    # Pick scope interactively via fzf
  gitlab2envs prod --no-file            # Export into current shell only
EOF
}

gitlab2envs() {
  _helpers_require_cmd glab || return 1
  _helpers_require_cmd jq || return 1

  local scope=""
  local pick_scope=0
  local list_scopes=0
  local repo=""
  local group=""
  local out_file=".env.gitlab"
  local write_file=1
  local do_export=1
  local dotenv_fmt=0
  local quiet=0

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _gitlab2envs_usage
        return 0
        ;;
      -s|--scope)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        scope="$2"
        shift 2
        ;;
      --scope=*)
        scope="${1#*=}"
        shift
        ;;
      -i|--pick)
        pick_scope=1
        shift
        ;;
      -l|--list-scopes)
        list_scopes=1
        shift
        ;;
      -R|--repo)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        repo="$2"
        shift 2
        ;;
      --repo=*)
        repo="${1#*=}"
        shift
        ;;
      -g|--group)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        group="$2"
        shift 2
        ;;
      --group=*)
        group="${1#*=}"
        shift
        ;;
      -f|--file)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        out_file="$2"
        shift 2
        ;;
      --file=*)
        out_file="${1#*=}"
        shift
        ;;
      --no-file)
        write_file=0
        shift
        ;;
      --no-export)
        do_export=0
        shift
        ;;
      --dotenv)
        dotenv_fmt=1
        shift
        ;;
      -q|--quiet)
        quiet=1
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: gitlab2envs --help)"
        return 1
        ;;
      *)
        if [ -z "$scope" ]; then
          scope="$1"
          shift
        else
          _helpers_log_error "unexpected argument: $1"
          return 1
        fi
        ;;
    esac
  done

  # Fetch variables using glab in current directory context (so repo is auto-detected),
  # but isolated from any exported GITLAB_TOKEN.
  local raw_json
  if [ -n "$group" ]; then
    raw_json="$(_gl_token_glab "" var export --group "$group" 2>&1)" || {
      _helpers_log_error "glab var export failed for group '$group'"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  elif [ -n "$repo" ]; then
    raw_json="$(_gl_token_glab "" var export --repo "$repo" 2>&1)" || {
      _helpers_log_error "glab var export failed for repo '$repo'"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  else
    raw_json="$(_gl_token_glab "" var export 2>&1)" || {
      _helpers_log_error "glab var export failed (are you inside a GitLab repository?)"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  fi

  local scopes_avail
  scopes_avail="$(printf '%s' "$raw_json" | jq -r '[ .[] | .environment_scope // "*" ] | unique | .[]' 2>/dev/null)" || {
    _helpers_log_error "failed to parse JSON from glab var export"
    return 1
  }

  if [ "$list_scopes" -eq 1 ]; then
    printf '%s\n' "$scopes_avail"
    return 0
  fi

  if [ "$pick_scope" -eq 1 ]; then
    _helpers_require_cmd fzf || return 1
    scope="$(printf '%s\n' "$scopes_avail" | fzf --prompt="GitLab scope> " --height=40% --layout=reverse)" || return 0
    [ -n "$scope" ] || return 0
  elif [ -z "$scope" ]; then
    scope="${TERRAFORM_STATE:-default}"
  fi

  local export_script count
  export_script="$(printf '%s' "$raw_json" | jq -r --arg scope "$scope" '
    [ .[] | select((.environment_scope // "*") == "*" or .environment_scope == $scope) ]
    | sort_by(if (.environment_scope // "*") == "*" then 0 else 1 end)
    | reduce .[] as $item ({}; .[$item.key] = $item.value)
    | to_entries[]
    | select(.key | test("^[A-Za-z_][A-Za-z0-9_]*$"))
    | "export " + .key + "=" + (.value | @sh)
  ')" || {
    _helpers_log_error "failed to render variables for scope '$scope'"
    return 1
  }

  if [ -z "$export_script" ]; then
    [ "$quiet" != "1" ] && _helpers_log_warn "No GitLab variables found for scope '${scope}' (or '*')."
    return 0
  fi

  count="$(printf '%s\n' "$export_script" | wc -l | tr -d '[:space:]')"

  if [ "$write_file" -eq 1 ]; then
    local file_content="$export_script"
    if [ "$dotenv_fmt" -eq 1 ]; then
      file_content="$(printf '%s' "$raw_json" | jq -r --arg scope "$scope" '
        [ .[] | select((.environment_scope // "*") == "*" or .environment_scope == $scope) ]
        | sort_by(if (.environment_scope // "*") == "*" then 0 else 1 end)
        | reduce .[] as $item ({}; .[$item.key] = $item.value)
        | to_entries[]
        | select(.key | test("^[A-Za-z_][A-Za-z0-9_]*$"))
        | .key + "=" + (.value | @sh)
      ')"
    fi

    local parent_dir tmp
    parent_dir="$(dirname -- "$out_file")"
    [ -d "$parent_dir" ] || mkdir -p -- "$parent_dir" || return 1
    tmp="$(mktemp "${parent_dir}/.gitlab2envs.XXXXXX")" || return 1
    chmod 600 "$tmp" 2>/dev/null || true
    printf '%s\n' "$file_content" > "$tmp" || { rm -f -- "$tmp"; return 1; }
    mv -- "$tmp" "$out_file" || { rm -f -- "$tmp"; return 1; }
  fi

  if [ "$do_export" -eq 1 ]; then
    eval "$export_script"
  fi

  if [ "$quiet" != "1" ]; then
    if [ "$write_file" -eq 1 ] && [ "$do_export" -eq 1 ]; then
      _helpers_log_ok "Loaded ${count} variable(s) for scope '${scope}' into shell and ${out_file}"
    elif [ "$write_file" -eq 1 ]; then
      _helpers_log_ok "Wrote ${count} variable(s) for scope '${scope}' to ${out_file}"
    else
      _helpers_log_ok "Exported ${count} variable(s) for scope '${scope}' into shell"
    fi
  fi
}

gl_vars() {
  gitlab2envs "$@"
}

_gl_mr_usage() {
  cat <<'EOF'
Usage:
  gl_mr [checkout|view|web|new|ls] [options]

Interactive GitLab Merge Request helper powered by `glab` + `fzf`.

Actions:
  checkout, co  (default) Pick an open MR via fzf and check it out locally
  view                    Pick an MR via fzf and print its details (`-w` opens browser)
  web                     Pick an MR via fzf and open it in the browser
  new, create             Create a new MR for the current branch (`glab mr create --fill`)
  ls                      List merge requests

Options:
  -a, --all               Include closed and merged MRs
      --mine              Only MRs authored by @me
      --review            Only MRs where @me is reviewer
  -w, --web               Open selected MR in browser
  -R, --repo <owner/repo> Target another GitLab repository
  -h, --help              Show this help

Examples:
  gl_mr                   # Pick an open MR via fzf and checkout
  gl_mr --review -w       # Pick an MR awaiting your review and open in browser
  gl_mr new               # Create MR for current branch with auto-filled title/description
EOF
}

gl_mr() {
  _helpers_require_cmd glab || return 1

  local action="checkout"
  case "${1:-}" in
    checkout|co) action="checkout"; shift ;;
    view)        action="view"; shift ;;
    web)         action="web"; shift ;;
    new|create)  action="new"; shift ;;
    ls|list)     action="ls"; shift ;;
    -h|--help|help)
      _gl_mr_usage
      return 0
      ;;
  esac

  local filter_all=0
  local filter_mine=0
  local filter_review=0
  local open_web=0
  local repo=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _gl_mr_usage
        return 0
        ;;
      -a|--all)
        filter_all=1
        shift
        ;;
      --mine)
        filter_mine=1
        shift
        ;;
      --review)
        filter_review=1
        shift
        ;;
      -w|--web)
        open_web=1
        shift
        ;;
      -R|--repo)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        repo="$2"
        shift 2
        ;;
      --repo=*)
        repo="${1#*=}"
        shift
        ;;
      --)
        shift
        break
        ;;
      *)
        if [ "$action" = "new" ]; then
          break
        fi
        _helpers_log_error "unknown option: $1 (try: gl_mr --help)"
        return 1
        ;;
    esac
  done

  if [ "$action" = "new" ]; then
    if [ -n "$repo" ]; then
      _gl_token_glab "" mr create --repo "$repo" --fill "$@"
    else
      _gl_token_glab "" mr create --fill "$@"
    fi
    return $?
  fi

  # Build `glab mr list` filter flags cleanly without shell-specific arrays
  set --
  [ -n "$repo" ] && set -- "$@" --repo "$repo"
  [ "$filter_all" -eq 1 ] && set -- "$@" --all
  [ "$filter_mine" -eq 1 ] && set -- "$@" --author=@me
  [ "$filter_review" -eq 1 ] && set -- "$@" --reviewer=@me

  if [ "$action" = "ls" ]; then
    _gl_token_glab "" mr list "$@"
    return $?
  fi

  _helpers_require_cmd jq || return 1
  _helpers_require_cmd fzf || return 1

  local mr_json rows
  if ! mr_json="$(_gl_token_glab "" mr list "$@" --output json 2>&1)"; then
    _helpers_log_error "glab mr list failed"
    printf '%s\n' "$mr_json" >&2
    return 1
  fi

  rows="$(printf '%s' "$mr_json" | jq -r '
    .[] |
    "\(.iid)\t!\(.iid)  \(.title | gsub("[\r\n\t]+"; " "))  [\(.source_branch) -> \(.target_branch)]  @\(.author.username // "-")\t\(.web_url // "")\t\(.state // "")"
  ' 2>/dev/null)"

  if [ -z "$rows" ]; then
    _helpers_log_info "No matching merge requests found."
    return 0
  fi

  local selected iid
  # shellcheck disable=SC2016
  selected="$(
    printf '%s\n' "$rows" | _GL_MR_REPO="$repo" fzf \
      --prompt="MR (${action})> " \
      --delimiter='\t' \
      --with-nth='2' \
      --height=60% \
      --layout=reverse \
      --preview='iid={1}; if [ -n "$_GL_MR_REPO" ]; then env -u GITLAB_TOKEN GLAB_CHECK_UPDATE=false GLAB_SHOW_WHATS_NEW=false glab mr view "$iid" --repo "$_GL_MR_REPO" 2>/dev/null; else env -u GITLAB_TOKEN GLAB_CHECK_UPDATE=false GLAB_SHOW_WHATS_NEW=false glab mr view "$iid" 2>/dev/null; fi' \
      --preview-window='right:50%:wrap'
  )" || return 0
  [ -n "$selected" ] || return 0

  iid="$(printf '%s' "$selected" | awk -F'\t' '{print $1}')"

  if [ "$open_web" -eq 1 ] || [ "$action" = "web" ]; then
    if [ -n "$repo" ]; then
      _gl_token_glab "" mr view --web --repo "$repo" "$iid"
    else
      _gl_token_glab "" mr view --web "$iid"
    fi
  elif [ "$action" = "view" ]; then
    if [ -n "$repo" ]; then
      _gl_token_glab "" mr view --repo "$repo" "$iid"
    else
      _gl_token_glab "" mr view "$iid"
    fi
  else
    if [ -n "$repo" ]; then
      _gl_token_glab "" mr checkout --repo "$repo" "$iid"
    else
      _gl_token_glab "" mr checkout "$iid"
    fi
  fi
}

_gl_ci_usage() {
  cat <<'EOF'
Usage:
  gl_ci [trace|status|retry|view] [options]

Inspects the latest GitLab CI/CD pipeline for the current branch (or given
branch / pipeline ID). Failed and running jobs are sorted to the top.

Actions:
  trace   (default) Pick a job (or auto-pick the sole failed job with `-f`) and stream its log
  status            Print latest pipeline and job statuses
  retry             Pick a job via fzf and retry it
  view              Open interactive `glab ci view` TUI (or browser with `-w`)

Options:
  -b, --branch <name>     Branch name (default: current git branch)
  -p, --pipeline <id>     Explicit pipeline ID
  -f, --failed            Filter to failed jobs (auto-traces if only 1 failed job)
  -w, --web               Open pipeline in browser (for `view`)
  -R, --repo <owner/repo> Target another GitLab repository
  -h, --help              Show this help

Examples:
  gl_ci                   # Pick a job from current branch's latest pipeline (failed first) and trace
  gl_ci -f                # Immediately trace the failed job on current branch
  gl_ci status            # Show pipeline & job status summary
  gl_ci retry -f          # Pick a failed job and retry it
EOF
}

gl_ci() {
  _helpers_require_cmd glab || return 1

  local action="trace"
  case "${1:-}" in
    trace|status|retry|view)
      action="$1"
      shift
      ;;
    -h|--help|help)
      _gl_ci_usage
      return 0
      ;;
  esac

  local branch=""
  local pipeline_id=""
  local failed_only=0
  local open_web=0
  local repo=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _gl_ci_usage
        return 0
        ;;
      -b|--branch)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        branch="$2"
        shift 2
        ;;
      --branch=*)
        branch="${1#*=}"
        shift
        ;;
      -p|--pipeline|--pipeline-id)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        pipeline_id="$2"
        shift 2
        ;;
      --pipeline=*|--pipeline-id=*)
        pipeline_id="${1#*=}"
        shift
        ;;
      -f|--failed)
        failed_only=1
        shift
        ;;
      -w|--web)
        open_web=1
        shift
        ;;
      -R|--repo)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        repo="$2"
        shift 2
        ;;
      --repo=*)
        repo="${1#*=}"
        shift
        ;;
      *)
        _helpers_log_error "unknown option: $1 (try: gl_ci --help)"
        return 1
        ;;
    esac
  done

  if [ "$action" = "view" ]; then
    set --
    [ -n "$repo" ] && set -- "$@" --repo "$repo"
    [ "$open_web" -eq 1 ] && set -- "$@" --web
    [ -n "$branch" ] && set -- "$@" "$branch"
    _gl_token_glab "" ci view "$@"
    return $?
  fi

  _helpers_require_cmd jq || return 1

  # Fetch pipeline + jobs metadata via `glab ci get --output json`
  set -- --output json
  [ -n "$repo" ] && set -- "$@" --repo "$repo"
  [ -n "$branch" ] && set -- "$@" --branch "$branch"
  [ -n "$pipeline_id" ] && set -- "$@" --pipeline-id "$pipeline_id"

  local pipe_json
  if ! pipe_json="$(_gl_token_glab "" ci get "$@" 2>&1)"; then
    _helpers_log_error "glab ci get failed (no pipeline found for branch?)"
    printf '%s\n' "$pipe_json" >&2
    return 1
  fi

  local pid pstatus pref purl
  pid="$(printf '%s' "$pipe_json" | jq -r '.id // empty' 2>/dev/null)"
  pstatus="$(printf '%s' "$pipe_json" | jq -r '.status // "unknown"' 2>/dev/null)"
  pref="$(printf '%s' "$pipe_json" | jq -r '.ref // ""' 2>/dev/null)"
  purl="$(printf '%s' "$pipe_json" | jq -r '.web_url // ""' 2>/dev/null)"

  local jobs_rows
  jobs_rows="$(printf '%s' "$pipe_json" | jq -r --argjson fonly "$failed_only" '
    (.jobs // [])
    | map(select($fonly == 0 or .status == "failed"))
    | sort_by(
        if .status == "failed" then 0
        elif .status == "running" then 1
        elif .status == "pending" then 2
        elif .status == "canceled" then 3
        elif .status == "manual" then 4
        else 5 end,
        .stage,
        .name
      )
    | .[]
    | "\(.id)\t[\(.status)]  \(.stage) / \(.name)  (#\(.id))\t\(.status)\t\(.name)"
  ' 2>/dev/null)"

  if [ "$action" = "status" ]; then
    printf 'Pipeline #%s  [%s]  ref=%s\n' "${pid:-?}" "$pstatus" "${pref:-?}"
    [ -n "$purl" ] && printf 'URL: %s\n' "$purl"
    if [ -n "$jobs_rows" ]; then
      printf '\nJobs:\n'
      printf '%s\n' "$jobs_rows" | awk -F'\t' '{ printf "  %s\n", $2 }'
    fi
    return 0
  fi

  if [ -z "$jobs_rows" ]; then
    if [ "$failed_only" -eq 1 ]; then
      _helpers_log_info "No failed jobs in pipeline #${pid:-?} (${pstatus})."
    else
      _helpers_log_warn "No jobs found in pipeline #${pid:-?}."
    fi
    return 0
  fi

  local job_count selected job_id
  job_count="$(printf '%s\n' "$jobs_rows" | wc -l | tr -d '[:space:]')"

  if [ "$failed_only" -eq 1 ] && [ "$job_count" = "1" ]; then
    selected="$jobs_rows"
  else
    _helpers_require_cmd fzf || return 1
    selected="$(
      printf '%s\n' "$jobs_rows" | fzf \
        --prompt="CI #${pid:-?} [${pstatus}] (${action})> " \
        --delimiter='\t' \
        --with-nth='2' \
        --height=50% \
        --layout=reverse
    )" || return 0
    [ -n "$selected" ] || return 0
  fi

  job_id="$(printf '%s' "$selected" | awk -F'\t' '{print $1}')"

  set -- "$job_id"
  [ -n "$repo" ] && set -- "$@" --repo "$repo"
  [ -n "$pid" ] && set -- "$@" --pipeline-id "$pid"

  if [ "$action" = "retry" ]; then
    _gl_token_glab "" ci retry "$@"
  else
    _gl_token_glab "" ci trace "$@"
  fi
}
