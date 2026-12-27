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
    [ -x "$HOME/.acme.sh/acme.sh" ] || { log_error '未找到可执行的 acme.sh'; return 1; }
}

# 只比较公开证书。签发成功时必须找到本轮唯一变化，不能按目录顺序猜测。
_acme_inventory() {
    local _base="$HOME/.acme.sh/$1" _suffix _dir _hash
    for _suffix in '' _ecc _mldsa; do
        _dir="$_base$_suffix"
        [ ! -L "$_dir" ] && [ ! -L "$_dir/fullchain.cer" ] && [ ! -L "$_dir/$1.key" ] || return 1
        [ -e "$_dir/fullchain.cer" ] || continue
        [ -f "$_dir/fullchain.cer" ] || return 1
        _hash=$(sha256sum < "$_dir/fullchain.cer") || return 1
        printf '%s %s\n' "${_suffix:-rsa}" "${_hash%% *}"
    done
}

_acme_select_cert() {
    local _domain="$1" _mode="$2" _before="${3:-}" _current _type _hash _found='' _dir
    if [ "$_mode" != issued ]; then
        for _dir in "$HOME/.acme.sh/$_domain"{,_ecc,_mldsa}; do
            if [ -f "$_dir/$_domain.cer" ] && [ ! -f "$_dir/fullchain.cer" ]; then
                log_error 'ACME 目录仅有叶证书，请先用 acme.sh 恢复 fullchain.cer，或手动指定完整证书链和私钥' >&2
                return 1
            fi
        done
    fi
    _current=$(_acme_inventory "$_domain") || return 1
    while read -r _type _hash; do
        [ -n "$_type" ] || continue
        _dir="$HOME/.acme.sh/$_domain"
        [ "$_type" = rsa ] || _dir+="$_type"
        case "$_mode" in
            issued) [[ $'\n'$_before$'\n' != *$'\n'"$_type $_hash"$'\n'* ]] || continue ;;
            register)
                # 绑定已有回调时只认当前部署的证书。
                cmp -s "$_dir/fullchain.cer" "$_CERT_DIR/$_domain/fullchain.pem" || continue ;;
            reuse|source) ;;
            *) return 1 ;;
        esac
        [ -z "$_found" ] || return 1
        _found="$_type"
    done <<< "$_current"
    [ -n "$_found" ] || return 1
    if [ "$_mode" = reuse ]; then
        # 只有一个目录也不能证明 xray2go 有权改写其续期配置。
        _managed_certificate_domains <<< "$_G_STATE" |
            jq -e --arg d "$_domain" 'index($d) != null' >/dev/null || return 1
        cmp -s "$_dir/fullchain.cer" "$_CERT_DIR/$_domain/fullchain.pem" || return 1
    fi
    printf '%s' "$_found"
}

