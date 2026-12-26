# Managed Xray install, uninstall and ownership lifecycle
# ==============================================================================
# Install and uninstall
# ==============================================================================
_install_detect_existing_xray() {
    is_standalone && return 1
    command -v systemctl >/dev/null 2>&1 && \
        systemctl list-unit-files 2>/dev/null | grep -qiE '^xray[^2]' && return 0
    [ -f /etc/init.d/xray ] && return 0
    command -v rc-service >/dev/null 2>&1 && rc-service xray status >/dev/null 2>&1 && return 0
    command -v rc-update  >/dev/null 2>&1 && rc-update show 2>/dev/null | grep -q '\bxray\b' && return 0
    local _wx; _wx=$(command -v xray 2>/dev/null || true)
    [ -n "${_wx:-}" ] && [ "${_wx}" != "${XRAY_BIN}" ] && return 0
    pgrep -x xray >/dev/null 2>&1 && return 0
    return 1
}

_install_check_port_conflicts() {
    local _display="${1:-}" _preview=preview _rules _rule _port _proto
    # 仅在同一确认页复用内置端口规则，每次仍重新检查系统占用。
    local _stamp='' _id
    if [ "${_preview_stamp+x}" = x ]; then
        _stamp=$(_plugin_snapshot_stamp) || return 1
        for _id in "${_PLUGIN_REGISTRY[@]}"; do
            _plugin_unchanged_builtin "$_id" || { _stamp=''; break; }
        done
    fi
    if [[ -n $_stamp && $_stamp == "${_preview_stamp:-}" ]]; then
        _rules=$_preview_rules
    else
        _rules=$(fw_desired_rules "${_preview}") || return 1
        if [[ -n $_stamp && $_display == preview ]]; then
            _preview_stamp=$_stamp
            _preview_rules=$_rules
        fi
    fi
    if [ "${_display}" = preview ]; then
        printf '  计划监听端口（端口/协议）\n'
    else
        log_step "检测端口冲突..."
    fi
    while IFS= read -r _rule; do
        [ -n "${_rule:-}" ] || continue
        _port=${_rule%/*}; _proto=${_rule#*/}
        _port_check_reserved "$_port" || return 1
        if [ "${_display}" = preview ]; then
            printf '    %s\n' "${_rule}"
        fi
        case "${_proto}" in
            tcp|udp) : ;;
            *) log_warn "未知端口协议: ${_rule}"; continue ;;
        esac
        if _port_mgr_in_use_proto "${_proto}" "${_port}"; then
            log_warn "${_proto^^}/${_port} 已被占用，相关模块可能无法启动"
        elif [ "$?" != 1 ]; then
            log_error "无法确认 ${_proto^^}/${_port} 是否空闲"
            return 1
        fi
    done <<EOF
${_rules}
EOF
    return 0
}

