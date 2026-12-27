# 09 crypto material
# ==============================================================================
crypto_gen_uuid() {
    [ -r /proc/sys/kernel/random/uuid ] && { cat /proc/sys/kernel/random/uuid; return; }
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | \
    awk 'BEGIN{srand()}{h=$0;printf "%s-%s-4%s-%s%s-%s\n",
        substr(h,1,8),substr(h,9,4),substr(h,14,3),
        substr("89ab",int(rand()*4)+1,1),substr(h,18,3),substr(h,21,12)}'
}
crypto_gen_reality_keypair() {
    [ -x "${XRAY_BIN}" ] || { log_error "xray 未就绪"; return 1; }
    local _out; _out=$("${XRAY_BIN}" x25519 2>&1) || { log_error "xray x25519 失败"; return 1; }
    local _pvk='' _pbk='' _line _label _value
    local LC_ALL=C
    while IFS= read -r _line; do
        [[ $_line == *:* ]] || continue
        _label=${_line%%:*}
        case ${_label,,} in
            private|'private key'|privatekey) _label=private ;;
            public|'public key'|publickey|password|'password (publickey)') _label=public ;;
            *) continue ;;
        esac
        if [[ ! ${_line#*:} =~ ^[[:space:]]*([A-Za-z0-9_-]{43})[[:space:]]*$ ]]; then
            log_error 'xray x25519 密钥格式异常'
            return 1
        fi
        _value=${BASH_REMATCH[1]}
        if [[ $_label == private && -z $_pvk ]]; then _pvk=$_value
        elif [[ $_label == public && -z $_pbk ]]; then _pbk=$_value
        else log_error 'xray x25519 返回重复的密钥字段'; return 1
        fi
    done <<< "$_out"
    if [[ -z $_pvk || -z $_pbk || $_pvk == "$_pbk" ]]; then
        log_error '无法识别 xray x25519 密钥对，请检查内核版本'
        return 1
    fi
    st_set '.reality.pvk = $v | .reality.pbk = $b' --arg v "${_pvk}" --arg b "${_pbk}" || return 1
    log_ok "x25519 密钥对已生成 (pubkey: ${_pbk:0:16}...)"
}
_crypto_random_hex() {
    local _bytes="$1" _hex
    if command -v openssl >/dev/null 2>&1; then
        _hex=$(openssl rand -hex "$_bytes" 2>/dev/null) || return 1
    elif command -v xxd >/dev/null 2>&1; then
        _hex=$(head -c "$_bytes" /dev/urandom | xxd -p) || return 1
    else
        _hex=$(od -An -N"$_bytes" -tx1 /dev/urandom | tr -d ' \n') || return 1
    fi
    [[ $_hex =~ ^[0-9a-f]+$ && ${#_hex} -eq $((2 * _bytes)) ]] || return 1
    printf '%s' "$_hex"
}

crypto_gen_reality_sid() { _crypto_random_hex 8; }
crypto_gen_trojan_password() { _crypto_random_hex 16; }
crypto_gen_ss2022_key() {
    local _method="${1}" _bytes _key
    _bytes=$(ss2022_key_bytes "${_method}") || {
        log_error "无法为未知 SS2022 方法生成密钥"; return 1;
    }
    if command -v openssl >/dev/null 2>&1; then
        _key=$(openssl rand -base64 "${_bytes}" 2>/dev/null) || {
            log_error "SS2022 密钥生成命令失败"; return 1;
        }
    else
        _key=$(head -c "${_bytes}" /dev/urandom | base64 2>/dev/null) || {
            log_error "系统随机源不可用，无法生成 SS2022 密钥"; return 1;
        }
    fi
    _key=$(printf '%s' "${_key}" | tr -d '\n') || return 1
    [ -n "${_key}" ] || {
        log_error "SS2022 密钥生成结果为空"; return 1;
    }
    val_ss2022_key "${_method}" "${_key}" >/dev/null 2>&1 || {
        log_error "SS2022 密钥生成结果格式无效"; return 1;
    }
    printf '%s' "${_key}"
}

