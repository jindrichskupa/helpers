# shellcheck shell=bash
# Git helper functions (bash & zsh compatible).
#
# @cmd clone - Clone any Git URL into ~/Src/<domain>/<groups...>/<repo> and cd into it
# @cmd precommit - Run .git/hooks/pre-commit from repository root
# @cmd git_clean_branches - Interactively delete merged / [gone] local branches (and their worktrees)
# @cmd git_clean_worktrees - Interactively remove linked git worktrees (current repo or --all in ~/Src)
# @cmd git_release - Show commits since last tag, compute next semver, tag & push
# @cmd gwt - Manage git worktrees via fzf (switch, add, list, clean)
# @cmd gwt_clean - Alias for git_clean_worktrees

_git_urldecode() {
  local s="$1"
  # Decode common percent-encoded sequences (e.g. %20 in Azure DevOps paths).
  case "$s" in
    *%*)
      if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]))' "$s"
        return 0
      fi
      printf '%s\n' "$s" | sed 's/%20/ /g; s/%2F/\//g; s/%2f/\//g'
      ;;
    *)
      printf '%s\n' "$s"
      ;;
  esac
}

# Parse a Git URL (SSH, SCP-like, HTTPS, HTTP, Azure DevOps, GitLab, GitHub, etc.)
# into a normalized relative path: <domain>/<group>[/<subgroup>...]/<repo>
_git_url_to_relpath() {
  local raw="$1"
  local rest="" host="" repo_path=""

  # Strip trailing slash(es)
  while [ "${raw%/}" != "$raw" ]; do
    raw="${raw%/}"
  done

  case "$raw" in
    http://*|https://*|ssh://*|git://*)
      rest="${raw#*://}"
      host="${rest%%/*}"
      repo_path="${rest#*/}"
      if [ "$repo_path" = "$rest" ]; then
        repo_path=""
      fi
      # Strip optional userinfo@ and :port from host
      host="${host#*@}"
      host="${host%%:*}"
      ;;
    *@*:*)
      # SCP-like syntax: git@gitlab.com:group/subgroup/repo.git
      rest="${raw#*@}"
      host="${rest%%:*}"
      repo_path="${rest#*:}"
      ;;
    *)
      return 1
      ;;
  esac

  # Strip leading slashes and trailing .git
  while [ "${repo_path#/}" != "$repo_path" ]; do
    repo_path="${repo_path#/}"
  done
  repo_path="${repo_path%.git}"

  # Normalize host to lowercase
  host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"

  # Normalize Azure DevOps URLs so HTTPS and SSH map to the same directory:
  #   https://org@dev.azure.com/org/project/_git/repo       -> dev.azure.com/org/project/repo
  #   git@ssh.dev.azure.com:v3/org/project/repo             -> dev.azure.com/org/project/repo
  #   https://org.visualstudio.com/project/_git/repo        -> org.visualstudio.com/project/repo
  #   https://org.visualstudio.com/DefaultCollection/p/_git/r -> org.visualstudio.com/p/r
  #   org@vs-ssh.visualstudio.com:v3/org/project/repo       -> org.visualstudio.com/project/repo
  case "$host" in
    ssh.dev.azure.com)
      host="dev.azure.com"
      repo_path="${repo_path#v3/}"
      ;;
    dev.azure.com)
      repo_path="$(printf '%s' "$repo_path" | sed 's|/_git/|/|')"
      ;;
    vs-ssh.visualstudio.com)
      repo_path="${repo_path#v3/}"
      local az_org="${repo_path%%/*}"
      if [ -n "$az_org" ] && [ "$az_org" != "$repo_path" ]; then
        host="${az_org}.visualstudio.com"
        repo_path="${repo_path#*/}"
      fi
      ;;
    *.visualstudio.com)
      repo_path="${repo_path#DefaultCollection/}"
      repo_path="$(printf '%s' "$repo_path" | sed 's|/_git/|/|')"
      ;;
  esac

  # Decode percent-encoding (e.g. %20) and collapse accidental duplicate slashes
  repo_path="$(_git_urldecode "$repo_path" | sed 's|//*|/|g')"
  while [ "${repo_path%/}" != "$repo_path" ]; do
    repo_path="${repo_path%/}"
  done

  if [ -z "$host" ] || [ -z "$repo_path" ]; then
    return 1
  fi

  # Guard against path traversal components
  case "/$repo_path/" in
    */../*|*/./*)
      return 1
      ;;
  esac

  printf '%s/%s\n' "$host" "$repo_path"
}

_clone_usage() {
  cat <<'EOF'
Usage:
  clone [options] <git-url> [-- <git-clone-args...>]

Clones a Git repository into $HELPERS_SRC_DIR/<domain>/<groups...>/<repo>
(default: ~/Src) and changes directory into it.

Supports GitLab (nested groups), GitHub, Azure DevOps (dev.azure.com &
*.visualstudio.com, both HTTPS and SSH), and custom ports.

Options:
  -d, --dir <base>    Base directory (default: $HELPERS_SRC_DIR or ~/Src)
  -n, --dry-run       Print target path without cloning
      --no-cd         Do not cd into the repository after cloning
  -h, --help          Show this help

Examples:
  clone git@gitlab.com:org/team/infra.git
  clone https://org@dev.azure.com/org/My%20Project/_git/service
  clone ssh://git@gitlab.firma.cz:2222/group/repo.git --depth 1
EOF
}

clone() {
  _helpers_require_cmd git || return 1

  local base_dir="${HELPERS_SRC_DIR:-$HOME/Src}"
  local dry_run=0
  local do_cd=1
  local url=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _clone_usage
        return 0
        ;;
      -d|--dir)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        base_dir="$2"
        shift 2
        ;;
      --dir=*)
        base_dir="${1#*=}"
        shift
        ;;
      -n|--dry-run)
        dry_run=1
        shift
        ;;
      --no-cd)
        do_cd=0
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (pass git clone flags after <url> or --)"
        return 1
        ;;
      *)
        url="$1"
        shift
        break
        ;;
    esac
  done

  if [ -z "$url" ] && [ $# -gt 0 ]; then
    url="$1"
    shift
  fi

  if [ -z "$url" ]; then
    _clone_usage >&2
    return 1
  fi

  # Strip leading `--` if caller passed `clone <url> -- --depth 1`
  if [ "${1:-}" = "--" ]; then
    shift
  fi

  local relpath target
  if ! relpath="$(_git_url_to_relpath "$url")"; then
    _helpers_log_error "could not parse Git URL: $url"
    return 1
  fi

  target="${base_dir%/}/${relpath}"

  if [ "$dry_run" -eq 1 ]; then
    printf '%s\n' "$target"
    return 0
  fi

  if [ -d "$target/.git" ] || [ -f "$target/.git" ]; then
    _helpers_log_info "Repository already exists: $target"
    if [ "$do_cd" -eq 1 ]; then
      cd -- "$target" || return 1
    fi
    return 0
  fi

  if [ -e "$target" ]; then
    _helpers_log_error "target path exists and is not a Git repository: $target"
    return 1
  fi

  mkdir -p -- "$(dirname -- "$target")" || return 1

  if git clone "$@" -- "$url" "$target"; then
    _helpers_log_ok "Cloned to $target"
    if [ "$do_cd" -eq 1 ]; then
      cd -- "$target" || return 1
    fi
    return 0
  fi

  return 1
}

precommit() {
  _helpers_require_cmd git || return 1
  local root hook
  if ! root="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    _helpers_log_error "not inside a Git repository"
    return 1
  fi
  hook="$root/.git/hooks/pre-commit"
  if [ ! -x "$hook" ]; then
    _helpers_log_warn "no executable pre-commit hook at $hook"
    return 1
  fi
  (cd -- "$root" && "$hook" "$@")
}

# Parse `git worktree list --porcelain` for a repo into tab-separated records:
#   <is_main:1|0>\t<wt_path>\t<branch_or_detached>\t<locked:1|0>\t<prunable:1|0>
_git_parse_worktrees() {
  local repo_dir="$1"
  git -C "$repo_dir" worktree list --porcelain 2>/dev/null | awk '
    BEGIN { idx = 0; wt = ""; br = "(detached)"; locked = 0; prunable = 0 }
    function emit() {
      if (wt != "") {
        idx++
        printf "%d\t%s\t%s\t%d\t%d\n", (idx == 1 ? 1 : 0), wt, br, locked, prunable
      }
      wt = ""; br = "(detached)"; locked = 0; prunable = 0
    }
    /^worktree / { emit(); wt = substr($0, 10); next }
    /^branch refs\/heads\// { br = substr($0, 19); next }
    /^branch / { br = substr($0, 8); next }
    /^detached$/ { br = "(detached)"; next }
    /^locked/ { locked = 1; next }
    /^prunable/ { prunable = 1; next }
    /^$/ { emit(); next }
    END { emit() }
  '
}

_git_is_protected_branch() {
  local br="$1"
  if [ -z "$br" ] || [ "$br" = "(detached)" ]; then
    return 0
  fi
  local protected=":${HELPERS_GIT_PROTECTED_BRANCHES:-main:master:develop}:"
  case "$protected" in
    *":${br}:"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Safely remove a linked worktree (never removes main worktree or current working directory).
# Usage: _git_remove_worktree <repo_dir> <wt_path> <locked:0|1> <force:0|1> <dry_run:0|1>
_git_remove_worktree() {
  local repo_dir="$1"
  local wt_path="$2"
  local locked="${3:-0}"
  local force="${4:-0}"
  local dry_run="${5:-0}"

  local cur_pwd wt_real
  cur_pwd="$(pwd -P)"
  if [ -d "$wt_path" ]; then
    wt_real="$(cd -- "$wt_path" 2>/dev/null && pwd -P)"
  else
    wt_real="$wt_path"
  fi

  case "${cur_pwd}/" in
    "${wt_real}/"*)
      _helpers_log_warn "Skipping worktree '$wt_path' because current shell is inside it (cd out first)."
      return 1
      ;;
  esac

  if [ "$locked" = "1" ] && [ "$force" -ne 1 ]; then
    _helpers_log_warn "Worktree '$wt_path' is locked. Re-run with --force to unlock and remove."
    return 1
  fi

  if [ "$dry_run" -eq 1 ]; then
    _helpers_log_info "[dry-run] Would remove worktree: $wt_path"
    return 0
  fi

  if [ "$locked" = "1" ]; then
    git -C "$repo_dir" worktree unlock -- "$wt_path" 2>/dev/null || true
  fi

  local err
  if [ "$force" -eq 1 ]; then
    if ! err="$(git -C "$repo_dir" worktree remove --force -- "$wt_path" 2>&1)"; then
      _helpers_log_error "failed to force-remove worktree '$wt_path': $err"
      return 1
    fi
  else
    if ! err="$(git -C "$repo_dir" worktree remove -- "$wt_path" 2>&1)"; then
      _helpers_log_warn "Could not remove worktree '$wt_path' (probably has uncommitted changes; re-run with --force):"
      printf '%s\n' "$err" >&2
      return 1
    fi
  fi

  _helpers_log_ok "Removed worktree: $wt_path"
  return 0
}

_git_clean_branches_usage() {
  cat <<'EOF'
Usage:
  git_clean_branches [options]

Interactively selects and deletes local branches (merged or with `[gone]`
upstream) via fzf. If a selected branch is checked out in a linked git
worktree, its worktree is removed first so branch deletion succeeds cleanly.

Options:
  -a, --all       Show all non-protected local branches (not only merged / gone)
  -f, --force     Force-remove dirty or locked linked worktrees
  -n, --dry-run   Preview what would be removed without making changes
      --no-fetch  Skip `git fetch --prune`
  -h, --help      Show this help
EOF
}

git_clean_branches() {
  _helpers_require_cmd git || return 1
  _helpers_require_cmd fzf || return 1

  local show_all=0
  local force=0
  local dry_run=0
  local do_fetch=1

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _git_clean_branches_usage
        return 0
        ;;
      -a|--all)
        show_all=1
        shift
        ;;
      -f|--force)
        force=1
        shift
        ;;
      -n|--dry-run)
        dry_run=1
        shift
        ;;
      --no-fetch)
        do_fetch=0
        shift
        ;;
      *)
        _helpers_log_error "unknown option: $1 (try: git_clean_branches --help)"
        return 1
        ;;
    esac
  done

  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    _helpers_log_error "not inside a Git repository"
    return 1
  fi

  if [ "$do_fetch" -eq 1 ]; then
    git fetch --prune >/dev/null 2>&1 || true
  fi

  # Prune stale worktree metadata (deleted directories) before checking branch locks
  if [ "$dry_run" -eq 0 ]; then
    git worktree prune >/dev/null 2>&1 || true
  fi

  local current wt_table main_wt_branch=""
  current="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
  wt_table="$(_git_parse_worktrees ".")"
  main_wt_branch="$(printf '%s\n' "$wt_table" | awk -F'\t' '$1 == 1 { print $3; exit }')"

  local gone_list merged_list all_list candidates
  gone_list="$(
    git for-each-ref --format='%(refname:short) %(upstream:track)' refs/heads \
      | awk '$0 ~ /\[gone\]/ { print $1 "\t[gone]" }'
  )"
  merged_list="$(
    git branch --merged \
      | sed 's/^[*+ ]*//' \
      | awk 'NF { print $1 "\t[merged]" }'
  )"

  if [ "$show_all" -eq 1 ]; then
    all_list="$(git for-each-ref --format='%(refname:short)' refs/heads | awk 'NF { print $1 "\t[local]" }')"
  else
    all_list=""
  fi

  # Combine candidate branches, skip current / protected / main-worktree branch,
  # and annotate any linked worktree path + lock flag.
  # Output columns (tab-separated): branch \t status \t wt_path \t locked
  candidates="$(
    _GCB_CUR="$current" \
    _GCB_MAIN_BR="$main_wt_branch" \
    _GCB_PROTECTED=":${HELPERS_GIT_PROTECTED_BRANCHES:-main:master:develop}:" \
    _GCB_WT="$wt_table" \
    awk -F'\t' '
      BEGIN {
        cur = ENVIRON["_GCB_CUR"]
        main_br = ENVIRON["_GCB_MAIN_BR"]
        protected = ENVIRON["_GCB_PROTECTED"]
        n = split(ENVIRON["_GCB_WT"], wt_lines, "\n")
        for (i = 1; i <= n; i++) {
          if (wt_lines[i] == "") continue
          split(wt_lines[i], f, "\t")
          # Only map linked worktrees (f[1] == 0)
          if (f[1] == "0" && f[3] != "" && f[3] != "(detached)") {
            wt_path[f[3]] = f[2]
            wt_lock[f[3]] = f[4]
          }
        }
      }
      NF >= 2 {
        br = $1; tag = $2
        if (br == "" || br == cur || br == main_br || index(protected, ":" br ":") > 0) next
        if (seen[br]++) next
        wp = (br in wt_path) ? wt_path[br] : ""
        wl = (br in wt_lock) ? wt_lock[br] : "0"
        if (wp != "") {
          tag = tag " [wt:" wp (wl == "1" ? ",LOCKED" : "") "]"
        }
        printf "%s\t%s\t%s\t%s\n", br, tag, wp, wl
      }
    ' <<EOF
