# Protocol and module operation preparation
# ==============================================================================
_module_disable_commit_inner() {
    local _name="$1"
    _commit_inner || return 1
    log_info "${_name} 防火墙端口已从托管规则中删除"
}
_module_disable_commit() { _transaction_run "模块禁用提交" _module_disable_commit_inner "$@"; }

_module_enable_commit_inner() {
    local _id="$1"
    _commit_inner || return 1
    log_ok "$(module_label "${_id}") 已启用"
    config_print_nodes "${_id}" || true
}
_module_enable_commit() { _transaction_run "模块启用提交" _module_enable_commit_inner "$@"; }

_module_save_fields() {
    _transaction_run "更新模块配置" _module_save_fields_inner "$@"
}

_module_save_fields_inner() {
    local _id="$1" _enabled
    shift
    st_set "$@" || return 1
    _enabled=$(st_get '.[$id].enabled' --arg id "$_id") || return 1
    if [ "$_enabled" = true ]; then
        _commit_inner
    else
        st_persist || { log_error "state.json 写入失败"; return 1; }
    fi
}

# State mutations must happen inside the transaction callback so the snapshot
# captures the pre-change state, not the already-mutated in-memory document.
_module_update_state_transaction() {
    local _label="${1}"
    shift
    _transaction_run "${_label}" "${@}"
}

_module_update_listen_transaction_inner() {
    local _proto="$1" _listen="$2"
    _module_save_fields_inner "${_proto}" '.[$inbound_id].listen = $listen' \
        --arg inbound_id "${_proto}" --arg listen "${_listen}"
}

_module_update_listen_transaction() {
    _module_update_state_transaction "监听地址更新" _module_update_listen_transaction_inner "${@}"
}


_module_enable_transaction_inner() {
    local _id="$1" _before="${_G_STATE}"
    shift
    "$@" || {
        _G_STATE="${_before}"
        return 1
    }
    if ! _module_enable_commit "${_id}"; then
        _G_STATE="${_before}"
        return 1
    fi
}
_module_enable_transaction() {
    _transaction_run "模块启用" _module_enable_transaction_inner "$@"
}

_module_disable_transaction_inner() {
    local _module_name="$1" _before="${_G_STATE}"
    shift
    "$@" || {
        _G_STATE="${_before}"
        return 1
    }
    if ! _module_disable_commit "${_module_name}"; then
        _G_STATE="${_before}"
        return 1
    fi
}
_module_disable_transaction() {
    _transaction_run "模块禁用" _module_disable_transaction_inner "$@"
}

_module_enable_with_state() {
    local _jq_expr="$1" _id="$2"
    _module_enable_transaction "${_id}" st_set "${_jq_expr}"
}

_module_ff_enable_prepare() {
    local _proto
    _proto=$(st_get '.ff.protocol')
    [ -n "${_proto:-}" ] && [ "${_proto}" != "none" ] \
        || st_set '.ff.protocol = "ws"' || return 1
    st_set '.ff.enabled = true'
}

_module_reality_enable_prepare() {
    _reality_site_check || return 1
    local _pvk
    _pvk=$(st_get '.reality.pvk')
    if [ -z "${_pvk:-}" ] || [ "${_pvk}" = "null" ]; then
        log_step "生成 x25519 密钥对..."
        crypto_gen_reality_keypair || return 1
        local _sid
        _sid=$(crypto_gen_reality_sid) || return 1
        st_set '.reality.sid = $s' --arg s "$_sid" || return 1
    fi
    local _split_was_active=0
    if _argo_xhttp_split_active; then _split_was_active=1; fi
    st_set '.reality.enabled = true' || return 1
    if [ "${_split_was_active}" -eq 0 ] && _argo_xhttp_split_active; then
        _argo_xhttp_check_split_port "$(st_get '.argo.xhttp.split.port')" '' || return 1
    fi
}