module_xray_install_core() {
    clear; log_title "══════════ 安装 Xray-2go ══════════"
    [ ! -L "$WORK_DIR" ] && mkdir -p -m 750 "$WORK_DIR" &&
        chmod u+rwx,g-w,o-rwx "$WORK_DIR" || return 1
    # 确保现有敏感文件权限正确
    [ -f "${STATE_FILE}" ]    && chmod 600 "${STATE_FILE}"    2>/dev/null || true
    [ -f "${_ARGO_ENV_FILE}" ] && chmod 600 "${_ARGO_ENV_FILE}" 2>/dev/null || true
    [ -f "${WORK_DIR}/tunnel.json" ] && chmod 600 "${WORK_DIR}/tunnel.json" 2>/dev/null || true

    # 刷新内置插件并重建注册表
    plugin_refresh_runtime || return 1

    _install_detect_existing_xray && {
        log_warn "检测到系统已存在 xray 相关组件"
        log_warn "将以隔离模式运行（服务名: ${_SVC_XRAY}）"
    }

    _install_check_port_conflicts || { log_error "端口冲突无法解决"; return 1; }

    download_xray || return 1
    _enc_prepare || return 1
    [ "$(st_get '.argo.enabled')" = "true" ] && {
        _transaction_snapshot_argo_binary || return 1
        download_cloudflared || return 1
    }

    if [ "$(st_get '.reality.enabled')" = "true" ]; then
        log_step "生成 Reality x25519 密钥对..."
        crypto_gen_reality_keypair || return 1
        local _sid
        _sid=$(crypto_gen_reality_sid) || return 1
        st_set '.reality.sid = $s' --arg s "$_sid" || return 1
    fi

    config_apply || return 1

    svc_apply_xray || return 1
    if [ "$(st_get '.argo.enabled')" = "true" ]; then
        _argo_prepare_fixed_tunnel_from_state && svc_apply_tunnel || return 1
    fi
    svc_reload_daemon || return 1

    platform_fix_time_sync
    fw_reconcile || return 1

    log_step "启动服务..."
    if ! svc_enable_start_verify "${_SVC_XRAY}" 8 required; then
        log_error "${_SVC_XRAY} 未正常运行，回滚"
        svc_exec_mut stop "${_SVC_XRAY}" 2>/dev/null || true
        return 1
    fi

    if [ "$(st_get '.argo.enabled')" = "true" ]; then
        if ! svc_enable_start_verify "${_SVC_TUNNEL}" 6 required; then
            log_error "${_SVC_TUNNEL} 未正常运行，回滚"
            svc_exec_mut stop "${_SVC_TUNNEL}" 2>/dev/null || true
            return 1
        fi
    fi

    log_info "网络调优未内置执行：为避免运行未签名第三方 root 脚本，请按需参考可信来源手动配置。"

    st_persist || { log_error "state.json 写入失败"; return 1; }
    if is_openrc; then
        if [ ! -e "${_HOSTS_BAK}" ]; then
            _install_hosts_pending=1
            lifecycle_apply_hosts_patch || { log_error 'localhost hosts 配置失败'; return 1; }
        fi
    fi
    return 0
}

module_xray_uninstall() {
    local _a; prompt "确定要卸载 xray2go？(y/N): " _a || return 1
    case "${_a:-n}" in y|Y) :;; *) log_info "已取消"; return 0;; esac
    command -v flock >/dev/null 2>&1 || { log_error "卸载需要 flock，以保护并发操作"; return 1; }
    case "${_G_INIT_SYS}" in systemd|openrc|standalone) ;; *) platform_detect_init || return 1 ;; esac
    with_lock _module_xray_uninstall_locked || return $?
    # 锁内可能在子进程执行。只在确认卸载成功后结束调用方的旧菜单。
    _uninstall_complete=1
    log_info '本次会话已结束。如需重装，请重新运行原安装入口。'
}

_uninstall_certificate_domains() {
    local _state
    [ -d "${_CERT_DIR}" ] && [ ! -L "${_CERT_DIR}" ] || return 0
    # 部分卸载可能已删除状态；仅真正缺失时跳过证书清理。
    if [ ! -e "${STATE_FILE}" ] && [ ! -L "${STATE_FILE}" ]; then return 0; fi
    if [ -L "${STATE_FILE}" ] || [ ! -f "${STATE_FILE}" ] ||
       ! _state=$(_st_read_object "${STATE_FILE}"); then
        log_error "无法从状态文件确认托管证书归属，已保留状态、备份及卸载入口，请修复后重试"
        return 1
    fi
    _managed_certificate_domains <<< "${_state}" | jq -r '.[]' || {
        log_error "无法读取托管证书清单，已保留状态、备份及卸载入口，请修复后重试"
        return 1
    }
}

