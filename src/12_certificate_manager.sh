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

