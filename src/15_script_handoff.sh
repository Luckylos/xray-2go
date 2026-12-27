# Script installation handoff and managed shortcut updates
# ==============================================================================
shortcut_is_managed() {
    local _target
    _target=$(readlink -- "${SHORTCUT}") || return 1
    [ "${_target}" = xray2go ] || [ "${_target}" = "${SELF_DEST}" ]
}

# XRAY2GO_UPDATE_HANDSHAKE=2
# XRAY2GO_HOME_LAYOUT=1
# XRAY2GO_CERT_HOOK=1
# XRAY2GO_WEB_HOOK=1
_script_candidate_compatible() {
    grep -Fqx '# XRAY2GO_UPDATE_HANDSHAKE=2' "$1" || return 1
    if is_standalone; then grep -Fqx '# XRAY2GO_HOME_LAYOUT=1' "$1" || return 1; fi
}
# 发布前写 no-old-menu；只有原锁下恢复发布材料后才能写 rolled-back。
# 新版关闭借用的锁描述符后写 ready，再等发布者释放原锁。
_script_handoff_candidate_gate() {
    local _control="$1" _rc="$2" _gate_fd
    # 经 /proc 重开可写 fd（不是 dup），并确认部署锁路径仍指向同一个 inode。
    if [ "${_rc}" -eq 0 ]; then
        if ! exec {_gate_fd}<>"/proc/${BASHPID}/fd/9"; then
            _rc=1
        elif ! [ "/proc/${BASHPID}/fd/${_gate_fd}" -ef "${_LOCK_FILE}" ]; then
            exec {_gate_fd}>&-
            _rc=1
        fi
    fi
    _transaction_lock_release # 借用的 fd 9 只关闭，不解锁。
    [ "${_rc}" -eq 0 ] || return "${_rc}"
    : > "${_control}/ready" || { exec {_gate_fd}>&-; return 1; }
    trap 'exit 129' HUP
    _xray_upgrade_task flock -x "${_gate_fd}" || _rc=$?
    exec {_gate_fd}>&-
    trap '_trap_int HUP' HUP
    [ "${_rc}" -eq 0 ] || { log_error "新版无法通过部署锁交接"; return "${_rc}"; }
    return 0
}

