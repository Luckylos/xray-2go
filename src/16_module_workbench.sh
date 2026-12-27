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