$gone_list
$merged_list
$all_list
EOF
  )"

  if [ -z "$candidates" ]; then
    _helpers_log_info "No merged or gone local branches to clean (use --all to list all branches)."
    return 0
  fi

  local selected
  selected="$(
    printf '%s\n' "$candidates" | fzf -m \
      --prompt="Delete branches (Tab to select)> " \
      --delimiter='\t' \
      --with-nth='1,2' \
      --height=60% \
      --layout=reverse
  )" || return 0
  [ -n "$selected" ] || return 0

  local line br wt_path wt_locked failed=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    br="$(printf '%s' "$line" | awk -F'\t' '{print $1}')"
    wt_path="$(printf '%s' "$line" | awk -F'\t' '{print $3}')"
    wt_locked="$(printf '%s' "$line" | awk -F'\t' '{print $4}')"

    if [ -n "$wt_path" ]; then
      if ! _git_remove_worktree "." "$wt_path" "$wt_locked" "$force" "$dry_run"; then
        failed=1
        continue
      fi
    fi

    if [ "$dry_run" -eq 1 ]; then
      _helpers_log_info "[dry-run] Would delete branch: $br"
    else
      if git branch -D -- "$br"; then
        :
      else
        failed=1
      fi
    fi
  done <<EOF
$selected
EOF

  if [ "$dry_run" -eq 0 ]; then
    git worktree prune >/dev/null 2>&1 || true
  fi

  return $failed
}

