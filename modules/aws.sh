# shellcheck shell=bash
# AWS helper functions (bash & zsh compatible).
#
# @cmd awspsql - Connect to AWS RDS/Aurora PostgreSQL via IAM auth token
# @cmd awstunnel - Open AWS SSM port-forward tunnel via bastion to RDS/remote host
# @cmd aws_ssm_tunnel - Alias for awstunnel
# @cmd awsp - Switch AWS_PROFILE (+ AWS_REGION) interactively via fzf
# @cmd aws_profile - Alias for awsp
# @cmd creds_login - Pick a credsd credential via fzf (expired first) and run creds login

_aws_check_session() {
  local profile="$1"
  local auto_sso="${2:-0}"

  if aws sts get-caller-identity --profile "$profile" >/dev/null 2>&1; then
    return 0
  fi

  if [ "$auto_sso" -eq 1 ]; then
    _helpers_log_info "AWS session for '$profile' expired; running aws sso login..."
    aws sso login --profile "$profile" || return 1
    return 0
  fi

  _helpers_log_warn "AWS session for profile '$profile' is not active or expired."
  _helpers_log_warn "Run: aws sso login --profile $profile (or re-run with --sso)"
  return 1
}

_aws_resolve_region() {
  local profile="$1"
  local region=""

  region="$(aws configure get region --profile "$profile" 2>/dev/null | head -n 1 | tr -d '[:space:]')"
  if [ -n "$region" ]; then
    printf '%s\n' "$region"
    return 0
  fi

  printf '%s\n' "${AWS_REGION:-${AWS_DEFAULT_REGION:-${HELPERS_AWS_DEFAULT_REGION:-eu-west-1}}}"
}

