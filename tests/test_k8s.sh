#!/usr/bin/env bash
# Tests for modules/k8s.sh (ksecret, klogs, kexec, kctx, kns) in both bash and zsh.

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
    *"$needle"*) PASS=$((PASS + 1)) ;;
    *) FAIL=$((FAIL + 1)); printf 'FAIL [%s]: expected %s in:\n%s\n' "$label" "$needle" "$haystack" >&2 ;;
  esac
}

mkdir -p "$TMP_DIR/bin"
CTX_FILE="$TMP_DIR/cur_ctx"
NS_FILE="$TMP_DIR/cur_ns"
printf 'dev-cluster' > "$CTX_FILE"
printf 'default' > "$NS_FILE"

cat > "$TMP_DIR/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
cmd="${1:-}"; shift || true
case "$cmd" in
  get)
    kind="${1:-}"; shift || true
    case "$kind" in
      secrets)
        printf '{"items":[{"metadata":{"namespace":"app","name":"db-creds"},"type":"Opaque"}]}\n'
        ;;
      secret)
        # DB_PASS=s3cr3t! (czNjcjN0IQ==), DB_USER=admin (YWRtaW4=)
        printf '{"metadata":{"namespace":"app","name":"db-creds"},"data":{"DB_USER":"YWRtaW4=","DB_PASS":"czNjcjN0IQ=="}}\n'
        ;;
      pods)
        printf '{"items":[{"metadata":{"namespace":"app","name":"api-pod-1"},"status":{"phase":"Running"},"spec":{"containers":[{"name":"api"},{"name":"sidecar"}]}}]}\n'
        ;;
      namespaces)
        printf 'default\napp\nkube-system\n'
        ;;
      svc,pods|svc)
        printf '{"items":[{"kind":"Service","metadata":{"namespace":"app","name":"web-svc"},"spec":{"ports":[{"name":"http","port":80,"protocol":"TCP"}]}}]}\n'
        ;;
      events)
        printf 'LAST SEEN   TYPE      REASON     OBJECT       MESSAGE\n'
        printf '5m          Normal    Scheduled  pod/api-1    ok\n'
        printf '1m          Warning   BackOff    pod/api-1    crash\n'
        ;;
    esac
    ;;
  port-forward)
    printf 'PF:%s\n' "$*" > "${MOCK_K8S_LOG:?}"
    ;;
  logs)
    printf 'LOGS:%s\n' "$*" > "${MOCK_K8S_LOG:?}"
    ;;
  exec)
    printf 'EXEC:%s\n' "$*" > "${MOCK_K8S_LOG:?}"
    ;;
  config)
    sub="${1:-}"; shift || true
    case "$sub" in
      current-context) cat "${MOCK_CTX_FILE:?}" ;;
      get-contexts) printf 'dev-cluster\nprod-cluster\n' ;;
      use-context) printf '%s' "$1" > "${MOCK_CTX_FILE:?}" ;;
      view) cat "${MOCK_NS_FILE:?}" ;;
      set-context)
        for a in "$@"; do
          case "$a" in
            --namespace=*) printf '%s' "${a#*=}" > "${MOCK_NS_FILE:?}" ;;
          esac
        done
        ;;
    esac
    ;;
esac
EOF
chmod +x "$TMP_DIR/bin/kubectl"

cat > "$TMP_DIR/bin/fzf" <<'EOF'
#!/usr/bin/env bash
head -n 1
EOF
chmod +x "$TMP_DIR/bin/fzf"

export PATH="$TMP_DIR/bin:$PATH"
export MOCK_K8S_LOG="$TMP_DIR/k8s.log"
export MOCK_CTX_FILE="$CTX_FILE"
export MOCK_NS_FILE="$NS_FILE"

# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"

# 1. ksecret decodes all keys and supports --key and --json
sec_all="$(ksecret -n app db-creds 2>/dev/null)"
assert_contains "ksecret decodes DB_USER" "DB_USER=admin" "$sec_all"
assert_contains "ksecret decodes DB_PASS" "DB_PASS=s3cr3t!" "$sec_all"
assert_eq "ksecret --key single value" "s3cr3t!" "$(ksecret -n app db-creds --key DB_PASS 2>/dev/null)"
assert_eq "ksecret --json" "admin" "$(ksecret -n app db-creds --json 2>/dev/null | jq -r '.DB_USER')"

# 2. klogs picks pod + first container from multi-container pod
klogs -n app --no-follow --tail 50 >/dev/null 2>&1
klog_out="$(cat "$MOCK_K8S_LOG")"
assert_contains "klogs pod & container" "-c api -n app api-pod-1 --tail=50" "$klog_out"

# 3. kexec passes separate -c <container> args (verified in zsh!) and custom command
kexec -n app -- env >/dev/null 2>&1
kexec_out="$(cat "$MOCK_K8S_LOG")"
assert_eq "kexec exact args" "EXEC:-it -n app api-pod-1 -c api -- env" "$kexec_out"

# 4. kctx switches context and `kctx -` switches back
kctx prod-cluster >/dev/null 2>&1
assert_eq "kctx switched to prod" "prod-cluster" "$(cat "$CTX_FILE")"
kctx - >/dev/null 2>&1
assert_eq "kctx - switched back to dev" "dev-cluster" "$(cat "$CTX_FILE")"

# 5. kns switches namespace and `kns -` switches back
kns app >/dev/null 2>&1
assert_eq "kns switched to app" "app" "$(cat "$NS_FILE")"
kns - >/dev/null 2>&1
assert_eq "kns - switched back to default" "default" "$(cat "$NS_FILE")"

# 6. kpf maps privileged port 80 -> 10080 automatically, respects explicit --local-port
kpf -n app >/dev/null 2>&1
assert_eq "kpf auto-offsets port 80 to 10080" "PF:-n app --address 127.0.0.1 svc/web-svc 10080:80" "$(cat "$MOCK_K8S_LOG")"

kpf -n app --local-port 8080 >/dev/null 2>&1
assert_eq "kpf explicit local port" "PF:-n app --address 127.0.0.1 svc/web-svc 8080:80" "$(cat "$MOCK_K8S_LOG")"

# 7. kevents shows header + tail events
ev_out="$(kevents -n app --tail 1)"
assert_contains "kevents keeps header" "LAST SEEN" "$ev_out"
assert_contains "kevents keeps newest event" "BackOff" "$ev_out"

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf 'test_k8s (%s): %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
