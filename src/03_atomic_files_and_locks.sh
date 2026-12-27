# File publication and process locking primitives
# ==============================================================================
atomic_write() {
    local _dest="$1" _content="$2" _mode="${3:-}"
    mkdir -p "$(dirname "$_dest")" 2>/dev/null || return 1
    [ ! -d "$_dest" ] || { log_error "原子写入目标是目录: $_dest"; return 1; }
    # 在当前 Shell 登记目录，退出时才能清掉命令替换使用的临时文件。
    _ensure_tmp_dir || return 1
    local _t; _t=$(tmp_file "aw_XXXXXX") || return 1
    if ! printf '%s' "$_content" > "$_t" ||
        { [ -n "$_mode" ] && ! chmod "$_mode" "$_t"; } || ! mv -T -- "$_t" "$_dest"; then
        rm -f -- "$_t"
        return 1
    fi
}
_secret_unchanged() {
    [ -f "$1" ] && [ ! -L "$1" ] &&
        [ "$(stat -c '%u:%g:%a:%h' "$1")" = "$EUID:$(id -g):600:1" ] &&
        printf '%s' "$2" | cmp -s - "$1"
}

# 备份先写入同目录临时文件，复制和权限都成功后才发布。
_atomic_backup() {
    local _dest="$1" _keep="$2" _mode="${3:-}" _tmp _ts _backup _old _kept=1
    [ -f "$_dest" ] || return 0
    _ts=$(date +%Y%m%d_%H%M%S 2>/dev/null || printf 'bak')
    _tmp=$(mktemp "$_dest.$_ts.XXXXXX") || return 1
    _backup="$_tmp.bak"
    if ! cp -- "$_dest" "$_tmp" ||
        { [ -n "$_mode" ] && ! chmod "$_mode" "$_tmp"; } || ! mv -T -- "$_tmp" "$_backup"; then
        rm -f -- "$_tmp"
        return 1
    fi
    while IFS= read -r _old; do
        [ "$_old" != "$_backup" ] || continue
        if [ "$_kept" -lt "$_keep" ]; then
            _kept=$((_kept + 1))
        else
            rm -f -- "$_old" || log_warn "历史备份轮换失败: $_old"
        fi
    done < <(ls -1t -- "$_dest".*.bak)
}
atomic_write_with_backup() {
    local _dest="$1" _content="$2" _keep="${3:-3}"
    _secret_unchanged "$_dest" "$_content" && return 0
    _atomic_backup "$_dest" "$_keep" || { log_error "备份失败，未覆盖: $_dest"; return 1; }
    atomic_write "$_dest" "$_content"
}

# 发布前设置敏感文件权限，chmod 失败不得替换目标。
atomic_write_secret() {
    atomic_write "$1" "$2" 600
}
atomic_write_secret_with_backup() {
    local _dest="$1" _content="$2" _keep="${3:-3}"
    _secret_unchanged "$_dest" "$_content" && return 0
    _atomic_backup "$_dest" "$_keep" 600 || { log_error "备份失败，未覆盖: $_dest"; return 1; }
    atomic_write_secret "$_dest" "$_content"
}

# ── 文件锁（串行化所有 read-modify-write）────────────────────────────────────
_transaction_lock_acquire() {
    command -v flock >/dev/null 2>&1 || return 1
    mkdir -p "$(dirname "${_LOCK_FILE}")" || return 1
    exec {_TXN_LOCK_FD}>"${_LOCK_FILE}" || return 1
    flock -x "${_TXN_LOCK_FD}" || {
        eval "exec ${_TXN_LOCK_FD}>&-" 2>/dev/null || true
        _TXN_LOCK_FD=""
        return 1
    }
}
_transaction_lock_release() {
    [ -n "${_TXN_LOCK_FD:-}" ] || return 0
    if [ "${_TXN_LOCK_BORROWED}" -eq 0 ]; then
        flock -u "${_TXN_LOCK_FD}" 2>/dev/null || true
    fi
    eval "exec ${_TXN_LOCK_FD}>&-" 2>/dev/null || true
    _TXN_LOCK_FD="" _TXN_LOCK_BORROWED=0
}
_deployment_lock_in_scope() {
    [ "${_TXN_ACTIVE:-0}" -eq 1 ] || [ -n "${_TXN_LOCK_FD}" ]
}
with_lock() {
    local _fn="$1"; shift
    if _deployment_lock_in_scope; then
        "${_fn}" "$@"
        return $?
    fi
    command -v flock >/dev/null 2>&1 || { log_error "flock 不可用，拒绝无锁写入"; return 1; }
    mkdir -p "$(dirname "${_LOCK_FILE}")" || return 1
    (
        flock -x 9 || { log_error "获取文件锁失败"; exit 1; }
        _G_TMP_DIR=""
        trap '_trap_exit' EXIT
        "${_fn}" "$@"
    ) 9>"${_LOCK_FILE}"
}