_aws_list_pg_endpoints() {
  local profile="$1"
  local region="$2"
  local all_engines="${3:-0}"

  local inst_json="" clus_json=""
  inst_json="$(aws rds describe-db-instances --output json --profile "$profile" --region "$region" 2>/dev/null || true)"
  clus_json="$(aws rds describe-db-clusters --output json --profile "$profile" --region "$region" 2>/dev/null || true)"

  local lines=""

  if [ -n "$inst_json" ]; then
    local inst_lines
    inst_lines="$(printf '%s' "$inst_json" | jq -r --argjson all "$all_engines" '
      .DBInstances // [] | .[] |
      select(.Endpoint.Address != null) |
      select($all == 1 or ((.Engine // "") | ascii_downcase | contains("postgres"))) |
      "\(.Endpoint.Address)\t\(.Endpoint.Port // 5432)\tinstance\t\(.DBInstanceIdentifier // "-")\t\(.Engine // "-")"
    ' 2>/dev/null || true)"
    [ -n "$inst_lines" ] && lines="${lines}${inst_lines}
"
  fi

  if [ -n "$clus_json" ]; then
    local clus_lines
    clus_lines="$(printf '%s' "$clus_json" | jq -r --argjson all "$all_engines" '
      .DBClusters // [] | .[] |
      select($all == 1 or ((.Engine // "") | ascii_downcase | contains("postgres"))) |
      (
        if .Endpoint != null then
          "\(.Endpoint)\t\(.Port // 5432)\tcluster-writer\t\(.DBClusterIdentifier // "-")\t\(.Engine // "-")"
        else empty end
      ),
      (
        if .ReaderEndpoint != null then
          "\(.ReaderEndpoint)\t\(.Port // 5432)\tcluster-reader\t\(.DBClusterIdentifier // "-")\t\(.Engine // "-")"
        else empty end
      )
    ' 2>/dev/null || true)"
    [ -n "$clus_lines" ] && lines="${lines}${clus_lines}
"
  fi

  printf '%s' "$lines" | awk 'NF && !seen[$1 "\t" $2]++'
}

_awspsql_usage() {
  cat <<'EOF'
Usage:
  awspsql [options] [-- <psql-args...>]

Connects to an AWS RDS instance or Aurora cluster (PostgreSQL) using a
short-lived IAM authentication token.

Options:
  -p, --profile <name>     AWS profile (default: pick via fzf)
  -r, --region <region>    AWS region (default: profile region or eu-west-1)
  -u, --user <username>    PostgreSQL IAM username (default: pick via fzf from $AWSPSQL_USERS)
  -d, --db <dbname>        Database name (default: template1)
  -H, --host <endpoint>    RDS endpoint hostname (default: discover instances & clusters via AWS API)
  -P, --port <port>        RDS port (default: endpoint port or 5432)
  -l, --local [port]       Connect via localhost:<port> (SSH/SSM tunnel); token still uses RDS host+port
      --direct             Skip remote/localhost prompt and connect directly to RDS endpoint
  -t, --token-only         Print IAM auth token to stdout and exit (useful for DataGrip/DBeaver)
      --sso                Automatically run `aws sso login` if the profile session is expired
      --no-sso-check       Skip pre-flight `aws sts get-caller-identity` check
      --all-engines        Include non-PostgreSQL RDS endpoints in picker
  -h, --help               Show this help

Environment:
  HELPERS_AWSPSQL_USERS    Colon-separated default usernames for fzf picker
                           (configure via `helpers config`; legacy alias: AWSPSQL_USERS)
  HELPERS_AWS_DEFAULT_REGION Fallback AWS region (default: eu-west-1)

Examples:
  awspsql                                         # Fully interactive (profile -> endpoint -> user -> direct/localhost)
  awspsql -p prod -d myapp --direct               # Direct connect with preset profile & db
  awspsql -p prod --local 15432                   # Connect through local tunnel on port 15432
  awspsql -p prod --token-only | pbcopy           # Copy 15-min IAM token to clipboard
EOF
}

awspsql() {
  _helpers_require_cmd aws || return 1
  _helpers_require_cmd jq || return 1

  local profile=""
  local region=""
  local pg_user=""
  local dbname="template1"
  local rds_endpoint=""
  local rds_port=""
  local connect_mode="ask" # ask | direct | local
  local local_port=""
  local token_only=0
  local auto_sso=0
  local check_sso=1
  local all_engines=0

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _awspsql_usage
        return 0
        ;;
      -p|--profile)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        profile="$2"
        shift 2
        ;;
      --profile=*)
        profile="${1#*=}"
        shift
        ;;
      -r|--region)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        region="$2"
        shift 2
        ;;
      --region=*)
        region="${1#*=}"
        shift
        ;;
      -u|--user)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        pg_user="$2"
        shift 2
        ;;
      --user=*)
        pg_user="${1#*=}"
        shift
        ;;
      -d|--db|--dbname)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        dbname="$2"
        shift 2
        ;;
      --db=*|--dbname=*)
        dbname="${1#*=}"
        shift
        ;;
      -H|--host)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        rds_endpoint="$2"
        shift 2
        ;;
      --host=*)
        rds_endpoint="${1#*=}"
        shift
        ;;
      -P|--port)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        rds_port="$2"
        shift 2
        ;;
      --port=*)
        rds_port="${1#*=}"
        shift
        ;;
      -l|--local)
        connect_mode="local"
        if [ $# -ge 2 ] && [ "${2#-}" = "$2" ] && [ "$2" != "--" ]; then
          case "$2" in
            *[!0-9]*) ;;
            *) local_port="$2"; shift ;;
          esac
        fi
        shift
        ;;
      --local=*)
        connect_mode="local"
        local_port="${1#*=}"
        shift
        ;;
      --direct)
        connect_mode="direct"
        shift
        ;;
      -t|--token-only)
        token_only=1
        shift
        ;;
      --sso)
        auto_sso=1
        shift
        ;;
      --no-sso-check)
        check_sso=0
        shift
        ;;
      --all-engines)
        all_engines=1
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: awspsql --help)"
        return 1
        ;;
      *)
        _helpers_log_error "unexpected argument: $1 (pass psql args after --)"
        return 1
        ;;
    esac
  done

  if [ "$token_only" -eq 0 ]; then
    _helpers_require_cmd psql || return 1
  fi

  # 1. Select AWS profile
  if [ -z "$profile" ]; then
    _helpers_require_cmd fzf || return 1
    local profiles
    profiles="$(aws configure list-profiles 2>/dev/null)"
    if [ -z "$profiles" ]; then
      _helpers_log_error "no AWS profiles found"
      return 1
    fi
    profile="$(printf '%s\n' "$profiles" | fzf --prompt="AWS profile> " --height=50% --layout=reverse)" || return 0
    [ -n "$profile" ] || return 0
  fi

  if [ "$check_sso" -eq 1 ]; then
    _aws_check_session "$profile" "$auto_sso" || return 1
  fi

  # 2. Resolve region
  if [ -z "$region" ]; then
    region="$(_aws_resolve_region "$profile")"
  fi

  _helpers_log_info "Using AWS_PROFILE=${profile} (region=${region})"

  # 3. Discover and select RDS instance / Aurora cluster endpoint
  if [ -z "$rds_endpoint" ]; then
    _helpers_require_cmd fzf || return 1
    local endpoints picked
    endpoints="$(_aws_list_pg_endpoints "$profile" "$region" "$all_engines")"
    if [ -z "$endpoints" ]; then
      _helpers_log_error "no PostgreSQL RDS instances or Aurora clusters found in ${region} (profile=${profile})"
      return 1
    fi

    picked="$(printf '%s\n' "$endpoints" | fzf \
      --prompt="RDS endpoint (${region})> " \
      --delimiter='\t' \
      --with-nth='3,4,1,2' \
      --height=50% \
      --layout=reverse)" || return 0
    [ -n "$picked" ] || return 0

    rds_endpoint="$(printf '%s' "$picked" | awk -F'\t' '{print $1}')"
    if [ -z "$rds_port" ]; then
      rds_port="$(printf '%s' "$picked" | awk -F'\t' '{print $2}')"
    fi
  fi

  rds_port="${rds_port:-5432}"
  export RDS_ENDPOINT="$rds_endpoint"
  _helpers_log_info "Using RDS_ENDPOINT=${rds_endpoint}:${rds_port}"

  # 4. Select PostgreSQL IAM username (supports custom typed username via --print-query)
  if [ -z "$pg_user" ]; then
    _helpers_require_cmd fzf || return 1
    local users_raw="${HELPERS_AWSPSQL_USERS:-${AWSPSQL_USERS:-}}"
    local users_list fzf_out fzf_rc=0 q_line s_line
    if [ -n "$users_raw" ]; then
      users_list="$(printf '%s' "$users_raw" | tr ':' '\n')"
    else
      users_list="${USER:-postgres}"
      _helpers_log_info "Tip: configure preset usernames with HELPERS_AWSPSQL_USERS in \`helpers config\`."
    fi

    fzf_out="$(printf '%s\n' "$users_list" | fzf \
      --prompt="PG username (or type custom)> " \
      --print-query \
      --height=40% \
      --layout=reverse)" || fzf_rc=$?

    if [ $fzf_rc -eq 130 ]; then
      return 0
    fi

    q_line="$(printf '%s\n' "$fzf_out" | sed -n '1p')"
    s_line="$(printf '%s\n' "$fzf_out" | sed -n '2p')"
    pg_user="${s_line:-$q_line}"
    [ -n "$pg_user" ] || return 0
  fi

  # 5. Generate IAM auth token against the real RDS endpoint + port
  local pg_password
  if ! pg_password="$(aws rds generate-db-auth-token \
    --hostname "$rds_endpoint" \
    --port "$rds_port" \
    --profile "$profile" \
    --region "$region" \
    --username "$pg_user")"; then
    _helpers_log_error "failed to generate RDS IAM auth token"
    return 1
  fi

  if [ "$token_only" -eq 1 ]; then
    printf '%s\n' "$pg_password"
    return 0
  fi

  # 6. Choose direct RDS endpoint vs localhost tunnel
  local connect_host="$rds_endpoint"
  local connect_port="$rds_port"

  if [ "$connect_mode" = "ask" ]; then
    _helpers_require_cmd fzf || return 1
    local target_choice
    target_choice="$(printf '%s\nlocalhost\n' "$rds_endpoint" | fzf \
      --prompt="Connect via> " \
      --height=30% \
      --layout=reverse)" || return 0
    [ -n "$target_choice" ] || return 0
    if [ "$target_choice" = "localhost" ]; then
      connect_mode="local"
    else
      connect_mode="direct"
    fi
  fi

  if [ "$connect_mode" = "local" ]; then
    connect_host="localhost"
    connect_port="${local_port:-$rds_port}"
  fi

  _helpers_log_ok "Connecting to ${connect_host}:${connect_port}/${dbname} as ${pg_user}"
  PGPASSWORD="$pg_password" psql \
    "host=${connect_host} port=${connect_port} sslmode=require dbname=${dbname} user=${pg_user}" \
    "$@"
}

