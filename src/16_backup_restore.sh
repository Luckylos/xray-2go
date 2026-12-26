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

