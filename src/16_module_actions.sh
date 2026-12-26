# Menu module actions and protocol updates
# ==============================================================================
module_update_port_action() {
    local _proto="${1:-}" _net="${2:-tcp}" _label_suffix="${3:-}"
    case "${_proto}" in
        ff|reality|vltcp|vlquic|socks|http|ss2022)
            _menu_update_port "${_proto}" "${_net}" "${_label_suffix}"
            ;;
        *)
            log_error "不支持统一端口更新的模块: ${_proto}"
            return 1
            ;;
    esac
}

_menu_read_listen() {
    local _input
    prompt "$1" _input || return 1
    if [ -n "${_input:-}" ]; then
        _input=$(val_listen_addr "${_input}") || return 1
    fi
    printf -v "$2" '%s' "${_input:-}"
}

_menu_warn_http_listen() {
    case "$1:$2" in
        http:0.0.0.0|http:::) log_warn "HTTP 代理为明文协议，请确认防火墙与网络边界" ;;
    esac
}

module_update_listen_action() {
    local _proto="${1:-}" _l _label
    case "${_proto}" in
        socks)  _label="SOCKS5" ;;
        http)   _label="HTTP 代理" ;;
        vltcp)  _label="VLESS-TCP" ;;
        vlquic) _label="VLESS-XHTTP-H3" ;;
        ss2022) _label="Shadowsocks 2022" ;;
        *)
            log_error "不支持统一监听地址更新的模块: ${_proto}"
            return 1
            ;;
    esac
    _menu_read_listen "新监听地址（0.0.0.0=所有，127.0.0.1=仅本地，回车保持）: " _l || return 1
    [ -n "${_l}" ] || return 0
    _module_update_listen_transaction "${_proto}" "${_l}" || return 1
    _menu_warn_http_listen "${_proto}" "${_l}"
    log_ok "${_label} 监听地址已更新: ${_l}"
    [ "$(st_get ".${_proto}.enabled")" = true ] && { config_print_nodes "${_proto}" || true; }
    return 0
}

module_reality_update_port() {
    module_update_port_action reality tcp
}

module_vltcp_update_port() {
    module_update_port_action vltcp tcp
}

module_ff_enable() {
    _module_enable_transaction ff _module_ff_enable_prepare
}

module_ff_disable() {
    _module_disable_transaction FreeFlow st_set '.ff.enabled = false | .ff.protocol = "none"' || return 1
    log_ok "FreeFlow 已禁用"
}

module_reality_enable() {
    [ -x "${XRAY_BIN}" ] || { log_error "xray 未就绪"; return 1; }
    _module_enable_transaction reality _module_reality_enable_prepare
}

module_reality_disable() {
    _module_disable_transaction Reality st_set '.reality.enabled = false' || return 1
    log_ok "Reality 已禁用"
}

module_vltcp_enable() {
    _module_enable_with_state '.vltcp.enabled = true' vltcp
}

module_vltcp_disable() {
    _module_disable_transaction VLESS-TCP st_set '.vltcp.enabled = false' || return 1
    log_ok "VLESS-TCP 已禁用"
}


module_socks_action() {
    local _action="${1:-}"
    case "${_action}" in
        enable)
            _module_enable_with_state '.socks.enabled = true' socks || return 1
            ;;
        disable)
            _module_disable_transaction SOCKS5 st_set '.socks.enabled = false' || return 1
            log_ok "SOCKS5 已禁用"
            ;;
        *)
            log_error "SOCKS5 不支持动作: ${_action}"
            return 1
            ;;
    esac
}

module_socks_enable() {
    module_socks_action enable
}

module_socks_disable() {
    module_socks_action disable
}

module_ss2022_enable() {
    _module_enable_transaction ss2022 _module_ss2022_enable_prepare
}

module_ss2022_disable() {
    _module_disable_transaction "Shadowsocks 2022" _ss2022_disable_state || return 1
    log_ok "Shadowsocks 2022 已禁用"
}

module_ss2022_uninstall() {
    _module_disable_transaction "Shadowsocks 2022" st_set '.ss2022.enabled = false | .ss2022.listen = "0.0.0.0" | .ss2022.method = "2022-blake3-aes-256-gcm" | .ss2022.key_mode = "single" | .ss2022.server_key = "" | .ss2022.user_key = "" | .ports.ss2022 = 8388' || return 1
    log_ok "Shadowsocks 2022 已卸载"
}

module_ss2022_update_port() {
    module_update_port_action ss2022 both "TCP/UDP"
}

module_ss2022_update_listen() {
    module_update_listen_action ss2022
}

module_ss2022_update_method() {
    _ss2022_select_method runtime
}

module_ss2022_regenerate_keys() {
    _module_ss2022_apply_credentials
}

