# Shared input, protocol, and strict JSON validation helpers.

# val_port: 限制端口为纯数字 1-65535，防止配置注入
val_port() {
    local _p="$1"
    case "${_p}" in
        ''|*[!0-9]*) log_error "非法端口值: ${_p}"; return 1 ;;
    esac
    [ "${_p}" -ge 1 ] && [ "${_p}" -le 65535 ]         || { log_error "端口超出范围: ${_p}"; return 1; }
    printf '%s' "${_p}"
}

# val_uuid: 严格匹配 UUID v4 格式，防止 JSON 注入
val_uuid() {
    printf '%s' "${1:-}" | grep -qiE         '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'         || { log_error "非法 UUID 格式"; return 1; }
    printf '%s' "${1}"
}

# val_domain: 防止域名字段注入 YAML 特殊字符
val_domain() {
    printf '%s' "${1:-}" | grep -qE         '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$'         || { log_error "非法域名格式: ${1:-}"; return 1; }
    printf '%s' "${1}"
}

# val_path: 路径只允许 / 开头的 URL-safe 字符串
val_path() {
    local _p="${1:-/}"
    case "${_p}" in /*) : ;; *) _p="/${_p}" ;; esac
    printf '%s' "${_p}" | grep -qE '^[/a-zA-Z0-9_.~-]+$'         || { log_error "非法 path 格式: ${_p}"; return 1; }
    printf '%s' "${_p}"
}

# val_listen_addr: 限制 Xray listen 为明确的 IP 监听地址，避免坏 state 导致配置失败
val_listen_addr() {
    local _a="${1:-}"
    case "${_a}" in
        0.0.0.0|127.0.0.1|::|::1) printf '%s' "${_a}"; return 0 ;;
    esac
    if printf '%s' "${_a}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
        local IFS=. _o
        for _o in ${_a}; do
            [ "${_o}" -ge 0 ] 2>/dev/null && [ "${_o}" -le 255 ] 2>/dev/null || { log_error "非法监听地址: ${_a}"; return 1; }
        done
        printf '%s' "${_a}"; return 0
    fi
    if printf '%s' "${_a}" | grep -qE '^[0-9A-Fa-f:]+$' && printf '%s' "${_a}" | grep -q ':'; then
        printf '%s' "${_a}"; return 0
    fi
    log_error "非法监听地址: ${_a}"
    return 1
}

val_plugin_name() {
    printf '%s' "${1:-}" | grep -qE '^[A-Za-z0-9_][A-Za-z0-9_-]{0,63}$' \
        || { log_error "插件文件名不合法: ${1:-}"; return 1; }
    printf '%s' "${1}"
}

val_argo_token() {
    local _token="${1:-}"
    [ -z "${_token}" ] || [ "${_token}" = "null" ] && return 0
    printf '%s' "${_token}" | grep -qE '^[A-Za-z0-9=_-]{20,}$' \
        || { log_error "Argo token 格式异常，拒绝写入 env"; return 1; }
    printf '%s' "${_token}"
}

val_argo_auth_state() {
    local _token _cred_b64 _cred
    _token=$(st_get '.argo.token')
    _cred_b64=$(st_get '.argo.cred_b64')
    if [ -n "${_cred_b64:-}" ] && [ "${_cred_b64}" != "null" ]; then
        _cred=$(printf '%s' "${_cred_b64}" | base64 -d 2>/dev/null) \
            || { log_error "Argo JSON 凭证不是合法 Base64"; return 1; }
        printf '%s' "${_cred}" | jq -e '
            type == "object" and
            (((.TunnelID? // "") != "") or ((.AccountTag? // "") != ""))
        ' >/dev/null 2>&1 || {
            log_error "Argo JSON 凭证缺少 TunnelID/AccountTag"; return 1;
        }
        return 0
    fi
    [ -n "${_token:-}" ] && [ "${_token}" != "null" ] \
        || { log_error "Argo 未配置 Tunnel token 或 JSON 凭证"; return 1; }
    val_argo_token "${_token}" >/dev/null || return 1
}

# Trojan 密码字符集的单一真相源：只允许 URL-safe 字符，因此密码不会破坏
# trojan:// 分享链接的 URI 结构（# ? @ & = : / 等都被拒绝）。
trojan_password_is_valid() {
    printf '%s' "${1:-}" | grep -qE '^[A-Za-z0-9._~-]{8,128}$'
}

val_trojan_password() {
    local _password="${1:-}"
    trojan_password_is_valid "${_password}" \
        || { log_error "Trojan 密码格式异常，需为 8-128 位 URL-safe 字符"; return 1; }
    printf '%s' "${_password}"
}

ss2022_method_is_valid() {
    ss2022_key_bytes "$1" >/dev/null
}

val_ss2022_method() {
    ss2022_method_is_valid "$1" \
        || { log_error "SS2022 加密方法不受支持: $1"; return 1; }
    printf '%s' "$1"
}

ss2022_key_bytes() {
    case "$1" in
        2022-blake3-aes-128-gcm) printf '16' ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) printf '32' ;;
        *) return 1 ;;
    esac
}

val_ss2022_key() {
    local _method="$1" _key="$2" _expected _decoded_bytes
    _expected=$(ss2022_key_bytes "$_method") || {
        log_error "SS2022 加密方法不受支持"; return 1;
    }
    [ -n "$_key" ] && printf '%s' "$_key" | grep -qE '^[A-Za-z0-9+/]+={0,2}$' || {
        log_error "SS2022 密钥格式异常"; return 1;
    }
    _decoded_bytes=$(printf '%s' "$_key" | base64 -d 2>/dev/null | wc -c | tr -d '[:space:]') || {
        log_error "SS2022 密钥不是合法 Base64"; return 1;
    }
    [ "$_decoded_bytes" = "$_expected" ] || {
        log_error "SS2022 密钥长度异常（需要 $_expected 字节）"; return 1;
    }
    printf '%s' "$_key"
}

_edge_scheme() {
    case "$1" in
        80|8080|8880|2052|2082|2086|2095) printf HTTP ;;
        443|2053|2083|2087|2096|8443) printf HTTPS ;;
        *) return 1 ;;
    esac
}

cf_edge_port_valid() {
    local _scheme
    _scheme=$(_edge_scheme "$1") || { log_error "Cloudflare 不支持入口端口 $1"; return 1; }
    if [ -n "${2:-}" ] && [ "$_scheme" != "$2" ]; then
        log_error "$1 是 $_scheme 端口，请选择 $2 端口"
        return 1
    fi
}

_edge_utf8_valid() {
    local LC_ALL=C _text=$1 _i=0 _length _b1 _b2 _b3 _b4
    _length=${#_text}
    while (( _i < _length )); do
        printf -v _b1 '%d' "'${_text:_i:1}" || return 1
        if (( _b1 <= 127 )); then
            _i=$((_i + 1))
        elif (( _b1 >= 194 && _b1 <= 223 )); then
            (( _i + 1 < _length )) || return 1
            printf -v _b2 '%d' "'${_text:_i+1:1}" || return 1
            (( _b2 >= 128 && _b2 <= 191 )) || return 1
            _i=$((_i + 2))
        elif (( _b1 >= 224 && _b1 <= 239 )); then
            (( _i + 2 < _length )) || return 1
            printf -v _b2 '%d' "'${_text:_i+1:1}" || return 1
            printf -v _b3 '%d' "'${_text:_i+2:1}" || return 1
            (( _b3 >= 128 && _b3 <= 191 )) || return 1
            if (( _b1 == 224 )); then
                (( _b2 >= 160 && _b2 <= 191 )) || return 1
            elif (( _b1 == 237 )); then
                (( _b2 >= 128 && _b2 <= 159 )) || return 1
            else
                (( _b2 >= 128 && _b2 <= 191 )) || return 1
            fi
            _i=$((_i + 3))
        elif (( _b1 >= 240 && _b1 <= 244 )); then
            (( _i + 3 < _length )) || return 1
            printf -v _b2 '%d' "'${_text:_i+1:1}" || return 1
            printf -v _b3 '%d' "'${_text:_i+2:1}" || return 1
            printf -v _b4 '%d' "'${_text:_i+3:1}" || return 1
            (( _b3 >= 128 && _b3 <= 191 && _b4 >= 128 && _b4 <= 191 )) || return 1
            if (( _b1 == 240 )); then
                (( _b2 >= 144 && _b2 <= 191 )) || return 1
            elif (( _b1 == 244 )); then
                (( _b2 >= 128 && _b2 <= 143 )) || return 1
            else
                (( _b2 >= 128 && _b2 <= 191 )) || return 1
            fi
            _i=$((_i + 4))
        else
            return 1
        fi
    done
}

_edge_json_numbers_valid() {
    local LC_ALL=C _text=$1 _i=0 _length _ch _token _in_string=0 _escaped=0
    _length=${#_text}
    while (( _i < _length )); do
        _ch=${_text:_i:1}
        if (( _in_string )); then
            if (( _escaped )); then
                _escaped=0
            elif [[ $_ch == $'\\' ]]; then
                _escaped=1
            elif [[ $_ch == '"' ]]; then
                _in_string=0
            fi
            _i=$((_i + 1))
            continue
        fi
        if [[ $_ch == '"' ]]; then
            _in_string=1
            _i=$((_i + 1))
            continue
        fi
        [[ ${_text:_i:3} != $'\357\273\277' ]] || return 1
        if [[ $_ch == [0-9+.-] ]]; then
            _token=''
            while (( _i < _length )); do
                _ch=${_text:_i:1}
                [[ $_ch == [0-9eE+.-] ]] || break
                _token+=$_ch
                _i=$((_i + 1))
            done
            [[ $_token =~ ^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$ ]] || return 1
            continue
        fi
        _i=$((_i + 1))
    done
}

_edge_read_strict_json_object() {
    local _raw
    # Bash 变量不能保存 NUL；read 遇到 NUL 时成功返回，因此在截断前拒绝。
    if IFS= read -r -d '' _raw; then return 1; fi
    _edge_utf8_valid "$_raw" || return 1
    _edge_json_numbers_valid "$_raw" || return 1
    # 在同一次解析中验证唯一对象并执行调用方的固定过滤器。
    jq -ces --arg id "${1:-}" '
        select(length == 1 and (.[0] | type == "object")) | .[0] |
    '"${2:-.}" <<< "$_raw" 2>/dev/null
}

