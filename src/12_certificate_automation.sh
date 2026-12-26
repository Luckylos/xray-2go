# ACME certificate automation for VLESS-XHTTP-H3
# ==============================================================================
acme_install() {
    if is_standalone; then log_error "沙盒不支持自动建站或 ACME 调度"; return 1; fi
    local _email="${1:-}"
    [ -n "${_email:-}" ] || { log_error "ACME 邮箱不能为空"; return 1; }
    platform_pkg_require openssl && platform_pkg_require curl || return 1
    if [ "${2:-}" = http01 ]; then platform_pkg_require socat || return 1; fi
    if [ ! -x "${HOME}/.acme.sh/acme.sh" ]; then
        log_step "安装 acme.sh..."
        curl -fsSL https://get.acme.sh | sh -s email="${_email}" >/dev/null 2>&1 \
            || { log_error "acme.sh 安装失败"; return 1; }
    fi
    acme_update_account_email "${_email}"
}

acme_update_account_email() {
    local _email="$1" _account_conf="${HOME}/.acme.sh/account.conf"
    [ -x "${HOME}/.acme.sh/acme.sh" ] || return 1
    if [ -f "${_account_conf}" ] && grep -q "^ACCOUNT_EMAIL=.*example\.com" "${_account_conf}" 2>/dev/null; then
        log_warn "检测到旧 ACME 账户邮箱为 example.com，正在更新账户邮箱..."
    fi
    "${HOME}/.acme.sh/acme.sh" --update-account --accountemail "${_email}" >/dev/null 2>&1 || true
    if [ -f "${_account_conf}" ]; then
        local _tmp
        _ensure_tmp_dir || return 0
        _tmp=$(tmp_file "acme_account_XXXXXX") || return 0
        grep -v '^ACCOUNT_EMAIL=' "${_account_conf}" > "${_tmp}" 2>/dev/null || true
        printf "ACCOUNT_EMAIL='%s'\n" "${_email}" >> "${_tmp}"
        mv "${_tmp}" "${_account_conf}" 2>/dev/null || true
        chmod 600 "${_account_conf}" 2>/dev/null || true
    fi
}

acme_issue_ok_or_existing() {
    local _domain="$1" _out="${2:-}"
    if [ -n "${_out:-}" ] && printf '%s' "${_out}" | grep -qE 'Domains not changed\.|Skipping\. Next renewal time is:'; then
        local _cert_dir="${HOME}/.acme.sh/${_domain}_ecc"
        if [ -f "${_cert_dir}/fullchain.cer" ] || [ -f "${_cert_dir}/${_domain}.cer" ]; then
            log_info "证书已存在且未到续期时间，复用现有证书"
            return 0
        fi
    fi
    return 1
}

acme_timeout_run() {
    local _seconds="${1:-600}"
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "${_seconds}" "$@"
    else
        "$@"
    fi
}

acme_ca_list() {
    # Google Trust Services ACME requires External Account Binding for new accounts.
    # Without EAB credentials it is not suitable for unattended fallback.
    printf '%s\n' letsencrypt zerossl
}

acme_ca_label() {
    case "${1:-}" in
        letsencrypt) printf "Let's Encrypt" ;;
        google)      printf 'Google Trust Services' ;;
        zerossl)     printf 'ZeroSSL' ;;
        *)           printf '%s' "$1" ;;
    esac
}

