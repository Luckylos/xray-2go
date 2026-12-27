# Argo tunnel integration
# ==============================================================================
# 核心设计：
#   - token/remote-managed tunnel：官方命令 cloudflared tunnel run（TUNNEL_TOKEN 环境变量）
#     token 仅存入 0600 env 文件；ingress 由 Cloudflare Zero Trust 远端配置管理。
#   - credentials/local-managed tunnel：官方命令 cloudflared tunnel --config tunnel.yml run
#     tunnel.yml 包含 tunnel ID、credentials-file 与本地 ingress。

# 生成 tunnel.yml（cred 模式：含 credentials-file）
_argo_gen_yml_cred() {
    local _domain="$1" _tid="$2" _cred="$3"
    # 校验所有字段，防止 YAML 注入
    local _port; _port=$(val_port "$(port_of argo)") || return 1
    val_domain "${_domain}" >/dev/null || return 1
    # tid 只允许 hex UUID 或 AccountTag（字母数字连字符）
    printf '%s' "${_tid}" | grep -qE '^[a-zA-Z0-9_-]{8,}$'         || { log_error "TunnelID 格式非法"; return 1; }
    local _new
    _new=$(printf 'tunnel: %s
credentials-file: %s

ingress:
  - hostname: %s
    service: http://localhost:%s
    originRequest:
      connectTimeout: 30s
      noTLSVerify: true
  - service: http_status:404
'         "${_tid}" "${_cred}" "${_domain}" "${_port}")
    local _cur; _cur=$(cat "${WORK_DIR}/tunnel.yml" 2>/dev/null || true)
    [ "${_cur}" = "${_new}" ] && return 0
    atomic_write_secret "${WORK_DIR}/tunnel.yml" "${_new}"         || { log_error "tunnel.yml 写入失败"; return 1; }
    log_ok "tunnel.yml 已更新 [cred] (${_domain} → localhost:${_port})"
}

# token 模式：不生成 tunnel.yml；采用 Cloudflare 官方 remote-managed tunnel token 运行方式。
# 本地脚本只能保存 token 和域名状态；ingress 应在 Cloudflare Zero Trust 远端配置为 http://localhost:<argo-port>。
_argo_gen_yml_token() {
    local _domain="$1" _token="$2"
    # token/remote-managed tunnel：不把 token 写入 tunnel.yml；token 仅写入 0600 env file。
    # 注意：cloudflared token 模式的 ingress 通常由 Cloudflare 远端配置管理；本地无法可靠覆盖 ingress。
    local _port; _port=$(val_port "$(port_of argo)") || return 1
    val_domain "${_domain}" >/dev/null || return 1
    printf '%s' "${_token}" | grep -qE '^[A-Za-z0-9=_-]{20,}$'         || { log_error "token 格式非法"; return 1; }
    rm -f -- "${WORK_DIR}/tunnel.yml" || return 1
    log_ok "token 模式已配置：token 保存于 ${_ARGO_ENV_FILE}；请在 Cloudflare Zero Trust 远端将 Public Hostname 服务指向 http://localhost:${_port}"
}

_argo_publish_local_origin() {
    local _domain=$1 _cred=$2 _tid
    jq . < "${_cred}" >/dev/null 2>&1 || { log_error "tunnel.json 格式不合法"; return 1; }
    _tid=$(jq -r 'if (.TunnelID? // "") != "" then .TunnelID elif (.AccountTag? // "") != "" then .AccountTag else empty end' "${_cred}" 2>/dev/null)
    [ -n "${_tid:-}" ] || { log_error "tunnel.json 缺少 TunnelID/AccountTag"; return 1; }
    case "${_tid}" in *$'\n'*|*'"'*|*"'"*|*':'*) log_error "TunnelID 含非法字符"; return 1;; esac
    _argo_gen_yml_cred "${_domain}" "${_tid}" "${_cred}" || return 1
}

