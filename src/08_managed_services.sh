# Xray and tunnel service templates, installation and health checks
# ==============================================================================
_svc_tpl_xray_systemd() {
    printf '[Unit]\nDescription=Xray2go Service\nDocumentation=https://github.com/XTLS/Xray-core\nAfter=network.target nss-lookup.target\nWants=network-online.target\n\n[Service]\nType=simple\nNoNewPrivileges=yes\nPrivateTmp=yes\nProtectHome=yes\nProtectSystem=full\nReadWritePaths=%s\nExecStart=%s run -c %s\nRestart=always\nRestartSec=3\nRestartPreventExitStatus=23\nLimitNOFILE=1048576\nStandardOutput=journal\nStandardError=journal\n\n[Install]\nWantedBy=multi-user.target\n' \
        "${WORK_DIR}" "${XRAY_BIN}" "${CONFIG_FILE}"
}

_svc_tpl_xray_openrc_legacy() {
    printf '#!/sbin/openrc-run\ndescription="Xray2go service"\ncommand="%s"\ncommand_args="run -c %s"\ncommand_background=true\noutput_log="/dev/null"\nerror_log="/dev/null"\npidfile="/var/run/xray2go.pid"\n' \
        "${XRAY_BIN}" "${CONFIG_FILE}"
}

_svc_tpl_xray_openrc() {
    if [ "${1:-}" = legacy ]; then
        _svc_tpl_xray_openrc_legacy
    else
        _svc_tpl_xray_openrc_legacy | sed '/^command_background=/d; /^pidfile=/d'
        printf '%s\n' 'supervisor=supervise-daemon' 'respawn_delay=5' 'respawn_max=2' 'respawn_period=600'
    fi
    printf 'start_pre() { "$command" run -test -c "%s" >/dev/null 2>&1; }\n' "${CONFIG_FILE}"
}

# tunnel 服务：按 Cloudflare 官方两类运行方式区分：
#   - token/remote-managed tunnel：cloudflared tunnel run（TUNNEL_TOKEN 环境变量）
#   - credentials/local-managed tunnel：cloudflared tunnel --config <config.yml> run
# 识别卸载归属时可显式选择两种历史模板，默认仍按 state 选择。
_svc_tpl_tunnel_systemd() {
    if [ "${1:-}" = temporary ] || { [ -z "${1:-}" ] && _argo_temporary; }; then
        _argo_quick_template systemd; return
    fi
    local _token=""; [ -n "${1:-}" ] || _token=$(st_get '.argo.token')
    if [ "${1:-}" = token ] || { [ "${1:-}" != credentials ] && [ -n "${_token:-}" ] && [ "${_token}" != "null" ] && [ ! -f "${WORK_DIR}/tunnel.json" ]; }; then
        # cloudflared 从 TUNNEL_TOKEN 环境变量读取，不在进程参数中展开。
        printf '[Unit]\nDescription=Cloudflare Tunnel2go (token mode)\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\nNoNewPrivileges=yes\nPrivateTmp=yes\nProtectHome=yes\nProtectSystem=full\nReadWritePaths=%s\nTimeoutStartSec=0\nEnvironmentFile=%s\nExecStart=%s tunnel --no-autoupdate run\nRestart=on-failure\nRestartSec=5\nStandardOutput=journal\nStandardError=journal\n\n[Install]\nWantedBy=multi-user.target\n' \
            "${WORK_DIR}" "${_ARGO_ENV_FILE}" "${ARGO_BIN}"
    else
        printf '[Unit]\nDescription=Cloudflare Tunnel2go (credentials mode)\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\nNoNewPrivileges=yes\nPrivateTmp=yes\nProtectHome=yes\nProtectSystem=full\nReadWritePaths=%s\nTimeoutStartSec=0\nEnvironmentFile=-%s\nExecStart=%s tunnel --no-autoupdate --config %s run\nRestart=on-failure\nRestartSec=5\nStandardOutput=journal\nStandardError=journal\n\n[Install]\nWantedBy=multi-user.target\n' \
            "${WORK_DIR}" "${_ARGO_ENV_FILE}" "${ARGO_BIN}" "${WORK_DIR}/tunnel.yml"
    fi
}

