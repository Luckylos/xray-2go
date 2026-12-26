# Built-in plugin: vltcp
# ==============================================================================
_plugin_write_vltcp() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: vltcp

_plg_vltcp_capabilities() { echo 'encryption tcp'; }
_plg_vltcp_enabled() {
    [ "$(st_get '.vltcp.enabled')" = "true" ]
}
_plg_vltcp_ports() {
    _plg_vltcp_enabled || return 0
    port_of vltcp
}
_plg_vltcp_inbound() {
    _plg_vltcp_enabled || return 0
    jq -e '{
        port:.ports.vltcp, listen:.vltcp.listen, protocol:"vless",
        settings:{clients:[{id:.uuid}], decryption:"none"}}' <<< "$_G_STATE"
}
_plg_vltcp_link() {
    _plg_vltcp_enabled || return 0
    local _vhost _uuid _port
    _uuid=$(st_get '.uuid') || return 1
    _port=$(port_of vltcp) || return 1
    _vhost=$(_client_uri_host vltcp) || { log_warn "无法获取服务器 IP，VLESS-TCP 节点已跳过"; return 0; }
    printf 'vless://%s@%s:%s?encryption=none&type=tcp&security=none#VLESS-TCP\n' \
        "${_uuid}" "${_vhost}" "${_port}"
}
PLUGIN_EOF
}

