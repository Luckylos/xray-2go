# Standalone services and temporary tunnels
# ==============================================================================
# PID、启动时刻和可执行文件 inode 必须一起匹配；升级时路径上的程序可能已被替换。
_standalone_identity() {
    local _line _exe _arg
    IFS= read -r _line < "/proc/$1/stat" || return 2
    IFS= read -r -d '' _arg < "/proc/$1/cmdline" || return 2
    [ "$_arg" = "$_bin" ] || return 2
    if ! _exe=$(stat -Lc '%d:%i' "/proc/$1/exe" 2>/dev/null); then
        # PRoot 跨会话时 exe 链接可能已失效。用首个文件执行映射还原 Linux dev_t。
        local _major _minor _ino
        read -r _major _minor _ino < <(awk '$2 ~ /x/ && $5 != 0 {sub(/:/," ",$4); print $4,$5; exit}' "/proc/$1/maps") || return 2
        [[ $_major =~ ^[0-9a-f]+$ && $_minor =~ ^[0-9a-f]+$ && $_ino =~ ^[0-9]+$ ]] || return 2
        _major=$((16#$_major)); _minor=$((16#$_minor))
        _exe="$(( (_minor & 255) | ((_major & 4095) << 8) | ((_minor & ~255) << 12) | ((_major & ~4095) << 32) )):$_ino"
    fi
    set -- ${_line##*) }
    [ "$#" -ge 20 ] || return 2
    printf '%s %s' "${20}" "$_exe"
}

_standalone_boot_id() {
    local _id _file="$_PROC_ROOT/sys/kernel/random/boot_id"
    [ -r "$_file" ] && read -r _id < "$_file" &&
        [[ $_id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || return 1
    printf '%s' "$_id"
}

_standalone_status() {
    local _stamp _actual _start _exe _boot _current
    [ ! -L "$_file" ] || return 2
    [ -e "$_file" ] || return 1
    [ -f "$_file" ] && [ "$(stat -c %u:%h "$_file")" = "$EUID:1" ] &&
        read -r _pid _start _exe _boot < "$_file" && [[ $_pid =~ ^[1-9][0-9]*$ ]] && [ "$_pid" -gt 1 ] &&
        [[ $_start =~ ^[0-9]+$ && $_exe =~ ^[0-9]+:[0-9]+$ ]] || return 2
    if [ -n "$_boot" ]; then
        [[ $_boot =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] && _current=$(_standalone_boot_id) || return 2
        [ "$_boot" = "$_current" ] || return 1
    fi
    _stamp="$_start $_exe"
    [ -d "/proc/$_pid" ] || return 1
    if grep -q '^State:.*Z' "/proc/$_pid/status" 2>/dev/null; then return 1; fi
    _actual=$(_standalone_identity "$_pid" 2>/dev/null) && [ "$_actual" = "$_stamp" ] || return 2
}

_argo_temporary() { jq -es 'length==1 and .[0].argo.mode=="temporary"' <<< "$_G_STATE" >/dev/null 2>&1; }

_argo_quick_log_safe() {
    local _log="$WORK_DIR/quick.log"
    [ ! -L "$_log" ] && { [ ! -e "$_log" ] ||
        { [ -f "$_log" ] && [ "$(stat -c '%u:%h' "$_log")" = "$EUID:1" ]; }; }
}

_argo_domain() {
    if ! _argo_temporary; then st_get '.argo.domain'; return; fi
    local _log="$WORK_DIR/quick.log" _host
    svc_status "$_SVC_TUNNEL" && [ -f "$_log" ] && _argo_quick_log_safe || return 1
    _host=$(awk '
        tolower($0) ~ /(requesting|creating) (a )?new quick tunnel/ {host=""}
        /https:\/\/[^[:space:]]*\.trycloudflare\.com/ {
            host=""
            if (match($0,/https:\/\/[a-z0-9-]+\.trycloudflare\.com\/?([[:space:]|"]|$)/)) {
                host=substr($0,RSTART+8,RLENGTH-8); sub(/\/?[[:space:]|"]?$/,"",host)
                if (host=="api.trycloudflare.com" || host ~ /^-|-\.trycloudflare/ || length(host)>63+length(".trycloudflare.com")) host=""
            }
        }
        END {print host}' "$_log") || return 1
    [ -n "$_host" ] && printf '%s' "$_host"
}

_argo_quick_args() {
    local _port
    _port=$(port_of argo) && val_port "$_port" >/dev/null || return 1
    printf 'tunnel --no-autoupdate --logfile %s/quick.log --url http://127.0.0.1:%s' "$WORK_DIR" "$_port"
}

_argo_quick_template() {
    local _template _args
    _args=$(_argo_quick_args) || return 1
    _template=$("_svc_tpl_tunnel_$1" credentials) || return 1
    _template=${_template/credentials mode/temporary mode}
    _template=${_template/"EnvironmentFile=-$_ARGO_ENV_FILE"$'\n'/}
    printf '%s\n' "${_template/"tunnel --no-autoupdate --config $WORK_DIR/tunnel.yml run"/$_args}"
}

_standalone_args() {
    if [ "$_bin" = "$XRAY_BIN" ]; then
        _args=("$_bin" run -config "$CONFIG_FILE")
    elif _argo_temporary; then
        unset TUNNEL_TOKEN
        _args=("$_bin" tunnel --no-autoupdate --logfile "$WORK_DIR/quick.log" --url "http://127.0.0.1:$(port_of argo)")
    elif [ -f "$WORK_DIR/tunnel.json" ]; then
        _args=("$_bin" tunnel --no-autoupdate --config "$WORK_DIR/tunnel.yml" run)
    else
        TUNNEL_TOKEN=$(sed -n 's/^TUNNEL_TOKEN=//p' "$_ARGO_ENV_FILE") &&
            [ -n "$TUNNEL_TOKEN" ] && val_argo_token "$TUNNEL_TOKEN" >/dev/null || return 1
        export TUNNEL_TOKEN
        _args=("$_bin" tunnel --no-autoupdate run)
    fi
}

_standalone_service() (
    local _act=$1 _file="$WORK_DIR/$2.pid" _bin _pid _rc=0 _i _stamp _inode _tmp _fd _cmd
    local -a _args
    case "$2" in
        "$_SVC_XRAY") _bin=$XRAY_BIN ;;
        "$_SVC_TUNNEL") _bin=$ARGO_BIN ;;
        *) return 2 ;;
    esac
    _standalone_status || _rc=$?
    [ "$_rc" != 2 ] || { log_error "$2 进程归属无法确认"; return 2; }
    case "$_act" in
        status) return "$_rc" ;;
        disable) return 0 ;;
        start) [ "$_rc" != 0 ] || return 0 ;;
        stop|restart)
            if [ "$_rc" = 0 ]; then
                kill -TERM "$_pid" || return 1
                for ((_i=0; _i<100; _i++)); do
                    sleep 0.1
                    _rc=0; _standalone_status || _rc=$?
                    [ "$_rc" = 0 ] || break
                done
                [ "$_rc" = 1 ] || return 1
            fi
            rm -f -- "$_file" || return 1
            [ "$_act" = restart ] || return 0 ;;
        *) return 2 ;;
    esac
    for _cmd in setsid nohup; do
        command -v "$_cmd" >/dev/null || { log_error "启动缺少 $_cmd"; return 1; }
    done
    _standalone_args || return 1
    _inode=$(stat -Lc '%d:%i' "$_bin") || return 1
    local _boot
    _boot=$(_standalone_boot_id) || _boot=""
    _tmp=$(mktemp "$_file.XXXXXX") || return 1
    # 在记录发布前延后处理中断；发布后由调用方的事务负责停止。
    local _interrupted=0
    trap '_interrupted=1' HUP INT TERM
    set +m
    (
        # 子进程不能继承部署锁、服务锁和调用方的管道。
        for _fd in /proc/self/fd/*; do
            _fd=${_fd##*/}
            if [[ $_fd =~ ^[0-9]+$ ]] && [ "$_fd" -gt 2 ]; then eval "exec $_fd>&-"; fi
        done
        cd "$WORK_DIR" || exit 1
        exec nohup setsid "${_args[@]}"
    ) </dev/null >/dev/null 2>&1 &
    _pid=$!
    for ((_i=0; _i<50; _i++)); do
        sleep 0.1
        [ "$_interrupted" = 0 ] && kill -0 "$_pid" 2>/dev/null || break
        if _stamp=$(_standalone_identity "$_pid" 2>/dev/null) && [ "${_stamp#* }" = "$_inode" ]; then
            if printf '%s %s\n' "$_pid" "$_stamp${_boot:+ $_boot}" > "$_tmp" && mv -fT "$_tmp" "$_file"; then
                [ "$_interrupted" = 0 ] && return 0
                _standalone_service stop "$2" || return 2
                return 1
            fi
            break
        fi
    done
    # 仅清理仍属于本次启动的后台任务，避免对已退出后复用的 PID 发信号。
    if jobs -pr | grep -Fxq "$_pid"; then
        kill -TERM "$_pid" 2>/dev/null || :
        for ((_i=0; _i<30; _i++)); do
            jobs -pr | grep -Fxq "$_pid" || break
            command sleep 0.1
        done
        if jobs -pr | grep -Fxq "$_pid"; then
            log_error "新进程未退出，请核对 PID $_pid"
            return 2
        fi
    fi
    rm -f -- "$_tmp"
    return 1
)

# 换用新文件，旧进程退出前的日志仍写到旧 inode。
_argo_quick_start() {
    local _log="$WORK_DIR/quick.log" _new _rc=0
    if [ "$1" = start ]; then
        svc_status "$2" || _rc=$?
        case "$_rc" in 0) return 0 ;; 1|3|4) : ;; *) return 1 ;; esac
    fi
    _argo_quick_log_safe || return 1
    _new=$(mktemp "$WORK_DIR/.quick.XXXXXX") || return 1
    mv -fT -- "$_new" "$_log" || { rm -f -- "$_new"; return 1; }
    svc_exec "$@"
}

