# Built-in plugin: vlquic
# ==============================================================================
_vlquic_xhttp_export_json() {
    local _domain _stream
    _domain=$(st_get '.vlquic.domain')
    [ -n "${_domain}" ] || { log_warn "请先配置 VLESS-XHTTP-H3 域名，再导出出站 JSON"; return 1; }
    _stream=$(_vlquic_xhttp_client_stream "${_domain}") || return 1
    _xhttp_export_vless_outbound "${_domain}" "$(port_of vlquic)" "${_stream}"
}

_vlquic_xhttp_link() {
    _xhttp_link vlquic
}
_plugin_write_vlquic() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: vlquic (VLESS + XHTTP H3)

_plg_vlquic_capabilities() { echo 'xhttp'; }
_plg_vlquic_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].vlquic.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_vlquic_ports() {
    _plg_vlquic_enabled || return 0
    printf '%s/udp\n' "$(port_of vlquic)"
}
_plg_vlquic_inbound() {
    _plg_vlquic_enabled || return 0
    local _port _listen _uuid _domain _cert _key _mode _extra
    _port=$(port_of vlquic)
    _listen=$(st_get '.vlquic.listen')
    _uuid=$(st_get '.uuid')
    _domain=$(st_get '.vlquic.domain')
    _cert=$(st_get '.vlquic.cert')
    _key=$(st_get '.vlquic.key')
    [ -n "${_domain:-}" ] && [ -n "${_cert:-}" ] && [ -n "${_key:-}" ] || {
        log_error "VLESS-XHTTP-H3 缺少域名或证书路径"; return 1; }
    _mode=$(st_get '.vlquic.xhttp.mode // "auto"') || return 1
    _extra=$(_xhttp_server_extra vlquic) || return 1
    jq -n --argjson port "${_port}" --arg listen "${_listen}" --rawfile uuid <(printf '%s' "${_uuid}") \
          --arg domain "${_domain}" --arg cert "${_cert}" --arg key "${_key}" \
          --arg mode "${_mode}" --rawfile server <(printf '%s' "${_extra}") '($server | fromjson) as $server | {
        port:$port, listen:$listen, protocol:"vless",
        settings:{clients:[{id:$uuid}], decryption:"none"},
        streamSettings:{
            network:"xhttp",
            security:"tls",
            tlsSettings:{serverName:$domain, alpn:["h3"], certificates:[{certificateFile:$cert, keyFile:$key}]},
            xhttpSettings:($server + {path:"/", mode:$mode})
        }}'
}
_plg_vlquic_link() {
    _plg_vlquic_enabled || return 0
    _vlquic_xhttp_link
}
PLUGIN_EOF
}

