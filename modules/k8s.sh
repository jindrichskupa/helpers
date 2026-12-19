# shellcheck shell=bash
# Kubernetes helper functions using kubectl + fzf + jq (bash & zsh compatible).
#
# @cmd ksecret - Pick a Kubernetes Secret via fzf and print all keys base64-decoded
# @cmd klogs - Pick a Pod (+ container) via fzf and stream its logs
# @cmd kexec - Pick a Pod (+ container) via fzf and open an interactive shell
# @cmd kctx - Switch kubectl context via fzf (`kctx -` switches back)
# @cmd kns - Switch default namespace of current kubectl context via fzf (`kns -` switches back)
# @cmd kpf - Interactive kubectl port-forward via fzf (Service or Pod + port)
# @cmd kevents - Show Kubernetes events sorted chronologically (optional --warnings / --watch)

_k8s_pick_pod() {
  local ns="$1"
  local all_ns="$2"
  local prompt="$3"
  local query="$4"

  _helpers_require_cmd kubectl || return 1
  _helpers_require_cmd jq || return 1
  _helpers_require_cmd fzf || return 1

  local raw_json
  if [ "$all_ns" -eq 1 ]; then
    raw_json="$(kubectl get pods -A -o json 2>&1)" || {
      _helpers_log_error "kubectl get pods failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  elif [ -n "$ns" ]; then
    raw_json="$(kubectl get pods -n "$ns" -o json 2>&1)" || {
      _helpers_log_error "kubectl get pods -n $ns failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  else
    raw_json="$(kubectl get pods -o json 2>&1)" || {
      _helpers_log_error "kubectl get pods failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  fi

  local rows
  rows="$(printf '%s' "$raw_json" | jq -r '
    .items // [] | .[] |
    "\(.metadata.namespace)\t\(.metadata.name)\t\(.status.phase // "-")\t\([.spec.containers[].name] | join(","))"
  ' 2>/dev/null)"

  if [ -z "$rows" ]; then
    _helpers_log_warn "no pods found"
    return 1
  fi

  local with_nth="2,3,4"
  [ "$all_ns" -eq 1 ] && with_nth="1,2,3,4"

  local selected
  selected="$(
    printf '%s\n' "$rows" | fzf \
      --prompt="${prompt}> " \
      --query="$query" \
      --select-1 \
      --exit-0 \
      --delimiter='\t' \
      --with-nth="$with_nth" \
      --height=60% \
      --layout=reverse
  )" || return 130

  [ -n "$selected" ] || return 130
  printf '%s\n' "$selected"
}

_k8s_pick_container() {
  local containers_csv="$1"
  local explicit="$2"

  if [ -n "$explicit" ]; then
    printf '%s\n' "$explicit"
    return 0
  fi

  case "$containers_csv" in
    *,*)
      _helpers_require_cmd fzf || return 1
      local picked
      picked="$(printf '%s\n' "$containers_csv" | tr ',' '\n' | fzf \
        --prompt="Container> " \
        --height=30% \
        --layout=reverse)" || return 130
      [ -n "$picked" ] || return 130
      printf '%s\n' "$picked"
      ;;
    *)
      printf '%s\n' "$containers_csv"
      ;;
  esac
}

_ksecret_usage() {
  cat <<'EOF'
Usage:
  ksecret [options] [secret-name]

Interactively picks a Kubernetes Secret via fzf (or uses the given name) and
prints all its keys base64-decoded.

Options:
  -n, --namespace <ns>  Target namespace (default: current context namespace)
  -A, --all-namespaces  List secrets across all namespaces
  -k, --key <name>      Print only the raw decoded value of a single key (great for pbcopy)
      --keys            List only key names (without values)
      --json            Output decoded key/value map as JSON
  -h, --help            Show this help

Examples:
  ksecret                           # Pick secret in current ns and decode all keys
  ksecret -A                        # Pick secret across all namespaces
  ksecret my-secret --key password  # Print raw decoded value of `password`
EOF
}

