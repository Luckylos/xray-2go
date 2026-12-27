# 统一事务：锁定、快照、应用失败回滚
# ==============================================================================
_transaction_begin() {
    _transaction_lock_acquire || {
        log_error "获取事务锁失败"
        return 1
    }
    _TXN_OPENRC_STARTS=()
    if _uninstall_pending; then
        log_error "卸载未完成，请先用首页继续卸载"
        _transaction_lock_release
        return 1
    fi
    if [ "${_install_transaction:-0}" -eq 1 ]; then
        if ! _require_first_deploy; then
            _transaction_lock_release
            return 1
        fi
        _st_check_disk_state || { _transaction_lock_release; return 1; }
    else
        _st_refresh_transaction_state || { _transaction_lock_release; return 1; }
    fi
    if [ "$#" -gt 0 ]; then
        local _check_rc=0
        "$@" || _check_rc=$?
        if [ "${_check_rc}" -ne 0 ]; then
            _transaction_lock_release
            return "${_check_rc}"
        fi
    fi
    mkdir -p "${WORK_DIR}" || { _transaction_lock_release; return 1; }
    _TXN_DIR=$(mktemp -d "${WORK_DIR}/.txn_XXXXXX") || {
        _transaction_lock_release
        log_error "创建事务快照目录失败"
        return 1
    }
    _TXN_PRE_STATE="${_G_STATE}"
    _TXN_PRE_STATE_BASE="${_G_STATE_BASE}"
    _TXN_PRE_STATE_DISK="${_G_STATE_DISK}"
    { _transaction_snapshot_files && _fw_scope_begin "${_TXN_DIR}" "${_FW_PORTS_FILE}"; } || {
        rm -rf "${_TXN_DIR}" 2>/dev/null || true
        _TXN_DIR=""
        _transaction_lock_release
        log_error "创建事务文件快照失败"
        return 1
    }
    _TXN_PRE_XRAY_ACTIVE=0
    _TXN_XRAY_RESTART_ATTEMPTED=0
    _TXN_PRE_TUNNEL_ACTIVE=0
    _TXN_TUNNEL_RESTART_ATTEMPTED=0
    _TXN_PRE_XRAY_ENABLED=0
    _TXN_PRE_TUNNEL_ENABLED=0
    _TXN_PRE_XRAY_ACTIVE=$(_transaction_service_snapshot svc_status "${_SVC_XRAY}")
    _TXN_PRE_TUNNEL_ACTIVE=$(_transaction_service_snapshot svc_status "${_SVC_TUNNEL}")
    _TXN_PRE_XRAY_ENABLED=$(_transaction_enablement_snapshot "${_SVC_XRAY}")
    _TXN_PRE_TUNNEL_ENABLED=$(_transaction_enablement_snapshot "${_SVC_TUNNEL}")
    if [[ $_TXN_PRE_XRAY_ACTIVE == 2 || $_TXN_PRE_TUNNEL_ACTIVE == 2 ||
          $_TXN_PRE_XRAY_ENABLED == unknown || $_TXN_PRE_TUNNEL_ENABLED == unknown ]]; then
        log_error "服务运行状态或启用范围未知，拒绝开始事务"
        rm -rf -- "${_TXN_DIR}" 2>/dev/null || true
        _TXN_DIR="" _FW_SCOPE_DIR=""
        _transaction_lock_release
        return 1
    fi
    _TXN_ACTIVE=1
}

_transaction_restore_files() {
    local _p _i _exists
    _transaction_collect_artifacts
    for _p in "${_TXN_ARTIFACT_PATHS[@]}"; do
        if ! awk -F '\t' -v p="${_p}" '$2 == 1 && $3 == p { found=1 } END { exit(found ? 0 : 1) }' \
            "${_TXN_DIR}/manifest"; then
            rm -rf -- "${_p}" 2>/dev/null || return 1
        fi
    done
    while IFS=$'\t' read -r _i _exists _p; do
        [ -n "${_p:-}" ] || continue
        rm -rf -- "${_p}" 2>/dev/null || return 1
        [ "${_exists}" = 1 ] || continue
        mkdir -p "$(dirname "${_p}")" 2>/dev/null || return 1
        cp -a -- "${_TXN_DIR}/files/${_i}" "${_p}" || return 1
    done < "${_TXN_DIR}/manifest"
}

