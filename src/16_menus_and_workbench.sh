# Interactive menus
# ==============================================================================

# ── 单文件模块注册表 / 管理子菜单辅助 ─────────────────────────────────────────

# 集中维护模块 ID 与公共动作处理器；专用字段动作仍在 module_dispatch 中显式列出。

declare -A _MODULE_LABELS=(
    [argo]="Argo"
    [ff]="FreeFlow"
    [reality]="Reality"
    [vltcp]="VLESS-TCP"
    [vlquic]="VLESS-XHTTP-H3"
    [cforigin]="CF Origin"
    [socks]="SOCKS5"
    [http]="HTTP 代理"
    [ss2022]="Shadowsocks 2022"
)
# 通用动作按命名约定绑定；只有非标准名称或处理目标需要单独声明。
declare -A _MODULE_MENU_FN=([ff]=unified_menu_freeflow) _MODULE_RESTART_TARGET=([argo]=argo)
declare -A _MODULE_ENABLE_FN=() _MODULE_DISABLE_FN=() _MODULE_UNINSTALL_FN=()
declare -A _MODULE_UPDATE_PORT_FN=() _MODULE_UPDATE_LISTEN_FN=()
_module_register_actions() {
    local _id
    for _id in "${_BUILTIN_PLUGINS[@]}"; do
        : "${_MODULE_MENU_FN[$_id]:=unified_menu_$_id}" "${_MODULE_RESTART_TARGET[$_id]:=xray}"
        _MODULE_ENABLE_FN[$_id]="module_${_id}_enable"
        _MODULE_DISABLE_FN[$_id]="module_${_id}_disable"
        _MODULE_UNINSTALL_FN[$_id]="module_${_id}_uninstall"
        _MODULE_UPDATE_PORT_FN[$_id]="module_${_id}_update_port"
        if declare -F "module_${_id}_update_listen" >/dev/null; then
            _MODULE_UPDATE_LISTEN_FN[$_id]="module_${_id}_update_listen"
        fi
    done
}

module_registry_has() {
    local _id="${1:-}"
    [ -n "${_id}" ] || return 1
    [ -n "${_MODULE_LABELS[${_id}]-}" ]
}

module_label() {
    local _id="${1:-unknown}" _label
    _label="${_MODULE_LABELS[${_id}]-}"
    if [[ ${2:-} == heading ]]; then
        _heading=${_label:-$_id}
    else
        printf '%s' "${_label:-$_id}"
    fi
}

# 每次绘制只读一次状态。输出按模块 ID 索引，不在页面之间缓存。
_menu_read_summaries() {
    local _rows _m _detail _status
    _rows=$(jq -er --arg ids "${1:-$_MODULE_IDS}" "$_EDGE_PROFILES"'
        . as $s |
        ($ids | split(" ")[]) as $m | $s[$m] as $v | $s.ports[$m] as $p |
        if ($v.enabled | type) != "boolean" then error("invalid module state")
        elif ($v.enabled|not) or ($m=="ff" and $v.protocol=="none") then "未启用"
        elif $m=="argo" then
            if ($v.domain // "")=="" then "[未配置域名]"
            else "[\($v.protocol), \($v.domain), port=\($p)]" end
        elif $m=="ff" then "\($v.protocol) (path=\($v.path), port=\($p))"
        elif $m=="reality" then "已启用 (port=\($p), \($v.network), sni=\($v.sni))"
        elif $m=="vlquic" then "已启用 (udp=\($p), domain=\($v.domain))"
        elif $m=="cforigin" then
            "已启用 (\($v.protocol), \(edge_profiles($m)|edge_profile_text), h3=\($v.edge_h3), origin=\($p), domain=\($v.domain))"
        elif $m=="ss2022" then "已启用 (port=\($p), listen=\($v.listen), method=\($v.method))"
        else "已启用 (port=\($p), listen=\($v.listen))" end |
        [$m,.] | @tsv' <<< "$_G_STATE" 2>/dev/null) ||
        { log_error '无法读取入站状态，请检查状态文件'; return 1; }
    while IFS=$'\t' read -r _m _detail; do
        if [[ $_m = argo && $_detail != 未启用 ]]; then
            _status=$(check_argo) || :
            _detail="$_status $_detail"
        fi
        _summaries[$_m]=$_detail
    done <<< "$_rows"
}

module_summary() {
    local -A _summaries=()
    module_registry_has "$1" || { printf unknown; return; }
    _menu_read_summaries "$1" || return 1
    printf '%s' "${_summaries[$1]}"
}

module_show_action() {
    local _mod="${1:-}"
    if [ "${_mod}" = "all" ]; then
        config_print_nodes
    elif module_registry_has "${_mod}"; then
        config_print_nodes "${_mod}"
        if [ "${_mod}" = "cforigin" ]; then
            cforigin_print_cloudflare_hint
        fi
    else
        log_error "不支持节点展示的模块: ${_mod}"
        return 1
    fi
    return 0
}

_module_argo_restart_inner() {
    _argo_activate_tunnel restart || return 1
    log_ok "${_SVC_TUNNEL} 已重启"
}

module_restart_action() {
    local _target="${1:-}"
    case "${_target}" in
        xray)
            _transaction_run "Xray 重启" svc_restart_xray
            ;;
        argo)
            _transaction_run "Argo 重启" _module_argo_restart_inner
            ;;
        *)
            log_error "不支持的重启目标: ${_target}"
            return 1
            ;;
    esac
}