awsp() {
  _helpers_require_cmd aws || return 1

  local profile=""
  local auto_sso=0
  local do_unset=0

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        cat <<'EOF'
Usage:
  awsp [profile] [--sso]    Switch AWS_PROFILE (interactive fzf if omitted)
  awsp --unset              Unset AWS_PROFILE and AWS_REGION
EOF
        return 0
        ;;
      --sso)
        auto_sso=1
        shift
        ;;
      --unset|-u)
        do_unset=1
        shift
        ;;
      *)
        profile="$1"
        shift
        ;;
    esac
  done

  if [ "$do_unset" -eq 1 ]; then
    unset AWS_PROFILE AWS_REGION
    _helpers_log_ok "Unset AWS_PROFILE and AWS_REGION"
    return 0
  fi

  if [ -z "$profile" ]; then
    _helpers_require_cmd fzf || return 1
    local profiles
    profiles="$(aws configure list-profiles 2>/dev/null)"
    [ -n "$profiles" ] || { _helpers_log_error "no AWS profiles found"; return 1; }
    profile="$(printf '%s\n' "$profiles" | fzf --prompt="AWS_PROFILE> " --height=50% --layout=reverse)" || return 0
    [ -n "$profile" ] || return 0
  fi

  export AWS_PROFILE="$profile"
  local region
  region="$(aws configure get region --profile "$profile" 2>/dev/null | head -n 1 | tr -d '[:space:]')"
  if [ -n "$region" ]; then
    export AWS_REGION="$region"
    _helpers_log_ok "Switched to AWS_PROFILE=${AWS_PROFILE} (AWS_REGION=${AWS_REGION})"
  else
    _helpers_log_ok "Switched to AWS_PROFILE=${AWS_PROFILE}"
  fi

  if [ "$auto_sso" -eq 1 ]; then
    _aws_check_session "$profile" 1
  fi
}

