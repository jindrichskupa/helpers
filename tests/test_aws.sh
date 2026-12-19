#!/usr/bin/env bash
# Tests for modules/aws.sh (awspsql, awsp) in both bash and zsh.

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

cat > "$TMP_DIR/bin/aws" <<'EOF'
#!/usr/bin/env bash
set -eu
svc="${1:-}"; shift || true
cmd="${1:-}"; shift || true

case "$svc/$cmd" in
  configure/list-profiles)
    printf 'dev\nprod\n'
    ;;
  configure/get)
    printf 'eu-central-1\n'
    ;;
  sts/get-caller-identity)
    printf '{"Account":"123456789012"}\n'
    ;;
  rds/describe-db-instances)
    printf '{"DBInstances":[
      {"DBInstanceIdentifier":"pg-main","Engine":"postgres","Endpoint":{"Address":"pg-main.abc.eu-central-1.rds.amazonaws.com","Port":5432}},
      {"DBInstanceIdentifier":"mysql-skip","Engine":"mysql","Endpoint":{"Address":"mysql.abc.eu-central-1.rds.amazonaws.com","Port":3306}}
    ]}\n'
    ;;
  rds/describe-db-clusters)
    printf '{"DBClusters":[
      {"DBClusterIdentifier":"aurora-pg","Engine":"aurora-postgresql","Endpoint":"aurora.cluster-xyz.eu-central-1.rds.amazonaws.com","ReaderEndpoint":"aurora.cluster-ro-xyz.eu-central-1.rds.amazonaws.com","Port":5432}
    ]}\n'
    ;;
  rds/generate-db-auth-token)
    printf 'mock-iam-token-%s\n' "$*"
    ;;
  ssm/describe-instance-information)
    printf '{"InstanceInformationList":[{"InstanceId":"i-0bastion123","IPAddress":"10.0.1.5","ComputerName":"ip-10-0-1-5","PlatformName":"Amazon Linux"}]}\n'
    ;;
  ec2/describe-instances)
    printf '{"Reservations":[{"Instances":[{"InstanceId":"i-0bastion123","Tags":[{"Key":"Name","Value":"prod-bastion"}]}]}]}\n'
    ;;
  ssm/start-session)
    printf 'SSM_ARGS=%s\n' "$*" > "${MOCK_SSM_LOG:?}"
    ;;
  *)
    echo "Unexpected aws call: $svc $cmd $*" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$TMP_DIR/bin/aws"

cat > "$TMP_DIR/bin/psql" <<'EOF'
#!/usr/bin/env bash
printf 'ARGS=%s | PGPASSWORD=%s\n' "$*" "${PGPASSWORD:-}" > "${MOCK_PSQL_LOG:?}"
EOF
chmod +x "$TMP_DIR/bin/psql"

cat > "$TMP_DIR/bin/fzf" <<'EOF'
#!/usr/bin/env bash
print_query=0
for arg in "$@"; do
  [ "$arg" = "--print-query" ] && print_query=1
done
first="$(head -n 1)"
if [ "$print_query" -eq 1 ]; then
  printf '\n%s\n' "$first"
else
  printf '%s\n' "$first"
fi
EOF
chmod +x "$TMP_DIR/bin/fzf"

export PATH="$TMP_DIR/bin:$PATH"
export MOCK_PSQL_LOG="$TMP_DIR/psql.log"

# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"

# 1. Endpoint listing merges instances & Aurora clusters (writer + reader) and filters out mysql
eps="$(_aws_list_pg_endpoints "prod" "eu-central-1" 0)"
assert_contains "lists pg instance" "pg-main.abc.eu-central-1.rds.amazonaws.com" "$eps"
assert_contains "lists aurora writer" "aurora.cluster-xyz.eu-central-1.rds.amazonaws.com" "$eps"
assert_contains "lists aurora reader" "aurora.cluster-ro-xyz.eu-central-1.rds.amazonaws.com" "$eps"
case "$eps" in
  *mysql-skip*) FAIL=$((FAIL + 1)); printf 'FAIL [filter mysql]: mysql was included\n' >&2 ;;
  *) PASS=$((PASS + 1)) ;;
esac

