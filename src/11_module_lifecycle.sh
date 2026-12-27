# Module lifecycle and managed site operations
# ==============================================================================
module_argo_enable_inner() {
    if [ ! -f "${ARGO_BIN}" ] || [ ! -x "${ARGO_BIN}" ]; then
        _transaction_snapshot_argo_binary || return 1
        download_cloudflared || return 1
    fi
    st_set '.argo.enabled = true' || return 1
    config_apply || return 1
    svc_apply_tunnel || return 1
    svc_reload_daemon || return 1
    is_standalone || svc_exec_mut enable "${_SVC_TUNNEL}" || {
        log_error "Argo 服务启用失败"
        return 1
    }
    _argo_activate_tunnel start || return 1
    _commit_state_and_firewall || return 1
    log_ok "Argo 已启用并启动"
}

module_argo_enable() {
    _transaction_run "Argo 启用" module_argo_enable_inner "$@"
}

module_argo_disable_inner() {
    _svc_stop_and_disable "${_SVC_TUNNEL}" || return 1
    st_set '.argo.enabled = false' || return 1
    _module_disable_commit Argo || return 1
    log_ok "Argo 已禁用"
}

module_argo_disable() {
    _transaction_run "Argo 禁用" module_argo_disable_inner "$@"
}

module_argo_uninstall_inner() {
    _transaction_snapshot_argo_binary || return 1
    _svc_stop_and_disable "${_SVC_TUNNEL}" || return 1
    _svc_remove_units "${_SVC_TUNNEL}" || return 1
    rm -f -- "${ARGO_BIN}" "${WORK_DIR}/tunnel.yml" \
          "${WORK_DIR}/quick.log" "${WORK_DIR}/tunnel.json" "${_ARGO_ENV_FILE}" || return 1
    st_set '.argo.enabled = false | .argo.domain = null | .argo.token = null | .argo.cred_b64 = null | .argo.mode = "fixed" | .argo.protocol = "ws" | .argo.auth_protocol = "vless" | .argo.trojan_password = "" | del(.argo.heartbeat,.argo.edge_dual,.argo.http_port,.argo.https_port,.argo.xhttp,.argo.path,.argo.enc,.argo.edge_tls,.argo.edge_port,.argo.edge_address)' || return 1
    _module_disable_commit Argo || return 1
    log_ok "Argo 已完全卸载"
}

module_argo_uninstall() {
    _transaction_run "Argo 卸载" module_argo_uninstall_inner "$@"
}

module_ff_update_mode() {
    _transaction_run "更新 FreeFlow 模式" _module_ff_update_mode_inner
}

_module_ff_update_mode_inner() {
    [ "$(st_get '.ff.enabled')" = "true" ] || { log_warn "FreeFlow 未启用"; return 1; }
    install_plan_ff_update_mode || return 1
    _module_enable_commit ff
}
module_ff_update_port() {
    module_update_port_action ff tcp
}

