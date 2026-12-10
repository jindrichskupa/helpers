#!/usr/bin/env bash
# Tests for modules/projects.sh (prj, prjcode, work) in both bash and zsh.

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

# Create mock directory tree: deep nested GitLab repo, GitHub repo, node_modules noise, work dirs
mkdir -p \
  "$TMP_DIR/Src/gitlab.com/org/team/sub/deep-repo/.git" \
  "$TMP_DIR/Src/gitlab.com/org/team/sub/deep-repo/node_modules/fake/.git" \
  "$TMP_DIR/Src/github.com/user/app/.git" \
  "$TMP_DIR/Work/client-a/project-1" \
  "$TMP_DIR/Work/client-b/project-2" \
  "$TMP_DIR/bin"

# Mock fzf & code
cat > "$TMP_DIR/bin/fzf" <<'EOF'
#!/usr/bin/env bash
if [ "${MOCK_FZF_CANCEL:-0}" = "1" ]; then
  exit 130
fi
query=""
for arg in "$@"; do
  case "$arg" in
    --query=*) query="${arg#*=}" ;;
  esac
done
if [ -n "$query" ]; then
  grep -F "$query" | head -n 1
else
  head -n 1
fi
EOF
chmod +x "$TMP_DIR/bin/fzf"

cat > "$TMP_DIR/bin/code" <<'EOF'
#!/usr/bin/env bash
printf 'CODE_OPENED:%s\n' "$*" > "${MOCK_CODE_LOG:?}"
EOF
chmod +x "$TMP_DIR/bin/code"

export PATH="$TMP_DIR/bin:$PATH"
export HELPERS_SRC_DIR="$TMP_DIR/Src"
export HELPERS_WORK_DIR="$TMP_DIR/Work"
export MOCK_CODE_LOG="$TMP_DIR/code.log"

# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"

# 1. _prj_list_repos finds deep nested repo & skips node_modules
repos="$(_prj_list_repos "$TMP_DIR/Src" "")"
assert_contains "finds deep gitlab repo" "gitlab.com/org/team/sub/deep-repo" "$repos"
assert_contains "finds github repo" "github.com/user/app" "$repos"
case "$repos" in
  *node_modules*) FAIL=$((FAIL + 1)); printf 'FAIL [prune node_modules]: found node_modules\n' >&2 ;;
  *) PASS=$((PASS + 1)) ;;
esac

# 2. prj jumps to matched repo
ORIG_PWD="$(pwd -P)"
prj deep-repo
assert_eq "prj cd deep-repo" "$(cd "$TMP_DIR/Src/gitlab.com/org/team/sub/deep-repo" && pwd -P)" "$(pwd -P)"

# 3. prj cancelled (Esc) stays in current dir (does NOT jump to $HOME!)
CUR_PWD="$(pwd -P)"
MOCK_FZF_CANCEL=1 prj
assert_eq "prj cancel stays in cwd" "$CUR_PWD" "$(pwd -P)"

# 4. prjcode opens editor on selected repo
prjcode user/app
assert_eq "prjcode opens app" "CODE_OPENED:$TMP_DIR/Src/github.com/user/app" "$(cat "$MOCK_CODE_LOG")"

# 5. work jumps to matched work dir
work client-b/project-2
assert_eq "work cd project-2" "$(cd "$TMP_DIR/Work/client-b/project-2" && pwd -P)" "$(pwd -P)"

cd "$ORIG_PWD" || exit 1

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf 'test_projects (%s): %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