ksecret() {
  _helpers_require_cmd kubectl || return 1
  _helpers_require_cmd jq || return 1

  local ns=""
  local all_ns=0
  local secret_name=""
  local only_key=""
  local keys_only=0
  local as_json=0

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _ksecret_usage
        return 0
        ;;
      -n|--namespace)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        ns="$2"
        shift 2
        ;;
      --namespace=*)
        ns="${1#*=}"
        shift
        ;;
      -A|--all-namespaces)
        all_ns=1
        shift
        ;;
      -k|--key)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        only_key="$2"
        shift 2
        ;;
      --key=*)
        only_key="${1#*=}"
        shift
        ;;
      --keys)
        keys_only=1
        shift
        ;;
      --json)
        as_json=1
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: ksecret --help)"
        return 1
        ;;
      *)
        secret_name="$1"
        shift
        ;;
    esac
  done

  if [ -z "$secret_name" ]; then
    _helpers_require_cmd fzf || return 1
    local list_json rows with_nth="2,3" selected
    if [ "$all_ns" -eq 1 ]; then
      list_json="$(kubectl get secrets -A -o json 2>&1)" || {
        _helpers_log_error "kubectl get secrets -A failed"
        printf '%s\n' "$list_json" >&2
        return 1
      }
      with_nth="1,2,3"
    elif [ -n "$ns" ]; then
      list_json="$(kubectl get secrets -n "$ns" -o json 2>&1)" || {
        _helpers_log_error "kubectl get secrets -n $ns failed"
        printf '%s\n' "$list_json" >&2
        return 1
      }
    else
      list_json="$(kubectl get secrets -o json 2>&1)" || {
        _helpers_log_error "kubectl get secrets failed"
        printf '%s\n' "$list_json" >&2
        return 1
      }
    fi

    rows="$(printf '%s' "$list_json" | jq -r '
      .items // [] | .[] |
      "\(.metadata.namespace)\t\(.metadata.name)\t\(.type // "-")"
    ' 2>/dev/null)"

    if [ -z "$rows" ]; then
      _helpers_log_warn "no secrets found"
      return 1
    fi

    selected="$(
      printf '%s\n' "$rows" | fzf \
        --prompt="Secret> " \
        --delimiter='\t' \
        --with-nth="$with_nth" \
        --height=60% \
        --layout=reverse
    )" || return 0
    [ -n "$selected" ] || return 0

    ns="$(printf '%s' "$selected" | awk -F'\t' '{print $1}')"
    secret_name="$(printf '%s' "$selected" | awk -F'\t' '{print $2}')"
  fi

  local secret_json
  if [ -n "$ns" ]; then
    secret_json="$(kubectl get secret -n "$ns" "$secret_name" -o json 2>&1)" || {
      _helpers_log_error "failed to get secret $ns/$secret_name"
      printf '%s\n' "$secret_json" >&2
      return 1
    }
  else
    secret_json="$(kubectl get secret "$secret_name" -o json 2>&1)" || {
      _helpers_log_error "failed to get secret $secret_name"
      printf '%s\n' "$secret_json" >&2
      return 1
    }
  fi

  if [ "$keys_only" -eq 1 ]; then
    printf '%s' "$secret_json" | jq -r '.data // {} | keys[]'
    return $?
  fi

  if [ -n "$only_key" ]; then
    local val
    if ! val="$(printf '%s' "$secret_json" | jq -er --arg k "$only_key" '.data[$k] | @base64d' 2>/dev/null)"; then
      _helpers_log_error "key '$only_key' not found in secret '$secret_name'"
      return 1
    fi
    printf '%s\n' "$val"
    return 0
  fi

  if [ "$as_json" -eq 1 ]; then
    printf '%s' "$secret_json" | jq '(.data // {}) | with_entries(.value |= @base64d)'
    return $?
  fi

  _helpers_log_info "Secret: ${ns:+${ns}/}${secret_name}"
  printf '%s' "$secret_json" | jq -r '
    (.data // {}) | to_entries[] |
    "\(.key)=\(.value | @base64d)"
  '
}

_klogs_usage() {
  cat <<'EOF'
Usage:
  klogs [options] [query] [-- <kubectl-logs-args...>]

Interactively picks a Pod (and container if multi-container) via fzf and
streams logs (`kubectl logs -f --tail=100`).

Options:
  -n, --namespace <ns>  Target namespace
  -A, --all-namespaces  List pods across all namespaces
  -c, --container <c>   Explicit container name
      --tail <N>        Initial tail lines (default: 100)
  -p, --previous        Show previous terminated container logs
      --no-follow       Print logs without `-f`
  -h, --help            Show this help
EOF
}

