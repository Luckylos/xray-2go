# Built-in plugin: cforigin
# ==============================================================================
_cforigin_xhttp_export_json() {
    local _domain _stream
    _domain=$(st_get '.cforigin.domain') || return 1
    [ -n "${_domain}" ] || { log_warn "请先配置 CF Origin 域名，再导出出站 JSON"; return 1; }
    _stream=$(_cforigin_xhttp_client_stream) || return 1
    _xhttp_export_vless_outbound "$(st_get '.cforigin.edge_address // .cforigin.domain')" "$(_edge_port cforigin)" "${_stream}" cforigin
}

_cforigin_xhttp_link() {
    _xhttp_link cforigin
}
_plugin_write_cforigin() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: cforigin (Cloudflare Origin Rule / Destination Port)
_cf_origin_tls_json() {
    local _domain _cert _key
    _domain=$(st_get '.cforigin.domain')
    _cert=$(st_get '.cforigin.cert')
    _key=$(st_get '.cforigin.key')
    [ "$1" = "true" ] || { printf '{}'; return 0; }
    [ -n "${_domain:-}" ] && [ -n "${_cert:-}" ] && [ -n "${_key:-}" ] || {
        log_error "CF Origin 已启用 TLS 回源但缺少域名或证书路径"; return 1; }
    jq -n --arg domain "${_domain}" --arg cert "${_cert}" --arg key "${_key}" '{
        security:"tls",
        tlsSettings:{serverName:$domain, certificates:[{certificateFile:$cert, keyFile:$key}]}
    }'
}

_plg_cforigin_capabilities() { echo 'encryption ws xhttp'; }
_plg_cforigin_workpage_edit() {
    case "$1" in
        x) _cforigin_xhttp_menu 0 ;;
        *) log_error '无效选项'; return 1 ;;
    esac
}
_plg_cforigin_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].cforigin.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_cforigin_ports() {
    local _port _plan
    if [[ $(declare -f _edge_resolve_service_plan) == "$_EDGE_PLAN_RESOLVER" ]]; then
        _port=$(_edge_resolve_service_plan cforigin enabled-port <<< "$_G_STATE") || return 1
        [ -z "$_port" ] || printf '%s\n' "$_port"
        return 0
    fi
    _plg_cforigin_enabled || return 0
    _plan=$(_edge_resolve_service_plan cforigin <<< "$_G_STATE") || return 1
    jq -er '.origin.port // 0' <<< "$_plan"
}
_plg_cforigin_inbound() {
    _plg_cforigin_enabled || return 0
    local _port _listen _uuid _proto _path _tls _profile _heartbeat _plan _origin_tls
    _uuid=$(st_get '.uuid')
    _plan=$(_edge_resolve_service_plan cforigin <<< "$_G_STATE") || return 1
    _proto=$(jq -er '.transport.kind' <<< "$_plan") || return 1
    _path=$(jq -r '.transport.server_path' <<< "$_plan") || return 1
    _listen=$(jq -r '.origin.listen' <<< "$_plan") || return 1
    _port=$(jq -er '.origin.port // 0' <<< "$_plan") || return 1
    _origin_tls=$(jq -r '.origin.tls' <<< "$_plan") || return 1
    _tls=$(_cf_origin_tls_json "$_origin_tls") || return 1
    _heartbeat=$(_ws_heartbeat cforigin) || return 1
    case "${_proto}" in
        ws)
            jq -n --argjson port "${_port}" --arg listen "${_listen}" --rawfile uuid <(printf '%s' "${_uuid}") \
                  --arg path "${_path}" --argjson tls "${_tls}" --arg hb "${_heartbeat}" '{
                port:$port, listen:$listen, protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:({network:"ws", wsSettings:({path:$path} +
                    (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))} + $tls)}' ;;
        xhttp)
            _profile=$(st_get '.cforigin.xhttp // {}') || return 1
            jq -n --argjson port "${_port}" --arg listen "${_listen}" --rawfile uuid <(printf '%s' "${_uuid}") \
                  --arg path "${_path}" --argjson tls "${_tls}" --rawfile profile <(printf '%s' "${_profile}") '($profile | fromjson) as $profile |
                ({path:$path, mode:($profile.mode // "auto")} +
                  (if ($profile.server // {}) == {} then {} else {extra:$profile.server} end)) as $xhttp |
                {port:$port, listen:$listen, protocol:"vless",
                 settings:{clients:[{id:$uuid}], decryption:"none"},
                 streamSettings:({network:"xhttp", xhttpSettings:$xhttp} + $tls)}' ;;
        *) log_error "_plg_cforigin_inbound: 未知协议 ${_proto}"; return 1 ;;
    esac
}
_plg_cforigin_link() {
    _plg_cforigin_enabled || return 0
    local _domain _proto _uuid _edge_port _penc _address
    _domain=$(st_get '.cforigin.domain')
    [ -n "${_domain:-}" ] && [ "${_domain}" != "null" ] || return 0
    _proto=$(st_get '.cforigin.protocol')
    _uuid=$(st_get '.uuid')
    _edge_port=$(_edge_port cforigin) || return 1
    _address=$(st_get '.cforigin.edge_address // .cforigin.domain')
    [[ $_address != *:* ]] || _address="[$_address]"
    _penc=$(urlencode_path "$(st_get '.cforigin.path')")
    local _tls='tls'
    [ "$(st_get '.cforigin.edge_tls')" != false ] || _tls='none'
    case "${_proto}" in
        ws)
            printf 'vless://%s@%s:%s?encryption=none&security=%s&sni=%s&fp=chrome&type=ws&host=%s&path=%s#CF-Origin-WS\n' \
                "${_uuid}" "${_address}" "${_edge_port}" "${_tls}" "${_domain}" "${_domain}" "${_penc}" ;;
        xhttp) _cforigin_xhttp_link ;;
    esac
}
PLUGIN_EOF
}

