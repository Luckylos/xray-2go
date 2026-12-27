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

