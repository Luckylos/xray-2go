# Cloudflared downloads and verification
# ==============================================================================
_alpine_download_cloudflared() {
    local _asset="cloudflared-linux-$_G_ARCH_CF" _release _tag _digest _tmp _actual
    command -v sha256sum >/dev/null || { log_error '缺少 sha256sum，无法校验 cloudflared'; return 1; }
    log_step "正在获取 Cloudflare 官方稳定版 $_asset ..."
    _release=$(curl -q -fsSL --proto '=https' --connect-timeout 10 --max-time 30 \
        https://api.github.com/repos/cloudflare/cloudflared/releases/latest |
        jq -er --arg asset "$_asset" 'select(.draft==false and .prerelease==false) |
            [.tag_name, (.assets[] | select(.name==$asset) | .digest)] | @tsv') || {
        log_error '无法获取 cloudflared 官方发布信息，请检查 GitHub 访问或预装 cloudflared'; return 1
    }
    read -r _tag _digest <<< "$_release"
    if [[ ! $_tag =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! $_digest =~ ^sha256:[a-f0-9]{64}$ ]]; then
        log_error "官方发布缺少可验证的 $_asset，请预装 cloudflared 或关闭 Argo"; return 1
    fi
    if [ "${1:-}" = update ]; then
        _actual=$(sha256sum "$ARGO_BIN") || return 1
        if [ "${_actual%% *}" = "${_digest#sha256:}" ]; then
            log_info "cloudflared 已是官方版本 $_tag"; return 3
        fi
        _transaction_snapshot_argo_binary || return 1
    fi
    (
        _tmp=$(mktemp "$WORK_DIR/.cloudflared.XXXXXX") || return 1
        trap 'rm -f -- "$_tmp"' EXIT
        curl -q -fsSL --proto '=https' --connect-timeout 15 --max-time 120 -o "$_tmp" \
            "https://github.com/cloudflare/cloudflared/releases/download/$_tag/$_asset" || {
            log_error 'cloudflared 下载失败，请检查 GitHub 访问后重试'; return 1
        }
        _actual=$(sha256sum "$_tmp") || return 1
        if [ "${_actual%% *}" != "${_digest#sha256:}" ]; then
            log_error 'cloudflared SHA256 校验失败'; return 1
        fi
        chmod 755 "$_tmp" && [ "$(_argo_version "$_tmp")" = "$_tag" ] || {
            log_error 'cloudflared 无法运行或版本不匹配'; return 1
        }
        mv -fT -- "$_tmp" "$ARGO_BIN" || return 1
        log_ok "已安装 cloudflared $_tag 到 $ARGO_BIN"
    )
}

download_cloudflared() {
    platform_detect_arch
    if [ -f "${ARGO_BIN}" ] && [ -x "${ARGO_BIN}" ]; then
        log_info "cloudflared 已存在，跳过下载"; return 0
    fi
    local _existing_cf; _existing_cf=$(command -v cloudflared 2>/dev/null || true)
    if [ -n "${_existing_cf:-}" ]; then
        cp -f "${_existing_cf}" "${ARGO_BIN}" || { log_error "复制 cloudflared 到 ${ARGO_BIN} 失败"; return 1; }
        chmod +x "${ARGO_BIN}"
        "${ARGO_BIN}" --version >/dev/null 2>&1 || { log_error "cloudflared --version 验证失败"; return 1; }
        log_ok "使用系统已安装的 cloudflared: ${_existing_cf}"
        return 0
    fi
    if is_standalone || command -v apk >/dev/null 2>&1; then
        platform_pkg_require curl || return 1
        _alpine_download_cloudflared
        return $?
    fi
    rm -f "${ARGO_BIN}" 2>/dev/null || true

    # 官方最佳实践优先：使用 Cloudflare 软件仓库/系统包管理器安装 cloudflared，避免脚本自管裸二进制校验链。
    log_step "通过系统包管理器安装 cloudflared..."
    if command -v apt-get >/dev/null 2>&1; then
        platform_pkg_require curl curl || return 1
        mkdir -p /usr/share/keyrings
        curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
            -o /usr/share/keyrings/cloudflare-main.gpg \
            || { log_error "Cloudflare GPG key 下载失败"; return 1; }
        printf 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main\n' \
            > /etc/apt/sources.list.d/cloudflared.list
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 \
            || { log_error "cloudflared 官方仓库 apt update 失败"; return 1; }
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cloudflared >/dev/null 2>&1 \
            || { log_error "cloudflared 包安装失败"; return 1; }
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        local _pm; command -v dnf >/dev/null 2>&1 && _pm="dnf" || _pm="yum"
        cat > /etc/yum.repos.d/cloudflared.repo <<'EOF'
[cloudflared]
name=cloudflared
baseurl=https://pkg.cloudflare.com/cloudflared/rpm
enabled=1
gpgcheck=1
gpgkey=https://pkg.cloudflare.com/cloudflare-main.gpg
EOF
        local -a _opts=()
        if [ "$_pm" = dnf ]; then _opts+=(--setopt=install_weak_deps=False); fi
        "${_pm}" install -y "${_opts[@]}" cloudflared >/dev/null 2>&1 \
            || { log_error "cloudflared 包安装失败"; return 1; }
    else
        log_error "当前系统无 Cloudflare 官方包仓库自动安装路径；请先按 Cloudflare 官方文档安装 cloudflared 后重试，或先在菜单中关闭 Argo"
        return 1
    fi

    local _cf_bin; _cf_bin=$(command -v cloudflared 2>/dev/null || true)
    [ -n "${_cf_bin:-}" ] || { log_error "cloudflared 安装后不可用"; return 1; }
    cp -f "${_cf_bin}" "${ARGO_BIN}" || { log_error "复制 cloudflared 到 ${ARGO_BIN} 失败"; return 1; }
    chmod +x "${ARGO_BIN}"
    "${ARGO_BIN}" --version >/dev/null 2>&1 || { log_error "cloudflared --version 验证失败"; return 1; }
    log_ok "cloudflared 已通过官方包仓库安装"
}