_acme_install_pair() {
    local _domain="$1" _type="$2" _dir="$HOME/.acme.sh/$1"
    local _chain="$3" _key="$4"
    shift 4
    set -- --fullchain-file "$_chain" --key-file "$_key" "$@"
    case "$_type" in
        rsa) ;;
        _ecc) _dir+=_ecc; set -- --ecc "$@" ;;
        _mldsa) _dir+=_mldsa; set -- --mldsa "$@" ;;
        *) return 1 ;;
    esac
    _check_tls_certificate ACME "$_domain" "$_dir/fullchain.cer" "$_dir/$_domain.key" || return 1
    X2G_INSTALLING_CERT=1 "$HOME/.acme.sh/acme.sh" --install-cert -d "$_domain" "$@" || return 1
    cmp -s "$_dir/fullchain.cer" "$_chain" && cmp -s "$_dir/$_domain.key" "$_key" ||
        { log_error '安装结果与选定的 ACME 证书或私钥不一致'; return 1; }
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
    local _before _mode _type _module="${7:-}" _method
    case "$_auth_mode" in
        token|key) _method="dns_cf_$_auth_mode" ;;
        none) _method=http01 ;;
        *) return 1 ;;
    esac
    for _ca in $(acme_ca_list); do
        _before=$(_acme_inventory "$_domain") || { log_error '无法安全读取 ACME 证书目录'; return 1; }
        _label=$(acme_ca_label "${_ca}")
        log_step "ACME CA: ${_label}"
        # 仅为本次请求指定 CA 与邮箱，不修改共享账户文件或全局默认 CA。
        local -a _issue_args=(--issue --server "$_ca" -d "$_domain" --accountemail "$_email")
        _issue_rc=0
        case "${_issue_mode}" in
            dns_cf)
                case "${_auth_mode}" in
                    token)
                        _issue_out=$(CF_Token="${_auth_a}" CF_Zone_ID="${_auth_b}" CF_Account_ID="" CF_Key="" CF_Email="" \
                            acme_timeout_run 600 "${HOME}/.acme.sh/acme.sh" "${_issue_args[@]}" --dns dns_cf 2>&1)
                        ;;
                    key)
                        _issue_out=$(CF_Token="" CF_Zone_ID="" CF_Account_ID="" CF_Key="${_auth_a}" CF_Email="${_auth_b}" \
                            acme_timeout_run 600 "${HOME}/.acme.sh/acme.sh" "${_issue_args[@]}" --dns dns_cf 2>&1)
                        ;;
                    *)
                        log_error "未知 Cloudflare 认证模式: ${_auth_mode}"; return 1 ;;
                esac
                ;;
            http01)
                _issue_out=$(acme_timeout_run 600 "${HOME}/.acme.sh/acme.sh" "${_issue_args[@]}" --standalone --httpport 80 2>&1)
                ;;
            *)
                log_error "未知 ACME 签发模式: ${_issue_mode}"; return 1 ;;
        esac || _issue_rc=$?
        _last_out="${_issue_out}"
        printf '%s\n' "${_issue_out}" | redact_sensitive
        if [ "$_issue_rc" -eq 0 ]; then
            _mode=issued
        elif [[ $_issue_out == *'is no longer recommended, please use'* ||
                $_issue_out == *'Unknown parameter:'* || $_issue_out == *'Unsupported --keylength'* ]]; then
            log_error 'acme.sh 拒绝签发参数，请检查本机 acme.sh 版本及参数兼容性'
            return 1
        elif [ "$_issue_rc" -eq 2 ] && [[ $_issue_out == *'Skipping. Next renewal time is:'* ||
                                          $_issue_out == *'Domains not changed.'* ]]; then
            _mode=reuse
        elif [ "$_issue_rc" -eq 2 ]; then
            log_error 'acme.sh 跳过签发，无法确认原因，已停止切换 CA。请检查证书的有效期和续期设置'
            return 1
        elif [[ $_issue_out == *'Invalid API Token'* || $_issue_out == *'Invalid API key'* ||
                $_issue_out == *'Invalid request headers'* ]]; then
            log_error 'Cloudflare 身份验证失败，请核对凭据及权限'
            return 1
        else
            log_warn "${_label} 签发失败"
            continue
        fi
        _type=$(_acme_select_cert "$_domain" "$_mode" "$_before") || {
            log_error '无法唯一确认本次 ACME 证书，请核对同域名证书目录或手动指定证书'
            return 1
        }
        [ "$_mode" = issued ] && log_ok "${_label} 签发成功" || log_info '证书未到续期时间，复用已有证书'
        [ -n "$_module" ] || return 0
        mkdir -p -m 700 "$_CERT_DIR/$_domain" || return 1
        acme_install_cert_to_state "$_module" "$_domain" "$_method" "$_type" || return 1
        return 0
    done
    if printf '%s\n' "${_last_out}" | grep -qE 'retryafter=[0-9]+|too large \(> 600\)'; then
        log_error "CA 要求等待后重试；请稍后重试，或切换其它 CA/手动证书"
    elif printf '%s\n' "${_last_out}" | grep -qE 'curl: \(28\)|Cannot init API'; then
        log_error "所有 CA 均失败；检测到 ACME API 网络不可达/超时，请检查 VPS 到 CA 的 443 出站连通性"
    elif [ "$_issue_mode" = http01 ]; then
        log_error 'HTTP-01 签发失败，请核对域名解析、80/tcp 端口和 CA 连通性'
    else
        log_error 'DNS-01 签发失败，请核对 DNS 验证记录、Cloudflare 权限和 CA 连通性'
    fi
    return 1
}

