#!/usr/bin/env bash
# Tests for modules/git.sh (clone, precommit) in both bash and zsh.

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

# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"

# 1. URL -> relative path normalization (GitHub, GitLab nested groups, SSH ports, Azure DevOps HTTPS & SSH)
assert_eq "github ssh" \
  "github.com/org/repo" \
  "$(_git_url_to_relpath "git@github.com:org/repo.git")"

assert_eq "gitlab nested groups ssh" \
  "gitlab.com/org/team/sub/repo" \
  "$(_git_url_to_relpath "git@gitlab.com:org/team/sub/repo.git")"

assert_eq "gitlab https with userinfo and trailing slash" \
  "gitlab.firma.cz/infra/platform/app" \
  "$(_git_url_to_relpath "https://oauth2@gitlab.firma.cz/infra/platform/app.git/")"

assert_eq "ssh scheme with custom port" \
  "gitlab.firma.cz/group/sub/repo" \
  "$(_git_url_to_relpath "ssh://git@gitlab.firma.cz:2222/group/sub/repo.git")"

assert_eq "azure devops https" \
  "dev.azure.com/myorg/My Project/my-repo" \
  "$(_git_url_to_relpath "https://myorg@dev.azure.com/myorg/My%20Project/_git/my-repo")"

assert_eq "azure devops ssh matches https path" \
  "dev.azure.com/myorg/My Project/my-repo" \
  "$(_git_url_to_relpath "git@ssh.dev.azure.com:v3/myorg/My%20Project/my-repo")"

assert_eq "legacy visualstudio https" \
  "contoso.visualstudio.com/proj/repo" \
  "$(_git_url_to_relpath "https://contoso.visualstudio.com/DefaultCollection/proj/_git/repo")"

assert_eq "legacy visualstudio ssh" \
  "contoso.visualstudio.com/proj/repo" \
  "$(_git_url_to_relpath "contoso@vs-ssh.visualstudio.com:v3/contoso/proj/repo")"

assert_eq "uppercase host normalized" \
  "github.com/Org/Repo" \
  "$(_git_url_to_relpath "https://GitHub.COM/Org/Repo.git")"

# 2. Path traversal rejected
if _git_url_to_relpath "https://github.com/org/../../etc/passwd" >/dev/null 2>&1; then
  FAIL=$((FAIL + 1))
  printf 'FAIL [reject traversal]: unexpectedly succeeded\n' >&2
else
  PASS=$((PASS + 1))
fi

# 3. clone --dry-run
assert_eq "clone dry-run" \
  "$TMP_DIR/Src/gitlab.com/a/b/c" \
  "$(clone --dir "$TMP_DIR/Src" --dry-run "git@gitlab.com:a/b/c.git")"

# 4. clone into existing repo just cd's into it without error
mkdir -p "$TMP_DIR/Src/github.com/acme/demo/.git"
ORIG_PWD="$(pwd)"
clone --dir "$TMP_DIR/Src" "git@github.com:acme/demo.git" >/dev/null 2>&1
assert_eq "clone existing cds into repo" "$(cd "$TMP_DIR/Src/github.com/acme/demo" && pwd -P)" "$(pwd -P)"
cd "$ORIG_PWD" || exit 1

# 5. precommit runs hook from nested subdirectory
git init -q "$TMP_DIR/hookrepo"
mkdir -p "$TMP_DIR/hookrepo/sub/dir"
cat > "$TMP_DIR/hookrepo/.git/hooks/pre-commit" <<'EOF'
#!/usr/bin/env sh
printf 'HOOK_OK:%s\n' "$(basename "$(pwd)")"
EOF
chmod +x "$TMP_DIR/hookrepo/.git/hooks/pre-commit"
hook_out="$(cd "$TMP_DIR/hookrepo/sub/dir" && precommit)"
assert_eq "precommit from subdir" "HOOK_OK:hookrepo" "$hook_out"

# 6. Worktree cleanup & gwt tests (with mock fzf that selects all lines)
mkdir -p "$TMP_DIR/bin"
cat > "$TMP_DIR/bin/fzf" <<'EOF'
#!/usr/bin/env bash
cat
EOF
chmod +x "$TMP_DIR/bin/fzf"
export PATH="$TMP_DIR/bin:$PATH"

WT_SRC="$TMP_DIR/WtSrc"
MAIN_REPO="$WT_SRC/gitlab.com/org/wtrepo"
mkdir -p "$MAIN_REPO"
git -C "$MAIN_REPO" init -q -b main
git -C "$MAIN_REPO" config user.email "test@example.com"
git -C "$MAIN_REPO" config user.name "Test"
git -C "$MAIN_REPO" config commit.gpgsign false
printf 'hello\n' > "$MAIN_REPO/README.md"
git -C "$MAIN_REPO" add README.md
git -C "$MAIN_REPO" commit -q -m "init"

