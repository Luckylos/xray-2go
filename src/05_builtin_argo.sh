# Built-in plugin: argo
# ==============================================================================
# Argo 分离节点沿用 Argo 的回源路径。额外的 REALITY 监听仅负责回落到该入站。
_argo_xhttp_split_inbound() {
    local _private _target _sni
    _private=$(st_get '.reality.pvk')
    [ -n "${_private}" ] && [ "${_private}" != null ] || return 0
    _sni=$(st_get '.reality.sni')
    _target=$(_reality_target "$_sni") || return 1
    jq -n --arg target "$_target" --rawfile plan <(printf '%s' "$1") \
        --rawfile uuid <(printf '%s' "$(st_get '.uuid')") \
        --arg sni "$_sni" --rawfile private <(printf '%s' "${_private}") --rawfile sid <(printf '%s' "$(st_get '.reality.sid')") '
        ($plan | fromjson) as $plan | {listen:"::",port:$plan.topologies.split.port,protocol:"vless",
         settings:{clients:[{id:$uuid}],decryption:"none",
            fallbacks:[{dest:($plan.origin.listen + ":" + ($plan.origin.port|tostring)),xver:0}]},
         streamSettings:{network:"raw",security:"reality",
             realitySettings:{target:$target,serverNames:[$sni],privateKey:$private,shortIds:[$sid]}}}'
}
_argo_xhttp_export_json() {
    local _stream _address _port _plan=${2:-} _host=${3:-} _path
    if [ "$1" = split ]; then
        if [ -z "$_plan" ]; then _plan=$(_argo_service_plan) || return 1; fi
        if [ -z "$_host" ]; then _host=$(_argo_domain) || return 1; fi
        _path=$(jq -er '.transport.client_path' <<< "$_plan") || return 1
        _stream=$(_argo_xhttp_client_stream split "$_path" "$_host" "$_plan") || return 1
        if [ "$#" -ge 5 ]; then
            _address=$4
            _port=$5
        else
            _address=$(platform_get_realip) || return 1
            _port=$(jq -er '.topologies.split.port' <<< "$_plan") || return 1
        fi
    else
        _stream=$(_argo_xhttp_client_stream "$1") || return 1
        _host=$(jq -er '.xhttpSettings.host' <<< "$_stream") || return 1
        _address=$(_edge_client_address argo "$_host") || return 1
        _port=$(_edge_port argo) || return 1
    fi
    _address="${_address#[}"
    [ -n "${_address%]}" ] || return 1
    _xhttp_export_vless_outbound "${_address%]}" "${_port}" "${_stream}" argo
}

_argo_xhttp_link() {
    _xhttp_link argo "$1"
}

_plugin_write_argo() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: argo
# 接口：_plg_argo_inbound / _plg_argo_link / _plg_argo_ports / _plg_argo_enabled

