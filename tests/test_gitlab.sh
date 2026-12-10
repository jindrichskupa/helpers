#!/usr/bin/env bash
# End-to-end test suite for init.sh, lib/envfile.sh, and modules/gitlab.sh.
# Designed to run under both bash and zsh:
#   bash tests/test_gitlab.sh
#   zsh  tests/test_gitlab.sh

set -u

if [ -n "${ZSH_VERSION:-}" ]; then
  SCRIPT_DIR="${${(%):-%x}:A:h}"
else
  SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fi
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT

PASS=0
FAIL=0

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL [%s]: expected=%s actual=%s\n' "$label" "$expected" "$actual" >&2
  fi
}

assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  case "$haystack" in
    *"$needle"*)
      PASS=$((PASS + 1))
      ;;
    *)
      FAIL=$((FAIL + 1))
      printf 'FAIL [%s]: expected substring %s in:\n%s\n' "$label" "$needle" "$haystack" >&2
      ;;
  esac
}

# Create mock glab in TMP_DIR/bin
mkdir -p "$TMP_DIR/bin" "$TMP_DIR/state"
MOCK_LOG="$TMP_DIR/state/glab.log"
: > "$MOCK_LOG"

cat > "$TMP_DIR/bin/glab" <<'EOF'
#!/usr/bin/env bash
set -eu

LOG="${MOCK_GLAB_LOG:?}"
printf 'ARGS=%s | GITLAB_HOST=%s | GITLAB_TOKEN=%s\n' "$*" "${GITLAB_HOST:-}" "${GITLAB_TOKEN:-}" >> "$LOG"

if [ -n "${GITLAB_TOKEN:-}" ]; then
  echo "ERROR: GITLAB_TOKEN leaked into glab!" >&2
  exit 99
fi

cmd="${1:-}"
shift || true

case "$cmd" in
  api)
    host="${GITLAB_HOST:-gitlab.com}"
    endpoint=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --hostname) host="$2"; shift 2 ;;
        *) endpoint="$1"; shift ;;
      esac
    done
    if [ "$endpoint" = "/user" ]; then
      if [ "$host" = "gitlab.admin.local" ]; then
        printf '{"id":42,"username":"jindrich","is_admin":true}\n'
      else
        printf '{"id":7,"username":"jindrich","is_admin":false}\n'
      fi
      exit 0
    elif [ "$endpoint" = "projects/:fullpath" ]; then
      printf '{"id":777,"path_with_namespace":"org/infra"}\n'
      exit 0
    fi
    ;;

  var)
    sub="${1:-}"; shift || true
    if [ "$sub" = "export" ]; then
      printf '[
        {"key":"SHARED_VAR","value":"from-star","environment_scope":"*"},
        {"key":"OVERRIDE_ME","value":"star-val","environment_scope":"*"},
        {"key":"OVERRIDE_ME","value":"prod-val","environment_scope":"prod"},
        {"key":"SPECIAL_CHARS","value":"a $b '\''c'\'' \\"d\\"","environment_scope":"prod"},
        {"key":"STAGING_ONLY","value":"nope","environment_scope":"staging"}
      ]\n'
      exit 0
    fi
    ;;

  mr)
    sub="${1:-}"; shift || true
    case "$sub" in
      list)
        printf '[{"iid":42,"title":"Add feature X","source_branch":"feat/x","target_branch":"main","state":"opened","author":{"username":"jindrich"},"web_url":"https://gitlab.com/org/repo/-/merge_requests/42"}]\n'
        exit 0
        ;;
      checkout|view|create)
        printf 'MR_%s:%s\n' "$sub" "$*" > "${MOCK_MR_LOG:?}"
        exit 0
        ;;
    esac
    ;;

  ci)
    sub="${1:-}"; shift || true
    case "$sub" in
      get)
        printf '{"id":888,"status":"failed","ref":"feat/x","web_url":"https://gitlab.com/org/repo/-/pipelines/888","jobs":[{"id":11,"name":"lint","stage":"test","status":"success"},{"id":22,"name":"unit","stage":"test","status":"failed"}]}\n'
        exit 0
        ;;
      trace|retry|view)
        printf 'CI_%s:%s\n' "$sub" "$*" > "${MOCK_CI_LOG:?}"
        exit 0
        ;;
    esac
    ;;

  config)
    sub="${1:-}"; shift || true
    key="${1:-}"; shift || true
    host="${GITLAB_HOST:-}"
    while [ $# -gt 0 ]; do
      case "$1" in
        --host) host="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "$sub" = "get" ] && [ "$key" = "token" ]; then
      if [ "${MOCK_KEYRING_ONLY:-0}" = "1" ]; then
        exit 0
      fi
      printf 'gloas-oauth-token-%s\n' "${host:-default}"
      exit 0
    elif [ "$sub" = "get" ] && [ "$key" = "api_protocol" ]; then
      printf 'https\n'
      exit 0
    elif [ "$sub" = "get" ] && [ "$key" = "host" ]; then
      printf 'gitlab.com\n'
      exit 0
    elif [ "$sub" = "path" ]; then
      printf '%s\n' "${MOCK_CONFIG_PATH:-/nonexistent}"
      exit 0
    fi
    ;;

  auth)
    sub="${1:-}"; shift || true
    host="${GITLAB_HOST:-gitlab.com}"
    while [ $# -gt 0 ]; do
      case "$1" in
        --hostname) host="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "$sub" = "status" ]; then
      printf '  ✓ Token found in keyring: gloas-keyring-token-%s\n' "$host" >&2
      exit 0
    fi
    ;;

  token)
    sub="${1:-}"; shift || true
    case "$sub" in
      create)
        if [ "${GITLAB_HOST:-}" != "gitlab.admin.local" ]; then
          echo "403 Forbidden: scopes must be k8s_proxy" >&2
          exit 1
        fi
        printf '{"id":9001,"name":"gl-helper-test","token":"glpat-ephemeral-secret-123","expires_at":"2026-12-11","scopes":["api"]}\n'
        exit 0
        ;;
      revoke)
        printf 'REVOKED:%s:%s\n' "${GITLAB_HOST:-}" "${@: -1}" >> "${MOCK_REVOKE_LOG:?}"
        printf 'Revoked token %s\n' "${@: -1}"
        exit 0
        ;;
      list)
        printf '[{"id":101,"name":"gl-helper-a"},{"id":102,"name":"gl-helper-b"},{"id":103,"name":"keep-me"}]\n'
        exit 0
        ;;
    esac
    ;;
