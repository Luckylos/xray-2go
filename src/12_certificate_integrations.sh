# Protocol-specific certificate setup and readiness
# ==============================================================================
_cert_prompt_email() {
    local _email_input
    while prompt "$1（0 返回）: " _email_input; do
        case "${_email_input}" in
            0) return 1 ;;
            *@example.com|*@example.org|*@example.net) ;;
            *) if [[ "${_email_input}" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
                   printf -v "$2" '%s' "${_email_input}"
                   return 0
               fi ;;
        esac
        log_error '请输入有效的邮箱地址'
    done
    return 1
}

_cert_prompt_secret() {
    local _secret
    while prompt_secret "$1（需重新输入，0 返回）: " _secret; do
        [ "${_secret}" != 0 ] || return 1
        if [ -n "${_secret}" ]; then printf -v "$2" '%s' "${_secret}"; return 0; fi
        log_error '凭证不能为空'
    done
    return 1
}

_cert_prompt_file() {
    local _file _hint='' _read=prompt
    [ -z "$3" ] || _hint='，回车保留'
    [ "${4:-}" != secret ] || _read=prompt_secret
    while "${_read}" "$1（0 返回${_hint}）: " _file; do
        [ "${_file}" != 0 ] || return 1
        _file="${_file:-$3}"
        if [ -f "${_file}" ]; then printf -v "$2" '%s' "${_file}"; return 0; fi
        log_error "$1不存在，请重新输入"
    done
    return 1
}

_tls_cert_config() {
    local _module="$1" _domain _saved _domain_label _email _source _last=4 _method
    local _cert='' _key='' _token _cf_key _cf_email _tls=true _issue_suffix='' _label
    local -a _issue=() _prefix=()
    local -a _sources=('Cloudflare API Token' 'Cloudflare Global API Key' 'HTTP-01 standalone'
        '使用已有证书文件' '沿用已配置证书' '明文 HTTP 回源')
    _label=$(module_label "${_module}")
    _saved=$(st_get '.[$id].domain' --arg id "${_module}")
    if [ "${_module}" = cforigin ]; then
        _last=6
        _domain_label='回源域名（Cloudflare 已代理）'
        _prefix=(cforigin)
        _issue_suffix=_to_state
    else
        _domain_label='入口域名（DNS only 直连 VPS）'
    fi
    [ -z "${_saved}" ] || _domain_label+=" [${_saved}]"
    while true; do
        prompt "${_domain_label}（0 返回）: " _domain || return 1
        [ "${_domain}" != 0 ] || return 1
        _domain="${_domain:-${_saved}}"
        val_domain "${_domain}" >/dev/null && break
    done
    while true; do
        local _choice
        log_title "证书来源"
        local _first=1
        if is_standalone; then _first=4; log_info "沙盒不提供 ACME 签发和自动续期"; fi
        for ((_choice=_first; _choice<=_last; _choice++)); do
            _menu_print_action "${_choice}" "${_sources[_choice-1]}"
        done
        _menu_print_back
        prompt "选择证书来源 (0 返回，回车选 $_first): " _source || return 1
        _source="${_source:-$_first}"
        [ "${_source}" != 0 ] || return 1
        _menu_index_valid "${_source}" "${_last}" || { log_error '无效证书来源'; continue; }
        [ "$_source" -ge "$_first" ] || continue
        if [ "$_source" = 4 ] || [ "$_source" = 5 ]; then platform_pkg_require openssl || return 1; fi
        if [ "${_source}" = 5 ]; then
            _cert=$(st_get '.cforigin.cert'); _key=$(st_get '.cforigin.key')
            _check_tls_certificate "${_label}" "${_domain}" "${_cert}" "${_key}" || continue
        fi
        break
    done
    if [ "${_source}" -le 3 ]; then
        _cert_prompt_email 'ACME 邮箱' _email || return 1
    fi
    case "${_source}" in
        1) _cert_prompt_secret 'Cloudflare API Token（Zone:Read + DNS:Edit）' _token || return 1
           _method=cf_token
           _issue=("acme_issue_cf_token${_issue_suffix}" "${_prefix[@]}" "${_domain}" "${_token}" "${_email}") ;;
        2) _cert_prompt_email 'Cloudflare 账号邮箱' _cf_email || return 1
           _cert_prompt_secret 'Cloudflare Global API Key' _cf_key || return 1
           _method=cf_key
           _issue=("acme_issue_cf_key${_issue_suffix}" "${_prefix[@]}" "${_domain}" "${_cf_key}" "${_cf_email}" "${_email}") ;;
        3) log_info 'HTTP-01 需要域名指向本机，且 80/tcp 可从公网访问'
           _method=http01
           _issue=("acme_issue_http01${_issue_suffix}" "${_prefix[@]}" "${_domain}" "${_email}") ;;
        4) until
               _cert_prompt_file '证书文件路径' _cert "${_cert}" || return 1
               _cert_prompt_file '私钥文件路径' _key "${_key}" secret || return 1
               _check_tls_certificate "${_label}" "${_domain}" "${_cert}" "${_key}"
           do :; done
           _method=manual ;;
        5) _method=manual_existing ;;
        6) log_warn '明文 HTTP 回源需要 Cloudflare Flexible 或等效配置'
           _method=plain_http; _tls=false ;;
    esac
    if [ "${_module}" = cforigin ]; then
        st_set '.cforigin += {domain:$d, cert:$c, key:$k, acme_method:$m, origin_tls:$tls}' \
            --arg d "${_domain}" --arg c "${_cert}" --arg k "${_key}" --arg m "${_method}" --argjson tls "${_tls}" || return 1
        _CFORIGIN_ISSUE=("${_issue[@]}")
    else
        st_set '.vlquic += {domain:$d, cert:$c, key:$k, acme_method:$m}' \
            --arg d "${_domain}" --arg c "${_cert}" --arg k "${_key}" --arg m "${_method}" || return 1
        _VLQUIC_ISSUE=("${_issue[@]}")
    fi
    if [ -n "${_cert_source+x}" ]; then _cert_source="${_sources[_source-1]}"; fi
}

