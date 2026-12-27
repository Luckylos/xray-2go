# Canonical edge service plans and legacy adapters
# ==============================================================================
# 旧 Argo 的单入口端口保存在根字段 cfport。
readonly _EDGE_PORT='def edge_port($m): .[$m].edge_port // (if $m=="argo" then .cfport else null end) // 443;'
# 纯入口模型供服务计划与工作台共用。旧端口只影响单入口。
readonly _EDGE_PROFILES="$_EDGE_PORT"'
    def edge_profiles($m):
        .[$m] as $svc |
        if ($m=="cforigin" or ($svc.auth_protocol // "vless")=="vless") and
            (($svc.protocol // "ws")|IN("ws","xhttp")) then
            {mode:"fixed-dual", profiles:[
                {id:"https", port:443, tls:true}, {id:"http", port:80, tls:false}
            ]}
        else
            {mode:"legacy-single", profiles:[{id:"legacy",port:edge_port($m),tls:($svc.edge_tls!=false)}]}
        end;
    def edge_profile_text:
        .profiles | reverse | map("\(if .tls then "HTTPS" else "HTTP" end) \(.port)") | join(" · ");
'

_edge_port() {
    jq -er --arg m "$1" "$_EDGE_PORT"'edge_port($m)' <<< "$_G_STATE"
}
# 只从显式状态派生服务计划。普通节点与入站共用路径，
# Argo 关闭加密后忽略保留的加密路径。不读取或修改 _G_STATE，不访问文件或网络。
_edge_resolve_service_plan() {
    local _id=$1 _projection=''
    # 端口预览只需计划中的回源端口，避免在调用端再次解析整份计划。
    if [[ ${2:-} == enabled-port ]]; then
        _projection=' | if .enabled then .origin.port // 0 else "" end'
    fi
    case "$_id" in
        argo|cforigin) ;;
        *) return 1 ;;
    esac
    _edge_read_strict_json_object "$_id" "$_EDGE_PROFILES"'
        . as $state |
        $state[$id] as $svc |
        select($svc | type == "object") |
        ($svc.enabled == true) as $enabled |
        (if $id == "argo" then ($svc.auth_protocol // "vless") else "vless" end) as $auth |
        ($svc.protocol // "ws") as $transport |
        ($auth == "vless" and $svc.enc.enabled == true) as $vless_encryption |
        (if $id == "argo" then
            if $auth == "vless" and $vless_encryption
            then ($svc.path // "/argo")
            else "/argo"
            end
         else ($svc.path // "/origin")
         end) as $server_path |
        ($id == "argo" and $auth == "vless") as $split_supported |
        ($id == "argo" and (($svc.xhttp.split | type) == "object")) as $split_configured |
        ($id == "argo" and $enabled and $auth == "vless" and $transport == "xhttp" and
            $state.reality.enabled == true and $split_configured) as $split_requested |
        {
            schema: 1,
            module: $id,
            enabled: $enabled,
            auth: {
                protocol: $auth,
                vless_encryption: $vless_encryption
            },
            transport: {
                kind: $transport,
                server_path: $server_path,
                client_path: $server_path,
                path_consistent: true
            },
            origin: {
                listen: (if $id == "argo" then "127.0.0.1" else ($svc.listen // "::") end),
                port: ($state.ports[$id] // null),
                tls: (if $id == "cforigin" then ($svc.origin_tls != false) else false end)
            },
            edge: ($state | edge_profiles($id)),
            topologies: {
                normal: {
                    static_eligible: ($enabled and
                        (if $id == "argo" then
                            (($auth == "vless" and ($transport == "ws" or $transport == "xhttp")) or
                             ($auth == "trojan" and $transport == "ws"))
                         else ($transport == "ws" or $transport == "xhttp")
                         end))
                },
                split: {
                    supported: $split_supported,
                    configured: $split_configured,
                    port: (if $split_configured then $svc.xhttp.split.port else null end),
                    static_eligible: ($split_requested and ($vless_encryption | not)),
                    reasons: ([
                        if $split_requested and $vless_encryption then "split_encryption_unsupported" else empty end,
                        if $enabled | not then "service-disabled" else empty end,
                        if $id != "argo" then "service-not-argo" else empty end,
                        if $id == "argo" and $auth != "vless" then "auth-not-vless" else empty end,
                        if $id == "argo" and $auth == "vless" and $transport != "xhttp"
                            then "transport-not-xhttp" else empty end,
                        if $id == "argo" and $auth == "vless" and $state.reality.enabled != true
                            then "reality-disabled" else empty end,
                        if $id == "argo" and $auth == "vless" and ($split_configured | not)
                            then "split-not-configured" else empty end
                    ])
                }
            },
            legacy_edge: {
                present: ((($svc | has("edge_port")) or ($svc | has("edge_tls")) or
                    ($svc | has("edge_dual")) or ($svc | has("http_port")) or
                    ($svc | has("https_port")) or ($svc | has("edge_h3"))) or
                    ($id == "argo" and ($state | has("cfport")))),
                edge_port: (if $svc | has("edge_port") then $svc.edge_port else null end),
                edge_tls: (if $svc | has("edge_tls") then $svc.edge_tls else null end),
                edge_dual: (if $svc | has("edge_dual") then $svc.edge_dual else null end),
                http_port: (if $svc | has("http_port") then $svc.http_port else null end),
                https_port: (if $svc | has("https_port") then $svc.https_port else null end),
                edge_h3: (if $svc | has("edge_h3") then $svc.edge_h3 else null end),
                cfport: (if $id == "argo" and ($state | has("cfport")) then $state.cfport else null end)
            }
        }
    '"$_projection"
}
# 外部可替换解析函数，只有原实现支持直接输出回源端口。
_EDGE_PLAN_RESOLVER=$(declare -f _edge_resolve_service_plan)
readonly _EDGE_PLAN_RESOLVER
_argo_service_plan() {
    local _plan
    _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
    if jq -e '.topologies.split.reasons | index("split_encryption_unsupported") != null' <<< "$_plan" >/dev/null; then
        log_error "Argo XHTTP 分离与 VLESS Encryption 不能同时启用，请关闭其中一项"
        return 1
    fi
    printf '%s' "$_plan"
}
_argo_xhttp_split_active() {
    local _plan=${1:-}
    if [ -z "$_plan" ]; then
        _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
    fi
    jq -e '.topologies.split.static_eligible == true' <<< "$_plan" >/dev/null
}