_argo_prepare_fixed_tunnel_from_state() {
    if _argo_temporary; then _argo_quick_log_safe; return; fi
    local _domain _token _cred _cred_b64
    _domain=$(st_get '.argo.domain')
    case "${_domain:-}" in ''|null|*' '*|*'/'*|*$'\t'*)
        log_error "Argo 域名未配置或格式不合法"
        return 1 ;;
    esac
    printf '%s' "${_domain}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$' \
        || { log_error "Argo 域名格式不合法"; return 1; }

    _cred="${WORK_DIR}/tunnel.json"
    _cred_b64=$(st_get '.argo.cred_b64')
    if [ -n "${_cred_b64:-}" ] && [ "${_cred_b64}" != "null" ]; then
        printf '%s' "${_cred_b64}" | base64 -d > "${_cred}" 2>/dev/null \
            || { log_error "Argo JSON 凭证解码失败"; return 1; }
        chmod 600 "${_cred}" 2>/dev/null || true
    else
        _token=$(st_get '.argo.token')
        if [ -n "${_token}" ]; then
            val_argo_token "${_token}" >/dev/null || return 1
            _argo_gen_yml_token "${_domain}" "${_token}" || return 1
            rm -f -- "${_cred}" || return 1
            st_set '.argo.mode = "fixed"'
            return $?
        fi
    fi

    if [ -f "${_cred}" ]; then
        _argo_publish_local_origin "$_domain" "$_cred" || return 1
        st_set '.argo.token = null | .argo.mode = "fixed"' || return 1
    else
        log_error "Argo token 或 JSON 凭证缺失"
        return 1
    fi
}

argo_apply_fixed_tunnel_from_state() {
    _argo_prepare_fixed_tunnel_from_state || return 1
    svc_apply_tunnel || return 1
    svc_reload_daemon || return 1
    is_standalone || svc_exec_mut enable "${_SVC_TUNNEL}" || {
        log_error "Argo 服务启用失败"
        return 1
    }
    if [ "${1:-}" != credentials ]; then config_apply || return 1; fi
    _argo_activate_tunnel restart || return 1
    if [ "${1:-}" = credentials ]; then
        st_persist || return 1
    else
        _commit_state_and_firewall || return 1
    fi
    log_ok "隧道本地配置已同步"
}

_module_argo_update_domain_impl() {
    local _domain _old_domain _old_domain_json
    [ "$(st_get '.argo.enabled')" = "true" ] || { log_warn "请先启用 Argo"; return 1; }
    _old_domain=$(st_get '.argo.domain')
    _old_domain_json=$(printf '%s' "${_G_STATE}" | jq -c '.argo.domain' 2>/dev/null) \
        || { log_error "无法读取当前 Argo 域名"; return 1; }
    prompt "Argo 域名（回车保持 ${_old_domain}）: " _domain || return 1
    [ -n "${_domain:-}" ] || return 0
    case "${_domain}" in ''|*' '*|*'/'*|*$'\t'*) log_error "域名格式不合法"; return 1;; esac
    printf '%s' "${_domain}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$' \
        || { log_error "域名格式不合法"; return 1; }
    st_set '.argo.domain = $d' --arg d "${_domain}" || return 1
    argo_apply_fixed_tunnel_from_state || {
        st_set '.argo.domain = $d' --argjson d "${_old_domain_json}" || true
        log_error "固定隧道同步失败，已回滚 Argo 域名为 ${_old_domain}"
        return 1
    }
    config_print_nodes argo || true
}

_module_argo_update_auth_impl() {
    _argo_update_credential install_plan_argo_update_auth
}

module_argo_update_action() {
    local _argo_update_changed=1
    case "${1:-}" in
        protocol|auth_protocol|trojan_password|domain|auth)
            _transaction_run "更新 Argo" "_module_argo_update_$1"_impl || return 1
            [ "${_argo_update_changed}" -eq 0 ] || argo_check_health || true ;;
        *)
            log_error "未知 Argo 字段动作: ${1:-}"
            return 1
            ;;
    esac
}

module_argo_update_protocol() {
    module_argo_update_action protocol
}

module_argo_update_auth_protocol() {
    module_argo_update_action auth_protocol
}

module_argo_update_trojan_password() {
    module_argo_update_action trojan_password
}

module_argo_update_domain() {
    module_argo_update_action domain
}

module_argo_update_auth() {
    module_argo_update_action auth
}

argo_check_health() {
    local _domain _code
    _domain=$(_argo_domain) || return 1
    [ -n "${_domain:-}" ] && [ "${_domain}" != null ] || return 0
    log_step "Argo 域名探测（最长 15 秒）..."
    _code=$(curl -q -sS --max-time 15 --connect-timeout 5 \
        -o /dev/null -w '%{http_code}' "https://${_domain}/" 2>/dev/null) || true
    case "${_code}" in
        5??) log_warn "Argo 域名返回 HTTP ${_code}，请检查 Cloudflare 和 Tunnel 回源"; return 1 ;;
        [234]??) log_info "Argo 域名返回 HTTP ${_code}，请通过客户端确认节点连通" ;;
        *) log_warn "Argo 域名探测未收到 HTTP 响应"; return 1 ;;
    esac
}

