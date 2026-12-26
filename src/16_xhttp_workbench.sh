# XHTTP profiles, advanced settings and protocol workbench
# ==============================================================================
_unified_runtime_fn_or_plan() {
    local _runtime="$1" _plan_fn="$2"
    shift 2
    if [ "${_runtime}" -eq 1 ]; then
        "$@"
    else
        "${_plan_fn}"
    fi
}

_xhttp_validate_profile() {
    local _checked
    _checked=$(jq -ces '
        def require($path; condition):
            if condition then . else error("XHTTP 字段无效: " + $path) end;
        def checked(f): f as $_ | .;
        def only($allowed): type == "object" and (keys_unsorted - $allowed) == [];
        def port: type == "number" and floor == . and . >= 1 and . <= 65535;
        def bounds:
            if type == "number" then [., .]
            elif type == "string" and test("^[0-9]+(-[0-9]+)?$") then split("-") | map(tonumber)
            else [] end;
        def range($min): bounds as $v | ($v|length) > 0 and
            all($v[]; floor == . and . >= $min and . <= 2147483647) and $v[0] <= $v[-1];
        def xmux($path):
            require($path; only(["maxConcurrency","maxConnections","cMaxReuseTimes","hMaxRequestTimes","hMaxReusableSecs","hKeepAlivePeriod"])) |
            checked([to_entries[] | .key as $key | .value |
                require($path + "." + $key;
                    if $key == "hKeepAlivePeriod" then type == "number" and floor == . and . >= -1 and . <= 2147483647
                    else range(0) end)]) |
            require($path + ".maxConnections 与 " + $path + ".maxConcurrency 只能设置一项正值";
                ([.maxConcurrency, .maxConnections] | map(select((bounds | max // 0) > 0)) | length <= 1));
        def extra($path):
            require($path; type == "object") |
            require($path + ".downloadSettings（请改用 split.download）"; has("downloadSettings") | not) |
            checked((.xmux // {}) | xmux($path + ".xmux")) |
            require($path + ".xPaddingBytes"; if has("xPaddingBytes") then .xPaddingBytes | range(1) else true end) |
            require($path + ".scMaxEachPostBytes"; if has("scMaxEachPostBytes") then .scMaxEachPostBytes | range(1) else true end) |
            require($path + ".scMinPostsIntervalMs"; if has("scMinPostsIntervalMs") then .scMinPostsIntervalMs | . == -1 or range(0) else true end) |
            require($path + ".noGRPCHeader"; if has("noGRPCHeader") then .noGRPCHeader | type == "boolean" else true end);
        def download:
            require("split.download"; only(["address","port","network","security","tlsSettings","xhttpSettings","sockopt"])) |
            require("split.download.address"; (.address // "") | type == "string" and test("^[a-zA-Z0-9_.:\\[\\]-]*$")) |
            require("split.download.port"; .port == null or (.port | port)) |
            require("split.download.network"; (.network // "xhttp") == "xhttp") |
            require("split.download.security"; (.security // "tls") == "tls") |
            require("split.download.tlsSettings"; (.tlsSettings // {}) | type == "object" and (has("certificates") | not)) |
            require("split.download.sockopt"; (.sockopt // {}) | type == "object") |
            checked((.xhttpSettings // {}) |
                require("split.download.xhttpSettings"; only(["path","host","extra"])) |
                require("split.download.xhttpSettings.path"; (.path // "/argo") | type == "string" and startswith("/")) |
                require("split.download.xhttpSettings.host"; (.host // "") | type == "string") |
                checked((.extra // {}) | extra("split.download.xhttpSettings.extra")));
        (if length == 1 then .[0] else error("XHTTP 请输入一个 JSON 对象") end) |
        require("配置对象（允许 mode、server、client、split）"; only(["mode","server","client","split"])) |
        require("mode（auto、packet-up、stream-up 或 stream-one）"; .mode | IN(null,"auto","packet-up","stream-up","stream-one")) |
        checked(.server | if . == null then . else extra("server") end) |
        checked(.client | if . == null then . else extra("client") end) |
        checked(.split | if . == null then . else
            require("split（允许 port、mode、download）"; only(["port","mode","download"])) |
            require("split.port（1–65535 的整数）"; .port | port) |
            require("split.mode（auto、packet-up 或 stream-up）"; (.mode // "packet-up") | IN("auto","packet-up","stream-up")) |
            checked((.download // {}) | download) end)
    ' <<< "$1" 2>&1) || {
        case "${_checked}" in
            *': XHTTP '*) log_error "XHTTP ${_checked#*: XHTTP }" ;;
            *"parse error:"*) log_error "XHTTP JSON 语法无效" ;;
            *) log_error "无法校验 XHTTP JSON" ;;
        esac
        return 1
    }
    printf '%s\n' "${_checked}"
}

_xhttp_store_profile() {
    local _module="$1" _profile="$2" _old_split
    if [ "${_module}" = argo ]; then
        _argo_xhttp_check_profile_split "${_profile}" || return 1
        if jq -e '(.split | type) == "object" and .split.mode == null' <<< "${_profile}" >/dev/null; then
            _old_split=$(st_get '.argo.xhttp.split') || return 1
            _old_split=${_old_split:-null}
            _profile=$(jq -c --rawfile old <(printf '%s' "${_old_split}") '($old | fromjson) as $old |
                .split.mode = (if ($old | type) == "object" then ($old.mode // "packet-up") else "auto" end)
            ' <<< "${_profile}") || return 1
        fi
    fi
    st_set '.[$inbound_id].xhttp = $profile' --arg inbound_id "${_module}" --argjson profile "${_profile}"
}

_xhttp_apply_profile() {
    local _module="$1" _profile="$2"
    _xhttp_store_profile "${_module}" "${_profile}" || return 1
    if { [ "${_module}" = reality ] && [ "$(st_get '.reality.network')" != xhttp ]; } ||
       { [ "${_module}" = ff ] && [ "$(st_get '.ff.protocol')" != xhttp ]; }; then
        st_persist
    elif [ "$(st_get '.[$inbound_id].enabled' --arg inbound_id "${_module}")" = true ]; then
        _commit_inner
    else
        st_persist
    fi
}

_argo_xhttp_check_split_port() {
    local _port="$1" _old_port="$2"
    if [ "${_port}" = "$(port_of argo)" ] || [ "${_port}" = "$(port_of reality)" ]; then
        log_error "split.port：REALITY 上行端口 ${_port} 须与 Argo 回源和 Reality 端口不同"
        return 1
    fi
    [ "${_port}" != "${_old_port}" ] || return 0
    if port_mgr_in_use "${_port}"; then
        log_error "split.port：REALITY 上行端口已被占用（${_port}）"
        return 1
    elif [ "$?" != 1 ]; then
        log_error "split.port：无法确认 TCP/${_port} 是否空闲"
        return 1
    fi
}

_argo_xhttp_check_profile_split() {
    local _port _old_port=''
    _port=$(jq -r '.split.port // empty' <<< "$1") || return 1
    [ -n "${_port}" ] || return 0
    [ "$(st_get '.reality.enabled')" = true ] || { log_error "split.port：请先启用本机 Reality"; return 1; }
    if _argo_xhttp_split_active; then _old_port=$(st_get '.argo.xhttp.split.port'); fi
    _argo_xhttp_check_split_port "${_port}" "${_old_port}"
}

_xhttp_set_profile() {
    local _module="$1" _runtime="$2" _raw="$3" _profile=null _invalid _mode _label
    _label=$(module_label "${_module}")
    if [ "${_raw}" != null ]; then
        _profile=$(_xhttp_validate_profile "${_raw}") || return 1
        _invalid=$(jq -r --arg id "${_module}" '
            if $id != "argo" and has("split") then "split（仅 Argo 支持）"
            else ["server","client"][] as $side | (.[$side] // {}) | keys[] as $key |
                select($key | IN("path", "mode", "host", "extra", "xhttpModeH3")) | "\($side).\($key)"
            end
        ' <<< "${_profile}") || return 1
        [ -z "${_invalid}" ] || { log_error "${_label} XHTTP 保留字段: ${_invalid}"; return 1; }
        if [ "${_module}" != argo ]; then
            _mode=$(st_get '.[$id].xhttp.mode // "auto"' --arg id "${_module}") || return 1
            _profile=$(jq -ce --arg mode "${_mode}" '.mode //= $mode' <<< "${_profile}") || return 1
        fi
    fi
    if [ "${_runtime}" = 1 ]; then
        _transaction_run "更新 ${_label} XHTTP" _xhttp_apply_profile "${_module}" "${_profile}" || return 1
        log_ok "${_label} XHTTP 配置已保存"
    else
        _xhttp_store_profile "${_module}" "${_profile}" || return 1
        log_ok "${_label} XHTTP 已写入安装计划"
    fi
}

_argo_xhttp_set_profile() { _xhttp_set_profile argo "$@"; }

_argo_xhttp_render_status() {
    jq -r --rawfile server <(printf '%s' "$(_xhttp_server_extra argo)") --arg legacy "$(xpad_of argo)" '($server | fromjson) as $server |
        ((.client // {}) | .xmux // {}) as $xmux |
        "模式 \(.mode // "auto") · Padding \(
            if .server == null and $legacy == "true" then "旧版设置"
            else $server.xPaddingBytes // "Xray 默认" end)" +
        (if .server == null and $legacy == "true" and $server.xPaddingBytes != null then
            "（\($server.xPaddingBytes)）" else "" end),
        "XMUX \(if ($xmux | length) == 0 then "Xray 默认" else $xmux | tojson end)",
        (if .split == null then "上下行分离 已关闭"
         else "REALITY 上行 TCP \(.split.port) · \(.split.mode // "packet-up") / Cloudflare TLS 下行" end)
    ' <<< "$(st_get '.argo.xhttp // {}')"
}

_xhttp_edit_advanced() {
    local _module="$1" _runtime="$2" _current _draft
    _current=$(_xhttp_saved_profile "${_module}" | jq -c '. // {}') || return 1
    printf '当前 XHTTP JSON: %s\n' "${_current}"
    while prompt '编辑单行 JSON（可直接粘贴，回车或 0 返回）: ' _draft '' && [ -n "${_draft}" ]; do
        [ "${_draft}" != 0 ] || return 0
        if "_${_module}_xhttp_set_profile" "${_runtime}" "${_draft}"; then
            return 0
        fi
    done
}

_xhttp_edit_field() {
    local _module="$1" _runtime="$2" _field="$3" _label="$4" _raw _profile _server
    _server=$(_xhttp_server_extra "${_module}") || return 1
    while prompt "${_label}（空行返回）: " _raw '' && [ -n "${_raw}" ]; do
        _profile=$(_xhttp_saved_profile "${_module}" | jq -c '($server | fromjson) as $server |
            ($path | split(".")) as $field | (. // {}) |
            if $field[0] == "server" then .server //= $server
            elif $field[0] == "client" then .client //= {} | .client.xmux //= {}
            else . end |
            if $value == "-" and $path == "mode" and $inbound_id != "argo" then .mode = "auto"
            elif $value == "-" and $path != "split.port" then delpaths([$field])
            else setpath($field; if ($value | test("^[0-9]+$")) then $value | tonumber else $value end) end
        ' --arg inbound_id "${_module}" --arg path "${_field}" --rawfile value <(printf '%s' "${_raw}") --rawfile server <(printf '%s' "${_server}"))
        if "_${_module}_xhttp_set_profile" "${_runtime}" "${_profile}"; then
            return 0
        fi
    done
}

_xhttp_edit_common() {
    local _module="$1" _runtime="$2" _choice _field _label _last=6
    while true; do
        log_title "══ $(module_label "${_module}") XHTTP 常用参数 ══"
        "_${_module}_xhttp_render_status"
        _hr
        _menu_print_action 1 "传输模式"
        _menu_print_action 2 "Padding 字节范围"
        _menu_print_action 3 "XMUX 最大连接数"
        _menu_print_action 4 "XMUX 最大并发数"
        _menu_print_action 5 "XMUX 每连接请求数"
        _menu_print_action 6 "XMUX 连接复用时长（秒）"
        _menu_print_back
        prompt "请选择常用参数 (0-${_last}): " _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _field=mode; _label='auto、packet-up、stream-up 或 stream-one' ;;
            2) _field=server.xPaddingBytes; _label='Padding 字节数或范围，如 128-768' ;;
            3) _field=client.xmux.maxConnections; _label='最大连接数或范围' ;;
            4) _field=client.xmux.maxConcurrency; _label='最大并发数或范围' ;;
            5) _field=client.xmux.hMaxRequestTimes; _label='每连接请求数或范围，如 600-900' ;;
            6) _field=client.xmux.hMaxReusableSecs; _label='连接复用时长或范围，如 1800-3000' ;;
            *) log_error "无效选项，请按提示输入"; continue ;;
        esac
        _xhttp_edit_field "${_module}" "${_runtime}" "${_field}" "${_label}，输入 - 恢复该项默认值"
    done
}

_argo_split_summary() {
    local _port _mode
    _port=$(st_get '.argo.xhttp.split.port // empty')
    _mode=$(st_get '.argo.xhttp.split.mode // "packet-up"')
    if [ -n "${_port}" ]; then
        printf '已配置 · %s · TCP/%s' "${_mode}" "${_port}"
    else
        printf '未配置'
    fi
}

_argo_split_menu() {
    local _runtime="$1" _choice _saved _profile
    if [ "$(st_get '.argo.protocol')" != xhttp ] || [ "$(st_get '.argo.auth_protocol')" != vless ]; then
        log_warn '上下行分离需要 Argo VLESS XHTTP'
        return 1
    fi
    while true; do
        _saved=$(st_get '.argo.xhttp.split | type')
        log_title 'Argo / 上下行分离'
        printf '  %s\n' "$(_argo_split_summary)"
        if [ "${_saved}" = object ]; then
            _menu_print_action 1 '关闭上下行分离'
            _menu_print_action 2 '修改上行模式'
            _menu_print_action 3 '修改 REALITY 上行端口'
        else
            _menu_print_action 1 '启用上下行分离，设置 REALITY 上行端口'
        fi
        _menu_print_back
        prompt '选择分离设置: ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) if [ "${_saved}" = object ]; then
                   _profile=$(_xhttp_saved_profile argo | jq -c 'del(.split)')
                   _argo_xhttp_set_profile "${_runtime}" "${_profile:-null}" || true
               else
                   _xhttp_edit_field argo "${_runtime}" split.port 'REALITY 上行端口（独立于现有 Reality）'
               fi ;;
            2) [ "${_saved}" = object ] || { log_error '请先配置上下行分离'; continue; }
               _xhttp_edit_field argo "${_runtime}" split.mode '上行模式（auto、packet-up 或 stream-up）' ;;
            3) [ "${_saved}" = object ] || { log_error '请先配置上下行分离'; continue; }
               _xhttp_edit_field argo "${_runtime}" split.port 'REALITY 上行端口（独立于现有 Reality）' ;;
            *) log_error '无效分离设置' ;;
        esac
    done
}

_argo_xhttp_menu() {
    local _runtime="$1" _choice _profile
    if [ "$(st_get '.argo.protocol')" != xhttp ] || [ "$(st_get '.argo.auth_protocol')" != vless ]; then
        log_warn '高级设置需要 Argo VLESS XHTTP'
        return 1
    fi
    while true; do
        log_title 'Argo · 高级设置（XHTTP）'
        _argo_xhttp_render_status
        _hr
        _menu_print_action 7 '逐项编辑模式、Padding 和 XMUX'
        _menu_print_action 2 '编辑 Extra 与下行覆盖 JSON'
        _menu_print_action 1 '恢复默认模式和 Extra，保留分离配置'
        _menu_print_action 5 '恢复旧版 xPadding 配置'
        _menu_print_action 8 '切换旧版 xPadding'
        _menu_print_back
        prompt '选择高级设置: ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _profile=$(_xhttp_saved_profile argo | jq -c '. // {} | del(.mode) | .server={} | .client={}')
               _argo_xhttp_set_profile "${_runtime}" "${_profile}" || true ;;
            2) log_info 'JSON 字段：mode、server、client、split（port/mode/download）'
               _xhttp_edit_advanced argo "${_runtime}" ;;
            5) _profile=$(_xhttp_saved_profile argo | jq -c 'if .split then {split} else null end')
               _argo_xhttp_set_profile "${_runtime}" "${_profile}" || true ;;
            7) _xhttp_edit_common argo "${_runtime}" ;;
            8) _xhttp_legacy_padding argo "${_runtime}" ;;
            *) log_error '无效高级设置' ;;
        esac
    done
}

_xhttp_legacy_padding() {
    local _module="$1" _runtime="$2"
    if [ "$(st_get '.[$id].xhttp.server | type' --arg id "${_module}")" = object ]; then
        log_info '当前 Padding 由 Extra 管理。可编辑 Padding 或恢复旧版设置。'
        return 0
    fi
    _unified_runtime_fn_or_plan "${_runtime}" "install_plan_${_module}_toggle_xpad" \
        _menu_toggle_xpad "${_module}" "$(module_label "${_module}")"
}

unified_menu_argo() {
    _workpage argo "${1:-install}"
}

unified_menu_freeflow() {
    _workpage ff "${1:-install}"
}

unified_menu_reality() {
    _workpage reality "${1:-install}"
}

unified_menu_vltcp() {
    _workpage vltcp "${1:-install}"
}

unified_menu_vlquic() {
    _workpage vlquic "${1:-install}"
}

_reality_xhttp_set_profile() { _xhttp_set_profile reality "$@"; }
_ff_xhttp_set_profile() { _xhttp_set_profile ff "$@"; }
_vlquic_xhttp_set_profile() { _xhttp_set_profile vlquic "$@"; }

_ff_xhttp_render_status() { _xhttp_render_status_with_legacy_padding ff; }

_vlquic_xhttp_render_status() {
    jq -r '
        "  当前模式 \(.mode // "auto") · Padding \(.server.xPaddingBytes // "Xray 默认")",
        "  XMUX \(if (.client.xmux // {} | length) == 0 then "Xray 默认" else .client.xmux | tojson end) · HTTP/3 (UDP)"
    ' <<< "$(st_get '.vlquic.xhttp // {}')"
}

_reality_xhttp_render_status() { _xhttp_render_status_with_legacy_padding reality; }

_xhttp_render_status_with_legacy_padding() {
    local _module="$1" _server
    _server=$(_xhttp_server_extra "${_module}") || return 1
    jq -r --rawfile server <(printf '%s' "${_server}") --arg legacy "$(xpad_of "${_module}")" '($server | fromjson) as $server |
        "  当前模式 \(.mode // "auto") · Padding \(
            if .server == null and $legacy == "true" then "旧版设置"
            else $server.xPaddingBytes // "Xray 默认" end)",
        "  XMUX \(if (.client.xmux // {} | length) == 0 then "Xray 默认" else .client.xmux | tojson end)"
    ' <<< "$(st_get '.[$id].xhttp // {}' --arg id "${_module}")"
}

_cforigin_xhttp_set_profile() { _xhttp_set_profile cforigin "$@"; }

_cforigin_xhttp_render_status() {
    jq -r --arg edge_h3 "$(st_get '.cforigin.edge_h3')" '
        "  当前模式 \(.mode // "auto") · Padding \(.server.xPaddingBytes // "Xray 默认")",
        "  XMUX \(if (.client.xmux // {} | length) == 0 then "Xray 默认" else .client.xmux | tojson end)",
        "  Edge HTTP/3 \(if $edge_h3 == "true" then "已启用（实验性）" else "已关闭" end)"
    ' <<< "$(st_get '.cforigin.xhttp // {}')"
}

_direct_xhttp_menu() {
    local _module="$1" _runtime="$2" _transport="$3" _choice _mode _profile _input _label
    _label=$(module_label "${_module}")
    [ "${_transport}" = xhttp ] || { log_warn "请先选择 ${_label} 的 XHTTP 传输"; return 1; }
    while true; do
        log_title "${_label} · 高级设置（XHTTP）"
        "_${_module}_xhttp_render_status"
        _hr
        _menu_print_action 1 "选择传输模式"
        _menu_print_action 2 "编辑服务端和客户端 Extra JSON"
        case "${_module}" in
            ff|reality) _menu_print_action 3 '切换旧版 xPadding' ;;
            cforigin) _menu_print_action 3 '切换 Cloudflare Edge HTTP/3' ;;
        esac
        _menu_print_action 4 "恢复 auto 和默认 Extra"
        _menu_print_action 5 "逐项编辑常用参数"
        _menu_print_back
        prompt "选择高级设置: " _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1)
                while prompt '传输模式（1 stream-one，2 auto，3 packet-up，4 stream-up，0 返回）: ' _input; do
                    case "${_input}" in
                        1) _mode=stream-one; break ;;
                        2) _mode=auto; break ;;
                        3) _mode=packet-up; break ;;
                        4) _mode=stream-up; break ;;
                        0|'') continue 2 ;;
                        *) log_error '请输入 1–4 选择传输模式' ;;
                    esac
                done
                [ -n "${_input}" ] || return 0
                _profile=$(_xhttp_saved_profile "${_module}" | jq -c --arg mode "${_mode}" '.mode = $mode')
                "_${_module}_xhttp_set_profile" "${_runtime}" "${_profile}" || true ;;
            2)
                log_info 'JSON 字段: mode, server（入站 Extra）, client（客户端 Extra）'
                _xhttp_edit_advanced "${_module}" "${_runtime}"
                continue ;;
            3) case "${_module}" in
                   ff|reality) _xhttp_legacy_padding "${_module}" "${_runtime}" ;;
                   cforigin) _unified_runtime_fn_or_plan "${_runtime}" install_plan_cforigin_toggle_edge_h3 module_dispatch cforigin toggle_edge_h3 || true ;;
                   *) log_error '无效高级设置' ;;
               esac ;;
            4) "_${_module}_xhttp_set_profile" "${_runtime}" null || true ;;
            5) _xhttp_edit_common "${_module}" "${_runtime}"; continue ;;
            *) log_error "请输入 0–5 选择操作" ;;
        esac
    done
}

_cforigin_xhttp_menu() {
    _direct_xhttp_menu cforigin "$1" "$(st_get '.cforigin.protocol')"
}

unified_menu_cforigin() {
    _workpage cforigin "${1:-install}"
}

unified_menu_socks() {
    _workpage socks "${1:-install}"
}

unified_menu_ss2022() {
    _workpage ss2022 "${1:-install}"
}

unified_menu_http() {
    _workpage http "${1:-install}"
}