esac

echo "Unexpected mock glab call: $cmd $*" >&2
exit 2
EOF
chmod +x "$TMP_DIR/bin/glab"

export PATH="$TMP_DIR/bin:$PATH"
export MOCK_GLAB_LOG="$MOCK_LOG"
export MOCK_REVOKE_LOG="$TMP_DIR/state/revoked.log"
: > "$MOCK_REVOKE_LOG"

# 1. Source init.sh
# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"
assert_eq "HELPERS_DIR resolved" "$REPO_ROOT" "$HELPERS_DIR"

# 2. Host URL parsing
assert_eq "parse scp host" "gitlab.company.cz" "$(_gl_token_extract_host_from_url "git@gitlab.company.cz:team/infra.git")"
assert_eq "parse ssh port host" "gitlab.company.cz" "$(_gl_token_extract_host_from_url "ssh://git@gitlab.company.cz:2222/team/infra.git")"
assert_eq "parse https host" "gitlab.com" "$(_gl_token_extract_host_from_url "https://user@gitlab.com/team/infra.git")"

# 3. Default preset (`gitlab`) on admin host + isolation from pre-existing GITLAB_TOKEN
export GITLAB_TOKEN="stale-token-that-must-not-leak"
gl_token --host gitlab.admin.local --quiet
assert_eq "default gitlab preset GITLAB_TOKEN" "glpat-ephemeral-secret-123" "$GITLAB_TOKEN"
assert_eq "default gitlab preset does not set TF_HTTP_PASSWORD" "" "${TF_HTTP_PASSWORD:-}"

# 4. Revoke last tracked PAT
gl_token revoke --quiet
assert_contains "revoke last PAT logged" "REVOKED:gitlab.admin.local:9001" "$(cat "$MOCK_REVOKE_LOG")"