module_argo_update_port() {
    local _port
    _menu_select_port tcp _port || return 1
    _transaction_run "更新 Argo 回源端口" _module_argo_update_port_inner "${_port}" || return 1
    log_ok "Argo 回源端口已更新: ${_port}"
    config_print_nodes argo || true
}

_module_argo_update_port_inner() {
    st_set '.ports.argo = ($port|tonumber)' --arg port "$1" || return 1
    argo_apply_fixed_tunnel_from_state
}

# ==============================================================================

_argo_check_xhttp_auth() {
    local _auth
    _auth=$(st_get '.argo.auth_protocol') || return 1
    if [ "$_auth" = trojan ]; then
        log_error "当前入站认证为 Trojan，仅支持 WS；请先将入站认证改回 VLESS"
        return 1
    fi
}

_argo_read_transport() {
    local _current="$1" _output="$2" _option _transport
    echo ""
    printf "  ${C_GRN}1.${C_RST} WS
"
    printf "  ${C_GRN}2.${C_RST} XHTTP
"
    prompt "协议 (回车维持 ${_current}): " _option || return 1
    case "${_option:-}" in
        '') _transport="${_current}" ;;
        1) _transport=ws ;;
        2)
            _argo_check_xhttp_auth || return 1
            _transport=xhttp ;;
        *) log_error "无效选项，请按提示输入"; return 1 ;;
    esac
    printf -v "${_output}" '%s' "${_transport}"
}

_module_argo_update_protocol_impl() {
    local _old _new
    [ "$(st_get '.argo.enabled')" = true ] || { log_warn "请先选项 1 启用 Argo"; return 1; }
    _old=$(st_get '.argo.protocol')
    _argo_read_transport "${_old}" _new || return 1
    if [ "${_new}" = "${_old}" ]; then
        _argo_update_changed=0
        return 0
    fi
    st_set '.argo.protocol = $v' --arg v "${_new}" || return 1
    argo_apply_fixed_tunnel_from_state || return 1
    config_print_nodes argo || true
}

_module_argo_update_auth_protocol_impl() {
    _argo_update_credential install_plan_argo_update_auth_protocol
}

_argo_update_credential() {
    local _before="${_G_STATE}"
    [ "$(st_get '.argo.enabled')" = true ] || { log_warn "请先启用 Argo"; return 1; }
    "$@" || return 1
    if [ "${_G_STATE}" = "${_before}" ]; then
        _argo_update_changed=0
        return 0
    fi
    argo_apply_fixed_tunnel_from_state || return 1
    config_print_nodes argo || true
}

_module_argo_update_trojan_password_impl() {
    _argo_update_credential install_plan_argo_update_trojan_password
}

_argo_version() {
    [ -f "$1" ] && [ -x "$1" ] || return 1
    local _banner
    _banner=$("$1" --version 2>/dev/null) || return 1
    [[ $_banner =~ ^cloudflared[[:blank:]]+version[[:blank:]]+v?([0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

_argo_sync_apply() {
    local _src _temp _version
    if [ "${1:-}" = official ]; then
        platform_detect_arch || return 1
        _src=""
    else
        _src=$(type -P cloudflared) && _version=$(_argo_version "$_src") || return 1
    fi
    [ "$_TXN_PRE_TUNNEL_ACTIVE" != 2 ] && [ ! -L "$ARGO_BIN" ] || return 1
    if [ "$_TXN_PRE_TUNNEL_ACTIVE" = 1 ]; then _uninstall_service_is_managed "$_SVC_TUNNEL" || return 1; fi
    if [ -z "$_src" ]; then
        local _rc=0
        _alpine_download_cloudflared update || _rc=$?
        [ "$_rc" != 3 ] || return 0
        [ "$_rc" = 0 ] || return 1
    else
        if [ -x "$ARGO_BIN" ] && cmp -s "$_src" "$ARGO_BIN"; then return 0; fi
        _transaction_snapshot_argo_binary || return 1
        _temp=$(mktemp "$WORK_DIR/.argo.XXXXXX") || return 1
        cp -- "$_src" "$_temp" && chmod 755 "$_temp" && cmp -s "$_src" "$_temp" &&
            [ "$(_argo_version "$_temp")" = "$_version" ] && mv -fT -- "$_temp" "$ARGO_BIN" || {
            rm -f -- "$_temp"; return 1
        }
    fi
    if [ "$_TXN_PRE_TUNNEL_ACTIVE" = 1 ]; then _argo_activate_tunnel restart; fi
}