_transaction_service_snapshot() {
    local _query="$1" _name="$2" _rc=0 _state
    if [ "${_query}" = svc_enabled_state ]; then
        _state=$(svc_enabled_state "${_name}") || _rc=$?
        if [ "${_rc}" -eq 0 ]; then
            case "${_state}" in
                enabled|enabled-runtime|disabled) printf '%s' "${_state}"; return 0 ;;
            esac
        fi
        printf unknown
        return 0
    fi
    "${_query}" "${_name}" || _rc=$?
    case "${_rc}" in
        0) printf 1 ;;
        1) printf 0 ;;
        4) printf failed ;;
        *)
            if [ "${X2G_TEST_MODE:-0}" = 1 ] && [ -n "${_X2G_ROOT:-}" ] &&
               [ "${X2G_TEST_SERVICES_INACTIVE:-0}" = 1 ] && [ -z "${_G_INIT_SYS:-}" ] &&
               [ "${_query}" = svc_status ]; then
                printf 0
            else
                printf 2
            fi ;;
    esac
}

_transaction_enablement_snapshot() {
    if is_systemd; then
        _svc_systemd_enablement_snapshot "$@" || printf unknown
    else
        _transaction_service_snapshot svc_enabled_state "$1"
    fi
}

_transaction_apply_service_enablement() {
    local _name="$1" _was_enabled="$2" _is_enabled="$3"
    case "${_was_enabled}:${_is_enabled}" in
        enabled:enabled|disabled:disabled) ;;
        enabled:disabled) svc_exec_mut enable "${_name}" >/dev/null 2>&1 || return 1 ;;
        disabled:enabled) svc_exec_mut disable "${_name}" >/dev/null 2>&1 || return 1 ;;
        *) log_warn "${_name} 服务启用范围未知，无法确认已恢复"; return 1 ;;
    esac
}

_transaction_restore_service() {
    local _name="$1" _was_active="$2" _was_enabled="$3" _reload="${4:-0}" _is_active _is_enabled
    _is_active=$(_transaction_service_snapshot svc_status "${_name}")
    if [[ ${_was_active}${_is_active} == *2* ]]; then
        log_warn "${_name} 服务状态未知，无法确认已恢复"
        return 1
    fi
    if is_systemd; then
        _svc_with_lock _svc_systemd_apply_enablement "${_name}" "${_was_enabled}" || {
            log_warn "${_name} 服务启用范围无法确认已恢复"
            return 1
        }
    else
        _is_enabled=$(_transaction_enablement_snapshot "${_name}")
        _transaction_apply_service_enablement "${_name}" "${_was_enabled}" "${_is_enabled}" || return 1
    fi
    # failed 可修复。恢复时不主动制造故障，也不把新出现的失败当作已停止。
    if [ "$_was_active" = failed ] && [ "$_is_active" != failed ]; then
        _was_active=0
        log_warn "$_name 原本处于 failed，回滚后保持停止"
    fi
    if [ "${_was_active}" = 1 ] && [ "${_is_active}" != 1 ]; then
        svc_exec_mut start "${_name}" >/dev/null 2>&1 || return 1
        svc_exec status "${_name}" >/dev/null 2>&1 || return 1
    elif [ "${_was_active}" = 1 ] && [ "${_reload}" = 1 ]; then
        svc_exec_mut restart "${_name}" >/dev/null 2>&1 || return 1
        svc_exec status "${_name}" >/dev/null 2>&1 || return 1
    elif [ "${_was_active}" = 0 ] && [ "${_is_active}" != 0 ]; then
        svc_exec_mut stop "${_name}" >/dev/null 2>&1 || return 1
    fi
    [ "$(_transaction_enablement_snapshot "${_name}")" = "${_was_enabled}" ] &&
        [ "$(_transaction_service_snapshot svc_status "${_name}")" = "${_was_active}" ] || return 1
    if [[ $_name == "$_SVC_XRAY" && $_was_active == 1 && ( $_is_active != 1 || $_reload == 1 ) ]]; then
        svc_verify_health "$_name" || return 1
    fi
}