# 5. Preset `--for tf-state` (shorthand `--tf`) sets ONLY TF_HTTP_* (does NOT set GITLAB_TOKEN!)
gl_token unset >/dev/null 2>&1
gl_token --host gitlab.admin.local --for tf-state --quiet
assert_eq "tf-state leaves GITLAB_TOKEN unset" "" "${GITLAB_TOKEN:-}"
assert_eq "tf-state sets TF_HTTP_USERNAME" "jindrich" "$TF_HTTP_USERNAME"
assert_eq "tf-state sets TF_HTTP_PASSWORD" "glpat-ephemeral-secret-123" "$TF_HTTP_PASSWORD"

# 6. Preset `--for tf-all` sets TF_HTTP_* + GITLAB_TOKEN + GITLAB_BASE_URL
gl_token unset >/dev/null 2>&1
gl_token --host gitlab.admin.local --for tf-all --quiet
assert_eq "tf-all GITLAB_TOKEN" "glpat-ephemeral-secret-123" "$GITLAB_TOKEN"
assert_eq "tf-all TF_HTTP_USERNAME" "jindrich" "$TF_HTTP_USERNAME"
assert_eq "tf-all TF_HTTP_PASSWORD" "glpat-ephemeral-secret-123" "$TF_HTTP_PASSWORD"
assert_eq "tf-all GITLAB_BASE_URL" "https://gitlab.admin.local/api/v4" "$GITLAB_BASE_URL"

# 7. Preset `--for tf-var` sets TF_VAR_gitlab_token only
gl_token unset >/dev/null 2>&1
gl_token --host gitlab.com --for tf-var --quiet
assert_eq "tf-var sets TF_VAR_gitlab_token" "gloas-oauth-token-gitlab.com" "$TF_VAR_gitlab_token"
assert_eq "tf-var leaves GITLAB_TOKEN unset" "" "${GITLAB_TOKEN:-}"

# 8. Custom `--var TF_PASSWORD --user-var TF_USERNAME` sets ONLY requested vars, and `unset` clears them!
gl_token unset >/dev/null 2>&1
gl_token --host gitlab.com --var TF_PASSWORD --user-var TF_USERNAME --quiet
assert_eq "custom var TF_PASSWORD" "gloas-oauth-token-gitlab.com" "$TF_PASSWORD"
assert_eq "custom user-var TF_USERNAME" "oauth2" "$TF_USERNAME"
assert_eq "custom var leaves GITLAB_TOKEN unset" "" "${GITLAB_TOKEN:-}"
gl_token unset >/dev/null 2>&1
assert_eq "unset clears custom TF_PASSWORD" "" "${TF_PASSWORD:-}"
assert_eq "unset clears custom TF_USERNAME" "" "${TF_USERNAME:-}"

# 9. Keyring fallback when config get token is empty
MOCK_KEYRING_ONLY=1 gl_token --host gitlab.com --mode oauth --quiet
assert_eq "keyring fallback token" "gloas-keyring-token-gitlab.com" "$GITLAB_TOKEN"

# 10. Non-admin forced --mode pat fails gracefully; unknown preset fails gracefully
err_out="$(gl_token --host gitlab.com --mode pat 2>&1 || true)"
assert_contains "non-admin pat warning" "k8s_proxy" "$err_out"
bad_preset_out="$(gl_token --for nonexistent 2>&1 || true)"
assert_contains "unknown preset error" "unknown preset" "$bad_preset_out"

# 11. --env upsert with preset + extra custom var and permissions
ENV_FILE="$TMP_DIR/.env.gitlab"
printf 'OTHER_VAR=keep\nTF_PASSWORD=old-value\n# comment' > "$ENV_FILE"
gl_token --host gitlab.admin.local --for tf-state --var TF_PASSWORD --env "$ENV_FILE" --quiet
env_content="$(cat "$ENV_FILE")"
assert_contains "env preserves OTHER_VAR" "OTHER_VAR=keep" "$env_content"
assert_contains "env upserts TF_PASSWORD" "TF_PASSWORD=glpat-ephemeral-secret-123" "$env_content"
assert_contains "env adds TF_HTTP_USERNAME" "TF_HTTP_USERNAME=jindrich" "$env_content"
assert_contains "env adds TF_HTTP_PASSWORD" "TF_HTTP_PASSWORD=glpat-ephemeral-secret-123" "$env_content"
assert_eq "env no duplicate TF_PASSWORD" "1" "$(grep -c '^TF_PASSWORD=' "$ENV_FILE")"
assert_eq "env does not add GITLAB_TOKEN for tf-state" "0" "$(grep -c '^GITLAB_TOKEN=' "$ENV_FILE" || true)"

