# shellcheck shell=bash
# Shared helper utilities (bash & zsh compatible).

_helpers_is_tty_err() {
  [ -t 2 ] && [ -z "${NO_COLOR:-}" ]
}

_helpers_log_info() {
  if _helpers_is_tty_err; then
    printf '\033[0;34m[helpers]\033[0m %s\n' "$*" >&2
  else
    printf '[helpers] %s\n' "$*" >&2
  fi
}

_helpers_log_ok() {
  if _helpers_is_tty_err; then
    printf '\033[0;32m[helpers]\033[0m %s\n' "$*" >&2
  else
    printf '[helpers] %s\n' "$*" >&2
  fi
}

_helpers_log_warn() {
  if _helpers_is_tty_err; then
    printf '\033[0;33m[helpers]\033[0m %s\n' "$*" >&2
  else
    printf '[helpers] WARN: %s\n' "$*" >&2
  fi
}

_helpers_log_error() {
  if _helpers_is_tty_err; then
    printf '\033[0;31m[helpers]\033[0m %s\n' "$*" >&2
  else
    printf '[helpers] ERROR: %s\n' "$*" >&2
  fi
}

_helpers_require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    _helpers_log_error "required command not found: $cmd"
    return 1
  fi
}

# Print UTC date offset by N days in YYYY-MM-DD format (portable macOS + Linux).
_helpers_date_offset_utc() {
  local days="${1:-1}"
  local out

  if out="$(date -u -v+"${days}"d +%Y-%m-%d 2>/dev/null)"; then
    printf '%s\n' "$out"
    return 0
  fi

  if out="$(date -u -d "+${days} day" +%Y-%m-%d 2>/dev/null)"; then
    printf '%s\n' "$out"
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import datetime, sys; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=int(sys.argv[1]))).strftime('%Y-%m-%d'))" "$days"
    return $?
  fi

  _helpers_log_error "could not compute UTC date offset (unsupported date binary and no python3)"
  return 1
}