acme_cf_find_zone() {
    local _domain="$1" _token="$2" _name _resp _zone_id
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_token:-}" ] || { log_error "Cloudflare API Token 不能为空"; return 1; }
    case "${_token}" in *$'\r'*|*$'\n'*|*"'"*) log_error "Cloudflare API Token 含非法字符"; return 1;; esac

    _name="${_domain}"
    while [ -n "${_name:-}" ] && [ "${_name#*.}" != "${_name}" ]; do
        local _status _rc=0
        _resp=$(curl -q -sS --connect-timeout 5 --max-time 15 -w '\n%{http_code}' \
            -H @- <<< "Authorization: Bearer ${_token}" \
            --get "https://api.cloudflare.com/client/v4/zones" \
            --data-urlencode "name=${_name}" \
            --data-urlencode "status=active" \
            --data-urlencode "per_page=1" 2>/dev/null) || _rc=$?
        case $_rc in
            0) ;;
            28) log_error 'Cloudflare API 查询超时'; return 1 ;;
            *) log_error "无法连接 Cloudflare API (curl $_rc)"; return 1 ;;
        esac
        _status=${_resp##*$'\n'}
        case $_status in
            200) ;;
            401) log_error 'Cloudflare 认证失败，请检查 Token'; return 1 ;;
            403) log_error 'Cloudflare 拒绝访问，请检查 Token 权限和作用范围'; return 1 ;;
            429) log_error 'Cloudflare API 限流，请稍后重试'; return 1 ;;
            5[0-9][0-9]) log_error 'Cloudflare API 服务异常，请稍后重试'; return 1 ;;
            [0-9][0-9][0-9]) log_error "Cloudflare API 请求失败 (HTTP $_status)"; return 1 ;;
            *) log_error 'Cloudflare HTTP 响应格式异常'; return 1 ;;
        esac
        # 只有明确的空结果才继续查询父域名，其他错误不得被掩盖。
        _zone_id=$(jq -ers --arg name "$_name" '
            if length != 1 then error("response") else .[0] end |
            if .success == false then "!api"
            elif .success != true or (.result|type) != "array" then error("result")
            elif .result == [] then ""
            elif (.result|length)==1 and (.result[0].name|ascii_downcase)==($name|ascii_downcase)
                and (.result[0].id|type)=="string" and (.result[0].id|test("^[A-Za-z0-9_-]+\\z"))
            then .result[0].id else error("zone") end' <<< "${_resp%$'\n'*}" 2>/dev/null) ||
            { log_error 'Cloudflare Zone 响应格式异常'; return 1; }
        if [ "$_zone_id" = '!api' ]; then log_error 'Cloudflare API 查询失败，请检查 Token 和权限'; return 1; fi
        if [ -n "$_zone_id" ]; then
            log_info "已自动识别 Cloudflare Zone: $_name" >&2
            printf '%s' "$_zone_id"
            return 0
        fi
        _name="${_name#*.}"
    done
    log_error "未找到 ${_domain} 对应的活跃 Zone，请检查域名托管状态和 Token 的可见范围"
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
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Token='${_token}'
CF_Zone_ID='${_zone}'
export CF_Token CF_Zone_ID
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Token；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" token "${_token}" "${_zone}" dns_cf vlquic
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
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Key='${_cf_key}'
CF_Email='${_cf_email}'
export CF_Key CF_Email
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Global Key；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email:-${_cf_email}}" key "${_cf_key}" "${_cf_email}" dns_cf vlquic
}