_git_clean_worktrees_usage() {
  cat <<'EOF'
Usage:
  git_clean_worktrees [options]
  gwt_clean [options]

Interactively removes linked git worktrees via fzf (never touches the main
worktree or the worktree your shell is currently inside).

Options:
  -a, --all            Scan ALL repositories under $HELPERS_SRC_DIR (default: ~/Src)
  -d, --dir <path>     Root directory to scan with --all (default: $HELPERS_SRC_DIR or ~/Src)
  -b, --with-branch    Also delete each removed worktree's local branch (except main/master/develop)
  -f, --force          Force-remove dirty or locked worktrees
  -n, --dry-run        Preview what would be removed without deleting anything
      --prune-only     Only run `git worktree prune` (current repo or all repos with --all)
  -h, --help           Show this help

Examples:
  git_clean_worktrees                     # Clean linked worktrees in current repo
  git_clean_worktrees -b -f               # Also delete branches & force-remove dirty worktrees
  git_clean_worktrees --all               # Find & clean worktrees across all repos in ~/Src
  git_clean_worktrees --all --prune-only  # Prune stale worktree metadata across ~/Src
EOF
}

# Emit tab-separated linked worktree rows for a single repo:
#   <repo_dir>\t<wt_path>\t<branch>\t<flags_display>\t<locked>
_git_collect_repo_worktrees() {
  local repo_dir="$1"
  local repo_label="$2"
  local wt_table line is_main wt_path br locked prunable dirty_tag flags

  wt_table="$(_git_parse_worktrees "$repo_dir")"
  [ -n "$wt_table" ] || return 0

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    is_main="$(printf '%s' "$line" | awk -F'\t' '{print $1}')"
    [ "$is_main" = "0" ] || continue

    wt_path="$(printf '%s' "$line" | awk -F'\t' '{print $2}')"
    br="$(printf '%s' "$line" | awk -F'\t' '{print $3}')"
    locked="$(printf '%s' "$line" | awk -F'\t' '{print $4}')"
    prunable="$(printf '%s' "$line" | awk -F'\t' '{print $5}')"

    dirty_tag="clean"
    if [ "$prunable" = "1" ] || [ ! -d "$wt_path" ]; then
      dirty_tag="MISSING"
    elif [ -n "$(git -C "$wt_path" status --porcelain 2>/dev/null | head -n 1)" ]; then
      dirty_tag="DIRTY"
    fi

    flags="[${br}] [${dirty_tag}]"
    [ "$locked" = "1" ] && flags="${flags} [LOCKED]"
    if [ -n "$repo_label" ]; then
      flags="${repo_label}  ${flags}"
    fi

    printf '%s\t%s\t%s\t%s\t%s\n' "$repo_dir" "$wt_path" "$br" "$flags" "$locked"
  done <<EOF
$wt_table
EOF
}