_uninstall_managed_files() {
    local _module _path _domain _domains="${1-}"
    if [ "$#" -eq 0 ]; then
        _domains=$(_uninstall_certificate_domains) || return 1
    fi
    if [ -d "${PLUGIN_DIR}" ] && [ ! -L "${PLUGIN_DIR}" ]; then
        for _module in "${_BUILTIN_PLUGINS[@]}"; do
            _path="${PLUGIN_DIR}/${_module}.sh"
            if _plugin_is_managed_builtin "${_path}" "${_module}"; then
                rm -f -- "${_path}" || return 1
            fi
        done
    fi
    [ -n "${_domains}" ] && [ -d "${_CERT_DIR}" ] && [ ! -L "${_CERT_DIR}" ] || return 0
    while IFS= read -r _domain; do
        val_domain "${_domain}" >/dev/null 2>&1 || continue
        _path="${_CERT_DIR}/${_domain}"
        [ -d "${_path}" ] && [ ! -L "${_path}" ] || continue
        rm -f -- "${_path}/fullchain.pem" "${_path}/privkey.pem" || return 1
        rmdir -- "${_path}" 2>/dev/null || true
    done <<< "${_domains}"
}

# 0 模板及运行时归属确认；2 磁盘和运行时均确认不存在；1 归属不明。
# 完整历史模板匹配；只忽略模板落盘时可能省略的末尾换行。
# 缺失 unit（即使 init 仍缓存同名服务）、链接、自定义内容均不能证明归属。
_uninstall_service_is_managed() {
    if is_standalone; then
        local _status=0
        svc_status "$1" || _status=$?
        [ "$_status" -le 1 ]
        return $?
    fi
    local _name="$1" _resume="${2:-0}" _path _content _fragment _dropins _reload _exec _expected_exec _prefix
    local _init _load _active _rc=0
    if is_systemd; then
        _init=systemd; _path="${_SVC_SYSTEMD_DIR}/${_name}.service"
    elif is_openrc; then
        _init=openrc; _path="${_SVC_OPENRC_DIR}/${_name}"
        # OpenRC conf.d 可覆盖 command 等变量，存在时不推断运行时归属。
        [ ! -e "${_X2G_ROOT}/etc/conf.d/${_name}" ] && [ ! -L "${_X2G_ROOT}/etc/conf.d/${_name}" ] || return 1
    else
        return 1
    fi
    if [ ! -e "${_path}" ] && [ ! -L "${_path}" ]; then
        if [ "${_init}" = systemd ]; then
            while :; do
                _load=$(systemctl show --property=LoadState --value "${_name}.service" 2>/dev/null) || return 1
                _active=$(systemctl show --property=ActiveState --value "${_name}.service" 2>/dev/null) || return 1
                [ "${_active}" = inactive ] || return 1
                [ "${_load}" != not-found ] || return 2
                # 续卸载可刷新已停止且磁盘缺失的缓存，但不能据此认定服务受管。
                [ "${_resume}" -eq 1 ] && [ "${_load}" = loaded ] || return 1
                _resume=0
                _G_SYSD_DIRTY=1
                svc_reload_daemon || return 1
                [ ! -e "${_path}" ] && [ ! -L "${_path}" ] || return 1
            done
        else
            [ ! -e "${_X2G_ROOT}/var/run/${_name}.pid" ] && [ ! -L "${_X2G_ROOT}/var/run/${_name}.pid" ] || return 1
            [ ! -e "${_X2G_ROOT}/run/openrc/started/${_name}" ] || return 1
            if [ "${_name}" = "${_SVC_XRAY}" ]; then
                [ ! -e "${WORK_DIR}/xray.pid" ] && [ ! -L "${WORK_DIR}/xray.pid" ] || return 1
            fi
            rc-service "${_name}" status >/dev/null 2>&1 || _rc=$?
            [ "${_rc}" -eq 1 ] && return 2
        fi
        return 1
    fi
    [ -f "${_path}" ] && [ ! -L "${_path}" ] || return 1
    _content=$(< "${_path}")
    case "${_name}" in
        "$_SVC_WEB") [ "$_content" = "$("_svc_tpl_web_$_init")" ] || return 1 ;;
        "${_SVC_XRAY}") [ "${_content}" = "$("_svc_tpl_xray_${_init}")" ] ||
            { [ "$_init" = openrc ] && { [ "${_content}" = "$(_svc_tpl_xray_openrc_legacy)" ] || [ "$_content" = "$(_svc_tpl_xray_openrc legacy)" ]; }; } || return 1 ;;
        "${_SVC_TUNNEL}")
            if [ "${_init}" = systemd ]; then
                [ "${_content}" = "$(_svc_tpl_tunnel_systemd token)" ] ||
                    [ "${_content}" = "$(_svc_tpl_tunnel_systemd credentials)" ] || [ "${_content}" = "$(_svc_tpl_tunnel_systemd temporary)" ] || return 1
            else
                [ "${_content}" = "$(_svc_tpl_tunnel_openrc token)" ] ||
                    [ "${_content}" = "$(_svc_tpl_tunnel_openrc credentials)" ] || [ "${_content}" = "$(_svc_tpl_tunnel_openrc temporary)" ] || return 1
            fi ;;
        *) return 1 ;;
    esac
    if [ "${_init}" = systemd ]; then
        _reload=$(systemctl show --property=NeedDaemonReload --value "${_name}.service" 2>/dev/null) || return 1
        [ "${_reload}" = no ] || return 1
        _fragment=$(systemctl show --property=FragmentPath --value "${_name}.service" 2>/dev/null) || return 1
        _dropins=$(systemctl show --property=DropInPaths --value "${_name}.service" 2>/dev/null) || return 1
        [ "${_fragment}" = "${_path}" ] && [ -z "${_dropins}" ] || return 1
        # 与已匹配模板的 ExecStart 比较；不解释参数或展开 token。
        _expected_exec=${_content#*$'\n'ExecStart=}
        _expected_exec=${_expected_exec%%$'\n'*}
        _exec=$(systemctl show --property=ExecStart --value "${_name}.service" 2>/dev/null) || return 1
        _prefix="{ path=${_expected_exec%% *} ; argv[]=${_expected_exec} ; ignore_errors=no ; "
        [[ ${_exec} == "${_prefix}"*' }' ]] || return 1
        # 仅接受一条命令记录，且不允许参数冒充记录分隔符。
        _exec=${_exec#"${_prefix}"}
        _exec=${_exec%' }'}
        local _metadata_re='^start_time=\[[^;]*\] ; stop_time=\[[^;]*\] ; pid=[0-9]+ ; code=[^;]* ; status=[^;]*$'
        [[ ${_exec} != *[{}$'\n']* && ${_exec} =~ ${_metadata_re} ]] || return 1
    fi
}

_uninstall_script_is_managed() {
    local _path="$1" _header
    [ -f "${_path}" ] && [ ! -L "${_path}" ] || return 1
    _header=$(head -n 3 -- "${_path}") || return 1
    [ "${_header}" = $'#!/usr/bin/env bash\n# ==============================================================================\n# xray-2go — 插件化代理管理脚本' ] || return 1
    # 历史版本使用不带测试 root 的常量；不执行待识别脚本。
    grep -Eq '^readonly WORK_DIR="(\$\{_X2G_ROOT\})?/etc/xray2go"$' "${_path}" &&
        grep -Eq '^readonly SELF_DEST="(\$\{_X2G_ROOT\})?/usr/local/bin/xray2go"$' "${_path}" &&
        grep -Fqx 'svc_apply_xray() {' "${_path}" &&
        grep -Fqx 'main() {' "${_path}"
}

# 门禁不代表资源归属；重试仍须独立校验。
_uninstall_pending() {
    [ -e "${_UNINSTALL_PENDING}" ]
}

_uninstall_write_pending() {
    : > "${_UNINSTALL_PENDING}"
}

_uninstall_finish_locked() {
    local _remove_self="$1" _final_rc=0 _signal='' _traps
    # 清除标记后，要么删除入口，要么持锁恢复标记再交还信号。
    _traps=$(trap -p HUP INT TERM)
    trap '_signal=HUP' HUP
    trap '_signal=INT' INT
    trap '_signal=TERM' TERM
    if ! rm -f -- "${_UNINSTALL_PENDING}"; then
        log_error "卸载标记清理失败: ${_UNINSTALL_PENDING}"
        _final_rc=1
    elif [ -n "${_signal}" ]; then
        _final_rc=1
    elif [ "${_remove_self}" -eq 1 ] && ! rm -f -- "${SELF_DEST}"; then
        # rm 可能在 unlink 后被信号中断；入口已消失时不能再挂起卸载。
        if [ -e "${SELF_DEST}" ] || [ -L "${SELF_DEST}" ]; then
            log_error "管理脚本清理失败: ${SELF_DEST}"
            _final_rc=1
        fi
    fi
    if [ "${_final_rc}" -ne 0 ]; then
        if ! _uninstall_pending && ! _uninstall_write_pending; then
            log_error "无法恢复卸载标记: ${_UNINSTALL_PENDING}；请先恢复该标记"
        fi
        if [ "${_remove_self}" -eq 1 ]; then
            log_error "请处理后直接运行 ${SELF_DEST}，选择继续卸载以重试"
        fi
    fi
    trap - HUP INT TERM
    eval "${_traps}"
    if [ -n "${_signal}" ]; then kill -s "${_signal}" "${BASHPID}"; fi
    return "${_final_rc}"
}

# 先移除服务，再清理文件。中途退出时，状态仍在，下一次逐项核对剩余内容。
_web_uninstall() {
    is_standalone && return 0
    local _G_STATE _rc=0 _unit
    _unit=$(_web_unit) || return 1
    if [ ! -e "$_unit" ] && [ ! -L "$_unit" ] && [ ! -e "$_WEB_CONF" ] &&
       [ ! -L "$_WEB_CONF" ] && [ ! -e "$_WEB_PRIVATE" ] && [ ! -L "$_WEB_PRIVATE" ]; then
        return 0
    fi
    [ ! -L "$STATE_FILE" ] && _G_STATE=$(_st_read_object "$STATE_FILE") &&
        [ -n "$(st_get '.web.domain')" ] || return 1
    _uninstall_service_is_managed "$_SVC_WEB" "$_resume" || _rc=$?
    if [ "$_rc" = 0 ]; then
        _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" || return 1
        [ "$1" = apply ] || return 0
        _svc_stop_and_disable "$_SVC_WEB" &&
            _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" &&
            _svc_remove_units "$_SVC_WEB" || return 1
    elif [ "$_rc" != 2 ] || [ "$_resume" != 1 ]; then
        return 1
    fi
    if [ -e "$_WEB_CONF" ] || [ -L "$_WEB_CONF" ]; then
        _web_config_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" || return 1
        [ "$1" != apply ] || rm -f -- "$_WEB_CONF" || return 1
    fi
    if [ -e "$_WEB_PRIVATE" ] || [ -L "$_WEB_PRIVATE" ]; then
        _web_binary_owned || return 1
        [ "$1" != apply ] || rm -f -- "$_WEB_PRIVATE" || return 1
    fi
    return 0
}

_module_xray_uninstall_locked() {
    local _s _ownership _domains _resume=0 _service_failed=0
    local _backup="${SELF_DEST}.bak" _remove_self=0
    local -a _managed_services=()
    mkdir -p "${WORK_DIR}" || return 1
    [ ! -f "${_UNINSTALL_PENDING}" ] || _resume=1
    _domains=$(_uninstall_certificate_domains) || return 1
    _uninstall_write_pending || return 1
    log_step "卸载中..."
    for _s in "${_SVC_XRAY}" "${_SVC_TUNNEL}"; do
        _ownership=0
        _uninstall_service_is_managed "${_s}" "${_resume}" || _ownership=$?
        [ "${_ownership}" -ne 2 ] || continue
        if [ "${_ownership}" -ne 0 ]; then
            log_warn "服务 ${_s} 归属未确认，已保留且未停止/禁用；保留配置、程序及卸载入口，请处理后重试"
            _service_failed=1
            continue
        fi
        _managed_services+=("${_s}")
    done
    _web_uninstall check || { log_error "无法确认托管网站归属，已保留文件及服务"; return 1; }
    # 所有服务边界确认后再停止服务或清理固定 artifact。
    [ "${_service_failed}" -eq 0 ] || return 1
    for _s in "${_managed_services[@]}"; do
        if ! _svc_stop_and_disable "${_s}"; then
            log_error "卸载未完成，请处理服务后重新无参数启动脚本，选择 1 继续卸载"
            _service_failed=1
        fi
    done
    [ "${_service_failed}" -eq 0 ] || return 1
    if ! fw_force_cleanup; then
        log_error "卸载未完成。请恢复防火墙后端后重新无参数启动脚本，选择 1 继续卸载"
        return 1
    fi

    for _s in "${_managed_services[@]}"; do
        _uninstall_service_is_managed "${_s}" || { log_warn "服务 ${_s} 归属变化，保留配置和卸载入口"; return 1; }
    done
    _web_uninstall apply || { log_error "托管网站卸载未完成，请检查后重试"; return 1; }
    _uninstall_managed_files "${_domains}" || return 1
    rm -f -- "${WORK_DIR}/xray.pid" "${_X2G_ROOT}/var/run/xray2go.pid" "${_X2G_ROOT}/var/run/tunnel2go.pid" \
        "${CONFIG_FILE}" "${CONFIG_FILE}".*.bak "${WORK_DIR}/config_failed.json" \
        "${STATE_FILE}" "${STATE_FILE}".*.bak "${_CONFIG_HASH_FILE}" \
        "${_ARGO_ENV_FILE}" "${_ACME_ENV_FILE}" "${WORK_DIR}/tunnel.yml" "${WORK_DIR}/quick.log" "${WORK_DIR}/tunnel.json" \
        "${XRAY_BIN}" "${ARGO_BIN}" || return 1
    for _s in "${_managed_services[@]}"; do
        if _uninstall_service_is_managed "${_s}"; then
            _svc_remove_units "${_s}" || return 1
        else
            log_warn "服务 ${_s} 归属已无法确认，保留 unit 和卸载入口"
            return 1
        fi
    done
    # 上次可能已删除 unit，但 daemon-reload 失败；重试仍须完成刷新。
    if is_systemd; then _G_SYSD_DIRTY=1; svc_reload_daemon || return 1; fi
    lifecycle_rollback_sysctl || return 1
    lifecycle_rollback_hosts || return 1
    if [ -d "${HOME}/.cloudflared" ]; then log_info "已保留 ${HOME}/.cloudflared 中的独立 Tunnel 文件"; fi
    if shortcut_is_managed; then
        rm -f -- "${SHORTCUT}" || { log_error "快捷命令清理失败"; return 1; }
    fi
    if _uninstall_script_is_managed "${_backup}"; then
        rm -f -- "${_backup}" || { log_error "管理脚本清理失败: ${_backup}"; return 1; }
    elif [ -e "${_backup}" ] || [ -L "${_backup}" ]; then
        log_warn "脚本 ${_backup} 归属未确认，已保留"
    fi
    if _uninstall_script_is_managed "${SELF_DEST}"; then
        _remove_self=1
    elif [ -e "${SELF_DEST}" ] || [ -L "${SELF_DEST}" ]; then
        log_warn "脚本 ${SELF_DEST} 归属未确认，已保留"
    fi

    _uninstall_finish_locked "${_remove_self}" || return $?
    rmdir -- "${PLUGIN_DIR}" "${_CERT_DIR}" 2>/dev/null || true
    rmdir -- "${WORK_DIR}" 2>/dev/null || log_info "已保留 ${WORK_DIR} 中归属未确认的文件" || true
    log_ok "xray2go 卸载完成" || true
}

