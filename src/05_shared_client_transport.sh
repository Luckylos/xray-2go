# Shared WS and XHTTP transport helpers for built-in plugins
# ==============================================================================
# 设计原则：
#   - 插件只读 state，不写 state
#   - 插件不调用 svc_* 或 fw_*（由主程序调度）
#   - 端口全部通过 port_of <name> 读取，不硬编码

_ws_heartbeat() {
    [[ $_G_STATE == *'"heartbeat"'* ]] || return 0
    jq -r --arg m "$1" '.[$m] | select(.protocol=="ws") | .heartbeat // 0 |
        if type!="number" or floor!=. or .<0 or .>3600 then error("WS 心跳无效")
        elif .>0 then . else empty end' <<< "$_G_STATE"
}

# 读取已保存的 XHTTP 配置时，将旧版占位值和 Argo 的旧下行安全层视为缺省。
_xhttp_saved_profile() {
    st_get '.[$id].xhttp | (if type == "object" then
        with_entries(select(((.key | IN("server", "client", "mode")) and (.value == false)) | not)) |
        if $id == "argo" and (.split.download | type == "object") then
            del(.split.download.realitySettings) |
            if (.split.download.security | IN("reality", "none")) then del(.split.download.security) else . end
        else . end
        else null end) | tojson' --arg id "$1"
}

_xhttp_server_extra() {
    local _module="$1" _legacy='{}'
    case "${_module}" in
        argo|reality|ff) [ "$(xpad_of "${_module}")" != true ] || _legacy="${_XPAD_JSON}" ;;
    esac
    st_get '.[$id].xhttp.server // $legacy' --arg id "${_module}" --argjson legacy "${_legacy}"
}
readonly _XHTTP_VISIBLE_SERVER='def visible_server: with_entries(select(.key | IN(
        "xPaddingBytes", "xPaddingObfsMode", "xPaddingKey", "xPaddingHeader",
        "xPaddingPlacement", "xPaddingMethod", "scMaxEachPostBytes", "sessionPlacement", "sessionKey",
        "seqPlacement", "seqKey", "uplinkDataPlacement", "uplinkDataKey", "uplinkChunkSize", "uplinkHTTPMethod"
    )));'