aws_profile() {
  awsp "$@"
}

_aws_list_ssm_instances() {
  local profile="$1"
  local region="$2"

  local ssm_json ec2_json
  ssm_json="$(aws ssm describe-instance-information \
    --filters Key=PingStatus,Values=Online \
    --output json \
    --profile "$profile" \
    --region "$region" 2>/dev/null || true)"

  [ -n "$ssm_json" ] || return 0

  ec2_json="$(aws ec2 describe-instances \
    --filters Name=instance-state-name,Values=running \
    --output json \
    --profile "$profile" \
    --region "$region" 2>/dev/null || printf '{"Reservations":[]}')"

  jq -rn --argjson ssm "$ssm_json" --argjson ec2 "$ec2_json" '
    (
      [ $ec2.Reservations // [] | .[].Instances // [] | .[]
        | {
            key: .InstanceId,
            value: ((.Tags // [] | map(select(.Key == "Name")) | .[0].Value) // "")
          }
      ] | from_entries
    ) as $names
    | $ssm.InstanceInformationList // [] | .[]
    | .InstanceId as $id
    | ($names[$id] // "" | if . == "" then (.ComputerName // "-") else . end) as $name
    | "\($id)\t\($name)\t\(.IPAddress // "-")\t\(.PlatformName // "-")"
  ' 2>/dev/null
}

_awstunnel_usage() {
  cat <<'EOF'
Usage:
  awstunnel [options]
  aws_ssm_tunnel [options]

Opens an AWS SSM port-forwarding tunnel through an SSM-enabled EC2 bastion
to a remote host (RDS/Aurora endpoint or custom host:port).

Options:
  -p, --profile <name>      AWS profile (default: pick via fzf)
  -r, --region <region>     AWS region (default: profile region or eu-west-1)
  -i, --instance <id>       Bastion EC2 instance ID (default: pick SSM-online instance via fzf)
  -H, --host <hostname>     Remote target hostname (default: pick RDS/Aurora or type host:port in fzf)
  -P, --remote-port <port>  Remote target port (default: endpoint port or 5432)
  -l, --local-port <port>   Local port to bind on localhost (default: same as remote port)
      --sso                 Auto-run `aws sso login` if session is expired
      --no-sso-check        Skip pre-flight `aws sts get-caller-identity` check
      --all-engines         Include non-PostgreSQL RDS endpoints in target picker
  -h, --help                Show this help

Examples:
  awstunnel                                       # Interactive: profile -> bastion -> RDS endpoint
  awstunnel -p prod -l 15432                      # Bind on localhost:15432 (pair with: awspsql -p prod --local 15432)
  awstunnel -p prod -H redis.internal -P 6379 -l 16379
EOF
}

awstunnel() {
  _helpers_require_cmd aws || return 1
  _helpers_require_cmd jq || return 1

  local profile=""
  local region=""
  local instance_id=""
  local remote_host=""
  local remote_port=""
  local local_port=""
  local auto_sso=0
  local check_sso=1
  local all_engines=0

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _awstunnel_usage
        return 0
        ;;
      -p|--profile)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        profile="$2"
        shift 2
        ;;
      --profile=*)
        profile="${1#*=}"
        shift
        ;;
      -r|--region)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        region="$2"
        shift 2
        ;;
      --region=*)
        region="${1#*=}"
        shift
        ;;
      -i|--instance)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        instance_id="$2"
        shift 2
        ;;
      --instance=*)
        instance_id="${1#*=}"
        shift
        ;;
      -H|--host)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        remote_host="$2"
        shift 2
        ;;
      --host=*)
        remote_host="${1#*=}"
        shift
        ;;
      -P|--remote-port|--port)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        remote_port="$2"
        shift 2
        ;;
      --remote-port=*|--port=*)
        remote_port="${1#*=}"
        shift
        ;;
      -l|--local-port|--local)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        local_port="$2"
        shift 2
        ;;
      --local-port=*|--local=*)
        local_port="${1#*=}"
        shift
        ;;
      --sso)
        auto_sso=1
        shift
        ;;
      --no-sso-check)
        check_sso=0
        shift
        ;;
      --all-engines)
        all_engines=1
        shift
        ;;
      *)
        _helpers_log_error "unknown option: $1 (try: awstunnel --help)"
        return 1
        ;;
    esac
  done

  # 1. Pick AWS profile
  if [ -z "$profile" ]; then
    _helpers_require_cmd fzf || return 1
    local profiles
    profiles="$(aws configure list-profiles 2>/dev/null)"
    [ -n "$profiles" ] || { _helpers_log_error "no AWS profiles found"; return 1; }
    profile="$(printf '%s\n' "$profiles" | fzf --prompt="AWS profile> " --height=50% --layout=reverse)" || return 0
    [ -n "$profile" ] || return 0
  fi

  if [ "$check_sso" -eq 1 ]; then
    _aws_check_session "$profile" "$auto_sso" || return 1
  fi

  if [ -z "$region" ]; then
    region="$(_aws_resolve_region "$profile")"
  fi

  # 2. Pick SSM-online bastion EC2 instance
  if [ -z "$instance_id" ]; then
    _helpers_require_cmd fzf || return 1
    local instances picked_inst
    instances="$(_aws_list_ssm_instances "$profile" "$region")"
    if [ -z "$instances" ]; then
      _helpers_log_error "no online SSM instances found in ${region} (profile=${profile})"
      return 1
    fi
    picked_inst="$(printf '%s\n' "$instances" | fzf \
      --prompt="SSM bastion (${region})> " \
      --delimiter='\t' \
      --with-nth='2,1,3' \
      --height=50% \
      --layout=reverse)" || return 0
    [ -n "$picked_inst" ] || return 0
    instance_id="$(printf '%s' "$picked_inst" | awk -F'\t' '{print $1}')"
  fi

  # 3. Pick remote target (RDS/Aurora endpoints or custom typed host[:port])
  if [ -z "$remote_host" ]; then
    _helpers_require_cmd fzf || return 1
    local endpoints fzf_out fzf_rc=0 q_line s_line
    endpoints="$(_aws_list_pg_endpoints "$profile" "$region" "$all_engines")"
    fzf_out="$(printf '%s\n' "$endpoints" | fzf \
      --prompt="Target host (or type host:port)> " \
      --delimiter='\t' \
      --with-nth='3,4,1,2' \
      --print-query \
      --height=50% \
      --layout=reverse)" || fzf_rc=$?

    if [ $fzf_rc -eq 130 ]; then
      return 0
    fi

    q_line="$(printf '%s\n' "$fzf_out" | sed -n '1p')"
    s_line="$(printf '%s\n' "$fzf_out" | sed -n '2p')"

    if [ -n "$s_line" ]; then
      remote_host="$(printf '%s' "$s_line" | awk -F'\t' '{print $1}')"
      if [ -z "$remote_port" ]; then
        remote_port="$(printf '%s' "$s_line" | awk -F'\t' '{print $2}')"
      fi
    elif [ -n "$q_line" ]; then
      case "$q_line" in
        *:*)
          remote_host="${q_line%%:*}"
          [ -z "$remote_port" ] && remote_port="${q_line#*:}"
          ;;
        *)
          remote_host="$q_line"
          ;;
      esac
    else
      return 0
    fi
  fi

  remote_port="${remote_port:-5432}"
  local_port="${local_port:-$remote_port}"

  local params_json
  params_json="$(jq -cn \
    --arg host "$remote_host" \
    --arg rport "$remote_port" \
    --arg lport "$local_port" \
    '{host:[$host], portNumber:[$rport], localPortNumber:[$lport]}')"

  _helpers_log_ok "Starting SSM tunnel: localhost:${local_port} -> ${remote_host}:${remote_port} via ${instance_id} (${profile}/${region})"
  _helpers_log_info "Pair with: awspsql -p ${profile} -r ${region} -H ${remote_host} -P ${remote_port} --local ${local_port}"

  aws ssm start-session \
    --profile "$profile" \
    --region "$region" \
    --target "$instance_id" \
    --document-name AWS-StartPortForwardingSessionToRemoteHost \
    --parameters "$params_json"
}