module_ff_update_path() {
    local _en _proto _path _p _vp2
    _en=$(st_get '.ff.enabled')
    _proto=$(st_get '.ff.protocol')
    _path=$(st_get '.ff.path')
    { [ "${_en}" != "true" ] || [ "${_proto}" = "none" ]; } && { log_warn "请先启用 FreeFlow"; return 1; }
    prompt "新 path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || return 0
    case "${_p}" in /*) :;; *) _p="/${_p}";; esac
    if ! _vp2=$(val_path "${_p}" 2>/dev/null); then
        log_error "path 格式不合法"; return 1
    fi
    _module_save_fields ff '.ff.path = $p' --arg p "${_vp2}" || return 1
    log_ok "path 已更新: ${_p}"; config_print_nodes ff || true
}

_web_hook_available() {
    _cert_hook_available && grep -Fqx '_web_create() {' "$SELF_DEST"
}

_web_create_check() {
    if is_standalone; then log_error "沙盒不支持自动建站或 ACME 调度"; return 1; fi
    local _rc=0 _path _affected
    [ "$(st_get '.reality.enabled')" = true ] && [ -z "$(st_get '.web')" ] ||
        { log_error "请先启用 Reality，已有托管站需先移除"; return 1; }
    _web_hook_available ||
        { log_error "请先安装支持网站续期的当前版本管理脚本"; return 1; }
    [ "$_web_port" != "$(port_of reality)" ] && [ "$_web_port" != 80 ] || return 1
    port_mgr_in_use "$_web_port" || _rc=$?
    [ "$_rc" = 1 ] && _acme_check_http01_port ||
        { log_error "无法确认网站端口和 HTTP-01 端口可用"; return 1; }
    [ ! -L "$_CERT_DIR" ] && [ ! -L "$_CERT_DIR/$_web_domain" ] || return 1
    for _path in "${_cert_artifacts[@]}"; do _cert_check_destination "$_path" || return 1; done
    # 不覆盖已有站点的签发配置、回调或其他入站的证书。
    jq -e --arg d "$_web_domain" 'all(.vlquic,.cforigin; .domain != $d)' <<< "$_G_STATE" >/dev/null &&
        _affected=$(_cert_affected_inbounds '' 0) && [ -z "$_affected" ] ||
        { log_error "此域名或证书路径已用于其他入站，请选择独立域名"; return 1; }
    if ! jq -e --arg d "$_web_domain" '._managed_cert_domains // [] | index($d)!=null' <<< "$_G_STATE" >/dev/null; then
        for _path in "$_CERT_DIR/$_web_domain" "$HOME/.acme.sh/${_web_domain}"{,_ecc,_mldsa} "$HOME/.acme.sh/xray2go-$_web_domain"; do
            [ ! -e "$_path" ] && [ ! -L "$_path" ] || { log_error "已有同域名证书目录，请复用已有网站或选择其他域名"; return 1; }
        done
    fi
}

_web_create_apply() {
    _web_snapshot create || { log_error "网站服务或配置已存在，或无法确认归属"; return 1; }
    st_set '.web={port:$p} | .reality.site_port=$p | .reality.sni=$d' \
        --argjson p "$_web_port" --arg d "$_web_domain" || return 1
    _plugin_snapshot_rebuild || return 1
    _web_prepare_binary && acme_issue_http01_to_state web "$_web_domain" "$_web_email" || return 1
    _web_start "$_web_domain" "$_web_port" && _reality_site_check && _commit_inner || return 1
    log_ok "托管网站已启用，请重新导入 Reality 和相关分离上行节点"
    _cert_schedule_status http01 || log_warn "请检查 acme.sh 续期调度"
}

_web_create() {
    local _web_domain="$1" _web_port="$2" _web_email="$3"
    _reality_site_domain "$1" && [[ $2 =~ ^[1-9][0-9]{0,4}$ && $2 -le 65535 ]] || return 1
    local -a _cert_artifacts=("$_CERT_DIR/$1/fullchain.pem" "$_CERT_DIR/$1/privkey.pem")
    _transaction_run '创建托管网站' --check _web_create_check _web_create_apply
}

_web_detach() {
    [ -n "$(st_get '.web')" ] || return 0
    _web_snapshot remove || return 1
    if [ -n "$(st_get '.web.sha256')" ]; then _web_binary_snapshot || return 1; fi
    _svc_stop_and_disable "$_SVC_WEB" &&
        _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" &&
        _svc_remove_units "$_SVC_WEB" || return 1
    rm -f -- "$_WEB_CONF" || return 1
    if [ -n "$(st_get '.web.sha256')" ]; then rm -f -- "$_WEB_PRIVATE" || return 1; fi
    st_set 'del(.web)'
}

_web_remove() {
    local _default
    [ -n "$(st_get '.web')" ] && _web_detach || return 1
    _default=$(jq -r '.reality.sni' <<< "$_STATE_DEFAULT") || return 1
    _reality_site_apply 1 "$_default" ""
}

_web_prompt() {
    if is_standalone; then log_error "沙盒不提供托管建站"; return 1; fi
    local _domain _port _email _yes
    if [ "$1" = 5 ]; then
        prompt '移除托管网站并恢复第三方目标？保留证书及 ACME 记录 (y/N): ' _yes || return 0
        [[ $_yes == [Yy] ]] || return 0
        _transaction_run '移除托管网站' _web_remove
        return $?
    fi
    log_info "域名须直连本机，签发和续期时公网 TCP/80 须可达且空闲。"
    prompt '网站域名（留空取消）: ' _domain && [ -n "$_domain" ] || return 0
    _reality_site_domain "$_domain" || return 1
    prompt '本机 HTTPS 端口（默认 8443）: ' _port || return 0
    _cert_prompt_email 'ACME 邮箱' _email || return 0
    log_warn "将按需获取 Nginx、acme.sh 及依赖，向 CA 提交域名和邮箱并创建开机服务。软件包及签发记录不会随事务回滚。"
    prompt '确认创建网站并切换 Reality？(y/N): ' _yes || return 0
    [[ $_yes == [Yy] ]] || return 0
    _web_create "${_domain,,}" "${_port:-8443}" "$_email"
}

_reality_site_check() {
    local _site
    _site=$(_reality_site_port) || return 1
    [ -n "$_site" ] || return 0
    if [ "$_site" = "$(port_of reality)" ] ||
       { _argo_xhttp_split_active && [ "$_site" = "$(st_get '.argo.xhttp.split.port')" ]; }; then
        log_error "网站不能指向 Reality 或分离上行自身的监听端口"
        return 1
    fi
    _reality_site_probe "$(st_get '.reality.sni')" "$_site" "${1:-}"
}

_reality_site_apply() {
    local _runtime="$1" _domain="$2" _site="${3-}" _before="$_G_STATE"
    if [ -n "$(st_get '.web')" ]; then
        log_error "请先使用网站菜单 5 移除托管站，再修改域名或目标"; return 1
    fi
    # 单独改 SNI 时在锁内沿用最新端口。显式空端口表示恢复第三方模式。
    if [ "$#" = 2 ]; then _site=$(_reality_site_port) || return 1; fi
    if [ -n "$_site" ]; then
        [[ $_site =~ ^[1-9][0-9]{0,4}$ && $_site -le 65535 ]] || { log_error "网站端口无效"; return 1; }
        st_set '.reality.sni=$s | .reality.site_port=$p' --arg s "$_domain" --argjson p "$_site" || return 1
        _reality_site_check || { _G_STATE=$_before; return 1; }
    else
        val_domain "$_domain" >/dev/null || return 1
        st_set '.reality.sni=$s | del(.reality.site_port)' --arg s "$_domain" || return 1
    fi
    if [ "$_runtime" = 1 ]; then
        if [ "$(st_get '.reality.enabled')" = true ]; then _commit_inner || return 1
        else st_persist || return 1; fi
        log_info "如 SNI 已变更，请重新导入 Reality 节点"
        if _argo_xhttp_split_active; then log_info "Argo XHTTP 分离上行共用 SNI，请同步更新节点"; fi
    fi
    log_ok "Reality 网站设置已更新"
}

_reality_site_menu() {
    local _runtime="$1" _action _domain _site
    local _managed
    _managed=$(st_get '.web.domain')
    if [ -z "$_managed" ]; then
        _menu_print_action 1 "使用第三方网站（恢复默认 SNI）"
        _menu_print_action 2 "复用本机已有 HTTPS 网站（外部管理）"
    fi
    _menu_print_action 3 "检查本机网站"
    if is_standalone; then
        log_info "沙盒仅支持复用已有网站，不提供托管建站和 ACME 续期"
    elif [ "$_runtime" = 1 ]; then
        if [ -n "$_managed" ]; then _menu_print_action 5 "移除托管站并恢复第三方目标"
        else _menu_print_action 4 "自动创建 HTTPS 网站（独立 Nginx）"; fi
    fi
    _menu_print_back
    prompt '选择网站操作: ' _action || return 0
    case $_action in
        4|5) [ "$_runtime" = 1 ] && _web_prompt "$_action"; return $? ;;
        1) _domain=$(jq -r '.reality.sni' <<< "$_STATE_DEFAULT") || return 1; _site="" ;;
        2)
            log_info "仅连接 127.0.0.1，不修改网站或证书。请确保域名直连本机。"
            prompt '网站域名（留空取消）: ' _domain || return 0
            [ -n "$_domain" ] || return 0
            prompt '本机 HTTPS 端口（默认 8443）: ' _site || return 0
            _site="${_site:-8443}" ;;
        3)
            _site=$(_reality_site_port) || return 1
            [ -n "$_site" ] || { log_info "当前没有配置本机网站"; return 0; }
            _reality_site_check && log_ok "本机 HTTPS 网站正常"
            return $? ;;
        0|'') return 0 ;;
        *) log_error "无效选项"; return 1 ;;
    esac
    if [ "$_runtime" = 1 ]; then
        _transaction_run "Reality 网站设置" _reality_site_apply 1 "$_domain" "$_site"
    else
        _reality_site_apply 0 "$_domain" "$_site"
    fi
}

module_reality_update_sni() {
    local _en _sni _s
    _en=$(st_get '.reality.enabled')
    _sni=$(st_get '.reality.sni')
    if [[ $_G_STATE == *'"site_port"'* ]]; then log_info "新 SNI 必须匹配本机网站证书"
    else log_info "第三方 SNI 请勿指向本机；复用本机网站请选择工作台的“目标网站”"; fi
    prompt "新 SNI（回车保持 ${_sni}）: " _s || return 1
    [ -n "${_s:-}" ] || return 0
    printf '%s' "${_s}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$' \
        || { log_error "SNI 格式不合法"; return 1; }
    _transaction_run "Reality SNI" _reality_site_apply 1 "$_s" || return 1
    log_ok "SNI 已更新: ${_s}"
    if [ "${_en}" = "true" ]; then config_print_nodes reality || true; fi
}

module_reality_regenerate_keys() {
    local _en
    _en=$(st_get '.reality.enabled')
    [ -x "${XRAY_BIN}" ] || { log_error "xray 未就绪"; return 1; }
    _transaction_run "更新 REALITY 密钥" _module_reality_regenerate_keys_inner || return 1
    log_ok "密钥对已更新"
    if [ "${_en}" = "true" ]; then config_print_nodes reality || true; fi
}

_module_reality_regenerate_keys_inner() {
    crypto_gen_reality_keypair || return 1
    local _sid
    _sid=$(crypto_gen_reality_sid) || return 1
    _module_save_fields_inner reality '.reality.sid = $s' --arg s "$_sid"
}

_module_vlquic_enable_prepare() {
    local -a _VLQUIC_ISSUE=()
    if [ -z "$(st_get '.vlquic.domain')" ] || [ ! -f "$(st_get '.vlquic.cert')" ] || [ ! -f "$(st_get '.vlquic.key')" ]; then
        vlquic_config_cert || return 1
    fi
    _vlquic_apply_cert || return 1
    st_set '.vlquic.enabled = true'
}

module_vlquic_enable() {
    _module_enable_transaction vlquic _module_vlquic_enable_prepare || return 1
    log_ok "VLESS-XHTTP-H3 已启用 (UDP/$(port_of vlquic))"
}

module_vlquic_disable() {
    _module_disable_transaction VLESS-XHTTP-H3 st_set '.vlquic.enabled = false' || return 1
    log_ok "VLESS-XHTTP-H3 已禁用"
}

module_cforigin_toggle_edge_h3() {
    _module_update_state_transaction "切换 CF Origin Edge H3" _module_cforigin_toggle_edge_h3_inner
}

_module_cforigin_toggle_edge_h3_inner() {
    local _proto _edge_h3
    _proto=$(st_get '.cforigin.protocol')
    _edge_h3=$(st_get '.cforigin.edge_h3')
    if [ "${_proto}" != "xhttp" ]; then
        log_warn "Edge HTTP/3 仅对 CF Origin XHTTP 链接生效；请先将协议切换为 XHTTP。"
        return 1
    fi
    if [ "${_edge_h3}" = "true" ]; then
        st_set '.cforigin.edge_h3 = false' || return 1
    else
        st_set '.cforigin.edge_h3 = true' || return 1
    fi
    st_persist || { log_error "state.json 写入失败"; return 1; }
    log_ok "客户端到 Cloudflare Edge HTTP/3 实验性参数已更新: $(st_get '.cforigin.edge_h3')"
    config_print_nodes cforigin; cforigin_print_cloudflare_hint
}

