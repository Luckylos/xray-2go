# 04D Edge Catalog Policy
# ==============================================================================
_edge_nodes_supported() {
    [[ $1 == argo || $1 == cforigin ]]
}

# 工作台、备份恢复和配置生成共用；不提示输入、不修改状态。
_edge_validate() {
    local _id _plan _port
    for _id in argo cforigin; do
        [[ -z ${1:-} || $1 = "$_id" ]] || continue
        [ "$(st_get '.[$m].enabled' --arg m "$_id")" = true ] || continue
        if [ "$_id" = argo ]; then
            _plan=$(_argo_service_plan) || return 1
        else
            _plan=$(_edge_resolve_service_plan "$_id" <<< "$_G_STATE") || return 1
        fi
        jq -e '.topologies.normal.static_eligible' <<< "$_plan" >/dev/null || {
            log_error "$_id 的认证与传输组合不支持"; return 1;
        }
        if jq -e '.auth.protocol=="trojan"' <<< "$_plan" >/dev/null; then
            if _enc_enabled argo; then
                log_error 'VLESS 加密不能用于 Trojan'; return 1
            fi
            jq -e '.edge.profiles[0].tls' <<< "$_plan" >/dev/null || {
                log_error 'Argo Trojan 入口需要 TLS'; return 1;
            }
            _port=$(jq -er '.edge.profiles[0].port | tostring | select(test("^[0-9]+$"))' <<< "$_plan") || return 1
            cf_edge_port_valid "$_port" HTTPS || return 1
        fi
    done
    return 0
}
_argo_trojan_secret() {
    jq -er '(.argo.trojan_password | select(type=="string" and length>0)) // .uuid' <<< "$_G_STATE"
}
_argo_trojan_uri() {
    local _cfip=$1 _cfport=$2 _tls=$3 _domain=$4 _password=$5
    [ -n "$5" ] || return 1
    if [[ $_cfip == *:* && $_cfip != \[*\] ]]; then _cfip="[$_cfip]"; fi
    printf 'trojan://%s@%s:%s?security=%s&sni=%s&type=ws&host=%s&path=%%2Fargo%%3Fed%%3D2560#Argo-Trojan\n' \
            "${_password}" "${_cfip}" "${_cfport}" "${_tls}" "${_domain}" "${_domain}"
}

# 目录和旧单入口共用临时隧道及优选地址规则。
_edge_client_address() {
    local _address
    case $1 in
        argo)
            _address=$(st_get '.argo.edge_address') || return 1
            if [ -z "$_address" ]; then
                if _argo_temporary; then _address=$2
                else _address=$(st_get '.cfip') || return 1; fi
            fi ;;
        cforigin) _address=$(st_get '.cforigin.edge_address // .cforigin.domain') || return 1 ;;
        *) return 1 ;;
    esac
    _address="${_address#[}"
    printf '%s' "${_address%]}"
}

