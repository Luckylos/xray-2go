# Service adapter
# ==============================================================================
_G_SYSD_DIRTY=0

svc_exec() {
    if is_standalone; then _standalone_service "$@"; return $?; fi
    local _act="$1" _name="$2" _rc=0
    # 测试根没有 init 时模拟停止。显式注入的查询错误仍由状态分类器处理。
    if [[ $_act == status && ${X2G_TEST_MODE:-0} == 1 && -n ${_X2G_ROOT:-} &&
          ${X2G_TEST_SERVICES_INACTIVE:-0} == 1 && -z ${_G_INIT_SYS:-} ]]; then
        return 1
    fi
    if is_systemd; then
        case "${_act}" in
            enable)  systemctl enable  "${_name}" >/dev/null 2>&1; _rc=$? ;;
            disable) systemctl disable "${_name}" >/dev/null 2>&1; _rc=$? ;;
            enable-runtime) systemctl enable --runtime "${_name}" >/dev/null 2>&1; _rc=$? ;;
            disable-runtime) systemctl disable --runtime "${_name}" >/dev/null 2>&1; _rc=$? ;;
            status)  systemctl is-active --quiet "${_name}" 2>/dev/null; _rc=$? ;;
            *)       systemctl "${_act}" "${_name}" >/dev/null 2>&1; _rc=$? ;;
        esac
    else
        case "${_act}" in
            enable)  rc-update add "${_name}" default >/dev/null 2>&1; _rc=$? ;;
            disable) rc-update del "${_name}" default >/dev/null 2>&1; _rc=$? ;;
            enable-runtime|disable-runtime) return 2 ;;
            status)  rc-service "${_name}" status >/dev/null 2>&1; _rc=$? ;;
            *)       rc-service "${_name}" "${_act}" >/dev/null 2>&1; _rc=$? ;;
        esac
    fi
    return "${_rc}"
}

# is-active 退出码 3 包含停止、失败、过渡和不存在的单元。
_svc_systemd_inactive_state() {
    local _active _try
    _svc_systemd_unit_presence "$1" || return $?
    for _try in 1 2 3; do
        _active=$(systemctl show --property=ActiveState --value "$1.service" 2>/dev/null) || return 2
        case $_active in
            active) return 0 ;;
            inactive) return 1 ;;
            failed) return 4 ;;
            activating|deactivating|reloading) [ "$_try" = 3 ] || sleep 0.2 ;;
            *) return 2 ;;
        esac
    done
    return 2
}

# 0 active, 1 stopped, 2 unknown, 3 absent, 4 failed.
_svc_runtime_state() {
    local _name="$1" _rc=0
    svc_exec status "${_name}" >/dev/null 2>&1 || _rc=$?
    case "${_rc}" in
        0) return 0 ;;
        3) if is_systemd; then _svc_systemd_inactive_state "$_name"; return $?; fi
           return 1 ;;
    esac
    if is_systemd; then
        [ "${_rc}" -eq 4 ] && return 3
    elif is_openrc; then
        if [ "${_rc}" -eq 1 ] &&
            [ ! -e "${_SVC_OPENRC_DIR}/${_name}" ] && [ ! -L "${_SVC_OPENRC_DIR}/${_name}" ]; then
            return 3
        fi
    elif is_standalone && [ "$_rc" = 1 ] && [ ! -e "$CONFIG_FILE" ]; then
        return 3
    elif [ "${_rc}" -eq 1 ]; then
        return 1
    fi
    return 2
}

# systemd is-active exit 3 may mean an absent unit. LoadState does not prove inactivity.
# 0 recognized unit, 2 unknown, 3 absent.
_svc_systemd_unit_presence() {
    local _name="$1" _load
    _load=$(systemctl show --property=LoadState --value "${_name}.service" 2>/dev/null) || return 2
    case "${_load}" in
        loaded|masked|merged) return 0 ;;
        not-found) return 3 ;;
        *) return 2 ;;
    esac
}

svc_status() {
    local _status=0
    _svc_runtime_state "$1" || _status=$?
    case "${_status}" in
        3) return 1 ;;
        *) return "${_status}" ;;
    esac
}

