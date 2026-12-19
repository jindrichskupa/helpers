# shellcheck shell=bash
# Everyday developer & network debugging helpers (bash & zsh compatible).
#
# @cmd jwt_decode - Decode JWT header and payload (from arg or stdin) with readable exp/iat
# @cmd tls_cert - Inspect TLS certificate (subject, issuer, SANs, expiry) of host[:port]
# @cmd ports - List listening TCP ports (optional filter or --kill via fzf)

_jwt_decode_usage() {
  cat <<'EOF'
Usage:
  jwt_decode [options] [token]
  echo "$TOKEN" | jwt_decode [options]

Decodes a JWT header and payload (strips optional `Bearer ` prefix) and prints
human-readable UTC timestamps and remaining validity for `exp`, `iat`, `nbf`.

Options:
      --raw      Print compact JSON `{header, payload}` only (for piping to jq)
  -h, --help     Show this help
EOF
}

jwt_decode() {
  _helpers_require_cmd python3 || return 1

  local raw_mode=0
  local token=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _jwt_decode_usage
        return 0
        ;;
      --raw)
        raw_mode=1
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: jwt_decode --help)"
        return 1
        ;;
      *)
        token="$1"
        shift
        ;;
    esac
  done

  if [ -z "$token" ]; then
    if [ -t 0 ]; then
      _jwt_decode_usage >&2
      return 1
    fi
    token="$(cat)"
  fi

  _JWT_INPUT="$token" _JWT_RAW="$raw_mode" python3 -S -c '
import base64, datetime, json, os, sys

tok = os.environ.get("_JWT_INPUT", "").strip()
raw_mode = os.environ.get("_JWT_RAW", "0") == "1"

# Strip surrounding quotes and optional Bearer prefix
if len(tok) >= 2 and tok[0] == tok[-1] and tok[0] in ("\"", "\x27"):
    tok = tok[1:-1].strip()
if tok.lower().startswith("bearer "):
    tok = tok[7:].strip()

parts = tok.split(".")
if len(parts) < 2:
    sys.stderr.write("[helpers] ERROR: invalid JWT (expected at least header.payload)\n")
    sys.exit(1)

def decode_part(seg):
    pad = "=" * ((4 - len(seg) % 4) % 4)
    return json.loads(base64.urlsafe_b64decode((seg + pad).encode("ascii")).decode("utf-8"))

try:
    header = decode_part(parts[0])
    payload = decode_part(parts[1])
except Exception as exc:
    sys.stderr.write(f"[helpers] ERROR: failed to decode JWT: {exc}\n")
    sys.exit(1)

if raw_mode:
    print(json.dumps({"header": header, "payload": payload}))
    sys.exit(0)

print("=== HEADER ===")
print(json.dumps(header, indent=2, sort_keys=True))
print("\n=== PAYLOAD ===")
print(json.dumps(payload, indent=2, sort_keys=True))

now = datetime.datetime.now(datetime.timezone.utc)
time_notes = []
for key in ("iat", "nbf", "exp"):
    val = payload.get(key)
    if isinstance(val, (int, float)):
        dt = datetime.datetime.fromtimestamp(val, tz=datetime.timezone.utc)
        iso = dt.strftime("%Y-%m-%d %H:%M:%S UTC")
        extra = ""
        if key == "exp":
            delta = int((dt - now).total_seconds())
            sign = "valid, expires in" if delta >= 0 else "EXPIRED"
            secs = abs(delta)
            days, rem = divmod(secs, 86400)
            hrs, rem = divmod(rem, 3600)
            mins, s = divmod(rem, 60)
            chunks = []
            if days: chunks.append(f"{days}d")
            if hrs: chunks.append(f"{hrs}h")
            if mins: chunks.append(f"{mins}m")
            if not chunks: chunks.append(f"{s}s")
            span = " ".join(chunks)
            extra = f" ({sign} {span})" if delta >= 0 else f" ({sign} {span} ago)"
        time_notes.append(f"  {key}: {iso}{extra}")

if time_notes:
    print("\n=== TIMESTAMPS ===")
    print("\n".join(time_notes))
'
}

_tls_cert_usage() {
  cat <<'EOF'
Usage:
  tls_cert [options] <host[:port]|https://url>

Connects to a TLS endpoint and prints certificate subject, issuer, SANs,
validity dates, and days until expiration.

Options:
      --full     Print full `openssl x509 -text` output
  -h, --help     Show this help

Examples:
  tls_cert gitlab.com
  tls_cert https://gitlab.company.cz/api/v4
  tls_cert db.internal:5432
EOF
}