# 在更新子进程中运行。EXIT 处理需要在函数返回后仍能读取暂存状态。
_install_main_script() {
    _stage='' _release_state=none _updating=0 _creating_shortcut=0 _rotating_backup=0
    _update_child='' _update_launching=0 _update_previous_pid="${!:-}"
    _handoff="${1:-}"
    local _bin_dir _header _child_rc=0 _unlock_rc=0 _cancel_rc=0 _parent="${2:-}"
    local _task_pid='' _task_launching=0 _task_previous_pid=''
    # shellcheck disable=SC2317 # 由 EXIT trap 调用
    _install_main_script_cleanup() {
        local _failed=0
        trap '' HUP INT TERM
        set +m
        _xray_upgrade_cancel_task
        # 信号可以先于 $! 登记到达；恢复发布材料前必须先停止并回收新版。
        if [ "${_update_launching}" -eq 1 ] && [ "${!:-}" != "${_update_previous_pid}" ]; then
            _update_child=$!
        fi
        if [ -n "${_update_child}" ]; then
            _update_stop_child "${_update_child}" TERM
        fi
        if [ "${_release_state}" = unknown ]; then
            log_error "部署锁释放结果不明，未回滚；暂存目录已保留: ${_stage}"
            return 0
        fi
        if [ "${_release_state}" = held ] && [ -n "${_stage}" ]; then
            if [ "${_updating}" -eq 1 ] && [ ! -e "${_stage}/xray2go" ]; then
                if [ -f "${_stage}/original" ]; then
                    command mv -fT -- "${_stage}/original" "${SELF_DEST}" || _failed=1
                else
                    rm -f -- "${SELF_DEST}" || _failed=1
                fi
            fi
            if [ "${_rotating_backup}" -eq 1 ] && [ ! -e "${_stage}/previous" ]; then
                if [ -f "${_stage}/saved-backup" ]; then
                    command mv -fT -- "${_stage}/saved-backup" "${SELF_DEST}.bak" || _failed=1
                else
                    rm -f -- "${SELF_DEST}.bak" || _failed=1
                fi
            fi
            if [ "${_creating_shortcut}" -eq 1 ] && [ ! -L "${_stage}/shortcut" ] &&
               { [ -e "${SHORTCUT}" ] || [ -L "${SHORTCUT}" ]; }; then
                if ! shortcut_is_managed || ! rm -f -- "${SHORTCUT}"; then _failed=1; fi
            fi
        fi
        if [ -n "${_stage}" ]; then
            if [ "${_failed}" -ne 0 ] || ! rm -rf -- "${_stage}"; then
                log_error "更新恢复或清理失败，请检查暂存目录: ${_stage}"
                _failed=1
            fi
        fi
        if [ "${_release_state}" = held ]; then
            if [ "${_failed}" -eq 0 ] && [ -e "${_handoff}/no-old-menu" ]; then
                if : > "${_handoff}/rolled-back"; then
                    log_warn "部署锁未释放，脚本更新已回滚"
                else
                    log_error "脚本更新已回滚，但无法记录回滚结果"
                fi
            fi
            # 回滚先于解锁；初始化代码的后代可能仍继承同一个打开文件描述。
            flock -u 9 || log_error "无法释放脚本更新的部署锁"
            exec 9>&-
        fi
    }
    trap _install_main_script_cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    [ -z "${_parent}" ] || _update_wait_for_go "${_handoff}" "${_parent}" || return 1
    command -v flock >/dev/null 2>&1 || { log_error "更新需要 flock，以保护并发操作"; return 1; }
    exec 9>"${_LOCK_FILE}" || return 1
    _update_launching=1
    flock -x 9 &
    _update_child=$! _update_launching=0
    wait "${_update_child}" || { log_error "获取文件锁失败"; return 1; }
    _update_child='' _release_state=held
    ! _uninstall_pending || { log_error "卸载待继续，拒绝脚本更新"; return 1; }
    [ -d "${_handoff}" ] || return 1
    _bin_dir=$(dirname "${SELF_DEST}")
    mkdir -p -- "${_bin_dir}" || { log_error "无法创建脚本安装目录"; return 1; }

    if [ -e "${SELF_DEST}" ] || [ -L "${SELF_DEST}" ]; then
        if [ ! -f "${SELF_DEST}" ] || [ -L "${SELF_DEST}" ]; then
            log_error "脚本安装路径被占用: ${SELF_DEST}"
            return 1
        fi
    fi
    if { [ -e "${SHORTCUT}" ] || [ -L "${SHORTCUT}" ]; } && ! shortcut_is_managed; then
        log_error "快捷命令路径已被其他文件占用: ${SHORTCUT}"
        return 1
    fi
    if { [ -e "${SELF_DEST}.bak" ] || [ -L "${SELF_DEST}.bak" ]; } &&
       { [ ! -f "${SELF_DEST}.bak" ] || [ -L "${SELF_DEST}.bak" ]; }; then
        log_error "脚本备份路径被占用: ${SELF_DEST}.bak"
        return 1
    fi

    # 在目标目录所在文件系统准备新脚本，最后以 rename 原子替换。
    _stage=$(mktemp -d "${_bin_dir}/.xray2go-update.XXXXXX") || { log_error "无法创建更新暂存目录"; return 1; }
    log_step "正在下载官方 main 分支脚本..."
    _xray_upgrade_task curl -q --proto '=https' -fsS --connect-timeout 10 --max-time 30 \
        -o "${_stage}/xray2go" https://raw.githubusercontent.com/Luckylos/xray-2go/main/xray_2go.sh \
        || { log_error "下载失败，当前脚本仍可用"; return 1; }
    if ! IFS= read -r _header < "${_stage}/xray2go" ||
       { [ "${_header}" != '#!/usr/bin/env bash' ] && [ "${_header}" != '#!/bin/bash' ]; } ||
       ! _xray_upgrade_task env BASH_ENV='' "${BASH}" -n "${_stage}/xray2go"; then
        log_error "下载的脚本未通过 Bash 格式或语法检查"
        return 1
    fi
    if ! _script_candidate_compatible "${_stage}/xray2go"; then
        log_error "下载的脚本不支持当前数据目录或启动交接协议，拒绝发布"
        return 1
    fi
    chmod 755 -- "${_stage}/xray2go" || { log_error "无法设置脚本执行权限"; return 1; }

    local _replace=1
    if [ -f "${SELF_DEST}" ]; then
        if [ -x "${SELF_DEST}" ] && cmp -s -- "${_stage}/xray2go" "${SELF_DEST}"; then
            _replace=0
        else
            cp -p -- "${SELF_DEST}" "${_stage}/original" &&
                cp -p -- "${SELF_DEST}" "${_stage}/previous" &&
                chmod +x -- "${_stage}/previous" || { log_error "无法暂存当前脚本"; return 1; }
            if [ -f "${SELF_DEST}.bak" ]; then
                cp -p -- "${SELF_DEST}.bak" "${_stage}/saved-backup" || return 1
            fi
            _rotating_backup=1
        fi
    fi
    # 从首次发布修改起，旧菜单只能在确认回滚成功后恢复。
    : > "${_handoff}/no-old-menu" || return 1
    if [ ! -L "${SHORTCUT}" ]; then
        ln -s -- xray2go "${_stage}/shortcut" || return 1
        _creating_shortcut=1
        if ! mv -nT -- "${_stage}/shortcut" "${SHORTCUT}" || [ -L "${_stage}/shortcut" ]; then
            log_error "创建快捷命令失败: ${SHORTCUT}"
            return 1
        fi
    fi
    _updating="${_replace}"
    if [ "${_rotating_backup}" -eq 1 ] && ! mv -fT -- "${_stage}/previous" "${SELF_DEST}.bak"; then
        log_error "无法备份当前脚本"
        return 1
    fi
    if [ "${_replace}" -eq 1 ] && ! mv -fT -- "${_stage}/xray2go" "${SELF_DEST}"; then
        log_error "替换脚本失败"
        return 1
    fi
    _update_previous_pid="${!:-}" _update_launching=1
    ( X2G_HANDOFF_ROOT="$WORK_DIR" BASH_ENV='' exec "${BASH}" --noprofile --norc "${SELF_DEST}" --_xray-update-start "${_handoff}" ) <&0 &
    _update_child=$! _update_launching=0
    while [ ! -e "${_handoff}/ready" ]; do
        if ! kill -0 "${_update_child}" 2>/dev/null; then
            wait "${_update_child}" || _child_rc=$?
            _update_child=''
            log_error "新版未完成启动初始化，恢复原脚本"
            [ "${_child_rc}" -ne 0 ] || _child_rc=1
            return "${_child_rc}"
        fi
        sleep .05
    done
    # 解锁期间信号只记待取消，不能打断结果判定。
    trap '_cancel_rc=129' HUP
    trap '_cancel_rc=130' INT
    trap '_cancel_rc=143' TERM
    [ "${_cancel_rc}" -eq 0 ] || exit "${_cancel_rc}"
    _release_state=unknown
    flock -u 9 || _unlock_rc=$?
    case "${_unlock_rc}" in
        0) _release_state=released ;;
        74) _release_state=held ;; # util-linux EX_IOERR: flock(LOCK_UN) 失败，原锁仍在。
    esac
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    [ "${_cancel_rc}" -eq 0 ] || exit "${_cancel_rc}"
    [ "${_unlock_rc}" -eq 0 ] || return "${_unlock_rc}"
    exec 9>&-
    if rm -rf -- "${_stage}"; then _stage=''; fi
    log_ok "快捷方式和脚本已更新，正在重新载入管理菜单"
    wait "${_update_child}" || _child_rc=$?
    _update_child=''
    return "${_child_rc}"
}

