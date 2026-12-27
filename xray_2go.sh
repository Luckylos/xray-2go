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

# ==============================================================================
# Logging and string utilities
# ==============================================================================
if [[ -t 1 && -z ${NO_COLOR+x} && ${TERM:-} != dumb ]]; then
    readonly C_RST=$'\033[0m'  C_BOLD=$'\033[1m'
    readonly C_RED=$'\033[1;91m'  C_GRN=$'\033[1;32m'  C_YLW=$'\033[1;33m'
    readonly C_PUR=$'\033[1;35m'  C_CYN=$'\033[1;36m'
else
    readonly C_RST='' C_BOLD='' C_RED='' C_GRN='' C_YLW='' C_PUR='' C_CYN=''
fi

_require_menu_tty() {
    ( : </dev/tty ) 2>/dev/null || {
        log_error '交互菜单需要控制终端。请用 ssh -t 连接，或运行 --help 查看非交互命令。'
        return 1
    }
}

log_info()  { printf '%s[INFO]%s %s\n'  "${C_CYN}" "${C_RST}" "$*"; }
log_ok()    { printf '%s[ OK ]%s %s\n'  "${C_GRN}" "${C_RST}" "$*"; }
log_warn()  { printf '%s[WARN]%s %s\n'  "${C_YLW}" "${C_RST}" "$*" >&2; }
log_error() { printf '%s[ERR ]%s %s\n'  "${C_RED}" "${C_RST}" "$*" >&2; }
log_step()  { printf '%s[....] %s%s\n'  "${C_PUR}" "$*" "${C_RST}"; }
log_title() { printf '\n%s%s%s\n'       "${C_BOLD}${C_PUR}" "$*" "${C_RST}"; }
die()       { log_error "$1"; exit "${2:-1}"; }

prompt() {
    printf '%s%s%s' "${C_RED}" "$1" "${C_RST}" >&2
    if [ "$#" -ge 3 ]; then
        read -e -r -i "$3" "$2" </dev/tty
    else
        read -r "$2" </dev/tty
    fi
}

prompt_secret() {
    local _prompt_status=0
    read -r -s -p "${C_RED}$1${C_RST}" "$2" </dev/tty || _prompt_status=$?
    printf '\n' >&2
    return "${_prompt_status}"
}

redact_sensitive() {
    python3 -c '
import re, sys
text = sys.stdin.read()
patterns = [
    (r"(Authorization:\\s*Bearer\\s+)[^\\s\"'"'"']+", r"\\1<redacted>"),
    (r"(CF_Token=)['"'"']?[^\\s'"'"']+['"'"']?", r"\\1<redacted>"),
    (r"(CF_Key=)['"'"']?[^\\s'"'"']+['"'"']?", r"\\1<redacted>"),
    (r"(TUNNEL_TOKEN=)[A-Za-z0-9_=.-]{20,}", r"\\1<redacted>"),
    (r"(token[\"'"'"'=:\\s]+)[A-Za-z0-9_=.-]{20,}", r"\\1<redacted>"),
]
for pattern, repl in patterns:
    text = re.sub(pattern, repl, text, flags=re.I)
sys.stdout.write(text)
'
}
_pause() {
    local _d
    printf '%s按回车键继续...%s' "${C_RED}" "${C_RST}" >&2
    read -r _d </dev/tty || true
}
_hr() { printf '%s  ──────────────────────────────────%s\n' "${C_PUR}" "${C_RST}"; }

_print_link() {
    local _link="$1"
    [ -n "${_link:-}" ] && printf '%s%s%s\n' "${C_CYN}" "${_link}" "${C_RST}"
}

urlencode_path() {
    printf '%s' "$1" | sed \
        's/%/%25/g;s/ /%20/g;s/!/%21/g;s/"/%22/g;s/#/%23/g;s/\$/%24/g;
         s/&/%26/g;s/'\''/%27/g;s/(/%28/g;s/)/%29/g;s/\*/%2A/g;s/+/%2B/g;
         s/,/%2C/g;s/:/%3A/g;s/;/%3B/g;s/=/%3D/g;s/?/%3F/g;s/@/%40/g;
         s/\[/%5B/g;s/\]/%5D/g;s|/|%2F|g'
}

# ==============================================================================
# Platform detection and package helpers
# ==============================================================================
_G_INIT_SYS="" _G_ARCH_CF="" _G_ARCH_XRAY="" _G_CACHED_REALIP="" _export_ip_file=""

platform_detect_init() {
    if is_standalone; then _G_INIT_SYS=standalone; return 0; fi
    if [ -f /.dockerenv ] || grep -qE 'docker|lxc|containerd' /proc/1/cgroup 2>/dev/null; then
        log_warn "检测到容器环境，服务管理功能可能受限"
    fi
    local _pid1_comm _softlevel=''
    _G_INIT_SYS=''
    _pid1_comm=$(cat /proc/1/comm 2>/dev/null | tr -d '\n' || printf 'unknown')
    case "${_pid1_comm}" in
        systemd)
            if command -v systemctl >/dev/null 2>&1; then
                _G_INIT_SYS=systemd; return 0
            fi ;;
        init|openrc-init)
            # Alpine 可使用 BusyBox init；同时确认 OpenRC 已启动及两项工具可用。
            if command -v rc-update >/dev/null 2>&1 && command -v rc-service >/dev/null 2>&1 &&
                [ -f "${_X2G_ROOT}/run/openrc/softlevel" ] &&
                [ ! -L "${_X2G_ROOT}/run/openrc/softlevel" ]; then
                IFS= read -r _softlevel < "${_X2G_ROOT}/run/openrc/softlevel" || [ -n "${_softlevel}" ]
                if [[ ${_softlevel} =~ ^[a-zA-Z0-9_-]+$ ]]; then
                    _G_INIT_SYS=openrc; return 0
                fi
            fi ;;
    esac
    log_error "不支持或不可用的 init 系统（PID 1: ${_pid1_comm}）"
    return 1
}
is_systemd() { [ "${_G_INIT_SYS}" = "systemd" ]; }
is_openrc()  { [ "${_G_INIT_SYS}" = "openrc"  ]; }

platform_detect_arch() {
    [ -n "${_G_ARCH_XRAY:-}" ] && return 0
    case "$(uname -m)" in
        x86_64)        _G_ARCH_CF="amd64";  _G_ARCH_XRAY="64"        ;;
        x86|i686|i386) _G_ARCH_CF="386";    _G_ARCH_XRAY="32"        ;;
        aarch64|arm64) _G_ARCH_CF="arm64";  _G_ARCH_XRAY="arm64-v8a" ;;
        armv7l)        _G_ARCH_CF="armv7";  _G_ARCH_XRAY="arm32-v7a" ;;
        s390x)         _G_ARCH_CF="s390x";  _G_ARCH_XRAY="s390x"     ;;
        *) die "不支持的架构: $(uname -m)" ;;
    esac
}

# Alpine 的 BusyBox 提供 mktemp，但可能不支持 Xray 预检使用的 .json 后缀。
_mktemp_probe() {
    local _file
    _file=$(mktemp "${TMPDIR:-/tmp}/xray2go.XXXXXX$1" 2>/dev/null) || return 1
    rm -f -- "$_file" || return 2
}

platform_pkg_require() {
    local _pkg="$1" _bin="${2:-$1}"
    if command -v "${_bin}" >/dev/null 2>&1; then
        [ "$_bin" = mktemp ] || return 0
        if _mktemp_probe .json; then return 0; elif [ "$?" -eq 2 ]; then
            log_error "无法清理 mktemp 探测文件"
            return 1
        fi
        # 临时目录本身不可写时，安装软件包无济于事。
        _mktemp_probe '' || { log_error "无法在临时目录创建或清理文件"; return 1; }
    fi
    if [ "$_bin" = mktemp ] && { is_standalone || [ -n "${_update_control:-}" ]; }; then
        log_error "需要支持 .json 后缀的 mktemp，当前模式不会安装系统包，请先准备 coreutils"
        return 1
    fi
    if [ "$_bin" = curl ]; then log_error "请由系统提供支持 HTTPS 的 curl 和可信 CA"; return 1; fi
    if is_standalone; then
        case $_bin in
            unzip|openssl) _standalone_prepare "$_bin" || return 1 ;;
            *) log_error "沙盒内缺少 $_bin，未修改系统软件包"; return 1 ;;
        esac
        if [ "$_bin" = unzip ]; then
            unzip() { LD_LIBRARY_PATH="$_X2G_ROOT/tools-unzip/usr/lib/x86_64-linux-gnu" "$_X2G_ROOT/tools-unzip/usr/bin/unzip" "$@"; }
        else
            openssl() { LD_LIBRARY_PATH="$_X2G_ROOT/tools-openssl/usr/lib/x86_64-linux-gnu" "$_X2G_ROOT/tools-openssl/usr/bin/openssl" "$@"; }
        fi
        return 0
    fi
    if [ -n "${_update_control:-}" ]; then
        log_error "新版启动缺少依赖 ${_bin}，请先在正常启动中安装依赖后重试更新"
        return 1
    fi
    log_step "安装依赖: ${_pkg}"
    local _rc=0
    if command -v apt-get >/dev/null 2>&1; then
        if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${_pkg}" >/dev/null; then
            log_step "刷新 APT 软件包索引后重试: ${_pkg}"
            if DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null; then
                DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${_pkg}" >/dev/null || _rc=$?
            else
                log_error "APT 软件包索引刷新失败"
                _rc=1
            fi
        fi
    elif command -v dnf >/dev/null 2>&1; then dnf install -y --setopt=install_weak_deps=False "${_pkg}" >/dev/null || _rc=$?
    elif command -v yum >/dev/null 2>&1; then yum install -y "${_pkg}" >/dev/null || _rc=$?
    elif command -v apk >/dev/null 2>&1; then apk add --no-cache "${_pkg}" >/dev/null || _rc=$?
    else
        log_error "未找到包管理器"
        return 1
    fi
    hash -r 2>/dev/null || true
    [ "${_rc}" -eq 0 ] || { log_error "${_pkg} 安装失败"; return 1; }
    command -v "${_bin}" >/dev/null 2>&1 || { log_error "${_bin} 安装后仍不可用"; return 1; }
    if [ "$_bin" = mktemp ] && ! _mktemp_probe .json; then
        log_error "安装 coreutils 后 mktemp 仍无法创建带 .json 后缀的文件，请检查 PATH 和临时目录"
        return 1
    fi
    log_ok "${_pkg} 已就绪"
}

_require_flock() {
    if ! command -v flock >/dev/null 2>&1; then
        [ -z "${_update_control:-}" ] || return 1
        if command -v apk >/dev/null 2>&1; then
            platform_pkg_require cmd:flock flock || return 1
        else
            platform_pkg_require util-linux flock || return 1
        fi
    fi
    # 使用独立管道验证描述符加锁和解锁，避免碰触部署锁。
    ( flock -x 9 && flock -u 9 ) 9<<<'' || {
        log_error "flock 不支持所需的文件描述符锁"; return 1
    }
}

# 工具独立发布，私有库仅对指定二进制生效，不接管系统 curl 和信任链。
_standalone_tools() (
    local _tools=$1 _cmd=$2
    if [ -e "$_tools" ]; then
        _cmd="$_tools/usr/bin/$2"
        export LD_LIBRARY_PATH="$_tools/usr/lib/x86_64-linux-gnu"
    fi
    case $2 in
        jq) "$_cmd" -en true ;;
        unzip) "$_cmd" -v ;;
        openssl) "$_cmd" version ;;
        *) return 1 ;;
    esac >/dev/null 2>&1
)

_standalone_fetch() (
    local _stage=$1 _deb _key=/usr/share/keyrings/debian-archive-keyring.pgp
    [ "$(uname -m)" = x86_64 ] && grep -qx 'ID=debian' /etc/os-release &&
        grep -qx 'VERSION_CODENAME=trixie' /etc/os-release && [ -r "$_key" ] || {
        log_error "自动准备依赖仅支持 Debian 13 amd64，其他环境请预装缺少的工具"; return 1
    }
    cd "$_stage" || return 1
    mkdir -p lists/partial archives/partial empty tools || return 1
    printf 'deb [signed-by=%s] http://deb.debian.org/debian trixie main\n' "$_key" > debian.list || return 1
    printf 'deb [signed-by=%s] http://deb.debian.org/debian-security trixie-security main\n' "$_key" >> debian.list || return 1
    export APT_CONFIG="$PWD/apt.conf"
    cat > "$APT_CONFIG" <<EOF || return 1
Dir::Etc::Parts "$PWD/empty";
Dir::Etc::main "/dev/null";
Dir::Etc::sourceparts "$PWD/empty";
Dir::Etc::sourcelist "$PWD/debian.list";
Dir::State::lists "$PWD/lists";
Dir::State::extended_states "$PWD/extended_states";
Dir::Cache "$PWD";
Dir::Log "$PWD";
Acquire::Languages "none";
Acquire::http::Timeout "15";
EOF
    apt-get --error-on=any update &&
        apt-get -y --download-only --no-install-recommends --no-remove --reinstall install \
            "$2" || return 1
    for _deb in archives/*.deb; do
        dpkg-deb -x "$_deb" tools || return 1
    done
    _standalone_tools "$PWD/tools" "$2"
)

_standalone_prepare() (
    local _dir="$_X2G_ROOT" _cmd _tool=${1:-jq} _dest
    case $_tool in
        jq) _dest="$_dir/tools" ;;
        unzip|openssl) _dest="$_dir/tools-$_tool" ;;
        *) return 1 ;;
    esac
    umask 077
    [[ $HOME =~ ^/[a-zA-Z0-9._/-]+$ ]] && [ "$(realpath -e "$HOME")" = "$HOME" ] &&
        [ -w "$HOME" ] && [ "$(stat -c %u "$HOME")" = "$EUID" ] || {
        log_error "需要本人拥有、可写且规范的 HOME 目录"; return 1
    }
    for _cmd in flock mktemp; do
        command -v "$_cmd" >/dev/null || { log_error "缺少 $_cmd"; return 1; }
    done
    if [ ! -e "$_dir" ]; then mkdir -m 700 "$_dir" || return 1; fi
    _standalone_safe_root || return 1
    exec 9<"$_dir" && flock -n 9 || { log_error "无法锁定独立目录"; return 1; }
    [ -r /proc/self/stat ] && [ -r /proc/self/cmdline ] && [ -d /proc/self/fd ] &&
        [ ! -L "$_dest" ] || { log_error "无法核实进程或依赖目录"; return 1; }
    if ! _standalone_tools "$_dest" "$_tool"; then
        [ -z "${_update_control:-}" ] || return 1
        [ ! -e "$_dest" ] || { log_error "私有依赖异常，已保留原目录"; return 1; }
        local _stage
        _stage=$(mktemp -d "$_dir/.prepare.XXXXXX") || return 1
        trap 'rm -rf -- "$_stage"' EXIT
        log_step "正在准备沙盒依赖 $_tool..."
        _standalone_fetch "$_stage" "$_tool" >/dev/null && mv -T "$_stage/tools" "$_dest" ||
            { log_error "无法准备沙盒依赖，请检查 Debian 软件源、签名和目录权限"; return 1; }
    fi
)

_standalone_safe_root() {
    local _dir=$_X2G_ROOT
    [ -d "$_dir" ] && [ ! -L "$_dir" ] && [ "$(stat -c %u:%a "$_dir")" = "$EUID:700" ] &&
        [ ! -L "$_dir/tools" ] && [ ! -L "$_dir/etc" ] && [ ! -L "$WORK_DIR" ] ||
        { log_error "独立目录归属或权限异常"; return 1; }
}

_standalone_use_tools() {
    local _tools="$_X2G_ROOT/tools"
    [ -e "$_X2G_ROOT" ] || [ -L "$_X2G_ROOT" ] || return 0
    _standalone_safe_root || return 1
    [ -e "$_tools" ] || return 0
    _standalone_tools "$_tools" jq || { log_error "私有 jq 不可用"; return 1; }
    jq() { LD_LIBRARY_PATH="$_X2G_ROOT/tools/usr/lib/x86_64-linux-gnu" "$_X2G_ROOT/tools/usr/bin/jq" "$@"; }
}

platform_preflight() {
    log_step "依赖预检..."
    if command -v apk >/dev/null 2>&1; then
        platform_pkg_require coreutils mktemp || return 1
    fi
    platform_pkg_require jq || return 1
    if [ -n "${_update_control:-}" ]; then platform_pkg_require curl || return 1; fi
    if [ -f "${XRAY_BIN}" ]; then
        [ -x "${XRAY_BIN}" ] || { chmod +x "${XRAY_BIN}"; log_warn "已设置 xray 可执行权限"; }
        if [ -n "${_update_control:-}" ]; then
            _xray_upgrade_task "${XRAY_BIN}" version >/dev/null 2>&1 || log_warn "xray 二进制可能损坏"
        else
            "${XRAY_BIN}" version >/dev/null 2>&1 || log_warn "xray 二进制可能损坏"
        fi
    fi
    [ -f "${ARGO_BIN}" ] && ! [ -x "${ARGO_BIN}" ] \
        && { _transaction_snapshot_argo_binary || return 1; chmod +x "${ARGO_BIN}"; log_warn "已设置 cloudflared 可执行权限"; }
    log_ok "依赖预检通过"
}

# 节点生成通过命令替换运行，子 Shell 通过本次导出专用文件共享查询结果。
_with_export_address() {
    local _export_ip_file _rc=0
    _export_ip_file=$(mktemp) || return 1
    "$@" || _rc=$?
    rm -f -- "$_export_ip_file"
    return "$_rc"
}

platform_get_realip() {
    if [ -s "${_export_ip_file:-}" ]; then
        printf '%s' "$(<"$_export_ip_file")"
        return 0
    fi
    [ -n "${_G_CACHED_REALIP:-}" ] && { printf '%s' "${_G_CACHED_REALIP}"; return 0; }
    local _ip _org _v6 _result=""
    _ip=$(curl -sf --max-time 5 https://api.ipify.org 2>/dev/null) || true
    if [ -z "${_ip:-}" ]; then
        _v6=$(curl -sf --max-time 5 https://api6.ipify.org 2>/dev/null) || true
        [ -n "${_v6:-}" ] && _result="[${_v6}]"
    else
        _org=$(curl -sf --max-time 5 "https://ipinfo.io/${_ip}/org" 2>/dev/null) || true
        if printf '%s' "${_org:-}" | grep -qiE 'Cloudflare|UnReal|AEZA|Andrei'; then
            _v6=$(curl -sf --max-time 5 https://api6.ipify.org 2>/dev/null) || true
            [ -n "${_v6:-}" ] && _result="[${_v6}]" || _result="${_ip}"
        else
            _result="${_ip}"
        fi
    fi
    if [ -n "${_export_ip_file:-}" ]; then
        printf '%s\n' "$_result" > "$_export_ip_file" || return 1
    fi
    _G_CACHED_REALIP="${_result}"
    printf '%s' "${_G_CACHED_REALIP}"
}

platform_fix_time_sync() {
    is_standalone && return 0
    [ -f /etc/redhat-release ] || [ -f /etc/centos-release ] || return 0
    if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" != yes ]; then
        log_warn "未确认系统时间已同步，请检查时间同步服务（如 chronyd），时钟偏差会影响 TLS 和 Reality"
    fi
}

check_root() { [ "${EUID:-$(id -u)}" -eq 0 ] || die "请在 root 下运行脚本"; }

# ==============================================================================
# §L_PORT  Port Manager — 精确端口检测唯一入口
# ==============================================================================
# 0 已占用，1 确认空闲，2 无法确认。awk 读完输入，管道状态只表示查询是否成功。
_port_mgr_probe() {
    local _proto="$1" _p="$2" _tool _flags _found _hex
    local _table="${_PROC_ROOT}/net/${_proto}"
    local -a _tables=("${_table}")
    val_port "${_p}" >/dev/null || return 2
    for _tool in ss netstat; do
        command -v "${_tool}" >/dev/null 2>&1 || continue
        case "${_tool}" in
            ss)      _flags="-${_proto:0:1}lnH" ;;
            netstat) _flags="-${_proto:0:1}lnp" ;;
        esac
        _found=$("${_tool}" "${_flags}" 2>/dev/null | awk -v p="${_p}" '
            { n=split($4,a,":"); if (n>1 && a[n]==p) found=1 }
            END { print found+0 }') || continue
        [ "${_found}" = 1 ]
        return $?
    done
    # 未启用 IPv6 的内核可能没有对应的表。
    [ ! -e "${_table}6" ] || _tables+=("${_table}6")
    printf -v _hex '%04X' "$((10#${_p}))"
    _found=$(awk -v h="${_hex}" -v proto="$_proto" '
        FNR>1 && (proto!="tcp" || $4=="0A") { n=split($2,a,":"); if (a[n]==h) found=1 }
        END { print found+0 }' "${_tables[@]}" 2>/dev/null) || return 2
    [ "${_found}" = 1 ]
}

port_mgr_in_use() {
    _port_mgr_probe tcp "$1"
}

port_mgr_in_use_udp() {
    _port_mgr_probe udp "$1"
}

# SS2022 binds the same number in both TCP and UDP; a port is available only
# when neither protocol currently has a listener.
port_mgr_in_use_both() {
    local _p="$1" _tcp _udp
    if port_mgr_in_use "${_p}"; then return 0; else _tcp=$?; fi
    if port_mgr_in_use_udp "${_p}"; then return 0; else _udp=$?; fi
    [ "${_tcp}" = 1 ] && [ "${_udp}" = 1 ] || return 2
    return 1
}

_port_mgr_in_use_proto() {
    case "$1" in
        udp)  port_mgr_in_use_udp "$2" ;;
        both) port_mgr_in_use_both "$2" ;;
        *)    port_mgr_in_use "$2" ;;
    esac
}

_port_check_reserved() {
    if is_standalone && [[ ${SERVER_PORT:-} =~ ^[0-9]+$ && $1 =~ ^[0-9]+$ ]] &&
       [ "$1" -eq "$SERVER_PORT" ]; then
        log_error '不能使用 SSH 端口'
        return 1
    fi
    return 0
}

port_mgr_random_proto() {
    local _proto="${1:-tcp}"
    local _i=0 _p _start=
    case "${_proto}" in tcp|udp|both) : ;; *) log_error "未知端口协议: ${_proto}"; return 1 ;; esac
    while true; do
        # 精简环境只取一次随机起点，后续沿端口区间顺序探测，避免同秒反复播种。
        if [[ -n $_start ]] || ! _p=$(shuf -i 10000-60000 -n 1 2>/dev/null); then
            [[ -n $_start ]] || _start=$(( (RANDOM * 32768 + RANDOM) % 50001 ))
            _p=$(( 10000 + (_start + _i) % 50001 ))
        fi
        _i=$(( _i + 1 ))
        if _port_mgr_in_use_proto "${_proto}" "${_p}"; then
            [ "${_i}" -gt 30 ] && { log_error "无法找到空闲 ${_proto^^} 端口"; return 1; }
        elif [ "$?" = 1 ]; then
            printf '%s' "${_p}"
            return 0
        else
            log_error "无法确认 ${_proto^^}/${_p} 是否空闲"
            return 1
        fi
    done
}

# ==============================================================================
# Shared input, protocol, and strict JSON validation helpers.

# val_port: 限制端口为纯数字 1-65535，防止配置注入
val_port() {
    local _p="$1"
    case "${_p}" in
        ''|*[!0-9]*) log_error "非法端口值: ${_p}"; return 1 ;;
    esac
    [ "${_p}" -ge 1 ] && [ "${_p}" -le 65535 ]         || { log_error "端口超出范围: ${_p}"; return 1; }
    printf '%s' "${_p}"
}

# val_uuid: 严格匹配 UUID v4 格式，防止 JSON 注入
val_uuid() {
    printf '%s' "${1:-}" | grep -qiE         '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'         || { log_error "非法 UUID 格式"; return 1; }
    printf '%s' "${1}"
}

# val_domain: 防止域名字段注入 YAML 特殊字符
val_domain() {
    printf '%s' "${1:-}" | grep -qE         '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$'         || { log_error "非法域名格式: ${1:-}"; return 1; }
    printf '%s' "${1}"
}

# val_path: 路径只允许 / 开头的 URL-safe 字符串
val_path() {
    local _p="${1:-/}"
    case "${_p}" in /*) : ;; *) _p="/${_p}" ;; esac
    printf '%s' "${_p}" | grep -qE '^[/a-zA-Z0-9_.~-]+$'         || { log_error "非法 path 格式: ${_p}"; return 1; }
    printf '%s' "${_p}"
}

# val_listen_addr: 限制 Xray listen 为明确的 IP 监听地址，避免坏 state 导致配置失败
val_listen_addr() {
    local _a="${1:-}"
    case "${_a}" in
        0.0.0.0|127.0.0.1|::|::1) printf '%s' "${_a}"; return 0 ;;
    esac
    if printf '%s' "${_a}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
        local IFS=. _o
        for _o in ${_a}; do
            [ "${_o}" -ge 0 ] 2>/dev/null && [ "${_o}" -le 255 ] 2>/dev/null || { log_error "非法监听地址: ${_a}"; return 1; }
        done
        printf '%s' "${_a}"; return 0
    fi
    if printf '%s' "${_a}" | grep -qE '^[0-9A-Fa-f:]+$' && printf '%s' "${_a}" | grep -q ':'; then
        printf '%s' "${_a}"; return 0
    fi
    log_error "非法监听地址: ${_a}"
    return 1
}

val_plugin_name() {
    local LC_ALL=C
    [[ ${1:-} =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,63}$ ]] \
        || { log_error "插件文件名不合法: ${1:-}"; return 1; }
    printf '%s' "${1}"
}

val_argo_token() {
    local _token="${1:-}"
    [ -z "${_token}" ] || [ "${_token}" = "null" ] && return 0
    printf '%s' "${_token}" | grep -qE '^[A-Za-z0-9=_-]{20,}$' \
        || { log_error "Argo token 格式异常，拒绝写入 env"; return 1; }
    printf '%s' "${_token}"
}

val_argo_auth_state() {
    local _token _cred_b64 _cred
    _token=$(st_get '.argo.token')
    _cred_b64=$(st_get '.argo.cred_b64')
    if [ -n "${_cred_b64:-}" ] && [ "${_cred_b64}" != "null" ]; then
        _cred=$(printf '%s' "${_cred_b64}" | base64 -d 2>/dev/null) \
            || { log_error "Argo JSON 凭证不是合法 Base64"; return 1; }
        printf '%s' "${_cred}" | jq -e '
            type == "object" and
            (((.TunnelID? // "") != "") or ((.AccountTag? // "") != ""))
        ' >/dev/null 2>&1 || {
            log_error "Argo JSON 凭证缺少 TunnelID/AccountTag"; return 1;
        }
        return 0
    fi
    [ -n "${_token:-}" ] && [ "${_token}" != "null" ] \
        || { log_error "Argo 未配置 Tunnel token 或 JSON 凭证"; return 1; }
    val_argo_token "${_token}" >/dev/null || return 1
}

# Trojan 密码字符集的单一真相源：只允许 URL-safe 字符，因此密码不会破坏
# trojan:// 分享链接的 URI 结构（# ? @ & = : / 等都被拒绝）。
trojan_password_is_valid() {
    printf '%s' "${1:-}" | grep -qE '^[A-Za-z0-9._~-]{8,128}$'
}

val_trojan_password() {
    local _password="${1:-}"
    trojan_password_is_valid "${_password}" \
        || { log_error "Trojan 密码格式异常，需为 8-128 位 URL-safe 字符"; return 1; }
    printf '%s' "${_password}"
}

ss2022_method_is_valid() {
    ss2022_key_bytes "$1" >/dev/null
}

val_ss2022_method() {
    ss2022_method_is_valid "$1" \
        || { log_error "SS2022 加密方法不受支持: $1"; return 1; }
    printf '%s' "$1"
}

ss2022_key_bytes() {
    case "$1" in
        2022-blake3-aes-128-gcm) printf '16' ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) printf '32' ;;
        *) return 1 ;;
    esac
}

val_ss2022_key() {
    local _method="$1" _key="$2" _expected _decoded_bytes
    _expected=$(ss2022_key_bytes "$_method") || {
        log_error "SS2022 加密方法不受支持"; return 1;
    }
    [ -n "$_key" ] && printf '%s' "$_key" | grep -qE '^[A-Za-z0-9+/]+={0,2}$' || {
        log_error "SS2022 密钥格式异常"; return 1;
    }
    _decoded_bytes=$(printf '%s' "$_key" | base64 -d 2>/dev/null | wc -c | tr -d '[:space:]') || {
        log_error "SS2022 密钥不是合法 Base64"; return 1;
    }
    [ "$_decoded_bytes" = "$_expected" ] || {
        log_error "SS2022 密钥长度异常（需要 $_expected 字节）"; return 1;
    }
    printf '%s' "$_key"
}

_edge_scheme() {
    case "$1" in
        80|8080|8880|2052|2082|2086|2095) printf HTTP ;;
        443|2053|2083|2087|2096|8443) printf HTTPS ;;
        *) return 1 ;;
    esac
}

cf_edge_port_valid() {
    local _scheme
    _scheme=$(_edge_scheme "$1") || { log_error "Cloudflare 不支持入口端口 $1"; return 1; }
    if [ -n "${2:-}" ] && [ "$_scheme" != "$2" ]; then
        log_error "$1 是 $_scheme 端口，请选择 $2 端口"
        return 1
    fi
}

_edge_utf8_valid() {
    local LC_ALL=C _text=$1 _i=0 _length _b1 _b2 _b3 _b4
    # musl 在 C locale 下把高位字节映射到 U+DFxx，取低 8 位还原原始字节。
    [[ $_text == *[!$'\001'-$'\177']* ]] || return 0
    _length=${#_text}
    while (( _i < _length )); do
        printf -v _b1 '%d' "'${_text:_i:1}" || return 1
        _b1=$((_b1 & 255))
        if (( _b1 <= 127 )); then
            _i=$((_i + 1))
        elif (( _b1 >= 194 && _b1 <= 223 )); then
            (( _i + 1 < _length )) || return 1
            printf -v _b2 '%d' "'${_text:_i+1:1}" || return 1
            _b2=$((_b2 & 255))
            (( _b2 >= 128 && _b2 <= 191 )) || return 1
            _i=$((_i + 2))
        elif (( _b1 >= 224 && _b1 <= 239 )); then
            (( _i + 2 < _length )) || return 1
            printf -v _b2 '%d' "'${_text:_i+1:1}" || return 1
            _b2=$((_b2 & 255))
            printf -v _b3 '%d' "'${_text:_i+2:1}" || return 1
            _b3=$((_b3 & 255))
            (( _b3 >= 128 && _b3 <= 191 )) || return 1
            if (( _b1 == 224 )); then
                (( _b2 >= 160 && _b2 <= 191 )) || return 1
            elif (( _b1 == 237 )); then
                (( _b2 >= 128 && _b2 <= 159 )) || return 1
            else
                (( _b2 >= 128 && _b2 <= 191 )) || return 1
            fi
            _i=$((_i + 3))
        elif (( _b1 >= 240 && _b1 <= 244 )); then
            (( _i + 3 < _length )) || return 1
            printf -v _b2 '%d' "'${_text:_i+1:1}" || return 1
            _b2=$((_b2 & 255))
            printf -v _b3 '%d' "'${_text:_i+2:1}" || return 1
            _b3=$((_b3 & 255))
            printf -v _b4 '%d' "'${_text:_i+3:1}" || return 1
            _b4=$((_b4 & 255))
            (( _b3 >= 128 && _b3 <= 191 && _b4 >= 128 && _b4 <= 191 )) || return 1
            if (( _b1 == 240 )); then
                (( _b2 >= 144 && _b2 <= 191 )) || return 1
            elif (( _b1 == 244 )); then
                (( _b2 >= 128 && _b2 <= 143 )) || return 1
            else
                (( _b2 >= 128 && _b2 <= 191 )) || return 1
            fi
            _i=$((_i + 4))
        else
            return 1
        fi
    done
}

_edge_json_numbers_valid() {
    # JSON 字符串不能跨行。先遮掉含转义的字符串，再检查 jq 可能宽松接受的数字和 BOM。
    LC_ALL=C awk '
        {
            gsub(/"([^"\\]|\\.)*"/, "\"\"")
            if (index($0, "\357\273\277")) exit 1
            while (match($0, /[0-9+.-][0-9eE+.-]*/)) {
                token = substr($0, RSTART, RLENGTH)
                $0 = substr($0, RSTART + RLENGTH)
                if (token !~ /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$/) exit 1
            }
        }' <<< "$1"
}

_edge_read_strict_json_object() {
    local _raw
    # Bash 变量不能保存 NUL；read 遇到 NUL 时成功返回，因此在截断前拒绝。
    if IFS= read -r -d '' _raw; then return 1; fi
    _edge_utf8_valid "$_raw" || return 1
    _edge_json_numbers_valid "$_raw" || return 1
    # 在同一次解析中验证唯一对象并执行调用方的固定过滤器。
    jq -cers --arg id "${1:-}" '
        select(length == 1 and (.[0] | type == "object")) | .[0] |
    '"${2:-.}" <<< "$_raw" 2>/dev/null
}

# State ownership: in-memory state, schema, recovery, and persistence.
_G_STATE=""
_G_STATE_DISK=""
_G_STATE_BASE=""
_CFORIGIN_ISSUE=()
_VLQUIC_ISSUE=()
readonly _STATE_DEFAULT='{
  "uuid": "",
  "ports": {
    "argo":    18888,
    "ff":      80,
    "reality": 443,
    "vltcp":   1234,
    "vlquic":  443,
    "cforigin": 28888,
    "socks":   1080,
    "http":    1081,
    "ss2022": 8388
  },
  "argo": {
    "enabled":  true,
    "protocol": "ws",
    "auth_protocol": "vless",
    "trojan_password": "",
    "mode":     "fixed",
    "domain":   null,
    "token":    null
  },
  "ff": {
    "enabled":  false,
    "protocol": "none",
    "path":     "/"
  },
  "reality": {
    "enabled": false,
    "sni":     "addons.mozilla.org",
    "network": "tcp",
    "pbk":     null,
    "pvk":     null,
    "sid":     null
  },
  "vltcp": {
    "enabled": false,
    "listen":  "0.0.0.0"
  },
  "socks": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "user":    "xray2go",
    "pass":    "xray2go"
  },
  "http": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "user":    "xray2go",
    "pass":    "xray2go"
  },
  "ss2022": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "method":  "2022-blake3-aes-256-gcm",
    "key_mode": "single",
    "server_key": "",
    "user_key":   ""
  },
  "vlquic": {
    "enabled": false,
    "listen":  "0.0.0.0",
    "domain":  "",
    "cert":    "",
    "key":     "",
    "acme_method": "manual"
  },
  "cforigin": {
    "enabled": false,
    "domain":  "",
    "protocol": "ws",
    "path":    "/origin",
    "listen":  "::",
    "edge_port": 443,
    "edge_h3": false,
    "xhttp": null,
    "origin_tls": true,
    "cert":    "",
    "key":     "",
    "acme_method": "manual"
  },
  "xpad": {
    "argo":    true,
    "ff":      true,
    "reality": true
  },
  "cfip":   "cf.tencentapp.cn",
  "cfport": "443"
}'

# 缺失或 null 为成功且无输出。保留 false 和 0，查询失败不返回部分结果。
st_get() {
    local _f="$1" _v
    shift
    _v=$(jq -r "$@" "(${_f}) | select(. != null)" <<< "$_G_STATE" 2>/dev/null) || return 1
    printf '%s' "${_v}"
}

# 通过管道传递状态参数，避免密码、身份和嵌套凭据出现在 jq 命令行。
# 每层调用持有自己的进程替换描述符，直到最内层 jq 读完。
_st_update_json() {
    local _filter=$1 _type=$2 _name _value
    shift 2
    case "$_type" in
        --) jq "$@" "$_filter" <<< "$_G_STATE" ;;
        --arg|--argjson)
            [ "$#" -ge 2 ] && [[ $1 =~ ^[a-zA-Z_][a-zA-Z_0-9]*$ ]] || return 1
            _name=$1 _value=$2
            shift 2
            if [ "$_type" = --argjson ]; then
                _filter="(\$$_name | fromjson) as \$$_name | ($_filter)"
            fi
            _st_update_json "$_filter" "$@" --rawfile "$_name" <(printf '%s' "$_value") ;;
        *) return 1 ;;
    esac
}

st_set() {
    local _f="$1"; shift
    local _n
    _n=$(_st_update_json "$_f" "$@" -- 2>/dev/null) \
        || { log_error "st_set 失败: ${_f}"; return 1; }
    [ -n "${_n:-}" ] && _G_STATE="${_n}" \
        || { log_error "st_set 返回空 JSON"; return 1; }
}

xpad_of() {
    case "${1:-}" in
        argo|ff|reality) : ;;
        *) log_error "未知 xPadding 目标: ${1:-}"; return 1 ;;
    esac
    local _v
    _v=$(printf '%s' "${_G_STATE}" | jq -r --arg k "${1}" '
        if .xpad[$k] == true then "true"
        elif .xpad[$k] == false then "false"
        else empty end
    ' 2>/dev/null) || true
    [ -n "${_v:-}" ] && printf '%s' "${_v}" || printf 'true'
}

# 统一端口读取接口（单一数据源）
# 所有模块禁止硬编码端口，必须调用此函数
port_of() {
    [[ ${_G_STATE:-} =~ [^[:space:]] ]] || return 1
    st_get '.ports[$name] | if . == null or . == "" or . == "null" then 0 else . end' --arg name "$1"
}

_st_persist_inner() {
    local _json
    ! _uninstall_pending || { log_error "卸载待继续，拒绝写入状态"; return 1; }
    _st_check_disk_state || return 1
    _json=$(printf '%s\n' "${_G_STATE}" | jq . 2>/dev/null) \
        || { log_error "state 序列化失败"; return 1; }
    atomic_write_secret_with_backup "${STATE_FILE}" "${_json}" 2 || return 1
    # state.json 含 token 等敏感数据，严格限制权限
    chmod 600 "${STATE_FILE}" 2>/dev/null || true
}

# Legacy ownership is proven by an ACME method and the exact managed pair.
_managed_certificate_domains() {
    jq -c --arg dir "${_CERT_DIR}" '
        (._managed_cert_domains | arrays // []) +
        [(.vlquic, .cforigin) | objects |
            select(.acme_method == "dns_cf_token" or .acme_method == "dns_cf_key" or .acme_method == "http01") |
            select((.domain | type) == "string" and .domain != "") |
            ($dir + "/" + .domain) as $path |
            select(.cert == ($path + "/fullchain.pem") and .key == ($path + "/privkey.pem")) | .domain] |
        map(strings) | unique
    '
}

_st_track_managed_certificates() {
    local _domains
    _domains=$(_managed_certificate_domains <<< "${_G_STATE}") || return 1
    [ "${_domains}" = '[]' ] || st_set '._managed_cert_domains = $domains' --argjson domains "${_domains}"
}

st_persist() {
    local _saved
    _st_track_managed_certificates || return 1
    _saved=$(jq -c . <<< "${_G_STATE}") || return 1
    with_lock _st_persist_inner || return 1
    _G_STATE_DISK="${_saved}"
    _G_STATE_BASE="${_G_STATE}"
}

# State schema 规范化
# 将可识别的既有字段归一到当前 schema，并补齐缺失默认值
_st_normalize_schema() {
    # 一次转换保留插件字段和显式 false。首行仅返回迁移告警标记。
    local _result _warnings
    _result=$(jq -cr --argjson defaults "$_STATE_DEFAULT" '
        def missing: . == null or . == "" or . == "null";
        def default_value($v): if missing then $v else . end;
        def port_default($v): if missing or . == 0 or . == "0" then $v else . end;
        {state: ., warnings: []}
        | reduce ["argo","ff","reality","vltcp","vlquic","cforigin","socks","http","ss2022"][] as $key (.;
            if .state[$key] == null then .state[$key] = $defaults[$key] else . end
            | if (.state[$key] | type) != "object" then error("invalid module state: " + $key)
              elif (.state[$key] | has("enabled")) then
                if (.state[$key].enabled | type) != "boolean" then error("invalid module enabled state: " + $key) else . end
              else .state[$key].enabled = $defaults[$key].enabled end)
        | reduce ($defaults.ports | keys[]) as $key (.;
            .state[$key].port as $legacy
            | if ($legacy | missing) or $legacy == false then .
              elif ($legacy | tostring | test("^[0-9]+\\z")) and
                   ($legacy | tonumber | . >= 1 and . <= 65535)
              then .state.ports[$key] = ($legacy | tonumber)
              else .warnings += [$key] end
            | del(.state[$key].port)
            | .state.ports[$key] |= port_default($defaults.ports[$key]))
        | if (.state.argo.trojan_password | missing or
                 (type == "string" and test("^[A-Za-z0-9._~-]{8,128}\\z"))) then .
          else .warnings += ["password"] | .state.argo.trojan_password = "" end
        | if .state.argo.auth_protocol == "trojan" and .state.argo.protocol != "ws"
          then .warnings += ["protocol"] | .state.argo.auth_protocol = "vless" else . end
        | (.warnings | join(" ")), (.state
        | .argo.auth_protocol |= (if . == "trojan" then . else "vless" end)
        | .argo.trojan_password |= default_value("")
        | if (.xpad.enabled | type) == "boolean" then
            .xpad.enabled as $flag | .xpad += {argo:$flag, ff:$flag, reality:$flag} | del(.xpad.enabled)
          else reduce ["argo","ff","reality"][] as $key (.;
            if .xpad[$key] == null then .xpad[$key] = true else . end) end
        | .reality.network |= default_value("tcp")
        | .cfip |= default_value("cf.tencentapp.cn")
        | .cfport |= default_value("443")
        | .vltcp.listen |= default_value("0.0.0.0")
        | .socks.listen |= default_value("0.0.0.0")
        | .socks.user |= default_value("xray2go")
        | .socks.pass |= default_value("xray2go")
        | .http.listen |= default_value("0.0.0.0")
        | .http.user |= default_value("xray2go")
        | .http.pass |= default_value("xray2go")
        | .ss2022.listen |= default_value("0.0.0.0")
        | .ss2022.server_key |= default_value("")
        | .ss2022.user_key |= default_value("")
        | .vlquic.listen |= default_value("0.0.0.0")
        | .vlquic.domain |= default_value("")
        | .vlquic.cert |= default_value("")
        | .vlquic.key |= default_value("")
        | .vlquic.acme_method |= default_value("manual")
        | .ff.path |= default_value("/")
        | .ff.protocol |= default_value("none")
        | .cforigin.domain |= default_value("")
        | .cforigin.path |= default_value("/origin")
        | .cforigin.listen |= default_value("::")
        | .cforigin.edge_port |= port_default(443)
        | .cforigin.edge_h3 |= default_value(false)
        | .cforigin.origin_tls |= default_value(true)
        | .cforigin.cert |= default_value("")
        | .cforigin.key |= default_value("")
        | .cforigin.acme_method |= default_value("manual")
        | .ss2022.method |= (if . == "2022-blake3-aes-128-gcm" or . == "2022-blake3-chacha20-poly1305"
                              then . else "2022-blake3-aes-256-gcm" end)
        | .ss2022 |= (if .key_mode == "single" or .key_mode == "dual" then .
                     elif .enabled == true or .user_key != "" then .key_mode = "dual"
                     else .key_mode = "single" end)
        | .cforigin.protocol |= (if . == "xhttp" then . else "ws" end))
    ' <<< "$_G_STATE") || return 1
    _warnings=${_result%%$'\n'*}
    [[ " $_warnings " != *" password "* ]] || log_warn "检测到非法 Trojan 密码，已清空并回退为使用 UUID"
    [[ " $_warnings " != *" protocol "* ]] || log_warn "检测到非法组合 (Trojan + 非 WS)，已将 Argo 入站认证回落为 VLESS"
    _warnings=${_warnings/password/}
    _warnings=${_warnings/protocol/}
    [[ -z ${_warnings// /} ]] || log_warn "legacy 端口字段非法，已忽略: $_warnings"
    _G_STATE=${_result#*$'\n'}
    _st_track_managed_certificates
}

_st_read_object() {
    jq -ces 'if length == 1 and (.[0] | type == "object") then .[0] else error("invalid state") end' "$1" 2>/dev/null
}

_st_restore_backup() {
    local _backup="$1" _restored _damaged
    ! _uninstall_pending || return 1
    if _st_read_object "${STATE_FILE}" >/dev/null; then
        log_error "状态文件已被其他进程恢复，请重新运行"
        return 1
    fi
    _restored=$(_st_read_object "${_backup}") || { log_error "备份读取失败"; return 1; }
    _damaged=$(mktemp "${STATE_FILE}.corrupt.XXXXXX") || return 1
    if ! cat -- "${STATE_FILE}" > "${_damaged}"; then
        rm -f -- "${_damaged}"
        log_error "无法保留损坏的状态文件"
        return 1
    fi
    atomic_write_secret "${STATE_FILE}" "${_restored}" || { log_error "恢复状态文件失败"; return 1; }
    log_ok "状态已从备份恢复，损坏文件保存在 ${_damaged}"
}

_st_offer_recovery() {
    local _file _choice _backups=()
    log_error "state.json 损坏，已保留原文件"
    for _file in "${STATE_FILE}".*.bak "${STATE_FILE}.bak"; do
        [ -f "${_file}" ] && _st_read_object "${_file}" >/dev/null || continue
        _backups+=("${_file}")
        printf '  %s. %s\n' "${#_backups[@]}" "${_file}"
    done
    if [ "${#_backups[@]}" -eq 0 ]; then
        log_error "没有找到可读取的状态备份"
        return 1
    fi
    ( : </dev/tty ) 2>/dev/null || return 1
    while true; do
        prompt "输入备份编号以确认恢复（回车退出）: " _choice || return 1
        [ -n "$_choice" ] || return 1
        [[ $_choice =~ ^[1-9][0-9]{0,5}$ ]] && [ "$_choice" -le "${#_backups[@]}" ] && break
        log_error "无效编号，请输入 1 到 ${#_backups[@]} 之间的备份编号"
    done
    with_lock _st_restore_backup "${_backups[_choice - 1]}"
}

_st_read_optional_disk_state() {
    if [ -e "${STATE_FILE}" ] || [ -L "${STATE_FILE}" ]; then
        _st_read_object "${STATE_FILE}" || { log_error "无法读取当前状态文件"; return 1; }
    fi
}

_st_check_disk_state() {
    [ -n "${_G_STATE_BASE}" ] || return 0
    local _disk
    _disk=$(_st_read_optional_disk_state) || return 1
    if [ "${_disk}" != "${_G_STATE_DISK}" ]; then
        log_error "状态已被其他会话修改，请重新载入后重试"
        return 1
    fi
}

# 局部副本校验完成后再发布，查询失败不能触发身份轮换。
_st_prepare_state() {
    local _G_STATE=$1 _uuid
    _st_normalize_schema || return 1
    _uuid=$(st_get '.uuid') || return 1
    if [ -z "$_uuid" ]; then
        _uuid=$(crypto_gen_uuid) && st_set '.uuid = $u' --arg u "$_uuid" || return 1
    fi
    printf '%s' "$_G_STATE"
}

_st_refresh_transaction_state() {
    [ -n "${_G_STATE_BASE}" ] || return 0
    local _disk
    _disk=$(_st_read_optional_disk_state) || return 1
    [ "${_disk}" != "${_G_STATE_DISK}" ] || return 0
    if [ -z "${_disk}" ] || [ "${_G_STATE}" != "${_G_STATE_BASE}" ]; then
        log_error "状态已被其他会话修改，请重新载入后重试"
        return 1
    fi
    local _next
    _next=$(_st_prepare_state "$_disk") || return 1
    _G_STATE=$_next
    _G_STATE_DISK="${_disk}"
    _G_STATE_BASE="${_G_STATE}"
}

st_init() {
    local _disk="" _next
    if [ -e "${STATE_FILE}" ] || [ -L "${STATE_FILE}" ]; then
        if ! _disk=$(_st_read_object "${STATE_FILE}"); then
            _st_offer_recovery || return 1
            _disk=$(_st_read_object "${STATE_FILE}") || { log_error "无法读取恢复后的状态文件"; return 1; }
        fi
    fi
    if [ -n "$_disk" ]; then
        _next=$(_st_prepare_state "$_disk") || return 1
    else
        # 内置模板已经是当前 schema，首次初始化只需填入新身份。
        local _uuid
        _uuid=$(crypto_gen_uuid) && val_uuid "$_uuid" >/dev/null || return 1
        _next=$(jq --rawfile uuid <(printf '%s' "$_uuid") '.uuid = $uuid' <<< "$_STATE_DEFAULT") || return 1
        [ -n "$_next" ] || return 1
    fi
    _G_STATE=$_next
    _G_STATE_DISK=$_disk
    _G_STATE_BASE=$_G_STATE
    if [ -z "$_disk" ] && [ -d "$WORK_DIR" ]; then
        st_persist || { log_error "状态初始化写入失败"; return 1; }
        log_info "状态已初始化"
    fi
}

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

# Canonical edge service plans and legacy adapters
# ==============================================================================
# 旧 Argo 的单入口端口保存在根字段 cfport。
readonly _EDGE_PORT='def edge_port($m): .[$m].edge_port // (if $m=="argo" then .cfport else null end) // 443;'
# 纯入口模型供服务计划与工作台共用。旧端口只影响单入口。
readonly _EDGE_PROFILES="$_EDGE_PORT"'
    def edge_profiles($m):
        .[$m] as $svc |
        if ($m=="cforigin" or ($svc.auth_protocol // "vless")=="vless") and
            (($svc.protocol // "ws")|IN("ws","xhttp")) then
            {mode:"fixed-dual", profiles:[
                {id:"https", port:443, tls:true}, {id:"http", port:80, tls:false}
            ]}
        else
            {mode:"legacy-single", profiles:[{id:"legacy",port:edge_port($m),tls:($svc.edge_tls!=false)}]}
        end;
    def edge_profile_text:
        .profiles | reverse | map("\(if .tls then "HTTPS" else "HTTP" end) \(.port)") | join(" · ");
'

_edge_port() {
    jq -er --arg m "$1" "$_EDGE_PORT"'edge_port($m)' <<< "$_G_STATE"
}
# 只从显式状态派生服务计划。普通节点与入站共用路径，
# Argo 关闭加密后忽略保留的加密路径。不读取或修改 _G_STATE，不访问文件或网络。
_edge_resolve_service_plan() {
    local _id=$1 _projection=''
    # 端口预览只需计划中的回源端口，避免在调用端再次解析整份计划。
    if [[ ${2:-} == enabled-port ]]; then
        _projection=' | if .enabled then .origin.port // 0 else "" end'
    fi
    case "$_id" in
        argo|cforigin) ;;
        *) return 1 ;;
    esac
    _edge_read_strict_json_object "$_id" "$_EDGE_PROFILES"'
        . as $state |
        $state[$id] as $svc |
        select($svc | type == "object") |
        ($svc.enabled == true) as $enabled |
        (if $id == "argo" then ($svc.auth_protocol // "vless") else "vless" end) as $auth |
        ($svc.protocol // "ws") as $transport |
        ($auth == "vless" and $svc.enc.enabled == true) as $vless_encryption |
        (if $id == "argo" then
            if $auth == "vless" and $vless_encryption
            then ($svc.path // "/argo")
            else "/argo"
            end
         else ($svc.path // "/origin")
         end) as $server_path |
        ($id == "argo" and $auth == "vless") as $split_supported |
        ($id == "argo" and (($svc.xhttp.split | type) == "object")) as $split_configured |
        ($id == "argo" and $enabled and $auth == "vless" and $transport == "xhttp" and
            $state.reality.enabled == true and $split_configured) as $split_requested |
        {
            schema: 1,
            module: $id,
            enabled: $enabled,
            auth: {
                protocol: $auth,
                vless_encryption: $vless_encryption
            },
            transport: {
                kind: $transport,
                server_path: $server_path,
                client_path: $server_path,
                path_consistent: true
            },
            origin: {
                listen: (if $id == "argo" then "127.0.0.1" else ($svc.listen // "::") end),
                port: ($state.ports[$id] // null),
                tls: (if $id == "cforigin" then ($svc.origin_tls != false) else false end)
            },
            edge: ($state | edge_profiles($id)),
            topologies: {
                normal: {
                    static_eligible: ($enabled and
                        (if $id == "argo" then
                            (($auth == "vless" and ($transport == "ws" or $transport == "xhttp")) or
                             ($auth == "trojan" and $transport == "ws"))
                         else ($transport == "ws" or $transport == "xhttp")
                         end))
                },
                split: {
                    supported: $split_supported,
                    configured: $split_configured,
                    port: (if $split_configured then $svc.xhttp.split.port else null end),
                    static_eligible: ($split_requested and ($vless_encryption | not)),
                    reasons: ([
                        if $split_requested and $vless_encryption then "split_encryption_unsupported" else empty end,
                        if $enabled | not then "service-disabled" else empty end,
                        if $id != "argo" then "service-not-argo" else empty end,
                        if $id == "argo" and $auth != "vless" then "auth-not-vless" else empty end,
                        if $id == "argo" and $auth == "vless" and $transport != "xhttp"
                            then "transport-not-xhttp" else empty end,
                        if $id == "argo" and $auth == "vless" and $state.reality.enabled != true
                            then "reality-disabled" else empty end,
                        if $id == "argo" and $auth == "vless" and ($split_configured | not)
                            then "split-not-configured" else empty end
                    ])
                }
            },
            legacy_edge: {
                present: ((($svc | has("edge_port")) or ($svc | has("edge_tls")) or
                    ($svc | has("edge_dual")) or ($svc | has("http_port")) or
                    ($svc | has("https_port")) or ($svc | has("edge_h3"))) or
                    ($id == "argo" and ($state | has("cfport")))),
                edge_port: (if $svc | has("edge_port") then $svc.edge_port else null end),
                edge_tls: (if $svc | has("edge_tls") then $svc.edge_tls else null end),
                edge_dual: (if $svc | has("edge_dual") then $svc.edge_dual else null end),
                http_port: (if $svc | has("http_port") then $svc.http_port else null end),
                https_port: (if $svc | has("https_port") then $svc.https_port else null end),
                edge_h3: (if $svc | has("edge_h3") then $svc.edge_h3 else null end),
                cfport: (if $id == "argo" and ($state | has("cfport")) then $state.cfport else null end)
            }
        }
    '"$_projection"
}
# 外部可替换解析函数，只有原实现支持直接输出回源端口。
_EDGE_PLAN_RESOLVER=$(declare -f _edge_resolve_service_plan)
readonly _EDGE_PLAN_RESOLVER
_argo_service_plan() {
    local _plan
    _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
    if jq -e '.topologies.split.reasons | index("split_encryption_unsupported") != null' <<< "$_plan" >/dev/null; then
        log_error "Argo XHTTP 分离与 VLESS Encryption 不能同时启用，请关闭其中一项"
        return 1
    fi
    printf '%s' "$_plan"
}
_argo_xhttp_split_active() {
    local _plan=${1:-}
    if [ -z "$_plan" ]; then
        _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
    fi
    jq -e '.topologies.split.static_eligible == true' <<< "$_plan" >/dev/null
}

# 04A Plugin Loader
# ==============================================================================
_plugin_path_safe() {
    local _path="$1" _meta _uid _gid _mode
    [ -e "${_path}" ] || { log_warn "插件路径不存在: ${_path}"; return 1; }
    _meta=$(stat -c '%u:%g:%a' "${_path}" 2>/dev/null) || { log_warn "插件路径无法 stat: ${_path}"; return 1; }
    IFS=: read -r _uid _gid _mode <<EOF
${_meta}
EOF
    if is_standalone; then
        [ "$_uid" = "$EUID" ] || return 1
    else
        [ "${_uid}" = "0" ] && [ "${_gid}" = "0" ] || { log_warn "插件路径所有者不安全，已拒绝加载: ${_path}"; return 1; }
    fi
    [ $(( 8#${_mode} & 8#022 )) -eq 0 ] || { log_warn "插件路径权限不安全，已拒绝加载: ${_path}"; return 1; }
}

_plugin_source_stage() {
    local _stage=$1
    shift
    # 独立调用帧使插件的 set -- 及普通顶层赋值留在 staging 子 shell。
    # shellcheck source=/dev/null
    source "${_stage}" >/dev/null 2>&1
}

_plugin_stage_functions() {
    # 命令替换本身就是隔离边界。加载时直接填充调用方的局部变量，避免再套一层子 shell。
    local _definitions
    _definitions=$(
        local _fn _method _added _before
        local -a _new_functions=()
        for _fn in ${_PLUGIN_FUNCTIONS[${2}]:-}; do unset -f -- "${_fn}" || exit 1; done
        for _method in inbound link ports enabled; do
            if declare -F "_plg_${2}_${_method}" >/dev/null; then exit 1; fi
        done
        # 位置参数不受插件普通赋值和 helper 内的 set -- 影响，故用来保存 staging 元数据。
        _before=$(builtin compgen -A function) || exit 1
        set -- "$1" "$2" "_plg_${2}_" "$_before"
        _plugin_source_stage "$1" || exit 1
        for _method in inbound link ports enabled; do
            declare -F "${3}${_method}" >/dev/null || exit 1
        done
        # 第二份清单直接交给 awk，避免 Bash 再捕获和展开全部函数名。
        # 只导出新定义，已有函数即使被插件改写也不能带回父进程。
        _added=$(
            set -o pipefail
            { builtin printf '%s\n\n' "$4" && builtin compgen -A function; } |
                LC_ALL=C command awk '
                    $0 == "" { after=1; next }
                    !after { old[$0]=1; next }
                    !($0 in old) {
                        if ($0 !~ /^[A-Za-z0-9_-]+$/) exit 1
                        print
                    }'
        ) || exit 1
        [ -n "$_added" ] || exit 1
        mapfile -t _new_functions <<< "$_added" || exit 1
        printf '%s\n' "${_new_functions[*]}"
        declare -f -- "${_new_functions[@]}"
    ) || return 1
    if [[ ${3:-} == load ]]; then
        _loaded=$_definitions
    else
        printf '%s\n' "$_definitions"
    fi
}
_plugin_drop_functions() {
    local _name="$1" _fn
    for _fn in ${_PLUGIN_FUNCTIONS[${_name}]:-}; do unset -f -- "${_fn}" || return 1; done
    unset '_PLUGIN_FUNCTIONS[${_name}]'
}
_plugin_stage_file() {
    local _file="$1" _name="$2" _stage="$3"
    if [[ " ${_BUILTIN_PLUGINS[*]} " == *" ${_name} "* ]]; then
        # 保留名始终使用脚本自带模板。
        "_plugin_write_${_name}" > "${_stage}"
    else
        [ -f "${_file}" ] && _plugin_path_safe "${_file}" && cat -- "${_file}" > "${_stage}"
    fi
}

_plugin_prepare_dirs() {
    [ ! -L "$WORK_DIR" ] && [ ! -L "$PLUGIN_DIR" ] || return 1
    [ -d "$WORK_DIR" ] || mkdir -p -m 750 "$WORK_DIR" || return 1
    _plugin_path_safe "$WORK_DIR" || return 1
    [ -d "$PLUGIN_DIR" ] || mkdir -m 750 "$PLUGIN_DIR" || return 1
    _plugin_path_safe "$PLUGIN_DIR"
}

# 一次核对整套函数。发现差异后仍逐个判断，避免重载未改变的内置模块。
_plugin_builtins_unchanged() (
    local _id _actual _expected=''
    local -a _names=() _methods=()
    for _id in "${_BUILTIN_PLUGINS[@]}"; do
        [[ -n ${_PLUGIN_FUNCTIONS[$_id]:-} && -n ${_BUILTIN_CODE[$_id]:-} ]] || return 1
        read -ra _methods <<< "${_PLUGIN_FUNCTIONS[$_id]}" || return 1
        _names+=("_plugin_write_$_id" "${_methods[@]}")
        _expected+="${_BUILTIN_SOURCE[$_id]}"$'\n'"${_BUILTIN_CODE[$_id]}"$'\n'
    done
    _actual=$(declare -f -- "${_names[@]}") && [[ $_actual$'\n' == "$_expected" ]]
)

# 已存在的插件逐个发布或保留上一套完整实现。
plugin_load_all() {
    _plugin_prepare_dirs || return 1
    local _f _name _stage _loaded _source
    local -a _next_registry=()
    local -A _present=()
    local _reuse=false
    _plugin_builtins_unchanged && _reuse=true
    _stage=''
    for _f in "${PLUGIN_DIR}"/*.sh; do
        [ -e "${_f}" ] || [ -L "${_f}" ] || continue
        _name=${_f##*/}
        _name=${_name%.sh}
        val_plugin_name "${_name}" >/dev/null || { log_warn "插件文件名不合法，已跳过且未加载: ${_f}"; continue; }
        _present["${_name}"]=1
        _source=''
        if [[ " ${_BUILTIN_PLUGINS[*]} " == *" $_name "* ]]; then
            if [[ $_reuse == true ]]; then
                _next_registry+=("$_name")
                continue
            fi
            _source=$(declare -f "_plugin_write_$_name") || return 1
            # 只复用本进程验证过的内置实现，外部插件始终重新隔离加载。
            if [[ $_source == "${_BUILTIN_SOURCE[$_name]:-}" ]] && _plugin_unchanged_builtin "$_name"; then
                _next_registry+=("$_name")
                continue
            fi
        fi
        if [ -z "$_stage" ]; then
            _stage=$(mktemp "${PLUGIN_DIR}/.load_XXXXXX") || return 1
        fi
        if _plugin_stage_file "${_f}" "${_name}" "${_stage}" &&
           bash -n "${_stage}" >/dev/null 2>&1 &&
           _plugin_stage_functions "${_stage}" "${_name}" load && [[ "${_loaded}" == *$'\n'* ]]; then
            _plugin_drop_functions "${_name}" || { rm -f -- "${_stage}"; return 1; }
            # 只发布 Bash 从已校验函数生成的定义，不重复执行插件顶层代码。
            eval "${_loaded#*$'\n'}" || { rm -f -- "${_stage}"; return 1; }
            _PLUGIN_FUNCTIONS["${_name}"]="${_loaded%%$'\n'*}"
            _next_registry+=("${_name}")
            if [ -n "$_source" ]; then
                _BUILTIN_SOURCE[$_name]="$_source"
                _BUILTIN_CODE[$_name]="${_loaded#*$'\n'}"
            fi
            log_info "插件已加载: ${_name}"
        elif [ -n "${_PLUGIN_FUNCTIONS[${_name}]:-}" ]; then
            _next_registry+=("${_name}")
            log_warn "插件 ${_name} 刷新失败，继续使用上一版"
        else
            log_warn "插件 ${_name} 无法加载或接口不完整，已跳过且未加载"
        fi
    done
    [ -z "$_stage" ] || rm -f -- "${_stage}" || return 1
    for _name in "${_PLUGIN_REGISTRY[@]}"; do
        if [ -z "${_present[${_name}]:-}" ]; then
            _plugin_drop_functions "${_name}" || return 1
        fi
    done
    _PLUGIN_REGISTRY=("${_next_registry[@]}")
    _PLUGIN_SNAPSHOT_STAMP=""
}

plugin_refresh_runtime() {
    plugin_install_builtins || return 1
    plugin_load_all || return 1
    _PLUGIN_SNAPSHOT_STAMP=""
    _PLUGIN_SNAPSHOT_PORTS=""
    _PLUGIN_SNAPSHOT_INBOUNDS=""
}
_plugin_is_managed_builtin() {
    [ -f "$1" ] && [ ! -L "$1" ] &&
        grep -Eq "^# xray-2go plugin: $2( |$)" "$1"
}
plugin_install_builtins() {
    local _name _path _tmp _replace _owner=0:0 _metadata _i
    local -a _paths=() _attrs=() _existing=()
    local -A _meta=()
    if is_standalone; then _owner="$EUID:$(id -g)"; fi
    _plugin_prepare_dirs || return 1
    # 只对已存在的文件批量核对元数据，保持插件与结果顺序一致。
    for _name in "${_BUILTIN_PLUGINS[@]}"; do
        _path="$PLUGIN_DIR/$_name.sh"
        _paths+=("$_path")
        if [[ -f $_path && ! -L $_path ]]; then _existing+=("$_path"); fi
    done
    if (( ${#_existing[@]} )); then
        _metadata=$(stat -c '%u:%g:%a:%h' "${_existing[@]}") || return 1
        mapfile -t _attrs <<< "$_metadata" || return 1
        for _i in "${!_existing[@]}"; do _meta["${_existing[_i]}"]=${_attrs[_i]}; done
    fi
    for _i in "${!_paths[@]}"; do
        _name=${_BUILTIN_PLUGINS[_i]}
        _path=${_paths[_i]}
        _replace=-nT
        if [ -e "${_path}" ] || [ -L "${_path}" ]; then
            if [[ -f $_path && ! -L $_path && ${_meta[$_path]:-} == "$_owner:644:1" ]] &&
               "_plugin_write_${_name}" | cmp -s - "$_path"; then
                continue
            fi
            if ! _plugin_is_managed_builtin "${_path}" "${_name}"; then
                log_warn "保留归属未确认的插件文件: ${_path}（内置实现仍可用）"
                continue
            fi
            _replace=-fT
        fi
        _tmp=$(mktemp "${PLUGIN_DIR}/.builtin.XXXXXX") || return 1
        if ! "_plugin_write_${_name}" > "${_tmp}" || ! chmod 644 "${_tmp}" ||
           ! mv "${_replace}" -- "${_tmp}" "${_path}"; then
            rm -f -- "${_tmp}"
            return 1
        fi
        [ ! -f "${_tmp}" ] || rm -f -- "${_tmp}" || return 1
    done
}

# VLESS Encryption, client inputs and format renderers
# ==============================================================================
# 只解析官方 vlessenc 生成的 native 成对参数，不依赖分组顺序。
readonly _ENC_CHECK='def valid_pair:
        def part($variant;$purpose;$size): split(".") as $p | ($p|length)==4 and
            ($p[0]|test("^[a-zA-Z0-9_-]+$")) and $p[1]==$variant and $p[2]==$purpose and
            ($p[3]|length)==$size and ($p[3]|test("^[a-zA-Z0-9_-]+$"));
        (.auth // "mlkem768") as $a | (.mode // "native") as $mode |
        ($a=="mlkem768" or $a=="x25519") and ($mode|IN("native","random","xorpub")) and
        ((has("vision")|not) or (.vision|type)=="boolean") and
        (.decryption | part($mode;"600s"; if $a=="mlkem768" then 86 else 43 end)) and
        (.encryption | part($mode;"0rtt"; if $a=="mlkem768" then 1579 else 43 end)) and
        (.decryption|split(".")[0])==(.encryption|split(".")[0]) and
        (.decryption|split(".")[3])!=(.encryption|split(".")[3])
    ;'
_enc_generate() {
    local _header _mode=${2:-native}
    case "$1" in
        mlkem768) _header=ML-KEM-768 ;;
        x25519) _header=X25519 ;;
        *) return 1 ;;
    esac
    case "$_mode" in native|random|xorpub) ;; *) return 1 ;; esac
    "$XRAY_BIN" vlessenc 2>/dev/null | awk -F'"' -v h="$_header" '
        /^[[:space:]]*Authentication:/ {
            sub(/^[[:space:]]*Authentication:[[:space:]]*/, "")
            group=($0 ~ ("^" h "[[:space:]]*,"))
            if (group) groups++
            next
        }
        group && $2=="decryption" {d=$4; nd++}
        group && $2=="encryption" {e=$4; ne++}
        END { if(groups!=1 || nd!=1 || ne!=1) exit 1; print d;print e }
    ' | jq -Rsc --arg auth "$1" --arg mode "$_mode" "$_ENC_CHECK"'
        split("\n") as $lines |
        {auth:$auth,mode:"native",decryption:$lines[0],encryption:$lines[1]} |
        if valid_pair then .mode=$mode |
            .decryption |= sub("\\.native\\."; "."+$mode+".") |
            .encryption |= sub("\\.native\\."; "."+$mode+".")
        else error("invalid native vlessenc pair") end |
        if valid_pair then .enabled=true else error("invalid vlessenc pair") end'
}
_enc_prepare() {
    [[ $_G_STATE == *'"enc"'* ]] || return 0
    local _plans _id _auth _mode _pair _next
    # 一次检查所有启用的身份，只有新建和主动轮换才调用内核。
    _plans=$(jq -rs "$_ENC_CHECK"'
        .[0] as $old | .[1] |
        ("argo","ff","reality","vltcp","cforigin") as $m |
        select(.[$m].enabled and .[$m].enc.enabled) | .[$m].enc |
        if has("decryption") or has("encryption") then
            if valid_pair then empty else error("invalid") end
        elif .pending!=true and ($old[$m].enc | .enabled or .decryption or .encryption) then
            error("missing")
        else [$m, (.auth // "mlkem768"), (.mode // "native")] | @tsv end' 2>/dev/null <<< "${_G_STATE_BASE:-null}
$_G_STATE") || { log_error "已有加密参数丢失或不完整，请恢复原状态或确认轮换"; return 1; }
    [ -n "$_plans" ] || return 0
    while IFS=$'\t' read -r _id _auth _mode; do
        _pair=$(_enc_generate "$_auth" "$_mode") &&
        _next=$(jq -es --arg m "$_id" "$_ENC_CHECK"'select(.[1]|valid_pair) |
            .[1] as $pair|.[0]|.[$m].enc |= (del(.pending) + $pair)' 2>/dev/null <<< "$_G_STATE
$_pair") || { log_error "无法生成加密参数，请检查 Xray 的 vlessenc 支持"; return 1; }
        _G_STATE=$_next
    done <<< "$_plans"
}
_enc_enabled() {
    [[ $_G_STATE == *'"enc"'* ]] && jq -e --arg m "$1" '.[$m].enc.enabled==true' <<< "$_G_STATE" >/dev/null
}
_enc_inbound() {
    local _input
    _input=$("$2") || return 1
    [ -n "$_input" ] || return 0
    jq -es --arg m "$1" "$_ENC_CHECK"'
        .[1][$m].enc as $pair |
        select($pair|valid_pair) | $pair.decryption as $d | .[0] |
        if .protocol!="vless" or ((.streamSettings.network // "tcp")|IN("ws","xhttp","raw","tcp")|not)
           or .streamSettings.tcpSettings.header.type=="http" then error("不支持此加密组合") else
           .settings.decryption=$d |
           if $pair.vision==false then .settings.clients[] |= del(.flow)
           else .settings.clients[].flow="xtls-rprx-vision" end
        end
    ' <<< "$_input
$_G_STATE"
}

# WS 与 TCP 的链接和 JSON 来自同一个出站。
_enc_outbound() {
    local _id=$1 _ip='' _stream _addr _port
    case "$_id" in
        reality|ff) _ip=$(platform_get_realip) || return 1 ;;
        vltcp) _ip=$(st_get '.vltcp.listen')
            if _is_wild_listen "$_ip"; then _ip=$(platform_get_realip) || return 1; fi ;;
    esac
    if [ "$_id" = argo ]; then
        local _plan _path _tls=true
        _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
        _path=$(jq -er '.transport.client_path' <<< "$_plan") || return 1
        _port=$(_edge_port argo) || return 1
        [ "$(st_get '.argo.edge_tls')" != false ] || _tls=false
        local _host _input
        _host=$(_argo_domain) || return 1
        _addr=$(_edge_client_address argo "$_host") || return 1
        _input=$(_edge_normal_input argo ws "$_path" "$_port" "$_tls" "$_host" "$_addr") || return 1
        _render_xray "$_input"
        return
    fi
    _addr=$(st_get '.[$m].edge_address // (if $m=="cforigin" then .cforigin.domain else $ip end)' --arg m "$_id" --arg ip "$_ip")
    _addr="${_addr#[}"; _addr="${_addr%]}"
    [ -n "$_addr" ] || return 1
    case "$_id" in
        cforigin) _port=$(_edge_port "$_id") || return 1 ;;
        *) _port=$(st_get '.ports[$m]' --arg m "$_id") ;;
    esac
    _stream=$(jq -ce --arg m "$_id" '
        .[$m] as $v | ($v.protocol // $v.network // "tcp") as $n |
        {network:$n,security:"none"} |
        if $n=="ws" then .wsSettings={path:($v.path // "/argo"),host:($v.domain // $v.host // "")}
        elif $n!="tcp" then error("不支持的传输") else . end |
        if $m=="reality" then select($v.pbk and $v.sid) | .security="reality" |
            .realitySettings={serverName:$v.sni,fingerprint:"chrome",password:$v.pbk,shortId:$v.sid}
        elif $m=="cforigin" then select(($v.domain|length)>0) |
            if $v.edge_tls!=false then .security="tls"|.tlsSettings={serverName:$v.domain,fingerprint:"chrome"} else . end
        else . end' <<< "$_G_STATE") || return 1
    _xhttp_export_vless_outbound "$_addr" "$_port" "$_stream" "$_id"
}
_enc_link() {
    local _id=$1 _out
    if [ "$(st_get '.[$m].protocol // .[$m].network' --arg m "$_id")" = xhttp ]; then
        _xhttp_link "$_id" normal
        return
    fi
    _out=$(_enc_outbound "$_id") || return 1
    _enc_link_from_outbound "$_id" "$_out"
}

# 边缘节点仅在内存中保存客户端材料。其他插件仍可提供已有的 Xray 出站。
readonly _CLIENT_INPUT='
    def client_input:
        if has("streamSettings") then
            .settings.vnext[0] as $peer |
            {protocol,address:$peer.address,port:$peer.port,user:$peer.users[0],stream:.streamSettings}
        else . end;
'
readonly _VLESS_USER="$_ENC_CHECK"'
    def vless_user($m):
        .uuid as $id | .[$m].enc as $enc |
        if $m!="" and $enc.enabled==true then
            $enc | select(valid_pair) |
            {id:$id,encryption} + (if .vision==false then {} else {flow:"xtls-rprx-vision"} end)
        else {id:$id,encryption:"none"} end;'
readonly _VLESS_INPUT='
    def vless_input($m;$address;$port;$user;$stream):
        {protocol:"vless",module:$m,address:$address,port:$port,user:$user,stream:$stream};'
_vless_client_user() {
    jq -ce --arg m "$1" "$_VLESS_USER"'vless_user($m)' <<< "$_G_STATE"
}

_vless_client_input() {
    jq -ces --arg m "$1" --arg address "$2" --argjson port "$3" "$_VLESS_INPUT"'
        vless_input($m;$address;$port;.[0];.[1])' <<< "$4
$5"
}

_render_xray() {
    jq -e '
        if has("streamSettings") then .
        else
            select(.protocol=="vless" and .user.id and .stream.network) |
            {protocol,settings:{vnext:[{address,port,users:[.user]}]},streamSettings:.stream}
        end' <<< "$1"
}
# URI 的主机应与实际监听一致。只有通配监听才需要查询公网地址。
_client_uri_host() {
    local _host
    _host=$(jq -r --arg m "$1" '.[$m].listen | select(.!=null)' <<< "$_G_STATE" 2>/dev/null) || return 1
    if _is_wild_listen "$_host"; then _host=$(platform_get_realip) || return 1; fi
    [ -n "$_host" ] || return 1
    case $_host in
        \[*\]) printf '%s' "$_host" ;;
        *:*) printf '[%s]' "$_host" ;;
        *) printf '%s' "$_host" ;;
    esac
}

_enc_link_from_outbound() {
    local _id=$1 _out=$2
    jq -r --arg m "$_id" "$_CLIENT_INPUT"'
        client_input | . as $p | .user as $u | .stream as $s |
        ($p.address | if contains(":") then "["+.+"]" else . end) as $a |
        "vless://\($u.id)@\($a):\($p.port)?encryption=\($u.encryption|@uri)" +
        (if $u.flow == null or $u.flow == "" then "" else "&flow=\($u.flow|@uri)" end) +
        "&security=\($s.security)&type=\($s.network)" +
        (if $s.wsSettings then "&host=\($s.wsSettings.host|@uri)&path=\($s.wsSettings.path|@uri)" else "" end) +
        (if $s.tlsSettings then "&sni=\($s.tlsSettings.serverName|@uri)&fp=chrome"
         elif $s.realitySettings then $s.realitySettings |
           "&sni=\(.serverName|@uri)&pbk=\(.password|@uri)&sid=\(.shortId|@uri)&fp=chrome&support-x25519mlkem768=true"
         else "" end) + "#\($m)-\($s.network)" +
        (if ($u.encryption // "none") | IN("none","") then "" else "-ENC" end)
    ' <<< "$_out"
}

# 将通用 Xray VLESS 出站转换为 Mihomo 的 WS/XHTTP 节点 YAML。
readonly _MIHOMO_XHTTP='
        def omit_null: with_entries(select(.value != null));
        def string_or_null: if . == null then null else tostring end;
        def reuse_settings:
            if . == null then null else
                {"max-concurrency": (.maxConcurrency | string_or_null),
                 "max-connections": (.maxConnections | string_or_null),
                 "c-max-reuse-times": (.cMaxReuseTimes | string_or_null),
                 "h-max-request-times": (.hMaxRequestTimes | string_or_null),
                 "h-max-reusable-secs": (.hMaxReusableSecs | string_or_null),
                 "h-keep-alive-period": .hKeepAlivePeriod} | omit_null
            end;
        def xhttp_opts:
            {path, host, mode, headers: (.headers // .extra.headers),
             "x-padding-bytes": .extra.xPaddingBytes, "x-padding-obfs-mode": .extra.xPaddingObfsMode,
             "x-padding-key": .extra.xPaddingKey, "x-padding-header": .extra.xPaddingHeader,
             "x-padding-placement": .extra.xPaddingPlacement, "x-padding-method": .extra.xPaddingMethod,
             "uplink-http-method": .extra.uplinkHTTPMethod, "no-grpc-header": .extra.noGRPCHeader,
             "session-placement": (.extra.sessionIDPlacement // .extra.sessionPlacement),
             "session-key": (.extra.sessionIDKey // .extra.sessionKey),
             "session-table": .extra.sessionIDTable, "session-length": (.extra.sessionIDLength | string_or_null),
             "seq-placement": .extra.seqPlacement, "seq-key": .extra.seqKey,
             "uplink-data-placement": .extra.uplinkDataPlacement, "uplink-data-key": .extra.uplinkDataKey,
             "uplink-chunk-size": (.extra.uplinkChunkSize | string_or_null),
             "sc-max-each-post-bytes": (.extra.scMaxEachPostBytes | string_or_null),
             "sc-min-posts-interval-ms": (.extra.scMinPostsIntervalMs | string_or_null),
             "reuse-settings": (.extra.xmux | reuse_settings)} | omit_null;
'
_outbound_to_mihomo() {
    local _outbound=$2
    jq -er --arg name "xray2go-$1" "$_CLIENT_INPUT$_MIHOMO_XHTTP"'
        client_input | . as $peer | .user as $user | .stream as $stream |
        select(.protocol=="vless" and ($peer.address|type)=="string" and ($peer.port|type)=="number") |
        (["proxies:",
          "  - name: " + ($name|@json),
          "    type: vless",
          "    server: " + ($peer.address|@json),
          "    port: \($peer.port)",
          "    uuid: " + ($user.id|@json),
          "    encryption: " + (($user.encryption // "none")|@json),
          "    udp: true"] +
         (if ($user.flow // "") != "" then ["    flow: " + ($user.flow|@json)] else [] end) +
         (if $stream.network=="ws" then
            ["    network: ws", "    ws-opts:",
             "      path: " + (($stream.wsSettings.path // "/")|@json)] +
            (if ($stream.wsSettings.host // "") != "" then
                ["      headers:", "        Host: " + ($stream.wsSettings.host|@json)] else [] end)
          elif $stream.network=="xhttp" then
            ["    network: xhttp", "    xhttp-opts:"] +
            [$stream.xhttpSettings | xhttp_opts | to_entries[] |
                "      \(.key): \(.value|tojson)"]
          else [] end) +
         (if $stream.security=="tls" then
            ["    tls: true"] +
            (if ($stream.tlsSettings.serverName // "") != "" then ["    servername: " + ($stream.tlsSettings.serverName|@json)] else [] end) +
            (if ($stream.tlsSettings.fingerprint // "") != "" then ["    client-fingerprint: " + ($stream.tlsSettings.fingerprint|@json)] else [] end) +
            (if (($stream.tlsSettings.alpn // [])|length) > 0 then ["    alpn: " + ($stream.tlsSettings.alpn|tojson)] else [] end)
          elif $stream.security=="reality" then
            ["    tls: true"] +
            (if ($stream.realitySettings.serverName // "") != "" then ["    servername: " + ($stream.realitySettings.serverName|@json)] else [] end) +
            (if ($stream.realitySettings.fingerprint // "") != "" then ["    client-fingerprint: " + ($stream.realitySettings.fingerprint|@json)] else [] end) +
            ["    reality-opts:",
             "      public-key: " + (($stream.realitySettings.password // $stream.realitySettings.publicKey // "")|@json),
             "      short-id: " + (($stream.realitySettings.shortId // "")|@json)]
          else [] end)) | join("\n")
    ' <<< "$_outbound"
}

_render_split_mihomo() {
    local _outbound=$1
    jq "$_CLIENT_INPUT$_MIHOMO_XHTTP"'
        client_input | . as $peer | .stream as $stream |
        $stream.xhttpSettings.extra.downloadSettings as $down |
        ($down.xhttpSettings | {path,host,headers:(.headers // .extra.headers),
                               "reuse-settings":(.extra.xmux | reuse_settings)}) +
        {server:$down.address, port:$down.port, tls:true, servername:$down.tlsSettings.serverName,
         "client-fingerprint":$down.tlsSettings.fingerprint,
         alpn:$down.tlsSettings.alpn, "skip-cert-verify":$down.tlsSettings.allowInsecure,
         "reality-opts":{"public-key":""}} | omit_null | . as $download |
        {proxies: [{name:"Argo-XHTTP-Split", type:"vless", server:$peer.address,
                    port:$peer.port, uuid:$peer.user.id, udp:true, tls:true, network:"xhttp",
                    servername:$stream.realitySettings.serverName,
                    "client-fingerprint":$stream.realitySettings.fingerprint,
                    "reality-opts":{"public-key":$stream.realitySettings.password,
                                    "short-id":$stream.realitySettings.shortId,
                                    "support-x25519mlkem768":true},
                    "xhttp-opts": ($stream.xhttpSettings | xhttp_opts | . + {"download-settings":$download})}]}
    ' <<< "${_outbound}"
}

# 04C Plugin Registry
# ==============================================================================
# 可选能力独立于必需的 inbound/link/ports/enabled 接口。
_plugin_has_capability() {
    local _fn="_plg_${1}_capabilities" _caps
    declare -F "$_fn" >/dev/null && _caps=$("$_fn") && [[ " $_caps " == *" $2 "* ]]
}
# 调用插件方法
plugin_call() {
    local _name="$1" _method="$2"; shift 2
    local _fn="_plg_${_name}_${_method}"
    declare -f "${_fn}" >/dev/null 2>&1 \
        || { log_error "插件方法未找到: ${_fn}"; return 1; }
    case "$_method" in
        inbound|link)
            if _plugin_has_capability "$_name" encryption && _enc_enabled "$_name"; then
                if [ "$_method" = inbound ]; then _enc_inbound "$_name" "$_fn"; return; fi
                "_plg_${_name}_enabled" >/dev/null || return 0
                _enc_link "$_name"
                return
            fi ;;
    esac
    "${_fn}" "$@"
}
plugin_filter_links() {
    local _name="$1" _line _invalid=0 _uri='^[a-zA-Z][a-zA-Z0-9+.-]*://[^[:space:][:cntrl:]]+$'
    while IFS= read -r _line; do
        [ -n "${_line}" ] || continue
        if [[ "${_line}" =~ ${_uri} ]]; then
            printf '%s\n' "${_line}"
        else
            _invalid=1
        fi
    done
    if [ "${_invalid}" -eq 1 ]; then
        log_warn "插件 ${_name} 返回了无效的分享链接格式"
    fi
}
_plugin_snapshot_stamp() {
    printf '%s|%s' "${_PLUGIN_REGISTRY[*]}" "${_G_STATE}"
}
# 只隔离插件调用。全部规则通过后才交给调用方的局部变量 _rules。
_plugin_port_rules() {
    local _name="$1" _ports _rule _port _proto _valid=''
    _ports=$(plugin_call "${_name}" ports) || { log_error "插件 ports 失败: ${_name}"; return 1; }
    while IFS= read -r _rule; do
        [ -n "${_rule}" ] || continue
        _port="${_rule%/*}"
        _proto="${_rule#*/}"
        [[ "${_rule}" == */* ]] || _proto=tcp
        if [[ ! "${_port}" =~ ^[0-9]+$ ]] || [[ "${_proto}" != tcp && "${_proto}" != udp ]]; then
            log_error "插件端口格式无效: ${_name}"
            return 1
        fi
        _valid+="$_port/$_proto"$'\n'
    done <<< "${_ports}"
    _rules=$_valid
}
_plugin_unchanged_builtin() {
    local _code
    [[ -n ${_BUILTIN_CODE[$1]:-} && -n ${_PLUGIN_FUNCTIONS[$1]:-} ]] &&
        _code=$(declare -f -- ${_PLUGIN_FUNCTIONS[$1]}) && [[ $_code == "${_BUILTIN_CODE[$1]}" ]]
}

# 只有未改动的内置实现可根据 enabled=false 跳过。外部插件始终自行判断。
_plugin_candidates() {
    local _disabled _id _all_verified=false
    _plugin_builtins_unchanged && _all_verified=true
    _candidates=()
    _disabled=$(jq -r '[to_entries[]|select(.value|type=="object")|
        select(.value.enabled==false)|.key|select(test("^[a-z0-9_]+$"))]|join(" ")' <<< "$_G_STATE") || return 1
    for _id in "${_PLUGIN_REGISTRY[@]}"; do
        if [[ " $_disabled " == *" $_id "* && " ${_BUILTIN_PLUGINS[*]} " == *" $_id "* ]] &&
           { [[ $_all_verified == true ]] || _plugin_unchanged_builtin "$_id"; }; then
            continue
        fi
        _candidates+=("$_id")
    done
}
_plugin_snapshot_rebuild() {
    local _uuid_check _name _rules _ibs='' _ib _rows _port _listen _proto _transports _key _socket _wild
    local -A _used_ports=() _used_wild_ports=() _used_exact_keys=()
    _PLUGIN_SNAPSHOT_STAMP=""
    _uuid_check=$(st_get '.uuid') || return 1
    if ! val_uuid "${_uuid_check}" >/dev/null 2>&1; then
        log_error "UUID 格式异常，拒绝生成插件快照"
        return 1
    fi
    # 内部网站只参与 TCP 冲突检查，不向防火墙申报，也不要求它空闲。
    local _site
    _site=$(_reality_site_port) || return 1
    if [ -n "$_site" ] && [ "$(st_get '.reality.enabled')" = true ]; then
        _reality_site_domain "$(st_get '.reality.sni')" || return 1
        _used_wild_ports["$_site/tcp"]=1
    fi
    _PLUGIN_SNAPSHOT_PORTS=""

    local -a _candidates=()
    _plugin_candidates || return 1
    for _name in "${_candidates[@]}"; do
        _plugin_port_rules "$_name" || return 1
        _PLUGIN_SNAPSHOT_PORTS+="$_rules"

        _ib=$(plugin_call "${_name}" inbound 2>/dev/null) || {
            log_error "插件 inbound 失败: ${_name}"; return 1; }
        [ -n "${_ib}" ] || continue

        _rows=$(jq -c 'if type == "array" then .[] else . end' <<< "${_ib}") || {
            log_error "inbounds 组装失败: ${_name}"; return 1; }
        [ -n "${_rows}" ] || continue
        while IFS= read -r _ib; do
            _port=$(jq -r '.port // empty' <<< "${_ib}") || return 1
            _listen=$(jq -r '.listen // "0.0.0.0"' <<< "${_ib}") || return 1
            if [ -n "${_port}" ]; then
                # 未在插件中声明的监听（例如本地回源）按 TCP 处理。
                _transports=$(awk -F/ -v port="${_port}" '$1 == port {print $2}' <<< "$_rules" | sort -u) || return 1
                _wild=0
                _is_wild_listen "${_listen}" && _wild=1
                for _proto in ${_transports:-tcp}; do
                    _socket="${_port}/${_proto}"
                    _key="${_listen}:${_socket}"
                    if [ -n "${_used_wild_ports[$_socket]:-}" ] || [ -n "${_used_exact_keys[$_key]:-}" ] ||
                       { [ "$_wild" = 1 ] && [ -n "${_used_ports[$_socket]:-}" ]; }; then
                        log_error "端口冲突: ${_key}，插件 [${_name}] 与已启用入站冲突"
                        return 1
                    fi
                    _used_ports["${_socket}"]=1
                    if [ "$_wild" = 1 ]; then
                        _used_wild_ports["${_socket}"]=1
                    else
                        _used_exact_keys["${_key}"]=1
                    fi
                done
            fi
        done <<< "${_rows}"
        _ibs+="${_rows}"$'\n'
    done

    _PLUGIN_SNAPSHOT_INBOUNDS=$(jq -s '.' <<< "$_ibs") || {
        log_error "inbounds 组装失败"; return 1; }
    _PLUGIN_SNAPSHOT_STAMP=$(_plugin_snapshot_stamp)
}
_plugin_snapshot_ensure() {
    local _stamp
    _stamp=$(_plugin_snapshot_stamp)
    if [ "${_PLUGIN_SNAPSHOT_STAMP}" != "${_stamp}" ]; then
        _plugin_snapshot_rebuild || return 1
    fi
}
plugin_collect_ports_raw() {
    local _name _rules
    if [ "${1:-}" = preview ]; then
        local -a _candidates=()
        _plugin_candidates || return 1
        for _name in "${_candidates[@]}"; do
            _plugin_port_rules "$_name" || return 1
            printf '%s' "$_rules" || return 1
        done
        return 0
    fi
    _plugin_snapshot_ensure || return 1
    printf '%s' "${_PLUGIN_SNAPSHOT_PORTS}"
}
plugin_is_loaded() {
    local _name
    for _name in "${_PLUGIN_REGISTRY[@]}"; do
        [ "${_name}" = "$1" ] && return 0
    done
    return 1
}
plugin_collect_links() {
    if [ -z "${_export_ip_file:-}" ]; then
        _with_export_address _plugin_collect_links "$@"
    else
        _plugin_collect_links "$@"
    fi
}
_plugin_collect_module_links() {
    local _links
    plugin_call "$1" enabled >/dev/null || return 0
    if _edge_nodes_supported "$1"; then
        _edge_nodes "$1"
    else
        _links=$(plugin_call "$1" link) || return 1
        plugin_filter_links "$1" <<< "$_links"
    fi
}
_plugin_collect_links() {
    local _mod="${1:-}" _name
    if [ -n "${_mod}" ]; then
        plugin_is_loaded "${_mod}" || return 0
        _plugin_collect_module_links "${_mod}"
        return
    fi
    local -a _candidates=()
    _plugin_candidates || return 1
    for _name in "${_candidates[@]}"; do
        _plugin_collect_module_links "$_name" || continue
    done
}
plugin_collect_inbounds() {
    _plugin_snapshot_ensure || return 1
    printf '%s' "${_PLUGIN_SNAPSHOT_INBOUNDS}"
}

# 04D Edge Catalog Policy
# ==============================================================================
_edge_nodes_supported() {
    [[ $1 == argo || $1 == cforigin ]]
}

# 工作台、备份恢复和配置生成共用；不提示输入、不修改状态。
_edge_validate() {
    local _id _plan _port
    for _id in argo cforigin; do
        [[ -z ${1:-} || $1 = "$_id" ]] || continue
        [ "$(st_get '.[$m].enabled' --arg m "$_id")" = true ] || continue
        if [ "$_id" = argo ]; then
            _plan=$(_argo_service_plan) || return 1
        else
            _plan=$(_edge_resolve_service_plan "$_id" <<< "$_G_STATE") || return 1
        fi
        jq -e '.topologies.normal.static_eligible' <<< "$_plan" >/dev/null || {
            log_error "$_id 的认证与传输组合不支持"; return 1;
        }
        if jq -e '.auth.protocol=="trojan"' <<< "$_plan" >/dev/null; then
            if _enc_enabled argo; then
                log_error 'VLESS 加密不能用于 Trojan'; return 1
            fi
            jq -e '.edge.profiles[0].tls' <<< "$_plan" >/dev/null || {
                log_error 'Argo Trojan 入口需要 TLS'; return 1;
            }
            _port=$(jq -er '.edge.profiles[0].port | tostring | select(test("^[0-9]+$"))' <<< "$_plan") || return 1
            cf_edge_port_valid "$_port" HTTPS || return 1
        fi
    done
    return 0
}
_argo_trojan_secret() {
    jq -er '(.argo.trojan_password | select(type=="string" and length>0)) // .uuid' <<< "$_G_STATE"
}
_argo_trojan_uri() {
    local _cfip=$1 _cfport=$2 _tls=$3 _domain=$4 _password=$5
    [ -n "$5" ] || return 1
    if [[ $_cfip == *:* && $_cfip != \[*\] ]]; then _cfip="[$_cfip]"; fi
    printf 'trojan://%s@%s:%s?security=%s&sni=%s&type=ws&host=%s&path=%%2Fargo%%3Fed%%3D2560#Argo-Trojan\n' \
            "${_password}" "${_cfip}" "${_cfport}" "${_tls}" "${_domain}" "${_domain}"
}

# 目录和旧单入口共用临时隧道及优选地址规则。
_edge_client_address() {
    case $1 in argo|cforigin) ;; *) return 1 ;; esac
    jq -jr --arg m "$1" --arg host "${2:-}" '
        if $m=="cforigin" then .cforigin.edge_address // .cforigin.domain
        elif (.argo.edge_address // "") != "" then .argo.edge_address
        elif .argo.mode=="temporary" then $host
        else .cfip end | . // "" | tostring | ltrimstr("[") | rtrimstr("]")
    ' <<< "$_G_STATE" 2>/dev/null
}

# 只投影计划和补充运行时可用性。凭据、分享链接和客户端配置不进入目录。
_edge_node_catalog() {
    local _plan=$1 _m=${2:-} _host='' _address='' _public='' _reason=''
    # 仅 Argo 需要在 Bash 中探测临时域名与分离节点。调用方给出的模块仍需与计划核对。
    if [ -z "$_m" ]; then
        _m=$(jq -er '.module' <<< "$_plan") || return 1
    fi
    if [ "$_m" = argo ] && jq -e '.topologies.normal.static_eligible' <<< "$_plan" >/dev/null; then
        _host=$(_argo_domain) || _host=''
        _address=$(_edge_client_address argo "$_host") || return 1
        if [ -n "$_host" ] && _argo_xhttp_split_active "$_plan"; then
            if ! jq -e '.reality.pbk | type=="string" and length>0' <<< "$_G_STATE" >/dev/null; then
                _reason=missing_reality_public_key
            else
                _public=$(platform_get_realip) || _public=''
                _public="${_public#[}"; _public="${_public%]}"
                [ -n "$_public" ] || _reason=missing_public_address
            fi
        fi
    fi
    jq -ces --arg expected "$_m" --arg host "$_host" --arg address "$_address" \
        --arg public "$_public" --arg reason "$_reason" "$_ENC_CHECK"'
        def availability($why):
            {available:($why==""),reason:(if $why!="" then $why else null end)};
        select(length==2) | .[1] as $state | .[0] |
        select(.module==$expected and (.module|IN("argo","cforigin"))) |
        . as $p | .module as $m |
        (if $m=="cforigin" and .topologies.normal.static_eligible then
            ($state.cforigin.domain // "" | tostring) else $host end) as $host |
        (if $m=="cforigin" and .topologies.normal.static_eligible then
            ($state.cforigin.edge_address // $host | tostring | ltrimstr("[") | rtrimstr("]"))
         else $address end) as $address |
        (if .auth.vless_encryption and ((try ($state[$m].enc | valid_pair) catch false) | not)
         then "invalid_encryption_material" else "" end) as $material |
        (if .enabled!=true then "disabled"
         elif .topologies.normal.static_eligible!=true then "unsupported"
         else "enabled" end) as $status |
        (if $host=="" or $host=="null" then "missing_domain" else "" end) as $domain_error |
        {schema:1,module:$m,status:$status,auth:.auth,transport:.transport.kind,
         host:$host,path:.transport.client_path,nodes:[
            if $status=="enabled" then
                (.edge.profiles[] | {
                    id:($m+":normal:"+ .id),topology:"normal",address:$address,port:.port,
                    security:(if .tls then "tls" else "none" end),
                    availability:availability(if $domain_error!="" then $domain_error
                        elif $address=="" then "missing_address" else $material end)
                }),
                (if $p.topologies.split.static_eligible then {
                    id:($m+":split"),topology:"split",address:$public,port:$p.topologies.split.port,
                    security:"reality",
                    availability:availability(if $domain_error!="" then $domain_error else $reason end)
                } else empty end)
            else empty end
         ]}' <<< "$_plan
$_G_STATE"
}

# 只根据本次目录和导出方式决定候选节点，不读取状态或等待输入。
_edge_export_policy() {
    case "${1:-}" in menu|batch) ;; *) return 1 ;; esac
    jq -ce --arg mode "$1" '
        select(.schema==1 and (.nodes|type)=="array" and
            (.auth.protocol|IN("vless","trojan")) and
            (.auth.vless_encryption|type)=="boolean") |
        .auth as $auth |
        .nodes |= map(
            .decision = (
                if .availability.available==false and (.availability.reason|type)=="string" and
                    (.availability.reason|length)>0 then
                    {action:"skip",reason:.availability.reason}
                elif .availability.available!=true or .availability.reason!=null or
                    (.security|IN("tls","none","reality")|not) then
                    error("节点目录无效")
                elif $auth.protocol=="vless" and .security=="none" and ($auth.vless_encryption|not) then
                    {action:(if $mode=="menu" then "confirm" else "skip" end),reason:"plaintext_vless"}
                else {action:"export",reason:null} end
            )
        )' 2>/dev/null
}

# 只执行当前节点的决定。读取失败、空输入和非交互调用都不能视为同意。
_edge_export_accept() {
    local _mode=$1 _module=$2 _port=$3 _action=$4 _reason=$5 _choice=''
    case "$_action" in
        export) return 0 ;;
        confirm)
            [[ $_mode == menu && $_reason == plaintext_vless ]] || return 1
            prompt "[$_module ${6:-}] HTTP 节点是未加密的明文 VLESS，仍生成 HTTP:$_port 节点？(y/N): " _choice || return 1
            [[ $_choice = [yY] ]]
            return ;;
        skip)
            case "$_reason" in
                plaintext_vless) log_warn "VLESS Encryption 未启用，HTTP 节点是未加密的明文 VLESS；非交互导出跳过 HTTP:$_port" ;;
                invalid_encryption_material) log_warn "$_module 的 VLESS 加密参数缺失或无效" ;;
                missing_reality_public_key) log_warn 'Argo XHTTP 分离节点暂不可导出，缺少 Reality 公钥' ;;
                missing_public_address) log_warn 'Argo XHTTP 分离节点暂不可导出，无法获取公网地址' ;;
                missing_domain|missing_address) log_warn "$_module 节点暂不可导出，请检查域名和入口地址" ;;
                *) log_warn "$_module 节点暂不可导出，请检查节点配置" ;;
            esac ;;
    esac
    return 1
}
_edge_nodes() {
    local _m=$1 _mode=${2:-batch} _plan _catalog _rows _row _net _host _path _auth
    local _kind _address _port _security _action _reason _name _input _link _label _tls _stream _user=''
    if [ "$_m" = argo ]; then
        _plan=$(_argo_service_plan) || return 1
    else
        _plan=$(_edge_resolve_service_plan "$_m" <<< "$_G_STATE") || return 1
    fi
    _catalog=$(_edge_node_catalog "$_plan" "$_m") || return 1
    _catalog=$(_edge_export_policy "$_mode" <<< "$_catalog") || {
        log_error "$_m 节点导出策略解析失败"
        return 1
    }
    # 仅在内存中拆分字段。先收集行，保留标准输入给明文确认。
    _rows=$(jq -er '
        . as $c | .nodes[] |
        [$c.transport,$c.host,$c.path,$c.auth.protocol,
         .topology,.address,.port,.security,.decision.action,(.decision.reason // "")] |
        map(tostring | if test("[[:cntrl:]]") then error("节点字段含控制字符") else . end) |
        join("\u001f")' <<< "$_catalog") || return 1
    local -a _entries=() _records=()
    mapfile -t _entries <<< "$_rows"
    for _row in "${_entries[@]}"; do
        IFS=$'\x1f' read -r _net _host _path _auth _kind _address _port _security _action _reason <<< "$_row"
        _edge_export_accept "$_mode" "$_m" "$_port" "$_action" "$_reason" "$_address" || continue
        _input=''
        if [[ $_auth == vless && $_m == argo && $_net == xhttp && -z $_user ]]; then
            _user=$(_vless_client_user "$_m") || return 1
        fi
        if [ "$_auth" = trojan ]; then
            _kind=link
            _name=$(module_label "$_m")
            local _secret
            _secret=$(_argo_trojan_secret) || return 1
            _link=$(_argo_trojan_uri "$_address" "$_port" "$_security" "$_host" "$_secret") || return 1
        elif [ "$_kind" = split ]; then
            _name=Argo-XHTTP-Split
            if ! _stream=$(_argo_xhttp_client_stream split "$_path" "$_host" "$_plan") ||
               ! _input=$(_vless_client_input "$_m" "$_address" "$_port" "$_user" "$_stream") ||
               ! _link=$(_xhttp_link_from_outbound argo "$_input"); then
                log_warn 'Argo XHTTP 分离节点暂不可导出，请检查分离配置'
                continue
            fi
        else
            _kind=direct
            _tls=true
            _label="HTTPS-$_port"
            if [ "$_security" = none ]; then
                _tls=false
                _label="HTTP-$_port"
            fi
            _name="$(module_label "$_m") · ${_net^^} · $_label"
            _input=$(_edge_normal_input "$_m" "$_net" "$_path" "$_port" "$_tls" "$_host" "$_address" "$_user") || return 1
            case "$_net" in
                ws) _link=$(_enc_link_from_outbound "$_m" "$_input") || return 1 ;;
                xhttp) _link=$(_xhttp_link_from_outbound "$_m" "$_input") || return 1 ;;
                *) return 1 ;;
            esac
            _link+="-${_label}"
        fi
        _link=$(plugin_filter_links "$_m" <<< "$_link") && [ -n "$_link" ] || return 1
        if [ "$_mode" = menu ]; then
            _records+=("$_name" "$_link" "$_input" "$_kind")
        else
            _records+=("$_link")
        fi
    done
    [ "${#_records[@]}" -gt 0 ] || return 1
    # 整组渲染成功后才交给调用方，避免菜单暴露半组节点。
    if [ "$_mode" = menu ]; then
        [ -n "${3:-}" ] || return 1
        "$3" "${_records[@]}"
    else
        printf '%s\n' "${_records[@]}"
    fi
}
# Shared WS and XHTTP transport helpers for built-in plugins
# ==============================================================================
# 设计原则：
#   - 插件只读 state，不写 state
#   - 插件不调用 svc_* 或 fw_*（由主程序调度）
#   - 端口全部通过 port_of <name> 读取，不硬编码

_ws_heartbeat() {
    [[ $_G_STATE == *'"heartbeat"'* ]] || return 0
    jq -r --arg m "$1" '.[$m] | select(.protocol=="ws") | .heartbeat // 0 |
        if type!="number" or floor!=. or .<0 or .>3600 then error("WS 心跳无效")
        elif .>0 then . else empty end' <<< "$_G_STATE"
}

# 读取已保存的 XHTTP 配置时，将旧版占位值和 Argo 的旧下行安全层视为缺省。
_xhttp_saved_profile() {
    st_get '.[$id].xhttp | (if type == "object" then
        with_entries(select(((.key | IN("server", "client", "mode")) and (.value == false)) | not)) |
        if $id == "argo" and (.split.download | type == "object") then
            del(.split.download.realitySettings) |
            if (.split.download.security | IN("reality", "none")) then del(.split.download.security) else . end
        else . end
        else null end) | tojson' --arg id "$1"
}

_xhttp_server_extra() {
    local _module="$1" _legacy='{}'
    case "${_module}" in
        argo|reality|ff) [ "$(xpad_of "${_module}")" != true ] || _legacy="${_XPAD_JSON}" ;;
    esac
    st_get '.[$id].xhttp.server // $legacy' --arg id "${_module}" --argjson legacy "${_legacy}"
}
readonly _XHTTP_VISIBLE_SERVER='def visible_server: with_entries(select(.key | IN(
        "xPaddingBytes", "xPaddingObfsMode", "xPaddingKey", "xPaddingHeader",
        "xPaddingPlacement", "xPaddingMethod", "scMaxEachPostBytes", "sessionPlacement", "sessionKey",
        "seqPlacement", "seqKey", "uplinkDataPlacement", "uplinkDataKey", "uplinkChunkSize", "uplinkHTTPMethod"
    )));'
_xhttp_client_visible_server_extra() {
    jq -c "$_XHTTP_VISIBLE_SERVER"'visible_server'
}
_argo_xhttp_download_settings() {
    local _profile="$1" _host="$2" _server
    _server=$(_xhttp_server_extra argo) || return 1
    _server=$(_xhttp_client_visible_server_extra <<< "${_server}") || return 1
    if jq -e '.split.download.port == false' <<< "${_profile}" >/dev/null; then
        log_warn "历史 Argo 下行端口为 false，已使用 CDN 端口；请在高级配置中修正"
    fi
    jq -ce --arg address "$(st_get '.cfip')" --argjson port "$(st_get '.cfport')" \
        --arg host "${_host}" --rawfile server <(printf '%s' "${_server}") '($server | fromjson) as $server |
        (.split.download // {} | del(.security) |
         if .port == false then del(.port) else . end | with_entries(select(.value != null))) as $override |
        ({address:$address,port:$port,network:"xhttp",security:"tls",
          tlsSettings:{serverName:$host,fingerprint:"chrome"},
          xhttpSettings:{path:"/argo",host:$host,extra:$server}} * $override) |
        .address = ((.address | select(length > 0)) // $address | ltrimstr("[") | rtrimstr("]")) |
        .xhttpSettings.path //= "/argo" | .xhttpSettings.host //= $host |
        .xhttpSettings.extra //= $server | .tlsSettings.serverName //= $host
    ' <<< "${_profile}"
}
_argo_xhttp_client_stream() {
    local _kind="$1" _profile _settings _host _down _public
    local _path _plan
    if [ "$#" -ge 3 ]; then
        _plan=${4:-}
        _path=$2
        _host=$3
    else
        _host=$(_argo_domain) || return 1
        _plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE") || return 1
        _path=$(jq -er '.transport.client_path' <<< "$_plan") || return 1
    fi
    [ -n "${_host}" ] && [ "${_host}" != null ] || return 1
    _settings=$(_xhttp_client_settings argo "$_path" "${_host}") || return 1
    if [ "${_kind}" = split ]; then
        _argo_xhttp_split_active "$_plan" || return 1
        _public=$(st_get '.reality.pbk') || return 1
        [ -n "${_public}" ] && [ "${_public}" != null ] || return 1
        _profile=$(_xhttp_saved_profile argo) || return 1
        _down=$(_argo_xhttp_download_settings "${_profile}" "${_host}") || return 1
        jq -c --arg mode "$(jq -r '.split.mode // "packet-up"' <<< "${_profile}")" --rawfile down <(printf '%s' "${_down}") \
            --arg sni "$(st_get '.reality.sni')" --arg public "${_public}" --rawfile sid <(printf '%s' "$(st_get '.reality.sid')") '
            ($down | fromjson) as $down | {network:"xhttp",security:"reality",
             realitySettings:{serverName:$sni,fingerprint:"chrome",password:$public,shortId:$sid},
             xhttpSettings:(.mode = $mode | .extra.downloadSettings = $down)}
        ' <<< "${_settings}"
    else
        jq -c --arg host "${_host}" '
            {network:"xhttp",security:"tls",tlsSettings:{serverName:$host,fingerprint:"chrome"},xhttpSettings:.}
        ' <<< "${_settings}"
    fi
}
# 普通导出与边缘节点共用投影，原始状态和自定义请求头只走标准输入。
readonly _XHTTP_SETTINGS="$_XHTTP_VISIBLE_SERVER"'
    def xhttp_settings($id;$path;$host;$padding):
        .[$id] as $svc | ($svc.xhttp // {}) as $profile |
        (if ($id|IN("argo","reality","ff")) and .xpad[$id]!=false then $padding else {} end) as $legacy |
        (($profile.server // $legacy) | visible_server) as $server |
        {path:$path, mode:($profile.mode // "auto"), extra:($server * ($profile.client // {}))} |
        if $host == "" then . else .host = $host end |
        if .extra == {} then del(.extra) else . end;
    def cf_stream($path;$host):
        .cforigin.edge_h3 as $h3 | xhttp_settings("cforigin";$path;$host;{}) |
        {network:"xhttp",security:"tls",tlsSettings:{serverName:$host,fingerprint:"chrome"},xhttpSettings:.} |
        if ($h3|tostring)=="true" then .tlsSettings.alpn=["h3"] else . end;'
_xhttp_client_settings() {
    jq -ce --arg id "$1" --arg path "$2" --arg host "${3:-}" --argjson padding "$_XPAD_JSON" \
        "$_XHTTP_SETTINGS"'xhttp_settings($id;$path;$host;$padding)' <<< "$_G_STATE"
}
_ff_xhttp_client_stream() {
    local _settings
    _settings=$(_xhttp_client_settings ff "$(st_get '.ff.path')" "$1") || return 1
    jq -c '{network:"xhttp",security:"none",xhttpSettings:.}' <<< "${_settings}"
}
_vlquic_xhttp_client_stream() {
    local _settings
    _settings=$(_xhttp_client_settings vlquic / "$1") || return 1
    jq -c --arg domain "$1" '
        {network:"xhttp",security:"tls",tlsSettings:{serverName:$domain,fingerprint:"chrome",alpn:["h3"]},xhttpSettings:.}
    ' <<< "${_settings}"
}
_reality_xhttp_client_stream() {
    local _settings _public
    _public=$(st_get '.reality.pbk')
    if [ -z "${_public}" ] || [ "${_public}" = null ]; then
        log_warn "请先生成 Reality 密钥，再导出节点"
        return 1
    fi
    _settings=$(_xhttp_client_settings reality /) || return 1
    jq -c --arg sni "$(st_get '.reality.sni')" --arg public "${_public}" --rawfile sid <(printf '%s' "$(st_get '.reality.sid')") '
        {network:"xhttp", security:"reality",
         realitySettings:{serverName:$sni,fingerprint:"chrome",password:$public,shortId:$sid},xhttpSettings:.}
    ' <<< "${_settings}"
}
_cforigin_xhttp_client_stream() {
    local _host _path
    if [ "$#" -ge 2 ]; then _host=$2; else _host=$(st_get '.cforigin.domain') || return 1; fi
    if [ "$#" -gt 0 ]; then _path=$1; else _path=$(st_get '.cforigin.path') || return 1; fi
    jq -ce --arg path "$_path" --arg host "$_host" "$_XHTTP_SETTINGS"'cf_stream($path;$host)' <<< "$_G_STATE"
}
_edge_normal_input() {
    local _module=$1 _net=$2 _path=$3 _port=$4 _tls=$5 _domain=$6 _address=$7 _user=${8:-} _stream
    [ -n "$_domain" ] && [ "$_domain" != null ] && [ -n "$_address" ] || return 1
    # 分离节点依赖运行时的 Reality 和下行参数，沿用 Argo 专用构造器。
    if [[ $_net == xhttp && $_module == argo ]]; then
        _stream=$(_argo_xhttp_client_stream normal "$_path" "$_domain") || return 1
        if [ "$_tls" = false ]; then
            _stream=$(jq -c '.security="none" | del(.tlsSettings)' <<< "$_stream") || return 1
        fi
        _vless_client_input "$_module" "$_address" "$_port" "$_user" "$_stream"
        return
    fi
    jq -ce --arg m "$_module" --arg net "$_net" --arg host "$_domain" --arg path "$_path" \
        --arg address "$_address" --argjson port "$_port" --argjson tls "$_tls" \
        "$_VLESS_USER$_VLESS_INPUT$_XHTTP_SETTINGS"'
        vless_user($m) as $user |
        (if $net=="ws" then
            {network:"ws",security:"tls",wsSettings:{host:$host,path:$path},
             tlsSettings:{serverName:$host,fingerprint:"chrome"}}
         elif $net=="xhttp" and $m=="cforigin" then cf_stream($path;$host)
         else empty end |
         if $tls then . else .security="none" | del(.tlsSettings) end) as $stream |
        vless_input($m;$address;$port;$user;$stream)' <<< "$_G_STATE"
}
_xhttp_export_vless_outbound() {
    local _module=${4:-} _user _input _stream=$3
    _user=$(_vless_client_user "$_module") || return 1
    if [ "$_module" != reality ] && jq -e '.encryption!="none"' <<< "$_user" >/dev/null &&
       [ "$(st_get '.[$m].edge_tls' --arg m "$_module")" = false ]; then
        _stream=$(jq -ce '.security="none"|del(.tlsSettings)' <<< "$_stream") || return 1
    fi
    _input=$(_vless_client_input "$_module" "$1" "$2" "$_user" "$_stream") || return 1
    _render_xray "$_input"
}

_xhttp_link() {
    local _module="$1" _outbound
    _outbound=$("_${_module}_xhttp_export_json" "${2:-}") || return 1
    _xhttp_link_from_outbound "${_module}" "${_outbound}"
}
_xhttp_link_from_outbound() {
    jq -r --arg id "$1" "$_CLIENT_INPUT"'
        client_input | . as $peer | .stream as $stream | $stream.xhttpSettings as $xhttp |
        ($peer.address | if contains(":") then "[" + . + "]" else . end) as $address |
        ($stream.realitySettings // $stream.tlsSettings) as $security |
        ($stream.tlsSettings.alpn == ["h3"]) as $h3 |
        (if $id == "argo" then
            if $stream.security == "reality" then "Argo-XHTTP-Split" else "Argo-XHTTP" end
         elif $id == "reality" then "Reality-XHTTP"
         elif $id == "ff" then "FreeFlow-XHTTP"
         elif $id == "vlquic" then "VLESS-XHTTP-H3"
         elif $h3 then "CF-Origin-XHTTP-H3-Experimental"
         else "CF-Origin-XHTTP" end) as $tag |
        "vless://\($peer.user.id)@\($address):\($peer.port)?encryption=\($peer.user.encryption | @uri)\(if $peer.user.flow then "&flow=" + $peer.user.flow else "" end)&security=\($stream.security)" +
        (if $security then "&sni=\($security.serverName | @uri)&fp=chrome" else "" end) +
        (if $id == "reality" then "&pbk=\($security.password | @uri)&sid=\($security.shortId | @uri)" else "" end) +
        (if $id == "vlquic" then "&alpn=h3" else "" end) +
        "&type=xhttp" +
        (if $xhttp.host != null then "&host=\($xhttp.host | if $id == "ff" then . else @uri end)" else "" end) +
        "&path=\($xhttp.path | @uri)&mode=\($xhttp.mode)" +
        (if $id == "argo" and $stream.security == "reality" then
            "&pbk=\($security.password | @uri)&sid=\($security.shortId | @uri)&support-x25519mlkem768=true"
        else "" end) +
        (if $h3 and $id == "cforigin" then "&alpn=h3" else "" end) +
        (if $h3 then "&extra=\(($xhttp.extra // {}) + {xhttpModeH3:true} | @uri)&xhttpModeH3=true"
         elif $xhttp.extra then "&extra=\($xhttp.extra | @uri)" else "" end) +
        (if $id == "reality" then "&support-x25519mlkem768=true" else "" end) +
        "#\($tag)"
    ' <<< "${2}"
}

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

# Built-in plugin: argo
# ==============================================================================
# Argo 分离节点沿用 Argo 的回源路径。额外的 REALITY 监听仅负责回落到该入站。
_argo_xhttp_split_inbound() {
    local _private _target _sni
    _private=$(st_get '.reality.pvk')
    [ -n "${_private}" ] && [ "${_private}" != null ] || return 0
    _sni=$(st_get '.reality.sni')
    _target=$(_reality_target "$_sni") || return 1
    jq -n --arg target "$_target" --rawfile plan <(printf '%s' "$1") \
        --rawfile uuid <(printf '%s' "$(st_get '.uuid')") \
        --arg sni "$_sni" --rawfile private <(printf '%s' "${_private}") --rawfile sid <(printf '%s' "$(st_get '.reality.sid')") '
        ($plan | fromjson) as $plan | {listen:"::",port:$plan.topologies.split.port,protocol:"vless",
         settings:{clients:[{id:$uuid}],decryption:"none",
            fallbacks:[{dest:($plan.origin.listen + ":" + ($plan.origin.port|tostring)),xver:0}]},
         streamSettings:{network:"raw",security:"reality",
             realitySettings:{target:$target,serverNames:[$sni],privateKey:$private,shortIds:[$sid]}}}'
}
_argo_xhttp_export_json() {
    local _stream _address _port _plan=${2:-} _host=${3:-} _path
    if [ "$1" = split ]; then
        if [ -z "$_plan" ]; then _plan=$(_argo_service_plan) || return 1; fi
        if [ -z "$_host" ]; then _host=$(_argo_domain) || return 1; fi
        _path=$(jq -er '.transport.client_path' <<< "$_plan") || return 1
        _stream=$(_argo_xhttp_client_stream split "$_path" "$_host" "$_plan") || return 1
        if [ "$#" -ge 5 ]; then
            _address=$4
            _port=$5
        else
            _address=$(platform_get_realip) || return 1
            _port=$(jq -er '.topologies.split.port' <<< "$_plan") || return 1
        fi
    else
        _stream=$(_argo_xhttp_client_stream "$1") || return 1
        _host=$(jq -er '.xhttpSettings.host' <<< "$_stream") || return 1
        _address=$(_edge_client_address argo "$_host") || return 1
        _port=$(_edge_port argo) || return 1
    fi
    _address="${_address#[}"
    [ -n "${_address%]}" ] || return 1
    _xhttp_export_vless_outbound "${_address%]}" "${_port}" "${_stream}" argo
}

_argo_xhttp_link() {
    _xhttp_link argo "$1"
}

_plugin_write_argo() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: argo
# 接口：_plg_argo_inbound / _plg_argo_link / _plg_argo_ports / _plg_argo_enabled

_plg_argo_capabilities() { echo 'encryption ws xhttp'; }
_plg_argo_workpage_edit() {
    case "$1" in
        x) _argo_xhttp_menu 0 ;;
        *) log_error '无效选项'; return 1 ;;
    esac
}
_plg_argo_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].argo.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_argo_ports() {
    _plg_argo_enabled || return 0
    local _plan
    _plan=$(_argo_service_plan) || return 1
    jq -ej '.origin.port // 0' <<< "$_plan" || return 1
    if _argo_xhttp_split_active "$_plan"; then
        jq -er '"\n" + (.topologies.split.port|tostring) + "/tcp"' <<< "$_plan"
    fi
}
_plg_argo_inbound() {
    _plg_argo_enabled || return 0
    local _port _proto _auth _uuid _password
    local _plan _listen _path
    _plan=$(_argo_service_plan) || return 1
    _port=$(jq -er '.origin.port // 0' <<< "$_plan") || return 1
    _listen=$(jq -er '.origin.listen' <<< "$_plan") || return 1
    _path=$(jq -er '.transport.server_path' <<< "$_plan") || return 1
    _proto=$(jq -er '.transport.kind' <<< "$_plan") || return 1
    _auth=$(jq -er '.auth.protocol' <<< "$_plan") || return 1
    _uuid=$(st_get '.uuid')
    _password=$(st_get '.argo.trojan_password')
    [ -n "${_password:-}" ] || _password="${_uuid}"
    local _xpad _origin _split _heartbeat
    _heartbeat=$(_ws_heartbeat argo) || return 1
    case "${_auth}:${_proto}" in
        trojan:ws)
            jq -n --arg listen "$_listen" --arg path "$_path" --argjson port "${_port}" --rawfile password <(printf '%s' "${_password}") --arg hb "${_heartbeat}" '{
                port:$port, listen:$listen, protocol:"trojan",
                settings:{clients:[{password:$password}]},
                streamSettings:{network:"ws", wsSettings:({path:$path} +
                    (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))}}' ;;
        trojan:*)
            log_error "Trojan Argo 当前仅支持 WS 传输"; return 1 ;;
        vless:xhttp)
            _xpad=$(_xhttp_server_extra argo) || return 1
            _origin=$(jq -n --arg listen "$_listen" --arg path "$_path" --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --rawfile x <(printf '%s' "${_xpad}") '($x | fromjson) as $x | {
                port:$port, listen:$listen, protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"xhttp",
                    xhttpSettings:({path:$path, mode:"auto"} +
                        (if ($x|length)>0 then {extra:$x} else {} end))}}') || return 1
            if _argo_xhttp_split_active "$_plan"; then
                _split=$(_argo_xhttp_split_inbound "$_plan") || return 1
            fi
            if [ -n "${_split:-}" ]; then
                jq -s '.' <<< "$_origin
$_split"
            else
                printf '%s\n' "${_origin}"
            fi ;;
        *)
            jq -n --arg listen "$_listen" --arg path "$_path" --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --arg hb "${_heartbeat}" '{
                port:$port, listen:$listen, protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"ws", wsSettings:({path:$path} +
                    (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))}}' ;;
    esac
}
_plg_argo_link() {
    _plg_argo_enabled || return 0
    local _domain _proto _auth _uuid _cfip _cfport
    _domain=$(_argo_domain) || return 1
    [ -n "${_domain:-}" ] && [ "${_domain}" != "null" ] || return 0
    local _plan
    _plan=$(_argo_service_plan) || return 1
    _proto=$(jq -er '.transport.kind' <<< "$_plan") || return 1
    _auth=$(jq -er '.auth.protocol' <<< "$_plan") || return 1
    _cfip=$(_edge_client_address argo "$_domain") || return 1
    local _tls='tls'
    if [ "${_auth}" = "trojan" ]; then
        [ "${_proto}" = "ws" ] || return 0
        _cfport=$(jq -er '.edge.profiles[0].port' <<< "$_plan") || return 1
        if jq -e '.edge.profiles[0].tls==false' <<< "$_plan" >/dev/null; then _tls=none; fi
        local _secret
        _secret=$(_argo_trojan_secret) || return 1
        _argo_trojan_uri "$_cfip" "$_cfport" "$_tls" "$_domain" "$_secret"
        return
    fi
    _cfport=$(_edge_port argo) || return 1
    [ "$(st_get '.argo.edge_tls')" != false ] || _tls='none'
    case "${_proto}" in
        xhttp)
            _argo_xhttp_link normal || return 1
            if _argo_xhttp_split_active "$_plan"; then
                _argo_xhttp_link split || log_warn "Argo XHTTP 分离节点暂不可导出，请检查 Reality 公钥和公网地址"
            fi ;;
        *)
            _uuid=$(st_get '.uuid') || return 1
            if [[ $_cfip == *:* ]]; then _cfip="[$_cfip]"; fi
            printf 'vless://%s@%s:%s?encryption=none&security=%s&sni=%s&fp=chrome&type=ws&host=%s&path=%%2Fargo%%3Fed%%3D2560#Argo-WS\n' \
                "${_uuid}" "${_cfip}" "${_cfport}" "${_tls}" "${_domain}" "${_domain}" ;;
    esac
}
PLUGIN_EOF
}

# Built-in plugin: ff
# ==============================================================================
_ff_xhttp_export_json() {
    local _ip _stream
    _ip=$(platform_get_realip)
    [ -n "${_ip}" ] || { log_warn "无法获取服务器 IP，FreeFlow 节点已跳过"; return 1; }
    _stream=$(_ff_xhttp_client_stream "${_ip}") || return 1
    _ip="${_ip#[}"; _ip="${_ip%]}"
    _xhttp_export_vless_outbound "${_ip}" "$(port_of ff)" "${_stream}" ff
}

_ff_xhttp_link() {
    _xhttp_link ff
}
_plugin_write_ff() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: ff (FreeFlow)

_plg_ff_capabilities() { echo 'encryption ws xhttp'; }
_plg_ff_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and
        .[0].ff.enabled == true and .[0].ff.protocol != "none"' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_ff_ports() {
    _plg_ff_enabled || return 0
    port_of ff
}
_plg_ff_inbound() {
    _plg_ff_enabled || return 0
    local _proto _path _uuid _port
    _proto=$(st_get '.ff.protocol')
    _path=$(st_get '.ff.path')
    _uuid=$(st_get '.uuid')
    _port=$(port_of ff)
    local _mode _extra
    case "${_proto}" in
        ws)
            local _heartbeat
            _heartbeat=$(_ws_heartbeat ff) || return 1
            jq -n --arg hb "$_heartbeat" --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --arg path "${_path}" '{
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"ws", wsSettings:({path:$path} + (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))}}' ;;
        xhttp)
            _mode=$(st_get '.ff.xhttp.mode // "auto"') || return 1
            _extra=$(_xhttp_server_extra ff) || return 1
            jq -n --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") --arg path "${_path}" \
                   --arg mode "${_mode}" --rawfile x <(printf '%s' "${_extra}") '($x | fromjson) as $x | {
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"xhttp",
                    xhttpSettings:({path:$path, mode:$mode} + $x)}}' ;;
        *) log_error "_plg_ff_inbound: 未知协议 ${_proto}"; return 1 ;;
    esac
}
_plg_ff_link() {
    _plg_ff_enabled || return 0
    local _proto _uuid _ip _penc _port
    _proto=$(st_get '.ff.protocol')
    if [ "${_proto}" = xhttp ]; then
        _ff_xhttp_link
        return $?
    fi
    _uuid=$(st_get '.uuid')
    _port=$(port_of ff)
    _ip=$(platform_get_realip)
    [ -z "${_ip:-}" ] && { log_warn "无法获取服务器 IP，FreeFlow 节点已跳过"; return 0; }
    _penc=$(st_get '.ff.path') || return 1
    _penc=$(urlencode_path "$_penc") || return 1
    case "${_proto}" in
        ws)
            printf 'vless://%s@%s:%s?encryption=none&security=none&type=ws&host=%s&path=%s#FreeFlow-WS\n' \
                "${_uuid}" "${_ip}" "${_port}" "${_ip}" "${_penc}" ;;
    esac
}
PLUGIN_EOF
}

# Built-in plugin: reality
# ==============================================================================
_reality_xhttp_export_json() {
    local _address _stream
    _stream=$(_reality_xhttp_client_stream) || return 1
    _address=$(platform_get_realip)
    _address="${_address#[}"; _address="${_address%]}"
    [ -n "${_address}" ] || { log_warn "无法获取服务器 IP，Reality 节点已跳过"; return 1; }
    _xhttp_export_vless_outbound "${_address}" "$(port_of reality)" "${_stream}" reality
}

_reality_xhttp_link() {
    _xhttp_link reality
}
_plugin_write_reality() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: reality

_plg_reality_capabilities() { echo 'encryption tcp xhttp'; }
_plg_reality_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].reality.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_reality_ports() {
    _plg_reality_enabled || return 0
    port_of reality
}
_plg_reality_inbound() {
    _plg_reality_enabled || return 0
    local _pvk; _pvk=$(st_get '.reality.pvk')
    if [ -z "${_pvk:-}" ] || [ "${_pvk}" = "null" ]; then
        log_warn "Reality 密钥未就绪，已跳过"; return 0
    fi
    local _port _sni _sid _net _uuid _mode _extra _target
    _port=$(port_of reality)
    _sni=$(st_get '.reality.sni')
    _target=$(_reality_target "$_sni") || return 1
    _sid=$(st_get '.reality.sid')
    _net=$(st_get '.reality.network'); _net="${_net:-tcp}"
    _uuid=$(st_get '.uuid')
    case "${_net}" in
        xhttp)
            _mode=$(st_get '.reality.xhttp.mode // "auto"') || return 1
            _extra=$(_xhttp_server_extra reality) || return 1
            jq -n --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") \
                   --arg target "$_target" --arg sni "$_sni" --rawfile pvk <(printf '%s' "${_pvk}") --rawfile sid <(printf '%s' "${_sid}") \
                   --arg mode "${_mode}" --rawfile x <(printf '%s' "${_extra}") '($x | fromjson) as $x | {
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:{network:"xhttp", security:"reality",
                    realitySettings:{dest:$target,
                        serverNames:[$sni], privateKey:$pvk, shortIds:[$sid]},
                    xhttpSettings:($x + {path:"/", mode:$mode})}}' ;;
        *)
            jq -n --argjson port "${_port}" --rawfile uuid <(printf '%s' "${_uuid}") \
                   --arg target "$_target" --arg sni "$_sni" --rawfile pvk <(printf '%s' "${_pvk}") --rawfile sid <(printf '%s' "${_sid}") '{
                port:$port, listen:"::", protocol:"vless",
                settings:{clients:[{id:$uuid, flow:"xtls-rprx-vision"}], decryption:"none"},
                streamSettings:{network:"tcp", security:"reality",
                    realitySettings:{dest:$target,
                        serverNames:[$sni], privateKey:$pvk, shortIds:[$sid]}}}' ;;
    esac
}
_plg_reality_link() {
    _plg_reality_enabled || return 0
    local _rpbk _ip
    _rpbk=$(st_get '.reality.pbk')
    [ -n "${_rpbk:-}" ] && [ "${_rpbk}" != "null" ] || return 0
    if [ "$(st_get '.reality.network')" = xhttp ]; then
        _reality_xhttp_link
        return $?
    fi
    _ip=$(platform_get_realip)
    [ -n "${_ip}" ] || { log_warn "无法获取服务器 IP，Reality 节点已跳过"; return 0; }
    printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&headerType=none&support-x25519mlkem768=true#Reality-Vision\n' \
        "$(st_get '.uuid')" "${_ip}" "$(port_of reality)" "$(st_get '.reality.sni')" "${_rpbk}" "$(st_get '.reality.sid')"
}
PLUGIN_EOF
}

# Built-in plugin: vltcp
# ==============================================================================
_plugin_write_vltcp() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: vltcp

_plg_vltcp_capabilities() { echo 'encryption tcp'; }
_plg_vltcp_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].vltcp.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_vltcp_ports() {
    _plg_vltcp_enabled || return 0
    port_of vltcp
}
_plg_vltcp_inbound() {
    _plg_vltcp_enabled || return 0
    jq -e '{
        port:.ports.vltcp, listen:.vltcp.listen, protocol:"vless",
        settings:{clients:[{id:.uuid}], decryption:"none"}}' <<< "$_G_STATE"
}
_plg_vltcp_link() {
    _plg_vltcp_enabled || return 0
    local _vhost _uuid _port
    _uuid=$(st_get '.uuid') || return 1
    _port=$(port_of vltcp) || return 1
    _vhost=$(_client_uri_host vltcp) || { log_warn "无法获取服务器 IP，VLESS-TCP 节点已跳过"; return 0; }
    printf 'vless://%s@%s:%s?encryption=none&type=tcp&security=none#VLESS-TCP\n' \
        "${_uuid}" "${_vhost}" "${_port}"
}
PLUGIN_EOF
}

# Built-in plugin: ss2022
# ==============================================================================
_plugin_write_ss2022() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: ss2022 (Xray-core built-in Shadowsocks 2022)
_plg_ss2022_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].ss2022.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_ss2022_ports() {
    _plg_ss2022_enabled || return 0
    local _port
    _port=$(port_of ss2022)
    printf '%s/tcp\n%s/udp\n' "$_port" "$_port"
}
_plg_ss2022_inbound() {
    _plg_ss2022_enabled || return 0
    local _port _listen _method _key_mode _server _user
    _port=$(port_of ss2022)
    _listen=$(st_get '.ss2022.listen')
    _method=$(st_get '.ss2022.method')
    _key_mode=$(st_get '.ss2022.key_mode')
    _server=$(st_get '.ss2022.server_key')
    _user=$(st_get '.ss2022.user_key')
    _ss2022_validate_credentials "$_method" "$_key_mode" "$_server" "$_user" || return 1
    jq -n --argjson port "$_port" --arg listen "$_listen" --arg method "$_method" \
        --rawfile server <(printf '%s' "$_server") --rawfile user <(printf '%s' "$_user") --arg key_mode "$_key_mode" '{
        port:$port, listen:$listen, protocol:"shadowsocks",
        settings: ({method:$method, password:$server, network:"tcp,udp"} +
            if $key_mode == "dual" then {clients:[{password:$user, email:"xray2go-ss2022", level:0}]} else {} end)
    }'
}
_plg_ss2022_link() {
    _plg_ss2022_enabled || return 0
    local _listen _host _port _method _key_mode _server _user _raw _encoded
    _listen=$(st_get '.ss2022.listen')
    _method=$(st_get '.ss2022.method')
    _server=$(st_get '.ss2022.server_key')
    _user=$(st_get '.ss2022.user_key')
    _key_mode=$(st_get '.ss2022.key_mode')
    _ss2022_validate_credentials "$_method" "$_key_mode" "$_server" "$_user" || return 1
    _port=$(port_of ss2022)
    if [ "$_listen" = "0.0.0.0" ] || [ "$_listen" = "::" ]; then
        _host=$(platform_get_realip)
    else
        _host=$_listen
    fi
    [ -n "$_host" ] || { log_warn "无法获取服务器 IP，SS2022 节点已跳过"; return 0; }
    case "$_host" in
        *:*)
            case "$_host" in
                \[*\]*) : ;;
                *) _host="[$_host]" ;;
            esac
            ;;
    esac
    if [ "$_key_mode" = dual ]; then
        # 保留存量双密钥节点的分享格式。
        _raw=$(printf '%s:%s:%s' "$_method" "$_server" "$_user")
        _encoded=$(printf '%s' "$_raw" | base64 | tr '+/' '-_' | tr -d '=\n')
    else
        _encoded="$_method:$(urlencode_path "$_server")"
    fi
    printf 'ss://%s@%s:%s#Shadowsocks-2022\n' "$_encoded" "$_host" "$_port"
}
PLUGIN_EOF
}

# Built-in plugin: socks
# ==============================================================================
_plugin_write_socks() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: socks (SOCKS5 inbound)
_plg_socks_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].socks.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_socks_ports() {
    _plg_socks_enabled || return 0
    port_of socks
}
_plg_socks_inbound() {
    _plg_socks_enabled || return 0
    jq -e '{
        port:.ports.socks, listen:.socks.listen, protocol:"socks",
        settings:{auth:"password", accounts:[{user:.socks.user, pass:.socks.pass}], udp:false}
    }' <<< "$_G_STATE"
}
_plg_socks_link() {
    _plg_socks_enabled || return 0
    local _ip _port _auth
    _ip=$(_client_uri_host socks) || { log_warn "无法获取服务器 IP，SOCKS5 节点已跳过"; return 0; }
    _port=$(port_of socks)
    _auth=$(printf '%s:%s' "$(st_get '.socks.user')" "$(st_get '.socks.pass')" | base64 | tr '+/' '-_' | tr -d '=\n')
    printf 'socks://%s@%s:%s#SOCKS5\n' "${_auth}" "${_ip}" "${_port}"
}
PLUGIN_EOF
}

# Built-in plugin: http
# ==============================================================================
_plugin_write_http() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: http (HTTP proxy inbound)
_plg_http_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].http.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_http_ports() {
    _plg_http_enabled || return 0
    port_of http
}
_plg_http_inbound() {
    _plg_http_enabled || return 0
    jq -e '{
        port:.ports.http, listen:.http.listen, protocol:"http",
        settings:{users:[{user:.http.user, pass:.http.pass}], allowTransparent:false, userLevel:0}
    }' <<< "$_G_STATE"
}
_plg_http_link() {
    _plg_http_enabled || return 0
    local _ip _port _user _pass
    _ip=$(_client_uri_host http) || { log_warn "无法获取服务器 IP，HTTP 代理节点已跳过"; return 0; }
    _port=$(port_of http)
    _user=$(urlencode_path "$(st_get '.http.user')")
    _pass=$(urlencode_path "$(st_get '.http.pass')")
    printf 'http://%s:%s@%s:%s#HTTP-Proxy\n' "${_user}" "${_pass}" "${_ip}" "${_port}"
}
PLUGIN_EOF
}

# Built-in plugin: cforigin
# ==============================================================================
_cforigin_xhttp_export_json() {
    local _domain _stream
    _domain=$(st_get '.cforigin.domain') || return 1
    [ -n "${_domain}" ] || { log_warn "请先配置 CF Origin 域名，再导出出站 JSON"; return 1; }
    _stream=$(_cforigin_xhttp_client_stream) || return 1
    _xhttp_export_vless_outbound "$(st_get '.cforigin.edge_address // .cforigin.domain')" "$(_edge_port cforigin)" "${_stream}" cforigin
}

_cforigin_xhttp_link() {
    _xhttp_link cforigin
}
_plugin_write_cforigin() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: cforigin (Cloudflare Origin Rule / Destination Port)
_cf_origin_tls_json() {
    [ "$1" = "true" ] || { printf '{}'; return 0; }
    jq -es '
        select(length==1) | .[0].cforigin |
        select(all(.domain,.cert,.key; type=="string" and test("[^[:space:]]"))) |
        {security:"tls",tlsSettings:{serverName:.domain,
            certificates:[{certificateFile:.cert,keyFile:.key}]}}
    ' <<< "$_G_STATE" 2>/dev/null || {
        log_error "CF Origin 已启用 TLS 回源但缺少域名或证书路径"; return 1; }
}

_plg_cforigin_capabilities() { echo 'encryption ws xhttp'; }
_plg_cforigin_workpage_edit() {
    case "$1" in
        x) _cforigin_xhttp_menu 0 ;;
        *) log_error '无效选项'; return 1 ;;
    esac
}
_plg_cforigin_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].cforigin.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_cforigin_ports() {
    local _port _plan
    if [[ $(declare -f _edge_resolve_service_plan) == "$_EDGE_PLAN_RESOLVER" ]]; then
        _port=$(_edge_resolve_service_plan cforigin enabled-port <<< "$_G_STATE") || return 1
        [ -z "$_port" ] || printf '%s\n' "$_port"
        return 0
    fi
    _plg_cforigin_enabled || return 0
    _plan=$(_edge_resolve_service_plan cforigin <<< "$_G_STATE") || return 1
    jq -er '.origin.port // 0' <<< "$_plan"
}
_plg_cforigin_inbound() {
    _plg_cforigin_enabled || return 0
    local _port _listen _uuid _proto _path _tls _profile _heartbeat _plan _origin_tls
    _uuid=$(st_get '.uuid')
    _plan=$(_edge_resolve_service_plan cforigin <<< "$_G_STATE") || return 1
    _proto=$(jq -er '.transport.kind' <<< "$_plan") || return 1
    _path=$(jq -r '.transport.server_path' <<< "$_plan") || return 1
    _listen=$(jq -r '.origin.listen' <<< "$_plan") || return 1
    _port=$(jq -er '.origin.port // 0' <<< "$_plan") || return 1
    _origin_tls=$(jq -r '.origin.tls' <<< "$_plan") || return 1
    _tls=$(_cf_origin_tls_json "$_origin_tls") || return 1
    _heartbeat=$(_ws_heartbeat cforigin) || return 1
    case "${_proto}" in
        ws)
            jq -n --argjson port "${_port}" --arg listen "${_listen}" --rawfile uuid <(printf '%s' "${_uuid}") \
                  --arg path "${_path}" --argjson tls "${_tls}" --arg hb "${_heartbeat}" '{
                port:$port, listen:$listen, protocol:"vless",
                settings:{clients:[{id:$uuid}], decryption:"none"},
                streamSettings:({network:"ws", wsSettings:({path:$path} +
                    (if $hb=="" then {} else {heartbeatPeriod:($hb|tonumber)} end))} + $tls)}' ;;
        xhttp)
            _profile=$(st_get '.cforigin.xhttp // {}') || return 1
            jq -n --argjson port "${_port}" --arg listen "${_listen}" --rawfile uuid <(printf '%s' "${_uuid}") \
                  --arg path "${_path}" --argjson tls "${_tls}" --rawfile profile <(printf '%s' "${_profile}") '($profile | fromjson) as $profile |
                ({path:$path, mode:($profile.mode // "auto")} +
                  (if ($profile.server // {}) == {} then {} else {extra:$profile.server} end)) as $xhttp |
                {port:$port, listen:$listen, protocol:"vless",
                 settings:{clients:[{id:$uuid}], decryption:"none"},
                 streamSettings:({network:"xhttp", xhttpSettings:$xhttp} + $tls)}' ;;
        *) log_error "_plg_cforigin_inbound: 未知协议 ${_proto}"; return 1 ;;
    esac
}
_plg_cforigin_link() {
    _plg_cforigin_enabled || return 0
    local _domain _proto _uuid _edge_port _penc _address
    _domain=$(st_get '.cforigin.domain')
    [ -n "${_domain:-}" ] && [ "${_domain}" != "null" ] || return 0
    _proto=$(st_get '.cforigin.protocol')
    _uuid=$(st_get '.uuid')
    _edge_port=$(_edge_port cforigin) || return 1
    _address=$(st_get '.cforigin.edge_address // .cforigin.domain')
    [[ $_address != *:* ]] || _address="[$_address]"
    _penc=$(urlencode_path "$(st_get '.cforigin.path')")
    local _tls='tls'
    [ "$(st_get '.cforigin.edge_tls')" != false ] || _tls='none'
    case "${_proto}" in
        ws)
            printf 'vless://%s@%s:%s?encryption=none&security=%s&sni=%s&fp=chrome&type=ws&host=%s&path=%s#CF-Origin-WS\n' \
                "${_uuid}" "${_address}" "${_edge_port}" "${_tls}" "${_domain}" "${_domain}" "${_penc}" ;;
        xhttp) _cforigin_xhttp_link ;;
    esac
}
PLUGIN_EOF
}

# Built-in plugin: vlquic
# ==============================================================================
_vlquic_xhttp_export_json() {
    local _domain _stream
    _domain=$(st_get '.vlquic.domain')
    [ -n "${_domain}" ] || { log_warn "请先配置 VLESS-XHTTP-H3 域名，再导出出站 JSON"; return 1; }
    _stream=$(_vlquic_xhttp_client_stream "${_domain}") || return 1
    _xhttp_export_vless_outbound "${_domain}" "$(port_of vlquic)" "${_stream}"
}

_vlquic_xhttp_link() {
    _xhttp_link vlquic
}
_plugin_write_vlquic() {
cat << 'PLUGIN_EOF'
# xray-2go plugin: vlquic (VLESS + XHTTP H3)

_plg_vlquic_capabilities() { echo 'xhttp'; }
_plg_vlquic_enabled() {
    jq -es 'length == 1 and (.[0] | type == "object") and .[0].vlquic.enabled == true' <<< "$_G_STATE" >/dev/null 2>&1
}
_plg_vlquic_ports() {
    _plg_vlquic_enabled || return 0
    printf '%s/udp\n' "$(port_of vlquic)"
}
_plg_vlquic_inbound() {
    _plg_vlquic_enabled || return 0
    local _port _listen _uuid _domain _cert _key _mode _extra
    _port=$(port_of vlquic)
    _listen=$(st_get '.vlquic.listen')
    _uuid=$(st_get '.uuid')
    _domain=$(st_get '.vlquic.domain')
    _cert=$(st_get '.vlquic.cert')
    _key=$(st_get '.vlquic.key')
    [ -n "${_domain:-}" ] && [ -n "${_cert:-}" ] && [ -n "${_key:-}" ] || {
        log_error "VLESS-XHTTP-H3 缺少域名或证书路径"; return 1; }
    _mode=$(st_get '.vlquic.xhttp.mode // "auto"') || return 1
    _extra=$(_xhttp_server_extra vlquic) || return 1
    jq -n --argjson port "${_port}" --arg listen "${_listen}" --rawfile uuid <(printf '%s' "${_uuid}") \
          --arg domain "${_domain}" --arg cert "${_cert}" --arg key "${_key}" \
          --arg mode "${_mode}" --rawfile server <(printf '%s' "${_extra}") '($server | fromjson) as $server | {
        port:$port, listen:$listen, protocol:"vless",
        settings:{clients:[{id:$uuid}], decryption:"none"},
        streamSettings:{
            network:"xhttp",
            security:"tls",
            tlsSettings:{serverName:$domain, alpn:["h3"], certificates:[{certificateFile:$cert, keyFile:$key}]},
            xhttpSettings:($server + {path:"/", mode:$mode})
        }}'
}
_plg_vlquic_link() {
    _plg_vlquic_enabled || return 0
    _vlquic_xhttp_link
}
PLUGIN_EOF
}

# Firewall reconciliation
# ==============================================================================

# 汇总所有插件的期望防火墙规则（格式：port/proto）
fw_desired_rules() {
    local _rules
    _rules=$(plugin_collect_ports_raw "$@") || return 1
    [ -z "${_rules}" ] || sort -u <<< "${_rules}"
}

# 同步跳过无法确认的记录；卸载必须先验证整份记录，才能删除任何规则。
_fw_read_managed_rules() {
    local _mode="${1:-skip}" _data _rule _port _invalid=0
    local -a _rules=()
    local -A _seen=()
    if [ ! -e "${_FW_RULES_FILE}" ] && [ ! -L "${_FW_RULES_FILE}" ]; then return 0; fi
    # 保留末尾换行，并在 Bash 丢弃 NUL 之前识别二进制账本。
    if [ ! -f "${_FW_RULES_FILE}" ] || [ -L "${_FW_RULES_FILE}" ] ||
       ! _data=$(LC_ALL=C tr '\000' '\001' < "${_FW_RULES_FILE}" && printf '.'); then
        if [ "${_mode}" = strict ]; then
            log_error "防火墙归属账本无法完整读取，已保留记录，请修复后重试"
            return 1
        fi
        log_warn "防火墙托管记录无法完整读取，已跳过记录"
        return 0
    fi
    _data=${_data%.}
    if [[ ${_data} == *$'\001'* ]]; then
        # 文本工具无法可靠保留二进制行，不使用这份账本推断归属。
        _invalid=1
    else
        while [ -n "${_data}" ]; do
            _rule=${_data%%$'\n'*}
            if [[ ${_data} == *$'\n'* ]]; then _data=${_data#*$'\n'}; else _data=''; fi
            _port=${_rule#*:}; _port=${_port%/*}
            if ! [[ ${_rule} =~ ^(ufw|firewalld|nft|iptables|ip6tables6):[0-9]+/(tcp|udp)$ ]] ||
               ! val_port "${_port}" >/dev/null 2>&1; then
                _invalid=1
                continue
            fi
            if [ -z "${_seen[${_rule}]:-}" ]; then
                _seen[${_rule}]=1
                _rules+=("${_rule}")
            fi
        done
    fi
    if [ "${_invalid}" -eq 1 ]; then
        if [ "${_mode}" = strict ]; then
            log_error "防火墙归属账本内容无效，已保留记录，请修复后重试"
            return 1
        fi
        log_warn "防火墙托管记录含无效内容，已跳过无法确认的记录"
    fi
    [ "${#_rules[@]}" -ne 0 ] || return 0
    # 保留同步顺序；排序失败时仍可使用已完整校验的记录。
    if [ "${_mode}" != strict ]; then
        if _data=$(printf '%s\n' "${_rules[@]}" | LC_ALL=C sort); then
            printf '%s\n' "${_data}"
            return $?
        fi
        log_warn "防火墙托管记录排序失败，按账本顺序继续"
    fi
    printf '%s\n' "${_rules[@]}"
}

_fw_mark_rule() {
    local _backend="$1" _port="$2" _proto="${3:-tcp}"
    mkdir -p "${WORK_DIR}" 2>/dev/null || true
    if ! grep -qx "${_backend}:${_port}/${_proto}" "${_FW_RULES_FILE}" 2>/dev/null; then
        local _last _sep=''
        if [ -s "$_FW_RULES_FILE" ]; then
            _last=$(tail -c 1 "$_FW_RULES_FILE" | wc -l) || return 1
            [ "$_last" -eq 1 ] || _sep=$'\n'
        fi
        printf '%s%s:%s/%s\n' "$_sep" "$_backend" "$_port" "$_proto" >> "$_FW_RULES_FILE" 2>/dev/null || return 1
    fi
}

_fw_unmark_rule() {
    local _backend="$1" _port="$2" _proto="${3:-tcp}" _tmp
    [ -f "${_FW_RULES_FILE}" ] || return 0
    _ensure_tmp_dir || return 1
    _tmp=$(tmp_file "fw_rules_XXXXXX") || return 1
    LC_ALL=C grep -Fvx "${_backend}:${_port}/${_proto}" "${_FW_RULES_FILE}" > "${_tmp}" 2>/dev/null || [ "$?" -eq 1 ] || return 1
    mv "${_tmp}" "${_FW_RULES_FILE}" 2>/dev/null
}

_fw_has_nftables() {
    command -v nft >/dev/null 2>&1 && nft list ruleset >/dev/null 2>&1
}

_fw_select_backend() {
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then printf 'ufw'; return 0; fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then printf 'firewalld'; return 0; fi
    if _fw_has_nftables; then printf 'nft'; return 0; fi
    if command -v iptables >/dev/null 2>&1; then printf 'iptables'; return 0; fi
    printf 'none'
}

_fw_nft_handles() {
    awk -v protocol="$1" -v port="$2" '
        $1 == "chain" { input = ($2 == "input") }
        input && $1 == protocol && $2 == "dport" && $3 == port && $4 == "accept" &&
        NF == 7 && $5 == "#" && $6 == "handle" { print $7 }
    '
}

_fw_rule_state() {
    local _backend="$1" _layer="$2" _port="$3" _proto="$4" _listing _matches
    local -a _flags=()
    case "${_backend}" in
        nft)
            _listing=$(nft list tables 2>/dev/null) || return 1
            if ! grep -Fxq 'table inet xray2go' <<< "${_listing}"; then printf 0; return; fi
            if [ "${_layer}" = table ]; then printf 1; return; fi
            _listing=$(nft -a -nn list table inet xray2go 2>/dev/null) || return 1
            if [ "${_layer}" = chain ]; then
                if grep -Eq '^[[:space:]]*chain input[[:space:]]*\{' <<< "${_listing}"; then printf 1; else printf 0; fi
                return
            fi
            _matches=$(_fw_nft_handles "${_proto}" "${_port}" <<< "${_listing}") || return 1
            if [ -z "${_matches}" ]; then printf 0
            elif [[ "${_matches}" =~ ^[0-9]+$ ]]; then printf 'handle:%s' "${_matches}"
            else printf ambiguous; fi ;;
        ufw)
            _listing=$(LC_ALL=C ufw status 2>/dev/null) || return 1
            if grep -q '^Status: active$' <<< "${_listing}"; then
                awk -v rule="${_port}/${_proto}" '
                    { sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]*/, "") }
                    $1 == rule {
                        action = ($2 == "(v6)" ? 3 : 2)
                        source = action + ($(action + 1) == "IN" ? 2 : 1)
                        last = source + (action == 3 ? 1 : 0)
                        if ($source == "Anywhere" && (action == 2 || $(last) == "(v6)")) {
                            if ($action == "ALLOW" && NF == last) {
                                if (action == 2) v4++; else v6++
                            } else if ($action == "ALLOW" && $(last + 1) == "#") external=1
                            else if ($action ~ /^(DENY|REJECT|LIMIT)$/) blocked=1
                        }
                    }
                    END {
                        if (v4 > 1 || v6 > 1 || (external && (v4 || v6))) print "ambiguous"
                        else if (v4 && v6) print "dual"
                        else if (v4) print "v4"
                        else if (v6) print "v6"
                        else if (blocked) print "blocked"
                        else if (external) print "external"
                        else print 0
                    }
                ' <<< "${_listing}"
            else
                grep -q '^Status: inactive$' <<< "${_listing}" || return 1
                _listing=$(LC_ALL=C ufw show added 2>/dev/null) || return 1
                if grep -Fxq "ufw allow ${_port}/${_proto}" <<< "${_listing}"; then printf configured
                elif grep -Eq "^ufw (deny|reject|limit) ${_port}/${_proto}( |$)" <<< "${_listing}"; then printf blocked
                elif grep -Fq "ufw allow ${_port}/${_proto} " <<< "${_listing}"; then printf external
                else printf 0; fi
            fi ;;
        firewalld)
            [ "${_layer}" != permanent ] || _flags+=(--permanent)
            _listing=$(firewall-cmd "${_flags[@]}" --list-ports 2>/dev/null) || return 1
            awk -v rule="${_port}/${_proto}" '{ for (i=1; i<=NF; i++) if ($i == rule) found=1 } END { print found+0 }' \
                <<< "${_listing}" ;;
        iptables|ip6tables6)
            _listing=$("${_backend%6}" -S INPUT 2>/dev/null) || return 1
            _matches=$(grep -Ec -- "^-A INPUT -p ${_proto}( -m ${_proto})? --dport ${_port} -j ACCEPT$" <<< "${_listing}") || [ "$?" -eq 1 ] || return 1
            if [ "${_matches}" -le 1 ]; then printf '%s' "${_matches}"; else printf ambiguous; fi ;;
        *) return 1 ;;
    esac
}

_fw_nft_remove_empty() {
    local _object="$1" _listing
    if [ "${_object}" = chain ]; then
        _listing=$(nft -nn list chain inet xray2go input 2>/dev/null) || return 1
        awk 'NF { n++ }
            /^[[:space:]]*chain input[[:space:]]*\{[[:space:]]*$/ { chain=1 }
            $0 ~ /^[[:space:]]*type filter hook input priority (filter|0); policy accept;[[:space:]]*$/ { hook=1 }
            END { exit !(n==5 && chain && hook) }
        ' <<< "${_listing}" || return 1
        nft delete chain inet xray2go input 2>/dev/null
    else
        _listing=$(nft -nn list table inet xray2go 2>/dev/null) || return 1
        awk 'NF { n++ } END { exit !(n==2) }' <<< "${_listing}" || return 1
        nft delete table inet xray2go 2>/dev/null
    fi
}

_fw_change_backend() {
    local _backend="$1" _layer="$2" _port="$3" _proto="$4" _before="$5" _target="$6"
    local _rule="${_port}/${_proto}" _operation _handle _range
    local -a _flags=()
    case "${_backend}:${_layer}:${_target}" in
        nft:table:present) nft add table inet xray2go 2>/dev/null ;;
        nft:chain:present)
            nft add chain inet xray2go input '{ type filter hook input priority 0; policy accept; }' 2>/dev/null ;;
        nft:table:0|nft:chain:0) _fw_nft_remove_empty "${_layer}" ;;
        nft:rule:0)
            _handle=${_before#handle:}
            [[ "${_handle}" =~ ^[0-9]+$ ]] || return 1
            nft delete rule inet xray2go input handle "${_handle}" 2>/dev/null ;;
        nft:rule:*) nft add rule inet xray2go input "${_proto}" dport "${_port}" accept 2>/dev/null ;;
        ufw:*:0) LC_ALL=C ufw --force delete allow "${_rule}" >/dev/null 2>&1 ;;
        ufw:*:v4|ufw:*:v6)
            if [ "${_target}" = v4 ]; then _range=0.0.0.0/0; else _range=::/0; fi
            LC_ALL=C ufw allow proto "${_proto}" from "${_range}" to "${_range}" port "${_port}" >/dev/null 2>&1 ;;
        ufw:*) LC_ALL=C ufw allow "${_rule}" >/dev/null 2>&1 ;;
        firewalld:*)
            [ "${_layer}" != permanent ] || _flags+=(--permanent)
            if [ "${_target}" = 0 ]; then _operation=remove; else _operation=add; fi
            firewall-cmd "${_flags[@]}" "--${_operation}-port=${_rule}" >/dev/null 2>&1 ;;
        iptables:*|ip6tables6:*)
            if [ "${_target}" = 0 ]; then _operation=-D; else _operation=-I; fi
            "${_backend%6}" "${_operation}" INPUT -p "${_proto}" --dport "${_port}" -j ACCEPT 2>/dev/null ;;
        *) return 1 ;;
    esac
}

_fw_state_matches() {
    case "$2" in
        present) [[ $1 != 0 && $1 != ambiguous && $1 != blocked && $1 != external ]] ;;
        *) [ "$1" = "$2" ] ;;
    esac
}

_fw_apply_step() {
    local _backend="$1" _layer="$2" _port="$3" _proto="$4" _before="$5" _target="$6"
    local _entry _state _step
    _fw_state_matches "${_before}" "${_target}" && return 0
    [ "${_before}" != ambiguous ] || return 1
    _state=$(_fw_rule_state "${_backend}" "${_layer}" "${_port}" "${_proto}") || return 1
    [ "${_state}" = "${_before}" ] || return 1
    _step=$((_FW_SEQUENCE + 1))
    _entry="${_FW_SCOPE_DIR}/firewall.${_step}"
    if ! printf '%s %s %s %s %s %s\n' "$@" > "${_entry}.before"; then
        _FW_RECORD_FAILED=1
        return 1
    fi
    _FW_SEQUENCE=${_step}
    _fw_change_backend "$@" || return 1
    if ! _state=$(_fw_rule_state "${_backend}" "${_layer}" "${_port}" "${_proto}") ||
       ! _fw_state_matches "${_state}" "${_target}" ||
       ! printf '%s\n' "${_state}" > "${_entry}.after"; then
        _FW_RECORD_FAILED=1
        return 1
    fi
}

_fw_ledger_snapshot_state() {
    local _snapshot="$1" _marker="$1.state" _expected _digest
    _expected="${_FW_LEDGER_STATE[${_snapshot##*/}]-}"
    [ -d "${_snapshot%/*}" ] && [ ! -L "${_snapshot%/*}" ] || return 1
    [ -f "${_marker}" ] && [ ! -L "${_marker}" ] || return 1
    [ -n "${_expected}" ] && cmp -s -- "${_marker}" <(printf '%s\n' "${_expected}") || return 1
    if [ "${_expected}" = absent ]; then
        [ ! -e "${_snapshot}" ] && [ ! -L "${_snapshot}" ] || return 1
        printf 'absent\n'
    else
        [ -f "${_snapshot}" ] && [ ! -L "${_snapshot}" ] || return 1
        _digest=$(sha256sum < "${_snapshot}") || return 1
        _digest=${_digest%% *}
        [ "present ${_digest}" = "${_expected}" ] || return 1
        printf '%s\n' "${_digest}"
    fi
}

_fw_restore_removed_rule_record() {
    local _rule="$1:$2/$3" _snapshot="${_FW_SCOPE_DIR}/firewall-ledgers/${_FW_RULES_FILE##*/}" _state
    _state=$(_fw_ledger_snapshot_state "${_snapshot}") || return 1
    [ "${_state}" != absent ] && grep -Fxq -- "${_rule}" "${_snapshot}" || return 1
    _fw_mark_rule "$@"
}

_fw_undo_step() {
    local _entry="$1" _backend _layer _port _proto _before _target _state _after
    read -r _backend _layer _port _proto _before _target < "${_entry}.before" || return 1
    # Restore ownership before recreating a formerly managed rule.
    if [ "${_target}" = 0 ]; then
        _fw_restore_removed_rule_record "${_backend}" "${_port}" "${_proto}" || return 1
    fi
    _state=$(_fw_rule_state "${_backend}" "${_layer}" "${_port}" "${_proto}") || return 1
    _fw_state_matches "${_state}" "${_before}" && return 0
    if [ -f "${_entry}.after" ] && [ -s "${_entry}.after" ]; then
        _after=$(<"${_entry}.after")
        _fw_state_matches "${_state}" "${_after}" || return 1
    elif [[ ${_backend}:${_before} == nft:0 ]]; then
        # A matching nft object may have been created by a concurrent writer.
        return 1
    elif ! _fw_state_matches "${_state}" "${_target}"; then
        # UFW may have removed just one address family before returning failure.
        [[ ${_backend}:${_before}:${_state}:${_target} == ufw:dual:v[46]:0 ]] || return 1
    fi
    _fw_change_backend "${_backend}" "${_layer}" "${_port}" "${_proto}" "${_state}" "${_before}" || return 1
    _state=$(_fw_rule_state "${_backend}" "${_layer}" "${_port}" "${_proto}") || return 1
    if [[ ${_before} == handle:* ]]; then
        [[ ${_state} == handle:* ]]
    else
        _fw_state_matches "${_state}" "${_before}"
    fi
}

_fw_scope_begin() {
    local _dir="$1" _file _snapshot _digest _state
    shift
    mkdir "${_dir}/firewall-ledgers" || return 1
    _FW_LEDGER_STATE=()
    for _file in "${_FW_RULES_FILE}" "$@"; do
        _snapshot="${_dir}/firewall-ledgers/${_file##*/}"
        if [ -e "${_file}" ] || [ -L "${_file}" ]; then
            [ -f "${_file}" ] && [ ! -L "${_file}" ] || return 1
            _digest=$(sha256sum < "${_file}") || return 1
            cp -a -- "${_file}" "${_snapshot}" || return 1
            _state="present ${_digest%% *}"
        else
            _state=absent
        fi
        _FW_LEDGER_STATE["${_file##*/}"]="${_state}"
        printf '%s\n' "${_state}" > "${_snapshot}.state" || return 1
        _fw_ledger_snapshot_state "${_snapshot}" >/dev/null || return 1
    done
    _FW_SCOPE_DIR="${_dir}"
    _FW_SEQUENCE=0
    _FW_RECORD_FAILED=0
}

_fw_keep_snapshot() {
    [ "${_FW_RECORD_FAILED}" -eq 1 ] || return 1
    log_error "防火墙变更记录失败，事务快照保留于：${_FW_SCOPE_DIR}"
    return 0
}

_fw_finish_standalone() {
    local _dir="${_FW_SCOPE_DIR}" _keep=0
    [ -n "${_dir}" ] || return 0
    if [ "$1" -ne 0 ] && ! _fw_restore_managed_snapshot; then
        log_error "防火墙回滚未完全成功，快照保留于：${_dir}"
        _keep=1
    elif _fw_keep_snapshot; then
        _keep=1
    fi
    _FW_SCOPE_DIR=""
    if [ "${_keep}" -eq 0 ] && ! rm -rf -- "${_dir}"; then
        log_warn "防火墙快照清理失败：${_dir}"
    fi
}

# Uninstall holds its own lock. Keep each successful removal on retry.
_fw_run() {
    if [ -n "${_FW_SCOPE_DIR}" ]; then "$@"; return $?; fi
    local _FW_SCOPE_DIR="" _FW_SEQUENCE=0 _FW_RECORD_FAILED=0
    local -A _FW_LEDGER_STATE=()
    local _dir _rc=0 _traps
    mkdir -p "${WORK_DIR}" || return 1
    _dir=$(mktemp -d "${WORK_DIR}/.txn_XXXXXX") || return 1
    if ! _fw_scope_begin "${_dir}"; then
        log_error "创建防火墙快照失败，快照保留于：${_dir}"
        return 1
    fi
    _traps=$(trap -p INT TERM)
    trap 'trap "" INT TERM; _fw_finish_standalone 130; _trap_int' INT TERM
    "$@" || _rc=$?
    _fw_finish_standalone "${_rc}"
    trap - INT TERM
    eval "${_traps}"
    return "${_rc}"
}

_fw_open_port_backend() { _fw_run _fw_open_port_inner "$@"; }

_fw_open_port_inner() {
    local _backend="$1" _port="$2" _proto="${3:-tcp}" _state _permanent
    if [ "${_backend}" = firewalld ]; then
        _permanent=$(_fw_rule_state firewalld permanent "${_port}" "${_proto}") || return 1
        _state=$(_fw_rule_state firewalld runtime "${_port}" "${_proto}") || return 1
        if ! _fw_read_managed_rules | grep -Fxq "firewalld:${_port}/${_proto}" &&
           { [ "${_permanent}" = 1 ] || [ "${_state}" = 1 ]; }; then
            log_info "防火墙端口已存在（未纳入托管）: ${_port}/${_proto} (${_backend})"
            return 0
        fi
        _fw_apply_step firewalld permanent "${_port}" "${_proto}" "${_permanent}" present || return 1
        _fw_apply_step firewalld runtime "${_port}" "${_proto}" "${_state}" present || return 1
    else
        _state=$(_fw_rule_state "${_backend}" rule "${_port}" "${_proto}") || return 1
        if [ "${_state}" = blocked ]; then
            log_warn "UFW 已有拒绝或限流规则：${_port}/${_proto}"
            return 1
        fi
        if [ "${_state}" != 0 ]; then
            log_info "防火墙端口已存在（未纳入托管）: ${_port}/${_proto} (${_backend})"
            return 0
        fi
        if [ "${_backend}" = nft ]; then
            local _layer _exists
            for _layer in table chain; do
                _exists=$(_fw_rule_state nft "${_layer}" 0 tcp) || return 1
                _fw_apply_step nft "${_layer}" 0 tcp "${_exists}" present || return 1
            done
        fi
        _fw_apply_step "${_backend}" rule "${_port}" "${_proto}" "${_state}" present || return 1
    fi
    if ! _fw_mark_rule "${_backend}" "${_port}" "${_proto}"; then
        _FW_RECORD_FAILED=1
        return 1
    fi
    log_ok "防火墙已开放: ${_port}/${_proto} (${_backend})"
}

_fw_open_port() {
    local _port="$1" _proto="${2:-tcp}" _backend
    _backend=$(_fw_select_backend)
    [ "${_backend}" != "none" ] || { log_info "未检测到可用防火墙后端，跳过: ${_port}/${_proto}"; return 0; }
    if ! _fw_open_port_backend "${_backend}" "${_port}" "${_proto}"; then
        log_warn "防火墙开放失败: ${_port}/${_proto} (${_backend})"
        return 1
    fi
}

_fw_close_port() {
    local _port="$1" _proto="$2" _backend="$3"
    if ! _fw_run _fw_close_port_inner "${_port}" "${_proto}" "${_backend}"; then
        log_warn "防火墙规则待清理: ${_port}/${_proto} (${_backend})"
        return 1
    fi
    log_info "防火墙托管规则已清理: ${_port}/${_proto} (${_backend})"
}

_fw_close_port_inner() {
    local _port="$1" _proto="$2" _backend="$3" _permanent _state
    if [ "${_backend}" = firewalld ]; then
        _permanent=$(_fw_rule_state firewalld permanent "${_port}" "${_proto}") || return 1
        _state=$(_fw_rule_state firewalld runtime "${_port}" "${_proto}") || return 1
        _fw_apply_step firewalld permanent "${_port}" "${_proto}" "${_permanent}" 0 || return 1
        _fw_apply_step firewalld runtime "${_port}" "${_proto}" "${_state}" 0 || return 1
    else
        _state=$(_fw_rule_state "${_backend}" rule "${_port}" "${_proto}") || return 1
        if [[ ${_state} != blocked && ${_state} != external ]]; then
            _fw_apply_step "${_backend}" rule "${_port}" "${_proto}" "${_state}" 0 || return 1
        fi
    fi
    if ! _fw_unmark_rule "${_backend}" "${_port}" "${_proto}"; then
        _FW_RECORD_FAILED=1
        return 1
    fi
}

fw_reconcile() {
    is_standalone && return 0
    log_step "同步防火墙规则..."
    mkdir -p "${WORK_DIR}"
    local _expected_rules _expected_ports _rule _rp _rb _rproto _want _failed=0
    _expected_rules=$(fw_desired_rules) || return 1
    _expected_ports=$(printf '%s\n' "${_expected_rules}" | cut -d/ -f1 | grep -E '^[0-9]+$' | sort -un || true)

    for _rule in $(_fw_read_managed_rules); do
        _rb=${_rule%%:*}
        _rp=${_rule#*:}; _rproto=${_rp#*/}; _rp=${_rp%/*}
        _want="${_rp}/${_rproto}"
        printf '%s\n' "${_expected_rules}" | grep -qx "${_want}" || \
            _fw_close_port "${_rp}" "${_rproto}" "${_rb}" || _failed=1
    done

    while IFS= read -r _rule; do
        [ -n "${_rule:-}" ] || continue
        _rp=${_rule%/*}; _rproto=${_rule#*/}
        _fw_open_port "${_rp}" "${_rproto}" || _failed=1
    done <<EOF
${_expected_rules}
EOF

    if [ "${_failed}" -eq 0 ]; then
        if [ -n "${_expected_ports:-}" ]; then
            printf '%s\n' "${_expected_ports}" > "${_FW_PORTS_FILE}" 2>/dev/null || _failed=1
        else
            rm -f "${_FW_PORTS_FILE}" 2>/dev/null || _failed=1
        fi
        [ "${_failed}" -eq 0 ] || _FW_RECORD_FAILED=1
    fi
    [ "${_failed}" -eq 0 ] || { log_error "部分防火墙规则同步失败"; return 1; }
}

_fw_restore_ledger() {
    local _file="$1" _snapshot="${_FW_SCOPE_DIR}/firewall-ledgers/${1##*/}" _state _staged _digest
    _state=$(_fw_ledger_snapshot_state "${_snapshot}") || return 1
    if [ "${_state}" = absent ]; then
        rm -f -- "${_file}"
        return $?
    fi
    # Stage the verified copy so a failed copy leaves the current ledger intact.
    _staged=$(mktemp "${_snapshot}.restore_XXXXXX") || return 1
    cp -a -- "${_snapshot}" "${_staged}" || return 1
    [ -f "${_staged}" ] && [ ! -L "${_staged}" ] || return 1
    _digest=$(sha256sum < "${_staged}") || return 1
    [ "${_digest%% *}" = "${_state}" ] || return 1
    mv -fT -- "${_staged}" "${_file}"
}

_fw_restore_managed_snapshot() {
    is_standalone && return 0
    local _step _entry _failed=0 _file
    for ((_step=_FW_SEQUENCE; _step>0; _step--)); do
        _entry="${_FW_SCOPE_DIR}/firewall.${_step}"
        if ! _fw_undo_step "${_entry}"; then
            log_warn "无法恢复防火墙变更：${_entry}.before"
            _failed=1
        fi
    done
    # Keep current ownership evidence if any live change could not be undone.
    if [ "${_failed}" -eq 0 ] && ! _fw_restore_ledger "${_FW_RULES_FILE}"; then
        log_warn "无法恢复防火墙账本：${_FW_RULES_FILE}"
        _failed=1
    fi
    for _file; do
        if ! _fw_restore_ledger "${_file}"; then
            log_warn "无法恢复防火墙账本：${_file}"
            _failed=1
        fi
    done
    [ "${_failed}" -eq 0 ]
}

fw_force_cleanup() {
    is_standalone && return 0
    log_step "清理 xray2go 托管防火墙规则..."
    local _rules _rule _rp _rb _rproto _failed=0
    _rules=$(_fw_read_managed_rules strict) || return 1
    if [ -s "${_FW_PORTS_FILE}" ] && [ -z "${_rules}" ]; then
        log_warn "旧端口记录无法确认规则归属，已保留对应的防火墙规则"
    fi
    while IFS= read -r _rule; do
        [ -n "${_rule}" ] || continue
        _rb=${_rule%%:*}
        _rp=${_rule#*:}; _rproto=${_rp#*/}; _rp=${_rp%/*}
        _fw_close_port "${_rp}" "${_rproto}" "${_rb}" || _failed=1
    done <<< "${_rules}"
    [ "${_failed}" -eq 0 ] || return 1
    rm -f "${_FW_PORTS_FILE}" "${_FW_RULES_FILE}" || return 1
    log_ok "防火墙规则清理完成"
}

# ==============================================================================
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
# Service adapter
# ==============================================================================
_G_SYSD_DIRTY=0

svc_exec() {
    if is_standalone; then _standalone_service "$@"; return $?; fi
    local _act="$1" _name="$2" _rc=0
    # 测试根没有 init 时模拟停止。显式注入的查询错误仍由状态分类器处理。
    if [[ $_act == status && ${X2G_TEST_MODE:-0} == 1 && -n ${_X2G_ROOT:-} &&
          ${X2G_TEST_SERVICES_INACTIVE:-0} == 1 && -z ${_G_INIT_SYS:-} ]]; then
        return 1
    fi
    if is_systemd; then
        case "${_act}" in
            enable)  systemctl enable  "${_name}" >/dev/null 2>&1; _rc=$? ;;
            disable) systemctl disable "${_name}" >/dev/null 2>&1; _rc=$? ;;
            enable-runtime) systemctl enable --runtime "${_name}" >/dev/null 2>&1; _rc=$? ;;
            disable-runtime) systemctl disable --runtime "${_name}" >/dev/null 2>&1; _rc=$? ;;
            status)  systemctl is-active --quiet "${_name}" 2>/dev/null; _rc=$? ;;
            *)       systemctl "${_act}" "${_name}" >/dev/null 2>&1; _rc=$? ;;
        esac
    else
        case "${_act}" in
            enable)  rc-update add "${_name}" default >/dev/null 2>&1; _rc=$? ;;
            disable) rc-update del "${_name}" default >/dev/null 2>&1; _rc=$? ;;
            enable-runtime|disable-runtime) return 2 ;;
            status)  rc-service "${_name}" status >/dev/null 2>&1; _rc=$? ;;
            *)       rc-service "${_name}" "${_act}" >/dev/null 2>&1; _rc=$? ;;
        esac
    fi
    return "${_rc}"
}

# is-active 退出码 3 包含停止、失败、过渡和不存在的单元。
_svc_systemd_inactive_state() {
    local _active _try
    _svc_systemd_unit_presence "$1" || return $?
    for _try in 1 2 3; do
        _active=$(systemctl show --property=ActiveState --value "$1.service" 2>/dev/null) || return 2
        case $_active in
            active) return 0 ;;
            inactive) return 1 ;;
            failed) return 4 ;;
            activating|deactivating|reloading) [ "$_try" = 3 ] || sleep 0.2 ;;
            *) return 2 ;;
        esac
    done
    return 2
}

# 0 active, 1 stopped, 2 unknown, 3 absent, 4 failed.
_svc_runtime_state() {
    local _name="$1" _rc=0
    svc_exec status "${_name}" >/dev/null 2>&1 || _rc=$?
    case "${_rc}" in
        0) return 0 ;;
        3) if is_systemd; then _svc_systemd_inactive_state "$_name"; return $?; fi
           return 1 ;;
    esac
    if is_systemd; then
        [ "${_rc}" -eq 4 ] && return 3
    elif is_openrc; then
        if [ "${_rc}" -eq 1 ] &&
            [ ! -e "${_SVC_OPENRC_DIR}/${_name}" ] && [ ! -L "${_SVC_OPENRC_DIR}/${_name}" ]; then
            return 3
        fi
    elif is_standalone && [ "$_rc" = 1 ] && [ ! -e "$CONFIG_FILE" ]; then
        return 3
    elif [ "${_rc}" -eq 1 ]; then
        return 1
    fi
    return 2
}

# systemd is-active exit 3 may mean an absent unit. LoadState does not prove inactivity.
# 0 recognized unit, 2 unknown, 3 absent.
_svc_systemd_unit_presence() {
    local _name="$1" _load
    _load=$(systemctl show --property=LoadState --value "${_name}.service" 2>/dev/null) || return 2
    case "${_load}" in
        loaded|masked|merged) return 0 ;;
        not-found) return 3 ;;
        *) return 2 ;;
    esac
}

svc_status() {
    local _status=0
    _svc_runtime_state "$1" || _status=$?
    case "${_status}" in
        3) return 1 ;;
        *) return "${_status}" ;;
    esac
}

# Exact supported enablement scope; unsupported/ambiguous states fail closed.
svc_enabled_state() {
    if is_standalone; then printf disabled; return 0; fi
    local _name="$1" _raw _rc=0
    if is_systemd; then
        _raw=$(systemctl is-enabled "${_name}" 2>/dev/null) || _rc=$?
        case "${_raw}:${_rc}" in
            enabled:0|enabled-runtime:0) printf '%s' "${_raw}" ;;
            disabled:1|not-found:1|not-found:4) printf disabled ;;
            :1|:4)
                # Some systemd versions report missing units only on stderr.
                _raw=$(systemctl show -p LoadState --value "${_name}" 2>/dev/null) || return 2
                [ "${_raw}" = not-found ] || return 2
                printf disabled ;;
            *) return 2 ;;
        esac
    elif is_openrc; then
        _raw=$(rc-update show default 2>/dev/null) || return 2
        if awk -v n="${_name}" '$1 == n { found=1 } END { exit(found ? 0 : 1) }' <<< "${_raw}"; then
            printf enabled
        else
            printf disabled
        fi
    else
        return 2
    fi
}

# Boolean compatibility API: 0 enabled, 1 disabled, 2 unknown/unsupported.
svc_enabled_status() { svc_is_enabled "$1"; }

svc_is_enabled() {
    local _state
    _state=$(svc_enabled_state "$1") || return 2
    case "${_state}" in
        enabled|enabled-runtime) return 0 ;;
        disabled) return 1 ;;
        *) return 2 ;;
    esac
}

svc_reload_daemon() {
    is_systemd && [ "${_G_SYSD_DIRTY}" -eq 1 ] || return 0
    systemctl daemon-reload >/dev/null 2>&1 || { log_error "刷新 systemd 服务单元失败"; return 1; }
    _G_SYSD_DIRTY=0
}

# 服务状态变更互斥锁：start/stop/restart/enable/disable 统一通过此接口
# 只读状态查询不加锁，避免死锁
_SVC_LOCK_FILE="${WORK_DIR}/.svc_lock"
svc_exec_mut() {
    # 用法同 svc_exec，但对 mutating 操作加独立锁
    [ "$1" != status ] || { svc_exec "$@"; return $?; }
    if [[ $2 == "$_SVC_TUNNEL" && ( $1 == start || $1 == restart ) ]] && _argo_temporary; then
        _svc_with_lock _argo_quick_start "$@"
    else
        _svc_with_lock svc_exec "$@"
    fi
}

_svc_with_lock() {
    command -v flock >/dev/null 2>&1 || { log_error '缺少 flock，拒绝变更服务'; return 1; }
    mkdir -p "$WORK_DIR" || return 1
    ( flock -x 9 || { log_error '获取 svc 锁失败'; exit 1; }
      "$@"
    ) 9>"$_SVC_LOCK_FILE"
}

_svc_openrc_confirm_stopped() {
    local _name="$1" _may_have_started="$2" _status=0
    _svc_runtime_state "${_name}" || _status=$?
    case "${_status}" in
        1) return 0 ;;
        3) [ -z "${_may_have_started}" ]; return $? ;;
    esac
    svc_exec_mut stop "${_name}" >/dev/null 2>&1 || true
    _status=0
    _svc_runtime_state "${_name}" || _status=$?
    [ "${_status}" -eq 1 ]
}

_svc_write_file() {
    local _dest="$1" _content="$2"
    local _cur; _cur=$(cat "${_dest}" 2>/dev/null || printf '')
    if [ "${_cur}" != "${_content}" ]; then
        atomic_write "${_dest}" "${_content}" || return 1
        is_systemd && _G_SYSD_DIRTY=1
    fi
    return 0
}

# ── 配置重载策略 ──────────────────────────────────────────────────────────────
# 遵循保守、可验证的服务管理路径：不依赖未确认的信号重载契约，统一通过 init 系统 restart。
svc_reload_xray() {
    [ -f "${CONFIG_FILE}" ] || { log_error "配置文件不存在"; return 1; }

    local _new_hash
    _new_hash=$(sha256sum "${CONFIG_FILE}" 2>/dev/null | awk '{print $1}') || \
        _new_hash=$(md5sum  "${CONFIG_FILE}" 2>/dev/null | awk '{print $1}') || \
        _new_hash="unknown"

    local _old_hash=""
    [ -f "${_CONFIG_HASH_FILE}" ] && _old_hash=$(cat "${_CONFIG_HASH_FILE}" 2>/dev/null || true)

    if [ "${1:-}" != force ] && [ "${_new_hash}" = "${_old_hash}" ] && [ "${_new_hash}" != "unknown" ]; then
        log_info "config.json 未变化，跳过 restart"
        return 0
    fi

    log_step "重启 xray2go 以加载新配置..."
    # 兼容旧版本/异常中断造成的 systemd active(not-found) 状态：
    # 进程仍在运行，但 unit 文件不存在时，systemctl restart 会直接失败。
    # 因此每次重载配置前都先确保托管服务单元存在并刷新 daemon。
    svc_apply_xray || { log_error "xray2go 服务单元写入失败"; return 1; }
    svc_reload_daemon || return 1
    if [ "${_TXN_ACTIVE}" -eq 1 ]; then
        _TXN_XRAY_RESTART_ATTEMPTED=1
    fi
    svc_exec_mut restart "${_SVC_XRAY}" || { log_error "xray restart 失败"; return 1; }
    svc_verify_health "${_SVC_XRAY}" 6 || { log_error "xray 重载后未确认运行，未更新配置哈希"; return 1; }
    printf '%s' "${_new_hash}" > "${_CONFIG_HASH_FILE}" 2>/dev/null || return 1
    log_ok "xray 已重启并加载新配置"
}

# Accept only the link to the ordinary managed fragment path. The caller
# independently checks whether the fragment is supposed to exist.
_svc_systemd_wants_ours() {
    local _path="$1" _unit="$2" _target _parent
    _target=$(readlink -- "${_path}" && printf '.') || return 1
    _target=${_target%$'\n.'}
    case "${_target}" in
        "${_X2G_ROOT}"/*) ;;  # An absolute path already rooted in the sandbox (or production /).
        /*) _target="${_X2G_ROOT}${_target}" ;;
        *) _target="${_path%/*}/${_target}" ;;
    esac
    [ "${_target##*/}" = "${_unit}" ] || return 1
    _parent=$(cd -P -- "${_target%/*}" 2>/dev/null && pwd -P) || return 1
    [ "${_parent}" = "${_SVC_SYSTEMD_DIR}" ]
}

_svc_systemd_enablement_snapshot() {
    local _name="$1" _expected="${2:-}" _bits='' _unit="$1.service" _fragment _presence=absent
    local _base _path _dir _evidence _aggregate _predicted=disabled
    case "${_name}" in "${_SVC_XRAY}"|"${_SVC_TUNNEL}"|"$_SVC_WEB") ;; *) return 1 ;; esac
    for _base in "${_X2G_ROOT}/etc" "${_X2G_ROOT}/run"; do
        for _dir in "${_base}" "${_base}/systemd" "${_base}/systemd/system" "${_base}/systemd/system/multi-user.target.wants"; do
            [ ! -L "${_dir}" ] || return 1
            if [ -e "${_dir}" ]; then
                [ -d "${_dir}" ] && [ -r "${_dir}" ] && [ -x "${_dir}" ] || return 1
            fi
        done
    done
    _fragment="${_SVC_SYSTEMD_DIR}/${_unit}"
    [ ! -L "${_fragment}" ] || return 1
    if [ -e "${_fragment}" ]; then
        [ -f "${_fragment}" ] || return 1
        _presence=present
    fi
    for _base in "${_SVC_SYSTEMD_DIR}" "${_SVC_SYSTEMD_RUNTIME_DIR}"; do
        _path="${_base}/multi-user.target.wants/${_unit}"
        if [ -L "${_path}" ]; then
            _svc_systemd_wants_ours "${_path}" "${_unit}" || return 1
            _bits+=1
        else
            [ ! -e "${_path}" ] || return 1
            _bits+=0
        fi
        [ -d "${_base}" ] || continue
        # Check contrary evidence in the two scope trees, not the full systemd
        # load path. In particular enabled can hide extra target links, and
        # not-found does not rule out dangling ones.
        for _dir in "${_base}"/*.wants "${_base}"/*.requires "${_base}"/*.upholds; do
            [ "${_dir}" != "${_base}/multi-user.target.wants" ] || continue
            [ ! -e "${_dir}/${_unit}" ] && [ ! -L "${_dir}/${_unit}" ] || return 1
        done
        _evidence=$(find "${_base}" -mindepth 1 -maxdepth 2 -type l ! -path "${_path}" \
            \( -lname "${_unit}" -o -lname "*/${_unit}" \) -print -quit) || return 1
        [ -z "${_evidence}" ] || return 1
    done
    _path="${_SVC_SYSTEMD_RUNTIME_DIR}/${_unit}"
    [ ! -e "${_path}" ] && [ ! -L "${_path}" ] || return 1
    if [ "${_presence}" = present ]; then
        case "${_bits}" in 1?) _predicted=enabled ;; 01) _predicted=enabled-runtime ;; esac
    else
        # Only rollback to a previously link-free absent unit may see our own
        # dangling links after file restoration. Never accept them at begin.
        [ "${_bits}" = 00 ] || [ "${_expected}" = 00:absent ] || return 1
    fi
    _aggregate=$(svc_enabled_state "${_name}") || return 1
    [ "${_aggregate}" = "${_predicted}" ] || return 1
    printf '%s:%s' "${_bits}" "${_presence}"
}

_svc_systemd_set_wants() {
    local _base="$1" _name="$2" _bit="$3" _dir="$1/multi-user.target.wants" _unit="$2.service"
    # Only mutate the exact template link: disable could sweep other links
    # (even when it exits nonzero for an absent unit).
    if [ "${_bit}" = 1 ]; then
        mkdir -p -- "${_dir}" && ln -sT -- "/etc/systemd/system/${_unit}" "${_dir}/${_unit}"
    else
        _svc_systemd_wants_ours "${_dir}/${_unit}" "${_unit}" && rm -- "${_dir}/${_unit}"
    fi
}

_svc_systemd_apply_enablement() {
    local _name="$1" _wanted="$2" _now _idx _base _changed=0
    case "${_wanted}" in [01][01]:present|00:absent) ;; *) return 1 ;; esac
    _now=$(_svc_systemd_enablement_snapshot "${_name}" "${_wanted}") || return 1
    [ "${_now#*:}" = "${_wanted#*:}" ] || return 1
    _idx=0
    for _base in "${_SVC_SYSTEMD_DIR}" "${_SVC_SYSTEMD_RUNTIME_DIR}"; do
        if [ "${_now:_idx:1}" != "${_wanted:_idx:1}" ]; then
            _svc_systemd_set_wants "${_base}" "${_name}" "${_wanted:_idx:1}" || return 1
            _changed=1
        fi
        _idx=$((_idx + 1))
    done
    if [ "${_changed}" -eq 1 ]; then
        _G_SYSD_DIRTY=1
        svc_reload_daemon || return 1
    fi
    [ "$(_svc_systemd_enablement_snapshot "${_name}")" = "${_wanted}" ]
}

_svc_stop_and_disable() {
    local _service="$1" _status
    _status=0
    svc_status "${_service}" || _status=$?
    if [ "${_status}" -eq 2 ]; then
        log_error "${_service} 状态查询失败，拒绝卸载"
        return 1
    fi
    svc_exec_mut stop "${_service}" 2>/dev/null || true
    if is_systemd; then
        local _presence=absent
        [ ! -e "$_SVC_SYSTEMD_DIR/$_service.service" ] || _presence=present
        _svc_with_lock _svc_systemd_apply_enablement "$_service" "00:$_presence" || {
            log_error "$_service 无法确认或清理 systemd 启用链接"
            return 1
        }
    else
        svc_exec_mut disable "${_service}" 2>/dev/null || true
    fi
    _status=0
    svc_status "${_service}" || _status=$?
    [ "${_status}" -eq 1 ] || { log_error "${_service} 停止状态无法确认"; return 1; }
    _status=0
    svc_enabled_status "${_service}" || _status=$?
    [ "${_status}" -eq 1 ] || { log_error "${_service} 开机状态无法确认已禁用"; return 1; }
}

_svc_remove_units() {
    is_standalone && return 0
    local _name _dir _suffix=
    if is_systemd; then
        _dir="${_SVC_SYSTEMD_DIR}"
        _suffix=.service
    else
        _dir="${_SVC_OPENRC_DIR}"
    fi
    for _name in "$@"; do
        rm -f -- "${_dir}/${_name}${_suffix}" || return 1
    done
    if [ "${_suffix}" = .service ]; then
        _G_SYSD_DIRTY=1
        svc_reload_daemon || return 1
    fi
}

# Standalone services and temporary tunnels
# ==============================================================================
# PID、启动时刻和可执行文件 inode 必须一起匹配；升级时路径上的程序可能已被替换。
_standalone_identity() {
    local _line _exe _arg
    IFS= read -r _line < "/proc/$1/stat" || return 2
    IFS= read -r -d '' _arg < "/proc/$1/cmdline" || return 2
    [ "$_arg" = "$_bin" ] || return 2
    if ! _exe=$(stat -Lc '%d:%i' "/proc/$1/exe" 2>/dev/null); then
        # PRoot 跨会话时 exe 链接可能已失效。用首个文件执行映射还原 Linux dev_t。
        local _major _minor _ino
        read -r _major _minor _ino < <(awk '$2 ~ /x/ && $5 != 0 {sub(/:/," ",$4); print $4,$5; exit}' "/proc/$1/maps") || return 2
        [[ $_major =~ ^[0-9a-f]+$ && $_minor =~ ^[0-9a-f]+$ && $_ino =~ ^[0-9]+$ ]] || return 2
        _major=$((16#$_major)); _minor=$((16#$_minor))
        _exe="$(( (_minor & 255) | ((_major & 4095) << 8) | ((_minor & ~255) << 12) | ((_major & ~4095) << 32) )):$_ino"
    fi
    set -- ${_line##*) }
    [ "$#" -ge 20 ] || return 2
    printf '%s %s' "${20}" "$_exe"
}

_standalone_boot_id() {
    local _id _file="$_PROC_ROOT/sys/kernel/random/boot_id"
    [ -r "$_file" ] && read -r _id < "$_file" &&
        [[ $_id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || return 1
    printf '%s' "$_id"
}

_standalone_status() {
    local _stamp _actual _start _exe _boot _current
    [ ! -L "$_file" ] || return 2
    [ -e "$_file" ] || return 1
    [ -f "$_file" ] && [ "$(stat -c %u:%h "$_file")" = "$EUID:1" ] &&
        read -r _pid _start _exe _boot < "$_file" && [[ $_pid =~ ^[1-9][0-9]*$ ]] && [ "$_pid" -gt 1 ] &&
        [[ $_start =~ ^[0-9]+$ && $_exe =~ ^[0-9]+:[0-9]+$ ]] || return 2
    if [ -n "$_boot" ]; then
        [[ $_boot =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] && _current=$(_standalone_boot_id) || return 2
        [ "$_boot" = "$_current" ] || return 1
    fi
    _stamp="$_start $_exe"
    [ -d "/proc/$_pid" ] || return 1
    if grep -q '^State:.*Z' "/proc/$_pid/status" 2>/dev/null; then return 1; fi
    _actual=$(_standalone_identity "$_pid" 2>/dev/null) && [ "$_actual" = "$_stamp" ] || return 2
}

_argo_temporary() { jq -es 'length==1 and .[0].argo.mode=="temporary"' <<< "$_G_STATE" >/dev/null 2>&1; }

_argo_quick_log_safe() {
    local _log="$WORK_DIR/quick.log"
    [ ! -L "$_log" ] && { [ ! -e "$_log" ] ||
        { [ -f "$_log" ] && [ "$(stat -c '%u:%h' "$_log")" = "$EUID:1" ]; }; }
}

_argo_domain() {
    if ! _argo_temporary; then st_get '.argo.domain'; return; fi
    local _log="$WORK_DIR/quick.log" _host
    svc_status "$_SVC_TUNNEL" && [ -f "$_log" ] && _argo_quick_log_safe || return 1
    _host=$(awk '
        tolower($0) ~ /(requesting|creating) (a )?new quick tunnel/ {host=""}
        /https:\/\/[^[:space:]]*\.trycloudflare\.com/ {
            host=""
            if (match($0,/https:\/\/[a-z0-9-]+\.trycloudflare\.com\/?([[:space:]|"]|$)/)) {
                host=substr($0,RSTART+8,RLENGTH-8); sub(/\/?[[:space:]|"]?$/,"",host)
                if (host=="api.trycloudflare.com" || host ~ /^-|-\.trycloudflare/ || length(host)>63+length(".trycloudflare.com")) host=""
            }
        }
        END {print host}' "$_log") || return 1
    [ -n "$_host" ] && printf '%s' "$_host"
}

_argo_quick_args() {
    local _port
    _port=$(port_of argo) && val_port "$_port" >/dev/null || return 1
    printf 'tunnel --no-autoupdate --logfile %s/quick.log --url http://127.0.0.1:%s' "$WORK_DIR" "$_port"
}

_argo_quick_template() {
    local _template _args
    _args=$(_argo_quick_args) || return 1
    _template=$("_svc_tpl_tunnel_$1" credentials) || return 1
    _template=${_template/credentials mode/temporary mode}
    _template=${_template/"EnvironmentFile=-$_ARGO_ENV_FILE"$'\n'/}
    printf '%s\n' "${_template/"tunnel --no-autoupdate --config $WORK_DIR/tunnel.yml run"/$_args}"
}

_standalone_args() {
    if [ "$_bin" = "$XRAY_BIN" ]; then
        _args=("$_bin" run -config "$CONFIG_FILE")
    elif _argo_temporary; then
        unset TUNNEL_TOKEN
        _args=("$_bin" tunnel --no-autoupdate --logfile "$WORK_DIR/quick.log" --url "http://127.0.0.1:$(port_of argo)")
    elif [ -f "$WORK_DIR/tunnel.json" ]; then
        _args=("$_bin" tunnel --no-autoupdate --config "$WORK_DIR/tunnel.yml" run)
    else
        TUNNEL_TOKEN=$(sed -n 's/^TUNNEL_TOKEN=//p' "$_ARGO_ENV_FILE") &&
            [ -n "$TUNNEL_TOKEN" ] && val_argo_token "$TUNNEL_TOKEN" >/dev/null || return 1
        export TUNNEL_TOKEN
        _args=("$_bin" tunnel --no-autoupdate run)
    fi
}

_standalone_service() (
    local _act=$1 _file="$WORK_DIR/$2.pid" _bin _pid _rc=0 _i _stamp _inode _tmp _fd _cmd
    local -a _args
    case "$2" in
        "$_SVC_XRAY") _bin=$XRAY_BIN ;;
        "$_SVC_TUNNEL") _bin=$ARGO_BIN ;;
        *) return 2 ;;
    esac
    _standalone_status || _rc=$?
    [ "$_rc" != 2 ] || { log_error "$2 进程归属无法确认"; return 2; }
    case "$_act" in
        status) return "$_rc" ;;
        disable) return 0 ;;
        start) [ "$_rc" != 0 ] || return 0 ;;
        stop|restart)
            if [ "$_rc" = 0 ]; then
                kill -TERM "$_pid" || return 1
                for ((_i=0; _i<100; _i++)); do
                    sleep 0.1
                    _rc=0; _standalone_status || _rc=$?
                    [ "$_rc" = 0 ] || break
                done
                [ "$_rc" = 1 ] || return 1
            fi
            rm -f -- "$_file" || return 1
            [ "$_act" = restart ] || return 0 ;;
        *) return 2 ;;
    esac
    for _cmd in setsid nohup; do
        command -v "$_cmd" >/dev/null || { log_error "启动缺少 $_cmd"; return 1; }
    done
    _standalone_args || return 1
    _inode=$(stat -Lc '%d:%i' "$_bin") || return 1
    local _boot
    _boot=$(_standalone_boot_id) || _boot=""
    _tmp=$(mktemp "$_file.XXXXXX") || return 1
    # 在记录发布前延后处理中断；发布后由调用方的事务负责停止。
    local _interrupted=0
    trap '_interrupted=1' HUP INT TERM
    set +m
    (
        # 子进程不能继承部署锁、服务锁和调用方的管道。
        for _fd in /proc/self/fd/*; do
            _fd=${_fd##*/}
            if [[ $_fd =~ ^[0-9]+$ ]] && [ "$_fd" -gt 2 ]; then eval "exec $_fd>&-"; fi
        done
        cd "$WORK_DIR" || exit 1
        exec nohup setsid "${_args[@]}"
    ) </dev/null >/dev/null 2>&1 &
    _pid=$!
    for ((_i=0; _i<50; _i++)); do
        sleep 0.1
        [ "$_interrupted" = 0 ] && kill -0 "$_pid" 2>/dev/null || break
        if _stamp=$(_standalone_identity "$_pid" 2>/dev/null) && [ "${_stamp#* }" = "$_inode" ]; then
            if printf '%s %s\n' "$_pid" "$_stamp${_boot:+ $_boot}" > "$_tmp" && mv -fT "$_tmp" "$_file"; then
                [ "$_interrupted" = 0 ] && return 0
                _standalone_service stop "$2" || return 2
                return 1
            fi
            break
        fi
    done
    # 仅清理仍属于本次启动的后台任务，避免对已退出后复用的 PID 发信号。
    if jobs -pr | grep -Fxq "$_pid"; then
        kill -TERM "$_pid" 2>/dev/null || :
        for ((_i=0; _i<30; _i++)); do
            jobs -pr | grep -Fxq "$_pid" || break
            command sleep 0.1
        done
        if jobs -pr | grep -Fxq "$_pid"; then
            log_error "新进程未退出，请核对 PID $_pid"
            return 2
        fi
    fi
    rm -f -- "$_tmp"
    return 1
)

# 换用新文件，旧进程退出前的日志仍写到旧 inode。
_argo_quick_start() {
    local _log="$WORK_DIR/quick.log" _new _rc=0
    if [ "$1" = start ]; then
        svc_status "$2" || _rc=$?
        case "$_rc" in 0) return 0 ;; 1|3|4) : ;; *) return 1 ;; esac
    fi
    _argo_quick_log_safe || return 1
    _new=$(mktemp "$WORK_DIR/.quick.XXXXXX") || return 1
    mv -fT -- "$_new" "$_log" || { rm -f -- "$_new"; return 1; }
    svc_exec "$@"
}

# Managed web server binaries, templates and runtime
# ==============================================================================
_web_binary_snapshot() {
    _transaction_snapshot_file "$_WEB_PRIVATE" "${#_TXN_ARTIFACT_PATHS[@]}" || return 1
    _TXN_ARTIFACT_PATHS+=("$_WEB_PRIVATE")
}

# Debian 的安装脚本可能启用默认 80 站点。仅从已签名索引指定的包提取程序。
_web_deb_binary() (
    local _out="$1" _dir _version _sum _actual
    _dir=$(mktemp -d "$WORK_DIR/.nginx.XXXXXX") || return 1
    trap 'rm -rf -- "$_dir"' EXIT
    cd "$_dir" || return 1
    _version=$(LC_ALL=C apt-cache policy nginx | awk '$1=="Candidate:" {print $2}') || return 1
    [[ $_version =~ ^[0-9][a-zA-Z0-9.:+~-]*$ ]] || return 1
    _sum=$(apt-cache show "nginx=$_version" | awk '/^SHA256: / {print $2; exit}') || return 1
    [[ $_sum =~ ^[a-f0-9]{64}$ ]] && apt-get download "nginx=$_version" || return 1
    set -- ./*.deb
    [ "$#" = 1 ] && _actual=$(sha256sum "$1") && [ "${_actual%% *}" = "$_sum" ] || return 1
    dpkg-deb -x "$1" extracted && [ ! -L extracted/usr/sbin/nginx ] &&
        [ -f extracted/usr/sbin/nginx ] && extracted/usr/sbin/nginx -v &&
        mv -T -- extracted/usr/sbin/nginx "$_out"
)

_web_prepare_binary() {
    local _sum
    if [ -e "$_WEB_PRIVATE" ] || [ -L "$_WEB_PRIVATE" ]; then
        log_error "发现未确认归属的独立 Nginx 程序"; return 1
    fi
    if [ ! -x "$_WEB_BIN" ]; then
        if command -v apt-get >/dev/null; then
            _web_binary_snapshot && _web_deb_binary "$_WEB_PRIVATE" || {
                log_error "提取 Nginx 失败，请检查软件源、软件包结构和动态库，或预装 Nginx"; return 1;
            }
            _sum=$(sha256sum "$_WEB_PRIVATE") || return 1
            st_set '.web.sha256=$sum' --arg sum "${_sum%% *}" || return 1
        else
            platform_pkg_require nginx "$_WEB_BIN" || return 1
        fi
    fi
    return 0
}

_web_binary_owned() {
    local _sum
    _sum=$(st_get '.web.sha256')
    if [ -z "$_sum" ]; then
        [ ! -e "$_WEB_PRIVATE" ] && [ ! -L "$_WEB_PRIVATE" ]
    else
        [[ $_sum =~ ^[0-9a-f]{64}$ ]] && [ -f "$_WEB_PRIVATE" ] && [ ! -L "$_WEB_PRIVATE" ] &&
            [ "$(stat -c '%u:%h' "$_WEB_PRIVATE")" = "$EUID:1" ] &&
            [ "$(sha256sum "$_WEB_PRIVATE")" = "$_sum  $_WEB_PRIVATE" ]
    fi
}

# 独立实例只使用自己的配置、PID 和临时目录。静态首页内联，不映射磁盘目录。
_web_config() {
    local _domain="$1" _port="$2"
    _reality_site_domain "$_domain" || return 1
    [[ $_port =~ ^[1-9][0-9]{0,4}$ && $_port -le 65535 ]] || return 1
    cat <<NGINX
daemon off;
worker_processes 1;
pid $_WEB_RUN/nginx.pid;
error_log stderr warn;
events { worker_connections 256; }
http {
    access_log off;
    server_tokens off;
    client_body_temp_path $_WEB_RUN/body;
    proxy_temp_path $_WEB_RUN/proxy;
    fastcgi_temp_path $_WEB_RUN/fastcgi;
    uwsgi_temp_path $_WEB_RUN/uwsgi;
    scgi_temp_path $_WEB_RUN/scgi;
    server {
        listen 127.0.0.1:$_port ssl;
        server_name $_domain;
        ssl_protocols TLSv1.3;
        ssl_certificate $_CERT_DIR/$_domain/fullchain.pem;
        ssl_certificate_key $_CERT_DIR/$_domain/privkey.pem;
        default_type text/html;
        location = / { return 200 '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>$_domain</title><main><h1>$_domain</h1><p>This site is online.</p></main></html>'; }
        location / { return 404; }
    }
}
NGINX
}

_svc_tpl_web_systemd() {
    local _bin="$_WEB_BIN"
    if [ -e "$_WEB_PRIVATE" ]; then _bin=$_WEB_PRIVATE; fi
    cat <<UNIT
[Unit]
Description=Xray2go HTTPS site
After=network.target
[Service]
Type=simple
RuntimeDirectory=$_SVC_WEB
RuntimeDirectoryMode=0700
ExecStartPre=$_bin -p $_WEB_RUN/ -c $_WEB_CONF -e stderr -t
ExecStart=$_bin -p $_WEB_RUN/ -c $_WEB_CONF -e stderr
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
}

_svc_tpl_web_openrc() {
    local _bin="$_WEB_BIN"
    if [ -e "$_WEB_PRIVATE" ]; then _bin=$_WEB_PRIVATE; fi
    cat <<UNIT
#!/sbin/openrc-run
description="Xray2go HTTPS site"
command="$_bin"
command_args="-p $_WEB_RUN/ -c $_WEB_CONF -e stderr"
supervisor=supervise-daemon
respawn_delay=5
respawn_max=2
respawn_period=600
depend() { need net; }
start_pre() {
    checkpath -d -m 0700 -o root:root "$_WEB_RUN" &&
        "$_bin" -p "$_WEB_RUN/" -c "$_WEB_CONF" -e stderr -t
}
UNIT
}

_web_owned() {
    _web_config_owned "$@" && _uninstall_service_is_managed "$_SVC_WEB"
}

_web_config_owned() {
    local _text
    [ -f "$_WEB_CONF" ] && [ ! -L "$_WEB_CONF" ] &&
        [ "$(stat -c '%u:%h' "$_WEB_CONF")" = "$EUID:1" ] || return 1
    _web_binary_owned && _text=$(_web_config "$1" "$2") || return 1
    printf '%s\n' "$_text" | cmp -s - "$_WEB_CONF"
}

_web_unit() {
    if is_systemd; then printf '%s' "$_SVC_SYSTEMD_DIR/$_SVC_WEB.service"
    elif is_openrc; then printf '%s' "$_SVC_OPENRC_DIR/$_SVC_WEB"
    else return 1; fi
}

# 仅在触及本站时扩展事务。先核对归属，再将文件加入现有恢复清单。
_web_snapshot() {
    local _mode="$1" _path _unit _rc=0
    [ "$_TXN_ACTIVE" = 1 ] && [ -z "$_TXN_WEB" ] && _unit=$(_web_unit) || return 1
    if [ "$_mode" = create ]; then
        [ ! -L "$_WEB_RUN" ] || return 1
        if [ -e "$_WEB_RUN" ]; then
            [ -d "$_WEB_RUN" ] && [ "$(stat -c '%u:%a' "$_WEB_RUN")" = "$EUID:700" ] || return 1
        fi
        [ ! -e "$_WEB_CONF" ] && [ ! -L "$_WEB_CONF" ] &&
            [ ! -e "$_unit" ] && [ ! -L "$_unit" ] || return 1
        _uninstall_service_is_managed "$_SVC_WEB" || _rc=$?
        [ "$_rc" = 2 ] || return 1
    else
        _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" || {
            log_error "网站模板或服务归属无法确认，已保留"; return 1;
        }
    fi
    _TXN_WEB_ACTIVE=$(_transaction_service_snapshot svc_status "$_SVC_WEB")
    _TXN_WEB_ENABLED=$(_transaction_enablement_snapshot "$_SVC_WEB")
    [[ $_TXN_WEB_ACTIVE != 2 && $_TXN_WEB_ENABLED != unknown ]] || return 1
    if [ "$_mode" = create ]; then
        [[ $_TXN_WEB_ACTIVE == 0 && ( $_TXN_WEB_ENABLED == disabled || $_TXN_WEB_ENABLED == 00:absent ) ]] || return 1
    fi
    for _path in "$_WEB_CONF" "$_unit"; do
        _transaction_snapshot_file "$_path" "${#_TXN_ARTIFACT_PATHS[@]}" || return 1
        _TXN_ARTIFACT_PATHS+=("$_path")
    done
    _TXN_WEB=$_mode
}

_web_start() {
    local _unit _template _text
    _unit=$(_web_unit) && _template=$("_svc_tpl_web_$_G_INIT_SYS") &&
        _text=$(_web_config "$1" "$2") || return 1
    atomic_write "$_WEB_CONF" "$_text"$'\n' && _svc_write_file "$_unit" "$_template" || return 1
    if is_openrc; then chmod 755 "$_unit" || return 1
    else chmod 644 "$_unit" && svc_reload_daemon || return 1; fi
    _web_owned "$1" "$2" && svc_enable_start_verify "$_SVC_WEB" 6
}

# Xray and tunnel service templates, installation and health checks
# ==============================================================================
_svc_tpl_xray_systemd() {
    printf '[Unit]\nDescription=Xray2go Service\nDocumentation=https://github.com/XTLS/Xray-core\nAfter=network.target nss-lookup.target\nWants=network-online.target\n\n[Service]\nType=simple\nNoNewPrivileges=yes\nPrivateTmp=yes\nProtectHome=yes\nProtectSystem=full\nReadWritePaths=%s\nExecStart=%s run -c %s\nRestart=always\nRestartSec=3\nRestartPreventExitStatus=23\nLimitNOFILE=1048576\nStandardOutput=journal\nStandardError=journal\n\n[Install]\nWantedBy=multi-user.target\n' \
        "${WORK_DIR}" "${XRAY_BIN}" "${CONFIG_FILE}"
}

_svc_tpl_xray_openrc_legacy() {
    printf '#!/sbin/openrc-run\ndescription="Xray2go service"\ncommand="%s"\ncommand_args="run -c %s"\ncommand_background=true\noutput_log="/dev/null"\nerror_log="/dev/null"\npidfile="/var/run/xray2go.pid"\n' \
        "${XRAY_BIN}" "${CONFIG_FILE}"
}

_svc_tpl_xray_openrc() {
    if [ "${1:-}" = legacy ]; then
        _svc_tpl_xray_openrc_legacy
    else
        _svc_tpl_xray_openrc_legacy | sed '/^command_background=/d; /^pidfile=/d'
        printf '%s\n' 'supervisor=supervise-daemon' 'respawn_delay=5' 'respawn_max=2' 'respawn_period=600'
    fi
    printf 'start_pre() { "$command" run -test -c "%s" >/dev/null 2>&1; }\n' "${CONFIG_FILE}"
}

# tunnel 服务：按 Cloudflare 官方两类运行方式区分：
#   - token/remote-managed tunnel：cloudflared tunnel run（TUNNEL_TOKEN 环境变量）
#   - credentials/local-managed tunnel：cloudflared tunnel --config <config.yml> run
# 识别卸载归属时可显式选择两种历史模板，默认仍按 state 选择。
_svc_tpl_tunnel_systemd() {
    if [ "${1:-}" = temporary ] || { [ -z "${1:-}" ] && _argo_temporary; }; then
        _argo_quick_template systemd; return
    fi
    local _token=""; [ -n "${1:-}" ] || _token=$(st_get '.argo.token')
    if [ "${1:-}" = token ] || { [ "${1:-}" != credentials ] && [ -n "${_token:-}" ] && [ "${_token}" != "null" ] && [ ! -f "${WORK_DIR}/tunnel.json" ]; }; then
        # cloudflared 从 TUNNEL_TOKEN 环境变量读取，不在进程参数中展开。
        printf '[Unit]\nDescription=Cloudflare Tunnel2go (token mode)\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\nNoNewPrivileges=yes\nPrivateTmp=yes\nProtectHome=yes\nProtectSystem=full\nReadWritePaths=%s\nTimeoutStartSec=0\nEnvironmentFile=%s\nExecStart=%s tunnel --no-autoupdate run\nRestart=on-failure\nRestartSec=5\nStandardOutput=journal\nStandardError=journal\n\n[Install]\nWantedBy=multi-user.target\n' \
            "${WORK_DIR}" "${_ARGO_ENV_FILE}" "${ARGO_BIN}"
    else
        printf '[Unit]\nDescription=Cloudflare Tunnel2go (credentials mode)\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\nNoNewPrivileges=yes\nPrivateTmp=yes\nProtectHome=yes\nProtectSystem=full\nReadWritePaths=%s\nTimeoutStartSec=0\nEnvironmentFile=-%s\nExecStart=%s tunnel --no-autoupdate --config %s run\nRestart=on-failure\nRestartSec=5\nStandardOutput=journal\nStandardError=journal\n\n[Install]\nWantedBy=multi-user.target\n' \
            "${WORK_DIR}" "${_ARGO_ENV_FILE}" "${ARGO_BIN}" "${WORK_DIR}/tunnel.yml"
    fi
}

_svc_tpl_tunnel_openrc() {
    if [ "${1:-}" = temporary ] || { [ -z "${1:-}" ] && _argo_temporary; }; then
        _argo_quick_template openrc; return
    fi
    local _token=""; [ -n "${1:-}" ] || _token=$(st_get '.argo.token')
    if [ "${1:-}" = token ] || { [ "${1:-}" != credentials ] && [ -n "${_token:-}" ] && [ "${_token}" != "null" ] && [ ! -f "${WORK_DIR}/tunnel.json" ]; }; then
        # 不 source env 文件，避免把动态文件作为 shell 代码执行；只解析固定 TUNNEL_TOKEN 键。
        printf '#!/sbin/openrc-run\ndescription="Cloudflare Tunnel2go (token mode)"\ndepend() { need net; }\nstart() {\n    if [ -f %s ]; then\n        TUNNEL_TOKEN=$(grep -m1 "^TUNNEL_TOKEN=" %s | cut -d= -f2-)\n        export TUNNEL_TOKEN\n    fi\n    ebegin "Starting tunnel2go"\n    start-stop-daemon --start --background \\\n        --make-pidfile --pidfile /var/run/tunnel2go.pid \\\n        --exec %s -- tunnel --no-autoupdate run\n    eend $?\n}\nstop() { start-stop-daemon --stop --pidfile /var/run/tunnel2go.pid; }\n' \
            "${_ARGO_ENV_FILE}" "${_ARGO_ENV_FILE}" "${ARGO_BIN}"
    else
        printf '#!/sbin/openrc-run\ndescription="Cloudflare Tunnel2go (credentials mode)"\ndepend() { need net; }\nstart() {\n    ebegin "Starting tunnel2go"\n    start-stop-daemon --start --background \\\n        --make-pidfile --pidfile /var/run/tunnel2go.pid \\\n        --exec %s -- tunnel --no-autoupdate --config %s run\n    eend $?\n}\nstop() { start-stop-daemon --stop --pidfile /var/run/tunnel2go.pid; }\n' \
            "${ARGO_BIN}" "${WORK_DIR}/tunnel.yml"
    fi
}

_svc_write_argo_env() {
    local _token; _token=$(st_get '.argo.token')
    # token 写入 env file 前做最终格式校验，防止 state 被手工篡改后落盘异常 token。
    # credentials 模式下 token 为空/null，写入空 env 值即可。
    # env file 格式：KEY=VALUE（不加引号，cloudflared 直接读）。
    local _safe_token="${_token:-}"
    _safe_token=$(printf '%s' "${_safe_token}" | tr -d '\n\r')
    val_argo_token "${_safe_token}" >/dev/null || return 1
    [ "${_safe_token}" = "null" ] && _safe_token=""
    atomic_write_secret "${_ARGO_ENV_FILE}" "$(printf 'ARGO_TOKEN=%s\nTUNNEL_TOKEN=%s\n' "${_safe_token}" "${_safe_token}")" \
        || { log_error "Argo env 写入失败"; return 1; }
    chmod 600 "${_ARGO_ENV_FILE}" 2>/dev/null || true
}

_openrc_supervision_available() {
    command -v supervise-daemon >/dev/null 2>&1 && [ -w "$_X2G_ROOT/run/openrc" ]
}

svc_apply_xray() {
    is_standalone && return 0
    if is_systemd; then
        _svc_write_file "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service" "$(_svc_tpl_xray_systemd)" || return 1
    else
        local _f="${_SVC_OPENRC_DIR}/${_SVC_XRAY}"
        local _mode='' _status=0
        if ! _openrc_supervision_available; then
            if [ -f "$_f" ] && grep -qx 'supervisor=supervise-daemon' "$_f"; then
                log_error "现有服务依赖 OpenRC 监督器，请先恢复 supervise-daemon"; return 1
            fi
            log_warn "OpenRC 监督器不可用，使用后台模式（无自动重启）"
            _mode=legacy
        fi
        # 活跃的旧服务仍需原 pidfile 才能可靠停止，待停服后再切换监督方式。
        if [ -f "$_f" ] && grep -qx 'command_background=true' "$_f"; then
            svc_status "$_SVC_XRAY" || _status=$?
            if [ "$_status" != 1 ]; then _mode=legacy; fi
        fi
        _svc_write_file "${_f}" "$(_svc_tpl_xray_openrc "$_mode")" || return 1
        chmod +x "${_f}" 2>/dev/null || true
    fi
}

svc_apply_tunnel() {
    _argo_temporary || _svc_write_argo_env || return 1
    is_standalone && return 0
    if is_systemd; then
        _svc_write_file "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service" "$(_svc_tpl_tunnel_systemd)" || return 1
    else
        local _f="${_SVC_OPENRC_DIR}/${_SVC_TUNNEL}"
        _svc_write_file "${_f}" "$(_svc_tpl_tunnel_openrc)" || return 1
        chmod +x "${_f}" 2>/dev/null || true
    fi
}

svc_restart_xray() { svc_reload_xray force; }

svc_enable_start_verify() {
    local _svc="$1" _max="${2:-0}" _mode="${3:-required}"
    local _enable_rc=0
    if ! is_standalone; then svc_exec_mut enable "${_svc}" || _enable_rc=$?; fi
    if [ "${_enable_rc}" -ne 0 ] && [ "${_mode}" = "required" ]; then
        log_error "${_svc} 开机启用失败"
        return 1
    elif [ "${_enable_rc}" -ne 0 ]; then
        log_warn "${_svc} 开机启用失败（可稍后检查）"
    fi
    _transaction_record_openrc_start "${_svc}"
    if ! svc_exec_mut start  "${_svc}"; then
        if [ "${_mode}" = "optional" ]; then
            log_warn "${_svc} 启动失败（可稍后在对应管理菜单重新检查配置）"
            return 0
        fi
        log_error "${_svc} 启动命令失败"
        return 1
    fi
    if [ "${_max}" -gt 0 ]; then
        svc_verify_health "${_svc}" "${_max}" || return 1
    fi
    log_ok "${_svc} 已启动"
}

# 从服务进程持有的 socket 匹配监听，避免把其他程序占用的端口判为就绪。
_xray_listeners_ready() {
    local _listeners _port _proto _pid='' _exe _arg _sockets _hex _table
    local -a _tables
    _listeners=$(_config_listeners) && [ -n "$_listeners" ] || return 1
    if is_standalone; then
        read -r _pid _ < "$WORK_DIR/$_SVC_XRAY.pid" || return 1
    elif is_systemd; then
        _pid=$(systemctl show --property=MainPID --value "$_SVC_XRAY.service" 2>/dev/null) || return 1
    else
        # OpenRC 监督器 PID 与实际服务 PID 不同。
        for _exe in "$_PROC_ROOT"/[0-9]*/exe; do
            [[ $_exe -ef $XRAY_BIN ]] || continue
            IFS= read -r -d '' _arg < "${_exe%/exe}/cmdline" && [ "$_arg" = "$XRAY_BIN" ] || continue
            [ -z "$_pid" ] || return 1
            _pid=${_exe%/exe}; _pid=${_pid##*/}
        done
    fi
    [[ $_pid =~ ^[1-9][0-9]*$ ]] || return 1
    # BusyBox readlink 只接受一个路径。
    _sockets=$({
        readlink "$_PROC_ROOT/$_pid/fd/"* 2>/dev/null || {
            local _fd
            for _fd in "$_PROC_ROOT/$_pid/fd/"*; do readlink "$_fd" 2>/dev/null || :; done
        }
    } | sed -n 's/^socket:\[\([0-9]*\)\]$/\1/p') || return 1
    [ -n "$_sockets" ] || return 1
    while read -r _port _proto; do
        printf -v _hex '%04X' "$_port" || return 1
        _table="$_PROC_ROOT/net/$_proto"
        _tables=("$_table")
        [ ! -e "${_table}6" ] || _tables+=("${_table}6")
        awk -v h="$_hex" -v proto="$_proto" -v ids="$_sockets" '
            BEGIN {n=split(ids,a,"\n"); for(i=1;i<=n;i++) owned[a[i]]=1}
            FNR>1 && ($10 in owned) && (proto=="tcp" ? $4=="0A" : $4=="07") && $2 ~ (":" h "$") {found=1}
            END {exit !found}' "${_tables[@]}" 2>/dev/null || return 1
    done <<< "$_listeners"
}

svc_verify_health() {
    local _svc="${1:-${_SVC_XRAY}}" _max="${2:-8}"
    if [ "$_svc" = "$_SVC_TUNNEL" ] && _argo_temporary; then _max=25; fi
    log_step "验证服务 ${_svc} 就绪（最长 ${_max}s）..."
    local _i=0 _active=0
    while [ "${_i}" -lt "${_max}" ]; do
        sleep 1; _i=$(( _i + 1 ))
        if svc_exec status "${_svc}" >/dev/null 2>&1; then
            _active=$(( _active + 1 ))
            if [ "${_active}" -ge 2 ]; then
                if [ "$_svc" = "$_SVC_XRAY" ]; then _xray_listeners_ready || continue; fi
                if [ "$_svc" = "$_SVC_TUNNEL" ] && _argo_temporary; then
                    _argo_domain >/dev/null || continue
                    log_warn "临时隧道重启后域名会改变，请重新导出节点"
                fi
                log_ok "${_svc} 运行正常 (${_i}s 内就绪)"; return 0
            fi
        else
            _active=0
        fi
    done
    log_error "${_svc} 启动或监听验证失败"
    # systemd status and journal output may include the tunnel token.
    if [ "${_svc}" = "${_SVC_TUNNEL}" ]; then
        log_warn "请检查本地 Tunnel 服务和认证配置"
    elif is_systemd; then
        journalctl -u "${_svc}" --no-pager -n 20 2>/dev/null >&2 || true
        systemctl status "${_svc}" --no-pager -l 2>/dev/null >&2 || true
    fi
    return 1
}

# 09 crypto material
# ==============================================================================
crypto_gen_uuid() {
    [ -r /proc/sys/kernel/random/uuid ] && { cat /proc/sys/kernel/random/uuid; return; }
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | \
    awk 'BEGIN{srand()}{h=$0;printf "%s-%s-4%s-%s%s-%s\n",
        substr(h,1,8),substr(h,9,4),substr(h,14,3),
        substr("89ab",int(rand()*4)+1,1),substr(h,18,3),substr(h,21,12)}'
}
crypto_gen_reality_keypair() {
    [ -x "${XRAY_BIN}" ] || { log_error "xray 未就绪"; return 1; }
    local _out; _out=$("${XRAY_BIN}" x25519 2>&1) || { log_error "xray x25519 失败"; return 1; }
    local _pvk='' _pbk='' _line _label _value
    local LC_ALL=C
    while IFS= read -r _line; do
        [[ $_line == *:* ]] || continue
        _label=${_line%%:*}
        case ${_label,,} in
            private|'private key'|privatekey) _label=private ;;
            public|'public key'|publickey|password|'password (publickey)') _label=public ;;
            *) continue ;;
        esac
        if [[ ! ${_line#*:} =~ ^[[:space:]]*([A-Za-z0-9_-]{43})[[:space:]]*$ ]]; then
            log_error 'xray x25519 密钥格式异常'
            return 1
        fi
        _value=${BASH_REMATCH[1]}
        if [[ $_label == private && -z $_pvk ]]; then _pvk=$_value
        elif [[ $_label == public && -z $_pbk ]]; then _pbk=$_value
        else log_error 'xray x25519 返回重复的密钥字段'; return 1
        fi
    done <<< "$_out"
    if [[ -z $_pvk || -z $_pbk || $_pvk == "$_pbk" ]]; then
        log_error '无法识别 xray x25519 密钥对，请检查内核版本'
        return 1
    fi
    st_set '.reality.pvk = $v | .reality.pbk = $b' --arg v "${_pvk}" --arg b "${_pbk}" || return 1
    log_ok "x25519 密钥对已生成 (pubkey: ${_pbk:0:16}...)"
}
_crypto_random_hex() {
    local _bytes="$1" _hex
    if command -v openssl >/dev/null 2>&1; then
        _hex=$(openssl rand -hex "$_bytes" 2>/dev/null) || return 1
    elif command -v xxd >/dev/null 2>&1; then
        _hex=$(head -c "$_bytes" /dev/urandom | xxd -p) || return 1
    else
        _hex=$(od -An -N"$_bytes" -tx1 /dev/urandom | tr -d ' \n') || return 1
    fi
    [[ $_hex =~ ^[0-9a-f]+$ && ${#_hex} -eq $((2 * _bytes)) ]] || return 1
    printf '%s' "$_hex"
}

crypto_gen_reality_sid() { _crypto_random_hex 8; }
crypto_gen_trojan_password() { _crypto_random_hex 16; }
crypto_gen_ss2022_key() {
    local _method="${1}" _bytes _key
    _bytes=$(ss2022_key_bytes "${_method}") || {
        log_error "无法为未知 SS2022 方法生成密钥"; return 1;
    }
    if command -v openssl >/dev/null 2>&1; then
        _key=$(openssl rand -base64 "${_bytes}" 2>/dev/null) || {
            log_error "SS2022 密钥生成命令失败"; return 1;
        }
    else
        _key=$(head -c "${_bytes}" /dev/urandom | base64 2>/dev/null) || {
            log_error "系统随机源不可用，无法生成 SS2022 密钥"; return 1;
        }
    fi
    _key=$(printf '%s' "${_key}" | tr -d '\n') || return 1
    [ -n "${_key}" ] || {
        log_error "SS2022 密钥生成结果为空"; return 1;
    }
    val_ss2022_key "${_method}" "${_key}" >/dev/null 2>&1 || {
        log_error "SS2022 密钥生成结果格式无效"; return 1;
    }
    printf '%s' "${_key}"
}

# 09 config synthesis
# ==============================================================================
_is_wild_listen() {
    case "${1:-}" in
        ::|0.0.0.0) return 0 ;;
        *) return 1 ;;
    esac
}
# 遍历插件注册表，收集所有 inbound → JSON 数组
config_build_inbounds() {
    plugin_collect_inbounds
}
_config_inbounds_valid() {
    jq -es 'length == 1 and (.[0] | type == "array" and length > 0 and
        all(.[]; type == "object" and (.protocol | type == "string" and test("\\S"))))' \
        <<< "$1" >/dev/null
}
config_synthesize() {
    local _ibs
    _edge_validate || return 1
    _ibs=$(config_build_inbounds) || return 1
    if [ "${1:-}" = apply ] && ! _config_inbounds_valid "$_ibs"; then
        log_error "请保留至少一个入站。如需暂停全部服务，请通过系统服务管理器停止 Xray。"
        return 1
    fi
    jq -e 'if type != "array" then error("invalid inbounds") else . end | {
        log: {loglevel:"none", access:"none", error:"none"},
        inbounds: .,
        outbounds: [{protocol:"freedom", settings:{domainStrategy:"AsIs"}}],
        policy: {
            levels: {"0": {connIdle:300, uplinkOnly:1, downlinkOnly:1,
                statsUserUplink:false, statsUserDownlink:false}},
            system: {statsInboundUplink:false, statsInboundDownlink:false}
        }
    }' <<< "$_ibs" || { log_error "config JSON 合成失败"; return 1; }
}
config_print_nodes() {
    [ "${_MENU_HIDE_LINKS:-0}" -eq 0 ] || return 0
    local _links
    _links=$(plugin_collect_links "${1:-}") || return 1

    if [ -z "${_links:-}" ]; then
        echo ""; log_warn "暂无可用节点"; return 1
    fi
    echo ""
    printf '%s\n' "${_links}" | while IFS= read -r _l; do
        _print_link "${_l}"
    done
    echo ""
}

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
# 统一事务：锁定、快照、应用失败回滚
# ==============================================================================
_transaction_begin() {
    _transaction_lock_acquire || {
        log_error "获取事务锁失败"
        return 1
    }
    _TXN_OPENRC_STARTS=()
    if _uninstall_pending; then
        log_error "卸载未完成，请先用首页继续卸载"
        _transaction_lock_release
        return 1
    fi
    if [ "${_install_transaction:-0}" -eq 1 ]; then
        if ! _require_first_deploy; then
            _transaction_lock_release
            return 1
        fi
        _st_check_disk_state || { _transaction_lock_release; return 1; }
    else
        _st_refresh_transaction_state || { _transaction_lock_release; return 1; }
    fi
    if [ "$#" -gt 0 ]; then
        local _check_rc=0
        "$@" || _check_rc=$?
        if [ "${_check_rc}" -ne 0 ]; then
            _transaction_lock_release
            return "${_check_rc}"
        fi
    fi
    mkdir -p "${WORK_DIR}" || { _transaction_lock_release; return 1; }
    _TXN_DIR=$(mktemp -d "${WORK_DIR}/.txn_XXXXXX") || {
        _transaction_lock_release
        log_error "创建事务快照目录失败"
        return 1
    }
    _TXN_PRE_STATE="${_G_STATE}"
    _TXN_PRE_STATE_BASE="${_G_STATE_BASE}"
    _TXN_PRE_STATE_DISK="${_G_STATE_DISK}"
    { _transaction_snapshot_files && _fw_scope_begin "${_TXN_DIR}" "${_FW_PORTS_FILE}"; } || {
        rm -rf "${_TXN_DIR}" 2>/dev/null || true
        _TXN_DIR=""
        _transaction_lock_release
        log_error "创建事务文件快照失败"
        return 1
    }
    _TXN_PRE_XRAY_ACTIVE=0
    _TXN_XRAY_RESTART_ATTEMPTED=0
    _TXN_PRE_TUNNEL_ACTIVE=0
    _TXN_TUNNEL_RESTART_ATTEMPTED=0
    _TXN_PRE_XRAY_ENABLED=0
    _TXN_PRE_TUNNEL_ENABLED=0
    _TXN_PRE_XRAY_ACTIVE=$(_transaction_service_snapshot svc_status "${_SVC_XRAY}")
    _TXN_PRE_TUNNEL_ACTIVE=$(_transaction_service_snapshot svc_status "${_SVC_TUNNEL}")
    _TXN_PRE_XRAY_ENABLED=$(_transaction_enablement_snapshot "${_SVC_XRAY}")
    _TXN_PRE_TUNNEL_ENABLED=$(_transaction_enablement_snapshot "${_SVC_TUNNEL}")
    if [[ $_TXN_PRE_XRAY_ACTIVE == 2 || $_TXN_PRE_TUNNEL_ACTIVE == 2 ||
          $_TXN_PRE_XRAY_ENABLED == unknown || $_TXN_PRE_TUNNEL_ENABLED == unknown ]]; then
        log_error "服务运行状态或启用范围未知，拒绝开始事务"
        rm -rf -- "${_TXN_DIR}" 2>/dev/null || true
        _TXN_DIR="" _FW_SCOPE_DIR=""
        _transaction_lock_release
        return 1
    fi
    _TXN_ACTIVE=1
}

_transaction_restore_files() {
    local _p _i _exists
    _transaction_collect_artifacts
    for _p in "${_TXN_ARTIFACT_PATHS[@]}"; do
        if ! awk -F '\t' -v p="${_p}" '$2 == 1 && $3 == p { found=1 } END { exit(found ? 0 : 1) }' \
            "${_TXN_DIR}/manifest"; then
            rm -rf -- "${_p}" 2>/dev/null || return 1
        fi
    done
    while IFS=$'\t' read -r _i _exists _p; do
        [ -n "${_p:-}" ] || continue
        rm -rf -- "${_p}" 2>/dev/null || return 1
        [ "${_exists}" = 1 ] || continue
        mkdir -p "$(dirname "${_p}")" 2>/dev/null || return 1
        cp -a -- "${_TXN_DIR}/files/${_i}" "${_p}" || return 1
    done < "${_TXN_DIR}/manifest"
}

_transaction_service_snapshot() {
    local _query="$1" _name="$2" _rc=0 _state
    if [ "${_query}" = svc_enabled_state ]; then
        _state=$(svc_enabled_state "${_name}") || _rc=$?
        if [ "${_rc}" -eq 0 ]; then
            case "${_state}" in
                enabled|enabled-runtime|disabled) printf '%s' "${_state}"; return 0 ;;
            esac
        fi
        printf unknown
        return 0
    fi
    "${_query}" "${_name}" || _rc=$?
    case "${_rc}" in
        0) printf 1 ;;
        1) printf 0 ;;
        4) printf failed ;;
        *)
            if [ "${X2G_TEST_MODE:-0}" = 1 ] && [ -n "${_X2G_ROOT:-}" ] &&
               [ "${X2G_TEST_SERVICES_INACTIVE:-0}" = 1 ] && [ -z "${_G_INIT_SYS:-}" ] &&
               [ "${_query}" = svc_status ]; then
                printf 0
            else
                printf 2
            fi ;;
    esac
}

_transaction_enablement_snapshot() {
    if is_systemd; then
        _svc_systemd_enablement_snapshot "$@" || printf unknown
    else
        _transaction_service_snapshot svc_enabled_state "$1"
    fi
}

_transaction_apply_service_enablement() {
    local _name="$1" _was_enabled="$2" _is_enabled="$3"
    case "${_was_enabled}:${_is_enabled}" in
        enabled:enabled|disabled:disabled) ;;
        enabled:disabled) svc_exec_mut enable "${_name}" >/dev/null 2>&1 || return 1 ;;
        disabled:enabled) svc_exec_mut disable "${_name}" >/dev/null 2>&1 || return 1 ;;
        *) log_warn "${_name} 服务启用范围未知，无法确认已恢复"; return 1 ;;
    esac
}

_transaction_restore_service() {
    local _name="$1" _was_active="$2" _was_enabled="$3" _reload="${4:-0}" _is_active _is_enabled
    _is_active=$(_transaction_service_snapshot svc_status "${_name}")
    if [[ ${_was_active}${_is_active} == *2* ]]; then
        log_warn "${_name} 服务状态未知，无法确认已恢复"
        return 1
    fi
    if is_systemd; then
        _svc_with_lock _svc_systemd_apply_enablement "${_name}" "${_was_enabled}" || {
            log_warn "${_name} 服务启用范围无法确认已恢复"
            return 1
        }
    else
        _is_enabled=$(_transaction_enablement_snapshot "${_name}")
        _transaction_apply_service_enablement "${_name}" "${_was_enabled}" "${_is_enabled}" || return 1
    fi
    # failed 可修复。恢复时不主动制造故障，也不把新出现的失败当作已停止。
    if [ "$_was_active" = failed ] && [ "$_is_active" != failed ]; then
        _was_active=0
        log_warn "$_name 原本处于 failed，回滚后保持停止"
    fi
    if [ "${_was_active}" = 1 ] && [ "${_is_active}" != 1 ]; then
        svc_exec_mut start "${_name}" >/dev/null 2>&1 || return 1
        svc_exec status "${_name}" >/dev/null 2>&1 || return 1
    elif [ "${_was_active}" = 1 ] && [ "${_reload}" = 1 ]; then
        svc_exec_mut restart "${_name}" >/dev/null 2>&1 || return 1
        svc_exec status "${_name}" >/dev/null 2>&1 || return 1
    elif [ "${_was_active}" = 0 ] && [ "${_is_active}" != 0 ]; then
        svc_exec_mut stop "${_name}" >/dev/null 2>&1 || return 1
    fi
    [ "$(_transaction_enablement_snapshot "${_name}")" = "${_was_enabled}" ] &&
        [ "$(_transaction_service_snapshot svc_status "${_name}")" = "${_was_active}" ] || return 1
    if [[ $_name == "$_SVC_XRAY" && $_was_active == 1 && ( $_is_active != 1 || $_reload == 1 ) ]]; then
        svc_verify_health "$_name" || return 1
    fi
}

_transaction_record_openrc_start() {
    if [ "${_TXN_ACTIVE}" -eq 1 ] && is_openrc; then
        _TXN_OPENRC_STARTS["$1"]=1
    fi
}

_transaction_restore_openrc_before_files() {
    local _failed=0 _service _was_active _was_enabled _is_enabled
    # Reverse startup order. Include an unstarted service: enable may have failed after changing its runlevel.
    for _service in "${_SVC_TUNNEL}" "${_SVC_XRAY}"; do
        case "${_service}" in
            "${_SVC_XRAY}") _was_active=${_TXN_PRE_XRAY_ACTIVE}; _was_enabled=${_TXN_PRE_XRAY_ENABLED} ;;
            "${_SVC_TUNNEL}") _was_active=${_TXN_PRE_TUNNEL_ACTIVE}; _was_enabled=${_TXN_PRE_TUNNEL_ENABLED} ;;
        esac
        [ "${_was_active}" = 1 ] && continue
        # Do not stop a service that may have been active before the transaction.
        if [ "${_was_active}" != 0 ] ||
           ! _svc_openrc_confirm_stopped "${_service}" "${_TXN_OPENRC_STARTS[${_service}]:-}"; then
            log_error "${_service} 停止状态无法确认，保留服务脚本和运行配置"
            _failed=1
        fi
        _is_enabled=$(_transaction_service_snapshot svc_enabled_state "${_service}")
        if ! _transaction_apply_service_enablement "${_service}" "${_was_enabled}" "${_is_enabled}" ||
           [ "$(_transaction_service_snapshot svc_enabled_state "${_service}")" != "${_was_enabled}" ]; then
            log_error "${_service} 开机启用状态无法恢复，保留服务脚本以便重试"
            _failed=1
        fi
    done
    [ "${_failed}" -eq 0 ]
}

_transaction_rollback() {
    if is_standalone; then _transaction_rollback_stop_standalone || return 1; fi
    local _failed=0 _restored_state _reload=0 _keep_service_files=0
    if is_openrc && { [ "${_install_transaction:-0}" -eq 1 ] ||
        [ -n "${_TXN_OPENRC_STARTS[${_SVC_TUNNEL}]:-}${_TXN_OPENRC_STARTS[${_SVC_XRAY}]:-}" ]; }; then
        _transaction_restore_openrc_before_files || _keep_service_files=1
    fi
    _fw_restore_managed_snapshot "${_FW_PORTS_FILE}" || _failed=1
    if [ "${_install_hosts_pending:-0}" -eq 1 ]; then lifecycle_rollback_hosts || _failed=1; fi
    if [ "$_TXN_WEB" = create ]; then
        local _unit
        _unit=$(_web_unit) || return 1
        if [ -e "$_unit" ]; then
            _uninstall_service_is_managed "$_SVC_WEB" && _svc_stop_and_disable "$_SVC_WEB" || _keep_service_files=1
        fi
    fi
    # Keep the current init scripts and config until both stop and boot enablement are confirmed.
    [ "${_keep_service_files}" -eq 0 ] || return 1
    # A signal during file restoration must not re-check a script we have since removed.
    _TXN_OPENRC_STARTS=()
    if _transaction_restore_files; then
        _reload="${_TXN_XRAY_RESTART_ATTEMPTED}"
        _G_SYSD_DIRTY=1
        svc_reload_daemon || _failed=1
    else
        _failed=1
    fi
    if _restored_state=$(_st_read_optional_disk_state); then
        _G_STATE_DISK="${_restored_state}"
        if [ -z "${_restored_state}" ] || [ "${_install_transaction:-0}" -eq 1 ]; then
            _G_STATE="${_TXN_PRE_STATE}"
            _G_STATE_BASE="${_TXN_PRE_STATE_BASE}"
        elif [ "${_restored_state}" = "${_TXN_PRE_STATE_DISK}" ] && [ -n "${_TXN_PRE_STATE_BASE}" ]; then
            _G_STATE="${_TXN_PRE_STATE_BASE}"
            _G_STATE_BASE="${_TXN_PRE_STATE_BASE}"
        else
            _G_STATE="${_restored_state}"
            _st_normalize_schema || _failed=1
            _G_STATE_BASE="${_G_STATE}"
        fi
    else
        _failed=1
    fi
    if [ -n "$_TXN_WEB" ] && [ "$_TXN_WEB" != create ]; then
        _transaction_restore_service "$_SVC_WEB" "$_TXN_WEB_ACTIVE" "$_TXN_WEB_ENABLED" 1 || _failed=1
    fi
    _transaction_restore_service "${_SVC_XRAY}" "${_TXN_PRE_XRAY_ACTIVE}" "${_TXN_PRE_XRAY_ENABLED}" "${_reload}" || _failed=1
    _transaction_restore_service "${_SVC_TUNNEL}" "${_TXN_PRE_TUNNEL_ACTIVE}" "${_TXN_PRE_TUNNEL_ENABLED}" "${_TXN_TUNNEL_RESTART_ATTEMPTED}" || _failed=1
    [ "${_failed}" -eq 0 ]
}

_transaction_end() {
    _TXN_WEB=""
    local _keep_snapshot="$1"
    _TXN_ACTIVE=0
    if [ "${_keep_snapshot}" -eq 1 ]; then
        if ! (umask 077; : > "$_TXN_DIR/.rollback_failed"); then
            log_warn "无法记录回滚失败，请保存快照路径：$_TXN_DIR"
        fi
        log_error "事务回滚未完全成功，快照保留于：${_TXN_DIR}"
    elif ! _fw_keep_snapshot && ! rm -rf -- "${_TXN_DIR}"; then
        log_warn "事务快照清理失败：${_TXN_DIR}"
    fi
    _transaction_lock_release
    _TXN_DIR=""
    _TXN_PRE_STATE=""
    _TXN_PRE_STATE_BASE=""
    _TXN_PRE_STATE_DISK=""
    _FW_SCOPE_DIR=""
    _FW_LEDGER_STATE=()
    _TXN_ARTIFACT_PATHS=()
}

_transaction_run() {
    local _label="$1" _rc=0 _keep_snapshot=0 _failure_pause=0
    shift
    local -a _check=()
    if [ "$1" = --check ]; then
        _check=("$2")
        shift 2
    fi
    if [ "${_TXN_ACTIVE:-0}" -eq 1 ]; then
        if [ "${#_check[@]}" -gt 0 ]; then "${_check[@]}" || return $?; fi
        "$@"
        return $?
    fi
    local _PLUGIN_SNAPSHOT_STAMP="" _PLUGIN_SNAPSHOT_PORTS="" _PLUGIN_SNAPSHOT_INBOUNDS=""
    _transaction_begin "${_check[@]}" || return $?
    "$@" || _rc=$?
    if [ "${_rc}" -ne 0 ]; then
        if _transaction_rollback; then
            if [ -n "${_workpage_rolled_back+x}" ]; then _workpage_rolled_back=1; fi
            if [ -n "${_cert_recovery+x}" ]; then
                _cert_recovery='已恢复变更前的配置与服务状态'
            elif [ "${_MENU_HIDE_LINKS:-0}" -eq 1 ] && [ "${_MENU_ACTION_PAUSES:-0}" -eq 0 ]; then
                log_warn "${_label}失败，已恢复变更前的配置与服务状态"
                _failure_pause=1
            fi
        else
            if [ -n "${_cert_recovery+x}" ]; then _cert_recovery='回滚未完全成功，请查看事务诊断'; fi
            log_error "${_label} 失败"
            _keep_snapshot=1
            _rc=1
            if [ -z "${_cert_recovery+x}" ] && [ "${_MENU_HIDE_LINKS:-0}" -eq 1 ] && [ "${_MENU_ACTION_PAUSES:-0}" -eq 0 ]; then _failure_pause=1; fi
        fi
    fi
    _transaction_end "${_keep_snapshot}"
    if [ "${_failure_pause}" -eq 1 ]; then _pause; fi
    return "${_rc}"
}

_commit_state_and_firewall() {
    st_persist || { log_error "state.json 写入失败，拒绝同步防火墙以避免状态漂移"; return 1; }
    fw_reconcile || return 1
}

_commit_inner() {
    config_apply || return 1
    _commit_state_and_firewall
}
_commit() { _transaction_run "配置提交" _commit_inner "$@"; }

_commit_port_change() {
    local _proto="$1" _new_port="$2" _net_label="${3:-}"
    _transaction_run "端口更新" _commit_port_change_inner "${_proto}" "${_new_port}" || return 1
    log_ok "$(module_label "${_proto}") 端口已更新: $(port_of "${_proto}")${_net_label:+（${_net_label^^}）}"
    config_print_nodes "${_proto}" || true
}

# 修改端口：事务在写 state 之前开始，失败时内存/磁盘状态、配置、服务与防火墙一并回滚。
_commit_port_change_inner() {
    local _proto="$1" _new_port="$2"
    st_set ".ports.${_proto} = (\$p|tonumber)" --arg p "${_new_port}" || return 1
    _commit_inner
}

_transaction_collect_artifacts() {
    # quick.log 属于运行中的隧道。回滚重启时重新获取域名，不能恢复历史日志。
    _TXN_ARTIFACT_PATHS=(
        "${CONFIG_FILE}"
        "${STATE_FILE}"
        "${_CONFIG_HASH_FILE}"
        "${_ARGO_ENV_FILE}"
        "${_ACME_ENV_FILE}"
        "${WORK_DIR}/tunnel.yml"
        "${WORK_DIR}/tunnel.json"
        "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
        "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service"
        "${_SVC_OPENRC_DIR}/${_SVC_XRAY}"
        "${_SVC_OPENRC_DIR}/${_SVC_TUNNEL}"
        "${_cert_artifacts[@]}"
    )
    local _p
    for _p in "${STATE_FILE}".*.bak "${CONFIG_FILE}".*.bak; do
        [ -e "${_p}" ] || continue
        _TXN_ARTIFACT_PATHS+=("${_p}")
    done
}
_transaction_snapshot_file() {
    local _p="$1" _i="$2" _exists=0
    if [ -e "${_p}" ] || [ -L "${_p}" ]; then
        _exists=1
        cp -a -- "${_p}" "${_TXN_DIR}/files/${_i}" || return 1
    fi
    printf '%s\t%s\t%s\n' "${_i}" "${_exists}" "${_p}" >> "${_TXN_DIR}/manifest"
}
_transaction_snapshot_argo_binary() {
    [ "$_TXN_ACTIVE" -eq 1 ] || return 0
    local _path
    for _path in "${_TXN_ARTIFACT_PATHS[@]}"; do
        [ "$_path" != "$ARGO_BIN" ] || return 0
    done
    _transaction_snapshot_file "$ARGO_BIN" "${#_TXN_ARTIFACT_PATHS[@]}" || return 1
    _TXN_ARTIFACT_PATHS+=("$ARGO_BIN")
}
_transaction_snapshot_files() {
    local _i=0 _p
    _transaction_collect_artifacts
    mkdir -p "${_TXN_DIR}/files"
    : > "${_TXN_DIR}/manifest"
    for _p in "${_TXN_ARTIFACT_PATHS[@]}"; do
        _transaction_snapshot_file "${_p}" "${_i}" || return 1
        _i=$(( _i + 1 ))
    done
}

_transaction_rollback_stop_standalone() {
    local _failed=0
    if [ "$_TXN_PRE_TUNNEL_ACTIVE" = 0 ]; then svc_exec_mut stop "$_SVC_TUNNEL" || _failed=1; fi
    if [ "$_TXN_PRE_XRAY_ACTIVE" = 0 ]; then svc_exec_mut stop "$_SVC_XRAY" || _failed=1; fi
    return "$_failed"
}

# Protocol and module operation preparation
# ==============================================================================
_module_disable_commit_inner() {
    local _name="$1"
    _commit_inner || return 1
    log_info "${_name} 防火墙端口已从托管规则中删除"
}
_module_disable_commit() { _transaction_run "模块禁用提交" _module_disable_commit_inner "$@"; }

_module_enable_commit_inner() {
    local _id="$1"
    _commit_inner || return 1
    log_ok "$(module_label "${_id}") 已启用"
    config_print_nodes "${_id}" || true
}
_module_enable_commit() { _transaction_run "模块启用提交" _module_enable_commit_inner "$@"; }

_module_save_fields() {
    _transaction_run "更新模块配置" _module_save_fields_inner "$@"
}

_module_save_fields_inner() {
    local _id="$1" _enabled
    shift
    st_set "$@" || return 1
    _enabled=$(st_get '.[$id].enabled' --arg id "$_id") || return 1
    if [ "$_enabled" = true ]; then
        _commit_inner
    else
        st_persist || { log_error "state.json 写入失败"; return 1; }
    fi
}

# State mutations must happen inside the transaction callback so the snapshot
# captures the pre-change state, not the already-mutated in-memory document.
_module_update_state_transaction() {
    local _label="${1}"
    shift
    _transaction_run "${_label}" "${@}"
}

_module_update_listen_transaction_inner() {
    local _proto="$1" _listen="$2"
    _module_save_fields_inner "${_proto}" '.[$inbound_id].listen = $listen' \
        --arg inbound_id "${_proto}" --arg listen "${_listen}"
}

_module_update_listen_transaction() {
    _module_update_state_transaction "监听地址更新" _module_update_listen_transaction_inner "${@}"
}


_module_enable_transaction_inner() {
    local _id="$1" _before="${_G_STATE}"
    shift
    "$@" || {
        _G_STATE="${_before}"
        return 1
    }
    if ! _module_enable_commit "${_id}"; then
        _G_STATE="${_before}"
        return 1
    fi
}
_module_enable_transaction() {
    _transaction_run "模块启用" _module_enable_transaction_inner "$@"
}

_module_disable_transaction_inner() {
    local _module_name="$1" _before="${_G_STATE}"
    shift
    "$@" || {
        _G_STATE="${_before}"
        return 1
    }
    if ! _module_disable_commit "${_module_name}"; then
        _G_STATE="${_before}"
        return 1
    fi
}
_module_disable_transaction() {
    _transaction_run "模块禁用" _module_disable_transaction_inner "$@"
}

_module_enable_with_state() {
    local _jq_expr="$1" _id="$2"
    _module_enable_transaction "${_id}" st_set "${_jq_expr}"
}

_module_ff_enable_prepare() {
    local _proto
    _proto=$(st_get '.ff.protocol')
    [ -n "${_proto:-}" ] && [ "${_proto}" != "none" ] \
        || st_set '.ff.protocol = "ws"' || return 1
    st_set '.ff.enabled = true'
}

_module_reality_enable_prepare() {
    _reality_site_check || return 1
    local _pvk
    _pvk=$(st_get '.reality.pvk')
    if [ -z "${_pvk:-}" ] || [ "${_pvk}" = "null" ]; then
        log_step "生成 x25519 密钥对..."
        crypto_gen_reality_keypair || return 1
        local _sid
        _sid=$(crypto_gen_reality_sid) || return 1
        st_set '.reality.sid = $s' --arg s "$_sid" || return 1
    fi
    local _split_was_active=0
    if _argo_xhttp_split_active; then _split_was_active=1; fi
    st_set '.reality.enabled = true' || return 1
    if [ "${_split_was_active}" -eq 0 ] && _argo_xhttp_split_active; then
        _argo_xhttp_check_split_port "$(st_get '.argo.xhttp.split.port')" '' || return 1
    fi
}

_ss2022_validate_key_mode() {
    case "$2:$1" in
        single:*|dual:2022-blake3-aes-128-gcm|dual:2022-blake3-aes-256-gcm) return 0 ;;
        *) log_error "SS2022 加密方法不支持所选密钥模式"; return 1 ;;
    esac
}

_ss2022_validate_credentials() {
    local _method="$1" _key_mode="$2" _server="$3" _user="$4"
    _ss2022_validate_key_mode "$_method" "$_key_mode" || return 1
    val_ss2022_key "$_method" "$_server" >/dev/null || return 1
    if [ "$_key_mode" = dual ]; then
        val_ss2022_key "$_method" "$_user" >/dev/null || return 1
    fi
}

_ss2022_prepare_credentials() {
    local _method="$1" _key_mode="$2" _server="${3:-}" _user="${4:-}"
    val_ss2022_method "$_method" >/dev/null || return 1
    _ss2022_validate_key_mode "$_method" "$_key_mode" || return 1
    if ! val_ss2022_key "$_method" "$_server" >/dev/null 2>&1; then
        _server=$(crypto_gen_ss2022_key "$_method") || return 1
    fi
    if [ "$_key_mode" = single ]; then
        _user=""
    elif ! val_ss2022_key "$_method" "$_user" >/dev/null 2>&1; then
        _user=$(crypto_gen_ss2022_key "$_method") || return 1
    fi
    jq -nc --arg m "$_method" --arg k "$_key_mode" --rawfile s <(printf '%s' "$_server") --rawfile u <(printf '%s' "$_user") \
        '{method:$m, key_mode:$k, server_key:$s, user_key:$u}'
}

_module_ss2022_enable_prepare() {
    local _credentials
    _credentials=$(_ss2022_prepare_credentials "$(st_get '.ss2022.method')" "$(st_get '.ss2022.key_mode')" \
        "$(st_get '.ss2022.server_key')" "$(st_get '.ss2022.user_key')") || return 1
    st_set '.ss2022 += ($credentials + {enabled:true})' --argjson credentials "$_credentials"
}

_ss2022_disable_state() {
    st_set '.ss2022.enabled = false'
}

_ss2022_select_method() {
    local _context="$1" _choice _method _key_mode=single
    echo ""
    printf "  1. 2022-blake3-aes-256-gcm [单密钥，默认]\n"
    printf "  2. 2022-blake3-aes-128-gcm [单密钥]\n"
    printf "  3. 2022-blake3-chacha20-poly1305 [单密钥]\n"
    printf "  4. 2022-blake3-aes-256-gcm [双密钥]\n"
    printf "  5. 2022-blake3-aes-128-gcm [双密钥]\n"
    prompt "加密方法与密钥模式（回车保持当前设置）: " _choice || return 1
    case "$_choice" in
        "") return 0 ;;
        1) _method="2022-blake3-aes-256-gcm" ;;
        2) _method="2022-blake3-aes-128-gcm" ;;
        3) _method="2022-blake3-chacha20-poly1305" ;;
        4) _method="2022-blake3-aes-256-gcm"; _key_mode=dual ;;
        5) _method="2022-blake3-aes-128-gcm"; _key_mode=dual ;;
        *) log_error "无效的 SS2022 加密选项"; return 1 ;;
    esac
    if [ "$_context" = runtime ]; then
        _module_ss2022_apply_credentials "$_method" "$_key_mode"
    else
        install_plan_ss2022_regenerate_keys "$_method" "$_key_mode"
    fi
}

_ss2022_update_credentials() {
    local _context="$1" _credentials
    shift
    if [ "$#" -eq 0 ]; then
        set -- "$(st_get '.ss2022.method')" "$(st_get '.ss2022.key_mode')"
    fi
    _credentials=$(_ss2022_prepare_credentials "$@") || return 1
    if [ "$_context" = runtime ]; then
        _module_save_fields_inner ss2022 '.ss2022 += $credentials' --argjson credentials "$_credentials"
    else
        st_set '.ss2022 += $credentials' --argjson credentials "$_credentials"
    fi
}

_module_ss2022_apply_credentials() {
    _module_update_state_transaction "SS2022 密钥更新" _ss2022_update_credentials runtime "$@" || return 1
    log_ok "SS2022 密钥已重新生成"
    if [ "$(st_get '.ss2022.enabled')" = true ]; then config_print_nodes ss2022 || true; fi
}

_module_cforigin_enable_prepare() {
    local _proto _path _listen _edge
    _proto=$(st_get '.cforigin.protocol')
    case "${_proto:-}" in ws|xhttp) : ;; *) st_set '.cforigin.protocol = "ws"' || return 1 ;; esac
    _path=$(st_get '.cforigin.path')
    [ -n "${_path:-}" ] && [ "${_path}" != "null" ] || st_set '.cforigin.path = "/origin"' || return 1
    _listen=$(st_get '.cforigin.listen')
    [ -n "${_listen:-}" ] && [ "${_listen}" != "null" ] || st_set '.cforigin.listen = "::"' || return 1
    _edge=$(st_get '.cforigin.edge_port')
    [ -n "${_edge:-}" ] && [ "${_edge}" != "null" ] || st_set '.cforigin.edge_port = 443' || return 1
    _cforigin_check_ready || return 1
    st_set '.cforigin.enabled = true' || return 1
}

_reality_uninstall_prepare() {
    local _default_sni="$1"
    _web_detach || return 1
    st_set '.reality.enabled = false | .reality.pbk = null | .reality.pvk = null | .reality.sid = null |
        (if .reality | has("site_port") then .reality.sni = $s else . end) |
        del(.reality.xhttp,.reality.site_port,.reality.enc)' --arg s "$_default_sni"
}

_module_vltcp_uninstall_prepare() {
    st_set '.vltcp.enabled = false | .vltcp.listen = "0.0.0.0" | del(.vltcp.enc)' || return 1
    st_set '.ports.vltcp = 1234'
}

_cforigin_read_transport() {
    local _hint="$1" _output="$2" _option _protocol
    printf '\n  %s1.%s WS\n' "${C_GRN}" "${C_RST}"
    printf '  %s2.%s XHTTP (auto)\n' "${C_GRN}" "${C_RST}"
    prompt "CF Origin 传输协议 (1-2，${_hint}): " _option || return 1
    case "${_option:-}" in
        1) _protocol=ws ;;
        2) _protocol=xhttp ;;
        '') _protocol='' ;;
        *) log_error "无效选项，请按提示输入"; return 1 ;;
    esac
    printf -v "${_output}" '%s' "${_protocol}"
}

_cforigin_save_transport() {
    local _protocol="$1"
    shift
    "$@" '
        .cforigin.protocol = $protocol | if $protocol == "xhttp" then . else .cforigin.edge_h3 = false end
    ' --arg protocol "${_protocol}"
}

_module_cforigin_save_domain() {
    _cforigin_check_origin_tls "$1" || {
        log_error "请从 CF Origin 菜单 9 配置覆盖新域名的证书，并一并保存域名"
        return 1
    }
    _module_save_fields_inner cforigin '.cforigin.domain = $d' --arg d "$1"
}

_argo_activate_tunnel() {
    local _action="$1"
    if [ "${_action}" = restart ] && [ "${_TXN_ACTIVE}" -eq 1 ]; then
        _TXN_TUNNEL_RESTART_ATTEMPTED=1
    fi
    if [ "${_TXN_PRE_TUNNEL_ACTIVE}" != 1 ]; then
        _transaction_record_openrc_start "${_SVC_TUNNEL}"
    fi
    svc_exec_mut "${_action}" "${_SVC_TUNNEL}" || {
        log_error "Argo 服务操作失败 (${_action})"
        return 1
    }
    svc_verify_health "${_SVC_TUNNEL}" 6
}

# Module lifecycle and managed site operations
# ==============================================================================
module_argo_enable_inner() {
    if [ ! -f "${ARGO_BIN}" ] || [ ! -x "${ARGO_BIN}" ]; then
        _transaction_snapshot_argo_binary || return 1
        download_cloudflared || return 1
    fi
    st_set '.argo.enabled = true' || return 1
    config_apply || return 1
    svc_apply_tunnel || return 1
    svc_reload_daemon || return 1
    is_standalone || svc_exec_mut enable "${_SVC_TUNNEL}" || {
        log_error "Argo 服务启用失败"
        return 1
    }
    _argo_activate_tunnel start || return 1
    _commit_state_and_firewall || return 1
    log_ok "Argo 已启用并启动"
}

module_argo_enable() {
    _transaction_run "Argo 启用" module_argo_enable_inner "$@"
}

module_argo_disable_inner() {
    _svc_stop_and_disable "${_SVC_TUNNEL}" || return 1
    st_set '.argo.enabled = false' || return 1
    _module_disable_commit Argo || return 1
    log_ok "Argo 已禁用"
}

module_argo_disable() {
    _transaction_run "Argo 禁用" module_argo_disable_inner "$@"
}

module_argo_uninstall_inner() {
    _transaction_snapshot_argo_binary || return 1
    _svc_stop_and_disable "${_SVC_TUNNEL}" || return 1
    _svc_remove_units "${_SVC_TUNNEL}" || return 1
    rm -f -- "${ARGO_BIN}" "${WORK_DIR}/tunnel.yml" \
          "${WORK_DIR}/quick.log" "${WORK_DIR}/tunnel.json" "${_ARGO_ENV_FILE}" || return 1
    st_set '.argo.enabled = false | .argo.domain = null | .argo.token = null | .argo.cred_b64 = null | .argo.mode = "fixed" | .argo.protocol = "ws" | .argo.auth_protocol = "vless" | .argo.trojan_password = "" | del(.argo.heartbeat,.argo.edge_dual,.argo.http_port,.argo.https_port,.argo.xhttp,.argo.path,.argo.enc,.argo.edge_tls,.argo.edge_port,.argo.edge_address)' || return 1
    _module_disable_commit Argo || return 1
    log_ok "Argo 已完全卸载"
}

module_argo_uninstall() {
    _transaction_run "Argo 卸载" module_argo_uninstall_inner "$@"
}

module_ff_update_mode() {
    _transaction_run "更新 FreeFlow 模式" _module_ff_update_mode_inner
}

_module_ff_update_mode_inner() {
    [ "$(st_get '.ff.enabled')" = "true" ] || { log_warn "FreeFlow 未启用"; return 1; }
    install_plan_ff_update_mode || return 1
    _module_enable_commit ff
}
module_ff_update_port() {
    module_update_port_action ff tcp
}

module_ff_update_path() {
    local _en _proto _path _p _vp2
    _en=$(st_get '.ff.enabled')
    _proto=$(st_get '.ff.protocol')
    _path=$(st_get '.ff.path')
    { [ "${_en}" != "true" ] || [ "${_proto}" = "none" ]; } && { log_warn "请先启用 FreeFlow"; return 1; }
    prompt "新 path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || return 0
    case "${_p}" in /*) :;; *) _p="/${_p}";; esac
    if ! _vp2=$(val_path "${_p}" 2>/dev/null); then
        log_error "path 格式不合法"; return 1
    fi
    _module_save_fields ff '.ff.path = $p' --arg p "${_vp2}" || return 1
    log_ok "path 已更新: ${_p}"; config_print_nodes ff || true
}

_web_hook_available() {
    _cert_hook_available && _script_hook_supported WEB _web_create
}

_web_create_check() {
    if is_standalone; then log_error "沙盒不支持自动建站或 ACME 调度"; return 1; fi
    local _rc=0 _path _affected
    [ "$(st_get '.reality.enabled')" = true ] && [ -z "$(st_get '.web')" ] ||
        { log_error "请先启用 Reality，已有托管站需先移除"; return 1; }
    _web_hook_available ||
        { log_error "请先安装支持网站续期的当前版本管理脚本"; return 1; }
    [ "$_web_port" != "$(port_of reality)" ] && [ "$_web_port" != 80 ] || return 1
    port_mgr_in_use "$_web_port" || _rc=$?
    [ "$_rc" = 1 ] && _acme_check_http01_port ||
        { log_error "无法确认网站端口和 HTTP-01 端口可用"; return 1; }
    [ ! -L "$_CERT_DIR" ] && [ ! -L "$_CERT_DIR/$_web_domain" ] || return 1
    for _path in "${_cert_artifacts[@]}"; do _cert_check_destination "$_path" || return 1; done
    # 不覆盖已有站点的签发配置、回调或其他入站的证书。
    jq -e --arg d "$_web_domain" 'all(.vlquic,.cforigin; .domain != $d)' <<< "$_G_STATE" >/dev/null &&
        _affected=$(_cert_affected_inbounds '' 0) && [ -z "$_affected" ] ||
        { log_error "此域名或证书路径已用于其他入站，请选择独立域名"; return 1; }
    if ! jq -e --arg d "$_web_domain" '._managed_cert_domains // [] | index($d)!=null' <<< "$_G_STATE" >/dev/null; then
        for _path in "$_CERT_DIR/$_web_domain" "$HOME/.acme.sh/${_web_domain}"{,_ecc,_mldsa} "$HOME/.acme.sh/xray2go-$_web_domain"; do
            [ ! -e "$_path" ] && [ ! -L "$_path" ] || { log_error "已有同域名证书目录，请复用已有网站或选择其他域名"; return 1; }
        done
    fi
}

_web_create_apply() {
    _web_snapshot create || { log_error "网站服务或配置已存在，或无法确认归属"; return 1; }
    st_set '.web={port:$p} | .reality.site_port=$p | .reality.sni=$d' \
        --argjson p "$_web_port" --arg d "$_web_domain" || return 1
    _plugin_snapshot_rebuild || return 1
    _web_prepare_binary && acme_issue_http01_to_state web "$_web_domain" "$_web_email" || return 1
    _web_start "$_web_domain" "$_web_port" && _reality_site_check && _commit_inner || return 1
    log_ok "托管网站已启用，请重新导入 Reality 和相关分离上行节点"
    _cert_schedule_status http01 || log_warn "请检查 acme.sh 续期调度"
}

_web_create() {
    local _web_domain="$1" _web_port="$2" _web_email="$3"
    _reality_site_domain "$1" && [[ $2 =~ ^[1-9][0-9]{0,4}$ && $2 -le 65535 ]] || return 1
    local -a _cert_artifacts=("$_CERT_DIR/$1/fullchain.pem" "$_CERT_DIR/$1/privkey.pem")
    _transaction_run '创建托管网站' --check _web_create_check _web_create_apply
}

_web_detach() {
    [ -n "$(st_get '.web')" ] || return 0
    _web_snapshot remove || return 1
    if [ -n "$(st_get '.web.sha256')" ]; then _web_binary_snapshot || return 1; fi
    _svc_stop_and_disable "$_SVC_WEB" &&
        _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" &&
        _svc_remove_units "$_SVC_WEB" || return 1
    rm -f -- "$_WEB_CONF" || return 1
    if [ -n "$(st_get '.web.sha256')" ]; then rm -f -- "$_WEB_PRIVATE" || return 1; fi
    st_set 'del(.web)'
}

_web_remove() {
    local _default
    [ -n "$(st_get '.web')" ] && _web_detach || return 1
    _default=$(jq -r '.reality.sni' <<< "$_STATE_DEFAULT") || return 1
    _reality_site_apply 1 "$_default" ""
}

_web_prompt() {
    if is_standalone; then log_error "沙盒不提供托管建站"; return 1; fi
    local _domain _port _email _yes
    if [ "$1" = 5 ]; then
        prompt '移除托管网站并恢复第三方目标？保留证书及 ACME 记录 (y/N): ' _yes || return 0
        [[ $_yes == [Yy] ]] || return 0
        _transaction_run '移除托管网站' _web_remove
        return $?
    fi
    log_info "域名须直连本机，签发和续期时公网 TCP/80 须可达且空闲。"
    prompt '网站域名（留空取消）: ' _domain && [ -n "$_domain" ] || return 0
    _reality_site_domain "$_domain" || return 1
    prompt '本机 HTTPS 端口（默认 8443）: ' _port || return 0
    _cert_prompt_email 'ACME 邮箱' _email || return 0
    log_warn "将按需获取 Nginx、acme.sh 及依赖，向 CA 提交域名和邮箱并创建开机服务。软件包及签发记录不会随事务回滚。"
    prompt '确认创建网站并切换 Reality？(y/N): ' _yes || return 0
    [[ $_yes == [Yy] ]] || return 0
    _web_create "${_domain,,}" "${_port:-8443}" "$_email"
}

_reality_site_check() {
    local _site
    _site=$(_reality_site_port) || return 1
    [ -n "$_site" ] || return 0
    if [ "$_site" = "$(port_of reality)" ] ||
       { _argo_xhttp_split_active && [ "$_site" = "$(st_get '.argo.xhttp.split.port')" ]; }; then
        log_error "网站不能指向 Reality 或分离上行自身的监听端口"
        return 1
    fi
    _reality_site_probe "$(st_get '.reality.sni')" "$_site" "${1:-}"
}

_reality_site_apply() {
    local _runtime="$1" _domain="$2" _site="${3-}" _before="$_G_STATE"
    if [ -n "$(st_get '.web')" ]; then
        log_error "请先使用网站菜单 5 移除托管站，再修改域名或目标"; return 1
    fi
    # 单独改 SNI 时在锁内沿用最新端口。显式空端口表示恢复第三方模式。
    if [ "$#" = 2 ]; then _site=$(_reality_site_port) || return 1; fi
    if [ -n "$_site" ]; then
        [[ $_site =~ ^[1-9][0-9]{0,4}$ && $_site -le 65535 ]] || { log_error "网站端口无效"; return 1; }
        st_set '.reality.sni=$s | .reality.site_port=$p' --arg s "$_domain" --argjson p "$_site" || return 1
        _reality_site_check || { _G_STATE=$_before; return 1; }
    else
        val_domain "$_domain" >/dev/null || return 1
        st_set '.reality.sni=$s | del(.reality.site_port)' --arg s "$_domain" || return 1
    fi
    if [ "$_runtime" = 1 ]; then
        if [ "$(st_get '.reality.enabled')" = true ]; then _commit_inner || return 1
        else st_persist || return 1; fi
        log_info "如 SNI 已变更，请重新导入 Reality 节点"
        if _argo_xhttp_split_active; then log_info "Argo XHTTP 分离上行共用 SNI，请同步更新节点"; fi
    fi
    log_ok "Reality 网站设置已更新"
}

_reality_site_menu() {
    local _runtime="$1" _action _domain _site
    local _managed
    _managed=$(st_get '.web.domain')
    if [ -z "$_managed" ]; then
        _menu_print_action 1 "使用第三方网站（恢复默认 SNI）"
        _menu_print_action 2 "复用本机已有 HTTPS 网站（外部管理）"
    fi
    _menu_print_action 3 "检查本机网站"
    if is_standalone; then
        log_info "沙盒仅支持复用已有网站，不提供托管建站和 ACME 续期"
    elif [ "$_runtime" = 1 ]; then
        if [ -n "$_managed" ]; then _menu_print_action 5 "移除托管站并恢复第三方目标"
        else _menu_print_action 4 "自动创建 HTTPS 网站（独立 Nginx）"; fi
    fi
    _menu_print_back
    prompt '选择网站操作: ' _action || return 0
    case $_action in
        4|5) [ "$_runtime" = 1 ] && _web_prompt "$_action"; return $? ;;
        1) _domain=$(jq -r '.reality.sni' <<< "$_STATE_DEFAULT") || return 1; _site="" ;;
        2)
            log_info "仅连接 127.0.0.1，不修改网站或证书。请确保域名直连本机。"
            prompt '网站域名（留空取消）: ' _domain || return 0
            [ -n "$_domain" ] || return 0
            prompt '本机 HTTPS 端口（默认 8443）: ' _site || return 0
            _site="${_site:-8443}" ;;
        3)
            _site=$(_reality_site_port) || return 1
            [ -n "$_site" ] || { log_info "当前没有配置本机网站"; return 0; }
            _reality_site_check && log_ok "本机 HTTPS 网站正常"
            return $? ;;
        0|'') return 0 ;;
        *) log_error "无效选项"; return 1 ;;
    esac
    if [ "$_runtime" = 1 ]; then
        _transaction_run "Reality 网站设置" _reality_site_apply 1 "$_domain" "$_site"
    else
        _reality_site_apply 0 "$_domain" "$_site"
    fi
}

module_reality_update_sni() {
    local _en _sni _s
    _en=$(st_get '.reality.enabled')
    _sni=$(st_get '.reality.sni')
    if [[ $_G_STATE == *'"site_port"'* ]]; then log_info "新 SNI 必须匹配本机网站证书"
    else log_info "第三方 SNI 请勿指向本机；复用本机网站请选择工作台的“目标网站”"; fi
    prompt "新 SNI（回车保持 ${_sni}）: " _s || return 1
    [ -n "${_s:-}" ] || return 0
    printf '%s' "${_s}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$' \
        || { log_error "SNI 格式不合法"; return 1; }
    _transaction_run "Reality SNI" _reality_site_apply 1 "$_s" || return 1
    log_ok "SNI 已更新: ${_s}"
    if [ "${_en}" = "true" ]; then config_print_nodes reality || true; fi
}

module_reality_regenerate_keys() {
    local _en
    _en=$(st_get '.reality.enabled')
    [ -x "${XRAY_BIN}" ] || { log_error "xray 未就绪"; return 1; }
    _transaction_run "更新 REALITY 密钥" _module_reality_regenerate_keys_inner || return 1
    log_ok "密钥对已更新"
    if [ "${_en}" = "true" ]; then config_print_nodes reality || true; fi
}

_module_reality_regenerate_keys_inner() {
    crypto_gen_reality_keypair || return 1
    local _sid
    _sid=$(crypto_gen_reality_sid) || return 1
    _module_save_fields_inner reality '.reality.sid = $s' --arg s "$_sid"
}

_module_vlquic_enable_prepare() {
    local -a _VLQUIC_ISSUE=()
    if [ -z "$(st_get '.vlquic.domain')" ] || [ ! -f "$(st_get '.vlquic.cert')" ] || [ ! -f "$(st_get '.vlquic.key')" ]; then
        vlquic_config_cert || return 1
    fi
    _vlquic_apply_cert || return 1
    st_set '.vlquic.enabled = true'
}

module_vlquic_enable() {
    _module_enable_transaction vlquic _module_vlquic_enable_prepare || return 1
    log_ok "VLESS-XHTTP-H3 已启用 (UDP/$(port_of vlquic))"
}

module_vlquic_disable() {
    _module_disable_transaction VLESS-XHTTP-H3 st_set '.vlquic.enabled = false' || return 1
    log_ok "VLESS-XHTTP-H3 已禁用"
}

module_cforigin_toggle_edge_h3() {
    _module_update_state_transaction "切换 CF Origin Edge H3" _module_cforigin_toggle_edge_h3_inner
}

_module_cforigin_toggle_edge_h3_inner() {
    local _proto _edge_h3
    _proto=$(st_get '.cforigin.protocol')
    _edge_h3=$(st_get '.cforigin.edge_h3')
    if [ "${_proto}" != "xhttp" ]; then
        log_warn "Edge HTTP/3 仅对 CF Origin XHTTP 链接生效；请先将协议切换为 XHTTP。"
        return 1
    fi
    if [ "${_edge_h3}" = "true" ]; then
        st_set '.cforigin.edge_h3 = false' || return 1
    else
        st_set '.cforigin.edge_h3 = true' || return 1
    fi
    st_persist || { log_error "state.json 写入失败"; return 1; }
    log_ok "客户端到 Cloudflare Edge HTTP/3 实验性参数已更新: $(st_get '.cforigin.edge_h3')"
    config_print_nodes cforigin; cforigin_print_cloudflare_hint
}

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

# Protocol-specific certificate setup and readiness
# ==============================================================================
_cert_prompt_email() {
    local _email_input
    while prompt "$1（0 返回）: " _email_input; do
        case "${_email_input}" in
            0) return 1 ;;
            *@example.com|*@example.org|*@example.net) ;;
            *) if [[ "${_email_input}" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
                   printf -v "$2" '%s' "${_email_input}"
                   return 0
               fi ;;
        esac
        log_error '请输入有效的邮箱地址'
    done
    return 1
}

_cert_prompt_secret() {
    local _secret
    while prompt_secret "$1（需重新输入，0 返回）: " _secret; do
        [ "${_secret}" != 0 ] || return 1
        if [ -n "${_secret}" ]; then printf -v "$2" '%s' "${_secret}"; return 0; fi
        log_error '凭证不能为空'
    done
    return 1
}

_cert_prompt_file() {
    local _file _hint='' _read=prompt
    [ -z "$3" ] || _hint='，回车保留'
    [ "${4:-}" != secret ] || _read=prompt_secret
    while "${_read}" "$1（0 返回${_hint}）: " _file; do
        [ "${_file}" != 0 ] || return 1
        _file="${_file:-$3}"
        if [ -f "${_file}" ]; then printf -v "$2" '%s' "${_file}"; return 0; fi
        log_error "$1不存在，请重新输入"
    done
    return 1
}

_tls_cert_config() {
    local _module="$1" _domain _saved _domain_label _email _source _last=4 _method
    local _cert='' _key='' _token _cf_key _cf_email _tls=true _issue_suffix='' _label
    local -a _issue=() _prefix=()
    local -a _sources=('Cloudflare API Token' 'Cloudflare Global API Key' 'HTTP-01 standalone'
        '使用已有证书文件' '沿用已配置证书' '明文 HTTP 回源')
    _label=$(module_label "${_module}")
    _saved=$(st_get '.[$id].domain' --arg id "${_module}")
    if [ "${_module}" = cforigin ]; then
        _last=6
        _domain_label='回源域名（Cloudflare 已代理）'
        _prefix=(cforigin)
        _issue_suffix=_to_state
    else
        _domain_label='入口域名（DNS only 直连 VPS）'
    fi
    [ -z "${_saved}" ] || _domain_label+=" [${_saved}]"
    while true; do
        prompt "${_domain_label}（0 返回）: " _domain || return 1
        [ "${_domain}" != 0 ] || return 1
        _domain="${_domain:-${_saved}}"
        val_domain "${_domain}" >/dev/null && break
    done
    while true; do
        local _choice
        log_title "证书来源"
        local _first=1
        if is_standalone; then _first=4; log_info "沙盒不提供 ACME 签发和自动续期"; fi
        for ((_choice=_first; _choice<=_last; _choice++)); do
            _menu_print_action "${_choice}" "${_sources[_choice-1]}"
        done
        _menu_print_back
        prompt "选择证书来源 (0 返回，回车选 $_first): " _source || return 1
        _source="${_source:-$_first}"
        [ "${_source}" != 0 ] || return 1
        _menu_index_valid "${_source}" "${_last}" || { log_error '无效证书来源'; continue; }
        [ "$_source" -ge "$_first" ] || continue
        if [ "$_source" = 4 ] || [ "$_source" = 5 ]; then platform_pkg_require openssl || return 1; fi
        if [ "${_source}" = 5 ]; then
            _cert=$(st_get '.cforigin.cert'); _key=$(st_get '.cforigin.key')
            _check_tls_certificate "${_label}" "${_domain}" "${_cert}" "${_key}" || continue
        fi
        break
    done
    if [ "${_source}" -le 3 ]; then
        _cert_prompt_email 'ACME 邮箱' _email || return 1
    fi
    case "${_source}" in
        1) _cert_prompt_secret 'Cloudflare API Token（Zone:Read + DNS:Edit）' _token || return 1
           _method=cf_token
           _issue=("acme_issue_cf_token${_issue_suffix}" "${_prefix[@]}" "${_domain}" "${_token}" "${_email}") ;;
        2) _cert_prompt_email 'Cloudflare 账号邮箱' _cf_email || return 1
           _cert_prompt_secret 'Cloudflare Global API Key' _cf_key || return 1
           _method=cf_key
           _issue=("acme_issue_cf_key${_issue_suffix}" "${_prefix[@]}" "${_domain}" "${_cf_key}" "${_cf_email}" "${_email}") ;;
        3) log_info 'HTTP-01 需要域名指向本机，且 80/tcp 可从公网访问'
           _method=http01
           _issue=("acme_issue_http01${_issue_suffix}" "${_prefix[@]}" "${_domain}" "${_email}") ;;
        4) until
               _cert_prompt_file '证书文件路径' _cert "${_cert}" || return 1
               _cert_prompt_file '私钥文件路径' _key "${_key}" secret || return 1
               _check_tls_certificate "${_label}" "${_domain}" "${_cert}" "${_key}"
           do :; done
           _method=manual ;;
        5) _method=manual_existing ;;
        6) log_warn '明文 HTTP 回源需要 Cloudflare Flexible 或等效配置'
           _method=plain_http; _tls=false ;;
    esac
    if [ "${_module}" = cforigin ]; then
        st_set '.cforigin += {domain:$d, cert:$c, key:$k, acme_method:$m, origin_tls:$tls}' \
            --arg d "${_domain}" --arg c "${_cert}" --arg k "${_key}" --arg m "${_method}" --argjson tls "${_tls}" || return 1
        _CFORIGIN_ISSUE=("${_issue[@]}")
    else
        st_set '.vlquic += {domain:$d, cert:$c, key:$k, acme_method:$m}' \
            --arg d "${_domain}" --arg c "${_cert}" --arg k "${_key}" --arg m "${_method}" || return 1
        _VLQUIC_ISSUE=("${_issue[@]}")
    fi
    if [ -n "${_cert_source+x}" ]; then _cert_source="${_sources[_source-1]}"; fi
}

cforigin_config_cert() { _tls_cert_config cforigin; }

_cforigin_check_ready() {
    case "$(st_get '.cforigin.protocol')" in ws|xhttp) : ;; *) log_error "CF Origin 协议非法"; return 1 ;; esac
    val_path "$(st_get '.cforigin.path')" >/dev/null || return 1
    val_port "$(port_of cforigin)" >/dev/null || return 1
    val_listen_addr "$(st_get '.cforigin.listen')" >/dev/null || return 1
    local _domain
    _domain=$(st_get '.cforigin.domain')
    val_domain "${_domain}" >/dev/null || { log_error "CF Origin 域名为空或格式不合法"; return 1; }
    [ "$(st_get '.cforigin.origin_tls')" = true ] || return 0
    if [ "${1:-}" = plan ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        [ "${_CFORIGIN_ISSUE[2]}" = "${_domain}" ] || { log_error "域名已变更，请重新选择证书来源"; return 1; }
        return 0
    fi
    _cforigin_check_origin_tls "${_domain}"
}

_cforigin_check_origin_tls() {
    [ "$(st_get '.cforigin.origin_tls')" = true ] || return 0
    _check_tls_certificate "CF Origin" "$1" "$(st_get '.cforigin.cert')" "$(st_get '.cforigin.key')"
}

_check_tls_certificate() {
    local _label="$1" _domain="$2" _cert="$3" _key="$4" _cert_pub _key_pub
    [ -f "${_cert}" ] || { log_error "${_label} 证书文件不存在"; return 1; }
    [ -f "${_key}" ] || { log_error "${_label} 私钥文件不存在"; return 1; }
    command -v openssl >/dev/null 2>&1 || {
        log_error "校验证书需要 openssl，请先安装（Alpine 用 apk add openssl，Debian/Ubuntu 用 apt install openssl，RHEL 用 dnf install openssl）"
        return 1
    }
    # 以叶证书为本地信任锚，同时检查有效期和域名。由客户端或 CDN 校验完整证书链。
    openssl verify -partial_chain -trusted "${_cert}" -verify_hostname "${_domain}" "${_cert}" >/dev/null 2>&1 || {
        log_error "${_label} 证书不覆盖 ${_domain}，或证书有效期、格式有误"
        return 1
    }
    _cert_pub=$(openssl x509 -in "${_cert}" -pubkey -noout 2>/dev/null) &&
        _key_pub=$(openssl pkey -in "${_key}" -passin pass: -pubout 2>/dev/null) &&
        [ -n "${_cert_pub}" ] && [ "${_cert_pub}" = "${_key_pub}" ] || {
        log_error "${_label} 证书与私钥不匹配，或私钥无法读取"
        return 1
    }
}

vlquic_config_cert() { _tls_cert_config vlquic; }

_vlquic_check_ready() {
    local _domain
    _domain=$(st_get '.vlquic.domain')
    [ -n "${_domain}" ] && [ "${_domain}" != null ] || { log_error "VLESS-XHTTP-H3 域名不能为空"; return 1; }
    if [ "${1:-}" = plan ] && [ "${#_VLQUIC_ISSUE[@]}" -gt 0 ]; then
        [ "${_VLQUIC_ISSUE[1]}" = "${_domain}" ] || { log_error "VLESS-XHTTP-H3 域名已变更，请重新选择证书来源"; return 1; }
        return 0
    fi
    _check_tls_certificate VLESS-XHTTP-H3 "${_domain}" "$(st_get '.vlquic.cert')" "$(st_get '.vlquic.key')"
}

_vlquic_apply_cert() {
    if [ "${#_VLQUIC_ISSUE[@]}" -gt 0 ]; then
        _vlquic_check_ready plan || return 1
        local _dir="${_CERT_DIR}/${_VLQUIC_ISSUE[1]}" _file _path _known
        for _file in fullchain.pem privkey.pem; do
            _path="${_dir}/${_file}"
            for _known in "${_TXN_ARTIFACT_PATHS[@]}"; do
                [ "${_known}" != "${_path}" ] || continue 2
            done
            _transaction_snapshot_file "${_path}" "${#_TXN_ARTIFACT_PATHS[@]}" || return 1
            _TXN_ARTIFACT_PATHS+=("${_path}")
        done
        "${_VLQUIC_ISSUE[@]}" || return 1
    fi
    _vlquic_check_ready
}

# ==============================================================================
# Certificate draft, apply and runtime management
# ==============================================================================
module_vlquic_update_cert() { _module_update_certificate vlquic; }

_cert_runtime_fingerprint() {
    local _module="$1" _field _file _tls
    if [ "$_module" = cforigin ]; then
        _tls=$(st_get '.cforigin.origin_tls') || return 1
        [ "$_tls" = true ] || return 0
    fi
    st_get '.[$id].domain' --arg id "${_module}" || return 1
    for _field in cert key; do
        _file=$(st_get '.[$id][$field]' --arg id "${_module}" --arg field "${_field}") || return 1
        printf '%q\n' "${_file}"
        if [ -f "${_file}" ]; then
            sha256sum < "${_file}" || { log_error "${_module} 证书或私钥内容无法读取"; return 1; }
        else
            printf 'missing\n'
        fi
    done
}

_cert_resolve_path() {
    local _rest="$1" _resolved='' _part _link _hops=0
    [[ "${_rest}" = /* ]] || _rest="${PWD}/${_rest}"
    # Resolve symlinks even if issuance will create some of the directories.
    while [ -n "${_rest}" ]; do
        _part=${_rest%%/*}
        if [[ "${_rest}" = */* ]]; then _rest=${_rest#*/}; else _rest=''; fi
        case "${_part}" in
            ''|.) continue ;;
            ..) _resolved=${_resolved%/*}; continue ;;
        esac
        if [ -L "${_resolved}/${_part}" ]; then
            _hops=$((_hops + 1))
            [ "${_hops}" -le 40 ] || return 1
            _link=$(readlink -- "${_resolved}/${_part}" && printf '.') || return 1
            _link=${_link%$'\n.'}
            if [[ "${_link}" = /* ]]; then _resolved=''; fi
            _rest="${_link}/${_rest}"
        else
            _resolved+="/${_part}"
        fi
    done
    printf '%s\n' "${_resolved:-/}"
}

_cert_affected_inbounds() {
    local _target="$1" _enabled_only="$2" _id _field _file _canonical _dest _canonical_dest
    for _id in vlquic cforigin; do
        if [ "${_enabled_only}" -eq 1 ] && [ "$(st_get '.[$id].enabled' --arg id "${_id}")" != true ]; then
            continue
        fi
        if [ "${_id}" = "${_target}" ]; then
            printf '%s\n' "${_id}"
            continue
        fi
        [ "${#_cert_artifacts[@]}" -gt 0 ] || continue
        if [ "${_id}" = cforigin ] && [ "$(st_get '.cforigin.origin_tls')" != true ]; then continue; fi
        for _field in cert key; do
            _file=$(st_get '.[$id][$field]' --arg id "${_id}" --arg field "${_field}") || return 1
            [ -n "${_file}" ] || continue
            _canonical=$(_cert_resolve_path "${_file}") || _canonical="${_file}"
            for _dest in "${_cert_artifacts[@]}"; do
                _canonical_dest=$(_cert_resolve_path "${_dest}") || _canonical_dest="${_dest}"
                if [[ "${_canonical}" = "${_canonical_dest}" || "${_file}" -ef "${_dest}" ]]; then
                    printf '%s\n' "${_id}"
                    continue 3
                fi
            done
        done
    done
    return 0
}

_cert_write_paths() {
    _cert_artifacts=()
    if [ "${_cert_target}" = cforigin ]; then
        [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ] || return 0
    else
        [ "${#_VLQUIC_ISSUE[@]}" -gt 0 ] || return 0
    fi
    _cert_artifacts=("${_CERT_DIR}/${_cert_domain}/fullchain.pem" "${_CERT_DIR}/${_cert_domain}/privkey.pem")
}

_cert_check_destination() {
    local _dest="$1" _path _links
    if [ -L "${_dest}" ] || { [ -e "${_dest}" ] && [ ! -f "${_dest}" ]; }; then
        log_error '签发目的地必须是普通文件，无法安全覆盖此路径'
        return 1
    fi
    [ -e "${_dest}" ] || return 0
    _links=$(stat -c '%h' -- "${_dest}") || return 1
    [ "${_links}" -eq 1 ] || { log_error '签发目的地有硬链接，无法安全回滚'; return 1; }
    _path=$(_cert_resolve_path "${_dest}") || return 1
    # mountinfo escapes whitespace and backslashes in mount point paths.
    _path=${_path//\\/\\134}
    _path=${_path// /\\040}
    _path=${_path//$'\t'/\\011}
    _path=${_path//$'\n'/\\012}
    if ! X2G_CERT_MOUNT_PATH="${_path}" awk '$5 == ENVIRON["X2G_CERT_MOUNT_PATH"] { found=1 } END { exit found }' /proc/self/mountinfo; then
        log_error '无法确认签发目的地可安全恢复，请使用普通文件路径'
        return 1
    fi
}

_cert_check_impact() {
    local _id _dest _enabled _saved_refs _draft_refs
    if [ -n "${_cert_domain:-}" ] && [ "$(st_get '.web.domain')" = "$_cert_domain" ]; then
        log_error "此域名已用于托管网站，请选择独立域名"; return 1
    fi
    _cert_affected=$(_cert_affected_inbounds "${_cert_target}" 0) || return 1
    if [ "${_cert_approved}" != '*' ]; then
        for _id in ${_cert_affected}; do
            _enabled=$(st_get '.[$id].enabled' --arg id "${_id}")
            if [ "${_enabled}" = true ] && [[ $'\n'${_cert_approved}$'\n' != *$'\n'"${_id}"$'\n'* ]]; then
                log_warn '可能受影响的入站已增加，请重新确认'
                return 75
            fi
        done
    fi
    if [ "$(jq -r '.acme_method' <<< "${_cert_draft}")" = manual_existing ]; then
        _saved_refs=$(jq -c '.cforigin | {cert, key}' <<< "${_G_STATE}") || return 1
        _draft_refs=$(jq -c '{cert, key}' <<< "${_cert_draft}") || return 1
        if [ "${_saved_refs}" != "${_draft_refs}" ]; then
            if [ "${_cert_approved}" = '*' ]; then
                log_error '已配置的证书文件由其他会话更新，请重新选择证书来源'
                return 1
            fi
            _cert_draft=$(jq -c --argjson refs "${_saved_refs}" '. + $refs' <<< "${_cert_draft}") || return 1
            log_warn '已配置的证书文件由其他会话更新，请确认沿用最新保存的文件'
            return 75
        fi
    fi
    for _dest in "${_cert_artifacts[@]}"; do
        # ACME may follow links or truncate a shared inode. The file snapshot
        # can restore a managed path, but cannot undo writes through these aliases.
        _cert_check_destination "${_dest}" || return 1
    done
}

_cert_apply_draft() {
    local _id _enabled _after _reload=''
    local -a _issue=()
    local -A _before=()
    for _id in ${_cert_affected}; do
        _before["${_id}"]=$(_cert_runtime_fingerprint "${_id}") || return 1
    done
    _enabled=$(st_get '.[$id].enabled' --arg id "${_cert_target}") || return 1
    st_set '.[$id] += $draft' --arg id "${_cert_target}" --argjson draft "${_cert_draft}" || return 1
    if [ "${_cert_target}" = cforigin ]; then
        _issue=("${_CFORIGIN_ISSUE[@]}")
    else
        _issue=("${_VLQUIC_ISSUE[@]}")
        _vlquic_check_ready plan || return 1
    fi
    if [ "${#_issue[@]}" -gt 0 ]; then
        _cert_stage='签发证书'
        "${_issue[@]}" || return 1
    fi
    _cert_stage='校验证书'
    if [ "${_cert_target}" = vlquic ]; then
        _vlquic_check_ready || return 1
    elif [ "${_enabled}" = true ]; then
        _cforigin_check_ready || return 1
    else
        _cforigin_check_origin_tls "${_cert_domain}" || return 1
    fi
    for _id in ${_cert_affected}; do
        _after=$(_cert_runtime_fingerprint "${_id}") || return 1
        [ "${_after}" != "${_before[${_id}]}" ] || continue
        if [ "${_id}" != "${_cert_target}" ]; then
            if [ "${_id}" = vlquic ]; then
                _vlquic_check_ready || return 1
            else
                _cforigin_check_origin_tls "$(st_get '.cforigin.domain')" || return 1
            fi
        fi
        if [ "$(st_get '.[$id].enabled' --arg id "${_id}")" = true ]; then _reload=force; fi
    done
    if [ "${_enabled}" = true ] || [ -n "${_reload}" ]; then
        _cert_stage='验证并重新加载 Xray'
        config_apply tls "${_reload}" || return 1
    fi
    if [ "${_cert_target}" = vlquic ] && [ "${_enabled}" = true ]; then
        _cert_stage='保存配置及防火墙'
        _commit_state_and_firewall
    else
        _cert_stage='保存配置'
        st_persist || { log_error 'state.json 写入失败'; return 1; }
    fi
}

module_cforigin_update_cert() { _module_update_certificate cforigin; }

_cert_read_draft() {
    local _G_STATE="${_G_STATE}"
    "$1_config_cert" || return 1
    _cert_draft=$(jq -c --arg id "$1" '.[$id] | {domain, cert, key, acme_method} +
        if $id == "cforigin" then {origin_tls} else {} end' <<< "${_G_STATE}")
}

_cert_preview() {
    local _cert_target="$1" _cert_domain="$2"
    local -a _cert_artifacts=()
    _cert_write_paths
    _cert_affected_inbounds "${_cert_target}" 1
}

_cert_submit_draft() {
    local _cert_target="$1" _cert_approved="${2-*}" _cert_domain _cert_affected='' _rc=0
    local _cert_stage='读取或保存证书配置' _cert_recovery='未应用变更'
    local -a _cert_artifacts=()
    _cert_domain=$(jq -er '.domain' <<< "${_cert_draft}") || return 1
    _cert_write_paths
    _transaction_run "更新 $(module_label "${_cert_target}") 证书" --check _cert_check_impact _cert_apply_draft || _rc=$?
    case "${_rc}" in
        75) return 75 ;;
        0) log_ok "${_cert_domain} 的证书配置已更新" ;;
        *) log_error "证书更新失败（${_cert_stage}）：${_cert_recovery}"; return 1 ;;
    esac
}

_module_update_certificate() {
    local _cert_draft
    local -a _VLQUIC_ISSUE=() _CFORIGIN_ISSUE=()
    _cert_read_draft "$1" && _cert_submit_draft "$1"
}

_cert_schedule_status() {
    local _tool _jobs _acme="${HOME}/.acme.sh/acme.sh"
    case "$1" in
        http01|dns_cf_token|dns_cf_key) ;;
        *) printf '  手动证书 · 由用户管理续期\n'; return 0 ;;
    esac
    if [ ! -x "$_acme" ]; then
        printf '  自动续期未确认 · acme.sh 不可用\n'
        return 0
    fi
    for _tool in crontab fcrontab; do
        _jobs=$("$_tool" -l 2>/dev/null) || continue
        if awk -v acme="$_acme" '
            /^[[:space:]]*#/ {next}
            { i = ($1 ~ /^@/ ? 2 : 6); gsub(/[\042\047]/,"",$i)
              if ($i == acme && $(i+1) == "--cron") found=1 }
            END {exit !found}' <<< "$_jobs"; then
            printf '  已发现 acme.sh 续期任务 · 执行结果未确认\n'
            return 0
        fi
    done
    printf '  自动续期未确认 · 未检测到可读的 acme.sh 定时任务\n'
}

# Argo tunnel integration
# ==============================================================================
# 核心设计：
#   - token/remote-managed tunnel：官方命令 cloudflared tunnel run（TUNNEL_TOKEN 环境变量）
#     token 仅存入 0600 env 文件；ingress 由 Cloudflare Zero Trust 远端配置管理。
#   - credentials/local-managed tunnel：官方命令 cloudflared tunnel --config tunnel.yml run
#     tunnel.yml 包含 tunnel ID、credentials-file 与本地 ingress。

# 生成 tunnel.yml（cred 模式：含 credentials-file）
_argo_gen_yml_cred() {
    local _domain="$1" _tid="$2" _cred="$3"
    # 校验所有字段，防止 YAML 注入
    local _port; _port=$(val_port "$(port_of argo)") || return 1
    val_domain "${_domain}" >/dev/null || return 1
    # tid 只允许 hex UUID 或 AccountTag（字母数字连字符）
    printf '%s' "${_tid}" | grep -qE '^[a-zA-Z0-9_-]{8,}$'         || { log_error "TunnelID 格式非法"; return 1; }
    local _new
    _new=$(printf 'tunnel: %s
credentials-file: %s

ingress:
  - hostname: %s
    service: http://localhost:%s
    originRequest:
      connectTimeout: 30s
      noTLSVerify: true
  - service: http_status:404
'         "${_tid}" "${_cred}" "${_domain}" "${_port}")
    local _cur; _cur=$(cat "${WORK_DIR}/tunnel.yml" 2>/dev/null || true)
    [ "${_cur}" = "${_new}" ] && return 0
    atomic_write_secret "${WORK_DIR}/tunnel.yml" "${_new}"         || { log_error "tunnel.yml 写入失败"; return 1; }
    log_ok "tunnel.yml 已更新 [cred] (${_domain} → localhost:${_port})"
}

# token 模式：不生成 tunnel.yml；采用 Cloudflare 官方 remote-managed tunnel token 运行方式。
# 本地脚本只能保存 token 和域名状态；ingress 应在 Cloudflare Zero Trust 远端配置为 http://localhost:<argo-port>。
_argo_gen_yml_token() {
    local _domain="$1" _token="$2"
    # token/remote-managed tunnel：不把 token 写入 tunnel.yml；token 仅写入 0600 env file。
    # 注意：cloudflared token 模式的 ingress 通常由 Cloudflare 远端配置管理；本地无法可靠覆盖 ingress。
    local _port; _port=$(val_port "$(port_of argo)") || return 1
    val_domain "${_domain}" >/dev/null || return 1
    printf '%s' "${_token}" | grep -qE '^[A-Za-z0-9=_-]{20,}$'         || { log_error "token 格式非法"; return 1; }
    rm -f -- "${WORK_DIR}/tunnel.yml" || return 1
    log_ok "token 模式已配置：token 保存于 ${_ARGO_ENV_FILE}；请在 Cloudflare Zero Trust 远端将 Public Hostname 服务指向 http://localhost:${_port}"
}

_argo_publish_local_origin() {
    local _domain=$1 _cred=$2 _tid
    jq . < "${_cred}" >/dev/null 2>&1 || { log_error "tunnel.json 格式不合法"; return 1; }
    _tid=$(jq -r 'if (.TunnelID? // "") != "" then .TunnelID elif (.AccountTag? // "") != "" then .AccountTag else empty end' "${_cred}" 2>/dev/null)
    [ -n "${_tid:-}" ] || { log_error "tunnel.json 缺少 TunnelID/AccountTag"; return 1; }
    case "${_tid}" in *$'\n'*|*'"'*|*"'"*|*':'*) log_error "TunnelID 含非法字符"; return 1;; esac
    _argo_gen_yml_cred "${_domain}" "${_tid}" "${_cred}" || return 1
}

_argo_prepare_fixed_tunnel_from_state() {
    if _argo_temporary; then _argo_quick_log_safe; return; fi
    local _domain _token _cred _cred_b64
    _domain=$(st_get '.argo.domain')
    case "${_domain:-}" in ''|null|*' '*|*'/'*|*$'\t'*)
        log_error "Argo 域名未配置或格式不合法"
        return 1 ;;
    esac
    printf '%s' "${_domain}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$' \
        || { log_error "Argo 域名格式不合法"; return 1; }

    _cred="${WORK_DIR}/tunnel.json"
    _cred_b64=$(st_get '.argo.cred_b64')
    if [ -n "${_cred_b64:-}" ] && [ "${_cred_b64}" != "null" ]; then
        printf '%s' "${_cred_b64}" | base64 -d > "${_cred}" 2>/dev/null \
            || { log_error "Argo JSON 凭证解码失败"; return 1; }
        chmod 600 "${_cred}" 2>/dev/null || true
    else
        _token=$(st_get '.argo.token')
        if [ -n "${_token}" ]; then
            val_argo_token "${_token}" >/dev/null || return 1
            _argo_gen_yml_token "${_domain}" "${_token}" || return 1
            rm -f -- "${_cred}" || return 1
            st_set '.argo.mode = "fixed"'
            return $?
        fi
    fi

    if [ -f "${_cred}" ]; then
        _argo_publish_local_origin "$_domain" "$_cred" || return 1
        st_set '.argo.token = null | .argo.mode = "fixed"' || return 1
    else
        log_error "Argo token 或 JSON 凭证缺失"
        return 1
    fi
}

argo_apply_fixed_tunnel_from_state() {
    _argo_prepare_fixed_tunnel_from_state || return 1
    svc_apply_tunnel || return 1
    svc_reload_daemon || return 1
    is_standalone || svc_exec_mut enable "${_SVC_TUNNEL}" || {
        log_error "Argo 服务启用失败"
        return 1
    }
    if [ "${1:-}" != credentials ]; then config_apply || return 1; fi
    _argo_activate_tunnel restart || return 1
    if [ "${1:-}" = credentials ]; then
        st_persist || return 1
    else
        _commit_state_and_firewall || return 1
    fi
    log_ok "隧道本地配置已同步"
}

_module_argo_update_domain_impl() {
    local _domain _old_domain _old_domain_json
    [ "$(st_get '.argo.enabled')" = "true" ] || { log_warn "请先启用 Argo"; return 1; }
    _old_domain=$(st_get '.argo.domain')
    _old_domain_json=$(printf '%s' "${_G_STATE}" | jq -c '.argo.domain' 2>/dev/null) \
        || { log_error "无法读取当前 Argo 域名"; return 1; }
    prompt "Argo 域名（回车保持 ${_old_domain}）: " _domain || return 1
    [ -n "${_domain:-}" ] || return 0
    case "${_domain}" in ''|*' '*|*'/'*|*$'\t'*) log_error "域名格式不合法"; return 1;; esac
    printf '%s' "${_domain}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$' \
        || { log_error "域名格式不合法"; return 1; }
    st_set '.argo.domain = $d' --arg d "${_domain}" || return 1
    argo_apply_fixed_tunnel_from_state || {
        st_set '.argo.domain = $d' --argjson d "${_old_domain_json}" || true
        log_error "固定隧道同步失败，已回滚 Argo 域名为 ${_old_domain}"
        return 1
    }
    config_print_nodes argo || true
}

_module_argo_update_auth_impl() {
    _argo_update_credential install_plan_argo_update_auth
}

module_argo_update_action() {
    local _argo_update_changed=1
    case "${1:-}" in
        protocol|auth_protocol|trojan_password|domain|auth)
            _transaction_run "更新 Argo" "_module_argo_update_$1"_impl || return 1
            [ "${_argo_update_changed}" -eq 0 ] || argo_check_health || true ;;
        *)
            log_error "未知 Argo 字段动作: ${1:-}"
            return 1
            ;;
    esac
}

module_argo_update_protocol() {
    module_argo_update_action protocol
}

module_argo_update_auth_protocol() {
    module_argo_update_action auth_protocol
}

module_argo_update_trojan_password() {
    module_argo_update_action trojan_password
}

module_argo_update_domain() {
    module_argo_update_action domain
}

module_argo_update_auth() {
    module_argo_update_action auth
}

argo_check_health() {
    local _domain _code
    _domain=$(_argo_domain) || return 1
    [ -n "${_domain:-}" ] && [ "${_domain}" != null ] || return 0
    log_step "Argo 域名探测（最长 15 秒）..."
    _code=$(curl -q -sS --max-time 15 --connect-timeout 5 \
        -o /dev/null -w '%{http_code}' "https://${_domain}/" 2>/dev/null) || true
    case "${_code}" in
        5??) log_warn "Argo 域名返回 HTTP ${_code}，请检查 Cloudflare 和 Tunnel 回源"; return 1 ;;
        [234]??) log_info "Argo 域名返回 HTTP ${_code}，请通过客户端确认节点连通" ;;
        *) log_warn "Argo 域名探测未收到 HTTP 响应"; return 1 ;;
    esac
}

module_argo_update_port() {
    local _port
    _menu_select_port tcp _port || return 1
    _transaction_run "更新 Argo 回源端口" _module_argo_update_port_inner "${_port}" || return 1
    log_ok "Argo 回源端口已更新: ${_port}"
    config_print_nodes argo || true
}

_module_argo_update_port_inner() {
    st_set '.ports.argo = ($port|tonumber)' --arg port "$1" || return 1
    argo_apply_fixed_tunnel_from_state
}

# ==============================================================================

_argo_check_xhttp_auth() {
    local _auth
    _auth=$(st_get '.argo.auth_protocol') || return 1
    if [ "$_auth" = trojan ]; then
        log_error "当前入站认证为 Trojan，仅支持 WS；请先将入站认证改回 VLESS"
        return 1
    fi
}

_argo_read_transport() {
    local _current="$1" _output="$2" _option _transport
    echo ""
    printf "  ${C_GRN}1.${C_RST} WS
"
    printf "  ${C_GRN}2.${C_RST} XHTTP
"
    prompt "协议 (回车维持 ${_current}): " _option || return 1
    case "${_option:-}" in
        '') _transport="${_current}" ;;
        1) _transport=ws ;;
        2)
            _argo_check_xhttp_auth || return 1
            _transport=xhttp ;;
        *) log_error "无效选项，请按提示输入"; return 1 ;;
    esac
    printf -v "${_output}" '%s' "${_transport}"
}

_module_argo_update_protocol_impl() {
    local _old _new
    [ "$(st_get '.argo.enabled')" = true ] || { log_warn "请先选项 1 启用 Argo"; return 1; }
    _old=$(st_get '.argo.protocol')
    _argo_read_transport "${_old}" _new || return 1
    if [ "${_new}" = "${_old}" ]; then
        _argo_update_changed=0
        return 0
    fi
    st_set '.argo.protocol = $v' --arg v "${_new}" || return 1
    argo_apply_fixed_tunnel_from_state || return 1
    config_print_nodes argo || true
}

_module_argo_update_auth_protocol_impl() {
    _argo_update_credential install_plan_argo_update_auth_protocol
}

_argo_update_credential() {
    local _before="${_G_STATE}"
    [ "$(st_get '.argo.enabled')" = true ] || { log_warn "请先启用 Argo"; return 1; }
    "$@" || return 1
    if [ "${_G_STATE}" = "${_before}" ]; then
        _argo_update_changed=0
        return 0
    fi
    argo_apply_fixed_tunnel_from_state || return 1
    config_print_nodes argo || true
}

_module_argo_update_trojan_password_impl() {
    _argo_update_credential install_plan_argo_update_trojan_password
}

_argo_version() {
    [ -f "$1" ] && [ -x "$1" ] || return 1
    local _banner
    _banner=$("$1" --version 2>/dev/null) || return 1
    [[ $_banner =~ ^cloudflared[[:blank:]]+version[[:blank:]]+v?([0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

_argo_sync_apply() {
    local _src _temp _version
    if [ "${1:-}" = official ]; then
        platform_detect_arch || return 1
        _src=""
    else
        _src=$(type -P cloudflared) && _version=$(_argo_version "$_src") || return 1
    fi
    [ "$_TXN_PRE_TUNNEL_ACTIVE" != 2 ] && [ ! -L "$ARGO_BIN" ] || return 1
    if [ "$_TXN_PRE_TUNNEL_ACTIVE" = 1 ]; then _uninstall_service_is_managed "$_SVC_TUNNEL" || return 1; fi
    if [ -z "$_src" ]; then
        local _rc=0
        _alpine_download_cloudflared update || _rc=$?
        [ "$_rc" != 3 ] || return 0
        [ "$_rc" = 0 ] || return 1
    else
        if [ -x "$ARGO_BIN" ] && cmp -s "$_src" "$ARGO_BIN"; then return 0; fi
        _transaction_snapshot_argo_binary || return 1
        _temp=$(mktemp "$WORK_DIR/.argo.XXXXXX") || return 1
        cp -- "$_src" "$_temp" && chmod 755 "$_temp" && cmp -s "$_src" "$_temp" &&
            [ "$(_argo_version "$_temp")" = "$_version" ] && mv -fT -- "$_temp" "$ARGO_BIN" || {
            rm -f -- "$_temp"; return 1
        }
    fi
    if [ "$_TXN_PRE_TUNNEL_ACTIVE" = 1 ]; then _argo_activate_tunnel restart; fi
}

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

# Managed Xray install, uninstall and ownership lifecycle
# ==============================================================================
# Install and uninstall
# ==============================================================================
_install_detect_existing_xray() {
    is_standalone && return 1
    command -v systemctl >/dev/null 2>&1 && \
        systemctl list-unit-files 2>/dev/null | grep -qiE '^xray[^2]' && return 0
    [ -f /etc/init.d/xray ] && return 0
    command -v rc-service >/dev/null 2>&1 && rc-service xray status >/dev/null 2>&1 && return 0
    command -v rc-update  >/dev/null 2>&1 && rc-update show 2>/dev/null | grep -q '\bxray\b' && return 0
    local _wx; _wx=$(command -v xray 2>/dev/null || true)
    [ -n "${_wx:-}" ] && [ "${_wx}" != "${XRAY_BIN}" ] && return 0
    pgrep -x xray >/dev/null 2>&1 && return 0
    return 1
}

_install_check_port_conflicts() {
    local _display="${1:-}" _preview=preview _rules _rule _port _proto
    # 仅在同一确认页复用内置端口规则，每次仍重新检查系统占用。
    local _stamp='' _id
    if [ "${_preview_stamp+x}" = x ]; then
        _stamp=$(_plugin_snapshot_stamp) || return 1
        for _id in "${_PLUGIN_REGISTRY[@]}"; do
            _plugin_unchanged_builtin "$_id" || { _stamp=''; break; }
        done
    fi
    if [[ -n $_stamp && $_stamp == "${_preview_stamp:-}" ]]; then
        _rules=$_preview_rules
    else
        _rules=$(fw_desired_rules "${_preview}") || return 1
        if [[ -n $_stamp && $_display == preview ]]; then
            _preview_stamp=$_stamp
            _preview_rules=$_rules
        fi
    fi
    if [ "${_display}" = preview ]; then
        printf '  计划监听端口（端口/协议）\n'
    else
        log_step "检测端口冲突..."
    fi
    while IFS= read -r _rule; do
        [ -n "${_rule:-}" ] || continue
        _port=${_rule%/*}; _proto=${_rule#*/}
        _port_check_reserved "$_port" || return 1
        if [ "${_display}" = preview ]; then
            printf '    %s\n' "${_rule}"
        fi
        case "${_proto}" in
            tcp|udp) : ;;
            *) log_warn "未知端口协议: ${_rule}"; continue ;;
        esac
        if _port_mgr_in_use_proto "${_proto}" "${_port}"; then
            log_warn "${_proto^^}/${_port} 已被占用，相关模块可能无法启动"
        elif [ "$?" != 1 ]; then
            log_error "无法确认 ${_proto^^}/${_port} 是否空闲"
            return 1
        fi
    done <<EOF
${_rules}
EOF
    return 0
}

module_xray_install_core() {
    clear; log_title "══════════ 安装 Xray-2go ══════════"
    [ ! -L "$WORK_DIR" ] && mkdir -p -m 750 "$WORK_DIR" &&
        chmod u+rwx,g-w,o-rwx "$WORK_DIR" || return 1
    # 确保现有敏感文件权限正确
    [ -f "${STATE_FILE}" ]    && chmod 600 "${STATE_FILE}"    2>/dev/null || true
    [ -f "${_ARGO_ENV_FILE}" ] && chmod 600 "${_ARGO_ENV_FILE}" 2>/dev/null || true
    [ -f "${WORK_DIR}/tunnel.json" ] && chmod 600 "${WORK_DIR}/tunnel.json" 2>/dev/null || true

    # 刷新内置插件并重建注册表
    plugin_refresh_runtime || return 1

    _install_detect_existing_xray && {
        log_warn "检测到系统已存在 xray 相关组件"
        log_warn "将以隔离模式运行（服务名: ${_SVC_XRAY}）"
    }

    _install_check_port_conflicts || { log_error "端口冲突无法解决"; return 1; }

    download_xray || return 1
    _enc_prepare || return 1
    [ "$(st_get '.argo.enabled')" = "true" ] && {
        _transaction_snapshot_argo_binary || return 1
        download_cloudflared || return 1
    }

    if [ "$(st_get '.reality.enabled')" = "true" ]; then
        log_step "生成 Reality x25519 密钥对..."
        crypto_gen_reality_keypair || return 1
        local _sid
        _sid=$(crypto_gen_reality_sid) || return 1
        st_set '.reality.sid = $s' --arg s "$_sid" || return 1
    fi

    config_apply || return 1

    svc_apply_xray || return 1
    if [ "$(st_get '.argo.enabled')" = "true" ]; then
        _argo_prepare_fixed_tunnel_from_state && svc_apply_tunnel || return 1
    fi
    svc_reload_daemon || return 1

    platform_fix_time_sync
    fw_reconcile || return 1

    log_step "启动服务..."
    if ! svc_enable_start_verify "${_SVC_XRAY}" 8 required; then
        log_error "${_SVC_XRAY} 未正常运行，回滚"
        svc_exec_mut stop "${_SVC_XRAY}" 2>/dev/null || true
        return 1
    fi

    if [ "$(st_get '.argo.enabled')" = "true" ]; then
        if ! svc_enable_start_verify "${_SVC_TUNNEL}" 6 required; then
            log_error "${_SVC_TUNNEL} 未正常运行，回滚"
            svc_exec_mut stop "${_SVC_TUNNEL}" 2>/dev/null || true
            return 1
        fi
    fi

    log_info "网络调优未内置执行：为避免运行未签名第三方 root 脚本，请按需参考可信来源手动配置。"

    st_persist || { log_error "state.json 写入失败"; return 1; }
    if is_openrc; then
        if [ ! -e "${_HOSTS_BAK}" ]; then
            _install_hosts_pending=1
            lifecycle_apply_hosts_patch || { log_error 'localhost hosts 配置失败'; return 1; }
        fi
    fi
    return 0
}

module_xray_uninstall() {
    local _a; prompt "确定要卸载 xray2go？(y/N): " _a || return 1
    case "${_a:-n}" in y|Y) :;; *) log_info "已取消"; return 0;; esac
    command -v flock >/dev/null 2>&1 || { log_error "卸载需要 flock，以保护并发操作"; return 1; }
    case "${_G_INIT_SYS}" in systemd|openrc|standalone) ;; *) platform_detect_init || return 1 ;; esac
    with_lock _module_xray_uninstall_locked || return $?
    # 锁内可能在子进程执行。只在确认卸载成功后结束调用方的旧菜单。
    _uninstall_complete=1
    log_info '本次会话已结束。如需重装，请重新运行原安装入口。'
}

_uninstall_certificate_domains() {
    local _state
    [ -d "${_CERT_DIR}" ] && [ ! -L "${_CERT_DIR}" ] || return 0
    # 部分卸载可能已删除状态；仅真正缺失时跳过证书清理。
    if [ ! -e "${STATE_FILE}" ] && [ ! -L "${STATE_FILE}" ]; then return 0; fi
    if [ -L "${STATE_FILE}" ] || [ ! -f "${STATE_FILE}" ] ||
       ! _state=$(_st_read_object "${STATE_FILE}"); then
        log_error "无法从状态文件确认托管证书归属，已保留状态、备份及卸载入口，请修复后重试"
        return 1
    fi
    _managed_certificate_domains <<< "${_state}" | jq -r '.[]' || {
        log_error "无法读取托管证书清单，已保留状态、备份及卸载入口，请修复后重试"
        return 1
    }
}

_uninstall_managed_files() {
    local _module _path _domain _domains="${1-}"
    if [ "$#" -eq 0 ]; then
        _domains=$(_uninstall_certificate_domains) || return 1
    fi
    if [ -d "${PLUGIN_DIR}" ] && [ ! -L "${PLUGIN_DIR}" ]; then
        for _module in "${_BUILTIN_PLUGINS[@]}"; do
            _path="${PLUGIN_DIR}/${_module}.sh"
            if _plugin_is_managed_builtin "${_path}" "${_module}"; then
                rm -f -- "${_path}" || return 1
            fi
        done
    fi
    [ -n "${_domains}" ] && [ -d "${_CERT_DIR}" ] && [ ! -L "${_CERT_DIR}" ] || return 0
    while IFS= read -r _domain; do
        val_domain "${_domain}" >/dev/null 2>&1 || continue
        _path="${_CERT_DIR}/${_domain}"
        [ -d "${_path}" ] && [ ! -L "${_path}" ] || continue
        rm -f -- "${_path}/fullchain.pem" "${_path}/privkey.pem" || return 1
        rmdir -- "${_path}" 2>/dev/null || true
    done <<< "${_domains}"
}

# 0 模板及运行时归属确认；2 磁盘和运行时均确认不存在；1 归属不明。
# 完整历史模板匹配；只忽略模板落盘时可能省略的末尾换行。
# 缺失 unit（即使 init 仍缓存同名服务）、链接、自定义内容均不能证明归属。
_uninstall_service_is_managed() {
    if is_standalone; then
        local _status=0
        svc_status "$1" || _status=$?
        [ "$_status" -le 1 ]
        return $?
    fi
    local _name="$1" _resume="${2:-0}" _path _content _fragment _dropins _reload _exec _expected_exec _prefix
    local _init _load _active _rc=0
    if is_systemd; then
        _init=systemd; _path="${_SVC_SYSTEMD_DIR}/${_name}.service"
    elif is_openrc; then
        _init=openrc; _path="${_SVC_OPENRC_DIR}/${_name}"
        # OpenRC conf.d 可覆盖 command 等变量，存在时不推断运行时归属。
        [ ! -e "${_X2G_ROOT}/etc/conf.d/${_name}" ] && [ ! -L "${_X2G_ROOT}/etc/conf.d/${_name}" ] || return 1
    else
        return 1
    fi
    if [ ! -e "${_path}" ] && [ ! -L "${_path}" ]; then
        if [ "${_init}" = systemd ]; then
            while :; do
                _load=$(systemctl show --property=LoadState --value "${_name}.service" 2>/dev/null) || return 1
                _active=$(systemctl show --property=ActiveState --value "${_name}.service" 2>/dev/null) || return 1
                [ "${_active}" = inactive ] || return 1
                [ "${_load}" != not-found ] || return 2
                # 续卸载可刷新已停止且磁盘缺失的缓存，但不能据此认定服务受管。
                [ "${_resume}" -eq 1 ] && [ "${_load}" = loaded ] || return 1
                _resume=0
                _G_SYSD_DIRTY=1
                svc_reload_daemon || return 1
                [ ! -e "${_path}" ] && [ ! -L "${_path}" ] || return 1
            done
        else
            [ ! -e "${_X2G_ROOT}/var/run/${_name}.pid" ] && [ ! -L "${_X2G_ROOT}/var/run/${_name}.pid" ] || return 1
            [ ! -e "${_X2G_ROOT}/run/openrc/started/${_name}" ] || return 1
            if [ "${_name}" = "${_SVC_XRAY}" ]; then
                [ ! -e "${WORK_DIR}/xray.pid" ] && [ ! -L "${WORK_DIR}/xray.pid" ] || return 1
            fi
            rc-service "${_name}" status >/dev/null 2>&1 || _rc=$?
            [ "${_rc}" -eq 1 ] && return 2
        fi
        return 1
    fi
    [ -f "${_path}" ] && [ ! -L "${_path}" ] || return 1
    _content=$(< "${_path}")
    case "${_name}" in
        "$_SVC_WEB") [ "$_content" = "$("_svc_tpl_web_$_init")" ] || return 1 ;;
        "${_SVC_XRAY}") [ "${_content}" = "$("_svc_tpl_xray_${_init}")" ] ||
            { [ "$_init" = openrc ] && { [ "${_content}" = "$(_svc_tpl_xray_openrc_legacy)" ] || [ "$_content" = "$(_svc_tpl_xray_openrc legacy)" ]; }; } || return 1 ;;
        "${_SVC_TUNNEL}")
            if [ "${_init}" = systemd ]; then
                [ "${_content}" = "$(_svc_tpl_tunnel_systemd token)" ] ||
                    [ "${_content}" = "$(_svc_tpl_tunnel_systemd credentials)" ] || [ "${_content}" = "$(_svc_tpl_tunnel_systemd temporary)" ] || return 1
            else
                [ "${_content}" = "$(_svc_tpl_tunnel_openrc token)" ] ||
                    [ "${_content}" = "$(_svc_tpl_tunnel_openrc credentials)" ] || [ "${_content}" = "$(_svc_tpl_tunnel_openrc temporary)" ] || return 1
            fi ;;
        *) return 1 ;;
    esac
    if [ "${_init}" = systemd ]; then
        _reload=$(systemctl show --property=NeedDaemonReload --value "${_name}.service" 2>/dev/null) || return 1
        [ "${_reload}" = no ] || return 1
        _fragment=$(systemctl show --property=FragmentPath --value "${_name}.service" 2>/dev/null) || return 1
        _dropins=$(systemctl show --property=DropInPaths --value "${_name}.service" 2>/dev/null) || return 1
        [ "${_fragment}" = "${_path}" ] && [ -z "${_dropins}" ] || return 1
        # 与已匹配模板的 ExecStart 比较；不解释参数或展开 token。
        _expected_exec=${_content#*$'\n'ExecStart=}
        _expected_exec=${_expected_exec%%$'\n'*}
        _exec=$(systemctl show --property=ExecStart --value "${_name}.service" 2>/dev/null) || return 1
        _prefix="{ path=${_expected_exec%% *} ; argv[]=${_expected_exec} ; ignore_errors=no ; "
        [[ ${_exec} == "${_prefix}"*' }' ]] || return 1
        # 仅接受一条命令记录，且不允许参数冒充记录分隔符。
        _exec=${_exec#"${_prefix}"}
        _exec=${_exec%' }'}
        local _metadata_re='^start_time=\[[^;]*\] ; stop_time=\[[^;]*\] ; pid=[0-9]+ ; code=[^;]* ; status=[^;]*$'
        [[ ${_exec} != *[{}$'\n']* && ${_exec} =~ ${_metadata_re} ]] || return 1
    fi
}

_uninstall_script_is_managed() {
    local _path="$1" _header
    [ -f "${_path}" ] && [ ! -L "${_path}" ] || return 1
    _header=$(head -n 3 -- "${_path}") || return 1
    [ "${_header}" = $'#!/usr/bin/env bash\n# ==============================================================================\n# xray-2go — 插件化代理管理脚本' ] || return 1
    # 历史版本使用不带测试 root 的常量；不执行待识别脚本。
    grep -Eq '^readonly WORK_DIR="(\$\{_X2G_ROOT\})?/etc/xray2go"$' "${_path}" &&
        grep -Eq '^readonly SELF_DEST="(\$\{_X2G_ROOT\})?/usr/local/bin/xray2go"$' "${_path}" &&
        grep -Fqx 'svc_apply_xray() {' "${_path}" &&
        grep -Fqx 'main() {' "${_path}"
}

# 门禁不代表资源归属；重试仍须独立校验。
_uninstall_pending() {
    [ -e "${_UNINSTALL_PENDING}" ]
}

_uninstall_write_pending() {
    : > "${_UNINSTALL_PENDING}"
}

_uninstall_finish_locked() {
    local _remove_self="$1" _final_rc=0 _signal='' _traps
    # 清除标记后，要么删除入口，要么持锁恢复标记再交还信号。
    _traps=$(trap -p HUP INT TERM)
    trap '_signal=HUP' HUP
    trap '_signal=INT' INT
    trap '_signal=TERM' TERM
    if ! rm -f -- "${_UNINSTALL_PENDING}"; then
        log_error "卸载标记清理失败: ${_UNINSTALL_PENDING}"
        _final_rc=1
    elif [ -n "${_signal}" ]; then
        _final_rc=1
    elif [ "${_remove_self}" -eq 1 ] && ! rm -f -- "${SELF_DEST}"; then
        # rm 可能在 unlink 后被信号中断；入口已消失时不能再挂起卸载。
        if [ -e "${SELF_DEST}" ] || [ -L "${SELF_DEST}" ]; then
            log_error "管理脚本清理失败: ${SELF_DEST}"
            _final_rc=1
        fi
    fi
    if [ "${_final_rc}" -ne 0 ]; then
        if ! _uninstall_pending && ! _uninstall_write_pending; then
            log_error "无法恢复卸载标记: ${_UNINSTALL_PENDING}；请先恢复该标记"
        fi
        if [ "${_remove_self}" -eq 1 ]; then
            log_error "请处理后直接运行 ${SELF_DEST}，选择继续卸载以重试"
        fi
    fi
    trap - HUP INT TERM
    eval "${_traps}"
    if [ -n "${_signal}" ]; then kill -s "${_signal}" "${BASHPID}"; fi
    return "${_final_rc}"
}

# 先移除服务，再清理文件。中途退出时，状态仍在，下一次逐项核对剩余内容。
_web_uninstall() {
    is_standalone && return 0
    local _G_STATE _rc=0 _unit
    _unit=$(_web_unit) || return 1
    if [ ! -e "$_unit" ] && [ ! -L "$_unit" ] && [ ! -e "$_WEB_CONF" ] &&
       [ ! -L "$_WEB_CONF" ] && [ ! -e "$_WEB_PRIVATE" ] && [ ! -L "$_WEB_PRIVATE" ]; then
        return 0
    fi
    [ ! -L "$STATE_FILE" ] && _G_STATE=$(_st_read_object "$STATE_FILE") &&
        [ -n "$(st_get '.web.domain')" ] || return 1
    _uninstall_service_is_managed "$_SVC_WEB" "$_resume" || _rc=$?
    if [ "$_rc" = 0 ]; then
        _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" || return 1
        [ "$1" = apply ] || return 0
        _svc_stop_and_disable "$_SVC_WEB" &&
            _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" &&
            _svc_remove_units "$_SVC_WEB" || return 1
    elif [ "$_rc" != 2 ] || [ "$_resume" != 1 ]; then
        return 1
    fi
    if [ -e "$_WEB_CONF" ] || [ -L "$_WEB_CONF" ]; then
        _web_config_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" || return 1
        [ "$1" != apply ] || rm -f -- "$_WEB_CONF" || return 1
    fi
    if [ -e "$_WEB_PRIVATE" ] || [ -L "$_WEB_PRIVATE" ]; then
        _web_binary_owned || return 1
        [ "$1" != apply ] || rm -f -- "$_WEB_PRIVATE" || return 1
    fi
    return 0
}

_module_xray_uninstall_locked() {
    local _s _ownership _domains _resume=0 _service_failed=0
    local _backup="${SELF_DEST}.bak" _remove_self=0
    local -a _managed_services=()
    mkdir -p "${WORK_DIR}" || return 1
    [ ! -f "${_UNINSTALL_PENDING}" ] || _resume=1
    _domains=$(_uninstall_certificate_domains) || return 1
    _uninstall_write_pending || return 1
    log_step "卸载中..."
    for _s in "${_SVC_XRAY}" "${_SVC_TUNNEL}"; do
        _ownership=0
        _uninstall_service_is_managed "${_s}" "${_resume}" || _ownership=$?
        [ "${_ownership}" -ne 2 ] || continue
        if [ "${_ownership}" -ne 0 ]; then
            log_warn "服务 ${_s} 归属未确认，已保留且未停止/禁用；保留配置、程序及卸载入口，请处理后重试"
            _service_failed=1
            continue
        fi
        _managed_services+=("${_s}")
    done
    _web_uninstall check || { log_error "无法确认托管网站归属，已保留文件及服务"; return 1; }
    # 所有服务边界确认后再停止服务或清理固定 artifact。
    [ "${_service_failed}" -eq 0 ] || return 1
    for _s in "${_managed_services[@]}"; do
        if ! _svc_stop_and_disable "${_s}"; then
            log_error "卸载未完成，请处理服务后重新无参数启动脚本，选择 1 继续卸载"
            _service_failed=1
        fi
    done
    [ "${_service_failed}" -eq 0 ] || return 1
    if ! fw_force_cleanup; then
        log_error "卸载未完成。请恢复防火墙后端后重新无参数启动脚本，选择 1 继续卸载"
        return 1
    fi

    for _s in "${_managed_services[@]}"; do
        _uninstall_service_is_managed "${_s}" || { log_warn "服务 ${_s} 归属变化，保留配置和卸载入口"; return 1; }
    done
    _web_uninstall apply || { log_error "托管网站卸载未完成，请检查后重试"; return 1; }
    _uninstall_managed_files "${_domains}" || return 1
    rm -f -- "${WORK_DIR}/xray.pid" "${_X2G_ROOT}/var/run/xray2go.pid" "${_X2G_ROOT}/var/run/tunnel2go.pid" \
        "${CONFIG_FILE}" "${CONFIG_FILE}".*.bak "${WORK_DIR}/config_failed.json" \
        "${STATE_FILE}" "${STATE_FILE}".*.bak "${_CONFIG_HASH_FILE}" \
        "${_ARGO_ENV_FILE}" "${_ACME_ENV_FILE}" "${WORK_DIR}/tunnel.yml" "${WORK_DIR}/quick.log" "${WORK_DIR}/tunnel.json" \
        "${XRAY_BIN}" "${ARGO_BIN}" || return 1
    for _s in "${_managed_services[@]}"; do
        if _uninstall_service_is_managed "${_s}"; then
            _svc_remove_units "${_s}" || return 1
        else
            log_warn "服务 ${_s} 归属已无法确认，保留 unit 和卸载入口"
            return 1
        fi
    done
    # 上次可能已删除 unit，但 daemon-reload 失败；重试仍须完成刷新。
    if is_systemd; then _G_SYSD_DIRTY=1; svc_reload_daemon || return 1; fi
    lifecycle_rollback_sysctl || return 1
    lifecycle_rollback_hosts || return 1
    if [ -d "${HOME}/.cloudflared" ]; then log_info "已保留 ${HOME}/.cloudflared 中的独立 Tunnel 文件"; fi
    if shortcut_is_managed; then
        rm -f -- "${SHORTCUT}" || { log_error "快捷命令清理失败"; return 1; }
    fi
    if _uninstall_script_is_managed "${_backup}"; then
        rm -f -- "${_backup}" || { log_error "管理脚本清理失败: ${_backup}"; return 1; }
    elif [ -e "${_backup}" ] || [ -L "${_backup}" ]; then
        log_warn "脚本 ${_backup} 归属未确认，已保留"
    fi
    if _uninstall_script_is_managed "${SELF_DEST}"; then
        _remove_self=1
    elif [ -e "${SELF_DEST}" ] || [ -L "${SELF_DEST}" ]; then
        log_warn "脚本 ${SELF_DEST} 归属未确认，已保留"
    fi

    _uninstall_finish_locked "${_remove_self}" || return $?
    rmdir -- "${PLUGIN_DIR}" "${_CERT_DIR}" 2>/dev/null || true
    rmdir -- "${WORK_DIR}" 2>/dev/null || log_info "已保留 ${WORK_DIR} 中归属未确认的文件" || true
    log_ok "xray2go 卸载完成" || true
}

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

# Menu module actions and protocol updates
# ==============================================================================
module_update_port_action() {
    local _proto="${1:-}" _net="${2:-tcp}" _label_suffix="${3:-}"
    case "${_proto}" in
        ff|reality|vltcp|vlquic|socks|http|ss2022)
            _menu_update_port "${_proto}" "${_net}" "${_label_suffix}"
            ;;
        *)
            log_error "不支持统一端口更新的模块: ${_proto}"
            return 1
            ;;
    esac
}

_menu_read_listen() {
    local _input
    prompt "$1" _input || return 1
    if [ -n "${_input:-}" ]; then
        _input=$(val_listen_addr "${_input}") || return 1
    fi
    printf -v "$2" '%s' "${_input:-}"
}

_menu_warn_http_listen() {
    case "$1:$2" in
        http:0.0.0.0|http:::) log_warn "HTTP 代理为明文协议，请确认防火墙与网络边界" ;;
    esac
}

module_update_listen_action() {
    local _proto="${1:-}" _l _label
    case "${_proto}" in
        socks)  _label="SOCKS5" ;;
        http)   _label="HTTP 代理" ;;
        vltcp)  _label="VLESS-TCP" ;;
        vlquic) _label="VLESS-XHTTP-H3" ;;
        ss2022) _label="Shadowsocks 2022" ;;
        *)
            log_error "不支持统一监听地址更新的模块: ${_proto}"
            return 1
            ;;
    esac
    _menu_read_listen "新监听地址（0.0.0.0=所有，127.0.0.1=仅本地，回车保持）: " _l || return 1
    [ -n "${_l}" ] || return 0
    _module_update_listen_transaction "${_proto}" "${_l}" || return 1
    _menu_warn_http_listen "${_proto}" "${_l}"
    log_ok "${_label} 监听地址已更新: ${_l}"
    [ "$(st_get ".${_proto}.enabled")" = true ] && { config_print_nodes "${_proto}" || true; }
    return 0
}

module_reality_update_port() {
    module_update_port_action reality tcp
}

module_vltcp_update_port() {
    module_update_port_action vltcp tcp
}

module_ff_enable() {
    _module_enable_transaction ff _module_ff_enable_prepare
}

module_ff_disable() {
    _module_disable_transaction FreeFlow st_set '.ff.enabled = false | .ff.protocol = "none"' || return 1
    log_ok "FreeFlow 已禁用"
}

module_reality_enable() {
    [ -x "${XRAY_BIN}" ] || { log_error "xray 未就绪"; return 1; }
    _module_enable_transaction reality _module_reality_enable_prepare
}

module_reality_disable() {
    _module_disable_transaction Reality st_set '.reality.enabled = false' || return 1
    log_ok "Reality 已禁用"
}

module_vltcp_enable() {
    _module_enable_with_state '.vltcp.enabled = true' vltcp
}

module_vltcp_disable() {
    _module_disable_transaction VLESS-TCP st_set '.vltcp.enabled = false' || return 1
    log_ok "VLESS-TCP 已禁用"
}


module_socks_action() {
    local _action="${1:-}"
    case "${_action}" in
        enable)
            _module_enable_with_state '.socks.enabled = true' socks || return 1
            ;;
        disable)
            _module_disable_transaction SOCKS5 st_set '.socks.enabled = false' || return 1
            log_ok "SOCKS5 已禁用"
            ;;
        *)
            log_error "SOCKS5 不支持动作: ${_action}"
            return 1
            ;;
    esac
}

module_socks_enable() {
    module_socks_action enable
}

module_socks_disable() {
    module_socks_action disable
}

module_ss2022_enable() {
    _module_enable_transaction ss2022 _module_ss2022_enable_prepare
}

module_ss2022_disable() {
    _module_disable_transaction "Shadowsocks 2022" _ss2022_disable_state || return 1
    log_ok "Shadowsocks 2022 已禁用"
}

module_ss2022_uninstall() {
    _module_disable_transaction "Shadowsocks 2022" st_set '.ss2022.enabled = false | .ss2022.listen = "0.0.0.0" | .ss2022.method = "2022-blake3-aes-256-gcm" | .ss2022.key_mode = "single" | .ss2022.server_key = "" | .ss2022.user_key = "" | .ports.ss2022 = 8388' || return 1
    log_ok "Shadowsocks 2022 已卸载"
}

module_ss2022_update_port() {
    module_update_port_action ss2022 both "TCP/UDP"
}

module_ss2022_update_listen() {
    module_update_listen_action ss2022
}

module_ss2022_update_method() {
    _ss2022_select_method runtime
}

module_ss2022_regenerate_keys() {
    _module_ss2022_apply_credentials
}

module_http_action() {
    local _action="${1:-}"
    case "${_action}" in
        enable)
            case "$(st_get '.http.listen')" in
                0.0.0.0|::) log_warn "HTTP 代理为明文协议，当前监听所有接口，请确认防火墙与网络边界" ;;
            esac
            _module_enable_with_state '.http.enabled = true' http || return 1
            ;;
        disable)
            _module_disable_transaction "HTTP 代理" st_set '.http.enabled = false' || return 1
            log_ok "HTTP 代理已禁用"
            ;;
        *)
            log_error "HTTP 代理不支持动作: ${_action}"
            return 1
            ;;
    esac
}

module_http_enable() {
    module_http_action enable
}

module_http_disable() {
    module_http_action disable
}

module_cforigin_enable() {
    _module_enable_transaction cforigin _module_cforigin_enable_prepare || return 1
    cforigin_print_cloudflare_hint
}

module_cforigin_disable() {
    _module_disable_transaction "CF Origin" st_set '.cforigin.enabled = false' || return 1
    log_ok "CF Origin 已禁用"
}

module_ff_uninstall() {
    _module_disable_transaction FreeFlow st_set '.ff.enabled = false | .ff.protocol = "none" | .ff.path = "/" | del(.ff.heartbeat,.ff.xhttp,.ff.enc)' || return 1
    log_ok "FreeFlow 已卸载"
}

module_reality_uninstall() {
    local _default_sni
    _default_sni=$(jq -r '.reality.sni' <<< "$_STATE_DEFAULT") || return 1
    _module_disable_transaction Reality _reality_uninstall_prepare "$_default_sni" || return 1
    log_ok "Reality 已卸载"
}

module_vltcp_uninstall() {
    _module_disable_transaction VLESS-TCP _module_vltcp_uninstall_prepare || return 1
    log_ok "VLESS-TCP 已卸载"
}


module_socks_uninstall() {
    _module_disable_transaction SOCKS5 st_set '.socks.enabled = false | .socks.listen = "0.0.0.0" | .socks.user = "xray2go" | .socks.pass = "xray2go" | .ports.socks = 1080' || return 1
    log_ok "SOCKS5 已卸载"
}

module_socks_update_port() {
    module_update_port_action socks tcp
}

module_socks_update_listen() {
    module_update_listen_action socks
}

module_socks_update_auth() {
    local _en _user _pass _du
    _en=$(st_get '.socks.enabled')
    _du=$(st_get '.socks.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_user:-}${_pass:-}" ] || return 0
    _module_save_fields socks '
        (if $u == "" then . else .socks.user = $u end) |
        (if $p == "" then . else .socks.pass = $p end)
    ' --arg u "${_user:-}" --arg p "${_pass:-}" || return 1
    _user=$(st_get '.socks.user')
    log_ok "SOCKS5 账号已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes socks || true; fi
}


module_socks_update_user() {
    local _en _du _user
    _en=$(st_get '.socks.enabled')
    _du=$(st_get '.socks.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    _module_save_fields socks '.socks.user = $u' --arg u "${_user}" || return 1
    log_ok "SOCKS5 用户名已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes socks || true; fi
}

module_socks_update_pass() {
    local _en _pass
    _en=$(st_get '.socks.enabled')
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || return 0
    _module_save_fields socks '.socks.pass = $p' --arg p "${_pass}" || return 1
    log_ok "SOCKS5 密码已更新"
    if [ "${_en}" = "true" ]; then config_print_nodes socks || true; fi
}

module_http_uninstall() {
    _module_disable_transaction "HTTP 代理" st_set '.http.enabled = false | .http.listen = "0.0.0.0" | .http.user = "xray2go" | .http.pass = "xray2go" | .ports.http = 1081' || return 1
    log_ok "HTTP 代理已卸载"
}

module_http_update_port() {
    module_update_port_action http tcp
}

module_http_update_listen() {
    module_update_listen_action http
}

module_http_update_auth() {
    local _en _user _pass _du
    _en=$(st_get '.http.enabled')
    _du=$(st_get '.http.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_user:-}${_pass:-}" ] || return 0
    _module_save_fields http '
        (if $u == "" then . else .http.user = $u end) |
        (if $p == "" then . else .http.pass = $p end)
    ' --arg u "${_user:-}" --arg p "${_pass:-}" || return 1
    _user=$(st_get '.http.user')
    log_ok "HTTP 代理账号已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes http || true; fi
}

module_http_update_user() {
    local _en _du _user
    _en=$(st_get '.http.enabled')
    _du=$(st_get '.http.user')
    prompt "新用户名（回车保持 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    _module_save_fields http '.http.user = $u' --arg u "${_user}" || return 1
    log_ok "HTTP 代理用户名已更新: ${_user}"
    if [ "${_en}" = "true" ]; then config_print_nodes http || true; fi
}

module_http_update_pass() {
    local _en _pass
    _en=$(st_get '.http.enabled')
    prompt_secret "新密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || return 0
    _module_save_fields http '.http.pass = $p' --arg p "${_pass}" || return 1
    log_ok "HTTP 代理密码已更新"
    if [ "${_en}" = "true" ]; then config_print_nodes http || true; fi
}
module_vlquic_uninstall() {
    _module_disable_transaction VLESS-XHTTP-H3 st_set '.vlquic.enabled = false | .vlquic.listen = "0.0.0.0" | .vlquic.domain = "" | .vlquic.cert = "" | .vlquic.key = "" | .vlquic.acme_method = "manual" | del(.vlquic.xhttp)' || return 1
    log_ok "VLESS-XHTTP-H3 已卸载"
}

module_cforigin_uninstall() {
    _module_disable_transaction "CF Origin" st_set '.cforigin.enabled = false | .cforigin.domain = "" | .cforigin.protocol = "ws" | .cforigin.path = "/origin" | .cforigin.listen = "::" | .cforigin.edge_port = 443 | .cforigin.edge_h3 = false | .cforigin.xhttp = null | .cforigin.origin_tls = true | .cforigin.cert = "" | .cforigin.key = "" | .cforigin.acme_method = "manual" | .ports.cforigin = 28888 | del(.cforigin.heartbeat,.cforigin.edge_dual,.cforigin.http_port,.cforigin.https_port,.cforigin.enc,.cforigin.edge_tls,.cforigin.edge_address)' || return 1
    log_ok "CF Origin 已卸载"
}

module_vlquic_update_port() {
    module_update_port_action vlquic udp udp
}

module_cforigin_update_port() {
    local _np
    _menu_select_port tcp _np "新 Origin 回源端口（需与 Cloudflare Origin Rule 的 Destination Port 一致，回车随机）: " || return 1
    _commit_port_change cforigin "${_np}" || return 1
    log_warn "如果 Cloudflare Origin Rule 已手动配置，请同步确认 Destination Port Override = ${_np}"
    cforigin_print_cloudflare_hint
}

module_reality_update_transport() {
    local _en _net _nn
    _en=$(st_get '.reality.enabled')
    _net=$(st_get '.reality.network'); _net="${_net:-tcp}"
    [ "${_net}" = "tcp" ] && _nn="xhttp" || _nn="tcp"
    _module_save_fields reality '.reality.network = $n' --arg n "${_nn}" || return 1
    log_ok "传输方式已切换: ${_nn}"
    if [ "${_en}" = "true" ]; then config_print_nodes reality || true; fi
}

module_vltcp_update_listen() {
    module_update_listen_action vltcp
}

module_vlquic_update_listen() {
    module_update_listen_action vlquic
}

module_cforigin_update_protocol() {
    local _en _current _proto
    _en=$(st_get '.cforigin.enabled')
    _current=$(st_get '.cforigin.protocol')
    _cforigin_read_transport "回车保持 ${_current}" _proto || return 1
    [ -n "${_proto}" ] || return 0
    _cforigin_save_transport "${_proto}" _module_save_fields cforigin || return 1
    log_ok "CF Origin 协议已更新: $(st_get '.cforigin.protocol')"
    if [ "${_en}" = "true" ]; then config_print_nodes cforigin || true; fi
}


module_cforigin_update_domain() {
    local _en _domain
    _en=$(st_get '.cforigin.enabled')
    prompt "新域名（回车保持 $(st_get '.cforigin.domain')): " _domain || return 1
    [ -n "${_domain:-}" ] || return 0
    _domain=$(val_domain "${_domain}") || return 1
    _module_update_state_transaction "CF Origin 域名更新" _module_cforigin_save_domain "${_domain}" || return 1
    log_ok "CF Origin 域名已更新: ${_domain}"
    if [ "${_en}" = "true" ]; then cforigin_print_cloudflare_hint; fi
}
module_cforigin_update_path() {
    local _en _path _p _vp
    _en=$(st_get '.cforigin.enabled')
    _path=$(st_get '.cforigin.path')
    prompt "新 path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || return 0
    _vp=$(val_path "${_p}") || return 1
    _module_save_fields cforigin '.cforigin.path = $p' --arg p "${_vp}" || return 1
    log_ok "path 已更新: ${_vp}"
    if [ "${_en}" = "true" ]; then config_print_nodes cforigin || true; fi
}

module_cforigin_update_listen() {
    local _l
    _menu_read_listen "新监听地址（:: / 0.0.0.0 / 127.0.0.1，回车保持）: " _l || return 1
    [ -n "${_l}" ] || return 0
    _module_update_listen_transaction cforigin "${_l}" || return 1
    log_ok "监听地址已更新: ${_l}"
}

# Installation plan and wizard orchestration
# ==============================================================================
install_plan_reset_defaults() {
    local _uuid _reset _old=$_G_STATE
    _uuid=$(st_get '.uuid') || return 1
    if ! val_uuid "$_uuid" >/dev/null 2>&1; then
        _uuid=$(crypto_gen_uuid) || return 1
    fi
    # 重置内置方案，只保留身份、扩展插件的状态和端口。
    _reset=$(jq -c --argjson defaults "$_STATE_DEFAULT" --rawfile uuid <(printf '%s' "$_uuid") '
        def extras($known): with_entries(select(.key as $k | $known | has($k) | not));
        ((.ports // {}) | extras($defaults.ports)) as $ports
        | $defaults + extras($defaults) | .ports += $ports
        | .uuid = $uuid | .argo.enabled = false
    ' <<< "$_G_STATE") || return 1
    _G_STATE="$_reset"
    _st_track_managed_certificates || { _G_STATE=$_old; return 1; }
    _CFORIGIN_ISSUE=()
    _VLQUIC_ISSUE=()
}

reality_pick_default_tcp_port() {
    local _preferred=443 _fallback
    if port_mgr_in_use "${_preferred}"; then
        _fallback=$(port_mgr_random_proto tcp) || return 1
        log_warn "TCP/${_preferred} 已被占用，Reality 预设自动改用随机端口: ${_fallback}"
        printf '%s' "${_fallback}"
        return 0
    elif [ "$?" != 1 ]; then
        log_error "无法确认 TCP/${_preferred} 是否空闲"
        return 1
    fi
    printf '%s' "${_preferred}"
}

preset_apply_reality_tcp_default() {
    local _port _explicit_port=${1:-} _before=$_G_STATE _rc=0
    local -a _old_cf=("${_CFORIGIN_ISSUE[@]}") _old_vl=("${_VLQUIC_ISSUE[@]}")
    if install_plan_reset_defaults; then :; else _rc=$?; fi
    if [ -n "${_explicit_port:-}" ]; then
        if val_port "$_explicit_port" >/dev/null; then _port=$_explicit_port; else _rc=$?; fi
    else
        _port=$(reality_pick_default_tcp_port) || _rc=$?
    fi
    if [ "$_rc" != 0 ]; then
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
        return "$_rc"
    fi
    if st_set '
        .reality.enabled = true |
        .reality.network = "tcp" |
        .reality.sni = "addons.mozilla.org" |
        .ports.reality = ($p|tonumber) |
        .argo.enabled = false |
        .ff.enabled = false |
        .ff.protocol = "none" |
        .vltcp.enabled = false |
        .socks.enabled = false |
        .http.enabled = false |
        .vlquic.enabled = false |
        .cforigin.enabled = false
    ' --arg p "${_port}" ; then
        :
    else
        _rc=$?
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
        return "$_rc"
    fi
    if log_info "Reality 预设 · TCP ${_port}"; then
        return 0
    else
        _rc=$?
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
        return "$_rc"
    fi
}

install_plan_has_enabled_module() {
    local _name
    for _name in "${_PLUGIN_REGISTRY[@]}"; do
        plugin_call "${_name}" enabled >/dev/null && return 0
    done
    return 1
}

_install_plan_rows() {
    jq --arg view "$1" "$_EDGE_PROFILES"'
        . as $root | [
        (["1","argo","Argo"],["2","ff","FreeFlow"],["3","reality","Reality"],
         ["4","vltcp","VLESS-TCP"],["5","socks","SOCKS5"],["6","vlquic","XHTTP-H3"],
         ["7","cforigin","CF Origin"],["12","http","HTTP 代理"],["13","ss2022","SS2022"]) as $item |
        $item[1] as $m | $root[$m] as $v |
        select($view=="edit" or $v.enabled) |
        ["row",if $view=="edit" then $item[0] else "✓" end,$item[2],
            if $v.enabled then
                [$v.protocol // $v.network, "端口 \($root.ports[$m])",
                 (if $m=="argo" and $v.mode=="temporary" then "临时隧道" else $v.domain // $v.sni // $v.listen end),
                 (if $v.enc.enabled then "ENC" else null end),
                 (if ($m=="argo" or $m=="cforigin") then
                    ($root | edge_profiles($m) | edge_profile_text) else null end)]
                | map(select(.!=null and .!="")) | join(" · ")
            else "未启用" end]
        ]' <<< "$_G_STATE" | _workpage_ui_table
}

install_plan_render_summary() {
    if [ -n "$C_RST" ]; then clear; fi
    log_title "自定义安装计划"
    echo '  按编号配置入站，完成后选 11 预览'
    _install_plan_rows edit || return 1
    _hr
    _menu_print_action 8 "更新 UUID"
    _menu_print_action 9 "重置为初始安装计划" "${C_YLW}"
    _menu_print_action 10 "运行安装前检查"
    _menu_print_action 11 "预览并确认安装" "${C_GRN}"
    _menu_print_action 0 "取消安装并返回主菜单" "${C_PUR}"
    _hr
}

install_plan_argo_update_auth_protocol() {
    echo ""
    log_title "Argo 入站认证协议"
    printf "  ${C_GRN}1.${C_RST} VLESS ${C_YLW}[默认]${C_RST}\n"
    printf "  ${C_GRN}2.${C_RST} Trojan + WS + Argo\n"
    local _c
    prompt "请选择 (1-2，回车默认1): " _c || return 1
    case "${_c:-1}" in
        2)
            [ "$(st_get '.argo.protocol')" = "ws" ] || {
                log_error "Trojan Argo 当前仅支持 WS，请先将传输协议设为 WS"; return 1; }
            st_set '.argo.auth_protocol = "trojan"' || return 1
            argo_seed_trojan_password || return 1
            log_ok "Argo 入站认证已设置为 Trojan" ;;
        *)
            st_set '.argo.auth_protocol = "vless"' || return 1
            log_ok "Argo 入站认证已设置为 VLESS" ;;
    esac
}

install_plan_argo_update_trojan_password() {
    [ "$(st_get '.argo.auth_protocol')" = "trojan" ] || {
        log_error "当前 Argo 入站认证不是 Trojan，请先将入站认证设为 Trojan"; return 1; }
    local _cur _pw
    _cur=$(st_get '.argo.trojan_password')
    if trojan_password_is_valid "${_cur:-}"; then
        prompt_secret "Trojan 密码（回车保持当前，8-128 位 URL-safe 字符）: " _pw || return 1
    else
        prompt_secret "Trojan 密码（回车自动生成，8-128 位 URL-safe 字符）: " _pw || return 1
    fi
    if [ -z "${_pw:-}" ]; then
        trojan_password_is_valid "${_cur:-}" && { log_info "保持当前 Trojan 密码"; return 0; }
        _pw=$(crypto_gen_trojan_password) || { log_error "Trojan 密码生成失败"; return 1; }
        log_info "已生成独立 Trojan 密码"
    fi
    val_trojan_password "${_pw}" >/dev/null || return 1
    st_set '.argo.trojan_password = $p' --arg p "${_pw}" || return 1
    log_ok "Argo Trojan 密码已更新"
}

install_plan_argo_update_protocol() {
    local _old _new
    _old=$(st_get '.argo.protocol')
    _argo_read_transport "${_old}" _new || return 1
    [ "${_new}" != "${_old}" ] || return 0
    st_set '.argo.protocol = $v' --arg v "${_new}" || return 1
    log_ok "Argo 协议已设置为: ${_new}"
}

_install_plan_update_port() {
    local _module="$1" _transport="$2" _conflict="$3" _current _selected _label
    _label=$(module_label "${_module}")
    _current=$(port_of "${_module}") || return 1
    _menu_select_port "${_transport}" _selected "${_label} 端口（回车保持 ${_current}）: " \
        "${_current}" "${_conflict}" || return 1
    [ "${_selected}" != "${_current}" ] || return 0
    st_set '.ports[$id] = ($p|tonumber)' --arg id "${_module}" --arg p "${_selected}" || return 1
    log_ok "${_label} 端口已设置为: ${_selected}"
}

install_plan_argo_update_port() { _install_plan_update_port argo tcp confirm; }

install_plan_argo_update_domain() {
    local _domain _cur
    _cur=$(st_get '.argo.domain')
    prompt "Argo 域名（回车保持 ${_cur:-未配置}）: " _domain || return 1
    [ -n "${_domain:-}" ] || { log_info "保持 Argo 域名: ${_cur:-未配置}"; return 0; }
    case "${_domain}" in ''|*' '*|*'/'*|*$'	'*) log_error "域名格式不合法"; return 1;; esac
    printf '%s' "${_domain}" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$'         || { log_error "域名格式不合法"; return 1; }
    st_set '.argo.domain = $d' --arg d "${_domain}" || return 1
    log_ok "Argo 域名已设置为: $(st_get '.argo.domain')"
}

install_plan_argo_update_auth() {
    local _auth _json_b64 _tid
    prompt_secret "Argo 密钥 (token 或 JSON 内容，回车保持当前): " _auth || return 1
    [ -n "${_auth:-}" ] || { log_info "保持当前 Argo 密钥/凭证"; return 0; }
    if printf '%s' "${_auth}" | grep -q "TunnelSecret"; then
        printf '%s' "${_auth}" | jq . >/dev/null 2>&1 \
            || { log_error "JSON 凭证格式不合法"; return 1; }
        _tid=$(printf '%s' "${_auth}" | jq -r 'if (.TunnelID? // "") != "" then .TunnelID elif (.AccountTag? // "") != "" then .AccountTag else empty end' 2>/dev/null)
        [ -n "${_tid:-}" ] || { log_error "无法提取 TunnelID/AccountTag"; return 1; }
        case "${_tid}" in *$'\n'*|*'"'*|*"'"*|*':'*) log_error "TunnelID 含非法字符"; return 1;; esac
        _json_b64=$(printf '%s' "${_auth}" | base64 -w0 2>/dev/null) || { log_error "JSON 凭证编码失败"; return 1; }
        st_set '.argo.token = null | .argo.cred_b64 = $c | .argo.mode = "fixed"' --arg c "${_json_b64}" || return 1
        log_ok "Argo 安装计划已切换为 JSON 凭证模式"
    elif printf '%s' "${_auth}" | grep -qE '^[A-Za-z0-9=_-]{120,250}$'; then
        st_set '.argo.token = $t | .argo.cred_b64 = null | .argo.mode = "fixed"' --arg t "${_auth}" || return 1
        log_ok "Argo 安装计划已切换为 token 模式"
    else
        log_error "密钥格式无法识别"
        return 1
    fi
}

install_plan_argo_toggle_xpad() {
    [ "$(st_get '.argo.protocol')" = "xhttp" ] || { log_warn "Argo 当前不是 XHTTP，xPadding 不适用"; return 0; }
    _set_xpad_toggle argo || return 1
    log_ok "Argo 安装计划 xPadding: $(xpad_of argo)"
}

install_plan_ff_update_mode() {
    echo ""
    log_title "FreeFlow 传输协议"
    printf "  ${C_GRN}1.${C_RST} VLESS + WS
"
    printf "  ${C_GRN}2.${C_RST} VLESS + XHTTP (auto)
"
    local _c
    prompt "请选择 (1-2，回车默认1): " _c || return 1
    case "${_c:-1}" in
        1) st_set '.ff.enabled = true | .ff.protocol = "ws"' || return 1 ;;
        2) st_set '.ff.enabled = true | .ff.protocol = "xhttp"' || return 1 ;;
        *) log_error "无效选项，请按提示输入"; return 1 ;;
    esac
    log_ok "FreeFlow 协议已设置为: $(st_get '.ff.protocol')"
}

install_plan_ff_update_port() { _install_plan_update_port ff tcp warn; }

install_plan_ff_update_path() {
    local _path _p _vp2
    _path=$(st_get '.ff.path')
    prompt "FreeFlow path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || { log_info "保持 path: ${_path}"; return 0; }
    case "${_p}" in /*) :;; *) _p="/${_p}";; esac
    if ! _vp2=$(val_path "${_p}" 2>/dev/null); then
        log_error "path 格式不合法"; return 1
    fi
    st_set '.ff.path = $p' --arg p "${_vp2}" || return 1
    log_ok "FreeFlow path 已设置为: $(st_get '.ff.path')"
}

install_plan_ff_toggle_xpad() {
    [ "$(st_get '.ff.protocol')" = "xhttp" ] || { log_warn "FreeFlow 当前不是 XHTTP，xPadding 不适用"; return 0; }
    _set_xpad_toggle ff || return 1
    log_ok "FreeFlow 安装计划 xPadding: $(xpad_of ff)"
}

install_plan_reality_update_port() { _install_plan_update_port reality tcp warn; }

install_plan_reality_update_sni() {
    local _ds _sni
    _ds=$(st_get '.reality.sni')
    if [[ $_G_STATE == *'"site_port"'* ]]; then log_info "新 SNI 必须匹配本机网站证书"
    else log_info "第三方 SNI 请勿指向本机；复用本机网站请选择工作台的“目标网站”"; fi
    prompt "Reality 伪装 SNI（回车默认 ${_ds}）: " _sni || return 1
    [ -n "${_sni:-}" ] || { log_info "保持 Reality SNI: ${_ds}"; return 0; }
    _reality_site_apply 0 "$_sni" || return 1
    log_ok "Reality SNI 已设置为: $(st_get '.reality.sni')"
}

install_plan_reality_update_transport() {
    echo ""
    printf "  ${C_GRN}1.${C_RST} TCP + XTLS-Vision ${C_YLW}[默认]${C_RST}
"
    printf "  ${C_GRN}2.${C_RST} XHTTP + Reality (auto)
"
    local _nc
    prompt "Reality 传输方式 (1-2，回车默认1): " _nc || return 1
    case "${_nc:-1}" in
        2) st_set '.reality.network = "xhttp"'; log_info "已选：XHTTP + Reality" ;;
        *) st_set '.reality.network = "tcp"';   log_info "已选：TCP + XTLS-Vision" ;;
    esac || return 1
}

install_plan_reality_toggle_xpad() {
    [ "$(st_get '.reality.network')" = "xhttp" ] || { log_warn "Reality 当前不是 XHTTP，xPadding 不适用"; return 0; }
    _set_xpad_toggle reality || return 1
    log_ok "Reality 安装计划 xPadding: $(xpad_of reality)"
}

install_plan_vltcp_update_port() { _install_plan_update_port vltcp tcp warn; }

_install_plan_update_listen() {
    local _module="$1" _current _listen _label
    _label=$(module_label "${_module}")
    _current=$(st_get '.[$id].listen' --arg id "${_module}") || return 1
    _menu_read_listen "${_label} 监听地址（回车保持 ${_current}）: " _listen || return 1
    [ -n "${_listen}" ] || return 0
    st_set '.[$id].listen = $listen' --arg id "${_module}" --arg listen "${_listen}" || return 1
    _menu_warn_http_listen "${_module}" "${_listen}"
    log_ok "${_label} 监听地址已设置为: ${_listen}"
}

install_plan_vltcp_update_listen() { _install_plan_update_listen vltcp; }

install_plan_socks_update_port() { _install_plan_update_port socks tcp warn; }

install_plan_socks_update_listen() { _install_plan_update_listen socks; }

install_plan_socks_update_user() {
    local _du _user
    _du=$(st_get '.socks.user')
    prompt "SOCKS5 用户名（回车默认 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    st_set '.socks.user = $u' --arg u "${_user}" || return 1
    log_ok "SOCKS5 用户名已设置为: $(st_get '.socks.user')"
}

install_plan_socks_update_pass() {
    local _pass
    prompt_secret "SOCKS5 密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || { log_info "保持当前 SOCKS5 密码"; return 0; }
    st_set '.socks.pass = $p' --arg p "${_pass}" || return 1
    log_ok "SOCKS5 密码已更新"
}

install_plan_http_update_port() { _install_plan_update_port http tcp warn; }

install_plan_http_update_listen() { _install_plan_update_listen http; }

install_plan_http_update_user() {
    local _du _user
    _du=$(st_get '.http.user')
    prompt "HTTP 代理用户名（回车默认 ${_du}）: " _user || return 1
    _user="${_user:-${_du}}"
    st_set '.http.user = $u' --arg u "${_user}" || return 1
    log_ok "HTTP 代理用户名已设置为: $(st_get '.http.user')"
}

install_plan_http_update_pass() {
    local _pass
    prompt_secret "HTTP 代理密码（回车保持当前）: " _pass || return 1
    [ -n "${_pass:-}" ] || { log_info "保持当前 HTTP 代理密码"; return 0; }
    st_set '.http.pass = $p' --arg p "${_pass}" || return 1
    log_ok "HTTP 代理密码已更新"
}

install_plan_cforigin_update_protocol() {
    local _proto
    _cforigin_read_transport "回车默认 WS" _proto || return 1
    _cforigin_save_transport "${_proto:-ws}" st_set || return 1
    log_ok "CF Origin 协议已设置为: $(st_get '.cforigin.protocol')"
}

install_plan_cforigin_update_domain() {
    local _domain _cur
    _cur=$(st_get '.cforigin.domain')
    prompt "CF Origin 域名（回车保持 ${_cur:-未配置}）: " _domain || return 1
    [ -n "${_domain:-}" ] || { log_info "保持 CF Origin 域名: ${_cur:-未配置}"; return 0; }
    _domain=$(val_domain "${_domain}") || return 1
    st_set '.cforigin.domain = $d' --arg d "${_domain}" || return 1
    log_ok "CF Origin 域名已设置为: $(st_get '.cforigin.domain')"
}

install_plan_cforigin_update_path() {
    local _path _p _vp
    _path=$(st_get '.cforigin.path')
    prompt "CF Origin path（回车保持 ${_path}）: " _p || return 1
    [ -n "${_p:-}" ] || { log_info "保持 path: ${_path}"; return 0; }
    _vp=$(val_path "${_p}") || return 1
    st_set '.cforigin.path = $p' --arg p "${_vp}" || return 1
    log_ok "CF Origin path 已设置为: $(st_get '.cforigin.path')"
}

install_plan_cforigin_update_origin_port() {
    _install_plan_update_port cforigin tcp warn || return 1
    log_warn "如果 Cloudflare Origin Rule 已手动配置，请同步确认 Destination Port Override = $(port_of cforigin)"
}

install_plan_cforigin_update_listen() { _install_plan_update_listen cforigin; }

install_plan_cforigin_toggle_edge_h3() {
    [ "$(st_get '.cforigin.protocol')" = "xhttp" ] || { log_warn "CF Origin 当前不是 XHTTP，实验性客户端到 Cloudflare Edge HTTP/3 不适用"; return 0; }
    [ "$(st_get '.cforigin.edge_h3')" = "true" ]         && st_set '.cforigin.edge_h3 = false'         || st_set '.cforigin.edge_h3 = true' || return 1
    log_ok "实验性客户端到 Cloudflare Edge HTTP/3 已$( [ "$(st_get '.cforigin.edge_h3')" = "true" ] && printf '开启' || printf '关闭' )"
}

install_plan_cforigin_update_cert() {
    cforigin_config_cert || return 1
    log_ok "CF Origin 域名/证书计划已更新"
}

install_plan_vlquic_update_port() { _install_plan_update_port vlquic udp warn; }

install_plan_vlquic_update_listen() { _install_plan_update_listen vlquic; }

install_plan_vlquic_update_cert() {
    vlquic_config_cert || return 1
    log_ok "VLESS-XHTTP-H3 域名/证书配置已写入安装计划"
}

install_plan_ss2022_toggle() {
    if [ "$(st_get '.ss2022.enabled')" = "true" ]; then
        _ss2022_disable_state || return 1
        log_ok "Shadowsocks 2022 已禁用"
    else
        _module_ss2022_enable_prepare || return 1
        log_ok "Shadowsocks 2022 已启用"
    fi
}

install_plan_ss2022_update_port() { _install_plan_update_port ss2022 both warn; }

install_plan_ss2022_update_listen() { _install_plan_update_listen ss2022; }

install_plan_ss2022_update_method() {
    _ss2022_select_method install
}

install_plan_ss2022_regenerate_keys() {
    _ss2022_update_credentials install "$@" || return 1
    log_ok "安装计划 SS2022 密钥已重新生成"
}

install_plan_configure_uuid() {
    local _v
    prompt "新 UUID（回车自动生成）: " _v || return 1
    if [ -z "${_v:-}" ]; then
        _v=$(crypto_gen_uuid) || { log_error "UUID 生成失败"; return 1; }
        log_info "已生成 UUID"
    fi
    val_uuid "${_v}" >/dev/null || return 1
    st_set '.uuid = $u' --arg u "${_v}" || return 1
    log_ok "安装计划 UUID 已更新"
}

install_plan_validate() {
    local _enabled
    _enabled=$(st_get '[to_entries[] | select(.value|type=="object") |
        select((.value.enabled|tostring)=="true") | .key | select(test("^[a-z0-9_]+$"))] | join(" ")') || return 1
    install_plan_has_enabled_module || { log_error "安装计划无效：至少启用一个入站模块"; return 1; }

    if [[ " $_enabled " == *" argo "* ]]; then
        if ! _argo_temporary; then
            local _argo_domain
            _argo_domain=$(st_get '.argo.domain') || return 1
            val_domain "${_argo_domain}" >/dev/null || {
                log_error "Argo 域名未配置或格式不合法"; return 1;
            }
            val_argo_auth_state || return 1
        fi
        local _argo_auth
        _argo_auth=$(st_get '.argo.auth_protocol') || return 1
        case "${_argo_auth}" in
            vless) : ;;
            trojan)
                [ "$(st_get '.argo.protocol')" = "ws" ] || {
                    log_error "Trojan Argo 当前仅支持 WS 传输"; return 1; }
                local _trojan_password
                _trojan_password=$(st_get '.argo.trojan_password') || return 1
                [ -n "${_trojan_password:-}" ] || _trojan_password=$(st_get '.uuid') || return 1
                val_trojan_password "${_trojan_password}" >/dev/null || return 1 ;;
            *) log_error "Argo 入站认证协议非法"; return 1 ;;
        esac
        case "$(st_get '.argo.protocol')" in ws|xhttp) : ;; *) log_error "Argo 协议非法"; return 1 ;; esac
        val_port "$(port_of argo)" >/dev/null || return 1
    fi

    if [[ " $_enabled " == *" ff "* ]]; then
        case "$(st_get '.ff.protocol')" in ws|xhttp) : ;; *) log_error "FreeFlow 协议非法"; return 1 ;; esac
        val_port "$(port_of ff)" >/dev/null || return 1
        val_path "$(st_get '.ff.path')" >/dev/null || return 1
    fi

    if [[ " $_enabled " == *" reality "* ]]; then
        case "$(st_get '.reality.network')" in tcp|xhttp) : ;; *) log_error "Reality 传输方式非法"; return 1 ;; esac
        val_port "$(port_of reality)" >/dev/null || return 1
        val_domain "$(st_get '.reality.sni')" >/dev/null || return 1
        _reality_site_check || return 1
    fi

    if [[ " $_enabled " == *" vltcp "* ]]; then
        val_port "$(port_of vltcp)" >/dev/null || return 1
        val_listen_addr "$(st_get '.vltcp.listen')" >/dev/null || return 1
    fi

    if [[ " $_enabled " == *" socks "* ]]; then
        val_port "$(port_of socks)" >/dev/null || return 1
        val_listen_addr "$(st_get '.socks.listen')" >/dev/null || return 1
        [ -n "$(st_get '.socks.user')" ] || { log_error "SOCKS5 用户名不能为空"; return 1; }
    fi

    if [[ " $_enabled " == *" ss2022 "* ]]; then
        val_port "$(port_of ss2022)" >/dev/null || return 1
        val_listen_addr "$(st_get '.ss2022.listen')" >/dev/null || return 1
        _ss2022_validate_credentials "$(st_get '.ss2022.method')" "$(st_get '.ss2022.key_mode')" \
            "$(st_get '.ss2022.server_key')" "$(st_get '.ss2022.user_key')" || return 1
    fi

    if [[ " $_enabled " == *" http "* ]]; then
        val_port "$(port_of http)" >/dev/null || return 1
        val_listen_addr "$(st_get '.http.listen')" >/dev/null || return 1
        [ -n "$(st_get '.http.user')" ] || { log_error "HTTP 代理用户名不能为空"; return 1; }
        [ -n "$(st_get '.http.pass')" ] || { log_error "HTTP 代理密码不能为空"; return 1; }
    fi

    if [[ " $_enabled " == *" vlquic "* ]]; then
        val_port "$(port_of vlquic)" >/dev/null || return 1
        val_listen_addr "$(st_get '.vlquic.listen')" >/dev/null || return 1
        _vlquic_check_ready plan || return 1
    fi

    if [[ " $_enabled " == *" cforigin "* ]]; then
        _cforigin_check_ready plan || return 1
    fi

    if is_standalone && [ -n "${SERVER_PORT:-}" ]; then
        local _rules _rule
        _rules=$(fw_desired_rules preview) || return 1
        while IFS= read -r _rule; do
            _port_check_reserved "${_rule%/*}" || return 1
        done <<< "$_rules"
    fi
    log_ok "安装计划校验通过"
}

_install_issue_certs_and_start() {
    local _origin _quic
    _origin=$(st_get '.cforigin.enabled') || return 1
    _quic=$(st_get '.vlquic.enabled') || return 1
    if [ "$_origin" = true ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        "${_CFORIGIN_ISSUE[@]}" || return 1
    fi
    if [ "$_quic" = true ]; then
        _vlquic_apply_cert || return 1
    fi
    # H3 签发可能替换共用的 PEM，最后再检查 CF Origin。
    if [ "$_origin" = true ]; then
        _cforigin_check_ready || return 1
    fi
    module_xray_install_core
}

install_wizard_render() {
    log_title 'Xray-2go · 首次部署'
    _menu_print_action 1 '快速部署 Reality（VLESS TCP）'
    _menu_print_action 2 'VLESS Encryption（TCP + Vision）'
    _menu_print_action 3 'CDN 回源（WS / XHTTP + 加密）'
    _menu_print_action 4 '快速部署 Argo（临时 / 固定）'
    _menu_print_action 5 '自定义部署'
    _menu_print_action 0 '退出'
}
install_wizard_confirm() {
    local _preview_stamp='' _preview_rules=''
    local _c
    if [ -n "$C_RST" ]; then clear; fi; echo ""
    log_title "══ 确认部署 ══"
    _install_plan_rows confirm || { log_error '安装预览显示失败，已停止部署'; return 1; }
    if [ "$(st_get '.cforigin.enabled')" = true ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        printf '  CF-Origin 证书将在确认部署后签发。\n'
    fi
    if [ "$(st_get '.vlquic.enabled')" = true ] && [ "${#_VLQUIC_ISSUE[@]}" -gt 0 ]; then
        printf '  XHTTP-H3 证书将在确认部署后签发。\n'
    fi
    _hr
    printf "  ${C_YLW}安装前会再次执行完整校验；确认后才开始安装。${C_RST}\n"
    _install_check_port_conflicts preview || return 1
    prompt "确认开始部署？(y/N): " _c || return 1
    case "${_c:-}" in
        y|Y|yes|YES) install_execute_current_plan menu ;;
        *) log_info "已取消本次部署"; return 2 ;;
    esac
}

install_wizard_require_argo_domain() {
    local _domain
    while true; do
        _domain=$(st_get '.argo.domain')
        [ -n "${_domain}" ] && [ "${_domain}" != "null" ] && return 0
        install_plan_argo_update_domain || return 1
        _domain=$(st_get '.argo.domain')
        [ -n "${_domain}" ] && [ "${_domain}" != "null" ] && return 0
        log_error "Argo 域名是必填项，请重新输入"
    done
}

install_wizard_require_argo_auth() {
    local _token _cred
    while true; do
        _token=$(st_get '.argo.token')
        _cred=$(st_get '.argo.cred_b64')
        { [ -n "${_token}" ] && [ "${_token}" != "null" ]; } || { [ -n "${_cred}" ] && [ "${_cred}" != "null" ]; } && return 0
        install_plan_argo_update_auth || return 1
        _token=$(st_get '.argo.token')
        _cred=$(st_get '.argo.cred_b64')
        { [ -n "${_token}" ] && [ "${_token}" != "null" ]; } || { [ -n "${_cred}" ] && [ "${_cred}" != "null" ]; } && return 0
        log_error "Argo 凭证是必填项，请重新输入"
    done
}

_quick_deploy() {
    local _id=$1 _before=$_G_STATE _rc=0 _path _port=443
    local -a _old_cf=("${_CFORIGIN_ISSUE[@]}") _old_vl=("${_VLQUIC_ISSUE[@]}")
    if is_standalone && [ -n "${SERVER_PORT:-}" ] && [ "$_id" != argo ]; then
        prompt "平台分配给 $(module_label "$_id") 的 TCP 端口（不要填写 SSH 端口）: " _port || return 1
        val_port "$_port" >/dev/null && _port_check_reserved "$_port" || return 1
        _port_mgr_probe tcp "$_port" || _rc=$?
        [ "$_rc" = 1 ] || return 1
        _rc=0
    elif [ "$_id" = cforigin ]; then _port=80; fi
    if [ "$_id" = reality ]; then
        if is_standalone && [ -n "${SERVER_PORT:-}" ]; then
            preset_apply_reality_tcp_default "$_port" || return 1
        else
            preset_apply_reality_tcp_default || return 1
        fi
    else
        _path=$(_crypto_random_hex 12) || return 1
        install_plan_reset_defaults || _rc=$?
        if [ "$_rc" -eq 0 ]; then
            st_set '.[$m].enabled=true |
                .[$m].enc=(if $m=="argo" or $m=="cforigin" then
                    {enabled:true,auth:"x25519",mode:"random",vision:false} else {enabled:true} end) |
                if $m=="argo" then
                    .argo.mode="temporary"|.argo.path=$p|.argo.edge_tls=true|.argo.edge_dual=true|
                    .argo.http_port=80|.argo.https_port=443|.cfip=null
                else .ports[$m]=($port|tonumber) |
                    if $m=="cforigin" then
                        .cforigin += {origin_tls:false,edge_tls:false,edge_dual:true,http_port:80,https_port:443,edge_port:80,path:$p}
                    else . end end' --arg m "$_id" --arg p "/$_path" --arg port "$_port" || _rc=$?
        fi
    fi
    if [ "$_rc" -eq 0 ]; then
        _workpage "$_id" quick || _rc=$?
    fi
    if [ "$_rc" != 0 ]; then
        _G_STATE=$_before
        _CFORIGIN_ISSUE=("${_old_cf[@]}")
        _VLQUIC_ISSUE=("${_old_vl[@]}")
    fi
    return "$_rc"
}

install_wizard_menu() {
    local _c _menu_redraw _result _MENU_ACTION_PAUSES=1 _custom_started=0 _initial=$_G_STATE
    while true; do
        install_wizard_render
        _menu_redraw=0
        _result=0
        prompt "请选择部署方案 (0-5，回车选 1): " _c || { _menu_return_to_parent; return 0; }
        case "${_c:-1}" in
            1) _quick_deploy reality || _result=$? ;;
            2) _quick_deploy vltcp || _result=$? ;;
            3) _quick_deploy cforigin || _result=$? ;;
            4) _quick_deploy argo || _result=$? ;;
            5) if [ "$_custom_started" = 0 ]; then
                   install_plan_reset_defaults || return 1
                   _custom_started=1
               fi
               install_plan_menu || _result=$?
               [ "${_menu_redraw}" -eq 0 ] || continue ;;
            0) if [ "$_custom_started" = 1 ] && [ "$_G_STATE" != "$_initial" ]; then
                   prompt '放弃自定义安装计划？(y/N): ' _c || { log_warn '输入已结束，安装计划未保存'; return 0; }
                   [[ $_c = [yY] ]] || continue
                   _G_STATE=$_initial
                   _CFORIGIN_ISSUE=()
                   _VLQUIC_ISSUE=()
               fi
               return 0 ;;
            *) log_error "无效选项，请输入 0-5"; continue ;;
        esac
        if [ "${_result}" -ne 2 ]; then _pause; fi
        [ "${_result}" -ne 0 ] || return 0
    done
}

install_plan_menu() {
    local _result
    while true; do
        install_plan_render_summary || { log_error '安装计划显示失败，已停止编辑'; return 1; }
        local _c
        prompt "请选择操作 (0-13): " _c || { _menu_return_to_parent; return 0; }
        _result=0
        case "${_c:-}" in
            1) _workpage argo install || return 1; continue ;;
            2) _workpage ff install || return 1; continue ;;
            3) _workpage reality install || return 1; continue ;;
            4) _workpage vltcp install || return 1; continue ;;
            5) _workpage socks install || return 1; continue ;;
            6) _workpage vlquic install || return 1; continue ;;
            7) _workpage cforigin install || return 1; continue ;;
            8) install_plan_configure_uuid || true ;;
            9) if install_plan_reset_defaults; then log_info "安装计划已重置为初始状态"
               else log_error "重置失败，已保留安装计划"; fi ;;
            10) install_plan_validate || true ;;
            11) install_wizard_confirm && return 0
                _result=$? ;;
            12) _workpage http install || return 1; continue ;;
            13) _workpage ss2022 install || return 1; continue ;;
            0) _menu_return_to_parent; return 0 ;;
            *) log_error "无效选项，请输入 0-13" ;;
        esac
        if [ "${_result}" -ne 2 ]; then _pause; fi
    done
}

module_xray_install() {
    _require_first_deploy || return 1
    install_wizard_menu
}

install_execute_current_plan() {
    local _completion="${1:-cli}" _result _install_rc=0
    local _install_transaction=1 _install_hosts_pending=0
    command -v flock >/dev/null 2>&1 || { log_error "首次部署需要 flock，以保护并发操作"; return 1; }
    install_plan_validate || return 1
    local -a _cert_artifacts=()
    local _origin_enabled
    _origin_enabled=$(st_get '.cforigin.enabled') || return 1
    if [ "${_origin_enabled}" = true ] && [ "${#_CFORIGIN_ISSUE[@]}" -gt 0 ]; then
        local _domain="${_CFORIGIN_ISSUE[2]}"
        _cert_artifacts=("${_CERT_DIR}/${_domain}/fullchain.pem" "${_CERT_DIR}/${_domain}/privkey.pem")
    fi
    if _transaction_run "部署 Xray-2go" _install_issue_certs_and_start; then
        _CFORIGIN_ISSUE=()
        _VLQUIC_ISSUE=()
    else
        _install_rc=$?
    fi
    if [ "${_install_rc}" -ne 0 ]; then
        log_error "安装失败"
        return 1
    fi

    log_ok "══ 安装完成，服务已启动 ══"
    if is_standalone; then log_info "沙盒重启后请重新运行脚本，从维护菜单启动服务。"; fi
    if [ "$_completion" = menu ]; then
        log_info '在首页选择「查看节点」获取客户端配置。'
        cforigin_print_cloudflare_hint
        return 0
    fi
    if config_print_nodes; then
        log_info "复制上方对应节点的链接，在支持该协议及传输方式的客户端中选择从剪贴板导入。"
    else
        log_warn "暂未导出分享链接，请通过主菜单 1 重试，或按模块的连接参数手动配置客户端。"
    fi
    cforigin_print_cloudflare_hint
    log_info "请在自己的设备上启用该节点并访问一个网页，验证从客户端到服务器的连接。"
    if [ "$_completion" = interactive ]; then
        if prompt "已在客户端成功访问网页？(y/N): " _result && [[ "${_result:-}" == [yY] ]]; then
            log_ok "客户端连接已由你确认"
            return 0
        fi
    fi
    log_info "客户端连接待确认，可在主菜单 1 重新查看节点和连接提示。"
}

# Local state backup and restore operations
# ==============================================================================
readonly _LOCAL_BACKUP="$WORK_DIR/local-backup.json"
_backup_local() {
    local _ledger=/dev/null _snapshot _inbounds
    _st_check_disk_state && [ ! -L "$_LOCAL_BACKUP" ] && [ ! -L "$STATE_FILE" ] || return 1
    if [ -e "$_FW_PORTS_FILE" ]; then
        [ -f "$_FW_PORTS_FILE" ] && [ ! -L "$_FW_PORTS_FILE" ] || return 1
        _ledger=$_FW_PORTS_FILE
    fi
    local _G_STATE
    _G_STATE=$(_st_read_object "$STATE_FILE") && _st_normalize_schema || return 1
    _snapshot=$(jq -ce --rawfile ledger "$_ledger" --arg root "$WORK_DIR" '
        select(type=="object" and (.ports|type=="object")) |
        {format:1,root:$root,ledger:$ledger,state:del(.uuid,.reality.pvk,.reality.pbk,.reality.sid,
         .argo.token,.argo.cred_b64,.argo.trojan_password,.argo.enc,.cforigin.enc,.vltcp.enc,.reality.enc,.ff.enc,.ss2022.server_key,.ss2022.user_key,.http.pass,.socks.pass,
         ._managed_cert_domains)}' <<< "$_G_STATE") || return 1
    _restore_local_merge "$_snapshot" || { log_error '当前配置无法生成可恢复的本机备份，已保留原备份'; return 1; }
    plugin_refresh_runtime >/dev/null || { log_error '无法检查当前插件入站，已保留原备份'; return 1; }
    local _validation_state=$_G_STATE
    _G_STATE=$(jq 'del(.argo.enc,.cforigin.enc,.vltcp.enc,.reality.enc,.ff.enc)' <<< "$_G_STATE") || return 1
    if _inbounds=$(config_build_inbounds); then
        :
    else
        local _rc=$?
        _G_STATE=$_validation_state
        log_error '无法生成当前插件入站，已保留原备份'
        return "$_rc"
    fi
    _G_STATE=$_validation_state
    _config_inbounds_valid "$_inbounds" || {
        log_error '当前配置没有可恢复的入站，已保留原备份'
        return 1
    }
    atomic_write_secret "$_LOCAL_BACKUP" "$_snapshot"
}

_restore_local_read() {
    local _saved
    [ -e "$_LOCAL_BACKUP" ] || { log_error '未找到本机配置备份，请先在维护菜单选择 9 备份'; return 1; }
    [ -f "$_LOCAL_BACKUP" ] && [ ! -L "$_LOCAL_BACKUP" ] &&
        [ "$(stat -c '%u:%a:%h' "$_LOCAL_BACKUP")" = "$EUID:600:1" ] || { log_error '备份的归属、权限或链接不安全'; return 1; }
    _saved=$(_st_read_object "$_LOCAL_BACKUP") || { log_error '本机备份无法读取或结构损坏'; return 1; }
    _restore_local_merge "$_saved" || { log_error '备份与本机状态、端口或身份不兼容'; return 1; }
}

_restore_local_merge() {
    local _next
    # 只允许本机恢复。保留当前密钥、Tunnel 身份和归属记录，不导入旧规则所有权。
    _next=$(jq -ec --arg root "$WORK_DIR" -s '
        .[0] as $now | .[1] | select(.format==1 and .root==$root and (.ledger|type=="string")) |
        .state | select((.ports|type=="object") and (.ports|keys)==($now.ports|keys) and
            .web==$now.web and
            (.web==null or (.web.domain==.reality.sni and .web.port==.reality.site_port)) and
            (.reality.sni | type=="string" and length>0) and
            all(.ports[]; type=="number" and floor==. and .>0 and .<=65535) and
            .argo.domain==$now.argo.domain and .argo.mode==$now.argo.mode and .argo.enabled==$now.argo.enabled and
            .vlquic.cert==$now.vlquic.cert and .vlquic.key==$now.vlquic.key and
            .cforigin.cert==$now.cforigin.cert and .cforigin.key==$now.cforigin.key) |
        del(.uuid,.reality.pvk,.reality.pbk,.reality.sid,.argo.token,.argo.cred_b64,.argo.trojan_password,.argo.enc,.cforigin.enc,.vltcp.enc,.reality.enc,.ff.enc,
            .ss2022.server_key,.ss2022.user_key,.http.pass,.socks.pass,._managed_cert_domains) |
        ($now | del(.reality.site_port,.ff.heartbeat) |
            .argo |= del(.heartbeat,.edge_dual,.http_port,.https_port,.edge_tls,.edge_port,.edge_address) |
            .cforigin |= (del(.heartbeat,.edge_dual,.http_port,.https_port,.edge_tls,.edge_address) |
                .edge_port=443)) * .' <<< "$_G_STATE
$1") || return 1
    ( _G_STATE=$_next; _reality_site_port >/dev/null && _edge_validate ) || return 1
    _G_STATE=$_next
}

_restore_local_apply() {
    local _before=$_G_STATE _origin _domain _token _cred="$WORK_DIR/tunnel.json"
    [ -x "$XRAY_BIN" ] && [ ! -L "$XRAY_BIN" ] && _restore_local_read || return 1
    if [ "$(st_get '.reality.enabled')" = true ]; then _reality_site_check || return 1; fi
    local _id
    for _id in vlquic cforigin; do
        [ "$(st_get ".$_id.enabled")" = true ] || continue
        if [ "$_id" = cforigin ] && [ "$(st_get '.cforigin.origin_tls')" != true ]; then continue; fi
        _check_tls_certificate "$_id" "$(st_get ".$_id.domain")" "$(st_get ".$_id.cert")" "$(st_get ".$_id.key")" || return 1
    done
    _origin=$(jq -er -s 'if .[1].argo.enabled and .[0].ports.argo != .[1].ports.argo
        then .[1].argo.mode else "unchanged" end' <<< "$_before
$_G_STATE") || return 1
    if [ "$_origin" = unchanged ]; then _commit_inner; return; fi

    # 临时隧道的旧端口属于服务模板。必须用恢复前的状态核对归属。
    case "$_TXN_PRE_TUNNEL_ACTIVE" in 0|1) ;; *) log_error '请先确认 Tunnel 服务状态'; return 1 ;; esac
    ( _G_STATE=$_before; _uninstall_service_is_managed "$_SVC_TUNNEL" ) ||
        { log_error '无法确认原 Tunnel 服务归属，取消恢复'; return 1; }
    case "$_origin" in
        temporary)
            _argo_quick_log_safe && svc_apply_tunnel && svc_reload_daemon || return 1 ;;
        fixed)
            _token=$(st_get '.argo.token') || return 1
            [ -z "$_token" ] || { log_error '远端管理的 Tunnel 无法在本机同步回源端口，请先核对 Cloudflare 配置'; return 1; }
            _domain=$(st_get '.argo.domain') || return 1
            [ -f "$_cred" ] && [ ! -L "$_cred" ] && [ ! -L "$WORK_DIR/tunnel.yml" ] &&
                _argo_publish_local_origin "$_domain" "$_cred" || return 1 ;;
        *) return 1 ;;
    esac
    config_apply || return 1
    if [ "$_TXN_PRE_TUNNEL_ACTIVE" = 1 ]; then _argo_activate_tunnel restart || return 1; fi
    _commit_state_and_firewall
}

# Node catalog interaction and format export
# ==============================================================================
module_show_nodes() {
    module_show_action all
}

module_nodes_show() {
    if check_xray >/dev/null 2>&1; then
        config_print_nodes
        cforigin_print_cloudflare_hint
        return 0
    fi
    log_warn "Xray-2go 未安装或未运行"
    return 1
}

_menu_node_health() {
    case "${_MENU_STATE:-unknown}" in
        failed|stopped) printf '  可导出已保存配置，当前服务未运行。\n' ;;
        unknown) printf '  Xray 状态未知，以下节点根据已保存配置生成。\n' ;;
    esac
}

_argo_xhttp_mihomo_warn_differences() {
    local _outbound="${1:-}" _warnings
    [ -n "$_outbound" ] || _outbound=$(_argo_xhttp_export_json split) || return 1
    _warnings=$(jq -r "$_CLIENT_INPUT"'
        client_input | .stream as $stream |
        $stream.xhttpSettings.extra.downloadSettings as $down |
        [if $down.xhttpSettings.extra.xPaddingBytes != null and
             $down.xhttpSettings.extra.xPaddingBytes != $stream.xhttpSettings.extra.xPaddingBytes
         then "Mihomo 下行没有独立 Padding，会继承上行值" else empty end,
         if ([$down | .. | objects | select(has("sockopt"))] | length) > 0 then
             "Mihomo 下行没有独立 sockopt，拨号设置由上下行共享"
         else empty end,
         if ($down.xhttpSettings.extra.xmux | type) == "object" and
            ($stream.xhttpSettings.extra.xmux | type) != "object"
         then "Mihomo 1.19.34 下行复用设置需要上行同时提供 reuse-settings 才会启用管理器"
         else empty end] | .[]
    ' <<< "${_outbound}") || return 1
    [ -n "${_warnings}" ] || return 0
    while IFS= read -r _warning; do [ -z "${_warning}" ] || log_warn "${_warning}"; done <<< "${_warnings}"
}

_argo_xhttp_export_mihomo() {
    local _outbound="${1:-}"
    [ -n "${_outbound}" ] || _outbound=$(_argo_xhttp_export_json split) || return 1
    _render_split_mihomo "$_outbound"
}

_menu_node_formats() {
    local _node="$1" _choice _kind _input
    _kind="${_node_kinds[_node]}"
    _input="${_node_inputs[_node]}"
    if [ "${_kind}" = link ]; then
        log_title "${_node_names[_node]} · 分享链接"
        printf '%s\n' "${_node_links[_node]}"
        case ${_node_links[_node]} in
            *@127.*|*@\[::1\]:*) log_info '回环地址仅供本机使用，远程连接需要另行映射' ;;
        esac
        _pause
        return 0
    fi
    while true; do
        log_title "${_node_names[_node]}"
        _menu_node_health
        _menu_print_action 1 'Xray 出站 JSON'
        if [ "${_kind}" = split ]; then
            _menu_print_action 2 'Mihomo provider'
        else
            _menu_print_action 2 'Mihomo YAML'
        fi
        _menu_print_back
        prompt '选择格式 (0-2): ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _render_xray "$_input" || log_error '无法生成 Xray 出站' ;;
            2) if [ "${_kind}" = split ]; then
                   _argo_xhttp_mihomo_warn_differences "${_input}" || log_warn '无法检查 Mihomo 下行覆盖差异'
                   _render_split_mihomo "${_input}" || log_error '无法生成 Mihomo provider'
               else
                   _outbound_to_mihomo "${_node_names[_node]}" "${_input}" ||
                       log_error '无法生成 Mihomo YAML'
               fi ;;
            *) log_error '无效格式编号'; continue ;;
        esac
        _pause
    done
}

_menu_nodes() { _with_export_address _menu_nodes_inner "$@"; }

# 菜单独占这四个数组。按名称、URI、客户端输入、格式类型成组追加。
_menu_nodes_append() {
    (( $# > 0 && $# % 4 == 0 )) || return 1
    while (( $# )); do
        _node_names+=("$1")
        _node_links+=("$2")
        _node_inputs+=("$3")
        _node_kinds+=("$4")
        shift 4
    done
}

_menu_nodes_inner() {
    local _filter="${1:-}" _module _links _link _name _direct _choice _index _count _total _outbound
    local -a _node_names=() _node_links=() _node_inputs=() _node_kinds=() _unavailable=()
    local -a _candidates=()
    _plugin_candidates || return 1
    for _module in "${_candidates[@]}"; do
        [ -z "${_filter}" ] || [ "${_module}" = "${_filter}" ] || continue
        plugin_call "${_module}" enabled >/dev/null || continue
        if _edge_nodes_supported "$_module"; then
            _edge_nodes "$_module" menu _menu_nodes_append || _unavailable+=("$(module_label "$_module")")
            continue
        fi
        _direct=false
        case "${_module}" in
            ff) [ "$(st_get '.ff.protocol')" != xhttp ] || _direct=true ;;
            reality) [ "$(st_get '.reality.network')" != xhttp ] || _direct=true ;;
            vlquic) _direct=true ;;
        esac
        if [ "$_direct" = true ]; then
            _name=$(module_label "${_module}")
            if ! _outbound=$("_${_module}_xhttp_export_json" direct 2>/dev/null) ||
               ! _link=$(_xhttp_link_from_outbound "${_module}" "${_outbound}") ||
               ! _link=$(plugin_filter_links "${_module}" <<< "${_link}") || [ -z "${_link}" ]; then
                _unavailable+=("${_name}")
                continue
            fi
            _menu_nodes_append "$_name" "$_link" "$_outbound" direct || return 1
            continue
        fi
        _outbound=''
        if _plugin_has_capability "$_module" encryption && _enc_enabled "$_module"; then
            if ! _outbound=$(_enc_outbound "$_module") ||
                ! _links=$(_enc_link_from_outbound "$_module" "$_outbound" | plugin_filter_links "$_module") ||
                [ -z "$_links" ]; then
                _unavailable+=("$(module_label "$_module")")
                continue
            fi
        # 本轮已核对 enabled，单独捕获 link 的退出码后再过滤，失败时丢弃部分输出。
        elif ! _links=$(plugin_call "$_module" link 2>/dev/null) ||
             ! _links=$(plugin_filter_links "$_module" <<< "$_links" 2>/dev/null) ||
             [ -z "$_links" ]; then
            _unavailable+=("$(module_label "${_module}")")
            continue
        fi
        _count=0
        while IFS= read -r _link; do
            _count=$((_count + 1))
            _name="$(module_label "${_module}")"
            [ "${_count}" -eq 1 ] || _name+=" · ${_count}"
            if [ -n "$_outbound" ]; then
                _menu_nodes_append "$_name" "$_link" "$_outbound" direct || return 1
            else
                _menu_nodes_append "$_name" "$_link" "" link || return 1
            fi
        done <<< "${_links}"
    done
    _total=${#_node_links[@]}
    if [ "${#_unavailable[@]}" -gt 0 ]; then
        log_warn "无法生成节点，请检查必填配置和服务器地址：${_unavailable[*]}"
    fi
    if [ "${_total}" -eq 0 ]; then
        _menu_node_health
        [ "${#_unavailable[@]}" -ne 0 ] || log_info '没有已启用的入站'
        _pause
        return 0
    fi
    log_title '节点链接'
    _menu_node_health
    for _link in "${_node_links[@]}"; do _print_link "${_link}"; done
    if [ "${_total}" -eq 1 ]; then _menu_node_formats 0; return; fi
    while true; do
        log_title '节点高级格式'
        _menu_node_health
        for _index in "${!_node_names[@]}"; do
            _menu_print_action "$((_index + 1))" "${_node_names[_index]} · ${_node_links[_index]%%://*} · 已启用"
        done
        _menu_print_back
        prompt '选择节点 (0 返回): ' _choice || return 0
        if [ "${_choice}" = 0 ]; then return 0
        elif _menu_index_valid "${_choice}" "${_total}"; then
            _menu_node_formats "$((_choice - 1))"
        else
            log_error '无效节点编号'
        fi
    done
}

# XHTTP profiles, advanced settings and protocol workbench
# ==============================================================================
_unified_runtime_fn_or_plan() {
    local _runtime="$1" _plan_fn="$2"
    shift 2
    if [ "${_runtime}" -eq 1 ]; then
        "$@"
    else
        "${_plan_fn}"
    fi
}

_xhttp_validate_profile() {
    local _checked
    _checked=$(jq -ces '
        def require($path; condition):
            if condition then . else error("XHTTP 字段无效: " + $path) end;
        def checked(f): f as $_ | .;
        def only($allowed): type == "object" and (keys_unsorted - $allowed) == [];
        def port: type == "number" and floor == . and . >= 1 and . <= 65535;
        def bounds:
            if type == "number" then [., .]
            elif type == "string" and test("^[0-9]+(-[0-9]+)?$") then split("-") | map(tonumber)
            else [] end;
        def range($min): bounds as $v | ($v|length) > 0 and
            all($v[]; floor == . and . >= $min and . <= 2147483647) and $v[0] <= $v[-1];
        def xmux($path):
            require($path; only(["maxConcurrency","maxConnections","cMaxReuseTimes","hMaxRequestTimes","hMaxReusableSecs","hKeepAlivePeriod"])) |
            checked([to_entries[] | .key as $key | .value |
                require($path + "." + $key;
                    if $key == "hKeepAlivePeriod" then type == "number" and floor == . and . >= -1 and . <= 2147483647
                    else range(0) end)]) |
            require($path + ".maxConnections 与 " + $path + ".maxConcurrency 只能设置一项正值";
                ([.maxConcurrency, .maxConnections] | map(select((bounds | max // 0) > 0)) | length <= 1));
        def extra($path):
            require($path; type == "object") |
            require($path + ".downloadSettings（请改用 split.download）"; has("downloadSettings") | not) |
            checked((.xmux // {}) | xmux($path + ".xmux")) |
            require($path + ".xPaddingBytes"; if has("xPaddingBytes") then .xPaddingBytes | range(1) else true end) |
            require($path + ".scMaxEachPostBytes"; if has("scMaxEachPostBytes") then .scMaxEachPostBytes | range(1) else true end) |
            require($path + ".scMinPostsIntervalMs"; if has("scMinPostsIntervalMs") then .scMinPostsIntervalMs | . == -1 or range(0) else true end) |
            require($path + ".noGRPCHeader"; if has("noGRPCHeader") then .noGRPCHeader | type == "boolean" else true end);
        def download:
            require("split.download"; only(["address","port","network","security","tlsSettings","xhttpSettings","sockopt"])) |
            require("split.download.address"; (.address // "") | type == "string" and test("^[a-zA-Z0-9_.:\\[\\]-]*$")) |
            require("split.download.port"; .port == null or (.port | port)) |
            require("split.download.network"; (.network // "xhttp") == "xhttp") |
            require("split.download.security"; (.security // "tls") == "tls") |
            require("split.download.tlsSettings"; (.tlsSettings // {}) | type == "object" and (has("certificates") | not)) |
            require("split.download.sockopt"; (.sockopt // {}) | type == "object") |
            checked((.xhttpSettings // {}) |
                require("split.download.xhttpSettings"; only(["path","host","extra"])) |
                require("split.download.xhttpSettings.path"; (.path // "/argo") | type == "string" and startswith("/")) |
                require("split.download.xhttpSettings.host"; (.host // "") | type == "string") |
                checked((.extra // {}) | extra("split.download.xhttpSettings.extra")));
        (if length == 1 then .[0] else error("XHTTP 请输入一个 JSON 对象") end) |
        require("配置对象（允许 mode、server、client、split）"; only(["mode","server","client","split"])) |
        require("mode（auto、packet-up、stream-up 或 stream-one）"; .mode | IN(null,"auto","packet-up","stream-up","stream-one")) |
        checked(.server | if . == null then . else extra("server") end) |
        checked(.client | if . == null then . else extra("client") end) |
        checked(.split | if . == null then . else
            require("split（允许 port、mode、download）"; only(["port","mode","download"])) |
            require("split.port（1–65535 的整数）"; .port | port) |
            require("split.mode（auto、packet-up 或 stream-up）"; (.mode // "packet-up") | IN("auto","packet-up","stream-up")) |
            checked((.download // {}) | download) end)
    ' <<< "$1" 2>&1) || {
        case "${_checked}" in
            *': XHTTP '*) log_error "XHTTP ${_checked#*: XHTTP }" ;;
            *"parse error:"*) log_error "XHTTP JSON 语法无效" ;;
            *) log_error "无法校验 XHTTP JSON" ;;
        esac
        return 1
    }
    printf '%s\n' "${_checked}"
}

_xhttp_store_profile() {
    local _module="$1" _profile="$2" _old_split
    if [ "${_module}" = argo ]; then
        _argo_xhttp_check_profile_split "${_profile}" || return 1
        if jq -e '(.split | type) == "object" and .split.mode == null' <<< "${_profile}" >/dev/null; then
            _old_split=$(st_get '.argo.xhttp.split') || return 1
            _old_split=${_old_split:-null}
            _profile=$(jq -c --rawfile old <(printf '%s' "${_old_split}") '($old | fromjson) as $old |
                .split.mode = (if ($old | type) == "object" then ($old.mode // "packet-up") else "auto" end)
            ' <<< "${_profile}") || return 1
        fi
    fi
    st_set '.[$inbound_id].xhttp = $profile' --arg inbound_id "${_module}" --argjson profile "${_profile}"
}

_xhttp_apply_profile() {
    local _module="$1" _profile="$2"
    _xhttp_store_profile "${_module}" "${_profile}" || return 1
    if { [ "${_module}" = reality ] && [ "$(st_get '.reality.network')" != xhttp ]; } ||
       { [ "${_module}" = ff ] && [ "$(st_get '.ff.protocol')" != xhttp ]; }; then
        st_persist
    elif [ "$(st_get '.[$inbound_id].enabled' --arg inbound_id "${_module}")" = true ]; then
        _commit_inner
    else
        st_persist
    fi
}

_argo_xhttp_check_split_port() {
    local _port="$1" _old_port="$2"
    if [ "${_port}" = "$(port_of argo)" ] || [ "${_port}" = "$(port_of reality)" ]; then
        log_error "split.port：REALITY 上行端口 ${_port} 须与 Argo 回源和 Reality 端口不同"
        return 1
    fi
    [ "${_port}" != "${_old_port}" ] || return 0
    if port_mgr_in_use "${_port}"; then
        log_error "split.port：REALITY 上行端口已被占用（${_port}）"
        return 1
    elif [ "$?" != 1 ]; then
        log_error "split.port：无法确认 TCP/${_port} 是否空闲"
        return 1
    fi
}

_argo_xhttp_check_profile_split() {
    local _port _old_port=''
    _port=$(jq -r '.split.port // empty' <<< "$1") || return 1
    [ -n "${_port}" ] || return 0
    [ "$(st_get '.reality.enabled')" = true ] || { log_error "split.port：请先启用本机 Reality"; return 1; }
    if _argo_xhttp_split_active; then _old_port=$(st_get '.argo.xhttp.split.port'); fi
    _argo_xhttp_check_split_port "${_port}" "${_old_port}"
}

_xhttp_set_profile() {
    local _module="$1" _runtime="$2" _raw="$3" _profile=null _invalid _mode _label
    _label=$(module_label "${_module}")
    if [ "${_raw}" != null ]; then
        _profile=$(_xhttp_validate_profile "${_raw}") || return 1
        _invalid=$(jq -r --arg id "${_module}" '
            if $id != "argo" and has("split") then "split（仅 Argo 支持）"
            else ["server","client"][] as $side | (.[$side] // {}) | keys[] as $key |
                select($key | IN("path", "mode", "host", "extra", "xhttpModeH3")) | "\($side).\($key)"
            end
        ' <<< "${_profile}") || return 1
        [ -z "${_invalid}" ] || { log_error "${_label} XHTTP 保留字段: ${_invalid}"; return 1; }
        if [ "${_module}" != argo ]; then
            _mode=$(st_get '.[$id].xhttp.mode // "auto"' --arg id "${_module}") || return 1
            _profile=$(jq -ce --arg mode "${_mode}" '.mode //= $mode' <<< "${_profile}") || return 1
        fi
    fi
    if [ "${_runtime}" = 1 ]; then
        _transaction_run "更新 ${_label} XHTTP" _xhttp_apply_profile "${_module}" "${_profile}" || return 1
        log_ok "${_label} XHTTP 配置已保存"
    else
        _xhttp_store_profile "${_module}" "${_profile}" || return 1
        log_ok "${_label} XHTTP 已写入安装计划"
    fi
}

_argo_xhttp_set_profile() { _xhttp_set_profile argo "$@"; }

_argo_xhttp_render_status() {
    jq -r --rawfile server <(printf '%s' "$(_xhttp_server_extra argo)") --arg legacy "$(xpad_of argo)" '($server | fromjson) as $server |
        ((.client // {}) | .xmux // {}) as $xmux |
        "模式 \(.mode // "auto") · Padding \(
            if .server == null and $legacy == "true" then "旧版设置"
            else $server.xPaddingBytes // "Xray 默认" end)" +
        (if .server == null and $legacy == "true" and $server.xPaddingBytes != null then
            "（\($server.xPaddingBytes)）" else "" end),
        "XMUX \(if ($xmux | length) == 0 then "Xray 默认" else $xmux | tojson end)",
        (if .split == null then "上下行分离 已关闭"
         else "REALITY 上行 TCP \(.split.port) · \(.split.mode // "packet-up") / Cloudflare TLS 下行" end)
    ' <<< "$(st_get '.argo.xhttp // {}')"
}

_xhttp_edit_advanced() {
    local _module="$1" _runtime="$2" _current _draft
    _current=$(_xhttp_saved_profile "${_module}" | jq -c '. // {}') || return 1
    printf '当前 XHTTP JSON: %s\n' "${_current}"
    while prompt '编辑单行 JSON（可直接粘贴，回车或 0 返回）: ' _draft '' && [ -n "${_draft}" ]; do
        [ "${_draft}" != 0 ] || return 0
        if "_${_module}_xhttp_set_profile" "${_runtime}" "${_draft}"; then
            return 0
        fi
    done
}

_xhttp_edit_field() {
    local _module="$1" _runtime="$2" _field="$3" _label="$4" _raw _profile _server
    _server=$(_xhttp_server_extra "${_module}") || return 1
    while prompt "${_label}（空行返回）: " _raw '' && [ -n "${_raw}" ]; do
        _profile=$(_xhttp_saved_profile "${_module}" | jq -c '($server | fromjson) as $server |
            ($path | split(".")) as $field | (. // {}) |
            if $field[0] == "server" then .server //= $server
            elif $field[0] == "client" then .client //= {} | .client.xmux //= {}
            else . end |
            if $value == "-" and $path == "mode" and $inbound_id != "argo" then .mode = "auto"
            elif $value == "-" and $path != "split.port" then delpaths([$field])
            else setpath($field; if ($value | test("^[0-9]+$")) then $value | tonumber else $value end) end
        ' --arg inbound_id "${_module}" --arg path "${_field}" --rawfile value <(printf '%s' "${_raw}") --rawfile server <(printf '%s' "${_server}"))
        if "_${_module}_xhttp_set_profile" "${_runtime}" "${_profile}"; then
            return 0
        fi
    done
}

_xhttp_edit_common() {
    local _module="$1" _runtime="$2" _choice _field _label _last=6
    while true; do
        log_title "══ $(module_label "${_module}") XHTTP 常用参数 ══"
        "_${_module}_xhttp_render_status"
        _hr
        _menu_print_action 1 "传输模式"
        _menu_print_action 2 "Padding 字节范围"
        _menu_print_action 3 "XMUX 最大连接数"
        _menu_print_action 4 "XMUX 最大并发数"
        _menu_print_action 5 "XMUX 每连接请求数"
        _menu_print_action 6 "XMUX 连接复用时长（秒）"
        _menu_print_back
        prompt "请选择常用参数 (0-${_last}): " _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _field=mode; _label='auto、packet-up、stream-up 或 stream-one' ;;
            2) _field=server.xPaddingBytes; _label='Padding 字节数或范围，如 128-768' ;;
            3) _field=client.xmux.maxConnections; _label='最大连接数或范围' ;;
            4) _field=client.xmux.maxConcurrency; _label='最大并发数或范围' ;;
            5) _field=client.xmux.hMaxRequestTimes; _label='每连接请求数或范围，如 600-900' ;;
            6) _field=client.xmux.hMaxReusableSecs; _label='连接复用时长或范围，如 1800-3000' ;;
            *) log_error "无效选项，请按提示输入"; continue ;;
        esac
        _xhttp_edit_field "${_module}" "${_runtime}" "${_field}" "${_label}，输入 - 恢复该项默认值"
    done
}

_argo_split_summary() {
    local _port _mode
    _port=$(st_get '.argo.xhttp.split.port // empty')
    _mode=$(st_get '.argo.xhttp.split.mode // "packet-up"')
    if [ -n "${_port}" ]; then
        printf '已配置 · %s · TCP/%s' "${_mode}" "${_port}"
    else
        printf '未配置'
    fi
}

_argo_split_menu() {
    local _runtime="$1" _choice _saved _profile
    if [ "$(st_get '.argo.protocol')" != xhttp ] || [ "$(st_get '.argo.auth_protocol')" != vless ]; then
        log_warn '上下行分离需要 Argo VLESS XHTTP'
        return 1
    fi
    while true; do
        _saved=$(st_get '.argo.xhttp.split | type')
        log_title 'Argo / 上下行分离'
        printf '  %s\n' "$(_argo_split_summary)"
        if [ "${_saved}" = object ]; then
            _menu_print_action 1 '关闭上下行分离'
            _menu_print_action 2 '修改上行模式'
            _menu_print_action 3 '修改 REALITY 上行端口'
        else
            _menu_print_action 1 '启用上下行分离，设置 REALITY 上行端口'
        fi
        _menu_print_back
        prompt '选择分离设置: ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) if [ "${_saved}" = object ]; then
                   _profile=$(_xhttp_saved_profile argo | jq -c 'del(.split)')
                   _argo_xhttp_set_profile "${_runtime}" "${_profile:-null}" || true
               else
                   _xhttp_edit_field argo "${_runtime}" split.port 'REALITY 上行端口（独立于现有 Reality）'
               fi ;;
            2) [ "${_saved}" = object ] || { log_error '请先配置上下行分离'; continue; }
               _xhttp_edit_field argo "${_runtime}" split.mode '上行模式（auto、packet-up 或 stream-up）' ;;
            3) [ "${_saved}" = object ] || { log_error '请先配置上下行分离'; continue; }
               _xhttp_edit_field argo "${_runtime}" split.port 'REALITY 上行端口（独立于现有 Reality）' ;;
            *) log_error '无效分离设置' ;;
        esac
    done
}

_argo_xhttp_menu() {
    local _runtime="$1" _choice _profile
    if [ "$(st_get '.argo.protocol')" != xhttp ] || [ "$(st_get '.argo.auth_protocol')" != vless ]; then
        log_warn '高级设置需要 Argo VLESS XHTTP'
        return 1
    fi
    while true; do
        log_title 'Argo · 高级设置（XHTTP）'
        _argo_xhttp_render_status
        _hr
        _menu_print_action 7 '逐项编辑模式、Padding 和 XMUX'
        _menu_print_action 2 '编辑 Extra 与下行覆盖 JSON'
        _menu_print_action 1 '恢复默认模式和 Extra，保留分离配置'
        _menu_print_action 5 '恢复旧版 xPadding 配置'
        _menu_print_action 8 '切换旧版 xPadding'
        _menu_print_back
        prompt '选择高级设置: ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _profile=$(_xhttp_saved_profile argo | jq -c '. // {} | del(.mode) | .server={} | .client={}')
               _argo_xhttp_set_profile "${_runtime}" "${_profile}" || true ;;
            2) log_info 'JSON 字段：mode、server、client、split（port/mode/download）'
               _xhttp_edit_advanced argo "${_runtime}" ;;
            5) _profile=$(_xhttp_saved_profile argo | jq -c 'if .split then {split} else null end')
               _argo_xhttp_set_profile "${_runtime}" "${_profile}" || true ;;
            7) _xhttp_edit_common argo "${_runtime}" ;;
            8) _xhttp_legacy_padding argo "${_runtime}" ;;
            *) log_error '无效高级设置' ;;
        esac
    done
}

_xhttp_legacy_padding() {
    local _module="$1" _runtime="$2"
    if [ "$(st_get '.[$id].xhttp.server | type' --arg id "${_module}")" = object ]; then
        log_info '当前 Padding 由 Extra 管理。可编辑 Padding 或恢复旧版设置。'
        return 0
    fi
    _unified_runtime_fn_or_plan "${_runtime}" "install_plan_${_module}_toggle_xpad" \
        _menu_toggle_xpad "${_module}" "$(module_label "${_module}")"
}

unified_menu_argo() {
    _workpage argo "${1:-install}"
}

unified_menu_freeflow() {
    _workpage ff "${1:-install}"
}

unified_menu_reality() {
    _workpage reality "${1:-install}"
}

unified_menu_vltcp() {
    _workpage vltcp "${1:-install}"
}

unified_menu_vlquic() {
    _workpage vlquic "${1:-install}"
}

_reality_xhttp_set_profile() { _xhttp_set_profile reality "$@"; }
_ff_xhttp_set_profile() { _xhttp_set_profile ff "$@"; }
_vlquic_xhttp_set_profile() { _xhttp_set_profile vlquic "$@"; }

_ff_xhttp_render_status() { _xhttp_render_status_with_legacy_padding ff; }

_vlquic_xhttp_render_status() {
    jq -r '
        "  当前模式 \(.mode // "auto") · Padding \(.server.xPaddingBytes // "Xray 默认")",
        "  XMUX \(if (.client.xmux // {} | length) == 0 then "Xray 默认" else .client.xmux | tojson end) · HTTP/3 (UDP)"
    ' <<< "$(st_get '.vlquic.xhttp // {}')"
}

_reality_xhttp_render_status() { _xhttp_render_status_with_legacy_padding reality; }

_xhttp_render_status_with_legacy_padding() {
    local _module="$1" _server
    _server=$(_xhttp_server_extra "${_module}") || return 1
    jq -r --rawfile server <(printf '%s' "${_server}") --arg legacy "$(xpad_of "${_module}")" '($server | fromjson) as $server |
        "  当前模式 \(.mode // "auto") · Padding \(
            if .server == null and $legacy == "true" then "旧版设置"
            else $server.xPaddingBytes // "Xray 默认" end)",
        "  XMUX \(if (.client.xmux // {} | length) == 0 then "Xray 默认" else .client.xmux | tojson end)"
    ' <<< "$(st_get '.[$id].xhttp // {}' --arg id "${_module}")"
}

_cforigin_xhttp_set_profile() { _xhttp_set_profile cforigin "$@"; }

_cforigin_xhttp_render_status() {
    jq -r --arg edge_h3 "$(st_get '.cforigin.edge_h3')" '
        "  当前模式 \(.mode // "auto") · Padding \(.server.xPaddingBytes // "Xray 默认")",
        "  XMUX \(if (.client.xmux // {} | length) == 0 then "Xray 默认" else .client.xmux | tojson end)",
        "  Edge HTTP/3 \(if $edge_h3 == "true" then "已启用（实验性）" else "已关闭" end)"
    ' <<< "$(st_get '.cforigin.xhttp // {}')"
}

_direct_xhttp_menu() {
    local _module="$1" _runtime="$2" _transport="$3" _choice _mode _profile _input _label
    _label=$(module_label "${_module}")
    [ "${_transport}" = xhttp ] || { log_warn "请先选择 ${_label} 的 XHTTP 传输"; return 1; }
    while true; do
        log_title "${_label} · 高级设置（XHTTP）"
        "_${_module}_xhttp_render_status"
        _hr
        _menu_print_action 1 "选择传输模式"
        _menu_print_action 2 "编辑服务端和客户端 Extra JSON"
        case "${_module}" in
            ff|reality) _menu_print_action 3 '切换旧版 xPadding' ;;
            cforigin) _menu_print_action 3 '切换 Cloudflare Edge HTTP/3' ;;
        esac
        _menu_print_action 4 "恢复 auto 和默认 Extra"
        _menu_print_action 5 "逐项编辑常用参数"
        _menu_print_back
        prompt "选择高级设置: " _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1)
                while prompt '传输模式（1 stream-one，2 auto，3 packet-up，4 stream-up，0 返回）: ' _input; do
                    case "${_input}" in
                        1) _mode=stream-one; break ;;
                        2) _mode=auto; break ;;
                        3) _mode=packet-up; break ;;
                        4) _mode=stream-up; break ;;
                        0|'') continue 2 ;;
                        *) log_error '请输入 1–4 选择传输模式' ;;
                    esac
                done
                [ -n "${_input}" ] || return 0
                _profile=$(_xhttp_saved_profile "${_module}" | jq -c --arg mode "${_mode}" '.mode = $mode')
                "_${_module}_xhttp_set_profile" "${_runtime}" "${_profile}" || true ;;
            2)
                log_info 'JSON 字段: mode, server（入站 Extra）, client（客户端 Extra）'
                _xhttp_edit_advanced "${_module}" "${_runtime}"
                continue ;;
            3) case "${_module}" in
                   ff|reality) _xhttp_legacy_padding "${_module}" "${_runtime}" ;;
                   cforigin) _unified_runtime_fn_or_plan "${_runtime}" install_plan_cforigin_toggle_edge_h3 module_dispatch cforigin toggle_edge_h3 || true ;;
                   *) log_error '无效高级设置' ;;
               esac ;;
            4) "_${_module}_xhttp_set_profile" "${_runtime}" null || true ;;
            5) _xhttp_edit_common "${_module}" "${_runtime}"; continue ;;
            *) log_error "请输入 0–5 选择操作" ;;
        esac
    done
}

_cforigin_xhttp_menu() {
    _direct_xhttp_menu cforigin "$1" "$(st_get '.cforigin.protocol')"
}

unified_menu_cforigin() {
    _workpage cforigin "${1:-install}"
}

unified_menu_socks() {
    _workpage socks "${1:-install}"
}

unified_menu_ss2022() {
    _workpage ss2022 "${1:-install}"
}

unified_menu_http() {
    _workpage http "${1:-install}"
}

# Module workbench editing and snapshot-based actions
# ==============================================================================
# 仅忽略明确属于客户端的字段，其他变更仍走完整服务端校验。
_workpage_scope() {
    jq -ers --arg m "$1" '
        def server: del(.[$m].edge_address,.[$m].edge_port,.[$m].edge_tls,.[$m].edge_h3,
            .[$m].edge_dual,.[$m].http_port,.[$m].https_port);
        def tunnel: [.argo.enabled,.argo.mode,.argo.domain,.argo.token,.argo.cred_b64,.ports.argo];
        if (.[0]|server)==(.[1]|server) then "client"
        elif $m=="argo" and .[0].argo.mode=="fixed" and
            (.[0]|server|del(.argo.token,.argo.cred_b64))==(.[1]|server|del(.argo.token,.argo.cred_b64))
            then "credentials"
        elif $m=="argo" and (.[0]|tunnel)!=(.[1]|tunnel) then "tunnel"
        else "server" end' <<< "$2
$_G_STATE"
}

_workpage_enabled() {
    local _enabled
    if _enabled=$(st_get '.[$m].enabled | booleans' --arg m "$1") &&
       [[ $_enabled == true || $_enabled == false ]]; then
        printf '%s' "$_enabled"
    else
        log_error '无法读取入站启用状态，请检查配置后重试'
        return 1
    fi
}

_workpage_apply() {
    local _id="$1" _was="$2"
    local _enabled
    _enabled=$(_workpage_enabled "$_id") || return 1
    if [ "$_enabled" != true ]; then
        if [ "$_was" != true ]; then st_persist; return; fi
        if [ "$_id" = argo ]; then module_argo_disable_inner; return; fi
        _module_disable_commit_inner "$_id"
        return
    fi
    local _scope=server
    if [[ $_id == argo || $_id == cforigin ]]; then
        _scope=$(_workpage_scope "$_id" "$3") || return 1
        if [ "$_scope" = client ]; then st_persist; return; fi
    fi
    case "$_id" in
        reality) _module_reality_enable_prepare || return 1 ;;
        ss2022) _module_ss2022_enable_prepare || return 1 ;;
        cforigin) _module_cforigin_enable_prepare || return 1 ;;
        vlquic) _vlquic_check_ready || return 1 ;;
        ff) _module_ff_enable_prepare || return 1 ;;
    esac
    local _before_enc=$_G_STATE
    _enc_prepare || return 1
    if [[ $_scope == credentials && $_before_enc != "$_G_STATE" ]]; then _scope=tunnel; fi
    if [[ $_scope == tunnel || $_scope == credentials ]]; then
        if [ ! -x "$ARGO_BIN" ]; then
            _transaction_snapshot_argo_binary && download_cloudflared || return 1
        fi
        argo_apply_fixed_tunnel_from_state "$_scope"
    else
        _commit_inner
    fi
}

# 工作台专用 UI：宽度为终端显示列数；中日韩全角字符占两列，长值在值列续行。
_workpage_ui_width() {
    local _width=${1:-${COLUMNS:-}}
    if [ -z "$_width" ] && command -v tput >/dev/null 2>&1; then
        _width=$(tput cols 2>/dev/null) || _width=80
    fi
    [[ $_width =~ ^[0-9]{1,4}$ ]] || _width=80
    _width=$((10#$_width))
    [ "$_width" -ge 20 ] || _width=20
    [ "$_width" -le 88 ] || _width=88
    if [[ ${2:-} == style ]]; then
        _cols=$_width
    else
        printf '%s\n' "$_width"
    fi
}

# 同一组行既驱动键位解析，也驱动终端渲染。
readonly _WORKPAGE_TABLE='
        def clean: tostring | explode | map(if .<32 or (.>=127 and .<160) then 32 else . end) | implode;
        def cw:
            if .<768 then 1
            elif .<=879 or (.>=6832 and .<=6911) or
               (.>=7616 and .<=7679) or (.>=8400 and .<=8447) or
               (.>=65024 and .<=65039) or (.>=65056 and .<=65071) then 0
            elif (.>=4352 and .<=4447) or .==9001 or .==9002 or
                 (.>=11904 and .<=42191 and .!=12351) or (.>=44032 and .<=55203) or
                 (.>=63744 and .<=64255) or (.>=65040 and .<=65049) or
                 (.>=65072 and .<=65135) or (.>=65280 and .<=65376) or
                 (.>=65504 and .<=65510) or (.>=127744 and .<=129791) or
                 (.>=131072 and .<=262141) then 2 else 1 end;
        def width: [explode[] | cw] | add // 0;
        def pad($n): . + (" " * ([$n-width,0]|max));
        def wrap($n):
            if length * 2 <= $n then [.]
            else reduce explode[] as $c ({lines:[],line:"",w:0};
                ($c|cw) as $w |
                if .w+$w>$n then .lines += [.line] | .line=([$c]|implode) | .w=$w
                else .line+=([$c]|implode) | .w+=$w end) | .lines+[.line] end;
        def prose($prefix): clean | wrap($cols-($prefix|width))[] | $prefix+. ;
        .[] |
        if .[0]=="row" and $cols<40 then
            if .[1]!="键" then
                ("["+(.[1]|clean)+"] ") as $key |
                (.[2]|prose($key)), (.[3]|prose("    "))
            else empty end
        elif .[0]=="row" then
            (if $cols<60 then 4 else 5 end) as $kw |
            10 as $fw |
            ($kw+$fw+5) as $prefix |
            (.[1]|clean|"["+.+"]"|pad($kw)) as $key |
            (.[2]|clean|pad($fw)) as $field |
            (.[3]|clean|wrap($cols-$prefix)) | to_entries[] |
            if .key==0 then "  "+$key+" "+$field+"  "+.value else (" "*$prefix)+.value end
        elif .[0]=="rule" then "  "+("─"*($cols-4))
        elif .[0]=="title" then "", (.[1]|prose("  ")|$bold+.+$reset)
        elif .[0]=="section" then "", (.[1]|prose("  ")|$bold+.+$reset)
        elif .[0]=="warn" then (.[1]|prose("  ! "))
        elif .[0]=="notice" then (.[1]|prose("  > ")|$accent+.+$reset)
        elif .[0]=="primary" then (.[1]|prose("  ")|$accent+$bold+.+$reset)
        else (.[1]|prose("  ")) end
    '

# stdin: JSON 记录数组。row=["row",键,字段,值]；其余=[类型,文本]。
# 类型：title/status/notice/warn/section/primary/hint/rule；不输出状态中的控制字符。
_workpage_ui_table() {
    local -a _style=()
    _workpage_style "${1:-}"
    jq -r "${_style[@]}" "$_WORKPAGE_TABLE"
}

_workpage_style() {
    local _cols _accent='' _bold='' _reset=''
    _workpage_ui_width "${1:-}" style || return 1
    if [ -t 1 ] && [ -z "${NO_COLOR+x}" ]; then
        _accent=$C_CYN; _bold=$C_BOLD; _reset=$C_RST
    fi
    _style=(--argjson cols "$_cols" --arg accent "$_accent" --arg bold "$_bold" --arg reset "$_reset")
}

# 配置行：[类型, 显示编号, 字段, 当前值, 编辑动作]。维护键不参与编号。
_workpage_rows() {
    local _id=${1:-} _mode=${2:-} _dirty=${3:-} _notice=${4:-}
    local _filter='' _heading
    local -a _args=()
    if [[ ${5:-} == render ]]; then
        _args=(-r "${_style[@]}")
        _filter=' | (tojson, ('"$_WORKPAGE_TABLE"'))'
    fi
    module_label "$_id" heading || return 1
    jq "${_args[@]}" --arg m "$_id" --arg mode "$_mode" --arg dirty "$_dirty" \
        --arg heading "$_heading" --arg notice "$_notice" "$_EDGE_PROFILES"'
        def yn: if . then "开" else "关" end;
        def shown($fallback): if .==null or .=="" then $fallback else tostring end;
        . as $root | .[$m] as $v | .ports[$m] as $p |
        (if $m=="argo" or $m=="cforigin" then edge_profiles($m) else null end) as $edge |
        ($edge.mode=="fixed-dual") as $fixed_edge |
        ($v.enc.enabled | yn) as $e |
        (if $v.protocol=="ws" then "WebSocket" elif $v.protocol=="xhttp" then "XHTTP"
         else $v.protocol end) as $transport |
        [
        ["title",$heading+" · "+(if $mode=="quick" then "确认部署" else "配置工作台" end)],
        ["status",if $dirty!="" then "当前状态 · 待保存 · 草稿尚未应用"
            elif $mode=="runtime" then "配置已载入 · 尚无修改" else "当前状态 · 待确认 · 尚未部署" end],
        (if $notice!="" then ["notice",$notice] else empty end),
        (if $m=="http" then ["warn","HTTP 代理为明文 TCP 协议，请限制监听与访问范围"]
         elif $m=="vltcp" and ($v.enc.enabled|not) then ["warn","当前未加密，请仅在受信网络中使用"]
         elif $fixed_edge then
            ["warn","HTTP 明文入口暴露 Host 和路径，请检查 HTTPS 重定向"],
            (if $v.enc.enabled then empty else
                ["warn","未启用 VLESS 加密，HTTP 节点是明文 VLESS，需确认后生成"] end)
         elif $m=="argo" and $v.auth_protocol=="trojan" and $edge.profiles[0].tls==false then
            ["warn","明文入口暴露 Host 和路径，请检查 HTTPS 重定向"]
         else empty end),
        (if $m=="argo" and $v.mode=="temporary" then
            ["warn","临时域名可能随重启变化，变更后请重新导出"] else empty end),
        ["section","常用配置"], ["row","键","字段","当前值"],
        ["row","d","启用状态",($v.enabled|yn)],
        (if $m=="argo" then
            ["row","1","隧道",if $v.mode=="temporary" then "临时" else "固定" end],
            ["row","2","传输方式",$transport],
            (if $v.mode!="temporary" then ["row","7","域名",($v.domain|shown("待填写"))] else empty end),
            (if $v.auth_protocol=="trojan" then ["row","b","Trojan 密码","隐藏 · 选择此项修改"] else empty end)
         elif $m=="cforigin" then
            ["row","1","传输方式",$transport], ["row","2","域名",($v.domain|shown("待填写"))]
         elif $m=="reality" then
            ["row","1","传输",$v.network], ["row","2","端口",$p], ["row","3","SNI",$v.sni],
            ["row","4","VLESS 加密",$e]
         elif $m=="ff" then
            ["row","1","传输方式",$transport], ["row","2","端口",$p], ["row","4","VLESS 加密",$e]
         else
            ["row","2","端口",$p],
            (if $m=="vltcp" then ["row","-","传输","TCP"], ["row","4","VLESS 加密",$e]
             elif $m=="vlquic" then ["row","4","域名与证书",($v.domain|shown("待填写"))]
             elif $m=="ss2022" then ["row","4","算法",$v.method]
             else ["row","4","用户名",$v.user], ["row","5","密码","隐藏 · 选择此项修改"] end)
         end),
        (if $m=="argo" or $m=="cforigin" then
            (if $fixed_edge then ["row","-","节点入口",($edge | edge_profile_text)]
             elif $m=="argo" and $v.auth_protocol=="trojan" then
                ["row","4","客户端 TLS",($edge.profiles[0].tls|yn)],
                ["row","6","入口端口",$edge.profiles[0].port]
             else empty end),
            (if $m=="cforigin" then ["row","3","回源端口",$p], ["row","5","VLESS 加密",$e]
             elif $v.auth_protocol=="vless" then ["row","3","VLESS 加密",$e] else empty end)
         else empty end),
        (if ($m=="argo" or $m=="cforigin" or $m=="ff" or $m=="reality" or $m=="vltcp") and $v.enc.enabled==true then
            ["section","加密设置"],
            ["row","a","认证方式",($v.enc.auth // "mlkem768")],
            ["row","m","加密外观",($v.enc.mode // "native")],
            ["row","f","Vision",($v.enc.vision!=false|yn)],
            ["row","r","轮换参数","保存后旧客户端将失效"]
         else empty end),
        ["section","连接设置"],
        (if ($m=="argo" or $m=="cforigin" or $m=="ff") and $v.protocol=="ws" then ["row","w","WS 心跳",
            if ($v.heartbeat // 0)==0 then "关闭" else "\($v.heartbeat) 秒" end] else empty end),
        (if $m=="argo" then
            ["row","5","入口地址",($v.edge_address //
                (if $v.mode=="temporary" then "随临时域名" else $root.cfip // $v.domain // "随域名" end))],
            ["row","p","回源端口",$p],
            (if $v.mode!="temporary" then ["row","8","隧道凭证",
                if ($v.token // "")=="" then "待填写（隐藏）" else "已设置（隐藏）" end] else empty end),
            (if $v.protocol=="ws" and ($v.enc.enabled|not) then ["row","t","认证",$v.auth_protocol] else empty end),
            (if $v.protocol=="xhttp" and ($v.enc.enabled|not) then ["row","s","分离设置","编辑 XHTTP 上下行"] else empty end)
         elif $m=="cforigin" then
            ["row","7","入口地址",($v.edge_address|shown("随域名"))],
            ["row","8","路径",$v.path], ["row","9","回源证书",("TLS "+($v.origin_tls|yn))],
            ["row","l","监听",$v.listen],
            (if $v.protocol=="xhttp" and any($edge.profiles[]; .tls) then
                ["row","h","H3",($v.edge_h3|yn)] else empty end)
         elif $m=="reality" then ["row","5","目标网站","编辑目标网站"]
         elif $m=="ff" then ["row","3","路径",($v.path // "/")]
         else
            ["row","3","监听",$v.listen],
            (if $m=="ss2022" then
                ["row","-","密钥模式",if $v.key_mode=="dual" then "双密钥" else "单密钥" end],
                ["row","r","重置密钥","保存后旧客户端将失效"] else empty end)
         end),
        (if (($m=="argo" or $m=="cforigin" or $m=="ff") and $v.protocol=="xhttp")
             or ($m=="reality" and $v.network=="xhttp") or $m=="vlquic" then
            ["row","x","高级设置","XHTTP · 模式与 Extra"] else empty end)
        ]
        | reduce .[] as $r ({n:0,rows:[]};
            if $r[0]=="row" and $r[1]!="键" and $r[1]!="-" then
                .n+=1 | .n as $number | .rows += [["row",($number|tostring),$r[2],$r[3],$r[1]]]
            else .rows += [$r] end)
        | .rows + [
        (if $mode=="runtime" then
            ["section","维护操作"], ["hint","维护前请先保存或放弃草稿"], ["row","v","查看节点","查看 / 导出"],
            (if $m=="argo" then ["row","h","连接检查","检查隧道"], ["row","j","重启隧道","需确认中断"]
             elif $m=="reality" then ["row","k","重置密钥","REALITY · 旧客户端将失效"] else empty end),
            ["row","u","卸载","危险操作 · 需确认"]
         else empty end),
        ["rule"],
        ["primary",if $mode=="quick" then "回车部署"
            elif $mode=="install" then "回车加入计划" else "回车保存并应用" end],
        ["hint","0 返回（或 c）· 放弃修改需确认"]
        ]
    '"$_filter" <<< "$_G_STATE"
}

_workpage_render() {
    local -a _style=()
    local _page

    _workpage_style || { log_error '无法计算工作台终端样式'; return 1; }
    _page=$(_workpage_rows "$1" "$2" "${3:-}" "${4:-}" render) || { log_error '工作台内容生成失败'; return 1; }
    [[ $_page == *$'\n'* ]] || { log_error '工作台内容格式异常'; return 1; }
    # 交互循环保留第一行 JSON，终端只输出其后的格式化文本。
    if [[ ${5:-} == interactive ]]; then _rows=${_page%%$'\n'*}; fi
    printf '%s\n' "${_page#*$'\n'}"
}

# 编号和动作从同一份可见行记录解析，不接受旧编号或隐藏快捷键。
_workpage_action() {
    jq -er --arg key "$1" '
        .[] | select(.[0]=="row" and .[1]==$key and .[1]!="-" and .[1]!="键") |
        .[4] // .[1]'
}

_workpage_edit() {
    local _id=$1 _key=$2 _value _path _field
    case "$_id:$_key" in
        *:d)
            _value=$(_workpage_enabled "$_id") || return 1
            if [ "$_value" = true ]; then
                prompt '保存后停用该入站，确认？(y/N): ' _value || return 1
                [[ $_value = [yY] ]] || return 1
            fi
            if [ "$_id" = ss2022 ]; then install_plan_ss2022_toggle; return; fi
            if [ "$_id" = ff ] && [ "$(st_get '.ff.protocol')" = none ]; then
                _module_ff_enable_prepare; return
            fi
            st_set '.[$m].enabled |= not' --arg m "$_id" ;;
        cforigin:1|argo:2)
            prompt "1 WebSocket   2 XHTTP   0 返回: " _value || return 1
            case "$_value" in 1) _value=ws ;; 2) _value=xhttp ;; *) return 1 ;; esac
            if [ "$_id" = cforigin ]; then
                _cforigin_save_transport "$_value" st_set
            else
                if [ "$_value" = xhttp ]; then _argo_check_xhttp_auth || return 1; fi
                st_set '.argo.protocol=$n' --arg n "$_value"
            fi ;;
        cforigin:2) install_plan_cforigin_update_domain ;;
        cforigin:3) install_plan_cforigin_update_origin_port ;;
        cforigin:4|cforigin:6) return 1 ;;
        argo:4|argo:6)
            [ "$(st_get '.argo.auth_protocol')" = trojan ] || return 1
            if [ "$_key" = 4 ]; then _edge_toggle_tls argo; return; fi
            prompt '入口端口: ' _value && _edge_single_port_valid argo "$_value" &&
                st_set '.argo.edge_port=($p|tonumber)' --arg p "$_value" ;;
        cforigin:8) install_plan_cforigin_update_path ;;
        cforigin:l) install_plan_cforigin_update_listen ;;
        cforigin:h) install_plan_cforigin_toggle_edge_h3 ;;
        cforigin:7|argo:5)
            prompt '入口 IP 或域名，- 恢复默认: ' _value || return 1
            if [ "$_value" = - ]; then
                st_set 'del(.[$m].edge_address)' --arg m "$_id"
            else
                val_domain "$_value" >/dev/null 2>&1 || val_listen_addr "$_value" >/dev/null || return 1
                st_set '.[$m].edge_address=$v' --arg m "$_id" --arg v "$_value"
            fi ;;
        cforigin:5|argo:3|ff:4|reality:4|vltcp:4)
            if _enc_enabled "$_id"; then
                prompt '关闭 VLESS 加密会使原节点失效，确认？(y/N): ' _value || return 1
                [[ $_value = [yY] ]] || return 1
                st_set '.[$m].enc.enabled=false' --arg m "$_id"
            else
                _path=$(_crypto_random_hex 12) || return 1
                st_set 'if .[$m].enc==null then .[$m].enc={pending:true} else . end |
                    .[$m].enc.enabled=true |
                    if $m=="argo" then .argo.path //= ("/"+$p) else . end' --arg m "$_id" --arg p "$_path"
            fi ;;
        *:m)
            _enc_enabled "$_id" || return 1
            prompt '加密模式（1 native，2 random，3 xorpub）: ' _value || return 1
            case "$_value" in
                1|native) _value=native ;;
                2|random) _value=random ;;
                3|xorpub) _value=xorpub ;;
                *) log_error '无效的加密模式'; return 1 ;;
            esac
            local _next
            _next=$(jq -e --arg m "$_id" --arg mode "$_value" "$_ENC_CHECK"'
                .[$m].enc |= (
                    if has("decryption") or has("encryption") then
                        if valid_pair then .mode=$mode |
                            (.decryption,.encryption) |= (split(".") | .[1]=$mode | join("."))
                        else error("invalid") end
                    else .mode=$mode end)' <<< "$_G_STATE" 2>/dev/null) ||
                { log_error '已有加密参数不完整，无法切换模式'; return 1; }
            _G_STATE=$_next ;;
        *:f)
            _enc_enabled "$_id" || return 1
            prompt 'Vision 流控（y/n）: ' _value || return 1
            case "$_value" in
                y|Y|yes|YES) _value=true ;;
                n|N|no|NO) _value=false ;;
                *) log_error '请输入 y 或 n'; return 1 ;;
            esac
            st_set 'if .[$m].enc==null then .[$m].enc={} else . end | .[$m].enc.vision=$v' --arg m "$_id" --argjson v "$_value" ;;
        argo:w|ff:w|cforigin:w)
            [ "$(st_get '.[$m].protocol' --arg m "$_id")" = ws ] || {
                log_error 'WS 心跳仅适用于 WebSocket'; return 1; }
            prompt 'WS 心跳秒数（0-3600）: ' _value || return 1
            case "$_value" in ''|*[!0-9]*) log_error '请输入 0 到 3600 的整数'; return 1 ;; esac
            while [ "${#_value}" -gt 1 ] && [[ $_value == 0* ]]; do _value=${_value#0}; done
            [ "${#_value}" -le 4 ] && (( 10#$_value <= 3600 )) || {
                log_error '请输入 0 到 3600 的整数'; return 1; }
            st_set '.[$m].heartbeat=($v|tonumber)' --arg m "$_id" --arg v "$_value" ;;
        argo:1)
            prompt '1 临时隧道   2 固定隧道: ' _value || return 1
            case "$_value" in
                1) st_set '.argo.mode="temporary"' ;;
                2) st_set '.argo.mode="fixed"' ;;
                *) return 1 ;;
            esac ;;
        argo:7|argo:8)
            [ "$(st_get '.argo.mode')" != temporary ] || return 1
            if [ "$_key" = 7 ]; then install_plan_argo_update_domain; else install_plan_argo_update_auth; fi ;;
        argo:p) install_plan_argo_update_port ;;
        argo:t) install_plan_argo_update_auth_protocol ;;
        argo:b) install_plan_argo_update_trojan_password ;;
        argo:s) _argo_split_menu 0 ;;
        reality:1) install_plan_reality_update_transport ;;
        reality:3) install_plan_reality_update_sni ;;
        reality:5) _reality_site_menu 0 ;;
        ff:1) install_plan_ff_update_mode ;;
        ff:3) install_plan_ff_update_path ;;
        ss2022:4) install_plan_ss2022_update_method ;;
        ss2022:r)
            prompt '保存后旧客户端将失效，确认重置密钥？(y/N): ' _value || return 1
            [[ $_value = [yY] ]] && install_plan_ss2022_regenerate_keys ;;
        socks:4|http:4) "install_plan_${_id}_update_user" ;;
        socks:5|http:5) "install_plan_${_id}_update_pass" ;;
        *:2) "install_plan_${_id}_update_port" ;;
        *:3) "install_plan_${_id}_update_listen" ;;
        *:r|*:a)
            _enc_enabled "$_id" || return 1
            _value=$(st_get '.[$m].enc.auth // "mlkem768"' --arg m "$_id")
            if [ "$_key" = a ]; then
                prompt '1 ML-KEM-768   2 X25519: ' _value || return 1
                case "$_value" in 1) _value=mlkem768 ;; 2) _value=x25519 ;; *) return 1 ;; esac
            fi
            prompt '保存后旧客户端将失效，确认轮换？(y/N): ' _field || return 1
            [[ $_field = [yY] ]] || return 1
            st_set '.[$m].enc |= (del(.decryption,.encryption) + {enabled:true,auth:$v,pending:true})' --arg m "$_id" --arg v "$_value" ;;
        reality:x|ff:x|vlquic:x) _direct_xhttp_menu "$_id" 0 "$(st_get '.[$m].network // .[$m].protocol // "xhttp"' --arg m "$_id")" ;;
        *)
            if declare -F "_plg_${_id}_workpage_edit" >/dev/null; then
                plugin_call "$_id" workpage_edit "$_key"
            else
                log_error '无效选项'; return 1
            fi ;;
    esac
}

_workpage_ready() {
    local _id=$1
    local _enabled _port
    _enabled=$(_workpage_enabled "$_id") || return 1
    [ "$_enabled" = true ] || return 0
    _port=$(port_of "$_id") || return 1
    _port_check_reserved "$_port" || return 1
    if [[ $_id == argo || $_id == cforigin ]]; then
        _edge_validate "$_id" || return 1
    elif [ "$_id" = ff ] && _enc_enabled ff; then
        case "$(st_get '.ff.protocol')" in
            ws|xhttp) : ;; *) log_error '加密需要 WebSocket 或 XHTTP'; return 1 ;;
        esac
    fi
    case "$_id" in
        cforigin)
            if [ -z "$(st_get '.cforigin.domain')" ]; then
                install_plan_cforigin_update_domain && [ -n "$(st_get '.cforigin.domain')" ] || return 1
            fi ;;
        argo)
            if [ "$(st_get '.argo.auth_protocol')" = trojan ] && [ "$(st_get '.argo.protocol')" != ws ]; then
                log_error 'Trojan 仅支持 WebSocket'; return 1
            fi
            if [ "$(st_get '.argo.mode')" != temporary ]; then
                install_wizard_require_argo_domain && install_wizard_require_argo_auth || return 1
                st_set '.cfip //= .argo.domain' || return 1
            fi ;;
        socks|http)
            [ -n "$(st_get '.[$m].user' --arg m "$_id")" ] || "install_plan_${_id}_update_user" || return 1
            [ -n "$(st_get '.[$m].pass' --arg m "$_id")" ] || "install_plan_${_id}_update_pass" || return 1 ;;
    esac
}

# 只允许在已完成回滚且磁盘基线未变时重试。申请证书可能已有远端副作用。
_workpage_retry() {
    [ "$_workpage_rolled_back" = 1 ] && [ "$_G_STATE_DISK" = "$_disk_before" ] &&
        _st_check_disk_state || return 1
    if (( ${#_CFORIGIN_ISSUE[@]} + ${#_VLQUIC_ISSUE[@]} )); then
        log_warn '请先核对证书签发结果，再重新配置'
        return 1
    fi
    prompt '已回滚，保留本次修改并返回编辑？(y/N): ' _answer && [[ $_answer = [yY] ]] || return 1
    _G_STATE=$_previous
}

_workpage() {
    local _preview_stamp='' _preview_rules=''
    local _id=$1 _mode=$2 _base=$_G_STATE _key _answer _dirty _was _rc _previous _pre_ready _action
    local _workpage_rolled_back=0 _disk_before
    local _rows _notice='' _display_failed=0
    local -a _cf=("${_CFORIGIN_ISSUE[@]}") _vl=("${_VLQUIC_ISSUE[@]}")
    if [ "$_mode" = runtime ]; then _manage_module_entry_check || return 1; fi
    _was=$(_workpage_enabled "$_id") || return 1
    while true; do
        _dirty=''
        [ "$_G_STATE" = "$_base" ] || _dirty='* 待保存'
        _workpage_render "$_id" "$_mode" "$_dirty" "$_notice" interactive || { _display_failed=1; break; }
        _notice=''
        prompt '选择工作台操作: ' _key || {
            if [ -n "$_dirty" ]; then log_warn '输入已结束，未保存的修改已放弃'; fi
            break
        }
        case "$_key" in
            ""|0|c) ;;
            *)
                _action=$(_workpage_action "$_key" <<< "$_rows") ||
                    { log_warn '请输入本页编号或操作键'; continue; }
                _key=$_action ;;
        esac
        case "$_key" in
            0|c)
                if [ -n "$_dirty" ]; then
                    prompt '放弃未保存的修改？(y/N): ' _answer || break
                    [[ $_answer = [yY] ]] || continue
                fi
                break ;;
            '')
                if [ "$_mode" = runtime ] && [ -z "$_dirty" ]; then log_info '没有待保存的修改'; continue; fi
                _pre_ready=$_G_STATE
                _previous=$_G_STATE
                _disk_before=$_G_STATE_DISK
                _workpage_rolled_back=0
                _workpage_ready "$_id" || continue
                _previous=$_G_STATE
                if [ "$_mode" = install ]; then
                    log_ok '已加入安装计划'
                    return 0
                fi
                if [ "$_mode" = quick ]; then
                    _install_check_port_conflicts preview || continue
                    if [ "$_pre_ready" != "$_G_STATE" ]; then
                        _workpage_render "$_id" quick '' || { _display_failed=1; break; }
                        prompt '确认开始部署？(y/N): ' _answer || break
                        [[ $_answer = [yY] ]] || continue
                    fi
                    if install_execute_current_plan menu; then
                        log_ok '部署完成'
                        return 0
                    else
                        _rc=$?
                        log_error "部署失败（$_rc）"
                        _workpage_retry && continue
                        return "$_rc"
                    fi
                fi
                if _transaction_run '保存入站' _workpage_apply "$_id" "$_was" "$_base"; then
                    log_ok '入站配置已保存'
                    _notice='已保存'
                    _base=$_G_STATE
                    _was=$(_workpage_enabled "$_id") || return 1
                else
                    _rc=$?
                    log_error "保存失败（$_rc），请核对服务状态"
                    _workpage_retry && continue
                    _G_STATE=$_base
                    _CFORIGIN_ISSUE=("${_cf[@]}")
                    _VLQUIC_ISSUE=("${_vl[@]}")
                    return "$_rc"
                fi ;;
            v|u|9|4|5|k|h|j)
                case "$_id:$_key" in
                    *:v|*:u|cforigin:9|vlquic:4|reality:5|reality:k|argo:h|argo:j)
                        if [ "$_mode" = runtime ]; then
                            [ -z "$_dirty" ] || { log_warn '请先保存或放弃当前修改'; continue; }
                            case "$_key" in
                                v) _menu_nodes "$_id" ;;
                                h) argo_check_health || true ;;
                                j) _menu_confirm_interrupt '重启 Argo Tunnel' && module_dispatch argo restart ;;
                                u) _menu_confirm_uninstall "$(module_label "$_id")" || continue
                                   module_dispatch "$_id" uninstall; return ;;
                                5) _reality_site_menu 1 ;;
                                k) prompt '重置 Reality 密钥和 Short ID 会使旧客户端失效，确认重置？(y/N): ' _answer &&
                                    [[ $_answer = [yY] ]] && module_dispatch reality regenerate_keys ;;
                                *) _workbench_certificates "$_id" 1 ;;
                            esac
                            _base=$_G_STATE
                            _was=$(_workpage_enabled "$_id") || return 1
                            continue
                        fi
                        case "$_id:$_key" in
                            cforigin:9|vlquic:4) _workbench_certificates "$_id" 0; continue ;;
                        esac ;;
                esac
                _workpage_edit "$_id" "$_key" || : ;;
            *) _workpage_edit "$_id" "$_key" || : ;;
        esac
    done
    _G_STATE=$_base
    _CFORIGIN_ISSUE=("${_cf[@]}")
    _VLQUIC_ISSUE=("${_vl[@]}")
    if [ "$_display_failed" = 1 ]; then
        log_error '工作台显示失败，已放弃未保存的修改'
        return 1
    fi
    [ "$_mode" != quick ] || return 2
    return 0
}

_edge_single_port_valid() {
    local _scheme=HTTPS
    [ "$(st_get '.[$m].edge_tls' --arg m "$1")" != false ] || _scheme=HTTP
    cf_edge_port_valid "$2" "$_scheme"
}

cforigin_print_cloudflare_hint() {
    local _plan _domain _edge _origin _tls _proto _edge_h3 _enc
    _plan=$(_edge_resolve_service_plan cforigin <<< "$_G_STATE") || return 1
    jq -e '.enabled' <<< "$_plan" >/dev/null || return 0
    jq -e '.topologies.normal.static_eligible' <<< "$_plan" >/dev/null || return 1
    _domain=$(st_get '.cforigin.domain')
    _edge=$(jq -er "$_EDGE_PROFILES"'.edge | edge_profile_text' <<< "$_plan") || return 1
    IFS=$'	' read -r _origin _tls _proto _edge_h3 _enc <<< "$(jq -r '
        [.origin.port, .origin.tls, .transport.kind, (.legacy_edge.edge_h3==true), .auth.vless_encryption] |
        map(tostring) | @tsv' <<< "$_plan")"
    echo ""
    log_title "Cloudflare Origin 回源配置提示"
    printf "  DNS: %s -> VPS IP，Proxy status: Proxied / 橙云\n" "${_domain:-<你的域名>}"
    printf "  Origin Rule: Hostname equals %s -> Destination Port Override: %s\n" "${_domain:-<你的域名>}" "${_origin}"
    printf '  客户端入口: %s；Xray 源站回源端口: %s\n' "$_edge" "$_origin"
    if [ "$_enc" != true ]; then
        printf '  VLESS Encryption 未启用：HTTP 节点是明文 VLESS，非交互导出会跳过。\n'
    fi
    if [ "${_tls}" = "true" ]; then
        printf "  SSL/TLS: 建议 Full 或 Full strict；源站 Xray 已按 TLS 回源生成配置。\n"
    else
        printf "  SSL/TLS: 当前为明文 HTTP 回源，需要 Flexible 或等效配置，不推荐。\n"
    fi
    if [ "${_proto}" = "xhttp" ] && [ "${_edge_h3}" = "true" ]; then
        printf "  HTTP/3: 已生成客户端到 Cloudflare Edge 的实验性 HTTP/3 链接参数；需 Cloudflare Network 启用 HTTP/3，且客户端支持 XHTTP H3 extra。\n"
        printf "  注意: 这不是 H3/QUIC 源站回源；Cloudflare 到源站仍按普通 HTTP 代理回源处理。失败可回退普通 XHTTP/WS。\n"
    fi
    printf "  注意: 节点链接端口写 %s，不要写源站回源端口 %s。\n" "${_edge}" "${_origin}"
}

_edge_toggle_tls() {
    local _id=$1 _port _next=HTTP _tls=false _default=80
    if [ "$(st_get '.[$m].edge_tls' --arg m "$_id")" = false ]; then
        _next=HTTPS; _tls=true; _default=443
    fi
    _port=$(_edge_port "$_id") || return 1
    if [ "$(_edge_scheme "$_port")" != "$_next" ]; then
        if [[ $_port == 443 || $_port == 80 ]]; then
            _port=$_default
        else
            prompt "切换为 $_next，请输入对应端口（0 取消）: " _port || return 1
            [[ -n $_port && $_port != 0 ]] || return 1
        fi
    fi
    cf_edge_port_valid "$_port" "$_next" || return 1
    st_set '.[$m].edge_tls=$tls | .[$m].edge_port=$p' --arg m "$_id" --argjson tls "$_tls" --argjson p "$_port"
}

_workbench_certificates() {
    local -a _cert_issue_plan=()
    local _cert_plan_saved=0
    _menu_certificates "$@"
    if [ "${_cert_plan_saved}" -eq 1 ]; then
        case "$1" in
            cforigin) _CFORIGIN_ISSUE=("${_cert_issue_plan[@]}") ;;
            vlquic) _VLQUIC_ISSUE=("${_cert_issue_plan[@]}") ;;
        esac
    fi
}

_menu_certificates() {
    local _module="$1" _runtime="$2" _cert_draft='' _cert_source='' _expires _path _domain _choice _confirm
    local _affected _id _rc
    local -a _VLQUIC_ISSUE=() _CFORIGIN_ISSUE=()
    while true; do
        log_title "$(module_label "${_module}") / 证书"
        _domain=$(st_get '.[$id].domain' --arg id "${_module}")
        _path=$(st_get '.[$id].cert' --arg id "${_module}")
        if [ -n "${_path}" ]; then
            _expires=$(LC_ALL=C openssl x509 -noout -enddate -in "${_path}" 2>/dev/null) || _expires='有效期无法读取'
            printf '  %s · 到期时间 %s\n' "${_domain}" "${_expires#notAfter=}"
            _cert_schedule_status "$(st_get '.[$id].acme_method' --arg id "${_module}")"

            if ! openssl x509 -noout -checkend 0 -in "${_path}" >/dev/null 2>&1; then
                log_warn '证书已过期或无法读取'
            fi
        elif [ "${_module}" = cforigin ] && [ -n "${_domain}" ] && [ "$(st_get '.cforigin.origin_tls')" = false ]; then
            printf '  %s · 明文 HTTP 回源\n' "${_domain}"
        else
            printf '  %s · 尚无证书\n' "${_domain:-未配置域名}"
        fi
        _menu_print_action 1 '配置证书'
        if [ -n "${_cert_draft}" ]; then _menu_print_action 2 '重试刚才的配置'; fi
        if [ "$_runtime" = 1 ] && [ -n "$_path" ]; then _menu_print_action 3 '启用受控续期并应用 ACME 证书'; fi
        _menu_print_back
        prompt '选择证书操作: ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _cert_read_draft "${_module}" || continue ;;
            2) [ -n "${_cert_draft}" ] || { log_error '没有待重试的配置'; continue; } ;;
            3) [ "$_runtime" = 1 ] && [ -n "$_path" ] || continue
               _cert_hook_available || { log_error '请先在维护中更新脚本'; continue; }
               _menu_confirm_interrupt '重新安装 ACME 证书并注册续期回调' || continue
               _renew_certificate "$_domain" 1 || log_error '启用失败，请确认当前域名使用脚本管理的 ACME 证书'
               continue ;;

            *) log_error '无效证书操作'; continue ;;
        esac
        _domain=$(jq -r '.domain' <<< "${_cert_draft}")
        while true; do
            printf '  域名 %s · 来源 %s\n' "${_domain}" "${_cert_source}"
            if [ "${_runtime}" -eq 1 ]; then
                _affected=$(_cert_preview "${_module}" "${_domain}") || continue 2
                if [ -n "${_affected}" ]; then
                    printf '  可能受影响的已启用入站\n'
                    for _id in ${_affected}; do printf '  · %s\n' "$(module_label "${_id}")"; done
                    printf '  Xray 可能重新加载。若已停止，重启可能将它启动。\n'
                fi
            fi
            prompt '确认提交证书配置？(y/N): ' _confirm || return 0
            [ "${_confirm,,}" = y ] || continue 2
            [ "${_runtime}" -eq 1 ] || break
            _rc=0
            _cert_submit_draft "${_module}" "${_affected}" || _rc=$?
            case "${_rc}" in
                0) break ;;
                75) : ;;
                *) _pause; continue 2 ;;
            esac
        done
        if [ "${_runtime}" -ne 1 ]; then
            st_set '.[$id] += $draft' --arg id "${_module}" --argjson draft "${_cert_draft}" || continue
            # 交给外层工作台保存签发计划。
            if [ "${_module}" = cforigin ]; then
                _cert_issue_plan=("${_CFORIGIN_ISSUE[@]}")
            else
                _cert_issue_plan=("${_VLQUIC_ISSUE[@]}")
            fi
            _cert_plan_saved=1
            log_ok '证书配置已写入部署计划'
            return 0
        fi
        _cert_draft=''
        _VLQUIC_ISSUE=(); _CFORIGIN_ISSUE=()
    done
}

# Interactive menus
# ==============================================================================

# ── 单文件模块注册表 / 管理子菜单辅助 ─────────────────────────────────────────

# 集中维护模块 ID 与公共动作处理器；专用字段动作仍在 module_dispatch 中显式列出。

declare -A _MODULE_LABELS=(
    [argo]="Argo"
    [ff]="FreeFlow"
    [reality]="Reality"
    [vltcp]="VLESS-TCP"
    [vlquic]="VLESS-XHTTP-H3"
    [cforigin]="CF Origin"
    [socks]="SOCKS5"
    [http]="HTTP 代理"
    [ss2022]="Shadowsocks 2022"
)
# 通用动作按命名约定绑定；只有非标准名称或处理目标需要单独声明。
declare -A _MODULE_MENU_FN=([ff]=unified_menu_freeflow) _MODULE_RESTART_TARGET=([argo]=argo)
declare -A _MODULE_ENABLE_FN=() _MODULE_DISABLE_FN=() _MODULE_UNINSTALL_FN=()
declare -A _MODULE_UPDATE_PORT_FN=() _MODULE_UPDATE_LISTEN_FN=()
_module_register_actions() {
    local _id
    for _id in "${_BUILTIN_PLUGINS[@]}"; do
        : "${_MODULE_MENU_FN[$_id]:=unified_menu_$_id}" "${_MODULE_RESTART_TARGET[$_id]:=xray}"
        _MODULE_ENABLE_FN[$_id]="module_${_id}_enable"
        _MODULE_DISABLE_FN[$_id]="module_${_id}_disable"
        _MODULE_UNINSTALL_FN[$_id]="module_${_id}_uninstall"
        _MODULE_UPDATE_PORT_FN[$_id]="module_${_id}_update_port"
        if declare -F "module_${_id}_update_listen" >/dev/null; then
            _MODULE_UPDATE_LISTEN_FN[$_id]="module_${_id}_update_listen"
        fi
    done
}

module_registry_has() {
    local _id="${1:-}"
    [ -n "${_id}" ] || return 1
    [ -n "${_MODULE_LABELS[${_id}]-}" ]
}

module_label() {
    local _id="${1:-unknown}" _label
    _label="${_MODULE_LABELS[${_id}]-}"
    if [[ ${2:-} == heading ]]; then
        _heading=${_label:-$_id}
    else
        printf '%s' "${_label:-$_id}"
    fi
}

# 每次绘制只读一次状态。输出按模块 ID 索引，不在页面之间缓存。
_menu_read_summaries() {
    local _rows _m _detail _status
    _rows=$(jq -er --arg ids "${1:-$_MODULE_IDS}" "$_EDGE_PROFILES"'
        . as $s |
        ($ids | split(" ")[]) as $m | $s[$m] as $v | $s.ports[$m] as $p |
        if ($v.enabled | type) != "boolean" then error("invalid module state")
        elif ($v.enabled|not) or ($m=="ff" and $v.protocol=="none") then "未启用"
        elif $m=="argo" then
            if ($v.domain // "")=="" then "[未配置域名]"
            else "[\($v.protocol), \($v.domain), port=\($p)]" end
        elif $m=="ff" then "\($v.protocol) (path=\($v.path), port=\($p))"
        elif $m=="reality" then "已启用 (port=\($p), \($v.network), sni=\($v.sni))"
        elif $m=="vlquic" then "已启用 (udp=\($p), domain=\($v.domain))"
        elif $m=="cforigin" then
            "已启用 (\($v.protocol), \(edge_profiles($m)|edge_profile_text), h3=\($v.edge_h3), origin=\($p), domain=\($v.domain))"
        elif $m=="ss2022" then "已启用 (port=\($p), listen=\($v.listen), method=\($v.method))"
        else "已启用 (port=\($p), listen=\($v.listen))" end |
        [$m,.] | @tsv' <<< "$_G_STATE" 2>/dev/null) ||
        { log_error '无法读取入站状态，请检查状态文件'; return 1; }
    while IFS=$'\t' read -r _m _detail; do
        if [[ $_m = argo && $_detail != 未启用 ]]; then
            _status=$(check_argo) || :
            _detail="$_status $_detail"
        fi
        _summaries[$_m]=$_detail
    done <<< "$_rows"
}

module_summary() {
    local -A _summaries=()
    module_registry_has "$1" || { printf unknown; return; }
    _menu_read_summaries "$1" || return 1
    printf '%s' "${_summaries[$1]}"
}

module_show_action() {
    local _mod="${1:-}"
    if [ "${_mod}" = "all" ]; then
        config_print_nodes
    elif module_registry_has "${_mod}"; then
        config_print_nodes "${_mod}"
        if [ "${_mod}" = "cforigin" ]; then
            cforigin_print_cloudflare_hint
        fi
    else
        log_error "不支持节点展示的模块: ${_mod}"
        return 1
    fi
    return 0
}

_module_argo_restart_inner() {
    _argo_activate_tunnel restart || return 1
    log_ok "${_SVC_TUNNEL} 已重启"
}

module_restart_action() {
    local _target="${1:-}"
    case "${_target}" in
        xray)
            _transaction_run "Xray 重启" svc_restart_xray
            ;;
        argo)
            _transaction_run "Argo 重启" _module_argo_restart_inner
            ;;
        *)
            log_error "不支持的重启目标: ${_target}"
            return 1
            ;;
    esac
}

module_xray_restart() {
    module_restart_action xray
}

module_argo_restart() {
    module_restart_action argo
}

module_status_action() {
    local _target="${1:-}"
    case "${_target}" in
        xray)
            case "$(_deployment_state)" in
                running)     printf 'running'; return 0 ;;
                failed)      printf 'failed'; return 1 ;;
                stopped)     printf 'stopped'; return 1 ;;
                uninstalled) printf 'not installed'; return 2 ;;
                *)           printf 'unknown'; return 4 ;;
            esac
            ;;
        argo)
            [ "$(st_get '.argo.enabled')" = "true" ] || { printf 'disabled'; return 3; }
            [ -f "${ARGO_BIN}" ] || { printf 'not installed'; return 2; }
            svc_exec status "${_SVC_TUNNEL}" \
                && { printf 'running'; return 0; } \
                || { printf 'stopped'; return 1; }
            ;;
        *)
            printf 'unknown'
            return 1
            ;;
    esac
}

module_registry_dispatch_common() {
    local _mod="${1}" _action="${2}" _fn _target
    case "${_action}" in
        menu)
            _fn="${_MODULE_MENU_FN[${_mod}]-}"
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册菜单处理器"; return 1; }
            "${_fn}" runtime || return $?
            _menu_return_to_parent
            ;;
        restart)
            _target="${_MODULE_RESTART_TARGET[${_mod}]-}"
            [ -n "${_target}" ] || { log_error "模块 ${_mod} 未注册重启目标"; return 1; }
            module_restart_action "${_target}"
            ;;
        show)
            module_show_action "${_mod}"
            ;;
        enable|disable|uninstall)
            if [ "${_action}" = "enable" ]; then
                _fn="${_MODULE_ENABLE_FN[${_mod}]-}"
            elif [ "${_action}" = "disable" ]; then
                _fn="${_MODULE_DISABLE_FN[${_mod}]-}"
            else
                _fn="${_MODULE_UNINSTALL_FN[${_mod}]-}"
            fi
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册 ${_action} 处理器"; return 1; }
            "${_fn}"
            ;;
        update_port)
            _fn="${_MODULE_UPDATE_PORT_FN[${_mod}]-}"
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册端口处理器"; return 1; }
            "${_fn}"
            ;;
        update_listen)
            _fn="${_MODULE_UPDATE_LISTEN_FN[${_mod}]-}"
            [ -n "${_fn}" ] || { log_error "模块 ${_mod} 未注册监听地址处理器"; return 1; }
            "${_fn}"
            ;;
        *)
            return 2
            ;;
    esac
}

module_dispatch() {
    local _mod="${1:-}" _action="${2:-menu}"
    case "${_action}" in
        menu|restart|show|enable|disable|uninstall|update_port|update_listen)
            if module_registry_has "${_mod}"; then
                module_registry_dispatch_common "${_mod}" "${_action}"
                return $?
            fi
            ;;
    esac
    case "${_mod}:${_action}" in
        # core/global actions
        xray:restart) module_xray_restart ;;
        xray:install) module_xray_install ;;
        xray:upgrade) module_xray_upgrade ;;
        xray:uninstall) module_xray_uninstall ;;
        nodes:show) module_nodes_show ;;
        config:update_uuid) module_config_update_uuid ;;
        config:update_shortcut) module_config_update_shortcut ;;

        # Common module actions are dispatched from the registry above.

        # field/config update actions
        argo:update_protocol) module_argo_update_action protocol ;;
        argo:update_auth_protocol) module_argo_update_action auth_protocol ;;
        argo:update_trojan_password) module_argo_update_action trojan_password ;;
        argo:update_domain) module_argo_update_action domain ;;
        argo:update_auth) module_argo_update_action auth ;;
        ff:update_mode) module_ff_update_mode ;;
        ff:update_host_or_path) module_ff_update_path ;;
        reality:update_transport) module_reality_update_transport ;;
        cforigin:update_protocol) module_cforigin_update_protocol ;;
        cforigin:update_domain) module_cforigin_update_domain ;;
        cforigin:update_path) module_cforigin_update_path ;;
        socks:update_auth) module_socks_update_auth ;;
        socks:update_user) module_socks_update_user ;;
        socks:update_pass) module_socks_update_pass ;;
        http:update_auth) module_http_update_auth ;;
        http:update_user) module_http_update_user ;;
        http:update_pass) module_http_update_pass ;;
        ss2022:update_method) module_ss2022_update_method ;;
        ss2022:regenerate_keys) module_ss2022_regenerate_keys ;;

        # key/toggle actions
        reality:update_sni) module_reality_update_sni ;;
        reality:regenerate_keys) module_reality_regenerate_keys ;;

        # complex/specialized actions
        vlquic:update_cert) module_vlquic_update_cert ;;
        cforigin:update_cert) module_cforigin_update_cert ;;
        cforigin:toggle_edge_h3) module_cforigin_toggle_edge_h3 ;;
        *) log_error "未知模块动作: ${_mod}:${_action}"; return 1 ;;
    esac
}

# 交互选择端口并校验，只输出端口。可传入提示、回车保留值和占用处理（confirm / warn）。
_menu_select_port() {
    local _proto="${1:-tcp}" _outvar="${2:-}" _port_input _proto_label
    _proto_label="${_proto^^}"
    while true; do
        prompt "${3:-新端口（回车随机，0 返回）: }" _port_input || return 1
        [ "${_port_input}" != 0 ] || return 1
        if [ -z "${_port_input}" ]; then
            _port_input="${4:-}"
            [ -n "${_port_input}" ] || _port_input=$(port_mgr_random_proto "${_proto}") || return 1
        fi
        val_port "${_port_input}" >/dev/null && break
    done
    [ "${_proto}" != both ] || _proto_label="TCP/UDP"
    if _port_mgr_in_use_proto "${_proto}" "${_port_input}"; then
        if [ "${5:-confirm}" = confirm ]; then
            log_warn "${_proto_label}/${_port_input} 已被占用"
            local _a; prompt "仍然继续？(y/N): " _a || return 1
            case "${_a:-n}" in y|Y) :;; *) return 1;; esac
        else
            log_warn "${_proto_label}/${_port_input} 已被占用；当前不会自动更换，请手动确认端口"
        fi
    elif [ "$?" != 1 ]; then
        log_error "无法确认 ${_proto_label}/${_port_input} 是否空闲"
        return 1
    fi
    if [ -n "${_outvar:-}" ]; then
        printf '%s' "${_outvar}" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*$' \
            || { log_error "内部错误：非法输出变量名 ${_outvar}"; return 1; }
        printf -v "${_outvar}" '%s' "${_port_input}"
    else
        printf '%s' "${_port_input}"
    fi
}

_menu_update_port() {
    local _proto="$1" _net="${2:-tcp}" _label_suffix="${3:-}" _np
    _menu_select_port "${_net}" _np || return 1
    _commit_port_change "${_proto}" "${_np}" "${_label_suffix}"
}

_menu_confirm_uninstall() {
    local _name="$1" _a
    prompt "确定要卸载 ${_name}？(y/N): " _a || return 1
    case "${_a:-n}" in y|Y) return 0;; *) return 1;; esac
}

_menu_toggle_xpad() {
    local _target="$1" _label="$2"
    _transaction_run "切换 xPadding" _module_toggle_xpad_inner "${_target}" || return 1
    log_ok "${_label} xPadding: $(xpad_of "${_target}")"
    config_print_nodes "${_target}" || true
}

_set_xpad_toggle() {
    local _target="$1" _next=true
    case "${_target}" in
        argo|ff|reality) : ;;
        *) log_error "未知 xPadding 目标: ${_target}"; return 1 ;;
    esac
    if [ "$(xpad_of "${_target}")" = true ]; then _next=false; fi
    st_set '.xpad[$id] = $value' --arg id "${_target}" --argjson value "${_next}"
}

_module_toggle_xpad_inner() {
    _set_xpad_toggle "$1" && config_apply && st_persist
}

_xray_runtime_status() {
    module_status_action xray || :
}

_menu_print_action() {
    local _key="$1" _label="$2" _color="${3:-${C_GRN}}"
    printf "  ${_color}%s.${C_RST} %s\n" "${_key}" "${_label}"
}

_menu_print_back() {
    _menu_print_action 0 "返回上一级" "${C_PUR}"
}

check_xray_install() {
    [ -f "${CONFIG_FILE}" ] && return 0
    if is_systemd; then
        systemctl cat "${_SVC_XRAY}" >/dev/null 2>&1 && return 0
    else
        [ -f "${_SVC_OPENRC_DIR}/${_SVC_XRAY}" ] && return 0
    fi
    return 1
}

check_xray() {
    module_status_action xray
}

_manage_module_entry_check() {
    [ -f "${CONFIG_FILE}" ] || { log_warn "请先完成 Xray-2go 安装"; sleep 1; return 1; }
}

check_argo() {
    module_status_action argo
}

# ── 主菜单 ────────────────────────────────────────────────────────────────────

_deployment_state() {
    local _status=0
    _svc_runtime_state "${_SVC_XRAY}" || _status=$?
    case "${_status}" in
        0) printf 'running' ;;
        4) printf 'failed' ;;
        1)
            if ! is_systemd || check_xray_install; then
                printf 'stopped'
            else
                _status=0
                _svc_systemd_unit_presence "${_SVC_XRAY}" || _status=$?
                case "${_status}" in
                    0) printf 'stopped' ;;
                    3) printf 'uninstalled' ;;
                    *) printf 'unknown' ;;
                esac
            fi
            ;;
        3) if check_xray_install; then printf 'stopped'; else printf 'uninstalled'; fi ;;
        *) printf 'unknown' ;;
    esac
}

_require_first_deploy() {
    case "$(_deployment_state)" in
        uninstalled) return 0 ;;
        unknown) log_error '无法确认 Xray-2go 是否已安装，拒绝首次部署' ;;
        *) log_error 'Xray-2go 已安装。如需重装，请先用维护菜单卸载' ;;
    esac
    return 1
}

_menu_collect_status() {
    _MENU_STATE=$(_deployment_state)
}

# 仅对菜单摘要折行，保留分享链接和可复制配置的完整逻辑行。
_menu_detail() {
    local _text=$1 _char _width=0 _i
    for (( _i=0; _i<${#_text}; _i++ )); do
        _char=${_text:_i:1}
        if [[ $_char = [\ -~] ]]; then ((_width+=1)); else ((_width+=2)); fi
        if (( _width > _cols )); then
            printf '\n    '
            _width=6
        fi
        printf '%s' "$_char"
    done
    printf '\n'
}

_menu_render() {
    local _module _summary _cols
    _cols=$(_workpage_ui_width)
    printf '\n'
    log_title "Xray-2go 控制台"
    case "${_MENU_STATE}" in
        running) printf '  Xray  %s运行中%s\n' "${C_GRN}" "${C_RST}" ;;
        failed) printf '  Xray  %s启动失败，可在维护菜单重试%s\n' "$C_YLW" "$C_RST" ;;
        stopped) printf '  Xray  %s已安装 · 未运行%s\n' "${C_YLW}" "${C_RST}" ;;
        *) printf '  Xray  %s状态未知%s\n' "${C_YLW}" "${C_RST}" ;;
    esac
    local -A _summaries=()
    _menu_read_summaries || return 1
    for _module in ${_MODULE_IDS}; do
        _summary=${_summaries[$_module]}
        [ "${_summary}" != '未启用' ] || continue
        _menu_detail "  $(module_label "$_module")  $_summary"
    done
    printf '\n'
    _menu_print_action 1 '查看节点'
    _menu_print_action 2 '管理入站'
    _menu_print_action 3 '维护'
    _menu_print_action 0 '退出'
}

_menu_return_to_parent() {
    if [ -n "${_menu_redraw+x}" ]; then _menu_redraw=1; fi
}

_menu_inbounds() {
    local _module _summary _choice _index _cols
    local -A _summaries=()
    local -a _active_inbounds _inactive_inbounds _details _modules
    while true; do
        _menu_read_summaries || return 1
        _cols=$(_workpage_ui_width)
        _active_inbounds=(); _inactive_inbounds=(); _details=()
        for _module in ${_MODULE_IDS}; do
            _summary=${_summaries[$_module]}
            if [ "${_summary}" = '未启用' ]; then
                _inactive_inbounds+=("${_module}")
            else
                _active_inbounds+=("${_module}")
                _details+=("${_summary}")
            fi
        done
        _modules=("${_active_inbounds[@]}" "${_inactive_inbounds[@]}")
        log_title '管理入站'
        for _index in "${!_modules[@]}"; do
            _menu_detail "  $((_index + 1)). $(module_label "${_modules[_index]}") · ${_details[_index]:-未启用}"
        done
        _menu_print_back
        prompt '选择入站: ' _choice || return 0
        if [ "${_choice}" = 0 ]; then return 0; fi
        if _menu_index_valid "${_choice}" "${#_modules[@]}"; then
            module_dispatch "${_modules[_choice-1]}" || _pause
        else
            log_error '无效入站编号'
        fi
    done
}

_menu_index_valid() {
    [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]] && [ "$1" -le "$2" ]
}

_menu_confirm_interrupt() {
    local _confirm
    prompt "$1，将中断相关连接。继续？(y/N): " _confirm || return 1
    case "${_confirm}" in
        y|Y) return 0 ;;
        *) log_info '已取消'; return 1 ;;
    esac
}

_menu_argo_sync() {
    local _system _copy
    _system=$(_argo_version "$(type -P cloudflared)") || _system=不可用
    _copy=$(_argo_version "$ARGO_BIN") || _copy=不可用
    echo "cloudflared 系统版 $_system，托管副本 $_copy"
    if [ "$_system" = 不可用 ]; then
        command -v apk >/dev/null && [ -x "$ARGO_BIN" ] || return 1
        _menu_confirm_interrupt '从 Cloudflare 官方更新 Alpine 托管副本' || return 0
        platform_pkg_require curl || return 1
        _transaction_run '更新 cloudflared' _argo_sync_apply official || return 1
        return 0
    fi
    _menu_confirm_interrupt '同步系统 cloudflared 到托管副本' || return 0
    _transaction_run '同步 cloudflared' _argo_sync_apply || { log_error '同步失败'; return 1; }
    log_ok '已同步 cloudflared'
}

_menu_maintenance() {
    local _target _choice _MENU_ACTION_PAUSES=1
    while true; do
        ! _uninstall_pending || return 0
        log_title '维护'
        _menu_print_action 1 '重启 Xray'
        _menu_print_action 2 '更新脚本'
        _menu_print_action 3 '更新 Xray 内核'
        _menu_print_action 4 '更新 UUID'
        _menu_print_action 5 '卸载整套 Xray-2go' "${C_RED}"
        _menu_print_action 6 '检查内核更新'
        _menu_print_action 7 '指定稳定版或重装内核'
        _menu_print_action 8 '查看和同步 cloudflared 版本'

        _menu_print_action 9 '备份本机配置（覆盖上次备份）'
        _menu_print_action 10 '恢复本机配置（沿用当前密钥）'

        _menu_print_back
        prompt '选择维护操作: ' _choice || return 0
        case "${_choice}" in
            0) return 0 ;;
            1) _menu_confirm_interrupt '重启 Xray' || continue
               module_dispatch xray restart ;;
            2) module_dispatch config update_shortcut ;;
            3) module_dispatch xray upgrade ;;
            4) module_dispatch config update_uuid ;;
            5) module_dispatch xray uninstall || :
               [ "${_uninstall_complete:-0}" = 1 ] || _pause
               return 0 ;;
            6) _core_check ;;
            7) prompt '输入版本 vX.Y.Z 或 reinstall 重装当前版本: ' _target || continue
               [ -n "$_target" ] || continue
               module_xray_upgrade "$_target" ;;

            8) _menu_argo_sync ;;

            9) with_lock _backup_local && log_ok "备份已保存到 $_LOCAL_BACKUP" || log_error '备份失败' ;;
            10) _menu_confirm_interrupt '恢复配置并重新计算防火墙规则' || continue
                _transaction_run '恢复本机配置' _restore_local_apply && log_ok '已恢复配置' || log_error '恢复失败，请检查备份及本机证书和 Tunnel 设置' ;;

            *) log_error '无效维护编号'; continue ;;
        esac
        _pause
    done
}

# 切换到 Trojan 时补齐独立密码，避免状态字段长期为空、被动回退到 UUID
argo_seed_trojan_password() {
    local _cur _pw
    _cur=$(st_get '.argo.trojan_password')
    trojan_password_is_valid "${_cur:-}" && return 0
    _pw=$(crypto_gen_trojan_password) || { log_error "Trojan 密码生成失败"; return 1; }
    val_trojan_password "${_pw}" >/dev/null || return 1
    st_set '.argo.trojan_password = $p' --arg p "${_pw}" || return 1
    log_info "已生成独立 Trojan 密码（可在 Argo 工作台的“Trojan 密码”中重设）"
}

_menu_pending_uninstall() {
    local _choice
    _require_menu_tty || return 1
    log_title '检测到未完成卸载'
    _menu_print_action 1 '继续卸载'
    _menu_print_action 0 '退出'
    while prompt '选择操作 (0-1): ' _choice; do
        case "${_choice}" in
            1) platform_detect_init || return 1; module_xray_uninstall; return $? ;;
            0) return 0 ;;
            *) log_error '无效选项，请输入 0 或 1' ;;
        esac
    done
}

menu() {
    local _MENU_STATE _choice _MENU_HIDE_LINKS=1 _uninstall_complete=0
    while true; do
        if _uninstall_pending; then _menu_pending_uninstall; return; fi
        _menu_collect_status
        if [ "${_MENU_STATE}" = uninstalled ]; then
            install_wizard_menu || return
            _menu_collect_status
            [ "${_MENU_STATE}" != uninstalled ] || return 0
            continue
        fi
        _menu_render || return 1
        prompt '输入编号 (0-3): ' _choice || return 0
        case "${_choice}" in
            1) _menu_nodes "" ;;
            2) _menu_inbounds ;;
            3) _menu_maintenance; if [ "$_uninstall_complete" = 1 ]; then return 0; fi ;;
            0) return 0 ;;
            *) log_error '无效选项，请输入 0-3' ;;
        esac
    done
}

# 仅在本次诊断内按协议合并查询，保留配置中关心的端口。
# 读取实际生效的配置，doctor 无须执行外部插件。
_config_listeners() {
    jq -r '.inbounds[] | select(.port|type=="number") |
        .port as $port |
        (if .protocol=="shadowsocks" then ((.settings.network // "tcp") | split(",")[])
         elif .streamSettings.tlsSettings.alpn==["h3"] or .streamSettings.network=="quic" or .streamSettings.network=="hysteria" then "udp"
         else "tcp" end) |
        if .=="tcp" or .=="udp" then [$port,.] | @tsv else error("invalid transport") end' "$CONFIG_FILE" 2>/dev/null
}

_doctor_listening_ports() {
    local _proto="$1" _wanted="$2" _tool _flags _matches
    for _tool in ss netstat; do
        _flags="-${_proto:0:1}ln"
        [ "$_tool" != ss ] || _flags+=H
        _matches=$("$_tool" "$_flags" 2>/dev/null | awk -v ports="$_wanted" '
            BEGIN { n=split(ports,p," "); for(i=1;i<=n;i++) wanted[p[i]]=1 }
            { sub(/^.*:/,"",$4); if ($4 in wanted) { print $4; delete wanted[$4] } }') || continue
        printf '%s\n' "$_matches"
        return 0
    done
    return 2
}

_doctor_site_listeners() {
    local _port="$1" _tool _flags _scope
    for _tool in ss netstat; do
        _flags=-ltn
        [ "$_tool" != ss ] || _flags=-ltnH
        _scope=$("$_tool" "$_flags" 2>/dev/null | awk -v p="$_port" '
            ($1=="LISTEN" || $1 ~ /^tcp/) && $4 ~ (":" p "$") {
                addr=$4; sub(/:[0-9]+$/, "", addr)
                sub(/^\[/,"",addr); sub(/\]$/,"",addr)
                sub(/^::ffff:/,"",addr)
                if (addr=="127.0.0.1") target=1
                if (addr !~ /^127\./ && addr!="::1") wide=1
            }
            END { print wide ? "wide" : target ? "local" : "missing" }') || continue
        case $_scope in
            local) echo "TCP/$_port 仅回环监听（含 127.0.0.1）"; return 0 ;;
            wide) echo "TCP/$_port 存在非回环监听，请核对同端口服务和防火墙"; return 1 ;;
            missing) echo "TCP/$_port 未发现 127.0.0.1 监听"; return 1 ;;
        esac
    done
    echo "TCP/$_port 监听范围未确认"
    return 2
}

# 只分析最终响应的 Alt-Svc 目标，不回显响应头、主机名或参数。
_doctor_site_headers() {
    awk -v backend="$1" '
        /^HTTP\// { other=internal=0 }
        tolower($0) ~ /^alt-svc:/ {
            sub(/^[^:]+:[[:space:]]*/, "")
            while (match($0, /(^|,)[[:space:]]*[^,;=[:space:]]+[[:space:]]*=[[:space:]]*"[^"]*:[0-9]+"/)) {
                dest=substr($0,RSTART,RLENGTH); sub(/^.*:/,"",dest); sub(/"$/,"",dest)
                if (dest+0==backend && backend!=443) internal=1
                else if (dest+0!=443) other=1
                $0=substr($0,RSTART+RLENGTH)
            }
        }
        END {
            if ($0 !~ /^[23][0-9][0-9]$/) print "failed"
            else print internal ? "backend" : other ? "other" : "ok"
        }'
}

# 只观察 HTTP 响应，不跟随重定向、不修改 CDN 或源站配置。
_doctor_edge_http() {
    local _id="$1" _plan _domain _address _port _result _code _redirect
    _plan=$(_edge_resolve_service_plan "$_id" <<< "$_G_STATE") || return 2
    jq -e '.enabled' <<< "$_plan" >/dev/null || return 0
    jq -e '.topologies.normal.static_eligible' <<< "$_plan" >/dev/null || return 2
    _port=$(jq -r '[.edge.profiles[] | select(.tls==false)][0].port // ""' <<< "$_plan") || return 2
    [ -n "$_port" ] || return 0
    [ "$(_edge_scheme "$_port")" = HTTP ] || return 2
    if [ "$_id" = argo ]; then
        _domain=$(_argo_domain) || return 2
    else
        _domain=$(st_get '.cforigin.domain') || return 2
    fi
    _address=$(_edge_client_address "$_id" "$_domain") || return 2
    _address=${_address:-$_domain}
    [[ $_domain =~ ^[A-Za-z0-9.-]+$ ]] || return 2
    if [[ $_address == *:* ]]; then
        _address=${_address#[}; _address=${_address%]}
        [[ $_address =~ ^[A-Fa-f0-9:.]+$ ]] || return 2
        _address="[$_address]"
    else
        [[ $_address =~ ^[A-Za-z0-9.-]+$ ]] || return 2
    fi
    _result=$(curl -q --noproxy '*' --connect-timeout 3 --max-time 6 -sS -o /dev/null \
        -H "Host: $_domain" -w '%{http_code} %{redirect_url}' \
        "http://$_address:$_port/" 2>/dev/null) || return 2
    _code=${_result%% *}; _redirect=${_result#* }
    [[ $_code =~ ^[0-9]{3}$ ]] || return 2
    if [[ $_code =~ ^30[12378]$ && ${_redirect,,} == https://* ]]; then
        printf '%s HTTP 入口被 HTTPS 重定向，请检查 CDN 规则\n' "$_id"
        return 1
    fi
    if [[ $_code == 2[0-9][0-9] ]]; then
        printf '%s HTTP 入口响应正常（%s）\n' "$_id" "$_code"
        return 0
    fi
    return 2
}

# 只报告已确认失败的快照；不读 manifest、不执行恢复。
_doctor_transaction_rollbacks() {
    local _dir _found=0
    for _dir in "$WORK_DIR"/.txn_*; do
        [[ -d $_dir && ! -L $_dir && ${_dir##*/} =~ ^[.]txn_[A-Za-z0-9]{6}$ ]] || continue
        [[ -f $_dir/.rollback_failed && ! -L $_dir/.rollback_failed ]] || continue
        printf '事务回滚未完全成功，快照保留于：%s（请人工核对）\n' "$_dir"
        _found=1
    done
    return "$_found"
}

_doctor() {
    _doctor_resources || :
    local _rc=0 _status=0 _ports _port _proto _id _G_STATE
    local _platform=0
    platform_detect_init >/dev/null 2>&1 || _platform=1
    if [ "$_platform" = 0 ]; then svc_status "$_SVC_XRAY" >/dev/null 2>&1 || _status=$?
    else _status=2; fi
    case $_status in
        0) echo 'Xray 服务运行中' ;;
        1) echo 'Xray 服务未运行'; _rc=1 ;;
        4) echo 'Xray 服务启动失败（failed）'; _rc=1 ;;
        *) echo 'Xray 服务未确认'; _rc=2 ;;
    esac
    _doctor_transaction_rollbacks || _rc=1
    if _G_STATE=$(_st_read_object "$STATE_FILE"); then
        local _owner=外部管理
        if [ -n "$(st_get '.web')" ]; then
            _owner=脚本托管
            if ! _web_owned "$(st_get '.web.domain')" "$(st_get '.web.port')" || ! svc_status "$_SVC_WEB"; then
                echo '托管网站服务或归属未确认'; [ "$_rc" != 0 ] || _rc=2
            fi
            _cert_schedule_status http01
        fi
        if jq -e '(.reality.enabled == true or .web!=null) and (.reality | has("site_port"))' <<< "$_G_STATE" >/dev/null; then
            _status=0
            if _port=$(_reality_site_port) && [ -n "$_port" ]; then
                _doctor_site_listeners "$_port" || _status=$?
                if [ "$_status" = 1 ] || [ "$_rc" = 0 ]; then _rc=$_status; fi
            fi
            _status=0
            _reality_site_check doctor || _status=$?
            case $_status in
                0) echo "Reality 本机 HTTPS 网站正常（$_owner）" ;;
                3) echo "Reality 本机 HTTPS 可达（$_owner），请检查 Alt-Svc"; _rc=1 ;;
                2) echo 'Reality 本机 HTTPS 网站未确认'; if [ "$_rc" = 0 ]; then _rc=2; fi ;;
                *) echo 'Reality 本机 HTTPS 网站异常'; _rc=1 ;;
            esac
        fi
        for _id in argo cforigin; do
            [ "$(st_get ".$_id.enabled")" = true ] || continue
            _status=0
            if [ "$_id" = argo ]; then
                if [ "$_platform" = 0 ]; then svc_status "$_SVC_TUNNEL" >/dev/null 2>&1 || _status=$?
                else _status=2; fi
                case $_status in
                    0) echo 'Tunnel 服务运行中' ;;
                    1|3|4) echo 'Tunnel 服务未运行，请检查 cloudflared'; _rc=1 ;;
                    *) echo 'Tunnel 服务未确认'; [ "$_rc" != 0 ] || _rc=2 ;;
                esac
                _status=0
            fi
            _doctor_edge_http "$_id" || _status=$?
            case $_status in
                0) : ;;
                1) _rc=1 ;;
                *) echo "$_id HTTP 入口未确认"; [ "$_rc" != 0 ] || _rc=2 ;;
            esac
        done
        for _id in vlquic cforigin; do
            [ "$(st_get ".$_id.enabled")" = true ] || continue
            if [ "$_id" = cforigin ] && [ "$(st_get '.cforigin.origin_tls')" != true ]; then continue; fi
            _check_tls_certificate "$_id" "$(st_get ".$_id.domain")" "$(st_get ".$_id.cert")" "$(st_get ".$_id.key")" >/dev/null 2>&1 || {
                echo "$_id 证书校验失败"; _rc=1
            }
            _cert_schedule_status "$(st_get ".$_id.acme_method")"
        done
    else
        echo '状态文件不可读'; _rc=1
    fi
    if _xray_upgrade_test_config "$XRAY_BIN" >/dev/null 2>&1; then echo 'Xray 配置通过'
    else echo 'Xray 配置检查失败'; _rc=1; fi
    _ports=$(_config_listeners) || return 1
    local -A _wanted=() _listening=()
    while read -r _port _proto; do
        [ -n "$_port" ] || continue
        val_port "$_port" >/dev/null || return 1
        _wanted[$_proto]+="$_port "
    done <<< "$_ports"
    for _proto in "${!_wanted[@]}"; do
        [[ ${_wanted[$_proto]} == *' '*' '* ]] || continue
        _listening[$_proto]=$(_doctor_listening_ports "$_proto" "${_wanted[$_proto]}") || unset '_listening[$_proto]'
    done
    while read -r _port _proto; do
        [ -n "$_port" ] || continue
        _status=0
        if [[ -v _listening[$_proto] ]]; then
            [[ $'\n'${_listening[$_proto]}$'\n' == *$'\n'"$_port"$'\n'* ]] || _status=1
        else
            _port_mgr_probe "$_proto" "$_port" >/dev/null 2>&1 || _status=$?
        fi
        case $_status in
            0) echo "$_proto/$_port 本机有监听（进程归属未确认）" ;;
            1) echo "$_proto/$_port 未监听"; _rc=1 ;;
            *) echo "$_proto/$_port 监听未确认"; if [ "$_rc" = 0 ]; then _rc=2; fi ;;
        esac
    done <<< "$_ports"
    return "$_rc"
}

_doctor_resources() {
    local _proc="$_PROC_ROOT" _exe _label _rss _hz _cpu
    _hz=$(getconf CLK_TCK 2>/dev/null) || _hz=""
    local _cg="${_PROC_ROOT%/proc}/sys/fs/cgroup" _limit _used _quota _period
    if is_standalone; then
        echo '服务管理：独立进程（无开机自启或常驻监督）'
        if [ -x "$_X2G_ROOT/tools/usr/bin/jq" ]; then echo 'jq：私有目录'; else echo 'jq：系统环境'; fi
    fi
    if [ -r "$_cg/memory.max" ] && read -r _limit < "$_cg/memory.max" && [[ $_limit =~ ^[0-9]+$ ]]; then
        echo "cgroup 内存上限 $((_limit/1048576)) MiB"
        if [ -r "$_cg/memory.current" ] && read -r _used < "$_cg/memory.current" && [[ $_used =~ ^[0-9]+$ ]]; then
            echo "cgroup 已用内存 $((_used/1048576)) MiB"
        fi
    elif [ -r "$_proc/meminfo" ]; then
        awk '/^MemTotal:/ {printf "系统内存 %.0f MiB\n",$2/1024}
             /^MemAvailable:/ {printf "可用内存 %.0f MiB\n",$2/1024}' "$_proc/meminfo"
    fi
    if [ -r "$_cg/cpu.max" ] && read -r _quota _period < "$_cg/cpu.max" && [[ $_quota =~ ^[0-9]+$ && $_period =~ ^[1-9][0-9]*$ ]]; then
        awk -v q="$_quota" -v p="$_period" 'BEGIN {printf "cgroup CPU 配额 %.2f 核\n",q/p}'
    fi
    if [ -r "$_cg/pids.max" ] && read -r _limit < "$_cg/pids.max" && [[ $_limit =~ ^[0-9]+$ ]]; then
        echo "cgroup PID 上限 $_limit"
    fi
    [ -d "$WORK_DIR" ] || return 0
    df -Pk "$WORK_DIR" 2>/dev/null | awk 'NR==2 && $4~/^[0-9]+$/ {printf "磁盘可用 %.0f MiB\n",$4/1024}' || :
    du -sk "$WORK_DIR" 2>/dev/null | awk 'NR==1 {printf "工作目录 %.1f MiB\n",$1/1024}' || :
    # 仅统计与托管文件相同 inode 的进程，不读命令行和环境变量。
    for _exe in "$_proc"/[0-9]*/exe; do
        if [[ $_exe -ef $XRAY_BIN ]]; then _label=Xray
        elif [[ $_exe -ef $ARGO_BIN ]]; then _label=cloudflared
        else continue; fi
        _rss=$(awk '/^VmRSS:/ {printf "%.0f",$2/1024}' "${_exe%/exe}/status" 2>/dev/null) || continue
        [ -n "$_rss" ] || continue
        _cpu=""
        if [[ $_hz =~ ^[1-9][0-9]*$ ]]; then
            _cpu=$(awk -v hz="$_hz" '
                {sub(/^.*\) /, "")}
                $12~/^[0-9]+$/ && $13~/^[0-9]+$/ {printf "，累计 CPU %.1f s",($12+$13)/hz}
            ' "${_exe%/exe}/stat" 2>/dev/null) || _cpu=""
        fi
        echo "$_label RSS $_rss MiB$_cpu"
    done
    return 0
}

# Command-line parsing and dispatch
# ==============================================================================
usage() {
    cat <<'EOF'
用法:
  xray2go                 进入交互菜单
  xray2go --help          显示帮助
  xray2go doctor          只读检查本机运行状态
  xray2go check-update    查询内核版本
  xray2go reality
  xray2go reality -p <port>
  xray_2go.sh reality
  xray_2go.sh reality -p <port>

说明:
  - 无参数: 打开控制台。首次使用时直接选择部署方案
  - reality: 非交互一键安装 VLESS + Reality (TCP)
  - reality -p <port>: 使用指定监听端口进行一键安装
EOF
}

parse_args() {
    _CLI_ACTION="menu"
    _CLI_REALITY_PORT=""

    [ "$#" -eq 0 ] && return 0

    case "$1" in
        reality)
            _CLI_ACTION="install"
            shift ;;
        -h|--help|help)
            _CLI_ACTION="help"
            return 0 ;;
        *)
            log_error "未知命令: $1"
            return 1 ;;
    esac

    while [ "$#" -gt 0 ]; do
        case "$1" in
            -p)
                shift
                [ "$#" -gt 0 ] || { log_error "-p 需要端口值"; return 1; }
                val_port "$1" >/dev/null || return 1
                _CLI_REALITY_PORT="$1"
                shift ;;
            *)
                log_error "未知参数: $1"
                return 1 ;;
        esac
    done
}

cli_install() {
    preset_apply_reality_tcp_default "${_CLI_REALITY_PORT:-}" || return 1
    install_execute_current_plan
}

cli_dispatch() {
    case "${_CLI_ACTION:-menu}" in
        menu) _require_menu_tty && menu ;;
        help) usage ;;
        install) cli_install ;;
        *) log_error "未知 CLI 动作: ${_CLI_ACTION:-}"; return 1 ;;
    esac
}

# ==============================================================================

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