# 2. awspsql connects via PGPASSWORD env (never in psql argv!) and supports --local tunnel port
awspsql -p prod -u iam_jindrich.skupa -d appdb -H pg-main.abc.eu-central-1.rds.amazonaws.com --local 15432 >/dev/null 2>&1
psql_log="$(cat "$MOCK_PSQL_LOG")"
assert_contains "psql connects to localhost:15432" "host=localhost port=15432 sslmode=require dbname=appdb user=iam_jindrich.skupa" "$psql_log"
assert_contains "token generated against real RDS endpoint" "PGPASSWORD=mock-iam-token---hostname pg-main.abc.eu-central-1.rds.amazonaws.com --port 5432 --profile prod --region eu-central-1 --username iam_jindrich.skupa" "$psql_log"
case "$psql_log" in
  *"password="*) FAIL=$((FAIL + 1)); printf 'FAIL [no password in argv]: found password= in psql args\n' >&2 ;;
  *) PASS=$((PASS + 1)) ;;
esac

# 3. awspsql --token-only prints raw IAM token
tok="$(awspsql -p prod -u iam_jindrich.skupa -H pg-main.abc.eu-central-1.rds.amazonaws.com --token-only 2>/dev/null)"
assert_contains "token-only outputs token" "mock-iam-token---hostname pg-main.abc.eu-central-1.rds.amazonaws.com" "$tok"

# 4. awsp switches profile + region and --unset clears them
awsp prod >/dev/null 2>&1
assert_eq "awsp sets AWS_PROFILE" "prod" "$AWS_PROFILE"
assert_eq "awsp sets AWS_REGION" "eu-central-1" "$AWS_REGION"
awsp --unset >/dev/null 2>&1
assert_eq "awsp unset profile" "" "${AWS_PROFILE:-}"
assert_eq "awsp unset region" "" "${AWS_REGION:-}"

# 5. awstunnel lists SSM instances with EC2 Name tag and calls ssm start-session with remote host JSON
export MOCK_SSM_LOG="$TMP_DIR/ssm.log"
ssm_list="$(_aws_list_ssm_instances "prod" "eu-central-1")"
assert_contains "ssm list joins EC2 Name tag" "i-0bastion123	prod-bastion" "$ssm_list"
awstunnel -p prod -l 15432 >/dev/null 2>&1
ssm_log="$(cat "$MOCK_SSM_LOG")"
assert_contains "awstunnel target instance" "--target i-0bastion123" "$ssm_log"
assert_contains "awstunnel port forward doc" "AWS-StartPortForwardingSessionToRemoteHost" "$ssm_log"
assert_contains "awstunnel local port 15432" '"localPortNumber":["15432"]' "$ssm_log"
assert_contains "awstunnel remote host" 'pg-main.abc.eu-central-1.rds.amazonaws.com' "$ssm_log"

# 6. creds_login lists expired credentials first and runs `creds login --credential <name>`
cat > "$TMP_DIR/bin/creds" <<'EOF'
#!/usr/bin/env bash
set -eu
while [ "${1:-}" = "-q" ]; do shift; done
cmd="${1:-}"; shift || true
case "$cmd" in
  list)
    printf '[{"name":"alpha-ok","status":"valid","provider":"aws-idc-sso","expires_at":"2026-12-20T00:00:00Z"},{"name":"zeta-exp","status":"expired","provider":"aws-idc-sso","expires_at":"2026-12-18T00:00:00Z"}]\n'
    ;;
  login)
    printf 'LOGIN:%s\n' "$*" >> "${MOCK_CREDS_LOG:?}"
    ;;
esac
EOF
chmod +x "$TMP_DIR/bin/creds"
export MOCK_CREDS_LOG="$TMP_DIR/creds.log"
: > "$MOCK_CREDS_LOG"

ls_first="$(creds_login --ls | sed -n '2p')"
assert_contains "creds_login sorts expired first" "zeta-exp" "$ls_first"

creds_login --all-expired >/dev/null 2>&1
creds_log="$(cat "$MOCK_CREDS_LOG")"
assert_contains "creds_login --all-expired logs in zeta-exp" "LOGIN:--credential zeta-exp" "$creds_log"
case "$creds_log" in
  *"alpha-ok"*) FAIL=$((FAIL + 1)); printf 'FAIL [creds_login skips valid]: logged into alpha-ok\n' >&2 ;;
  *) PASS=$((PASS + 1)) ;;
esac

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf 'test_aws (%s): %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
