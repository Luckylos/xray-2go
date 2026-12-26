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