_transaction_record_openrc_start() {
    if [ "${_TXN_ACTIVE}" -eq 1 ] && is_openrc; then
        _TXN_OPENRC_STARTS["$1"]=1
    fi
}

_transaction_restore_openrc_before_files() {
    local _failed=0 _service _was_active _was_enabled _is_enabled
    # Reverse startup order. Include an unstarted service: enable may have failed after changing its runlevel.
    for _service in "${_SVC_TUNNEL}" "${_SVC_XRAY}"; do
        case "${_service}" in
            "${_SVC_XRAY}") _was_active=${_TXN_PRE_XRAY_ACTIVE}; _was_enabled=${_TXN_PRE_XRAY_ENABLED} ;;
            "${_SVC_TUNNEL}") _was_active=${_TXN_PRE_TUNNEL_ACTIVE}; _was_enabled=${_TXN_PRE_TUNNEL_ENABLED} ;;
        esac
        [ "${_was_active}" = 1 ] && continue
        # Do not stop a service that may have been active before the transaction.
        if [ "${_was_active}" != 0 ] ||
           ! _svc_openrc_confirm_stopped "${_service}" "${_TXN_OPENRC_STARTS[${_service}]:-}"; then
            log_error "${_service} 停止状态无法确认，保留服务脚本和运行配置"
            _failed=1
        fi
        _is_enabled=$(_transaction_service_snapshot svc_enabled_state "${_service}")
        if ! _transaction_apply_service_enablement "${_service}" "${_was_enabled}" "${_is_enabled}" ||
           [ "$(_transaction_service_snapshot svc_enabled_state "${_service}")" != "${_was_enabled}" ]; then
            log_error "${_service} 开机启用状态无法恢复，保留服务脚本以便重试"
            _failed=1
        fi
    done
    [ "${_failed}" -eq 0 ]
}

_transaction_rollback() {
    if is_standalone; then _transaction_rollback_stop_standalone || return 1; fi
    local _failed=0 _restored_state _reload=0 _keep_service_files=0
    if is_openrc && { [ "${_install_transaction:-0}" -eq 1 ] ||
        [ -n "${_TXN_OPENRC_STARTS[${_SVC_TUNNEL}]:-}${_TXN_OPENRC_STARTS[${_SVC_XRAY}]:-}" ]; }; then
        _transaction_restore_openrc_before_files || _keep_service_files=1
    fi
    _fw_restore_managed_snapshot "${_FW_PORTS_FILE}" || _failed=1
    if [ "${_install_hosts_pending:-0}" -eq 1 ]; then lifecycle_rollback_hosts || _failed=1; fi
    if [ "$_TXN_WEB" = create ]; then
        local _unit
        _unit=$(_web_unit) || return 1
        if [ -e "$_unit" ]; then
            _uninstall_service_is_managed "$_SVC_WEB" && _svc_stop_and_disable "$_SVC_WEB" || _keep_service_files=1
        fi
    fi
    # Keep the current init scripts and config until both stop and boot enablement are confirmed.
    [ "${_keep_service_files}" -eq 0 ] || return 1
    # A signal during file restoration must not re-check a script we have since removed.
    _TXN_OPENRC_STARTS=()
    if _transaction_restore_files; then
        _reload="${_TXN_XRAY_RESTART_ATTEMPTED}"
        _G_SYSD_DIRTY=1
        svc_reload_daemon || _failed=1
    else
        _failed=1
    fi
    if _restored_state=$(_st_read_optional_disk_state); then
        _G_STATE_DISK="${_restored_state}"
        if [ -z "${_restored_state}" ] || [ "${_install_transaction:-0}" -eq 1 ]; then
            _G_STATE="${_TXN_PRE_STATE}"
            _G_STATE_BASE="${_TXN_PRE_STATE_BASE}"
        elif [ "${_restored_state}" = "${_TXN_PRE_STATE_DISK}" ] && [ -n "${_TXN_PRE_STATE_BASE}" ]; then
            _G_STATE="${_TXN_PRE_STATE_BASE}"
            _G_STATE_BASE="${_TXN_PRE_STATE_BASE}"
        else
            _G_STATE="${_restored_state}"
            _st_normalize_schema || _failed=1
            _G_STATE_BASE="${_G_STATE}"
        fi
    else
        _failed=1
    fi
    if [ -n "$_TXN_WEB" ] && [ "$_TXN_WEB" != create ]; then
        _transaction_restore_service "$_SVC_WEB" "$_TXN_WEB_ACTIVE" "$_TXN_WEB_ENABLED" 1 || _failed=1
    fi
    _transaction_restore_service "${_SVC_XRAY}" "${_TXN_PRE_XRAY_ACTIVE}" "${_TXN_PRE_XRAY_ENABLED}" "${_reload}" || _failed=1
    _transaction_restore_service "${_SVC_TUNNEL}" "${_TXN_PRE_TUNNEL_ACTIVE}" "${_TXN_PRE_TUNNEL_ENABLED}" "${_TXN_TUNNEL_RESTART_ATTEMPTED}" || _failed=1
    [ "${_failed}" -eq 0 ]
}