_svc_tpl_tunnel_openrc() {
    if [ "${1:-}" = temporary ] || { [ -z "${1:-}" ] && _argo_temporary; }; then
        _argo_quick_template openrc; return
    fi
    local _token=""; [ -n "${1:-}" ] || _token=$(st_get '.argo.token')
    if [ "${1:-}" = token ] || { [ "${1:-}" != credentials ] && [ -n "${_token:-}" ] && [ "${_token}" != "null" ] && [ ! -f "${WORK_DIR}/tunnel.json" ]; }; then
        # 不 source env 文件，避免把动态文件作为 shell 代码执行；只解析固定 TUNNEL_TOKEN 键。
        printf '#!/sbin/openrc-run\ndescription="Cloudflare Tunnel2go (token mode)"\ndepend() { need net; }\nstart() {\n    if [ -f %s ]; then\n        TUNNEL_TOKEN=$(grep -m1 "^TUNNEL_TOKEN=" %s | cut -d= -f2-)\n        export TUNNEL_TOKEN\n    fi\n    ebegin "Starting tunnel2go"\n    start-stop-daemon --start --background \\\n        --make-pidfile --pidfile /var/run/tunnel2go.pid \\\n        --exec %s -- tunnel --no-autoupdate run\n    eend $?\n}\nstop() { start-stop-daemon --stop --pidfile /var/run/tunnel2go.pid; }\n' \
            "${_ARGO_ENV_FILE}" "${_ARGO_ENV_FILE}" "${ARGO_BIN}"
    else
        printf '#!/sbin/openrc-run\ndescription="Cloudflare Tunnel2go (credentials mode)"\ndepend() { need net; }\nstart() {\n    ebegin "Starting tunnel2go"\n    start-stop-daemon --start --background \\\n        --make-pidfile --pidfile /var/run/tunnel2go.pid \\\n        --exec %s -- tunnel --no-autoupdate --config %s run\n    eend $?\n}\nstop() { start-stop-daemon --stop --pidfile /var/run/tunnel2go.pid; }\n' \
            "${ARGO_BIN}" "${WORK_DIR}/tunnel.yml"
    fi
}

_svc_write_argo_env() {
    local _token; _token=$(st_get '.argo.token')
    # token 写入 env file 前做最终格式校验，防止 state 被手工篡改后落盘异常 token。
    # credentials 模式下 token 为空/null，写入空 env 值即可。
    # env file 格式：KEY=VALUE（不加引号，cloudflared 直接读）。
    local _safe_token="${_token:-}"
    _safe_token=$(printf '%s' "${_safe_token}" | tr -d '\n\r')
    val_argo_token "${_safe_token}" >/dev/null || return 1
    [ "${_safe_token}" = "null" ] && _safe_token=""
    atomic_write_secret "${_ARGO_ENV_FILE}" "$(printf 'ARGO_TOKEN=%s\nTUNNEL_TOKEN=%s\n' "${_safe_token}" "${_safe_token}")" \
        || { log_error "Argo env 写入失败"; return 1; }
    chmod 600 "${_ARGO_ENV_FILE}" 2>/dev/null || true
}

_openrc_supervision_available() {
    command -v supervise-daemon >/dev/null 2>&1 && [ -w "$_X2G_ROOT/run/openrc" ]
}

svc_apply_xray() {
    is_standalone && return 0
    if is_systemd; then
        _svc_write_file "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service" "$(_svc_tpl_xray_systemd)" || return 1
    else
        local _f="${_SVC_OPENRC_DIR}/${_SVC_XRAY}"
        local _mode='' _status=0
        if ! _openrc_supervision_available; then
            if [ -f "$_f" ] && grep -qx 'supervisor=supervise-daemon' "$_f"; then
                log_error "现有服务依赖 OpenRC 监督器，请先恢复 supervise-daemon"; return 1
            fi
            log_warn "OpenRC 监督器不可用，使用后台模式（无自动重启）"
            _mode=legacy
        fi
        # 活跃的旧服务仍需原 pidfile 才能可靠停止，待停服后再切换监督方式。
        if [ -f "$_f" ] && grep -qx 'command_background=true' "$_f"; then
            svc_status "$_SVC_XRAY" || _status=$?
            if [ "$_status" != 1 ]; then _mode=legacy; fi
        fi
        _svc_write_file "${_f}" "$(_svc_tpl_xray_openrc "$_mode")" || return 1
        chmod +x "${_f}" 2>/dev/null || true
    fi
}

svc_apply_tunnel() {
    _argo_temporary || _svc_write_argo_env || return 1
    is_standalone && return 0
    if is_systemd; then
        _svc_write_file "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service" "$(_svc_tpl_tunnel_systemd)" || return 1
    else
        local _f="${_SVC_OPENRC_DIR}/${_SVC_TUNNEL}"
        _svc_write_file "${_f}" "$(_svc_tpl_tunnel_openrc)" || return 1
        chmod +x "${_f}" 2>/dev/null || true
    fi
}

svc_restart_xray() { svc_reload_xray force; }