_ss2022_validate_key_mode() {
    case "$2:$1" in
        single:*|dual:2022-blake3-aes-128-gcm|dual:2022-blake3-aes-256-gcm) return 0 ;;
        *) log_error "SS2022 加密方法不支持所选密钥模式"; return 1 ;;
    esac
}

_ss2022_validate_credentials() {
    local _method="$1" _key_mode="$2" _server="$3" _user="$4"
    _ss2022_validate_key_mode "$_method" "$_key_mode" || return 1
    val_ss2022_key "$_method" "$_server" >/dev/null || return 1
    if [ "$_key_mode" = dual ]; then
        val_ss2022_key "$_method" "$_user" >/dev/null || return 1
    fi
}

_ss2022_prepare_credentials() {
    local _method="$1" _key_mode="$2" _server="${3:-}" _user="${4:-}"
    val_ss2022_method "$_method" >/dev/null || return 1
    _ss2022_validate_key_mode "$_method" "$_key_mode" || return 1
    if ! val_ss2022_key "$_method" "$_server" >/dev/null 2>&1; then
        _server=$(crypto_gen_ss2022_key "$_method") || return 1
    fi
    if [ "$_key_mode" = single ]; then
        _user=""
    elif ! val_ss2022_key "$_method" "$_user" >/dev/null 2>&1; then
        _user=$(crypto_gen_ss2022_key "$_method") || return 1
    fi
    jq -nc --arg m "$_method" --arg k "$_key_mode" --rawfile s <(printf '%s' "$_server") --rawfile u <(printf '%s' "$_user") \
        '{method:$m, key_mode:$k, server_key:$s, user_key:$u}'
}

_module_ss2022_enable_prepare() {
    local _credentials
    _credentials=$(_ss2022_prepare_credentials "$(st_get '.ss2022.method')" "$(st_get '.ss2022.key_mode')" \
        "$(st_get '.ss2022.server_key')" "$(st_get '.ss2022.user_key')") || return 1
    st_set '.ss2022 += ($credentials + {enabled:true})' --argjson credentials "$_credentials"
}

_ss2022_disable_state() {
    st_set '.ss2022.enabled = false'
}

_ss2022_select_method() {
    local _context="$1" _choice _method _key_mode=single
    echo ""
    printf "  1. 2022-blake3-aes-256-gcm [单密钥，默认]\n"
    printf "  2. 2022-blake3-aes-128-gcm [单密钥]\n"
    printf "  3. 2022-blake3-chacha20-poly1305 [单密钥]\n"
    printf "  4. 2022-blake3-aes-256-gcm [双密钥]\n"
    printf "  5. 2022-blake3-aes-128-gcm [双密钥]\n"
    prompt "加密方法与密钥模式（回车保持当前设置）: " _choice || return 1
    case "$_choice" in
        "") return 0 ;;
        1) _method="2022-blake3-aes-256-gcm" ;;
        2) _method="2022-blake3-aes-128-gcm" ;;
        3) _method="2022-blake3-chacha20-poly1305" ;;
        4) _method="2022-blake3-aes-256-gcm"; _key_mode=dual ;;
        5) _method="2022-blake3-aes-128-gcm"; _key_mode=dual ;;
        *) log_error "无效的 SS2022 加密选项"; return 1 ;;
    esac
    if [ "$_context" = runtime ]; then
        _module_ss2022_apply_credentials "$_method" "$_key_mode"
    else
        install_plan_ss2022_regenerate_keys "$_method" "$_key_mode"
    fi
}

_ss2022_update_credentials() {
    local _context="$1" _credentials
    shift
    if [ "$#" -eq 0 ]; then
        set -- "$(st_get '.ss2022.method')" "$(st_get '.ss2022.key_mode')"
    fi
    _credentials=$(_ss2022_prepare_credentials "$@") || return 1
    if [ "$_context" = runtime ]; then
        _module_save_fields_inner ss2022 '.ss2022 += $credentials' --argjson credentials "$_credentials"
    else
        st_set '.ss2022 += $credentials' --argjson credentials "$_credentials"
    fi
}