_transaction_end() {
    _TXN_WEB=""
    local _keep_snapshot="$1"
    _TXN_ACTIVE=0
    if [ "${_keep_snapshot}" -eq 1 ]; then
        if ! (umask 077; : > "$_TXN_DIR/.rollback_failed"); then
            log_warn "无法记录回滚失败，请保存快照路径：$_TXN_DIR"
        fi
        log_error "事务回滚未完全成功，快照保留于：${_TXN_DIR}"
    elif ! _fw_keep_snapshot && ! rm -rf -- "${_TXN_DIR}"; then
        log_warn "事务快照清理失败：${_TXN_DIR}"
    fi
    _transaction_lock_release
    _TXN_DIR=""
    _TXN_PRE_STATE=""
    _TXN_PRE_STATE_BASE=""
    _TXN_PRE_STATE_DISK=""
    _FW_SCOPE_DIR=""
    _FW_LEDGER_STATE=()
    _TXN_ARTIFACT_PATHS=()
}

_transaction_run() {
    local _label="$1" _rc=0 _keep_snapshot=0 _failure_pause=0
    shift
    local -a _check=()
    if [ "$1" = --check ]; then
        _check=("$2")
        shift 2
    fi
    if [ "${_TXN_ACTIVE:-0}" -eq 1 ]; then
        if [ "${#_check[@]}" -gt 0 ]; then "${_check[@]}" || return $?; fi
        "$@"
        return $?
    fi
    local _PLUGIN_SNAPSHOT_STAMP="" _PLUGIN_SNAPSHOT_PORTS="" _PLUGIN_SNAPSHOT_INBOUNDS=""
    _transaction_begin "${_check[@]}" || return $?
    "$@" || _rc=$?
    if [ "${_rc}" -ne 0 ]; then
        if _transaction_rollback; then
            if [ -n "${_workpage_rolled_back+x}" ]; then _workpage_rolled_back=1; fi
            if [ -n "${_cert_recovery+x}" ]; then
                _cert_recovery='已恢复变更前的配置与服务状态'
            elif [ "${_MENU_HIDE_LINKS:-0}" -eq 1 ] && [ "${_MENU_ACTION_PAUSES:-0}" -eq 0 ]; then
                log_warn "${_label}失败，已恢复变更前的配置与服务状态"
                _failure_pause=1
            fi
        else
            if [ -n "${_cert_recovery+x}" ]; then _cert_recovery='回滚未完全成功，请查看事务诊断'; fi
            log_error "${_label} 失败"
            _keep_snapshot=1
            _rc=1
            if [ -z "${_cert_recovery+x}" ] && [ "${_MENU_HIDE_LINKS:-0}" -eq 1 ] && [ "${_MENU_ACTION_PAUSES:-0}" -eq 0 ]; then _failure_pause=1; fi
        fi
    fi
    _transaction_end "${_keep_snapshot}"
    if [ "${_failure_pause}" -eq 1 ]; then _pause; fi
    return "${_rc}"
}

