# State ownership: in-memory state, schema, recovery, and persistence.
_G_STATE=""
_G_STATE_DISK=""
_G_STATE_BASE=""
_CFORIGIN_ISSUE=()
_VLQUIC_ISSUE=()
readonly _STATE_DEFAULT='{
  "uuid": "",
  "ports": {
    "argo":    18888,
    "ff":      80,
    "reality": 443,
    "vltcp":   1234,
    "vlquic":  443,
    "cforigin": 28888,
    "socks":   1080,
    "http":    1081,
    "ss2022": 8388
  },
  "argo": {
    "enabled":  true,
    "protocol": "ws",
    "auth_protocol": "vless",
    "trojan_password": "",
    "mode":     "fixed",
    "domain":   null,
    "token":    null
  },
  "ff": {
    "enabled":  false,
    "protocol": "none",
    "path":     "/"
  },
  "reality": {
    "enabled": false,
    "sni":     "addons.mozilla.org",
    "network": "tcp",
    "pbk":     null,
    "pvk":     null,
    "sid":     null
  },
  "vltcp": {
    "enabled": false,
    "listen":  "0.0.0.0"
  },
  "socks": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "user":    "xray2go",
    "pass":    "xray2go"
  },
  "http": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "user":    "xray2go",
    "pass":    "xray2go"
  },
  "ss2022": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "method":  "2022-blake3-aes-256-gcm",
    "key_mode": "single",
    "server_key": "",
    "user_key":   ""
  },
  "vlquic": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "domain":  "",
    "cert":    "",
    "key":     "",
    "acme_method": "manual"
  },
  "cforigin": {
    "enabled": false,
    "domain":  "",
    "protocol": "ws",
    "path":    "/origin",
    "listen":  "::",
    "edge_port": 443,
    "edge_h3": false,
    "xhttp": null,
    "origin_tls": true,
    "cert":    "",
    "key":     "",
    "acme_method": "manual"
  },
  "xpad": {
    "argo":    true,
    "ff":      true,
    "reality": true
  },
  "cfip":   "cf.tencentapp.cn",
  "cfport": "443"
}'

# 缺失或 null 为成功且无输出。保留 false 和 0，查询失败不返回部分结果。
st_get() {
    local _f="$1" _v
    shift
    _v=$(jq -r "$@" "(${_f}) | select(. != null)" <<< "$_G_STATE" 2>/dev/null) || return 1
    printf '%s' "${_v}"
}

# 通过管道传递状态参数，避免密码、身份和嵌套凭据出现在 jq 命令行。
# 每层调用持有自己的进程替换描述符，直到最内层 jq 读完。
_st_update_json() {
    local _filter=$1 _type=$2 _name _value
    shift 2
    case "$_type" in
        --) jq "$@" "$_filter" <<< "$_G_STATE" ;;
        --arg|--argjson)
            [ "$#" -ge 2 ] && [[ $1 =~ ^[a-zA-Z_][a-zA-Z_0-9]*$ ]] || return 1
            _name=$1 _value=$2
            shift 2
            if [ "$_type" = --argjson ]; then
                _filter="(\$$_name | fromjson) as \$$_name | ($_filter)"
            fi
            _st_update_json "$_filter" "$@" --rawfile "$_name" <(printf '%s' "$_value") ;;
        *) return 1 ;;
    esac
}

st_set() {
    local _f="$1"; shift
    local _n
    _n=$(_st_update_json "$_f" "$@" -- 2>/dev/null) \
        || { log_error "st_set 失败: ${_f}"; return 1; }
    [ -n "${_n:-}" ] && _G_STATE="${_n}" \
        || { log_error "st_set 返回空 JSON"; return 1; }
}

xpad_of() {
    case "${1:-}" in
        argo|ff|reality) : ;;
        *) log_error "未知 xPadding 目标: ${1:-}"; return 1 ;;
    esac
    local _v
    _v=$(printf '%s' "${_G_STATE}" | jq -r --arg k "${1}" '
        if .xpad[$k] == true then "true"
        elif .xpad[$k] == false then "false"
        else empty end
    ' 2>/dev/null) || true
    [ -n "${_v:-}" ] && printf '%s' "${_v}" || printf 'true'
}