module_xray_restart() {
    module_restart_action xray
}

module_argo_restart() {
    module_restart_action argo
}

module_status_action() {
    local _target="${1:-}"
    case "${_target}" in
        xray)
            case "$(_deployment_state)" in
                running)     printf 'running'; return 0 ;;
                failed)      printf 'failed'; return 1 ;;
                stopped)     printf 'stopped'; return 1 ;;
                uninstalled) printf 'not installed'; return 2 ;;
                *)           printf 'unknown'; return 4 ;;
            esac
            ;;
        argo)
            [ "$(st_get '.argo.enabled')" = "true" ] || { printf 'disabled'; return 3; }
            [ -f "${ARGO_BIN}" ] || { printf 'not installed'; return 2; }
            svc_exec status "${_SVC_TUNNEL}" \
                && { printf 'running'; return 0; } \
                || { printf 'stopped'; return 1; }
            ;;
        *)
            printf 'unknown'
            return 1
            ;;
    esac
}

module_registry_dispatch_common() {
    local _mod="${1}" _action="${2}" _fn _target
    case "${_action}" in
        menu)
            _fn="${_MODULE_MENU_FN[${_mod}]-}"
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册菜单处理器"; return 1; }
            "${_fn}" runtime || return $?
            _menu_return_to_parent
            ;;
        restart)
            _target="${_MODULE_RESTART_TARGET[${_mod}]-}"
            [ -n "${_target}" ] || { log_error "模块 ${_mod} 未注册重启目标"; return 1; }
            module_restart_action "${_target}"
            ;;
        show)
            module_show_action "${_mod}"
            ;;
        enable|disable|uninstall)
            if [ "${_action}" = "enable" ]; then
                _fn="${_MODULE_ENABLE_FN[${_mod}]-}"
            elif [ "${_action}" = "disable" ]; then
                _fn="${_MODULE_DISABLE_FN[${_mod}]-}"
            else
                _fn="${_MODULE_UNINSTALL_FN[${_mod}]-}"
            fi
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册 ${_action} 处理器"; return 1; }
            "${_fn}"
            ;;
        update_port)
            _fn="${_MODULE_UPDATE_PORT_FN[${_mod}]-}"
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册端口处理器"; return 1; }
            "${_fn}"
            ;;
        update_listen)
            _fn="${_MODULE_UPDATE_LISTEN_FN[${_mod}]-}"
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册监听地址处理器"; return 1; }
            "${_fn}"
            ;;
        *)
            return 2
            ;;
    esac
}