acme_issue_with_ca_fallback() {
    local -x X2G_INSTALLING_CERT=1
    local _domain="$1" _email="$2" _auth_mode="$3" _auth_a="${4:-}" _auth_b="${5:-}" _issue_mode="${6:-dns_cf}"
    local _ca _label _issue_out _issue_rc _last_out=""
    for _ca in $(acme_ca_list); do
        _label=$(acme_ca_label "${_ca}")
        log_step "ACME CA: ${_label}"
        "${HOME}/.acme.sh/acme.sh" --set-default-ca --server "${_ca}" >/dev/null 2>&1 || true
        case "${_issue_mode}" in
            dns_cf)
                case "${_auth_mode}" in
                    token)
                        _issue_out=$(CF_Token="${_auth_a}" CF_Zone_ID="${_auth_b}" CF_Account_ID="" CF_Key="" CF_Email="" \
                            acme_timeout_run 600 "${HOME}/.acme.sh/acme.sh" --issue --dns dns_cf -d "${_domain}" --keylength ec-256 --accountemail "${_email}" 2>&1)
                        ;;
                    key)
                        _issue_out=$(CF_Token="" CF_Zone_ID="" CF_Account_ID="" CF_Key="${_auth_a}" CF_Email="${_auth_b}" \
                            acme_timeout_run 600 "${HOME}/.acme.sh/acme.sh" --issue --dns dns_cf -d "${_domain}" --keylength ec-256 --accountemail "${_email}" 2>&1)
                        ;;
                    *)
                        log_error "未知 Cloudflare 认证模式: ${_auth_mode}"; return 1 ;;
                esac
                ;;
            http01)
                _issue_out=$(acme_timeout_run 600 "${HOME}/.acme.sh/acme.sh" --issue -d "${_domain}" --standalone --httpport 80 --keylength ec-256 --accountemail "${_email}" 2>&1)
                ;;
            *)
                log_error "未知 ACME 签发模式: ${_issue_mode}"; return 1 ;;
        esac
        _issue_rc=$?
        _last_out="${_issue_out}"
        printf '%s\n' "${_issue_out}" | redact_sensitive
        if [ "${_issue_rc}" -eq 0 ]; then
            log_ok "${_label} 签发成功"
            return 0
        fi
        if acme_issue_ok_or_existing "${_domain}" "${_issue_out}"; then
            log_ok "${_label} 已有证书可复用"
            return 0
        fi
        log_warn "${_label} 签发失败，切换下一个 CA"
    done
    if printf '%s\n' "${_last_out}" | grep -qE 'retryafter=86400|too large \(> 600\)'; then
        log_error "CA 已接受验证但订单处理要求等待 86400 秒；请稍后重试，或切换其它 CA/手动证书"
    elif printf '%s\n' "${_last_out}" | grep -qE 'curl: \\(28\\)|Cannot init API'; then
        log_error "所有 CA 均失败；检测到 ACME API 网络不可达/超时，请检查 VPS 到 CA 的 443 出站连通性"
    fi
    return 1
}

acme_cf_find_zone() {
    local _domain="$1" _token="$2" _name _resp _zone_id _zone_name
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_token:-}" ] || { log_error "Cloudflare API Token 不能为空"; return 1; }
    case "${_token}" in *$'\r'*|*$'\n'*|*"'"*) log_error "Cloudflare API Token 含非法字符"; return 1;; esac

    _name="${_domain}"
    while [ -n "${_name:-}" ] && [ "${_name#*.}" != "${_name}" ]; do
        _resp=$(curl -fsS -H @- <<< "Authorization: Bearer ${_token}" \
            --get "https://api.cloudflare.com/client/v4/zones" \
            --data-urlencode "name=${_name}" \
            --data-urlencode "status=active" \
            --data-urlencode "per_page=1" 2>/dev/null) || true
        _zone_id=$(printf '%s' "${_resp:-}" | jq -r 'if .success == true and (.result|length) > 0 then .result[0].id else empty end' 2>/dev/null) || true
        _zone_name=$(printf '%s' "${_resp:-}" | jq -r 'if .success == true and (.result|length) > 0 then .result[0].name else empty end' 2>/dev/null) || true
        if [ -n "${_zone_id:-}" ] && [ -n "${_zone_name:-}" ]; then
            case "${_zone_id}" in *[!A-Za-z0-9_-]*) log_error "Cloudflare 返回的 Zone ID 格式不合法"; return 1;; esac
            log_info "已自动识别 Cloudflare Zone: ${_zone_name} (${_zone_id})" >&2
            printf '%s' "${_zone_id}"
            return 0
        fi
        _name="${_name#*.}"
    done
    log_error "无法通过 Cloudflare API 自动识别 ${_domain} 的 Zone ID；请确认 Token 具备 Zone:Read 权限且域名已托管在 Cloudflare"
    return 1
}