# Exact supported enablement scope; unsupported/ambiguous states fail closed.
svc_enabled_state() {
    if is_standalone; then printf disabled; return 0; fi
    local _name="$1" _raw _rc=0
    if is_systemd; then
        _raw=$(systemctl is-enabled "${_name}" 2>/dev/null) || _rc=$?
        case "${_raw}:${_rc}" in
            enabled:0|enabled-runtime:0) printf '%s' "${_raw}" ;;
            disabled:1|not-found:1|not-found:4) printf disabled ;;
            :1|:4)
                # Some systemd versions report missing units only on stderr.
                _raw=$(systemctl show -p LoadState --value "${_name}" 2>/dev/null) || return 2
                [ "${_raw}" = not-found ] || return 2
                printf disabled ;;
            *) return 2 ;;
        esac
    elif is_openrc; then
        _raw=$(rc-update show default 2>/dev/null) || return 2
        if awk -v n="${_name}" '$1 == n { found=1 } END { exit(found ? 0 : 1) }' <<< "${_raw}"; then
            printf enabled
        else
            printf disabled
        fi
    else
        return 2
    fi
}

# Boolean compatibility API: 0 enabled, 1 disabled, 2 unknown/unsupported.
svc_enabled_status() { svc_is_enabled "$1"; }

svc_is_enabled() {
    local _state
    _state=$(svc_enabled_state "$1") || return 2
    case "${_state}" in
        enabled|enabled-runtime) return 0 ;;
        disabled) return 1 ;;
        *) return 2 ;;
    esac
}

svc_reload_daemon() {
    is_systemd && [ "${_G_SYSD_DIRTY}" -eq 1 ] || return 0
    systemctl daemon-reload >/dev/null 2>&1 || { log_error "刷新 systemd 服务单元失败"; return 1; }
    _G_SYSD_DIRTY=0
}

# 服务状态变更互斥锁：start/stop/restart/enable/disable 统一通过此接口
# 只读状态查询不加锁，避免死锁
_SVC_LOCK_FILE="${WORK_DIR}/.svc_lock"
svc_exec_mut() {
    # 用法同 svc_exec，但对 mutating 操作加独立锁
    [ "$1" != status ] || { svc_exec "$@"; return $?; }
    if [[ $2 == "$_SVC_TUNNEL" && ( $1 == start || $1 == restart ) ]] && _argo_temporary; then
        _svc_with_lock _argo_quick_start "$@"
    else
        _svc_with_lock svc_exec "$@"
    fi
}

_svc_with_lock() {
    command -v flock >/dev/null 2>&1 || { log_error '缺少 flock，拒绝变更服务'; return 1; }
    mkdir -p "$WORK_DIR" || return 1
    ( flock -x 9 || { log_error '获取 svc 锁失败'; exit 1; }
      "$@"
    ) 9>"$_SVC_LOCK_FILE"
}

_svc_openrc_confirm_stopped() {
    local _name="$1" _may_have_started="$2" _status=0
    _svc_runtime_state "${_name}" || _status=$?
    case "${_status}" in
        1) return 0 ;;
        3) [ -z "${_may_have_started}" ]; return $? ;;
    esac
    svc_exec_mut stop "${_name}" >/dev/null 2>&1 || true
    _status=0
    _svc_runtime_state "${_name}" || _status=$?
    [ "${_status}" -eq 1 ]
}

_svc_write_file() {
    local _dest="$1" _content="$2"
    local _cur; _cur=$(cat "${_dest}" 2>/dev/null || printf '')
    if [ "${_cur}" != "${_content}" ]; then
        atomic_write "${_dest}" "${_content}" || return 1
        is_systemd && _G_SYSD_DIRTY=1
    fi
    return 0
}

