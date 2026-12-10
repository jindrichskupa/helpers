#!/usr/bin/env bash
# Tests for modules/terraform.sh (tf_state, tf_clean) in both bash and zsh.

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

cat > "$TMP_DIR/bin/terraform" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = "state" ]; then
  case "${2:-}" in
    list)
      printf 'aws_s3_bucket.logs\nmodule.vpc.aws_vpc.main\n'
      ;;
    show)
      printf 'SHOW:%s\n' "${3:-}"
      ;;
    rm)
      printf 'RM:%s\n' "${3:-}" >> "${MOCK_TF_STATE_LOG:?}"
      ;;
  esac
fi
EOF
chmod +x "$TMP_DIR/bin/terraform"

cat > "$TMP_DIR/bin/fzf" <<'EOF'
#!/usr/bin/env bash
head -n 1
EOF
chmod +x "$TMP_DIR/bin/fzf"

export PATH="$TMP_DIR/bin:$PATH"
export MOCK_TF_STATE_LOG="$TMP_DIR/tf_state.log"
: > "$MOCK_TF_STATE_LOG"

# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"

# 1. tf_state show & print & rm -y
assert_eq "tf_state show" "SHOW:aws_s3_bucket.logs" "$(tf_state show)"
assert_eq "tf_state print" "aws_s3_bucket.logs" "$(tf_state print)"
tf_state rm -y
assert_contains "tf_state rm executed" "RM:aws_s3_bucket.logs" "$(cat "$MOCK_TF_STATE_LOG")"

# 2. tf_clean dry-run keeps files; tf_clean -r -y removes caches while preserving .git and .tf files
CLEAN_DIR="$TMP_DIR/tfproj"
mkdir -p \
  "$CLEAN_DIR/.git" \
  "$CLEAN_DIR/.terraform/providers" \
  "$CLEAN_DIR/.infracost/terraform_modules" \
  "$CLEAN_DIR/envs/prod/.terragrunt-cache/abc"
printf 'resource {}\n' > "$CLEAN_DIR/main.tf"
printf 'plan\n' > "$CLEAN_DIR/envs/prod/out.tfplan"

tf_clean -r --dry-run "$CLEAN_DIR" >/dev/null 2>&1
assert_eq "dry-run keeps .terraform" "1" "$([ -d "$CLEAN_DIR/.terraform" ] && echo 1 || echo 0)"

tf_clean -r -y "$CLEAN_DIR" >/dev/null 2>&1
assert_eq "tf_clean removed .terraform" "0" "$([ -d "$CLEAN_DIR/.terraform" ] && echo 1 || echo 0)"
assert_eq "tf_clean removed .infracost" "0" "$([ -d "$CLEAN_DIR/.infracost" ] && echo 1 || echo 0)"
assert_eq "tf_clean removed .terragrunt-cache" "0" "$([ -d "$CLEAN_DIR/envs/prod/.terragrunt-cache" ] && echo 1 || echo 0)"
assert_eq "tf_clean removed .tfplan" "0" "$([ -f "$CLEAN_DIR/envs/prod/out.tfplan" ] && echo 1 || echo 0)"
assert_eq "tf_clean preserved .git" "1" "$([ -d "$CLEAN_DIR/.git" ] && echo 1 || echo 0)"
assert_eq "tf_clean preserved main.tf" "1" "$([ -f "$CLEAN_DIR/main.tf" ] && echo 1 || echo 0)"

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf 'test_terraform (%s): %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