acme_issue_cf_token() {
    local _domain="$1" _token="$2" _email="${3:-}" _zone
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_token:-}" ] || { log_error "Cloudflare API Token 不能为空"; return 1; }
    [ -n "${_email:-}" ] || { log_error "ACME 邮箱不能为空"; return 1; }
    case "${_token}" in *$'\r'*|*$'\n'*|*"'"*) log_error "Cloudflare API Token 含非法字符"; return 1;; esac
    _zone=$(acme_cf_find_zone "${_domain}" "${_token}") || return 1
    acme_install "${_email}" || return 1
    mkdir -p "${_CERT_DIR}/${_domain}"
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Token='${_token}'
CF_Zone_ID='${_zone}'
export CF_Token CF_Zone_ID
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Token；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" token "${_token}" "${_zone}" dns_cf \
        || { log_error "DNS-01 签发失败；请检查 Cloudflare Token 权限（Zone:Read + DNS:Edit）、域名是否在该账号下，以及 VPS 到 CA 的 443 出站连通性"; return 1; }
    acme_install_cert "${_domain}" "dns_cf_token"
}
acme_issue_cf_key() {
    local _domain="$1" _cf_key="$2" _cf_email="$3" _email="${4:-}"
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_cf_key:-}" ]   || { log_error "Cloudflare Global API Key 不能为空"; return 1; }
    case "${_cf_key}" in cfut_*|cfat_*) log_error "你输入的是 Cloudflare API Token，不是 Global API Key；请选择选项 2"; return 1;; esac
    [ -n "${_cf_email:-}" ] || { log_error "Cloudflare 账号邮箱不能为空"; return 1; }

    case "${_cf_key}" in *$'\r'*|*$'\n'*|*"'"*) log_error "Cloudflare Global API Key 含非法字符"; return 1;; esac
    case "${_cf_email}" in *' '*|*"'"*|*'"'*|*'`'*|*'\'*) log_error "Cloudflare 账号邮箱不合法"; return 1;; esac
    printf '%s' "${_cf_email}" | grep -qE '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' \
        || { log_error "Cloudflare 账号邮箱格式不合法"; return 1; }

    acme_install "${_email:-${_cf_email}}" || return 1
    mkdir -p "${_CERT_DIR}/${_domain}"
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Key='${_cf_key}'
CF_Email='${_cf_email}'
export CF_Key CF_Email
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Global Key；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" key "${_cf_key}" "${_cf_email}" dns_cf \
        || { log_error "DNS-01 签发失败；请检查 Cloudflare Global API Key/账号邮箱、域名是否在该账号下，以及 VPS 到 CA 的 443 出站连通性"; return 1; }
    acme_install_cert "${_domain}" "dns_cf_key"
}

acme_issue_cf_token_to_state() {
    local _prefix="$1" _domain="$2" _token="$3" _email="${4:-}" _zone
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_token:-}" ] || { log_error "Cloudflare API Token 不能为空"; return 1; }
    case "${_token}" in *$'\r'*|*$'\n'*|*"'"*) log_error "Cloudflare API Token 含非法字符"; return 1;; esac
    _zone=$(acme_cf_find_zone "${_domain}" "${_token}") || return 1
    acme_install "${_email}" || return 1
    mkdir -p "${_CERT_DIR}/${_domain}"
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Token='${_token}'
CF_Zone_ID='${_zone}'
export CF_Token CF_Zone_ID
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Token；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" token "${_token}" "${_zone}" dns_cf \
        || { log_error "DNS-01 签发失败；请检查 Cloudflare Token 权限（Zone:Read + DNS:Edit）、域名是否在该账号下，以及 VPS 到 CA 的 443 出站连通性"; return 1; }
    acme_install_cert_to_state "${_prefix}" "${_domain}" "dns_cf_token"
}

acme_issue_cf_key_to_state() {
    local _prefix="$1" _domain="$2" _cf_key="$3" _cf_email="$4" _email="${5:-}"
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_cf_key:-}" ]   || { log_error "Cloudflare Global API Key 不能为空"; return 1; }
    case "${_cf_key}" in cfut_*|cfat_*) log_error "你输入的是 Cloudflare API Token，不是 Global API Key；请选择 Token 模式"; return 1;; esac
    [ -n "${_cf_email:-}" ] || { log_error "Cloudflare 账号邮箱不能为空"; return 1; }
    case "${_cf_key}" in *$'\r'*|*$'\n'*|*"'"*) log_error "Cloudflare Global API Key 含非法字符"; return 1;; esac
    case "${_cf_email}" in *' '*|*"'"*|*'"'*|*'`'*|*'\'*) log_error "Cloudflare 账号邮箱不合法"; return 1;; esac
    printf '%s' "${_cf_email}" | grep -qE '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' \
        || { log_error "Cloudflare 账号邮箱格式不合法"; return 1; }
    acme_install "${_email:-${_cf_email}}" || return 1
    mkdir -p "${_CERT_DIR}/${_domain}"
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Key='${_cf_key}'
CF_Email='${_cf_email}'
export CF_Key CF_Email
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Global Key；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" key "${_cf_key}" "${_cf_email}" dns_cf \
        || { log_error "DNS-01 签发失败；请检查 Cloudflare Global API Key/账号邮箱、域名是否在该账号下，以及 VPS 到 CA 的 443 出站连通性"; return 1; }
    acme_install_cert_to_state "${_prefix}" "${_domain}" "dns_cf_key"
}