git_clean_worktrees() {
  _helpers_require_cmd git || return 1

  local scan_all=0
  local scan_dir="${HELPERS_SRC_DIR:-$HOME/Src}"
  local with_branch=0
  local force=0
  local dry_run=0
  local prune_only=0

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _git_clean_worktrees_usage
        return 0
        ;;
      -a|--all)
        scan_all=1
        shift
        ;;
      -d|--dir)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        scan_dir="$2"
        scan_all=1
        shift 2
        ;;
      --dir=*)
        scan_dir="${1#*=}"
        scan_all=1
        shift
        ;;
      -b|--with-branch|--delete-branch)
        with_branch=1
        shift
        ;;
      -f|--force)
        force=1
        shift
        ;;
      -n|--dry-run)
        dry_run=1
        shift
        ;;
      --prune-only)
        prune_only=1
        shift
        ;;
      *)
        _helpers_log_error "unknown option: $1 (try: git_clean_worktrees --help)"
        return 1
        ;;
    esac
  done

  local repos_to_check=""
  if [ "$scan_all" -eq 1 ]; then
    if [ ! -d "$scan_dir" ]; then
      _helpers_log_error "directory does not exist: $scan_dir"
      return 1
    fi
    local rel rpath
    while IFS= read -r rel; do
      [ -n "$rel" ] || continue
      rpath="${scan_dir%/}/${rel}"
      # Only inspect repos that actually have linked worktree metadata
      if [ -d "$rpath/.git/worktrees" ]; then
        repos_to_check="${repos_to_check}${rpath}
