# 仅在本次诊断内按协议合并查询，保留配置中关心的端口。
# 读取实际生效的配置，doctor 无须执行外部插件。
_config_listeners() {
    jq -r '.inbounds[] | select(.port|type=="number") |
        .port as $port |
        (if .protocol=="shadowsocks" then ((.settings.network // "tcp") | split(",")[])
         elif .streamSettings.tlsSettings.alpn==["h3"] or .streamSettings.network=="quic" or .streamSettings.network=="hysteria" then "udp"
         else "tcp" end) |
        if .=="tcp" or .=="udp" then [$port,.] | @tsv else error("invalid transport") end' "$CONFIG_FILE" 2>/dev/null
}

_doctor_listening_ports() {
    local _proto="$1" _wanted="$2" _tool _flags _matches
    for _tool in ss netstat; do
        _flags="-${_proto:0:1}ln"
        [ "$_tool" != ss ] || _flags+=H
        _matches=$("$_tool" "$_flags" 2>/dev/null | awk -v ports="$_wanted" '
            BEGIN { n=split(ports,p," "); for(i=1;i<=n;i++) wanted[p[i]]=1 }
            { sub(/^.*:/,"",$4); if ($4 in wanted) { print $4; delete wanted[$4] } }') || continue
        printf '%s\n' "$_matches"
        return 0
    done
    return 2
}

_doctor_site_listeners() {
    local _port="$1" _tool _flags _scope
    for _tool in ss netstat; do
        _flags=-ltn
        [ "$_tool" != ss ] || _flags=-ltnH
        _scope=$("$_tool" "$_flags" 2>/dev/null | awk -v p="$_port" '
            ($1=="LISTEN" || $1 ~ /^tcp/) && $4 ~ (":" p "$") {
                addr=$4; sub(/:[0-9]+$/, "", addr)
                sub(/^\[/,"",addr); sub(/\]$/,"",addr)
                sub(/^::ffff:/,"",addr)
                if (addr=="127.0.0.1") target=1
                if (addr !~ /^127\./ && addr!="::1") wide=1
            }
            END { print wide ? "wide" : target ? "local" : "missing" }') || continue
        case $_scope in
            local) echo "TCP/$_port 仅回环监听（含 127.0.0.1）"; return 0 ;;
            wide) echo "TCP/$_port 存在非回环监听，请核对同端口服务和防火墙"; return 1 ;;
            missing) echo "TCP/$_port 未发现 127.0.0.1 监听"; return 1 ;;
        esac
    done
    echo "TCP/$_port 监听范围未确认"
    return 2
}

# 只分析最终响应的 Alt-Svc 目标，不回显响应头、主机名或参数。
_doctor_site_headers() {
    awk -v backend="$1" '
        /^HTTP\// { other=internal=0 }
        tolower($0) ~ /^alt-svc:/ {
            sub(/^[^:]+:[[:space:]]*/, "")
            while (match($0, /(^|,)[[:space:]]*[^,;=[:space:]]+[[:space:]]*=[[:space:]]*"[^"]*:[0-9]+"/)) {
                dest=substr($0,RSTART,RLENGTH); sub(/^.*:/,"",dest); sub(/"$/,"",dest)
                if (dest+0==backend && backend!=443) internal=1
                else if (dest+0!=443) other=1
                $0=substr($0,RSTART+RLENGTH)
            }
        }
        END {
            if ($0 !~ /^[23][0-9][0-9]$/) print "failed"
            else print internal ? "backend" : other ? "other" : "ok"
        }'
}

# 只观察 HTTP 响应，不跟随重定向、不修改 CDN 或源站配置。
_doctor_edge_http() {
    local _id="$1" _plan _domain _address _port _result _code _redirect
    _plan=$(_edge_resolve_service_plan "$_id" <<< "$_G_STATE") || return 2
    jq -e '.enabled' <<< "$_plan" >/dev/null || return 0
    jq -e '.topologies.normal.static_eligible' <<< "$_plan" >/dev/null || return 2
    _port=$(jq -r '[.edge.profiles[] | select(.tls==false)][0].port // ""' <<< "$_plan") || return 2
    [ -n "$_port" ] || return 0
    [ "$(_edge_scheme "$_port")" = HTTP ] || return 2
    if [ "$_id" = argo ]; then
        _domain=$(_argo_domain) || return 2
    else
        _domain=$(st_get '.cforigin.domain') || return 2
    fi
    _address=$(_edge_client_address "$_id" "$_domain") || return 2
    _address=${_address:-$_domain}
    [[ $_domain =~ ^[A-Za-z0-9.-]+$ ]] || return 2
    if [[ $_address == *:* ]]; then
        _address=${_address#[}; _address=${_address%]}
        [[ $_address =~ ^[A-Fa-f0-9:.]+$ ]] || return 2
        _address="[$_address]"
    else
        [[ $_address =~ ^[A-Za-z0-9.-]+$ ]] || return 2
    fi
    _result=$(curl -q --noproxy '*' --connect-timeout 3 --max-time 6 -sS -o /dev/null \
        -H "Host: $_domain" -w '%{http_code} %{redirect_url}' \
        "http://$_address:$_port/" 2>/dev/null) || return 2
    _code=${_result%% *}; _redirect=${_result#* }
    [[ $_code =~ ^[0-9]{3}$ ]] || return 2
    if [[ $_code =~ ^30[12378]$ && ${_redirect,,} == https://* ]]; then
        printf '%s HTTP 入口被 HTTPS 重定向，请检查 CDN 规则\n' "$_id"
        return 1
    fi
    if [[ $_code == 2[0-9][0-9] ]]; then
        printf '%s HTTP 入口响应正常（%s）\n' "$_id" "$_code"
        return 0
    fi
    return 2
}

# 只报告已确认失败的快照；不读 manifest、不执行恢复。
_doctor_transaction_rollbacks() {
    local _dir _found=0
    for _dir in "$WORK_DIR"/.txn_*; do
        [[ -d $_dir && ! -L $_dir && ${_dir##*/} =~ ^[.]txn_[A-Za-z0-9]{6}$ ]] || continue
        [[ -f $_dir/.rollback_failed && ! -L $_dir/.rollback_failed ]] || continue
        printf '事务回滚未完全成功，快照保留于：%s（请人工核对）\n' "$_dir"
        _found=1
    done
    return "$_found"
}

_doctor() {
    _doctor_resources || :
    local _rc=0 _status=0 _ports _port _proto _id _G_STATE
    local _platform=0
    platform_detect_init >/dev/null 2>&1 || _platform=1
    if [ "$_platform" = 0 ]; then svc_status "$_SVC_XRAY" >/dev/null 2>&1 || _status=$?
    else _status=2; fi
    case $_status in
        0) echo 'Xray 服务运行中' ;;
        1) echo 'Xray 服务未运行'; _rc=1 ;;
        4) echo 'Xray 服务启动失败（failed）'; _rc=1 ;;
        *) echo 'Xray 服务未确认'; _rc=2 ;;
    esac
    _doctor_transaction_rollbacks || _rc=1
    if _G_STATE=$(_st_read_object "$STATE_FILE"); then
        local _owner=外部管理
        if [ -n "$(st_get '.web')" ]; then
            _owner=脚本托管
            if ! _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" || ! svc_status "$_SVC_WEB"; then
                echo '托管网站服务或归属未确认'; [ "$_rc" != 0 ] || _rc=2
            fi
            _cert_schedule_status http01
        fi
        if jq -e '(.reality.enabled == true or .web!=null) and (.reality | has("site_port"))' <<< "$_G_STATE" >/dev/null; then
            _status=0
            if _port=$(_reality_site_port) && [ -n "$_port" ]; then
                _doctor_site_listeners "$_port" || _status=$?
                if [ "$_status" = 1 ] || [ "$_rc" = 0 ]; then _rc=$_status; fi
            fi
            _status=0
            _reality_site_check doctor || _status=$?
            case $_status in
                0) echo "Reality 本机 HTTPS 网站正常（$_owner）" ;;
                3) echo "Reality 本机 HTTPS 可达（$_owner），请检查 Alt-Svc"; _rc=1 ;;
                2) echo 'Reality 本机 HTTPS 网站未确认'; if [ "$_rc" = 0 ]; then _rc=2; fi ;;
                *) echo 'Reality 本机 HTTPS 网站异常'; _rc=1 ;;
            esac
        fi
        for _id in argo cforigin; do
            [ "$(st_get ".$_id.enabled")" = true ] || continue
            _status=0
            if [ "$_id" = argo ]; then
                if [ "$_platform" = 0 ]; then svc_status "$_SVC_TUNNEL" >/dev/null 2>&1 || _status=$?
                else _status=2; fi
                case $_status in
                    0) echo 'Tunnel 服务运行中' ;;
                    1|3|4) echo 'Tunnel 服务未运行，请检查 cloudflared'; _rc=1 ;;
                    *) echo 'Tunnel 服务未确认'; [ "$_rc" != 0 ] || _rc=2 ;;
                esac
                _status=0
            fi
            _doctor_edge_http "$_id" || _status=$?
            case $_status in
                0) : ;;
                1) _rc=1 ;;
                *) echo "$_id HTTP 入口未确认"; [ "$_rc" != 0 ] || _rc=2 ;;
            esac
        done
        for _id in vlquic cforigin; do
            [ "$(st_get ".$_id.enabled")" = true ] || continue
            if [ "$_id" = cforigin ] && [ "$(st_get '.cforigin.origin_tls')" != true ]; then continue; fi
            _check_tls_certificate "$_id" "$(st_get ".$_id.domain")" "$(st_get ".$_id.cert")" "$(st_get ".$_id.key")" >/dev/null 2>&1 || {
                echo "$_id 证书校验失败"; _rc=1
            }
            _cert_schedule_status "$(st_get ".$_id.acme_method")"
        done
    else
        echo '状态文件不可读'; _rc=1
    fi
    if _xray_upgrade_test_config "$XRAY_BIN" >/dev/null 2>&1; then echo 'Xray 配置通过'
    else echo 'Xray 配置检查失败'; _rc=1; fi
    _ports=$(_config_listeners) || return 1
    local -A _wanted=() _listening=()
    while read -r _port _proto; do
        [ -n "$_port" ] || continue
        val_port "$_port" >/dev/null || return 1
        _wanted[$_proto]+="$_port "
    done <<< "$_ports"
    for _proto in "${!_wanted[@]}"; do
        [[ ${_wanted[$_proto]} == *' '*' '* ]] || continue
        _listening[$_proto]=$(_doctor_listening_ports "$_proto" "${_wanted[$_proto]}") || unset '_listening[$_proto]'
    done
    while read -r _port _proto; do
        [ -n "$_port" ] || continue
        _status=0
        if [[ -v _listening[$_proto] ]]; then
            [[ $'\n'${_listening[$_proto]}$'\n' == *$'\n'"$_port"$'\n'* ]] || _status=1
        else
            _port_mgr_probe "$_proto" "$_port" >/dev/null 2>&1 || _status=$?
        fi
        case $_status in
            0) echo "$_proto/$_port 本机有监听（进程归属未确认）" ;;
            1) echo "$_proto/$_port 未监听"; _rc=1 ;;
            *) echo "$_proto/$_port 监听未确认"; if [ "$_rc" = 0 ]; then _rc=2; fi ;;
        esac
    done <<< "$_ports"
    return "$_rc"
}

