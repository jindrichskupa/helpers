#!/usr/bin/env bash
# Tests for XDG config loading, helpers config commands, and user custom modules
# under both bash and zsh.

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

export HELPERS_CONFIG_DIR="$TMP_DIR/xdg-helpers"
unset HELPERS_CONFIG_FILE HELPERS_SRC_DIR HELPERS_SRC_OLD_DIR HELPERS_AWSPSQL_USERS HELPERS_AWS_DEFAULT_REGION

# 1. Source init.sh with fresh (non-existent) config dir
# shellcheck source=/dev/null
. "$REPO_ROOT/init.sh"
assert_eq "helpers config path" "$TMP_DIR/xdg-helpers/config.sh" "$(helpers config path)"

# 2. helpers config init creates config.sh from template with 0600 perms
helpers config init >/dev/null 2>&1
assert_eq "config.sh created" "1" "$([ -f "$TMP_DIR/xdg-helpers/config.sh" ] && echo 1 || echo 0)"
perms="$(stat -c '%a' "$TMP_DIR/xdg-helpers/config.sh" 2>/dev/null || stat -f '%Lp' "$TMP_DIR/xdg-helpers/config.sh")"
assert_eq "config.sh mode 600" "600" "$perms"

# 3. Custom settings in config.sh + custom user module load on helpers reload
cat > "$TMP_DIR/xdg-helpers/config.sh" <<EOF
export HELPERS_SRC_DIR="$TMP_DIR/MyCode"
export HELPERS_AWSPSQL_USERS="alice:bob"
export HELPERS_AWS_DEFAULT_REGION="us-east-1"
export HELPERS_GIT_PROTECTED_BRANCHES="main:release"
EOF

mkdir -p "$TMP_DIR/xdg-helpers/modules"
cat > "$TMP_DIR/xdg-helpers/modules/company.sh" <<'EOF'
# @cmd company_ping - Custom private company helper
company_ping() {
  printf 'PONG\n'
}
EOF

helpers reload
assert_eq "loaded HELPERS_SRC_DIR from config" "$TMP_DIR/MyCode" "$HELPERS_SRC_DIR"
assert_eq "loaded HELPERS_AWSPSQL_USERS from config" "alice:bob" "$HELPERS_AWSPSQL_USERS"
assert_eq "loaded HELPERS_AWS_DEFAULT_REGION" "us-east-1" "$(_aws_resolve_region "nonexistent-profile-xyz")"
assert_eq "custom user module loaded" "PONG" "$(company_ping)"
assert_contains "helpers list shows user module" "[user:company]" "$(helpers list)"
assert_contains "helpers list shows user cmd" "company_ping" "$(helpers list)"
assert_contains "helpers config show displays custom users" "alice:bob" "$(helpers config show)"

# 4. Protected branch config respected
if _git_is_protected_branch "release"; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL [custom protected branch]: release was not protected\n' >&2
fi
if _git_is_protected_branch "develop"; then
  FAIL=$((FAIL + 1))
  printf 'FAIL [custom protected branch]: develop should not be protected\n' >&2
else
  PASS=$((PASS + 1))
fi

# 5. prjold errors cleanly when HELPERS_SRC_OLD_DIR is unset
prjold_err="$(prjold 2>&1 || true)"
assert_contains "prjold hints config when unset" "HELPERS_SRC_OLD_DIR" "$prjold_err"

# 6. helpers doctor reports core deps & config status
doc_out="$(helpers doctor 2>&1 || true)"
assert_contains "doctor shows header" "Shell Helpers Doctor" "$doc_out"
assert_contains "doctor shows config OK" "[OK] $TMP_DIR/xdg-helpers/config.sh" "$doc_out"
assert_contains "doctor checks git" "git" "$doc_out"

# 7. helpers reload follows updated symlink (simulating `brew upgrade helpers`)
BREW_SIM="$TMP_DIR/brew-sim"
mkdir -p "$BREW_SIM/Cellar/0.1.0" "$BREW_SIM/Cellar/0.2.0" "$BREW_SIM/opt"
cp -R "$REPO_ROOT/init.sh" "$REPO_ROOT/config.example.sh" "$REPO_ROOT/lib" "$REPO_ROOT/modules" "$BREW_SIM/Cellar/0.1.0/"
cp -R "$REPO_ROOT/init.sh" "$REPO_ROOT/config.example.sh" "$REPO_ROOT/lib" "$REPO_ROOT/modules" "$BREW_SIM/Cellar/0.2.0/"
ln -s "$BREW_SIM/Cellar/0.1.0" "$BREW_SIM/opt/helpers"

# shellcheck source=/dev/null
. "$BREW_SIM/opt/helpers/init.sh"
assert_eq "brew sim initial HELPERS_DIR" "$(cd "$BREW_SIM/Cellar/0.1.0" && pwd -P)" "$HELPERS_DIR"

# Simulate brew upgrade: repoint symlink to 0.2.0 and remove 0.1.0
rm -f "$BREW_SIM/opt/helpers"
ln -s "$BREW_SIM/Cellar/0.2.0" "$BREW_SIM/opt/helpers"
rm -rf "$BREW_SIM/Cellar/0.1.0"

helpers reload
assert_eq "helpers reload followed symlink to 0.2.0" "$(cd "$BREW_SIM/Cellar/0.2.0" && pwd -P)" "$HELPERS_DIR"

SHELL_NAME="${ZSH_VERSION:+zsh}"
SHELL_NAME="${SHELL_NAME:-bash}"
printf 'test_config (%s): %d passed, %d failed\n' "$SHELL_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
