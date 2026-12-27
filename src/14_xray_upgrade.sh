# Xray core upgrade workflow and rollback orchestration
# ==============================================================================
_xray_health_check() {
    local _bin="${1:-${XRAY_BIN}}"
    [ -f "${_bin}" ] && [ -x "${_bin}" ] || return 1
    "${_bin}" version >/dev/null 2>&1 || return 1
    _ensure_tmp_dir || return 1
    local _tc; _tc=$(tmp_file "xray_hc_XXXXXX.json") || return 1
    printf '{"log":{"loglevel":"none"},"inbounds":[],"outbounds":[{"protocol":"freedom"}]}\n' \
        > "${_tc}"
    "${_bin}" -test -c "${_tc}" >/dev/null 2>&1; local _rc=$?
    rm -f "${_tc}" 2>/dev/null || true
    return "${_rc}"
}

_xray_latest_tag() {
    local _tag _i
    for _i in 1 2; do
        _tag=$(curl -sfL --max-time 10 \
            "https://api.github.com/repos/XTLS/Xray-core/releases/latest" \
            2>/dev/null | jq -r 'select(.draft != true and .prerelease != true) | .tag_name // empty' 2>/dev/null) || true
        [[ "${_tag:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && { printf '%s' "${_tag}"; return 0; }
        [ "${_i}" -lt 2 ] && sleep 2
    done
    return 1
}

_xray_download_from_mirrors() {
    local _filename="$1" _dest="$2" _tag="$3"
    for _mirror in "${_XRAY_MIRRORS[@]}"; do
        log_step "下载 ${_filename} ..."
        curl -sfL --connect-timeout 15 --max-time 120 \
            -o "${_dest}" "${_mirror}/${_tag}/${_filename}"
        [ $? -eq 0 ] && [ -s "${_dest}" ] && return 0
        log_warn "镜像失败，尝试下一个..."
        rm -f "${_dest}" 2>/dev/null || true
    done
    log_error "所有镜像均下载失败: ${_filename}"; return 1
}

_xray_binary_tag() {
    local _banner
    _banner=$("$1" version 2>/dev/null) || return 1
    [[ $_banner =~ ^Xray[[:blank:]]+v?([0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) ]] || return 1
    printf 'v%s\n' "${BASH_REMATCH[1]}"
}

_xray_release_digest() {
    LC_ALL=C awk '
        toupper($0) ~ /^[[:space:]]*SHA(2-|-)?256[[:space:](=]/ {
            count++
            sub(/^[^=]*=[[:space:]]*/, "")
            sub(/[[:space:]]+$/, "")
            if (length($0)==64 && $0 ~ /^[[:xdigit:]]+$/) digest=tolower($0)
        }
        END { if (count!=1 || length(digest)!=64) exit 1; print digest }
    '
}

_xray_stage_release() {
    local _tag="$1" _stage="$2" _zip_name _z _dgst _expected _actual
    platform_detect_arch || return 1
    _zip_name="Xray-linux-${_G_ARCH_XRAY}.zip"
    _z="${_stage}/${_zip_name}"
    command -v sha256sum >/dev/null 2>&1 || { log_error "缺少 sha256sum，拒绝安装未校验 Xray 二进制"; return 1; }
    command -v unzip >/dev/null 2>&1 || { log_error "缺少 unzip，无法解压 Xray 发布包"; return 1; }
    _xray_download_from_mirrors "${_zip_name}" "${_z}" "${_tag}" || return 1
    log_step "校验 SHA256..."
    _dgst=$(curl -sfL --max-time 15 \
        "https://github.com/XTLS/Xray-core/releases/download/${_tag}/${_zip_name}.dgst" 2>/dev/null) || {
        log_error "无法下载官方 Xray SHA256 摘要"; return 1;
    }
    _expected=$(_xray_release_digest <<< "$_dgst") || { log_error "未获取到有效的 Xray SHA256 摘要"; return 1; }
    _actual=$(sha256sum "${_z}") || return 1
    if [ "${_actual%% *}" != "${_expected}" ]; then
        log_error "SHA256 校验失败"; return 1
    fi
    log_ok "SHA256 校验通过"
    unzip -p "${_z}" xray > "${_stage}/xray" || { log_error "解压 Xray 二进制失败"; return 1; }
    chmod 755 "${_stage}/xray" || return 1
    if [ "$(_xray_binary_tag "${_stage}/xray")" != "${_tag}" ] || ! _xray_health_check "${_stage}/xray"; then
        log_error "Xray 二进制版本或健康检查未通过"; return 1
    fi
    rm -f -- "$_z" || return 1
}

download_xray() (
    local _cur _tag _stage
    if _xray_health_check "${XRAY_BIN}" 2>/dev/null; then
        _cur=$(_xray_binary_tag "${XRAY_BIN}")
        log_info "xray 已存在且健康 (${_cur:-unknown})，跳过下载"; return 0
    fi
    platform_pkg_require curl && platform_pkg_require unzip || return 1
    _tag=$(_xray_latest_tag) || { log_error "无法获取 Xray 最新稳定版本号"; return 1; }
    mkdir -p "${WORK_DIR}" || return 1
    _stage=$(mktemp -d "${WORK_DIR}/.xray-install.XXXXXX") || return 1
    trap 'rm -rf -- "${_stage}"' EXIT
    _xray_stage_release "${_tag}" "${_stage}" || return 1
    mv -fT -- "${_stage}/xray" "${XRAY_BIN}" || return 1
    log_ok "Xray 安装完成 (${_tag})"
)

_xray_upgrade_hash() {
    local _sum
    _sum=$(sha256sum < "$1") || return 1
    _sum=${_sum%% *}
    [[ "${_sum}" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "${_sum}"
}

_xray_upgrade_no_pending_rollback() {
    local _record="${_XRAY_UPGRADE_ROLLBACK}" _detail
    [ -e "${_record}" ] || [ -L "${_record}" ] || return 0
    # 记录只用于诊断：不信任其中的路径，也不根据版本或散列自动恢复。
    if [ ! -L "${_record}" ] && [ -f "${_record}" ] &&
        _detail=$(jq -ser --arg work "${WORK_DIR}" '
            def identity: (.tag | test("^v[0-9]+\\.[0-9]+\\.[0-9]+\\z")) and
                          (.sha256 | test("^[0-9a-f]{64}\\z"));
            select(length == 1) | .[0] |
            select(.format == 1 and (.stage | test("^\\.xray-upgrade\\.[A-Za-z0-9]{6}\\z")) and
                   (.old | identity) and (.new | identity) and
                   (.phase | IN("replace-pending", "restore-binary", "restart-service", "verify-service"))) |
            "阶段=\(.phase)，暂存目录=\($work)/\(.stage)，旧内核=\(.old.tag) (\(.old.sha256))，新版=\(.new.tag) (\(.new.sha256))"
        ' "${_record}" 2>/dev/null); then
        log_error "上次 Xray 内核升级未完成收尾，拒绝升级：${_detail}"
    else
        log_error "Xray 内核升级回滚记录损坏或不可读，拒绝升级"
    fi
    log_error "请人工核查内核和服务状态，再持部署锁处理回滚记录：${_record}"
    return 1
}

_xray_upgrade_check_current() {
    local _tag="$1" _hash="$2"
    if _uninstall_pending || [ ! -f "${CONFIG_FILE}" ] ||
        [ ! -x "${XRAY_BIN}" ] || [ -L "${XRAY_BIN}" ] ||
        [ "$(_xray_upgrade_hash "${XRAY_BIN}")" != "${_hash}" ] ||
        [ "$(_xray_binary_tag "${XRAY_BIN}")" != "${_tag}" ]; then
        log_error "部署状态或 Xray 内核已变化，请重新检查后再试"
        return 1
    fi
}

# 调用者持有部署锁；在本次 stage 中写完整记录，再原子发布到固定路径。
_xray_upgrade_write_record() {
    local _file="$1/.rollback-record"; shift
    jq -e "$@" > "${_file}" && mv -fT -- "${_file}" "${_XRAY_UPGRADE_ROLLBACK}"
}

_xray_upgrade_note_phase() {
    { [ ! -L "${_XRAY_UPGRADE_ROLLBACK}" ] && [ -f "${_XRAY_UPGRADE_ROLLBACK}" ] &&
        _xray_upgrade_write_record "$1" --arg phase "$2" '.phase = $phase' "${_XRAY_UPGRADE_ROLLBACK}"; } ||
        log_warn "无法更新 Xray 回滚阶段 ($2)，继续恢复，请参考 ${_XRAY_UPGRADE_ROLLBACK}"
}

_xray_upgrade_cleanup() {
    local _stage="$1" _restore="$2" _running="$3" _record_owned="$4"
    if [ "${_restore}" -eq 1 ] && [ ! -e "${_stage}/xray" ]; then
        _xray_upgrade_note_phase "${_stage}" restore-binary
        if ! mv -fT -- "${_stage}/previous" "${XRAY_BIN}"; then
            log_error "恢复旧内核失败，旧内核保留在 ${_stage}/previous"
            return 1
        fi
        if [ "${_running}" -eq 1 ]; then
            _xray_upgrade_note_phase "${_stage}" restart-service
            if ! svc_exec_mut restart "${_SVC_XRAY}"; then
                log_error "已恢复旧内核，但 Xray 服务未能恢复运行 (restart-service)"
                return 1
            fi
            _xray_upgrade_note_phase "${_stage}" verify-service
            if ! svc_verify_health "${_SVC_XRAY}" 6; then
                log_error "已恢复旧内核，但 Xray 服务未能恢复运行 (verify-service)"
                return 1
            fi
        fi
        log_warn "已恢复升级前的 Xray 内核"
    fi
    # 未替换、成功回滚、或成功升级才清除本次记录；删除失败则保留 stage。
    if [ "${_record_owned}" -eq 1 ] && ! rm -f -- "${_XRAY_UPGRADE_ROLLBACK}"; then
        log_error "无法清除 Xray 回滚记录：${_XRAY_UPGRADE_ROLLBACK}（暂存目录：${_stage}）"
        return 1
    fi
    rm -rf -- "${_stage}" || log_warn "无法清理 Xray 升级暂存目录：${_stage}"
}

_xray_upgrade_service_state() {
    is_systemd || is_openrc || is_standalone || return 2
    _svc_runtime_state "$_SVC_XRAY"
}

# 仅用于内核升级和脚本启动的下载、暂存及只读检查；禁止在任务中启动服务。
# 调用者持有 _task_* 局部状态，并在 EXIT 中先 cancel_task 再回滚。
# 不在 $(...) 中调用：会把 PID 登记隔离在另一个 shell；捕获输出应重定向到文件。
_xray_upgrade_task() {
    local _rc=0
    _task_previous_pid="${!:-}" _task_launching=1
    set -m
    (
        set +m
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        "$@"
    ) </dev/null &
    _task_pid=$! _task_launching=0
    set +m
    wait "${_task_pid}" || _rc=$?
    _task_pid=""
    return "${_rc}"
}

_xray_upgrade_cancel_task() {
    local _stat _state _ppid _pgrp _rest
    if [ "${_task_launching}" -eq 1 ] && [ "${!:-}" != "${_task_previous_pid}" ]; then
        _task_pid=$!
    fi
    [ -n "${_task_pid}" ] || return 0
    # 不信任任意 PID/进程组：组长必须仍是本 worker 的直系子进程。
    if IFS= read -r _stat < "/proc/${_task_pid}/stat"; then
        read -r _state _ppid _pgrp _rest <<< "${_stat##*) }"
        if [ "${_ppid}" = "${BASHPID}" ] && [ "${_pgrp}" = "${_task_pid}" ]; then
            # 只读/暂存任务无需优雅退出；冻结后整组终止，组长不能先退出而漏掉后代。
            kill -STOP -- "-${_task_pid}" 2>/dev/null || true
            kill -KILL -- "-${_task_pid}" 2>/dev/null || true
        fi
    fi
    wait "${_task_pid}" 2>/dev/null || true
    _task_pid=""
}

_xray_upgrade_test_config() {
    XRAY_LOCATION_ASSET="${XRAY_LOCATION_ASSET:-${WORK_DIR}}" "$1" -test -c "${CONFIG_FILE}" >/dev/null 2>&1
}

# PID 登记及取消检查完成前，worker 不得取锁或修改部署。
_update_wait_for_go() {
    local _control="$1" _parent="$2" _ticks=0
    while [ ! -e "${_control}/go" ]; do
        kill -0 "${_parent}" 2>/dev/null || return 1
        _ticks=$(( _ticks + 1 )); [ "${_ticks}" -lt 600 ] || return 1
        sleep .02
    done
}

# 仅由 module_xray_upgrade 后台启动；持锁进程也负责 EXIT 回滚。
_xray_upgrade_locked() {
    local _current="$1" _current_hash="$2" _latest="$3" _control="$4" _parent="$5"
    local _stage="" _restore=0 _record_owned=0 _running=0 _state=0 _health_rc=0 _exit_rc _new_hash
    local _task_pid="" _task_launching=0 _task_previous_pid=""
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap '
        _exit_rc=$?
        trap "" HUP INT TERM
        set +m
        _xray_upgrade_cancel_task
        if [ -n "${_stage}" ] && ! _xray_upgrade_cleanup "${_stage}" "${_restore}" "${_running}" "${_record_owned}"; then
            [ "${_exit_rc}" -ne 0 ] || _exit_rc=1
        fi
        if [ "${_exit_rc}" -eq 0 ]; then
            log_ok "Xray 内核已升级：${_current} → ${_latest}" || _exit_rc=$?
        fi
        exit "${_exit_rc}"
    ' EXIT
    _update_wait_for_go "${_control}" "${_parent}" || exit 1
    _xray_upgrade_no_pending_rollback || exit 1
    _xray_upgrade_check_current "$_current" "$_current_hash" || exit 1
    # 私有目录中下载并验证，取得部署锁后再复查部署和当前内核。
    _stage=$(mktemp -d "${WORK_DIR}/.xray-upgrade.XXXXXX") || exit 1
    _xray_upgrade_task _xray_stage_release "${_latest}" "${_stage}" || exit 1
    if ! _deployment_lock_in_scope; then
        mkdir -p "$(dirname "${_LOCK_FILE}")" || exit 1
        exec 9>"${_LOCK_FILE}" || exit 1
        _xray_upgrade_task flock -x 9 || { log_error "获取文件锁失败"; exit 1; }
    fi
    _xray_upgrade_no_pending_rollback || exit 1
    _xray_upgrade_check_current "${_current}" "${_current_hash}" || exit 1
    if ! _xray_upgrade_task _xray_upgrade_test_config "${_stage}/xray"; then
        log_error "新版 Xray 未通过现有配置检查，升级已取消"
        exit 1
    fi
    _xray_upgrade_task _xray_upgrade_service_state || _state=$?
    case "${_state}" in
        0) _running=1 ;;
        1) : ;;
        *) log_error "无法确认 Xray 服务正在运行或已停止，拒绝替换内核"; exit 1 ;;
    esac
    local _available _bytes
    _available=$(df -Pk "$_stage" | awk 'NR==2 {print $4}')
    _bytes=$(stat -c %s "$XRAY_BIN") || exit 1
    if [[ $_available =~ ^[0-9]+$ ]] && (( _available * 1024 < _bytes )); then
        log_error "磁盘空间不足，无法保存回滚内核"; exit 1
    fi
    cp -p -- "${XRAY_BIN}" "${_stage}/previous" || exit 1
    if [ "$(_xray_upgrade_hash "${_stage}/previous")" != "${_current_hash}" ]; then
        log_error "暂存的旧内核与升级前不符，拒绝替换内核"
        exit 1
    fi
    _new_hash=$(_xray_upgrade_hash "${_stage}/xray") || exit 1
    _record_owned=1
    _xray_upgrade_write_record "${_stage}" -n \
        --arg stage "${_stage##*/}" --arg old "${_current}" --arg old_hash "${_current_hash}" \
        --arg new "${_latest}" --arg new_hash "${_new_hash}" '
        {format: 1, stage: $stage, phase: "replace-pending",
         old: {tag: $old, sha256: $old_hash}, new: {tag: $new, sha256: $new_hash}}
    ' || { log_error "无法创建 Xray 回滚记录，拒绝替换内核：${_XRAY_UPGRADE_ROLLBACK}"; exit 1; }
    # 同目录树内原子替换，暂存文件消失后才需要回滚。
    _restore=1
    mv -fT -- "${_stage}/xray" "${XRAY_BIN}" || exit 1
    if [ "${_running}" -eq 1 ]; then
        svc_exec_mut restart "${_SVC_XRAY}" || { log_error "新版 Xray 服务未能正常启动"; exit 1; }
        _xray_upgrade_task svc_verify_health "${_SVC_XRAY}" 6 || _health_rc=$?
        if [ "${_health_rc}" -ne 0 ]; then
            log_error "新版 Xray 服务未能正常启动"
            exit "${_health_rc}"
        fi
    fi
    _restore=0
    exit 0
}

_xray_upgrade_already_latest_locked() {
    _xray_upgrade_no_pending_rollback && _xray_upgrade_check_current "$1" "$2" || return 1
    log_info "当前内核已达到最新稳定版，无需升级"
}

_core_target() {
    case "$1" in
        latest) _xray_latest_tag ;;
        reinstall) printf '%s' "$2" ;;
        *) [[ $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
           curl -q -fsSL --max-time 15 "https://api.github.com/repos/XTLS/Xray-core/releases/tags/$1" 2>/dev/null |
               jq -er --arg tag "$1" 'select(.tag_name==$tag and .draft==false and .prerelease==false) | .tag_name' ;;
    esac
}

_core_check() {
    local _current _latest
    _current=$(_xray_binary_tag "$XRAY_BIN") && [ -n "$_current" ] || { log_error '无法读取当前版本'; return 1; }
    _latest=$(_xray_latest_tag) || { log_error '无法获取最新稳定版'; return 1; }
    echo "当前内核 $_current，最新稳定版 $_latest"
}

module_xray_upgrade() {
    local _current _current_hash _latest _answer _rc=0 _launch_signal='' _control _hup_trap _parent="${BASHPID}"
    _xray_upgrade_no_pending_rollback || return 1
    if _uninstall_pending || [ ! -f "${CONFIG_FILE}" ] || [ ! -x "${XRAY_BIN}" ] || [ -L "${XRAY_BIN}" ]; then
        log_error "请先完成 Xray-2go 部署或清理，再升级内核"
        return 1
    fi
    command -v flock >/dev/null 2>&1 || { log_error "升级内核需要 flock，以保护并发操作"; return 1; }
    _current_hash=$(_xray_upgrade_hash "${XRAY_BIN}") || { log_error "无法计算当前 Xray 内核的 SHA256"; return 1; }
    _current=$(_xray_binary_tag "${XRAY_BIN}")
    [ -n "${_current}" ] || { log_error "无法读取当前 Xray 版本"; return 1; }
    local _target="${1:-latest}"
    platform_pkg_require curl || return 1
    _latest=$(_core_target "$_target" "$_current") || { log_error '无法确认目标稳定版本'; return 1; }
    log_info "当前 Xray 内核：$_current，目标版本：$_latest"
    if jq -en --arg current "${_current#v}" --arg latest "${_latest#v}" '
        def version: split(".") | map(tonumber);
        ($current | version) >= ($latest | version)
    ' >/dev/null; then
        if [ "$_target" = latest ]; then
            with_lock _xray_upgrade_already_latest_locked "$_current" "$_current_hash"
            return $?
        fi
        if [ "$_current" != "$_latest" ]; then log_warn '降级可能缺少安全修复或不兼容当前配置'; fi
    fi
    prompt "确认安装目标内核？运行中的 Xray 将短暂重启 (y/N): " _answer || return 1
    [[ "${_answer:-}" == [yY] ]] || return 0
    _ensure_tmp_dir || return 1
    platform_pkg_require unzip || return 1
    _control=$(mktemp -d "${_G_TMP_DIR}/core-handoff.XXXXXX") || return 1
    _hup_trap=$(trap -p HUP)
    trap '_trap_int HUP' HUP
    _XRAY_CORE_LAUNCHING=1
    _xray_upgrade_locked "${_current}" "${_current_hash}" "${_latest}" "${_control}" "${_parent}" &
    _XRAY_UPGRADE_PID=$!
    _XRAY_CORE_LAUNCHING=0
    [ -z "${_launch_signal}" ] || _trap_int "${_launch_signal}"
    if : > "${_control}/go"; then
        wait "${_XRAY_UPGRADE_PID}" || _rc=$?
    else
        _update_stop_child "${_XRAY_UPGRADE_PID}" TERM
        _rc=1
    fi
    _XRAY_UPGRADE_PID=""
    rm -rf -- "${_control}"
    if [ -n "${_hup_trap}" ]; then eval "${_hup_trap}"; else trap - HUP; fi
    return "${_rc}"
}