cforigin_config_cert() { _tls_cert_config cforigin; }

_cforigin_check_ready() {
    case "$(st_get '.cforigin.protocol')" in ws|xhttp) : ;; *) log_error "CF Origin 协议非法"; return 1 ;; esac
    val_path "$(st_get '.cforigin.path')" >/dev/null || return 1
    val_port "$(port_of cforigin)" >/dev/null || return 1
    val_listen_addr "$(st_get '.cforigin.listen')" >/dev/null || return 1
    local _domain
    _domain=$(st_get '.cforigin.domain')
    val_domain "${_domain}" >/dev/null || { log_error "CF Origin 域名为空或格式不合法"; return 1; }
    [ "$(st_get '.cforigin.origin_tls')" = true ] || return 0
    if [ "${1:-}" = plan ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        [ "${_CFORIGIN_ISSUE[2]}" = "${_domain}" ] || { log_error "域名已变更，请重新选择证书来源"; return 1; }
        return 0
    fi
    _cforigin_check_origin_tls "${_domain}"
}

_cforigin_check_origin_tls() {
    [ "$(st_get '.cforigin.origin_tls')" = true ] || return 0
    _check_tls_certificate "CF Origin" "$1" "$(st_get '.cforigin.cert')" "$(st_get '.cforigin.key')"
}

_check_tls_certificate() {
    local _label="$1" _domain="$2" _cert="$3" _key="$4" _cert_pub _key_pub
    [ -f "${_cert}" ] || { log_error "${_label} 证书文件不存在"; return 1; }
    [ -f "${_key}" ] || { log_error "${_label} 私钥文件不存在"; return 1; }
    command -v openssl >/dev/null 2>&1 || {
        log_error "校验证书需要 openssl，请先安装（Alpine 用 apk add openssl，Debian/Ubuntu 用 apt install openssl，RHEL 用 dnf install openssl）"
        return 1
    }
    # 以叶证书为本地信任锚，同时检查有效期和域名。由客户端或 CDN 校验完整证书链。
    openssl verify -partial_chain -trusted "${_cert}" -verify_hostname "${_domain}" "${_cert}" >/dev/null 2>&1 || {
        log_error "${_label} 证书不覆盖 ${_domain}，或证书有效期、格式有误"
        return 1
    }
    _cert_pub=$(openssl x509 -in "${_cert}" -pubkey -noout 2>/dev/null) &&
        _key_pub=$(openssl pkey -in "${_key}" -passin pass: -pubout 2>/dev/null) &&
        [ -n "${_cert_pub}" ] && [ "${_cert_pub}" = "${_key_pub}" ] || {
        log_error "${_label} 证书与私钥不匹配，或私钥无法读取"
        return 1
    }
}

vlquic_config_cert() { _tls_cert_config vlquic; }

_vlquic_check_ready() {
    local _domain
    _domain=$(st_get '.vlquic.domain')
    [ -n "${_domain}" ] && [ "${_domain}" != null ] || { log_error "VLESS-XHTTP-H3 域名不能为空"; return 1; }
    if [ "${1:-}" = plan ] && [ "${#_VLQUIC_ISSUE[@]}" -gt 0 ]; then
        [ "${_VLQUIC_ISSUE[1]}" = "${_domain}" ] || { log_error "VLESS-XHTTP-H3 域名已变更，请重新选择证书来源"; return 1; }
        return 0
    fi
    _check_tls_certificate VLESS-XHTTP-H3 "${_domain}" "$(st_get '.vlquic.cert')" "$(st_get '.vlquic.key')"
}

_vlquic_apply_cert() {
    if [ "${#_VLQUIC_ISSUE[@]}" -gt 0 ]; then
        _vlquic_check_ready plan || return 1
        local _dir="${_CERT_DIR}/${_VLQUIC_ISSUE[1]}" _file _path _known
        for _file in fullchain.pem privkey.pem; do
            _path="${_dir}/${_file}"
            for _known in "${_TXN_ARTIFACT_PATHS[@]}"; do
                [ "${_known}" != "${_path}" ] || continue 2
            done
            _transaction_snapshot_file "${_path}" "${#_TXN_ARTIFACT_PATHS[@]}" || return 1
            _TXN_ARTIFACT_PATHS+=("${_path}")
        done
        "${_VLQUIC_ISSUE[@]}" || return 1
    fi
    _vlquic_check_ready
}

# ==============================================================================