_doctor_resources() {
    local _proc="$_PROC_ROOT" _exe _label _rss _hz _cpu
    _hz=$(getconf CLK_TCK 2>/dev/null) || _hz=""
    local _cg="${_PROC_ROOT%/proc}/sys/fs/cgroup" _limit _used _quota _period
    if is_standalone; then
        echo '服务管理：独立进程（无开机自启或常驻监督）'
        if [ -x "$_X2G_ROOT/tools/usr/bin/jq" ]; then echo 'jq：私有目录'; else echo 'jq：系统环境'; fi
    fi
    if [ -r "$_cg/memory.max" ] && read -r _limit < "$_cg/memory.max" && [[ $_limit =~ ^[0-9]+$ ]]; then
        echo "cgroup 内存上限 $((_limit/1048576)) MiB"
        if [ -r "$_cg/memory.current" ] && read -r _used < "$_cg/memory.current" && [[ $_used =~ ^[0-9]+$ ]]; then
            echo "cgroup 已用内存 $((_used/1048576)) MiB"
        fi
    elif [ -r "$_proc/meminfo" ]; then
        awk '/^MemTotal:/ {printf "系统内存 %.0f MiB\n",$2/1024}
             /^MemAvailable:/ {printf "可用内存 %.0f MiB\n",$2/1024}' "$_proc/meminfo"
    fi
    if [ -r "$_cg/cpu.max" ] && read -r _quota _period < "$_cg/cpu.max" && [[ $_quota =~ ^[0-9]+$ && $_period =~ ^[1-9][0-9]*$ ]]; then
        awk -v q="$_quota" -v p="$_period" 'BEGIN {printf "cgroup CPU 配额 %.2f 核\n",q/p}'
    fi
    if [ -r "$_cg/pids.max" ] && read -r _limit < "$_cg/pids.max" && [[ $_limit =~ ^[0-9]+$ ]]; then
        echo "cgroup PID 上限 $_limit"
    fi
    [ -d "$WORK_DIR" ] || return 0
    df -Pk "$WORK_DIR" 2>/dev/null | awk 'NR==2 && $4~/^[0-9]+$/ {printf "磁盘可用 %.0f MiB\n",$4/1024}' || :
    du -sk "$WORK_DIR" 2>/dev/null | awk 'NR==1 {printf "工作目录 %.1f MiB\n",$1/1024}' || :
    # 仅统计与托管文件相同 inode 的进程，不读命令行和环境变量。
    for _exe in "$_proc"/[0-9]*/exe; do
        if [[ $_exe -ef $XRAY_BIN ]]; then _label=Xray
        elif [[ $_exe -ef $ARGO_BIN ]]; then _label=cloudflared
        else continue; fi
        _rss=$(awk '/^VmRSS:/ {printf "%.0f",$2/1024}' "${_exe%/exe}/status" 2>/dev/null) || continue
        [ -n "$_rss" ] || continue
        _cpu=""
        if [[ $_hz =~ ^[1-9][0-9]*$ ]]; then
            _cpu=$(awk -v hz="$_hz" '
                {sub(/^.*\) /, "")}
                $12~/^[0-9]+$/ && $13~/^[0-9]+$/ {printf "，累计 CPU %.1f s",($12+$13)/hz}
            ' "${_exe%/exe}/stat" 2>/dev/null) || _cpu=""
        fi
        echo "$_label RSS $_rss MiB$_cpu"
    done
    return 0
}