# Fresh .env file gets 0600 perms
FRESH_ENV="$TMP_DIR/.env.fresh"
gl_token --host gitlab.com --mode oauth --var TF_PASSWORD --env "$FRESH_ENV" --quiet
perms="$(stat -c '%a' "$FRESH_ENV" 2>/dev/null || stat -f '%Lp' "$FRESH_ENV")"
assert_eq "fresh env file mode 600" "600" "$perms"
assert_eq "fresh env file content" "TF_PASSWORD=gloas-oauth-token-gitlab.com" "$(cat "$FRESH_ENV")"

# 12. --envrc format and upsert
ENVRC_FILE="$TMP_DIR/.envrc"
printf 'export GITLAB_TOKEN=stale\n' > "$ENVRC_FILE"
gl_token --host gitlab.com --mode oauth --envrc "$ENVRC_FILE" --quiet
assert_eq "envrc export line" "export GITLAB_TOKEN=gloas-oauth-token-gitlab.com" "$(cat "$ENVRC_FILE")"

# 13. --print does not alter shell env
gl_token unset >/dev/null 2>&1
printed="$(gl_token --host gitlab.com --mode oauth --print --quiet)"
assert_eq "print raw token" "gloas-oauth-token-gitlab.com" "$printed"
assert_eq "print leaves GITLAB_TOKEN unset" "" "${GITLAB_TOKEN:-}"

# 14. gl_token exec with `--for tf-state` runs with TF_HTTP_* only, keeps parent clean, auto-revokes PAT
: > "$MOCK_REVOKE_LOG"
exec_out="$(gl_token exec --host gitlab.admin.local --for tf-state --quiet -- sh -c 'printf "%s|%s|%s" "${GITLAB_TOKEN:-}" "$TF_HTTP_USERNAME" "$TF_HTTP_PASSWORD"')"
assert_eq "exec child env" "|jindrich|glpat-ephemeral-secret-123" "$exec_out"
assert_eq "exec parent stays clean" "" "${TF_HTTP_PASSWORD:-}"
assert_contains "exec auto-revoked PAT" "REVOKED:gitlab.admin.local:9001" "$(cat "$MOCK_REVOKE_LOG")"

# 15. revoke --all-helpers revokes multiple gl-helper-* tokens (bash + zsh newline splitting test)
: > "$MOCK_REVOKE_LOG"
gl_token revoke --host gitlab.admin.local --all-helpers --quiet
revoked_all="$(cat "$MOCK_REVOKE_LOG")"
assert_contains "revoke all 101" "REVOKED:gitlab.admin.local:101" "$revoked_all"
assert_contains "revoke all 102" "REVOKED:gitlab.admin.local:102" "$revoked_all"
case "$revoked_all" in
  *":103"*)
    FAIL=$((FAIL + 1))
    printf 'FAIL [revoke all skipped 103]: unexpectedly revoked 103\n' >&2
    ;;
  *)
    PASS=$((PASS + 1))
    ;;
esac

# 16. hosts parsing & presets listing
cat > "$TMP_DIR/config.yml" <<'EOF'
hosts:
    gitlab.com:
        api_protocol: https
    gitlab.company.cz:
        api_protocol: https
EOF
hosts_out="$(MOCK_CONFIG_PATH="$TMP_DIR/config.yml" gl_token hosts)"
assert_contains "hosts lists gitlab.com" "gitlab.com" "$hosts_out"
assert_contains "hosts lists self-hosted" "gitlab.company.cz" "$hosts_out"
assert_contains "presets lists tf-state" "tf-state" "$(gl_token presets)"