# Create merged branch with a linked worktree + a dirty worktree + a detached worktree
git -C "$MAIN_REPO" worktree add -q -b feat/merged-wt "$TMP_DIR/wt-merged" main
git -C "$MAIN_REPO" worktree add -q -b feat/dirty-wt "$TMP_DIR/wt-dirty" main
printf 'uncommitted\n' > "$TMP_DIR/wt-dirty/dirty.txt"
git -C "$MAIN_REPO" worktree add -q --detach "$TMP_DIR/wt-detached" main

# 6a. git_clean_branches removes clean linked worktree first, then deletes branch; skips dirty without --force
(
  cd "$MAIN_REPO" || exit 1
  git_clean_branches --no-fetch >/dev/null 2>&1 || true
)
assert_eq "clean linked worktree removed" "0" "$([ -d "$TMP_DIR/wt-merged" ] && echo 1 || echo 0)"
assert_eq "merged branch deleted after wt removal" "0" "$(git -C "$MAIN_REPO" show-ref --verify --quiet refs/heads/feat/merged-wt && echo 1 || echo 0)"
assert_eq "dirty worktree preserved without --force" "1" "$([ -d "$TMP_DIR/wt-dirty" ] && echo 1 || echo 0)"

# 6b. git_clean_branches --force removes dirty worktree + branch
(
  cd "$MAIN_REPO" || exit 1
  git_clean_branches --no-fetch --force >/dev/null 2>&1
)
assert_eq "dirty worktree removed with --force" "0" "$([ -d "$TMP_DIR/wt-dirty" ] && echo 1 || echo 0)"
assert_eq "dirty branch deleted with --force" "0" "$(git -C "$MAIN_REPO" show-ref --verify --quiet refs/heads/feat/dirty-wt && echo 1 || echo 0)"

# 6c. git_clean_worktrees --all removes detached worktree across ~/Src
HELPERS_SRC_DIR="$WT_SRC" git_clean_worktrees --all >/dev/null 2>&1
assert_eq "detached worktree removed via --all" "0" "$([ -d "$TMP_DIR/wt-detached" ] && echo 1 || echo 0)"

# 6d. gwt add creates worktree in <repo>-wt/<branch>, gwt ls lists it, git_clean_worktrees -b cleans it + branch
(
  cd "$MAIN_REPO" || exit 1
  gwt add feat/new-wt --no-cd >/dev/null 2>&1
)
assert_eq "gwt add created worktree" "1" "$([ -d "${MAIN_REPO}-wt/feat_new-wt" ] && echo 1 || echo 0)"
gwt_ls_out="$(cd "$MAIN_REPO" && gwt ls)"
case "$gwt_ls_out" in
  *"feat/new-wt"*) PASS=$((PASS + 1)) ;;
  *) FAIL=$((FAIL + 1)); printf 'FAIL [gwt ls]: missing feat/new-wt in:\n%s\n' "$gwt_ls_out" >&2 ;;
esac
(
  cd "$MAIN_REPO" || exit 1
  git_clean_worktrees --with-branch >/dev/null 2>&1
)
assert_eq "git_clean_worktrees -b removed wt" "0" "$([ -d "${MAIN_REPO}-wt/feat_new-wt" ] && echo 1 || echo 0)"
assert_eq "git_clean_worktrees -b deleted branch" "0" "$(git -C "$MAIN_REPO" show-ref --verify --quiet refs/heads/feat/new-wt && echo 1 || echo 0)"

# 7. git_release semver calculation, safety guards, and --no-push -y tagging
assert_eq "bump first patch" "v0.1.0" "$(_git_bump_semver "" "patch")"
assert_eq "bump patch" "v0.2.2" "$(_git_bump_semver "v0.2.1" "patch")"
assert_eq "bump minor" "v0.3.0" "$(_git_bump_semver "v0.2.1" "minor")"
assert_eq "bump major" "v1.0.0" "$(_git_bump_semver "v0.2.1" "major")"
assert_eq "bump explicit without v" "v2.4.0" "$(_git_bump_semver "v0.2.1" "2.4.0")"

(
  cd "$MAIN_REPO" || exit 1
  git_release --no-push -y >/dev/null 2>&1
)
assert_eq "git_release created v0.1.0" "v0.1.0" "$(git -C "$MAIN_REPO" tag --list 'v*')"

printf 'v2\n' >> "$MAIN_REPO/README.md"
git -C "$MAIN_REPO" commit -q -am "second"
(
  cd "$MAIN_REPO" || exit 1
  git_release minor --no-push -y >/dev/null 2>&1
)
assert_eq "git_release bumped minor to v0.2.0" "v0.2.0" "$(git -C "$MAIN_REPO" tag --list 'v*' --sort=-v:refname | head -n 1)"

# Dirty tree guard rejects release without --allow-dirty
printf 'dirty\n' >> "$MAIN_REPO/README.md"
dirty_err="$(cd "$MAIN_REPO" && git_release --no-push -y 2>&1 || true)"
case "$dirty_err" in
  *"uncommitted changes"*) PASS=$((PASS + 1)) ;;
  *) FAIL=$((FAIL + 1)); printf 'FAIL [git_release dirty guard]: %s\n' "$dirty_err" >&2 ;;
esac
git -C "$MAIN_REPO" checkout -q -- README.md

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf 'test_git (%s): %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