module_dispatch() {
    local _mod="${1:-}" _action="${2:-menu}"
    case "${_action}" in
        menu|restart|show|enable|disable|uninstall|update_port|update_listen)
            if module_registry_has "${_mod}"; then
                module_registry_dispatch_common "${_mod}" "${_action}"
                return $?
            fi
            ;;
    esac
    case "${_mod}:${_action}" in
        # core/global actions
        xray:restart) module_xray_restart ;;
        xray:install) module_xray_install ;;
        xray:upgrade) module_xray_upgrade ;;
        xray:uninstall) module_xray_uninstall ;;
        nodes:show) module_nodes_show ;;
        config:update_uuid) module_config_update_uuid ;;
        config:update_shortcut) module_config_update_shortcut ;;

        # Common module actions are dispatched from the registry above.

        # field/config update actions
        argo:update_protocol) module_argo_update_action protocol ;;
        argo:update_auth_protocol) module_argo_update_action auth_protocol ;;
        argo:update_trojan_password) module_argo_update_action trojan_password ;;
        argo:update_domain) module_argo_update_action domain ;;
        argo:update_auth) module_argo_update_action auth ;;
        ff:update_mode) module_ff_update_mode ;;
        ff:update_host_or_path) module_ff_update_path ;;
        reality:update_transport) module_reality_update_transport ;;
        cforigin:update_protocol) module_cforigin_update_protocol ;;
        cforigin:update_domain) module_cforigin_update_domain ;;
        cforigin:update_path) module_cforigin_update_path ;;
        socks:update_auth) module_socks_update_auth ;;
        socks:update_user) module_socks_update_user ;;
        socks:update_pass) module_socks_update_pass ;;
        http:update_auth) module_http_update_auth ;;
        http:update_user) module_http_update_user ;;
        http:update_pass) module_http_update_pass ;;
        ss2022:update_method) module_ss2022_update_method ;;
        ss2022:regenerate_keys) module_ss2022_regenerate_keys ;;

        # key/toggle actions
        reality:update_sni) module_reality_update_sni ;;
        reality:regenerate_keys) module_reality_regenerate_keys ;;

        # complex/specialized actions
        vlquic:update_cert) module_vlquic_update_cert ;;
        cforigin:update_cert) module_cforigin_update_cert ;;
        cforigin:toggle_edge_h3) module_cforigin_toggle_edge_h3 ;;
        *) log_error "未知模块动作: ${_mod}:${_action}"; return 1 ;;
    esac
}

# 交互选择端口并校验，只输出端口。可传入提示、回车保留值和占用处理（confirm / warn）。
_menu_select_port() {
    local _proto="${1:-tcp}" _outvar="${2:-}" _port_input _proto_label
    _proto_label="${_proto^^}"
    while true; do
        prompt "${3:-新端口（回车随机，0 返回）: }" _port_input || return 1
        [ "${_port_input}" != 0 ] || return 1
        if [ -z "${_port_input}" ]; then
            _port_input="${4:-}"
            [ -n "${_port_input}" ] || _port_input=$(port_mgr_random_proto "${_proto}") || return 1
        fi
        val_port "${_port_input}" >/dev/null && break
    done
    [ "${_proto}" != both ] || _proto_label="TCP/UDP"
    if _port_mgr_in_use_proto "${_proto}" "${_port_input}"; then
        if [ "${5:-confirm}" = confirm ]; then
            log_warn "${_proto_label}/${_port_input} 已被占用"
            local _a; prompt "仍然继续？(y/N): " _a || return 1
            case "${_a:-n}" in y|Y) :;; *) return 1;; esac
        else
            log_warn "${_proto_label}/${_port_input} 已被占用；当前不会自动更换，请手动确认端口"
        fi
    elif [ "$?" != 1 ]; then
        log_error "无法确认 ${_proto_label}/${_port_input} 是否空闲"
        return 1
    fi
    if [ -n "${_outvar:-}" ]; then
        printf '%s' "${_outvar}" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*$' \
            || { log_error "内部错误：非法输出变量名 ${_outvar}"; return 1; }
        printf -v "${_outvar}" '%s' "${_port_input}"
    else
        printf '%s' "${_port_input}"
    fi
}

