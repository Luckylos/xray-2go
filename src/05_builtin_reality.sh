# Built-in plugin: reality
# ==============================================================================
_reality_xhttp_export_json() {
    local _address _stream
    _stream=$(_reality_xhttp_client_stream) || return 1
    _address=$(platform_get_realip)
    _address="${_address#[}"; _address="${_address%]}"
    [ -n "${_address}" ] || { log_warn "无法获取服务器 IP，Reality 节点已跳过"; return 1; }
    _xhttp_export_vless_outbound "${_address}" "$(port_of reality)" "${_stream}" reality
}

_reality_xhttp_link() {
    _xhttp_link reality
}
_plugin_write_reality() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: reality

_plg_reality_capabilities() { echo 'encryption tcp xhttp'; }
_plg_reality_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].reality.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_reality_ports() {
    _plg_reality_enabled || return 0
    port_of reality
}
_plg_reality_inbound() {
    _plg_reality_enabled || return 0
    local _pvk; _pvk=$(st_get '.reality.pvk')
    if [ -z "${_pvk:-}" ] || [ "${_pvk}" = "null" ]; then
        log_warn "Reality 密钥未就绪，已跳过"; return 0
    fi
    local _port _sni _sid _net _uuid _mode _extra _target
    _port=$(port_of reality)
    _sni=$(st_get '.reality.sni')
    _target=$(_reality_target "$_sni") || return 1
    _sid=$(st_get '.reality.sid')
    _net=$(st_get '.reality.network'); _net="${_net:-tcp}"
    _uuid=$(st_get '.uuid')
    case "${_net}" in
        xhttp)
            _mode=$(st_get '.reality.xhttp.mode // "auto"') || return 1
            _extra=$(_xhttp_server_extra reality) || return 1
            jq -n --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") \
                   --arg target "$_target" --arg sni "$_sni" --rawfile pvk <(printf '%s' "${_pvk}") --rawfile sid <(printf '%s' "${_sid}") \
                   --arg mode "${_mode}" --rawfile x <(printf '%s' "${_extra}") '($x | fromjson) as $x | {
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"xhttp", security:"reality",
                    realitySettings:{dest:$target,
                        serverNames:[$sni], privateKey:$pvk, shortIds:[$sid]},
                    xhttpSettings:($x + {path:"/", mode:$mode})}}' ;;
        *)
            jq -n --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") \
                   --arg target "$_target" --arg sni "$_sni" --rawfile pvk <(printf '%s' "${_pvk}") --rawfile sid <(printf '%s' "${_sid}") '{
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid, flow:"xtls-rprx-vision"}], decryption:"none"},
                streamSettings:{network:"tcp", security:"reality",
                    realitySettings:{dest:$target,
                        serverNames:[$sni], privateKey:$pvk, shortIds:[$sid]}}}' ;;
    esac
}
_plg_reality_link() {
    _plg_reality_enabled || return 0
    local _rpbk _ip
    _rpbk=$(st_get '.reality.pbk')
    [ -n "${_rpbk:-}" ] && [ "${_rpbk}" != "null" ] || return 0
    if [ "$(st_get '.reality.network')" = xhttp ]; then
        _reality_xhttp_link
        return $?
    fi
    _ip=$(platform_get_realip)
    [ -n "${_ip}" ] || { log_warn "无法获取服务器 IP，Reality 节点已跳过"; return 0; }
    printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&headerType=none&support-x25519mlkem768=true#Reality-Vision\n' \
        "$(st_get '.uuid')" "${_ip}" "$(port_of reality)" "$(st_get '.reality.sni')" "${_rpbk}" "$(st_get '.reality.sid')"
}
PLUGIN_EOF
}