klogs() {
  local ns=""
  local all_ns=0
  local container=""
  local tail_lines="100"
  local previous=0
  local follow=1
  local query=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _klogs_usage
        return 0
        ;;
      -n|--namespace)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        ns="$2"
        shift 2
        ;;
      --namespace=*)
        ns="${1#*=}"
        shift
        ;;
      -A|--all-namespaces)
        all_ns=1
        shift
        ;;
      -c|--container)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        container="$2"
        shift 2
        ;;
      --container=*)
        container="${1#*=}"
        shift
        ;;
      --tail)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        tail_lines="$2"
        shift 2
        ;;
      --tail=*)
        tail_lines="${1#*=}"
        shift
        ;;
      -p|--previous)
        previous=1
        shift
        ;;
      --no-follow)
        follow=0
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (pass extra kubectl logs flags after --)"
        return 1
        ;;
      *)
        query="${query:+${query} }$1"
        shift
        ;;
    esac
  done

  local picked rc=0
  picked="$(_k8s_pick_pod "$ns" "$all_ns" "Pod logs" "$query")" || rc=$?
  [ $rc -eq 130 ] && return 0
  [ $rc -ne 0 ] && return $rc

  local pod_ns pod_name containers_csv
  pod_ns="$(printf '%s' "$picked" | awk -F'\t' '{print $1}')"
  pod_name="$(printf '%s' "$picked" | awk -F'\t' '{print $2}')"
  containers_csv="$(printf '%s' "$picked" | awk -F'\t' '{print $4}')"

  container="$(_k8s_pick_container "$containers_csv" "$container")" || rc=$?
  [ $rc -eq 130 ] && return 0
  [ $rc -ne 0 ] && return $rc

  set -- -n "$pod_ns" "$pod_name" "--tail=${tail_lines}" "$@"
  [ -n "$container" ] && set -- -c "$container" "$@"
  [ "$follow" -eq 1 ] && set -- -f "$@"
  [ "$previous" -eq 1 ] && set -- --previous "$@"

  _helpers_log_info "kubectl logs $*"
  kubectl logs "$@"
}

_kexec_usage() {
  cat <<'EOF'
Usage:
  kexec [options] [query] [-- <command...>]

Interactively picks a Pod (and container if multi-container) via fzf and opens
an interactive shell (`bash`, falling back to `sh`, or a custom command after `--`).

Options:
  -n, --namespace <ns>  Target namespace
  -A, --all-namespaces  List pods across all namespaces
  -c, --container <c>   Explicit container name
  -h, --help            Show this help
EOF
}

kexec() {
  local ns=""
  local all_ns=0
  local container=""
  local query=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _kexec_usage
        return 0
        ;;
      -n|--namespace)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        ns="$2"
        shift 2
        ;;
      --namespace=*)
        ns="${1#*=}"
        shift
        ;;
      -A|--all-namespaces)
        all_ns=1
        shift
        ;;
      -c|--container)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        container="$2"
        shift 2
        ;;
      --container=*)
        container="${1#*=}"
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (pass exec command after --)"
        return 1
        ;;
      *)
        query="${query:+${query} }$1"
        shift
        ;;
    esac
  done

  local picked rc=0
  picked="$(_k8s_pick_pod "$ns" "$all_ns" "Pod exec" "$query")" || rc=$?
  [ $rc -eq 130 ] && return 0
  [ $rc -ne 0 ] && return $rc

  local pod_ns pod_name containers_csv
  pod_ns="$(printf '%s' "$picked" | awk -F'\t' '{print $1}')"
  pod_name="$(printf '%s' "$picked" | awk -F'\t' '{print $2}')"
  containers_csv="$(printf '%s' "$picked" | awk -F'\t' '{print $4}')"

  container="$(_k8s_pick_container "$containers_csv" "$container")" || rc=$?
  [ $rc -eq 130 ] && return 0
  [ $rc -ne 0 ] && return $rc

  if [ $# -gt 0 ]; then
    _helpers_log_info "Exec into ${pod_ns}/${pod_name} (${container:-default}): $*"
    if [ -n "$container" ]; then
      kubectl exec -it -n "$pod_ns" "$pod_name" -c "$container" -- "$@"
    else
      kubectl exec -it -n "$pod_ns" "$pod_name" -- "$@"
    fi
  else
    _helpers_log_info "Opening shell in ${pod_ns}/${pod_name} (${container:-default})"
    if [ -n "$container" ]; then
      kubectl exec -it -n "$pod_ns" "$pod_name" -c "$container" -- sh -c 'if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi'
    else
      kubectl exec -it -n "$pod_ns" "$pod_name" -- sh -c 'if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi'
    fi
  fi
}