_menu_update_port() {
    local _proto="$1" _net="${2:-tcp}" _label_suffix="${3:-}" _np
    _menu_select_port "${_net}" _np || return 1
    _commit_port_change "${_proto}" "${_np}" "${_label_suffix}"
}

_menu_confirm_uninstall() {
    local _name="$1" _a
    prompt "确定要卸载 ${_name}？(y/N): " _a || return 1
    case "${_a:-n}" in y|Y) return 0;; *) return 1;; esac
}

_menu_toggle_xpad() {
    local _target="$1" _label="$2"
    _transaction_run "切换 xPadding" _module_toggle_xpad_inner "${_target}" || return 1
    log_ok "${_label} xPadding: $(xpad_of "${_target}")"
    config_print_nodes "${_target}" || true
}

_set_xpad_toggle() {
    local _target="$1" _next=true
    case "${_target}" in
        argo|ff|reality) : ;;
        *) log_error "未知 xPadding 目标: ${_target}"; return 1 ;;
    esac
    if [ "$(xpad_of "${_target}")" = true ]; then _next=false; fi
    st_set '.xpad[$id] = $value' --arg id "${_target}" --argjson value "${_next}"
}

_module_toggle_xpad_inner() {
    _set_xpad_toggle "$1" && config_apply && st_persist
}

_xray_runtime_status() {
    module_status_action xray || :
}

_menu_print_action() {
    local _key="$1" _label="$2" _color="${3:-${C_GRN}}"
    printf "  ${_color}%s.${C_RST} %s\n" "${_key}" "${_label}"
}

_menu_print_back() {
    _menu_print_action 0 "返回上一级" "${C_PUR}"
}

check_xray_install() {
    [ -f "${CONFIG_FILE}" ] && return 0
    if is_systemd; then
        systemctl cat "${_SVC_XRAY}" >/dev/null 2>&1 && return 0
    else
        [ -f "${_SVC_OPENRC_DIR}/${_SVC_XRAY}" ] && return 0
    fi
    return 1
}

check_xray() {
    module_status_action xray
}

_manage_module_entry_check() {
    [ -f "${CONFIG_FILE}" ] || { log_warn "请先完成 Xray-2go 安装"; sleep 1; return 1; }
}

check_argo() {
    module_status_action argo
}

# ── 主菜单 ────────────────────────────────────────────────────────────────────

_deployment_state() {
    local _status=0
    _svc_runtime_state "${_SVC_XRAY}" || _status=$?
    case "${_status}" in
        0) printf 'running' ;;
        4) printf 'failed' ;;
        1)
            if ! is_systemd || check_xray_install; then
                printf 'stopped'
            else
                _status=0
                _svc_systemd_unit_presence "${_SVC_XRAY}" || _status=$?
                case "${_status}" in
                    0) printf 'stopped' ;;
                    3) printf 'uninstalled' ;;
                    *) printf 'unknown' ;;
                esac
            fi
            ;;
        3) if check_xray_install; then printf 'stopped'; else printf 'uninstalled'; fi ;;
        *) printf 'unknown' ;;
    esac
}

_require_first_deploy() {
    case "$(_deployment_state)" in
        uninstalled) return 0 ;;
        unknown) log_error '无法确认 Xray-2go 是否已安装，拒绝首次部署' ;;
        *) log_error 'Xray-2go 已安装。如需重装，请先用维护菜单卸载' ;;
    esac
    return 1
}

_menu_collect_status() {
    _MENU_STATE=$(_deployment_state)
}

