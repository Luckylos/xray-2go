# §L_PORT  Port Manager — 精确端口检测唯一入口
# ==============================================================================
# 0 已占用，1 确认空闲，2 无法确认。awk 读完输入，管道状态只表示查询是否成功。
_port_mgr_probe() {
    local _proto="$1" _p="$2" _tool _flags _found _hex
    local _table="${_PROC_ROOT}/net/${_proto}"
    local -a _tables=("${_table}")
    val_port "${_p}" >/dev/null || return 2
    for _tool in ss netstat; do
        command -v "${_tool}" >/dev/null 2>&1 || continue
        case "${_tool}" in
            ss)      _flags="-${_proto:0:1}lnH" ;;
            netstat) _flags="-${_proto:0:1}lnp" ;;
        esac
        _found=$("${_tool}" "${_flags}" 2>/dev/null | awk -v p="${_p}" '
            { n=split($4,a,":"); if (n>1 && a[n]==p) found=1 }
            END { print found+0 }') || continue
        [ "${_found}" = 1 ]
        return $?
    done
    # 未启用 IPv6 的内核可能没有对应的表。
    [ ! -e "${_table}6" ] || _tables+=("${_table}6")
    printf -v _hex '%04X' "$((10#${_p}))"
    _found=$(awk -v h="${_hex}" -v proto="$_proto" '
        FNR>1 && (proto!="tcp" || $4=="0A") { n=split($2,a,":"); if (a[n]==h) found=1 }
        END { print found+0 }' "${_tables[@]}" 2>/dev/null) || return 2
    [ "${_found}" = 1 ]
}

port_mgr_in_use() {
    _port_mgr_probe tcp "$1"
}

port_mgr_in_use_udp() {
    _port_mgr_probe udp "$1"
}

# SS2022 binds the same number in both TCP and UDP; a port is available only
# when neither protocol currently has a listener.
port_mgr_in_use_both() {
    local _p="$1" _tcp _udp
    if port_mgr_in_use "${_p}"; then return 0; else _tcp=$?; fi
    if port_mgr_in_use_udp "${_p}"; then return 0; else _udp=$?; fi
    [ "${_tcp}" = 1 ] && [ "${_udp}" = 1 ] || return 2
    return 1
}

_port_mgr_in_use_proto() {
    case "$1" in
        udp)  port_mgr_in_use_udp "$2" ;;
        both) port_mgr_in_use_both "$2" ;;
        *)    port_mgr_in_use "$2" ;;
    esac
}

_port_check_reserved() {
    if is_standalone && [[ ${SERVER_PORT:-} =~ ^[0-9]+$ && $1 =~ ^[0-9]+$ ]] &&
       [ "$1" -eq "$SERVER_PORT" ]; then
        log_error '不能使用 SSH 端口'
        return 1
    fi
    return 0
}

port_mgr_random_proto() {
    local _proto="${1:-tcp}"
    local _i=0 _p _start=
    case "${_proto}" in tcp|udp|both) : ;; *) log_error "未知端口协议: ${_proto}"; return 1 ;; esac
    while true; do
        # 精简环境只取一次随机起点，后续沿端口区间顺序探测，避免同秒反复播种。
        if [[ -n $_start ]] || ! _p=$(shuf -i 10000-60000 -n 1 2>/dev/null); then
            [[ -n $_start ]] || _start=$(( (RANDOM * 32768 + RANDOM) % 50001 ))
            _p=$(( 10000 + (_start + _i) % 50001 ))
        fi
        _i=$(( _i + 1 ))
        if _port_mgr_in_use_proto "${_proto}" "${_p}"; then
            [ "${_i}" -gt 30 ] && { log_error "无法找到空闲 ${_proto^^} 端口"; return 1; }
        elif [ "$?" = 1 ]; then
            printf '%s' "${_p}"
            return 0
        else
            log_error "无法确认 ${_proto^^}/${_p} 是否空闲"
            return 1
        fi
    done
}

# ==============================================================================
