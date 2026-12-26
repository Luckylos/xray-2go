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