"
      fi
    done <<EOF
$(_prj_list_repos "$scan_dir" "${HELPERS_SRC_DEPTH:-6}")
EOF
  else
    if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      _helpers_log_error "not inside a Git repository (use --all to scan ${scan_dir})"
      return 1
    fi
    local main_repo
    main_repo="$(_git_parse_worktrees "." | awk -F'\t' '$1 == 1 { print $2; exit }')"
    repos_to_check="${main_repo}
"
  fi

  if [ -z "$repos_to_check" ]; then
    _helpers_log_info "No repositories with linked worktrees found."
    return 0
  fi

  # Prune stale/missing worktrees first
  local rdir prune_out
  while IFS= read -r rdir; do
    [ -n "$rdir" ] || continue
    if [ "$dry_run" -eq 1 ]; then
      prune_out="$(git -C "$rdir" worktree prune --dry-run -v 2>&1 || true)"
    else
      prune_out="$(git -C "$rdir" worktree prune -v 2>&1 || true)"
    fi
    if [ -n "$prune_out" ]; then
      _helpers_log_info "Pruned stale worktrees in ${rdir}:"
      printf '%s\n' "$prune_out" >&2
    fi
  done <<EOF
$repos_to_check
EOF

  if [ "$prune_only" -eq 1 ]; then
    return 0
  fi

  _helpers_require_cmd fzf || return 1

  # Collect all remaining linked worktrees
  local rows="" rlabel repo_rows
  while IFS= read -r rdir; do
    [ -n "$rdir" ] || continue
    rlabel=""
    if [ "$scan_all" -eq 1 ]; then
      rlabel="${rdir#"${scan_dir%/}/"}"
    fi
    repo_rows="$(_git_collect_repo_worktrees "$rdir" "$rlabel")"
    if [ -n "$repo_rows" ]; then
      rows="${rows}${repo_rows}
"
    fi
  done <<EOF