# 只投影计划和补充运行时可用性。凭据、分享链接和客户端配置不进入目录。
_edge_node_catalog() {
    local _plan=$1 _m=${2:-} _host='' _address='' _public='' _reason=''
    # 仅 Argo 需要在 Bash 中探测临时域名与分离节点。调用方给出的模块仍需与计划核对。
    if [ -z "$_m" ]; then
        _m=$(jq -er '.module' <<< "$_plan") || return 1
    fi
    if [ "$_m" = argo ] && jq -e '.topologies.normal.static_eligible' <<< "$_plan" >/dev/null; then
        _host=$(_argo_domain) || _host=''
        _address=$(_edge_client_address argo "$_host") || return 1
        if [ -n "$_host" ] && _argo_xhttp_split_active "$_plan"; then
            if ! jq -e '.reality.pbk | type=="string" and length>0' <<< "$_G_STATE" >/dev/null; then
                _reason=missing_reality_public_key
            else
                _public=$(platform_get_realip) || _public=''
                _public="${_public#[}"; _public="${_public%]}"
                [ -n "$_public" ] || _reason=missing_public_address
            fi
        fi
    fi
    jq -ces --arg expected "$_m" --arg host "$_host" --arg address "$_address" \
        --arg public "$_public" --arg reason "$_reason" "$_ENC_CHECK"'
        def availability($why):
            {available:($why==""),reason:(if $why!="" then $why else null end)};
        select(length==2) | .[1] as $state | .[0] |
        select(.module==$expected and (.module|IN("argo","cforigin"))) |
        . as $p | .module as $m |
        (if $m=="cforigin" and .topologies.normal.static_eligible then
            ($state.cforigin.domain // "" | tostring) else $host end) as $host |
        (if $m=="cforigin" and .topologies.normal.static_eligible then
            ($state.cforigin.edge_address // $host | tostring | ltrimstr("[") | rtrimstr("]"))
         else $address end) as $address |
        (if .auth.vless_encryption and ((try ($state[$m].enc | valid_pair) catch false) | not)
         then "invalid_encryption_material" else "" end) as $material |
        (if .enabled!=true then "disabled"
         elif .topologies.normal.static_eligible!=true then "unsupported"
         else "enabled" end) as $status |
        (if $host=="" or $host=="null" then "missing_domain" else "" end) as $domain_error |
        {schema:1,module:$m,status:$status,auth:.auth,transport:.transport.kind,
         host:$host,path:.transport.client_path,nodes:[
            if $status=="enabled" then
                (.edge.profiles[] | {
                    id:($m+":normal:"+ .id),topology:"normal",address:$address,port:.port,
                    security:(if .tls then "tls" else "none" end),
                    availability:availability(if $domain_error!="" then $domain_error
                        elif $address=="" then "missing_address" else $material end)
                }),
                (if $p.topologies.split.static_eligible then {
                    id:($m+":split"),topology:"split",address:$public,port:$p.topologies.split.port,
                    security:"reality",
                    availability:availability(if $domain_error!="" then $domain_error else $reason end)
                } else empty end)
            else empty end
         ]}' <<< "$_plan
$_G_STATE"
}

# 只根据本次目录和导出方式决定候选节点，不读取状态或等待输入。
_edge_export_policy() {
    case "${1:-}" in menu|batch) ;; *) return 1 ;; esac
    jq -ce --arg mode "$1" '
        select(.schema==1 and (.nodes|type)=="array" and
            (.auth.protocol|IN("vless","trojan")) and
            (.auth.vless_encryption|type)=="boolean") |
        .auth as $auth |
        .nodes |= map(
            .decision = (
                if .availability.available==false and (.availability.reason|type)=="string" and
                    (.availability.reason|length)>0 then
                    {action:"skip",reason:.availability.reason}
                elif .availability.available!=true or .availability.reason!=null or
                    (.security|IN("tls","none","reality")|not) then
                    error("节点目录无效")
                elif $auth.protocol=="vless" and .security=="none" and ($auth.vless_encryption|not) then
                    {action:(if $mode=="menu" then "confirm" else "skip" end),reason:"plaintext_vless"}
                else {action:"export",reason:null} end
            )
        )' 2>/dev/null
}

# 只执行当前节点的决定。读取失败、空输入和非交互调用都不能视为同意。
_edge_export_accept() {
    local _mode=$1 _module=$2 _port=$3 _action=$4 _reason=$5 _choice=''
    case "$_action" in
        export) return 0 ;;
        confirm)
            [[ $_mode == menu && $_reason == plaintext_vless ]] || return 1
            prompt "[$_module ${6:-}] HTTP 节点是未加密的明文 VLESS，仍生成 HTTP:$_port 节点？(y/N): " _choice || return 1
            [[ $_choice = [yY] ]]
            return ;;
        skip)
            case "$_reason" in
                plaintext_vless) log_warn "VLESS Encryption 未启用，HTTP 节点是未加密的明文 VLESS；非交互导出跳过 HTTP:$_port" ;;
                invalid_encryption_material) log_warn "$_module 的 VLESS 加密参数缺失或无效" ;;
                missing_reality_public_key) log_warn 'Argo XHTTP 分离节点暂不可导出，缺少 Reality 公钥' ;;
                missing_public_address) log_warn 'Argo XHTTP 分离节点暂不可导出，无法获取公网地址' ;;
                missing_domain|missing_address) log_warn "$_module 节点暂不可导出，请检查域名和入口地址" ;;
                *) log_warn "$_module 节点暂不可导出，请检查节点配置" ;;
            esac ;;
    esac
    return 1
}
_edge_nodes() {
    local _m=$1 _mode=${2:-batch} _plan _catalog _rows _row _net _host _path _auth
    local _kind _address _port _security _action _reason _name _input _link _label _tls _stream _user=''
    if [ "$_m" = argo ]; then
        _plan=$(_argo_service_plan) || return 1
    else
        _plan=$(_edge_resolve_service_plan "$_m" <<< "$_G_STATE") || return 1
    fi
    _catalog=$(_edge_node_catalog "$_plan" "$_m") || return 1
    _catalog=$(_edge_export_policy "$_mode" <<< "$_catalog") || {
        log_error "$_m 节点导出策略解析失败"
        return 1
    }
    # 仅在内存中拆分字段。先收集行，保留标准输入给明文确认。
    _rows=$(jq -er '
        . as $c | .nodes[] |
        [$c.transport,$c.host,$c.path,$c.auth.protocol,
         .topology,.address,.port,.security,.decision.action,(.decision.reason // "")] |
        map(tostring | if test("[[:cntrl:]]") then error("节点字段含控制字符") else . end) |
        join("\u001f")' <<< "$_catalog") || return 1
    local -a _entries=() _records=()
    mapfile -t _entries <<< "$_rows"
    for _row in "${_entries[@]}"; do
        IFS=$'\x1f' read -r _net _host _path _auth _kind _address _port _security _action _reason <<< "$_row"
        _edge_export_accept "$_mode" "$_m" "$_port" "$_action" "$_reason" "$_address" || continue
        _input=''
        if [[ $_auth == vless && $_m == argo && $_net == xhttp && -z $_user ]]; then
            _user=$(_vless_client_user "$_m") || return 1
        fi
        if [ "$_auth" = trojan ]; then
            _kind=link
            _name=$(module_label "$_m")
            local _secret
            _secret=$(_argo_trojan_secret) || return 1
            _link=$(_argo_trojan_uri "$_address" "$_port" "$_security" "$_host" "$_secret") || return 1
        elif [ "$_kind" = split ]; then
            _name=Argo-XHTTP-Split
            if ! _stream=$(_argo_xhttp_client_stream split "$_path" "$_host" "$_plan") ||
               ! _input=$(_vless_client_input "$_m" "$_address" "$_port" "$_user" "$_stream") ||
               ! _link=$(_xhttp_link_from_outbound argo "$_input"); then
                log_warn 'Argo XHTTP 分离节点暂不可导出，请检查分离配置'
                continue
            fi
        else
            _kind=direct
            _tls=true
            _label="HTTPS-$_port"
            if [ "$_security" = none ]; then
                _tls=false
                _label="HTTP-$_port"
            fi
            _name="$(module_label "$_m") · ${_net^^} · $_label"
            _input=$(_edge_normal_input "$_m" "$_net" "$_path" "$_port" "$_tls" "$_host" "$_address" "$_user") || return 1
            case "$_net" in
                ws) _link=$(_enc_link_from_outbound "$_m" "$_input") || return 1 ;;
                xhttp) _link=$(_xhttp_link_from_outbound "$_m" "$_input") || return 1 ;;
                *) return 1 ;;
            esac
            _link+="-${_label}"
        fi
        _link=$(plugin_filter_links "$_m" <<< "$_link") && [ -n "$_link" ] || return 1
        if [ "$_mode" = menu ]; then
            _records+=("$_name" "$_link" "$_input" "$_kind")
        else
            _records+=("$_link")
        fi
    done
    [ "${#_records[@]}" -gt 0 ] || return 1
    # 整组渲染成功后才交给调用方，避免菜单暴露半组节点。
    if [ "$_mode" = menu ]; then
        [ -n "${3:-}" ] || return 1
        "$3" "${_records[@]}"
    else
        printf '%s\n' "${_records[@]}"
    fi
}
