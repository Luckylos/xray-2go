#!/usr/bin/env bash
# ==============================================================================
# xray-2go — 插件化代理管理脚本
# 安全基线：输入校验 · 敏感文件保护 · 原子写入 · 服务互斥 · 可回滚清理
# 协议支持：Argo · FreeFlow · Reality · VLESS-TCP · SOCKS5 · HTTP · Shadowsocks 2022 · VLESS-XHTTP-H3（均以插件形式加载）
# 平台支持：Debian/Ubuntu/RHEL系 (systemd) · Alpine (OpenRC；按需下载 cloudflared)
# ==============================================================================
set -uo pipefail  # 交互菜单使用显式返回值处理，避免 set -e 造成误退出
[ "${BASH_VERSINFO[0]}" -ge 4 ] \
    || { printf '\033[1;91m[ERR ] 需要 bash 4.0 或更高版本\033[0m\n' >&2; exit 1; }

# 在部分 curl/进程替换执行环境中，HOME 可能未导出；统一在脚本最早阶段回退，避免 set -u 下访问 HOME 直接中断。
if [ -z "${HOME:-}" ]; then
    _DETECTED_HOME=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6 || true)
    [ -n "${_DETECTED_HOME:-}" ] || _DETECTED_HOME=$(awk -F: -v uid="$(id -u)" '$3==uid{print $6; exit}' /etc/passwd 2>/dev/null || true)
    [ -n "${_DETECTED_HOME:-}" ] || _DETECTED_HOME="/root"
    export HOME="${_DETECTED_HOME}"
fi
unset _DETECTED_HOME 2>/dev/null || true

