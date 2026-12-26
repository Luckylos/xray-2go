# Entrypoint
# ==============================================================================
main() {
    if is_standalone && [ "$#" = 1 ] && [[ $1 == doctor || $1 == check-update ]]; then
        _standalone_use_tools readonly || return 1
    fi
    if [ "$#" = 1 ] && [ "$1" = check-update ]; then _core_check; return $?; fi

    if [ "$#" = 1 ] && [ "$1" = doctor ]; then _doctor; return $?; fi
    if [ "${1:-}" = --_renew-cert ]; then
        is_standalone && return 1
        [ "$#" -eq 2 ] && check_root && platform_detect_init && _renew_certificate "$2"
        return $?
    fi
    local _update_control=''
    if [ "${1:-}" = --_xray-update-start ]; then
        [ "$#" -eq 2 ] && [ -d "$2" ] && [ "/proc/${BASHPID}/fd/9" -ef "${_LOCK_FILE}" ] || return 1
        [ "${X2G_HANDOFF_ROOT:-}" = "$WORK_DIR" ] || return 1
        unset X2G_HANDOFF_ROOT
        _update_control="$2"
        _TXN_LOCK_FD=9 _TXN_LOCK_BORROWED=1
        shift 2
    fi
    parse_args "$@" || { usage; return 1; }
    if [ "${_CLI_ACTION}" = help ]; then
        cli_dispatch
        return
    fi
    if is_standalone; then
        if _uninstall_pending; then
            _standalone_safe_root || return 1
            # 卸载不依赖下载工具，只加载仍可用的状态解析器。
            if [ -x "$_X2G_ROOT/tools/usr/bin/jq" ]; then _standalone_use_tools || log_warn "卸载恢复将跳过损坏的私有 jq"; fi
        else
            if [ -z "$_update_control" ]; then _standalone_prepare || return 1; fi
            _standalone_use_tools || return 1
        fi
    else
        check_root
    fi
    if _uninstall_pending; then
        [ -z "${_update_control}" ] || return 1
        [ "${_CLI_ACTION}" = menu ] || { log_error "卸载未完成，请从主菜单选择继续卸载"; return 1; }
        _menu_pending_uninstall
        return $?
    fi
    platform_detect_init || return 1
    if [ -z "${_update_control}" ]; then
        _require_flock || return 1
        _transaction_lock_acquire || { log_error "启动初始化需要可用的部署写锁"; return 1; }
    fi
    local _startup_rc=0
    if _uninstall_pending; then
        [ -z "${_update_control}" ] || return 1
        _transaction_lock_release
        if [ "${_CLI_ACTION}" = menu ]; then _menu_pending_uninstall; return $?; fi
        log_error "卸载未完成，请重新运行脚本并选择继续卸载"
        return 1
    fi
    if platform_preflight && st_init && plugin_refresh_runtime; then
        :
    else
        _startup_rc=$?
    fi
    if [ -n "${_update_control}" ]; then
        _script_handoff_candidate_gate "${_update_control}" "${_startup_rc}" || return $?
    else
        _transaction_lock_release
        [ "${_startup_rc}" -eq 0 ] || return "${_startup_rc}"
    fi
    _update_control=''
    cli_dispatch
}
_module_register_actions
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