$repos_to_check
EOF

  rows="$(printf '%s' "$rows" | awk 'NF')"

  if [ -z "$rows" ]; then
    _helpers_log_info "No linked worktrees to clean."
    return 0
  fi

  local selected
  # shellcheck disable=SC2016
  selected="$(
    printf '%s\n' "$rows" | fzf -m \
      --prompt="Remove worktrees (Tab to select)> " \
      --delimiter='\t' \
      --with-nth='4,2' \
      --height=65% \
      --layout=reverse \
      --preview='wt={2}; git -C "$wt" status -sb 2>/dev/null; echo "---"; git -C "$wt" log -n 6 --oneline --decorate 2>/dev/null' \
      --preview-window='right:45%:wrap'
  )" || return 0
  [ -n "$selected" ] || return 0

  local line wt_path br locked failed=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    rdir="$(printf '%s' "$line" | awk -F'\t' '{print $1}')"
    wt_path="$(printf '%s' "$line" | awk -F'\t' '{print $2}')"
    br="$(printf '%s' "$line" | awk -F'\t' '{print $3}')"
    locked="$(printf '%s' "$line" | awk -F'\t' '{print $5}')"

    if ! _git_remove_worktree "$rdir" "$wt_path" "$locked" "$force" "$dry_run"; then
      failed=1
      continue
    fi

    if [ "$with_branch" -eq 1 ] && ! _git_is_protected_branch "$br"; then
      if [ "$dry_run" -eq 1 ]; then
        _helpers_log_info "[dry-run] Would delete branch: $br (in $rdir)"
      else
        if git -C "$rdir" branch -D -- "$br"; then
          :
        else
          failed=1
        fi
      fi
    fi
  done <<EOF
$selected
EOF

  return $failed
}

gwt_clean() {
  git_clean_worktrees "$@"
}

_gwt_usage() {
  cat <<'EOF'
Usage:
  gwt [query]                             Pick a worktree of current repo via fzf and cd into it
  gwt ls                                  List worktrees of current repo with status
  gwt add <branch> [base] [--path <dir>]  Create a worktree (and branch if needed) and cd into it
  gwt clean [options]                     Clean linked worktrees (delegates to git_clean_worktrees)
  gwt rm [options]                        Alias for `gwt clean`

Options for `gwt add`:
  -p, --path <dir>   Custom worktree directory (default: <main-repo>-wt/<sanitized-branch>)
      --no-cd        Do not cd into the created worktree
  -h, --help         Show this help
EOF
}

gwt() {
  _helpers_require_cmd git || return 1

  local sub="${1:-}"
  case "$sub" in
    -h|--help|help)
      _gwt_usage
      return 0
      ;;
    clean|rm)
      shift
      git_clean_worktrees "$@"
      return $?
      ;;
    ls|list)
      shift
      if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        _helpers_log_error "not inside a Git repository"
        return 1
      fi
      local wt_table line is_main wt_path br locked prunable tag
      wt_table="$(_git_parse_worktrees ".")"
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        is_main="$(printf '%s' "$line" | awk -F'\t' '{print $1}')"
        wt_path="$(printf '%s' "$line" | awk -F'\t' '{print $2}')"
        br="$(printf '%s' "$line" | awk -F'\t' '{print $3}')"
        locked="$(printf '%s' "$line" | awk -F'\t' '{print $4}')"
        prunable="$(printf '%s' "$line" | awk -F'\t' '{print $5}')"
        tag="clean"
        if [ "$prunable" = "1" ] || [ ! -d "$wt_path" ]; then
          tag="MISSING"
        elif [ -n "$(git -C "$wt_path" status --porcelain 2>/dev/null | head -n 1)" ]; then
          tag="DIRTY"
        fi
        printf '%-7s %-28s %-8s %s%s\n' \
          "$([ "$is_main" = "1" ] && printf 'main' || printf 'linked')" \
          "$br" \
          "$tag" \
          "$wt_path" \
          "$([ "$locked" = "1" ] && printf ' [LOCKED]' || true)"
      done <<EOF