aws_ssm_tunnel() {
  awstunnel "$@"
}

_creds_login_usage() {
  cat <<'EOF'
Usage:
  creds_login [options] [credential-name]

Lists AWS Credential Daemon (`credsd`) credentials sorted with expired /
unauthenticated entries first, lets you pick via fzf, and runs
`creds login --credential <name>`.

Options:
  -e, --expired           Only show expired / unauthenticated credentials
  -a, --all-expired       Run `creds login` for every expired credential
  -t, --tag <KEY[=VAL]>   Filter credentials by credsd tag
  -l, --ls                Print formatted status table without logging in
  -h, --help              Show this help

Examples:
  creds_login                    # Pick credential via fzf (expired on top) and login
  creds_login scroll-sso         # Login directly to `scroll-sso`
  creds_login --all-expired      # Re-authenticate all expired credentials
  creds_login --ls               # Show status overview of credsd credentials
EOF
}

creds_login() {
  _helpers_require_cmd creds || return 1

  local expired_only=0
  local all_expired=0
  local list_only=0
  local tag_filter=""
  local cred_name=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        _creds_login_usage
        return 0
        ;;
      -e|--expired)
        expired_only=1
        shift
        ;;
      -a|--all-expired)
        all_expired=1
        expired_only=1
        shift
        ;;
      -l|--ls|--list)
        list_only=1
        shift
        ;;
      -t|--tag)
        [ $# -ge 2 ] || { _helpers_log_error "missing value for $1"; return 1; }
        tag_filter="$2"
        shift 2
        ;;
      --tag=*)
        tag_filter="${1#*=}"
        shift
        ;;
      -*)
        _helpers_log_error "unknown option: $1 (try: creds_login --help)"
        return 1
        ;;
      *)
        cred_name="$1"
        shift
        ;;
    esac
  done

  if [ -n "$cred_name" ] && [ "$list_only" -eq 0 ]; then
    creds login --credential "$cred_name"
    return $?
  fi

  _helpers_require_cmd jq || return 1

  local raw_json
  if [ -n "$tag_filter" ]; then
    raw_json="$(creds -q list --format json --tag "$tag_filter" 2>&1)" || {
      _helpers_log_error "creds list failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  else
    raw_json="$(creds -q list --format json 2>&1)" || {
      _helpers_log_error "creds list failed"
      printf '%s\n' "$raw_json" >&2
      return 1
    }
  fi

  # Normalize both `[...]` and `{credentials: [...]}` shapes; sort expired/needs-login first.
  local rows
  rows="$(printf '%s' "$raw_json" | jq -r --argjson eonly "$expired_only" '
    (if type == "array" then . else (.credentials // []) end)
    | map(
        (.name // .credential // .id // "") as $name
        | ((.status // .state // "unknown") | tostring) as $st
        | (($st | ascii_downcase) | test("expir|unauth|logged_out|signed_out|invalid|missing|needs|error|fail")) as $is_exp
        | {
            name: $name,
            status: $st,
            is_expired: $is_exp,
            provider: ((.provider // .kind // .source // "-") | tostring),
            expires: ((.expires_at // .expiration // .session_expires_at // "-") | tostring)
          }
      )
    | map(select(.name != "" and ($eonly == 0 or .is_expired)))
    | sort_by((if .is_expired then 0 else 1 end), .name)
    | .[]
    | "\(.name)\t\(.status)\t\(.provider)\t\(.expires)"
  ' 2>/dev/null)" || {
    _helpers_log_error "failed to parse JSON from creds list"
    return 1
  }

  if [ -z "$rows" ]; then
    if [ "$expired_only" -eq 1 ]; then
      _helpers_log_ok "No expired credsd credentials found."
    else
      _helpers_log_info "No credsd credentials configured."
    fi
    return 0
  fi

  if [ "$list_only" -eq 1 ]; then
    printf '%-26s %-16s %-16s %s\n' "CREDENTIAL" "STATUS" "PROVIDER" "EXPIRES"
    printf '%s\n' "$rows" | awk -F'\t' '{ printf "%-26s %-16s %-16s %s\n", $1, $2, $3, $4 }'
    return 0
  fi

  local targets=""
  if [ "$all_expired" -eq 1 ]; then
    targets="$(printf '%s\n' "$rows" | awk -F'\t' '{print $1}')"
  else
    _helpers_require_cmd fzf || return 1
    local selected
    selected="$(
      printf '%s\n' "$rows" | awk -F'\t' '{ printf "%-26s %-16s %-16s %s\n", $1, $2, $3, $4 }' \
        | fzf -m --prompt="creds login (Tab for multiple)> " --height=50% --layout=reverse
    )" || return 0
    [ -n "$selected" ] || return 0
    targets="$(printf '%s\n' "$selected" | awk '{print $1}')"
  fi

  local name failed=0
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    _helpers_log_info "Running: creds login --credential ${name}"
    creds login --credential "$name" || failed=1
  done <<EOF
$targets
EOF
  return $failed
}