module_http_action() {
    local _action="${1:-}"
    case "${_action}" in
        enable)
            case "$(st_get '.http.listen')" in
                0.0.0.0|::) log_warn "HTTP 代理为明文协议，当前监听所有接口，请确认防火墙与网络边界" ;;
            esac
            _module_enable_with_state '.http.enabled = true' http || return 1
            ;;
        disable)
            _module_disable_transaction "HTTP 代理" st_set '.http.enabled = false' || return 1
            log_ok "HTTP 代理已禁用"
            ;;
        *)
            log_error "HTTP 代理不支持动作: ${_action}"
            return 1
            ;;
    esac
}

module_http_enable() {
    module_http_action enable
}

module_http_disable() {
    module_http_action disable
}

module_cforigin_enable() {
    _module_enable_transaction cforigin _module_cforigin_enable_prepare || return 1
    cforigin_print_cloudflare_hint
}

module_cforigin_disable() {
    _module_disable_transaction "CF Origin" st_set '.cforigin.enabled = false' || return 1
    log_ok "CF Origin 已禁用"
}

module_ff_uninstall() {
    _module_disable_transaction FreeFlow st_set '.ff.enabled = false | .ff.protocol = "none" | .ff.path = "/" | del(.ff.heartbeat,.ff.xhttp,.ff.enc)' || return 1
    log_ok "FreeFlow 已卸载"
}

module_reality_uninstall() {
    local _default_sni
    _default_sni=$(jq -r '.reality.sni' <<< "$_STATE_DEFAULT") || return 1
    _module_disable_transaction Reality _reality_uninstall_prepare "$_default_sni" || return 1
    log_ok "Reality 已卸载"
}

module_vltcp_uninstall() {
    _module_disable_transaction VLESS-TCP _module_vltcp_uninstall_prepare || return 1
    log_ok "VLESS-TCP 已卸载"
}


module_socks_uninstall() {
    _module_disable_transaction SOCKS5 st_set '.socks.enabled = false | .socks.listen = "0.0.0.0" | .socks.user = "xray2go" | .socks.pass = "xray2go" | .ports.socks = 1080' || return 1
    log_ok "SOCKS5 已卸载"
}

module_socks_update_port() {
    module_update_port_action socks tcp
}

module_socks_update_listen() {
    module_update_listen_action socks
}

