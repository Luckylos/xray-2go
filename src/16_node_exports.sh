# Node catalog interaction and format export
# ==============================================================================
module_show_nodes() {
    module_show_action all
}

module_nodes_show() {
    if check_xray >/dev/null 2>&1; then
        config_print_nodes
        cforigin_print_cloudflare_hint
        return 0
    fi
    log_warn "Xray-2go 未安装或未运行"
    return 1
}

_menu_node_health() {
    case "${_MENU_STATE:-unknown}" in
        failed|stopped) printf '  可导出已保存配置，当前服务未运行。\n' ;;
        unknown) printf '  Xray 状态未知，以下节点根据已保存配置生成。\n' ;;
    esac
}

_argo_xhttp_mihomo_warn_differences() {
    local _outbound="${1:-}" _warnings
    [ -n "$_outbound" ] || _outbound=$(_argo_xhttp_export_json split) || return 1
    _warnings=$(jq -r "$_CLIENT_INPUT"'
        client_input | .stream as $stream |
        $stream.xhttpSettings.extra.downloadSettings as $down |
        [if $down.xhttpSettings.extra.xPaddingBytes != null and
             $down.xhttpSettings.extra.xPaddingBytes != $stream.xhttpSettings.extra.xPaddingBytes
         then "Mihomo 下行没有独立 Padding，会继承上行值" else empty end,
         if ([$down | .. | objects | select(has("sockopt"))] | length) > 0 then
             "Mihomo 下行没有独立 sockopt，拨号设置由上下行共享"
         else empty end,
         if ($down.xhttpSettings.extra.xmux | type) == "object" and
            ($stream.xhttpSettings.extra.xmux | type) != "object"
         then "Mihomo 1.19.34 下行复用设置需要上行同时提供 reuse-settings 才会启用管理器"
         else empty end] | .[]
    ' <<< "${_outbound}") || return 1
    [ -n "${_warnings}" ] || return 0
    while IFS= read -r _warning; do [ -z "${_warning}" ] || log_warn "${_warning}"; done <<< "${_warnings}"
}

_argo_xhttp_export_mihomo() {
    local _outbound="${1:-}"
    [ -n "${_outbound}" ] || _outbound=$(_argo_xhttp_export_json split) || return 1
    _render_split_mihomo "$_outbound"
}

_menu_node_formats() {
    local _node="$1" _choice _kind _input
    _kind="${_node_kinds[_node]}"
    _input="${_node_inputs[_node]}"
    if [ "${_kind}" = link ]; then
        log_title "${_node_names[_node]} · 分享链接"
        printf '%s\n' "${_node_links[_node]}"
        case ${_node_links[_node]} in
            *@127.*|*@\[::1\]:*) log_info '回环地址仅供本机使用，远程连接需要另行映射' ;;
        esac
        _pause
        return 0
    fi
    while true; do
        log_title "${_node_names[_node]}"
        _menu_node_health
        _menu_print_action 1 'Xray 出站 JSON'
        if [ "${_kind}" = split ]; then
            _menu_print_action 2 'Mihomo provider'
        else
            _menu_print_action 2 'Mihomo YAML'
        fi
        _menu_print_back
        prompt '选择格式 (0-2): ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _render_xray "$_input" || log_error '无法生成 Xray 出站' ;;
            2) if [ "${_kind}" = split ]; then
                   _argo_xhttp_mihomo_warn_differences "${_input}" || log_warn '无法检查 Mihomo 下行覆盖差异'
                   _render_split_mihomo "${_input}" || log_error '无法生成 Mihomo provider'
               else
                   _outbound_to_mihomo "${_node_names[_node]}" "${_input}" ||
                       log_error '无法生成 Mihomo YAML'
               fi ;;
            *) log_error '无效格式编号'; continue ;;
        esac
        _pause
    done
}

_menu_nodes() { _with_export_address _menu_nodes_inner "$@"; }

