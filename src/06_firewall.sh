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