module_socks_update_auth() {
    local _en _user _pass _du
    _en=$(st_get '.socks.enabled')
    _du=$(st_get '.socks.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_user:-}${_pass:-}" ] || return 0
    _module_save_fields socks '
        (if $u == "" then . else .socks.user = $u end) |
        (if $p == "" then . else .socks.pass = $p end)
    ' --arg u "${_user:-}" --arg p "${_pass:-}" || return 1
    _user=$(st_get '.socks.user')
    log_ok "SOCKS5 账号已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes socks || true; fi
}


module_socks_update_user() {
    local _en _du _user
    _en=$(st_get '.socks.enabled')
    _du=$(st_get '.socks.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    _module_save_fields socks '.socks.user = $u' --arg u "${_user}" || return 1
    log_ok "SOCKS5 用户名已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes socks || true; fi
}

module_socks_update_pass() {
    local _en _pass
    _en=$(st_get '.socks.enabled')
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || return 0
    _module_save_fields socks '.socks.pass = $p' --arg p "${_pass}" || return 1
    log_ok "SOCKS5 密码已更新"
    if [ "${_en}" = "true" ]; then config_print_nodes socks || true; fi
}

module_http_uninstall() {
    _module_disable_transaction "HTTP 代理" st_set '.http.enabled = false | .http.listen = "0.0.0.0" | .http.user = "xray2go" | .http.pass = "xray2go" | .ports.http = 1081' || return 1
    log_ok "HTTP 代理已卸载"
}

module_http_update_port() {
    module_update_port_action http tcp
}

module_http_update_listen() {
    module_update_listen_action http
}

module_http_update_auth() {
    local _en _user _pass _du
    _en=$(st_get '.http.enabled')
    _du=$(st_get '.http.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_user:-}${_pass:-}" ] || return 0
    _module_save_fields http '
        (if $u == "" then . else .http.user = $u end) |
        (if $p == "" then . else .http.pass = $p end)
    ' --arg u "${_user:-}" --arg p "${_pass:-}" || return 1
    _user=$(st_get '.http.user')
    log_ok "HTTP 代理账号已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes http || true; fi
}

module_http_update_user() {
    local _en _du _user
    _en=$(st_get '.http.enabled')
    _du=$(st_get '.http.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    _module_save_fields http '.http.user = $u' --arg u "${_user}" || return 1
    log_ok "HTTP 代理用户名已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes http || true; fi
}

module_http_update_pass() {
    local _en _pass
    _en=$(st_get '.http.enabled')
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || return 0
    _module_save_fields http '.http.pass = $p' --arg p "${_pass}" || return 1
    log_ok "HTTP 代理密码已更新"
    if [ "${_en}" = "true" ]; then config_print_nodes http || true; fi
}
module_vlquic_uninstall() {
    _module_disable_transaction VLESS-XHTTP-H3 st_set '.vlquic.enabled = false | .vlquic.listen = "0.0.0.0" | .vlquic.domain = "" | .vlquic.cert = "" | .vlquic.key = "" | .vlquic.acme_method = "manual" | del(.vlquic.xhttp)' || return 1
    log_ok "VLESS-XHTTP-H3 已卸载"
}

module_cforigin_uninstall() {
    _module_disable_transaction "CF Origin" st_set '.cforigin.enabled = false | .cforigin.domain = "" | .cforigin.protocol = "ws" | .cforigin.path = "/origin" | .cforigin.listen = "::" | .cforigin.edge_port = 443 | .cforigin.edge_h3 = false | .cforigin.xhttp = null | .cforigin.origin_tls = true | .cforigin.cert = "" | .cforigin.key = "" | .cforigin.acme_method = "manual" | .ports.cforigin = 28888 | del(.cforigin.heartbeat,.cforigin.edge_dual,.cforigin.http_port,.cforigin.https_port,.cforigin.enc,.cforigin.edge_tls,.cforigin.edge_address)' || return 1
    log_ok "CF Origin 已卸载"
}

module_vlquic_update_port() {
    module_update_port_action vlquic udp udp
}

module_cforigin_update_port() {
    local _np
    _menu_select_port tcp _np "新 Origin 回源端口（需与 Cloudflare Origin Rule 的 Destination Port 一致，回车随机）: " || return 1
    _commit_port_change cforigin "${_np}" || return 1
    log_warn "如果 Cloudflare Origin Rule 已手动配置，请同步确认 Destination Port Override = ${_np}"
    cforigin_print_cloudflare_hint
}

module_reality_update_transport() {
    local _en _net _nn
    _en=$(st_get '.reality.enabled')
    _net=$(st_get '.reality.network'); _net="${_net:-tcp}"
    [ "${_net}" = "tcp" ] && _nn="xhttp" || _nn="tcp"
    _module_save_fields reality '.reality.network = $n' --arg n "${_nn}" || return 1
    log_ok "传输方式已切换: ${_nn}"
    if [ "${_en}" = "true" ]; then config_print_nodes reality || true; fi
}

module_vltcp_update_listen() {
    module_update_listen_action vltcp
}

module_vlquic_update_listen() {
    module_update_listen_action vlquic
}

module_cforigin_update_protocol() {
    local _en _current _proto
    _en=$(st_get '.cforigin.enabled')
    _current=$(st_get '.cforigin.protocol')
    _cforigin_read_transport "回车保持 ${_current}" _proto || return 1
    [ -n "${_proto}" ] || return 0
    _cforigin_save_transport "${_proto}" _module_save_fields cforigin || return 1
    log_ok "CF Origin 协议已更新: $(st_get '.cforigin.protocol')"
    if [ "${_en}" = "true" ]; then config_print_nodes cforigin || true; fi
}


module_cforigin_update_domain() {
    local _en _domain
    _en=$(st_get '.cforigin.enabled')
    prompt "新域名（回车保持 $(st_get '.cforigin.domain')): " _domain || return 1
    [ -n "${_domain:-}" ] || return 0
    _domain=$(val_domain "${_domain}") || return 1
    _module_update_state_transaction "CF Origin 域名更新" _module_cforigin_save_domain "${_domain}" || return 1
    log_ok "CF Origin 域名已更新: ${_domain}"
    if [ "${_en}" = "true" ]; then cforigin_print_cloudflare_hint; fi
}
module_cforigin_update_path() {
    local _en _path _p _vp
    _en=$(st_get '.cforigin.enabled')
    _path=$(st_get '.cforigin.path')
    prompt "新 path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || return 0
    _vp=$(val_path "${_p}") || return 1
    _module_save_fields cforigin '.cforigin.path = $p' --arg p "${_vp}" || return 1
    log_ok "path 已更新: ${_vp}"
    if [ "${_en}" = "true" ]; then config_print_nodes cforigin || true; fi
}

module_cforigin_update_listen() {
    local _l
    _menu_read_listen "新监听地址（:: / 0.0.0.0 / 127.0.0.1，回车保持）: " _l || return 1
    [ -n "${_l}" ] || return 0
    _module_update_listen_transaction cforigin "${_l}" || return 1
    log_ok "监听地址已更新: ${_l}"
}