# 菜单独占这四个数组。按名称、URI、客户端输入、格式类型成组追加。
_menu_nodes_append() {
    (( $# > 0 && $# % 4 == 0 )) || return 1
    while (( $# )); do
        _node_names+=("$1")
        _node_links+=("$2")
        _node_inputs+=("$3")
        _node_kinds+=("$4")
        shift 4
    done
}

_menu_nodes_inner() {
    local _filter="${1:-}" _module _links _link _name _direct _choice _index _count _total _outbound
    local -a _node_names=() _node_links=() _node_inputs=() _node_kinds=() _unavailable=()
    local -a _candidates=()
    _plugin_candidates || return 1
    for _module in "${_candidates[@]}"; do
        [ -z "${_filter}" ] || [ "${_module}" = "${_filter}" ] || continue
        plugin_call "${_module}" enabled >/dev/null || continue
        if _edge_nodes_supported "$_module"; then
            _edge_nodes "$_module" menu _menu_nodes_append || _unavailable+=("$(module_label "$_module")")
            continue
        fi
        _direct=false
        case "${_module}" in
            ff) [ "$(st_get '.ff.protocol')" != xhttp ] || _direct=true ;;
            reality) [ "$(st_get '.reality.network')" != xhttp ] || _direct=true ;;
            vlquic) _direct=true ;;
        esac
        if [ "$_direct" = true ]; then
            _name=$(module_label "${_module}")
            if ! _outbound=$("_${_module}_xhttp_export_json" direct 2>/dev/null) ||
               ! _link=$(_xhttp_link_from_outbound "${_module}" "${_outbound}") ||
               ! _link=$(plugin_filter_links "${_module}" <<< "${_link}") || [ -z "${_link}" ]; then
                _unavailable+=("${_name}")
                continue
            fi
            _menu_nodes_append "$_name" "$_link" "$_outbound" direct || return 1
            continue
        fi
        _outbound=''
        if _plugin_has_capability "$_module" encryption && _enc_enabled "$_module"; then
            if ! _outbound=$(_enc_outbound "$_module") ||
                ! _links=$(_enc_link_from_outbound "$_module" "$_outbound" | plugin_filter_links "$_module") ||
                [ -z "$_links" ]; then
                _unavailable+=("$(module_label "$_module")")
                continue
            fi
        # 本轮已核对 enabled，单独捕获 link 的退出码后再过滤，失败时丢弃部分输出。
        elif ! _links=$(plugin_call "$_module" link 2>/dev/null) ||
             ! _links=$(plugin_filter_links "$_module" <<< "$_links" 2>/dev/null) ||
             [ -z "$_links" ]; then
            _unavailable+=("$(module_label "${_module}")")
            continue
        fi
        _count=0
        while IFS= read -r _link; do
            _count=$((_count + 1))
            _name="$(module_label "${_module}")"
            [ "${_count}" -eq 1 ] || _name+=" · ${_count}"
            if [ -n "$_outbound" ]; then
                _menu_nodes_append "$_name" "$_link" "$_outbound" direct || return 1
            else
                _menu_nodes_append "$_name" "$_link" "" link || return 1
            fi
        done <<< "${_links}"
    done
    _total=${#_node_links[@]}
    if [ "${#_unavailable[@]}" -gt 0 ]; then
        log_warn "无法生成节点，请检查必填配置和服务器地址：${_unavailable[*]}"
    fi
    if [ "${_total}" -eq 0 ]; then
        _menu_node_health
        [ "${#_unavailable[@]}" -ne 0 ] || log_info '没有已启用的入站'
        _pause
        return 0
    fi
    log_title '节点链接'
    _menu_node_health
    for _link in "${_node_links[@]}"; do _print_link "${_link}"; done
    if [ "${_total}" -eq 1 ]; then _menu_node_formats 0; return; fi
    while true; do
        log_title '节点高级格式'
        _menu_node_health
        for _index in "${!_node_names[@]}"; do
            _menu_print_action "$((_index + 1))" "${_node_names[_index]} · ${_node_links[_index]%%://*} · 已启用"
        done
        _menu_print_back
        prompt '选择节点 (0 返回): ' _choice || return 0
        if [ "${_choice}" = 0 ]; then return 0
        elif _menu_index_valid "${_choice}" "${_total}"; then
            _menu_node_formats "$((_choice - 1))"
        else
            log_error '无效节点编号'
        fi
    done
}