# 17. gitlab2envs scope precedence (prod overrides *), safe quoting, chmod 600, list-scopes
G2E_FILE="$TMP_DIR/.env.gitlab.test"
scopes_out="$(gitlab2envs --list-scopes)"
assert_contains "gitlab2envs lists prod scope" "prod" "$scopes_out"
assert_contains "gitlab2envs lists staging scope" "staging" "$scopes_out"

unset SHARED_VAR OVERRIDE_ME SPECIAL_CHARS STAGING_ONLY
gitlab2envs prod --file "$G2E_FILE" --quiet
assert_eq "gitlab2envs loads * var" "from-star" "$SHARED_VAR"
assert_eq "gitlab2envs scope overrides *" "prod-val" "$OVERRIDE_ME"
assert_eq "gitlab2envs safe quotes special chars" "a \$b 'c' \"d\"" "$SPECIAL_CHARS"
assert_eq "gitlab2envs skips other scope" "" "${STAGING_ONLY:-}"
g2e_perms="$(stat -c '%a' "$G2E_FILE" 2>/dev/null || stat -f '%Lp' "$G2E_FILE")"
assert_eq "gitlab2envs file mode 600" "600" "$g2e_perms"

# 18. tf_gl_init resolves project ID, builds backend-config flags, and runs inside gl_token exec
cat > "$TMP_DIR/bin/terraform" <<'EOF'
#!/usr/bin/env bash
printf 'TF_ARGS=%s | USER=%s | PASS=%s\n' "$*" "${TF_HTTP_USERNAME:-}" "${TF_HTTP_PASSWORD:-}" > "${MOCK_TF_LOG:?}"
EOF
chmod +x "$TMP_DIR/bin/terraform"
export MOCK_TF_LOG="$TMP_DIR/state/tf.log"
: > "$MOCK_REVOKE_LOG"
tf_gl_init --host gitlab.admin.local --state prod --reconfigure >/dev/null 2>&1
tf_log="$(cat "$MOCK_TF_LOG")"
assert_contains "tf_gl_init state address" "address=https://gitlab.admin.local/api/v4/projects/777/terraform/state/prod" "$tf_log"
assert_contains "tf_gl_init passes reconfigure" "-reconfigure" "$tf_log"
assert_contains "tf_gl_init passes TF_HTTP_USERNAME" "USER=jindrich" "$tf_log"
assert_contains "tf_gl_init passes TF_HTTP_PASSWORD" "PASS=glpat-ephemeral-secret-123" "$tf_log"
assert_contains "tf_gl_init auto-revoked PAT" "REVOKED:gitlab.admin.local:9001" "$(cat "$MOCK_REVOKE_LOG")"

# 19. gl_mr and gl_ci
cat > "$TMP_DIR/bin/fzf" <<'EOF'
#!/usr/bin/env bash
head -n 1
EOF
chmod +x "$TMP_DIR/bin/fzf"
export MOCK_MR_LOG="$TMP_DIR/state/mr.log"
export MOCK_CI_LOG="$TMP_DIR/state/ci.log"

gl_mr checkout >/dev/null 2>&1
assert_eq "gl_mr checkout picks iid 42" "MR_checkout:42" "$(cat "$MOCK_MR_LOG")"
gl_mr web >/dev/null 2>&1
assert_eq "gl_mr web opens iid 42" "MR_view:--web 42" "$(cat "$MOCK_MR_LOG")"
gl_mr new --draft >/dev/null 2>&1
assert_eq "gl_mr new passes --fill and extra args" "MR_create:--fill --draft" "$(cat "$MOCK_MR_LOG")"

ci_status_out="$(gl_ci status)"
assert_contains "gl_ci status shows pipeline" "Pipeline #888  [failed]" "$ci_status_out"
assert_contains "gl_ci status lists failed job first" "[failed]  test / unit  (#22)" "$ci_status_out"

# `-f` with single failed job auto-traces job #22 directly without needing fzf
gl_ci -f >/dev/null 2>&1
assert_eq "gl_ci -f auto-traces sole failed job" "CI_trace:22 --pipeline-id 888" "$(cat "$MOCK_CI_LOG")"

gl_ci retry -f >/dev/null 2>&1
assert_eq "gl_ci retry -f retries job 22" "CI_retry:22 --pipeline-id 888" "$(cat "$MOCK_CI_LOG")"

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf '%s: %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
