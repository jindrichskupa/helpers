#!/usr/bin/env bash
# Tests for modules/dev.sh (jwt_decode, tls_cert, ports) in both bash and zsh.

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

# Mock openssl for tls_cert
cat > "$TMP_DIR/bin/openssl" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "s_client" ]; then
  printf '%s\n' '-----BEGIN CERTIFICATE-----' 'FAKECERT' '-----END CERTIFICATE-----'
elif [ "${1:-}" = "x509" ]; then
  printf '%s\n' \
    'subject=CN = example.com' \
    'issuer=CN = Mock CA' \
    'notBefore=Jan  1 00:00:00 2026 GMT' \
    'notAfter=Dec 31 23:59:59 2026 GMT' \
    'X509v3 Subject Alternative Name:' \
    '    DNS:example.com, DNS:*.example.com'
fi
EOF
chmod +x "$TMP_DIR/bin/openssl"

# Mock lsof for ports
cat > "$TMP_DIR/bin/lsof" <<'EOF'
#!/usr/bin/env bash
printf 'COMMAND   PID   USER   FD   TYPE DEVICE SIZE/OFF NODE NAME\n'
printf 'postgres  1234  shorty 5u   IPv4 0x1    0t0      TCP  127.0.0.1:5432 (LISTEN)\n'
printf 'node      5678  shorty 9u   IPv6 0x2    0t0      TCP  *:3000 (LISTEN)\n'
EOF
chmod +x "$TMP_DIR/bin/lsof"

export PATH="$TMP_DIR/bin:$PATH"

# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"

# 1. jwt_decode from arg with Bearer prefix, from stdin, and --raw
# Header:  {"alg":"RS256","typ":"JWT"}
# Payload: {"sub":"user-42","exp":1893456000,"iat":1700000000}  (exp = 2030-01-01 UTC)
TEST_JWT="eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTQyIiwiZXhwIjoxODkzNDU2MDAwLCJpYXQiOjE3MDAwMDAwMDB9.sig"

jwt_out="$(jwt_decode "Bearer ${TEST_JWT}")"
assert_contains "jwt decodes alg" '"alg": "RS256"' "$jwt_out"
assert_contains "jwt decodes sub" '"sub": "user-42"' "$jwt_out"
assert_contains "jwt formats exp UTC" "2030-01-01 00:00:00 UTC" "$jwt_out"
assert_contains "jwt shows valid status" "valid, expires in" "$jwt_out"

raw_sub="$(printf '%s\n' "$TEST_JWT" | jwt_decode --raw | jq -r '.payload.sub')"
assert_eq "jwt --raw stdin" "user-42" "$raw_sub"

# Expired JWT (exp = 1600000000 -> 2020-09-13)
EXP_JWT="eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjE2MDAwMDAwMDB9.sig"
exp_out="$(jwt_decode "$EXP_JWT")"
assert_contains "jwt flags EXPIRED" "EXPIRED" "$exp_out"

# 2. tls_cert parses full URL and prints subject/issuer/SAN
cert_out="$(tls_cert "https://example.com/some/path")"
assert_contains "tls_cert endpoint" "Endpoint: example.com:443" "$cert_out"
assert_contains "tls_cert subject" "subject=CN = example.com" "$cert_out"
assert_contains "tls_cert SAN" "DNS:*.example.com" "$cert_out"

# 3. ports lists and filters listening sockets
ports_all="$(ports)"
assert_contains "ports shows postgres" "postgres" "$ports_all"
assert_contains "ports shows node" "node" "$ports_all"

ports_5432="$(ports 5432)"
assert_contains "ports filter matches 5432" "127.0.0.1:5432" "$ports_5432"
case "$ports_5432" in
  *"3000"*) FAIL=$((FAIL + 1)); printf 'FAIL [ports filter]: 3000 should not match 5432\n' >&2 ;;
  *) PASS=$((PASS + 1)) ;;
esac

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf 'test_dev (%s): %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
