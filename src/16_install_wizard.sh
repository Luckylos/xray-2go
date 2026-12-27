# Installation plan and wizard orchestration
# ==============================================================================
install_plan_reset_defaults() {
    local _uuid _reset _old=$_G_STATE
    _uuid=$(st_get '.uuid') || return 1
    if ! val_uuid "$_uuid" >/dev/null 2>&1; then
        _uuid=$(crypto_gen_uuid) || return 1
    fi
    # 重置内置方案，只保留身份、扩展插件的状态和端口。
    _reset=$(jq -c --argjson defaults "$_STATE_DEFAULT" --rawfile uuid <(printf '%s' "$_uuid") '
        def extras($known): with_entries(select(.key as $k | $known | has($k) | not));
        ((.ports // {}) | extras($defaults.ports)) as $ports
        | $defaults + extras($defaults) | .ports += $ports
        | .uuid = $uuid | .argo.enabled = false
    ' <<< "$_G_STATE") || return 1
    _G_STATE="$_reset"
    _st_track_managed_certificates || { _G_STATE=$_old; return 1; }
    _CFORIGIN_ISSUE=()
    _VLQUIC_ISSUE=()
}

reality_pick_default_tcp_port() {
    local _preferred=443 _fallback
    if port_mgr_in_use "${_preferred}"; then
        _fallback=$(port_mgr_random_proto tcp) || return 1
        log_warn "TCP/${_preferred} 已被占用，Reality 预设自动改用随机端口: ${_fallback}"
        printf '%s' "${_fallback}"
        return 0
    elif [ "$?" != 1 ]; then
        log_error "无法确认 TCP/${_preferred} 是否空闲"
        return 1
    fi
    printf '%s' "${_preferred}"
}

preset_apply_reality_tcp_default() {
    local _port _explicit_port=${1:-} _before=$_G_STATE _rc=0
    local -a _old_cf=("${_CFORIGIN_ISSUE[@]}") _old_vl=("${_VLQUIC_ISSUE[@]}")
    if install_plan_reset_defaults; then :; else _rc=$?; fi
    if [ -n "${_explicit_port:-}" ]; then
        if val_port "$_explicit_port" >/dev/null; then _port=$_explicit_port; else _rc=$?; fi
    else
        _port=$(reality_pick_default_tcp_port) || _rc=$?
    fi
    if [ "$_rc" != 0 ]; then
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
        return "$_rc"
    fi
    if st_set '
        .reality.enabled = true |
        .reality.network = "tcp" |
        .reality.sni = "addons.mozilla.org" |
        .ports.reality = ($p|tonumber) |
        .argo.enabled = false |
        .ff.enabled = false |
        .ff.protocol = "none" |
        .vltcp.enabled = false |
        .socks.enabled = false |
        .http.enabled = false |
        .vlquic.enabled = false |
        .cforigin.enabled = false
    ' --arg p "${_port}" ; then
        :
    else
        _rc=$?
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
        return "$_rc"
    fi
    if log_info "Reality 预设 · TCP ${_port}"; then
        return 0
    else
        _rc=$?
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
        return "$_rc"
    fi
}

install_plan_has_enabled_module() {
    local _name
    for _name in "${_PLUGIN_REGISTRY[@]}"; do
        plugin_call "${_name}" enabled >/dev/null && return 0
    done
    return 1
}

_install_plan_rows() {
    jq --arg view "$1" "$_EDGE_PROFILES"'
        . as $root | [
        (["1","argo","Argo"],["2","ff","FreeFlow"],["3","reality","Reality"],
         ["4","vltcp","VLESS-TCP"],["5","socks","SOCKS5"],["6","vlquic","XHTTP-H3"],
         ["7","cforigin","CF Origin"],["12","http","HTTP 代理"],["13","ss2022","SS2022"]) as $item |
        $item[1] as $m | $root[$m] as $v |
        select($view=="edit" or $v.enabled) |
        ["row",if $view=="edit" then $item[0] else "✓" end,$item[2],
            if $v.enabled then
                [$v.protocol // $v.network, "端口 \($root.ports[$m])",
                 (if $m=="argo" and $v.mode=="temporary" then "临时隧道" else $v.domain // $v.sni // $v.listen end),
                 (if $v.enc.enabled then "ENC" else null end),
                 (if ($m=="argo" or $m=="cforigin") then
                    ($root | edge_profiles($m) | edge_profile_text) else null end)]
                | map(select(.!=null and .!="")) | join(" · ")
            else "未启用" end]
        ]' <<< "$_G_STATE" | _workpage_ui_table
}

install_plan_render_summary() {
    if [ -n "$C_RST" ]; then clear; fi
    log_title "自定义安装计划"
    echo '  按编号配置入站，完成后选 11 预览'
    _install_plan_rows edit || return 1
    _hr
    _menu_print_action 8 "更新 UUID"
    _menu_print_action 9 "重置为初始安装计划" "${C_YLW}"
    _menu_print_action 10 "运行安装前检查"
    _menu_print_action 11 "预览并确认安装" "${C_GRN}"
    _menu_print_action 0 "取消安装并返回主菜单" "${C_PUR}"
    _hr
}

install_plan_argo_update_auth_protocol() {
    echo ""
    log_title "Argo 入站认证协议"
    printf "  ${C_GRN}1.${C_RST} VLESS ${C_YLW}[默认]${C_RST}\n"
    printf "  ${C_GRN}2.${C_RST} Trojan + WS + Argo\n"
    local _c
    prompt "请选择 (1-2，回车默认1): " _c || return 1
    case "${_c:-1}" in
        2)
            [ "$(st_get '.argo.protocol')" = "ws" ] || {
                log_error "Trojan Argo 当前仅支持 WS，请先将传输协议设为 WS"; return 1; }
            st_set '.argo.auth_protocol = "trojan"' || return 1
            argo_seed_trojan_password || return 1
            log_ok "Argo 入站认证已设置为 Trojan" ;;
        *)
            st_set '.argo.auth_protocol = "vless"' || return 1
            log_ok "Argo 入站认证已设置为 VLESS" ;;
    esac
}

install_plan_argo_update_trojan_password() {
    [ "$(st_get '.argo.auth_protocol')" = "trojan" ] || {
        log_error "当前 Argo 入站认证不是 Trojan，请先将入站认证设为 Trojan"; return 1; }
    local _cur _pw
    _cur=$(st_get '.argo.trojan_password')
    if trojan_password_is_valid "${_cur:-}"; then
        prompt_secret "Trojan 密码（回车保持当前，8-128 位 URL-safe 字符）: " _pw || return 1
    else
        prompt_secret "Trojan 密码（回车自动生成，8-128 位 URL-safe 字符）: " _pw || return 1
    fi
    if [ -z "${_pw:-}" ]; then
        trojan_password_is_valid "${_cur:-}" && { log_info "保持当前 Trojan 密码"; return 0; }
        _pw=$(crypto_gen_trojan_password) || { log_error "Trojan 密码生成失败"; return 1; }
        log_info "已生成独立 Trojan 密码"
    fi
    val_trojan_password "${_pw}" >/dev/null || return 1
    st_set '.argo.trojan_password = $p' --arg p "${_pw}" || return 1
    log_ok "Argo Trojan 密码已更新"
}

install_plan_argo_update_protocol() {
    local _old _new
    _old=$(st_get '.argo.protocol')
    _argo_read_transport "${_old}" _new || return 1
    [ "${_new}" != "${_old}" ] || return 0
    st_set '.argo.protocol = $v' --arg v "${_new}" || return 1
    log_ok "Argo 协议已设置为: ${_new}"
}

_install_plan_update_port() {
    local _module="$1" _transport="$2" _conflict="$3" _current _selected _label
    _label=$(module_label "${_module}")
    _current=$(port_of "${_module}") || return 1
    _menu_select_port "${_transport}" _selected "${_label} 端口（回车保持 ${_current}）: " \
        "${_current}" "${_conflict}" || return 1
    [ "${_selected}" != "${_current}" ] || return 0
    st_set '.ports[$id] = ($p|tonumber)' --arg id "${_module}" --arg p "${_selected}" || return 1
    log_ok "${_label} 端口已设置为: ${_selected}"
}

install_plan_argo_update_port() { _install_plan_update_port argo tcp confirm; }

install_plan_argo_update_domain() {
    local _domain _cur
    _cur=$(st_get '.argo.domain')
    prompt "Argo 域名（回车保持 ${_cur:-未配置}）: " _domain || return 1
    [ -n "${_domain:-}" ] || { log_info "保持 Argo 域名: ${_cur:-未配置}"; return 0; }
    case "${_domain}" in ''|*' '*|*'/'*|*$'	'*) log_error "域名格式不合法"; return 1;; esac
    printf '%s' "${_domain}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$'         || { log_error "域名格式不合法"; return 1; }
    st_set '.argo.domain = $d' --arg d "${_domain}" || return 1
    log_ok "Argo 域名已设置为: $(st_get '.argo.domain')"
}

install_plan_argo_update_auth() {
    local _auth _json_b64 _tid
    prompt_secret "Argo 密钥 (token 或 JSON 内容，回车保持当前): " _auth || return 1
    [ -n "${_auth:-}" ] || { log_info "保持当前 Argo 密钥/凭证"; return 0; }
    if printf '%s' "${_auth}" | grep -q "TunnelSecret"; then
        printf '%s' "${_auth}" | jq . >/dev/null 2>&1 \
            || { log_error "JSON 凭证格式不合法"; return 1; }
        _tid=$(printf '%s' "${_auth}" | jq -r 'if (.TunnelID? // "") != "" then .TunnelID elif (.AccountTag? // "") != "" then .AccountTag else empty end' 2>/dev/null)
        [ -n "${_tid:-}" ] || { log_error "无法提取 TunnelID/AccountTag"; return 1; }
        case "${_tid}" in *$'\n'*|*'"'*|*"'"*|*':'*) log_error "TunnelID 含非法字符"; return 1;; esac
        _json_b64=$(printf '%s' "${_auth}" | base64 -w0 2>/dev/null) || { log_error "JSON 凭证编码失败"; return 1; }
        st_set '.argo.token = null | .argo.cred_b64 = $c | .argo.mode = "fixed"' --arg c "${_json_b64}" || return 1
        log_ok "Argo 安装计划已切换为 JSON 凭证模式"
    elif printf '%s' "${_auth}" | grep -qE '^[A-Za-z0-9=_-]{120,250}$'; then
        st_set '.argo.token = $t | .argo.cred_b64 = null | .argo.mode = "fixed"' --arg t "${_auth}" || return 1
        log_ok "Argo 安装计划已切换为 token 模式"
    else
        log_error "密钥格式无法识别"
        return 1
    fi
}