_commit_state_and_firewall() {
    st_persist || { log_error "state.json 写入失败，拒绝同步防火墙以避免状态漂移"; return 1; }
    fw_reconcile || return 1
}

_commit_inner() {
    config_apply || return 1
    _commit_state_and_firewall
}
_commit() { _transaction_run "配置提交" _commit_inner "$@"; }

_commit_port_change() {
    local _proto="$1" _new_port="$2" _net_label="${3:-}"
    _transaction_run "端口更新" _commit_port_change_inner "${_proto}" "${_new_port}" || return 1
    log_ok "$(module_label "${_proto}") 端口已更新: $(port_of "${_proto}")${_net_label:+（${_net_label^^}）}"
    config_print_nodes "${_proto}" || true
}

# 修改端口：事务在写 state 之前开始，失败时内存/磁盘状态、配置、服务与防火墙一并回滚。
_commit_port_change_inner() {
    local _proto="$1" _new_port="$2"
    st_set ".ports.${_proto} = (\$p|tonumber)" --arg p "${_new_port}" || return 1
    _commit_inner
}

_transaction_collect_artifacts() {
    # quick.log 属于运行中的隧道。回滚重启时重新获取域名，不能恢复历史日志。
    _TXN_ARTIFACT_PATHS=(
        "${CONFIG_FILE}"
        "${STATE_FILE}"
        "${_CONFIG_HASH_FILE}"
        "${_ARGO_ENV_FILE}"
        "${_ACME_ENV_FILE}"
        "${WORK_DIR}/tunnel.yml"
        "${WORK_DIR}/tunnel.json"
        "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
        "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service"
        "${_SVC_OPENRC_DIR}/${_SVC_XRAY}"
        "${_SVC_OPENRC_DIR}/${_SVC_TUNNEL}"
        "${_cert_artifacts[@]}"
    )
    local _p
    for _p in "${STATE_FILE}".*.bak "${CONFIG_FILE}".*.bak; do
        [ -e "${_p}" ] || continue
        _TXN_ARTIFACT_PATHS+=("${_p}")
    done
}
_transaction_snapshot_file() {
    local _p="$1" _i="$2" _exists=0
    if [ -e "${_p}" ] || [ -L "${_p}" ]; then
        _exists=1
        cp -a -- "${_p}" "${_TXN_DIR}/files/${_i}" || return 1
    fi
    printf '%s\t%s\t%s\n' "${_i}" "${_exists}" "${_p}" >> "${_TXN_DIR}/manifest"
}
_transaction_snapshot_argo_binary() {
    [ "$_TXN_ACTIVE" -eq 1 ] || return 0
    local _path
    for _path in "${_TXN_ARTIFACT_PATHS[@]}"; do
        [ "$_path" != "$ARGO_BIN" ] || return 0
    done
    _transaction_snapshot_file "$ARGO_BIN" "${#_TXN_ARTIFACT_PATHS[@]}" || return 1
    _TXN_ARTIFACT_PATHS+=("$ARGO_BIN")
}
_transaction_snapshot_files() {
    local _i=0 _p
    _transaction_collect_artifacts
    mkdir -p "${_TXN_DIR}/files"
    : > "${_TXN_DIR}/manifest"
    for _p in "${_TXN_ARTIFACT_PATHS[@]}"; do
        _transaction_snapshot_file "${_p}" "${_i}" || return 1
        _i=$(( _i + 1 ))
    done
}

_transaction_rollback_stop_standalone() {
    local _failed=0
    if [ "$_TXN_PRE_TUNNEL_ACTIVE" = 0 ]; then svc_exec_mut stop "$_SVC_TUNNEL" || _failed=1; fi
    if [ "$_TXN_PRE_XRAY_ACTIVE" = 0 ]; then svc_exec_mut stop "$_SVC_XRAY" || _failed=1; fi
    return "$_failed"
}

