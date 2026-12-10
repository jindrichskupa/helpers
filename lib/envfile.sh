# shellcheck shell=bash
# Safe .env / .envrc writer (upsert or append, never exposes secrets in argv).

_helpers_envfile_format_value() {
  local val="$1"
  local format="$2"

  # Plain token/URL values without whitespace or shell metacharacters need no quotes.
  case "$val" in
    ""|*[[:space:]\"\'\\\$\`\#\;\&\|\<\>\(\)\{\}\*\?\~]*)
      # Escape single quotes safely for both dotenv and shell export.
      local escaped
      escaped="$(printf '%s' "$val" | sed "s/'/'\\\\''/g")"
      printf "'%s'" "$escaped"
      ;;
    *)
      printf '%s' "$val"
      ;;
  esac
}

# Usage:
#   _helpers_envfile_set <file> <key> <value> [dotenv|export] [upsert|append]
_helpers_envfile_set() {
  local file="$1"
  local key="$2"
  local value="$3"
  local format="${4:-dotenv}"
  local write_mode="${5:-upsert}"

  if [ -z "$file" ] || [ -z "$key" ]; then
    _helpers_log_error "envfile_set requires <file> and <key>"
    return 1
  fi

  case "$key" in
    *[!A-Za-z0-9_]*|[0-9]*)
      _helpers_log_error "invalid environment variable name: $key"
      return 1
      ;;
  esac

  local formatted_val line
  formatted_val="$(_helpers_envfile_format_value "$value" "$format")"
  if [ "$format" = "export" ]; then
    line="export ${key}=${formatted_val}"
  else
    line="${key}=${formatted_val}"
  fi

  local parent_dir
  parent_dir="$(dirname -- "$file")"
  if [ ! -d "$parent_dir" ]; then
    mkdir -p -- "$parent_dir" || return 1
  fi

  if [ ! -e "$file" ]; then
    (
      umask 077
      printf '%s\n' "$line" > "$file"
    )
    return $?
  fi

  if [ "$write_mode" = "append" ]; then
    # Ensure trailing newline before appending if file is non-empty.
    if [ -s "$file" ]; then
      local last_char
      last_char="$(tail -c 1 "$file" 2>/dev/null | od -An -tu1 | tr -d '[:space:]')"
      if [ "$last_char" != "10" ]; then
        printf '\n' >> "$file"
      fi
    fi
    printf '%s\n' "$line" >> "$file"
    return $?
  fi

  # Upsert: replace first matching assignment (deduplicating any extras) or append at end.
  local tmp
  tmp="$(mktemp "${parent_dir}/.helpers-env.XXXXXX")" || return 1
  chmod 600 "$tmp" 2>/dev/null || true

  if [ ! -L "$file" ]; then
    cp -p -- "$file" "$tmp" 2>/dev/null || true
  fi

  if ! _HELPERS_ENV_KEY="$key" _HELPERS_ENV_LINE="$line" awk '
    BEGIN {
      key = ENVIRON["_HELPERS_ENV_KEY"]
      new_line = ENVIRON["_HELPERS_ENV_LINE"]
      pattern = "^[[:space:]]*(export[[:space:]]+)?" key "="
      replaced = 0
    }
    $0 ~ pattern {
      if (!replaced) {
        print new_line
        replaced = 1
      }
      next
    }
    { print }
    END {
      if (!replaced) {
        print new_line
      }
    }
  ' "$file" > "$tmp"; then
    rm -f -- "$tmp"
    _helpers_log_error "failed to update $file"
    return 1
  fi

  if [ -L "$file" ]; then
    cat -- "$tmp" > "$file"
    local rc=$?
    rm -f -- "$tmp"
    return $rc
  fi

  mv -- "$tmp" "$file"
}