install_plan_argo_toggle_xpad() {
    [ "$(st_get '.argo.protocol')" = "xhttp" ] || { log_warn "Argo 当前不是 XHTTP，xPadding 不适用"; return 0; }
    _set_xpad_toggle argo || return 1
    log_ok "Argo 安装计划 xPadding: $(xpad_of argo)"
}

install_plan_ff_update_mode() {
    echo ""
    log_title "FreeFlow 传输协议"
    printf "  ${C_GRN}1.${C_RST} VLESS + WS
"
    printf "  ${C_GRN}2.${C_RST} VLESS + XHTTP (auto)
"
    local _c
    prompt "请选择 (1-2，回车默认1): " _c || return 1
    case "${_c:-1}" in
        1) st_set '.ff.enabled = true | .ff.protocol = "ws"' || return 1 ;;
        2) st_set '.ff.enabled = true | .ff.protocol = "xhttp"' || return 1 ;;
        *) log_error "无效选项，请按提示输入"; return 1 ;;
    esac
    log_ok "FreeFlow 协议已设置为: $(st_get '.ff.protocol')"
}

install_plan_ff_update_port() { _install_plan_update_port ff tcp warn; }

install_plan_ff_update_path() {
    local _path _p _vp2
    _path=$(st_get '.ff.path')
    prompt "FreeFlow path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || { log_info "保持 path: ${_path}"; return 0; }
    case "${_p}" in /*) :;; *) _p="/${_p}";; esac
    if ! _vp2=$(val_path "${_p}" 2>/dev/null); then
        log_error "path 格式不合法"; return 1
    fi
    st_set '.ff.path = $p' --arg p "${_vp2}" || return 1
    log_ok "FreeFlow path 已设置为: $(st_get '.ff.path')"
}

install_plan_ff_toggle_xpad() {
    [ "$(st_get '.ff.protocol')" = "xhttp" ] || { log_warn "FreeFlow 当前不是 XHTTP，xPadding 不适用"; return 0; }
    _set_xpad_toggle ff || return 1
    log_ok "FreeFlow 安装计划 xPadding: $(xpad_of ff)"
}

install_plan_reality_update_port() { _install_plan_update_port reality tcp warn; }

install_plan_reality_update_sni() {
    local _ds _sni
    _ds=$(st_get '.reality.sni')
    if [[ $_G_STATE == *'"site_port"'* ]]; then log_info "新 SNI 必须匹配本机网站证书"
    else log_info "第三方 SNI 请勿指向本机；复用本机网站请选择工作台的“目标网站”"; fi
    prompt "Reality 伪装 SNI（回车默认 ${_ds}）: " _sni || return 1
    [ -n "${_sni:-}" ] || { log_info "保持 Reality SNI: ${_ds}"; return 0; }
    _reality_site_apply 0 "$_sni" || return 1
    log_ok "Reality SNI 已设置为: $(st_get '.reality.sni')"
}

install_plan_reality_update_transport() {
    echo ""
    printf "  ${C_GRN}1.${C_RST} TCP + XTLS-Vision ${C_YLW}[默认]${C_RST}
"
    printf "  ${C_GRN}2.${C_RST} XHTTP + Reality (auto)
"
    local _nc
    prompt "Reality 传输方式 (1-2，回车默认1): " _nc || return 1
    case "${_nc:-1}" in
        2) st_set '.reality.network = "xhttp"'; log_info "已选：XHTTP + Reality" ;;
        *) st_set '.reality.network = "tcp"';   log_info "已选：TCP + XTLS-Vision" ;;
    esac || return 1
}

install_plan_reality_toggle_xpad() {
    [ "$(st_get '.reality.network')" = "xhttp" ] || { log_warn "Reality 当前不是 XHTTP，xPadding 不适用"; return 0; }
    _set_xpad_toggle reality || return 1
    log_ok "Reality 安装计划 xPadding: $(xpad_of reality)"
}

install_plan_vltcp_update_port() { _install_plan_update_port vltcp tcp warn; }

_install_plan_update_listen() {
    local _module="$1" _current _listen _label
    _label=$(module_label "${_module}")
    _current=$(st_get '.[$id].listen' --arg id "${_module}") || return 1
    _menu_read_listen "${_label} 监听地址（回车保持 ${_current}）: " _listen || return 1
    [ -n "${_listen}" ] || return 0
    st_set '.[$id].listen = $listen' --arg id "${_module}" --arg listen "${_listen}" || return 1
    _menu_warn_http_listen "${_module}" "${_listen}"
    log_ok "${_label} 监听地址已设置为: ${_listen}"
}

install_plan_vltcp_update_listen() { _install_plan_update_listen vltcp; }

install_plan_socks_update_port() { _install_plan_update_port socks tcp warn; }

install_plan_socks_update_listen() { _install_plan_update_listen socks; }

install_plan_socks_update_user() {
    local _du _user
    _du=$(st_get '.socks.user')
    prompt "SOCKS5 用户名（回车默认 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    st_set '.socks.user = $u' --arg u "${_user}" || return 1
    log_ok "SOCKS5 用户名已设置为: $(st_get '.socks.user')"
}

install_plan_socks_update_pass() {
    local _pass
    prompt_secret "SOCKS5 密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || { log_info "保持当前 SOCKS5 密码"; return 0; }
    st_set '.socks.pass = $p' --arg p "${_pass}" || return 1
    log_ok "SOCKS5 密码已更新"
}

install_plan_http_update_port() { _install_plan_update_port http tcp warn; }

install_plan_http_update_listen() { _install_plan_update_listen http; }

install_plan_http_update_user() {
    local _du _user
    _du=$(st_get '.http.user')
    prompt "HTTP 代理用户名（回车默认 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    st_set '.http.user = $u' --arg u "${_user}" || return 1
    log_ok "HTTP 代理用户名已设置为: $(st_get '.http.user')"
}

install_plan_http_update_pass() {
    local _pass
    prompt_secret "HTTP 代理密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || { log_info "保持当前 HTTP 代理密码"; return 0; }
    st_set '.http.pass = $p' --arg p "${_pass}" || return 1
    log_ok "HTTP 代理密码已更新"
}

install_plan_cforigin_update_protocol() {
    local _proto
    _cforigin_read_transport "回车默认 WS" _proto || return 1
    _cforigin_save_transport "${_proto:-ws}" st_set || return 1
    log_ok "CF Origin 协议已设置为: $(st_get '.cforigin.protocol')"
}

install_plan_cforigin_update_domain() {
    local _domain _cur
    _cur=$(st_get '.cforigin.domain')
    prompt "CF Origin 域名（回车保持 ${_cur:-未配置}）: " _domain || return 1
    [ -n "${_domain:-}" ] || { log_info "保持 CF Origin 域名: ${_cur:-未配置}"; return 0; }
    _domain=$(val_domain "${_domain}") || return 1
    st_set '.cforigin.domain = $d' --arg d "${_domain}" || return 1
    log_ok "CF Origin 域名已设置为: $(st_get '.cforigin.domain')"
}

install_plan_cforigin_update_path() {
    local _path _p _vp
    _path=$(st_get '.cforigin.path')
    prompt "CF Origin path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || { log_info "保持 path: ${_path}"; return 0; }
    _vp=$(val_path "${_p}") || return 1
    st_set '.cforigin.path = $p' --arg p "${_vp}" || return 1
    log_ok "CF Origin path 已设置为: $(st_get '.cforigin.path')"
}

install_plan_cforigin_update_origin_port() {
    _install_plan_update_port cforigin tcp warn || return 1
    log_warn "如果 Cloudflare Origin Rule 已手动配置，请同步确认 Destination Port Override = $(port_of cforigin)"
}

install_plan_cforigin_update_listen() { _install_plan_update_listen cforigin; }

install_plan_cforigin_toggle_edge_h3() {
    [ "$(st_get '.cforigin.protocol')" = "xhttp" ] || { log_warn "CF Origin 当前不是 XHTTP，实验性客户端到 Cloudflare Edge HTTP/3 不适用"; return 0; }
    [ "$(st_get '.cforigin.edge_h3')" = "true" ]         && st_set '.cforigin.edge_h3 = false'         || st_set '.cforigin.edge_h3 = true' || return 1
    log_ok "实验性客户端到 Cloudflare Edge HTTP/3 已$( [ "$(st_get '.cforigin.edge_h3')" = "true" ] && printf '开启' || printf '关闭' )"
}

install_plan_cforigin_update_cert() {
    cforigin_config_cert || return 1
    log_ok "CF Origin 域名/证书计划已更新"
}

install_plan_vlquic_update_port() { _install_plan_update_port vlquic udp warn; }

install_plan_vlquic_update_listen() { _install_plan_update_listen vlquic; }

install_plan_vlquic_update_cert() {
    vlquic_config_cert || return 1
    log_ok "VLESS-XHTTP-H3 域名/证书配置已写入安装计划"
}

install_plan_ss2022_toggle() {
    if [ "$(st_get '.ss2022.enabled')" = "true" ]; then
        _ss2022_disable_state || return 1
        log_ok "Shadowsocks 2022 已禁用"
    else
        _module_ss2022_enable_prepare || return 1
        log_ok "Shadowsocks 2022 已启用"
    fi
}

install_plan_ss2022_update_port() { _install_plan_update_port ss2022 both warn; }

install_plan_ss2022_update_listen() { _install_plan_update_listen ss2022; }

install_plan_ss2022_update_method() {
    _ss2022_select_method install
}

install_plan_ss2022_regenerate_keys() {
    _ss2022_update_credentials install "$@" || return 1
    log_ok "安装计划 SS2022 密钥已重新生成"
}

install_plan_configure_uuid() {
    local _v
    prompt "新 UUID（回车自动生成）: " _v || return 1
    if [ -z "${_v:-}" ]; then
        _v=$(crypto_gen_uuid) || { log_error "UUID 生成失败"; return 1; }
        log_info "已生成 UUID"
    fi
    val_uuid "${_v}" >/dev/null || return 1
    st_set '.uuid = $u' --arg u "${_v}" || return 1
    log_ok "安装计划 UUID 已更新"
}

install_plan_validate() {
    local _enabled
    _enabled=$(st_get '[to_entries[] | select(.value|type=="object") |
        select((.value.enabled|tostring)=="true") | .key | select(test("^[a-z0-9_]+$"))] | join(" ")') || return 1
    install_plan_has_enabled_module || { log_error "安装计划无效：至少启用一个入站模块"; return 1; }

    if [[ " $_enabled " == *" argo "* ]]; then
        if ! _argo_temporary; then
            local _argo_domain
            _argo_domain=$(st_get '.argo.domain') || return 1
            val_domain "${_argo_domain}" >/dev/null || {
                log_error "Argo 域名未配置或格式不合法"; return 1;
            }
            val_argo_auth_state || return 1
        fi
        local _argo_auth
        _argo_auth=$(st_get '.argo.auth_protocol') || return 1
        case "${_argo_auth}" in
            vless) : ;;
            trojan)
                [ "$(st_get '.argo.protocol')" = "ws" ] || {
                    log_error "Trojan Argo 当前仅支持 WS 传输"; return 1; }
                local _trojan_password
                _trojan_password=$(st_get '.argo.trojan_password') || return 1
                [ -n "${_trojan_password:-}" ] || _trojan_password=$(st_get '.uuid') || return 1
                val_trojan_password "${_trojan_password}" >/dev/null || return 1 ;;
            *) log_error "Argo 入站认证协议非法"; return 1 ;;
        esac
        case "$(st_get '.argo.protocol')" in ws|xhttp) : ;; *) log_error "Argo 协议非法"; return 1 ;; esac
        val_port "$(port_of argo)" >/dev/null || return 1
    fi

    if [[ " $_enabled " == *" ff "* ]]; then
        case "$(st_get '.ff.protocol')" in ws|xhttp) : ;; *) log_error "FreeFlow 协议非法"; return 1 ;; esac
        val_port "$(port_of ff)" >/dev/null || return 1
        val_path "$(st_get '.ff.path')" >/dev/null || return 1
    fi

    if [[ " $_enabled " == *" reality "* ]]; then
        case "$(st_get '.reality.network')" in tcp|xhttp) : ;; *) log_error "Reality 传输方式非法"; return 1 ;; esac
        val_port "$(port_of reality)" >/dev/null || return 1
        val_domain "$(st_get '.reality.sni')" >/dev/null || return 1
        _reality_site_check || return 1
    fi

    if [[ " $_enabled " == *" vltcp "* ]]; then
        val_port "$(port_of vltcp)" >/dev/null || return 1
        val_listen_addr "$(st_get '.vltcp.listen')" >/dev/null || return 1
    fi

    if [[ " $_enabled " == *" socks "* ]]; then
        val_port "$(port_of socks)" >/dev/null || return 1
        val_listen_addr "$(st_get '.socks.listen')" >/dev/null || return 1
        [ -n "$(st_get '.socks.user')" ] || { log_error "SOCKS5 用户名不能为空"; return 1; }
    fi

    if [[ " $_enabled " == *" ss2022 "* ]]; then
        val_port "$(port_of ss2022)" >/dev/null || return 1
        val_listen_addr "$(st_get '.ss2022.listen')" >/dev/null || return 1
        _ss2022_validate_credentials "$(st_get '.ss2022.method')" "$(st_get '.ss2022.key_mode')" \
            "$(st_get '.ss2022.server_key')" "$(st_get '.ss2022.user_key')" || return 1
    fi

    if [[ " $_enabled " == *" http "* ]]; then
        val_port "$(port_of http)" >/dev/null || return 1
        val_listen_addr "$(st_get '.http.listen')" >/dev/null || return 1
        [ -n "$(st_get '.http.user')" ] || { log_error "HTTP 代理用户名不能为空"; return 1; }
        [ -n "$(st_get '.http.pass')" ] || { log_error "HTTP 代理密码不能为空"; return 1; }
    fi

    if [[ " $_enabled " == *" vlquic "* ]]; then
        val_port "$(port_of vlquic)" >/dev/null || return 1
        val_listen_addr "$(st_get '.vlquic.listen')" >/dev/null || return 1
        _vlquic_check_ready plan || return 1
    fi

    if [[ " $_enabled " == *" cforigin "* ]]; then
        _cforigin_check_ready plan || return 1
    fi

    if is_standalone && [ -n "${SERVER_PORT:-}" ]; then
        local _rules _rule
        _rules=$(fw_desired_rules preview) || return 1
        while IFS= read -r _rule; do
            _port_check_reserved "${_rule%/*}" || return 1
        done <<< "$_rules"
    fi
    log_ok "安装计划校验通过"
}

_install_issue_certs_and_start() {
    local _origin _quic
    _origin=$(st_get '.cforigin.enabled') || return 1
    _quic=$(st_get '.vlquic.enabled') || return 1
    if [ "$_origin" = true ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        "${_CFORIGIN_ISSUE[@]}" || return 1
    fi
    if [ "$_quic" = true ]; then
        _vlquic_apply_cert || return 1
    fi
    # H3 签发可能替换共用的 PEM，最后再检查 CF Origin。
    if [ "$_origin" = true ]; then
        _cforigin_check_ready || return 1
    fi
    module_xray_install_core
}

install_wizard_render() {
    log_title 'Xray-2go · 首次部署'
    _menu_print_action 1 '快速部署 Reality（VLESS TCP）'
    _menu_print_action 2 'VLESS Encryption（TCP + Vision）'
    _menu_print_action 3 'CDN 回源（WS / XHTTP + 加密）'
    _menu_print_action 4 '快速部署 Argo（临时 / 固定）'
    _menu_print_action 5 '自定义部署'
    _menu_print_action 0 '退出'
}
install_wizard_confirm() {
    local _preview_stamp='' _preview_rules=''
    local _c
    if [ -n "$C_RST" ]; then clear; fi; echo ""
    log_title "══ 确认部署 ══"
    _install_plan_rows confirm || { log_error '安装预览显示失败，已停止部署'; return 1; }
    if [ "$(st_get '.cforigin.enabled')" = true ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        printf '  CF-Origin 证书将在确认部署后签发。\n'
    fi
    if [ "$(st_get '.vlquic.enabled')" = true ] && [ "${#_VLQUIC_ISSUE[@]}" -gt 0 ]; then
        printf '  XHTTP-H3 证书将在确认部署后签发。\n'
    fi
    _hr
    printf "  ${C_YLW}安装前会再次执行完整校验；确认后才开始安装。${C_RST}\n"
    _install_check_port_conflicts preview || return 1
    prompt "确认开始部署？(y/N): " _c || return 1
    case "${_c:-}" in
        y|Y|yes|YES) install_execute_current_plan menu ;;
        *) log_info "已取消本次部署"; return 2 ;;
    esac
}

install_wizard_require_argo_domain() {
    local _domain
    while true; do
        _domain=$(st_get '.argo.domain')
        [ -n "${_domain}" ] && [ "${_domain}" != "null" ] && return 0
        install_plan_argo_update_domain || return 1
        _domain=$(st_get '.argo.domain')
        [ -n "${_domain}" ] && [ "${_domain}" != "null" ] && return 0
        log_error "Argo 域名是必填项，请重新输入"
    done
}

install_wizard_require_argo_auth() {
    local _token _cred
    while true; do
        _token=$(st_get '.argo.token')
        _cred=$(st_get '.argo.cred_b64')
        { [ -n "${_token}" ] && [ "${_token}" != "null" ]; } || { [ -n "${_cred}" ] && [ "${_cred}" != "null" ]; } && return 0
        install_plan_argo_update_auth || return 1
        _token=$(st_get '.argo.token')
        _cred=$(st_get '.argo.cred_b64')
        { [ -n "${_token}" ] && [ "${_token}" != "null" ]; } || { [ -n "${_cred}" ] && [ "${_cred}" != "null" ]; } && return 0
        log_error "Argo 凭证是必填项，请重新输入"
    done
}

_quick_deploy() {
    local _id=$1 _before=$_G_STATE _rc=0 _path _port=443
    local -a _old_cf=("${_CFORIGIN_ISSUE[@]}") _old_vl=("${_VLQUIC_ISSUE[@]}")
    if is_standalone && [ -n "${SERVER_PORT:-}" ] && [ "$_id" != argo ]; then
        prompt "平台分配给 $(module_label "$_id") 的 TCP 端口（不要填写 SSH 端口）: " _port || return 1
        val_port "$_port" >/dev/null && _port_check_reserved "$_port" || return 1
        _port_mgr_probe tcp "$_port" || _rc=$?
        [ "$_rc" = 1 ] || return 1
        _rc=0
    elif [ "$_id" = cforigin ]; then _port=80; fi
    if [ "$_id" = reality ]; then
        if is_standalone && [ -n "${SERVER_PORT:-}" ]; then
            preset_apply_reality_tcp_default "$_port" || return 1
        else
            preset_apply_reality_tcp_default || return 1
        fi
    else
        _path=$(_crypto_random_hex 12) || return 1
        install_plan_reset_defaults || _rc=$?
        if [ "$_rc" -eq 0 ]; then
            st_set '.[$m].enabled=true |
                .[$m].enc=(if $m=="argo" or $m=="cforigin" then
                    {enabled:true,auth:"x25519",mode:"random",vision:false} else {enabled:true} end) |
                if $m=="argo" then
                    .argo.mode="temporary"|.argo.path=$p|.argo.edge_tls=true|.argo.edge_dual=true|
                    .argo.http_port=80|.argo.https_port=443|.cfip=null
                else .ports[$m]=($port|tonumber) |
                    if $m=="cforigin" then
                        .cforigin += {origin_tls:false,edge_tls:false,edge_dual:true,http_port:80,https_port:443,edge_port:80,path:$p}
                    else . end end' --arg m "$_id" --arg p "/$_path" --arg port "$_port" || _rc=$?
        fi
    fi
    if [ "$_rc" -eq 0 ]; then
        _workpage "$_id" quick || _rc=$?
    fi
    if [ "$_rc" != 0 ]; then
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
    fi
    return "$_rc"
}

install_wizard_menu() {
    local _c _menu_redraw _result _MENU_ACTION_PAUSES=1 _custom_started=0 _initial=$_G_STATE
    while true; do
        install_wizard_render
        _menu_redraw=0
        _result=0
        prompt "请选择部署方案 (0-5，回车选 1): " _c || { _menu_return_to_parent; return 0; }
        case "${_c:-1}" in
            1) _quick_deploy reality || _result=$? ;;
            2) _quick_deploy vltcp || _result=$? ;;
            3) _quick_deploy cforigin || _result=$? ;;
            4) _quick_deploy argo || _result=$? ;;
            5) if [ "$_custom_started" = 0 ]; then
                   install_plan_reset_defaults || return 1
                   _custom_started=1
               fi
               install_plan_menu || _result=$?
               [ "${_menu_redraw}" -eq 0 ] || continue ;;
            0) if [ "$_custom_started" = 1 ] && [ "$_G_STATE" != "$_initial" ]; then
                   prompt '放弃自定义安装计划？(y/N): ' _c || { log_warn '输入已结束，安装计划未保存'; return 0; }
                   [[ $_c = [yY] ]] || continue
                   _G_STATE=$_initial
                   _CFORIGIN_ISSUE=()
                   _VLQUIC_ISSUE=()
               fi
               return 0 ;;
            *) log_error "无效选项，请输入 0-5"; continue ;;
        esac
        if [ "${_result}" -ne 2 ]; then _pause; fi
        [ "${_result}" -ne 0 ] || return 0
    done
}

install_plan_menu() {
    local _result
    while true; do
        install_plan_render_summary || { log_error '安装计划显示失败，已停止编辑'; return 1; }
        local _c
        prompt "请选择操作 (0-13): " _c || { _menu_return_to_parent; return 0; }
        _result=0
        case "${_c:-}" in
            1) _workpage argo install || return 1; continue ;;
            2) _workpage ff install || return 1; continue ;;
            3) _workpage reality install || return 1; continue ;;
            4) _workpage vltcp install || return 1; continue ;;
            5) _workpage socks install || return 1; continue ;;
            6) _workpage vlquic install || return 1; continue ;;
            7) _workpage cforigin install || return 1; continue ;;
            8) install_plan_configure_uuid || true ;;
            9) if install_plan_reset_defaults; then log_info "安装计划已重置为初始状态"
               else log_error "重置失败，已保留安装计划"; fi ;;
            10) install_plan_validate || true ;;
            11) install_wizard_confirm && return 0
                _result=$? ;;
            12) _workpage http install || return 1; continue ;;
            13) _workpage ss2022 install || return 1; continue ;;
            0) _menu_return_to_parent; return 0 ;;
            *) log_error "无效选项，请输入 0-13" ;;
        esac
        if [ "${_result}" -ne 2 ]; then _pause; fi
    done
}

module_xray_install() {
    _require_first_deploy || return 1
    install_wizard_menu
}

install_execute_current_plan() {
    local _completion="${1:-cli}" _result _install_rc=0
    local _install_transaction=1 _install_hosts_pending=0
    command -v flock >/dev/null 2>&1 || { log_error "首次部署需要 flock，以保护并发操作"; return 1; }
    install_plan_validate || return 1
    local -a _cert_artifacts=()
    local _origin_enabled
    _origin_enabled=$(st_get '.cforigin.enabled') || return 1
    if [ "${_origin_enabled}" = true ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        local _domain="${_CFORIGIN_ISSUE[2]}"
        _cert_artifacts=("${_CERT_DIR}/${_domain}/fullchain.pem" "${_CERT_DIR}/${_domain}/privkey.pem")
    fi
    if _transaction_run "部署 Xray-2go" _install_issue_certs_and_start; then
        _CFORIGIN_ISSUE=()
        _VLQUIC_ISSUE=()
    else
        _install_rc=$?
    fi
    if [ "${_install_rc}" -ne 0 ]; then
        log_error "安装失败"
        return 1
    fi

    log_ok "══ 安装完成，服务已启动 ══"
    if is_standalone; then log_info "沙盒重启后请重新运行脚本，从维护菜单启动服务。"; fi
    if [ "$_completion" = menu ]; then
        log_info '在首页选择「查看节点」获取客户端配置。'
        cforigin_print_cloudflare_hint
        return 0
    fi
    if config_print_nodes; then
        log_info "复制上方对应节点的链接，在支持该协议及传输方式的客户端中选择从剪贴板导入。"
    else
        log_warn "暂未导出分享链接，请通过主菜单 1 重试，或按模块的连接参数手动配置客户端。"
    fi
    cforigin_print_cloudflare_hint
    log_info "请在自己的设备上启用该节点并访问一个网页，验证从客户端到服务器的连接。"
    if [ "$_completion" = interactive ]; then
        if prompt "已在客户端成功访问网页？(y/N): " _result && [[ "${_result:-}" == [yY] ]]; then
            log_ok "客户端连接已由你确认"
            return 0
        fi
    fi
    log_info "客户端连接待确认，可在主菜单 1 重新查看节点和连接提示。"
}

