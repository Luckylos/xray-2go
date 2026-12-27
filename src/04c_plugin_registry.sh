# 04C Plugin Registry
# ==============================================================================
# 可选能力独立于必需的 inbound/link/ports/enabled 接口。
_plugin_has_capability() {
    local _fn="_plg_${1}_capabilities" _caps
    declare -F "$_fn" >/dev/null && _caps=$("$_fn") && [[ " $_caps " == *" $2 "* ]]
}
# 调用插件方法
plugin_call() {
    local _name="$1" _method="$2"; shift 2
    local _fn="_plg_${_name}_${_method}"
    declare -f "${_fn}" >/dev/null 2>&1 \
        || { log_error "插件方法未找到: ${_fn}"; return 1; }
    case "$_method" in
        inbound|link)
            if _plugin_has_capability "$_name" encryption && _enc_enabled "$_name"; then
                if [ "$_method" = inbound ]; then _enc_inbound "$_name" "$_fn"; return; fi
                "_plg_${_name}_enabled" >/dev/null || return 0
                _enc_link "$_name"
                return
            fi ;;
    esac
    "${_fn}" "$@"
}
plugin_filter_links() {
    local _name="$1" _line _invalid=0 _uri='^[a-zA-Z][a-zA-Z0-9+.-]*://[^[:space:][:cntrl:]]+$'
    while IFS= read -r _line; do
        [ -n "${_line}" ] || continue
        if [[ "${_line}" =~ ${_uri} ]]; then
            printf '%s\n' "${_line}"
        else
            _invalid=1
        fi
    done
    if [ "${_invalid}" -eq 1 ]; then
        log_warn "插件 ${_name} 返回了无效的分享链接格式"
    fi
}
_plugin_snapshot_stamp() {
    printf '%s|%s' "${_PLUGIN_REGISTRY[*]}" "${_G_STATE}"
}
# 只隔离插件调用。全部规则通过后才交给调用方的局部变量 _rules。
_plugin_port_rules() {
    local _name="$1" _ports _rule _port _proto _valid=''
    _ports=$(plugin_call "${_name}" ports) || { log_error "插件 ports 失败: ${_name}"; return 1; }
    while IFS= read -r _rule; do
        [ -n "${_rule}" ] || continue
        _port="${_rule%/*}"
        _proto="${_rule#*/}"
        [[ "${_rule}" == */* ]] || _proto=tcp
        if [[ ! "${_port}" =~ ^[0-9]+$ ]] || [[ "${_proto}" != tcp && "${_proto}" != udp ]]; then
            log_error "插件端口格式无效: ${_name}"
            return 1
        fi
        _valid+="$_port/$_proto"$'\n'
    done <<< "${_ports}"
    _rules=$_valid
}
_plugin_unchanged_builtin() {
    local _code
    [[ -n ${_BUILTIN_CODE[$1]:-} && -n ${_PLUGIN_FUNCTIONS[$1]:-} ]] &&
        _code=$(declare -f -- ${_PLUGIN_FUNCTIONS[$1]}) && [[ $_code == "${_BUILTIN_CODE[$1]}" ]]
}

# 只有未改动的内置实现可根据 enabled=false 跳过。外部插件始终自行判断。
_plugin_candidates() {
    local _disabled _id _all_verified=false
    _plugin_builtins_unchanged && _all_verified=true
    _candidates=()
    _disabled=$(jq -r '[to_entries[]|select(.value|type=="object")|
        select(.value.enabled==false)|.key|select(test("^[a-z0-9_]+$"))]|join(" ")' <<< "$_G_STATE") || return 1
    for _id in "${_PLUGIN_REGISTRY[@]}"; do
        if [[ " $_disabled " == *" $_id "* && " ${_BUILTIN_PLUGINS[*]} " == *" $_id "* ]] &&
           { [[ $_all_verified == true ]] || _plugin_unchanged_builtin "$_id"; }; then
            continue
        fi
        _candidates+=("$_id")
    done
}
_plugin_snapshot_rebuild() {
    local _uuid_check _name _rules _ibs='' _ib _rows _port _listen _proto _transports _key _socket _wild
    local -A _used_ports=() _used_wild_ports=() _used_exact_keys=()
    _PLUGIN_SNAPSHOT_STAMP=""
    _uuid_check=$(st_get '.uuid') || return 1
    if ! val_uuid "${_uuid_check}" >/dev/null 2>&1; then
        log_error "UUID 格式异常，拒绝生成插件快照"
        return 1
    fi
    # 内部网站只参与 TCP 冲突检查，不向防火墙申报，也不要求它空闲。
    local _site
    _site=$(_reality_site_port) || return 1
    if [ -n "$_site" ] && [ "$(st_get '.reality.enabled')" = true ]; then
        _reality_site_domain "$(st_get '.reality.sni')" || return 1
        _used_wild_ports["$_site/tcp"]=1
    fi
    _PLUGIN_SNAPSHOT_PORTS=""

    local -a _candidates=()
    _plugin_candidates || return 1
    for _name in "${_candidates[@]}"; do
        _plugin_port_rules "$_name" || return 1
        _PLUGIN_SNAPSHOT_PORTS+="$_rules"

        _ib=$(plugin_call "${_name}" inbound 2>/dev/null) || {
            log_error "插件 inbound 失败: ${_name}"; return 1; }
        [ -n "${_ib}" ] || continue

        _rows=$(jq -c 'if type == "array" then .[] else . end' <<< "${_ib}") || {
            log_error "inbounds 组装失败: ${_name}"; return 1; }
        [ -n "${_rows}" ] || continue
        while IFS= read -r _ib; do
            _port=$(jq -r '.port // empty' <<< "${_ib}") || return 1
            _listen=$(jq -r '.listen // "0.0.0.0"' <<< "${_ib}") || return 1
            if [ -n "${_port}" ]; then
                # 未在插件中声明的监听（例如本地回源）按 TCP 处理。
                _transports=$(awk -F/ -v port="${_port}" '$1 == port {print $2}' <<< "$_rules" | sort -u) || return 1
                _wild=0
                _is_wild_listen "${_listen}" && _wild=1
                for _proto in ${_transports:-tcp}; do
                    _socket="${_port}/${_proto}"
                    _key="${_listen}:${_socket}"
                    if [ -n "${_used_wild_ports[$_socket]:-}" ] || [ -n "${_used_exact_keys[$_key]:-}" ] ||
                       { [ "$_wild" = 1 ] && [ -n "${_used_ports[$_socket]:-}" ]; }; then
                        log_error "端口冲突: ${_key}，插件 [${_name}] 与已启用入站冲突"
                        return 1
                    fi
                    _used_ports["${_socket}"]=1
                    if [ "$_wild" = 1 ]; then
                        _used_wild_ports["${_socket}"]=1
                    else
                        _used_exact_keys["${_key}"]=1
                    fi
                done
            fi
        done <<< "${_rows}"
        _ibs+="${_rows}"$'\n'
    done

    _PLUGIN_SNAPSHOT_INBOUNDS=$(jq -s '.' <<< "$_ibs") || {
        log_error "inbounds 组装失败"; return 1; }
    _PLUGIN_SNAPSHOT_STAMP=$(_plugin_snapshot_stamp)
}
_plugin_snapshot_ensure() {
    local _stamp
    _stamp=$(_plugin_snapshot_stamp)
    if [ "${_PLUGIN_SNAPSHOT_STAMP}" != "${_stamp}" ]; then
        _plugin_snapshot_rebuild || return 1
    fi
}
plugin_collect_ports_raw() {
    local _name _rules
    if [ "${1:-}" = preview ]; then
        local -a _candidates=()
        _plugin_candidates || return 1
        for _name in "${_candidates[@]}"; do
            _plugin_port_rules "$_name" || return 1
            printf '%s' "$_rules" || return 1
        done
        return 0
    fi
    _plugin_snapshot_ensure || return 1
    printf '%s' "${_PLUGIN_SNAPSHOT_PORTS}"
}
plugin_is_loaded() {
    local _name
    for _name in "${_PLUGIN_REGISTRY[@]}"; do
        [ "${_name}" = "$1" ] && return 0
    done
    return 1
}
plugin_collect_links() {
    if [ -z "${_export_ip_file:-}" ]; then
        _with_export_address _plugin_collect_links "$@"
    else
        _plugin_collect_links "$@"
    fi
}
_plugin_collect_module_links() {
    local _links
    plugin_call "$1" enabled >/dev/null || return 0
    if _edge_nodes_supported "$1"; then
        _edge_nodes "$1"
    else
        _links=$(plugin_call "$1" link) || return 1
        plugin_filter_links "$1" <<< "$_links"
    fi
}
_plugin_collect_links() {
    local _mod="${1:-}" _name
    if [ -n "${_mod}" ]; then
        plugin_is_loaded "${_mod}" || return 0
        _plugin_collect_module_links "${_mod}"
        return
    fi
    local -a _candidates=()
    _plugin_candidates || return 1
    for _name in "${_candidates[@]}"; do
        _plugin_collect_module_links "$_name" || continue
    done
}
plugin_collect_inbounds() {
    _plugin_snapshot_ensure || return 1
    printf '%s' "${_PLUGIN_SNAPSHOT_INBOUNDS}"
}