# ── 配置重载策略 ──────────────────────────────────────────────────────────────
# 遵循保守、可验证的服务管理路径：不依赖未确认的信号重载契约，统一通过 init 系统 restart。
svc_reload_xray() {
    [ -f "${CONFIG_FILE}" ] || { log_error "配置文件不存在"; return 1; }

    local _new_hash
    _new_hash=$(sha256sum "${CONFIG_FILE}" 2>/dev/null | awk '{print $1}') || \
        _new_hash=$(md5sum  "${CONFIG_FILE}" 2>/dev/null | awk '{print $1}') || \
        _new_hash="unknown"

    local _old_hash=""
    [ -f "${_CONFIG_HASH_FILE}" ] && _old_hash=$(cat "${_CONFIG_HASH_FILE}" 2>/dev/null || true)

    if [ "${1:-}" != force ] && [ "${_new_hash}" = "${_old_hash}" ] && [ "${_new_hash}" != "unknown" ]; then
        log_info "config.json 未变化，跳过 restart"
        return 0
    fi

    log_step "重启 xray2go 以加载新配置..."
    # 兼容旧版本/异常中断造成的 systemd active(not-found) 状态：
    # 进程仍在运行，但 unit 文件不存在时，systemctl restart 会直接失败。
    # 因此每次重载配置前都先确保托管服务单元存在并刷新 daemon。
    svc_apply_xray || { log_error "xray2go 服务单元写入失败"; return 1; }
    svc_reload_daemon || return 1
    if [ "${_TXN_ACTIVE}" -eq 1 ]; then
        _TXN_XRAY_RESTART_ATTEMPTED=1
    fi
    svc_exec_mut restart "${_SVC_XRAY}" || { log_error "xray restart 失败"; return 1; }
    svc_verify_health "${_SVC_XRAY}" 6 || { log_error "xray 重载后未确认运行，未更新配置哈希"; return 1; }
    printf '%s' "${_new_hash}" > "${_CONFIG_HASH_FILE}" 2>/dev/null || return 1
    log_ok "xray 已重启并加载新配置"
}

# Accept only the link to the ordinary managed fragment path. The caller
# independently checks whether the fragment is supposed to exist.
_svc_systemd_wants_ours() {
    local _path="$1" _unit="$2" _target _parent
    _target=$(readlink -- "${_path}" && printf '.') || return 1
    _target=${_target%$'\n.'}
    case "${_target}" in
        "${_X2G_ROOT}"/*) ;;  # An absolute path already rooted in the sandbox (or production /).
        /*) _target="${_X2G_ROOT}${_target}" ;;
        *) _target="${_path%/*}/${_target}" ;;
    esac
    [ "${_target##*/}" = "${_unit}" ] || return 1
    _parent=$(cd -P -- "${_target%/*}" 2>/dev/null && pwd -P) || return 1
    [ "${_parent}" = "${_SVC_SYSTEMD_DIR}" ]
}

_svc_systemd_enablement_snapshot() {
    local _name="$1" _expected="${2:-}" _bits='' _unit="$1.service" _fragment _presence=absent
    local _base _path _dir _evidence _aggregate _predicted=disabled
    case "${_name}" in "${_SVC_XRAY}"|"${_SVC_TUNNEL}"|"$_SVC_WEB") ;; *) return 1 ;; esac
    for _base in "${_X2G_ROOT}/etc" "${_X2G_ROOT}/run"; do
        for _dir in "${_base}" "${_base}/systemd" "${_base}/systemd/system" "${_base}/systemd/system/multi-user.target.wants"; do
            [ ! -L "${_dir}" ] || return 1
            if [ -e "${_dir}" ]; then
                [ -d "${_dir}" ] && [ -r "${_dir}" ] && [ -x "${_dir}" ] || return 1
            fi
        done
    done
    _fragment="${_SVC_SYSTEMD_DIR}/${_unit}"
    [ ! -L "${_fragment}" ] || return 1
    if [ -e "${_fragment}" ]; then
        [ -f "${_fragment}" ] || return 1
        _presence=present
    fi
    for _base in "${_SVC_SYSTEMD_DIR}" "${_SVC_SYSTEMD_RUNTIME_DIR}"; do
        _path="${_base}/multi-user.target.wants/${_unit}"
        if [ -L "${_path}" ]; then
            _svc_systemd_wants_ours "${_path}" "${_unit}" || return 1
            _bits+=1
        else
            [ ! -e "${_path}" ] || return 1
            _bits+=0
        fi
        [ -d "${_base}" ] || continue
        # Check contrary evidence in the two scope trees, not the full systemd
        # load path. In particular enabled can hide extra target links, and
        # not-found does not rule out dangling ones.
        for _dir in "${_base}"/*.wants "${_base}"/*.requires "${_base}"/*.upholds; do
            [ "${_dir}" != "${_base}/multi-user.target.wants" ] || continue
            [ ! -e "${_dir}/${_unit}" ] && [ ! -L "${_dir}/${_unit}" ] || return 1
        done
        _evidence=$(find "${_base}" -mindepth 1 -maxdepth 2 -type l ! -path "${_path}" \
            \( -lname "${_unit}" -o -lname "*/${_unit}" \) -print -quit) || return 1
        [ -z "${_evidence}" ] || return 1
    done
    _path="${_SVC_SYSTEMD_RUNTIME_DIR}/${_unit}"
    [ ! -e "${_path}" ] && [ ! -L "${_path}" ] || return 1
    if [ "${_presence}" = present ]; then
        case "${_bits}" in 1?) _predicted=enabled ;; 01) _predicted=enabled-runtime ;; esac
    else
        # Only rollback to a previously link-free absent unit may see our own
        # dangling links after file restoration. Never accept them at begin.
        [ "${_bits}" = 00 ] || [ "${_expected}" = 00:absent ] || return 1
    fi
    _aggregate=$(svc_enabled_state "${_name}") || return 1
    [ "${_aggregate}" = "${_predicted}" ] || return 1
    printf '%s:%s' "${_bits}" "${_presence}"
}