# 仅对菜单摘要折行，保留分享链接和可复制配置的完整逻辑行。
_menu_detail() {
    local _text=$1 _char _width=0 _i
    for (( _i=0; _i<${#_text}; _i++ )); do
        _char=${_text:_i:1}
        if [[ $_char = [\ -~] ]]; then ((_width+=1)); else ((_width+=2)); fi
        if (( _width > _cols )); then
            printf '\n    '
            _width=6
        fi
        printf '%s' "$_char"
    done
    printf '\n'
}

_menu_render() {
    local _module _summary _cols
    _cols=$(_workpage_ui_width)
    printf '\n'
    log_title "Xray-2go 控制台"
    case "${_MENU_STATE}" in
        running) printf '  Xray  %s运行中%s\n' "${C_GRN}" "${C_RST}" ;;
        failed) printf '  Xray  %s启动失败，可在维护菜单重试%s\n' "$C_YLW" "$C_RST" ;;
        stopped) printf '  Xray  %s已安装 · 未运行%s\n' "${C_YLW}" "${C_RST}" ;;
        *) printf '  Xray  %s状态未知%s\n' "${C_YLW}" "${C_RST}" ;;
    esac
    local -A _summaries=()
    _menu_read_summaries || return 1
    for _module in ${_MODULE_IDS}; do
        _summary=${_summaries[$_module]}
        [ "${_summary}" != '未启用' ] || continue
        _menu_detail "  $(module_label "$_module")  $_summary"
    done
    printf '\n'
    _menu_print_action 1 '查看节点'
    _menu_print_action 2 '管理入站'
    _menu_print_action 3 '维护'
    _menu_print_action 0 '退出'
}

_menu_return_to_parent() {
    if [ -n "${_menu_redraw+x}" ]; then _menu_redraw=1; fi
}

_menu_inbounds() {
    local _module _summary _choice _index _cols
    local -A _summaries=()
    local -a _active_inbounds _inactive_inbounds _details _modules
    while true; do
        _menu_read_summaries || return 1
        _cols=$(_workpage_ui_width)
        _active_inbounds=(); _inactive_inbounds=(); _details=()
        for _module in ${_MODULE_IDS}; do
            _summary=${_summaries[$_module]}
            if [ "${_summary}" = '未启用' ]; then
                _inactive_inbounds+=("${_module}")
            else
                _active_inbounds+=("${_module}")
                _details+=("${_summary}")
            fi
        done
        _modules=("${_active_inbounds[@]}" "${_inactive_inbounds[@]}")
        log_title '管理入站'
        for _index in "${!_modules[@]}"; do
            _menu_detail "  $((_index + 1)). $(module_label "${_modules[_index]}") · ${_details[_index]:-未启用}"
        done
        _menu_print_back
        prompt '选择入站: ' _choice || return 0
        if [ "${_choice}" = 0 ]; then return 0; fi
        if _menu_index_valid "${_choice}" "${#_modules[@]}"; then
            module_dispatch "${_modules[_choice-1]}" || _pause
        else
            log_error '无效入站编号'
        fi
    done
}

_menu_index_valid() {
    [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]] && [ "$1" -le "$2" ]
}

_menu_confirm_interrupt() {
    local _confirm
    prompt "$1，将中断相关连接。继续？(y/N): " _confirm || return 1
    case "${_confirm}" in
        y|Y) return 0 ;;
        *) log_info '已取消'; return 1 ;;
    esac
}

_menu_argo_sync() {
    local _system _copy
    _system=$(_argo_version "$(type -P cloudflared)") || _system=不可用
    _copy=$(_argo_version "$ARGO_BIN") || _copy=不可用
    echo "cloudflared 系统版 $_system，托管副本 $_copy"
    if [ "$_system" = 不可用 ]; then
        command -v apk >/dev/null && [ -x "$ARGO_BIN" ] || return 1
        _menu_confirm_interrupt '从 Cloudflare 官方更新 Alpine 托管副本' || return 0
        platform_pkg_require curl || return 1
        _transaction_run '更新 cloudflared' _argo_sync_apply official || return 1
        return 0
    fi
    _menu_confirm_interrupt '同步系统 cloudflared 到托管副本' || return 0
    _transaction_run '同步 cloudflared' _argo_sync_apply || { log_error '同步失败'; return 1; }
    log_ok '已同步 cloudflared'
}

