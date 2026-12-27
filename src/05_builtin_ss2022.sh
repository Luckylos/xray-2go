# Built-in plugin: ss2022
# ==============================================================================
_plugin_write_ss2022() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: ss2022 (Xray-core built-in Shadowsocks 2022)
_plg_ss2022_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].ss2022.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_ss2022_ports() {
    _plg_ss2022_enabled || return 0
    local _port
    _port=$(port_of ss2022)
    printf '%s/tcp\n%s/udp\n' "$_port" "$_port"
}
_plg_ss2022_inbound() {
    _plg_ss2022_enabled || return 0
    local _port _listen _method _key_mode _server _user
    _port=$(port_of ss2022)
    _listen=$(st_get '.ss2022.listen')
    _method=$(st_get '.ss2022.method')
    _key_mode=$(st_get '.ss2022.key_mode')
    _server=$(st_get '.ss2022.server_key')
    _user=$(st_get '.ss2022.user_key')
    _ss2022_validate_credentials "$_method" "$_key_mode" "$_server" "$_user" || return 1
    jq -n --argjson port "$_port" --arg listen "$_listen" --arg method "$_method" \
        --rawfile server <(printf '%s' "$_server") --rawfile user <(printf '%s' "$_user") --arg key_mode "$_key_mode" '{
        port:$port, listen:$listen, protocol:"shadowsocks",
        settings: ({method:$method, password:$server, network:"tcp,udp"} +
            if $key_mode == "dual" then {clients:[{password:$user, email:"xray2go-ss2022", level:0}]} else {} end)
    }'
}
_plg_ss2022_link() {
    _plg_ss2022_enabled || return 0
    local _listen _host _port _method _key_mode _server _user _raw _encoded
    _listen=$(st_get '.ss2022.listen')
    _method=$(st_get '.ss2022.method')
    _server=$(st_get '.ss2022.server_key')
    _user=$(st_get '.ss2022.user_key')
    _key_mode=$(st_get '.ss2022.key_mode')
    _ss2022_validate_credentials "$_method" "$_key_mode" "$_server" "$_user" || return 1
    _port=$(port_of ss2022)
    if [ "$_listen" = "0.0.0.0" ] || [ "$_listen" = "::" ]; then
        _host=$(platform_get_realip)
    else
        _host=$_listen
    fi
    [ -n "$_host" ] || { log_warn "无法获取服务器 IP，SS2022 节点已跳过"; return 0; }
    case "$_host" in
        *:*)
            case "$_host" in
                \[*\]*) : ;;
                *) _host="[$_host]" ;;
            esac
            ;;
    esac
    if [ "$_key_mode" = dual ]; then
        # 保留存量双密钥节点的分享格式。
        _raw=$(printf '%s:%s:%s' "$_method" "$_server" "$_user")
        _encoded=$(printf '%s' "$_raw" | base64 | tr '+/' '-_' | tr -d '=\n')
    else
        _encoded="$_method:$(urlencode_path "$_server")"
    fi
    printf 'ss://%s@%s:%s#Shadowsocks-2022\n' "$_encoded" "$_host" "$_port"
}
PLUGIN_EOF
}

