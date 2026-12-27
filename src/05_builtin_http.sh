# Built-in plugin: http
# ==============================================================================
_plugin_write_http() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: http (HTTP proxy inbound)
_plg_http_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].http.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_http_ports() {
    _plg_http_enabled || return 0
    port_of http
}
_plg_http_inbound() {
    _plg_http_enabled || return 0
    jq -e '{
        port:.ports.http, listen:.http.listen, protocol:"http",
        settings:{users:[{user:.http.user, pass:.http.pass}], allowTransparent:false, userLevel:0}
    }' <<< "$_G_STATE"
}
_plg_http_link() {
    _plg_http_enabled || return 0
    local _ip _port _user _pass
    _ip=$(_client_uri_host http) || { log_warn "无法获取服务器 IP，HTTP 代理节点已跳过"; return 0; }
    _port=$(port_of http)
    _user=$(urlencode_path "$(st_get '.http.user')")
    _pass=$(urlencode_path "$(st_get '.http.pass')")
    printf 'http://%s:%s@%s:%s#HTTP-Proxy\n' "${_user}" "${_pass}" "${_ip}" "${_port}"
}
PLUGIN_EOF
}