acme_issue_cf_token_to_state() {
    local _prefix="$1" _domain="$2" _token="$3" _email="${4:-}" _zone
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_token:-}" ] || { log_error "Cloudflare API Token 不能为空"; return 1; }
    case "${_token}" in *$'\r'*|*$'\n'*|*"'"*) log_error "Cloudflare API Token 含非法字符"; return 1;; esac
    _zone=$(acme_cf_find_zone "${_domain}" "${_token}") || return 1
    acme_install "${_email}" || return 1
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Token='${_token}'
CF_Zone_ID='${_zone}'
export CF_Token CF_Zone_ID
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Token；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" token "${_token}" "${_zone}" dns_cf "${_prefix}"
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
    atomic_write_secret "${_ACME_ENV_FILE}" "CF_Key='${_cf_key}'
CF_Email='${_cf_email}'
export CF_Key CF_Email
" || { log_error "ACME 凭证写入失败"; return 1; }
    log_step "DNS-01 签发证书（Cloudflare Global Key；按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email:-${_cf_email}}" key "${_cf_key}" "${_cf_email}" dns_cf "${_prefix}"
}

acme_install_cert() {
    acme_install_cert_to_state vlquic "$@"
}

# acme.sh 在写文件后才调用 reloadcmd。签发时已有部署锁，由当前事务直接应用。
# 未声明能力的旧脚本仍按历史函数签名识别，未知版本不能降级。
_script_hook_supported() {
    local _marker
    _marker=$(grep "^# XRAY2GO_${1}_HOOK=" "$SELF_DEST") || {
        [ "$?" = 1 ] && grep -Fqx "$2() {" "$SELF_DEST"
        return
    }
    [ "$_marker" = "# XRAY2GO_${1}_HOOK=1" ]
}

_cert_hook_available() {
    [ -x "$SELF_DEST" ] && _uninstall_script_is_managed "$SELF_DEST" &&
        _script_hook_supported CERT _renew_certificate
}

_cert_stage_acme() {
    local _domain="$1" _stage="$HOME/.acme.sh/xray2go-$1" _file
    [[ $_domain =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
    [ ! -L "$_stage" ] && mkdir -p -m 700 "$_stage" && chmod 700 "$_stage" || return 1
    for _file in fullchain.pem privkey.pem; do
        _cert_check_destination "$_stage/$_file" || return 1
    done
    local _type="${2:-}"
    if [ -z "$_type" ]; then
        _type=$(_acme_select_cert "$_domain" register) || { log_error '无法匹配当前部署的 ACME 证书'; return 1; }
    fi
    _acme_install_pair "$_domain" "$_type" \
        "$_stage/fullchain.pem" "$_stage/privkey.pem" \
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
    local _type="${4:-}"
    if [ -z "$_type" ]; then
        _type=$(_acme_select_cert "$_domain" source) || return 1
    fi
    [ ! -L "$_CERT_DIR" ] && [ ! -L "$_dir" ] &&
        _cert_check_destination "$_dir/fullchain.pem" && _cert_check_destination "$_dir/privkey.pem" || return 1
    if _cert_hook_available; then
        _cert_stage_acme "$_domain" "$_type" && _cert_publish_pair "$_domain" || { log_error '暂存或校验证书失败'; return 1; }
    else
        log_warn '管理脚本未安装或不支持回调，使用原有文件续期。更新脚本后可在证书菜单启用受控续期。'
        # Config is applied only after the certificate and state have both been prepared.
        _acme_install_pair "$_domain" "$_type" \
            "${_dir}/fullchain.pem" "${_dir}/privkey.pem" \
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
    log_step "HTTP-01 standalone 签发证书（按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" none "" "" http01 vlquic
}

acme_issue_http01_to_state() {
    local _prefix="$1" _domain="$2" _email="${3:-}"
    val_domain "${_domain}" >/dev/null || return 1
    [ -n "${_email:-}" ] || { log_error "ACME 邮箱不能为空"; return 1; }
    _acme_check_http01_port || return 1
    acme_install "${_email}" http01 || return 1
    log_step "HTTP-01 standalone 签发证书（按 Let's Encrypt → ZeroSSL 轮换）..."
    acme_issue_with_ca_fallback "${_domain}" "${_email}" none "" "" http01 "${_prefix}"
}