# 统一端口读取接口（单一数据源）
# 所有模块禁止硬编码端口，必须调用此函数
port_of() {
    [[ ${_G_STATE:-} =~ [^[:space:]] ]] || return 1
    st_get '.ports[$name] | if . == null or . == "" or . == "null" then 0 else . end' --arg name "$1"
}

_st_persist_inner() {
    local _json
    ! _uninstall_pending || { log_error "卸载待继续，拒绝写入状态"; return 1; }
    _st_check_disk_state || return 1
    _json=$(printf '%s\n' "${_G_STATE}" | jq . 2>/dev/null) \
        || { log_error "state 序列化失败"; return 1; }
    atomic_write_secret_with_backup "${STATE_FILE}" "${_json}" 2 || return 1
    # state.json 含 token 等敏感数据，严格限制权限
    chmod 600 "${STATE_FILE}" 2>/dev/null || true
}

# Legacy ownership is proven by an ACME method and the exact managed pair.
_managed_certificate_domains() {
    jq -c --arg dir "${_CERT_DIR}" '
        (._managed_cert_domains | arrays // []) +
        [(.vlquic, .cforigin) | objects |
            select(.acme_method == "dns_cf_token" or .acme_method == "dns_cf_key" or .acme_method == "http01") |
            select((.domain | type) == "string" and .domain != "") |
            ($dir + "/" + .domain) as $path |
            select(.cert == ($path + "/fullchain.pem") and .key == ($path + "/privkey.pem")) | .domain] |
        map(strings) | unique
    '
}

_st_track_managed_certificates() {
    local _domains
    _domains=$(_managed_certificate_domains <<< "${_G_STATE}") || return 1
    [ "${_domains}" = '[]' ] || st_set '._managed_cert_domains = $domains' --argjson domains "${_domains}"
}

st_persist() {
    local _saved
    _st_track_managed_certificates || return 1
    _saved=$(jq -c . <<< "${_G_STATE}") || return 1
    with_lock _st_persist_inner || return 1
    _G_STATE_DISK="${_saved}"
    _G_STATE_BASE="${_G_STATE}"
}

# State schema 规范化
# 将可识别的既有字段归一到当前 schema，并补齐缺失默认值
_st_normalize_schema() {
    # 一次转换保留插件字段和显式 false。首行仅返回迁移告警标记。
    local _result _warnings
    _result=$(jq -cr --argjson defaults "$_STATE_DEFAULT" '
        def missing: . == null or . == "" or . == "null";
        def default_value($v): if missing then $v else . end;
        def port_default($v): if missing or . == 0 or . == "0" then $v else . end;
        {state: ., warnings: []}
        | reduce ["argo","ff","reality","vltcp","vlquic","cforigin","socks","http","ss2022"][] as $key (.;
            if .state[$key] == null then .state[$key] = $defaults[$key] else . end
            | if (.state[$key] | type) != "object" then error("invalid module state: " + $key)
              elif (.state[$key] | has("enabled")) then
                if (.state[$key].enabled | type) != "boolean" then error("invalid module enabled state: " + $key) else . end
              else .state[$key].enabled = $defaults[$key].enabled end)
        | reduce ($defaults.ports | keys[]) as $key (.;
            .state[$key].port as $legacy
            | if ($legacy | missing) or $legacy == false then .
              elif ($legacy | tostring | test("^[0-9]+\\z")) and
                   ($legacy | tonumber | . >= 1 and . <= 65535)
              then .state.ports[$key] = ($legacy | tonumber)
              else .warnings += [$key] end
            | del(.state[$key].port)
            | .state.ports[$key] |= port_default($defaults.ports[$key]))
        | if (.state.argo.trojan_password | missing or
                 (type == "string" and test("^[A-Za-z0-9._~-]{8,128}\\z"))) then .
          else .warnings += ["password"] | .state.argo.trojan_password = "" end
        | if .state.argo.auth_protocol == "trojan" and .state.argo.protocol != "ws"
          then .warnings += ["protocol"] | .state.argo.auth_protocol = "vless" else . end
        | (.warnings | join(" ")), (.state
        | .argo.auth_protocol |= (if . == "trojan" then . else "vless" end)
        | .argo.trojan_password |= default_value("")
        | if (.xpad.enabled | type) == "boolean" then
            .xpad.enabled as $flag | .xpad += {argo:$flag, ff:$flag, reality:$flag} | del(.xpad.enabled)
          else reduce ["argo","ff","reality"][] as $key (.;
            if .xpad[$key] == null then .xpad[$key] = true else . end) end
        | .reality.network |= default_value("tcp")
        | .cfip |= default_value("cf.tencentapp.cn")
        | .cfport |= default_value("443")
        | .vltcp.listen |= default_value("0.0.0.0")
        | .socks.enabled |= default_value(false)
        | .socks.listen |= default_value("0.0.0.0")
        | .socks.user |= default_value("xray2go")
        | .socks.pass |= default_value("xray2go")
        | .http.enabled |= default_value(false)
        | .http.listen |= default_value("0.0.0.0")
        | .http.user |= default_value("xray2go")
        | .http.pass |= default_value("xray2go")
        | .ss2022.enabled |= default_value(false)
        | .ss2022.listen |= default_value("0.0.0.0")
        | .ss2022.server_key |= default_value("")
        | .ss2022.user_key |= default_value("")
        | .vlquic.listen |= default_value("0.0.0.0")
        | .vlquic.domain |= default_value("")
        | .vlquic.cert |= default_value("")
        | .vlquic.key |= default_value("")
        | .vlquic.acme_method |= default_value("manual")
        | .ff.path |= default_value("/")
        | .ff.protocol |= default_value("none")
        | .cforigin.enabled |= default_value(false)
        | .cforigin.domain |= default_value("")
        | .cforigin.path |= default_value("/origin")
        | .cforigin.listen |= default_value("::")
        | .cforigin.edge_port |= port_default(443)
        | .cforigin.edge_h3 |= default_value(false)
        | .cforigin.origin_tls |= default_value(true)
        | .cforigin.cert |= default_value("")
        | .cforigin.key |= default_value("")
        | .cforigin.acme_method |= default_value("manual")
        | .ss2022.method |= (if . == "2022-blake3-aes-128-gcm" or . == "2022-blake3-chacha20-poly1305"
                              then . else "2022-blake3-aes-256-gcm" end)
        | .ss2022 |= (if .key_mode == "single" or .key_mode == "dual" then .
                     elif .enabled == true or .user_key != "" then .key_mode = "dual"
                     else .key_mode = "single" end)
        | .cforigin.protocol |= (if . == "xhttp" then . else "ws" end))
    ' <<< "$_G_STATE") || return 1
    _warnings=${_result%%$'\n'*}
    [[ " $_warnings " != *" password "* ]] || log_warn "检测到非法 Trojan 密码，已清空并回退为使用 UUID"
    [[ " $_warnings " != *" protocol "* ]] || log_warn "检测到非法组合 (Trojan + 非 WS)，已将 Argo 入站认证回落为 VLESS"
    _warnings=${_warnings/password/}
    _warnings=${_warnings/protocol/}
    [[ -z ${_warnings// /} ]] || log_warn "legacy 端口字段非法，已忽略: $_warnings"
    _G_STATE=${_result#*$'\n'}
    _st_track_managed_certificates
}

_st_read_object() {
    jq -ces 'if length == 1 and (.[0] | type == "object") then .[0] else error("invalid state") end' "$1" 2>/dev/null
}

_st_restore_backup() {
    local _backup="$1" _restored _damaged
    ! _uninstall_pending || return 1
    if _st_read_object "${STATE_FILE}" >/dev/null; then
        log_error "状态文件已被其他进程恢复，请重新运行"
        return 1
    fi
    _restored=$(_st_read_object "${_backup}") || { log_error "备份读取失败"; return 1; }
    _damaged=$(mktemp "${STATE_FILE}.corrupt.XXXXXX") || return 1
    if ! cat -- "${STATE_FILE}" > "${_damaged}"; then
        rm -f -- "${_damaged}"
        log_error "无法保留损坏的状态文件"
        return 1
    fi
    atomic_write_secret "${STATE_FILE}" "${_restored}" || { log_error "恢复状态文件失败"; return 1; }
    log_ok "状态已从备份恢复，损坏文件保存在 ${_damaged}"
}

_st_offer_recovery() {
    local _file _choice _backups=()
    log_error "state.json 损坏，已保留原文件"
    for _file in "${STATE_FILE}".*.bak "${STATE_FILE}.bak"; do
        [ -f "${_file}" ] && _st_read_object "${_file}" >/dev/null || continue
        _backups+=("${_file}")
        printf '  %s. %s\n' "${#_backups[@]}" "${_file}"
    done
    if [ "${#_backups[@]}" -eq 0 ]; then
        log_error "没有找到可读取的状态备份"
        return 1
    fi
    ( : </dev/tty ) 2>/dev/null || return 1
    while true; do
        prompt "输入备份编号以确认恢复（回车退出）: " _choice || return 1
        [ -n "$_choice" ] || return 1
        [[ $_choice =~ ^[1-9][0-9]{0,5}$ ]] && [ "$_choice" -le "${#_backups[@]}" ] && break
        log_error "无效编号，请输入 1 到 ${#_backups[@]} 之间的备份编号"
    done
    with_lock _st_restore_backup "${_backups[_choice - 1]}"
}

_st_read_optional_disk_state() {
    if [ -e "${STATE_FILE}" ] || [ -L "${STATE_FILE}" ]; then
        _st_read_object "${STATE_FILE}" || { log_error "无法读取当前状态文件"; return 1; }
    fi
}

_st_check_disk_state() {
    [ -n "${_G_STATE_BASE}" ] || return 0
    local _disk
    _disk=$(_st_read_optional_disk_state) || return 1
    if [ "${_disk}" != "${_G_STATE_DISK}" ]; then
        log_error "状态已被其他会话修改，请重新载入后重试"
        return 1
    fi
}

# 局部副本校验完成后再发布，查询失败不能触发身份轮换。
_st_prepare_state() {
    local _G_STATE=$1 _uuid
    _st_normalize_schema || return 1
    _uuid=$(st_get '.uuid') || return 1
    if [ -z "$_uuid" ]; then
        _uuid=$(crypto_gen_uuid) && st_set '.uuid = $u' --arg u "$_uuid" || return 1
    fi
    printf '%s' "$_G_STATE"
}

_st_refresh_transaction_state() {
    [ -n "${_G_STATE_BASE}" ] || return 0
    local _disk
    _disk=$(_st_read_optional_disk_state) || return 1
    [ "${_disk}" != "${_G_STATE_DISK}" ] || return 0
    if [ -z "${_disk}" ] || [ "${_G_STATE}" != "${_G_STATE_BASE}" ]; then
        log_error "状态已被其他会话修改，请重新载入后重试"
        return 1
    fi
    local _next
    _next=$(_st_prepare_state "$_disk") || return 1
    _G_STATE=$_next
    _G_STATE_DISK="${_disk}"
    _G_STATE_BASE="${_G_STATE}"
}

st_init() {
    local _disk="" _next
    if [ -e "${STATE_FILE}" ] || [ -L "${STATE_FILE}" ]; then
        if ! _disk=$(_st_read_object "${STATE_FILE}"); then
            _st_offer_recovery || return 1
            _disk=$(_st_read_object "${STATE_FILE}") || { log_error "无法读取恢复后的状态文件"; return 1; }
        fi
    fi
    if [ -n "$_disk" ]; then
        _next=$(_st_prepare_state "$_disk") || return 1
    else
        # 内置模板已经是当前 schema，首次初始化只需填入新身份。
        local _uuid
        _uuid=$(crypto_gen_uuid) && val_uuid "$_uuid" >/dev/null || return 1
        _next=$(jq --rawfile uuid <(printf '%s' "$_uuid") '.uuid = $uuid' <<< "$_STATE_DEFAULT") || return 1
        [ -n "$_next" ] || return 1
    fi
    _G_STATE=$_next
    _G_STATE_DISK=$_disk
    _G_STATE_BASE=$_G_STATE
    if [ -z "$_disk" ] && [ -d "$WORK_DIR" ]; then
        st_persist || { log_error "状态初始化写入失败"; return 1; }
        log_info "状态已初始化"
    fi
}