_module_ss2022_apply_credentials() {
    _module_update_state_transaction "SS2022 密钥更新" _ss2022_update_credentials runtime "$@" || return 1
    log_ok "SS2022 密钥已重新生成"
    if [ "$(st_get '.ss2022.enabled')" = true ]; then config_print_nodes ss2022 || true; fi
}

_module_cforigin_enable_prepare() {
    local _proto _path _listen _edge
    _proto=$(st_get '.cforigin.protocol')
    case "${_proto:-}" in ws|xhttp) : ;; *) st_set '.cforigin.protocol = "ws"' || return 1 ;; esac
    _path=$(st_get '.cforigin.path')
    [ -n "${_path:-}" ] && [ "${_path}" != "null" ] || st_set '.cforigin.path = "/origin"' || return 1
    _listen=$(st_get '.cforigin.listen')
    [ -n "${_listen:-}" ] && [ "${_listen}" != "null" ] || st_set '.cforigin.listen = "::"' || return 1
    _edge=$(st_get '.cforigin.edge_port')
    [ -n "${_edge:-}" ] && [ "${_edge}" != "null" ] || st_set '.cforigin.edge_port = 443' || return 1
    _cforigin_check_ready || return 1
    st_set '.cforigin.enabled = true' || return 1
}

_reality_uninstall_prepare() {
    local _default_sni="$1"
    _web_detach || return 1
    st_set '.reality.enabled = false | .reality.pbk = null | .reality.pvk = null | .reality.sid = null |
        (if .reality | has("site_port") then .reality.sni = $s else . end) |
        del(.reality.xhttp,.reality.site_port,.reality.enc)' --arg s "$_default_sni"
}

_module_vltcp_uninstall_prepare() {
    st_set '.vltcp.enabled = false | .vltcp.listen = "0.0.0.0" | del(.vltcp.enc)' || return 1
    st_set '.ports.vltcp = 1234'
}

_cforigin_read_transport() {
    local _hint="$1" _output="$2" _option _protocol
    printf '\n  %s1.%s WS\n' "${C_GRN}" "${C_RST}"
    printf '  %s2.%s XHTTP (auto)\n' "${C_GRN}" "${C_RST}"
    prompt "CF Origin 传输协议 (1-2，${_hint}): " _option || return 1
    case "${_option:-}" in
        1) _protocol=ws ;;
        2) _protocol=xhttp ;;
        '') _protocol='' ;;
        *) log_error "无效选项，请按提示输入"; return 1 ;;
    esac
    printf -v "${_output}" '%s' "${_protocol}"
}

_cforigin_save_transport() {
    local _protocol="$1"
    shift
    "$@" '
        .cforigin.protocol = $protocol | if $protocol == "xhttp" then . else .cforigin.edge_h3 = false end
    ' --arg protocol "${_protocol}"
}

_module_cforigin_save_domain() {
    _cforigin_check_origin_tls "$1" || {
        log_error "请从 CF Origin 菜单 9 配置覆盖新域名的证书，并一并保存域名"
        return 1
    }
    _module_save_fields_inner cforigin '.cforigin.domain = $d' --arg d "$1"
}

_argo_activate_tunnel() {
    local _action="$1"
    if [ "${_action}" = restart ] && [ "${_TXN_ACTIVE}" -eq 1 ]; then
        _TXN_TUNNEL_RESTART_ATTEMPTED=1
    fi
    if [ "${_TXN_PRE_TUNNEL_ACTIVE}" != 1 ]; then
        _transaction_record_openrc_start "${_SVC_TUNNEL}"
    fi
    svc_exec_mut "${_action}" "${_SVC_TUNNEL}" || {
        log_error "Argo 服务操作失败 (${_action})"
        return 1
    }
    svc_verify_health "${_SVC_TUNNEL}" 6
}