_svc_systemd_set_wants() {
    local _base="$1" _name="$2" _bit="$3" _dir="$1/multi-user.target.wants" _unit="$2.service"
    # Only mutate the exact template link: disable could sweep other links
    # (even when it exits nonzero for an absent unit).
    if [ "${_bit}" = 1 ]; then
        mkdir -p -- "${_dir}" && ln -sT -- "/etc/systemd/system/${_unit}" "${_dir}/${_unit}"
    else
        _svc_systemd_wants_ours "${_dir}/${_unit}" "${_unit}" && rm -- "${_dir}/${_unit}"
    fi
}

_svc_systemd_apply_enablement() {
    local _name="$1" _wanted="$2" _now _idx _base _changed=0
    case "${_wanted}" in [01][01]:present|00:absent) ;; *) return 1 ;; esac
    _now=$(_svc_systemd_enablement_snapshot "${_name}" "${_wanted}") || return 1
    [ "${_now#*:}" = "${_wanted#*:}" ] || return 1
    _idx=0
    for _base in "${_SVC_SYSTEMD_DIR}" "${_SVC_SYSTEMD_RUNTIME_DIR}"; do
        if [ "${_now:_idx:1}" != "${_wanted:_idx:1}" ]; then
            _svc_systemd_set_wants "${_base}" "${_name}" "${_wanted:_idx:1}" || return 1
            _changed=1
        fi
        _idx=$((_idx + 1))
    done
    if [ "${_changed}" -eq 1 ]; then
        _G_SYSD_DIRTY=1
        svc_reload_daemon || return 1
    fi
    [ "$(_svc_systemd_enablement_snapshot "${_name}")" = "${_wanted}" ]
}

_svc_stop_and_disable() {
    local _service="$1" _status
    _status=0
    svc_status "${_service}" || _status=$?
    if [ "${_status}" -eq 2 ]; then
        log_error "${_service} 状态查询失败，拒绝卸载"
        return 1
    fi
    svc_exec_mut stop "${_service}" 2>/dev/null || true
    if is_systemd; then
        local _presence=absent
        [ ! -e "$_SVC_SYSTEMD_DIR/$_service.service" ] || _presence=present
        _svc_with_lock _svc_systemd_apply_enablement "$_service" "00:$_presence" || {
            log_error "$_service 无法确认或清理 systemd 启用链接"
            return 1
        }
    else
        svc_exec_mut disable "${_service}" 2>/dev/null || true
    fi
    _status=0
    svc_status "${_service}" || _status=$?
    [ "${_status}" -eq 1 ] || { log_error "${_service} 停止状态无法确认"; return 1; }
    _status=0
    svc_enabled_status "${_service}" || _status=$?
    [ "${_status}" -eq 1 ] || { log_error "${_service} 开机状态无法确认已禁用"; return 1; }
}

_svc_remove_units() {
    is_standalone && return 0
    local _name _dir _suffix=
    if is_systemd; then
        _dir="${_SVC_SYSTEMD_DIR}"
        _suffix=.service
    else
        _dir="${_SVC_OPENRC_DIR}"
    fi
    for _name in "$@"; do
        rm -f -- "${_dir}/${_name}${_suffix}" || return 1
    done
    if [ "${_suffix}" = .service ]; then
        _G_SYSD_DIRTY=1
        svc_reload_daemon || return 1
    fi
}

