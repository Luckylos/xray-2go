# §L_LIFECYCLE  系统变更生命周期（可追踪、可回滚）
# ==============================================================================
# 新部署不再修改全局 ping 权限。卸载只清理未改动的旧版文件。
lifecycle_rollback_sysctl() {
    is_standalone && return 0
    [ -f "$_SYSCTL_FILE" ] && [ ! -L "$_SYSCTL_FILE" ] || return 0
    local _meta
    _meta=$(stat -c '%u:%g:%h' "$_SYSCTL_FILE") || return 1
    if [ "$_meta" != 0:0:1 ] || ! printf '%s\n%s' '# xray2go managed - do not edit manually' \
        'net.ipv4.ping_group_range = 0 0' | cmp -s - "$_SYSCTL_FILE"; then
        log_warn "保留非原始托管配置: $_SYSCTL_FILE"
        return 0
    fi
    rm -f "${_SYSCTL_FILE}" || { log_error "sysctl drop-in 清理失败"; return 1; }
    log_info "sysctl drop-in 已清除"
}
lifecycle_apply_hosts_patch() {
    is_openrc || return 0
    [ -f "${_HOSTS_FILE}" ] && [ ! -L "${_HOSTS_FILE}" ] || return 1
    local _tmp _mapping _rc _added=0
    _tmp=$(mktemp "${_HOSTS_FILE}.xray2go.XXXXXX") || return 1
    cp -p "${_HOSTS_FILE}" "${_tmp}" || { rm -f "${_tmp}"; return 1; }
    for _mapping in '127.0.0.1 localhost' '::1 localhost'; do
        _rc=0
        awk -v ip="${_mapping% *}" '
            { sub(/#.*/, "") }
            $1 == ip { for (i=2; i<=NF; i++) if (tolower($i) == "localhost") found=1 }
            END { exit !found }
        ' "${_tmp}" && continue || _rc=$?
        [ "${_rc}" -eq 1 ] || { rm -f "${_tmp}"; return 1; }
        if [ "${_added}" -eq 0 ] && [ -s "${_tmp}" ] && [ -n "$(tail -c 1 "${_tmp}")" ]; then
            printf '\n' >> "${_tmp}" || { rm -f "${_tmp}"; return 1; }
        fi
        printf '%s\n' "${_mapping} # xray2go-managed" >> "${_tmp}" || { rm -f "${_tmp}"; return 1; }
        _added=1
    done
    if [ "${_added}" -eq 0 ]; then rm -f "${_tmp}"; return $?; fi
    mv -f -- "${_tmp}" "${_HOSTS_FILE}" || { rm -f "${_tmp}"; return 1; }
    log_ok "hosts 已补齐必要映射"
}
lifecycle_rollback_hosts() {
    if [ -f "${_HOSTS_BAK}" ]; then
        log_warn "检测到旧版 hosts 备份 ${_HOSTS_BAK}；未覆盖当前 hosts，备份已保留，请人工核对"
    fi
    [ -f "${_HOSTS_FILE}" ] && [ ! -L "${_HOSTS_FILE}" ] || return 0
    local _tmp _rc=0
    grep -Eq '^(127\.0\.0\.1|::1) localhost # xray2go-managed$' "${_HOSTS_FILE}" || _rc=$?
    [ "${_rc}" -eq 0 ] || return "$(( _rc != 1 ))"
    _tmp=$(mktemp "${_HOSTS_FILE}.xray2go.XXXXXX") || return 1
    cp -p "${_HOSTS_FILE}" "${_tmp}" && awk '
        $0 == "127.0.0.1 localhost # xray2go-managed" { next }
        $0 == "::1 localhost # xray2go-managed" { next }
        { print }
    ' "${_HOSTS_FILE}" > "${_tmp}" && mv -f -- "${_tmp}" "${_HOSTS_FILE}" || {
        rm -f "${_tmp}"
        return 1
    }
}

# ==============================================================================