tls_cert() {
  _helpers_require_cmd openssl || return 1

  local full=0
  local target=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _tls_cert_usage
        return 0
        ;;
      --full)
        full=1
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: tls_cert --help)"
        return 1
        ;;
      *)
        target="$1"
        shift
        ;;
    esac
  done

  if [ -z "$target" ]; then
    _tls_cert_usage >&2
    return 1
  fi

  # Strip scheme and path if caller passed a full URL
  target="${target#*://}"
  target="${target%%/*}"

  local host port
  case "$target" in
    *:*)
      host="${target%%:*}"
      port="${target#*:}"
      ;;
    *)
      host="$target"
      port="443"
      ;;
  esac

  local pem
  pem="$(openssl s_client -servername "$host" -connect "${host}:${port}" </dev/null 2>/dev/null \
    | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p')"

  if [ -z "$pem" ]; then
    _helpers_log_error "could not retrieve TLS certificate from ${host}:${port}"
    return 1
  fi

  if [ "$full" -eq 1 ]; then
    printf '%s\n' "$pem" | openssl x509 -noout -text
    return $?
  fi

  printf 'Endpoint: %s:%s\n' "$host" "$port"
  printf '%s\n' "$pem" | openssl x509 -noout -subject -issuer -dates -ext subjectAltName 2>/dev/null \
    || printf '%s\n' "$pem" | openssl x509 -noout -subject -issuer -dates
}

_ports_usage() {
  cat <<'EOF'
Usage:
  ports [options] [filter]

Lists listening TCP sockets with PID, command, user, and address:port.

Options:
  -k, --kill     Pick process(es) via fzf and send SIGTERM (or SIGKILL with -f)
  -f, --force    Use SIGKILL (-9) together with --kill
  -h, --help     Show this help

Examples:
  ports                 # List all listening TCP ports
  ports 5432            # Filter by port or process name
  ports --kill          # Interactively kill a listening process via fzf
EOF
}

ports() {
  local do_kill=0
  local force=0
  local filter=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _ports_usage
        return 0
        ;;
      -k|--kill)
        do_kill=1
        shift
        ;;
      -f|--force)
        force=1
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: ports --help)"
        return 1
        ;;
      *)
        filter="$1"
        shift
        ;;
    esac
  done

  local rows=""
  if command -v lsof >/dev/null 2>&1; then
    rows="$(lsof -iTCP -sTCP:LISTEN -nP 2>/dev/null | awk '
      NR > 1 {
        cmd = $1; pid = $2; user = $3; addr = $9
        key = pid "\t" addr
        if (!seen[key]++) {
          printf "%s\t%s\t%s\t%s\n", pid, cmd, user, addr
        }
      }
    ' | sort -t "$(printf '\t')" -k4,4)"
  elif command -v ss >/dev/null 2>&1; then
    rows="$(ss -tlnp 2>/dev/null | awk '
      NR > 1 {
        addr = $4
        pid = "-"; cmd = "-"
        if (match($0, /"[^"]+"/)) {
          cmd = substr($0, RSTART + 1, RLENGTH - 2)
        }
        if (match($0, /pid=[0-9]+/)) {
          pid = substr($0, RSTART + 4, RLENGTH - 4)
        }
        printf "%s\t%s\t-\t%s\n", pid, cmd, addr
      }
    ')"
  else
    _helpers_log_error "lsof or ss is required to list listening ports"
    return 1
  fi

  if [ -n "$filter" ]; then
    rows="$(printf '%s\n' "$rows" | grep -iF -- "$filter" || true)"
  fi

  if [ -z "$rows" ]; then
    if [ -n "$filter" ]; then
      _helpers_log_info "No listening TCP ports found matching '${filter}'."
    else
      _helpers_log_info "No listening TCP ports found."
    fi
    return 0
  fi

  if [ "$do_kill" -eq 0 ]; then
    printf '%-8s %-20s %-14s %s\n' "PID" "COMMAND" "USER" "ADDRESS"
    printf '%s\n' "$rows" | awk -F'\t' '{ printf "%-8s %-20s %-14s %s\n", $1, $2, $3, $4 }'
    return 0
  fi

  _helpers_require_cmd fzf || return 1
  local selected
  selected="$(
    printf '%s\n' "$rows" | awk -F'\t' '{ printf "%-8s %-20s %-14s %s\n", $1, $2, $3, $4 }' \
      | fzf -m --prompt="Kill process (Tab to select)> " --height=50% --layout=reverse
  )" || return 0
  [ -n "$selected" ] || return 0

  local sig="-TERM"
  [ "$force" -eq 1 ] && sig="-KILL"

  local line pid
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    pid="$(printf '%s' "$line" | awk '{print $1}')"
    case "$pid" in
      *[!0-9]*|"") continue ;;
    esac
    if kill "$sig" "$pid" 2>/dev/null; then
      _helpers_log_ok "Sent ${sig} to PID ${pid}"
    else
      _helpers_log_error "failed to signal PID ${pid}"
    fi
  done <<EOF
$selected
EOF
}