module_config_update_shortcut() {
    platform_pkg_require curl || return 1
    local _rc=0 _control _launch_signal='' _stop_old_menu=0 _hup_trap _parent="${BASHPID}"
    _ensure_tmp_dir || return 1
    _control=$(mktemp -d "${_G_TMP_DIR}/script-handoff.XXXXXX") || return 1
    _hup_trap=$(trap -p HUP)
    trap '_trap_int HUP' HUP
    _XRAY_UPGRADE_LAUNCHING=1
    ( _install_main_script "${_control}" "${_parent}" ) <&0 &
    _UPDATE_PID=$!
    _XRAY_UPGRADE_LAUNCHING=0
    [ -z "${_launch_signal}" ] || _trap_int "${_launch_signal}"
    if : > "${_control}/go"; then
        wait "${_UPDATE_PID}" || _rc=$?
    else
        _update_stop_child "${_UPDATE_PID}" TERM
        _rc=1
    fi
    _UPDATE_PID=""
    if [ -e "${_control}/no-old-menu" ] && [ ! -e "${_control}/rolled-back" ]; then
        _stop_old_menu=1
    fi
    rm -rf -- "${_control}"
    # 锁已释放或结果不明；即使新版未进入菜单，也不能恢复旧菜单。
    [ "${_stop_old_menu}" -eq 0 ] || exit "${_rc}"
    if [ -n "${_hup_trap}" ]; then eval "${_hup_trap}"; else trap - HUP; fi
    return "${_rc}"
}

_module_config_save_uuid() {
    st_set '.uuid = $u' --arg u "$1" && _commit
}

module_config_update_uuid() {
    [ -f "${CONFIG_FILE}" ] || { log_warn "请先安装 Xray-2go"; return 1; }
    log_warn "更新 UUID 后，旧客户端需要重新导入节点。"
    local _v; prompt "新 UUID（回车自动生成）: " _v || return 1
    if [ -z "${_v:-}" ]; then
        _v=$(crypto_gen_uuid) || { log_error "UUID 生成失败"; return 1; }
        log_info "已生成 UUID"
    fi
    # 通过 val_uuid 统一校验，防止配置注入
    val_uuid "${_v}" >/dev/null || return 1
    _transaction_run "更新 UUID" _module_config_save_uuid "${_v}" || return 1
    log_ok "UUID 已更新"; config_print_nodes
}

