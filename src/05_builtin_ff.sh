# Built-in plugin: ff
# ==============================================================================
_ff_xhttp_export_json() {
    local _ip _stream
    _ip=$(platform_get_realip)
    [ -n "${_ip}" ] || { log_warn "无法获取服务器 IP，FreeFlow 节点已跳过"; return 1; }
    _stream=$(_ff_xhttp_client_stream "${_ip}") || return 1
    _ip="${_ip#[}"; _ip="${_ip%]}"
    _xhttp_export_vless_outbound "${_ip}" "$(port_of ff)" "${_stream}" ff
}

_ff_xhttp_link() {
    _xhttp_link ff
}
_plugin_write_ff() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: ff (FreeFlow)

_plg_ff_capabilities() { echo 'encryption ws xhttp'; }
_plg_ff_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and
        .[0].ff.enabled == true and .[0].ff.protocol != "none"' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_ff_ports() {
    _plg_ff_enabled || return 0
    port_of ff
}
_plg_ff_inbound() {
    _plg_ff_enabled || return 0
    local _proto _path _uuid _port
    _proto=$(st_get '.ff.protocol')
    _path=$(st_get '.ff.path')
    _uuid=$(st_get '.uuid')
    _port=$(port_of ff)
    local _mode _extra
    case "${_proto}" in
        ws)
            local _heartbeat
            _heartbeat=$(_ws_heartbeat ff) || return 1
            jq -n --arg hb "$_heartbeat" --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --arg path "${_path}" '{
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"ws", wsSettings:({path:$path} + (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))}}' ;;
        xhttp)
            _mode=$(st_get '.ff.xhttp.mode // "auto"') || return 1
            _extra=$(_xhttp_server_extra ff) || return 1
            jq -n --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --arg path "${_path}" \
                   --arg mode "${_mode}" --rawfile x <(printf '%s' "${_extra}") '($x | fromjson) as $x | {
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"xhttp",
                    xhttpSettings:({path:$path, mode:$mode} + $x)}}' ;;
        *) log_error "_plg_ff_inbound: 未知协议 ${_proto}"; return 1 ;;
    esac
}
_plg_ff_link() {
    _plg_ff_enabled || return 0
    local _proto _uuid _ip _penc _port
    _proto=$(st_get '.ff.protocol')
    if [ "${_proto}" = xhttp ]; then
        _ff_xhttp_link
        return $?
    fi
    _uuid=$(st_get '.uuid')
    _port=$(port_of ff)
    _ip=$(platform_get_realip)
    [ -z "${_ip:-}" ] && { log_warn "无法获取服务器 IP，FreeFlow 节点已跳过"; return 0; }
    _penc=$(st_get '.ff.path') || return 1
    _penc=$(urlencode_path "$_penc") || return 1
    case "${_proto}" in
        ws)
            printf 'vless://%s@%s:%s?encryption=none&security=none&type=ws&host=%s&path=%s#FreeFlow-WS\n' \
                "${_uuid}" "${_ip}" "${_port}" "${_ip}" "${_penc}" ;;
    esac
}
PLUGIN_EOF
}

