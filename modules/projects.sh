# shellcheck shell=bash
# Project and workspace navigation helpers using fzf (bash & zsh compatible).
#
# @cmd prj - Pick a Git repo under $HELPERS_SRC_DIR via fzf and cd into it
# @cmd prjcode - Pick a Git repo under $HELPERS_SRC_DIR via fzf and open it in editor
# @cmd work - Pick a directory under $HELPERS_WORK_DIR via fzf and cd into it
# @cmd workcode - Pick a directory under $HELPERS_WORK_DIR via fzf and open it in editor
# @cmd prjold - Pick a directory under $HELPERS_SRC_OLD_DIR via fzf and cd into it
# @cmd prjcodeold - Pick a directory under $HELPERS_SRC_OLD_DIR via fzf and open it in editor

_prj_list_repos() {
  local root="${1%/}"
  local max_depth="${2:-6}"

  [ -d "$root" ] || return 0

  # Fast path: python3 os.scandir() stops descending as soon as a directory
  # contains `.git`, avoiding crawling inside repos' source trees.
  if command -v python3 >/dev/null 2>&1; then
    python3 -S -c '
import os, signal, sys

signal.signal(signal.SIGPIPE, signal.SIG_DFL)
root = sys.argv[1].rstrip("/")
max_depth = int(sys.argv[2]) if sys.argv[2] else 0
skip = {"node_modules", "vendor", "target", "venv", "__pycache__", "dist", "build"}
prefix_len = len(root) + 1
out = sys.stdout.write
flush = sys.stdout.flush

def walk(cur, depth):
    try:
        entries = list(os.scandir(cur))
    except OSError:
        return
    dirs = []
    for e in entries:
        name = e.name
        if name == ".git":
            if len(cur) >= prefix_len:
                out(cur[prefix_len:] + "\n")
                flush()
            return
        if name[0] == "." or name in skip:
            continue
        if max_depth == 0 or depth < max_depth:
            try:
                if e.is_dir(follow_symlinks=False):
                    dirs.append(e.path)
            except OSError:
                pass
    dirs.sort()
    for d in dirs:
        walk(d, depth + 1)

walk(root, 0)
' "$root" "$max_depth"
    return $?
  fi

  # Fallback when python3 is unavailable (bounded find)
  local depth_arg=""
  if [ -n "$max_depth" ] && [ "$max_depth" != "0" ]; then
    depth_arg="$((max_depth + 1))"
  fi

  local raw
  if [ -n "$depth_arg" ]; then
    raw="$(find "$root" -maxdepth "$depth_arg" \
      \( -name '.*' ! -name '.git' -o -name node_modules -o -name venv -o -name vendor -o -name target \) -prune -o \
      -name .git -print -prune 2>/dev/null)"
  else
    raw="$(find "$root" \
      \( -name '.*' ! -name '.git' -o -name node_modules -o -name venv -o -name vendor -o -name target \) -prune -o \
      -name .git -print -prune 2>/dev/null)"
  fi

  [ -n "$raw" ] || return 0

  _PRJ_ROOT="${root}/" awk '
    BEGIN { prefix = ENVIRON["_PRJ_ROOT"]; plen = length(prefix) }
    {
      sub(/\/\.git\/?$/, "")
      if (substr($0, 1, plen) == prefix) {
        $0 = substr($0, plen + 1)
      }
      if ($0 != "") print
    }
  ' <<EOF | sort -u
$raw
EOF
}

_prj_list_dirs() {
  local root="${1%/}"
  local max_depth="${2:-2}"

  [ -d "$root" ] || return 0

  local raw
  raw="$(find "$root" -mindepth 1 -maxdepth "$max_depth" \
    \( -name '.*' -o -name node_modules -o -name venv -o -name vendor -o -name target \) -prune -o \
    -type d -print 2>/dev/null)"

  [ -n "$raw" ] || return 0

  _PRJ_ROOT="${root}/" awk '
    BEGIN { prefix = ENVIRON["_PRJ_ROOT"]; plen = length(prefix) }
    {
      if (substr($0, 1, plen) == prefix) {
        $0 = substr($0, plen + 1)
      }
      if ($0 != "") print
    }
  ' <<EOF | sort -u
$raw
EOF
}

_prj_pick_repo() {
  local root="${1%/}"
  local max_depth="$2"
  local prompt="$3"
  local query="$4"

  _helpers_require_cmd fzf || return 1

  if [ ! -d "$root" ]; then
    _helpers_log_error "directory does not exist: $root"
    return 1
  fi

  local selected rc=0
  # shellcheck disable=SC2016
  selected="$(
    _prj_list_repos "$root" "$max_depth" | _PRJ_ROOT="$root" fzf \
      --prompt="${prompt}> " \
      --query="$query" \
      --select-1 \
      --exit-0 \
      --height=60% \
      --layout=reverse \
      --preview='p="$_PRJ_ROOT/"{}; git -C "$p" status -sb 2>/dev/null; echo "---"; git -C "$p" log -n 8 --oneline --decorate 2>/dev/null' \
      --preview-window='right:45%:wrap'
  )" || rc=$?

  if [ $rc -eq 130 ] || [ -z "$selected" ]; then
    return 130
  fi
  printf '%s/%s\n' "$root" "$selected"
}