_plg_argo_capabilities() { echo 'encryption ws xhttp'; }
_plg_argo_workpage_edit() {
    case "$1" in
        x) _argo_xhttp_menu 0 ;;
        *) log_error '无效选项'; return 1 ;;
    esac
}
_plg_argo_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].argo.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_argo_ports() {
    _plg_argo_enabled || return 0
    local _plan
    _plan=$(_argo_service_plan) || return 1
    jq -ej '.origin.port // 0' <<< "$_plan" || return 1
    if _argo_xhttp_split_active "$_plan"; then
        jq -er '"\n" + (.topologies.split.port|tostring) + "/tcp"' <<< "$_plan"
    fi
}
_plg_argo_inbound() {
    _plg_argo_enabled || return 0
    local _port _proto _auth _uuid _password
    local _plan _listen _path
    _plan=$(_argo_service_plan) || return 1
    _port=$(jq -er '.origin.port // 0' <<< "$_plan") || return 1
    _listen=$(jq -er '.origin.listen' <<< "$_plan") || return 1
    _path=$(jq -er '.transport.server_path' <<< "$_plan") || return 1
    _proto=$(jq -er '.transport.kind' <<< "$_plan") || return 1
    _auth=$(jq -er '.auth.protocol' <<< "$_plan") || return 1
    _uuid=$(st_get '.uuid')
    _password=$(st_get '.argo.trojan_password')
    [ -n "${_password:-}" ] || _password="${_uuid}"
    local _xpad _origin _split _heartbeat
    _heartbeat=$(_ws_heartbeat argo) || return 1
    case "${_auth}:${_proto}" in
        trojan:ws)
            jq -n --arg listen "$_listen" --arg path "$_path" --argjson port "${_port}" --rawfile password <(printf '%s' "${_password}") --arg hb "${_heartbeat}" '{
                port:$port, listen:$listen, protocol:"trojan",
                settings:{clients:[{password:$password}]},
                streamSettings:{network:"ws", wsSettings:({path:$path} +
                    (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))}}' ;;
        trojan:*)
            log_error "Trojan Argo 当前仅支持 WS 传输"; return 1 ;;
        vless:xhttp)
            _xpad=$(_xhttp_server_extra argo) || return 1
            _origin=$(jq -n --arg listen "$_listen" --arg path "$_path" --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --rawfile x <(printf '%s' "${_xpad}") '($x | fromjson) as $x | {
                port:$port, listen:$listen, protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"xhttp",
                    xhttpSettings:({path:$path, mode:"auto"} +
                        (if ($x|length)>0 then {extra:$x} else {} end))}}') || return 1
            if _argo_xhttp_split_active "$_plan"; then
                _split=$(_argo_xhttp_split_inbound "$_plan") || return 1
            fi
            if [ -n "${_split:-}" ]; then
                jq -s '.' <<< "$_origin
$_split"
            else
                printf '%s\n' "${_origin}"
            fi ;;
        *)
            jq -n --arg listen "$_listen" --arg path "$_path" --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --arg hb "${_heartbeat}" '{
                port:$port, listen:$listen, protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"ws", wsSettings:({path:$path} +
                    (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))}}' ;;
    esac
}
_plg_argo_link() {
    _plg_argo_enabled || return 0
    local _domain _proto _auth _uuid _cfip _cfport
    _domain=$(_argo_domain) || return 1
    [ -n "${_domain:-}" ] && [ "${_domain}" != "null" ] || return 0
    local _plan
    _plan=$(_argo_service_plan) || return 1
    _proto=$(jq -er '.transport.kind' <<< "$_plan") || return 1
    _auth=$(jq -er '.auth.protocol' <<< "$_plan") || return 1
    _cfip=$(_edge_client_address argo "$_domain") || return 1
    local _tls='tls'
    if [ "${_auth}" = "trojan" ]; then
        [ "${_proto}" = "ws" ] || return 0
        _cfport=$(jq -er '.edge.profiles[0].port' <<< "$_plan") || return 1
        if jq -e '.edge.profiles[0].tls==false' <<< "$_plan" >/dev/null; then _tls=none; fi
        local _secret
        _secret=$(_argo_trojan_secret) || return 1
        _argo_trojan_uri "$_cfip" "$_cfport" "$_tls" "$_domain" "$_secret"
        return
    fi
    _cfport=$(_edge_port argo) || return 1
    [ "$(st_get '.argo.edge_tls')" != false ] || _tls='none'
    case "${_proto}" in
        xhttp)
            _argo_xhttp_link normal || return 1
            if _argo_xhttp_split_active "$_plan"; then
                _argo_xhttp_link split || log_warn "Argo XHTTP 分离节点暂不可导出，请检查 Reality 公钥和公网地址"
            fi ;;
        *)
            _uuid=$(st_get '.uuid') || return 1
            if [[ $_cfip == *:* ]]; then _cfip="[$_cfip]"; fi
            printf 'vless://%s@%s:%s?encryption=none&security=%s&sni=%s&fp=chrome&type=ws&host=%s&path=%%2Fargo%%3Fed%%3D2560#Argo-WS\n' \
                "${_uuid}" "${_cfip}" "${_cfport}" "${_tls}" "${_domain}" "${_domain}" ;;
    esac
}
PLUGIN_EOF
}