$wt_table
EOF
      return 0
      ;;
    add|new)
      shift
      if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        _helpers_log_error "not inside a Git repository"
        return 1
      fi

      local branch="" base="" custom_path="" do_cd=1
      while [ $# -gt 0 ]; do
        case "$1" in
          -h|--help)
            _gwt_usage
            return 0
            ;;
          -p|--path)
            [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
            custom_path="$2"
            shift 2
            ;;
          --path=*)
            custom_path="${1#*=}"
            shift
            ;;
          --no-cd)
            do_cd=0
            shift
            ;;
          -*)
            _helpers_log_error "unknown option for gwt add: $1"
            return 1
            ;;
          *)
            if [ -z "$branch" ]; then
              branch="$1"
            elif [ -z "$base" ]; then
              base="$1"
            else
              _helpers_log_error "unexpected argument: $1"
              return 1
            fi
            shift
            ;;
        esac
      done

      if [ -z "$branch" ]; then
        _helpers_log_error "gwt add requires a branch name (e.g. gwt add feat/my-change)"
        return 1
      fi

      local main_repo target_dir safe_branch
      main_repo="$(_git_parse_worktrees "." | awk -F'\t' '$1 == 1 { print $2; exit }')"
      if [ -n "$custom_path" ]; then
        target_dir="$custom_path"
      else
        safe_branch="$(printf '%s' "$branch" | tr '/ ' '__')"
        target_dir="${main_repo}-wt/${safe_branch}"
      fi

      mkdir -p -- "$(dirname -- "$target_dir")" || return 1

      if git show-ref --verify --quiet "refs/heads/${branch}"; then
        git worktree add -- "$target_dir" "$branch" || return 1
      elif [ -z "$base" ] && git show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
        git worktree add --track -b "$branch" -- "$target_dir" "origin/${branch}" || return 1
      elif [ -n "$base" ]; then
        git worktree add -b "$branch" -- "$target_dir" "$base" || return 1
      else
        git worktree add -b "$branch" -- "$target_dir" || return 1
      fi

      _helpers_log_ok "Worktree ready at $target_dir"
      if [ "$do_cd" -eq 1 ]; then
        cd -- "$target_dir" || return 1
      fi
      return 0
      ;;
    cd)
      shift
      ;;
  esac

  # Default action: interactive switch via fzf
  _helpers_require_cmd fzf || return 1
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    _helpers_log_error "not inside a Git repository"
    return 1
  fi

  local query="$*"
  local wt_table selected target
  wt_table="$(_git_parse_worktrees ".")"
  [ -n "$wt_table" ] || return 1

  # shellcheck disable=SC2016
  selected="$(
    printf '%s\n' "$wt_table" | fzf \
      --prompt="Worktree> " \
      --query="$query" \
      --select-1 \
      --exit-0 \
      --delimiter='\t' \
      --with-nth='3,2' \
      --height=50% \
      --layout=reverse \
      --preview='wt={2}; git -C "$wt" status -sb 2>/dev/null; echo "---"; git -C "$wt" log -n 6 --oneline --decorate 2>/dev/null' \
      --preview-window='right:45%:wrap'
  )" || return 0

  target="$(printf '%s' "$selected" | awk -F'\t' '{print $2}')"
  if [ -n "$target" ] && [ -d "$target" ]; then
    cd -- "$target" || return 1
  elif [ -n "$target" ]; then
    _helpers_log_warn "Worktree directory missing on disk: $target (run: git_clean_worktrees --prune-only)"
    return 1
  fi
}

_git_release_usage() {
  cat <<'EOF'
Usage:
  git_release [patch|minor|major|vX.Y.Z] [options]

Shows commits since the latest semver tag (`vX.Y.Z`), computes the next tag,
creates an annotated tag, and pushes it to the remote.

Arguments:
  patch          (default) Bump patch version (v0.2.1 -> v0.2.2; v0.1.0 if no tags)
  minor          Bump minor version (v0.2.1 -> v0.3.0)
  major          Bump major version (v0.2.1 -> v1.0.0)
  vX.Y.Z | X.Y.Z Explicit target version tag

Options:
  -r, --remote <name>   Remote to fetch/push tags (default: origin)
  -m, --message <msg>   Annotated tag message (default: <tag>)
      --no-push         Create tag locally without pushing
      --allow-dirty     Skip clean working tree check
      --allow-branch    Allow tagging from branches other than main/master
  -n, --dry-run         Preview commits and next tag without creating/pushing
  -y, --yes             Skip confirmation prompt
  -h, --help            Show this help

Examples:
  git_release               # Bump patch (e.g. v0.2.1 -> v0.2.2) with confirmation
  git_release minor         # Bump minor (e.g. v0.2.1 -> v0.3.0)
  git_release v1.0.0 -n     # Dry-run explicit version
EOF
}

_git_bump_semver() {
  local last_tag="$1"
  local bump="$2"

  case "$bump" in
    v[0-9]*.[0-9]*.[0-9]*)
      printf '%s\n' "$bump"
      return 0
      ;;
    [0-9]*.[0-9]*.[0-9]*)
      printf 'v%s\n' "$bump"
      return 0
      ;;
  esac

  if [ -z "$last_tag" ]; then
    case "$bump" in
      major) printf 'v1.0.0\n' ;;
      minor|patch) printf 'v0.1.0\n' ;;
      *) return 1 ;;
    esac
    return 0
  fi

  local ver="${last_tag#v}"
  local major minor patch
  major="${ver%%.*}"
  ver="${ver#*.}"
  minor="${ver%%.*}"
  patch="${ver#*.}"
  # Strip any pre-release suffix like -rc.1 from patch
  patch="${patch%%-*}"

  case "${major}:${minor}:${patch}" in
    *[!0-9:]*) return 1 ;;
  esac

  case "$bump" in
    major) printf 'v%d.0.0\n' "$((major + 1))" ;;
    minor) printf 'v%d.%d.0\n' "$major" "$((minor + 1))" ;;
    patch) printf 'v%d.%d.%d\n' "$major" "$minor" "$((patch + 1))" ;;
    *) return 1 ;;
  esac
}