_prj_pick_dir() {
  local root="${1%/}"
  local max_depth="$2"
  local prompt="$3"
  local query="$4"

  _helpers_require_cmd fzf || return 1

  if [ ! -d "$root" ]; then
    _helpers_log_error "directory does not exist: $root"
    return 1
  fi

  local dirs
  dirs="$(_prj_list_dirs "$root" "$max_depth")"
  if [ -z "$dirs" ]; then
    _helpers_log_warn "no directories found under $root"
    return 1
  fi

  local selected
  # shellcheck disable=SC2016
  selected="$(
    printf '%s\n' "$dirs" | _PRJ_ROOT="$root" fzf \
      --prompt="${prompt}> " \
      --query="$query" \
      --select-1 \
      --exit-0 \
      --height=60% \
      --layout=reverse \
      --preview='ls -la "$_PRJ_ROOT/"{} 2>/dev/null' \
      --preview-window='right:45%:wrap'
  )"

  [ -n "$selected" ] || return 130
  printf '%s/%s\n' "$root" "$selected"
}

_prj_dispatch() {
  local action="$1" # cd | editor
  local mode="$2"   # repos | dirs
  local default_dir="$3"
  local default_depth="$4"
  local prompt="$5"
  shift 5

  local root="$default_dir"
  local max_depth="$default_depth"
  local editor="${HELPERS_EDITOR:-code}"
  local query=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        cat <<EOF
Usage: ${prompt} [options] [query]

Options:
  -d, --dir <path>      Root directory (default: ${default_dir})
      --depth <N>       Max search depth (default: ${default_depth:-unlimited})
      --editor <cmd>    Editor command for *code helpers (default: ${editor})
  -h, --help            Show this help
EOF
        return 0
        ;;
      -d|--dir)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        root="$2"
        shift 2
        ;;
      --dir=*)
        root="${1#*=}"
        shift
        ;;
      --depth)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        max_depth="$2"
        shift 2
        ;;
      --depth=*)
        max_depth="${1#*=}"
        shift
        ;;
      --editor)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        editor="$2"
        shift 2
        ;;
      --editor=*)
        editor="${1#*=}"
        shift
        ;;
      --)
        shift
        query="$*"
        break
        ;;
      -*)
        _helpers_log_error "unknown option: $1"
        return 1
        ;;
      *)
        if [ -n "$query" ]; then
          query="${query} $1"
        else
          query="$1"
        fi
        shift
        ;;
    esac
  done

  local target rc=0
  if [ "$mode" = "repos" ]; then
    target="$(_prj_pick_repo "$root" "$max_depth" "$prompt" "$query")" || rc=$?
  else
    target="$(_prj_pick_dir "$root" "$max_depth" "$prompt" "$query")" || rc=$?
  fi

  # Esc / Ctrl-C in fzf -> return cleanly without changing directory
  if [ $rc -eq 130 ]; then
    return 0
  elif [ $rc -ne 0 ] || [ -z "$target" ]; then
    return $rc
  fi

  if [ "$action" = "cd" ]; then
    cd -- "$target" || return 1
  else
    _helpers_require_cmd "$editor" || return 1
    "$editor" "$target"
  fi
}

prj() {
  _prj_dispatch cd repos "${HELPERS_SRC_DIR:-$HOME/Src}" "${HELPERS_SRC_DEPTH:-6}" "prj" "$@"
}

prjcode() {
  _prj_dispatch editor repos "${HELPERS_SRC_DIR:-$HOME/Src}" "${HELPERS_SRC_DEPTH:-6}" "prjcode" "$@"
}

prjold() {
  if [ -z "${HELPERS_SRC_OLD_DIR:-}" ]; then
    _helpers_log_error "HELPERS_SRC_OLD_DIR is not configured (set it in: helpers config)"
    return 1
  fi
  _prj_dispatch cd dirs "$HELPERS_SRC_OLD_DIR" "1" "prjold" "$@"
}

prjcodeold() {
  if [ -z "${HELPERS_SRC_OLD_DIR:-}" ]; then
    _helpers_log_error "HELPERS_SRC_OLD_DIR is not configured (set it in: helpers config)"
    return 1
  fi
  _prj_dispatch editor dirs "$HELPERS_SRC_OLD_DIR" "1" "prjcodeold" "$@"
}

work() {
  _prj_dispatch cd dirs "${HELPERS_WORK_DIR:-$HOME/Work}" "${HELPERS_WORK_DEPTH:-2}" "work" "$@"
}

workcode() {
  _prj_dispatch editor dirs "${HELPERS_WORK_DIR:-$HOME/Work}" "${HELPERS_WORK_DEPTH:-2}" "workcode" "$@"
}