_xhttp_client_visible_server_extra() {
    jq -c "$_XHTTP_VISIBLE_SERVER"'visible_server'
}
_argo_xhttp_download_settings() {
    local _profile="$1" _host="$2" _server
    _server=$(_xhttp_server_extra argo) || return 1
    _server=$(_xhttp_client_visible_server_extra <<< "${_server}") || return 1
    if jq -e '.split.download.port == false' <<< "${_profile}" >/dev/null; then
        log_warn "历史 Argo 下行端口为 false，已使用 CDN 端口；请在高级配置中修正"
    fi
    jq -ce --arg address "$(st_get '.cfip')" --argjson port "$(st_get '.cfport')" \
        --arg host "${_host}" --rawfile server <(printf '%s' "${_server}") '($server | fromjson) as $server |
        (.split.download // {} | del(.security) |
         if .port == false then del(.port) else . end | with_entries(select(.value != null))) as $override |
        ({address:$address,port:$port,network:"xhttp",security:"tls",
          tlsSettings:{serverName:$host,fingerprint:"chrome"},
          xhttpSettings:{path:"/argo",host:$host,extra:$server}} * $override) |
        .address = ((.address | select(length > 0)) // $address | ltrimstr("[") | rtrimstr("]")) |
        .xhttpSettings.path //= "/argo" | .xhttpSettings.host //= $host |
        .xhttpSettings.extra //= $server | .tlsSettings.serverName //= $host
    ' <<< "${_profile}"
}
_argo_xhttp_client_stream() {
    local _kind="$1" _profile _settings _host _down _public
    local _path _plan
    if [ "$#" -ge 3 ]; then
        _plan=${4:-}
        _path=$2
        _host=$3
    else
        _host=$(_argo_domain) || return 1
        _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
        _path=$(jq -er '.transport.client_path' <<< "$_plan") || return 1
    fi
    [ -n "${_host}" ] && [ "${_host}" != null ] || return 1
    _settings=$(_xhttp_client_settings argo "$_path" "${_host}") || return 1
    if [ "${_kind}" = split ]; then
        _argo_xhttp_split_active "$_plan" || return 1
        _public=$(st_get '.reality.pbk') || return 1
        [ -n "${_public}" ] && [ "${_public}" != null ] || return 1
        _profile=$(_xhttp_saved_profile argo) || return 1
        _down=$(_argo_xhttp_download_settings "${_profile}" "${_host}") || return 1
        jq -c --arg mode "$(jq -r '.split.mode // "packet-up"' <<< "${_profile}")" --rawfile down <(printf '%s' "${_down}") \
            --arg sni "$(st_get '.reality.sni')" --arg public "${_public}" --rawfile sid <(printf '%s' "$(st_get '.reality.sid')") '
            ($down | fromjson) as $down | {network:"xhttp",security:"reality",
             realitySettings:{serverName:$sni,fingerprint:"chrome",password:$public,shortId:$sid},
             xhttpSettings:(.mode = $mode | .extra.downloadSettings = $down)}
        ' <<< "${_settings}"
    else
        jq -c --arg host "${_host}" '
            {network:"xhttp",security:"tls",tlsSettings:{serverName:$host,fingerprint:"chrome"},xhttpSettings:.}
        ' <<< "${_settings}"
    fi
}
# 普通导出与边缘节点共用投影，原始状态和自定义请求头只走标准输入。
readonly _XHTTP_SETTINGS="$_XHTTP_VISIBLE_SERVER"'
    def xhttp_settings($id;$path;$host;$padding):
        .[$id] as $svc | ($svc.xhttp // {}) as $profile |
        (if ($id|IN("argo","reality","ff")) and .xpad[$id]!=false then $padding else {} end) as $legacy |
        (($profile.server // $legacy) | visible_server) as $server |
        {path:$path, mode:($profile.mode // "auto"), extra:($server * ($profile.client // {}))} |
        if $host == "" then . else .host = $host end |
        if .extra == {} then del(.extra) else . end;
    def cf_stream($path;$host):
        .cforigin.edge_h3 as $h3 | xhttp_settings("cforigin";$path;$host;{}) |
        {network:"xhttp",security:"tls",tlsSettings:{serverName:$host,fingerprint:"chrome"},xhttpSettings:.} |
        if ($h3|tostring)=="true" then .tlsSettings.alpn=["h3"] else . end;'
_xhttp_client_settings() {
    jq -ce --arg id "$1" --arg path "$2" --arg host "${3:-}" --argjson padding "$_XPAD_JSON" \
        "$_XHTTP_SETTINGS"'xhttp_settings($id;$path;$host;$padding)' <<< "$_G_STATE"
}
_ff_xhttp_client_stream() {
    local _settings
    _settings=$(_xhttp_client_settings ff "$(st_get '.ff.path')" "$1") || return 1
    jq -c '{network:"xhttp",security:"none",xhttpSettings:.}' <<< "${_settings}"
}
_vlquic_xhttp_client_stream() {
    local _settings
    _settings=$(_xhttp_client_settings vlquic / "$1") || return 1
    jq -c --arg domain "$1" '
        {network:"xhttp",security:"tls",tlsSettings:{serverName:$domain,fingerprint:"chrome",alpn:["h3"]},xhttpSettings:.}
    ' <<< "${_settings}"
}
_reality_xhttp_client_stream() {
    local _settings _public
    _public=$(st_get '.reality.pbk')
    if [ -z "${_public}" ] || [ "${_public}" = null ]; then
        log_warn "请先生成 Reality 密钥，再导出节点"
        return 1
    fi
    _settings=$(_xhttp_client_settings reality /) || return 1
    jq -c --arg sni "$(st_get '.reality.sni')" --arg public "${_public}" --rawfile sid <(printf '%s' "$(st_get '.reality.sid')") '
        {network:"xhttp", security:"reality",
         realitySettings:{serverName:$sni,fingerprint:"chrome",password:$public,shortId:$sid},xhttpSettings:.}
    ' <<< "${_settings}"
}
_cforigin_xhttp_client_stream() {
    local _host _path
    if [ "$#" -ge 2 ]; then _host=$2; else _host=$(st_get '.cforigin.domain') || return 1; fi
    if [ "$#" -gt 0 ]; then _path=$1; else _path=$(st_get '.cforigin.path') || return 1; fi
    jq -ce --arg path "$_path" --arg host "$_host" "$_XHTTP_SETTINGS"'cf_stream($path;$host)' <<< "$_G_STATE"
}
_edge_normal_input() {
    local _module=$1 _net=$2 _path=$3 _port=$4 _tls=$5 _domain=$6 _address=$7 _user=${8:-} _stream
    [ -n "$_domain" ] && [ "$_domain" != null ] && [ -n "$_address" ] || return 1
    # 分离节点依赖运行时的 Reality 和下行参数，沿用 Argo 专用构造器。
    if [[ $_net == xhttp && $_module == argo ]]; then
        _stream=$(_argo_xhttp_client_stream normal "$_path" "$_domain") || return 1
        if [ "$_tls" = false ]; then
            _stream=$(jq -c '.security="none" | del(.tlsSettings)' <<< "$_stream") || return 1
        fi
        _vless_client_input "$_module" "$_address" "$_port" "$_user" "$_stream"
        return
    fi
    jq -ce --arg m "$_module" --arg net "$_net" --arg host "$_domain" --arg path "$_path" \
        --arg address "$_address" --argjson port "$_port" --argjson tls "$_tls" \
        "$_VLESS_USER$_VLESS_INPUT$_XHTTP_SETTINGS"'
        vless_user($m) as $user |
        (if $net=="ws" then
            {network:"ws",security:"tls",wsSettings:{host:$host,path:$path},
             tlsSettings:{serverName:$host,fingerprint:"chrome"}}
         elif $net=="xhttp" and $m=="cforigin" then cf_stream($path;$host)
         else empty end |
         if $tls then . else .security="none" | del(.tlsSettings) end) as $stream |
        vless_input($m;$address;$port;$user;$stream)' <<< "$_G_STATE"
}
_xhttp_export_vless_outbound() {
    local _module=${4:-} _user _input _stream=$3
    _user=$(_vless_client_user "$_module") || return 1
    if [ "$_module" != reality ] && jq -e '.encryption!="none"' <<< "$_user" >/dev/null &&
       [ "$(st_get '.[$m].edge_tls' --arg m "$_module")" = false ]; then
        _stream=$(jq -ce '.security="none"|del(.tlsSettings)' <<< "$_stream") || return 1
    fi
    _input=$(_vless_client_input "$_module" "$1" "$2" "$_user" "$_stream") || return 1
    _render_xray "$_input"
}

_xhttp_link() {
    local _module="$1" _outbound
    _outbound=$("_${_module}_xhttp_export_json" "${2:-}") || return 1
    _xhttp_link_from_outbound "${_module}" "${_outbound}"
}
_xhttp_link_from_outbound() {
    jq -r --arg id "$1" "$_CLIENT_INPUT"'
        client_input | . as $peer | .stream as $stream | $stream.xhttpSettings as $xhttp |
        ($peer.address | if contains(":") then "[" + . + "]" else . end) as $address |
        ($stream.realitySettings // $stream.tlsSettings) as $security |
        ($stream.tlsSettings.alpn == ["h3"]) as $h3 |
        (if $id == "argo" then
            if $stream.security == "reality" then "Argo-XHTTP-Split" else "Argo-XHTTP" end
         elif $id == "reality" then "Reality-XHTTP"
         elif $id == "ff" then "FreeFlow-XHTTP"
         elif $id == "vlquic" then "VLESS-XHTTP-H3"
         elif $h3 then "CF-Origin-XHTTP-H3-Experimental"
         else "CF-Origin-XHTTP" end) as $tag |
        "vless://\($peer.user.id)@\($address):\($peer.port)?encryption=\($peer.user.encryption | @uri)\(if $peer.user.flow then "&flow=" + $peer.user.flow else "" end)&security=\($stream.security)" +
        (if $security then "&sni=\($security.serverName | @uri)&fp=chrome" else "" end) +
        (if $id == "reality" then "&pbk=\($security.password | @uri)&sid=\($security.shortId | @uri)" else "" end) +
        (if $id == "vlquic" then "&alpn=h3" else "" end) +
        "&type=xhttp" +
        (if $xhttp.host != null then "&host=\($xhttp.host | if $id == "ff" then . else @uri end)" else "" end) +
        "&path=\($xhttp.path | @uri)&mode=\($xhttp.mode)" +
        (if $id == "argo" and $stream.security == "reality" then
            "&pbk=\($security.password | @uri)&sid=\($security.shortId | @uri)&support-x25519mlkem768=true"
        else "" end) +
        (if $h3 and $id == "cforigin" then "&alpn=h3" else "" end) +
        (if $h3 then "&extra=\(($xhttp.extra // {}) + {xhttpModeH3:true} | @uri)&xhttpModeH3=true"
         elif $xhttp.extra then "&extra=\($xhttp.extra | @uri)" else "" end) +
        (if $id == "reality" then "&support-x25519mlkem768=true" else "" end) +
        "#\($tag)"
    ' <<< "${2}"
}