git_release() {
  _helpers_require_cmd git || return 1

  local bump="patch"
  local bump_set=0
  local remote="origin"
  local message=""
  local do_push=1
  local allow_dirty=0
  local allow_branch=0
  local dry_run=0
  local auto_yes=0

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _git_release_usage
        return 0
        ;;
      -r|--remote)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        remote="$2"
        shift 2
        ;;
      --remote=*)
        remote="${1#*=}"
        shift
        ;;
      -m|--message)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        message="$2"
        shift 2
        ;;
      --message=*)
        message="${1#*=}"
        shift
        ;;
      --no-push)
        do_push=0
        shift
        ;;
      --allow-dirty)
        allow_dirty=1
        shift
        ;;
      --allow-branch)
        allow_branch=1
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
        _helpers_log_error "unknown option: $1 (try: git_release --help)"
        return 1
        ;;
      *)
        if [ "$bump_set" -eq 0 ]; then
          bump="$1"
          bump_set=1
          shift
        else
          _helpers_log_error "unexpected argument: $1"
          return 1
        fi
        ;;
    esac
  done

  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    _helpers_log_error "not inside a Git repository"
    return 1
  fi

  local branch
  branch="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
  if [ "$allow_branch" -ne 1 ] && [ "$branch" != "main" ] && [ "$branch" != "master" ]; then
    _helpers_log_error "current branch is '${branch:-detached}' (expected main/master; pass --allow-branch to override)"
    return 1
  fi

  if [ "$allow_dirty" -ne 1 ] && [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    _helpers_log_error "working tree has uncommitted changes (commit/stash or pass --allow-dirty)"
    return 1
  fi

  if [ "$do_push" -eq 1 ] && git remote get-url "$remote" >/dev/null 2>&1; then
    git fetch --tags "$remote" >/dev/null 2>&1 || true
  fi

  local last_tag next_tag
  last_tag="$(git tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -n 1)"

  if ! next_tag="$(_git_bump_semver "$last_tag" "$bump")"; then
    _helpers_log_error "invalid release bump/version: '$bump' (expected patch, minor, major, or vX.Y.Z)"
    return 1
  fi

  if git rev-parse -q --verify "refs/tags/${next_tag}" >/dev/null 2>&1; then
    _helpers_log_error "tag '${next_tag}' already exists"
    return 1
  fi

  local log_range commits commit_count
  if [ -n "$last_tag" ]; then
    log_range="${last_tag}..HEAD"
  else
    log_range="HEAD"
  fi
  commits="$(git log --oneline "$log_range" 2>/dev/null || true)"
  if [ -n "$commits" ]; then
    commit_count="$(printf '%s\n' "$commits" | wc -l | tr -d '[:space:]')"
  else
    commit_count="0"
  fi

  printf 'Branch:    %s\n' "${branch:-detached}" >&2
  printf 'Last tag:  %s\n' "${last_tag:-none}" >&2
  printf 'Next tag:  %s\n' "$next_tag" >&2
  printf 'Commits:   %s\n' "$commit_count" >&2
  if [ -n "$commits" ]; then
    printf '\nChanges since %s:\n' "${last_tag:-start}" >&2
    printf '%s\n' "$commits" | sed 's/^/  /' >&2
  else
    _helpers_log_warn "No new commits since ${last_tag:-start}."
  fi

  if [ "$dry_run" -eq 1 ]; then
    _helpers_log_info "[dry-run] Would create tag '${next_tag}'$([ "$do_push" -eq 1 ] && printf ' and push to %s' "$remote")."
    return 0
  fi

  if [ "$auto_yes" -ne 1 ]; then
    printf '\nCreate%s tag %s? [y/N] ' "$([ "$do_push" -eq 1 ] && printf ' and push to %s' "$remote")" "$next_tag" >&2
    local reply=""
    read -r reply || return 0
    case "$reply" in
      y|Y|yes|YES) ;;
      *) _helpers_log_info "Aborted."; return 0 ;;
    esac
  fi

  message="${message:-$next_tag}"
  git tag -a "$next_tag" -m "$message" || return 1
  _helpers_log_ok "Created annotated tag ${next_tag}"

  if [ "$do_push" -eq 1 ]; then
    git push "$remote" "$next_tag" || return 1
    _helpers_log_ok "Pushed ${next_tag} to ${remote}"
  fi
}
