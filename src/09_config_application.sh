# 09 config application
# ==============================================================================
_config_apply_inner() {
    local _mode="${1:-}" _reload="${2:-}" _t _json _failed_config="${WORK_DIR}/config_failed.json"
    _ensure_tmp_dir || return 1
    _t=$(tmp_file "xray_next_XXXXXX.json") || return 1
    log_step "合成配置..."
    if [ "${_TXN_ACTIVE:-0}" -eq 1 ]; then
        _st_track_managed_certificates && _plugin_snapshot_ensure || { rm -f -- "${_t}"; return 1; }
    fi
    config_synthesize apply > "${_t}" || { rm -f -- "${_t}"; return 1; }

    if [ -x "${XRAY_BIN}" ]; then
        log_step "验证配置 (xray -test)..."
        if ! "${XRAY_BIN}" -test -c "${_t}" >/dev/null 2>&1; then
            if chmod 600 "${_t}" && mv -fT -- "${_t}" "${_failed_config}"; then
                log_error "config 验证失败！已保留: ${_failed_config}"
            else
                log_error "config 验证失败，config_failed.json 保存失败: ${_failed_config}"
                rm -f -- "${_t}"
            fi
            return 1
        fi
        log_ok "config 验证通过"
    elif [ "${_mode}" = tls ]; then
        log_error "xray 未就绪，无法验证换证后的配置"
        rm -f -- "${_t}"
        return 1
    else
        log_warn "xray 未就绪，跳过预检（安装阶段正常）"
    fi

    _json=$(cat "${_t}") || { rm -f -- "${_t}"; return 1; }
    atomic_write_with_backup "${CONFIG_FILE}" "${_json}" 2 || {
        rm -f -- "${_t}"
        log_error "config 写入失败"; return 1; }
    rm -f "${_t}" 2>/dev/null || true
    log_ok "config.json 已就绪"

    # 管理菜单换证可强制加载新 TLS 材料，其他配置更新仍仅重启运行中的服务。
    local _state=0
    if [ "${_reload}" != force ]; then
        _svc_runtime_state "$_SVC_XRAY" || _state=$?
        case "$_state" in
            0) ;;
            1|3) log_info "Xray 未运行，配置已写入，未重载"; return 0 ;;
            4) log_error "Xray 服务已失败，无法应用新配置"; return 1 ;;
            *) log_error "无法确认 Xray 服务状态，取消配置更新"; return 1 ;;
        esac
    fi
    svc_reload_xray "${_reload}"
}

config_apply() { with_lock _config_apply_inner "$@"; }
