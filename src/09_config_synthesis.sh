# 09 config synthesis
# ==============================================================================
_is_wild_listen() {
    case "${1:-}" in
        ::|0.0.0.0) return 0 ;;
        *) return 1 ;;
    esac
}
# 遍历插件注册表，收集所有 inbound → JSON 数组
config_build_inbounds() {
    plugin_collect_inbounds
}
_config_inbounds_valid() {
    jq -es 'length == 1 and (.[0] | type == "array" and length > 0 and
        all(.[]; type == "object" and (.protocol | type == "string" and test("\\S"))))' \
        <<< "$1" >/dev/null
}
config_synthesize() {
    local _ibs
    _edge_validate || return 1
    _ibs=$(config_build_inbounds) || return 1
    if [ "${1:-}" = apply ] && ! _config_inbounds_valid "$_ibs"; then
        log_error "请保留至少一个入站。如需暂停全部服务，请通过系统服务管理器停止 Xray。"
        return 1
    fi
    jq -e 'if type != "array" then error("invalid inbounds") else . end | {
        log: {loglevel:"none", access:"none", error:"none"},
        inbounds: .,
        outbounds: [{protocol:"freedom", settings:{domainStrategy:"AsIs"}}],
        policy: {
            levels: {"0": {connIdle:300, uplinkOnly:1, downlinkOnly:1,
                statsUserUplink:false, statsUserDownlink:false}},
            system: {statsInboundUplink:false, statsInboundDownlink:false}
        }
    }' <<< "$_ibs" || { log_error "config JSON 合成失败"; return 1; }
}
config_print_nodes() {
    [ "${_MENU_HIDE_LINKS:-0}" -eq 0 ] || return 0
    local _links
    _links=$(plugin_collect_links "${1:-}") || return 1

    if [ -z "${_links:-}" ]; then
        echo ""; log_warn "暂无可用节点"; return 1
    fi
    echo ""
    printf '%s\n' "${_links}" | while IFS= read -r _l; do
        _print_link "${_l}"
    done
    echo ""
}