# ==============================================================================
# Global constants
# ==============================================================================
# 仅在显式测试模式下允许 runtime probe 注入临时 root；生产默认值保持不变。
if [ "${X2G_TEST_MODE:-0}" = "1" ]; then
    [ -n "${X2G_TEST_ROOT:-}" ] || {
        printf '%s\n' '[ERR ] X2G_TEST_MODE=1 时必须提供 X2G_TEST_ROOT' >&2
        exit 2
    }
    case "${X2G_TEST_ROOT}" in
        /*) : ;;
        *) printf '%s\n' '[ERR ] X2G_TEST_ROOT 必须是绝对路径' >&2; exit 2 ;;
    esac
    _X2G_ROOT="${X2G_TEST_ROOT%/}"
    [ -n "${_X2G_ROOT}" ] && [ "${_X2G_ROOT}" != "/" ] || {
        printf '%s\n' '[ERR ] X2G_TEST_ROOT 不得指向宿主根目录' >&2
        exit 2
    }
else
    _X2G_ROOT=""
fi
# 在只读路径常量初始化前选择沙盒数据根，/proc 仍指向实际内核。
readonly _PROC_ROOT="$_X2G_ROOT/proc"
_X2G_SANDBOX=0
if [ -r "$_PROC_ROOT/1/comm" ] && IFS= read -r _pid1 < "$_PROC_ROOT/1/comm" && [ "$_pid1" = tini ]; then
    _X2G_SANDBOX=1
    _X2G_ROOT="$HOME/.xray2go"
fi
readonly _X2G_ROOT _X2G_SANDBOX
# PRoot 下 Bash 从管道逐字节读取脚本很慢。让 source 批量读取后续内容。
if [ "$_X2G_SANDBOX" = 1 ] && [ "${BASH_SOURCE[0]}" = "$0" ] && [[ $0 == /dev/fd/* && -p $0 ]]; then
    source "$0"
    exit $?
fi
is_standalone() { [ "$_X2G_SANDBOX" = 1 ]; }

readonly WORK_DIR="${_X2G_ROOT}/etc/xray2go"
readonly XRAY_BIN="${WORK_DIR}/xray"
readonly ARGO_BIN="${WORK_DIR}/argo"
readonly CONFIG_FILE="${WORK_DIR}/config.json"
readonly STATE_FILE="${WORK_DIR}/state.json"
readonly PLUGIN_DIR="${WORK_DIR}/plugins"
readonly SHORTCUT="${_X2G_ROOT}/usr/local/bin/s"
readonly SELF_DEST="${_X2G_ROOT}/usr/local/bin/xray2go"

readonly _LOCK_FILE="${WORK_DIR}.lock"
readonly _UNINSTALL_PENDING="${WORK_DIR}/.uninstall_pending"
readonly _XRAY_UPGRADE_ROLLBACK="${WORK_DIR}/.xray-core-rollback"
readonly _FW_PORTS_FILE="${WORK_DIR}/.fw_ports"
readonly _FW_RULES_FILE="${WORK_DIR}/.fw_rules"
readonly _CONFIG_HASH_FILE="${WORK_DIR}/.config.sha256"
readonly _SYSCTL_FILE="${_X2G_ROOT}/etc/sysctl.d/99-xray2go.conf"
readonly _SVC_SYSTEMD_DIR="${_X2G_ROOT}/etc/systemd/system"
readonly _SVC_SYSTEMD_RUNTIME_DIR="${_X2G_ROOT}/run/systemd/system"
readonly _SVC_OPENRC_DIR="${_X2G_ROOT}/etc/init.d"
readonly _HOSTS_BAK="${WORK_DIR}/.hosts.bak"
readonly _HOSTS_FILE="${_X2G_ROOT}/etc/hosts"
readonly _ARGO_ENV_FILE="${WORK_DIR}/.argo_env"
readonly _ACME_ENV_FILE="${WORK_DIR}/.acme_env"
readonly _CERT_DIR="${WORK_DIR}/certs"

readonly _SVC_XRAY="xray2go"
readonly _SVC_WEB="xray2go-web"
readonly _WEB_BIN="${_X2G_ROOT}/usr/sbin/nginx"
readonly _WEB_PRIVATE="$WORK_DIR/web-nginx"
readonly _WEB_CONF="$WORK_DIR/web.conf"
readonly _WEB_RUN="${_X2G_ROOT}/run/$_SVC_WEB"
_TXN_WEB="" _TXN_WEB_ACTIVE=0 _TXN_WEB_ENABLED=""
readonly _SVC_TUNNEL="tunnel2go"

readonly _XRAY_MIRRORS=(
    "https://github.com/XTLS/Xray-core/releases/download"
)

readonly _XPAD_JSON='{"xPaddingObfsMode":true,"xPaddingMethod":"tokenish","xPaddingPlacement":"queryInHeader","xPaddingHeader":"X-Cache","xPaddingKey":"_Luckylos"}'

# 动态插件注册表（由 plugin_load_all 填充，非 readonly）
_PLUGIN_REGISTRY=()
declare -A _PLUGIN_FUNCTIONS=() _BUILTIN_SOURCE=() _BUILTIN_CODE=()
_MODULE_IDS="argo ff reality vltcp vlquic cforigin socks http ss2022"
readonly -a _BUILTIN_PLUGINS=($_MODULE_IDS)
# 插件快照缓存（按当前 state stamp 复用，避免重复遍历 registry）
_PLUGIN_SNAPSHOT_STAMP=""
_PLUGIN_SNAPSHOT_PORTS=""
_PLUGIN_SNAPSHOT_INBOUNDS=""

# ==============================================================================
# Temporary workspace
# ==============================================================================
_G_TMP_DIR=""
_TXN_ACTIVE=0
_TXN_DIR=""
_TXN_LOCK_FD=""
_TXN_LOCK_BORROWED=0
_TXN_PRE_STATE=""
_TXN_PRE_STATE_BASE=""
_TXN_PRE_STATE_DISK=""
_TXN_PRE_XRAY_ACTIVE=0
_TXN_XRAY_RESTART_ATTEMPTED=0
_TXN_PRE_TUNNEL_ACTIVE=0
_TXN_TUNNEL_RESTART_ATTEMPTED=0
_TXN_PRE_XRAY_ENABLED=0
_TXN_PRE_TUNNEL_ENABLED=0
declare -A _TXN_OPENRC_STARTS=()
_FW_SCOPE_DIR=""
declare -A _FW_LEDGER_STATE=()
_FW_SEQUENCE=0
_FW_RECORD_FAILED=0
_TXN_ARTIFACT_PATHS=()
_UPDATE_PID=""
_XRAY_UPGRADE_LAUNCHING=0
_XRAY_UPGRADE_PID=""
_XRAY_CORE_LAUNCHING=0
_task_pid=""
_task_launching=0
_task_previous_pid=""

trap '_trap_exit' EXIT
trap '_trap_int'  INT TERM
trap '_trap_int HUP' HUP

_trap_exit() {
    # 新版启动的有限只读任务必须先停止，worker 才能恢复发布材料。
    if [ -n "${_task_pid:-}" ] || [ "${_task_launching:-0}" -ne 0 ]; then
        trap '' HUP INT TERM
        set +m
        _xray_upgrade_cancel_task
    fi
    if [ "${_TXN_ACTIVE:-0}" -eq 1 ] && [ -n "${_TXN_DIR:-}" ]; then
        trap - EXIT
        local _keep_snapshot=0
        trap '' HUP INT TERM
        _transaction_rollback || _keep_snapshot=1
        _transaction_end "${_keep_snapshot}"
    fi
    if [ -n "${_TXN_DIR:-}" ]; then log_warn "事务快照保留于：${_TXN_DIR}"; fi
    [ -n "${_G_TMP_DIR:-}" ] && rm -rf "${_G_TMP_DIR}" 2>/dev/null || true
    [ -t 1 ] && tput cnorm 2>/dev/null || true
}
# 只向仍属本进程的已登记子进程转发；即使已退出也要回收 wait 状态。
_update_stop_child() {
    local _pid="$1" _sig="$2" _stat _state _ppid _rest
    if IFS= read -r _stat 2>/dev/null < "/proc/${_pid}/stat"; then
        read -r _state _ppid _rest <<< "${_stat##*) }"
        if [ "${_ppid}" = "${BASHPID}" ]; then
            kill -s "${_sig}" "${_pid}" 2>/dev/null || true
        fi
    fi
    wait "${_pid}" 2>/dev/null || true
}

_trap_int() {
    local _sig="${1:-TERM}" _rc=130
    [ "${_sig}" != HUP ] || _rc=129
    if [ "${_XRAY_CORE_LAUNCHING}" -ne 0 ] || [ "${_XRAY_UPGRADE_LAUNCHING}" -ne 0 ]; then
        # 若信号先于 $! 登记，只记下信号，等到可以安全转发。
        _launch_signal="${_launch_signal:-${_sig}}"
        return
    fi
    if [ -n "${_XRAY_UPGRADE_PID}" ]; then
        trap '' HUP INT TERM
        _update_stop_child "${_XRAY_UPGRADE_PID}" "${_sig}"
    fi
    if [ -n "${_UPDATE_PID}" ]; then
        trap '' HUP INT TERM
        _update_stop_child "${_UPDATE_PID}" "${_sig}"
    fi
    if [ "${_TXN_ACTIVE:-0}" -eq 1 ]; then
        local _keep_snapshot=0
        trap '' HUP INT TERM
        _transaction_rollback || _keep_snapshot=1
        _transaction_end "${_keep_snapshot}"
    fi
    printf '\n' >&2
    printf '\033[1;91m[ERR ] 已中断\033[0m\n' >&2
    exit "${_rc}"
}

_ensure_tmp_dir() {
    if [ -z "${_G_TMP_DIR:-}" ]; then
        mkdir -p "${WORK_DIR}" 2>/dev/null || true
        _G_TMP_DIR=$(mktemp -d "${WORK_DIR}/.tmp_XXXXXX") \
            || { printf '\033[1;91m[ERR ] 无法在 %s 创建临时目录\033[0m\n' "${WORK_DIR}" >&2; return 1; }
    fi
}

tmp_file() { _ensure_tmp_dir || return 1; mktemp "${_G_TMP_DIR}/${1:-tmp_XXXXXX}"; }

