# REALITY target and local site probes
# ==============================================================================
# 缺少 site_port 的历史配置仍按 SNI 选择第三方网站。只接受本机 TCP 端口。
_reality_site_port() {
    [[ $_G_STATE == *'"site_port"'* ]] || return 0
    jq -er '.reality | if has("site_port") then
        .site_port | select(type=="number" and floor==. and .>=1 and .<=65535)
        else "" end' <<< "$_G_STATE" || { log_error "Reality 网站端口无效"; return 1; }
}
_reality_target() {
    local _site
    _site=$(_reality_site_port) || return 1
    if [ -n "$_site" ]; then
        printf '127.0.0.1:%s' "$_site"
    else
        printf '%s:443' "$1"
    fi
}
_reality_site_domain() {
    local _label='[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
    [[ ${#1} -le 253 && $1 =~ ^($_label\.)+$_label$ && $1 =~ \.[a-zA-Z][^.]*$ ]] ||
        { log_error "请填写有效的 HTTPS 网站域名"; return 1; }
}
_reality_site_probe() {
    local _domain="$1" _port="$2" _code
    _reality_site_domain "$_domain" || return 1
    [[ $_port =~ ^[1-9][0-9]{0,4}$ && $_port -le 65535 ]] || return 1
    command -v curl >/dev/null 2>&1 || { log_warn "缺少 curl，无法确认本机 HTTPS 网站"; return 2; }
    # 保留外部 Host 和 SNI，不使用代理、用户 curl 配置、重定向或不安全证书选项。
    local -a _request=(-q --noproxy '*' --connect-to "$_domain:443:127.0.0.1:$_port"
        --tlsv1.3 --connect-timeout 3 --max-time 6 -s -o /dev/null -w '%{http_code}' "https://$_domain/")
    if [ "${3:-}" = doctor ]; then
        # 只返回分类。分别检查解析器与 curl，避免把断流或解析失败误报为端口通告。
        _code=$(
            local -a _status
            curl "${_request[@]}" -D - 2>/dev/null | _doctor_site_headers "$_port"
            _status=("${PIPESTATUS[@]}")
            [ "${_status[1]}" = 0 ] || exit 2
            [ "${_status[0]}" = 0 ]
        ) || {
            if [ "$?" = 2 ]; then log_warn "Alt-Svc 未确认"; return 2; fi
            _code=failed
        }
        case $_code in
            backend) echo "Alt-Svc 通告后端端口 $_port"; return 3 ;;
            other) echo "Alt-Svc 通告其他非 443 端口，请核对"; return 3 ;;
            ok) echo "Alt-Svc 未发现非预期端口通告"; return 0 ;;
            failed) ;;
            *) return 2 ;;
        esac
    elif _code=$(curl "${_request[@]}" 2>/dev/null) && [[ $_code =~ ^[23][0-9]{2}$ ]]; then
        return 0
    fi
    log_error "本机网站检查失败，请检查 HTTPS 端口、TLS 1.3、证书链和首页状态"
    return 1
}