kctx() {
  _helpers_require_cmd kubectl || return 1

  local target="${1:-}"
  local current
  current="$(kubectl config current-context 2>/dev/null || true)"

  case "$target" in
    -h|--help)
      printf 'Usage: kctx [context | -]\n'
      return 0
      ;;
    -)
      if [ -z "${_K8S_PREV_CTX:-}" ]; then
        _helpers_log_error "no previous kubectl context recorded"
        return 1
      fi
      target="$_K8S_PREV_CTX"
      ;;
    "")
      _helpers_require_cmd fzf || return 1
      local contexts
      contexts="$(kubectl config get-contexts -o name 2>/dev/null)"
      [ -n "$contexts" ] || { _helpers_log_error "no kubectl contexts found"; return 1; }
      target="$(printf '%s\n' "$contexts" | fzf \
        --prompt="k8s context (current: ${current:-none})> " \
        --height=50% \
        --layout=reverse)" || return 0
      [ -n "$target" ] || return 0
      ;;
  esac

  if kubectl config use-context "$target"; then
    [ -n "$current" ] && [ "$current" != "$target" ] && _K8S_PREV_CTX="$current"
    return 0
  fi
  return 1
}

kns() {
  _helpers_require_cmd kubectl || return 1

  local target="${1:-}"
  local current
  current="$(kubectl config view --minify --output 'jsonpath={..namespace}' 2>/dev/null || true)"
  current="${current:-default}"

  case "$target" in
    -h|--help)
      printf 'Usage: kns [namespace | -]\n'
      return 0
      ;;
    -)
      if [ -z "${_K8S_PREV_NS:-}" ]; then
        _helpers_log_error "no previous namespace recorded"
        return 1
      fi
      target="$_K8S_PREV_NS"
      ;;
    "")
      _helpers_require_cmd fzf || return 1
      local namespaces
      namespaces="$(kubectl get namespaces -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)"
      [ -n "$namespaces" ] || { _helpers_log_error "could not list namespaces"; return 1; }
      target="$(printf '%s\n' "$namespaces" | fzf \
        --prompt="k8s namespace (current: ${current})> " \
        --height=50% \
        --layout=reverse)" || return 0
      [ -n "$target" ] || return 0
      ;;
  esac

  if kubectl config set-context --current --namespace="$target"; then
    [ -n "$current" ] && [ "$current" != "$target" ] && _K8S_PREV_NS="$current"
    return 0
  fi
  return 1
}

_kpf_usage() {
  cat <<'EOF'
Usage:
  kpf [options] [query]

Interactively picks a Kubernetes Service or Pod port via fzf and runs
`kubectl port-forward`. Privileged remote ports (<1024) automatically map to
`10000 + port` locally unless `--local-port` is specified.

Options:
  -n, --namespace <ns>    Target namespace (default: current context namespace)
  -A, --all-namespaces    List services & pods across all namespaces
      --services          Only list Services
      --pods              Only list Pods
  -l, --local-port <port> Explicit local port (default: remote port, or 10000+port if <1024)
      --address <addr>    Bind address (default: 127.0.0.1)
  -h, --help              Show this help

Examples:
  kpf                     # Pick Service or Pod port in current namespace
  kpf -A api              # Search across all namespaces for `api`
  kpf -l 15432 postgres   # Forward to localhost:15432
EOF
}

