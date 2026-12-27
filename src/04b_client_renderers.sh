# VLESS Encryption, client inputs and format renderers
# ==============================================================================
# 只解析官方 vlessenc 生成的 native 成对参数，不依赖分组顺序。
readonly _ENC_CHECK='def valid_pair:
        def part($variant;$purpose;$size): split(".") as $p | ($p|length)==4 and
            ($p[0]|test("^[a-zA-Z0-9_-]+$")) and $p[1]==$variant and $p[2]==$purpose and
            ($p[3]|length)==$size and ($p[3]|test("^[a-zA-Z0-9_-]+$"));
        (.auth // "mlkem768") as $a | (.mode // "native") as $mode |
        ($a=="mlkem768" or $a=="x25519") and ($mode|IN("native","random","xorpub")) and
        ((has("vision")|not) or (.vision|type)=="boolean") and
        (.decryption | part($mode;"600s"; if $a=="mlkem768" then 86 else 43 end)) and
        (.encryption | part($mode;"0rtt"; if $a=="mlkem768" then 1579 else 43 end)) and
        (.decryption|split(".")[0])==(.encryption|split(".")[0]) and
        (.decryption|split(".")[3])!=(.encryption|split(".")[3])
    ;'
_enc_generate() {
    local _header _mode=${2:-native}
    case "$1" in
        mlkem768) _header=ML-KEM-768 ;;
        x25519) _header=X25519 ;;
        *) return 1 ;;
    esac
    case "$_mode" in native|random|xorpub) ;; *) return 1 ;; esac
    "$XRAY_BIN" vlessenc 2>/dev/null | awk -F'"' -v h="$_header" '
        /^[[:space:]]*Authentication:/ {
            sub(/^[[:space:]]*Authentication:[[:space:]]*/, "")
            group=($0 ~ ("^" h "[[:space:]]*,"))
            if (group) groups++
            next
        }
        group && $2=="decryption" {d=$4; nd++}
        group && $2=="encryption" {e=$4; ne++}
        END { if(groups!=1 || nd!=1 || ne!=1) exit 1; print d;print e }
    ' | jq -Rsc --arg auth "$1" --arg mode "$_mode" "$_ENC_CHECK"'
        split("\n") as $lines |
        {auth:$auth,mode:"native",decryption:$lines[0],encryption:$lines[1]} |
        if valid_pair then .mode=$mode |
            .decryption |= sub("\\.native\\."; "."+$mode+".") |
            .encryption |= sub("\\.native\\."; "."+$mode+".")
        else error("invalid native vlessenc pair") end |
        if valid_pair then .enabled=true else error("invalid vlessenc pair") end'
}
_enc_prepare() {
    [[ $_G_STATE == *'"enc"'* ]] || return 0
    local _plans _id _auth _mode _pair _next
    # 一次检查所有启用的身份，只有新建和主动轮换才调用内核。
    _plans=$(jq -rs "$_ENC_CHECK"'
        .[0] as $old | .[1] |
        ("argo","ff","reality","vltcp","cforigin") as $m |
        select(.[$m].enabled and .[$m].enc.enabled) | .[$m].enc |
        if has("decryption") or has("encryption") then
            if valid_pair then empty else error("invalid") end
        elif .pending!=true and ($old[$m].enc | .enabled or .decryption or .encryption) then
            error("missing")
        else [$m, (.auth // "mlkem768"), (.mode // "native")] | @tsv end' 2>/dev/null <<< "${_G_STATE_BASE:-null}
$_G_STATE") || { log_error "已有加密参数丢失或不完整，请恢复原状态或确认轮换"; return 1; }
    [ -n "$_plans" ] || return 0
    while IFS=$'\t' read -r _id _auth _mode; do
        _pair=$(_enc_generate "$_auth" "$_mode") &&
        _next=$(jq -es --arg m "$_id" "$_ENC_CHECK"'select(.[1]|valid_pair) |
            .[1] as $pair|.[0]|.[$m].enc |= (del(.pending) + $pair)' 2>/dev/null <<< "$_G_STATE
$_pair") || { log_error "无法生成加密参数，请检查 Xray 的 vlessenc 支持"; return 1; }
        _G_STATE=$_next
    done <<< "$_plans"
}
_enc_enabled() {
    [[ $_G_STATE == *'"enc"'* ]] && jq -e --arg m "$1" '.[$m].enc.enabled==true' <<< "$_G_STATE" >/dev/null
}
_enc_inbound() {
    local _input
    _input=$("$2") || return 1
    [ -n "$_input" ] || return 0
    jq -es --arg m "$1" "$_ENC_CHECK"'
        .[1][$m].enc as $pair |
        select($pair|valid_pair) | $pair.decryption as $d | .[0] |
        if .protocol!="vless" or ((.streamSettings.network // "tcp")|IN("ws","xhttp","raw","tcp")|not)
           or .streamSettings.tcpSettings.header.type=="http" then error("不支持此加密组合") else
           .settings.decryption=$d |
           if $pair.vision==false then .settings.clients[] |= del(.flow)
           else .settings.clients[].flow="xtls-rprx-vision" end
        end
    ' <<< "$_input
$_G_STATE"
}

# WS 与 TCP 的链接和 JSON 来自同一个出站。
_enc_outbound() {
    local _id=$1 _ip='' _stream _addr _port
    case "$_id" in
        reality|ff) _ip=$(platform_get_realip) || return 1 ;;
        vltcp) _ip=$(st_get '.vltcp.listen')
            if _is_wild_listen "$_ip"; then _ip=$(platform_get_realip) || return 1; fi ;;
    esac
    if [ "$_id" = argo ]; then
        local _plan _path _tls=true
        _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
        _path=$(jq -er '.transport.client_path' <<< "$_plan") || return 1
        _port=$(_edge_port argo) || return 1
        [ "$(st_get '.argo.edge_tls')" != false ] || _tls=false
        local _host _input
        _host=$(_argo_domain) || return 1
        _addr=$(_edge_client_address argo "$_host") || return 1
        _input=$(_edge_normal_input argo ws "$_path" "$_port" "$_tls" "$_host" "$_addr") || return 1
        _render_xray "$_input"
        return
    fi
    _addr=$(st_get '.[$m].edge_address // (if $m=="cforigin" then .cforigin.domain else $ip end)' --arg m "$_id" --arg ip "$_ip")
    _addr="${_addr#[}"; _addr="${_addr%]}"
    [ -n "$_addr" ] || return 1
    case "$_id" in
        cforigin) _port=$(_edge_port "$_id") || return 1 ;;
        *) _port=$(st_get '.ports[$m]' --arg m "$_id") ;;
    esac
    _stream=$(jq -ce --arg m "$_id" '
        .[$m] as $v | ($v.protocol // $v.network // "tcp") as $n |
        {network:$n,security:"none"} |
        if $n=="ws" then .wsSettings={path:($v.path // "/argo"),host:($v.domain // $v.host // "")}
        elif $n!="tcp" then error("不支持的传输") else . end |
        if $m=="reality" then select($v.pbk and $v.sid) | .security="reality" |
            .realitySettings={serverName:$v.sni,fingerprint:"chrome",password:$v.pbk,shortId:$v.sid}
        elif $m=="cforigin" then select(($v.domain|length)>0) |
            if $v.edge_tls!=false then .security="tls"|.tlsSettings={serverName:$v.domain,fingerprint:"chrome"} else . end
        else . end' <<< "$_G_STATE") || return 1
    _xhttp_export_vless_outbound "$_addr" "$_port" "$_stream" "$_id"
}
_enc_link() {
    local _id=$1 _out
    if [ "$(st_get '.[$m].protocol // .[$m].network' --arg m "$_id")" = xhttp ]; then
        _xhttp_link "$_id" normal
        return
    fi
    _out=$(_enc_outbound "$_id") || return 1
    _enc_link_from_outbound "$_id" "$_out"
}

# 边缘节点仅在内存中保存客户端材料。其他插件仍可提供已有的 Xray 出站。
readonly _CLIENT_INPUT='
    def client_input:
        if has("streamSettings") then
            .settings.vnext[0] as $peer |
            {protocol,address:$peer.address,port:$peer.port,user:$peer.users[0],stream:.streamSettings}
        else . end;
'
readonly _VLESS_USER="$_ENC_CHECK"'
    def vless_user($m):
        .uuid as $id | .[$m].enc as $enc |
        if $m!="" and $enc.enabled==true then
            $enc | select(valid_pair) |
            {id:$id,encryption} + (if .vision==false then {} else {flow:"xtls-rprx-vision"} end)
        else {id:$id,encryption:"none"} end;'
readonly _VLESS_INPUT='
    def vless_input($m;$address;$port;$user;$stream):
        {protocol:"vless",module:$m,address:$address,port:$port,user:$user,stream:$stream};'
_vless_client_user() {
    jq -ce --arg m "$1" "$_VLESS_USER"'vless_user($m)' <<< "$_G_STATE"
}

_vless_client_input() {
    jq -ces --arg m "$1" --arg address "$2" --argjson port "$3" "$_VLESS_INPUT"'
        vless_input($m;$address;$port;.[0];.[1])' <<< "$4
$5"
}

_render_xray() {
    jq -e '
        if has("streamSettings") then .
        else
            select(.protocol=="vless" and .user.id and .stream.network) |
            {protocol,settings:{vnext:[{address,port,users:[.user]}]},streamSettings:.stream}
        end' <<< "$1"
}
# URI 的主机应与实际监听一致。只有通配监听才需要查询公网地址。
_client_uri_host() {
    local _host
    _host=$(jq -r --arg m "$1" '.[$m].listen | select(.!=null)' <<< "$_G_STATE" 2>/dev/null) || return 1
    if _is_wild_listen "$_host"; then _host=$(platform_get_realip) || return 1; fi
    [ -n "$_host" ] || return 1
    case $_host in
        \[*\]) printf '%s' "$_host" ;;
        *:*) printf '[%s]' "$_host" ;;
        *) printf '%s' "$_host" ;;
    esac
}

_enc_link_from_outbound() {
    local _id=$1 _out=$2
    jq -r --arg m "$_id" "$_CLIENT_INPUT"'
        client_input | . as $p | .user as $u | .stream as $s |
        ($p.address | if contains(":") then "["+.+"]" else . end) as $a |
        "vless://\($u.id)@\($a):\($p.port)?encryption=\($u.encryption|@uri)" +
        (if $u.flow == null or $u.flow == "" then "" else "&flow=\($u.flow|@uri)" end) +
        "&security=\($s.security)&type=\($s.network)" +
        (if $s.wsSettings then "&host=\($s.wsSettings.host|@uri)&path=\($s.wsSettings.path|@uri)" else "" end) +
        (if $s.tlsSettings then "&sni=\($s.tlsSettings.serverName|@uri)&fp=chrome"
         elif $s.realitySettings then $s.realitySettings |
           "&sni=\(.serverName|@uri)&pbk=\(.password|@uri)&sid=\(.shortId|@uri)&fp=chrome&support-x25519mlkem768=true"
         else "" end) + "#\($m)-\($s.network)" +
        (if ($u.encryption // "none") | IN("none","") then "" else "-ENC" end)
    ' <<< "$_out"
}

# 将通用 Xray VLESS 出站转换为 Mihomo 的 WS/XHTTP 节点 YAML。
readonly _MIHOMO_XHTTP='
        def omit_null: with_entries(select(.value != null));
        def string_or_null: if . == null then null else tostring end;
        def reuse_settings:
            if . == null then null else
                {"max-concurrency": (.maxConcurrency | string_or_null),
                 "max-connections": (.maxConnections | string_or_null),
                 "c-max-reuse-times": (.cMaxReuseTimes | string_or_null),
                 "h-max-request-times": (.hMaxRequestTimes | string_or_null),
                 "h-max-reusable-secs": (.hMaxReusableSecs | string_or_null),
                 "h-keep-alive-period": .hKeepAlivePeriod} | omit_null
            end;
        def xhttp_opts:
            {path, host, mode, headers: (.headers // .extra.headers),
             "x-padding-bytes": .extra.xPaddingBytes, "x-padding-obfs-mode": .extra.xPaddingObfsMode,
             "x-padding-key": .extra.xPaddingKey, "x-padding-header": .extra.xPaddingHeader,
             "x-padding-placement": .extra.xPaddingPlacement, "x-padding-method": .extra.xPaddingMethod,
             "uplink-http-method": .extra.uplinkHTTPMethod, "no-grpc-header": .extra.noGRPCHeader,
             "session-placement": (.extra.sessionIDPlacement // .extra.sessionPlacement),
             "session-key": (.extra.sessionIDKey // .extra.sessionKey),
             "session-table": .extra.sessionIDTable, "session-length": (.extra.sessionIDLength | string_or_null),
             "seq-placement": .extra.seqPlacement, "seq-key": .extra.seqKey,
             "uplink-data-placement": .extra.uplinkDataPlacement, "uplink-data-key": .extra.uplinkDataKey,
             "uplink-chunk-size": (.extra.uplinkChunkSize | string_or_null),
             "sc-max-each-post-bytes": (.extra.scMaxEachPostBytes | string_or_null),
             "sc-min-posts-interval-ms": (.extra.scMinPostsIntervalMs | string_or_null),
             "reuse-settings": (.extra.xmux | reuse_settings)} | omit_null;
'
_outbound_to_mihomo() {
    local _outbound=$2
    jq -er --arg name "xray2go-$1" "$_CLIENT_INPUT$_MIHOMO_XHTTP"'
        client_input | . as $peer | .user as $user | .stream as $stream |
        select(.protocol=="vless" and ($peer.address|type)=="string" and ($peer.port|type)=="number") |
        (["proxies:",
          "  - name: " + ($name|@json),
          "    type: vless",
          "    server: " + ($peer.address|@json),
          "    port: \($peer.port)",
          "    uuid: " + ($user.id|@json),
          "    encryption: " + (($user.encryption // "none")|@json),
          "    udp: true"] +
         (if ($user.flow // "") != "" then ["    flow: " + ($user.flow|@json)] else [] end) +
         (if $stream.network=="ws" then
            ["    network: ws", "    ws-opts:",
             "      path: " + (($stream.wsSettings.path // "/")|@json)] +
            (if ($stream.wsSettings.host // "") != "" then
                ["      headers:", "        Host: " + ($stream.wsSettings.host|@json)] else [] end)
          elif $stream.network=="xhttp" then
            ["    network: xhttp", "    xhttp-opts:"] +
            [$stream.xhttpSettings | xhttp_opts | to_entries[] |
                "      \(.key): \(.value|tojson)"]
          else [] end) +
         (if $stream.security=="tls" then
            ["    tls: true"] +
            (if ($stream.tlsSettings.serverName // "") != "" then ["    servername: " + ($stream.tlsSettings.serverName|@json)] else [] end) +
            (if ($stream.tlsSettings.fingerprint // "") != "" then ["    client-fingerprint: " + ($stream.tlsSettings.fingerprint|@json)] else [] end) +
            (if (($stream.tlsSettings.alpn // [])|length) > 0 then ["    alpn: " + ($stream.tlsSettings.alpn|tojson)] else [] end)
          elif $stream.security=="reality" then
            ["    tls: true"] +
            (if ($stream.realitySettings.serverName // "") != "" then ["    servername: " + ($stream.realitySettings.serverName|@json)] else [] end) +
            (if ($stream.realitySettings.fingerprint // "") != "" then ["    client-fingerprint: " + ($stream.realitySettings.fingerprint|@json)] else [] end) +
            ["    reality-opts:",
             "      public-key: " + (($stream.realitySettings.password // $stream.realitySettings.publicKey // "")|@json),
             "      short-id: " + (($stream.realitySettings.shortId // "")|@json)]
          else [] end)) | join("\n")
    ' <<< "$_outbound"
}

_render_split_mihomo() {
    local _outbound=$1
    jq "$_CLIENT_INPUT$_MIHOMO_XHTTP"'
        client_input | . as $peer | .stream as $stream |
        $stream.xhttpSettings.extra.downloadSettings as $down |
        ($down.xhttpSettings | {path,host,headers:(.headers // .extra.headers),
                               "reuse-settings":(.extra.xmux | reuse_settings)}) +
        {server:$down.address, port:$down.port, tls:true, servername:$down.tlsSettings.serverName,
         "client-fingerprint":$down.tlsSettings.fingerprint,
         alpn:$down.tlsSettings.alpn, "skip-cert-verify":$down.tlsSettings.allowInsecure,
         "reality-opts":{"public-key":""}} | omit_null | . as $download |
        {proxies: [{name:"Argo-XHTTP-Split", type:"vless", server:$peer.address,
                    port:$peer.port, uuid:$peer.user.id, udp:true, tls:true, network:"xhttp",
                    servername:$stream.realitySettings.serverName,
                    "client-fingerprint":$stream.realitySettings.fingerprint,
                    "reality-opts":{"public-key":$stream.realitySettings.password,
                                    "short-id":$stream.realitySettings.shortId,
                                    "support-x25519mlkem768":true},
                    "xhttp-opts": ($stream.xhttpSettings | xhttp_opts | . + {"download-settings":$download})}]}
    ' <<< "${_outbound}"
}

