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