_menu_maintenance() {
    local _target _choice _MENU_ACTION_PAUSES=1
    while true; do
        ! _uninstall_pending || return 0
        log_title '维护'
        _menu_print_action 1 '重启 Xray'
        _menu_print_action 2 '更新脚本'
        _menu_print_action 3 '更新 Xray 内核'
        _menu_print_action 4 '更新 UUID'
        _menu_print_action 5 '卸载整套 Xray-2go' "${C_RED}"
        _menu_print_action 6 '检查内核更新'
        _menu_print_action 7 '指定稳定版或重装内核'
        _menu_print_action 8 '查看和同步 cloudflared 版本'

        _menu_print_action 9 '备份本机配置（覆盖上次备份）'
        _menu_print_action 10 '恢复本机配置（沿用当前密钥）'

        _menu_print_back
        prompt '选择维护操作: ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _menu_confirm_interrupt '重启 Xray' || continue
               module_dispatch xray restart ;;
            2) module_dispatch config update_shortcut ;;
            3) module_dispatch xray upgrade ;;
            4) module_dispatch config update_uuid ;;
            5) module_dispatch xray uninstall || :
               [ "${_uninstall_complete:-0}" = 1 ] || _pause
               return 0 ;;
            6) _core_check ;;
            7) prompt '输入版本 vX.Y.Z 或 reinstall 重装当前版本: ' _target || continue
               [ -n "$_target" ] || continue
               module_xray_upgrade "$_target" ;;

            8) _menu_argo_sync ;;

            9) with_lock _backup_local && log_ok "备份已保存到 $_LOCAL_BACKUP" || log_error '备份失败' ;;
            10) _menu_confirm_interrupt '恢复配置并重新计算防火墙规则' || continue
                _transaction_run '恢复本机配置' _restore_local_apply && log_ok '已恢复配置' || log_error '恢复失败，请检查备份及本机证书和 Tunnel 设置' ;;

            *) log_error '无效维护编号'; continue ;;
        esac
        _pause
    done
}

# 切换到 Trojan 时补齐独立密码，避免状态字段长期为空、被动回退到 UUID
argo_seed_trojan_password() {
    local _cur _pw
    _cur=$(st_get '.argo.trojan_password')
    trojan_password_is_valid "${_cur:-}" && return 0
    _pw=$(crypto_gen_trojan_password) || { log_error "Trojan 密码生成失败"; return 1; }
    val_trojan_password "${_pw}" >/dev/null || return 1
    st_set '.argo.trojan_password = $p' --arg p "${_pw}" || return 1
    log_info "已生成独立 Trojan 密码（可在 Argo 工作台的“Trojan 密码”中重设）"
}

_menu_pending_uninstall() {
    local _choice
    _require_menu_tty || return 1
    log_title '检测到未完成卸载'
    _menu_print_action 1 '继续卸载'
    _menu_print_action 0 '退出'
    while prompt '选择操作 (0-1): ' _choice; do
        case "${_choice}" in
            1) platform_detect_init || return 1; module_xray_uninstall; return $? ;;
            0) return 0 ;;
            *) log_error '无效选项，请输入 0 或 1' ;;
        esac
    done
}

menu() {
    local _MENU_STATE _choice _MENU_HIDE_LINKS=1 _uninstall_complete=0
    while true; do
        if _uninstall_pending; then _menu_pending_uninstall; return; fi
        _menu_collect_status
        if [ "${_MENU_STATE}" = uninstalled ]; then
            install_wizard_menu || return
            _menu_collect_status
            [ "${_MENU_STATE}" != uninstalled ] || return 0
            continue
        fi
        _menu_render || return 1
        prompt '输入编号 (0-3): ' _choice || return 0
        case "${_choice}" in
            1) _menu_nodes "" ;;
            2) _menu_inbounds ;;
            3) _menu_maintenance; if [ "$_uninstall_complete" = 1 ]; then return 0; fi ;;
            0) return 0 ;;
            *) log_error '无效选项，请输入 0-3' ;;
        esac
    done
}