kpf() {
  _helpers_require_cmd kubectl || return 1
  _helpers_require_cmd jq || return 1
  _helpers_require_cmd fzf || return 1

  local ns=""
  local all_ns=0
  local kind_filter="both" # both | svc | pod
  local local_port=""
  local bind_addr="127.0.0.1"
  local query=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _kpf_usage
        return 0
        ;;
      -n|--namespace)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        ns="$2"
        shift 2
        ;;
      --namespace=*)
        ns="${1#*=}"
        shift
        ;;
      -A|--all-namespaces)
        all_ns=1
        shift
        ;;
      --services|--svc)
        kind_filter="svc"
        shift
        ;;
      --pods|--pod)
        kind_filter="pod"
        shift
        ;;
      -l|--local-port)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        local_port="$2"
        shift 2
        ;;
      --local-port=*)
        local_port="${1#*=}"
        shift
        ;;
      --address)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        bind_addr="$2"
        shift 2
        ;;
      --address=*)
        bind_addr="${1#*=}"
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: kpf --help)"
        return 1
        ;;
      *)
        query="${query:+${query} }$1"
        shift
        ;;
    esac
  done

  local resources="svc,pods"
  [ "$kind_filter" = "svc" ] && resources="svc"
  [ "$kind_filter" = "pod" ] && resources="pods"

  local raw_json
  if [ "$all_ns" -eq 1 ]; then
    raw_json="$(kubectl get "$resources" -A -o json 2>&1)" || {
      _helpers_log_error "kubectl get $resources -A failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  elif [ -n "$ns" ]; then
    raw_json="$(kubectl get "$resources" -n "$ns" -o json 2>&1)" || {
      _helpers_log_error "kubectl get $resources -n $ns failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  else
    raw_json="$(kubectl get "$resources" -o json 2>&1)" || {
      _helpers_log_error "kubectl get $resources failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  fi

  # Emit tab-separated: ns \t target(svc/name or pod/name) \t port \t display
  local rows
  rows="$(printf '%s' "$raw_json" | jq -r '
    .items // [] | .[] |
    if .kind == "Service" then
      .metadata.namespace as $ns |
      .metadata.name as $name |
      (.spec.ports // [])[] |
      "\($ns)\tsvc/\($name)\t\(.port)\t[svc]  \($name):\(.port)  (\(.name // .protocol // "tcp"))"
    elif .kind == "Pod" then
      .metadata.namespace as $ns |
      .metadata.name as $name |
      (.spec.containers // [])[] |
      .name as $cname |
      (.ports // [])[] |
      "\($ns)\tpod/\($name)\t\(.containerPort)\t[pod]  \($name):\(.containerPort)  (\($cname)/\(.name // .protocol // "tcp"))"
    else empty end
  ' 2>/dev/null)"

  if [ -z "$rows" ]; then
    _helpers_log_warn "no services or pods with exposed ports found"
    return 1
  fi

  local with_nth="4"
  [ "$all_ns" -eq 1 ] && with_nth="1,4"

  local selected
  selected="$(
    printf '%s\n' "$rows" | fzf \
      --prompt="Port-forward> " \
      --query="$query" \
      --select-1 \
      --exit-0 \
      --delimiter='\t' \
      --with-nth="$with_nth" \
      --height=60% \
      --layout=reverse
  )" || return 0
  [ -n "$selected" ] || return 0

  local target_ns target_obj remote_port
  target_ns="$(printf '%s' "$selected" | awk -F'\t' '{print $1}')"
  target_obj="$(printf '%s' "$selected" | awk -F'\t' '{print $2}')"
  remote_port="$(printf '%s' "$selected" | awk -F'\t' '{print $3}')"

  if [ -z "$local_port" ]; then
    if [ "$remote_port" -lt 1024 ] 2>/dev/null; then
      local_port="$((10000 + remote_port))"
    else
      local_port="$remote_port"
    fi
  fi

  _helpers_log_ok "Forwarding ${bind_addr}:${local_port} -> ${target_ns}/${target_obj}:${remote_port}"
  kubectl port-forward -n "$target_ns" --address "$bind_addr" "$target_obj" "${local_port}:${remote_port}"
}

_kevents_usage() {
  cat <<'EOF'
Usage:
  kevents [options]

Displays Kubernetes events sorted chronologically (newest at bottom).

Options:
  -n, --namespace <ns>  Target namespace (default: current context namespace)
  -A, --all-namespaces  Show events across all namespaces
  -W, --warnings        Show only Warning events
  -w, --watch           Stream new events continuously
      --tail <N>        Limit output to last N events (default: 40; 0 = all)
  -h, --help            Show this help
EOF
}

kevents() {
  _helpers_require_cmd kubectl || return 1

  local ns=""
  local all_ns=0
  local warnings_only=0
  local watch_mode=0
  local tail_n="40"

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _kevents_usage
        return 0
        ;;
      -n|--namespace)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        ns="$2"
        shift 2
        ;;
      --namespace=*)
        ns="${1#*=}"
        shift
        ;;
      -A|--all-namespaces)
        all_ns=1
        shift
        ;;
      -W|--warnings)
        warnings_only=1
        shift
        ;;
      -w|--watch)
        watch_mode=1
        shift
        ;;
      --tail)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        tail_n="$2"
        shift 2
        ;;
      --tail=*)
        tail_n="${1#*=}"
        shift
        ;;
      *)
        _helpers_log_error "unknown option: $1 (try: kevents --help)"
        return 1
        ;;
    esac
  done

  set -- get events --sort-by=.lastTimestamp
  if [ "$all_ns" -eq 1 ]; then
    set -- "$@" -A
  elif [ -n "$ns" ]; then
    set -- "$@" -n "$ns"
  fi
  [ "$warnings_only" -eq 1 ] && set -- "$@" --field-selector=type=Warning

  if [ "$watch_mode" -eq 1 ]; then
    kubectl "$@" -w
    return $?
  fi

  local out
  if ! out="$(kubectl "$@" 2>&1)"; then
    _helpers_log_error "kubectl $* failed"
    printf '%s\n' "$out" >&2
    return 1
  fi

  if [ "$tail_n" = "0" ]; then
    printf '%s\n' "$out"
  else
    # Keep header line + last N event lines
    printf '%s\n' "$out" | head -n 1
    printf '%s\n' "$out" | tail -n +2 | tail -n "$tail_n"
  fi
}
