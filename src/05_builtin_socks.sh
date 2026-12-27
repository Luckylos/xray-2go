# Built-in plugin: socks
# ==============================================================================
_plugin_write_socks() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: socks (SOCKS5 inbound)
_plg_socks_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].socks.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_socks_ports() {
    _plg_socks_enabled || return 0
    port_of socks
}
_plg_socks_inbound() {
    _plg_socks_enabled || return 0
    jq -e '{
        port:.ports.socks, listen:.socks.listen, protocol:"socks",
        settings:{auth:"password", accounts:[{user:.socks.user, pass:.socks.pass}], udp:false}
    }' <<< "$_G_STATE"
}
_plg_socks_link() {
    _plg_socks_enabled || return 0
    local _ip _port _auth
    _ip=$(_client_uri_host socks) || { log_warn "无法获取服务器 IP，SOCKS5 节点已跳过"; return 0; }
    _port=$(port_of socks)
    _auth=$(printf '%s:%s' "$(st_get '.socks.user')" "$(st_get '.socks.pass')" | base64 | tr '+/' '-_' | tr -d '=\n')
    printf 'socks://%s@%s:%s#SOCKS5\n' "${_auth}" "${_ip}" "${_port}"
}
PLUGIN_EOF
}