svc_enable_start_verify() {
    local _svc="$1" _max="${2:-0}" _mode="${3:-required}"
    local _enable_rc=0
    if ! is_standalone; then svc_exec_mut enable "${_svc}" || _enable_rc=$?; fi
    if [ "${_enable_rc}" -ne 0 ] && [ "${_mode}" = "required" ]; then
        log_error "${_svc} 开机启用失败"
        return 1
    elif [ "${_enable_rc}" -ne 0 ]; then
        log_warn "${_svc} 开机启用失败（可稍后检查）"
    fi
    _transaction_record_openrc_start "${_svc}"
    if ! svc_exec_mut start  "${_svc}"; then
        if [ "${_mode}" = "optional" ]; then
            log_warn "${_svc} 启动失败（可稍后在对应管理菜单重新检查配置）"
            return 0
        fi
        log_error "${_svc} 启动命令失败"
        return 1
    fi
    if [ "${_max}" -gt 0 ]; then
        svc_verify_health "${_svc}" "${_max}" || return 1
    fi
    log_ok "${_svc} 已启动"
}

# 从服务进程持有的 socket 匹配监听，避免把其他程序占用的端口判为就绪。
_xray_listeners_ready() {
    local _listeners _port _proto _pid='' _exe _arg _sockets _hex _table
    local -a _tables
    _listeners=$(_config_listeners) && [ -n "$_listeners" ] || return 1
    if is_standalone; then
        read -r _pid _ < "$WORK_DIR/$_SVC_XRAY.pid" || return 1
    elif is_systemd; then
        _pid=$(systemctl show --property=MainPID --value "$_SVC_XRAY.service" 2>/dev/null) || return 1
    else
        # OpenRC 监督器 PID 与实际服务 PID 不同。
        for _exe in "$_PROC_ROOT"/[0-9]*/exe; do
            [[ $_exe -ef $XRAY_BIN ]] || continue
            IFS= read -r -d '' _arg < "${_exe%/exe}/cmdline" && [ "$_arg" = "$XRAY_BIN" ] || continue
            [ -z "$_pid" ] || return 1
            _pid=${_exe%/exe}; _pid=${_pid##*/}
        done
    fi
    [[ $_pid =~ ^[1-9][0-9]*$ ]] || return 1
    # BusyBox readlink 只接受一个路径。
    _sockets=$({
        readlink "$_PROC_ROOT/$_pid/fd/"* 2>/dev/null || {
            local _fd
            for _fd in "$_PROC_ROOT/$_pid/fd/"*; do readlink "$_fd" 2>/dev/null || :; done
        }
    } | sed -n 's/^socket:\[\([0-9]*\)\]$/\1/p') || return 1
    [ -n "$_sockets" ] || return 1
    while read -r _port _proto; do
        printf -v _hex '%04X' "$_port" || return 1
        _table="$_PROC_ROOT/net/$_proto"
        _tables=("$_table")
        [ ! -e "${_table}6" ] || _tables+=("${_table}6")
        awk -v h="$_hex" -v proto="$_proto" -v ids="$_sockets" '
            BEGIN {n=split(ids,a,"\n"); for(i=1;i<=n;i++) owned[a[i]]=1}
            FNR>1 && ($10 in owned) && (proto=="tcp" ? $4=="0A" : $4=="07") && $2 ~ (":" h "$") {found=1}
            END {exit !found}' "${_tables[@]}" 2>/dev/null || return 1
    done <<< "$_listeners"
}

svc_verify_health() {
    local _svc="${1:-${_SVC_XRAY}}" _max="${2:-8}"
    if [ "$_svc" = "$_SVC_TUNNEL" ] && _argo_temporary; then _max=25; fi
    log_step "验证服务 ${_svc} 就绪（最长 ${_max}s）..."
    local _i=0 _active=0
    while [ "${_i}" -lt "${_max}" ]; do
        sleep 1; _i=$(( _i + 1 ))
        if svc_exec status "${_svc}" >/dev/null 2>&1; then
            _active=$(( _active + 1 ))
            if [ "${_active}" -ge 2 ]; then
                if [ "$_svc" = "$_SVC_XRAY" ]; then _xray_listeners_ready || continue; fi
                if [ "$_svc" = "$_SVC_TUNNEL" ] && _argo_temporary; then
                    _argo_domain >/dev/null || continue
                    log_warn "临时隧道重启后域名会改变，请重新导出节点"
                fi
                log_ok "${_svc} 运行正常 (${_i}s 内就绪)"; return 0
            fi
        else
            _active=0
        fi
    done
    log_error "${_svc} 启动或监听验证失败"
    # systemd status and journal output may include the tunnel token.
    if [ "${_svc}" = "${_SVC_TUNNEL}" ]; then
        log_warn "请检查本地 Tunnel 服务和认证配置"
    elif is_systemd; then
        journalctl -u "${_svc}" --no-pager -n 20 2>/dev/null >&2 || true
        systemctl status "${_svc}" --no-pager -l 2>/dev/null >&2 || true
    fi
    return 1
}