acme_install_cert() {
    acme_install_cert_to_state vlquic "$@"
}

# acme.sh 在写文件后才调用 reloadcmd。签发时已有部署锁，由当前事务直接应用。
_cert_hook_available() {
    [ -x "$SELF_DEST" ] && _uninstall_script_is_managed "$SELF_DEST" &&
        grep -Fqx '_renew_certificate() {' "$SELF_DEST"
}

_cert_stage_acme() {
    local _domain="$1" _stage="$HOME/.acme.sh/xray2go-$1" _file
    [[ $_domain =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
    [ ! -L "$_stage" ] && mkdir -p -m 700 "$_stage" && chmod 700 "$_stage" || return 1
    for _file in fullchain.pem privkey.pem; do
        _cert_check_destination "$_stage/$_file" || return 1
    done
    X2G_INSTALLING_CERT=1 "$HOME/.acme.sh/acme.sh" --install-cert -d "$_domain" --ecc \
        --fullchain-file "$_stage/fullchain.pem" --key-file "$_stage/privkey.pem" \
        --reloadcmd "if [ x\$X2G_INSTALLING_CERT != x1 ]; then '$SELF_DEST' --_renew-cert '$_domain'; fi"
}

_cert_publish_pair() {
    local _domain="$1" _dir="$_CERT_DIR/$1" _stage="$HOME/.acme.sh/xray2go-$1" _file _temp
    [ ! -L "$_CERT_DIR" ] && [ ! -L "$_dir" ] && [ ! -L "$_stage" ] || return 1
    for _file in fullchain.pem privkey.pem; do
        _cert_check_destination "$_dir/$_file" && _cert_check_destination "$_stage/$_file" || return 1
    done
    _check_tls_certificate ACME "$_domain" "$_stage/fullchain.pem" "$_stage/privkey.pem" || return 1
    for _file in fullchain.pem privkey.pem; do
        _temp=$(mktemp "$_dir/.renew.XXXXXX") || return 1
        cp -- "$_stage/$_file" "$_temp" && chmod 0600 "$_temp" && mv -fT -- "$_temp" "$_dir/$_file" || {
            rm -f -- "$_temp"; return 1
        }
    done
    chmod 644 "$_dir/fullchain.pem" && _check_tls_certificate ACME "$_domain" "$_dir/fullchain.pem" "$_dir/privkey.pem"
}

_renew_certificate_check() {
    [ ! -L "$STATE_FILE" ] && _G_STATE=$(_st_read_object "$STATE_FILE") || return 1
    jq -e --arg domain "$_renew_domain" --arg dir "$_CERT_DIR/$_renew_domain" '
        [.vlquic,.cforigin,.web] | any(.domain==$domain and .cert==($dir+"/fullchain.pem") and
          .key==($dir+"/privkey.pem") and (.acme_method | IN("http01","dns_cf_key","dns_cf_token")))' \
        <<< "$_G_STATE" >/dev/null || return 1
    [ ! -L "$_CERT_DIR" ] && [ ! -L "$_CERT_DIR/$_renew_domain" ] || return 1
    local _file
    for _file in "${_cert_artifacts[@]}"; do _cert_check_destination "$_file" || return 1; done
}

_renew_certificate_apply() {
    local _affected _id
    [ "$_TXN_PRE_XRAY_ACTIVE" != 2 ] || return 1
    _affected=$(_cert_affected_inbounds '' 1) || return 1
    local _web_reload=0
    if [ "$(st_get '.web.domain')" = "$_renew_domain" ]; then
        _web_snapshot renew || return 1
        _web_reload=$_TXN_WEB_ACTIVE
    fi
    if [ "$_register" = 1 ]; then _cert_stage_acme "$_renew_domain" || return 1; fi
    _cert_publish_pair "$_renew_domain" || return 1
    for _id in $_affected; do
        _check_tls_certificate "$_id" "$(st_get ".$_id.domain")" "$(st_get ".$_id.cert")" "$(st_get ".$_id.key")" || return 1
    done
    if [ "$_web_reload" = 1 ]; then
        svc_exec_mut restart "$_SVC_WEB" && svc_verify_health "$_SVC_WEB" 6 && _reality_site_check || return 1
    fi
    [ -n "$_affected" ] || return 0
    _xray_upgrade_test_config "$XRAY_BIN" || return 1
    [ "$_TXN_PRE_XRAY_ACTIVE" = 1 ] || return 0
    _TXN_XRAY_RESTART_ATTEMPTED=1
    svc_exec_mut restart "$_SVC_XRAY" && svc_verify_health "$_SVC_XRAY" 6
}

_renew_certificate() {
    local _renew_domain="$1" _register="${2:-0}"
    [[ $_renew_domain =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
    local -a _cert_artifacts=("$_CERT_DIR/$1/fullchain.pem" "$_CERT_DIR/$1/privkey.pem")
    _transaction_run '应用续期证书' --check _renew_certificate_check _renew_certificate_apply
}

acme_install_cert_to_state() {
    local _module="$1" _domain="$2" _method="${3:-manual}" _dir
    case "$_module" in
        web) _web_hook_available || return 1 ;;
        vlquic|cforigin) [ "$(st_get '.web.domain')" != "$_domain" ] || return 1 ;;
        *) return 1 ;;
    esac
    val_domain "$_domain" >/dev/null || return 1
    _dir="${_CERT_DIR}/${_domain}"
    if _cert_hook_available; then
        _cert_stage_acme "$_domain" && _cert_publish_pair "$_domain" || { log_error '暂存或校验证书失败'; return 1; }
    else
        log_warn '管理脚本未安装或不支持回调，使用原有文件续期。更新脚本后可在证书菜单启用受控续期。'
        # Config is applied only after the certificate and state have both been prepared.
        "${HOME}/.acme.sh/acme.sh" --install-cert -d "${_domain}" --ecc \
            --fullchain-file "${_dir}/fullchain.pem" --key-file "${_dir}/privkey.pem" \
            || { log_error "证书安装失败"; return 1; }
    fi
    chmod 700 "${_dir}" 2>/dev/null || true
    chmod 600 "${_dir}/privkey.pem" 2>/dev/null || true
    chmod 644 "${_dir}/fullchain.pem" 2>/dev/null || true
    st_set '.[$inbound_id] += {domain:$domain,cert:($dir+"/fullchain.pem"),key:($dir+"/privkey.pem"),acme_method:$method} |
            ._managed_cert_domains = (((._managed_cert_domains | arrays // []) + [$domain]) | unique)' \
        --arg inbound_id "${_module}" --arg domain "${_domain}" --arg dir "${_dir}" --arg method "${_method}"
}

_acme_check_http01_port() {
    if port_mgr_in_use 80; then
        log_error "80/tcp 已被占用，无法使用 HTTP-01 standalone"
    elif [ "$?" = 1 ]; then
        return 0
    else
        log_error "无法确认 80/tcp 是否空闲，无法使用 HTTP-01 standalone"
    fi
    return 1
}

acme_issue_http01() {
    local _domain="$1" _email="${2:-}"
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_email:-}" ] || { log_error "ACME 邮箱不能为空"; return 1; }
    _acme_check_http01_port || return 1
    acme_install "${_email}" http01 || return 1
    mkdir -p "${_CERT_DIR}/${_domain}"
    log_step "HTTP-01 standalone 签发证书（按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" none "" "" http01 \
        || { log_error "HTTP-01 签发失败；请检查 A 记录、80/tcp 端口、DNS only，以及 VPS 到 CA 的 443 出站连通性"; return 1; }
    acme_install_cert "${_domain}" "http01"
}

acme_issue_http01_to_state() {
    local _prefix="$1" _domain="$2" _email="${3:-}"
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_email:-}" ] || { log_error "ACME 邮箱不能为空"; return 1; }
    _acme_check_http01_port || return 1
    acme_install "${_email}" http01 || return 1
    log_step "HTTP-01 standalone 签发证书（按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" none "" "" http01 \
        || { log_error "HTTP-01 签发失败；请检查 A 记录、80/tcp 端口、DNS only，以及 VPS 到 CA 的 443 出站连通性"; return 1; }
    mkdir -p -m 700 "${_CERT_DIR}/${_domain}" || return 1
    acme_install_cert_to_state "${_prefix}" "${_domain}" "http01"
}

