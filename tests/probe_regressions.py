#!/usr/bin/env python3
import ctypes
import fcntl
import os
import re
import signal
import subprocess
import sys
import time
from contextlib import contextmanager, suppress
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from sandbox_runner import XraySandbox

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "xray_2go.sh"
TEXT = SCRIPT.read_text(encoding="utf-8")
README = ROOT / "README.md"
README_TEXT = README.read_text(encoding="utf-8")


def assert_true(cond, msg):
    if not cond:
        raise AssertionError(msg)


def run_bash(script: str, timeout: int = 20) -> str:
    with XraySandbox() as sandbox:
        env = sandbox.environment()
        env.pop("BASH_ENV", None)
        assert env["X2G_TEST_ROOT"] == str(sandbox.root)
        cp = subprocess.run(
            ["bash", "--noprofile", "--norc", "-c", script],
            cwd=ROOT,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=timeout,
            check=True,
        )
    return cp.stdout


def run_bash_result(script: str) -> subprocess.CompletedProcess[str]:
    with XraySandbox() as sandbox:
        env = sandbox.environment()
        env.pop("BASH_ENV", None)
        assert env["X2G_TEST_ROOT"] == str(sandbox.root)
        return subprocess.run(
            ["bash", "--noprofile", "--norc", "-c", script],
            cwd=ROOT,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )


def test_lifecycle_lock_service_and_pending_guards():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        command() {
            if [[ $1 == -v && $2 == flock ]]; then return 1; fi
            builtin command "$@"
        }
        if _transaction_lock_acquire; then exit 41; fi
        with_lock touch "$WORK_DIR/must-not-write" && exit 42
        [[ ! -e $WORK_DIR/must-not-write ]]
    ''')
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        is_systemd() { return 0; }
        systemctl() { return 126; }
        if _svc_stop_and_disable xray2go; then exit 43; fi
        svc_exec_mut() { [[ $1 != enable ]]; }
        svc_verify_health() { return 0; }
        if svc_enable_start_verify xray2go 2 required; then exit 44; fi
        svc_exec() { return "$query_rc"; }
        systemctl() { case $2 in --property=LoadState) echo loaded;; --property=ActiveState) echo inactive;; *) return 99;; esac; }
        query_rc=3; if svc_status xray2go; then exit 45; else [[ $? == 1 ]] || exit 46; fi
        query_rc=4; if svc_status xray2go; then exit 47; else [[ $? == 1 ]] || exit 48; fi
        query_rc=1; if svc_status xray2go; then exit 49; else [[ $? == 2 ]] || exit 50; fi
    ''')
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        : > "$_UNINSTALL_PENDING"
        check_root() { :; }
        platform_detect_init() { touch "$WORK_DIR/bad-platform-init"; }
        platform_preflight() { touch "$WORK_DIR/bad-preflight"; }
        plugin_refresh_runtime() { touch "$WORK_DIR/bad-plugin-refresh"; }
        cli_dispatch() { :; }
        _require_menu_tty() { :; }
        prompt() { IFS= read -r "$2"; }
        printf '0\n' | main
        [[ ! -e $STATE_FILE && ! -e $WORK_DIR/bad-platform-init &&
            ! -e $WORK_DIR/bad-preflight && ! -e $WORK_DIR/bad-plugin-refresh &&
            -e $_UNINSTALL_PENDING ]]
    ''')


def test_uninstall_restarts_after_state_removed_and_blocks_update():
    stubs = r'''
        source ./xray_2go.sh
        set -e
        check_root() { :; }
        platform_detect_init() { detected=1; }
        _G_INIT_SYS=openrc
        rc-service() { return 1; }
        _svc_stop_and_disable() { :; }
        fw_force_cleanup() { :; }
        lifecycle_rollback_sysctl() { :; }
        lifecycle_rollback_hosts() { :; }
        _require_menu_tty() { :; }
        prompt() {
            if [[ "$1" == '选择操作'* ]]; then IFS= read -r "$2"; else printf -v "$2" y; fi
        }
    '''
    stages = (
        r'''mkdir -p "$WORK_DIR" "$(dirname "$SELF_DEST")" "$_CERT_DIR/unowned.fixture.invalid"
        printf keep > "$_CERT_DIR/unowned.fixture.invalid/fullchain.pem"
        printf '{}' > "$STATE_FILE"
        cp ./xray_2go.sh "$SELF_DEST"
        _G_INIT_SYS=openrc
        mkdir -p "$_SVC_OPENRC_DIR"
        _svc_tpl_xray_openrc > "$_SVC_OPENRC_DIR/$_SVC_XRAY"
        _svc_remove_units() { return 1; }
        if module_xray_uninstall; then exit 41; fi
        [[ -e $_UNINSTALL_PENDING && ! -e $STATE_FILE && -e $SELF_DEST ]]
        ''',
        r'''platform_preflight() { touch "$WORK_DIR/unexpected-preflight"; }
        plugin_refresh_runtime() { touch "$WORK_DIR/unexpected-plugins"; }
        main <<< 0
        if (_install_main_script); then exit 42; fi
        [[ -e $_UNINSTALL_PENDING && ! -e $STATE_FILE && ! -e $PLUGIN_DIR &&
            ! -e $WORK_DIR/unexpected-preflight && ! -e $WORK_DIR/unexpected-plugins ]]
        ''',
        r'''_G_INIT_SYS=openrc
        _svc_remove_units() { [[ ${detected:-} == 1 ]]; }
        main <<< 1
        [[ ! -e $_UNINSTALL_PENDING && ! -e $STATE_FILE && ! -e $SELF_DEST ]]
        [[ $(<"$_CERT_DIR/unowned.fixture.invalid/fullchain.pem") == keep ]]
        ''',
    )
    with XraySandbox() as sandbox:
        for stage in stages:
            result = subprocess.run(
                ['bash', '-lc', stubs + stage], cwd=ROOT, env=sandbox.environment(),
                capture_output=True, text=True, timeout=15, check=False,
            )
            assert result.returncode == 0, result.stdout + result.stderr


def _probe_uninstall_finalization_retry(sandbox, fail_at, caught_signal="", expected_rc=1):
    work = sandbox.root / "etc/xray2go"
    work.mkdir(parents=True)
    pending = work / ".uninstall_pending"
    pending.touch()
    config = work / "config.json"
    config.write_text("fixture config\n")
    independent = work / "plugins/custom.sh"
    independent.parent.mkdir()
    independent.write_text("# independent plugin\n")

    entry = sandbox.root / "usr/local/bin/xray2go"
    backup = entry.with_suffix(".bak")
    shortcut = entry.with_name("s")
    entry.parent.mkdir(parents=True)
    # Keep the real ownership signature and main() dispatch; install only sandbox stubs.
    footer = '    main "$@"\nfi\n'
    assert TEXT.endswith(footer)
    installed = TEXT[:-len(footer)] + '    source "$X2G_TEST_ROOT/uninstall-hooks.sh" || exit 90\n' + footer
    entry.write_text(installed, encoding="utf-8")
    entry.chmod(0o755)
    backup.write_text(installed, encoding="utf-8")
    shortcut.symlink_to(entry.name)

    trace = sandbox.root / "unlink.trace"
    startup = sandbox.root / "unexpected-startup"
    (sandbox.root / "uninstall-hooks.sh").write_text(r'''
        [[ ${X2G_TEST_MODE:-0} == 1 && $0 == "$SELF_DEST" ]] || exit 91
        printf 'EXECUTED_ENTRY=%s\n' "$0"
        check_root() { :; }
        platform_detect_init() { _G_INIT_SYS=openrc; }
        rc-service() { [[ $2 == status ]] || exit 92; return 1; }
        fw_force_cleanup() { :; }
        lifecycle_rollback_sysctl() { :; }
        lifecycle_rollback_hosts() { :; }
        prompt() { IFS= read -r "$2"; }
        platform_preflight() { printf 'preflight\n' >> "$X2G_TEST_ROOT/unexpected-startup"; return 93; }
        st_init() { printf 'state\n' >> "$X2G_TEST_ROOT/unexpected-startup"; return 93; }
        plugin_refresh_runtime() { printf 'plugin\n' >> "$X2G_TEST_ROOT/unexpected-startup"; return 93; }
        rm() {
            local target
            case "${!#}" in
                "$_UNINSTALL_PENDING") target=pending ;;
                "$SELF_DEST") target=entry ;;
                *) command rm "$@"; return $? ;;
            esac
            if flock -n "$_LOCK_FILE" true; then exit 94; fi
            printf '%s\n' "$target" >> "$X2G_TEST_ROOT/unlink.trace"
            if [[ $target == "$FAIL_AT" ]]; then
                [[ -n $CAUGHT_SIGNAL ]] || return 1
                command rm "$@" || return 95
                kill -s "$CAUGHT_SIGNAL" "$BASHPID"
                # Model rm being interrupted just after unlinking the final entry.
                [[ $target != entry ]]
                return $?
            fi
            command rm "$@"
        }
    ''', encoding="utf-8")

    env = sandbox.environment()
    env.pop("BASH_ENV", None)

    def launch(failure, sig, expected):
        exchanges = [("检测到未完成卸载", b"1\ny\n")]
        pages, result = _console_pty(
            sandbox, "", exchanges, exit_code=expected, command=str(entry),
            env_overrides={"FAIL_AT": failure, "CAUGHT_SIGNAL": sig}, return_status=True,
        )
        return result, "".join(pages)

    failed_rc, failed_output = launch(fail_at, caught_signal, expected_rc)
    assert failed_rc == expected_rc, failed_output
    assert f"EXECUTED_ENTRY={entry}" in failed_output and "检测到未完成卸载" in failed_output, failed_output
    if fail_at == "entry" and caught_signal:
        assert trace.read_text().splitlines() == ["pending", "entry"], failed_output
        assert not pending.exists() and not entry.exists(), failed_output
        assert not startup.exists() and independent.read_text() == "# independent plugin\n"
        return
    assert entry.is_file() and os.access(entry, os.X_OK), f"Lost executable retry entry:\n{failed_output}"
    assert pending.is_file(), f"Lost pending marker:\n{failed_output}"
    assert entry.read_text(encoding="utf-8") == installed
    assert not config.exists() and not backup.exists() and not shortcut.is_symlink()
    attempts = ["pending"] if fail_at == "pending" else ["pending", "entry"]
    assert trace.read_text().splitlines() == attempts, failed_output
    if not caught_signal:
        assert any("重试" in line and str(entry) in line for line in failed_output.splitlines()), failed_output
    assert not startup.exists()

    retry_rc, retry_output = launch("", "", 0)
    assert retry_rc == 0, retry_output
    assert f"EXECUTED_ENTRY={entry}" in retry_output and "检测到未完成卸载" in retry_output, retry_output
    assert "xray2go 卸载完成" in retry_output and not startup.exists(), retry_output
    assert trace.read_text().splitlines() == attempts + ["pending", "entry"], retry_output
    assert not pending.exists() and not entry.exists()
    assert independent.read_text() == "# independent plugin\n"


def test_uninstall_pending_unlink_failure_keeps_executable_retry_entry():
    with XraySandbox() as sandbox:
        _probe_uninstall_finalization_retry(sandbox, "pending")


def test_uninstall_entry_unlink_failure_restores_pending_for_executable_retry():
    with XraySandbox() as sandbox:
        _probe_uninstall_finalization_retry(sandbox, "entry")


def test_uninstall_defers_signals_during_final_unlinks():
    for caught_signal, expected_rc in (("HUP", 129), ("INT", 130), ("TERM", 143)):
        for target in ("pending", "entry"):
            with XraySandbox() as sandbox:
                _probe_uninstall_finalization_retry(sandbox, target, caught_signal, expected_rc)


def test_openrc_hosts_patch_only_adds_and_removes_exact_marked_entries():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR" "$(dirname "$_HOSTS_FILE")"
        printf '127.0.0.1 localhost\n192.0.2.8 fixture\n' > "$_HOSTS_FILE"
        is_openrc() { return 0; }
        lifecycle_apply_hosts_patch
        [[ $(grep -c 'xray2go-managed' "$_HOSTS_FILE") == 1 ]]
        [[ ! -e $_HOSTS_BAK ]]
        grep -Fqx '::1 localhost # xray2go-managed' "$_HOSTS_FILE"
        grep -Fqx '192.0.2.8 fixture' "$_HOSTS_FILE"
        printf '127.0.0.1 localhost # xray2go-managed custom-change\n' >> "$_HOSTS_FILE"
        lifecycle_rollback_hosts
        grep -Fqx '127.0.0.1 localhost # xray2go-managed custom-change' "$_HOSTS_FILE"
        ! grep -Fqx '::1 localhost # xray2go-managed' "$_HOSTS_FILE"
        printf 'legacy fixture
' > "$_HOSTS_BAK"
        lifecycle_rollback_hosts
        grep -Fqx 'legacy fixture' "$_HOSTS_BAK"
        grep -Fqx '192.0.2.8 fixture' "$_HOSTS_FILE"
    ''')


def test_config_hash_is_written_only_after_confirmed_service_health():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf 'fixture config\n' > "$CONFIG_FILE"
        is_systemd() { return 0; }
        svc_apply_xray() { :; }
        svc_reload_daemon() { :; }
        svc_exec_mut() { [[ $1 == restart ]]; }
        svc_verify_health() { return 1; }
        if svc_reload_xray; then exit 1; fi
        [[ ! -e $_CONFIG_HASH_FILE ]]
    ''')


# Candidates keep the real main/handshake code; only host-facing startup and dispatch
# are replaced. All fixture files and commands stay inside XraySandbox.
_SCRIPT_UPDATE_FIXTURE = r'''
    source ./xray_2go.sh
    mkdir -p "$(dirname "$SELF_DEST")" "$WORK_DIR"
    printf 'current\n' > "$SELF_DEST"
    printf 'previous\n' > "$SELF_DEST.bak"
    cp -p "$SELF_DEST" "$WORK_DIR/expected-current"
    cp -p "$SELF_DEST.bak" "$WORK_DIR/expected-backup"
    curl() {
        local url=''
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -o) local target="$2"; shift ;;
                https://*) url="$1" ;;
            esac
            shift
        done
        [[ $url == https://raw.githubusercontent.com/Luckylos/xray-2go/main/xray_2go.sh ]] || return 1
        python3 - "$target" "$WORK_DIR/candidate-hooks" <<'CANDIDATE'
import sys
from pathlib import Path
text = Path('xray_2go.sh').read_text()
entry = 'if [ "${BASH_SOURCE[0]}" = "$0" ]; then\n    main "$@"\nfi\n'
assert text.endswith(entry)
Path(sys.argv[1]).write_text(text[:-len(entry)] + Path(sys.argv[2]).read_text() + '\n' + entry)
CANDIDATE
    }
'''


def test_runtime_script_update_startup_failure_restores_publication():
    for existing_shortcut in (False, True):
        out = run_bash(_SCRIPT_UPDATE_FIXTURE + (
            'ln -s "$SELF_DEST" "$SHORTCUT"\n' if existing_shortcut else ''
        ) + r'''
            cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() { printf 'preflight\n' >> "$WORK_DIR/events"; return 42; }
st_init() { printf 'unexpected-state\n' >> "$WORK_DIR/events"; return 0; }
plugin_refresh_runtime() { printf 'unexpected-plugins\n' >> "$WORK_DIR/events"; return 0; }
cli_dispatch() { printf 'unexpected-menu\n' >> "$WORK_DIR/events"; return 0; }
HOOKS
            if module_config_update_shortcut; then exit 81; fi
            cmp "$SELF_DEST" "$WORK_DIR/expected-current" || exit 82
            cmp "$SELF_DEST.bak" "$WORK_DIR/expected-backup" || exit 83
            [[ $(<"$WORK_DIR/events") == preflight ]] || exit 84
            printf 'startup rollback passed\n'
        ''' + (
            '[[ $(readlink "$SHORTCUT") == "$SELF_DEST" ]] || exit 85\n'
            if existing_shortcut else '[[ ! -e $SHORTCUT && ! -L $SHORTCUT ]] || exit 86\n'
        ))
        assert 'startup rollback passed' in out, out


def test_runtime_script_update_early_rollback_failure_blocks_old_menu():
    result = run_bash_result(_SCRIPT_UPDATE_FIXTURE + r'''
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() { return 42; }
cli_dispatch() { echo 'unexpected new menu'; }
HOOKS
        rm() {
            if [[ ${@: -1} == "$SHORTCUT" ]]; then
                if command flock -n "$_LOCK_FILE" true; then return 91; fi
                : > "$WORK_DIR/rollback-failed-under-lock"
                return 92
            fi
            command rm "$@"
        }
        ( module_config_update_shortcut; echo 'old menu resumed' )
        rc=$?
        [[ -f $WORK_DIR/rollback-failed-under-lock && -L $SHORTCUT ]] || exit 81
        cmp "$SELF_DEST" "$WORK_DIR/expected-current" || exit 82
        cmp "$SELF_DEST.bak" "$WORK_DIR/expected-backup" || exit 83
        compgen -G "${SELF_DEST%/*}/.xray2go-update.*" >/dev/null || exit 84
        command flock -n "$_LOCK_FILE" true || exit 85
        exit "$rc"
    ''')
    assert 'old menu resumed' not in result.stdout and 'unexpected new menu' not in result.stdout, result.stdout
    assert result.returncode == 42, result.stdout
    assert '更新恢复或清理失败，请检查暂存目录' in result.stdout, result.stdout


def test_runtime_script_update_unlock_failure_rolls_back_under_original_lock():
    out = run_bash(_SCRIPT_UPDATE_FIXTURE + r'''
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() { :; }
st_init() { :; }
plugin_refresh_runtime() {
    trap '
        [[ -L $SHORTCUT ]] && cmp -s "$SELF_DEST.bak" "$WORK_DIR/expected-current" &&
            printf "stopped before rollback\n" > "$WORK_DIR/stopped"
        exit 143
    ' TERM
    printf '%s\n' "$BASHPID" > "$WORK_DIR/candidate-pid"
}
cli_dispatch() { echo 'unexpected new menu'; }
HOOKS
        flock() {
            if [[ $* == '-u 9' && ! -e $WORK_DIR/unlock-failed ]]; then
                if compgen -G "${SELF_DEST%/*}/.xray2go-update.*" >/dev/null; then
                    : > "$WORK_DIR/staged-at-unlock"
                fi
                : > "$WORK_DIR/unlock-failed"
                return 74
            fi
            command flock "$@"
        }
        rm() {
            if [[ ${@: -1} == "$SHORTCUT" ]]; then
                if command flock -n "$_LOCK_FILE" true; then return 91; fi
                [[ -f $WORK_DIR/stopped ]] || return 92
                : > "$WORK_DIR/rolled-back-under-lock"
            fi
            command rm "$@"
        }
        ( module_config_update_shortcut; rc=$?; echo "old menu resumed: $rc" )
        [[ -f $WORK_DIR/staged-at-unlock && -f $WORK_DIR/rolled-back-under-lock ]] || exit 81
        ! kill -0 "$(<"$WORK_DIR/candidate-pid")" 2>/dev/null || exit 82
        cmp "$SELF_DEST" "$WORK_DIR/expected-current" || exit 83
        cmp "$SELF_DEST.bak" "$WORK_DIR/expected-backup" || exit 84
        [[ ! -e $SHORTCUT && ! -L $SHORTCUT ]] || exit 85
        ! compgen -G "${SELF_DEST%/*}/.xray2go-update.*" || exit 86
        command flock -n "$_LOCK_FILE" true || exit 87
    ''')
    assert 'old menu resumed: 74' in out and 'unexpected new menu' not in out, out
    assert '已回滚' in out, out


def test_runtime_script_update_gate_preparation_failure_restores_publication():
    out = run_bash(_SCRIPT_UPDATE_FIXTURE + r'''
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() { :; }
st_init() { :; }
plugin_refresh_runtime() { mv -- "$_LOCK_FILE" "$_LOCK_FILE.parked"; }
cli_dispatch() { echo 'unexpected new menu'; }
HOOKS
        ( module_config_update_shortcut; rc=$?; echo "old menu resumed: $rc" )
        [[ -f $_LOCK_FILE.parked ]] || exit 81
        cmp "$SELF_DEST" "$WORK_DIR/expected-current" || exit 82
        cmp "$SELF_DEST.bak" "$WORK_DIR/expected-backup" || exit 83
        [[ ! -e $SHORTCUT && ! -L $SHORTCUT ]] || exit 84
        ! compgen -G "${SELF_DEST%/*}/.xray2go-update.*" || exit 85
    ''')
    assert 'old menu resumed: 1' in out and 'unexpected new menu' not in out, out


def test_runtime_script_update_release_preserves_successor_writes():
    cases = (('gate_failure', 46), ('HUP', 129), ('INT', 130), ('TERM', 143), ('unknown', 75), ('unknown_term', 143))
    for scenario, expected_rc in cases:
        result = run_bash_result(_SCRIPT_UPDATE_FIXTURE + f'\nscenario={scenario}\n' + r'''
            cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() { :; }
st_init() { :; }
plugin_refresh_runtime() { :; }
flock() {
    [[ $1 == -x && ! -e /proc/$BASHPID/fd/9 ]] || return 91
    # Fixture barrier only: let an independent successor take the lock first.
    for ((i=0; i<200; i++)); do
        [[ ! -e $WORK_DIR/successor ]] || break
        sleep .01
    done
    [[ -f $WORK_DIR/successor ]] || return 92
    command flock "$@" || return 93
    printf 'gate failed after successor\n' > "$WORK_DIR/gate-failed"
    return 46
}
cli_dispatch() { echo 'unexpected new menu'; }
HOOKS
            flock() {
                if [[ $* == '-u 9' ]]; then
                    command flock "$@" || return
                    command flock -nx "$_LOCK_FILE" bash --noprofile --norc -c '
                        printf "successor script\n" > "$1"
                        printf "successor backup\n" > "$1.bak"
                        ln -sfn -- "successor shortcut" "$2"
                        : > "$3/successor"
                    ' _ "$SELF_DEST" "$SHORTCUT" "$WORK_DIR" || return 94
                    case "$scenario" in
                        gate_failure) : ;;
                        unknown) return 75 ;;
                        unknown_term) kill -TERM "$BASHPID"; return 75 ;;
                        # Async Bash ignores direct INT; the foreground supervisor forwards TERM.
                        INT) kill -INT "$supervisor"; sleep .1 ;;
                        *) kill -s "$scenario" "$BASHPID" ;;
                    esac
                else
                    command flock "$@"
                fi
            }
            (
                supervisor=$BASHPID
                trap _trap_int INT
                module_config_update_shortcut
                echo 'old menu resumed'
            )
            rc=$?
            [[ $(<"$SELF_DEST") == 'successor script' && $(<"$SELF_DEST.bak") == 'successor backup' &&
                $(readlink "$SHORTCUT") == 'successor shortcut' ]] || exit 81
            command flock -n "$_LOCK_FILE" true || exit 82
            if [[ $scenario == gate_failure ]]; then
                [[ $(<"$WORK_DIR/gate-failed") == 'gate failed after successor' ]] || exit 83
            fi
            shopt -s nullglob
            stages=("${SELF_DEST%/*}"/.xray2go-update.*)
            if [[ $scenario == unknown* ]]; then
                [[ ${#stages[@]} == 1 ]] || exit 84
                cmp "${stages[0]}/original" "$WORK_DIR/expected-current" || exit 85
                cmp "${stages[0]}/saved-backup" "$WORK_DIR/expected-backup" || exit 86
            else
                [[ ${#stages[@]} == 0 ]] || exit 87
            fi
            exit "$rc"
        ''')
        assert result.returncode == expected_rc, (scenario, result.returncode, result.stdout)
        assert 'old menu resumed' not in result.stdout and 'unexpected new menu' not in result.stdout, result.stdout
        assert ('部署锁释放结果不明，未回滚；暂存目录已保留' in result.stdout) == scenario.startswith('unknown'), result.stdout


def test_runtime_script_update_real_st_init_reuses_borrowed_lock():
    out = run_bash(_SCRIPT_UPDATE_FIXTURE + r'''
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
crypto_gen_uuid() { printf '00000000-0000-4000-8000-000000000001\n'; }
platform_preflight() { printf 'preflight\n' >> "$WORK_DIR/events"; }
flock() {
    if [[ $1 == -x ]]; then
        [[ ! -e /proc/$BASHPID/fd/9 && /proc/$BASHPID/fd/$2 -ef $_LOCK_FILE ]] || return 98
        command flock "$@" || return 99
        if command flock -n "$_LOCK_FILE" true; then return 100; fi
        printf '%s\n' "$2" > "$WORK_DIR/gate-fd"
        printf 'gate\n' >> "$WORK_DIR/events"
    elif [[ $1 == -u ]]; then
        printf 'unexpected unlock\n' >> "$WORK_DIR/events"
        return 91
    else
        command flock "$@"
    fi
}
plugin_refresh_runtime() {
    [[ -s $STATE_FILE ]] || return 92
    command flock -n "$_LOCK_FILE" true && return 93
    # An initialization descendant deliberately retains the borrowed description.
    sleep 10 </dev/null >/dev/null 2>&1 &
    borrowed_fd_pid=$!
    trap 'kill -TERM "$borrowed_fd_pid" 2>/dev/null || :; wait "$borrowed_fd_pid" 2>/dev/null || :; _trap_exit' EXIT
    printf 'plugins\n' >> "$WORK_DIR/events"
}
cli_dispatch() {
    [[ -z $_TXN_LOCK_FD && ! -e /proc/$BASHPID/fd/9 &&
       ! -e /proc/$BASHPID/fd/$(<"$WORK_DIR/gate-fd") &&
       /proc/$borrowed_fd_pid/fd/9 -ef $_LOCK_FILE ]] || return 94
    command flock -n "$_LOCK_FILE" true || return 95
    [[ $(<"$WORK_DIR/events") == $'preflight\nplugins\ngate' ]] || return 96
    [[ $(jq -r .uuid "$STATE_FILE") == 00000000-0000-4000-8000-000000000001 ]] || return 97
    printf 'real state startup passed\n'
}
HOOKS
        ( module_config_update_shortcut; exit 98 ) || exit $?
    ''')
    assert 'real state startup passed' in out, out


def test_runtime_script_update_real_preflight_cancels_blocked_version():
    script = _SCRIPT_UPDATE_FIXTURE + r'''
        mkfifo "$WORK_DIR/version-fifo"
        cat > "$XRAY_BIN" <<'CORE'
#!/bin/bash
[[ $1 == version ]] || exit 91
cat "$X2G_TEST_ROOT/etc/xray2go/version-fifo" &
printf '%s %s\n' "$BASHPID" "$!" > "$X2G_TEST_ROOT/etc/xray2go/version-pids"
wait "$!"
CORE
        chmod 755 "$XRAY_BIN"
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_pkg_require() { :; }
st_init() { exit 92; }
plugin_refresh_runtime() { exit 93; }
cli_dispatch() { exit 94; }
HOOKS
        module_config_update_shortcut
    '''
    with XraySandbox() as sandbox, _core_cancel_subreaper():
        env = sandbox.environment()
        env.pop('BASH_ENV', None)
        work = sandbox.root / 'etc/xray2go'
        install = sandbox.root / 'usr/local/bin'
        with (sandbox.root / 'output').open('w+') as output:
            proc = subprocess.Popen(
                ['bash', '--noprofile', '--norc', '-c', script], cwd=ROOT, env=env,
                stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
            )
            unrelated = subprocess.Popen(['sleep', '60'])
            children = []
            try:
                deadline = time.monotonic() + 5
                while not (work / 'version-pids').exists() and proc.poll() is None and time.monotonic() < deadline:
                    time.sleep(.01)
                output.seek(0)
                assert (work / 'version-pids').exists(), output.read()
                children = [int(pid) for pid in (work / 'version-pids').read_text().split()]
                proc.send_signal(signal.SIGTERM)  # Only P; U/N must cancel the read-only task.
                assert proc.wait(timeout=3) == 130
                assert (install / 'xray2go').read_text() == 'current\n'
                assert (install / 'xray2go.bak').read_text() == 'previous\n'
                assert not (install / 's').exists() and not (install / 's').is_symlink()
                assert not list(install.glob('.xray2go-update.*'))
                deadline = time.monotonic() + 1
                while time.monotonic() < deadline:
                    for pid in children:
                        with suppress(ChildProcessError):
                            os.waitpid(pid, os.WNOHANG)
                    if all(not Path(f'/proc/{pid}').exists() for pid in children):
                        break
                    time.sleep(.01)
                assert all(not Path(f'/proc/{pid}').exists() for pid in children), children
                assert unrelated.poll() is None
                with work.with_suffix('.lock').open('w') as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                unrelated.terminate()
                unrelated.wait(timeout=5)
                with suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)
                for pid in children:
                    with suppress(ChildProcessError):
                        os.waitpid(pid, 0)


def test_runtime_script_update_missing_dependency_refuses_install():
    out = run_bash(_SCRIPT_UPDATE_FIXTURE + r'''
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
command() {
    if [[ $1 == -v && $2 == curl ]]; then return 1; fi
    builtin command "$@"
}
apt-get() { printf 'unexpected install\n' > "$WORK_DIR/installed"; return 1; }
dnf() { apt-get "$@"; }
yum() { apt-get "$@"; }
apk() { apt-get "$@"; }
st_init() { exit 92; }
plugin_refresh_runtime() { exit 93; }
cli_dispatch() { exit 94; }
HOOKS
        if module_config_update_shortcut; then exit 95; fi
        [[ ! -e $WORK_DIR/installed ]] || exit 96
        cmp "$SELF_DEST" "$WORK_DIR/expected-current" || exit 97
        cmp "$SELF_DEST.bak" "$WORK_DIR/expected-backup" || exit 98
        [[ ! -L $SHORTCUT ]] || exit 99

        # Ordinary startup still uses the existing dependency installer; every
        # package-manager command is a fixture function with no host effects.
        installed=0
        command() {
            if [[ $1 == -v ]]; then
                case "$2" in
                    fixture-bin) [[ $installed == 1 ]]; return ;;
                    apt-get) return 0 ;;
                esac
            fi
            builtin command "$@"
        }
        apt-get() { [[ $* == 'install -y --no-install-recommends fixture-package' ]] || return 1; installed=1; }
        platform_pkg_require fixture-package fixture-bin || exit 100
        [[ $installed == 1 ]] || exit 101
    ''')
    assert '请由系统提供支持 HTTPS 的 curl' in out, out


def test_runtime_script_update_installs_and_runs_main_branch():
    result = run_bash_result(_SCRIPT_UPDATE_FIXTURE + r'''
        printf '%s\n' '{"custom_plugin":{"enabled":true}}' > "$STATE_FILE"
        printf ': > "$X2G_TEST_ROOT/bad-bash-env"\n' > "$WORK_DIR/bash-env"
        export BASH_ENV="$WORK_DIR/bash-env"
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { [[ ! -e $X2G_TEST_ROOT/bad-bash-env ]] || exit 91; }
platform_detect_init() { :; }
_transaction_lock_acquire() { exit 92; }
record_init() {
    if flock -n "$_LOCK_FILE" true; then exit 94; fi
    printf '%s:%s\n' "$BASHPID" "$1" >> "$WORK_DIR/events"
}
platform_preflight() { record_init preflight; }
st_init() { record_init state; }
plugin_refresh_runtime() { record_init plugins; }
cli_dispatch() {
    [[ "$0" == "$SELF_DEST" && -x "$0" ]] || exit 95
    [[ $(readlink "$SHORTCUT") == xray2go ]] || exit 96
    cmp "$SELF_DEST.bak" "$WORK_DIR/expected-current" || exit 97
    grep -Fxq '{"custom_plugin":{"enabled":true}}' "$STATE_FILE" || exit 98
    [[ $(<"$WORK_DIR/events") == "$BASHPID:preflight"$'\n'"$BASHPID:state"$'\n'"$BASHPID:plugins" ]] || exit 99
    [[ ! -e /proc/$BASHPID/fd/9 ]] || exit 100
    printf 'new menu loaded\n'
    IFS= read -r choice && [[ $choice == 'menu input' ]] || exit 102
    flock -n "$_LOCK_FILE" bash -c 'printf "concurrent backup\n" > "$1"' _ "$SELF_DEST.bak" || exit 103
    return 37
}
HOOKS
        ( module_dispatch config update_shortcut || :; echo 'old menu resumed' ) <<< 'menu input'
        rc=$?
        ! compgen -G "${SELF_DEST%/*}/.xray2go-update.*" || exit 101
        [[ $(<"$SELF_DEST.bak") == 'concurrent backup' ]] || exit 104
        grep -Fxq '# XRAY2GO_UPDATE_HANDSHAKE=2' "$SELF_DEST" || exit 105
        [[ $(readlink "$SHORTCUT") == xray2go ]] || exit 106
        exit "$rc"
    ''')
    assert result.returncode == 37, result.stdout
    assert 'new menu loaded' in result.stdout and 'old menu resumed' not in result.stdout


def test_runtime_script_update_rejects_missing_marker_and_early_exit():
    run_bash(_SCRIPT_UPDATE_FIXTURE + r'''
        set -e
        curl() {
            while [[ $1 != -o ]]; do shift; done
            {
                printf '#!/usr/bin/env bash\n'
                if [[ $scenario == early_exit ]]; then printf '# XRAY2GO_UPDATE_HANDSHAKE=2\n'; fi
                printf 'printf "%%s\\n" early > "$X2G_TEST_ROOT/executed"\nexit 0\n'
            } > "$2"
        }
        mv() {
            printf 'rename\n' >> "$WORK_DIR/renames"
            command mv "$@"
        }
        for scenario in no_marker early_exit; do
            if module_config_update_shortcut; then exit 81; fi
            cmp "$SELF_DEST" "$WORK_DIR/expected-current"
            cmp "$SELF_DEST.bak" "$WORK_DIR/expected-backup"
            [[ ! -L $SHORTCUT ]]
            if [[ $scenario == no_marker ]]; then
                [[ ! -e $X2G_TEST_ROOT/executed && ! -e $WORK_DIR/renames ]]
            else
                [[ -s $X2G_TEST_ROOT/executed && -s $WORK_DIR/renames ]]
            fi
        done
    ''')


def test_runtime_script_update_restores_previous_backup_on_failure_and_signal():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$(dirname "$SELF_DEST")" "$WORK_DIR"
        printf 'current\n' > "$SELF_DEST"
        printf 'previous\n' > "$SELF_DEST.bak"
        ln -s "$SELF_DEST" "$SHORTCUT"
        control=$(mktemp -d "$X2G_TEST_ROOT/direct-handoff.XXXXXX")
        curl() {
            while [[ $1 != -o ]]; do shift; done
            printf '#!/usr/bin/env bash\n# XRAY2GO_UPDATE_HANDSHAKE=2\nexit 0\n' > "$2"
        }
        mv() {
            if [[ ${@: -2:1} == */xray2go && ${@: -1} == "$SELF_DEST" ]]; then
                printf '%s\n' "$scenario" >> "$X2G_TEST_ROOT/replace-events"
                if [[ $scenario == replace ]]; then return 1; fi
                command mv "$@" || return 1
                if [[ $scenario == parent_term ]]; then
                    kill -TERM "$supervisor"
                    sleep .2
                else
                    kill -s "$scenario" "$BASHPID"
                fi
                return
            fi
            command mv "$@"
        }
        for scenario in replace INT TERM; do
            if ( _install_main_script "$control" ); then exit 1; fi
            [[ $(<"$SELF_DEST") == current && $(<"$SELF_DEST.bak") == previous ]] || exit 1
        done
        (
            trap '_trap_int' TERM
            supervisor=$BASHPID scenario=parent_term
            module_config_update_shortcut
        ) && exit 1
        [[ $(<"$SELF_DEST") == current && $(<"$SELF_DEST.bak") == previous ]]
        [[ $(<"$X2G_TEST_ROOT/replace-events") == $'replace\nINT\nTERM\nparent_term' ]]
    ''')


def test_runtime_script_update_parent_term_waits_for_startup_to_stop():
    script = _SCRIPT_UPDATE_FIXTURE + r'''
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() {
    trap '
        sleep .2
        if grep -Fqx "# XRAY2GO_UPDATE_HANDSHAKE=2" "$SELF_DEST" &&
           cmp -s "$SELF_DEST.bak" "$WORK_DIR/expected-current" && [ -L "$SHORTCUT" ]; then
            printf "stopped before rollback\n" > "$WORK_DIR/child-stopped"
        fi
        exit 143
    ' TERM
    printf '%s\n' "$BASHPID" > "$WORK_DIR/started"
    while :; do sleep .05; done
}
st_init() { exit 91; }
plugin_refresh_runtime() { exit 92; }
cli_dispatch() { exit 93; }
HOOKS
        module_config_update_shortcut
    '''
    with XraySandbox() as sandbox:
        env = sandbox.environment()
        env.pop('BASH_ENV', None)
        work = sandbox.root / 'etc/xray2go'
        install = sandbox.root / 'usr/local/bin'
        with (sandbox.root / 'output').open('w+') as output:
            proc = subprocess.Popen(
                ['bash', '--noprofile', '--norc', '-c', script], cwd=ROOT, env=env,
                stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
            )
            completed = False
            try:
                deadline = time.monotonic() + 5
                while not (work / 'started').exists() and proc.poll() is None and time.monotonic() < deadline:
                    time.sleep(.01)
                output.seek(0)
                assert (work / 'started').exists(), output.read()
                assert (install / 's').is_symlink()
                proc.send_signal(signal.SIGTERM)  # P only; U must forward to N and wait.
                assert proc.wait(timeout=5) == 130
                assert (work / 'child-stopped').read_text() == 'stopped before rollback\n'
                assert (install / 'xray2go').read_text() == 'current\n'
                assert (install / 'xray2go.bak').read_text() == 'previous\n'
                assert not (install / 's').exists() and not (install / 's').is_symlink()
                assert not list(install.glob('.xray2go-update.*'))
                with work.with_suffix('.lock').open('w') as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                completed = True
            finally:
                if not completed:
                    with suppress(ProcessLookupError):
                        os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait(timeout=5)


def test_argo_domain_probe_reports_http_and_obeys_total_budget():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.domain="origin.fixture.invalid"'
        curl() {
            [[ "$*" == *'--max-time 15'* ]] || return 1
            printf '%s' "$http_status"
        }
        http_status=404
        output=$(argo_check_health)
        [[ $output == *'HTTP 404'* && $output == *'客户端'* ]]
        http_status=502
        if output=$(argo_check_health 2>&1); then exit 1; fi
        [[ $output == *'HTTP 502'* ]]
        http_status=000
        if output=$(argo_check_health 2>&1); then exit 1; fi
        [[ $output == *'未收到 HTTP 响应'* ]]
    ''', timeout=20)


def test_xray_core_upgrade_verifies_release_and_restores_running_core():
    result = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        _G_INIT_SYS=systemd
        supervisor=$BASHPID
        mkdir -p "$WORK_DIR" "$_SVC_OPENRC_DIR"
        fixture=$(mktemp -d "$WORK_DIR/fixture.XXXXXX")
        export fixture CONFIG_FILE
        printf 'existing config\n' > "$CONFIG_FILE"
        cp "$CONFIG_FILE" "$fixture/config"
        cat > "$fixture/current" <<'CORE'
#!/bin/bash
if [ "$1" = version ]; then
    printf 'Xray 26.3.27 (Xray, Penetrates Everything.)\n'
elif [ "$1" = -test ] && [ "$2" = -c ]; then
    if [ "$3" = "$CONFIG_FILE" ]; then
        [ ! -e "$fixture/reject-config" ] && cmp -s "$fixture/config" "$3"
    else
        exit 0
    fi
else
    exit 1
fi
CORE
        chmod 755 "$fixture/current"
        cp -p "$fixture/current" "$XRAY_BIN"
        sed 's/26\.3\.27/26.11.9/' "$fixture/current" > "$fixture/new"
        python3 - "$fixture" <<'PYZIP'
from pathlib import Path
import sys
from zipfile import ZipFile
work = Path(sys.argv[1])
with ZipFile(work / 'release.zip', 'w') as release:
    release.write(work / 'new', 'xray')
PYZIP
        tag=v26.11.9
        curl() {
            case "$*" in
                *'/releases/latest') printf '{"tag_name":"%s"}\n' "$tag" ;;
                *'.zip.dgst')
                    if [ "$scenario" = bad-digest ]; then
                        printf 'SHA2-256= %064d\n' 0
                    else
                        printf 'SHA2-256= %s\n' "$(sha256sum "$fixture/release.zip" | cut -d' ' -f1)"
                    fi ;;
                *'.zip')
                    command flock -n "$_LOCK_FILE" true || return 125
                    printf 'download\n' >> "$fixture/events"
                    while [ "$1" != -o ]; do shift; done
                    cp "$fixture/release.zip" "$2" ;;
                *) return 1 ;;
            esac
        }
        prompt() {
            [[ $BASHPID == "$supervisor" ]] && flock -n "$_LOCK_FILE" true || return 1
            printf 'confirm\n' >> "$fixture/events"
            if [ "$scenario" = concurrent ]; then
                cp "$fixture/new" "$XRAY_BIN"
                chmod 755 "$XRAY_BIN"
            fi
            printf -v "$2" '%s' "$answer"
        }
        fake_status() {
            if flock -n "$_LOCK_FILE" true; then
                touch "$fixture/query-without-lock"
                return 125
            fi
            if [ -n "${status_rc:-}" ]; then return "$status_rc"; fi
            if [ -e "$fixture/running" ]; then return 0; fi
            return 3
        }
        fake_restart() {
            if flock -n "$_LOCK_FILE" true; then
                touch "$fixture/restart-without-lock"
                return 125
            fi
            "$XRAY_BIN" version | awk '{print $2}' >> "$fixture/events"
            touch "$fixture/running"
        }
        systemctl() {
            case "$*" in
                'is-active --quiet xray2go') fake_status ;;
                'show --property=LoadState --value xray2go.service')
                    printf '%s\n' "${load_state:-loaded}"
                    return "${load_rc:-0}" ;;
                'show --property=ActiveState --value xray2go.service')
                    [ "${active_state:-inactive}" != bus-error ] || return 1
                    printf '%s\n' "${active_state:-inactive}" ;;
                'restart xray2go') fake_restart ;;
                *) return 125 ;;
            esac
        }
        rc-service() {
            case "$*" in
                'xray2go status') fake_status ;;
                'xray2go restart') fake_restart ;;
                *) return 125 ;;
            esac
        }
        svc_verify_health() {
            if "$XRAY_BIN" version | grep -qF 26.11.9; then
                case "$scenario" in
                    rollback) return 1 ;;
                    interrupted) kill -TERM "$BASHPID" ;;
                esac
            fi
            [ -e "$fixture/running" ]
        }

        scenario=cancel answer=n
        module_dispatch xray upgrade
        cmp "$XRAY_BIN" "$fixture/current"
        ! grep -qx download "$fixture/events" || exit 1

        : > "$fixture/events"
        answer=y tag=v26.3.27
        module_dispatch xray upgrade
        test ! -s "$fixture/events"
        tag=v25.12.9
        module_dispatch xray upgrade
        test ! -s "$fixture/events"

        tag=v26.11.9 scenario=bad-digest
        if module_dispatch xray upgrade; then exit 1; fi
        cmp "$XRAY_BIN" "$fixture/current"
        tag=v26.12.0 scenario=wrong-release
        if module_dispatch xray upgrade; then exit 1; fi
        cmp "$XRAY_BIN" "$fixture/current"
        tag=v26.11.9
        : > "$fixture/events"
        scenario=concurrent
        if module_dispatch xray upgrade; then exit 1; fi
        cmp "$XRAY_BIN" "$fixture/new"
        ! grep -qx download "$fixture/events" || exit 1
        cp -p "$fixture/current" "$XRAY_BIN"
        touch "$fixture/running" "$fixture/reject-config"
        scenario=invalid-config
        if module_dispatch xray upgrade; then exit 1; fi
        cmp "$XRAY_BIN" "$fixture/current"
        ! grep -Eq '^26\.' "$fixture/events" || exit 1
        rm "$fixture/reject-config"

        : > "$fixture/events"
        scenario=rollback
        if module_dispatch xray upgrade; then exit 1; fi
        cmp "$XRAY_BIN" "$fixture/current"
        test "$(tail -n 2 "$fixture/events")" = $'26.11.9\n26.3.27'

        : > "$fixture/events"
        scenario=interrupted
        if module_dispatch xray upgrade; then exit 1; else test "$?" -eq 143 || exit 1; fi
        cmp "$XRAY_BIN" "$fixture/current"
        test "$(tail -n 2 "$fixture/events")" = $'26.11.9\n26.3.27'

        : > "$fixture/events"
        scenario=upgrade
        module_dispatch xray upgrade
        cmp "$XRAY_BIN" "$fixture/new"
        test "$(tail -n 1 "$fixture/events")" = 26.11.9
        rm "$fixture/running"
        for inactive_load_state in loaded masked merged; do
            cp -p "$fixture/current" "$XRAY_BIN"
            : > "$fixture/events"
            load_state=$inactive_load_state module_dispatch xray upgrade
            cmp "$XRAY_BIN" "$fixture/new"
            test ! -e "$fixture/running"
            cmp "$CONFIG_FILE" "$fixture/config"
            ! grep -Eq '^26\.' "$fixture/events" || exit 1
        done

        check_refused_status() {
            cp -p "$fixture/current" "$XRAY_BIN"
            : > "$fixture/events"
            if module_dispatch xray upgrade; then
                printf 'unexpected upgrade: init=%s rc=%s load=%s active=%s\n' \
                    "$_G_INIT_SYS" "$status_rc" "${load_state:-loaded}" "${active_state:-inactive}"
                return 1
            fi
            cmp "$XRAY_BIN" "$fixture/current" || return 1
            ! grep -Eq '^26\.' "$fixture/events"
        }
        for status_rc in 1 4 126; do check_refused_status; done
        status_rc=3
        load_state=not-found check_refused_status
        load_rc=1 check_refused_status
        active_state=activating check_refused_status
        active_state=bus-error check_refused_status

        _G_INIT_SYS=openrc
        # OpenRC 1 is not a stopped service, with or without an init script.
        status_rc=1 check_refused_status
        touch "$_SVC_OPENRC_DIR/$_SVC_XRAY"
        status_rc=1 check_refused_status
        status_rc=2 check_refused_status
        : > "$fixture/events"
        status_rc=3 module_dispatch xray upgrade
        cmp "$XRAY_BIN" "$fixture/new"
        test ! -e "$fixture/running"
        ! grep -Eq '^26\.' "$fixture/events" || exit 1
        cp -p "$fixture/current" "$XRAY_BIN"
        touch "$fixture/running"
        : > "$fixture/events"
        status_rc=0 module_dispatch xray upgrade
        cmp "$XRAY_BIN" "$fixture/new"
        test "$(tail -n 1 "$fixture/events")" = 26.11.9
        test ! -e "$fixture/query-without-lock" && test ! -e "$fixture/restart-without-lock"
        test ! -e "$_XRAY_UPGRADE_ROLLBACK"
        flock -n "$_LOCK_FILE" true

        rm "$XRAY_BIN" "$CONFIG_FILE"
        download_xray
        cmp "$XRAY_BIN" "$fixture/new"
        : > "$fixture/events"
        download_xray
        test ! -s "$fixture/events"
        test -z "$(find "$WORK_DIR" -maxdepth 1 -name '.xray-*.*' -print)"
        printf 'CORE_UPGRADE_CHECKS_PASSED\n'
    ''')
    assert result.returncode == 0, result.stdout
    assert 'CORE_UPGRADE_CHECKS_PASSED' in result.stdout


_CORE_ROLLBACK_FIXTURE = r'''
    source ./xray_2go.sh
    set -e
    _G_INIT_SYS=systemd
    mkdir -p "$WORK_DIR"
    old=v26.3.27 new=v26.11.9
    record="$WORK_DIR/.xray-core-rollback"
    events="$WORK_DIR/events"
    make_core() {
        printf '#!/bin/bash\ncase "$1" in version) echo "Xray %s" ;; -test) exit 0 ;; *) exit 1 ;; esac\n# %s\n' \
            "${2#v}" "$3" > "$1"
        chmod 755 "$1"
    }
    make_core "$WORK_DIR/old" "$old" original
    make_core "$WORK_DIR/new" "$new" release
    command cp -p "$WORK_DIR/old" "$XRAY_BIN"
    printf 'existing config\n' > "$CONFIG_FILE"
    : > "$WORK_DIR/running"
    : > "$events"
    curl() { printf 'unexpected curl\n' >> "$events"; return 125; }
    _xray_latest_tag() { printf 'latest\n' >> "$events"; printf '%s' "$new"; }
    _xray_stage_release() {
        printf 'download\n' >> "$events"
        command cp -p "$WORK_DIR/new" "$2/xray"
    }
    prompt() { printf 'prompt\n' >> "$events"; printf -v "$2" y; }
    rc-service() { printf 'unexpected rc-service\n' >> "$events"; return 125; }
    systemctl() {
        printf 'systemctl %s\n' "$*" >> "$events"
        case "$*" in
            'is-active --quiet xray2go') [ -e "$WORK_DIR/running" ] || return 3 ;;
            'show --property=LoadState --value xray2go.service') printf 'loaded\n' ;;
            'show --property=ActiveState --value xray2go.service') printf 'inactive\n' ;;
            'restart xray2go')
                if cmp -s "$XRAY_BIN" "$WORK_DIR/old" && [ "$scenario" = restart-service ]; then return 1; fi
                : > "$WORK_DIR/running" ;;
            *) return 125 ;;
        esac
    }
    svc_verify_health() {
        printf 'observe\n' >> "$events"
        if cmp -s "$XRAY_BIN" "$WORK_DIR/new" || [ "$scenario" = verify-service ]; then
            rm -f "$WORK_DIR/running"
            return 1
        fi
    }
    mv() {
        local src=${*: -2:1} dest=${*: -1}
        if [[ $dest == "$record" || $dest == "$XRAY_BIN" ]] && command flock -n "$_LOCK_FILE" true; then
            printf 'mutation without lock\n' >> "$events"
            return 125
        fi
        if [[ $src == */previous && ( $scenario == restore-binary || $scenario == update-and-restore ) ]]; then return 1; fi
        if [[ $src == */xray && $scenario == replace-mv ]]; then return 1; fi
        if [[ $dest == "$record" ]]; then
            if [[ $scenario == initial-record || ( $scenario == update-* && -f $record ) ]]; then return 1; fi
        elif [[ $src == */xray && $dest == "$XRAY_BIN" ]]; then
            jq -e --arg stage "${src%/xray}" --arg work "$WORK_DIR/" '
                .stage == ($stage | ltrimstr($work)) and .phase == "replace-pending"
            ' "$record" >/dev/null || return 125
        fi
        command mv "$@"
    }
    rm() {
        if [[ ${*: -1} == "$record" ]]; then
            if command flock -n "$_LOCK_FILE" true; then return 125; fi
            if [[ $scenario == clear-record && -f $record ]]; then return 1; fi
        fi
        command rm "$@"
    }
'''


def test_xray_core_upgrade_blocks_after_incomplete_rollback():
    for phase in ('restore-binary', 'restart-service', 'verify-service'):
        result = run_bash_result(f'scenario={phase}\n' + _CORE_ROLLBACK_FIXTURE + r'''
            if first=$(module_dispatch xray upgrade 2>&1); then exit 41; fi
            printf '%s\n' "$first"
            case "$scenario" in
                restore-binary) expected=new; [[ $first == *'恢复旧内核失败'* ]] ;;
                *) expected=old; [[ $first == *'已恢复旧内核，但 Xray 服务未能恢复运行'* ]] ;;
            esac
            cmp "$XRAY_BIN" "$WORK_DIR/$expected"
            : > "$events"
            if second=$(module_dispatch xray upgrade 2>&1); then
                printf 'SECOND_UPGRADE_FALSE_SUCCESS (%s):\n%s\n' "$scenario" "$second"
                exit 42
            fi
            printf '%s\n' "$second"
            [[ ! -s $events && $second == *"$scenario"* && $second == *"$record"* ]]
            stage=$(jq -er .stage "$record")
            [[ -d $WORK_DIR/$stage && $second == *"$WORK_DIR/$stage"* ]]
            old_hash=$(sha256sum < "$WORK_DIR/old")
            new_hash=$(sha256sum < "$WORK_DIR/new")
            jq -e --arg old "$old" --arg new "$new" --arg old_hash "${old_hash%% *}" \
                --arg new_hash "${new_hash%% *}" --arg phase "$scenario" '
                .old.tag == $old and .new.tag == $new and .old.sha256 == $old_hash and
                .new.sha256 == $new_hash and .phase == $phase
            ' "$record" >/dev/null
            if [[ $scenario == restore-binary ]]; then cmp "$WORK_DIR/$stage/previous" "$WORK_DIR/old"; fi
            cmp "$XRAY_BIN" "$WORK_DIR/$expected"
            flock -n "$_LOCK_FILE" true
        ''')
        assert result.returncode == 0, result.stdout


def test_xray_core_upgrade_ignores_unmarked_stages_but_rejects_corrupt_record():
    result = run_bash_result('scenario=unmarked\n' + _CORE_ROLLBACK_FIXTURE + r'''
        mkdir "$WORK_DIR/.xray-upgrade.Abc123" "$WORK_DIR/.xray-upgrade.Xyz987"
        cp -p "$WORK_DIR/old" "$WORK_DIR/.xray-upgrade.Abc123/previous"
        cp -p "$WORK_DIR/new" "$WORK_DIR/.xray-upgrade.Xyz987/xray"
        cp -p "$WORK_DIR/new" "$XRAY_BIN"
        output=$(module_dispatch xray upgrade)
        [[ $output == *'无需升级'* && $(<"$events") == latest ]]
        for kind in empty malformed invalid-json-shape invalid-path directory symlink; do
            : > "$events"
            case "$kind" in
                empty) : > "$record" ;;
                malformed) printf '{' > "$record" ;;
                invalid-json-shape) printf '[]\n' > "$record" ;;
                invalid-path)
                    jq -n --arg hash "$(printf '%064d' 0)" '
                        {format: 1, stage: "../untrusted", phase: "restore-binary",
                         old: {tag: "v1.1.1", sha256: $hash}, new: {tag: "v1.1.2", sha256: $hash}}
                    ' > "$record" ;;
                directory) mkdir "$record" ;;
                symlink) ln -s "$WORK_DIR/not-there" "$record" ;;
            esac
            if output=$(module_dispatch xray upgrade 2>&1); then exit 51; fi
            [[ ! -s $events && $output == *'损坏或不可读'* && $output == *"$record"* ]]
            [[ -e $record || -L $record ]]
            command rm -rf -- "$record"
        done
        cmp "$WORK_DIR/.xray-upgrade.Abc123/previous" "$WORK_DIR/old"
        cmp "$WORK_DIR/.xray-upgrade.Xyz987/xray" "$WORK_DIR/new"
        cmp "$XRAY_BIN" "$WORK_DIR/new"
    ''')
    assert result.returncode == 0, result.stdout


def test_xray_core_upgrade_rechecks_pending_record_and_identity_under_lock():
    for boundary in ('latest', 'worker'):
        for change in ('pending-record', 'same-version-binary'):
            result = run_bash_result(f'scenario=race\nboundary={boundary}\nchange={change}\n' + _CORE_ROLLBACK_FIXTURE + r'''
                tag=$old
                if [[ $boundary == latest ]]; then
                    cp -p "$WORK_DIR/new" "$XRAY_BIN"
                    tag=$new
                fi
                make_core "$WORK_DIR/peer" "$tag" 'different bytes, same version'
                await_peer() {
                    local tick
                    for ((tick=0; tick<250; tick++)); do
                        [[ ! -e $WORK_DIR/$1 ]] || return 0
                        sleep .02
                    done
                    return 125
                }
                _xray_latest_tag() {
                    printf 'latest\n' >> "$events"
                    (
                        command flock -x -w 5 8 || exit 125
                        : > "$WORK_DIR/peer-locked"
                        await_peer lock-request || exit 125
                        if [[ $change == pending-record ]]; then
                            stage=.xray-upgrade.Zz7890
                            mkdir "$WORK_DIR/$stage"
                            cp -p "$WORK_DIR/old" "$WORK_DIR/$stage/previous"
                            old_hash=$(sha256sum < "$WORK_DIR/old")
                            new_hash=$(sha256sum < "$WORK_DIR/new")
                            jq -n --arg stage "$stage" --arg old "$old" --arg new "$new" \
                                --arg old_hash "${old_hash%% *}" --arg new_hash "${new_hash%% *}" '
                                {format: 1, stage: $stage, phase: "restore-binary",
                                 old: {tag: $old, sha256: $old_hash}, new: {tag: $new, sha256: $new_hash}}
                            ' > "$WORK_DIR/$stage/.record"
                            command mv -fT -- "$WORK_DIR/$stage/.record" "$record"
                        else
                            command mv -fT -- "$WORK_DIR/peer" "$XRAY_BIN"
                        fi
                    ) 8>"$_LOCK_FILE" >/dev/null 2>&1 &
                    await_peer peer-locked || return 125
                    printf '%s' "$new"
                }
                flock() {
                    if [[ $* == '-x 9' ]]; then
                        printf 'wait\n' >> "$events"
                        : > "$WORK_DIR/lock-request"
                    fi
                    command flock "$@"
                }
                if output=$(module_dispatch xray upgrade 2>&1); then printf '%s\n' "$output"; exit 61; fi
                printf '%s\n' "$output"
                if [[ $boundary == latest ]]; then
                    [[ $(<"$events") == $'latest\nwait' ]]
                else
                    [[ $(<"$events") == $'latest\nprompt\ndownload\nwait' ]]
                fi
                if [[ $change == pending-record ]]; then
                    [[ $output == *'restore-binary'* && -f $record ]]
                    cmp "$WORK_DIR/.xray-upgrade.Zz7890/previous" "$WORK_DIR/old"
                else
                    [[ $output == *'Xray 内核已变化'* && ! -e $record ]]
                    [[ $("$XRAY_BIN" version) == "Xray ${tag#v}" ]]
                    grep -qF 'different bytes, same version' "$XRAY_BIN"
                fi
                command flock -n "$_LOCK_FILE" true
            ''')
            assert result.returncode == 0, (boundary, change, result.stdout)


def test_xray_core_upgrade_record_failures_preserve_rollback_and_block_success():
    for scenario in ('initial-record', 'replace-mv', 'update-record', 'update-and-restore', 'clear-record'):
        result = run_bash_result(f'scenario={scenario}\n' + _CORE_ROLLBACK_FIXTURE + r'''
            if [[ $scenario == clear-record ]]; then
                # Health of the new core succeeds; only record removal fails.
                svc_verify_health() { return 0; }
            fi
            if output=$(module_dispatch xray upgrade 2>&1); then printf '%s\n' "$output"; exit 71; fi
            printf '%s\n' "$output"
            [[ $output != *'内核已升级'* ]]
            case "$scenario" in
                initial-record|replace-mv)
                    ! grep -qF 'restart xray2go' "$events" || exit 72
                    cmp "$XRAY_BIN" "$WORK_DIR/old"
                    [[ ! -e $record && -z $(find "$WORK_DIR" -maxdepth 1 -name '.xray-upgrade.*' -print) ]]
                    ;;
                update-record)
                    [[ $output == *'无法更新 Xray 回滚阶段'* && $output == *'已恢复升级前的 Xray 内核'* ]]
                    cmp "$XRAY_BIN" "$WORK_DIR/old"
                    [[ -f $WORK_DIR/running && ! -e $record ]]
                    [[ $(grep -c 'restart xray2go' "$events") == 2 && $(grep -cx observe "$events") == 2 ]]
                    ;;
                update-and-restore|clear-record)
                    if [[ $scenario == update-and-restore ]]; then
                        [[ $output == *'无法更新 Xray 回滚阶段'* && $output == *'恢复旧内核失败'* ]]
                        cmp "$WORK_DIR/$(jq -er .stage "$record")/previous" "$WORK_DIR/old"
                    else
                        [[ $output == *'无法清除 Xray 回滚记录'* ]]
                    fi
                    cmp "$XRAY_BIN" "$WORK_DIR/new"
                    : > "$events"
                    if output=$(module_dispatch xray upgrade 2>&1); then exit 73; fi
                    [[ $output == *'replace-pending'* && ! -s $events ]]
                    ;;
            esac
            ! grep -qF 'mutation without lock' "$events" || exit 74
            command flock -n "$_LOCK_FILE" true
        ''')
        assert result.returncode == 0, (scenario, result.stdout)


def test_xray_core_upgrade_parent_sigterm_waits_for_rollback():
    script = r'''
        source ./xray_2go.sh
        _G_INIT_SYS=systemd
        mkdir -p "$WORK_DIR"
        make_core() {
            printf '#!/bin/bash\ncase "$1" in version) echo "Xray %s" ;; -test) exit 0 ;; *) exit 1 ;; esac\n' "$2" > "$1"
            chmod 755 "$1"
        }
        make_core "$XRAY_BIN" 26.3.27
        printf '26.3.27\n' > "$WORK_DIR/running-version"
        printf 'existing config\n' > "$CONFIG_FILE"
        _xray_latest_tag() { printf 'v26.11.9'; }
        _xray_stage_release() { make_core "$2/xray" 26.11.9; }
        prompt() { printf -v "$2" y; }
        systemctl() {
            case "$*" in
                'is-active --quiet xray2go') [ -s "$WORK_DIR/running-version" ] ;;
                'restart xray2go') "$XRAY_BIN" version | awk '{print $2}' > "$WORK_DIR/running-version" ;;
                *) return 125 ;;
            esac
        }
        svc_verify_health() {
            if [ "$(<"$WORK_DIR/running-version")" = 26.11.9 ]; then
                : > "$WORK_DIR/new-running"
                sleep 2
            else
                # Make early parent exit observable without waiting on inherited stdout.
                sleep .2
                : > "$WORK_DIR/old-healthy"
            fi
        }
        flock() {
            if [ "$*" = '-x 9' ] && [ "${WAIT_FOR_DEPLOYMENT_LOCK:-}" = 1 ]; then
                : > "$WORK_DIR/waiting-for-lock"
                exec flock "$@"
            fi
            command flock "$@"
        }
        module_dispatch xray upgrade
    '''
    for lock_contended in (False, True):
        with XraySandbox() as sandbox:
            env = sandbox.environment()
            env.pop('BASH_ENV', None)
            env['WAIT_FOR_DEPLOYMENT_LOCK'] = str(int(lock_contended))
            work = sandbox.root / 'etc/xray2go'
            work.mkdir(parents=True)
            with work.with_suffix('.lock').open('w') as lock, (sandbox.root / 'output').open('w+') as output:
                if lock_contended:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                proc = subprocess.Popen(
                    ['bash', '--noprofile', '--norc', '-c', script],
                    cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
                completed = False
                try:
                    marker = work / ('waiting-for-lock' if lock_contended else 'new-running')
                    deadline = time.monotonic() + 5
                    while not marker.exists() and proc.poll() is None and time.monotonic() < deadline:
                        time.sleep(.01)
                    output.seek(0)
                    assert marker.exists(), output.read()
                    assert (work / 'running-version').read_text() == ('26.3.27\n' if lock_contended else '26.11.9\n')
                    proc.send_signal(signal.SIGTERM)  # Only the parent, not the worker or process group.
                    assert proc.wait(timeout=5) == 130
                    output.seek(0)
                    logs = output.read()
                    assert b'Xray 26.3.27' in (work / 'xray').read_bytes(), logs
                    assert (work / 'running-version').read_text() == '26.3.27\n', logs
                    assert (work / 'old-healthy').exists() == (not lock_contended), logs
                    assert (work / 'config.json').read_text() == 'existing config\n', logs
                    assert not (work / '.xray-core-rollback').exists(), logs
                    assert not list(work.glob('.xray-upgrade.*')), logs
                    if lock_contended:
                        fcntl.flock(lock, fcntl.LOCK_UN)
                    # No orphan queued on the lock after exit; the deployment lock is reusable.
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    completed = True
                finally:
                    if not completed:
                        # Failure cleanup only; do not let a buggy orphan outlive its sandbox.
                        with suppress(ProcessLookupError):
                            os.killpg(proc.pid, signal.SIGKILL)
                        proc.wait(timeout=5)


_CORE_CANCEL_FIXTURE = r'''
    source ./xray_2go.sh
    _G_INIT_SYS="$TEST_INIT"
    mkdir -p "$WORK_DIR" "$_SVC_OPENRC_DIR"
    make_core() {
        printf '#!/bin/bash\ncase "$1" in version) echo "Xray %s" ;; -test) exit 0 ;; *) exit 1 ;; esac\n' "$2" > "$1"
        chmod 755 "$1"
    }
    make_core "$XRAY_BIN" 26.3.27
    printf '26.3.27\n' > "$WORK_DIR/running-version"
    printf 'existing config\n' > "$CONFIG_FILE"
    _xray_latest_tag() { printf 'v26.11.9'; }
    prompt() { printf -v "$2" y; }
    block_command() {
        # A real external command plus a TERM-ignoring child, confined to this sandbox.
        printf '%s\n' "$BASHPID" > "$WORK_DIR/task-shell"
        python3 - "$WORK_DIR" <<'BLOCK'
import os
from pathlib import Path
import signal
import subprocess
import sys
work = Path(sys.argv[1])
signal.signal(signal.SIGTERM, signal.SIG_IGN)
child = subprocess.Popen(['sleep', '60'])
(work / 'blocked-pids').write_text(f'{os.getpid()} {child.pid}')
while True:
    signal.pause()
BLOCK
    }
    _xray_stage_release() {
        : > "$WORK_DIR/staging-entered"
        if [ "$TEST_PHASE" = download ]; then block_command; fi
        make_core "$2/xray" 26.11.9
    }
    service_stub() {
        case "$1" in
            status) [ -s "$WORK_DIR/running-version" ] ;;
            restart)
                "$XRAY_BIN" version | awk '{print $2}' > "$WORK_DIR/running-version"
                printf '%s\n' "$(<"$WORK_DIR/running-version")" >> "$WORK_DIR/restarts" ;;
            *) return 125 ;;
        esac
    }
    systemctl() {
        case "$*" in
            'is-active --quiet xray2go') service_stub status ;;
            'restart xray2go') service_stub restart ;;
            *) return 125 ;;
        esac
    }
    rc-service() { service_stub "$2"; }
    svc_verify_health() {
        if [ "$(<"$WORK_DIR/running-version")" = 26.11.9 ]; then
            [ "$TEST_PHASE" != health ] || block_command
        else
            : > "$WORK_DIR/old-healthy"
        fi
    }
    flock() {
        [ "$*" != '-x 9' ] || : > "$WORK_DIR/lock-entered"
        command flock "$@"
    }
'''


def test_xray_core_upgrade_launch_handshake_prevents_unregistered_commit():
    # DEBUG fires before assignment: pause exactly after '&', before PID registration.
    script = _CORE_CANCEL_FIXTURE + r'''
        supervisor=$BASHPID
        pause_before_registration() {
            if [[ $BASHPID == "$supervisor" && $BASH_COMMAND == '_UPDATE_PID=$!' ||
                  $BASHPID == "$supervisor" && $BASH_COMMAND == '_XRAY_UPGRADE_PID=$!' ]]; then
                : > "$WORK_DIR/parent-paused"
                kill -STOP "$BASHPID"
                trap - DEBUG
            fi
        }
        set -T
        trap pause_before_registration DEBUG
        module_dispatch xray upgrade
    '''
    with XraySandbox() as sandbox:
        env = sandbox.environment()
        env.pop('BASH_ENV', None)
        env.update(TEST_INIT='systemd', TEST_PHASE='launch')
        work = sandbox.root / 'etc/xray2go'
        with (sandbox.root / 'output').open('w+') as output:
            proc = subprocess.Popen(
                ['bash', '--noprofile', '--norc', '-c', script], cwd=ROOT, env=env,
                stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
            )
            try:
                deadline = time.monotonic() + 5
                while not (work / 'parent-paused').exists() and proc.poll() is None and time.monotonic() < deadline:
                    time.sleep(.01)
                assert (work / 'parent-paused').exists()
                proc.send_signal(signal.SIGTERM)
                time.sleep(.25)  # Parent remains stopped; worker must still await permission.
                assert not (work / 'lock-entered').exists(), 'unregistered worker took deployment lock'
                assert not (work / 'staging-entered').exists(), 'unregistered worker downloaded/staged'
                assert b'Xray 26.3.27' in (work / 'xray').read_bytes()
                proc.send_signal(signal.SIGCONT)
                assert proc.wait(timeout=3) == 130
                assert not (work / 'restarts').exists()
                with work.with_suffix('.lock').open('w') as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                with suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)


@contextmanager
def _core_cancel_subreaper():
    # Test-local reaping models init(1); minimal containers may not reap orphans.
    # Reap only recorded sandbox children, never an unrelated subprocess.
    libc = ctypes.CDLL(None, use_errno=True)
    previous = ctypes.c_int()
    assert libc.prctl(37, ctypes.byref(previous), 0, 0, 0) == 0
    assert libc.prctl(36, 1, 0, 0, 0) == 0
    try:
        yield
    finally:
        assert libc.prctl(36, previous.value, 0, 0, 0) == 0


def _parent_hup_session_pids(session):
    pids = []
    for stat in Path('/proc').glob('[0-9]*/stat'):
        with suppress(FileNotFoundError, ProcessLookupError):
            fields = stat.read_text(errors='replace').rsplit(') ', 1)[1].split()
            if int(fields[3]) == session and int(stat.parent.name) != session:
                pids.append(int(stat.parent.name))
    return pids


@contextmanager
def _parent_hup_probe(sandbox, script, marker, **variables):
    env = sandbox.environment()
    env.pop('BASH_ENV', None)
    env.update(variables)
    work = sandbox.root / 'etc/xray2go'
    with _core_cancel_subreaper(), (sandbox.root / 'output').open('w+') as output:
        proc = subprocess.Popen(
            ['bash', '--noprofile', '--norc', '-c', script], cwd=ROOT, env=env,
            stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 5
            while proc.poll() is None and time.monotonic() < deadline:
                if (work / marker).exists() and (marker != 'parent-paused' or
                        Path(f'/proc/{proc.pid}/stat').read_text().rsplit(') ', 1)[1].startswith('T ')):
                    break
                time.sleep(.01)
            else:
                output.seek(0)
                raise AssertionError(f'no {marker} checkpoint: {output.read()}')
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
            # Failure cleanup includes job-controlled task groups in this test's session only.
            for pid in _parent_hup_session_pids(proc.pid):
                with suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
            _parent_hup_reap(proc.pid)


def _parent_hup_reap(session):
    deadline = time.monotonic() + 1
    while (pids := _parent_hup_session_pids(session)) and time.monotonic() < deadline:
        for pid in pids:
            with suppress(ChildProcessError):
                os.waitpid(pid, os.WNOHANG)
        time.sleep(.01)
    return _parent_hup_session_pids(session)


_PARENT_HUP_LAUNCH_PAUSE = r'''
    supervisor=$BASHPID
    pause_before_registration() {
        if [[ $BASHPID == "$supervisor" && $BASH_COMMAND == "$register_pid" ]]; then
            trap - DEBUG
            printf '%s\n' "$!" > "$WORK_DIR/parent-paused"
            kill -STOP "$BASHPID"
        fi
    }
    set -T
    trap pause_before_registration DEBUG
'''


def test_xray_core_upgrade_parent_hup_launch_and_after_go(phases=('launch', 'health')):
    for phase in phases:
        script = _CORE_CANCEL_FIXTURE
        if phase == 'launch':
            script += "\nregister_pid='_XRAY_UPGRADE_PID=$!'\n" + _PARENT_HUP_LAUNCH_PAUSE
        script += '\nmodule_dispatch xray upgrade\necho old-menu-resumed\n'
        marker = 'parent-paused' if phase == 'launch' else 'blocked-pids'
        with XraySandbox() as sandbox, _parent_hup_probe(
            sandbox, script, marker, TEST_INIT='systemd', TEST_PHASE=phase,
        ) as proc:
            work = sandbox.root / 'etc/xray2go'
            if phase == 'health':
                assert (work / 'running-version').read_text() == '26.11.9\n'
                assert (work / '.xray-core-rollback').is_file()
            proc.send_signal(signal.SIGHUP)
            if phase == 'launch':
                time.sleep(.2)
                assert not (work / 'lock-entered').exists()
                assert not (work / 'staging-entered').exists()
                proc.send_signal(signal.SIGCONT)
            rc = proc.wait(timeout=5)
            logs = (sandbox.root / 'output').read_text()
            assert rc == 129, (phase, rc, logs)
            assert 'old-menu-resumed' not in logs, logs
            assert b'Xray 26.3.27' in (work / 'xray').read_bytes(), logs
            assert (work / 'running-version').read_text() == '26.3.27\n', logs
            assert (work / 'config.json').read_text() == 'existing config\n', logs
            if phase == 'health':
                assert (work / 'restarts').read_text() == '26.11.9\n26.3.27\n', logs
                assert (work / 'old-healthy').exists(), logs
            else:
                assert not (work / 'lock-entered').exists(), logs
                assert not (work / 'restarts').exists(), logs
            assert not (work / '.xray-core-rollback').exists(), logs
            assert not list(work.glob('.xray-upgrade.*')) and not list(work.glob('.tmp_*')), logs
            assert not _parent_hup_reap(proc.pid), logs
            with work.with_suffix('.lock').open('a') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)


def test_runtime_script_update_parent_hup_launch_and_release_boundary(phases=('launch', 'held', 'released')):
    fixture = _SCRIPT_UPDATE_FIXTURE + r'''
        cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() { :; }
st_init() { :; }
plugin_refresh_runtime() {
    printf '%s\n' "$BASHPID" > "$WORK_DIR/candidate-pid"
    trap ': > "$WORK_DIR/candidate-stopped"; _trap_exit' EXIT
}
flock() {
    [[ $1 == -x && ! -e /proc/$BASHPID/fd/9 ]] || return 91
    while :; do sleep .02; done # Keep the candidate out of the menu until cancelled.
}
cli_dispatch() { echo unexpected-new-menu; }
HOOKS
        flock() {
            if [[ $* == '-x 9' ]]; then
                : > "$WORK_DIR/lock-entered"
            elif [[ $* == '-u 9' && ! -e $WORK_DIR/ready-at-unlock ]]; then
                [[ -e $_handoff/ready && -s $WORK_DIR/candidate-pid ]] || return 92
                if [[ $TEST_PHASE == released ]]; then command flock "$@" || return; fi
                : > "$WORK_DIR/ready-at-unlock"
                # Wait in the deferred-cancellation section. EX_IOERR (74) confirms
                # the original lock was not released; success is irreversible.
                while [[ $_cancel_rc == 0 ]]; do sleep .02; done
                [[ $TEST_PHASE == released ]] && return 0
                return 74
            fi
            command flock "$@"
        }
        rm() {
            if [[ ${@: -1} == "$SHORTCUT" ]]; then
                [[ -e $WORK_DIR/candidate-stopped ]] || return 93
                if command flock -n "$_LOCK_FILE" true; then return 94; fi
                : > "$WORK_DIR/rollback-held-lock"
            fi
            command rm "$@"
        }
    '''
    for phase in phases:
        script = fixture
        if phase == 'launch':
            script += "\nregister_pid='_UPDATE_PID=$!'\n" + _PARENT_HUP_LAUNCH_PAUSE
        script += '\nmodule_dispatch config update_shortcut\necho old-menu-resumed\n'
        marker = 'parent-paused' if phase == 'launch' else 'ready-at-unlock'
        with XraySandbox() as sandbox, _parent_hup_probe(sandbox, script, marker, TEST_PHASE=phase) as proc:
            work = sandbox.root / 'etc/xray2go'
            install = sandbox.root / 'usr/local/bin'
            lock_path = work.with_suffix('.lock')
            if phase == 'released':
                # Independent open file description, not the update worker's fd 9.
                with lock_path.open('a') as successor:
                    fcntl.flock(successor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    (install / 'xray2go').write_text('successor script\n')
                    (install / 'xray2go.bak').write_text('successor backup\n')
                    (install / 's').unlink()
                    (install / 's').symlink_to('successor shortcut')
            elif phase == 'held':
                assert (install / 's').is_symlink()
                with lock_path.open('a') as competitor:
                    try:
                        fcntl.flock(competitor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        pass
                    else:
                        raise AssertionError('worker released the original lock prematurely')
            pre_registration_lock = False
            proc.send_signal(signal.SIGHUP)
            if phase == 'launch':
                time.sleep(.2)
                pre_registration_lock = (work / 'lock-entered').exists()
                proc.send_signal(signal.SIGCONT)
            rc = proc.wait(timeout=5)
            logs = (sandbox.root / 'output').read_text()
            assert rc == 129, (phase, rc, pre_registration_lock, logs)
            assert 'old-menu-resumed' not in logs and 'unexpected-new-menu' not in logs, logs
            if phase == 'released':
                assert (install / 'xray2go').read_text() == 'successor script\n', logs
                assert (install / 'xray2go.bak').read_text() == 'successor backup\n', logs
                assert (install / 's').readlink() == Path('successor shortcut'), logs
                assert not (work / 'rollback-held-lock').exists(), logs
            else:
                assert (install / 'xray2go').read_text() == 'current\n', logs
                assert (install / 'xray2go.bak').read_text() == 'previous\n', logs
                assert not (install / 's').is_symlink() and not (install / 's').exists(), logs
                if phase == 'launch':
                    assert not pre_registration_lock and not (work / 'lock-entered').exists(), logs
                else:
                    assert (work / 'rollback-held-lock').exists(), logs
            assert (work / 'candidate-stopped').exists() == (phase != 'launch'), logs
            assert not list(install.glob('.xray2go-update.*')) and not list(work.glob('.tmp_*')), logs
            assert not _parent_hup_reap(proc.pid), logs
            with lock_path.open('a') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)


def test_update_parent_hup_handler_is_scoped_to_worker():
    result = run_bash_result(_SCRIPT_UPDATE_FIXTURE + r'''
        curl() { return 42; }
        trap 'printf "original HUP handler\n"' HUP
        module_dispatch config update_shortcut && exit 91
        kill -HUP "$BASHPID"
        trap - HUP
        module_dispatch config update_shortcut && exit 92
        kill -HUP "$BASHPID"
        echo 'unexpected HUP survival'
    ''')
    assert result.returncode == -signal.SIGHUP, result.stdout
    assert result.stdout.count('original HUP handler') == 1, result.stdout
    assert 'unexpected HUP survival' not in result.stdout, result.stdout


def test_xray_core_upgrade_cancels_blocked_task_group_without_touching_unrelated():
    for init in ('systemd', 'openrc'):
        for phase in ('download', 'health'):
            with XraySandbox() as sandbox, _core_cancel_subreaper():
                env = sandbox.environment()
                env.pop('BASH_ENV', None)
                env.update(TEST_INIT=init, TEST_PHASE=phase)
                work = sandbox.root / 'etc/xray2go'
                with (sandbox.root / 'output').open('w+') as output:
                    proc = subprocess.Popen(
                        ['bash', '--noprofile', '--norc', '-c', _CORE_CANCEL_FIXTURE + '\nmodule_dispatch xray upgrade\n'],
                        cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
                    )
                    unrelated = subprocess.Popen(['sleep', '60'])
                    try:
                        deadline = time.monotonic() + 5
                        while not (work / 'blocked-pids').exists() and proc.poll() is None and time.monotonic() < deadline:
                            time.sleep(.01)
                        output.seek(0)
                        assert (work / 'blocked-pids').exists(), output.read()
                        children = [int(pid) for pid in (work / 'blocked-pids').read_text().split()]
                        children.append(int((work / 'task-shell').read_text()))
                        for pid in children:
                            state = Path(f'/proc/{pid}/stat').read_text().rsplit(') ', 1)[1].split()
                            assert state[2] == str(children[-1]), 'task descendants escaped their group'
                        started = time.monotonic()
                        proc.send_signal(signal.SIGTERM)
                        assert proc.wait(timeout=3) == 130
                        assert time.monotonic() - started < 3
                        output.seek(0)
                        logs = output.read()
                        assert b'Xray 26.3.27' in (work / 'xray').read_bytes(), logs
                        assert (work / 'running-version').read_text() == '26.3.27\n', logs
                        assert (work / 'old-healthy').exists() == (phase == 'health'), logs
                        assert (work / 'config.json').read_text() == 'existing config\n', logs
                        assert not list(work.glob('.xray-upgrade.*')), logs
                        deadline = time.monotonic() + 1
                        while time.monotonic() < deadline:
                            for pid in children:
                                with suppress(ChildProcessError):
                                    os.waitpid(pid, os.WNOHANG)
                            if all(not Path(f'/proc/{pid}').exists() for pid in children):
                                break
                            time.sleep(.01)
                        assert all(not Path(f'/proc/{pid}').exists() for pid in children), (children, logs)
                        assert unrelated.poll() is None, 'unrelated process was killed'
                        with work.with_suffix('.lock').open('w') as lock:
                            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    finally:
                        unrelated.terminate()
                        unrelated.wait(timeout=5)
                        with suppress(ProcessLookupError):
                            os.killpg(proc.pid, signal.SIGKILL)
                        proc.wait(timeout=5)


def test_runtime_script_update_leaves_existing_files_on_failure():
    out = run_bash(r'''
        source ./xray_2go.sh
        mkdir -p "$(dirname "${SELF_DEST}")"
        printf '%s\n' 'old script' > "${SELF_DEST}"
        ln -s "${SELF_DEST}" "${SHORTCUT}"
        curl() {
            while [ "$1" != -o ]; do shift; done
            case "$scenario" in
                download) printf partial > "$2"; return 1 ;;
                syntax) printf '%s\n' '#!/usr/bin/env bash' 'if' > "$2" ;;
                *) printf '%s\n' '#!/usr/bin/env bash' '# XRAY2GO_UPDATE_HANDSHAKE=2' 'exit 42' > "$2" ;;
            esac
        }
        for scenario in download syntax; do
            if module_dispatch config update_shortcut; then exit 1; fi
            grep -qx 'old script' "${SELF_DEST}" || exit 1
            [ "$(readlink "${SHORTCUT}")" = "${SELF_DEST}" ] || exit 1
            [ ! -e "${SELF_DEST}.bak" ] || exit 1
        done
        rm "${SHORTCUT}"
        printf '%s\n' 'unrelated command' > "${SHORTCUT}"
        scenario=conflict
        if module_dispatch config update_shortcut; then exit 1; fi
        grep -qx 'old script' "${SELF_DEST}" || exit 1
        grep -qx 'unrelated command' "${SHORTCUT}" || exit 1

        rm "${SHORTCUT}" "${SELF_DEST}"
        scenario=replace
        mv() {
            [ "${@: -1}" != "${SELF_DEST}" ] || return 1
            command mv "$@"
        }
        if module_dispatch config update_shortcut; then exit 1; fi
        [ ! -e "${SELF_DEST}" ] && [ ! -L "${SHORTCUT}" ] || exit 1
        [ -z "$(find "$(dirname "${SELF_DEST}")" -name '.xray2go-update.*' -print)" ] || exit 1
        echo 'existing files retained'
    ''')
    assert_true('existing files retained' in out, out)


def test_plugin_ports_and_links_preserve_module_boundaries():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        _G_STATE='{"uuid":"00000000-0000-4000-8000-000000000001"}'
        _PLUGIN_REGISTRY=(audit_a audit_b)
        _plg_audit_a_enabled() { return 0; }
        _plg_audit_a_ports() { printf '%s\n' 24101/tcp; }
        _plg_audit_b_enabled() { return 0; }
        _plg_audit_b_ports() { printf '%s\n' 24102/tcp 24102/udp; }
        _plg_audit_a_link() { printf '%s\n' example://alpha 'example://bad whitespace' 'plugin status'; }
        _plg_audit_b_link() { printf '%s\n' example://beta; }
        _plg_audit_a_inbound() { :; }
        _plg_audit_b_inbound() { :; }
        [ "$(fw_desired_rules)" = $'24101/tcp\n24102/tcp\n24102/udp' ]
        [ "$(plugin_collect_links audit_a)" = example://alpha ]
        [ "$(plugin_collect_links)" = $'example://alpha\nexample://beta' ]
        _PLUGIN_REGISTRY+=(socks)
        _plg_socks_enabled() { return 0; }
        _plg_socks_ports() { :; }
        _plg_socks_link() { printf '%s\n' 'socks://example.invalid:1080'; }
        _plg_socks_inbound() { :; }
        scoped=$(module_dispatch socks show)
        [[ "$scoped" == *'socks://example.invalid:1080'* && "$scoped" != *example://* ]]
        exported=$(module_show_nodes)
        [[ "$exported" == *'example://alpha'* && "$exported" == *'socks://example.invalid:1080'* ]]
        config_apply() { :; }
        st_persist() { :; }
        fw_reconcile() { :; }
        enabled=$(_module_enable_commit_inner socks)
        [[ "$enabled" == *'socks://example.invalid:1080'* && "$enabled" != *example://* ]]
        _plg_socks_link() { :; }
        _module_enable_commit_inner socks >/dev/null
        _PLUGIN_REGISTRY=(audit_b)
        [ "$(fw_desired_rules)" = $'24102/tcp\n24102/udp' ]
        _PLUGIN_REGISTRY=(audit_a)
        [ "$(fw_desired_rules)" = 24101/tcp ]
        echo 'plugin boundaries verified'
    ''')
    assert_true('plugin boundaries verified' in out, out)


def test_xray_systemd_prevents_config_error_restart():
    unit = run_bash('source ./xray_2go.sh; _svc_tpl_xray_systemd')
    assert 'RestartPreventExitStatus=23' in unit.splitlines()
    assert 'Restart=always' in unit.splitlines()


def test_openrc_checks_xray_before_start():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        _svc_tpl_xray_openrc > "$WORK_DIR/init"
        sh -n "$WORK_DIR/init"
        printf '%s\n' '#!/bin/sh' 'test "$*" = "run -test -c '"$CONFIG_FILE"'" || exit 2' 'exit "$test_rc"' > "$XRAY_BIN"
        chmod +x "$XRAY_BIN"
        test_rc=0 sh -c '. "$1"; start_pre' sh "$WORK_DIR/init"
        if test_rc=23 sh -c '. "$1"; start_pre' sh "$WORK_DIR/init"; then exit 1; fi
    ''')


def test_certificate_schedule_is_read_only_and_redacted():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        HOME=$WORK_DIR/home
        mkdir -p "$HOME/.acme.sh"
        touch "$HOME/.acme.sh/acme.sh"; chmod +x "$HOME/.acme.sh/acme.sh"
        crontab() { [[ $1 == -l ]] && printf '%s\n' "$job"; }
        job='# 0 1 * * * /root/.acme.sh/acme.sh --cron'; _cert_schedule_status http01
        job="0 1 * * * \"$HOME/.acme.sh/acme.sh\" --cron --home secret"; _cert_schedule_status dns_cf_key
        _cert_schedule_status manual
    ''')
    assert 'secret' not in out and '未确认' in out and '已发现' in out and '手动' in out


def test_renewal_stages_and_restores_certificate_pair_on_failure():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        domain=test.invalid; dir=$_CERT_DIR/$domain; _G_INIT_SYS=openrc
        mkdir -p "$dir" "$HOME/.acme.sh"
        mkdir -p "$(dirname "$SELF_DEST")"; cp ./xray_2go.sh "$SELF_DEST"; chmod +x "$SELF_DEST"
        st_init
        printf old > "$dir/fullchain.pem"; printf key > "$dir/privkey.pem"
        cat > "$HOME/.acme.sh/acme.sh" <<'SH'
#!/bin/sh
while [ $# -gt 0 ]; do
    case $1 in
        --fullchain-file) shift; printf new > "$1" ;;
        --key-file) shift; printf next > "$1" ;;
        --reloadcmd) shift; echo "$1" > "$HOME/hook"; sh -c "$1" || exit 1 ;;
    esac
    shift
done
SH
        chmod +x "$HOME/.acme.sh/acme.sh"
        _check_tls_certificate() { [[ $(<"$3") == new && $(<"$4") == next ]]; }
        src="$HOME/.acme.sh/${domain}_ecc"
        mkdir -p "$src"
        printf new > "$src/fullchain.cer"; printf next > "$src/$domain.key"
        acme_install_cert_to_state vlquic "$domain" http01
        grep -q -- --_renew-cert "$HOME/hook"
        [[ $(<"$dir/fullchain.pem") == new ]]
        st_set '.vlquic.enabled=true'; st_persist
        svc_status() { [[ $1 == xray2go ]]; }
        svc_enabled_state() { printf disabled; }
        svc_exec() { return 0; }
        svc_exec_mut() { printf '%s\n' "$1" >> "$WORK_DIR/calls"; }
        svc_verify_health() { return 1; }
        _xray_upgrade_test_config() { return 0; }
        printf old > "$dir/fullchain.pem"; printf key > "$dir/privkey.pem"
        if _renew_certificate "$domain"; then exit 20; fi
        [[ $(<"$dir/fullchain.pem") == old && $(<"$dir/privkey.pem") == key ]]
        [[ $(grep -c restart "$WORK_DIR/calls") == 2 ]]
        svc_verify_health() { return 0; }
        _renew_certificate "$domain"
        [[ $(<"$dir/fullchain.pem") == new && $(<"$dir/privkey.pem") == next ]]
        if _renew_certificate '../outside'; then exit 21; fi
    ''')
    assert cp.returncode == 0, cp.stdout


def test_openrc_bounded_supervision():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        tpl=$(_svc_tpl_xray_openrc)
        sh -n <<< "$tpl"
        eval "$tpl"
        [[ $supervisor == supervise-daemon && $respawn_max == 2 && $respawn_delay == 5 && $respawn_period == 600 ]]
        [[ -z ${command_background:-} && -z ${pidfile:-} ]]
    ''')


def test_doctor_is_read_only():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf '{"uuid":"secret"}' > "$STATE_FILE"
        printf '{"inbounds":[{"port":443,"streamSettings":{"network":"xhttp","tlsSettings":{"alpn":["h3"]}}}]}' > "$CONFIG_FILE"
        platform_detect_init() { return 0; }
        svc_status() { return 0; }
        _port_mgr_probe() { return 2; }
        _xray_upgrade_test_config() { echo secret; return 0; }
        if main doctor; then exit 5; fi
        [[ ! -e $_LOCK_FILE && $(<"$STATE_FILE") == '{"uuid":"secret"}' ]]
    ''')
    assert 'secret' not in out and 'udp/443 监听未确认' in out and '配置通过' in out


def test_core_target_selection():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        _xray_latest_tag() { echo v2.1.0; }
        curl() { echo '{"tag_name":"v1.0.0","draft":false,"prerelease":false}'; }
        [[ $(_core_target reinstall v2.0.0) == v2.0.0 ]]
        [[ $(_core_target latest v2.0.0) == v2.1.0 ]]
        [[ $(_core_target v1.0.0 v2.0.0) == v1.0.0 ]]
        if _core_target v1.0.0-beta v2.0.0 || _core_target v3.0.0 v2.0.0; then exit 1; fi
    ''')


def test_alpine_cloudflared_verified_download():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        _G_INIT_SYS=openrc; _G_ARCH_XRAY=64; _G_ARCH_CF=amd64
        command() {
            if [[ $1 == -v ]]; then
                case $2 in cloudflared|apt-get|dnf|yum) return 1 ;; apk) return 0 ;; esac
            fi
            builtin command "$@"
        }
        printf '%s\n' '#!/bin/sh' 'touch "$HOME/ran"' 'echo cloudflared version 2026.1.1' > "$WORK_DIR/source"
        mkdir -p "$HOME"
        curl() {
            local dest=''
            while [[ $# -gt 1 ]]; do
                if [[ $1 == -o ]]; then shift; dest=$1; fi
                shift
            done
            case $1 in
                https://api.github.com/repos/cloudflare/cloudflared/releases/latest)
                    case ${failure:-} in
                        api) return 1 ;;
                        missing) echo '{"draft":false,"prerelease":false,"assets":[]}'; return ;;
                    esac
                    printf '{"tag_name":"2026.1.1","draft":false,"prerelease":false,"assets":[{"name":"cloudflared-linux-%s","digest":"sha256:%s"}]}' "$_G_ARCH_CF" "$digest" ;;
                https://github.com/cloudflare/cloudflared/releases/download/2026.1.1/cloudflared-linux-* )
                    [[ ${failure:-} != interrupted ]] || return 1
                    [[ $1 == */cloudflared-linux-"$_G_ARCH_CF" ]] && cp "$WORK_DIR/source" "$dest" ;;
                *) return 1 ;;
            esac
        }
        printf original > "$ARGO_BIN"
        for digest in '' "$(printf '%064d' 0)"; do
            if download_cloudflared; then exit 1; fi
            [[ ! -e $HOME/ran && $(<"$ARGO_BIN") == original ]]
        done
        for failure in api missing interrupted version; do
            printf '%s\n' '#!/bin/sh' 'echo cloudflared version 2025.1.1' > "$WORK_DIR/source"
            digest=$(sha256sum "$WORK_DIR/source"); digest=${digest%% *}
            if download_cloudflared; then exit 1; fi
            [[ $(<"$ARGO_BIN") == original ]]
        done
        unset failure
        printf '%s\n' '#!/bin/sh' 'touch "$HOME/ran"' 'echo cloudflared version 2026.1.1' > "$WORK_DIR/source"
        digest=$(sha256sum "$WORK_DIR/source"); digest=${digest%% *}
        for _G_ARCH_CF in amd64 arm64; do
            download_cloudflared
            [[ -x $ARGO_BIN && -e $HOME/ran ]]
            mv "$ARGO_BIN" "$WORK_DIR/$_G_ARCH_CF"
        done
        [[ -z $(find "$WORK_DIR" -name '.cloudflared.*') ]]
        _TXN_PRE_TUNNEL_ACTIVE=0
        _transaction_snapshot_argo_binary() { echo 1 >> "$HOME/snapshot"; }
        cp "$WORK_DIR/amd64" "$ARGO_BIN"
        _argo_sync_apply official
        [[ ! -e $HOME/snapshot ]]
        echo outdated > "$ARGO_BIN"
        _argo_sync_apply official
        [[ $(<"$HOME/snapshot") == 1 ]]
        cmp "$WORK_DIR/source" "$ARGO_BIN"
    ''')


def test_argo_sync_uses_validated_copy():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf '%s\n' '#!/bin/sh' 'echo cloudflared version 2026.1.1' > "$WORK_DIR/cloudflared"
        chmod +x "$WORK_DIR/cloudflared"
        PATH="$WORK_DIR:$PATH"
        _TXN_PRE_TUNNEL_ACTIVE=0
        _argo_sync_apply
        ( _transaction_snapshot_argo_binary() { exit 89; }; _argo_sync_apply )
        [[ $(_argo_version "$ARGO_BIN") == 2026.1.1 ]]
        printf '%s\n' '#!/bin/sh' 'echo invalid' > "$WORK_DIR/cloudflared"
        if _argo_sync_apply; then exit 1; fi
        [[ $(_argo_version "$ARGO_BIN") == 2026.1.1 ]]
    ''')


def test_local_backup_preserves_keys_and_rejects_invalid_snapshot():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        st_set '.reality.pvk="secret" | .argo.token="secret" | .argo.cred_b64="secret" | .vltcp.enc={enabled:true,decryption:"secret",encryption:"old"} | .ports.reality=444'
        st_persist
        printf '{"privateKey":"secret"}' > "$CONFIG_FILE"
        _backup_local
        [[ $(stat -c %a "$_LOCAL_BACKUP") == 600 ]]
        if grep -q secret "$_LOCAL_BACKUP"; then exit 1; fi
        st_set '.reality.pvk="current" | .vltcp.enc.encryption="current" | .ports.reality=555'
        _restore_local_read
        [[ $(st_get '.ports.reality') == 444 && $(st_get '.reality.pvk') == current && $(st_get '.vltcp.enc.encryption') == current ]]
        printf '{"format":999}' > "$_LOCAL_BACKUP"
        if _restore_local_read; then exit 1; fi
        mv "$_LOCAL_BACKUP" "$WORK_DIR/other"; ln -s "$WORK_DIR/other" "$_LOCAL_BACKUP"
        if _backup_local; then exit 1; fi
    ''')


def test_openrc_keeps_running_legacy_supervisor():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        _G_INIT_SYS=openrc
        mkdir -p "$_SVC_OPENRC_DIR" "$WORK_DIR"
        f=$_SVC_OPENRC_DIR/$_SVC_XRAY
        _openrc_supervision_available() { return 0; }
        _svc_tpl_xray_openrc_legacy > "$f"
        svc_status() { return 0; }
        svc_apply_xray
        grep -q '^command_background=true' "$f"
        grep -q '^start_pre' "$f"
        svc_status() { return 1; }
        svc_apply_xray
        grep -q '^supervisor=supervise-daemon' "$f"
    ''')


def test_uninstall_preserves_unowned_units_and_scripts_without_service_mutation():
    for init in ('systemd', 'openrc'):
        for kind in ('external', 'symlink', 'directory', 'partial_signature', 'absent'):
            cp = run_bash_result(f'init={init}; kind={kind}\n' + r'''
                source ./xray_2go.sh
                set -e
                _G_INIT_SYS=$init
                mkdir -p "$WORK_DIR" "$(dirname "$SELF_DEST")" "$_SVC_SYSTEMD_DIR" "$_SVC_OPENRC_DIR"
                rc-update() { printf 'unexpected rc-update: %s\n' "$*" >> "$WORK_DIR/service.calls"; return 99; }
                svc_reload_daemon() { :; }
                # Only read-only absence queries are allowed for a missing unit.
                systemctl() {
                    [[ $kind == absent && $1 == show ]] || { printf '%s\n' "$*" >> "$WORK_DIR/service.calls"; return 99; }
                    case $2 in --property=LoadState) printf 'not-found\n' ;; --property=ActiveState) printf 'inactive\n' ;; *) return 99 ;; esac
                }
                rc-service() { [[ $kind == absent && $2 == status ]] && return 1; printf '%s\n' "$*" >> "$WORK_DIR/service.calls"; return 99; }
                fw_force_cleanup() { touch "$WORK_DIR/cleanup.called"; }
                lifecycle_rollback_sysctl() { :; }
                lifecycle_rollback_hosts() { :; }
                prompt() { printf -v "$2" y; }
                if [[ $init == systemd ]]; then
                    unit_dir=$_SVC_SYSTEMD_DIR; suffix=.service
                else
                    unit_dir=$_SVC_OPENRC_DIR; suffix=
                fi
                paths=("$unit_dir/$_SVC_XRAY$suffix" "$unit_dir/$_SVC_TUNNEL$suffix" "$SELF_DEST" "$SELF_DEST.bak")
                for path in "${paths[@]}"; do
                    case $kind in
                        external) printf 'independent application\n' > "$path" ;;
                        symlink) cp ./xray_2go.sh "$WORK_DIR/independent"; ln -s "$WORK_DIR/independent" "$path" ;;
                        directory) mkdir "$path"; printf independent > "$path/keep" ;;
                        partial_signature) printf '#!/usr/bin/env bash\n# xray-2go — 插件化代理管理脚本\nDescription=Xray2go Service\n' > "$path" ;;
                        absent) : ;;
                    esac
                done
                printf 'keep config' > "$CONFIG_FILE"
                printf 'keep core' > "$XRAY_BIN"
                if [[ $kind == absent ]]; then
                    module_xray_uninstall
                    [[ ! -e $_UNINSTALL_PENDING && ! -e $CONFIG_FILE && ! -e $XRAY_BIN ]]
                else
                    if module_xray_uninstall; then exit 41; fi
                    [[ -e $_UNINSTALL_PENDING && ! -e $WORK_DIR/cleanup.called ]]
                    grep -qx 'keep config' "$CONFIG_FILE"
                    grep -qx 'keep core' "$XRAY_BIN"
                fi
                [[ ! -e $WORK_DIR/service.calls ]]
                for path in "${paths[@]}"; do
                    case $kind in
                        external) grep -qx 'independent application' "$path" ;;
                        symlink) [[ -L $path && -f $WORK_DIR/independent ]] ;;
                        directory) [[ -f $path/keep ]] ;;
                        partial_signature) grep -qx 'Description=Xray2go Service' "$path" ;;
                        absent) [[ ! -e $path && ! -L $path ]] ;;
                    esac
                done
            ''')
            assert cp.returncode == 0, (init, kind, cp.stdout)
            if kind != 'absent':
                assert '归属' in cp.stdout and '保留' in cp.stdout, cp.stdout


def test_uninstall_recognizes_historical_templates_without_state_and_retries():
    for init in ('systemd', 'openrc'):
        for auth in ('token', 'credentials'):
            cp = run_bash_result(f'init={init}; auth={auth}\n' + r'''
                source ./xray_2go.sh
                set -e
                _G_INIT_SYS=$init
                mkdir -p "$WORK_DIR" "$(dirname "$SELF_DEST")" "$_SVC_SYSTEMD_DIR" "$_SVC_OPENRC_DIR"
                cp ./xray_2go.sh "$SELF_DEST"
                # The imported historical script predates the test-root constants.
                git show 306bef4:xray_2go.sh > "$SELF_DEST.bak"
                _G_STATE='{"argo":{"token":"fixture-token"}}'
                [[ $auth == token ]] || touch "$WORK_DIR/tunnel.json"
                if [[ $init == systemd ]]; then
                    xunit="$_SVC_SYSTEMD_DIR/$_SVC_XRAY.service"
                    tunit="$_SVC_SYSTEMD_DIR/$_SVC_TUNNEL.service"
                    _svc_tpl_xray_systemd > "$xunit"
                    _svc_tpl_tunnel_systemd > "$tunit"
                else
                    xunit="$_SVC_OPENRC_DIR/$_SVC_XRAY"
                    tunit="$_SVC_OPENRC_DIR/$_SVC_TUNNEL"
                    _svc_tpl_xray_openrc > "$xunit"
                    _svc_tpl_tunnel_openrc > "$tunit"
                fi
                # atomic_write stores templates without a final newline.
                printf '%s' "$(<"$xunit")" > "$xunit"
                _G_STATE='{}'
                command rm -f "$WORK_DIR/tunnel.json"
                systemctl() {
                    local argv
                    case $1 in
                        show)
                            case $2 in
                                --property=FragmentPath) printf '%s/%s\n' "$_SVC_SYSTEMD_DIR" "$4" ;;
                                --property=DropInPaths) : ;;
                                --property=NeedDaemonReload) echo no ;;
                                --property=ExecStart)
                                    if [[ $4 == "$_SVC_XRAY.service" ]]; then
                                        argv="$XRAY_BIN run -c $CONFIG_FILE"
                                    elif [[ $auth == token ]]; then
                                        argv="$ARGO_BIN tunnel --no-autoupdate run"
                                    else
                                        argv="$ARGO_BIN tunnel --no-autoupdate --config $WORK_DIR/tunnel.yml run"
                                    fi
                                    printf '{ path=%s ; argv[]=%s ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }\n' "${argv%% *}" "$argv" ;;
                                *) return 99 ;;
                            esac ;;
                        *) return 99 ;;
                    esac
                }
                svc_reload_daemon() { :; }
                _svc_stop_and_disable() { printf '%s\n' "$1" >> "$WORK_DIR/stopped"; [[ ${retry:-0} == 1 ]]; }
                fw_force_cleanup() { :; }
                lifecycle_rollback_sysctl() { :; }
                lifecycle_rollback_hosts() { :; }
                prompt() { printf -v "$2" y; }
                if module_xray_uninstall; then exit 41; fi
                [[ -f $_UNINSTALL_PENDING && -f $xunit && -f $tunit && -f $SELF_DEST && -f $SELF_DEST.bak ]]
                [[ $(wc -l < "$WORK_DIR/stopped") == 2 ]]
                retry=1
                module_xray_uninstall
                [[ $(wc -l < "$WORK_DIR/stopped") == 4 ]]
                [[ ! -e $_UNINSTALL_PENDING && ! -e $xunit && ! -e $tunit && ! -e $SELF_DEST && ! -e $SELF_DEST.bak ]]
            ''')
            assert cp.returncode == 0, (init, auth, cp.stdout)


def test_uninstall_preserves_systemd_units_with_unconfirmed_effective_definition():
    for definition in (
        'other_fragment', 'dropin', 'query_failure', 'missing_active', 'missing_inactive',
        'reload_required', 'reload_unknown', 'other_executable', 'other_arguments', 'multiple_commands', 'delimiter_in_argument',
    ):
        cp = run_bash_result(f'definition={definition}\n' + r'''
            source ./xray_2go.sh
            set -e
            _G_INIT_SYS=systemd
            mkdir -p "$WORK_DIR" "$_SVC_SYSTEMD_DIR" "$(dirname "$SELF_DEST")"
            cp ./xray_2go.sh "$SELF_DEST"
            unit="$_SVC_SYSTEMD_DIR/$_SVC_XRAY.service"
            if [[ $definition != missing_* ]]; then _svc_tpl_xray_systemd > "$unit"; fi
            exec_record() {
                printf '{ path=%s ; argv[]=%s ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }\n' "$1" "$2"
            }
            systemctl() {
                [[ $1 == show && $definition != query_failure ]] || return 99
                if [[ $4 == "$_SVC_TUNNEL.service" ]]; then
                    case $2 in --property=LoadState) printf 'not-found\n' ;; --property=ActiveState) printf 'inactive\n' ;; *) return 99 ;; esac
                    return 0
                fi
                case $2 in
                    --property=FragmentPath)
                        if [[ $definition == other_fragment ]]; then printf '/external/xray2go.service\n'; else printf '%s\n' "$unit"; fi ;;
                    --property=DropInPaths) [[ $definition != dropin ]] || printf '/external/override.conf\n' ;;
                    --property=NeedDaemonReload)
                        case $definition in reload_required) echo yes ;; reload_unknown) echo unknown ;; *) echo no ;; esac ;;
                    --property=ExecStart)
                        case $definition in
                            other_executable) exec_record /external/app '/external/app run' ;;
                            other_arguments) exec_record "$XRAY_BIN" "$XRAY_BIN run -c /external/config.json" ;;
                            delimiter_in_argument) exec_record "$XRAY_BIN" "$XRAY_BIN run -c $CONFIG_FILE ; ignore_errors=no ; start_time=[x]" ;;
                            *) exec_record "$XRAY_BIN" "$XRAY_BIN run -c $CONFIG_FILE" ;;
                        esac
                        if [[ $definition == multiple_commands ]]; then exec_record /external/app /external/app; fi ;;
                    --property=LoadState) printf 'loaded\n' ;;
                    --property=ActiveState) if [[ $definition == missing_inactive ]]; then echo inactive; else echo active; fi ;;
                    *) return 99 ;;
                esac
                return 0
            }
            _svc_stop_and_disable() { touch "$WORK_DIR/unexpected-stop"; }
            svc_reload_daemon() { touch "$WORK_DIR/unexpected-reload"; }
            fw_force_cleanup() { touch "$WORK_DIR/unexpected-cleanup"; }
            lifecycle_rollback_sysctl() { :; }
            lifecycle_rollback_hosts() { :; }
            prompt() { printf -v "$2" y; }
            printf 'keep config' > "$CONFIG_FILE"
            printf 'keep core' > "$XRAY_BIN"
            if module_xray_uninstall; then exit 41; fi
            [[ ! -e $WORK_DIR/unexpected-stop && ! -e $WORK_DIR/unexpected-reload &&
                ! -e $WORK_DIR/unexpected-cleanup && -e $_UNINSTALL_PENDING ]]
            grep -qx 'keep config' "$CONFIG_FILE"
            grep -qx 'keep core' "$XRAY_BIN"
            [[ -f $SELF_DEST ]]
            if [[ $definition == missing_* ]]; then [[ ! -e $unit ]]; else [[ -f $unit ]]; fi
        ''')
        assert cp.returncode == 0 and '保留' in cp.stdout, (definition, cp.stdout)


def test_uninstall_retries_systemd_reload_after_unit_deletion():
    for cached in ('removed', 'external', 'active', 'not_found_active'):
        cp = run_bash_result(f'cached={cached}\n' + r'''
            source ./xray_2go.sh
            set -e
            _G_INIT_SYS=systemd
            mkdir -p "$WORK_DIR" "$_SVC_SYSTEMD_DIR" "$(dirname "$SELF_DEST")"
            cp ./xray_2go.sh "$SELF_DEST"
            unit="$_SVC_SYSTEMD_DIR/$_SVC_XRAY.service"
            _svc_tpl_xray_systemd > "$unit"
            printf config > "$CONFIG_FILE"
            systemctl() {
                if [[ $1 == daemon-reload ]]; then
                    printf 'reload\n' >> "$WORK_DIR/reloads"
                    [[ ${retry:-0} == 1 ]] || return 1
                    touch "$WORK_DIR/refreshed"
                    return 0
                fi
                [[ $1 == show && $3 == --value ]] || return 99
                local load=not-found active=inactive
                if [[ $4 == "$_SVC_XRAY.service" ]]; then
                    if [[ -f $unit || ! -e $WORK_DIR/refreshed || $cached == external ]]; then load=loaded; fi
                    if [[ ${retry:-0} == 1 && $cached == active ]]; then active=active; fi
                    if [[ -e $WORK_DIR/refreshed && $cached == not_found_active ]]; then active=active; fi
                fi
                case $2 in
                    --property=LoadState) printf '%s\n' "$load" ;;
                    --property=ActiveState) printf '%s\n' "$active" ;;
                    --property=FragmentPath) printf '%s\n' "$unit" ;;
                    --property=DropInPaths) : ;;
                    --property=NeedDaemonReload) echo no ;;
                    --property=ExecStart)
                        printf '{ path=%s ; argv[]=%s run -c %s ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }\n' "$XRAY_BIN" "$XRAY_BIN" "$CONFIG_FILE" ;;
                    *) return 99 ;;
                esac
            }
            _svc_stop_and_disable() { printf '%s\n' "$1" >> "$WORK_DIR/stops"; }
            fw_force_cleanup() { printf 'cleanup\n' >> "$WORK_DIR/cleanups"; }
            lifecycle_rollback_sysctl() { :; }
            lifecycle_rollback_hosts() { :; }
            prompt() { printf -v "$2" y; }

            if module_xray_uninstall; then exit 41; fi
            [[ ! -e $unit && ! -e $CONFIG_FILE && -f $_UNINSTALL_PENDING && -f $SELF_DEST ]]
            [[ $(<"$WORK_DIR/stops") == "$_SVC_XRAY" && $(<"$WORK_DIR/reloads") == reload ]]

            retry=1
            if [[ $cached == removed ]]; then
                module_xray_uninstall
                [[ ! -e $_UNINSTALL_PENDING && ! -e $SELF_DEST && ! -e $unit ]]
                [[ $(wc -l < "$WORK_DIR/cleanups") == 2 ]]
            else
                printf 'keep config' > "$CONFIG_FILE"
                if module_xray_uninstall; then exit 42; fi
                [[ -f $_UNINSTALL_PENDING && -f $SELF_DEST && ! -e $unit ]]
                grep -qx 'keep config' "$CONFIG_FILE"
                [[ $(wc -l < "$WORK_DIR/cleanups") == 1 ]]
                if [[ $cached == active ]]; then
                    [[ $(wc -l < "$WORK_DIR/reloads") == 1 ]]
                else
                    [[ $(wc -l < "$WORK_DIR/reloads") == 2 ]]
                fi
            fi
            [[ $(<"$WORK_DIR/stops") == "$_SVC_XRAY" ]]
        ''')
        assert cp.returncode == 0, (cached, cp.stdout)


def test_uninstall_keeps_openrc_artifacts_when_unit_is_missing_or_overridden():
    for evidence in ('pid', 'started', 'conf', 'changed_after_stop'):
        cp = run_bash_result(f'evidence={evidence}\n' + r'''
            source ./xray_2go.sh
            set -e
            _G_INIT_SYS=openrc
            mkdir -p "$WORK_DIR" "$(dirname "$SELF_DEST")" "$_SVC_OPENRC_DIR" "$_X2G_ROOT/var/run" "$_X2G_ROOT/run/openrc/started" "$_X2G_ROOT/etc/conf.d"
            cp ./xray_2go.sh "$SELF_DEST"
            printf config > "$CONFIG_FILE"
            printf core > "$XRAY_BIN"
            case $evidence in
                pid) touch "$_X2G_ROOT/var/run/xray2go.pid" ;;
                started) touch "$_X2G_ROOT/run/openrc/started/xray2go" ;;
                conf) _svc_tpl_xray_openrc > "$_SVC_OPENRC_DIR/xray2go"; printf 'command=/external/app\n' > "$_X2G_ROOT/etc/conf.d/xray2go" ;;
                changed_after_stop) _svc_tpl_xray_openrc > "$_SVC_OPENRC_DIR/xray2go" ;;
            esac
            rc-service() { return 1; }
            _svc_stop_and_disable() { [[ $evidence == changed_after_stop ]] || exit 42; printf independent > "$_SVC_OPENRC_DIR/xray2go"; }
            fw_force_cleanup() { :; }
            prompt() { printf -v "$2" y; }
            if module_xray_uninstall; then exit 41; fi
            [[ -e $_UNINSTALL_PENDING && -f $SELF_DEST ]]
            grep -qx config "$CONFIG_FILE"
            grep -qx core "$XRAY_BIN"
        ''')
        assert cp.returncode == 0 and '保留' in cp.stdout, (evidence, cp.stdout)


def test_uninstall_checks_script_and_backup_ownership_independently():
    for managed in ('script', 'backup'):
        cp = run_bash_result(f'managed={managed}\n' + r'''
            source ./xray_2go.sh
            set -e
            _G_INIT_SYS=openrc
            rc-service() { return 1; }
            mkdir -p "$(dirname "$SELF_DEST")"
            if [[ $managed == script ]]; then owned=$SELF_DEST; external=$SELF_DEST.bak
            else owned=$SELF_DEST.bak; external=$SELF_DEST; fi
            cp ./xray_2go.sh "$owned"
            printf independent > "$external"
            fw_force_cleanup() { :; }
            lifecycle_rollback_sysctl() { :; }
            lifecycle_rollback_hosts() { :; }
            prompt() { printf -v "$2" y; }
            module_xray_uninstall
            [[ ! -e $owned && ! -e $_UNINSTALL_PENDING ]]
            grep -qx independent "$external"
        ''')
        assert cp.returncode == 0 and '保留' in cp.stdout, (managed, cp.stdout)


def test_uninstall_only_removes_managed_shortcut():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$(dirname "${SHORTCUT}")"
        prompt() { printf -v "$2" 'y'; }
        _G_INIT_SYS=openrc
        rc-service() { return 1; }
        svc_exec_mut() { :; }
        svc_status() { return 1; }
        svc_enabled_status() { return 1; }
        fw_force_cleanup() { :; }
        rm() {
            local _arg _safe=()
            for _arg in "$@"; do
                case "${_arg}" in /var/run/*) continue ;; esac
                _safe+=("${_arg}")
            done
            command rm "${_safe[@]}"
        }
        is_systemd() { return 1; }
        lifecycle_rollback_sysctl() { :; }
        lifecycle_rollback_hosts() { :; }
        printf '%s\n' 'existing command' > "${SHORTCUT}"
        module_xray_uninstall
        grep -qx 'existing command' "${SHORTCUT}"
        rm -- "${SHORTCUT}"
        ln -s unrelated "${SHORTCUT}"
        module_xray_uninstall
        [ "$(readlink "${SHORTCUT}")" = unrelated ]
        rm -- "${SHORTCUT}"
        ln -s xray2go "${SHORTCUT}"
        module_xray_uninstall
        [ ! -L "${SHORTCUT}" ]
        echo 'shortcut ownership verified'
    ''')
    assert_true('shortcut ownership verified' in out, out)


def test_state_schema_preserves_existing_http_password():
    out = run_bash(r'''
        source ./xray_2go.sh
        _G_STATE='{"http":{"pass":"audit-original"},"ss2022":{"user_key":""}}'
        _st_normalize_schema
        [ "$(st_get '.http.pass')" = audit-original ] || exit 1
        echo 'HTTP password preserved'
    ''')
    assert_true('HTTP password preserved' in out, out)


def test_transaction_reloads_restored_config_after_persist_failure():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "${WORK_DIR}"
        printf '%s\n' 'old config' > "${CONFIG_FILE}"
        printf '%s\n' 'old config' > "${WORK_DIR}/running"
        _fw_restore_managed_snapshot() { :; }
        svc_exec() { [ "$1" = status ] && [ "$2" = "${_SVC_XRAY}" ]; }
        svc_is_enabled() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_apply_xray() { :; }
        svc_reload_daemon() { :; }
        svc_exec_mut() {
            [ "$1" = restart ] && [ "$2" = "${_SVC_XRAY}" ] || return 1
            cp "${CONFIG_FILE}" "${WORK_DIR}/running"
        }
        config_apply() {
            printf '%s\n' 'new config' > "${CONFIG_FILE}"
            svc_reload_xray
        }
        st_persist() { grep -qx 'new config' "${WORK_DIR}/running" && return 1; return 2; }
        if _commit; then exit 1; fi
        grep -qx 'old config' "${CONFIG_FILE}"
        grep -qx 'old config' "${WORK_DIR}/running"
        echo 'rollback reloaded previous config'
    ''')
    assert_true('rollback reloaded previous config' in out, out)


def test_damaged_state_and_backup_are_preserved_until_recovery():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "${WORK_DIR}"
        printf '%s\n' 'damaged' > "${STATE_FILE}"
        backup="${STATE_FILE}.previous.bak"
        printf '%s\n' '{"extension":{"enabled":true}}' > "$backup"
        if st_init; then exit 1; fi
        grep -qx 'damaged' "${STATE_FILE}"
        _st_offer_recovery() { with_lock _st_restore_backup "$backup"; }
        st_init
        [ "$(st_get '.extension.enabled')" = true ]
        jq -e '.extension.enabled' "${STATE_FILE}" >/dev/null
        jq -e '.extension.enabled' "$backup" >/dev/null
        grep -qx 'damaged' "${STATE_FILE}".corrupt.*
        echo 'backup restored with damaged copy retained'
    ''')
    assert_true('backup restored with damaged copy retained' in out, out)


def test_custom_plugin_passes_install_preflight_and_survives_plan_reset():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        _G_STATE='{"uuid":"00000000-0000-4000-8000-000000000001","extension":{"enabled":true},"ports":{"extension":45678}}'
        _PLUGIN_REGISTRY=(extension)
        _plg_extension_enabled() { [ "$(st_get '.extension.enabled')" = true ]; }
        install_plan_reset_defaults
        [ "$(port_of extension)" = 45678 ]
        install_plan_validate
        st_set '.extension.enabled = false'
        if install_plan_has_enabled_module; then exit 1; fi
        echo 'custom plugin checked by preflight'
    ''')
    assert_true('custom plugin checked by preflight' in out, out)


def test_runtime_harness_does_not_touch_host_root():
    from sandbox_runner import XraySandbox

    host_root = Path("/etc/xray2go")

    def metadata(path: Path):
        if not path.exists():
            return (False, None, None)
        stat = path.stat()
        return (True, stat.st_mode, stat.st_mtime_ns)

    host_before = metadata(host_root)
    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                    (
                "source ./xray_2go.sh; "
                    "printf 'root=%s\\n' \"${_X2G_ROOT}\"; "
                    "printf 'work=%s\\n' \"${WORK_DIR}\"; "
                    "printf 'xray=%s\\n' \"${XRAY_BIN}\"; "
                    "printf 'argo=%s\\n' \"${ARGO_BIN}\"; "
                    "printf 'config=%s\\n' \"${CONFIG_FILE}\"; "
                    "printf 'state=%s\\n' \"${STATE_FILE}\"; "
                    "printf 'plugins=%s\\n' \"${PLUGIN_DIR}\"; "
                    "printf 'shortcut=%s\\n' \"${SHORTCUT}\"; "
                    "printf 'self=%s\\n' \"${SELF_DEST}\"; "
                    "printf 'sysctl=%s\\n' \"${_SYSCTL_FILE}\";"
                ),
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(cp.returncode == 0, f"sandbox source must succeed (rc={cp.returncode}): {cp.stdout}")
        expected_root = sandbox.root
        expected = {
            "root": expected_root,
            "work": expected_root / "etc/xray2go",
            "xray": expected_root / "etc/xray2go/xray",
            "argo": expected_root / "etc/xray2go/argo",
            "config": expected_root / "etc/xray2go/config.json",
            "state": expected_root / "etc/xray2go/state.json",
            "plugins": expected_root / "etc/xray2go/plugins",
            "shortcut": expected_root / "usr/local/bin/s",
            "self": expected_root / "usr/local/bin/xray2go",
            "sysctl": expected_root / "etc/sysctl.d/99-xray2go.conf",
        }
        actual = dict(
            line.split("=", 1)
            for line in cp.stdout.splitlines()
            if "=" in line
        )
        for name, path in expected.items():
            assert_true(actual.get(name) == str(path), f"{name} escaped sandbox: {actual.get(name)!r} != {path}")
        sandbox_path = sandbox.root

    assert_true(not sandbox_path.exists(), f"sandbox must be removed after harness exit: {sandbox_path}")
    assert_true(metadata(host_root) == host_before, "host /etc/xray2go changed during sandbox path probe")


def test_state_backup_and_restore_are_confined_to_sandbox():
    from sandbox_runner import XraySandbox

    host_root = Path("/etc/xray2go")

    def metadata(path: Path):
        if not path.exists():
            return (False, None, None)
        stat = path.stat()
        return (True, stat.st_mode, stat.st_mtime_ns)

    host_before = metadata(host_root)
    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init
st_persist
st_set '.uuid = "11111111-1111-4111-8111-111111111111"'
st_persist
atomic_write_secret "${CONFIG_FILE}" '{"version":1}'
atomic_write_secret_with_backup "${CONFIG_FILE}" '{"version":2}' 2
atomic_write_secret "${WORK_DIR}/tunnel.yml" 'tunnel: fixture'

is_systemd() { return 0; }
_svc_write_file() {
    case "$1" in
        "${_X2G_ROOT}"/*) atomic_write "$1" "$2" ;;
        *) printf 'escaped_service_path=%s\\n' "$1" >&2; return 97 ;;
    esac
}
svc_apply_xray
xray_rc=$?
svc_apply_tunnel
tunnel_rc=$?
printf 'xray_rc=%s\\n' "${xray_rc}"
printf 'tunnel_rc=%s\\n' "${tunnel_rc}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(cp.returncode == 0, f"sandbox artifact probe process failed: {cp.stdout}")
        assert_true("xray_rc=0" in cp.stdout, f"xray service artifact escaped sandbox: {cp.stdout}")
        assert_true("tunnel_rc=0" in cp.stdout, f"tunnel service artifact escaped sandbox: {cp.stdout}")

        expected_files = [
            sandbox.root / "etc/xray2go/state.json",
            sandbox.root / "etc/xray2go/config.json",
            sandbox.root / "etc/xray2go/.argo_env",
            sandbox.root / "etc/xray2go/tunnel.yml",
            sandbox.root / "etc/systemd/system/xray2go.service",
            sandbox.root / "etc/systemd/system/tunnel2go.service",
        ]
        for path in expected_files:
            assert_true(path.is_file(), f"expected sandbox artifact missing: {path}")

        state_backups = sorted((sandbox.root / "etc/xray2go").glob("state.json.*.bak"))
        config_backups = sorted((sandbox.root / "etc/xray2go").glob("config.json.*.bak"))
        assert_true(state_backups, "state backup must be retained inside sandbox")
        assert_true(config_backups, "config backup must be retained inside sandbox")
        for path in [expected_files[0], expected_files[1], expected_files[2], *state_backups, *config_backups]:
            assert_true(path.stat().st_mode & 0o777 == 0o600, f"sensitive artifact mode is not 0600: {path}")

        leftovers = [
            path
            for path in sandbox.root.rglob("*")
            if path.name.startswith(".tmp_") or path.name.startswith("probe_")
        ]
        assert_true(not leftovers, f"temporary artifacts leaked after fresh process exit: {leftovers}")

    assert_true(metadata(host_root) == host_before, "host /etc/xray2go changed during sandbox artifact probe")


def test_runtime_probe_matrix_runs_in_fresh_process():
    from probe_matrix import discover_probe_matrix, run_probe_matrix

    probe_source = Path(__file__)
    matrix = discover_probe_matrix(probe_source)
    assert_true(set(matrix) == {"static", "safe", "sandbox"}, "probe matrix must expose static/safe/sandbox categories")
    names = [name for category in matrix.values() for name in category]
    assert_true(len(names) == len(set(names)), "probe matrix must not duplicate test names")
    assert_true(matrix["static"], "probe matrix must discover static probes")
    assert_true(matrix["safe"], "probe matrix must discover subprocess probes")
    assert_true(matrix["sandbox"], "probe matrix must discover explicit sandbox probes")

    report = run_probe_matrix(probe_source, categories=("static", "safe", "sandbox"))
    assert_true(report["failed"] == [], f"fresh-process probe matrix failures: {report}")
    assert_true(report["executed"] == names, "probe matrix must execute every discovered probe exactly once")
    assert_true(all(item["pid"] > 0 for item in report["results"]), "each probe must report a child process")


def test_function_boundaries_after_source():
    out = run_bash(
        "source ./xray_2go.sh; "
        "declare -F _pause _hr _print_link urlencode_path redact_sensitive prompt_secret; "
        "type _hr >/dev/null"
    )
    for fn in ["_pause", "_hr", "_print_link", "urlencode_path", "redact_sensitive", "prompt_secret"]:
        assert_true(fn in out, f"{fn} must be declared after sourcing script")


def test_cf_zone_uses_runtime_token_and_safe_query():
    m = re.search(r"acme_cf_find_zone\(\) \{(?P<body>.*?)\n\}", TEXT, re.DOTALL)
    assert_true(m, "acme_cf_find_zone function missing")
    body = m.group("body")
    assert_true("Authorization: Bearer" in body and "_token" in body, "Cloudflare Zone API must use runtime token variable")
    assert_true("Bearer ***" not in body, "redacted placeholder must not be used for real API auth")
    assert_true("--get" in body, "Cloudflare zone query should use curl --get")
    assert_true("--data-urlencode" in body and "_name" in body, "Cloudflare zone name must be URL encoded")
    assert_true("status=active" in body, "Cloudflare zone status must be encoded")


def test_m19_acme_account_server_and_skip():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        mkdir -p "$HOME/.acme.sh"
        printf '#!/bin/sh\necho unexpected >> "$HOME/global"\nexit 1\n' > "$HOME/.acme.sh/acme.sh"
        chmod +x "$HOME/.acme.sh/acme.sh"
        echo original > "$HOME/.acme.sh/account.conf"
        platform_pkg_require() { :; }
        acme_install user@example.org
        [[ ! -e "$HOME/global" && $(<"$HOME/.acme.sh/account.conf") == original ]]
        acme_timeout_run() {
            echo call >> "$HOME/count"
            [[ " $* " == *' --server letsencrypt '* && " $* " == *' --accountemail user@example.org '* ]] || return 1
            echo 'Not due yet'
            return 2
        }
        if acme_issue_with_ca_fallback example.org user@example.org none '' '' http01; then exit 1; fi
        [[ ! -e "$HOME/global" && $(<"$HOME/count") == call ]]
    ''')


def test_m19_cloudflare_zone_http_errors():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        curl() {
            echo call >> "$HOME/count"
            [[ " $* " == *' --max-time '* && " $* " == *' --connect-timeout '* && $* != *fixtureSecret* ]] || return 1
            case $mode in
                timeout) return 28 ;;
                bad) printf 'not-json\n200' ;;
                empty) printf '{"success":true,"result":[]}\n200' ;;
                found)
                    if [[ " $* " == *' name=sub.example.org '* ]]; then
                        printf '{"success":true,"result":[]}\n200'
                    else
                        printf '{"success":true,"result":[{"id":"test","name":"example.org"}]}\n200'
                    fi ;;
                *) printf '{"success":false}\n%s' "$mode" ;;
            esac
        }
        mkdir -p "$HOME"
        for mode in timeout 401 403 429 503 bad empty found; do
            : > "$HOME/count"
            if zone=$(acme_cf_find_zone sub.example.org fixtureSecret 2>"$HOME/error"); then
                [[ $mode == found && $zone == test ]]
            else
                case $mode in
                    timeout) msg=超时 ;; 401) msg=认证 ;; 403) msg=权限 ;; 429) msg=限流 ;;
                    503) msg=服务 ;; bad) msg=格式 ;; empty) msg=未找到 ;; *) exit 1 ;;
                esac
                grep -q "$msg" "$HOME/error"
            fi
            if [[ $mode == empty || $mode == found ]]; then
                [[ $(wc -l < "$HOME/count") == 2 ]]
            else
                [[ $(wc -l < "$HOME/count") == 1 ]]
            fi
        done
    ''')


def test_m19_xray_output_variants():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        cat > "$XRAY_BIN" <<'SH'
#!/bin/bash
case $1 in
    x25519)
        printf 'PrivateKey: %043d\n%s: %043d\n' 1 "$label" 2
        if [[ $duplicate == yes ]]; then printf 'PublicKey: %043d\n' 3; fi ;;
    vlessenc)
        printf '  Authentication:  X25519 , test\n'
        printf '"encryption": "test.native.0rtt.%043d"\n"decryption": "test.native.600s.%043d"\n' 2 1
        if [[ $duplicate == yes ]]; then printf '"encryption": "test.native.0rtt.%043d"\n' 3; fi ;;
esac
SH
        chmod +x "$XRAY_BIN"
        _G_STATE='{}'
        export label duplicate=no
        for label in 'Password' 'Public key' 'Password (PublicKey)' PublicKey; do
            crypto_gen_reality_keypair
            [[ $(st_get .reality.pbk) == "$(printf %043d 2)" ]]
        done
        _enc_generate x25519 >/dev/null
        saved=$_G_STATE
        duplicate=yes
        if crypto_gen_reality_keypair || _enc_generate x25519 >/dev/null; then exit 1; fi
        [[ $_G_STATE == "$saved" ]]
    ''')


def test_m20_quick_tunnel_api_failure_is_not_a_live_domain():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        svc_status(){ :; }
        svc_exec(){ :; }
        sleep(){ :; }
        _argo_temporary(){ :; }
        printf '%s\n' https://old.trycloudflare.com 'INF Requesting new quick Tunnel on trycloudflare.com...' \
            'ERR Error getting the Quick Tunnel: Post "https://api.trycloudflare.com/tunnel": context deadline exceeded' > "$WORK_DIR/quick.log"
        if _argo_domain || svc_verify_health "$_SVC_TUNNEL"; then exit 1; fi
        for bad in api.trycloudflare.com/ other.trycloudflare.com/path -bad.trycloudflare.com; do
            echo "https://$bad" >> "$WORK_DIR/quick.log"
            if _argo_domain; then exit 2; fi
        done
        echo 'INF | https://new-1.trycloudflare.com/ |' >> "$WORK_DIR/quick.log"
        [[ $(_argo_domain) == new-1.trycloudflare.com ]]
        svc_verify_health "$_SVC_TUNNEL"
    ''')


def test_m20_export_lookup_depth_and_fallbacks():
    run_bash(r'''
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.mode="fixed"|.argo.edge_address=""|.cfip="[2001:db8::1]"|
            .vltcp.listen="2001:db8::7"|.ff.enabled=true|.ff.protocol="ws"|.ff.path="/a b"'
        plugin_refresh_runtime
        platform_get_realip(){ echo 192.0.2.4; }
        jq(){ echo "$BASH_SUBSHELL" >> "$X2G_TEST_ROOT/depth"; command jq "$@"; }
        mkdir -p "$HOME"
        _edge_client_address argo edge.example.org > "$HOME/edge"
        [[ $(<"$HOME/edge") == 2001:db8::1 ]]
        _client_uri_host vltcp > "$HOME/host"
        [[ $(<"$HOME/host") == '[2001:db8::7]' ]]
        _plg_ff_link > "$HOME/ff"
        [[ $(<"$HOME/ff") == *'path=%2Fa%20b#'* ]]
        if grep -Eq '^[3-9]|^[0-9]{2}' "$X2G_TEST_ROOT/depth"; then exit 1; fi
        _G_STATE='{"argo":{"mode":"temporary"},"cfip":"unused.example.org"}'
        [[ $(_edge_client_address argo live.example.org) == live.example.org ]]
        _G_STATE='{"argo":true}'
        if _edge_client_address argo live.example.org; then exit 2; fi
    ''')


def test_m20_port_capture_isolated_and_tls_projection():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        plugin_refresh_runtime
        _plugin_candidates(){ _candidates=(probe); }
        _plg_probe_ports(){ echo "$BASH_SUBSHELL" > "$X2G_TEST_ROOT/depth"; echo 1234; echo 443/udp; exit 0; }
        plugin_collect_ports_raw preview > "$X2G_TEST_ROOT/rules"
        [[ $(<"$X2G_TEST_ROOT/rules") == $'1234/tcp\n443/udp' ]]
        [[ $(<"$X2G_TEST_ROOT/depth") == 1 ]]
        _plg_probe_ports(){ echo 443; echo invalid; }
        if plugin_collect_ports_raw preview > "$X2G_TEST_ROOT/rules"; then exit 1; fi
        [[ ! -s $X2G_TEST_ROOT/rules ]]
        _plg_probe_ports(){ echo 443/udp; }
        _plg_probe_inbound(){ echo '{"port":443}'; }
        sort(){ return 7; }
        if _plugin_snapshot_rebuild; then exit 3; fi
        [[ -z $_PLUGIN_SNAPSHOT_STAMP ]]
        unset -f sort
        st_set '.cforigin.domain="origin.example.org"|.cforigin.cert="/a b"|.cforigin.key="/c"'
        jq(){ echo call >> "$X2G_TEST_ROOT/calls"; command jq "$@"; }
        [[ $(_cf_origin_tls_json false) == '{}' && ! -e $X2G_TEST_ROOT/calls ]]
        tls=$(_cf_origin_tls_json true)
        [[ $(wc -l < "$X2G_TEST_ROOT/calls") == 1 ]]
        command jq -e '.security=="tls" and .tlsSettings=={serverName:"origin.example.org",certificates:[{certificateFile:"/a b",keyFile:"/c"}]}' <<< "$tls"
        good=$_G_STATE
        for field in domain cert key; do
            _G_STATE=$(command jq --arg field "$field" '.cforigin[$field]="\n"' <<< "$good")
            if _cf_origin_tls_json true; then exit 4; fi
        done
        _G_STATE='{"cforigin":{"domain":"origin.example.org","cert":"a","key":null}}'
        if _cf_origin_tls_json true; then exit 2; fi
    ''')


def test_m19_tunnel_log_version_and_release_formats():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        svc_status() { :; }
        _argo_temporary() { :; }
        printf '%s\n' https://old.trycloudflare.com 'Creating a new quick Tunnel' 'https://new.trycloudflare.com/' > "$WORK_DIR/quick.log"
        [[ $(_argo_domain) == new.trycloudflare.com ]]
        echo 'Requesting new quick Tunnel' >> "$WORK_DIR/quick.log"
        echo 'https://bad.trycloudflare.com.evil.example/' >> "$WORK_DIR/quick.log"
        if _argo_domain; then exit 1; fi
        printf '#!/bin/sh\necho "$banner"\n' > "$ARGO_BIN"
        chmod +x "$ARGO_BIN"
        export banner='cloudflared version v2026.1.2 (built today)'
        [[ $(_argo_version "$ARGO_BIN") == 2026.1.2 ]]
        banner='Xray v26.1.2 (Xray)'
        [[ $(_xray_binary_tag "$ARGO_BIN") == v26.1.2 ]]
        banner='Xray 26.1.2-rc1'
        [[ -z $(_xray_binary_tag "$ARGO_BIN") ]]
        digest=$(printf %064d 2)
        for label in SHA256 SHA-256 SHA2-256; do
            [[ $(_xray_release_digest <<< "$label (pkg.zip) = $digest") == "$digest" ]]
        done
        if _xray_release_digest <<< "SHA256= $digest
SHA2-256= $digest"; then exit 2; fi
    ''')


def test_m19_script_capability_markers():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$(dirname "$SELF_DEST")"
        sed '/^_renew_certificate() {/d; /^_web_create() {/d' ./xray_2go.sh > "$SELF_DEST"
        chmod 755 "$SELF_DEST"
        _web_hook_available
        sed '/^# XRAY2GO_CERT_HOOK=/d; /^# XRAY2GO_WEB_HOOK=/d' ./xray_2go.sh > "$SELF_DEST"
        _web_hook_available
        echo '# XRAY2GO_CERT_HOOK=99' >> "$SELF_DEST"
        if _cert_hook_available; then exit 1; fi
    ''')


def test_acme_default_key_selection_and_reuse():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        domain=origin.example.org
        base="$HOME/.acme.sh/$domain"
        mkdir -p "$base"
        printf rsa > "$base/fullchain.cer"
        printf key > "$base/$domain.key"
        acme_install() { :; }
        acme_cf_find_zone() { echo zone; }
        _acme_check_http01_port() { :; }
        _cert_hook_available() { return 1; }
        _check_tls_certificate() { [[ $(<"$3") == "$expected" && $(<"$4") == key ]]; }
        expected=ecc; mode=new
        acme_timeout_run() {
            echo attempt >> "$HOME/attempts"
            if [[ $(wc -l < "$HOME/attempts") == 2 && $mode == retry ]]; then
                [[ " $* " == *' --server zerossl '* ]] || return 21
            fi
            [[ " $* " != *' --keylength '* && " $* " != *' --force '* ]] || return 20
            case $mode in
                skip) echo 'Skipping. Next renewal time is: tomorrow'; return 2 ;;
                param) echo '--keylength example is no longer recommended, please use another instead.'; return 1 ;;
                retry) if [[ $(wc -l < "$HOME/attempts") == 1 ]]; then return 1; fi ;;
                unknown) return 0 ;;
            esac
            while [[ $1 != -d ]]; do shift; done
            local dir="$HOME/.acme.sh/$2"
            if [[ $expected == ecc ]]; then dir+=_ecc; fi
            mkdir -p "$dir"
            printf %s "$expected" > "$dir/fullchain.cer"
            printf key > "$dir/$2.key"
        }
        cat > "$HOME/.acme.sh/acme.sh" <<'SH'
#!/bin/sh
[ "$1" = --install-cert ] || exit 0
kind=rsa
while [ "$#" -gt 0 ]; do
    case $1 in
        --ecc) kind=ecc ;;
        --fullchain-file) shift; chain=$1 ;;
        --key-file) shift; key=$1 ;;
    esac
    shift
done
echo "$kind" >> "$HOME/installed"
printf %s "$kind" > "$chain"
printf key > "$key"
SH
        chmod +x "$HOME/.acme.sh/acme.sh"
        acme_issue_cf_key_to_state cforigin "$domain" fixture user@example.org user@example.org
        [[ $(<"$HOME/installed") == ecc ]]
        _cert_stage_acme "$domain"
        [[ $(<"$HOME/installed") == $'ecc\necc' ]]
        printf unrelated > "$_CERT_DIR/$domain/fullchain.pem"
        if _cert_stage_acme "$domain"; then exit 26; fi
        mode=skip
        if acme_issue_cf_token "$domain" fixture user@example.org; then exit 21; fi
        [[ $(<"$HOME/installed") == $'ecc\necc' ]]
        expected=rsa
        if acme_issue_http01 rsa.example.org user@example.org; then exit 22; fi
        other="$HOME/.acme.sh/foreign.example.org"
        mkdir -p "$other"
        printf rsa > "$other/fullchain.cer"
        printf key > "$other/foreign.example.org.key"
        if acme_issue_http01 foreign.example.org user@example.org; then exit 27; fi
        legacy="$HOME/.acme.sh/old.example.org_ecc"
        mkdir -p "$legacy"
        printf leaf > "$legacy/old.example.org.cer"
        printf key > "$legacy/old.example.org.key"
        if acme_issue_http01 old.example.org user@example.org > "$HOME/legacy" 2>&1; then exit 28; fi
        grep -q 'fullchain.cer' "$HOME/legacy"
        mode=retry
        : > "$HOME/attempts"
        acme_issue_http01 rsa.example.org user@example.org
        [[ $(wc -l < "$HOME/attempts") == 2 ]]
        mode=skip
        acme_issue_cf_token_to_state cforigin rsa.example.org fixture user@example.org
        [[ $(<"$HOME/installed") == $'ecc\necc\nrsa\nrsa' ]]
        mode=unknown
        if acme_issue_http01 "$domain" user@example.org; then exit 23; fi
        mode=param
        : > "$HOME/attempts"
        if acme_issue_cf_key "$domain" fixture user@example.org user@example.org >"$HOME/error" 2>&1; then exit 24; fi
        [[ $(wc -l < "$HOME/attempts") == 1 ]]
        grep -q '参数' "$HOME/error"
        if grep -qE '账号邮箱|切换下一个 CA' "$HOME/error"; then exit 25; fi
        [[ $(<"$HOME/installed") == $'ecc\necc\nrsa\nrsa' ]]
    ''')


def test_acme_validate_source_before_installing_or_registering():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        domain=valid.example.org
        src="$HOME/.acme.sh/${domain}_ecc"
        dest="$_CERT_DIR/$domain"
        mkdir -p "$src" "$dest"
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -days 2 \
            -subj "/CN=$domain" -keyout "$src/$domain.key" -out "$src/fullchain.cer" 2>/dev/null
        cat > "$HOME/.acme.sh/acme.sh" <<'SH'
#!/bin/sh
set -eu
[ "$1" = --install-cert ] && [ "$4" = --ecc ] || exit 1
echo install >> "$HOME/calls"
src="$HOME/.acme.sh/${3}_ecc"
cp "$src/fullchain.cer" "$6"
cp "$src/$3.key" "$8"
SH
        chmod +x "$HOME/.acme.sh/acme.sh"
        _cert_hook_available() { :; }
        acme_install_cert_to_state vlquic "$domain" http01
        cmp "$src/fullchain.cer" "$dest/fullchain.pem"
        cmp "$src/$domain.key" "$dest/privkey.pem"
        openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out "$src/$domain.key" 2>/dev/null
        if _cert_stage_acme "$domain"; then exit 1; fi
        [[ $(<"$HOME/calls") == install ]]
        _check_tls_certificate ACME "$domain" "$dest/fullchain.pem" "$dest/privkey.pem"
        ln -s "$src" "$HOME/.acme.sh/$domain"
        if _acme_inventory "$domain"; then exit 2; fi
    ''')


def test_acme_web_preserves_other_certificate_directories():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.reality.enabled=true'
        _web_domain=site.example.org; _web_port=8443; _cert_artifacts=()
        _web_hook_available() { :; }
        port_mgr_in_use() { return 1; }
        _cert_affected_inbounds() { :; }
        _web_create_check
        for suffix in '' _ecc _mldsa; do
            path="$HOME/.acme.sh/$_web_domain$suffix"
            mkdir -p "$path"
            if _web_create_check; then exit 1; fi
            rmdir "$path"
        done
    ''')


def test_acme_output_is_redacted_before_printing():
    assert_true("redact_sensitive()" in TEXT, "redaction helper missing")
    assert_true('printf \'%s\\n\' "${_issue_out}" | redact_sensitive' in TEXT, "ACME output must be redacted before printing")
    assert_true('_last_out="${_issue_out}"' in TEXT, "raw ACME output should remain available for retry/error detection")


def test_commit_fails_closed_on_state_persist():
    assert_true('st_persist || log_warn' not in TEXT, "state persistence must not be warn-only")
    assert_true('拒绝同步防火墙以避免状态漂移' in TEXT, "commit/disable paths should fail closed before firewall sync")


def test_install_port_conflict_uses_plugin_rules_and_udp():
    assert_true('for _proto in argo reality vltcp' not in TEXT, "install port check must not use hard-coded protocol list")
    assert_true('_rules=$(fw_desired_rules "${_preview}")' in TEXT and 'while IFS= read -r _rule; do' in TEXT, "install port check should derive from desired firewall rules")
    assert_true('port_mgr_in_use_udp' in TEXT, "install port check must cover UDP")


def test_firewalld_preserves_preexisting_runtime_and_permanent_rules():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        firewall-cmd() {
            case "$*" in
                '--permanent --list-ports')
                    printf '29002/tcp '
                    grep -Fqx -- '--permanent --add-port=29003/tcp' "$WORK_DIR/changes" 2>/dev/null && printf '29003/tcp '
                    printf '\n' ;;
                '--list-ports')
                    printf '29001/tcp '
                    grep -Fqx -- '--add-port=29003/tcp' "$WORK_DIR/changes" 2>/dev/null && printf '29003/tcp '
                    printf '\n' ;;
                '--permanent --add-port=29003/tcp'|'--add-port=29003/tcp') printf '%s\n' "$*" >> "$WORK_DIR/changes" ;;
                *) return 1 ;;
            esac
        }
        _fw_open_port_backend firewalld 29001 tcp
        _fw_open_port_backend firewalld 29002 tcp
        [[ ! -e $_FW_RULES_FILE && ! -e $WORK_DIR/changes ]]
        _fw_open_port_backend firewalld 29003 tcp
        grep -qx 'firewalld:29003/tcp' "$_FW_RULES_FILE"
        grep -qx -- '--permanent --add-port=29003/tcp' "$WORK_DIR/changes"
        grep -qx -- '--add-port=29003/tcp' "$WORK_DIR/changes"
    ''')


def test_ufw_open_matches_exact_inbound_allow():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        ufw() {
            case "$1" in
                status)
                    printf 'Status: active\n18080/tcp ALLOW Anywhere\n8081/tcp DENY IN Anywhere\n8082/tcp ALLOW OUT Anywhere\n'
                    for port in 8080 8082; do
                        [[ ! -f $WORK_DIR/opened-$port ]] || printf '%s/tcp ALLOW IN Anywhere\n' "$port"
                    done ;;
                allow) touch "$WORK_DIR/opened-${2%/*}" ;;
                *) return 1 ;;
            esac
        }
        _fw_open_port_backend ufw 18080 tcp
        [[ ! -e $_FW_RULES_FILE && ! -e $WORK_DIR/opened-18080 ]]
        if _fw_open_port_backend ufw 8081 tcp; then exit 4; fi
        [[ ! -e $_FW_RULES_FILE && ! -e $WORK_DIR/opened-8081 ]]
        _fw_open_port_backend ufw 8080 tcp
        _fw_open_port_backend ufw 8082 tcp
        [[ -e $WORK_DIR/opened-8080 && -e $WORK_DIR/opened-8082 ]]
        [[ $(cat "$_FW_RULES_FILE") == $'ufw:8080/tcp\nufw:8082/tcp' ]]
    ''')


def test_firewall_rollback_restores_live_rules_after_ledger_write_failure():
    for action in ('add', 'remove'):
        out = run_bash(r'''
            source ./xray_2go.sh
            set -e
            mkdir -p "$WORK_DIR"
            svc_exec() { return 1; }
            svc_is_enabled() { return 1; }
            svc_enabled_state() { printf disabled; }
            svc_reload_daemon() { return 0; }
            ufw() {
                case "$1" in
                    status)
                        printf 'Status: active\n19080/tcp ALLOW IN Anywhere\n'
                        [[ ! -e $WORK_DIR/live ]] || printf '8080/tcp ALLOW IN Anywhere\n' ;;
                    allow)
                        [[ $* == 'allow 8080/tcp' || $* == 'allow proto tcp from 0.0.0.0/0 to 0.0.0.0/0 port 8080' ]] &&
                            touch "$WORK_DIR/live" ;;
                    --force) [[ $* == '--force delete allow 8080/tcp' ]] && rm "$WORK_DIR/live" ;;
                    *) return 1 ;;
                esac
            }
            apply_change() {
                if [[ $action == add ]]; then
                    _fw_mark_rule() { return 1; }
                    _fw_open_port_backend ufw 8080 tcp
                else
                    _fw_unmark_rule() { return 1; }
                    _fw_close_port 8080 tcp ufw
                fi
            }
            if [[ $action == remove ]]; then
                touch "$WORK_DIR/live"
                printf 'ufw:8080/tcp\n' > "$_FW_RULES_FILE"
            fi
            if _transaction_run fixture apply_change; then exit 4; fi
            if [[ $action == add ]]; then
                [[ ! -e $WORK_DIR/live && ! -e $_FW_RULES_FILE ]] || exit 5
            else
                [[ -e $WORK_DIR/live ]] || exit 6
                grep -Fxq 'ufw:8080/tcp' "$_FW_RULES_FILE"
            fi
            compgen -G "$WORK_DIR/.txn_*" >/dev/null
            printf 'LIVE_RULE_RESTORED\n'
        '''.replace('set -e', f'set -e\naction={action}', 1))
        assert 'LIVE_RULE_RESTORED' in out


def test_firewall_cleanup_recovers_without_deployment_transaction():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR" || exit 1
        touch "$WORK_DIR/live" "$WORK_DIR/fail-ledger-write" || exit 1
        printf 'ufw:8080/tcp\n' > "$_FW_RULES_FILE"
        _transaction_snapshot_file() { printf 'DEPLOYMENT_SNAPSHOT\n'; return 9; }
        _transaction_rollback() { printf 'DEPLOYMENT_ROLLBACK\n'; return 9; }
        ufw() {
            case "$*" in
                status)
                    printf 'Status: active\n'
                    if [[ -e $WORK_DIR/live ]]; then printf '8080/tcp ALLOW IN Anywhere\n'; fi ;;
                '--force delete allow 8080/tcp') rm "$WORK_DIR/live" ;;
                'allow proto tcp from 0.0.0.0/0 to 0.0.0.0/0 port 8080') touch "$WORK_DIR/live" ;;
                *) return 1 ;;
            esac
        }
        _fw_unmark_rule() {
            if [[ -e $WORK_DIR/fail-ledger-write ]]; then
                [[ ! -e $WORK_DIR/live ]] || exit 4
                rm "$WORK_DIR/fail-ledger-write"
                printf 'LEDGER_WRITE_FAILED\n'
                return 1
            fi
            rm "$_FW_RULES_FILE"
        }
        if with_lock fw_force_cleanup; then exit 5; fi
        [[ -e $WORK_DIR/live && $(<"$_FW_RULES_FILE") == ufw:8080/tcp ]] || exit 6
        with_lock fw_force_cleanup || exit 7
        [[ ! -e $WORK_DIR/live && ! -e $_FW_RULES_FILE ]] || exit 8
    ''')
    assert cp.returncode == 0 and 'LEDGER_WRITE_FAILED' in cp.stdout, cp.stdout
    assert 'DEPLOYMENT_SNAPSHOT' not in cp.stdout and 'DEPLOYMENT_ROLLBACK' not in cp.stdout, cp.stdout


def test_firewall_partial_rollback_keeps_restored_rule_managed_for_uninstall():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR" "$(dirname "$SELF_DEST")"
        cp ./xray_2go.sh "$SELF_DEST"
        touch "$WORK_DIR/live-8080" "$WORK_DIR/live-19080"
        _G_INIT_SYS=openrc
        rc-service() { return 1; }
        printf 'ufw:8080/tcp\n' > "$_FW_RULES_FILE"
        svc_exec() { return 1; }
        svc_is_enabled() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_reload_daemon() { return 0; }
        _svc_stop_and_disable() { :; }
        _svc_remove_units() { :; }
        lifecycle_rollback_sysctl() { :; }
        lifecycle_rollback_hosts() { :; }
        fw_desired_rules() { printf '8081/tcp\n'; }
        _fw_select_backend() { printf ufw; }
        ufw() {
            local port
            case "$*" in
                status)
                    printf 'Status: active\n'
                    if [[ -e $WORK_DIR/fail-next-status ]]; then
                        rm "$WORK_DIR/fail-next-status"
                        touch "$WORK_DIR/status-failed-after-restore"
                        return 9
                    fi
                    for port in 8080 8081 19080; do
                        [[ ! -f $WORK_DIR/live-$port ]] || printf '%s/tcp ALLOW IN Anywhere\n' "$port"
                    done ;;
                'allow 8081/tcp') touch "$WORK_DIR/live-8081" ;;
                'allow proto tcp from 0.0.0.0/0 to 0.0.0.0/0 port 8080')
                    touch "$WORK_DIR/live-8080" "$WORK_DIR/fail-next-status" ;;
                '--force delete allow 8080/tcp') rm "$WORK_DIR/live-8080" ;;
                '--force delete allow 8081/tcp')
                    if [[ ! -e $WORK_DIR/backend-recovered ]]; then
                        touch "$WORK_DIR/failed-delete-8081"
                        return 1
                    fi
                    rm "$WORK_DIR/live-8081" ;;
                *) return 1 ;;
            esac
        }
        switch_port_and_fail() {
            fw_reconcile || return 2
            [[ ! -e $WORK_DIR/live-8080 && -e $WORK_DIR/live-8081 &&
                $(<"$_FW_RULES_FILE") == ufw:8081/tcp ]] || return 3
            touch "$WORK_DIR/switch-complete" || return 4
            return 1
        }
        if _transaction_run fixture switch_port_and_fail; then exit 4; fi
        [[ -e $WORK_DIR/switch-complete && -e $WORK_DIR/failed-delete-8081 &&
            -e $WORK_DIR/status-failed-after-restore && -e $WORK_DIR/live-8080 && -e $WORK_DIR/live-8081 ]]
        compgen -G "$WORK_DIR/.txn_*" >/dev/null
        ledger=$(_fw_read_managed_rules)
        touch "$WORK_DIR/backend-recovered"
        with_lock _module_xray_uninstall_locked
        if [[ -e $WORK_DIR/live-8080 || -e $WORK_DIR/live-8081 ]]; then
            printf 'uninstall succeeded with a managed rule still live; rollback ledger: %s\n' "$ledger"
            exit 5
        fi
        [[ $ledger == $'ufw:8080/tcp\nufw:8081/tcp' && -e $WORK_DIR/live-19080 &&
            ! -e $SELF_DEST && ! -e $_FW_RULES_FILE && ! -e $_UNINSTALL_PENDING ]]
    ''')
    assert cp.returncode == 0, cp.stdout


def test_firewall_rollback_preserves_current_ownership_when_snapshot_evidence_is_invalid():
    for damage in (
        'missing_copy', 'changed_copy', 'symlink_copy', 'missing_marker',
        'invalid_marker', 'unexpected_copy', 'swapped_absent_marker',
    ):
        cp = run_bash_result(r'''
            source ./xray_2go.sh
            set -e
            mkdir -p "$WORK_DIR"
            touch "$WORK_DIR/live-8080"
            printf 'ufw:8080/tcp\n' > "$_FW_RULES_FILE"
            svc_exec() { return 1; }
            svc_is_enabled() { return 1; }
            svc_enabled_state() { printf disabled; }
            svc_reload_daemon() { return 0; }
            ufw() {
                local port
                case "$*" in
                    status)
                        printf 'Status: active\n'
                        for port in 8080 8081; do
                            [[ ! -e $WORK_DIR/live-$port ]] || printf '%s/tcp ALLOW IN Anywhere\n' "$port"
                        done ;;
                    'allow 8081/tcp') touch "$WORK_DIR/live-8081" ;;
                    '--force delete allow 8080/tcp') rm "$WORK_DIR/live-8080" ;;
                    '--force delete allow 8081/tcp')
                        rm "$WORK_DIR/live-8081" && touch "$WORK_DIR/new-rule-compensated" ;;
                    'allow proto tcp from 0.0.0.0/0 to 0.0.0.0/0 port 8080')
                        touch "$WORK_DIR/live-8080" ;;
                    *) return 1 ;;
                esac
            }
            switch_port_and_fail() {
                local snapshot="$_TXN_DIR/firewall-ledgers/.fw_rules"
                _fw_close_port 8080 tcp ufw || return 11
                _fw_open_port_backend ufw 8081 tcp || return 12
                [[ ! -e $WORK_DIR/live-8080 && -e $WORK_DIR/live-8081 &&
                    $(<"$_FW_RULES_FILE") == ufw:8081/tcp ]] || return 13
                case "$damage" in
                    missing_copy) rm "$snapshot" ;;
                    changed_copy) : > "$snapshot" ;;
                    symlink_copy) mv "$snapshot" "$snapshot.saved" && ln -s "$snapshot.saved" "$snapshot" ;;
                    missing_marker) rm -f "$snapshot.state" ;;
                    invalid_marker) rm "$snapshot" && printf 'absent\n\n' > "$snapshot.state" ;;
                    unexpected_copy) printf 'absent\n' > "$snapshot.state" ;;
                    swapped_absent_marker) rm "$snapshot" && cp "$_TXN_DIR/firewall-ledgers/.fw_ports.state" "$snapshot.state" ;;
                esac || return 14
                touch "$WORK_DIR/snapshot-damaged" || return 15
                return 7
            }
            rc=0
            _transaction_run fixture switch_port_and_fail || rc=$?
            [[ -e $WORK_DIR/snapshot-damaged && -e $WORK_DIR/new-rule-compensated ]] || exit 21
            if [[ -e $WORK_DIR/live-8080 || ! -f $_FW_RULES_FILE || $(<"$_FW_RULES_FILE") != ufw:8081/tcp ]]; then
                printf 'DAMAGED_SNAPSHOT_CHANGED_OWNERSHIP (transaction rc=%s)\n' "$rc"
                exit 22
            fi
            [[ $rc == 1 ]] || exit 23
            snapshots=("$WORK_DIR"/.txn_*)
            [[ ${#snapshots[@]} == 1 && -f ${snapshots[0]}/firewall.1.before &&
                -f ${snapshots[0]}/firewall.2.after ]] || exit 24
        '''.replace('set -e', f'set -e\ndamage={damage}', 1))
        assert cp.returncode == 0 and '事务回滚未完全成功' in cp.stdout, (damage, cp.returncode, cp.stdout)


def test_firewall_rollback_preserves_unchanged_rules_if_absent_marker_was_swapped():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR" || exit 1
        touch "$WORK_DIR/live" || exit 1
        printf 'ufw:8080/tcp\n' > "$_FW_RULES_FILE"
        svc_status() { return 1; }
        svc_enabled_status() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_reload_daemon() { return 0; }
        config_change_and_fail() {
            local snapshot="$_TXN_DIR/firewall-ledgers/.fw_rules"
            printf 'new config' > "$CONFIG_FILE" || return 2
            rm "$snapshot" && cp "$_TXN_DIR/firewall-ledgers/.fw_ports.state" "$snapshot.state" || return 3
            return 7
        }
        rc=0
        _transaction_run fixture config_change_and_fail || rc=$?
        [[ $rc == 1 && ! -e $CONFIG_FILE && -e $WORK_DIR/live &&
            -f $_FW_RULES_FILE && $(<"$_FW_RULES_FILE") == ufw:8080/tcp ]] || exit 4
        compgen -G "$WORK_DIR/.txn_*" >/dev/null
    ''')
    assert cp.returncode == 0 and '事务回滚未完全成功' in cp.stdout, cp.stdout


def test_uninstall_keeps_corrupt_firewall_ledger_for_retry():
    run_bash(r'''
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR" || exit 1
        _uninstall_service_is_managed() { return 2; }
        _fw_close_port() { touch "$WORK_DIR/close-called"; }
        lifecycle_rollback_sysctl() { :; }
        lifecycle_rollback_hosts() { :; }
        printf '8080/tcp\n' > "$_FW_PORTS_FILE"
        for damaged in '' 'truncated' 'ufw:65536/tcp' 'unknown:80/tcp' 'ufw:443/tc\0p'; do
            printf 'ufw:8080/tcp\n%b\n' "$damaged" > "$_FW_RULES_FILE"
            cp "$_FW_RULES_FILE" "$WORK_DIR/expected"
            if with_lock _module_xray_uninstall_locked; then exit 2; fi
            cmp -s "$_FW_RULES_FILE" "$WORK_DIR/expected" || exit 3
            [[ -e $_UNINSTALL_PENDING && -e $_FW_PORTS_FILE && ! -e $WORK_DIR/close-called ]] || exit 4
        done
    ''')


def test_firewall_cleanup_does_not_lose_rules_on_sort_failure():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf 'ufw:8080/tcp\nufw:8080/tcp\nnft:8081/udp' > "$_FW_RULES_FILE"
        printf '8080\n8081\n' > "$_FW_PORTS_FILE"
        sort() { touch "$WORK_DIR/sort-failed"; return 9; }
        tr() { printf 'read\n' >> "$WORK_DIR/reads"; command tr "$@"; }
        _fw_close_port() { printf '%s\n' "$*" >> "$WORK_DIR/closed"; }
        fw_force_cleanup
        if [[ -e $WORK_DIR/sort-failed && ! -e $WORK_DIR/closed &&
              ! -e $_FW_RULES_FILE && ! -e $_FW_PORTS_FILE ]]; then
            printf 'SORT_FAILURE_SILENTLY_ERASED_LEDGERS\n'
            exit 21
        fi
        [[ ! -e $WORK_DIR/sort-failed && ! -e $_FW_RULES_FILE && ! -e $_FW_PORTS_FILE ]]
        [[ $(<"$WORK_DIR/reads") == read && $(<"$WORK_DIR/closed") == $'8080 tcp ufw\n8081 udp nft' ]]
    ''')
    assert cp.returncode == 0, (cp.returncode, cp.stdout)


def test_firewall_cleanup_preserves_ledgers_when_single_input_read_fails():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf 'ufw:8080/tcp\nnft:8081/udp\n' > "$_FW_RULES_FILE"
        printf '8080\n8081\n' > "$_FW_PORTS_FILE"
        cp "$_FW_RULES_FILE" "$WORK_DIR/expected-rules"
        cp "$_FW_PORTS_FILE" "$WORK_DIR/expected-ports"
        exec 9> "$WORK_DIR/write-only"
        tr() {
            printf 'read\n' >> "$WORK_DIR/reads"
            if [[ $partial == yes ]]; then printf 'ufw:8080/tcp\n'; fi
            # The real reader must fail on the write-only descriptor (EBADF).
            LC_ALL=C command tr "$@" <&9
        }
        _fw_close_port() { touch "$WORK_DIR/close-called"; }
        for partial in no yes; do
            : > "$WORK_DIR/reads"
            if fw_force_cleanup; then exit 26; fi
            [[ $(<"$WORK_DIR/reads") == read && ! -e $WORK_DIR/close-called ]]
            cmp -s "$_FW_RULES_FILE" "$WORK_DIR/expected-rules"
            cmp -s "$_FW_PORTS_FILE" "$WORK_DIR/expected-ports"
        done
    ''')
    assert cp.returncode == 0 and cp.stdout.count('Bad file descriptor') == 2, (cp.returncode, cp.stdout)


def test_firewall_standalone_cleanup_runs_without_snapshotting_legacy_ports():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        touch "$WORK_DIR/live-8080" "$WORK_DIR/live-8081" "$WORK_DIR/fail-unmark"
        printf 'ufw:8080/tcp\nufw:8081/tcp\n' > "$_FW_RULES_FILE"
        printf '8080\n8081\n' > "$_FW_PORTS_FILE"
        cp() {
            local arg
            for arg; do
                if [[ ${arg##*/} == .fw_ports ]]; then
                    touch "$WORK_DIR/legacy-copy-attempted"
                    return 9
                fi
            done
            command cp "$@"
        }
        ufw() {
            local port
            case "$*" in
                status)
                    printf 'Status: active\n'
                    for port in 8080 8081; do
                        [[ ! -e $WORK_DIR/live-$port ]] || printf '%s/tcp ALLOW IN Anywhere\n' "$port"
                    done ;;
                '--force delete allow 8080/tcp'|'--force delete allow 8081/tcp')
                    rm "$WORK_DIR/live-${4%/*}" ;;
                'allow proto tcp from 0.0.0.0/0 to 0.0.0.0/0 port 8080')
                    grep -Fxq 'ufw:8080/tcp' "$_FW_RULES_FILE" && touch "$WORK_DIR/live-8080" ;;
                *) return 1 ;;
            esac
        }
        _fw_unmark_rule() {
            if [[ $2 == 8080 && -e $WORK_DIR/fail-unmark ]]; then
                rm "$WORK_DIR/fail-unmark" "$_FW_RULES_FILE"
                printf 'ufw:8081/tcp\n' > "$_FW_RULES_FILE"
                return 1
            fi
            if [[ $2 == 8081 ]]; then printf 'ufw:8080/tcp\n' > "$_FW_RULES_FILE"; fi
        }
        if with_lock fw_force_cleanup; then exit 21; fi
        if [[ -e $WORK_DIR/legacy-copy-attempted ]]; then
            printf 'STANDALONE_SCOPE_COPIED_LEGACY_PORTS\n'
            exit 22
        fi
        [[ ! -e $WORK_DIR/fail-unmark && -e $WORK_DIR/live-8080 && ! -e $WORK_DIR/live-8081 &&
            $(<"$_FW_RULES_FILE") == ufw:8080/tcp && $(<"$_FW_PORTS_FILE") == $'8080\n8081' ]] || exit 23
        with_lock fw_force_cleanup || exit 24
        [[ ! -e $WORK_DIR/legacy-copy-attempted && ! -e $WORK_DIR/live-8080 &&
            ! -e $_FW_RULES_FILE && ! -e $_FW_PORTS_FILE ]] || exit 25
    ''')
    assert cp.returncode == 0, (cp.returncode, cp.stdout)


def test_firewalld_rollback_restores_each_layer_after_second_command_failure():
    for action in ('add', 'remove'):
        run_bash(r'''
            source ./xray_2go.sh
            set -e
            mkdir -p "$WORK_DIR"
            svc_exec() { return 1; }
            svc_is_enabled() { return 1; }
            svc_enabled_state() { printf disabled; }
            svc_reload_daemon() { return 0; }
            firewall-cmd() {
                local layer=runtime
                if [[ $1 == --permanent ]]; then layer=permanent; shift; fi
                case "$1" in
                    --list-ports)
                        printf '19080/tcp '
                        [[ ! -e $WORK_DIR/$layer ]] || printf '8080/tcp '
                        printf '\n' ;;
                    --query-port=8080/tcp) [[ -e $WORK_DIR/$layer ]] ;;
                    --add-port=8080/tcp) [[ $layer == permanent ]] && touch "$WORK_DIR/$layer" ;;
                    --remove-port=8080/tcp) [[ $layer == permanent ]] && rm "$WORK_DIR/$layer" ;;
                    *) return 1 ;;
                esac
            }
            apply_change() {
                if [[ $action == add ]]; then
                    _fw_open_port_backend firewalld 8080 tcp
                else
                    _fw_close_port 8080 tcp firewalld
                fi
            }
            if [[ $action == remove ]]; then
                touch "$WORK_DIR/permanent" "$WORK_DIR/runtime"
                printf 'firewalld:8080/tcp\n' > "$_FW_RULES_FILE"
            fi
            if _transaction_run fixture apply_change; then exit 4; fi
            if [[ $action == add ]]; then
                [[ ! -e $WORK_DIR/permanent && ! -e $WORK_DIR/runtime && ! -e $_FW_RULES_FILE ]]
            else
                [[ -e $WORK_DIR/permanent && -e $WORK_DIR/runtime ]]
                grep -Fxq 'firewalld:8080/tcp' "$_FW_RULES_FILE"
            fi
            ! compgen -G "$WORK_DIR/.txn_*" >/dev/null
        '''.replace('set -e', f'set -e\naction={action}', 1))


def test_firewall_interrupt_compensates_before_ledger_write():
    with XraySandbox() as sandbox:
        for scope in ('deployment', 'uninstall'):
            cp = subprocess.run(
                ['bash', '-lc', r'''
                    source ./xray_2go.sh
                    mkdir -p "$WORK_DIR"
                    svc_exec() { return 1; }
                    svc_is_enabled() { return 1; }
                    svc_enabled_state() { printf disabled; }
                    svc_reload_daemon() { return 0; }
                    ufw() {
                        case "$*" in
                            status)
                                printf 'Status: active\n'
                                [[ ! -e $WORK_DIR/live ]] || printf '8080/tcp ALLOW IN Anywhere\n' ;;
                            'allow 8080/tcp')
                                touch "$WORK_DIR/live"
                                if [[ $scope == deployment ]]; then kill -TERM "$BASHPID"; fi ;;
                            'allow proto tcp from 0.0.0.0/0 to 0.0.0.0/0 port 8080')
                                touch "$WORK_DIR/live" ;;
                            '--force delete allow 8080/tcp')
                                rm "$WORK_DIR/live"
                                if [[ $scope == uninstall ]]; then kill -TERM "$BASHPID"; fi ;;
                            *) return 1 ;;
                        esac
                    }
                    if [[ $scope == deployment ]]; then
                        _transaction_run fixture _fw_open_port_backend ufw 8080 tcp
                    else
                        touch "$WORK_DIR/live"
                        printf 'ufw:8080/tcp\n' > "$_FW_RULES_FILE"
                        with_lock fw_force_cleanup
                    fi
                '''],
                cwd=ROOT,
                env={**sandbox.environment(), 'scope': scope},
                text=True, capture_output=True, timeout=20, check=False,
            )
            work = sandbox.root / 'etc/xray2go'
            assert cp.returncode == 130, cp.stderr
            assert not list(work.glob('.txn_*')), cp.stderr
            assert (work / 'live').exists() == (scope == 'uninstall')
            assert (work / '.fw_rules').exists() == (scope == 'uninstall')


def test_firewall_records_unconfirmed_step_and_failed_compensation():
    for failure in ('before', 'after', 'undo'):
        run_bash(r'''
            source ./xray_2go.sh
            set -e
            mkdir -p "$WORK_DIR"
            svc_exec() { return 1; }
            svc_is_enabled() { return 1; }
            svc_enabled_state() { printf disabled; }
            svc_reload_daemon() { return 0; }
            ufw() {
                case "$*" in
                    status)
                        printf 'Status: active\n'
                        [[ ! -e $WORK_DIR/live ]] || printf '8080/tcp ALLOW IN Anywhere\n' ;;
                    'allow 8080/tcp') touch "$WORK_DIR/live" ;;
                    '--force delete allow 8080/tcp')
                        [[ $failure != undo ]] && rm "$WORK_DIR/live" ;;
                    *) return 1 ;;
                esac
            }
            apply_change() {
                case "$failure" in
                    before|after) mkdir "$_TXN_DIR/firewall.1.$failure" || return 9 ;;
                esac
                _fw_open_port_backend ufw 8080 tcp || return 1
                return 1
            }
            if _transaction_run fixture apply_change; then exit 4; fi
            snapshots=("$WORK_DIR"/.txn_*)
            [[ ${#snapshots[@]} == 1 && -f ${snapshots[0]}/manifest ]]
            if [[ $failure == before ]]; then
                [[ ! -e $WORK_DIR/live && ! -e $_FW_RULES_FILE ]]
            else
                [[ -f ${snapshots[0]}/firewall.1.before ]]
                if [[ $failure == after ]]; then
                    [[ ! -e $WORK_DIR/live && ! -e $_FW_RULES_FILE ]]
                else
                    [[ -f ${snapshots[0]}/firewall.1.after && -e $WORK_DIR/live ]]
                    grep -Fxq 'ufw:8080/tcp' "$_FW_RULES_FILE"
                fi
            fi
        '''.replace('set -e', f'set -e\nfailure={failure}', 1))


def test_nft_retries_when_table_exists_without_input_chain():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        nft() {
            if [[ $1 == -a ]]; then shift; fi
            if [[ $1 == -nn ]]; then shift; fi
            case "$*" in
                'list tables') [[ ! -e $WORK_DIR/table ]] || printf 'table inet xray2go\n' ;;
                'list table inet xray2go')
                    [[ -e $WORK_DIR/table ]] || return 1
                    printf 'table inet xray2go {\n'
                    if [[ -e $WORK_DIR/chain ]]; then
                        printf 'chain input {\n type filter hook input priority filter; policy accept;\n'
                        [[ ! -e $WORK_DIR/rule ]] || printf 'tcp dport 8080 accept # handle 42\n'
                        [[ ! -e $WORK_DIR/duplicate ]] || printf 'tcp dport 8080 accept # handle 43\n'
                        printf '}\n'
                    fi
                    printf '}\n' ;;
                'list chain inet xray2go input')
                    [[ -e $WORK_DIR/chain ]] || return 1
                    nft list table inet xray2go ;;
                'add table inet xray2go') touch "$WORK_DIR/table" ;;
                'add chain inet xray2go input '*)
                    [[ ! -e $WORK_DIR/fail_chain ]] || return 1
                    touch "$WORK_DIR/chain" ;;
                'delete rule inet xray2go input handle 42') rm "$WORK_DIR/rule" ;;
                'delete chain inet xray2go input')
                    [[ ! -e $WORK_DIR/rule ]] && rm "$WORK_DIR/chain" ;;
                'delete table inet xray2go')
                    [[ ! -e $WORK_DIR/chain ]] && rm "$WORK_DIR/table" ;;
                'add rule inet xray2go input tcp dport 8080 accept')
                    [[ -e $WORK_DIR/chain ]] && touch "$WORK_DIR/rule" ;;
                *) return 1 ;;
            esac
        }
        touch "$WORK_DIR/fail_chain"
        if _fw_open_port_backend nft 8080 tcp; then exit 4; fi
        [[ ! -e $WORK_DIR/table && ! -e $WORK_DIR/chain && ! -e $WORK_DIR/rule && ! -e $_FW_RULES_FILE ]]
        rm "$WORK_DIR/fail_chain"
        _fw_open_port_backend nft 8080 tcp
        touch "$WORK_DIR/duplicate"
        if _fw_close_port 8080 tcp nft; then exit 5; fi
        [[ -e $WORK_DIR/rule && -e $WORK_DIR/duplicate ]]
        grep -Fxq 'nft:8080/tcp' "$_FW_RULES_FILE"
        rm "$WORK_DIR/duplicate"
        _fw_close_port 8080 tcp nft
        [[ ! -e $WORK_DIR/rule && ! -s $_FW_RULES_FILE ]]
        # Simulate a table left behind by an older run as well.
        rm "$WORK_DIR/chain"
        _fw_open_port_backend nft 8080 tcp
        [[ -e $WORK_DIR/rule ]]
        grep -Fxq 'nft:8080/tcp' "$_FW_RULES_FILE"
    ''')


def test_nft_failed_add_does_not_delete_concurrent_external_rule():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        nft() {
            case "$*" in
                'list tables') printf 'table inet xray2go\n' ;;
                '-a -nn list table inet xray2go')
                    printf 'table inet xray2go {\nchain input {\n'
                    [[ ! -e $WORK_DIR/external-73 ]] || printf 'tcp dport 8080 accept # handle 73\n'
                    printf '}\n}\n' ;;
                'add rule inet xray2go input tcp dport 8080 accept')
                    # An external writer wins after the pre-query; our add fails.
                    touch "$WORK_DIR/external-73" "$WORK_DIR/add-failed"
                    return 1 ;;
                'delete rule inet xray2go input handle 73')
                    touch "$WORK_DIR/deleted-external-73"
                    rm "$WORK_DIR/external-73" ;;
                *) return 1 ;;
            esac
        }
        if _fw_open_port_backend nft 8080 tcp; then exit 4; fi
        [[ -e $WORK_DIR/add-failed ]]
        if [[ -e $WORK_DIR/deleted-external-73 || ! -e $WORK_DIR/external-73 ]]; then
            printf 'rollback deleted external handle 73 after the nft add failed\n'
            exit 5
        fi
        snapshots=("$WORK_DIR"/.txn_*)
        [[ ${#snapshots[@]} == 1 && ! -e $_FW_RULES_FILE ]]
        grep -Fxq 'nft rule 8080 tcp 0 present' "${snapshots[0]}/firewall.1.before"
        [[ ! -e ${snapshots[0]}/firewall.1.after ]]
    ''')
    assert cp.returncode == 0, cp.stdout


def test_secret_prompt_exists():
    assert_true('prompt_secret()' in TEXT, "prompt_secret helper missing")
    for label in ["Cloudflare API Token", "Cloudflare Global API Key", "Argo 固定 Tunnel token", "私钥路径"]:
        assert_true(f'prompt "{label}' not in TEXT, f"sensitive prompt should not echo: {label}")


def test_home_fallback_is_initialized_for_process_substitution_runs():
    assert_true('if [ -z "${HOME:-}" ]; then' in TEXT and 'export HOME="${_DETECTED_HOME}"' in TEXT, 'script should initialize HOME fallback before later HOME-dependent logic')
    out = run_bash("""
        unset HOME
        source ./xray_2go.sh
        printf 'home=%s\\n' "${HOME}"
    """)
    assert_true('home=/' in out, 'script should initialize HOME when unset')


def test_backup_retention_two():
    assert_true('atomic_write_secret_with_backup "${STATE_FILE}" "${_json}" 2' in TEXT, "state backup retention should be 2")
    assert_true('atomic_write_with_backup "${CONFIG_FILE}" "${_json}" 2' in TEXT, "config backup retention should be 2")


def test_systemd_hardening_templates():
    for token in ["PrivateTmp=yes", "ProtectHome=yes", "ProtectSystem=full", "ReadWritePaths=%s", "StandardOutput=journal", "StandardError=journal"]:
        assert_true(token in TEXT, f"systemd hardening token missing: {token}")


def test_vlquic_link_includes_explicit_h3_parameters():
    import json
    from urllib.parse import parse_qs, urlsplit

    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.vlquic.enabled=true | .vlquic.domain="h3.example.com"'
        plugin_refresh_runtime
        plugin_collect_links vlquic
    ''')
    link = urlsplit(next(line for line in out.splitlines() if line.startswith('vless://')))
    query = parse_qs(link.query)
    assert link.fragment == 'VLESS-XHTTP-H3'
    assert query['type'] == ['xhttp'] and query['mode'] == ['auto'] and query['alpn'] == ['h3']
    assert query['xhttpModeH3'] == ['true'] and json.loads(query['extra'][0]) == {'xhttpModeH3': True}


def test_cforigin_edge_h3_toggle_and_link():
    assert_true('"edge_h3": false' in TEXT, "CF Origin edge_h3 default missing")
    assert_true(".cforigin.edge_h3 = false" in TEXT, "CF Origin edge_h3 normalization/reset missing")
    assert_true("实验性客户端到 Cloudflare Edge HTTP/3" in TEXT, "initial CF Origin Edge HTTP/3 prompt must mark experimental")
    assert_true("切换 Cloudflare Edge HTTP/3" in TEXT, "CF Origin management toggle missing")
    assert_true("CF-Origin-XHTTP-H3-Experimental" in TEXT, "CF Origin H3 link tag must mark experimental")
    assert_true("这不是 H3/QUIC 源站回源" in TEXT, "Cloudflare hint must clarify Edge H3 is not origin H3")
    assert_true("失败可回退普通 XHTTP/WS" in TEXT, "Cloudflare H3 prompt/hint must include rollback path")


def test_state_migrates_legacy_cforigin_port():
    run_bash(r'''
        source ./xray_2go.sh
        _G_STATE='{"cforigin":{"port":"3333"}}'
        _st_normalize_schema && jq -e '.ports.cforigin == 3333 and (.cforigin | has("port") | not)' <<< "$_G_STATE"
    ''')


def test_firewall_sync_fails_closed_and_prefers_active_managers():
    assert_true("ufw status" in TEXT and TEXT.index("ufw status") < TEXT.index("_fw_has_nftables; then printf 'nft'"), "active ufw should be preferred before raw nft")
    open_body = TEXT[TEXT.index('_fw_open_port()'):TEXT.index('_fw_close_port()')]
    assert_true('return 1' in open_body, "_fw_open_port must propagate backend failures")
    assert_true('_failed=0' in TEXT and '_fw_open_port "${_rp}" "${_rproto}" || _failed=1' in TEXT, "fw_reconcile must track firewall open failures")
    assert_true('部分防火墙规则同步失败' in TEXT, "fw_reconcile must report partial firewall failures")
    assert_true('[[ "${_handle}" =~ ^[0-9]+$ ]] || return 1' in TEXT, "nft cleanup must preserve ambiguous duplicate rules and their ledger entry")


def test_plugin_snapshot_batches_inbounds_in_plugin_order():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        _PLUGIN_REGISTRY=(one two)
        _plg_one_ports() { :; }
        _plg_two_ports() { :; }
        _plg_one_inbound() { echo '[{"port":9002},{"port":9001}]'; }
        _plg_two_inbound() { echo '{"port":9003}'; }
        jq() {
            [[ $* != *'--argjson ib '* ]] || echo append >> "$HOME.appends"
            command jq "$@"
        }
        _plugin_snapshot_rebuild
        jq -e 'map(.port) == [9002,9001,9003]' <<< "$_PLUGIN_SNAPSHOT_INBOUNDS"
        [[ ! -s $HOME.appends ]]
    ''')


def test_config_detects_wildcard_listen_conflicts_by_transport():
    result = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        st_init
        transport=udp listen=0.0.0.0
        _plg_one_ports() { printf '443\n'; }
        _plg_one_inbound() { printf '{"port":443,"listen":"192.0.2.10"}\n'; }
        _plg_two_ports() { printf '443/%s\n' "$transport"; }
        _plg_two_inbound() { printf '{"port":443,"listen":"%s"}\n' "$listen"; }
        _PLUGIN_REGISTRY=(one two)
        test "$(fw_desired_rules preview)" = $'443/tcp\n443/udp'
        _plugin_snapshot_rebuild
        test "$(fw_desired_rules)" = $'443/tcp\n443/udp'
        transport=tcp
        if _plugin_snapshot_rebuild; then exit 1; fi
        listen=192.0.2.11
        _plugin_snapshot_rebuild
        _PLUGIN_REGISTRY=(two one)
        listen=0.0.0.0
        if _plugin_snapshot_rebuild; then exit 1; fi
        echo LISTENER_CONFLICT_TESTS_PASSED
    ''')
    assert result.returncode == 0, result.stdout
    assert 'LISTENER_CONFLICT_TESTS_PASSED' in result.stdout


def test_firewall_append_after_unterminated_record_survives_cleanup():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf 'ufw:443/tcp' > "$_FW_RULES_FILE"
        fw_desired_rules() { printf '443/tcp\n8443/tcp\n'; }
        _fw_select_backend() { echo ufw; }
        _fw_rule_state() { if [[ $3 == 443 ]]; then echo 1; else echo 0; fi; }
        _fw_apply_step() { :; }
        _fw_close_port() { echo "$*" >> "$WORK_DIR/closed"; }
        fw_reconcile
        fw_force_cleanup
        [[ $(<"$WORK_DIR/closed") == $'443 tcp ufw\n8443 tcp ufw' ]]
    ''')


def test_firewall_reconcile_warns_and_skips_invalid_managed_records():
    result = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        export LC_ALL=C.UTF-8
        printf '%b' 'unknown:8443/tcp\nufw:65536/tcp\nbad\xff\n' > "$WORK_DIR/skipped"
        cp "$WORK_DIR/skipped" "$_FW_RULES_FILE"
        printf '%b' 'ufw:443/tcp\nufw:443/tcp\nufw:5353/udp' >> "$_FW_RULES_FILE"
        fw_desired_rules() { printf '8080/tcp\n'; }
        _fw_open_port() { printf 'OPEN %s/%s\n' "$1" "$2"; }
        _fw_close_port() {
            _fw_unmark_rule "$3" "$1" "$2" || return 1
            printf 'CLOSE %s:%s/%s\n' "$3" "$1" "$2"
        }
        fw_reconcile
        test "$(<"$_FW_PORTS_FILE")" = 8080
        cmp -s "$_FW_RULES_FILE" "$WORK_DIR/skipped"
    ''')
    assert result.returncode == 0, result.stdout
    assert '[WARN]' in result.stdout and '跳过' in result.stdout
    assert [line for line in result.stdout.splitlines() if line.startswith(('OPEN ', 'CLOSE '))] == [
        'CLOSE ufw:443/tcp', 'CLOSE ufw:5353/udp', 'OPEN 8080/tcp',
    ], result.stdout


def test_firewall_reconcile_warns_and_skips_unusable_managed_record():
    for read_fault in ('partial', 'binary'):
        result = run_bash_result(f'fault={read_fault}\n' + r'''
            source ./xray_2go.sh
            set -e
            mkdir -p "$WORK_DIR"
            printf 'ufw:443/tcp\nufw:8443/tcp\n' > "$_FW_RULES_FILE"
            case "$fault" in
                partial) tr() { printf 'ufw:443/tcp\n'; return 1; } ;;
                binary) printf '%b' 'ufw:80\000/tcp\n' >> "$_FW_RULES_FILE" ;;
            esac
            cp "$_FW_RULES_FILE" "$WORK_DIR/original"
            fw_desired_rules() { printf '8080/tcp\n'; }
            _fw_open_port() { printf 'OPEN %s/%s\n' "$1" "$2"; }
            _fw_close_port() { printf 'CLOSE %s:%s/%s\n' "$3" "$1" "$2"; }
            fw_reconcile
            test "$(<"$_FW_PORTS_FILE")" = 8080
            cmp -s "$_FW_RULES_FILE" "$WORK_DIR/original"
        ''')
        assert result.returncode == 0, (read_fault, result.stdout)
        assert '[WARN]' in result.stdout and '跳过' in result.stdout, (read_fault, result.stdout)
        assert 'OPEN 8080/tcp' in result.stdout and 'CLOSE ' not in result.stdout, result.stdout


def test_firewall_reconcile_preserves_rules_on_plugin_port_failure():
    result = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        st_init
        _PLUGIN_REGISTRY=(failed)
        _plg_failed_ports() { printf '8443/tcp\n'; return 1; }
        _plg_failed_inbound() { :; }
        mkdir -p "$WORK_DIR"
        printf 'ufw:443/tcp\n' > "$_FW_RULES_FILE"
        _fw_close_port() { echo UNEXPECTED_RULE_CHANGE; }
        _fw_open_port() { echo UNEXPECTED_RULE_CHANGE; }
        if fw_desired_rules preview; then exit 1; fi
        if fw_reconcile; then exit 1; fi
        test "$(<"$_FW_RULES_FILE")" = 'ufw:443/tcp'
        echo FIREWALL_PORT_FAILURE_TEST_PASSED
    ''')
    assert result.returncode == 0, result.stdout
    assert 'FIREWALL_PORT_FAILURE_TEST_PASSED' in result.stdout
    assert 'UNEXPECTED_RULE_CHANGE' not in result.stdout


def test_runtime_field_save_reconciles_custom_plugin_ports_and_rolls_back():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.socks.enabled = true | .socks.listen = "127.0.0.1"'
        mkdir -p "$PLUGIN_DIR"
        cat > "$PLUGIN_DIR/custom.sh" <<'PLUGIN'
_plg_custom_enabled() { return 0; }
_plg_custom_link() { :; }
_plg_custom_port() {
    case "$(st_get '.socks.listen')" in
        127.0.0.1) printf 29001 ;;
        127.0.0.2) printf 29002 ;;
        127.0.0.3) printf 29003 ;;
    esac
}
_plg_custom_ports() { printf '%s/tcp\n' "$(_plg_custom_port)"; }
_plg_custom_inbound() { printf '{"tag":"custom","port":%s,"protocol":"socks"}\n' "$(_plg_custom_port)"; }
PLUGIN
        _PLUGIN_REGISTRY=(socks custom)
        _plugin_write_socks > "$PLUGIN_DIR/socks.sh"
        source "$PLUGIN_DIR/socks.sh"
        source "$PLUGIN_DIR/custom.sh"
        svc_exec() { return 1; }
        svc_is_enabled() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_reload_daemon() { return 0; }
        platform_get_realip() { printf '203.0.113.10'; }
        _fw_select_backend() { printf ufw; }
        ufw() {
            case "$*" in
                status)
                    printf 'Status: active\n'
                    for port in 1080 29001 29002; do
                        [[ ! -f $WORK_DIR/live-$port ]] || printf '%s/tcp ALLOW IN Anywhere\n' "$port"
                    done
                    return 0 ;;
                'allow 1080/tcp'|'allow 29001/tcp'|'allow 29002/tcp') touch "$WORK_DIR/live-${2%/*}" ;;
                'allow proto tcp from 0.0.0.0/0 to 0.0.0.0/0 port 29002') touch "$WORK_DIR/live-29002" ;;
                '--force delete allow 29001/tcp'|'--force delete allow 29002/tcp') rm "$WORK_DIR/live-${4%/*}" ;;
                *) return 1 ;;
            esac
        }
        _commit
        prompt() { IFS= read -r "$2"; }
        module_socks_update_listen <<< '127.0.0.2'
        jq -e '.inbounds[] | select(.tag == "custom") | .port == 29002' "$CONFIG_FILE"
        grep -Fxq 'ufw:29002/tcp' "$_FW_RULES_FILE" || exit 41
        if grep -Fxq 'ufw:29001/tcp' "$_FW_RULES_FILE"; then exit 42; fi
        if module_socks_update_listen <<< '127.0.0.3'; then exit 43; fi
        jq -e '.socks.listen == "127.0.0.2"' "$STATE_FILE"
        jq -e '.inbounds[] | select(.tag == "custom") | .port == 29002' "$CONFIG_FILE"
        grep -Fxq 'ufw:29002/tcp' "$_FW_RULES_FILE"
    ''', timeout=50)


def test_builtin_plugin_refresh_and_cleanup_share_file_ownership():
    result = run_bash_result(r'''
        source ./xray_2go.sh
        set -e
        st_init
        mkdir -p "$PLUGIN_DIR"
        printf '%s\n' '# unmanaged file' 'touch "$WORK_DIR/unmanaged-sourced"' > "$PLUGIN_DIR/argo.sh"
        cp "$PLUGIN_DIR/argo.sh" "$WORK_DIR/original"
        printf '%s\n' '# xray-2go plugin: socks (previous template)' > "$PLUGIN_DIR/socks.sh"
        plugin_refresh_runtime
        cmp "$WORK_DIR/original" "$PLUGIN_DIR/argo.sh" || exit 52
        [[ ! -e $WORK_DIR/unmanaged-sourced ]]
        [[ " ${_PLUGIN_REGISTRY[*]} " == *' argo '* ]]
        declare -F _plg_argo_inbound >/dev/null
        grep -Fq '_plg_socks_inbound()' "$PLUGIN_DIR/socks.sh"
        _uninstall_managed_files
        cmp "$WORK_DIR/original" "$PLUGIN_DIR/argo.sh"
        [[ ! -e $PLUGIN_DIR/socks.sh ]]
    ''')
    assert result.returncode == 0, result.stdout


def test_plugin_loader_rejects_invalid_first_load():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        [[ "$WORK_DIR" == "$X2G_TEST_ROOT/etc/xray2go" ]]
        mkdir -p "$PLUGIN_DIR"
        printf '%s\n' 'touch "$WORK_DIR/malformed-sourced"' 'invalid() {' > "$PLUGIN_DIR/malformed.sh"
        printf '%s\n' '_plg_partial_link() { :; }' > "$PLUGIN_DIR/partial.sh"
        plugin_load_all
        [[ ! -e "$WORK_DIR/malformed-sourced" ]]
        ! plugin_is_loaded malformed
        ! plugin_is_loaded partial
        ! declare -F _plg_partial_link >/dev/null
    ''')


def test_plugin_refresh_publishes_only_the_validated_implementation():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        [[ "$WORK_DIR" == "$X2G_TEST_ROOT/etc/xray2go" ]]
        mkdir -p "$PLUGIN_DIR"
        cat > "$PLUGIN_DIR/swap.sh" <<'PLUGIN'
cat > "$PLUGIN_DIR/swap.sh" <<'REPLACEMENT'
_plg_swap_link() { printf 'fixture://not-validated'; }
REPLACEMENT
_plg_swap_enabled() { return 0; }
_plg_swap_inbound() { printf '{"tag":"validated"}'; }
_plg_swap_ports() { printf '19001/tcp'; }
_plg_swap_helper() { printf 'fixture://validated'; }
_plg_swap_link() { _plg_swap_helper; }
PLUGIN
        plugin_load_all
        [[ $(plugin_call swap link) == fixture://validated ]]
        [[ $(plugin_call swap ports) == 19001/tcp ]]
        [[ $(plugin_call swap inbound) == '{"tag":"validated"}' ]]
        plugin_call swap enabled

        cat > "$PLUGIN_DIR/z_other.sh" <<'PLUGIN'
_plg_z_other_enabled() { return 0; }
_plg_z_other_link() { printf 'fixture://other'; }
_plg_z_other_ports() { :; }
_plg_z_other_inbound() { :; }
PLUGIN
        plugin_refresh_runtime
        [[ $(plugin_call swap link) == fixture://validated ]]
        [[ $(plugin_call z_other link) == fixture://other ]]
        printf '%s\n' '_plg_swap_link() { printf "fixture://partial"; }' 'return 42' > "$PLUGIN_DIR/swap.sh"
        plugin_refresh_runtime
        [[ $(plugin_call swap link) == fixture://validated ]]
        mv "$PLUGIN_DIR/swap.sh" "$WORK_DIR/swap.moved"
        plugin_refresh_runtime
        ! plugin_is_loaded swap
        ! declare -F _plg_swap_helper >/dev/null
        ! declare -F _plg_swap_link >/dev/null
        [[ $(plugin_call z_other link) == fixture://other ]]
    ''')


def test_plugin_refresh_runtime_is_the_single_bootstrap_entry():
    refresh_body = TEXT[TEXT.index('plugin_refresh_runtime()'):TEXT.index('\n}\n', TEXT.index('plugin_refresh_runtime()'))]
    assert_true('plugin_install_builtins' in refresh_body and 'plugin_load_all' in refresh_body, 'plugin refresh must own builtin write + registry rebuild')
    install_core_body = TEXT[TEXT.index('module_xray_install_core()'):TEXT.index('\n}\n', TEXT.index('module_xray_install_core()'))]
    main_body = TEXT[TEXT.index('main()'):TEXT.index('if [ "${BASH_SOURCE[0]}" = "$0" ]; then', TEXT.index('main()'))]
    assert_true('plugin_refresh_runtime' in install_core_body, 'install core should reuse plugin_refresh_runtime')
    assert_true('plugin_refresh_runtime' in main_body, 'main entry should reuse plugin_refresh_runtime')


def test_links_lookup_public_address_once_per_export():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        _PLUGIN_REGISTRY=(one two)
        plugin_filter_links() { cat; }
        plugin_call() { [[ $2 == enabled ]] && return 0; [[ $1 == fixed ]] && { echo fixed; return; }; platform_get_realip; }
        curl() {
            echo request >> "$HOME.calls"
            [[ $address ]] || return 1
            if [[ $* == *api.ipify.org ]]; then echo "$address"; else echo example; fi
        }
        for address in 192.0.2.9 192.0.2.10 ''; do
            : > "$HOME.calls"
            output=$(plugin_collect_links)
            [[ $(wc -l < "$HOME.calls") == 2 ]]
            [[ -z $address || $output == "$address"$'\n'"$address" ]]
        done
        _PLUGIN_REGISTRY=(fixed)
        plugin_collect_links
        [[ $(wc -l < "$HOME.calls") == 2 ]]
    ''')


def test_plugin_collectors_drive_firewall_config_and_node_output():
    fw_body = TEXT[TEXT.index('fw_desired_rules()'):TEXT.index('\n}\n', TEXT.index('fw_desired_rules()'))]
    cfg_body = TEXT[TEXT.index('config_build_inbounds()'):TEXT.index('\n}\n', TEXT.index('config_build_inbounds()'))]
    nodes_body = TEXT[TEXT.index('config_print_nodes()'):TEXT.index('\n}\n', TEXT.index('config_print_nodes()'))]
    snapshot_body = TEXT[TEXT.index('_plugin_snapshot_rebuild()'):TEXT.index('\n}\n', TEXT.index('_plugin_snapshot_rebuild()'))]
    assert_true('plugin_collect_ports_raw' in fw_body, 'firewall desired rules should use shared plugin port collector')
    assert_true('plugin_collect_inbounds' in cfg_body, 'config_build_inbounds should delegate to shared inbound collector')
    assert_true('plugin_collect_links' in nodes_body, 'node output should delegate to shared link collector')
    for token in ['_PLUGIN_SNAPSHOT_PORTS', '_PLUGIN_SNAPSHOT_INBOUNDS', '_plugin_port_rules', 'inbound']:
        assert_true(token in snapshot_body, f'plugin snapshot should collect runtime configuration once: {token}')
    assert ' link' not in snapshot_body


def test_commit_reuses_inbounds_and_ports_and_builds_links_on_demand():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        _PLUGIN_REGISTRY=(fixture)
        _plg_fixture_enabled() { return 0; }
        _plg_fixture_ports() { printf 'ports\n' >> "$WORK_DIR/calls"; st_get '.fixture.port'; }
        _plg_fixture_inbound() {
            printf 'inbound\n' >> "$WORK_DIR/calls"
            jq -cn --argjson port "$(st_get '.fixture.port')" '{port:$port, listen:"127.0.0.1", protocol:"socks"}'
        }
        _plg_fixture_link() { printf 'link\n' >> "$WORK_DIR/calls"; printf 'test://fixture\n'; }
        svc_exec() { return 1; }
        svc_is_enabled() { return 1; }
        svc_enabled_state() { printf disabled; }
        fw_reconcile() { fw_desired_rules > "$WORK_DIR/desired"; }
        apply_port() { st_set '.fixture.port = ($port | tonumber)' --arg port "$1" && _commit_inner; }
        for port in 28081 28082; do
            : > "$WORK_DIR/calls"
            _transaction_run fixture apply_port "$port"
            [[ $(jq -r '.inbounds[0].port' "$CONFIG_FILE") == "$port" ]]
            grep -qx "$port/tcp" "$WORK_DIR/desired"
            cmp -s <(printf 'inbound\nports\n') <(sort "$WORK_DIR/calls")
        done
        : > "$WORK_DIR/calls"
        [[ $(plugin_collect_links) == 'test://fixture' ]]
        [[ $(<"$WORK_DIR/calls") == link ]]
    ''')


def test_argo_env_final_token_validation_and_menu_install_state():
    env_body = TEXT[TEXT.index('_svc_write_argo_env()'):TEXT.index('svc_apply_xray()')]
    assert_true('val_argo_token' in env_body, "Argo env writer must revalidate final token before writing env")
    assert_true('Argo token 格式异常，拒绝写入 env' in TEXT, "Argo env writer should fail closed on invalid persisted token")
    assert_true('check_xray_install()' in TEXT and '_MENU_STATE' in TEXT, "menu should track installed state separately from running state")
    assert_true('已安装 · 未运行' in TEXT, "install menu should not treat stopped service as uninstalled")
    assert_true('自动修正' not in TEXT and '不会自动更换' in TEXT, "port conflict prompts must match current fail/manual behavior")


def test_install_service_and_firewall_fail_closed_status():
    install_body = TEXT[TEXT.index('module_xray_install_core()'):TEXT.index('module_xray_uninstall()')]
    helper_body = TEXT[TEXT.index('svc_enable_start_verify()'):TEXT.index('# ==============================================================================', TEXT.index('svc_enable_start_verify()'))]
    assert_true('fw_reconcile || return 1' in install_body, "install must fail when firewall reconciliation fails")
    assert_true('svc_enable_start_verify "${_SVC_XRAY}" 8 required' in install_body, "xray install start path should use shared verified start helper")
    assert_true('svc_enable_start_verify "${_SVC_TUNNEL}" 6 required' in install_body, "Argo install must require verified Tunnel startup")
    assert_true('svc_exec_mut enable "${_svc}"' in helper_body and 'svc_exec_mut start  "${_svc}"' in helper_body, "service helper must centralize enable/start")
    assert_true('svc_verify_health "${_svc}" "${_max}"' in helper_body, "service helper must verify health when max wait > 0")
    assert_true('log_ok "${_svc} 已启动"' in helper_body, "service helper success message missing")
    assert_true('log_warn "${_svc} 启动失败' in helper_body, "optional service start failure warning missing")


def test_openrc_first_deploy_stops_services_before_removing_init_files():
    for stop_fails in ('no', 'yes'):
        cp = run_bash_result(f'stop_fails={stop_fails}\n' + r'''
            source ./xray_2go.sh
            _G_INIT_SYS=openrc; _xray_listeners_ready() { return 0; }
            st_init || exit 2
            st_set '.argo.enabled=false | .reality.enabled=false' || exit 3
            clear() { :; }
            sleep() { :; }
            platform_preflight() { :; }
            plugin_refresh_runtime() { :; }
            install_plan_validate() { :; }
            _install_detect_existing_xray() { return 1; }
            _install_check_port_conflicts() { :; }
            download_xray() { :; }
            platform_fix_time_sync() { :; }
            fw_reconcile() { :; }
            config_apply() { printf 'config\n' > "$CONFIG_FILE"; }
            rc-service() {
                [ -f "$_SVC_OPENRC_DIR/$1" ] || return 1
                case "$2" in
                    status) [ -e "$WORK_DIR/$1.running" ] || return 3 ;;
                    start) touch "$WORK_DIR/$1.running" ;;
                    stop) [ "$stop_fails" = no ] && rm -f "$WORK_DIR/$1.running" ;;
                    *) return 99 ;;
                esac
            }
            rc-update() {
                case "$*" in
                    'add xray2go default') touch "$WORK_DIR/enabled.fixture" ;;
                    'del xray2go default') rm -f "$WORK_DIR/enabled.fixture" ;;
                    'show default') if [ -e "$WORK_DIR/enabled.fixture" ]; then printf 'xray2go | default\n'; fi ;;
                    *) return 99 ;;
                esac
            }
            st_persist() { printf 'PERSIST_FAILED\n'; return 1; }
            if install_execute_current_plan; then exit 4; fi
            if [ "$stop_fails" = no ]; then
                [[ ! -e $WORK_DIR/xray2go.running && ! -e $CONFIG_FILE && ! -e $_SVC_OPENRC_DIR/xray2go ]] || exit 5
            else
                [[ -e $WORK_DIR/xray2go.running && -e $CONFIG_FILE && -e $_SVC_OPENRC_DIR/xray2go ]] || exit 6
                compgen -G "$WORK_DIR/.txn_*" >/dev/null
            fi
        ''')
        assert cp.returncode == 0 and 'PERSIST_FAILED' in cp.stdout, (stop_fails, cp.returncode, cp.stdout)


def test_openrc_first_deploy_rollback_attempts_services_and_firewall_independently():
    failures = []
    for mode in ('disable-fails', 'stop-fails', 'missing-unstarted', 'missing-started'):
        cp = run_bash_result(f'mode={mode}\n' + r'''
            source ./xray_2go.sh
            _G_INIT_SYS=openrc; _xray_listeners_ready() { return 0; }
            st_init && st_set '.argo.enabled = true | .reality.enabled = false' || exit 2
            events="$WORK_DIR/rollback.events"
            tunnel_init="$_SVC_OPENRC_DIR/$_SVC_TUNNEL"
            clear() { :; }
            sleep() { :; }
            platform_preflight() { :; }
            plugin_refresh_runtime() { :; }
            install_plan_validate() { :; }
            _install_detect_existing_xray() { return 1; }
            _install_check_port_conflicts() { :; }
            download_xray() { :; }
            download_cloudflared() { :; }
            _argo_prepare_fixed_tunnel_from_state() { :; }
            platform_fix_time_sync() { :; }
            config_apply() { printf 'deployed-config\n' > "$CONFIG_FILE"; }
            fw_reconcile() {
                touch "$WORK_DIR/fw.active" || return 1
                printf '12345/tcp\n' > "$_FW_PORTS_FILE" || return 1
                _FW_SEQUENCE=1
            }
            _fw_undo_step() {
                [[ $1 == "$_TXN_DIR/firewall.1" ]] || return 1
                printf 'firewall\n' >> "$events"
                rm "$WORK_DIR/fw.active"
            }
            rc-service() {
                [[ -f $_SVC_OPENRC_DIR/$1 ]] || return 1
                case "$2" in
                    status) [[ -e $WORK_DIR/$1.running ]] || return 3 ;;
                    start) touch "$WORK_DIR/$1.running" ;;
                    stop)
                        printf 'stop %s\n' "$1" >> "$events"
                        [[ $mode != stop-fails || $1 != "$_SVC_TUNNEL" ]] || return 1
                        rm -f "$WORK_DIR/$1.running" ;;
                    *) return 99 ;;
                esac
            }
            rc-update() {
                case "$1" in
                    add)
                        touch "$WORK_DIR/$2.enabled" || return 1
                        if [[ $mode == missing-unstarted && $2 == "$_SVC_TUNNEL" ]]; then
                            rm "$tunnel_init"
                            return 1
                        fi ;;
                    del)
                        printf 'disable %s\n' "$2" >> "$events"
                        [[ $mode != disable-fails || $2 != "$_SVC_TUNNEL" ]] || return 1
                        rm "$WORK_DIR/$2.enabled" ;;
                    show)
                        local service
                        for service in "$_SVC_XRAY" "$_SVC_TUNNEL"; do
                            if [[ -e $WORK_DIR/$service.enabled ]]; then printf '%s | default\n' "$service"; fi
                        done ;;
                    *) return 99 ;;
                esac
            }
            st_persist() {
                printf 'persist\n' >> "$events"
                if [[ $mode == missing-started ]]; then rm "$tunnel_init"; fi
                return 1
            }
            if install_execute_current_plan; then exit 3; fi
            if [[ -f $events ]]; then cat "$events"; fi
            [[ ! -e $WORK_DIR/fw.active && ! -e $_FW_PORTS_FILE ]] || exit 4
            [[ ! -e $WORK_DIR/$_SVC_XRAY.running && ! -e $WORK_DIR/$_SVC_XRAY.enabled ]] || exit 5
            case "$mode" in
                disable-fails)
                    [[ -e $WORK_DIR/$_SVC_TUNNEL.enabled && ! -e $WORK_DIR/$_SVC_TUNNEL.running && -x $tunnel_init ]] || exit 6 ;;
                stop-fails)
                    [[ ! -e $WORK_DIR/$_SVC_TUNNEL.enabled && -e $WORK_DIR/$_SVC_TUNNEL.running && -x $tunnel_init ]] || exit 7 ;;
                missing-started)
                    [[ ! -e $WORK_DIR/$_SVC_TUNNEL.enabled && -e $WORK_DIR/$_SVC_TUNNEL.running && ! -e $tunnel_init ]] || exit 8 ;;
                missing-unstarted)
                    [[ ! -e $WORK_DIR/$_SVC_TUNNEL.enabled && ! -e $WORK_DIR/$_SVC_TUNNEL.running &&
                       ! -e $CONFIG_FILE && ! -e $_SVC_OPENRC_DIR/$_SVC_XRAY && ! -e $tunnel_init ]] || exit 9
                    if compgen -G "$WORK_DIR/.txn_*" >/dev/null; then exit 10; fi
                    exit 0 ;;
            esac
            [[ -x $_SVC_OPENRC_DIR/$_SVC_XRAY && -s $CONFIG_FILE ]] || exit 11
            compgen -G "$WORK_DIR/.txn_*/manifest" >/dev/null || exit 12
        ''')
        events = [line for line in cp.stdout.splitlines() if line.startswith(('persist', 'stop ', 'disable ', 'firewall'))]
        expected = [] if mode == 'missing-unstarted' else ['persist']
        if mode in ('disable-fails', 'stop-fails'):
            expected.append('stop tunnel2go')
        expected.extend(['disable tunnel2go', 'stop xray2go', 'disable xray2go', 'firewall'])
        if cp.returncode != 0 or events != expected:
            failures.append((mode, cp.returncode, events, cp.stdout))
    assert not failures, failures


def test_openrc_runtime_argo_stops_before_removing_new_init_script():
    for mode in ('persist', 'stop-fails', 'still-running', 'signal', 'already-active', 'restart'):
        with XraySandbox() as sandbox:
            cp = subprocess.run(
                ['bash', '--noprofile', '--norc', '-c', r'''
                    source ./xray_2go.sh
                    _G_INIT_SYS=openrc
                    st_init && st_set '.argo.enabled = false' && st_persist || exit 2
                    mkdir -p "$_SVC_OPENRC_DIR" || exit 3
                    printf '#!/bin/sh\n' > "$ARGO_BIN"
                    chmod +x "$ARGO_BIN" || exit 4
                    printf 'old-config' > "$CONFIG_FILE"
                    init_script="$_SVC_OPENRC_DIR/$_SVC_TUNNEL"
                    running="$WORK_DIR/tunnel.running"
                    enabled="$WORK_DIR/tunnel.enabled"
                    events="$WORK_DIR/events"
                    if [[ $mode == already-active ]]; then
                        printf 'old-init' > "$init_script"
                        touch "$running" "$enabled"
                    fi
                    rc-service() {
                        [[ -f $_SVC_OPENRC_DIR/$1 ]] || return 1
                        [[ $1 == "$_SVC_TUNNEL" ]] || return 99
                        case "$2" in
                            status) [[ -e $running ]] || return 3 ;;
                            start|restart)
                                printf '%s\n' "$2" >> "$events"
                                touch "$running"
                                if [[ $mode == signal ]]; then kill -TERM "$$"; fi ;;
                            stop)
                                printf 'stop-with-init\n' >> "$events"
                                case "$mode" in
                                    stop-fails) return 1 ;;
                                    still-running) return 0 ;;
                                    *) rm "$running" ;;
                                esac ;;
                            *) return 99 ;;
                        esac
                    }
                    rc-update() {
                        case "$*" in
                            "add $_SVC_TUNNEL default") touch "$enabled" ;;
                            "del $_SVC_TUNNEL default") rm "$enabled" ;;
                            'show default') if [[ -e $enabled ]]; then printf '%s | default\n' "$_SVC_TUNNEL"; fi ;;
                            *) return 99 ;;
                        esac
                    }
                    sleep() { :; }
                    config_apply() { printf 'new-config' > "$CONFIG_FILE"; }
                    fw_reconcile() { printf 'firewall\n' >> "$events"; return 1; }
                    st_persist() { printf 'persist\n' >> "$events"; return 1; }
                    restart_tunnel() {
                        config_apply && svc_apply_tunnel && _argo_activate_tunnel restart && _commit_state_and_firewall
                    }
                    if [[ $mode == restart ]]; then
                        _transaction_run 'restart tunnel' restart_tunnel
                    else
                        module_argo_enable
                    fi
                '''],
                cwd=ROOT,
                env={**sandbox.environment(), 'mode': mode},
                text=True, capture_output=True, timeout=20, check=False,
            )
            work = sandbox.root / 'etc/xray2go'
            init_script = sandbox.root / 'etc/init.d/tunnel2go'
            running = work / 'tunnel.running'
            events = (work / 'events').read_text().splitlines()
            snapshots = list(work.glob('.txn_*'))
            diagnostic = (mode, events, cp.stdout, cp.stderr)
            assert cp.returncode == (130 if mode == 'signal' else 1), diagnostic
            expected = ['restart' if mode == 'restart' else 'start']
            if mode != 'signal':
                expected.append('persist')
            if mode != 'already-active':
                expected.append('stop-with-init')
            assert events == expected, diagnostic
            if mode in ('stop-fails', 'still-running'):
                assert init_script.is_file() and running.is_file() and len(snapshots) == 1, diagnostic
                assert (work / 'config.json').read_text() == 'new-config', diagnostic
                assert '停止状态无法确认' in cp.stderr, diagnostic
            else:
                assert not snapshots and (work / 'config.json').read_text() == 'old-config', diagnostic
                if mode == 'already-active':
                    assert init_script.read_text() == 'old-init' and running.is_file(), diagnostic
                    assert (work / 'tunnel.enabled').is_file(), diagnostic
                else:
                    assert not init_script.exists() and not running.exists(), diagnostic
                    assert not (work / 'tunnel.enabled').exists(), diagnostic


def test_argo_install_tunnel_failure_rolls_back_before_state_commit():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        st_set '.argo.enabled = true' >/dev/null
        clear() { :; }
        platform_preflight() { :; }
        plugin_refresh_runtime() { :; }
        _install_detect_existing_xray() { return 1; }
        _install_check_port_conflicts() { :; }
        download_xray() { :; }
        download_cloudflared() { :; }
        _argo_prepare_fixed_tunnel_from_state() { :; }
        config_apply() { printf fixture > "$CONFIG_FILE"; }
        svc_apply_xray() { :; }
        svc_apply_tunnel() { :; }
        svc_reload_daemon() { :; }
        is_openrc() { return 1; }
        platform_fix_time_sync() { :; }
        fw_desired_rules() { printf '8080/tcp\\n'; }
        _fw_select_backend() { printf ufw; }
        svc_exec() { return 1; }
        svc_is_enabled() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_exec_mut() { :; }
        ufw() {
            case "$*" in
                status)
                    printf 'Status: active\\n'
                    [[ ! -e $WORK_DIR/live ]] || printf '8080/tcp ALLOW Anywhere\\n' ;;
                'allow 8080/tcp') touch "$WORK_DIR/live" ;;
                '--force delete allow 8080/tcp') rm "$WORK_DIR/live" ;;
                *) return 1 ;;
            esac
        }
        svc_enable_start_verify() {
            [[ -e $WORK_DIR/live && -f $_FW_RULES_FILE ]] || return 1
            printf 'svc-call=%s max=%s mode=%s\\n' "$1" "$2" "$3"
            [ "$1" = "${_SVC_TUNNEL}" ] && return 1
            return 0
        }
        st_persist() { printf 'state-persist-called\\n'; return 0; }
        _transaction_run "fixture deployment" module_xray_install_core
        rc=$?
        [[ ! -e $CONFIG_FILE && ! -e $WORK_DIR/live && ! -e $_FW_RULES_FILE ]] || exit 1
        printf 'install-rc=%s enabled=%s\\n' "$rc" "$(st_get '.argo.enabled')"
        exit 0
    """)
    assert_true(cp.returncode == 0, f"Argo install failure probe process failed: {cp.stdout}")
    assert_true("svc-call=tunnel2go max=6 mode=required" in cp.stdout, f"Argo install must use required Tunnel health verification: {cp.stdout}")
    assert_true("install-rc=1" in cp.stdout and "state-persist-called" not in cp.stdout, f"Tunnel failure must fail before state persistence: {cp.stdout}")


def test_argo_restart_health_failure_restores_service_lifecycle():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.argo.enabled = true' >/dev/null
st_persist >/dev/null 2>&1
_SERVICE_ACTIVE=1
is_systemd() { return 0; }; _svc_systemd_inactive_state() { return 1; }
boot="$_SVC_SYSTEMD_DIR/multi-user.target.wants/$_SVC_TUNNEL.service"
mkdir -p "${boot%/*}"
_svc_tpl_tunnel_systemd credentials > "$_SVC_SYSTEMD_DIR/$_SVC_TUNNEL.service"
ln -s "../$_SVC_TUNNEL.service" "$boot"
systemctl() { :; }
_fw_restore_managed_snapshot() { :; }
svc_exec() { [[ $1 == status && $2 == "$_SVC_TUNNEL" && $_SERVICE_ACTIVE == 1 ]] || return 3; }
svc_enabled_state() {
    if [[ $1 == "$_SVC_TUNNEL" && -L $boot ]]; then printf enabled; else printf disabled; fi
}
svc_exec_mut() {
    [[ $2 == "$_SVC_TUNNEL" ]] || return 1
    case "$1" in
        restart) : > "$WORK_DIR/restart-attempted"; _SERVICE_ACTIVE=0; return 0 ;;
        start) _SERVICE_ACTIVE=1; return 0 ;;
        stop) _SERVICE_ACTIVE=0; return 0 ;;
    esac
    return 1
}
svc_verify_health() { printf 'argo-health-called\\n'; return 1; }
module_argo_restart >/dev/null 2>&1
_rc=$?
[[ -f $WORK_DIR/restart-attempted && -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]] || exit 91
printf 'rc=%s active=%s enabled=%s\\n' "${_rc}" "${_SERVICE_ACTIVE}" "$(svc_enabled_state "$_SVC_TUNNEL")"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"Argo restart rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 active=1 enabled=enabled" in cp.stdout,
        f"Argo restart health failure must restore service lifecycle state: {cp.stdout}",
    )


def test_edge_cforigin_fixed_ports_reject_obsolete_edit_without_mutation():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.cforigin.edge_port=8443 | .cforigin.enabled=true | .cforigin.protocol="ws"'
        before=$_G_STATE
        prompt() { touch "$X2G_TEST_ROOT/prompted"; return 1; }
        _transaction_run() { touch "$X2G_TEST_ROOT/transaction"; return 1; }
        if module_dispatch cforigin update_edge_port; then exit 1; fi
        [[ ! -e $X2G_TEST_ROOT/prompted && ! -e $X2G_TEST_ROOT/transaction ]]
        [[ $_G_STATE == "$before" ]]
        _edge_resolve_service_plan cforigin <<< "$_G_STATE" |
            jq -e '[.edge.profiles[].port] == [443,80]' >/dev/null
    """)


def test_single_file_module_registry_drives_main_status():
    assert_true('_MODULE_IDS="argo ff reality vltcp vlquic cforigin socks http ss2022"' in TEXT, "single-file module registry must list all modules")
    for name in ['_MODULE_LABELS', '_MODULE_MENU_FN', '_MODULE_RESTART_TARGET', '_MODULE_ENABLE_FN', '_MODULE_DISABLE_FN', '_MODULE_UNINSTALL_FN', '_MODULE_UPDATE_PORT_FN', '_MODULE_UPDATE_LISTEN_FN']:
        assert_true(name in TEXT, f"module metadata missing: {name}")
    assert_true('module_summary()' in TEXT and 'module_label()' in TEXT and 'module_registry_has()' in TEXT, "module metadata helpers missing")
    assert_true('module_dispatch()' in TEXT, "module dispatcher missing")


def test_single_file_module_dispatch_actions():
    dispatch_body = _function_body("module_dispatch")
    for token in ['_action=', 'xray:install)', 'xray:uninstall)', 'nodes:show)', 'config:update_uuid)', 'config:update_shortcut)', 'module_registry_dispatch_common', 'module_registry_has']:
        assert_true(token in dispatch_body, f"module_dispatch action route missing: {token}")
    for fn in ['module_xray_install()', 'module_xray_uninstall()', 'module_nodes_show()', 'module_config_update_uuid()', 'module_config_update_shortcut()', 'module_xray_restart()', 'module_argo_restart()', 'module_show_nodes()']:
        assert_true(fn in TEXT, f"module action helper missing: {fn}")
    for marker in ['# core/global actions', '# Common module actions are dispatched from the registry above.', '# field/config update actions', '# key/toggle actions', '# complex/specialized actions']:
        assert_true(marker in dispatch_body, f"module_dispatch should be grouped for readability: {marker}")
    assert_true('module_dispatch xray restart' in TEXT and 'module_dispatch argo restart' in TEXT, "module menus should route representative actions through shared dispatch")


def test_single_file_module_enable_disable_actions():
    assert_true('_MODULE_ENABLE_FN' in TEXT and '_MODULE_DISABLE_FN' in TEXT, "registry lifecycle maps are missing")
    for fn in ['module_ff_enable()', 'module_ff_disable()', 'module_reality_enable()', 'module_vltcp_enable()', 'module_cforigin_enable()', 'module_cforigin_disable()', 'module_socks_enable()', 'module_socks_disable()', 'module_http_enable()', 'module_http_disable()']:
        assert_true(fn in TEXT, f"module enable/disable helper missing: {fn}")
    assert '.enabled |= not' in _function_body('_workpage_edit')
    assert '_module_disable_commit_inner' in _function_body('_workpage_apply')


def test_single_file_module_uninstall_update_actions():
    for name in ['_MODULE_UNINSTALL_FN', '_MODULE_UPDATE_PORT_FN']:
        assert_true(name in TEXT, f"registry action map missing: {name}")
    for fn in ['module_ff_uninstall()', 'module_reality_uninstall()', 'module_vltcp_uninstall()', 'module_reality_update_port()', 'module_vltcp_update_port()', 'module_vlquic_update_port()', 'module_cforigin_uninstall()', 'module_cforigin_update_port()', 'module_socks_uninstall()', 'module_http_uninstall()', 'module_http_update_port()', 'module_http_update_listen()']:
        assert_true(fn in TEXT, f"module uninstall/update helper missing: {fn}")
    body = _function_body('_workpage')
    assert body.index('_menu_confirm_uninstall') < body.index('module_dispatch "$_id" uninstall')


def test_single_file_module_config_update_actions():
    assert_true('_MODULE_UPDATE_LISTEN_FN' in TEXT and 'update_listen)' in TEXT, "listen updates must be registry-owned")
    dispatch_body = _function_body("module_dispatch")
    for token in ['reality:update_transport)', 'cforigin:update_protocol)', 'cforigin:update_path)', 'http:update_auth)', 'http:update_user)', 'http:update_pass)']:
        assert_true(token in dispatch_body, f"module_dispatch config update route missing: {token}")
    for fn in ['module_reality_update_transport()', 'module_vltcp_update_listen()', 'module_vlquic_update_listen()', 'module_cforigin_update_protocol()', 'module_cforigin_update_path()', 'module_cforigin_update_listen()', 'module_http_update_auth()', 'module_http_update_user()', 'module_http_update_pass()']:
        assert_true(fn in TEXT, f"module config update helper missing: {fn}")
    assert_true('_workpage_edit' in TEXT and 'install_plan_cforigin_update_listen' in TEXT, "menu should route config updates through shared dispatch helper")


def test_single_file_module_argo_freeflow_actions():
    assert_true('_MODULE_ENABLE_FN' in TEXT and '_MODULE_UPDATE_PORT_FN' in TEXT, "Argo/FreeFlow common actions must be registry-owned")
    dispatch_body = _function_body("module_dispatch")
    for token in ['argo:update_protocol)', 'argo:update_domain)', 'argo:update_auth)', 'ff:update_mode)', 'ff:update_host_or_path)']:
        assert_true(token in dispatch_body, f"module_dispatch Argo/FreeFlow route missing: {token}")
    for fn in ['module_argo_enable()', 'module_argo_disable()', 'module_argo_uninstall()', 'module_argo_update_protocol()', 'module_argo_update_port()', 'module_argo_update_domain()', 'module_argo_update_auth()', 'module_ff_update_mode()', 'module_ff_update_path()', 'module_ff_update_port()']:
        assert_true(fn in TEXT, f"Argo/FreeFlow action helper missing: {fn}")
    assert_true('_workpage_edit' in TEXT and 'install_plan_ff_update_port' in TEXT, "unified workbench should route Argo/FreeFlow actions through shared dispatch helper")


def test_single_file_module_final_complex_actions():
    dispatch_body = _function_body("module_dispatch")
    for token in ['reality:update_sni)', 'reality:regenerate_keys)', 'vlquic:update_cert)', 'cforigin:update_cert)', 'cforigin:toggle_edge_h3)', 'cforigin:update_domain)', 'socks:update_user)', 'socks:update_pass)', 'http:update_user)', 'http:update_pass)']:
        assert_true(token in dispatch_body, f"module_dispatch final complex route missing: {token}")
    for fn in ['module_reality_update_sni()', 'module_reality_regenerate_keys()', 'module_vlquic_enable()', 'module_vlquic_disable()', 'module_vlquic_update_cert()', 'module_cforigin_update_cert()', 'module_cforigin_toggle_edge_h3()', 'module_cforigin_update_domain()', 'module_socks_update_user()', 'module_socks_update_pass()', 'module_http_update_user()', 'module_http_update_pass()']:
        assert_true(fn in TEXT, f"final complex action helper missing: {fn}")
    assert_true('_workpage_edit' in TEXT and 'install_plan_vlquic_update_cert' in TEXT, "unified workbench should route final complex actions through shared helpers")

def test_single_file_manage_shells_are_dispatch_only():
    assert_true(TEXT.count('unified_menu_') >= 7, "closed-loop refactor should consolidate menus into unified workbenches")
    for legacy in ['manage_argo()', 'manage_freeflow()', 'manage_reality()', 'manage_vltcp()', 'manage_vlquic()', 'manage_cforigin()', 'manage_socks()', 'install_plan_manage_argo()', 'install_plan_manage_freeflow()', 'install_plan_manage_reality()', 'install_plan_manage_vltcp()', 'install_plan_manage_vlquic()', 'install_plan_manage_cforigin()', 'install_plan_manage_socks()']:
        assert_true(legacy not in TEXT, f"legacy wrapper should be removed after shrink phase: {legacy}")
    for legacy_ask in ['ask_argo_mode()', 'ask_argo_protocol()', 'ask_freeflow_mode()', 'ask_reality_mode()', 'ask_vltcp_mode()', 'ask_socks_mode()', 'ask_cforigin_mode()', 'ask_vlquic_mode()', 'ask_xpad_mode()']:
        assert_true(legacy_ask not in TEXT, f"legacy ask helper should be removed after shrink phase: {legacy_ask}")


def test_single_file_menu_render_helpers():
    assert_true('_menu_print_action()' in TEXT and '_menu_print_back()' in TEXT, "menu render should use shared action/back helpers")
    for body_name in ['unified_menu_argo()', 'unified_menu_freeflow()', 'unified_menu_reality()', 'unified_menu_vltcp()', 'unified_menu_vlquic()', 'unified_menu_cforigin()', 'unified_menu_socks()', 'unified_menu_http()']:
        body = TEXT[TEXT.index(body_name):TEXT.index('\n}\n', TEXT.index(body_name))]
        assert '_workpage ' in body
    render = _function_body('_workpage_rows')
    assert '回车保存并应用' in render and '回车加入计划' in render and '0 返回' in render


def test_single_file_module_transaction_helpers():
    helper_area = TEXT[TEXT.index('_module_disable_commit()'):TEXT.index('# ==============================================================================', TEXT.index('_module_disable_commit()'))]
    assert_true('_module_enable_commit()' in helper_area and '_module_save_fields_inner()' in helper_area, "module transaction helpers missing")
    assert_true('_module_update_state_transaction()' in TEXT and '_module_update_listen_transaction()' in TEXT, "state update transaction helpers missing")
    for body_name in ['unified_menu_freeflow()', 'unified_menu_reality()', 'unified_menu_vltcp()', 'unified_menu_cforigin()']:
        body = TEXT[TEXT.index(body_name):TEXT.index('\n}\n', TEXT.index(body_name))]
        assert '_workpage ' in body
    assert '_transaction_run' in _function_body('_workpage')
    save_body = TEXT[TEXT.index('_module_save_fields_inner()'):TEXT.index('\n}\n', TEXT.index('_module_save_fields_inner()'))]
    assert_true('_commit_inner' in save_body and 'st_persist' in save_body, "field saves should commit enabled modules and only persist disabled modules")
    assert_true('_module_save_fields()' in TEXT, "field updates should share a transaction")
    for proto in ['socks', 'http', 'vltcp', 'vlquic']:
        assert_true(f'module_update_listen_action {proto}' in TEXT, f'{proto} listen wrapper/dispatcher should delegate to canonical action')
    canonical_body = TEXT[TEXT.index('module_update_listen_action()'):TEXT.index('\n}\n', TEXT.index('module_update_listen_action()'))]
    assert_true('_module_update_listen_transaction' in canonical_body, "canonical listen action must use the transactional helper")
    for fn in ['module_reality_update_transport()', 'module_cforigin_update_protocol()', 'module_cforigin_update_path()', 'module_socks_update_user()', 'module_socks_update_pass()', 'module_http_update_user()', 'module_http_update_pass()', '_module_cforigin_save_domain()']:
        body = TEXT[TEXT.index(fn):TEXT.index('\n}\n', TEXT.index(fn))]
        assert_true('_module_save_fields' in body, f"{fn} should use the shared field transaction")

def test_port_probe_drains_large_ss_and_netstat_outputs():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        large_table() {
            awk 'BEGIN {print "LISTEN 0 128 [::]:443 *:*";
                for (i=0; i<100000; i++) print "LISTEN 0 128 *:1443 *:*"}'
        }
        ss() { [[ $1 == -tlnH || $1 == -ulnH ]] && large_table; }
        netstat() { [[ $1 == -tlnp || $1 == -ulnp ]] && large_table; }
        command() {
            if [[ $1 == -v && $2 == ss && $tool == netstat ]]; then return 1; fi
            builtin command "$@"
        }
        for tool in ss netstat; do
            for probe in port_mgr_in_use port_mgr_in_use_udp; do
                "$probe" 443
                if "$probe" 44; then exit 11; else [[ $? == 1 ]]; fi
            done
        done
    ''')

def test_port_probe_falls_back_on_query_failure_and_isolates_proc():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        ss() { printf 'LISTEN 0 128 *:1443 *:*\n'; return 1; }
        netstat() { printf 'tcp 0 0 :::443 :::*\n'; return "$net_rc"; }
        net_rc=0
        for probe in port_mgr_in_use port_mgr_in_use_udp; do
            "$probe" 443
            if "$probe" 1443; then exit 12; else [[ $? == 1 ]]; fi
        done
        net_rc=1
        root=$X2G_TEST_ROOT/proc/net
        mkdir -p "$root"
        for probe in port_mgr_in_use port_mgr_in_use_udp; do
            if "$probe" 443; then exit 13; else [[ $? == 2 ]]; fi
        done
        for table in tcp tcp6 udp udp6; do printf 'sl local_address\n' > "$root/$table"; done
        printf '0: 00000000:01BB 00000000:0000 0A\n' >> "$root/tcp"
        printf '0: 00000000000000000000000000000000:01BC 00000000:0000 07\n' >> "$root/udp6"
        port_mgr_in_use 443
        port_mgr_in_use_udp 444
        if port_mgr_in_use 444; then exit 14; else [[ $? == 1 ]]; fi
        if port_mgr_in_use_udp 443; then exit 15; else [[ $? == 1 ]]; fi
    ''')

def test_port_probe_both_preserves_unknown_unless_either_busy():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        port_mgr_in_use() { return "$tcp"; }
        port_mgr_in_use_udp() { return "$udp"; }
        for tcp in 0 1 2; do
            for udp in 0 1 2; do
                rc=0
                port_mgr_in_use_both 443 || rc=$?
                case $tcp:$udp in
                    0:*|*:0) [[ $rc == 0 ]] ;;
                    1:1) [[ $rc == 1 ]] ;;
                    *) [[ $rc == 2 ]] ;;
                esac
            done
        done
    ''')

def test_port_probe_unknown_blocks_random_default_and_menu_selection():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        port_mgr_in_use() { return 2; }
        port_mgr_in_use_udp() { return 2; }
        shuf() { printf 24443; }
        prompt() { IFS= read -r "$2"; }
        if result=$(reality_pick_default_tcp_port); then exit 21; fi
        [[ -z $result ]]
        for proto in tcp udp both; do
            if result=$(port_mgr_random_proto "$proto"); then exit 22; fi
            [[ -z $result ]]
            for mode in warn confirm; do
                if _menu_select_port "$proto" selected '' '' "$mode" <<< $'24443\ny'; then exit 23; fi
                [[ ! -v selected ]]
            done
        done
    ''')

def test_port_probe_unknown_blocks_http01_install_and_changed_split():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        port_mgr_in_use() { return 2; }
        port_mgr_in_use_udp() { return 2; }
        acme_install() { exit 31; }
        if acme_issue_http01 test.example.com user@example.com; then exit 32; fi
        if acme_issue_http01_to_state cforigin test.example.com user@example.com; then exit 33; fi
        fw_desired_rules() { printf '24443/%s\n' "$proto"; }
        for proto in udp tcp; do
            if _install_check_port_conflicts preview; then exit 34; fi
            if _install_check_port_conflicts; then exit 35; fi
        done
        port_of() { printf 443; }
        if _argo_xhttp_check_split_port 24443 24442; then exit 36; fi
        _argo_xhttp_check_split_port 24443 24443
    ''')

def test_protocol_links_and_udp_port_input_consistency():
    vltcp = TEXT[TEXT.index('_plg_vltcp_link()'):TEXT.index('PLUGIN_EOF', TEXT.index('_plg_vltcp_link()'))]
    assert_true('encryption=none' in vltcp, "VLESS-TCP link must include encryption=none")
    assert_true('_menu_update_port()' in TEXT, "menu port updates should use shared helper")
    assert_true('port_mgr_random_proto()' in TEXT, "random port selection should be protocol-aware")
    assert_true('_port_input=$(port_mgr_random_proto "${_proto}")' in TEXT, "empty port input should use protocol-aware random selection")
    out = run_bash("""
        source ./xray_2go.sh
        _seq=$(mktemp)
        printf '0' > "${_seq}"
        shuf() { local n; n=$(cat "${_seq}"); n=$((n + 1)); printf '%s' "${n}" > "${_seq}"; [ "${n}" -eq 1 ] && printf '443\\n' || printf '444\\n'; }
        port_mgr_in_use() { return 1; }
        port_mgr_in_use_udp() { [ "$1" = 443 ]; }
        printf 'tcp=%s udp=%s' "$(port_mgr_random_proto tcp)" "$(port_mgr_random_proto udp)"
        rm -f "${_seq}"
    """)
    assert_true(out.strip() == 'tcp=443 udp=444', "random port selection must check TCP/UDP independently")
    assert_true('module_update_port_action vlquic udp udp' in TEXT, "VLQUIC management port input must preserve UDP conflict checks")


def test_state_schema_and_plugin_permission_hardening():
    out = run_bash(r'''
        set -e
        source ./xray_2go.sh
        _G_STATE='{"argo":{"port":"bad"}}'
        _st_normalize_schema && jq -e '.ports == {"argo":18888,"ff":80,"reality":443,"vltcp":1234,"vlquic":443,"cforigin":28888,"socks":1080,"http":1081,"ss2022":8388}' <<< "$_G_STATE"
        _G_STATE='{"ports":{"ff":8080}}'
        _st_normalize_schema && [[ $(port_of ff) == 8080 ]]
        mkdir -p "$PLUGIN_DIR"
        printf 'touch "$X2G_TEST_ROOT/sourced"\n' > "$PLUGIN_DIR/probe.sh"
        chmod 777 "$PLUGIN_DIR"
        if plugin_load_all; then exit 1; fi
        chmod 700 "$PLUGIN_DIR"
        chmod 777 "$WORK_DIR"
        if plugin_refresh_runtime; then exit 2; fi
        [[ ! -e $X2G_TEST_ROOT/sourced ]]
    ''')
    assert_true('legacy 端口字段非法' in out, "legacy port migration must validate bad values explicitly")


def test_freeflow_default_port_covers_ws_and_xhttp():
    out = run_bash(r'''
        set -e
        source ./xray_2go.sh
        st_init
        plugin_refresh_runtime
        [[ $(port_of ff) == 80 ]]
        platform_get_realip() { echo 192.0.2.1; }
        jq -e '.ff | has("host") | not' <<< "$_G_STATE" >/dev/null
        st_set '.ff.enabled=true'
        for proto in ws xhttp; do
            st_set '.ff.protocol=$p | .ff.path="/freeflow"' --arg p "$proto"
            inbound=$(_plg_ff_inbound)
            [[ $(jq -r '.port' <<< "$inbound") == 80 ]]
            _workpage_rows ff runtime | jq -e 'any(.[]; .[4]=="3" and .[2]=="路径" and .[3]=="/freeflow")' >/dev/null
            link=$(_plg_ff_link)
            [[ $link == *"type=$proto"* && $link == *":80?"* ]]
            jq -e --arg p "$proto" '.streamSettings.network == $p and .streamSettings.security == null' <<< "$inbound" >/dev/null
            printf '%s=80\n' "$proto"
        done
        _G_STATE='{"ports":{"ff":8080},"ff":{"enabled":true,"protocol":"ws","path":"/freeflow"}}'
        _st_normalize_schema
        [[ $(port_of ff) == 8080 ]]
        [[ $(jq -r '.port' <<< "$(_plg_ff_inbound)") == 8080 ]]
        printf 'existing=8080\n'
    ''')
    for mode in ('ws', 'xhttp'):
        assert_true(f'{mode}=80' in out, out)
    assert_true('existing=8080' in out, out)


def test_commit_helpers_fail_closed_on_firewall_reconcile():
    result = run_bash_result(r'''
        source ./xray_2go.sh
        config_apply() { :; }
        st_persist() { :; }
        fw_reconcile() { return 1; }
        for commit in _commit_inner _module_enable_commit_inner _module_disable_commit_inner; do
            if "$commit" socks; then exit 1; fi
        done
        echo COMMIT_FAILURES_PROPAGATED
    ''')
    assert result.returncode == 0, result.stdout
    assert 'COMMIT_FAILURES_PROPAGATED' in result.stdout



def test_socks5_module_option_and_plugin_contract():
    assert_true('_plugin_write_socks()' in TEXT, "SOCKS5 built-in plugin must be installed")
    assert_true('_MODULE_IDS="argo ff reality vltcp vlquic cforigin socks http ss2022"' in TEXT, "module registry must include socks and http")
    assert_true('[socks]="SOCKS5"' in TEXT and 'unified_menu_socks()' in TEXT and '_MODULE_MENU_FN[$_id]:=unified_menu_$_id' in TEXT, "SOCKS5 registry metadata missing")
    assert_true('_MODULE_ENABLE_FN' in TEXT and '_MODULE_UPDATE_PORT_FN' in TEXT and 'module_registry_dispatch_common' in TEXT, "SOCKS5 common actions must use registry dispatch")
    for token in ['socks:update_auth)', 'socks:update_user)', 'socks:update_pass)']:
        assert_true(token in TEXT, f"SOCKS5 specialized dispatch route missing: {token}")
    for fn in ['module_socks_enable()', 'module_socks_disable()', 'module_socks_uninstall()', 'module_socks_update_port()', 'module_socks_update_listen()', 'module_socks_update_auth()', 'module_socks_update_user()', 'module_socks_update_pass()']:
        assert_true(fn in TEXT, f"SOCKS5 helper missing: {fn}")
    assert_true('"socks":   1080' in TEXT and '"socks": {' in TEXT, "state schema must include socks port/config")
    socks_plugin = TEXT[TEXT.index('_plugin_write_socks()'):TEXT.index('_plugin_write_cforigin()', TEXT.index('_plugin_write_socks()'))]
    for token in ['_plg_socks_inbound()', 'protocol:"socks"', 'auth:"password"', '_plg_socks_ports()', '_plg_socks_link()']:
        assert_true(token in socks_plugin, f"SOCKS5 plugin token missing: {token}")
    assert_true('module_update_port_action socks tcp' in TEXT, "SOCKS5 port update must use TCP conflict checks")

def test_socks5_link_is_generated_and_displayed():
    socks_plugin = TEXT[TEXT.index('_plugin_write_socks()'):TEXT.index('_plugin_write_cforigin()', TEXT.index('_plugin_write_socks()'))]
    assert_true("socks://%s@%s:%s#SOCKS5" in socks_plugin, "SOCKS plugin should generate v2rayN-compatible socks:// base64(user:pass) links")
    assert_true("base64" in socks_plugin and "tr -d '=\\n'" in socks_plugin, "SOCKS credentials must be URL-safe base64(user:pass) without padding")
    assert_true('protocol:"socks"' in socks_plugin and 'auth:"password"' in socks_plugin, "SOCKS inbound should follow reference socks password-auth implementation")



def test_http_proxy_module_option_and_plugin_contract():
    assert_true('_plugin_write_http()' in TEXT, "HTTP proxy built-in plugin must be installed")
    assert_true('[http]="HTTP 代理"' in TEXT and 'unified_menu_http()' in TEXT and '_MODULE_MENU_FN[$_id]:=unified_menu_$_id' in TEXT, "HTTP proxy registry metadata missing")
    assert_true('_MODULE_ENABLE_FN' in TEXT and '_MODULE_UPDATE_PORT_FN' in TEXT and 'module_registry_dispatch_common' in TEXT, "HTTP proxy common actions must use registry dispatch")
    for token in ['http:update_auth)', 'http:update_user)', 'http:update_pass)']:
        assert_true(token in TEXT, f"HTTP proxy specialized dispatch route missing: {token}")
    assert_true('"http":    1081' in TEXT and '"http": {' in TEXT, "state schema must include HTTP proxy port/config")
    http_plugin = TEXT[TEXT.index('_plugin_write_http()'):TEXT.index('_plugin_write_cforigin()', TEXT.index('_plugin_write_http()'))]
    for token in ['_plg_http_inbound()', 'protocol:"http"', 'allowTransparent:false', 'userLevel:0', '_plg_http_ports()', '_plg_http_link()']:
        assert_true(token in http_plugin, f"HTTP proxy token missing: {token}")
    assert_true('HTTP 代理为明文 TCP 协议' in TEXT, "HTTP proxy should warn that the inbound is unencrypted")

def test_install_plan_menu_is_advanced_install_entry():
    assert_true('install_plan_reset_defaults()' in TEXT, "install plan reset helper missing")
    assert_true('install_plan_render_summary()' in TEXT, "install plan summary renderer missing")
    assert_true('install_plan_validate()' in TEXT, "install plan validator missing")
    assert_true('install_execute_current_plan()' in TEXT, "shared install executor missing")
    assert_true('install_plan_menu()' in TEXT, "install plan menu missing")
    for fn in ['unified_menu_argo()', 'unified_menu_freeflow()', 'unified_menu_reality()', 'unified_menu_vltcp()', 'unified_menu_socks()', 'unified_menu_http()', 'unified_menu_vlquic()', 'unified_menu_cforigin()']:
        assert_true(fn in TEXT, f"unified install/runtime workbench missing: {fn}")
    body = TEXT[TEXT.index('module_xray_install()'):TEXT.index('\n}\n', TEXT.index('module_xray_install()'))]
    assert_true('install_wizard_menu' in body, "first install should enter the deployment wizard")
    wizard = _function_body('install_wizard_menu')
    assert_true(wizard.index('install_plan_reset_defaults') < wizard.index('install_plan_menu'),
                "the deployment wizard should initialize the draft before custom deployment")
    assert_true('install_plan_menu' not in body, "advanced install plan must not be the default first-install entry")
    for forbidden in ['ask_argo_mode', 'ask_freeflow_mode', 'ask_reality_mode', 'ask_vltcp_mode', 'ask_socks_mode', 'ask_vlquic_mode', 'ask_cforigin_mode']:
        assert_true(forbidden not in body, f"default install entry should not directly chain {forbidden}")
    plan_menu = TEXT[TEXT.index('install_plan_menu()'):TEXT.index('\n}\n', TEXT.index('install_plan_menu()'))]
    for marker in ['1) _workpage argo install', '2) _workpage ff install', '3) _workpage reality install', '4) _workpage vltcp install', '5) _workpage socks install', '6) _workpage vlquic install', '7) _workpage cforigin install', '10) install_plan_validate', '11)', '12) _workpage http install', 'install_wizard_confirm && return 0']:
        assert_true(marker in plan_menu, f"advanced install plan route missing: {marker}")


def test_deployment_wizard_gates_argo_required_inputs():
    body = _function_body('_workpage_ready')
    for marker in ['temporary', 'install_wizard_require_argo_domain', 'install_wizard_require_argo_auth']:
        assert marker in body
    assert 'install_execute_current_plan' in _function_body('_workpage')


def test_deployment_wizard_exposes_recommended_paths():
    assert_true('install_wizard_menu()' in TEXT, "first-install deployment wizard function missing")
    wizard = TEXT.split('install_wizard_menu() {', 1)[1].split(chr(10) + '}' + chr(10), 1)[0]
    for marker in ['install_wizard_render', '_quick_deploy reality', '_quick_deploy vltcp', '_quick_deploy cforigin', '_quick_deploy argo', 'install_plan_menu']:
        assert_true(marker in wizard, f"wizard route missing: {marker}")
    for marker in ['快速部署 Reality', '快速部署 Argo', '自定义部署']:
        assert_true(marker in TEXT, f"wizard option label missing: {marker}")



def test_recommended_wizard_paths_reset_to_single_plan():
    reality = argo = _function_body('_quick_deploy')
    assert_true('preset_apply_reality_tcp_default' in reality, "Reality wizard should apply the single-entry preset")
    assert_true('install_plan_reset_defaults' in argo, "Argo wizard should reset a cancelled/previous draft before collecting fields")


def test_install_plan_field_level_submenus_exist_for_common_modules():
    for fn in ['install_plan_argo_update_protocol()', 'install_plan_argo_update_port()', 'install_plan_argo_update_domain()', 'install_plan_argo_update_auth()', 'install_plan_argo_toggle_xpad()', 'install_plan_ff_update_mode()', 'install_plan_ff_update_port()', 'install_plan_ff_update_path()', 'install_plan_ff_toggle_xpad()', 'install_plan_reality_update_port()', 'install_plan_reality_update_sni()', 'install_plan_reality_update_transport()', 'install_plan_reality_toggle_xpad()', 'install_plan_vltcp_update_port()', 'install_plan_vltcp_update_listen()', 'install_plan_socks_update_port()', 'install_plan_socks_update_listen()', 'install_plan_socks_update_user()', 'install_plan_socks_update_pass()', 'install_plan_http_update_port()', 'install_plan_http_update_listen()', 'install_plan_http_update_user()', 'install_plan_http_update_pass()', 'install_plan_vlquic_update_port()', 'install_plan_vlquic_update_listen()', 'install_plan_vlquic_update_cert()', 'install_plan_cforigin_update_protocol()', 'install_plan_cforigin_update_domain()', 'install_plan_cforigin_update_path()', 'install_plan_cforigin_update_origin_port()', 'install_plan_cforigin_update_listen()', 'install_plan_cforigin_toggle_edge_h3()', 'install_plan_cforigin_update_cert()']:
        assert_true(fn in TEXT, f"field-level install helper missing: {fn}")
    for name in ('argo', 'freeflow', 'reality', 'vltcp', 'socks', 'http', 'ss2022', 'vlquic', 'cforigin'):
        assert '_workpage ' in _function_body('unified_menu_' + name)
    assert '待保存' in _function_body('_workpage')

def test_interactive_menu_copy_is_guided_and_consistent():
    assert_true('_menu_print_action 0 "返回上一级"' in TEXT, "submenu back label should say return to upper level")
    assert_true('Xray-2go 控制台' in TEXT, "main menu title should be localized")
    assert_true('快速部署 Reality' in TEXT and '快速部署 Argo' in TEXT, "main menu install copy should name the guided deployment entry")
    assert_true('Xray-2go · 首次部署' in TEXT and '自定义部署' in TEXT, "first-install path should expose guided and advanced modes")
    for token in ['按编号配置入站', '运行安装前检查', '预览并确认安装', 'prompt "请选择部署方案 (0-5，回车选 1): " _c', '确认开始部署？(y/N): ', '选择工作台操作', '返回上一级']:
        assert_true(token in TEXT, f"interactive menu copy token missing: {token}")


def test_cli_reality_tcp_preset_entry_exists_and_uses_shared_executor():
    for fn in ['usage()', 'parse_args()', 'cli_install()', 'cli_dispatch()', 'preset_apply_reality_tcp_default()', 'reality_pick_default_tcp_port()']:
        assert_true(fn in TEXT, f"CLI helper missing: {fn}")
    parse_body = TEXT[TEXT.index('parse_args()'):TEXT.index('\n}\n', TEXT.index('parse_args()'))]
    for token in ['_CLI_ACTION="menu"', '_CLI_REALITY_PORT=""', '[ "$#" -eq 0 ] && return 0', 'reality)', '-p)', '-p 需要端口值', '未知参数: $1']:
        assert_true(token in parse_body, f"parse_args token missing: {token}")
    cli_install_body = TEXT[TEXT.index('cli_install()'):TEXT.index('\n}\n', TEXT.index('cli_install()'))]
    for token in ['preset_apply_reality_tcp_default', '_CLI_REALITY_PORT', 'install_execute_current_plan']:
        assert_true(token in cli_install_body, f"cli_install token missing: {token}")
    preset_body = TEXT[TEXT.index('preset_apply_reality_tcp_default()'):TEXT.index('\n}\n', TEXT.index('preset_apply_reality_tcp_default()'))]
    for token in ['local _port _explicit_port', 'if val_port "$_explicit_port" >/dev/null', '.reality.enabled = true', '.reality.network = "tcp"', '.argo.enabled = false', '.ff.enabled = false', '.vltcp.enabled = false', '.socks.enabled = false', '.vlquic.enabled = false', '.cforigin.enabled = false']:
        assert_true(token in preset_body, f"reality tcp preset missing: {token}")
    assert_true('reality_pick_default_tcp_port' in preset_body and '.ports.reality = ($p|tonumber)' in preset_body, "reality preset should set port through helper or explicit override")
    pick_body = TEXT[TEXT.index('reality_pick_default_tcp_port()'):TEXT.index('\n}\n', TEXT.index('reality_pick_default_tcp_port()'))]
    for token in ['local _preferred=443', 'port_mgr_in_use "${_preferred}"', 'port_mgr_random_proto tcp', '自动改用随机端口']:
        assert_true(token in pick_body, f"reality default port helper token missing: {token}")
    main_body = TEXT[TEXT.index('main()'):TEXT.index('if [ "${BASH_SOURCE[0]}" = "$0" ]; then', TEXT.index('main()'))]
    assert_true('parse_args "$@"' in main_body and 'cli_dispatch' in main_body, "main should route through cli_dispatch")
    out = run_bash("""
        source ./xray_2go.sh
        st_init
        parse_args reality -p 2443
        printf 'alias_action=%s port_override=%s\n' "${_CLI_ACTION}" "${_CLI_REALITY_PORT}"
        preset_apply_reality_tcp_default "${_CLI_REALITY_PORT}"
        printf 'argo=%s reality=%s net=%s ff=%s socks=%s vlquic=%s cforigin=%s port=%s\n' \
            "$(st_get '.argo.enabled')" "$(st_get '.reality.enabled')" "$(st_get '.reality.network')" \
            "$(st_get '.ff.enabled')" "$(st_get '.socks.enabled')" "$(st_get '.vlquic.enabled')" \
            "$(st_get '.cforigin.enabled')" "$(port_of reality)"
    """)
    assert_true('alias_action=install port_override=2443' in out, "reality -p should enter install mode and persist explicit port override")
    assert_true('reality=true net=tcp' in out and 'port=2443' in out, "reality tcp preset should apply the explicit port override")


def test_reality_preset_auto_random_port_when_443_busy():
    out = run_bash("""
        source ./xray_2go.sh
        st_init
        port_mgr_in_use() { [ "$1" = 443 ]; }
        port_mgr_random_proto() { printf '23456'; }
        preset_apply_reality_tcp_default
        printf 'port=%s\n' "$(port_of reality)"
    """)
    assert_true('port=23456' in out, "reality preset should auto-switch to random high port when 443 is busy")


def test_standalone_pipe_entry_and_system_isolation():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        bash <(cat ./xray_2go.sh) --help >"$HOME/help"
        grep -q 'xray2go' "$HOME/help"
        test ! -e "$HOME/.xray2go"
        source ./xray_2go.sh
        platform_detect_init
        for cmd in apt-get systemctl rc-service rc-update sysctl iptables ufw firewall-cmd; do
            eval "$cmd"'() { touch "$HOME/system-change"; return 1; }'
        done
        if platform_pkg_require no-such-xray2go-tool; then exit 1; fi
        svc_apply_xray
        svc_reload_daemon
        fw_reconcile
        fw_force_cleanup
        lifecycle_apply_hosts_patch
        test ! -e "$HOME/system-change"
        test ! -e "$HOME/.xray2go"
    """)


def test_standalone_token_is_silent():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        printf '%s\n' TUNNEL_TOKEN=synthetic_marker_test_only >"$_ARGO_ENV_FILE"
        _bin=$ARGO_BIN
        _standalone_args >"$HOME/out" 2>&1
        test ! -s "$HOME/out"
        test "$TUNNEL_TOKEN" = synthetic_marker_test_only
        [[ "${_args[*]}" != *"$TUNNEL_TOKEN"* ]]
    """)


def test_standalone_pending_without_download_tools():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        touch "$_UNINSTALL_PENDING"
        mkdir "$_X2G_ROOT/tools"
        _menu_pending_uninstall(){ touch "$HOME/retry"; }
        main
        test -f "$HOME/retry"
    """)


def test_standalone_unknown_blocks_writes():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        st_init
        echo invalid >"$WORK_DIR/xray2go.pid"
        if _transaction_run check touch "$HOME/written"; then exit 3; fi
        test ! -e "$HOME/written"
    """)


def test_standalone_rollback_attempts_both():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        svc_exec_mut(){ echo "$2" >> "$HOME/calls"; [[ $2 != "$_SVC_TUNNEL" ]]; }
        if _transaction_rollback_stop_standalone; then exit 1; fi
        grep -Fxq "$_SVC_XRAY" "$HOME/calls"
    """)


def test_standalone_interrupted_start():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        # 多调用程序改名后不能再充当 sleep。让复制的 Bash 自身阻塞，保留真实 PID 和 inode。
        cp "$BASH" "$XRAY_BIN"
        mkfifo "$WORK_DIR/wait"
        _standalone_args() { _args=("$XRAY_BIN" -c 'read -rt 7 <> "$1"' _ "$WORK_DIR/wait"); }
        sleep(){ echo "$!" >"$HOME/child"; command sleep 0.2; kill -TERM "$BASHPID"; }
        if svc_exec_mut start "$_SVC_XRAY"; then exit 1; fi
        pid=$(cat "$HOME/child")
        command sleep 0.2
        if [[ /proc/$pid/exe -ef $XRAY_BIN ]]; then kill -TERM "$pid"; exit 2; fi
        test ! -e "$WORK_DIR/xray2go.pid"
    """)


def test_plugin_reuses_only_unchanged_builtins():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        plugin_refresh_runtime
        _plg_http_enabled(){ return 45; }
        eval "$(declare -f _plugin_stage_functions | sed '1s/_plugin_stage_functions/_stage_original/')"
        _plugin_stage_functions(){ echo "$2" >> "$HOME/staged"; _stage_original "$@"; }
        plugin_refresh_runtime
        test "$(cat "$HOME/staged")" = http
        test "${#_PLUGIN_REGISTRY[@]}" = 9
    """)


def test_doctor_ss2022_both_transports():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        echo '{"inbounds":[{"protocol":"shadowsocks","port":8388,"settings":{"network":"tcp,udp"}}]}' > "$CONFIG_FILE"
        echo '{}' > "$STATE_FILE"
        _doctor_resources(){ :; }; _xray_upgrade_test_config(){ :; }; svc_status(){ :; }
        _port_mgr_probe(){ [[ $1 == tcp ]]; }
        if _doctor > "$HOME/result"; then exit 1; else test "$?" = 1; fi
        grep -q 'udp/8388 未监听' "$HOME/result"
        grep -q 'tcp/8388 本机有监听' "$HOME/result"
    """)


def test_port_probe_proc_tcp_states():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        ss(){ return 1; }; netstat(){ return 1; }
        mkdir -p "$_PROC_ROOT/net"
        for state in 01 06 0A; do
            printf 'header\n0: 00000000:01BB 00000000:0000 %s\n' "$state" >"$_PROC_ROOT/net/tcp"
            rc=0; _port_mgr_probe tcp 443 || rc=$?
            if [[ $state == 0A ]]; then test "$rc" = 0; else test "$rc" = 1; fi
        done
    """)


def test_systemd_runtime_distinguishes_failure():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR"
        _G_INIT_SYS=systemd
        systemctl(){ case $1 in is-active) [[ $active == active ]] || return 3;; show) case "$2" in --property=LoadState) echo loaded;; --property=ActiveState) echo "$active";; esac;; esac; }
        sleep(){ :; }
        for active in inactive failed activating deactivating; do
            rc=0; _svc_runtime_state xray2go || rc=$?
            case $active in inactive) test "$rc" = 1;; failed) test "$rc" = 4;; *) test "$rc" = 2;; esac
        done
        active=failed
        [[ $(_deployment_state) == failed && $(_transaction_service_snapshot svc_status xray2go) == failed ]]
        _transaction_enablement_snapshot() { echo disabled; }
        _svc_with_lock() { :; }
        svc_exec_mut() { [[ $1 == start ]] && active=active; }
        _xray_listeners_ready() { :; }
        _transaction_restore_service xray2go 1 disabled
        [[ $active == active ]]
    """)


def test_service_health_missing_listener():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        echo '{"inbounds":[{"port":34585}]}' > "$CONFIG_FILE"
        svc_exec(){ return 0; }; sleep(){ :; }; _port_mgr_probe(){ return 1; }
        if svc_verify_health "$_SVC_XRAY" 2; then exit 1; fi
    """)


def test_openrc_no_supervisor_fallback():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR"
        _G_INIT_SYS=openrc
        mkdir -p "$_SVC_OPENRC_DIR"
        _openrc_supervision_available(){ return 1; }
        svc_apply_xray
        grep -qx 'command_background=true' "$_SVC_OPENRC_DIR/$_SVC_XRAY"
        grep -q '^start_pre' "$_SVC_OPENRC_DIR/$_SVC_XRAY"
    """)


def test_tunnel_units_no_token_argv():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        for backend in openrc systemd; do
            unit=$("_svc_tpl_tunnel_$backend" token)
            [[ $unit != *--token* ]]
        done
    """)


def test_standalone_minimal_tools():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        mkdir -p "$_X2G_ROOT/tools/usr/bin"
        cp "$(command -v jq)" "$_X2G_ROOT/tools/usr/bin/jq"
        export CURL_CA_BUNDLE=/system/trust
        before=$PATH
        _standalone_prepare
        _standalone_use_tools readonly
        [[ $CURL_CA_BUNDLE == /system/trust && $PATH == "$before" ]]
        jq -en true
    """)


def test_standalone_cgroup_limits():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        cg=$X2G_TEST_ROOT/sys/fs/cgroup
        mkdir -p "$cg"
        echo 4294967296 > "$cg/memory.max"
        echo 1073741824 > "$cg/memory.current"
        echo '125000 100000' > "$cg/cpu.max"
        echo 4096 > "$cg/pids.max"
        result=$(_doctor_resources)
        [[ $result == *'4096 MiB'* && $result == *'1.25'* && $result == *'PID 上限 4096'* ]]
    """)


def test_standalone_candidate_root():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        echo '# XRAY2GO_UPDATE_HANDSHAKE=2' > "$WORK_DIR/old"
        if _script_candidate_compatible "$WORK_DIR/old"; then exit 1; fi
        _script_candidate_compatible ./xray_2go.sh
    """)


def test_standalone_site_no_prompt():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        prompt() { exit 9; }
        if _web_prompt 4; then exit 1; fi
    """)


def test_standalone_listener_owner():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        echo '{"inbounds":[{"port":34585,"protocol":"shadowsocks","settings":{"network":"tcp,udp"}}]}' > "$CONFIG_FILE"
        echo "$$ 1 1:2" > "$WORK_DIR/xray2go.pid"
        mkdir -p "$_PROC_ROOT/$$/fd" "$_PROC_ROOT/net"
        ln -s 'socket:[101]' "$_PROC_ROOT/$$/fd/4"
        printf 'header\n0: 00000000:8719 0 0A 0 0 0 0 0 101\n' > "$_PROC_ROOT/net/tcp"
        printf 'header\n0: 00000000:8719 0 07 0 0 0 0 0 102\n' > "$_PROC_ROOT/net/udp"
        _port_mgr_probe(){ return 0; }
        if _xray_listeners_ready; then exit 4; fi
        ln -s 'socket:[102]' "$_PROC_ROOT/$$/fd/5"
        _xray_listeners_ready
        readlink() { [[ $# == 1 ]] && command readlink "$1"; }
        _xray_listeners_ready
    """)


def test_standalone_previous_boot():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        mkdir -m 700 "$_X2G_ROOT"
        mkdir -p "$WORK_DIR"
        mkdir -p "$_PROC_ROOT/sys/kernel/random"
        echo 22222222-2222-2222-2222-222222222222 > "$_PROC_ROOT/sys/kernel/random/boot_id"
        echo "$$ 1 1:2 11111111-1111-1111-1111-111111111111" > "$WORK_DIR/xray2go.pid"
        rc=0; svc_exec status xray2go || rc=$?
        [[ $rc == 1 ]]
        svc_exec stop xray2go
        kill -0 "$$"
    """)


def test_standalone_auto_enters_existing_menu_without_flags():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        check_root() { return 81; }
        _standalone_tools() { return 0; }
        cli_dispatch() { test "$_CLI_ACTION" = menu; }
        main
        test "$_G_INIT_SYS" = standalone
        test "$(_deployment_state)" = uninstalled
        test "$WORK_DIR" = "$HOME/.xray2go/etc/xray2go"
        test "$(stat -c %a "$HOME/.xray2go")" = 700
        test ! -e "$X2G_TEST_ROOT/etc/xray2go"
        test -d "$PLUGIN_DIR"
        ! usage | grep -q standalone || exit 1
    """)


def test_standalone_refuses_symlink_and_locked_directory():
    run_bash(r"""
        set -e
        mkdir -p "$HOME/elsewhere" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        _standalone_tools() { return 0; }
        ln -s "$HOME/elsewhere" "$HOME/.xray2go"
        if main; then exit 1; fi
        test -z "$(ls -A "$HOME/elsewhere")"
        unlink "$HOME/.xray2go"
        mkdir -m 700 "$HOME/.xray2go"
        exec 8<"$HOME/.xray2go"
        flock -n 8
        if main; then exit 2; fi
    """)


def test_standalone_failed_fetch_never_publishes():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        _standalone_tools() { return 1; }
        _standalone_fetch() { touch "$HOME/attempt"; return 1; }
        main --help
        test ! -e "$HOME/.xray2go"
        if main; then exit 2; fi
        test -f "$HOME/attempt"
        test ! -e "$HOME/.xray2go/tools"
        test ! -d "$WORK_DIR"
    """)


def test_standalone_private_tools_cannot_fall_back_to_path():
    run_bash(r"""
        set -e
        mkdir -p "$HOME/.xray2go/tools/usr/bin" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        chmod 700 "$HOME/.xray2go"
        printf fixture > "$HOME/.xray2go/tools/ca.pem"
        jq() { return 0; }
        curl() { echo 'Protocols: https'; }
        unzip() { return 0; }
        _standalone_fetch() { touch "$HOME/attempt"; }
        _doctor() { touch "$HOME/unexpected"; }
        if main doctor; then exit 3; fi
        test ! -e "$HOME/unexpected"
        if main; then exit 2; fi
        test ! -e "$HOME/attempt"
        test -s "$HOME/.xray2go/tools/ca.pem"
    """)


def test_standalone_wizard_uses_allocated_port():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        SERVER_PORT=34552
        prompt() { read -r "$2"; }
        _port_mgr_probe() { [[ $2 == 34552 ]]; }
        preset_apply_reality_tcp_default() { test "${1:-}" = 34585; }
        _workpage() { touch "$HOME/preview"; }
        if _quick_deploy reality <<<34552; then exit 1; fi
        test ! -e "$HOME/preview"
        _quick_deploy reality <<<34585
        test -e "$HOME/preview"
    """)


def test_standalone_service_and_rollback():
    run_bash(r"""
        set -e
        mkdir -p "$HOME" "$X2G_TEST_ROOT/proc/1"
        echo tini > "$X2G_TEST_ROOT/proc/1/comm"
        source ./xray_2go.sh
        platform_detect_init
        test "$_G_INIT_SYS" = standalone
        test "$(_deployment_state)" = uninstalled
        mkdir -p "$WORK_DIR"
        # 多调用程序改名后不能再充当 sleep。让复制的 Bash 自身阻塞，保留真实 PID 和 inode。
        cp "$BASH" "$XRAY_BIN"
        mkfifo "$WORK_DIR/wait"
        _standalone_args() { _args=("$XRAY_BIN" -c 'read -rt 15 <> "$1"' _ "$WORK_DIR/wait"); }
        svc_exec start "$_SVC_XRAY"
        svc_status "$_SVC_XRAY"
        stat() {
            if [[ ${!#} == /proc/*/exe ]]; then return 1; fi
            command stat "$@"
        }
        svc_status "$_SVC_XRAY"
        test "$(svc_enabled_state "$_SVC_XRAY")" = disabled
        _transaction_rollback_stop_standalone
        if svc_status "$_SVC_XRAY"; then exit 3; else test "$?" = 1; fi
        test ! -e "$WORK_DIR/xray2go.pid"
        echo "$$ 1 1:1" > "$WORK_DIR/xray2go.pid"
        if svc_exec stop "$_SVC_XRAY"; then exit 4; fi
        test -s "$WORK_DIR/xray2go.pid"
    """)


def test_cli_reality_port_option_requires_valid_value():
    out = run_bash("""
        source ./xray_2go.sh
        parse_args reality -p 2443
        printf 'ok=%s\n' "${_CLI_REALITY_PORT}"
    """)
    assert_true('ok=2443' in out, 'reality -p should accept a valid explicit port')

    try:
        run_bash("source ./xray_2go.sh; parse_args reality -p")
        raise AssertionError('parse_args reality -p should fail without a value')
    except subprocess.CalledProcessError as e:
        assert_true('-p 需要端口值' in e.stdout, 'reality -p without value should fail with a clear error')

    try:
        run_bash("source ./xray_2go.sh; parse_args reality -p abc")
        raise AssertionError('parse_args reality -p abc should fail')
    except subprocess.CalledProcessError as e:
        assert_true('非法端口' in e.stdout or '端口' in e.stdout, 'reality -p should validate port format')


def test_socks_runtime_actions_have_single_canonical_owner():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                    (
                "source ./xray_2go.sh; "
                    "svc_status() { return 1; }; svc_enabled_state() { printf disabled; }; "
                    "set -e; "
                    "mkdir -p \"${WORK_DIR}\"; "
                    "st_init; "
                    "config_apply() { :; }; "
                    "st_persist() { :; }; "
                    "fw_reconcile() { :; }; "
                    "config_print_nodes() { :; }; "
                    "module_socks_action enable; "
                    "printf 'after_enable=%s\\n' \"$(st_get '.socks.enabled')\"; "
                    "module_socks_action disable; "
                    "printf 'after_disable=%s\\n' \"$(st_get '.socks.enabled')\"; "
                    "module_socks_action() { printf 'dispatcher_action=%s\\n' \"$1\"; }; "
                    "module_dispatch socks enable"
                ),
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"canonical SOCKS action failed: {cp.stdout}")
    assert_true("after_enable=true" in cp.stdout, "canonical SOCKS action must enable the module")
    assert_true("after_disable=false" in cp.stdout, "canonical SOCKS action must disable the module")
    assert_true("dispatcher_action=enable" in cp.stdout, "dispatcher must route SOCKS enable to canonical action")


def test_runtime_port_actions_have_single_canonical_owner():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                    (
                "source ./xray_2go.sh; "
                    "set -e; "
                    "mkdir -p \"${WORK_DIR}\"; "
                    "st_init; "
                    "config_apply() { :; }; "
                    "st_persist() { :; }; "
                    "fw_reconcile() { :; }; "
                    "config_print_nodes() { :; }; "
                    "port_mgr_in_use() { return 1; }; "
                    "svc_status() { return 1; }; svc_enabled_state() { printf disabled; }; "
                    "prompt() { printf -v \"$2\" '%s' 2443; }; "
                    "module_update_port_action reality tcp; "
                    "printf 'reality=%s\\n' \"$(port_of reality)\"; "
                    "module_update_port_action() { printf 'dispatcher_port=%s/%s\\n' \"$1\" \"$2\"; }; "
                    "module_dispatch vltcp update_port"
                ),
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"canonical runtime port action failed: {cp.stdout}")
    assert_true("reality=2443" in cp.stdout, "canonical port action must update the requested port")
    assert_true("dispatcher_port=vltcp/tcp" in cp.stdout, "dispatcher must route update_port to canonical action")


def test_runtime_listen_actions_have_single_canonical_owner():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                    (
                "source ./xray_2go.sh; "
                    "svc_status() { return 1; }; svc_enabled_state() { printf disabled; }; "
                    "set -e; "
                    "mkdir -p \"${WORK_DIR}\"; "
                    "st_init; "
                    "config_apply() { :; }; "
                    "st_persist() { :; }; "
                    "prompt() { printf -v \"$2\" '%s' 127.0.0.1; }; "
                    "module_update_listen_action vltcp; "
                    "printf 'vltcp=%s\\n' \"$(st_get '.vltcp.listen')\"; "
                    "module_update_listen_action() { printf 'dispatcher_listen=%s\\n' \"$1\"; }; "
                    "module_dispatch socks update_listen"
                ),
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"canonical runtime listen action failed: {cp.stdout}")
    assert_true("vltcp=127.0.0.1" in cp.stdout, "canonical listen action must update the requested address")
    assert_true("dispatcher_listen=socks" in cp.stdout, "dispatcher must route update_listen to canonical action")


def test_runtime_show_actions_have_single_canonical_owner():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                    (
                "source ./xray_2go.sh; "
                    "set -e; "
                    "config_print_nodes() { printf 'nodes\\n'; }; "
                    "cforigin_print_cloudflare_hint() { printf 'cforigin_hint\\n'; }; "
                    "module_show_action cforigin; "
                    "module_show_action() { printf 'dispatcher_show=%s\\n' \"$1\"; }; "
                    "module_dispatch reality show"
                ),
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"canonical runtime show action failed: {cp.stdout}")
    assert_true("nodes" in cp.stdout and "cforigin_hint" in cp.stdout, "canonical show action must preserve CF Origin hint output")
    assert_true("dispatcher_show=reality" in cp.stdout, "dispatcher must route show to canonical action")


def test_runtime_argo_field_actions_have_single_canonical_owner():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                    (
                "source ./xray_2go.sh; "
                    "set -e; "
                    "module_argo_update_action() { printf 'argo_action=%s\\n' \"$1\"; }; "
                    "module_dispatch argo update_protocol; "
                    "module_dispatch argo update_auth_protocol; "
                    "module_dispatch argo update_trojan_password; "
                    "module_dispatch argo update_domain; "
                    "module_dispatch argo update_auth"
                ),
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"Argo field dispatcher failed: {cp.stdout}")
    for action in ["protocol", "auth_protocol", "trojan_password", "domain", "auth"]:
        assert_true(f"argo_action={action}" in cp.stdout, f"Argo dispatcher must route {action} to canonical owner: {cp.stdout}")


def test_sandbox_service_snapshot_default_is_narrow():
    out = run_bash(r"""
        source ./xray_2go.sh
        svc_status() { return 2; }
        svc_enabled_state() { printf disabled; }
        printf 'default=%s\n' "$(_transaction_service_snapshot svc_status fixture)"
        svc_status() { return 0; }
        printf 'active=%s\n' "$(_transaction_service_snapshot svc_status fixture)"
        svc_status() { return 1; }
        printf 'stopped=%s\n' "$(_transaction_service_snapshot svc_status fixture)"
        svc_status() { return 2; }
        _G_INIT_SYS=systemd
        printf 'systemd=%s\n' "$(_transaction_service_snapshot svc_status fixture)"
        _G_INIT_SYS=openrc
        printf 'openrc=%s\n' "$(_transaction_service_snapshot svc_status fixture)"
        _G_INIT_SYS=''
        X2G_TEST_SERVICES_INACTIVE=0
        printf 'disabled=%s\n' "$(_transaction_service_snapshot svc_status fixture)"
        X2G_TEST_SERVICES_INACTIVE=1
        printf 'enablement=%s\n' "$(_transaction_service_snapshot svc_enabled_state fixture)"
    """)
    assert_true('default=0' in out and 'active=1' in out and 'stopped=0' in out, out)
    assert_true('systemd=2' in out and 'openrc=2' in out and 'disabled=2' in out, out)
    assert_true('enablement=disabled' in out, out)


def test_runtime_enable_paths_no_longer_depend_on_removed_ask_helpers():
    out = run_bash("""
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init
        config_apply() { return 0; }
        st_persist() { return 0; }
        fw_reconcile() { return 0; }
        cforigin_print_cloudflare_hint() { :; }
        config_print_nodes() { :; }
        module_dispatch ff enable
        printf 'ff=%s proto=%s\n' "$(st_get '.ff.enabled')" "$(st_get '.ff.protocol')"
        module_dispatch socks enable
        printf 'socks=%s\n' "$(st_get '.socks.enabled')"
        st_set '.cforigin.domain = "example.com" | .cforigin.cert = $cert | .cforigin.key = $key' \
            --arg cert "${WORK_DIR}/cert.pem" --arg key "${WORK_DIR}/key.pem" >/dev/null
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=example.com \
            -keyout "${WORK_DIR}/key.pem" -out "${WORK_DIR}/cert.pem" >/dev/null 2>&1
        module_dispatch cforigin enable
        printf 'cforigin=%s proto=%s path=%s\n' "$(st_get '.cforigin.enabled')" "$(st_get '.cforigin.protocol')" "$(st_get '.cforigin.path')"
        rm -f "${WORK_DIR}/cert.pem" "${WORK_DIR}/key.pem"
    """)
    assert_true('ff=true proto=ws' in out, 'ff enable should no longer depend on removed ask_* helpers and should seed default protocol')
    assert_true('socks=true' in out, 'socks enable should no longer depend on removed ask_* helpers')
    assert_true('cforigin=true proto=ws path=/origin' in out, 'cforigin enable should no longer depend on removed ask_* helpers and should seed defaults')


def test_runtime_dispatch_supports_reality_and_vltcp_update_port():
    out = run_bash("""
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init
        config_apply() { return 0; }
        st_persist() { return 0; }
        fw_reconcile() { return 0; }
        port_mgr_in_use() { return 1; }
        prompt() { printf -v "$2" '%s' 2443; }
        module_dispatch reality update_port
        printf 'reality=%s\n' "$(port_of reality)"
        prompt() { printf -v "$2" '%s' 15555; }
        module_dispatch vltcp update_port
        printf 'vltcp=%s\n' "$(port_of vltcp)"
    """)
    assert_true('reality=2443' in out, 'runtime dispatch should support reality update_port')
    assert_true('vltcp=15555' in out, 'runtime dispatch should support vltcp update_port')


def test_install_plan_argo_auth_is_state_only_before_execution():
    out = run_bash("""
        source ./xray_2go.sh
        st_init
        rm -f "${WORK_DIR}/tunnel.json"
        prompt_secret() {
            printf '%s' '{"TunnelSecret":"abc","TunnelID":"11111111-1111-1111-1111-111111111111"}'
            printf -v "$2" '%s' '{"TunnelSecret":"abc","TunnelID":"11111111-1111-1111-1111-111111111111"}'
        }
        install_plan_argo_update_auth
        printf 'cred_b64=%s token=%s file=%s\n' "$(st_get '.argo.cred_b64')" "$(st_get '.argo.token')" "$( [ -f "${WORK_DIR}/tunnel.json" ] && printf yes || printf no )"
        rm -f "${WORK_DIR}/tunnel.json"
    """)
    assert_true('file=no' in out, 'install-plan argo auth editing must not create tunnel.json before execution')
    assert_true('cred_b64=' in out and 'token=' in out, 'install-plan argo auth should persist state fields')


def test_install_prepares_argo_before_starting_tunnel():
    start = TEXT.index('module_xray_install_core()')
    body = TEXT[start:TEXT.index('\n}\n', start)]
    prepare = body.index('_argo_prepare_fixed_tunnel_from_state && svc_apply_tunnel')
    launch = body.index('svc_enable_start_verify "${_SVC_TUNNEL}"')
    persist = body.index('st_persist ||')
    assert_true(prepare < launch < persist, 'prepare Tunnel, verify startup, then commit state')


def test_state_get_preserves_false_and_zero_values():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        st_set '.argo.enabled = false | .ports.argo = 0' >/dev/null
        printf 'enabled=%s port=%s\\n' "$(st_get '.argo.enabled')" "$(st_get '.ports.argo')"
    """)
    assert_true(cp.returncode == 0, "state probe should complete")
    assert_true("enabled=false" in cp.stdout and "port=0" in cp.stdout, "state reads must preserve false and zero")


def test_runtime_edits_use_locked_enablement_and_split_prerequisites():
    run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        st_set '.socks.enabled=false | .argo.enabled=true | .argo.protocol="xhttp" |
            .argo.auth_protocol="vless" | .reality.enabled=true | .reality.pvk="fixture"'
        st_persist
        config_apply() { printf '%s\n' "$(st_get '.socks.listen')" > "$WORK_DIR/applied"; }
        config_print_nodes() { return 0; }
        prompt() {
            (st_set '.socks.enabled=true | .reality.enabled=false' && st_persist) || return 1
            printf -v "$2" '%s' 127.0.0.1
        }
        module_socks_update_listen
        [[ $(<"$WORK_DIR/applied") == 127.0.0.1 ]]
        profile='{"mode":"packet-up","split":{"port":39198}}'
        if _argo_xhttp_set_profile 1 "$profile"; then exit 1; fi
        [[ -z $(st_get '.argo.xhttp.split.port') ]]
        st_set '.argo.xhttp.split.port=39198'
        st_persist
        touch "$XRAY_BIN"
        chmod +x "$XRAY_BIN"
        port_mgr_in_use() { [[ $1 == 39198 ]]; }
        if module_reality_enable; then exit 1; fi
        [[ $(st_get '.reality.enabled') == false ]]
        port_mgr_in_use() { return 1; }
        fw_reconcile() { return 0; }
        module_reality_enable
        _argo_xhttp_split_active
    ''', timeout=45)


def test_failed_firewall_cleanup_restores_module_and_keeps_rule_record():
    run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        st_set '.socks.enabled = true'
        st_persist
        printf 'original' > "$CONFIG_FILE"
        printf 'ufw:1080/tcp\n' > "$_FW_RULES_FILE"
        config_apply() { printf 'changed' > "$CONFIG_FILE"; }
        fw_desired_rules() { return 0; }
        _fw_select_backend() { printf ufw; }
        ufw() {
            case "$*" in
                status)
                    printf 'Status: active\n1080/tcp ALLOW IN Anywhere\n'
                    [[ ! -f $WORK_DIR/live ]] || printf '39091/tcp ALLOW IN Anywhere\n' ;;
                'allow 39091/tcp') touch "$WORK_DIR/live" ;;
                *) return 1 ;;
            esac
        }
        if module_dispatch socks disable; then exit 1; fi
        [[ $(st_get '.socks.enabled') == true && $(<"$CONFIG_FILE") == original ]]
        jq -e '.socks.enabled == true' "$STATE_FILE" >/dev/null
        grep -qx 'ufw:1080/tcp' "$_FW_RULES_FILE"
        add_rule_and_fail() { _fw_open_port_backend ufw 39091 tcp && return 1; }
        if _transaction_run 'fixture' add_rule_and_fail; then exit 1; fi
        [[ -f $WORK_DIR/live ]]
        grep -qx 'ufw:39091/tcp' "$_FW_RULES_FILE"
        compgen -G "$WORK_DIR/.txn_*" >/dev/null
    ''')


def test_transaction_rollback_preserves_normalized_state():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf '{}' > "$STATE_FILE"
        st_init
        before=$(st_get '.uuid')
        [[ -n $before ]]
        fail_edit() { st_set '.uuid = "failed-edit"'; return 1; }
        if _transaction_run 'fixture' fail_edit; then exit 1; fi
        [[ $(st_get '.uuid') == "$before" && $(<"$STATE_FILE") == '{}' ]]
    ''')


def test_cforigin_rejects_hostname_drift_and_mismatched_private_key():
    run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        mkdir -p "$WORK_DIR"
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=old.fixture.invalid \
            -addext 'subjectAltName=DNS:old.fixture.invalid,DNS:alias.fixture.invalid' \
            -keyout "$WORK_DIR/key.pem" -out "$WORK_DIR/cert.pem" >/dev/null 2>&1
        st_init
        st_set '.cforigin += {domain:"old.fixture.invalid",origin_tls:true,cert:$cert,key:$key}' \
            --arg cert "$WORK_DIR/cert.pem" --arg key "$WORK_DIR/key.pem"
        st_persist
        prompt() { printf -v "$2" '%s' "$candidate"; }
        candidate=uncovered.fixture.invalid
        if module_cforigin_update_domain; then exit 1; fi
        [[ $(st_get '.cforigin.domain') == old.fixture.invalid ]]
        candidate=alias.fixture.invalid
        module_cforigin_update_domain
        [[ $(st_get '.cforigin.domain') == alias.fixture.invalid ]]
        openssl genpkey -algorithm ED25519 -out "$WORK_DIR/wrong.pem" 2>/dev/null
        st_set '.cforigin.key = $key' --arg key "$WORK_DIR/wrong.pem"
        if _cforigin_check_ready; then exit 1; fi
    ''')


def test_managed_certificates_survive_module_removal_and_are_cleaned_on_uninstall():
    run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        legacy="$_CERT_DIR/legacy.fixture.invalid"
        issued="$_CERT_DIR/issued.fixture.invalid"
        imported="$_CERT_DIR/imported.fixture.invalid"
        mkdir -p "$legacy" "$issued" "$imported" "$HOME/.acme.sh"
        for dir in "$legacy" "$issued" "$imported"; do
            printf cert > "$dir/fullchain.pem"
            printf key > "$dir/privkey.pem"
        done
        printf independent > "$legacy/notes"
        printf '#!/bin/sh\nexit 0\n' > "$HOME/.acme.sh/acme.sh"
        chmod +x "$HOME/.acme.sh/acme.sh"
        st_set '.vlquic += {enabled:true, domain:"legacy.fixture.invalid", acme_method:"http01", cert:($d+"/fullchain.pem"), key:($d+"/privkey.pem")}' --arg d "$legacy"
        atomic_write_secret "$STATE_FILE" "$_G_STATE"
        st_init
        config_apply() { :; }
        fw_reconcile() { :; }
        module_vlquic_uninstall
        [[ -f "$legacy/fullchain.pem" && -f "$legacy/privkey.pem" ]]
        src="$HOME/.acme.sh/issued.fixture.invalid_ecc"
        mkdir -p "$src"
        printf cert > "$src/fullchain.cer"; printf key > "$src/issued.fixture.invalid.key"
        _check_tls_certificate() { [[ $(<"$3") == cert && $(<"$4") == key ]]; }
        acme_install_cert_to_state cforigin issued.fixture.invalid dns_cf_token
        acme_install_cert issued.fixture.invalid http01
        st_persist
        module_vlquic_uninstall
        module_cforigin_uninstall
        [[ -f "$issued/fullchain.pem" && -f "$issued/privkey.pem" ]]
        st_set '.cforigin += {domain:"imported.fixture.invalid", acme_method:"manual", cert:($d+"/fullchain.pem"), key:($d+"/privkey.pem")}' --arg d "$imported"
        st_persist
        _uninstall_managed_files
        _uninstall_managed_files
        [[ ! -e "$legacy/fullchain.pem" && ! -e "$legacy/privkey.pem" && -f "$legacy/notes" ]]
        [[ ! -e "$issued" && -f "$imported/fullchain.pem" && -f "$imported/privkey.pem" ]]
    ''')


def test_uninstall_rejects_invalid_certificate_ownership_state():
    for damage in ('malformed', 'empty', 'nonobject', 'read_error', 'link', 'dangling', 'directory', 'fifo'):
        cp = run_bash_result(r'''
            source ./xray_2go.sh
            set -e
            cert="$_CERT_DIR/issued.fixture.invalid"
            backup="$STATE_FILE.fixture.bak"
            mkdir -p "$cert" "$PLUGIN_DIR" "$(dirname "$SELF_DEST")"
            printf '{"_managed_cert_domains":["issued.fixture.invalid"]}\n' > "$backup"
            cp "$backup" "$WORK_DIR/expected-backup"
            printf cert > "$cert/fullchain.pem"
            printf key > "$cert/privkey.pem"
            printf '# xray-2go plugin: argo\n' > "$PLUGIN_DIR/argo.sh"
            printf config > "$CONFIG_FILE"
            cp ./xray_2go.sh "$SELF_DEST"
            cp "$SELF_DEST" "$SELF_DEST.bak"
            ln -s xray2go "$SHORTCUT"
            case "$damage" in
                malformed) printf '{"_managed_cert_domains":[' > "$STATE_FILE" ;;
                empty) : > "$STATE_FILE" ;;
                nonobject) printf '[]\n' > "$STATE_FILE" ;;
                read_error) cp "$backup" "$STATE_FILE" ;;
                link) ln -s "$backup" "$STATE_FILE" ;;
                dangling) ln -s "$WORK_DIR/missing" "$STATE_FILE" ;;
                directory) mkdir "$STATE_FILE" ;;
                fifo) mkfifo "$STATE_FILE" ;;
            esac
            cp -a "$STATE_FILE" "$WORK_DIR/expected-state"
            _uninstall_service_is_managed() { [[ $1 == "$_SVC_XRAY" ]] || return 2; }
            _svc_stop_and_disable() { touch "$WORK_DIR/service-called"; }
            _svc_remove_units() { :; }
            is_systemd() { return 1; }
            fw_force_cleanup() { touch "$WORK_DIR/firewall-called"; }
            lifecycle_rollback_sysctl() { :; }
            lifecycle_rollback_hosts() { :; }
            jq() {
                if [[ ${!#} == "$STATE_FILE" ]]; then
                    touch "$WORK_DIR/read-attempt"
                    # Keep a regression from blocking on the FIFO; simulate an I/O
                    # error for a regular file even when the probe runs as root.
                    case "$damage" in
                        fifo) return 8 ;;
                        read_error) printf '{}\n'; return 9 ;;
                    esac
                fi
                command jq "$@"
            }
            if with_lock _module_xray_uninstall_locked; then
                if [[ ! -e $STATE_FILE && ! -L $STATE_FILE && ! -e $backup &&
                      ! -e $_UNINSTALL_PENDING && ! -e $SELF_DEST && -f $cert/fullchain.pem ]]; then
                    printf 'INVALID_STATE_ERASED_UNINSTALL_EVIDENCE\n'
                fi
                exit 60
            fi
            if _uninstall_managed_files; then exit 61; fi
            [[ ! -e $WORK_DIR/service-called && ! -e $WORK_DIR/firewall-called ]]
            case "$damage" in
                link|dangling)
                    [[ -L $STATE_FILE && $(readlink "$STATE_FILE") == "$(readlink "$WORK_DIR/expected-state")" &&
                       ! -e $WORK_DIR/read-attempt ]] ;;
                directory) [[ -d $STATE_FILE && ! -e $WORK_DIR/read-attempt ]] ;;
                fifo) [[ -p $STATE_FILE && ! -e $WORK_DIR/read-attempt ]] ;;
                *) [[ -f $WORK_DIR/read-attempt ]]; cmp -s "$STATE_FILE" "$WORK_DIR/expected-state" ;;
            esac
            cmp -s "$backup" "$WORK_DIR/expected-backup"
            [[ ! -e $_UNINSTALL_PENDING && -L $SHORTCUT ]]
            cmp -s ./xray_2go.sh "$SELF_DEST"
            cmp -s ./xray_2go.sh "$SELF_DEST.bak"
            [[ $(<"$cert/fullchain.pem") == cert && $(<"$cert/privkey.pem") == key &&
               $(<"$CONFIG_FILE") == config && -f $PLUGIN_DIR/argo.sh ]]
        '''.replace('set -e', f'set -e\ndamage={damage}', 1))
        assert cp.returncode == 0, (damage, cp.returncode, cp.stdout)


def test_uninstall_retries_failed_firewall_and_preserves_external_files():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR" "$(dirname "$SELF_DEST")" "$HOME/.cloudflared"
        printf '%s\n' 'ufw:39091/tcp' > "$_FW_RULES_FILE"
        cp ./xray_2go.sh "$SELF_DEST"
        printf fixture > "$CONFIG_FILE"
        printf external > "$HOME/.cloudflared/independent.json"
        printf external > "$WORK_DIR/imported.pem"
        _G_INIT_SYS=openrc
        rc-service() { return 1; }
        mkdir -p "$PLUGIN_DIR" "$_CERT_DIR/issued.fixture.invalid"
        printf '# xray-2go plugin: argo\n' > "$PLUGIN_DIR/argo.sh"
        printf '# independent plugin\n' > "$PLUGIN_DIR/custom.sh"
        printf managed > "$_CERT_DIR/issued.fixture.invalid/fullchain.pem"
        printf managed > "$_CERT_DIR/issued.fixture.invalid/privkey.pem"
        st_init || exit 1
        st_set '.cforigin += {acme_method:"dns_cf_token",domain:"issued.fixture.invalid",cert:($dir+"/fullchain.pem"),key:($dir+"/privkey.pem")}' \
            --arg dir "$_CERT_DIR/issued.fixture.invalid" || exit 1
        st_persist || exit 1
        prompt() { printf -v "$2" y; }
        svc_exec_mut() { return 0; }
        svc_status() { return 1; }
        svc_enabled_status() { return 1; }
        is_systemd() { return 1; }
        ufw() {
            case "$1" in
                status) printf 'Status: active\n'; [[ -n ${deleted:-} ]] || printf '39091/tcp ALLOW IN Anywhere\n' ;;
                --force) [[ $2 == delete && -n ${retry:-} ]] || return 1; deleted=1 ;;
            esac
            return 0
        }
        if module_xray_uninstall; then exit 1; fi
        grep -qx 'ufw:39091/tcp' "$_FW_RULES_FILE" || exit 1
        [[ -f $SELF_DEST && -f $CONFIG_FILE && -f $_UNINSTALL_PENDING ]] || exit 1
        install_plan_validate() { return 0; }
        module_xray_install_core() { touch "$WORK_DIR/unexpected-install"; return 1; }
        if install_execute_current_plan; then exit 1; fi
        [[ ! -e $WORK_DIR/unexpected-install ]] || exit 1
        retry=1
        module_xray_uninstall || exit 1
        [[ ! -e $SELF_DEST && ! -e $_FW_RULES_FILE && ! -e $CONFIG_FILE ]] || exit 1
        [[ -f $HOME/.cloudflared/independent.json && -f $WORK_DIR/imported.pem ]] || exit 1
        [[ -f $PLUGIN_DIR/custom.sh && ! -e $PLUGIN_DIR/argo.sh && ! -d $_CERT_DIR/issued.fixture.invalid ]] || exit 1
    """)
    assert_true(cp.returncode == 0, cp.stdout)


def test_deployment_status_agrees_across_menu_workbench_and_first_deploy():
    out = run_bash(r'''
        source ./xray_2go.sh
        st_init || exit 1
        _G_INIT_SYS=systemd
        unit_present=0 load_state=not-found show_rc=0
        systemctl() {
            case "$*" in
                "is-enabled $_SVC_XRAY"|"is-enabled $_SVC_TUNNEL")
                    printf 'disabled\n'; return 1 ;;
                'is-active --quiet tunnel2go') return 4 ;;
                'is-active --quiet xray2go') return "$query_rc" ;;
                'show --property=ActiveState --value xray2go.service') echo inactive ;;
                'cat xray2go') [[ $unit_present == 1 ]] ;;
                'show --property=LoadState --value xray2go.service')
                    printf '%s\n' "$load_state"
                    return "$show_rc" ;;
                *) return 99 ;;
            esac
        }
        rc-service() { [[ $1 != tunnel2go ]] || return 1; [[ $* == 'xray2go status' ]] && return "$query_rc"; return 99; }
        rc-update() {
            case "$*" in
                'show default') printf 'fixture-peer | default\n' ;;
                *) return 99 ;;
            esac
        }
        preset_apply_reality_tcp_default() { :; }
        install_plan_validate() { :; }
        module_xray_install_core() { printf 'INSTALL_ATTEMPT=%s\n' "$case_name"; return 1; }
        observe() {
            local status_rc=0 status
            _menu_collect_status
            status=$(module_status_action xray) || status_rc=$?
            printf '%s: menu=%s status=%s rc=%s workbench=%s\n' \
                "$case_name" "$_MENU_STATE" "$status" "$status_rc" "$(_xray_runtime_status)"
            cli_install || :
        }
        case_name=systemd_unknown query_rc=1; observe
        case_name=systemd_running query_rc=0; observe
        case_name=systemd_absent query_rc=4; observe
        case_name=systemd_unit_only unit_present=1; observe
        case_name=systemd_v252_absent query_rc=3 unit_present=0; observe
        case_name=systemd_v252_loaded load_state=loaded; observe
        case_name=systemd_v252_failed_query load_state=not-found show_rc=1; observe
        case_name=systemd_v252_empty_query load_state='' show_rc=0; observe
        mkdir -p "$WORK_DIR" || exit 1
        touch "$CONFIG_FILE" || exit 1
        case_name=systemd_v252_config_only load_state=not-found; observe
        rm "$CONFIG_FILE" || exit 1
        _G_INIT_SYS=openrc
        case_name=openrc_absent query_rc=1; observe
        mkdir -p "$_SVC_OPENRC_DIR"
        ln -s missing "$_SVC_OPENRC_DIR/$_SVC_XRAY"
        case_name=openrc_unknown; observe
        case_name=openrc_stopped query_rc=3; observe
    ''')
    assert re.findall(r'^INSTALL_ATTEMPT=(.*)$', out, re.MULTILINE) == [
        'systemd_absent', 'systemd_v252_absent', 'openrc_absent',
    ], out
    for case, status, label, rc in [
        ('systemd_unknown', 'unknown', 'unknown', 4),
        ('systemd_running', 'running', 'running', 0),
        ('systemd_absent', 'uninstalled', 'not installed', 2),
        ('systemd_unit_only', 'stopped', 'stopped', 1),
        ('systemd_v252_absent', 'uninstalled', 'not installed', 2),
        ('systemd_v252_loaded', 'stopped', 'stopped', 1),
        ('systemd_v252_failed_query', 'unknown', 'unknown', 4),
        ('systemd_v252_empty_query', 'unknown', 'unknown', 4),
        ('systemd_v252_config_only', 'stopped', 'stopped', 1),
        ('openrc_absent', 'uninstalled', 'not installed', 2),
        ('openrc_unknown', 'unknown', 'unknown', 4),
        ('openrc_stopped', 'stopped', 'stopped', 1),
    ]:
        assert f'{case}: menu={status} status={label} rc={rc} workbench={label}' in out, out


def test_first_deploy_rejects_existing_or_stale_plan_before_install_core():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        st_init || exit 1
        st_persist || exit 1
        _G_INIT_SYS=openrc
        svc_exec() { [[ $1 == status ]] && return 1; return 0; }
        preset_apply_reality_tcp_default() { return 0; }
        install_plan_validate() { return 0; }
        module_xray_install_core() { printf 'UNEXPECTED_INSTALL\n'; return 1; }
        printf 'existing config' > "$CONFIG_FILE"
        if cli_install; then exit 1; fi
        [[ $(<"$CONFIG_FILE") == 'existing config' ]] || exit 1
        rm -f -- "$CONFIG_FILE"
        (st_set '.ports.reality = 39091' && st_persist) || exit 1
        if cli_install; then exit 1; fi
    """)
    assert_true(cp.returncode == 0 and "UNEXPECTED_INSTALL" not in cp.stdout, cp.stdout)
    assert 'Xray-2go 已安装' in cp.stdout and '状态已被其他会话修改' in cp.stdout, cp.stdout


def test_binary_alone_does_not_block_first_deploy():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        mkdir -p "$(dirname "$XRAY_BIN")" || exit 1
        printf 'binary fixture' > "$XRAY_BIN"
        chmod +x "$XRAY_BIN"
        is_systemd() { return 1; }
        if check_xray_install; then exit 1; fi
    """)
    assert_true(cp.returncode == 0, cp.stdout)


def test_first_deploy_refresh_failure_keeps_reusable_binary():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init || exit 1
        mkdir -p "$(dirname "$XRAY_BIN")" || exit 1
        printf 'binary fixture' > "$XRAY_BIN"
        chmod +x "$XRAY_BIN"
        _G_INIT_SYS=openrc
        svc_exec() { [[ $1 == status ]] && return 1; return 0; }
        platform_preflight() { return 0; }
        install_plan_validate() { return 0; }
        plugin_refresh_runtime() { printf 'REFRESH_FAILED\n'; return 1; }
        if install_execute_current_plan; then exit 1; fi
        [[ -x $XRAY_BIN && ! -e $CONFIG_FILE ]] || exit 1
    """)
    assert_true(cp.returncode == 0 and 'REFRESH_FAILED' in cp.stdout, cp.stdout)


def test_install_plan_rejects_unconfigured_argo():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        plugin_refresh_runtime || exit 1
        install_plan_validate
    """)
    assert_true(cp.returncode != 0, "an enabled but unconfigured Argo plan must fail validation")
    assert_true("Argo" in cp.stdout and ("域名" in cp.stdout or "token" in cp.stdout), "Argo validation should explain the missing configuration")


def test_install_menu_defers_links_and_client_confirmation():
    run_bash(r"""
        source ./xray_2go.sh
        install_plan_validate() { :; }
        _transaction_run() { :; }
        cforigin_print_cloudflare_hint() { :; }
        prompt() { touch "$X2G_TEST_ROOT/prompted"; return 1; }
        config_print_nodes() { touch "$X2G_TEST_ROOT/printed"; }
        install_execute_current_plan menu || exit 1
        [[ ! -e $X2G_TEST_ROOT/prompted && ! -e $X2G_TEST_ROOT/printed ]]
    """)


def test_install_completion_only_reports_success_after_core_commit():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        _G_INIT_SYS=openrc
        svc_exec() { [[ $1 == status ]] && return 1; return 0; }
        install_plan_validate() { return 0; }
        module_xray_install_core() { printf 'CORE_FAILED\n'; return 1; }
        if install_execute_current_plan; then exit 1; fi
        module_xray_install_core() { echo 'state committed'; }
        config_print_nodes() { return 0; }
        cforigin_print_cloudflare_hint() { :; }
        prompt() { printf -v "$2" 'y'; }
        install_execute_current_plan interactive
    ''')
    assert_true(cp.returncode == 0, cp.stdout)
    assert_true('CORE_FAILED' in cp.stdout and cp.stdout.count('安装完成，服务已启动') == 1, cp.stdout)
    assert_true(cp.stdout.index('state committed') < cp.stdout.index('安装完成，服务已启动'), cp.stdout)
    assert_true('客户端连接已由你确认' in cp.stdout, cp.stdout)


def test_wizard_default_previews_ports_before_confirming_install():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        _PLUGIN_REGISTRY=(reality)
        _plg_reality_ports() { port_of reality; }
        _plg_reality_link() { :; }
        _plg_reality_inbound() { :; }
        port_mgr_in_use() { return 1; }
        clear() { :; }
        install_execute_current_plan() { echo 'install invoked'; }
        prompt() {
            case "$1" in
                请选择部署方案*) printf -v "$2" '' ;;
                选择工作台操作*) printf -v "$2" '' ;;
                *) return 1 ;;
            esac
        }
        install_wizard_menu
    ''')
    assert_true(out.index('443/tcp') < out.index('install invoked'), out)


def test_apt_dependency_retries_with_refreshed_index():
    out = run_bash(r'''
        source ./xray_2go.sh
        refreshed=0
        find() { return 0; }
        apt-get() {
            case "$1" in
                install)
                    printf '%s
' 'apt install' >&2
                    if [ "$refreshed" = 0 ]; then
                        printf '%s\n' 'E: fixture package download returned 404' >&2
                        return 100
                    fi
                    fixture_dependency() { :; }
                    ;;
                update)
                    printf '%s\n' 'apt update' >&2
                    refreshed=1
                    ;;
                *) return 2 ;;
            esac
        }
        platform_pkg_require fixture_dependency || exit 1
        platform_pkg_require fixture_dependency
    ''')
    assert_true('E: fixture package download returned 404' in out, out)
    assert_true(out.count('apt install') == 2 and out.count('apt update') == 1, out)
    assert_true(out.count('fixture_dependency 已就绪') == 1, out)


def test_minimal_startup_alpine_mktemp_suffix():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        export TMPDIR="$X2G_TEST_ROOT/probe"
        mkdir -p "$TMPDIR"
        mode=busybox
        command() {
            if [[ $1 == -v ]]; then
                case $2 in apt-get|dnf|yum) return 1 ;; esac
            fi
            builtin command "$@"
        }
        mktemp() {
            [[ $mode != broken ]] || return 1
            [[ $mode == ready || $1 != *.json ]] || return 1
            builtin command mktemp "$@"
        }
        apk() {
            [[ $* == "add --no-cache coreutils" ]] || exit 81
            echo install >>"$X2G_TEST_ROOT/calls"
            case $mode in
                busybox) mode=ready ;;
                fail) return 1 ;;
            esac
        }
        platform_preflight
        platform_preflight
        [[ $mode == ready && $(wc -l <"$X2G_TEST_ROOT/calls") == 1 ]]
        [[ -z $(ls -A "$TMPDIR") ]]
        for mode in fail unchanged; do
            if platform_preflight; then exit 82; fi
        done
        [[ $(wc -l <"$X2G_TEST_ROOT/calls") == 3 ]]
        mode=broken
        if platform_preflight; then exit 83; fi
        mode=busybox
        if ( _update_control=handoff; platform_preflight ); then exit 84; fi
        if ( is_standalone(){ return 0; }; platform_preflight ); then exit 85; fi
        [[ $(wc -l <"$X2G_TEST_ROOT/calls") == 3 ]]
    """)


def test_minimal_startup_flock_bootstrap():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        command() {
            if [[ $1 == -v ]]; then
                case $2 in flock) return 1 ;; apk) return 0 ;; esac
            fi
            builtin command "$@"
        }
        platform_pkg_require() { echo "$*"; }
        [[ $(_require_flock) == 'cmd:flock flock' ]]
        _update_control=handoff
        if _require_flock; then exit 1; fi
    ''')


def test_lightweight_state_roundtrip():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        jq() { echo 1 >> "$HOME/count"; command jq "$@"; }
        mkdir -p "$HOME"
        st_init
        [[ $(wc -l < "$HOME/count") -le 6 ]]
        : > "$HOME/count"
        install_plan_reset_defaults
        [[ $(wc -l < "$HOME/count") -le 5 ]]
        command jq -e --argjson defaults "$_STATE_DEFAULT" 'del(.uuid) == ($defaults | del(.uuid) | .argo.enabled=false)' <<< "$_G_STATE"
        _G_STATE='{"ports":{"extra":2000},"extra":{"foo":1},"argo":{"port":"0456"},"http":{"port":"65536"},"xpad":{"enabled":false},"cforigin":{"origin_tls":false}}'
        _st_normalize_schema
        command jq -e '.ports.argo==456 and .ports.http==1081 and .ports.extra==2000 and .extra.foo==1 and .xpad.ff==false and .cforigin.origin_tls==false' <<< "$_G_STATE"
    ''')


def test_lightweight_wizard_initializes_once():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        n=0
        install_plan_reset_defaults() { ((++n)); }
        prompt() { _c=1; }
        preset_apply_reality_tcp_default() { install_plan_reset_defaults; }
        _workpage() { :; }
        _pause() { :; }
        install_wizard_menu
        [[ $n == 1 ]]
    ''')


def test_lightweight_plugin_reuse():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        plugin_install_builtins
        before=$(stat -c '%i' "$PLUGIN_DIR"/*.sh)
        plugin_install_builtins
        [[ $(stat -c '%i' "$PLUGIN_DIR"/*.sh) == "$before" ]]
    ''')


def test_lightweight_stage_releases_zip():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        platform_detect_arch() { _G_ARCH_XRAY=64; }
        _xray_download_from_mirrors() { echo dummy > "$2"; }
        curl() { echo "SHA2-256= $(sha256sum "$WORK_DIR/Xray-linux-64.zip" | cut -d' ' -f1)"; }
        unzip() { echo binary; }
        _xray_binary_tag() { echo v1.2.3; }
        _xray_health_check() { :; }
        _xray_stage_release v1.2.3 "$WORK_DIR"
        [[ ! -e $WORK_DIR/Xray-linux-64.zip && -x $WORK_DIR/xray ]]
    ''')


def test_lightweight_clock_and_acme_packages():
    clock = TEXT.split('platform_fix_time_sync() {', 1)[1].split('\n}', 1)[0]
    assert 'install -y' not in clock and 'enable --now' not in clock
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$HOME/.acme.sh"
        touch "$HOME/.acme.sh/acme.sh"; chmod +x "$HOME/.acme.sh/acme.sh"
        platform_pkg_require() { echo "$1"; }
        [[ $(acme_install example@example.org) == $'openssl\ncurl' ]]
        [[ $(acme_install example@example.org http01) == $'openssl\ncurl\nsocat' ]]
    ''')


def test_lightweight_identical_secret_and_config():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        for fn in atomic_write_with_backup atomic_write_secret_with_backup; do
            file="$WORK_DIR/$fn"
            "$fn" "$file" abc
            id=$(stat -c %i "$file")
            "$fn" "$file" abc
            [[ $(stat -c %i "$file") == "$id" ]]
            ! compgen -G "$file.*.bak"
            "$fn" "$file" def
            compgen -G "$file.*.bak"
        done
    ''')


def test_lightweight_doctor_resources():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR" "$_X2G_ROOT/proc/123" "$_X2G_ROOT/proc/234"
        printf 'MemTotal: 262144 kB\nMemAvailable: 65536 kB\n' > "$_X2G_ROOT/proc/meminfo"
        touch "$XRAY_BIN"
        ln -s "$XRAY_BIN" "$_X2G_ROOT/proc/123/exe"
        echo 'VmRSS: 20480 kB' > "$_X2G_ROOT/proc/123/status"
        echo '123 (xray) S 1 1 1 0 0 0 0 0 0 0 150 50' > "$_X2G_ROOT/proc/123/stat"
        getconf() { echo 100; }
        echo 'VmRSS: 99999 kB' > "$_X2G_ROOT/proc/234/status"
        echo 'private-token' > "$_X2G_ROOT/proc/123/cmdline"
        _doctor_resources
    ''')
    assert '256 MiB' in out and '64 MiB' in out and 'Xray RSS 20 MiB' in out
    assert 'private-token' not in out and '99999' not in out and 'CPU 2.0 s' in out


def test_lightweight_random_source_and_busybox():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        command() {
            if [[ $1 == -v && ( $2 == openssl || $2 == xxd ) ]]; then return 1; fi
            builtin command "$@"
        }
        [[ $(crypto_gen_reality_sid) =~ ^[0-9a-f]{16}$ ]]
        [[ $(crypto_gen_trojan_password) =~ ^[0-9a-f]{32}$ ]]
        od() { echo 'a3'; }
        if crypto_gen_reality_sid; then exit 1; fi
        if crypto_gen_trojan_password; then exit 1; fi
        flock() { return 1; }
        if _require_flock; then exit 1; fi
    ''')


def test_optional_dependency_failure_does_not_abort_preflight():
    out = run_bash(r'''
        source ./xray_2go.sh
        command() {
            if [ "$1" = '-v' ] && [ "$2" = xxd ]; then return 1; fi
            if [ "$1" = '-v' ] && [ "$2" = apt-get ]; then return 0; fi
            builtin command "$@"
        }
        curl() { :; }
        unzip() { :; }
        jq() { :; }
        apt-get() { touch "$HOME/attempted"; return 100; }
        mkdir -p "$HOME"; platform_preflight
        [[ ! -e $HOME/attempted ]]
    ''')
    assert_true('attempted' not in out and '依赖预检通过' in out, out)


def test_required_dependency_failure_stops_before_state_setup():
    cp = run_bash_result(r'''
        source ./xray_2go.sh
        check_root() { :; }
        platform_detect_os() { :; }
        platform_detect_init() { :; }
        platform_detect_arch() { :; }
        platform_pkg_require() {
            printf 'dependency=%s\n' "$1"
            [ "$1" != jq ]
        }
        st_init() { printf '%s\n' 'state setup called'; }
        main
    ''')
    assert_true(cp.returncode != 0, cp.stdout)
    assert_true('dependency=jq' in cp.stdout, cp.stdout)
    assert_true('dependency=unzip' not in cp.stdout and 'dependency=curl' not in cp.stdout and 'state setup called' not in cp.stdout, cp.stdout)


def test_managed_web_templates_and_ownership():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        mkdir -p "$WORK_DIR" "$_SVC_OPENRC_DIR" "$_SVC_SYSTEMD_DIR"
        _G_INIT_SYS=openrc
        _web_config site.example.com 8443 > "$_WEB_CONF"
        grep -q 'listen 127.0.0.1:8443 ssl' "$_WEB_CONF"
        grep -q 'ssl_protocols TLSv1.3' "$_WEB_CONF"
        if grep -E 'include |listen .*0.0.0.0|/etc/nginx' "$_WEB_CONF"; then exit 1; fi
        if _web_config 'bad;include' 8443 || _web_config site.example.com 70000; then exit 1; fi
        _svc_tpl_web_openrc > "$_SVC_OPENRC_DIR/$_SVC_WEB"
        sh -n "$_SVC_OPENRC_DIR/$_SVC_WEB"
        _uninstall_service_is_managed "$_SVC_WEB"
        _svc_tpl_web_systemd | grep -Fq "ExecStart=$_WEB_BIN -p"
        _web_owned site.example.com 8443
        echo custom >> "$_WEB_CONF"
        if _web_owned site.example.com 8443; then exit 1; fi
        echo custom >> "$_SVC_OPENRC_DIR/$_SVC_WEB"
        if _uninstall_service_is_managed "$_SVC_WEB"; then exit 1; fi
    ''')


def test_managed_web_transaction_service_rollback():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_persist
        _G_INIT_SYS=openrc
        mkdir -p "$_SVC_OPENRC_DIR"
        _uninstall_service_is_managed() { [[ -f "$_SVC_OPENRC_DIR/$1" ]] || return 2; }
        svc_status() { [[ -f "$TMPDIR/$1.running" ]]; }
        svc_enabled_state() { if [[ -f "$TMPDIR/$1.enabled" ]]; then echo enabled; else echo disabled; fi; }
        svc_exec_mut() {
            [[ $2 == "$_SVC_WEB" ]] || return 1
            case $1 in
                stop) rm -f "$TMPDIR/$2.running" ;;
                disable) rm -f "$TMPDIR/$2.enabled" ;;
                start) touch "$TMPDIR/$2.running" ;;
                enable) touch "$TMPDIR/$2.enabled" ;;
            esac
        }
        mutate() {
            _web_snapshot create || return 1
            echo new > "$_WEB_CONF"
            echo unit > "$_SVC_OPENRC_DIR/$_SVC_WEB"
            svc_exec_mut enable "$_SVC_WEB"
            svc_exec_mut start "$_SVC_WEB"
            touch "$TMPDIR/changed"
            return 1
        }
        if _transaction_run web mutate; then exit 1; fi
        [[ -f "$TMPDIR/changed" && ! -e "$_WEB_CONF" && ! -e "$_SVC_OPENRC_DIR/$_SVC_WEB" ]]
        [[ ! -e "$TMPDIR/$_SVC_WEB.running" && ! -e "$TMPDIR/$_SVC_WEB.enabled" ]]
        echo foreign > "$_WEB_CONF"
        if _transaction_run web mutate; then exit 1; fi
        [[ $(cat "$_WEB_CONF") == foreign ]]
    ''')


def test_managed_web_debian_extract_and_checksum():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        mkdir -p "$WORK_DIR"
        apt-cache() {
            if [[ $1 == policy ]]; then echo ' Candidate: 1.0'; else echo "SHA256: $digest"; fi
        }
        apt-get() { [[ $1 == download && $2 == nginx=1.0 ]] && printf pkg > nginx.deb; }
        dpkg-deb() {
            [[ $1 == -x ]] || return 1
            mkdir -p "$3/usr/sbin"
            printf '#!/bin/sh\nexit 0\n' > "$3/usr/sbin/nginx"
            chmod 755 "$3/usr/sbin/nginx"
        }
        digest=$(printf bad | sha256sum); digest=${digest%% *}
        if _web_deb_binary "$WORK_DIR/result"; then exit 1; fi
        [[ ! -e "$WORK_DIR/result" ]]
        digest=$(printf pkg | sha256sum); digest=${digest%% *}
        _web_deb_binary "$WORK_DIR/result"
        [[ -x "$WORK_DIR/result" ]]
    ''')


def test_managed_web_create_remove_and_restore():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=false | .reality.enabled=true | .reality.pvk="fixture"'
        st_persist
        _G_INIT_SYS=openrc
        mkdir -p "$_SVC_OPENRC_DIR"
        rc-service() { return 1; }
        svc_status() { [[ -f "$TMPDIR/$1.running" ]]; }
        svc_enabled_state() { if [[ -f "$TMPDIR/$1.enabled" ]]; then echo enabled; else echo disabled; fi; }
        svc_exec_mut() {
            [[ $2 == "$_SVC_WEB" ]] || return 1
            case $1 in
                stop) rm -f "$TMPDIR/$2.running" ;;
                disable) rm -f "$TMPDIR/$2.enabled" ;;
                start) touch "$TMPDIR/$2.running" ;;
                enable) touch "$TMPDIR/$2.enabled" ;;
            esac
        }
        svc_verify_health() { svc_status "$1"; }
        _commit_inner() { st_persist; }
        _web_hook_available() { :; }
        _web_prepare_binary() { :; }
        port_mgr_in_use() { [[ $1 != 8443 && $1 != 80 ]]; }
        acme_issue_http01_to_state() {
            [[ $1 == web && $2 == site.example.com ]] || return 1
            st_set '.web.domain=$domain | .web.acme_method="http01"' --arg domain "$2"
        }
        _reality_site_probe() { [[ $1 == site.example.com && $2 == 8443 ]] && svc_status "$_SVC_WEB"; }
        _backup_local
        prompt() { read -r "$2"; }
        _reality_site_menu 1 <<< $'4\nsite.example.com\n8443\nuser@domain.test\nn'
        [[ ! -e "$_WEB_CONF" && -z $(st_get '.web') ]]
        _reality_site_menu 1 <<< $'4\nsite.example.com\n8443\nuser@domain.test\ny'
        _web_owned site.example.com 8443
        [[ $(st_get '.reality.site_port') == 8443 && $(st_get '.web.port') == 8443 ]]
        if _restore_local_read || _reality_site_apply 1 other.example.com ""; then exit 1; fi
        _backup_local
        svc_exec() { [[ $1 == status ]] && svc_status "$2"; }
        _commit_inner() { st_persist && touch "$TMPDIR/attempted"; return 1; }
        if _transaction_run remove _web_remove; then exit 1; fi
        [[ -f "$TMPDIR/attempted" && $(st_get '.web.port') == 8443 ]]
        _web_owned site.example.com 8443
        svc_status "$_SVC_WEB"
        [[ $(svc_enabled_state "$_SVC_WEB") == enabled ]]
        _commit_inner() { st_persist; }
        _transaction_run remove _web_remove
        [[ ! -e "$_WEB_CONF" && ! -e "$_SVC_OPENRC_DIR/$_SVC_WEB" ]]
        [[ $(st_get '.reality.pvk') == fixture && -z $(st_get '.web') && -z $(st_get '.reality.site_port') ]]
        if _restore_local_read; then exit 1; fi
    ''', timeout=45)


def test_managed_web_renewal_restarts_only_owned_active_site():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        _renew_domain=site.example.com
        _register=0
        _TXN_PRE_XRAY_ACTIVE=0
        _cert_artifacts=("$_CERT_DIR/$_renew_domain/fullchain.pem" "$_CERT_DIR/$_renew_domain/privkey.pem")
        st_set '.web={domain:$d,port:8443,acme_method:"http01",cert:$c,key:$k} | .reality.sni=$d | .reality.site_port=8443' \
            --arg d "$_renew_domain" --arg c "${_cert_artifacts[0]}" --arg k "${_cert_artifacts[1]}"
        st_persist
        _renew_certificate_check
        _web_snapshot() { _TXN_WEB_ACTIVE=$active; }
        _cert_publish_pair() { echo publish >> "$TMPDIR/events"; }
        svc_exec_mut() { echo "$*" >> "$TMPDIR/events"; }
        svc_verify_health() { [[ $1 == "$_SVC_WEB" ]]; }
        _reality_site_check() { echo check >> "$TMPDIR/events"; }
        active=0
        _renew_certificate_apply
        active=1
        _renew_certificate_apply
        [[ $(cat "$TMPDIR/events") == $'publish\npublish\nrestart xray2go-web\ncheck' ]]
    ''')


def test_managed_web_uninstall_checks_files_and_resumes():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        _G_INIT_SYS=openrc
        rc-service() { return 1; }
        _svc_stop_and_disable() { echo "$1" >> "$TMPDIR/stops"; }
        fw_force_cleanup() { :; }
        lifecycle_rollback_sysctl() { :; }
        lifecycle_rollback_hosts() { :; }
        st_init
        st_set '.web={domain:"site.example.com",port:8443}'
        st_persist
        mkdir -p "$_SVC_OPENRC_DIR"
        _svc_tpl_web_openrc > "$_SVC_OPENRC_DIR/$_SVC_WEB"
        echo custom > "$_WEB_CONF"
        if _module_xray_uninstall_locked; then exit 1; fi
        [[ -e "$STATE_FILE" && -e "$_WEB_CONF" && ! -e "$TMPDIR/stops" ]]
        _web_config site.example.com 8443 > "$_WEB_CONF"
        rm() {
            if [[ $* == *"$_WEB_CONF"* ]]; then return 1; fi
            command rm "$@"
        }
        if _module_xray_uninstall_locked; then exit 1; fi
        [[ -e "$STATE_FILE" && -e "$_UNINSTALL_PENDING" && ! -e "$_SVC_OPENRC_DIR/$_SVC_WEB" ]]
        unset -f rm
        _module_xray_uninstall_locked
        [[ ! -e "$STATE_FILE" && ! -e "$_WEB_CONF" && ! -e "$_UNINSTALL_PENDING" ]]
        [[ $(cat "$TMPDIR/stops") == "$_SVC_WEB" ]]
    ''', timeout=35)


def test_managed_web_failed_issuance_keeps_destination_unused():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        port_mgr_in_use() { return 1; }
        acme_install() { :; }
        acme_issue_with_ca_fallback() { touch "$TMPDIR/attempt"; return 1; }
        if acme_issue_http01_to_state web site.example.com user@domain.test; then exit 1; fi
        [[ -f "$TMPDIR/attempt" && ! -e "$_CERT_DIR/site.example.com" ]]
    ''')


def test_reality_site_shared_targets_and_private_port():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        plugin_refresh_runtime
        st_set '.argo.protocol="xhttp" | .argo.domain="tunnel.example.com" |
            .argo.xhttp.split={"port":28443} | .reality.enabled=true |
            .reality.sni="site.example.com" | .reality.pvk="fixture" | .reality.sid="0123456789abcdef"'
        check_targets() {
            config_build_inbounds | jq -e --arg t "$1" '
              [.[] | .streamSettings.realitySettings | objects] |
              length==2 and all(.[]; (.target // .dest)==$t and .serverNames==["site.example.com"])' >/dev/null
        }
        check_targets site.example.com:443
        st_set '.reality.site_port=8443'
        for net in tcp xhttp; do
            st_set '.reality.network=$n' --arg n "$net"
            check_targets 127.0.0.1:8443
        done
        rules=$(fw_desired_rules)
        grep -qx 28443/tcp <<< "$rules"
        if grep -qx 8443/tcp <<< "$rules"; then exit 1; fi
        for value in '0' '65536' '1.5' '"8443"' 'false'; do
            st_set '.reality.site_port=$p' --argjson p "$value"
            if _reality_site_port >/dev/null 2>&1; then exit 1; fi
        done
        for value in 443 28443 18888; do
            st_set '.reality.site_port=$p' --argjson p "$value"
            if config_build_inbounds >/dev/null 2>&1; then exit 1; fi
        done
    ''', timeout=55)


def test_reality_site_legacy_restore_clears_port():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        st_persist
        _backup_local
        st_set '.reality.site_port=8443 | .reality.sni="site.example.com"'
        _restore_local_read
        jq -e '.reality | has("site_port") | not' <<< "$_G_STATE"
        before=$_G_STATE
        jq '.state.reality.site_port=8443 | del(.state.reality.sni)' "$_LOCAL_BACKUP" > "$TMPDIR/bad"
        cat "$TMPDIR/bad" > "$_LOCAL_BACKUP"
        if _restore_local_read; then exit 1; fi
        [[ $_G_STATE == "$before" ]]
    ''')


def test_reality_site_https_probe_is_local_and_redacted():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        curl() {
            [[ $1 == -q && $* == *"--noproxy *"* && $* == *"--tlsv1.3"* &&
               $* == *"--connect-to site.example.com:443:127.0.0.1:8443"* &&
               $* == *"https://site.example.com/"* && $* != *"--insecure"* &&
               $* != *"--location"* ]] || exit 45
            echo private-token >&2
            printf '%s' "$response"
        }
        response=200
        _reality_site_probe site.example.com 8443
        response=503
        if _reality_site_probe site.example.com 8443; then exit 1; fi
        curl() { touch "$TMPDIR/unexpected"; }
        for domain in localhost 127.0.0.1 'a..b' 'a.example/evil' 'user@host.test' $'good.test\nbad'; do
            if _reality_site_probe "$domain" 8443; then exit 1; fi
        done
        [[ ! -e "$TMPDIR/unexpected" ]]
    ''')
    assert 'private-token' not in out


def test_reality_site_workbench_and_checked_changes():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=false | .reality.enabled=true | .reality.pvk="fixture"'
        _reality_site_probe() { [[ $1 == site.example.com && $2 == 8443 ]]; }
        prompt() { read -r "$2"; }
        _pause() { :; }
        unified_menu_reality install <<< "$(_workpage_rows reality install "" | jq -r '.[]|select(.[4]=="5")|.[1]')"$'\n2\nsite.example.com\n8443\n'
        [[ $(st_get '.reality.site_port') == 8443 && $(st_get '.reality.sni') == site.example.com ]]
        before=$_G_STATE
        if install_plan_reality_update_sni <<< bad.example.com; then exit 1; fi
        [[ $_G_STATE == "$before" ]]
        if _reality_site_menu 0 <<< $'2\nsite.example.com\n443'; then exit 1; fi
        [[ $_G_STATE == "$before" ]]
        _reality_site_menu 0 <<< $'1\n'
        [[ -z $(st_get '.reality.site_port') && $(st_get '.reality.sni') == addons.mozilla.org ]]
        [[ $(st_get '.reality.pvk') == fixture ]]
        _transaction_run() { echo "$2" > "$TMPDIR/txn"; shift; "$@"; }
        _commit_inner() { echo applied > "$TMPDIR/applied"; }
        _reality_site_menu 1 <<< $'2\nsite.example.com\n8443'
        [[ -s $TMPDIR/txn && -s $TMPDIR/applied ]]
        before=$_G_STATE
        if module_reality_update_sni <<< expired.example.com; then exit 1; fi
        [[ $_G_STATE == "$before" ]]
        _reality_site_probe() { return 1; }
        if _module_reality_enable_prepare; then exit 1; fi
    ''')


def test_reality_site_doctor_mapped_loopback():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        ss() { echo 'LISTEN 0 8 [::ffff:127.0.0.1]:8443 *:*'; }
        _doctor_site_listeners 8443
        ss() { return 1; }
        netstat() { echo "tcp 0 0 ::ffff:$addr:8443 :::* LISTEN"; }
        addr=127.0.0.1
        _doctor_site_listeners 8443
        addr=192.0.2.1
        [[ $(_doctor_site_listeners 8443) == *非回环* ]]
    ''')


def test_reality_site_doctor_standard_alt_svc():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        curl() { printf 'HTTP/2 200\r\nAlt-Svc: h3=":443"\r\n\r\n200'; }
        _reality_site_probe web.example.test 443 doctor
    ''')


def test_reality_site_doctor_parser_failure():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        curl() { printf 'HTTP/2 200\r\n\r\n200'; }
        awk() { return 2; }
        rc=0; _reality_site_probe web.example.test 8443 doctor || rc=$?
        [[ $rc == 2 ]]
    ''')


def test_reality_site_doctor_partial_listener_query():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        ss() { echo 'LISTEN 0 8 *:8443 *:*'; return 1; }
        netstat() { echo 'tcp 0 0 127.0.0.1:8443 0.0.0.0:* LISTEN'; }
        _doctor_site_listeners 8443
        netstat() { echo 'tcp 0 0 127.0.0.1:8443 0.0.0.0:* LISTEN'; return 1; }
        rc=0; _doctor_site_listeners 8443 || rc=$?; [[ $rc == 2 ]]
    ''')


def test_doctor_is_batching_only_same_protocol():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        echo '{}' > "$STATE_FILE"
        echo '{"inbounds":[{"port":443},{"port":1443},{"port":443,"streamSettings":{"network":"quic"}},{"port":1443,"streamSettings":{"network":"quic"}}]}' > "$CONFIG_FILE"
        platform_detect_init() { :; }
        svc_status() { :; }
        _doctor_resources() { :; }
        _xray_upgrade_test_config() { :; }
        ss() {
            echo "$1" >> "$TMPDIR/calls"
            case $1 in
                *t*) echo 'LISTEN 0 8 127.0.0.1:443 *:*' ;;
                *u*) echo 'UNCONN 0 0 *:1443 *:*' ;;
            esac
        }
        rc=0; _doctor || rc=$?
        [[ $rc == 1 && $(wc -l < "$TMPDIR/calls") == 2 ]]
        ss() { echo 'LISTEN 0 8 *:443 *:*'; return 1; }
        netstat() { return 1; }
        _port_mgr_probe() { return 2; }
        rc=0; _doctor || rc=$?; [[ $rc == 2 ]]
    ''')
    assert 'tcp/443 本机有监听' in out and 'udp/1443 本机有监听' in out
    assert 'tcp/1443 未监听' in out and 'udp/443 未监听' in out


def test_reality_site_doctor_streamed_headers():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        curl() {
            printf 'HTTP/1.1 103 Early Hints\r\nAlt-Svc: h3=":8443"\r\n\r\n'
            printf 'HTTP/2 200\r\nSet-Cookie: private-token\r\n\r\n200'
            return "$curl_rc"
        }
        curl_rc=0
        _reality_site_probe web.example.test 8443 doctor
        curl_rc=28
        rc=0; _reality_site_probe web.example.test 8443 doctor || rc=$?; [[ $rc == 1 ]]
        curl_rc=0
        curl() { printf 'HTTP/2 503\r\n\r\n503'; }
        rc=0; _reality_site_probe web.example.test 8443 doctor || rc=$?; [[ $rc == 1 ]]
        [[ $(_doctor_site_headers 8443 <<< '503') == failed ]]
    ''')
    assert 'private-token' not in out and '未发现非预期' in out


def test_reality_site_doctor_busybox_awk():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        command -v busybox >/dev/null || exit 0
        awk() { busybox awk "$@"; }
        ss() { return 1; }
        netstat() { echo 'tcp 0 0 ::ffff:127.0.0.1:8443 :::* LISTEN'; }
        _doctor_site_listeners 8443
        [[ $(_doctor_listening_ports tcp '443 8443') == 8443 ]]
        curl() { printf 'HTTP/2 200\r\naLt-SvC: h3=":443", h3-29=":8443"\r\n\r\n200'; }
        rc=0; _reality_site_probe web.example.test 8443 doctor || rc=$?
        [[ $rc == 3 ]]
    ''')


def test_reality_site_doctor_scope_and_headers():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=false | .reality.enabled=true | .reality.site_port=8443 | .reality.sni="web.example.com"'
        st_persist
        platform_detect_init() { :; }
        svc_status() { :; }
        _doctor_resources() { :; }
        _xray_upgrade_test_config() { :; }
        echo '{"inbounds":[]}' > "$CONFIG_FILE"
        ss() { printf 'LISTEN 0 8 127.0.0.1:8443 *:*\nLISTEN 0 8 %s:8443 *:*\nLISTEN 0 8 *:18443 *:*\n' "$bind"; }
        curl() {
            [[ $* == *'-D -'* && $* == *'web.example.com:443:127.0.0.1:8443'* ]] || return 1
            echo call >> "$TMPDIR/count"
            printf 'HTTP/2 200\r\nSet-Cookie: private-token\r\n%b\r\n\r\n200' "$headers"
        }
        bind='[::1]'; headers='Alt-Svc: h3=":443"; ma=3600'
        _doctor
        headers='Alt-Svc: clear\r\naLt-sVc: h3=":443", h3-29="private-token:8443"; ma=60'
        rc=0; _doctor || rc=$?; [[ $rc == 1 ]]
        headers=''; bind='[::]'
        rc=0; _doctor || rc=$?; [[ $rc == 1 ]]
        [[ $(wc -l < "$TMPDIR/count") == 3 ]]
        ss() { return 1; }
        netstat() { echo 'tcp 0 0 0.0.0.0:8443 0.0.0.0:* LISTEN'; }
        rc=0; _doctor_site_listeners 8443 || rc=$?; [[ $rc == 1 ]]
        netstat() { return 1; }
        rc=0; _doctor_site_listeners 8443 || rc=$?; [[ $rc == 2 ]]
    ''')
    assert '仅回环' in out and '非回环' in out and '监听范围未确认' in out
    assert 'Alt-Svc 通告后端端口 8443' in out and 'private-token' not in out


def test_reality_site_doctor_reads_only_the_configured_endpoint():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=false | .reality.enabled=true | .reality.site_port=8443 | .reality.sni="web.example.com"'
        st_persist
        cp "$STATE_FILE" "$TMPDIR/before"
        platform_detect_init() { :; }
        svc_status() { :; }
        _doctor_resources() { :; }
        _xray_upgrade_test_config() { :; }
        echo '{"inbounds":[]}' > "$CONFIG_FILE"
        ss() { echo "LISTEN 0 8 127.0.0.1:8443 *:*"; }
        _reality_site_probe() { [[ $1 == web.example.com && $2 == 8443 ]] || exit 44; return "$rc"; }
        for rc in 0 1 2; do
            status=0
            _doctor || status=$?
            [[ $status == "$rc" ]]
        done
        cmp "$STATE_FILE" "$TMPDIR/before"
    ''')
    assert '网站正常' in out and '网站异常' in out and '网站未确认' in out


def test_reality_site_transaction_rollback_and_uninstall():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=false | .reality.enabled=true | .reality.pvk="fixture"'
        st_persist
        echo original > "$CONFIG_FILE"
        svc_status() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_daemon_reload() { :; }
        prompt() { read -r "$2"; }
        _reality_site_probe() { [[ $1 == site.example.com && $2 == 8443 ]]; }
        if _reality_site_menu 0 <<< $'2\nsite.example.com\nkeep'; then exit 1; fi
        _commit_inner() {
            [[ $_TXN_ACTIVE == 1 ]] || return 1
            echo changed > "$CONFIG_FILE"
            st_persist || return 1
            touch "$TMPDIR/applied"
            return 1
        }
        if _reality_site_menu 1 <<< $'2\nsite.example.com\n8443'; then exit 1; fi
        [[ -e "$TMPDIR/applied" && $(cat "$CONFIG_FILE") == original ]]
        [[ $(st_get '.reality.sni') == addons.mozilla.org && -z $(st_get '.reality.site_port') ]]
        jq -e '.reality.pvk=="fixture" and (.reality|has("site_port")|not)' "$STATE_FILE"
        _commit_inner() { st_persist; }
        _reality_site_menu 1 <<< $'2\nsite.example.com\n8443'
        _backup_local
        _reality_site_menu 1 <<< '1'
        _restore_local_read
        [[ $(st_get '.reality.site_port') == 8443 ]]
        _module_disable_commit() { st_persist; }
        module_reality_uninstall
        [[ $(st_get '.reality.sni') == addons.mozilla.org && -z $(st_get '.reality.site_port') ]]
    ''')


def test_argo_xhttp_profiles_and_shared_reality_inbound():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        platform_get_realip() { printf '%s\n' '203.0.113.5'; }
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.domain="argo.example.com" |
            .cfip="edge.example.com" | .cfport=8443 |
            .reality.enabled=true | .reality.sni="target.example.com" | .reality.sid="0123456789abcdef" |
            .reality.pbk="fixture_public_key" | .reality.pvk="fixture_private_key"'
        plugin_refresh_runtime
        links=$(plugin_collect_links argo)
        [[ "$links" == *Argo-XHTTP* && "$links" != *Argo-XHTTP-Split* ]]
        port_mgr_in_use() { return 1; }
        _argo_xhttp_set_profile 0 '{"server":{},"client":{}}'
        links=$(plugin_collect_links argo)
        [[ "$links" != *extra=* ]]
        _argo_xhttp_set_profile 0 '{"server":{"xPaddingBytes":"200-500"},"client":{"xmux":{"maxConcurrency":1}},"split":{"port":28443,"download":{"xhttpSettings":{"extra":{"xmux":{"maxConnections":2}}}}}}'
        config_build_inbounds | jq -e --argjson origin "$(port_of argo)" '
            any(.[]; .port == $origin and .listen == "127.0.0.1" and .streamSettings.xhttpSettings.mode == "auto"
              and .streamSettings.xhttpSettings.extra.xPaddingBytes == "200-500") and
            any(.[]; .port == 28443 and .streamSettings.security == "reality" and .settings.fallbacks[0].dest == ("127.0.0.1:" + ($origin|tostring))) and
            any(.[]; .streamSettings.security == "reality" and .settings.clients[0].flow == "xtls-rprx-vision")' >/dev/null
        fw_desired_rules | grep -qx 28443/tcp
        _argo_xhttp_client_stream split | jq -e '
            .security == "reality" and .realitySettings.password == "fixture_public_key" and
            .xhttpSettings.extra.xmux.maxConcurrency == 1 and
            .xhttpSettings.extra.downloadSettings.security == "tls" and
            .xhttpSettings.extra.downloadSettings.tlsSettings.serverName == "argo.example.com" and
            .xhttpSettings.extra.downloadSettings.xhttpSettings.extra.xPaddingBytes == "200-500" and
            .xhttpSettings.extra.downloadSettings.xhttpSettings.extra.xmux.maxConnections == 2' >/dev/null
        links="$(_argo_xhttp_link normal)"$'\n'"$(_argo_xhttp_link split)"
        [[ "$links" == *Argo-XHTTP-Split* && "$links" != *fixture_private_key* ]]
        printf '%s\n' "$links" | python3 -c '
import json, sys
from urllib.parse import parse_qs, urlsplit
links = [urlsplit(line.strip()) for line in sys.stdin if line.strip()]
normal = next(link for link in links if link.fragment == "Argo-XHTTP")
split = next(link for link in links if link.fragment == "Argo-XHTTP-Split")
ordinary = parse_qs(normal.query)
separated = parse_qs(split.query)
assert "downloadSettings" not in json.loads(ordinary["extra"][0])
assert split.hostname == "203.0.113.5" and split.port == 28443
assert separated["mode"] == ["auto"] and separated["security"] == ["reality"]
assert separated["sni"] == ["target.example.com"] and separated["pbk"] == ["fixture_public_key"]
assert ordinary["security"] == ["tls"] and normal.hostname == "edge.example.com"
assert json.loads(separated["extra"][0])["downloadSettings"]["port"] == 8443
'
        links=$(plugin_collect_links argo)
        [[ $(wc -l <<< "$links") == 2 && "$links" == *':443?'* && "$links" != *':80?'* ]]
        [[ "$links" == *'@203.0.113.5:28443?'*'#Argo-XHTTP-Split' ]]
        st_set '.reality.sid="abcdef"'
        _argo_xhttp_client_stream split | jq -e '.realitySettings.shortId == "abcdef"' >/dev/null
        _argo_xhttp_set_profile 0 '{"split":{"port":28443}}'
        _argo_xhttp_set_profile 0 '{"split":{"port":28443,"download":{"address":"","port":null,"network":null,"security":null,"xhttpSettings":{"path":null}}}}'
        _argo_xhttp_export_json split | jq -e '
            (.settings.vnext[0] | .address == "203.0.113.5" and .port == 28443) and
            (.streamSettings.xhttpSettings.extra.downloadSettings |
                .address == "edge.example.com" and .port == 8443 and .network == "xhttp" and .security == "tls" and
                .xhttpSettings.path == "/argo" and .xhttpSettings.host == "argo.example.com" and
                .tlsSettings.serverName == "argo.example.com" and (has("realitySettings") | not))' >/dev/null
        _argo_xhttp_set_profile 0 '{"split":{"port":28443,"download":{"address":"[2001:db8::5]","port":28444,"xhttpSettings":{"path":"/custom"}}}}'
        _argo_xhttp_export_json split | jq -e '.streamSettings.xhttpSettings.extra.downloadSettings |
            .address == "2001:db8::5" and .port == 28444 and .xhttpSettings.path == "/custom"' >/dev/null
        _argo_xhttp_set_profile 0 '{"split":{"port":28443,"download":{"security":"reality"}}}' && exit 1
        st_set '.argo.xhttp.split.download = {security:"reality",realitySettings:{publicKey:"legacy-key"}}'
        platform_get_realip() { printf '%s\n' '2001:db8::10'; }
        _argo_xhttp_export_json split | jq -e '
            .settings.vnext[0].address == "2001:db8::10" and
            (.streamSettings.xhttpSettings.extra.downloadSettings |
                .address == "edge.example.com" and .security == "tls" and (has("realitySettings") | not))' >/dev/null
        [[ "$(_argo_xhttp_link split)" == *"@[2001:db8::10]:28443?"* ]]
        prompt() { IFS= read -r "$2"; }
        _pause() { :; }
        _xhttp_edit_field argo 0 split.mode '模式' <<< stream-up
        jq -e '.argo.xhttp.split | .mode == "stream-up" and .download == {}' <<< "${_G_STATE}" >/dev/null
        _argo_xhttp_set_profile 0 '{"split":{"port":28443,"mode":"stream-one"}}' && exit 1
        _argo_xhttp_set_profile 0 '{"client":{"xmux":{"maxConcurrency":"1-2","maxConnections":3}}}' && exit 1
        st_set '.reality.enabled=false'
        [[ "$(plugin_collect_links argo)" != *Argo-XHTTP-Split* ]]
        [[ "$(fw_desired_rules)" != *28443/tcp* ]]
        printf '%s\n' 'Argo XHTTP profiles verified'
    ''', timeout=42)
    assert_true('Argo XHTTP profiles verified' in out, out)


def test_argo_transport_changes_reconcile_split_listener():
    output = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.domain="tunnel.fixture.invalid" |
            .argo.token="fixture" | .argo.xhttp={split:{port:28443}} |
            .reality.enabled=true | .reality.pvk="fixture-private" | .reality.pbk="fixture-public" |
            .reality.sid="01234567"'
        st_persist
        plugin_refresh_runtime
        platform_get_realip() { printf 192.0.2.10; }
        _argo_prepare_fixed_tunnel_from_state() { :; }
        svc_apply_tunnel() { :; }
        svc_exec() { return 1; }
        svc_is_enabled() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_exec_mut() { :; }
        svc_verify_health() { :; }
        argo_check_health() { :; }
        config_apply() { config_synthesize > "$CONFIG_FILE"; }
        download_cloudflared() { :; }
        fw_reconcile() { fw_desired_rules > "$_FW_PORTS_FILE"; }
        prompt() { printf -v "$2" '%s' "$choice"; }
        check_split() {
            local present="$1"
            if [ "$present" = yes ]; then
                jq -e 'any(.inbounds[]; .port == 28443)' "$CONFIG_FILE" >/dev/null || exit 1
                grep -qx '28443/tcp' "$_FW_PORTS_FILE" || exit 1
            else
                jq -e 'all(.inbounds[]; .port != 28443)' "$CONFIG_FILE" >/dev/null || exit 1
                if grep -qx '28443/tcp' "$_FW_PORTS_FILE"; then exit 1; fi
            fi
        }
        _commit
        check_split yes
        choice=1
        module_argo_update_protocol
        check_split no
        choice=2
        module_argo_update_protocol
        check_split yes
        module_argo_disable
        check_split no
        module_argo_enable
        check_split yes
        echo ARGO_LISTENER_TRANSITIONS_PASSED
    ''', timeout=60)
    assert 'ARGO_LISTENER_TRANSITIONS_PASSED' in output


def test_argo_xhttp_menu_and_runtime_rollback():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .reality.enabled=true'
        st_persist
        printf '%s' original > "${CONFIG_FILE}"
        _pause() { :; }
        prompt() { IFS= read -r "$2"; }
        port_mgr_in_use() { return 1; }
        _argo_xhttp_menu 0 <<< $'1\n3\n28443\n6\n0'
        st_get '.argo.xhttp' | jq -e '.server == {} and .client == {} and (has("split") | not)' >/dev/null
        _commit_inner() {
            [ "$(st_get '.argo.xhttp.split.port')" = 28443 ] || return 1
            printf '%s' changed > "${CONFIG_FILE}"
            st_persist || return 1
            printf '%s\n' 'simulated commit failure'
            return 1
        }
        if _argo_xhttp_set_profile 1 '{"split":{"port":28443}}'; then exit 1; fi
        [ "$(cat "${CONFIG_FILE}")" = original ]
        [ -z "$(st_get '.argo.xhttp')" ]
        jq -e '.argo.xhttp == null' "${STATE_FILE}" >/dev/null
        printf '%s\n' 'Argo XHTTP rollback verified'
    ''', timeout=35)
    assert_true('simulated commit failure' in out and 'Argo XHTTP rollback verified' in out, out)


def test_argo_xhttp_legacy_and_profile_exports_share_uri_authority():
    run_bash(r"""
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled = true | .argo.protocol = "xhttp" | .argo.auth_protocol = "vless" |
                .argo.domain = "fixture.invalid" | .cfip = "2001:db8::3" | del(.argo.xhttp)'
        plugin_refresh_runtime || exit 1
        legacy=$(_plg_argo_link) || exit 2
        explicit=$(_argo_xhttp_link normal) || exit 3
        [[ $legacy == "$explicit" && $legacy == *@\[2001:db8::3\]:* ]] || exit 4
        _argo_xhttp_export_json normal | jq -e '.settings.vnext[0].address == "2001:db8::3"' >/dev/null || exit 5
        st_set '.cfip = "[2001:db8::3]"'
        [[ $(_plg_argo_link) == "$legacy" ]] || exit 6
        _argo_xhttp_export_json normal | jq -e '.settings.vnext[0].address == "2001:db8::3"' >/dev/null || exit 7
    """)


def test_argo_split_default_preserves_legacy_and_rejects_false_port():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        platform_get_realip() { printf 203.0.113.42; }
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.auth_protocol="vless" |
            .argo.domain="fixture.example.com" | .cfport=8443 |
            .reality.enabled=true | .reality.sni="fixture.example.com" |
            .reality.pbk="fixture-public" | .reality.sid="0123456789abcdef"'
        port_mgr_in_use() { return 1; }
        _argo_xhttp_set_profile 0 '{"split":{"port":28443}}'
        [[ $(st_get '.argo.xhttp.split.mode') == auto ]]
        _argo_xhttp_link split | grep -q '&mode=auto&'
        _argo_xhttp_export_json split | jq -e '.streamSettings.xhttpSettings.mode == "auto"'
        _argo_xhttp_export_mihomo | jq -e '.proxies[0]["xhttp-opts"].mode == "auto"'
        prompt() { IFS= read -r "$2"; }
        _xhttp_edit_field argo 0 split.port '上行端口' <<< 28444
        [[ $(st_get '.argo.xhttp.split.port') == 28444 ]]
        [[ $(st_get '.argo.xhttp.split.mode') == auto ]]
        st_set 'del(.argo.xhttp.split.mode) | .argo.xhttp.split.download.port = false'
        _argo_xhttp_export_json split | jq -e '.streamSettings.xhttpSettings |
            .mode == "packet-up" and .extra.downloadSettings.port == 8443'
        [[ $(st_get '.argo.xhttp.split.download.port') == false ]]
        if _argo_xhttp_set_profile 0 '{"split":{"port":28443,"download":{"port":false}}}'; then exit 51; fi
        _argo_xhttp_set_profile 0 '{"split":{"port":28445}}'
        [[ $(st_get '.argo.xhttp.split.mode') == packet-up ]]
        _argo_xhttp_set_profile 0 null
        _xhttp_edit_field argo 0 split.port '上行端口' <<< 28446
        [[ $(st_get '.argo.xhttp.split.mode') == auto ]]
    ''')


def test_mihomo_export_warns_for_unrepresentable_download_overrides():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        platform_get_realip() { printf 203.0.113.9; }
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.auth_protocol="vless" |
            .argo.domain="edge.example.com" | .cfip="203.0.113.8" | .cfport=8443 |
            .reality.enabled=true | .reality.sni="edge.example.com" |
            .reality.pbk="fixture-public" | .reality.sid="0123456789abcdef"'
        port_mgr_in_use() { return 1; }
        _argo_xhttp_set_profile 0 '{"server":{"xPaddingBytes":"100-200"},"split":{"port":28443,
            "download":{"sockopt":{},"xhttpSettings":{"extra":{"xPaddingBytes":"300-400","xmux":{"maxConnections":2}}}}}}'
        _argo_xhttp_mihomo_warn_differences
        json=$(_argo_xhttp_export_mihomo)
        jq -e '.proxies[0]["xhttp-opts"].mode == "auto"' <<< "$json" >/dev/null
        printf '%s\n' "$json"
    ''')
    assert 'Mihomo 下行没有独立 Padding' in out
    assert 'Mihomo 下行没有独立 sockopt' in out
    assert '下行复用设置需要上行同时提供 reuse-settings' in out
    assert '"proxies"' in out


def test_argo_xhttp_editor_and_selected_exports():
    import json
    from urllib.parse import parse_qs, urlsplit

    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.domain="tunnel.example.com" |
                .xpad.argo=true | .argo.xhttp.client=false |
                .reality.enabled=true | .reality.pbk="fixture-public" |
                .reality.pvk="fixture-private" | .reality.sni="example.com" | .reality.sid="abcd"'
        port_mgr_in_use() { return 1; }
        platform_get_realip() { printf '192.0.2.10\n'; }
        _pause() { :; }
        candidate='{"client":{"xmux":{"maxConcurrency":2,"maxConnections":3}}}'
        fixed='{"mode":"auto","server":{"xPaddingBytes":"128-768"},"client":{"xmux":{"maxConcurrency":2}},"split":{"port":28443,"download":{"xhttpSettings":{"extra":{"xmux":{"maxConnections":5}}}}}}'
        prompt() {
            if [ "$2" = _draft ] && [[ "$1" == '编辑单行 JSON'* ]]; then
                [[ "$#" -eq 3 && -z "$3" ]] || exit 1
                printf 'Advanced input starts empty\n'
            elif [ "$2" = _raw ]; then
                [[ "$#" -eq 3 && -z "$3" ]] || exit 1
            fi
            IFS= read -r "$2"
        }
        _argo_xhttp_menu 0 <<< $'7\n2\n900-100\n128-768\n3\n2\n0\n0'
        jq -e '.argo.xhttp | .server.xPaddingBytes == "128-768" and
            .server.xPaddingObfsMode == true and .client.xmux.maxConnections == 2' <<< "${_G_STATE}" >/dev/null
        _argo_xhttp_menu 0 <<< $'2\n'"$candidate"$'\n'"$fixed"$'\n7\n3\n3\n-\n4\n4\n0\n0'
        _argo_split_menu 0 <<< $'2\nstream-up\n0'
        jq -e '.argo.xhttp | .mode == "auto" and .client.xmux.maxConcurrency == 4 and
            .split.download.xhttpSettings.extra.xmux.maxConnections == 5' <<< "${_G_STATE}" >/dev/null
        plugin_refresh_runtime
        _PLUGIN_REGISTRY=(argo)
        _print_link() { printf '%s\n' "$1"; }
        _menu_nodes argo <<< $'n\n2\n1\n0\n2\n2\n0\n0'
        st_set '.argo.xhttp.split.download.security = "tls" |
            .argo.xhttp.split.download.tlsSettings = {serverName:"down.example.com",alpn:["h2"]}'
        printf 'TLS_DOWN=%s\n' "$(_argo_xhttp_export_mihomo | jq -c .)"
        printf 'Argo editor state verified\n'
    ''', timeout=40)
    assert_true(out.count('Advanced input starts empty') == 2, out)
    for marker in ('server.xPaddingBytes', 'client.xmux.maxConnections', '当前 XHTTP JSON:',
                   'Padding 旧版设置', 'REALITY 上行 TCP 28443', 'Argo editor state verified'):
        assert_true(marker in out, f'Missing {marker}: {out}')
    links = [urlsplit(line) for line in out.splitlines() if line.startswith('vless://')]
    split = next(link for link in links if link.fragment == 'Argo-XHTTP-Split')
    split_extra = json.loads(parse_qs(split.query)['extra'][0])
    decoder = json.JSONDecoder()
    outbound, _ = decoder.raw_decode(out[out.index('{\n  "protocol": "vless"'):])
    assert outbound['streamSettings']['xhttpSettings']['extra'] == split_extra
    expected_public_key = 'fixture-public'
    assert outbound['streamSettings']['realitySettings']['password'] == expected_public_key
    assert parse_qs(split.query)['pbk'] == [expected_public_key]
    assert split.hostname == '192.0.2.10' and split.port == 28443
    assert split_extra['downloadSettings']['security'] == 'tls'
    assert parse_qs(split.query)['mode'] == ['stream-up']
    assert outbound['streamSettings']['xhttpSettings']['mode'] == 'stream-up'
    assert out.count('{\n  "protocol": "vless"') == 1
    assert parse_qs(split.query)['support-x25519mlkem768'] == ['true']
    assert 'support-x25519mlkem768' not in json.dumps(outbound)
    provider, _ = decoder.raw_decode(out[out.index('{\n  "proxies": ['):])
    proxy, = provider['proxies']
    assert proxy['type'] == 'vless' and proxy['network'] == 'xhttp' and proxy['tls'] is True
    assert proxy['server'] == '192.0.2.10' and proxy['port'] == 28443
    assert proxy['servername'] == 'example.com' and proxy['client-fingerprint'] == 'chrome'
    assert proxy['reality-opts'] == {'public-key': expected_public_key, 'short-id': 'abcd',
                                     'support-x25519mlkem768': True}
    xhttp = proxy['xhttp-opts']
    assert xhttp['mode'] == 'stream-up' and xhttp['x-padding-bytes'] == '128-768'
    assert xhttp['reuse-settings']['max-concurrency'] == '4'
    down = xhttp['download-settings']
    assert down == {'server': 'cf.tencentapp.cn', 'port': 443, 'tls': True, 'path': '/argo',
                    'host': 'tunnel.example.com', 'servername': 'tunnel.example.com',
                    'client-fingerprint': 'chrome', 'reuse-settings': {'max-connections': '5'},
                    'reality-opts': {'public-key': ''}}
    tls_output = next(line[9:] for line in out.splitlines() if line.startswith('TLS_DOWN='))
    tls_down = json.loads(tls_output)['proxies'][0]['xhttp-opts']['download-settings']
    assert tls_down['tls'] is True and tls_down['servername'] == 'down.example.com' and tls_down['alpn'] == ['h2']
    assert tls_down['reality-opts'] == {'public-key': ''}
    assert 'fixture-private' not in out


def test_help_runs_before_privileged_setup():
    out = run_bash(r'''
        source ./xray_2go.sh
        check_root() { exit 11; }
        platform_preflight() { exit 12; }
        st_init() { exit 13; }
        plugin_refresh_runtime() { exit 14; }
        main --help
    ''')
    assert_true('xray2go --help' in out, out)


def test_argo_enable_rolls_back_on_start_failure():
    cp = run_bash_result("""
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        st_set '.argo.enabled = false' >/dev/null
        download_cloudflared() { return 0; }
        config_apply() { return 0; }
        svc_apply_tunnel() { return 0; }
        svc_reload_daemon() { return 0; }
        svc_exec_mut() { [ "$1" = "start" ] && return 1; return 0; }
        st_persist() { return 0; }
        fw_reconcile() { return 0; }
        module_argo_enable
        rc=$?
        printf 'module-rc=%s enabled=%s\\n' "$rc" "$(st_get '.argo.enabled')"
        exit 0
    """)
    assert_true("module-rc=0" not in cp.stdout, "Argo start failure must not return success")
    assert_true("enabled=false" in cp.stdout, "Argo state must roll back after start failure")


def test_argo_enable_health_failure_rolls_back():
    cp = run_bash_result("""
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        st_set '.argo.enabled = false' >/dev/null
        download_cloudflared() { return 0; }
        config_apply() { return 0; }
        svc_apply_tunnel() { return 0; }
        svc_reload_daemon() { return 0; }
        svc_exec_mut() { return 0; }
        svc_verify_health() { printf 'health-called\\n'; return 1; }
        st_persist() { return 0; }
        fw_reconcile() { return 0; }
        module_argo_enable
        rc=$?
        printf 'module-rc=%s enabled=%s\\n' "$rc" "$(st_get '.argo.enabled')"
        exit 0
    """)
    assert_true(cp.returncode == 0, f"Argo health rollback probe process failed: {cp.stdout}")
    assert_true("health-called" in cp.stdout, "Argo enable must verify Tunnel health after start")
    assert_true("module-rc=1" in cp.stdout and "enabled=false" in cp.stdout, "health failure must roll back Argo enable")


def test_runtime_argo_enable_restores_cross_artifact_state_after_start_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "${_SVC_SYSTEMD_DIR}"
printf '#!/bin/sh\\n' > "${ARGO_BIN}"
chmod 700 "${ARGO_BIN}"
st_init >/dev/null 2>&1
st_set '.argo.enabled = false' >/dev/null
st_persist >/dev/null 2>&1
printf 'old-config' > "${CONFIG_FILE}"
printf 'old-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service"
printf 'old-env' > "${_ARGO_ENV_FILE}"
printf 'old-tunnel' > "${WORK_DIR}/tunnel.yml"
printf 'nft:1080/tcp\\n' > "${_FW_RULES_FILE}"
printf '1080\\n' > "${_FW_PORTS_FILE}"
_SERVICE_ACTIVE=0
_SERVICE_ENABLED=0
svc_exec() { [ "$1" = status ] && [ "${_SERVICE_ACTIVE}" = 1 ]; }
svc_is_enabled() { [ "${_SERVICE_ENABLED}" = 1 ]; }
svc_enabled_state() { if [[ $_SERVICE_ENABLED == 1 ]]; then printf enabled; else printf disabled; fi; }
config_apply() {
    printf 'new-config' > "${CONFIG_FILE}"
    printf 'iptables:9999/tcp\\n' > "${_FW_RULES_FILE}"
    printf '9999\\n' > "${_FW_PORTS_FILE}"
    return 0
}
svc_apply_tunnel() {
    printf 'new-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service"
    printf 'new-env' > "${_ARGO_ENV_FILE}"
    printf 'new-tunnel' > "${WORK_DIR}/tunnel.yml"
    return 0
}
svc_reload_daemon() { return 0; }
fw_reconcile() { return 0; }
svc_exec_mut() {
    case "$1" in
        enable) _SERVICE_ENABLED=1; return 0 ;;
        disable) _SERVICE_ENABLED=0; return 0 ;;
        start) _SERVICE_ACTIVE=1; return 1 ;;
        stop) _SERVICE_ACTIVE=0; return 0 ;;
    esac
    return 1
}
module_argo_enable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s state=%s config=%s service=%s env=%s tunnel=%s fw=%s ports=%s active=%s enabled=%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.argo.enabled')" \\
    "$(jq -c . "${STATE_FILE}")" \\
    "$(cat "${CONFIG_FILE}")" \\
    "$(cat "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service")" \\
    "$(cat "${_ARGO_ENV_FILE}")" \\
    "$(cat "${WORK_DIR}/tunnel.yml")" \\
    "$(cat "${_FW_RULES_FILE}")" \\
    "$(cat "${_FW_PORTS_FILE}")" \\
    "${_SERVICE_ACTIVE}" "${_SERVICE_ENABLED}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"Argo enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=false state={" in cp.stdout
        and '"enabled":false' in cp.stdout
        and "config=old-config service=old-service env=old-env tunnel=old-tunnel fw=nft:1080/tcp ports=1080 active=0 enabled=0" in cp.stdout,
        f"failed Argo start must restore state, artifacts and service status: {cp.stdout}",
    )


def test_transaction_retains_snapshot_when_restore_fails():
    with XraySandbox() as sandbox:
        for interrupt in ('false', 'true'):
            cp = subprocess.run(
                ['bash', '-lc', r'''
                    source ./xray_2go.sh
                    mkdir -p "${WORK_DIR}"
                    printf 'original\n' > "${CONFIG_FILE}"
                    svc_status() { return 1; }; svc_enabled_state() { printf disabled; }
                    _transaction_restore_files() { return 1; }
                    apply_failure() {
                        printf 'invalid\n' > "${CONFIG_FILE}"
                        if [ "$interrupt" = true ]; then kill -TERM $$; fi
                        return 1
                    }
                    _transaction_run '写入测试' apply_failure
                '''],
                cwd=ROOT,
                env={**sandbox.environment(), 'interrupt': interrupt},
                text=True, capture_output=True, timeout=20, check=False,
            )
            snapshots = sorted((sandbox.root / 'etc/xray2go').glob('.txn_*'))
            assert cp.returncode == (130 if interrupt == 'true' else 1), cp.stderr
            assert len(snapshots) == (2 if interrupt == 'true' else 1), cp.stderr
            for snapshot in snapshots:
                assert snapshot.stat().st_mode & 0o077 == 0
                assert (snapshot / 'files/0').read_text() == 'original\n'
            assert any(str(path).removeprefix(str(sandbox.root)) in cp.stderr for path in snapshots), cp.stderr

        work = sandbox.root / 'etc/xray2go'
        (work / '.txn_unmarked').mkdir()
        (work / '.txn_fake').symlink_to(snapshots[0], target_is_directory=True)
        diagnostic = subprocess.run(
            ['bash', '--noprofile', '--norc', '-c', "source ./xray_2go.sh; _doctor"],
            cwd=ROOT, env=sandbox.environment(), text=True, capture_output=True,
            timeout=20, check=False,
        )
        reports = [line for line in diagnostic.stdout.splitlines() if '事务回滚未完全成功' in line]
        assert len(reports) == 2, reports
        assert all(any(snap.name in line for line in reports) for snap in snapshots)
        assert all((snap / '.rollback_failed').stat().st_mode & 0o077 == 0 for snap in snapshots)
        assert all('original' not in line and 'invalid' not in line for line in reports)
        assert diagnostic.returncode == 1


def test_xray_manual_restart_holds_deployment_lock():
    run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() {
            case "$1" in
                "$_SVC_XRAY") printf enabled ;;
                "$_SVC_TUNNEL") printf disabled ;;
                *) return 2 ;;
            esac
        }
        set -e
        mkdir -p "${WORK_DIR}"
        printf 'config\n' > "${CONFIG_FILE}"
        lock_held() {
            ! flock -n "${_LOCK_FILE}" true
        }
        svc_apply_xray() { lock_held; }
        svc_exec_mut() { [[ "$1" == restart ]] && lock_held; }
        svc_verify_health() { lock_held; }
        module_restart_action xray
        flock -n "${_LOCK_FILE}" true
    ''')


def test_transaction_interrupt_restores_files_and_state():
    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                    (
                "source ./xray_2go.sh\n"
                    "mkdir -p \"${WORK_DIR}\"\n"
                    "printf 'old-config\\n' > \"${CONFIG_FILE}\"\n"
                    "svc_status() { return 1; }; svc_enabled_state() { printf disabled; }\n"
                    "_G_STATE=\"${_STATE_DEFAULT}\"\n"
                    "_st_normalize_schema >/dev/null\n"
                    "st_set '.argo.enabled = false' >/dev/null\n"
                    "st_persist >/dev/null\n"
                    "_interrupt_probe() {\n"
                    "    printf 'new-config\\n' > \"${CONFIG_FILE}\"\n"
                    "    st_set '.argo.enabled = true' >/dev/null\n"
                    "    kill -INT $$\n"
                    "}\n"
                    "_transaction_run '中断测试' _interrupt_probe\n"
                ),
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        config = (sandbox.root / "etc/xray2go/config.json").read_text(encoding="utf-8")
        state = (sandbox.root / "etc/xray2go/state.json").read_text(encoding="utf-8")
    assert_true(cp.returncode == 130, f"SIGINT must exit with 130: {cp.stdout}")
    assert_true(config.startswith("old-config") and config.endswith("\n"), f"SIGINT must restore config artifact: {config!r}")
    assert_true('"enabled":false' in state.replace(" ", ""), f"SIGINT must restore persisted state: {state}")


def test_concurrent_transactions_serialize_failure_and_commit():
    with XraySandbox() as sandbox:
        work_dir = sandbox.root / "etc/xray2go"
        work_dir.mkdir(parents=True, exist_ok=True)
        (work_dir / "config.json").write_text("old-config\\n", encoding="utf-8")
        command = (
            "source ./xray_2go.sh\n"
            "mkdir -p \"${WORK_DIR}\"\n"
            "_G_STATE=\"${_STATE_DEFAULT}\"\n"
            "_st_normalize_schema >/dev/null\n"
            "svc_status() { return 1; }; svc_enabled_state() { printf disabled; }\n"
            "_probe() {\n"
            "    printf '%s-start\\n' \"${LABEL}\" >> \"${WORK_DIR}/timeline\"\n"
            "    printf '%s\\n' \"${LABEL}\" > \"${CONFIG_FILE}\"\n"
            "    sleep 0.4\n"
            "    printf '%s-end\\n' \"${LABEL}\" >> \"${WORK_DIR}/timeline\"\n"
            "    return \"${RESULT}\"\n"
            "}\n"
            "_transaction_run \"${LABEL}\" _probe\n"
        )
        env_a = sandbox.environment()
        env_a.update({"LABEL": "A", "RESULT": "1"})
        env_b = sandbox.environment()
        env_b.update({"LABEL": "B", "RESULT": "0"})
        proc_a = subprocess.Popen(
            ["bash", "-lc", command],
            cwd=ROOT,
            env=env_a,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        time.sleep(0.05)
        proc_b = subprocess.Popen(
            ["bash", "-lc", command],
            cwd=ROOT,
            env=env_b,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        out_a, _ = proc_a.communicate(timeout=20)
        out_b, _ = proc_b.communicate(timeout=20)
        timeline = (work_dir / "timeline").read_text(encoding="utf-8").splitlines()
        final_config = (work_dir / "config.json").read_text(encoding="utf-8")
    assert_true(proc_a.returncode == 1, f"failed transaction must return failure: {out_a}")
    assert_true(proc_b.returncode == 0, f"waiting transaction must commit successfully: {out_b}")
    assert_true(timeline in (["A-start", "A-end", "B-start", "B-end"], ["B-start", "B-end", "A-start", "A-end"]), f"transactions must not overlap: {timeline}")
    assert_true(final_config.startswith("B") and final_config.endswith("\n"), f"later successful transaction must own final artifact: {final_config!r}")


def test_transaction_only_snapshots_argo_binary_for_mutations():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        _G_INIT_SYS=openrc
        svc_enabled_state() { printf disabled; }
        svc_exec() { [[ $1 != status ]]; }
        _svc_stop_and_disable() { :; }
        _svc_remove_units() { :; }
        _module_disable_commit() { return 1; }
        download_cloudflared() { echo new > "$ARGO_BIN"; return 1; }
        mkdir -p "$WORK_DIR"
        echo old > "$ARGO_BIN"
        chmod 600 "$ARGO_BIN"
        ln "$ARGO_BIN" "$WORK_DIR/original"
        fail_config() { touch "$WORK_DIR/attempted"; return 1; }
        if _transaction_run config fail_config; then exit 1; fi
        [[ -f $WORK_DIR/attempted && $ARGO_BIN -ef $WORK_DIR/original ]]
        if module_argo_enable; then exit 1; fi
        [[ $(<"$ARGO_BIN") == old && ! -x $ARGO_BIN ]]
        if module_argo_uninstall; then exit 1; fi
        [[ $(<"$ARGO_BIN") == old ]]
        rm "$ARGO_BIN"
        if module_argo_enable; then exit 1; fi
        [[ ! -e $ARGO_BIN ]]
    ''')


def test_runtime_argo_disable_restores_service_state_after_commit_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "${_SVC_SYSTEMD_DIR}"
st_init >/dev/null 2>&1
st_set '.argo.enabled = true' >/dev/null
st_persist >/dev/null 2>&1
printf 'old-config' > "${CONFIG_FILE}"
printf 'old-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service"
printf 'old-env' > "${_ARGO_ENV_FILE}"
printf 'old-tunnel' > "${WORK_DIR}/tunnel.yml"
printf 'nft:1080/tcp\\n' > "${_FW_RULES_FILE}"
printf '1080\\n' > "${_FW_PORTS_FILE}"
_SERVICE_ACTIVE=1
_SERVICE_ENABLED=1
svc_enabled_state() { if [[ $_SERVICE_ENABLED == 1 ]]; then printf enabled; else printf disabled; fi; }
svc_exec() { [ "$1" = status ] && [ "${_SERVICE_ACTIVE}" = 1 ]; }
svc_is_enabled() { [ "${_SERVICE_ENABLED}" = 1 ]; }
svc_exec_mut() {
    case "$1" in
        disable) _SERVICE_ENABLED=0; return 0 ;;
        stop) _SERVICE_ACTIVE=0; return 0 ;;
        enable) _SERVICE_ENABLED=1; return 0 ;;
        start) _SERVICE_ACTIVE=1; return 0 ;;
    esac
    return 1
}
config_apply() {
    printf 'new-config' > "${CONFIG_FILE}"
    return 1
}
fw_reconcile() { return 0; }
module_argo_disable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s state=%s config=%s service=%s env=%s tunnel=%s fw=%s ports=%s active=%s enabled=%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.argo.enabled')" \\
    "$(jq -c . "${STATE_FILE}")" \\
    "$(cat "${CONFIG_FILE}")" \\
    "$(cat "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service")" \\
    "$(cat "${_ARGO_ENV_FILE}")" \\
    "$(cat "${WORK_DIR}/tunnel.yml")" \\
    "$(cat "${_FW_RULES_FILE}")" \\
    "$(cat "${_FW_PORTS_FILE}")" \\
    "${_SERVICE_ACTIVE}" "${_SERVICE_ENABLED}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"Argo disable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true state={" in cp.stdout
        and '"enabled":true' in cp.stdout
        and "config=old-config service=old-service env=old-env tunnel=old-tunnel fw=nft:1080/tcp ports=1080 active=1 enabled=1" in cp.stdout,
        f"failed Argo disable must restore state, artifacts and service status: {cp.stdout}",
    )


def test_runtime_argo_uninstall_restores_deleted_artifacts_after_commit_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "${_SVC_SYSTEMD_DIR}"
printf 'old-argo' > "${ARGO_BIN}"
chmod 700 "${ARGO_BIN}"
st_init >/dev/null 2>&1
st_set '.argo.enabled = true | .argo.domain = "old.example.com"' >/dev/null
st_persist >/dev/null 2>&1
printf 'old-config' > "${CONFIG_FILE}"
printf 'old-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service"
printf 'old-env' > "${_ARGO_ENV_FILE}"
printf 'old-yml' > "${WORK_DIR}/tunnel.yml"
printf 'old-json' > "${WORK_DIR}/tunnel.json"
printf 'nft:1080/tcp\\n' > "${_FW_RULES_FILE}"
printf '1080\\n' > "${_FW_PORTS_FILE}"
_SERVICE_ACTIVE=1
boot="$_SVC_SYSTEMD_DIR/multi-user.target.wants/$_SVC_TUNNEL.service"
mkdir -p "${boot%/*}"
ln -s "../$_SVC_TUNNEL.service" "$boot"
svc_exec_mut() {
    case "$1" in
        disable) rm -- "$boot" ;;
        stop) _SERVICE_ACTIVE=0 ;;
        start) _SERVICE_ACTIVE=1 ;;
        *) return 1 ;;
    esac
}
is_systemd() { return 0; }; _svc_systemd_inactive_state() { return 1; }
svc_exec() { [[ $1 != status || $2 == "$_SVC_TUNNEL" && $_SERVICE_ACTIVE == 1 ]] || return 3; }
systemctl() { return 0; }
svc_enabled_state() {
    if [[ $1 == "$_SVC_TUNNEL" && -L $boot ]]; then printf enabled; else printf disabled; fi
}
config_apply() { : > "$WORK_DIR/commit-attempted"; return 1; }
fw_reconcile() { return 0; }
_fw_restore_managed_snapshot() { :; }
module_argo_uninstall >/dev/null 2>&1
_rc=$?
[[ -f $WORK_DIR/commit-attempted && -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]] || exit 91
_SERVICE_ENABLED=0
[[ ! -L $boot ]] || _SERVICE_ENABLED=1
printf 'rc=%s memory=%s state=%s argo=%s service=%s env=%s yml=%s json=%s fw=%s ports=%s active=%s enabled=%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.argo.enabled')" \\
    "$(jq -c . "${STATE_FILE}")" \\
    "$(cat "${ARGO_BIN}" 2>/dev/null || printf missing)" \\
    "$(cat "${_SVC_SYSTEMD_DIR}/${_SVC_TUNNEL}.service" 2>/dev/null || printf missing)" \\
    "$(cat "${_ARGO_ENV_FILE}" 2>/dev/null || printf missing)" \\
    "$(cat "${WORK_DIR}/tunnel.yml" 2>/dev/null || printf missing)" \\
    "$(cat "${WORK_DIR}/tunnel.json" 2>/dev/null || printf missing)" \\
    "$(cat "${_FW_RULES_FILE}")" \\
    "$(cat "${_FW_PORTS_FILE}")" \\
    "${_SERVICE_ACTIVE}" "${_SERVICE_ENABLED}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"Argo uninstall rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true state={" in cp.stdout
        and '"enabled":true' in cp.stdout
        and "argo=old-argo service=old-service env=old-env yml=old-yml json=old-json fw=nft:1080/tcp ports=1080 active=1 enabled=1" in cp.stdout,
        f"failed Argo uninstall must restore deleted artifacts and service status: {cp.stdout}",
    )


def test_argo_domain_update_rolls_back_on_apply_failure():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        st_set '.argo.enabled = true | .argo.domain = "old.example.com"' >/dev/null
        prompt() { printf -v "$2" '%s' 'new.example.com'; }
        argo_apply_fixed_tunnel_from_state() { return 1; }
        config_print_nodes() { return 0; }
        module_argo_update_domain
        rc=$?
        printf 'module-rc=%s domain=%s\\n' "$rc" "$(st_get '.argo.domain')"
        exit 0
    """)
    assert_true(cp.returncode == 0, "domain rollback probe should complete")
    assert_true("module-rc=0" not in cp.stdout, "domain update must fail when Argo apply fails")
    assert_true("domain=old.example.com" in cp.stdout, "Argo domain must roll back after apply failure")


def test_argo_domain_update_rolls_back_null_domain_type_on_apply_failure():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        st_set '.argo.enabled = true | .argo.domain = null' >/dev/null
        prompt() { printf -v "$2" '%s' 'new.example.com'; }
        argo_apply_fixed_tunnel_from_state() { return 1; }
        config_print_nodes() { return 0; }
        module_argo_update_domain
        rc=$?
        printf 'module-rc=%s domain_type=%s domain=%s\\n' "$rc" "$(printf '%s' "${_G_STATE}" | jq -r '.argo.domain | type')" "$(st_get '.argo.domain')"
        exit 0
    """)
    assert_true(cp.returncode == 0, "null-domain rollback probe should complete")
    assert_true("module-rc=0" not in cp.stdout, "domain update must fail when Argo apply fails")
    assert_true("domain_type=null" in cp.stdout, "Argo domain rollback must preserve JSON null type")


def test_freeflow_and_direct_h3_xhttp_workbench_profiles():
    import json
    from urllib.parse import parse_qs, urlsplit

    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.ff.enabled=true | .ff.protocol="xhttp" | .ff.path="/ff-test" | .xpad.ff=true |
                .vlquic.enabled=true | .vlquic.domain="h3.example.com" |
                .vlquic.cert="/fixture/cert.pem" | .vlquic.key="/fixture/key.pem"'
        platform_get_realip() { printf '192.0.2.20'; }
        plugin_refresh_runtime
        clear() { :; }
        _pause() { :; }
        prompt() { IFS= read -r "$2"; }
        for m in ff vlquic; do
            printf '%s-legacy=%s\n' "$m" "$(plugin_collect_links "$m")"
        done
        draft='{"server":{"xPaddingBytes":"128-768"},"client":{"xmux":{"maxConnections":4}}}'
        unified_menu_freeflow install <<< "$(_workpage_rows ff install "" | jq -r '.[]|select(.[4]=="x")|.[1]')"$'\n1\n3\n2\n'"$draft"$'\n0\n'
        unified_menu_vlquic install <<< "$(_workpage_rows vlquic install "" | jq -r '.[]|select(.[4]=="x")|.[1]')"$'\n1\n4\n2\n'"$draft"$'\n0\n'
        for m in ff vlquic; do
            if "_${m}_xhttp_set_profile" 0 '{"client":{"xhttpModeH3":false}}'; then exit 1; fi
            printf '%s-in=%s\n' "$m" "$(plugin_call "$m" inbound | jq -ce .)"
            printf '%s-link=%s\n' "$m" "$(plugin_collect_links "$m")"
            _print_link() { printf '%s\n' "$1"; }
            _menu_nodes "$m" <<< $'1\n1\n0'
            printf '%s-out=%s\n' "$m" "$("_${m}_xhttp_export_json" | jq -ce .)"
            "_${m}_xhttp_set_profile" 0 null
            printf '%s-reset=%s\n' "$m" "$(plugin_collect_links "$m")"
        done
        [[ $(plugin_call vlquic ports) == */udp ]]
        st_set '.ff.protocol="ws"'
        [[ $(plugin_collect_links ff) == *'type=ws'* ]]
    ''', timeout=65)
    rows = dict(line.split('=',1) for line in out.splitlines() if re.match(r'^(ff|vlquic)-\w+=',line))
    for mod, mode, path in [('ff', 'packet-up', '/ff-test'), ('vlquic', 'stream-up', '/')]:
        link = parse_qs(urlsplit(rows[mod+'-link']).query)
        inbound = json.loads(rows[mod+'-in'])['streamSettings']
        outbound = json.loads(rows[mod+'-out'])['streamSettings']
        assert inbound['xhttpSettings'] == {'mode': mode, 'path': path, 'xPaddingBytes': '128-768'}
        assert outbound['xhttpSettings']['mode'] == link['mode'][0] == mode
        extra = json.loads(link['extra'][0])
        if mod == 'vlquic':
            assert extra.pop('xhttpModeH3') is True
            assert inbound['tlsSettings']['alpn'] == outbound['tlsSettings']['alpn'] == link['alpn'] == ['h3']
            assert 'certificateFile' not in rows[mod+'-out'] and 'keyFile' not in rows[mod+'-out']
        assert outbound['xhttpSettings']['extra'] == extra == {'xPaddingBytes': '128-768', 'xmux': {'maxConnections':4}}
        assert rows[mod+'-legacy'] == rows[mod+'-reset']
        assert out.splitlines().count(rows[mod+'-link']) >= 1


def test_reality_xhttp_workbench_profiles_and_legacy_transport():
    import json
    from urllib.parse import parse_qs, urlsplit

    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.reality.enabled = true | .reality.network = "xhttp" | .reality.pvk = "fixture-server-key" |
                .reality.pbk = "fixture-public-key" | .reality.sid = "abcdef01" | .reality.sni = "example.com" |
                .xpad.reality = true | del(.reality.xhttp)'
        platform_get_realip() { printf '[2001:db8::1]'; }
        plugin_refresh_runtime
        printf 'LEGACY=%s\n' "$(_plg_reality_link)"
        clear() { :; }
        _pause() { :; }
        prompt() { IFS= read -r "$2"; }
        unified_menu_reality install <<< "$(_workpage_rows reality install "" | jq -r '.[]|select(.[4]=="x")|.[1]')"$'\n1\n3\n2\n{"server":{"xPaddingBytes":"128-768","scMaxBufferedPosts":35},"client":{"xmux":{"maxConnections":4}}}\n5\n3\n6\n0\n0\n'
        for bad in '{"split":{"port":28443}}' '{"client":{"xhttpModeH3":true}}' '{"server":false}'; do
            if _reality_xhttp_set_profile 0 "$bad"; then exit 1; fi
        done
        printf 'INBOUND=%s\n' "$(_plg_reality_inbound | jq -c .)"
        printf 'LINK=%s\n' "$(_plg_reality_link)"
        printf 'OUTBOUND=%s\n' "$(_reality_xhttp_export_json | jq -c .)"
        st_persist
        config_apply() { _plg_reality_inbound > "$CONFIG_FILE"; }
        svc_enabled_state() { printf disabled; }
        fw_reconcile() { [[ $(st_get '.reality.xhttp.mode') != stream-up ]]; }
        _reality_xhttp_set_profile 1 '{"mode":"packet-up","server":{"xPaddingBytes":"128-768","scMaxBufferedPosts":35},"client":{"xmux":{"maxConnections":6}}}'
        jq -e '.streamSettings.xhttpSettings.mode == "packet-up"' "$CONFIG_FILE" >/dev/null
        if _reality_xhttp_set_profile 1 '{"mode":"stream-up"}'; then exit 1; fi
        jq -e '.reality.xhttp.mode == "packet-up"' "$STATE_FILE" >/dev/null
        jq -e '.streamSettings.xhttpSettings.mode == "packet-up"' "$CONFIG_FILE" >/dev/null
        [[ $(st_get '.reality.xhttp.mode') == packet-up ]]
        st_set '.reality.network = "tcp"'
        printf 'TCP=%s\n' "$(_plg_reality_link)"
        st_set '.reality.network = "xhttp"'
        [[ $(_plg_reality_link) == *'mode=packet-up'* ]]
        _reality_xhttp_set_profile 0 null
        printf 'RESET=%s\n' "$(_plg_reality_link)"
    ''', timeout=60)
    records = dict(line.split('=', 1) for line in out.splitlines() if re.match(r'^[A-Z]+=', line))
    legacy = parse_qs(urlsplit(records['LEGACY']).query)
    link = parse_qs(urlsplit(records['LINK']).query)
    inbound = json.loads(records['INBOUND'])['streamSettings']['xhttpSettings']
    outbound = json.loads(records['OUTBOUND'])
    stream = outbound['streamSettings']
    extra = json.loads(link['extra'][0])
    assert legacy['mode'] == ['auto'] and json.loads(legacy['extra'][0])['xPaddingObfsMode'] is True
    assert inbound == {'path': '/', 'mode': 'packet-up', 'xPaddingBytes': '128-768', 'scMaxBufferedPosts': 35}
    assert stream['xhttpSettings'] == {'path': '/', 'mode': 'packet-up', 'extra': extra}
    assert extra == {'xPaddingBytes': '128-768', 'xmux': {'maxConnections': 6}}
    assert link['pbk'] == ['fixture-public-key']
    assert link['support-x25519mlkem768'] == ['true']
    assert link['fp'] == ['chrome']
    assert stream['realitySettings']['password'] == link['pbk'][0]
    assert 'support-x25519mlkem768' not in stream['realitySettings']
    assert outbound['settings']['vnext'][0]['address'] == '2001:db8::1'
    assert 'fixture-server-key' not in records['OUTBOUND'] + records['LINK']
    tcp = parse_qs(urlsplit(records['TCP']).query)
    assert tcp['flow'] == ['xtls-rprx-vision'] and tcp['type'] == ['tcp']
    assert tcp['support-x25519mlkem768'] == ['true'] and tcp['fp'] == ['chrome']
    assert records['RESET'] == records['LEGACY']
    assert records['LINK'] in out and 'Reality · 高级设置（XHTTP）' in out


def test_cforigin_xhttp_menu_profiles_and_links():
    import json
    from urllib.parse import parse_qs, urlsplit

    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.cforigin.enabled=true | .cforigin.origin_tls=false | .cforigin.protocol="xhttp" |
                .cforigin.domain="origin.example.com" | .cforigin.edge_port=8443 | .cforigin.path="/origin-test" |
                del(.cforigin.xhttp)'
        plugin_refresh_runtime
        printf 'LEGACY=%s\n' "$(_plg_cforigin_link)"
        check_xray() { return 1; }
        clear() { :; }
        _pause() { :; }
        prompt() { IFS= read -r "$2"; }
        unified_menu_cforigin install <<< "$(_workpage_rows cforigin install "" | jq -r '.[]|select(.[4]=="x")|.[1]')"$'\n1\n3\n2\n{"server":{"xPaddingBytes":"128-768","scMaxBufferedPosts":35},"client":{"xmux":{"maxConnections":4}}}\n0\n'
        for bad in '{"split":{"port":28443}}' '{"client":{"xmux":{"maxConnections":2,"maxConcurrency":3}}}' '{"client":{"xhttpModeH3":true}}'; do
            if _cforigin_xhttp_set_profile 0 "$bad"; then exit 1; fi
        done
        printf 'INBOUND=%s\n' "$(_plg_cforigin_inbound | jq -c .)"
        printf 'NORMAL=%s\n' "$(_plg_cforigin_link)"
        st_set '.cforigin.edge_h3=true'
        rejected='{"client":{"xhttpModeH3":true}}'
        corrected='{"server":{"xPaddingBytes":"128-768","scMaxBufferedPosts":35},"client":{"xmux":{"maxConnections":3}}}'
        prompt() {
            if [ "$2" = _draft ] && [[ "$1" == '编辑单行 JSON'* ]]; then
                [[ "$#" -eq 3 && -z "$3" ]] || exit 1
            fi
            IFS= read -r "$2"
        }
        _cforigin_xhttp_menu 0 <<< $'2\n'"$rejected"$'\n'"$corrected"$'\n5\n3\n4\n0\n0'
        printf 'H3=%s\n' "$(_plg_cforigin_link)"
        _print_link() { printf '%s\n' "$1"; }
        _menu_nodes cforigin <<< $'y\n1\n1\n0\n0'
        printf 'OUTBOUND=%s\n' "$(_cforigin_xhttp_export_json | jq -c .)"
        st_set '.cforigin.protocol="ws"'
        printf 'WS=%s\n' "$(_plg_cforigin_link)"
        st_set '.cforigin.protocol="xhttp"'
        _cforigin_xhttp_set_profile 0 null
        printf 'DEFAULT=%s\n' "$(_plg_cforigin_link)"
        printf 'CF Origin generated outputs verified\n'
    ''', timeout=35)
    assert_true('CF Origin generated outputs verified' in out, out)
    assert_true('当前 XHTTP JSON:' in out and 'client.xhttpModeH3' in out, out)
    assert_true(any(line.startswith('vless://') and ':443?' in line and 'alpn=h3' in line
                    for line in out.splitlines()), out)
    json_start = '{\n  "protocol": "vless"'
    assert_true(out.count(json_start) == 1, out)
    exported_json, _ = json.JSONDecoder().raw_decode(out[out.index(json_start):])
    assert_true('高级设置（XHTTP）' in out, out)
    values = dict(re.findall(r'^(LEGACY|INBOUND|NORMAL|H3|OUTBOUND|WS|DEFAULT)=(.*)$', out, re.MULTILINE))
    assert exported_json['settings']['vnext'][0]['port'] == 443
    assert json.loads(values['OUTBOUND'])['settings']['vnext'][0]['port'] == 8443
    legacy = parse_qs(urlsplit(values['LEGACY']).query)
    inbound = json.loads(values['INBOUND'])
    normal_url = urlsplit(values['NORMAL'])
    normal = parse_qs(normal_url.query)
    h3_url = urlsplit(values['H3'])
    h3 = parse_qs(h3_url.query)
    outbound = json.loads(values['OUTBOUND'])
    ws = parse_qs(urlsplit(values['WS']).query)
    default = parse_qs(urlsplit(values['DEFAULT']).query)
    expected_extra = {'xPaddingBytes': '128-768', 'xmux': {'maxConnections': 4}}
    assert_true(legacy['mode'] == ['auto'] and 'extra' not in legacy, legacy)
    assert_true(inbound['streamSettings']['xhttpSettings'] == {
        'path': '/origin-test', 'mode': 'packet-up',
        'extra': {'xPaddingBytes': '128-768', 'scMaxBufferedPosts': 35},
    }, inbound)
    assert_true(normal_url.hostname == 'origin.example.com' and normal_url.port == 8443, normal_url)
    assert_true(normal['mode'] == ['packet-up'] and json.loads(normal['extra'][0]) == expected_extra, normal)
    h3_extra = {**expected_extra, 'xhttpModeH3': True}
    assert_true(len(h3['extra']) == 1 and json.loads(h3['extra'][0]) == h3_extra, h3)
    assert_true(h3['alpn'] == ['h3'] and h3['xhttpModeH3'] == ['true'] and h3_url.fragment.endswith('Experimental'), h3_url)
    stream = outbound['streamSettings']
    server = outbound['settings']['vnext'][0]
    assert_true((server['address'], server['port']) == ('origin.example.com', 8443), server)
    assert_true(stream['tlsSettings']['alpn'] == ['h3'] and stream['tlsSettings']['serverName'] == 'origin.example.com', stream)
    assert_true(stream['xhttpSettings'] == {
        'host': 'origin.example.com', 'path': '/origin-test', 'mode': 'packet-up', 'extra': expected_extra,
    }, stream)
    assert_true(ws['type'] == ['ws'] and 'mode' not in ws and 'extra' not in ws, ws)
    assert_true(default['mode'] == ['auto'] and json.loads(default['extra'][0]) == {'xhttpModeH3': True}, default)


def test_cforigin_xhttp_runtime_profile_rolls_back():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        st_set '.cforigin.enabled=true | .cforigin.protocol="xhttp"'
        _commit_inner() { st_persist; }
        _cforigin_xhttp_set_profile 1 '{"mode":"stream-up","server":{"xPaddingBytes":"100-300"}}'
        printf '%s' original > "${CONFIG_FILE}"
        _commit_inner() {
            [ "$(st_get '.cforigin.xhttp.mode')" = packet-up ] || return 1
            printf '%s' modified > "${CONFIG_FILE}"
            st_persist || return 1
            printf '%s\n' 'simulated CF Origin commit failure'
            return 1
        }
        if _cforigin_xhttp_set_profile 1 '{"mode":"packet-up"}'; then exit 1; fi
        [ "$(cat "${CONFIG_FILE}")" = original ]
        [ "$(st_get '.cforigin.xhttp.mode')" = stream-up ]
        jq -e '.cforigin.xhttp.mode == "stream-up"' "${STATE_FILE}" >/dev/null
        printf '%s\n' 'CF Origin XHTTP rollback verified'
    ''', timeout=30)
    assert_true('simulated CF Origin commit failure' in out and 'CF Origin XHTTP rollback verified' in out, out)


def test_cforigin_plain_http_does_not_require_certificates():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null
        st_set '.argo.enabled = false | .cforigin.enabled = true | .cforigin.domain = "origin.example.com" | .cforigin.origin_tls = false | .cforigin.cert = "" | .cforigin.key = ""' >/dev/null
        plugin_refresh_runtime || exit 1
        install_plan_validate
    """)
    assert_true(cp.returncode == 0, "plain HTTP CF Origin should validate without certificate files")


def test_trojan_argo_capability_is_owned_by_main_script():
    assert_true('"auth_protocol": "vless"' in TEXT, "Argo must have an explicit authentication protocol state")
    assert_true('auth_protocol' in TEXT and 'trojan' in TEXT, "main script must contain the Trojan Argo capability")
    assert_true('protocol:"trojan"' in TEXT, "main script must render a Trojan inbound")
    assert_true('trojan://' in TEXT, "main script must render a Trojan share link")
    assert_true('val_trojan_password' in TEXT, "Trojan password must have a dedicated validator")


def test_legacy_trojan_script_is_removed_after_migration():
    assert_true(not (ROOT / "xray_2go_Trojan_Socks5.sh").exists(), "legacy standalone Trojan script must not remain after migration")


def test_state_normalizes_missing_trojan_password_field():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE='{"uuid":"56b6d850-1e42-48ef-8229-94f5d8292e54","argo":{"enabled":true,"protocol":"ws"}}'
        _st_normalize_schema >/dev/null
        printf '%s' "${_G_STATE}" | jq -e '(.argo | has("trojan_password")) and .argo.trojan_password == ""' >/dev/null
    """)
    assert_true(cp.returncode == 0, "schema normalization must add a missing Trojan password field")


def test_state_self_heals_illegal_trojan_transport_combination():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE='{"uuid":"56b6d850-1e42-48ef-8229-94f5d8292e54","argo":{"enabled":true,"protocol":"xhttp","auth_protocol":"trojan","trojan_password":""}}'
        _st_normalize_schema >/dev/null 2>&1
        printf '%s' "${_G_STATE}" | jq -e '.argo.auth_protocol == "vless"' >/dev/null
    """)
    assert_true(cp.returncode == 0, "normalization must heal Trojan with non-WS transport back to VLESS")


def test_illegal_trojan_transport_state_does_not_lock_config_synthesis():
    cp = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE='{"uuid":"56b6d850-1e42-48ef-8229-94f5d8292e54","argo":{"enabled":true,"protocol":"xhttp","auth_protocol":"trojan","trojan_password":""}}'
        _st_normalize_schema >/dev/null 2>&1
        plugin_install_builtins >/dev/null 2>&1
        plugin_load_all >/dev/null 2>&1
        config_synthesize >/dev/null 2>&1
    """)
    assert_true(cp.returncode == 0, "healed state must not leave config synthesis fail-closed")


def test_argo_draft_and_runtime_transport_edits_share_field_rules():
    run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        st_set '.argo.enabled = true | .argo.protocol = "xhttp" | .argo.auth_protocol = "vless"'
        st_persist
        changes=0
        argo_apply_fixed_tunnel_from_state() { changes=$((changes+1)); }
        argo_check_health() { :; }
        config_print_nodes() { :; }
        prompt() { [[ "$input" != eof ]] && printf -v "$2" '%s' "$input"; }
        for action in install_plan_argo_update_protocol module_argo_update_protocol; do
            input=''
            "$action"
            [[ $(st_get '.argo.protocol') == xhttp && "$changes" -eq 0 ]]
            input=unexpected
            if "$action"; then exit 1; fi
            input=eof
            if "$action"; then exit 1; fi
            [[ $(st_get '.argo.protocol') == xhttp && "$changes" -eq 0 ]]
        done
        input=1
        install_plan_argo_update_protocol
        [[ $(st_get '.argo.protocol') == ws && "$changes" -eq 0 ]]
        st_set '.argo.protocol = "xhttp"'
        module_argo_update_protocol
        [[ $(st_get '.argo.protocol') == ws && "$changes" -eq 1 ]]
    ''', timeout=45)


def test_transport_switch_is_guarded_while_trojan_auth_is_active():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled = true | .argo.protocol = "ws" | .argo.auth_protocol = "trojan" | .argo.trojan_password = "fixture"'
        st_persist
        argo_apply_fixed_tunnel_from_state() { exit 2; }
        prompt() { printf -v "$2" '%s' 2; }
        for action in install_plan_argo_update_protocol module_argo_update_protocol; do
            if "$action"; then exit 1; fi
            [[ $(st_get '.argo.protocol') == ws ]]
        done
    ''')


def test_runtime_argo_updates_roll_back_in_memory_state_on_apply_failure():
    # Behavioural probe: a failing fixed-tunnel apply must leave in-memory state untouched.
    out = run_bash("""
        source ./xray_2go.sh
        st_init >/dev/null 2>&1
        st_set '.argo.enabled = true | .argo.protocol = "ws" | .argo.auth_protocol = "vless" | .argo.trojan_password = ""' >/dev/null
        argo_apply_fixed_tunnel_from_state() { return 1; }
        config_print_nodes() { return 0; }
        prompt() { printf -v "$2" '%s' '2'; }
        module_argo_update_protocol >/dev/null 2>&1 && echo "proto_unexpected_ok"
        printf 'proto=%s\n' "$(st_get '.argo.protocol')"
        st_set '.argo.protocol = "ws"' >/dev/null
        module_argo_update_auth_protocol >/dev/null 2>&1 && echo "auth_unexpected_ok"
        printf 'auth=%s pw_empty=%s\n' \
            "$(st_get '.argo.auth_protocol')" \
            "$( [ -z "$(st_get '.argo.trojan_password')" ] && printf yes || printf no )"
    """)
    assert_true("proto_unexpected_ok" not in out, f"transport update must fail when tunnel apply fails: {out}")
    assert_true("proto=ws" in out, f"module_argo_update_protocol must roll back .argo.protocol on apply failure: {out}")
    assert_true("auth_unexpected_ok" not in out, f"auth update must fail when tunnel apply fails: {out}")
    assert_true("auth=vless" in out, f"module_argo_update_auth_protocol must roll back .argo.auth_protocol on apply failure: {out}")
    assert_true("pw_empty=yes" in out, f"auth rollback must also revert the seeded Trojan password: {out}")


def test_argo_uninstall_resets_authentication_state():
    for owner in ["module_argo_uninstall_inner"]:
        m = re.search(rf"{owner}\(\) \{{(?P<body>.*?)\n\}}", TEXT, re.DOTALL)
        assert_true(m, f"{owner} function missing")
        body = m.group("body")
        assert_true('.argo.auth_protocol = "vless"' in body, f"{owner} must reset Argo auth protocol")
        assert_true('.argo.protocol = "ws"' in body, f"{owner} must reset Argo transport protocol")


def test_trojan_password_generator_is_random_and_validator_safe():
    cp = run_bash_result("""
        source ./xray_2go.sh
        a=$(crypto_gen_trojan_password) || exit 90
        b=$(crypto_gen_trojan_password) || exit 91
        val_trojan_password "${a}" >/dev/null 2>&1 || exit 92
        val_trojan_password "${b}" >/dev/null 2>&1 || exit 93
        [ "${a}" != "${b}" ] || exit 94
    """)
    assert_true(
        cp.returncode == 0,
        f"crypto_gen_trojan_password must emit distinct validator-safe passwords (rc={cp.returncode}): {cp.stdout}",
    )


def test_state_drops_uri_unsafe_trojan_password_and_keeps_valid_one():
    bad = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE='{"uuid":"56b6d850-1e42-48ef-8229-94f5d8292e54","argo":{"enabled":true,"protocol":"ws","auth_protocol":"trojan","trojan_password":"bad#pass?x@y"}}'
        _st_normalize_schema >/dev/null 2>&1
        printf '%s' "${_G_STATE}" | jq -e '.argo.trojan_password == ""' >/dev/null
    """)
    assert_true(
        bad.returncode == 0,
        f"normalization must drop a URI-unsafe stored Trojan password (rc={bad.returncode}): {bad.stdout}",
    )
    good = run_bash_result("""
        source ./xray_2go.sh
        _G_STATE='{"uuid":"56b6d850-1e42-48ef-8229-94f5d8292e54","argo":{"enabled":true,"protocol":"ws","auth_protocol":"trojan","trojan_password":"Good.pass_x~y-z"}}'
        _st_normalize_schema >/dev/null 2>&1
        printf '%s' "${_G_STATE}" | jq -e '.argo.trojan_password == "Good.pass_x~y-z"' >/dev/null
    """)
    assert_true(
        good.returncode == 0,
        f"normalization must keep a validator-safe stored Trojan password (rc={good.returncode}): {good.stdout}",
    )


TROJAN_STATE_SEED = (
    "_G_STATE='{\"uuid\":\"56b6d850-1e42-48ef-8229-94f5d8292e54\","
    "\"argo\":{\"enabled\":true,\"protocol\":\"ws\",\"auth_protocol\":\"trojan\",\"trojan_password\":\"\"}}'"
)


def test_install_plan_trojan_password_entry_generates_and_persists_password():
    out = run_bash("""
        source ./xray_2go.sh
        """ + TROJAN_STATE_SEED + """
        _st_normalize_schema >/dev/null 2>&1
        prompt_secret() { printf -v "$2" '%s' ''; }
        install_plan_argo_update_trojan_password >/dev/null 2>&1 || { echo "rc=fail"; exit 0; }
        _pw=$(st_get '.argo.trojan_password')
        printf 'len=%s uuid_match=%s valid=%s\n' \
            "${#_pw}" \
            "$( [ "${_pw}" = "$(st_get '.uuid')" ] && printf yes || printf no )" \
            "$( val_trojan_password "${_pw}" >/dev/null 2>&1 && printf yes || printf no )"
    """)
    assert_true("rc=fail" not in out, f"empty input must auto-generate a Trojan password: {out}")
    assert_true("valid=yes" in out, f"generated Trojan password must pass the validator: {out}")
    assert_true("uuid_match=no" in out, f"generated Trojan password must be independent from the UUID: {out}")


def test_install_plan_trojan_password_entry_requires_trojan_auth():
    cp = run_bash_result("""
        source ./xray_2go.sh
        declare -F install_plan_argo_update_trojan_password >/dev/null || exit 79
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null 2>&1
        prompt_secret() { printf -v "$2" '%s' 'ValidPass_123'; }
        install_plan_argo_update_trojan_password >/dev/null 2>&1 && exit 80
        [ "$(st_get '.argo.trojan_password')" = "" ] || exit 81
    """)
    assert_true(
        cp.returncode == 0,
        f"Trojan password entry must refuse while Argo auth is VLESS (rc={cp.returncode}): {cp.stdout}",
    )


def test_install_plan_trojan_password_entry_rejects_uri_unsafe_input():
    cp = run_bash_result("""
        source ./xray_2go.sh
        declare -F install_plan_argo_update_trojan_password >/dev/null || exit 79
        """ + TROJAN_STATE_SEED + """
        _st_normalize_schema >/dev/null 2>&1
        st_set '.argo.trojan_password = $p' --arg p 'KeepMe_12345' >/dev/null
        prompt_secret() { printf -v "$2" '%s' 'bad#pass?x@y'; }
        install_plan_argo_update_trojan_password >/dev/null 2>&1 && exit 80
        [ "$(st_get '.argo.trojan_password')" = "KeepMe_12345" ] || exit 81
    """)
    assert_true(
        cp.returncode == 0,
        f"URI-unsafe input must be rejected without clobbering the stored password (rc={cp.returncode}): {cp.stdout}",
    )


def test_install_plan_trojan_password_entry_accepts_explicit_value():
    cp = run_bash_result("""
        source ./xray_2go.sh
        """ + TROJAN_STATE_SEED + """
        _st_normalize_schema >/dev/null 2>&1
        prompt_secret() { printf -v "$2" '%s' 'Explicit.pass_9~x-y'; }
        install_plan_argo_update_trojan_password >/dev/null 2>&1 || exit 80
        [ "$(st_get '.argo.trojan_password')" = "Explicit.pass_9~x-y" ] || exit 81
    """)
    assert_true(
        cp.returncode == 0,
        f"explicit validator-safe password must be persisted (rc={cp.returncode}): {cp.stdout}",
    )


def test_switching_argo_auth_to_trojan_seeds_independent_password():
    out = run_bash("""
        source ./xray_2go.sh
        _G_STATE="${_STATE_DEFAULT}"
        _st_normalize_schema >/dev/null 2>&1
        st_set '.argo.enabled = true | .argo.protocol = "ws"' >/dev/null
        prompt() { printf -v "$2" '%s' '2'; }
        install_plan_argo_update_auth_protocol >/dev/null 2>&1 || { echo "rc=fail"; exit 0; }
        _pw=$(st_get '.argo.trojan_password')
        printf 'auth=%s empty=%s uuid_match=%s valid=%s\n' \
            "$(st_get '.argo.auth_protocol')" \
            "$( [ -z "${_pw}" ] && printf yes || printf no )" \
            "$( [ "${_pw}" = "$(st_get '.uuid')" ] && printf yes || printf no )" \
            "$( val_trojan_password "${_pw}" >/dev/null 2>&1 && printf yes || printf no )"
    """)
    assert_true("rc=fail" not in out, f"switching Argo auth to Trojan must succeed: {out}")
    assert_true("auth=trojan" in out, f"Argo auth must become Trojan: {out}")
    assert_true("empty=no" in out and "valid=yes" in out, f"switching to Trojan must seed a stored password: {out}")
    assert_true("uuid_match=no" in out, f"seeded Trojan password must not reuse the UUID: {out}")


def test_trojan_password_entry_is_wired_into_menu_and_uses_secret_prompt():
    m = re.search(r"install_plan_argo_update_trojan_password\(\) \{(?P<body>.*?)\n\}", TEXT, re.DOTALL)
    assert_true(m, "install_plan_argo_update_trojan_password function missing")
    body = m.group("body")
    assert_true("prompt_secret" in body, "Trojan password entry must read the secret without echoing it")
    assert_true('prompt "Trojan' not in TEXT, "Trojan password must never be read with the echoing prompt helper")
    assert_true("crypto_gen_trojan_password" in body, "Trojan password entry must support auto-generation")
    assert_true("val_trojan_password" in body, "Trojan password entry must validate before writing state")
    assert "Trojan 密码" in _function_body("_workpage_rows")
    assert "install_plan_argo_update_trojan_password" in _function_body("_workpage_edit")
    assert "_workpage_apply" in _function_body("_workpage")


def test_runtime_trojan_password_update_is_dispatchable_and_persists():
    out = run_bash("""
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init >/dev/null 2>&1
        st_set '.argo.enabled = true | .argo.protocol = "ws" | .argo.auth_protocol = "trojan" | .argo.trojan_password = ""' >/dev/null
        argo_apply_fixed_tunnel_from_state() { return 0; }
        config_print_nodes() { return 0; }
        prompt_secret() { printf -v "$2" '%s' 'Runtime.pass_1~x-y'; }
        module_dispatch argo update_trojan_password >/dev/null 2>&1 || { echo "rc=fail"; exit 0; }
        printf 'pw=%s\n' "$(st_get '.argo.trojan_password')"
    """)
    assert_true("rc=fail" not in out, f"runtime dispatch must support argo:update_trojan_password: {out}")
    assert_true("pw=Runtime.pass_1~x-y" in out, f"runtime Trojan password update must persist the new value: {out}")


def test_runtime_trojan_password_update_rolls_back_on_apply_failure():
    out = run_bash("""
        source ./xray_2go.sh
        declare -F module_argo_update_trojan_password >/dev/null || { echo "rc=missing"; exit 0; }
        st_init >/dev/null 2>&1
        st_set '.argo.enabled = true | .argo.protocol = "ws" | .argo.auth_protocol = "trojan" | .argo.trojan_password = $p' --arg p 'Original.pass_1' >/dev/null
        argo_apply_fixed_tunnel_from_state() { return 1; }
        config_print_nodes() { return 0; }
        prompt_secret() { printf -v "$2" '%s' 'Replacement.pass_2'; }
        module_dispatch argo update_trojan_password >/dev/null 2>&1 && echo "rc=unexpected-ok"
        printf 'pw=%s\n' "$(st_get '.argo.trojan_password')"
    """)
    assert_true("rc=missing" not in out, f"module_argo_update_trojan_password must exist: {out}")
    assert_true("rc=unexpected-ok" not in out, f"runtime Trojan password update must fail when tunnel apply fails: {out}")
    assert_true(
        "pw=Original.pass_1" in out,
        f"runtime Trojan password update must roll back in-memory state on apply failure: {out}",
    )


def test_runtime_trojan_password_update_requires_enabled_argo():
    cp = run_bash_result("""
        source ./xray_2go.sh
        declare -F module_argo_update_trojan_password >/dev/null || exit 79
        st_init >/dev/null 2>&1
        st_set '.argo.enabled = false | .argo.auth_protocol = "trojan"' >/dev/null
        prompt_secret() { printf -v "$2" '%s' 'Should.not_apply1'; }
        module_argo_update_trojan_password >/dev/null 2>&1 && exit 80
        [ "$(st_get '.argo.trojan_password')" = "" ] || exit 81
    """)
    assert_true(
        cp.returncode == 0,
        f"runtime Trojan password update must refuse while Argo is disabled (rc={cp.returncode}): {cp.stdout}",
    )


def test_stored_trojan_password_is_used_by_inbound_and_share_link():
    out = run_bash("""
        source ./xray_2go.sh
        st_init >/dev/null 2>&1
        st_set '.argo.enabled = true | .argo.protocol = "ws" | .argo.auth_protocol = "trojan" | .argo.domain = "t.example.com" | .argo.trojan_password = $p' --arg p 'Link.pass_9~x-y' >/dev/null
        plugin_install_builtins >/dev/null 2>&1
        plugin_load_all >/dev/null 2>&1
        _plg_argo_inbound | jq -r '.settings.clients[0].password' | sed 's/^/inbound=/'
        printf 'link=%s\n' "$(_plg_argo_link)"
    """)
    assert_true("inbound=Link.pass_9~x-y" in out, f"stored Trojan password must drive the inbound: {out}")
    assert_true("link=trojan://Link.pass_9~x-y@" in out, f"stored Trojan password must drive the share link: {out}")


def test_runtime_restart_status_actions_have_single_canonical_owner():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh

declare -F module_restart_action >/dev/null || { echo 'missing_restart_owner'; exit 79; }
declare -F module_status_action >/dev/null || { echo 'missing_status_owner'; exit 80; }

module_restart_action() { printf 'restart=%s\\n' "$1"; }
module_status_action() { printf 'status=%s\\n' "$1"; }

module_dispatch ff restart
module_dispatch argo restart
check_xray
check_argo
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"restart/status canonical-owner RED/GREEN probe failed: {cp.stdout}")
    assert_true("restart=xray" in cp.stdout, f"non-Argo restart must route to the canonical xray owner: {cp.stdout}")
    assert_true("restart=argo" in cp.stdout, f"Argo restart must route to the canonical Argo owner: {cp.stdout}")
    assert_true("status=xray" in cp.stdout, f"xray status must route to the canonical status owner: {cp.stdout}")
    assert_true("status=argo" in cp.stdout, f"Argo status must route to the canonical status owner: {cp.stdout}")

    for function_name, target in (
        ("module_xray_restart", "xray"),
        ("module_argo_restart", "argo"),
        ("check_xray", "xray"),
        ("check_argo", "argo"),
    ):
        match = re.search(
            rf"^{re.escape(function_name)}\(\) \{{(?P<body>.*?)^\}}",
            TEXT,
            re.MULTILINE | re.DOTALL,
        )
        if match is None:
            raise AssertionError(f"compatibility wrapper missing: {function_name}")
        body = match.group("body")
        owner = "module_restart_action" if function_name.startswith("module_") else "module_status_action"
        assert_true(
            f"{owner} {target}" in body,
            f"{function_name} must delegate to {owner} {target}, not duplicate action logic",
        )


def test_runtime_restart_status_canonical_owner_preserves_failure_and_status_contract():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1

check_xray_install() { return 0; }
svc_restart_xray() { return 1; }
module_restart_action xray >/dev/null 2>&1
printf 'xray_restart_rc=%s\\n' "$?"

svc_exec_mut() { return 0; }
svc_verify_health() { return 1; }
module_restart_action argo >/dev/null 2>&1
printf 'argo_restart_rc=%s\\n' "$?"

svc_exec() { return 0; }
_xray_status=$(module_status_action xray); _xray_status_rc=$?
printf 'xray_status=%s xray_status_rc=%s\\n' "${_xray_status}" "${_xray_status_rc}"

st_set '.argo.enabled = true' >/dev/null
mkdir -p "$(dirname "${ARGO_BIN}")"
touch "${ARGO_BIN}"
_argo_status=$(module_status_action argo); _argo_status_rc=$?
printf 'argo_status=%s argo_status_rc=%s\\n' "${_argo_status}" "${_argo_status_rc}"

svc_exec() { return 1; }
_stopped=$(module_status_action xray); _stopped_rc=$?
printf 'stopped_status=%s stopped_status_rc=%s\\n' "${_stopped}" "${_stopped_rc}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"canonical restart/status behavior probe failed: {cp.stdout}")
    assert_true("xray_restart_rc=1" in cp.stdout, f"xray restart failure must propagate: {cp.stdout}")
    assert_true("argo_restart_rc=1" in cp.stdout, f"Argo health failure must propagate: {cp.stdout}")
    assert_true("xray_status=running xray_status_rc=0" in cp.stdout, f"xray running status contract changed: {cp.stdout}")
    assert_true("argo_status=running argo_status_rc=0" in cp.stdout, f"Argo running status contract changed: {cp.stdout}")
    assert_true("stopped_status=stopped stopped_status_rc=1" in cp.stdout, f"stopped status contract changed: {cp.stdout}")


def test_runtime_socks_disable_failure_restores_previous_state():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.socks.enabled = true' >/dev/null
st_persist >/dev/null 2>&1

_module_disable_commit() { return 1; }
module_socks_action disable >/dev/null 2>&1
_rc=$?
_mem=$(st_get '.socks.enabled')
_disk=$(jq -r '.socks.enabled' "${STATE_FILE}")
printf 'rc=%s memory=%s disk=%s\\n' "${_rc}" "${_mem}" "${_disk}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"socks disable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true disk=true" in cp.stdout,
        f"failed SOCKS disable must restore committed state: {cp.stdout}",
    )


def test_runtime_socks_enable_failure_restores_previous_state():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.socks.enabled = true' >/dev/null
st_persist >/dev/null 2>&1

_module_enable_commit() { return 1; }
module_socks_action enable >/dev/null 2>&1
_rc=$?
_mem=$(st_get '.socks.enabled')
_disk=$(jq -r '.socks.enabled' "${STATE_FILE}")
printf 'rc=%s memory=%s disk=%s\\n' "${_rc}" "${_mem}" "${_disk}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"socks enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true disk=true" in cp.stdout,
        f"failed SOCKS enable must restore committed state: {cp.stdout}",
    )


def test_runtime_vltcp_enable_failure_restores_previous_state():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.vltcp.enabled = true' >/dev/null
st_persist >/dev/null 2>&1

_module_enable_commit() { return 1; }
module_vltcp_enable >/dev/null 2>&1
_rc=$?
_mem=$(st_get '.vltcp.enabled')
_disk=$(jq -r '.vltcp.enabled' "${STATE_FILE}")
printf 'rc=%s memory=%s disk=%s\\n' "${_rc}" "${_mem}" "${_disk}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"vltcp enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true disk=true" in cp.stdout,
        f"failed VLESS-TCP enable must restore committed state: {cp.stdout}",
    )


def test_shared_enable_helper_restores_state_on_commit_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.vltcp.enabled = true' >/dev/null
st_persist >/dev/null 2>&1

_module_enable_commit() { return 1; }
_module_enable_with_state '.vltcp.enabled = false' 'VLESS-TCP'
_rc=$?
_mem=$(st_get '.vltcp.enabled')
_disk=$(jq -r '.vltcp.enabled' "${STATE_FILE}")
printf 'rc=%s memory=%s disk=%s\\n' "${_rc}" "${_mem}" "${_disk}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"shared enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true disk=true" in cp.stdout,
        f"shared enable helper must restore prior state: {cp.stdout}",
    )


def test_runtime_ff_enable_failure_restores_complete_previous_state():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.ff.enabled = true | .ff.protocol = "xhttp" | .ff.path = "/old"' >/dev/null
st_persist >/dev/null 2>&1

_module_enable_commit() {
    st_set '.ff.protocol = "ws" | .ff.path = "/changed"'
    return 1
}
module_ff_enable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s/%s/%s disk=%s/%s/%s\\n' \\
    "${_rc}" \\
    "$(st_get '.ff.enabled')" \\
    "$(st_get '.ff.protocol')" \\
    "$(st_get '.ff.path')" \\
    "$(jq -r '.ff.enabled' "${STATE_FILE}")" \\
    "$(jq -r '.ff.protocol' "${STATE_FILE}")" \\
    "$(jq -r '.ff.path' "${STATE_FILE}")"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"FreeFlow enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true/xhttp//old disk=true/xhttp//old" in cp.stdout,
        f"failed FreeFlow enable must restore complete prior state: {cp.stdout}",
    )


def test_runtime_reality_enable_failure_restores_generated_material():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "$(dirname "${XRAY_BIN}")"
printf '%s\\n' \\
    '#!/bin/sh' \\
    'case "${1:-}" in' \\
    '  x25519) printf "%s\\n%s\\n" "Private key: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "Public key: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB" ;;' \\
    '  *) exit 1 ;;' \\
    'esac' > "${XRAY_BIN}"
chmod 700 "${XRAY_BIN}"
st_init >/dev/null 2>&1
st_set '.reality.enabled = false | .reality.pvk = null | .reality.pbk = null | .reality.sid = "oldsid"' >/dev/null
st_persist >/dev/null 2>&1

_module_enable_commit() { return 1; }
module_reality_enable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s/%s/%s/%s disk=%s/%s/%s/%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.reality.enabled')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.reality.pvk')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.reality.pbk')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.reality.sid')" \\
    "$(jq -r '.reality.enabled' "${STATE_FILE}")" \\
    "$(jq -r '.reality.pvk' "${STATE_FILE}")" \\
    "$(jq -r '.reality.pbk' "${STATE_FILE}")" \\
    "$(jq -r '.reality.sid' "${STATE_FILE}")"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"Reality enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=false/null/null/oldsid disk=false/null/null/oldsid" in cp.stdout,
        f"failed Reality enable must restore generated material and prior state: {cp.stdout}",
    )


def test_runtime_transaction_restores_cross_artifact_state_after_commit_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "${_SVC_SYSTEMD_DIR}"
st_init >/dev/null 2>&1
st_set '.socks.enabled = false' >/dev/null
st_persist >/dev/null 2>&1
printf 'old-config' > "${CONFIG_FILE}"
printf 'old-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
printf 'old-env' > "${_ARGO_ENV_FILE}"
printf 'old-tunnel' > "${WORK_DIR}/tunnel.yml"
printf 'nft:1080/tcp\\n' > "${_FW_RULES_FILE}"
printf '1080\\n' > "${_FW_PORTS_FILE}"

svc_exec() { return 1; }
svc_exec_mut() { return 0; }
_module_enable_commit() {
    printf 'new-config' > "${CONFIG_FILE}"
    printf '{"socks":{"enabled":true}}' > "${STATE_FILE}"
    printf 'new-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
    printf 'new-env' > "${_ARGO_ENV_FILE}"
    printf 'new-tunnel' > "${WORK_DIR}/tunnel.yml"
    printf 'iptables:9999/tcp\\n' > "${_FW_RULES_FILE}"
    printf '9999\\n' > "${_FW_PORTS_FILE}"
    return 1
}
module_socks_enable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s config=%s state=%s service=%s env=%s tunnel=%s fw=%s ports=%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.socks.enabled')" \\
    "$(cat "${CONFIG_FILE}")" \\
    "$(jq -c . "${STATE_FILE}")" \\
    "$(cat "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service")" \\
    "$(cat "${_ARGO_ENV_FILE}")" \\
    "$(cat "${WORK_DIR}/tunnel.yml")" \\
    "$(cat "${_FW_RULES_FILE}")" \\
    "$(cat "${_FW_PORTS_FILE}")"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"transaction rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=false config=old-config state={" in cp.stdout
        and '"enabled":false' in cp.stdout
        and "service=old-service env=old-env tunnel=old-tunnel fw=nft:1080/tcp ports=1080" in cp.stdout,
        f"failed commit must restore all artifacts and state: {cp.stdout}",
    )


def test_runtime_disable_transaction_restores_cross_artifact_state_after_commit_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "${_SVC_SYSTEMD_DIR}"
st_init >/dev/null 2>&1
st_set '.socks.enabled = true' >/dev/null
st_persist >/dev/null 2>&1
printf 'old-config' > "${CONFIG_FILE}"
printf 'old-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
printf 'old-env' > "${_ARGO_ENV_FILE}"
printf 'old-tunnel' > "${WORK_DIR}/tunnel.yml"
printf 'nft:1080/tcp\\n' > "${_FW_RULES_FILE}"
printf '1080\\n' > "${_FW_PORTS_FILE}"
_fw_remove_rule() { return 0; }
_fw_open_port_backend() { _fw_mark_rule "$@"; }
_SERVICE_ACTIVE=1
_SERVICE_ENABLED=1
svc_exec() {
    case "$1" in
        status) [ "${_SERVICE_ACTIVE}" = 1 ] ;;
        *) return 1 ;;
    esac
}
svc_is_enabled() { [ "${_SERVICE_ENABLED}" = 1 ]; }
svc_enabled_state() { if [[ $_SERVICE_ENABLED == 1 ]]; then printf enabled; else printf disabled; fi; }
svc_exec_mut() {
    case "$1" in
        start) _SERVICE_ACTIVE=1 ;;
        stop) _SERVICE_ACTIVE=0 ;;
        enable) _SERVICE_ENABLED=1 ;;
        disable) _SERVICE_ENABLED=0 ;;
        *) return 1 ;;
    esac
}
_module_disable_commit() {
    printf 'new-config' > "${CONFIG_FILE}"
    printf '{"socks":{"enabled":false}}' > "${STATE_FILE}"
    printf 'new-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
    printf 'new-env' > "${_ARGO_ENV_FILE}"
    printf 'new-tunnel' > "${WORK_DIR}/tunnel.yml"
    printf 'iptables:9999/tcp\\n' > "${_FW_RULES_FILE}"
    printf '9999\\n' > "${_FW_PORTS_FILE}"
    _SERVICE_ACTIVE=0
    _SERVICE_ENABLED=0
    return 1
}
module_socks_action disable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s config=%s state=%s service=%s env=%s tunnel=%s fw=%s ports=%s active=%s enabled=%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.socks.enabled')" \\
    "$(cat "${CONFIG_FILE}")" \\
    "$(jq -c . "${STATE_FILE}")" \\
    "$(cat "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service")" \\
    "$(cat "${_ARGO_ENV_FILE}")" \\
    "$(cat "${WORK_DIR}/tunnel.yml")" \\
    "$(cat "${_FW_RULES_FILE}")" \\
    "$(cat "${_FW_PORTS_FILE}")" \\
    "${_SERVICE_ACTIVE}" "${_SERVICE_ENABLED}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"disable transaction rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true config=old-config state={" in cp.stdout
        and '"enabled":true' in cp.stdout
        and "service=old-service env=old-env tunnel=old-tunnel fw=nft:1080/tcp ports=1080 active=1 enabled=1" in cp.stdout,
        f"failed disable commit must restore all artifacts and state: {cp.stdout}",
    )


def test_runtime_commit_restores_cross_artifact_state_after_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "${_SVC_SYSTEMD_DIR}"
st_init >/dev/null 2>&1
st_set '.socks.enabled = true' >/dev/null
st_persist >/dev/null 2>&1
printf 'old-config' > "${CONFIG_FILE}"
printf 'old-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
printf 'old-env' > "${_ARGO_ENV_FILE}"
printf 'old-tunnel' > "${WORK_DIR}/tunnel.yml"
printf 'nft:1080/tcp\\n' > "${_FW_RULES_FILE}"
printf '1080\\n' > "${_FW_PORTS_FILE}"
_fw_remove_rule() { return 0; }
_fw_open_port_backend() { _fw_mark_rule "$@"; }
_commit_inner() {
    st_set '.socks.enabled = false' >/dev/null
    st_persist >/dev/null 2>&1
    printf 'new-config' > "${CONFIG_FILE}"
    printf 'new-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
    printf 'new-env' > "${_ARGO_ENV_FILE}"
    printf 'new-tunnel' > "${WORK_DIR}/tunnel.yml"
    printf 'iptables:9999/tcp\\n' > "${_FW_RULES_FILE}"
    printf '9999\\n' > "${_FW_PORTS_FILE}"
    return 1
}
_commit >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s config=%s state=%s service=%s env=%s tunnel=%s fw=%s ports=%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.socks.enabled')" \\
    "$(cat "${CONFIG_FILE}")" \\
    "$(jq -c . "${STATE_FILE}")" \\
    "$(cat "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service")" \\
    "$(cat "${_ARGO_ENV_FILE}")" \\
    "$(cat "${WORK_DIR}/tunnel.yml")" \\
    "$(cat "${_FW_RULES_FILE}")" \\
    "$(cat "${_FW_PORTS_FILE}")"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"ordinary commit rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=true config=old-config state={" in cp.stdout
        and '"enabled":true' in cp.stdout
        and "service=old-service env=old-env tunnel=old-tunnel fw=nft:1080/tcp ports=1080" in cp.stdout,
        f"failed ordinary commit must restore all artifacts and state: {cp.stdout}",
    )


def test_runtime_transaction_restores_service_enabled_state_after_commit_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.socks.enabled = false' >/dev/null
st_persist >/dev/null 2>&1
_SERVICE_ACTIVE=1
_SERVICE_ENABLED=1
svc_exec() {
    case "$1" in
        status) [ "${_SERVICE_ACTIVE}" = 1 ] ;;
        *) return 1 ;;
    esac
}
svc_is_enabled() { [ "${_SERVICE_ENABLED}" = 1 ]; }
svc_enabled_state() { if [[ $_SERVICE_ENABLED == 1 ]]; then printf enabled; else printf disabled; fi; }
svc_exec_mut() {
    case "$1" in
        start) _SERVICE_ACTIVE=1 ;;
        stop) _SERVICE_ACTIVE=0 ;;
        enable) _SERVICE_ENABLED=1 ;;
        disable) _SERVICE_ENABLED=0 ;;
        *) return 1 ;;
    esac
}
_fw_restore_managed_snapshot() { return 0; }
_module_enable_commit() {
    _SERVICE_ACTIVE=0
    _SERVICE_ENABLED=0
    return 1
}
module_socks_enable >/dev/null 2>&1
_rc=$?
printf 'rc=%s active=%s enabled=%s\\n' "${_rc}" "${_SERVICE_ACTIVE}" "${_SERVICE_ENABLED}"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"service rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 active=1 enabled=1" in cp.stdout,
        f"failed commit must restore service active and enabled state: {cp.stdout}",
    )


def test_runtime_vlquic_enable_restores_cross_artifact_state_after_config_failure():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}" "${_SVC_SYSTEMD_DIR}"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=old.example \
    -keyout "${WORK_DIR}/key.pem" -out "${WORK_DIR}/cert.pem" >/dev/null 2>&1 || exit 1
st_init >/dev/null 2>&1
st_set '.vlquic.enabled = false | .vlquic.domain = "old.example" | .vlquic.cert = "'"${WORK_DIR}"'/cert.pem" | .vlquic.key = "'"${WORK_DIR}"'/key.pem"' >/dev/null
st_persist >/dev/null 2>&1
printf 'old-config' > "${CONFIG_FILE}"
printf 'old-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
printf 'old-env' > "${_ARGO_ENV_FILE}"
printf 'old-tunnel' > "${WORK_DIR}/tunnel.yml"
printf 'nft:1080/tcp\\n' > "${_FW_RULES_FILE}"
printf '1080\\n' > "${_FW_PORTS_FILE}"
_fw_remove_rule() { return 0; }
_fw_open_port_backend() { _fw_mark_rule "$@"; }
fw_reconcile() { return 0; }
config_apply() {
    printf 'new-config' > "${CONFIG_FILE}"
    printf 'new-service' > "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service"
    printf 'new-env' > "${_ARGO_ENV_FILE}"
    printf 'new-tunnel' > "${WORK_DIR}/tunnel.yml"
    printf 'iptables:9999/tcp\\n' > "${_FW_RULES_FILE}"
    printf '9999\\n' > "${_FW_PORTS_FILE}"
    return 1
}
module_vlquic_enable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s config=%s state=%s service=%s env=%s tunnel=%s fw=%s ports=%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.vlquic.enabled')" \\
    "$(cat "${CONFIG_FILE}")" \\
    "$(jq -c . "${STATE_FILE}")" \\
    "$(cat "${_SVC_SYSTEMD_DIR}/${_SVC_XRAY}.service")" \\
    "$(cat "${_ARGO_ENV_FILE}")" \\
    "$(cat "${WORK_DIR}/tunnel.yml")" \\
    "$(cat "${_FW_RULES_FILE}")" \\
    "$(cat "${_FW_PORTS_FILE}")"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"VLESS-XHTTP-H3 enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=false config=old-config state={" in cp.stdout
        and '"enabled":false' in cp.stdout
        and "service=old-service env=old-env tunnel=old-tunnel fw=nft:1080/tcp ports=1080" in cp.stdout,
        f"failed VLESS-XHTTP-H3 enable must restore all artifacts and state: {cp.stdout}",
    )


def test_runtime_cforigin_enable_failure_restores_precommit_defaults():
    from sandbox_runner import XraySandbox

    with XraySandbox() as sandbox:
        cp = subprocess.run(
            [
                "bash",
                "-lc",
                """
source ./xray_2go.sh
mkdir -p "${WORK_DIR}"
st_init >/dev/null 2>&1
st_set '.cforigin.enabled = false | .cforigin.protocol = null | .cforigin.path = null | .cforigin.listen = null | .cforigin.edge_port = null | .cforigin.domain = "old.example"' >/dev/null
st_persist >/dev/null 2>&1

_module_enable_commit() { return 1; }
module_cforigin_enable >/dev/null 2>&1
_rc=$?
printf 'rc=%s memory=%s/%s/%s/%s/%s/%s disk=%s/%s/%s/%s/%s/%s\\n' \\
    "${_rc}" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.cforigin.enabled')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.cforigin.protocol')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.cforigin.path')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.cforigin.listen')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.cforigin.edge_port')" \\
    "$(printf '%s' "${_G_STATE}" | jq -r '.cforigin.domain')" \\
    "$(jq -r '.cforigin.enabled' "${STATE_FILE}")" \\
    "$(jq -r '.cforigin.protocol' "${STATE_FILE}")" \\
    "$(jq -r '.cforigin.path' "${STATE_FILE}")" \\
    "$(jq -r '.cforigin.listen' "${STATE_FILE}")" \\
    "$(jq -r '.cforigin.edge_port' "${STATE_FILE}")" \\
    "$(jq -r '.cforigin.domain' "${STATE_FILE}")"
""",
            ],
            cwd=ROOT,
            env=sandbox.environment(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )

    assert_true(cp.returncode == 0, f"CF Origin enable rollback probe process failed: {cp.stdout}")
    assert_true(
        "rc=1 memory=false/null/null/null/null/old.example disk=false/null/null/null/null/old.example" in cp.stdout,
        f"failed CF Origin enable must restore pre-commit defaults and prior state: {cp.stdout}",
    )


def test_readme_documents_trojan_argo_capability():
    assert_true("Trojan" in README_TEXT, "README must document the Trojan Argo capability")
    assert_true(
        "Trojan + WS" in README_TEXT,
        "README must state that Trojan Argo is limited to WS transport",
    )
    assert_true(
        "8-128" in README_TEXT and "URL-safe" in README_TEXT,
        "README must document the Trojan password charset/length contract",
    )
    assert_true(
        "UUID" in README_TEXT and "回退" in README_TEXT,
        "README must document the UUID fallback when no Trojan password is stored",
    )




def test_ss2022_static_contract():
    assert_true('_plugin_write_ss2022()' in TEXT, "SS2022 builtin plugin writer is missing")
    assert_true('crypto_gen_ss2022_key' in TEXT and 'val_ss2022_key' in TEXT, "SS2022 key generation/validation helpers are missing")
    assert_true('2022-blake3-aes-256-gcm' in TEXT and '2022-blake3-aes-128-gcm' in TEXT, "SS2022 AES methods must be explicit")
    assert_true('.ss2022' in TEXT and '.ports.ss2022' in TEXT, "SS2022 state and centralized port fields are missing")
    run_bash(r'''
        source ./xray_2go.sh
        [[ ${_MODULE_MENU_FN[ss2022]} == unified_menu_ss2022 &&
           ${_MODULE_ENABLE_FN[ss2022]} == module_ss2022_enable &&
           ${_MODULE_UPDATE_PORT_FN[ss2022]} == module_ss2022_update_port ]]
    ''')
    assert_true('module_registry_dispatch_common' in TEXT and 'module_dispatch()' in TEXT, "SS2022 common actions must use the registry dispatcher")

def test_ss2022_state_normalization_supplies_safe_defaults():
    out = run_bash("""
source ./xray_2go.sh
_G_STATE="$_STATE_DEFAULT"
_st_normalize_schema >/dev/null
printf 'enabled=%s method=%s port=%s listen=%s server=%s user=%s\\n' \\
    "$(st_get '.ss2022.enabled')" \\
    "$(st_get '.ss2022.method')" \\
    "$(st_get '.ports.ss2022')" \\
    "$(st_get '.ss2022.listen')" \\
    "$(st_get '.ss2022.server_key')" \\
    "$(st_get '.ss2022.user_key')"
""")
    assert_true(
        "enabled=false" in out
        and "method=2022-blake3-aes-256-gcm" in out
        and "port=8388" in out
        and "listen=0.0.0.0" in out
        and "server=" in out
        and "user=" in out,
        f"SS2022 normalization defaults are incomplete: {out}",
    )


def test_ss2022_key_generation_and_validation_match_method_sizes():
    out = run_bash("""
source ./xray_2go.sh
for method in 2022-blake3-aes-128-gcm 2022-blake3-aes-256-gcm; do
    key=$(crypto_gen_ss2022_key "$method")
    val_ss2022_key "$method" "$key" >/dev/null || exit 11
    printf '%s=ok\\n' "$method"
done
bad=$(printf 'not-a-base64-key')
if val_ss2022_key 2022-blake3-aes-256-gcm "$bad" >/dev/null 2>&1; then
    printf 'bad=accepted\\n'
else
    printf 'bad=rejected\\n'
fi
""")
    assert_true("2022-blake3-aes-128-gcm=ok" in out, f"AES-128 SS2022 key validation failed: {out}")
    assert_true("2022-blake3-aes-256-gcm=ok" in out, f"AES-256 SS2022 key validation failed: {out}")
    assert_true("bad=rejected" in out, f"invalid SS2022 key was accepted: {out}")


def test_ss2022_plugin_emits_xray_inbound_and_sip002_link():
    out = run_bash("""
source ./xray_2go.sh
_G_STATE="$_STATE_DEFAULT"
_st_normalize_schema >/dev/null
server=$(head -c 32 /dev/zero | base64 | tr -d '\\n')
user=$(head -c 32 /dev/zero | base64 | tr -d '\\n')
st_set '.ss2022.enabled = true | .ss2022.method = "2022-blake3-aes-256-gcm" | .ss2022.server_key = $server | .ss2022.user_key = $user | del(.ss2022.key_mode)' --arg server "$server" --arg user "$user" >/dev/null
_st_normalize_schema >/dev/null
platform_get_realip() { printf '203.0.113.10'; }
plugin_refresh_runtime >/dev/null || exit 1
plugin_is_loaded ss2022 || exit 1
ports=$(plugin_call ss2022 ports | paste -sd, -) || exit 1
inbound=$(plugin_call ss2022 inbound | jq -ec .) || exit 1
link=$(plugin_call ss2022 link) || exit 1
printf 'ports=%s\\ninbound=%s\\nlink=%s\\n' "$ports" "$inbound" "$link"
""")
    lines = dict(line.split("=", 1) for line in out.splitlines() if "=" in line and line.split("=", 1)[0] in {"ports", "inbound", "link"})
    assert_true(lines.get("ports") == "8388/tcp,8388/udp", f"SS2022 port collector is wrong: {out}")
    inbound = __import__("json").loads(lines["inbound"])
    assert_true(inbound["protocol"] == "shadowsocks", f"wrong Xray protocol: {inbound}")
    assert_true(inbound["settings"]["method"] == "2022-blake3-aes-256-gcm", f"wrong SS2022 method: {inbound}")
    assert_true(inbound["settings"]["network"] == "tcp,udp", f"SS2022 network must support TCP and UDP: {inbound}")
    assert_true(len(inbound["settings"]["clients"]) == 1, f"SS2022 must expose one generated client: {inbound}")
    assert_true(inbound["settings"]["clients"][0]["email"] == "xray2go-ss2022", f"SS2022 client email missing: {inbound}")
    link = lines.get("link", "")
    assert_true(link.startswith("ss://") and "@203.0.113.10:8388" in link, f"SS2022 SIP002 link is malformed: {link}")
    payload = link[len("ss://"):].split("@", 1)[0]
    decoded = __import__("base64").urlsafe_b64decode(payload + "=" * (-len(payload) % 4)).decode()
    assert_true(decoded.startswith("2022-blake3-aes-256-gcm:") and decoded.count(":") == 2, f"SS2022 link must encode method/server/user keys: {decoded}")


def test_ss2022_single_key_profiles_generate_inbound_and_sip002_link():
    import base64
    import json
    from urllib.parse import unquote, urlsplit

    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled = false | .uuid = "00000000-0000-4000-8000-000000000000"'
        plugin_refresh_runtime
        platform_get_realip() { printf '%s' 2001:db8::10; }
        for selection in 1 2 3; do
            prompt() { printf -v "$2" '%s' "$selection"; }
            install_plan_ss2022_update_method >/dev/null
            _module_ss2022_enable_prepare
            install_plan_validate >/dev/null
            plugin_call ss2022 inbound | jq -c .
            plugin_call ss2022 link
        done
    ''', timeout=35)
    inbounds = [json.loads(line) for line in out.splitlines() if line.startswith('{')]
    links = [urlsplit(line) for line in out.splitlines() if line.startswith('ss://')]
    methods = (
        ('2022-blake3-aes-256-gcm', 32),
        ('2022-blake3-aes-128-gcm', 16),
        ('2022-blake3-chacha20-poly1305', 32),
    )
    assert len(inbounds) == len(links) == len(methods)
    for inbound, link, (method, key_bytes) in zip(inbounds, links, methods, strict=True):
        settings = inbound['settings']
        assert inbound['protocol'] == 'shadowsocks' and settings['network'] == 'tcp,udp'
        assert settings['method'] == method and 'clients' not in settings
        key = settings['password']
        assert len(base64.b64decode(key, validate=True)) == key_bytes
        assert link.username == method and unquote(link.password or '') == key
        assert link.hostname == '2001:db8::10' and link.port == 8388


def test_ss2022_runtime_config_uses_plugin_collector():
    out = run_bash("""
source ./xray_2go.sh
_G_STATE="$_STATE_DEFAULT"
_st_normalize_schema >/dev/null
server=$(head -c 32 /dev/zero | base64 | tr -d '\\n')
user=$(head -c 32 /dev/zero | base64 | tr -d '\\n')
st_set '.uuid = "00000000-0000-4000-8000-000000000000" | .argo.enabled = false | .ss2022.enabled = true | .ss2022.server_key = $server | .ss2022.user_key = $user' --arg server "$server" --arg user "$user" >/dev/null
plugin_refresh_runtime >/dev/null || exit 1
plugin_is_loaded ss2022 || exit 1
platform_get_realip() { printf '203.0.113.10'; }
config_synthesize | jq -ec '{count:(.inbounds|length), ss:(.inbounds[] | select(.protocol == "shadowsocks") | {port,listen,method:.settings.method,network:.settings.network})}'
""")
    assert_true('"count":1' in out and '"ss":{"port":8388' in out and '"method":"2022-blake3-aes-256-gcm"' in out, f"SS2022 config synthesis failed: {out}")


def test_ss2022_enable_prepare_generates_one_key_by_default():
    out = run_bash("""
source ./xray_2go.sh
_G_STATE="$_STATE_DEFAULT"
_st_normalize_schema >/dev/null
st_set '.argo.enabled = false | .ss2022.enabled = false' >/dev/null
_module_ss2022_enable_prepare >/dev/null
method=$(st_get '.ss2022.method')
server=$(st_get '.ss2022.server_key')
user=$(st_get '.ss2022.user_key')
val_ss2022_key "$method" "$server" >/dev/null || exit 11
[[ -z "$user" ]] || exit 12
printf 'enabled=%s method=%s server_len=%s user_len=%s\\n' "$(st_get '.ss2022.enabled')" "$method" "$(printf '%s' "$server" | wc -c)" "$(printf '%s' "$user" | wc -c)"
""")
    assert_true("enabled=true" in out and "method=2022-blake3-aes-256-gcm" in out, f"SS2022 enable preparation failed: {out}")
    assert_true("server_len=44" in out and "user_len=0" in out, f"SS2022 generated key lengths are wrong: {out}")


def test_ss2022_install_plan_validation_accepts_enabled_state():
    out = run_bash("""
source ./xray_2go.sh
_G_STATE="$_STATE_DEFAULT"
_st_normalize_schema >/dev/null
server=$(head -c 32 /dev/zero | base64 | tr -d '\\n')
user=$(head -c 32 /dev/zero | base64 | tr -d '\\n')
st_set '.uuid = "00000000-0000-4000-8000-000000000000" | .argo.enabled = false | .ss2022.enabled = true | .ss2022.server_key = $server | .ss2022.user_key = $user' --arg server "$server" --arg user "$user" >/dev/null
install_plan_validate >/dev/null
printf 'validated\\n'
""")
    assert_true("validated" in out, f"SS2022 install-plan validation rejected valid state: {out}")



def test_ss2022_transaction_rolls_back_state_and_disk_on_apply_failure():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        _ss2022_update_credentials install 2022-blake3-aes-256-gcm dual
        _module_ss2022_enable_prepare
        st_persist
        before=$(st_get '.ss2022')
        printf 'original' > "$CONFIG_FILE"
        config_apply() { printf 'failed change' > "$CONFIG_FILE"; return 37; }
        prompt() { printf -v "$2" '%s' 3; }
        if module_ss2022_update_method; then exit 1; fi
        [[ $(st_get '.ss2022') == "$before" ]]
        [[ $(jq '.ss2022' "$STATE_FILE") == "$before" ]]
        [[ $(<"$CONFIG_FILE") == original ]]
        if module_ss2022_regenerate_keys; then exit 1; fi
        [[ $(st_get '.ss2022') == "$before" ]]
        prompt() { printf -v "$2" '%s' 127.0.0.1; }
        if module_ss2022_update_listen; then exit 1; fi
        [[ $(st_get '.ss2022.listen') == 0.0.0.0 ]]
    ''', timeout=40)


def test_ss2022_draft_disable_and_reenable_preserves_legacy_credentials():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        _ss2022_update_credentials install 2022-blake3-aes-256-gcm dual
        _module_ss2022_enable_prepare
        before=$(st_get '.ss2022')
        install_plan_ss2022_toggle
        [[ $(st_get '.ss2022.enabled') == false ]]
        install_plan_ss2022_toggle
        [[ $(st_get '.ss2022') == "$before" ]]
    ''')


def test_ss2022_runtime_switch_and_rotation_preserve_profile():
    run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        _ss2022_update_credentials install 2022-blake3-aes-256-gcm dual
        _module_ss2022_enable_prepare
        st_persist
        plugin_refresh_runtime
        config_apply() { plugin_call ss2022 inbound > "$CONFIG_FILE"; }
        fw_reconcile() { :; }
        config_print_nodes() { :; }
        prompt() { printf -v "$2" '%s' "$selection"; }
        selection=3
        module_ss2022_update_method
        [[ $(st_get '.ss2022.key_mode') == single && -z $(st_get '.ss2022.user_key') ]]
        jq -e '.ss2022.key_mode == "single" and .ss2022.method == "2022-blake3-chacha20-poly1305"' "$STATE_FILE" >/dev/null
        jq -e '.settings | has("clients") | not' "$CONFIG_FILE" >/dev/null
        first=$(st_get '.ss2022.server_key')
        module_ss2022_regenerate_keys
        [[ $(st_get '.ss2022.server_key') != "$first" && -z $(st_get '.ss2022.user_key') ]]
        selection=5
        module_ss2022_update_method
        [[ $(st_get '.ss2022.key_mode') == dual ]]
        jq -e '.settings.method == "2022-blake3-aes-128-gcm" and (.settings.clients | length == 1)' "$CONFIG_FILE" >/dev/null
        if _ss2022_update_credentials install 2022-blake3-chacha20-poly1305 dual; then exit 1; fi
    ''', timeout=40)


def test_port_update_starts_transaction_before_state_mutation():
    out = run_bash("""
source ./xray_2go.sh
svc_enabled_state() { printf disabled; }
_G_STATE="$_STATE_DEFAULT"
_st_normalize_schema >/dev/null
rm -f "$STATE_FILE"
port_mgr_in_use() { return 1; }
port_mgr_in_use_udp() { return 1; }
fw_reconcile() { return 0; }
config_print_nodes() { :; }
prompt() { printf -v "$2" '%s' 10006; }
config_apply() { return 37; }
module_ss2022_update_port >/dev/null 2>&1; rc=$?
printf 'fail_rc=%s mem=%s file=%s\\n' "$rc" "$(port_of ss2022)" "$([ -f "$STATE_FILE" ] && printf yes || printf no)"
config_apply() { return 0; }
prompt() { printf -v "$2" '%s' 10007; }
_msg_file=$(mktemp)
module_ss2022_update_port >"$_msg_file" 2>&1; rc=$?
printf 'ok_rc=%s mem=%s disk=%s\\n' "$rc" "$(port_of ss2022)" "$(jq -r '.ports.ss2022' "$STATE_FILE")"
grep -q 'Shadowsocks 2022 端口已更新: 10007（TCP/UDP）' "$_msg_file" && printf 'msg=ok\\n'; rm -f "$_msg_file"
""")
    assert_true("fail_rc=1 mem=8388 file=no" in out, f"port update must roll back in-memory state even without state.json: {out}")
    assert_true("ok_rc=0 mem=10007 disk=10007" in out, f"port update must persist the new port: {out}")
    assert_true("msg=ok" in out, f"port update message should name the module and protocol: {out}")


def test_transaction_refreshes_state_after_lock():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init || exit 1
        st_set '.cforigin.path="/before" | .cforigin.domain="before.example.net"'
        st_persist || exit 1
        update() { st_set "$1" && st_persist; }
        (_transaction_run "first edit" update '.cforigin.path="/first"') || exit 1
        _transaction_run "second edit" update '.cforigin.domain="second.example.net"' || exit 1
        jq -e '.cforigin.path=="/first" and .cforigin.domain=="second.example.net"' "$STATE_FILE" >/dev/null || exit 1
        printf 'BOTH_EDITS_RETAINED\n'
    ''', timeout=30)
    assert 'BOTH_EDITS_RETAINED' in out, out


def test_cforigin_field_save_rolls_back():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init || exit 1
        st_set '.cforigin.enabled=true | .cforigin.path="/before"' || exit 1
        st_persist || exit 1
        printf 'old config' > "$CONFIG_FILE"
        prompt() { printf -v "$2" '%s' '/after'; }
        config_apply() { printf 'new config' > "$CONFIG_FILE" && printf 'APPLIED\n'; }
        st_persist() { return 1; }
        if module_cforigin_update_path; then exit 1; fi
        [[ $(st_get '.cforigin.path') == /before ]] || exit 1
        jq -e '.cforigin.path=="/before"' "$STATE_FILE" >/dev/null || exit 1
        [[ $(<"$CONFIG_FILE") == 'old config' ]] || exit 1
        printf 'FIELD_SAVE_ROLLED_BACK\n'
    ''', timeout=30)
    assert 'APPLIED' in out and 'FIELD_SAVE_ROLLED_BACK' in out, out


def test_argo_runtime_publish_restores_failed_token_switch():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init || exit 1
        st_set '.argo.enabled=true | .argo.domain="argo.fixture.invalid" | .ports.argo=29991' || exit 1
        st_persist || exit 1
        printf '%s' '{"TunnelID":"old-id"}' > "$WORK_DIR/tunnel.json"
        printf 'old yaml' > "$WORK_DIR/tunnel.yml"
        prompt_secret() { printf -v "$2" '%0120d' 1; }
        svc_apply_tunnel() {
            [[ -n $(st_get '.argo.token') && ! -e "$WORK_DIR/tunnel.json" ]] || return 1
            printf 'TOKEN_SELECTED\n'
        }
        config_apply() { return 0; }
        svc_exec_mut() { [[ $1 != restart ]]; }
        if module_argo_update_action auth; then exit 1; fi
        [[ -z $(st_get '.argo.token') ]] || exit 1
        jq -e '.argo.token == null' "$STATE_FILE" >/dev/null || exit 1
        [[ $(<"$WORK_DIR/tunnel.yml") == 'old yaml' && -f "$WORK_DIR/tunnel.json" ]] || exit 1
        printf 'TOKEN_SWITCH_ROLLED_BACK\n'
    ''', timeout=35)
    assert 'TOKEN_SELECTED' in out and 'TOKEN_SWITCH_ROLLED_BACK' in out, out


def test_argo_runtime_switch_requires_local_health_before_commit():
    out = run_bash(r'''
        source ./xray_2go.sh
        st_init || exit 1
        st_set '.argo.enabled=true | .argo.domain="argo.fixture.invalid" | .ports.argo=29991' || exit 1
        st_persist || exit 1
        printf '%s' '{"TunnelID":"old-id"}' > "$WORK_DIR/tunnel.json"
        printf 'old yaml' > "$WORK_DIR/tunnel.yml"
        printf 'old env' > "$_ARGO_ENV_FILE"
        printf 'old config' > "$CONFIG_FILE"
        printf 'ufw:29991/tcp\n' > "$_FW_RULES_FILE"
        printf '29991/tcp\n' > "$_FW_PORTS_FILE"
        files=("$STATE_FILE" "$WORK_DIR/tunnel.json" "$WORK_DIR/tunnel.yml" "$_ARGO_ENV_FILE"
            "$CONFIG_FILE" "$_FW_RULES_FILE" "$_FW_PORTS_FILE")
        for file in "${files[@]}"; do cp "$file" "$file.before" || exit 1; done

        active=1 restarts=0 probes=0 reconciles=0
        is_systemd() { return 0; }; _svc_systemd_inactive_state() { return 1; }
        boot="$_SVC_SYSTEMD_DIR/multi-user.target.wants/$_SVC_TUNNEL.service"
        mkdir -p "${boot%/*}"
        _svc_tpl_tunnel_systemd credentials > "$_SVC_SYSTEMD_DIR/$_SVC_TUNNEL.service"
        svc_exec() { [[ $1 == status && $2 == "$_SVC_TUNNEL" && $active == 1 ]] || return 3; }
        svc_enabled_state() {
            if [[ $1 == "$_SVC_TUNNEL" && -L $boot ]]; then printf enabled; else printf disabled; fi
        }
        svc_exec_mut() {
            [[ $2 == "$_SVC_TUNNEL" ]] || return 1
            case "$1" in
                enable)
                    [[ $failure != enable ]] || return 1
                    ln -s "../$_SVC_TUNNEL.service" "$boot" ;;
                start)
                    [[ -f "$WORK_DIR/tunnel.json" && $(<"$_ARGO_ENV_FILE") == 'old env' ]] || return 1
                    active=1 ;;
                restart)
                    restarts=$((restarts+1))
                    if [[ $failure == health ]]; then active=0; fi ;;
                *) return 1 ;;
            esac
        }
        systemctl() { if [[ $1 == status ]]; then printf 'RAW_TUNNEL_DIAGNOSTICS\n'; fi; }
        journalctl() { printf 'RAW_TUNNEL_DIAGNOSTICS\n'; }
        sleep() { :; }
        prompt_secret() { printf -v "$2" '%0120d' 1; }
        svc_apply_tunnel() { printf 'new env' > "$_ARGO_ENV_FILE"; }
        config_apply() { printf 'new config' > "$CONFIG_FILE"; }
        fw_reconcile() { reconciles=$((reconciles+1)); }
        _fw_restore_managed_snapshot() { :; }
        argo_check_health() { probes=$((probes+1)); }
        config_print_nodes() { :; }

        for failure in health enable; do
            if module_argo_update_auth; then printf 'COMMITTED_%s\n' "$failure"; exit 0; fi
            for file in "${files[@]}"; do cmp -s "$file" "$file.before" || exit 1; done
            [[ -z $(st_get '.argo.token') && $active == 1 && ! -L $boot ]] || exit 1
            [[ $restarts == 1 && $probes == 0 && $reconciles == 0 ]] || exit 1
            [[ -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]] || exit 1
        done
        failure=none
        module_argo_update_auth || exit 1
        [[ $restarts == 2 && $active == 1 && -L $boot && $probes == 1 && $reconciles == 1 ]] || exit 1
        jq -e '.argo.token | length == 120' "$STATE_FILE" >/dev/null || exit 1
        printf 'HEALTH_CHECKED_BEFORE_COMMIT\n'
    ''', timeout=45)
    assert 'HEALTH_CHECKED_BEFORE_COMMIT' in out, out
    assert 'RAW_TUNNEL_DIAGNOSTICS' not in out, out


def test_first_deploy_rechecks_shared_certificate_after_last_issuer():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.cforigin += {enabled:true,origin_tls:true,domain:"origin.example.org",protocol:"ws",path:"/edge",edge_port:443,listen:"0.0.0.0",cert:$c,key:$k} | .vlquic.enabled=true' \
            --arg c "$WORK_DIR/fullchain.pem" --arg k "$WORK_DIR/privkey.pem"
        issue() {
            openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$1" \
                -keyout "$WORK_DIR/privkey.pem" -out "$WORK_DIR/fullchain.pem" >/dev/null 2>&1
        }
        mkdir -p "$WORK_DIR"
        issue origin.example.org
        _cforigin_check_ready plan
        _vlquic_apply_cert() { issue h3.example.org && touch "$WORK_DIR/issued"; }
        module_xray_install_core() { touch "$WORK_DIR/started"; }
        if _install_issue_certs_and_start; then exit 1; fi
        [[ -f $WORK_DIR/issued && ! -e $WORK_DIR/started ]]
    ''')


def test_cforigin_plan_defers_certificate_issuance():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init || exit 1
        _G_INIT_SYS=openrc
        svc_exec() { [[ $1 == status ]] && return 1; return 0; }
        st_set '.argo.enabled=false | .cforigin.enabled=true' || exit 1
        plugin_refresh_runtime || exit 1
        prompt() {
            case "$2" in
                _domain) printf -v "$2" '%s' 'origin.fixture.invalid' ;;
                _email_input) printf -v "$2" '%s' 'admin@fixture.invalid' ;;
                _c) printf -v "$2" '%s' "$confirm" ;;
                *) printf -v "$2" '%s' '' ;;
            esac
        }
        prompt_secret() { printf -v "$2" '%s' 'fixture-token'; }
        acme_issue_cf_token_to_state() {
            printf 'ISSUER_CALLED\n'
            [[ $confirm == y ]] || exit 1
            local dir="$_CERT_DIR/$2"
            mkdir -p "$dir" || return 1
            printf 'replacement' > "$dir/fullchain.pem"
            printf 'private fixture' > "$dir/privkey.pem"
            [[ $issue_result == ok ]] || return 1
            openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$2" \
                -keyout "$dir/privkey.pem" -out "$dir/fullchain.pem" >/dev/null 2>&1 || return 1
            st_set '.cforigin.cert = $c | .cforigin.key = $k' --arg c "$dir/fullchain.pem" --arg k "$dir/privkey.pem"
        }
        _install_check_port_conflicts() { return 0; }
        module_xray_install_core() { printf 'CORE_CALLED\n'; }
        config_print_nodes() { return 0; }
        confirm=n
        install_plan_cforigin_update_cert || exit 1
        [[ -z $(st_get '.cforigin.cert') ]] || exit 1
        if install_wizard_confirm; then exit 1; fi
        confirm=y
        issue_result=fail
        dir="$_CERT_DIR/origin.fixture.invalid"
        mkdir -p "$dir" || exit 1
        printf 'existing certificate' > "$dir/fullchain.pem"
        if install_wizard_confirm; then exit 1; fi
        [[ $(<"$dir/fullchain.pem") == 'existing certificate' && ! -e "$dir/privkey.pem" ]] || exit 1
        [[ $(st_get '.cforigin.domain') == origin.fixture.invalid ]] || exit 1
        issue_result=ok
        install_wizard_confirm || exit 1
    ''', timeout=45)
    assert out.count('ISSUER_CALLED') == 2 and out.count('CORE_CALLED') == 1, out


def test_certificate_check_reports_missing_openssl_before_invalid_certificate():
    out = run_bash(r'''
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR"
        touch "$WORK_DIR/cert.pem" "$WORK_DIR/key.pem"
        if PATH="$WORK_DIR" _check_tls_certificate H3 example.org "$WORK_DIR/cert.pem" "$WORK_DIR/key.pem"; then exit 1; fi
    ''')
    assert 'openssl' in out.lower() and '证书不覆盖' not in out, out


def test_direct_h3_certificate_validation_and_rollback():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        mkdir -p "$WORK_DIR"
        for domain in old.fixture.invalid new.fixture.invalid; do
            openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$domain" \
                -keyout "$WORK_DIR/$domain.key" -out "$WORK_DIR/$domain.crt" >/dev/null 2>&1
        done
        old=old.fixture.invalid
        new=new.fixture.invalid
        st_set '.vlquic.enabled=true | .vlquic.domain=$d | .vlquic.cert=$c | .vlquic.key=$k' \
            --arg d "$old" --arg c "$WORK_DIR/$old.crt" --arg k "$WORK_DIR/$old.key"
        st_persist
        printf 'old-config' > "$CONFIG_FILE"
        prompt() { IFS= read -r "$2"; }
        prompt_secret() { IFS= read -r "$2"; }
        fw_reconcile() { return 0; }
        config_print_nodes() { return 0; }
        config_apply() {
            printf 'CONFIG_APPLY_CALLED\n'
            printf 'new-config' > "$CONFIG_FILE"
            [[ $apply_result == ok ]]
        }
        update_cert() {
            module_vlquic_update_cert <<< "$new"$'\n4\n'"$WORK_DIR/$1.crt"$'\n'"$WORK_DIR/$2.key"
        }
        apply_result=ok
        if update_cert "$old" "$old"; then exit 1; fi
        if update_cert "$new" "$old"; then exit 1; fi
        apply_result=fail
        if update_cert "$new" "$new"; then exit 1; fi
        [[ $(st_get '.vlquic.domain') == "$old" && $(<"$CONFIG_FILE") == old-config ]]
        jq -e --arg d "$old" '.vlquic.domain == $d' "$STATE_FILE" >/dev/null
        apply_result=ok
        update_cert "$new" "$new"
        jq -e --arg d "$new" '.vlquic.domain == $d' "$STATE_FILE" >/dev/null
    ''', timeout=36)
    assert out.count('CONFIG_APPLY_CALLED') == 2, out


def test_runtime_tls_rotation_reloads_same_paths_and_rolls_back():
    for inbound in ('cforigin', 'vlquic'):
        run_bash(f'inbound={inbound}\n' + r'''
            source ./xray_2go.sh
            set -e
            [[ "$WORK_DIR" == "$X2G_TEST_ROOT/etc/xray2go" ]]
            domain=rotate.fixture.invalid
            dir="$_CERT_DIR/$domain"
            cert="$dir/fullchain.pem"
            key="$dir/privkey.pem"
            mkdir -p "$dir"
            for version in old replacement; do
                openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
                    -subj "/CN=$domain" -keyout "$WORK_DIR/$version.key" \
                    -out "$WORK_DIR/$version.pem" >/dev/null 2>&1
            done
            cp "$WORK_DIR/old.pem" "$cert"
            cp "$WORK_DIR/old.key" "$key"
            st_init
            st_set '.argo.enabled=false |
                    .[$m] += {enabled:true, domain:$d, cert:$c, key:$k, origin_tls:true}' \
                --arg m "$inbound" --arg d "$domain" --arg c "$cert" --arg k "$key"
            st_persist
            plugin_refresh_runtime
            config_synthesize > "$WORK_DIR/baseline"
            printf '%s' "$(<"$WORK_DIR/baseline")" > "$CONFIG_FILE"
            sha256sum < "$CONFIG_FILE" | awk '{printf "%s", $1}' > "$_CONFIG_HASH_FILE"
            cat > "$XRAY_BIN" <<'XRAY'
#!/bin/bash
[[ $1 == -test && $2 == -c && -f $3 ]] || exit 12
root="$X2G_TEST_ROOT/etc/xray2go"
printf 'checked\n' >> "$root/validations"
[[ ! -f "$root/reject-config" ]]
XRAY
            chmod 700 "$XRAY_BIN"
            is_systemd() { return 1; }
            is_openrc() { return 1; }
            svc_exec() { [[ $1 == status && $2 == "$_SVC_XRAY" ]]; }
            svc_is_enabled() { [[ $1 == "$_SVC_XRAY" ]]; }
            svc_enabled_state() { if [[ $1 == "$_SVC_XRAY" ]]; then printf enabled; else printf disabled; fi; }
            svc_apply_xray() { return 0; }
            svc_reload_daemon() { return 0; }
            svc_verify_health() { return 0; }
            svc_exec_mut() {
                [[ $1 == restart && $2 == "$_SVC_XRAY" ]] || return 13
                [[ -s "$WORK_DIR/validations" ]] || return 14
                if cmp -s "$cert" "$WORK_DIR/old.pem"; then
                    printf 'old\n' >> "$WORK_DIR/restarts"
                else
                    printf 'replacement\n' >> "$WORK_DIR/restarts"
                    [[ $outcome != reject-restart ]]
                fi
            }
            fw_reconcile() { return 0; }
            config_print_nodes() { return 0; }
            cforigin_print_cloudflare_hint() { return 0; }
            prompt() { IFS= read -r "$2"; }
            issue() {
                cp "$WORK_DIR/$version.pem" "$cert" && cp "$WORK_DIR/$version.key" "$key" &&
                    st_set '.[$m] += {cert:$c,key:$k}' --arg m "$inbound" --arg c "$cert" --arg k "$key"
            }
            acme_issue_http01_to_state() { issue; }
            acme_issue_http01() { issue; }
            rotate() { "module_${inbound}_update_cert" <<< "$domain"$'\n3\nadmin@fixture.invalid'; }
            outcome=ok
            version=old
            rotate
            [[ ! -e "$WORK_DIR/restarts" ]]
            version=replacement
            : > "$WORK_DIR/reject-config"
            if rotate; then exit 41; fi
            [[ ! -e "$WORK_DIR/restarts" ]]
            cmp -s "$cert" "$WORK_DIR/old.pem"
            cmp -s "$key" "$WORK_DIR/old.key"
            [[ -s "$WORK_DIR/config_failed.json" ]]
            mv "$WORK_DIR/reject-config" "$WORK_DIR/did-reject-config"
            outcome=reject-restart
            if rotate; then exit 42; fi
            [[ $(<"$WORK_DIR/restarts") == $'replacement\nold' ]]
            cmp -s "$cert" "$WORK_DIR/old.pem"
            cmp -s "$key" "$WORK_DIR/old.key"
            outcome=ok
            rotate
            [[ $(<"$WORK_DIR/restarts") == $'replacement\nold\nreplacement' ]]
            cmp -s "$cert" "$WORK_DIR/replacement.pem"
            [[ $(<"$CONFIG_FILE") == "$(<"$WORK_DIR/baseline")" ]]
            [[ -s "$WORK_DIR/config_failed.json" ]]
            st_set '.[$m].enabled=false' --arg m "$inbound"
            st_persist
            before=$(wc -l < "$WORK_DIR/validations")
            version=old
            rotate
            cmp -s "$cert" "$WORK_DIR/old.pem"
            [[ $(wc -l < "$WORK_DIR/validations") == "$before" ]]
            [[ $(<"$WORK_DIR/restarts") == $'replacement\nold\nreplacement' ]]
        ''', timeout=90)


def test_runtime_tls_rotation_reloads_an_enabled_peer_of_the_edited_inbound():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        domain=rotate.fixture.invalid
        dir="$_CERT_DIR/$domain"
        cert="$dir/fullchain.pem" key="$dir/privkey.pem"
        mkdir -p "$dir"
        peer_domain=origin.fixture.invalid
        for version in old replacement wrong; do
            hosts="DNS:$domain"
            if [[ $version != wrong ]]; then hosts+=",DNS:$peer_domain"; fi
            openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
                -subj "/CN=$domain" -addext "subjectAltName=$hosts" -keyout "$WORK_DIR/$version.key" \
                -out "$WORK_DIR/$version.pem" >/dev/null 2>&1
        done
        cp "$WORK_DIR/old.pem" "$cert"
        cp "$WORK_DIR/old.key" "$key"
        ln -s "${cert#"$WORK_DIR"/}" "$WORK_DIR/peer.pem"
        ln -s "${key#"$WORK_DIR"/}" "$WORK_DIR/peer.key"
        st_init
        st_set '.argo.enabled=false | .vlquic.enabled=false |
                .cforigin += {enabled:true, origin_tls:true, domain:$d, cert:$c, key:$k}' \
            --arg d "$peer_domain" --arg c "$WORK_DIR/peer.pem" --arg k "$WORK_DIR/peer.key"
        st_persist
        svc_status() { [[ $1 == "$_SVC_XRAY" ]]; }
        svc_enabled_status() { [[ $1 == "$_SVC_XRAY" ]]; }
        svc_enabled_state() { if [[ $1 == "$_SVC_XRAY" ]]; then printf enabled; else printf disabled; fi; }
        svc_reload_daemon() { return 0; }
        svc_exec_mut() { [[ $1 == restart && $2 == "$_SVC_XRAY" ]]; }
        svc_verify_health() { return 0; }
        fw_reconcile() { return 0; }
        config_apply() {
            [[ $1 == tls && $2 == force ]] || exit 81
            cmp -s "$cert" "$WORK_DIR/replacement.pem" || exit 82
            printf 'reload\n' >> "$WORK_DIR/reloads"
            [[ $outcome == ok ]]
        }
        prompt() { IFS= read -r "$2"; }
        acme_issue_http01() {
            mkdir -p "$dir" && cp "$WORK_DIR/$new_version.pem" "$cert" && cp "$WORK_DIR/$new_version.key" "$key" &&
                st_set '.vlquic += {cert:$c,key:$k}' --arg c "$cert" --arg k "$key"
        }
        rotate() { module_vlquic_update_cert <<< "$domain"$'\n3\nadmin@fixture.invalid'; }
        outcome=ok new_version=wrong
        for enabled in true false; do
            st_set '.cforigin.enabled=$enabled' --argjson enabled "$enabled"
            st_persist
            if rotate; then echo '未校验共享证书覆盖 CF Origin 的域名'; exit 88; fi
            [[ ! -e "$WORK_DIR/reloads" ]]
            cmp -s "$WORK_DIR/peer.pem" "$WORK_DIR/old.pem"
            cmp -s "$key" "$WORK_DIR/old.key"
        done
        new_version=replacement
        rotate
        [[ ! -e "$WORK_DIR/reloads" ]]
        cp "$WORK_DIR/old.pem" "$cert"
        cp "$WORK_DIR/old.key" "$key"
        st_set '.cforigin.enabled=true | .vlquic.cert="" | .vlquic.key=""'
        st_persist
        outcome=fail
        if rotate; then echo '换证绕过了启用中的 CF Origin'; exit 83; fi
        [[ $(<"$WORK_DIR/reloads") == reload ]]
        cmp -s "$WORK_DIR/peer.pem" "$WORK_DIR/old.pem"
        cmp -s "$key" "$WORK_DIR/old.key"
        [[ $(st_get '.vlquic.cert') == '' ]]
        outcome=ok
        rotate
        [[ $(<"$WORK_DIR/reloads") == $'reload\nreload' ]]
        cmp -s "$WORK_DIR/peer.pem" "$WORK_DIR/replacement.pem"
        [[ $(st_get '.vlquic.enabled') == false ]]
        mv "$_CERT_DIR" "$_CERT_DIR"$'\n'
        ln -s "$_CERT_DIR"$'\n' "$_CERT_DIR"
        mv "$dir" "$dir.missing"
        ln -sf "${_CERT_DIR#"$WORK_DIR"/}"$'\n'"/$domain/fullchain.pem" "$WORK_DIR/peer.pem"
        ln -sf "${_CERT_DIR#"$WORK_DIR"/}"$'\n'"/$domain/privkey.pem" "$WORK_DIR/peer.key"
        [[ -L "$WORK_DIR/peer.pem" && ! -e "$WORK_DIR/peer.pem" ]]
        rotate
        [[ $(<"$WORK_DIR/reloads") == $'reload\nreload\nreload' ]]
    ''', timeout=58)


def test_console_cert_reconfirms_when_the_enabled_peer_changes_after_preview():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        domain=rotate.fixture.invalid
        dir="$_CERT_DIR/$domain"
        st_init
        st_set '.argo.enabled=false | .vlquic.enabled=false | .cforigin.enabled=false'
        st_persist
        svc_status() { return 1; }
        svc_enabled_status() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_reload_daemon() { return 0; }
        svc_exec_mut() { exit 84; }
        fw_reconcile() { exit 85; }
        _pause() { :; }
        acme_issue_http01() { : > "$WORK_DIR/unconfirmed-write"; return 1; }
        confirmations=0
        prompt() {
            if [[ $1 == '确认提交证书配置？(y/N): ' ]]; then
                confirmations=$((confirmations+1))
                if [[ $confirmations == 1 ]]; then
                    (
                        st_set '.cforigin += {enabled:true, origin_tls:true, domain:$d, cert:$c, key:$k}' \
                            --arg d "$domain" --arg c "$dir/fullchain.pem" --arg k "$dir/privkey.pem"
                        st_persist
                    ) || exit 86
                    printf -v "$2" y
                else
                    printf -v "$2" ''
                fi
                return 0
            fi
            IFS= read -r "$2"
        }
        _workbench_certificates vlquic 1 <<< $'1\n'"$domain"$'\n3\nadmin@fixture.invalid\n0'
        [[ ! -e "$WORK_DIR/unconfirmed-write" ]] || { echo '未经重新确认就签发'; exit 87; }
        [[ $confirmations == 2 ]]
        [[ $(jq -r '.cforigin.enabled' "$STATE_FILE") == true ]]
        [[ $(jq -r '.vlquic.enabled' "$STATE_FILE") == false ]]
    ''', timeout=35)
    assert 'Xray 可能重新加载' in out
    assert 'CF Origin' in out


def test_console_cert_reconfirms_after_another_session_replaces_retained_files():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        domain=origin.fixture.invalid
        mkdir -p "$WORK_DIR"
        st_init
        for version in old latest; do
            openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
                -subj "/CN=$domain" -keyout "$WORK_DIR/$version.key" \
                -out "$WORK_DIR/$version.pem" >/dev/null 2>&1
        done
        st_set '.argo.enabled=false | .cforigin += {enabled:false, origin_tls:true, domain:$d, cert:$c, key:$k}' \
            --arg d "$domain" --arg c "$WORK_DIR/old.pem" --arg k "$WORK_DIR/old.key"
        st_persist
        svc_status() { return 1; }
        svc_enabled_status() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_reload_daemon() { return 0; }
        svc_exec_mut() { exit 81; }
        fw_reconcile() { exit 82; }
        _pause() { :; }
        confirmations=0
        prompt() {
            if [[ $1 == '确认提交证书配置？(y/N): ' ]]; then
                confirmations=$((confirmations+1))
                if [[ $confirmations == 1 ]]; then
                    (
                        st_set '.cforigin += {cert:$c, key:$k, acme_method:"manual"}' \
                            --arg c "$WORK_DIR/latest.pem" --arg k "$WORK_DIR/latest.key"
                        st_persist
                    ) || exit 83
                    printf -v "$2" y
                else
                    printf -v "$2" ''
                fi
                return 0
            fi
            IFS= read -r "$2"
        }
        _workbench_certificates cforigin 1 <<< $'1\n\n5\n0'
        [[ $(jq -r '.cforigin.cert' "$STATE_FILE") == "$WORK_DIR/latest.pem" ]]
        [[ $(jq -r '.cforigin.key' "$STATE_FILE") == "$WORK_DIR/latest.key" ]]
        [[ $(jq -r '.cforigin.acme_method' "$STATE_FILE") == manual ]]
        [[ $confirmations == 2 ]]
    ''', timeout=40)
    assert '请确认沿用最新保存的文件' in out


def test_config_failed_diagnostic_survives_rollback_and_reports_save_failure():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        [[ "$WORK_DIR" == "$X2G_TEST_ROOT/etc/xray2go" ]]
        st_init
        st_persist
        is_systemd() { return 1; }
        is_openrc() { return 1; }
        svc_exec() { return 1; }
        svc_is_enabled() { return 1; }
        svc_enabled_state() { printf disabled; }
        svc_reload_daemon() { return 0; }
        fw_reconcile() { return 0; }
        config_synthesize() { printf '%s\n' "$candidate"; }
        printf '#!/bin/bash\nexit 1\n' > "$XRAY_BIN"
        chmod 700 "$XRAY_BIN"
        printf 'running-config' > "$CONFIG_FILE"
        diag="$WORK_DIR/config_failed.json"
        printf 'older-failure' > "$diag"
        chmod 644 "$diag"
        candidate='{"test":"latest failed config"}'
        if _commit; then exit 43; fi
        [[ $(<"$CONFIG_FILE") == running-config && $(<"$diag") == "$candidate" ]]
        [[ $(stat -c '%u:%a' "$diag") == "$(id -u):600" ]]
        mv "$diag" "$WORK_DIR/saved-failure"
        mkdir "$diag"
        if _commit; then exit 44; fi
        [[ -z $(ls -A "$diag") && $(<"$CONFIG_FILE") == running-config ]]
    ''')
    assert out.count('已保留') == 1 and 'config_failed.json 保存失败' in out, out


def test_direct_h3_plan_defers_certificate_issuance():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        set -e
        st_init
        _G_INIT_SYS=openrc
        svc_exec() { [[ $1 == status ]] && return 1; return 0; }
        st_set '.argo.enabled=false | .vlquic.enabled=true'
        plugin_refresh_runtime
        clear() { :; }
        prompt() {
            case "$2" in
                _domain) printf -v "$2" '%s' h3.fixture.invalid ;;
                _source) printf -v "$2" '%s' 3 ;;
                _email_input) printf -v "$2" '%s' admin@fixture.invalid ;;
                _c) printf -v "$2" '%s' "$confirm" ;;
            esac
        }
        acme_issue_http01() {
            printf 'H3_ISSUER_CALLED\n'
            [[ $confirm == y ]] || exit 1
            local dir="$_CERT_DIR/$1"
            mkdir -p "$dir" || return 1
            printf 'replacement' > "$dir/fullchain.pem"
            printf 'fixture key' > "$dir/privkey.pem"
            [[ $issue_result == ok ]] || return 1
            openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$1" \
                -keyout "$dir/privkey.pem" -out "$dir/fullchain.pem" >/dev/null 2>&1 || return 1
            st_set '.vlquic.cert = $c | .vlquic.key = $k' --arg c "$dir/fullchain.pem" --arg k "$dir/privkey.pem"
        }
        _install_check_port_conflicts() { return 0; }
        module_xray_install_core() { printf 'CORE_CALLED\n'; }
        config_print_nodes() { return 0; }
        confirm=n
        install_plan_vlquic_update_cert
        [[ -z $(st_get '.vlquic.cert') ]]
        if install_wizard_confirm; then exit 1; fi
        confirm=y
        issue_result=fail
        dir="$_CERT_DIR/h3.fixture.invalid"
        mkdir -p "$dir"
        printf 'existing certificate' > "$dir/fullchain.pem"
        if install_wizard_confirm; then exit 1; fi
        [[ $(<"$dir/fullchain.pem") == 'existing certificate' && ! -e "$dir/privkey.pem" ]]
        [[ $(st_get '.vlquic.domain') == h3.fixture.invalid ]]
        issue_result=ok
        install_wizard_confirm
    ''', timeout=45)
    assert out.count('H3_ISSUER_CALLED') == 2 and out.count('CORE_CALLED') == 1, out


def test_draft_and_runtime_reuse_transport_and_port_input_rules():
    run_bash(r"""
        source ./xray_2go.sh
        st_init
        st_set '.ff.enabled = false | .ff.protocol = "ws" |
                .cforigin.protocol = "xhttp" | .cforigin.edge_h3 = true | .ports.argo = 12345'
        prompt() { IFS= read -r "$2"; }
        before=$_G_STATE
        if install_plan_ff_update_mode <<< '3'; then exit 1; fi
        [[ "$_G_STATE" == "$before" ]] || exit 2
        if install_plan_cforigin_update_protocol <<< '3'; then exit 3; fi
        [[ "$_G_STATE" == "$before" ]] || exit 4
        install_plan_cforigin_update_protocol <<< '2' || exit 5
        [[ $(st_get '.cforigin.protocol') == xhttp && $(st_get '.cforigin.edge_h3') == true ]] || exit 6
        install_plan_cforigin_update_protocol <<< '1' || exit 10
        [[ $(st_get '.cforigin.protocol') == ws && $(st_get '.cforigin.edge_h3') == false ]] || exit 11
        install_plan_ff_update_mode <<< '2' || exit 12
        [[ $(st_get '.ff.protocol') == xhttp ]] || exit 13
        install_plan_ff_update_mode <<< '1' || exit 14
        [[ $(st_get '.ff.protocol') == ws ]] || exit 15
        _workpage_edit ff 3 <<< 'new-path' || exit 16
        [[ $(st_get '.ff.path') == /new-path ]] || exit 17
        port_mgr_in_use() { return 1; }
        port_mgr_random_proto() { printf '%s' 23456; }
        install_plan_argo_update_port <<< '' || exit 7
        [[ $(port_of argo) == 12345 ]] || exit 8
        _commit_port_change() { [[ $1 == cforigin && $2 == 23456 ]]; }
        cforigin_print_cloudflare_hint() { :; }
        module_cforigin_update_port <<< '' || exit 9
    """)


def test_draft_listen_and_ports_share_input_results():
    run_bash(r"""
        source ./xray_2go.sh
        st_init
        prompt() { IFS= read -r "$2"; }
        for module in vltcp socks http cforigin vlquic ss2022; do
            before=$_G_STATE
            if "install_plan_${module}_update_listen" <<< 'invalid address'; then exit 1; fi
            "install_plan_${module}_update_listen" <<< '' || exit 2
            [[ $_G_STATE == "$before" ]] || exit 3
            "install_plan_${module}_update_listen" <<< '127.0.0.1' || exit 4
            [[ $(st_get '.[$id].listen' --arg id "$module") == 127.0.0.1 ]] || exit 5
        done
        port_mgr_in_use() { [[ $1 == 23456 ]]; }
        port_mgr_in_use_udp() { [[ $1 == 23457 ]]; }
        before=$_G_STATE
        if install_plan_ff_update_port <<< 'invalid'; then exit 6; fi
        [[ $_G_STATE == "$before" ]] || exit 7
        install_plan_ff_update_port <<< '23456' || exit 8
        install_plan_vlquic_update_port <<< '23457' || exit 9
        [[ $(port_of ff) == 23456 && $(port_of vlquic) == 23457 ]] || exit 10
        for port in 23456 23457; do
            output=$(install_plan_ss2022_update_port <<< "$port" 2>&1) || exit 11
            [[ $output == *"TCP/UDP/$port 已被占用"* ]] || exit 12
        done
    """)


def test_argo_cleanup_and_host_restoration_report_failure():
    run_bash(r"""
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled = true'
        svc_exec_mut() { return 1; }
        svc_exec() { [[ $1 == status ]]; }
        svc_is_enabled() { return 0; }
        _module_disable_commit() { return 0; }
        if module_argo_disable_inner; then exit 1; fi
        if module_argo_uninstall_inner; then exit 2; fi
        [[ $(st_get '.argo.enabled') == true ]] || exit 3
        mkdir -p "$WORK_DIR" "$(dirname "$_SYSCTL_FILE")"
        printf 'fixture\n' > "$_HOSTS_BAK"
        mkdir -p "$(dirname "$_HOSTS_FILE")"
        printf '::1 localhost # xray2go-managed\n' > "$_HOSTS_FILE"
        cp() { return 1; }
        if lifecycle_rollback_hosts; then exit 4; fi
        grep -Fqx '::1 localhost # xray2go-managed' "$_HOSTS_FILE" || exit 6
        printf '# xray2go managed - do not edit manually\nnet.ipv4.ping_group_range = 0 0' > "$_SYSCTL_FILE"
        rm() { return 1; }
        if lifecycle_rollback_sysctl; then exit 5; fi
    """)


def test_argo_unchanged_credentials_skip_apply_and_health_probe():
    run_bash(r"""
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init
        st_set '.argo.enabled = true | .argo.protocol = "ws" |
                .argo.auth_protocol = "trojan" | .argo.trojan_password = "fixture_password"'
        prompt_secret() { IFS= read -r "$2"; }
        argo_apply_fixed_tunnel_from_state() { exit 1; }
        argo_check_health() { exit 2; }
        for action in auth trojan_password; do
            module_argo_update_action "$action" <<< '' || exit 3
        done
    """)


def test_xhttp_profile_writers_share_reserved_fields():
    run_bash(r"""
        source ./xray_2go.sh
        st_init
        for module in argo reality ff vlquic cforigin; do
            before=$_G_STATE
            for profile in '{"server":{"path":"/elsewhere"}}' '{"client":{"mode":"auto"}}' '{"client":{"xhttpModeH3":true}}'; do
                if "_${module}_xhttp_set_profile" 0 "$profile"; then exit 1; fi
                [[ "$_G_STATE" == "$before" ]] || exit 2
            done
            "_${module}_xhttp_set_profile" 0 '{"server":{"xPaddingBytes":"128-768"}}' || exit 3
        done
    """)


def test_port_prompt_distinguishes_eof_from_blank():
    out = run_bash(r'''
        source ./xray_2go.sh
        port_mgr_random_proto() { printf 'RANDOM_CALLED\n' >&2; printf 29991; }
        port_mgr_in_use() { return 1; }
        prompt() { return 1; }
        if _menu_select_port tcp selected; then exit 1; fi
        [[ ! -v selected ]] || exit 1
        prompt() { printf -v "$2" '%s' ''; }
        _menu_select_port tcp selected || exit 1
        [[ $selected == 29991 ]] || exit 1
        printf 'BLANK_SELECTED_RANDOM\n'
    ''', timeout=30)
    assert out.count('RANDOM_CALLED') == 1 and 'BLANK_SELECTED_RANDOM' in out, out


def test_workbench_feedback_stays_visible_without_extra_pause():
    out = run_bash(r'''
        source ./xray_2go.sh
        svc_enabled_state() { printf disabled; }
        st_init
        st_set '.cforigin.enabled=false | .cforigin.protocol="ws"'
        st_persist
        _manage_module_entry_check() { return 0; }
        _unified_runtime_status_for() { return 0; }
        clear() { :; }
        prompt() { IFS= read -r "$2"; }
        _pause() { printf 'ACTION_PAUSE\n'; }
        module_cforigin_uninstall() { printf 'UNINSTALL_RAN\n'; }
        unified_menu_cforigin runtime <<< $'2\n2\n\n99\nu\n\n0'
        jq -e '.cforigin.enabled == false and .cforigin.protocol == "xhttp"' "${STATE_FILE}" >/dev/null || exit 1
        printf 'CHECK_STATUS\n'
        module_dispatch cforigin update_protocol <<< '2' || exit 1
        printf 'UPDATE_RETURNED_SUCCESS\n'
    ''', timeout=30)
    menu_out, _, action_out = out.partition('CHECK_STATUS')
    assert 'ACTION_PAUSE' not in menu_out and '入站配置已保存' in menu_out, menu_out
    assert '请输入本页编号或操作键' in menu_out and 'UNINSTALL_RAN' not in menu_out, menu_out
    assert 'UPDATE_RETURNED_SUCCESS' in action_out and 'ACTION_PAUSE' not in action_out, action_out


def test_menu_back_redraws_parent_without_pause():
    out = run_bash(r'''
source ./xray_2go.sh
st_init >/dev/null
plugin_refresh_runtime
st_set '.argo.protocol="xhttp"'
clear() { :; }
svc_exec() { return 0; }
_manage_module_entry_check() { :; }
_pause() { printf 'UNEXPECTED_PAUSE\n'; }
prompt() { printf 'page=%s\n' "$1"; IFS= read -r "$2"; }
(menu <<< $'2\n1\n'"$(_workpage_rows argo runtime "" | jq -r '.[]|select(.[4]=="x")|.[1]')"$'\n0\n0\n0\n0')
(install_plan_menu <<< $'1\n0\n0')
unified_menu_argo runtime </dev/null
    ''')
    pages = re.findall(r'^page=(.*)$', out, re.MULTILINE)
    expected = ['输入编号', '选择入站', '选择工作台操作', '选择高级设置', '选择工作台操作',
                '选择入站', '输入编号', '(0-13)', '选择工作台操作', '(0-13)', '选择工作台操作']
    assert_true(len(pages) == len(expected) and all(hint in page for hint, page in zip(expected, pages, strict=True)), pages)
    assert_true('UNEXPECTED_PAUSE' not in out, out)


def test_console_redraws_after_deployment_exit_and_pauses_once_for_results():
    out = run_bash(r'''
        source ./xray_2go.sh
        st_init >/dev/null
        state=uninstalled
        _menu_collect_status() { _MENU_STATE="$state"; }
        _menu_render() { echo console; }
        install_wizard_render() { echo wizard; }
        install_plan_render_summary() { echo advanced; }
        _quick_deploy() { echo deployed; state=stopped; }
        module_xray_upgrade() { echo upgraded; }
        module_config_update_shortcut() { echo update_failed; return 1; }
        prompt() { IFS= read -r "$2"; }
        _pause() { echo feedback; }
        menu <<< $'5\n0\n1\n3\n3\n2\n0\n0'
    ''')
    events = re.findall(r'^(console|wizard|advanced|deployed|upgraded|update_failed|feedback)$', out, re.MULTILINE)
    assert_true(events == ['wizard', 'advanced', 'wizard', 'deployed', 'feedback', 'console',
                           'upgraded', 'feedback', 'update_failed', 'feedback', 'console'], events)


def test_main_menu_status_and_key_dispatch():
    out = run_bash(r'''
source ./xray_2go.sh
st_init >/dev/null
is_systemd() { return 0; }
is_openrc() { return 1; }
systemctl() {
    case "$*" in
        'show --property=ActiveState --value xray2go.service') echo inactive ;;
        'cat xray2go') [[ $unit_present == true ]] ;;
        'show --property=LoadState --value xray2go.service')
            [[ -n ${load_state:-} ]] && printf '%s\n' "$load_state" ;;
        *) return 99 ;;
    esac
}
unit_present=false
clear() { :; }
_pause() { :; }
prompt() { IFS= read -r "$2"; }
svc_exec() { return "$status"; }
status=4
unit_present=true
_menu_collect_status
[[ "$_MENU_STATE" == stopped ]] || exit 90
unit_present=false
is_systemd() { return 1; }
is_openrc() { return 0; }
status=1
_menu_collect_status
[[ "$_MENU_STATE" == uninstalled ]] || exit 91
mkdir -p "$_SVC_OPENRC_DIR"
touch "$_SVC_OPENRC_DIR/$_SVC_XRAY"
_menu_collect_status
[[ "$_MENU_STATE" == unknown ]] || exit 92
is_systemd() { return 0; }
is_openrc() { return 1; }
status=4
printf '%s\n' FIRST
menu <<< 0
status=0
check_argo() { printf running; }
st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.domain="argo.example.com" |
    .http.enabled=true | .http.listen="2001:db8::42" | .ports.http=61107'
printf '%s\n' INSTALLED
menu <<< 0
printf '%s\n' UNKNOWN
status=1
menu <<< 0
printf '%s\n' AMBIGUOUS
status=3
load_state=masked menu <<< 0
load_state=merged menu <<< 0
printf '%s\n' ROUTES
_menu_render() { :; }
_menu_nodes() { echo nodes; }
module_dispatch() { printf 'route=%s\n' "$*"; }
menu <<< $'1\n2\n1\n0\n3\n1\n\n2\n3\n4\n5\n12\n0'
    ''', timeout=70)
    plain = re.sub(r'\x1b\[[0-9;]*m', '', out)
    first, installed = plain.split('FIRST\n', 1)[1].split('INSTALLED\n', 1)
    installed, unknown = installed.split('UNKNOWN\n', 1)
    unknown, ambiguous = unknown.split('AMBIGUOUS\n', 1)
    ambiguous, routes = ambiguous.split('ROUTES\n', 1)
    assert ambiguous.count('Xray-2go 控制台') == 2 and ambiguous.count('已安装 · 未运行') == 2, ambiguous
    assert_true('1. 快速部署 Reality' in first and '5. 自定义部署' in first, first)
    assert_true('Xray-2go 控制台' in installed and '运行中' in installed, installed)
    for detail in ['argo.example.com', '2001:db8::42', '61107']:
        assert_true(detail in installed, installed)
    for label in ['1. 查看节点', '2. 管理入站', '3. 维护']:
        assert_true(label in installed and label in unknown, installed + unknown)
    assert_true('状态未知' in unknown and '快速部署' not in unknown, unknown)
    assert_true('nodes' in routes and '无效选项' in routes and '已取消' in routes, routes)
    expected = ['argo', 'config update_shortcut', 'xray upgrade', 'config update_uuid', 'xray uninstall']
    assert_true(re.findall(r'^route=(.*)$', routes, re.MULTILINE) == expected, routes)


def test_console_argo_exports_keep_split_diagnostics_and_connection_parameters():
    result = run_bash_result(r'''
        source ./xray_2go.sh
        st_init
        _MENU_STATE=stopped
        _PLUGIN_REGISTRY=(argo)
        source <(_plugin_write_argo)
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.auth_protocol="vless" |
            .argo.domain="edge.fixture.invalid" | .argo.xhttp.split={port:28443} |
            .cfip="203.0.113.8" | .cfport=443 | .reality.enabled=true |
            .reality.sni="edge.fixture.invalid" | .reality.sid="0123456789abcdef" | .reality.pbk=""'
        prompt() { IFS= read -r "$2"; }
        _pause() { :; }
        printf 'MISSING\n'
        _menu_nodes <<< $'1\n0'
        st_set '.reality.pbk="fixture-public"'
        mkdir -p "$WORK_DIR"
        platform_get_realip() {
            local count=0
            if [ -f "$WORK_DIR/lookups" ]; then count=$(<"$WORK_DIR/lookups"); fi
            count=$((count + 1))
            printf '%s' "$count" > "$WORK_DIR/lookups"
            printf '192.0.2.%s' "$count"
        }
        printf 'FORMATS\n'
        _menu_nodes <<< $'n\n2\n1\n2\n0\n0'
        printf '\nLOOKUPS=%s\n' "$(<"$WORK_DIR/lookups")"
    ''')
    missing, formats = result.stdout.split('FORMATS\n', 1)
    assert '#Argo-XHTTP' in missing
    assert '分离节点' in missing and 'Reality 公钥' in missing
    assert '@192.0.2.1:28443?' in formats
    assert '"address": "192.0.2.1"' in formats
    assert '"server": "192.0.2.1"' in formats
    assert 'LOOKUPS=1\n' in formats


def test_console_exports_stopped_nodes_with_short_paths():
    out = run_bash(r'''
source ./xray_2go.sh
st_init >/dev/null
_MENU_STATE=stopped
_PLUGIN_REGISTRY=(argo vltcp)
source <(_plugin_write_argo)
st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.auth_protocol="vless" |
    .argo.domain="edge.fixture.invalid" | .argo.xhttp.split={port:28443} |
    .cfip="203.0.113.8" | .cfport=443 | .reality.enabled=true |
    .reality.sni="edge.fixture.invalid" | .reality.sid="0123456789abcdef" |
    .reality.pbk="fixture-public" | .vltcp.enabled=true'
platform_get_realip() { printf '203.0.113.9'; }
_plg_vltcp_enabled() { return 0; }
_plg_vltcp_link() { printf '%s\n' 'vless://demo@direct.example.com:443#Direct'; }
_pause() { echo feedback; }
prompt() { printf 'page=%s\n' "$1"; IFS= read -r "$2"; }
printf '%s\n' MULTIPLE
_menu_nodes <<< $'y\n3\n1\n2\n0\n0'
printf '%s\n' SINGLE
_PLUGIN_REGISTRY=(vltcp)
_menu_nodes </dev/null
    ''')
    multiple, single = out.split('SINGLE\n', 1)
    assert_true('当前服务未运行' in multiple and '当前服务未运行' in single, out)
    assert_true('Argo · XHTTP' in multiple, multiple)
    assert_true('"address": "203.0.113.9"' in multiple and '"proxies"' in multiple and multiple.count('feedback') == 2, multiple)
    assert_true('page=' not in single and single.count('feedback') == 1 and '#Direct' in single, single)

    out = run_bash(r'''
source ./xray_2go.sh
_MENU_STATE=unknown
_PLUGIN_REGISTRY=(fixture)
_fixture_enabled() { return 0; }
_fixture_link() { printf '%s\n' 'testproto://fixture-first' 'testproto://fixture-second'; }
plugin_call() { "_$1_$2"; }
_print_link() { printf 'export=%s\n' "$1"; }
_pause() { echo feedback; }
prompt() { IFS= read -r "$2"; }
_menu_nodes <<< $'0'
    ''')
    browse, _, exports = out.partition('export=')
    assert '状态未知' in browse and 'testproto://' not in browse
    assert 'testproto://fixture-first' in exports and 'testproto://fixture-second' in exports
    assert exports.count('feedback') == 0


def test_console_cert_retry_keeps_draft_and_confirms_before_apply():
    out = run_bash(r'''
source ./xray_2go.sh
st_init >/dev/null
st_set '.cforigin.domain="old.example.org" | .cforigin.enabled=true'
prompt() { printf 'prompt=%s\n' "$1"; IFS= read -r "$2"; }
prompt_secret() { prompt "$@"; }
_pause() { echo feedback; }
attempt=0
_transaction_run() {
    attempt=$((attempt+1))
    domain=$(jq -r '.domain' <<< "$_cert_draft")
    printf 'submit=%s:%s:%s\n' "$domain" "${_CFORIGIN_ISSUE[0]}" "$attempt"
    if [ "$attempt" -eq 1 ]; then _cert_stage='签发证书'; _cert_recovery='已恢复变更前的配置与服务状态'; return 1; fi
}
_MENU_HIDE_LINKS=1
_menu_certificates cforigin 1 <<< $'1\nbad domain\n\n\ninvalid-email\nadmin@demo.invalid\n\nfixture-token\ny\n2\ny\n0'
    ''')
    assert_true(out.count('submit=old.example.org:acme_issue_cf_token_to_state:') == 2, out)
    assert_true(out.count('prompt=回源域名') == 2 and out.count('prompt=ACME 邮箱') == 2, out)
    assert_true('Xray 可能重新加载' in out and out.count('feedback') == 1, out)
    assert_true('fixture-token' not in out and '签发证书）：已恢复变更前的配置与服务状态' in out, out)


def _console_pty(sandbox, script, exchanges, exit_code=0, command=None, env_overrides=None, return_status=False):
    import errno
    import os
    import pty
    import select
    import signal
    import time
    from contextlib import suppress

    env = sandbox.environment()
    env.pop('BASH_ENV', None)
    if env_overrides:
        env.update(env_overrides)
    assert env['X2G_TEST_ROOT'] == str(sandbox.root)
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(ROOT)
        # The child needs a controlling terminal; tests may launch a generated executable.
        if command:
            os.execvpe(command, [command], env)
        os.execvpe('bash', ['bash', '--noprofile', '--norc', '-c', script], env)
    pending = b''
    pages = []
    reaped = False
    try:
        for step, (marker, answer) in enumerate([*exchanges, (None, None)]):
            needle = marker.encode() if marker else None
            deadline = time.monotonic() + 8
            while needle is None or needle not in pending:
                remaining = deadline - time.monotonic()
                assert remaining > 0 and select.select([fd], [], [], remaining)[0], f'TTY timed out at step {step} ({marker!r})'
                try:
                    pending += os.read(fd, 4096)
                except OSError as error:
                    if error.errno != errno.EIO or needle is not None:
                        raise
                    break
            stop = len(pending) if needle is None else pending.index(needle) + len(needle)
            pages.append(pending[:stop].decode(errors='replace'))
            pending = pending[stop:]
            if isinstance(answer, bytes):
                os.write(fd, answer)
            elif answer is not None:
                os.write(fd, (answer + '\n').encode())
        _, status = os.waitpid(pid, 0)
        reaped = True
        result = os.waitstatus_to_exitcode(status)
        assert result == exit_code, pages
        return (pages, result) if return_status else pages
    finally:
        if not reaped:
            with suppress(ProcessLookupError):
                os.killpg(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        os.close(fd)


def test_runtime_script_update_pty_keeps_terminal_and_ctrl_c():
    with XraySandbox() as sandbox:
        pages = _console_pty(sandbox, _SCRIPT_UPDATE_FIXTURE + r'''
            cat > "$WORK_DIR/candidate-hooks" <<'HOOKS'
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() {
    [[ -t 0 && -t 1 ]] || return 91
    local answer
    prompt 'startup tty: ' answer && [[ $answer == ready ]]
}
st_init() { :; }
plugin_refresh_runtime() { :; }
cli_dispatch() {
    local answer
    prompt 'menu tty: ' answer && [[ $answer == menu ]] || return 92
    prompt 'press Ctrl-C: ' answer
}
HOOKS
            module_config_update_shortcut || :
            echo 'old menu resumed'
        ''', [('startup tty:', 'ready'), ('menu tty:', 'menu'), ('press Ctrl-C:', b'\x03')], exit_code=130)
        assert 'old menu resumed' not in ''.join(pages)
        assert '已中断' in pages[-1], pages
        install = sandbox.root / 'usr/local/bin'
        assert (install / 's').readlink() == Path('xray2go')
        assert (install / 'xray2go.bak').read_text() == 'current\n'
        assert 'XRAY2GO_UPDATE_HANDSHAKE=2' in (install / 'xray2go').read_text()


def test_console_pty_deployment_preview_and_pending_uninstall():
    with XraySandbox() as sandbox:
        pages = _console_pty(sandbox, r'''
source ./xray_2go.sh
st_init >/dev/null
svc_exec() { return 4; }
is_systemd() { return 0; }
check_xray_install() { return 1; }
port_mgr_in_use() { return 1; }
clear() { :; }
install_execute_current_plan() { printf 'unexpected installation\n'; return 95; }
menu
        ''', [('请选择部署方案', '1'), ('选择工作台操作: ', '0'), ('请选择部署方案', '0')])
    assert '443' in pages[1] and '确认部署' in pages[1]
    assert 'unexpected installation' not in ''.join(pages)
    assert '按回车键继续' not in ''.join(pages)
    with XraySandbox() as sandbox:
        pages = _console_pty(sandbox, r'''
source ./xray_2go.sh
mkdir -p "$WORK_DIR"
touch "${_UNINSTALL_PENDING}"
check_root() { :; }
platform_detect_init() { :; }
platform_preflight() { printf 'unexpected initialization\n'; return 98; }
_module_xray_uninstall_locked() { printf 'uninstall fixture\n'; }
main
        ''', [('选择操作 (0-1): ', '1'), ('(y/N): ', 'y')])
    assert '继续卸载' in pages[0] and 'uninstall fixture' in pages[-1]
    assert 'unexpected initialization' not in ''.join(pages)


def test_console_pty_stopped_exports_and_port_edit():
    with XraySandbox() as sandbox:
        pages = _console_pty(sandbox, r'''
source ./xray_2go.sh
st_init >/dev/null
st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.domain="argo.fixture.invalid" |
        .argo.xhttp.split={port:28443,mode:"stream-up"} | .vltcp.enabled=true |
        .reality.enabled=true | .reality.pvk="fixture-private" | .reality.pbk="fixture-public" | .reality.sid="abcd"'
plugin_refresh_runtime
platform_get_realip() { echo 192.0.2.10; }
svc_exec() { return 3; }
port_mgr_in_use() { return 1; }
_manage_module_entry_check() { :; }
_transaction_run() { printf "fixture commit\n"; }
menu
_PLUGIN_REGISTRY=(vltcp)
menu
        ''', [
            ('输入编号 (0-3): ', '1'), ('仍生成 HTTP:80 节点？', 'n'),
            ('选择节点 (0 返回): ', '2'), ('选择格式 (0-2): ', '2'),
            ('按回车键继续', ''), ('选择格式 (0-2): ', '0'), ('选择节点 (0 返回): ', '0'),
            ('输入编号 (0-3): ', '2'), ('选择入站: ', '3'), ('选择工作台操作: ', '2'),
            ('端口（回车保持', 'bad'), ('端口（回车保持', '32443'), ('选择工作台操作: ', ''), ('选择工作台操作: ', '0'),
            ('选择入站: ', '0'), ('输入编号 (0-3): ', '0'), ('输入编号 (0-3): ', '1'),
            ('按回车键继续', ''), ('输入编号 (0-3): ', '0'),
        ])
    assert '当前服务未运行' in pages[2]
    assert pages[2].index('Argo-XHTTP') < pages[2].index('Argo-XHTTP-Split')
    assert 'vless://' in pages[2] and '"proxies"' in pages[4]
    assert '32443' in pages[13] and '://' not in pages[13]
    assert '选择节点' not in pages[17] and '选择格式' not in pages[17] and 'vless://' in pages[17]
    assert ''.join(pages).count('按回车键继续') == 2


def test_console_pty_cert_from_workbench_retries_after_rollback():
    with XraySandbox() as sandbox:
        pages = _console_pty(sandbox, r'''
source ./xray_2go.sh
st_init >/dev/null
st_set '.argo.enabled=false | .cforigin.enabled=true | .cforigin.domain="origin.fixture.invalid"'
svc_exec() { return 0; }
_manage_module_entry_check() { :; }
_transaction_begin() { "$@"; }
_transaction_rollback() { _G_STATE="$before"; }
_transaction_end() { :; }
before=$_G_STATE
attempt=0
acme_issue_cf_token_to_state() {
    attempt=$((attempt+1))
    if [ "$attempt" -eq 1 ]; then log_error '签发服务暂时失败'; return 1; fi
    printf 'fixture issuance succeeded\n'
}
_cforigin_check_ready() { :; }
config_apply() { :; }
menu
        ''', [
            ('输入编号 (0-3): ', '2'), ('选择入站: ', '1'), ('选择工作台操作: ', '9'),
            ('选择证书操作: ', '1'), ('回源域名', ''), ('选择证书来源', ''),
            ('ACME 邮箱', 'bad'), ('ACME 邮箱', 'user@fixture.invalid'),
            ('需重新输入，0 返回）: ', 'fixture-token'), ('确认提交证书配置？', 'y'),
            ('按回车键继续', ''), ('选择证书操作: ', '2'), ('确认提交证书配置？', 'y'),
            ('选择证书操作: ', '0'), ('选择工作台操作: ', '0'),
            ('选择入站: ', '0'), ('输入编号 (0-3): ', '0'),
        ])
    assert 'Cloudflare API Token' in pages[5] and 'Xray 可能重新加载' in pages[9]
    assert '签发证书）：已恢复变更前的配置与服务状态' in pages[10]
    assert 'fixture issuance succeeded' in pages[13] and '证书配置已更新' in pages[13]
    assert 'fixture-token' not in ''.join(pages), 'the terminal echoed the secret input'
    assert ''.join(pages).count('按回车键继续') == 1


def _function_body(name):
    start = TEXT.index(f"\n{name}()") + 1
    end = TEXT.index("\n}\n", start)
    return TEXT[start:end]


def test_ss2022_updates_use_transactional_state_commit():
    method_body = _function_body("module_ss2022_update_method")
    keys_body = _function_body("module_ss2022_regenerate_keys")
    listen_body = _function_body("module_update_listen_action")
    select_body = _function_body("_ss2022_select_method")
    credentials_body = _function_body("_module_ss2022_apply_credentials")
    assert_true("_ss2022_select_method runtime" in method_body, "SS2022 method updates must select the runtime path")
    assert_true("_module_ss2022_apply_credentials" in select_body, "SS2022 runtime method selection must use the shared credential update")
    assert_true("_module_ss2022_apply_credentials" in keys_body, "SS2022 key rotation must use the shared runtime credential update")
    assert_true("_module_update_state_transaction" in credentials_body, "SS2022 credential updates must use the transactional state helper")
    assert_true("_module_update_listen_transaction" in listen_body, "listen updates must use the transactional state helper")
    for body in (method_body, keys_body, listen_body):
        assert_true("_module_persist_after_optional_apply" not in body, "SS2022 updates must not use the non-transactional persistence helper")


def test_ss2022_port_updates_cover_tcp_and_udp():
    assert_true("port_mgr_in_use_both" in TEXT, "dual-protocol port occupancy helper is missing")
    assert_true("port_mgr_random_proto" in TEXT, "random port selection helper is missing")
    assert_true("module_update_port_action ss2022 both" in TEXT, "SS2022 port updates must check TCP and UDP")

    out = run_bash("""
source ./xray_2go.sh
port_mgr_in_use() { [ "$1" = "10001" ]; }
port_mgr_in_use_udp() { [ "$1" = "10002" ]; }
if port_mgr_in_use_both 10001; then printf 'tcp=busy\\n'; else printf 'tcp=free\\n'; fi
if port_mgr_in_use_both 10002; then printf 'udp=busy\\n'; else printf 'udp=free\\n'; fi
if port_mgr_in_use_both 10003; then printf 'free=busy\\n'; else printf 'free=free\\n'; fi
_shuf_state=$(mktemp)
printf '0' > "$_shuf_state"
shuf() {
    _n=$(cat "$_shuf_state")
    _n=$(( _n + 1 ))
    printf '%s' "$_n" > "$_shuf_state"
    case "$_n" in
        1) printf '10001' ;;
        2) printf '10002' ;;
        *) printf '10003' ;;
    esac
}
port_mgr_in_use() { [ "$1" = "10001" ]; }
port_mgr_in_use_udp() { [ "$1" = "10002" ]; }
printf 'random=%s\\n' "$(port_mgr_random_proto both)"
rm -f "$_shuf_state"
""")
    assert_true("tcp=busy" in out and "udp=busy" in out and "free=free" in out and "random=10003" in out, f"dual-protocol occupancy/random check is wrong: {out}")


def test_ss2022_key_generation_rejects_empty_output():
    out = run_bash("""
source ./xray_2go.sh
tmp=$(mktemp -d)
cat > "$tmp/openssl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod 755 "$tmp/openssl"
if PATH="$tmp:/usr/bin:/bin" crypto_gen_ss2022_key 2022-blake3-aes-256-gcm >/dev/null 2>&1; then
    printf 'empty=accepted\\n'
else
    printf 'empty=rejected\\n'
fi
rm -rf "$tmp"
""")
    assert_true("empty=rejected" in out, f"SS2022 key generation accepted empty openssl output: {out}")


def test_common_module_actions_are_owned_by_registry_metadata():
    registry_body = TEXT[TEXT.index("_MODULE_IDS="):TEXT.index("module_summary()")]
    dispatch_body = _function_body("module_dispatch")
    assert_true('_MODULE_IDS="argo ff reality vltcp vlquic cforigin socks http ss2022"' in registry_body, "module IDs must have one canonical registry assignment")
    for name in ["_MODULE_LABELS", "_MODULE_MENU_FN", "_MODULE_ENABLE_FN", "_MODULE_DISABLE_FN", "_MODULE_UNINSTALL_FN", "_MODULE_UPDATE_PORT_FN", "_MODULE_UPDATE_LISTEN_FN"]:
        assert_true(name in registry_body, f"module registry metadata is missing: {name}")
    expected = {
        "argo": ["unified_menu_argo", "module_argo_enable", "module_argo_disable", "module_argo_uninstall", "module_argo_update_port"],
        "ff": ["unified_menu_freeflow", "module_ff_enable", "module_ff_disable", "module_ff_uninstall", "module_ff_update_port"],
        "reality": ["unified_menu_reality", "module_reality_enable", "module_reality_disable", "module_reality_uninstall", "module_reality_update_port"],
        "vltcp": ["unified_menu_vltcp", "module_vltcp_enable", "module_vltcp_disable", "module_vltcp_uninstall", "module_vltcp_update_port", "module_vltcp_update_listen"],
        "vlquic": ["unified_menu_vlquic", "module_vlquic_enable", "module_vlquic_disable", "module_vlquic_uninstall", "module_vlquic_update_port", "module_vlquic_update_listen"],
        "cforigin": ["unified_menu_cforigin", "module_cforigin_enable", "module_cforigin_disable", "module_cforigin_uninstall", "module_cforigin_update_port", "module_cforigin_update_listen"],
        "socks": ["unified_menu_socks", "module_socks_enable", "module_socks_disable", "module_socks_uninstall", "module_socks_update_port", "module_socks_update_listen"],
        "http": ["unified_menu_http", "module_http_enable", "module_http_disable", "module_http_uninstall", "module_http_update_port", "module_http_update_listen"],
        "ss2022": ["unified_menu_ss2022", "module_ss2022_enable", "module_ss2022_disable", "module_ss2022_uninstall", "module_ss2022_update_port", "module_ss2022_update_listen"],
    }
    out = run_bash(r"""
        source ./xray_2go.sh
        for id in "${_BUILTIN_PLUGINS[@]}"; do
            for fn in "${_MODULE_MENU_FN[$id]}" "${_MODULE_ENABLE_FN[$id]}" "${_MODULE_DISABLE_FN[$id]}" \
                "${_MODULE_UNINSTALL_FN[$id]}" "${_MODULE_UPDATE_PORT_FN[$id]}" "${_MODULE_UPDATE_LISTEN_FN[$id]:-}"; do
                [[ -n $fn ]] || continue
                declare -F "$fn" >/dev/null || exit 1
                echo "$id $fn"
            done
        done
    """)
    assert out.splitlines() == [f"{key} {fn}" for key, handlers in expected.items() for fn in handlers]
    assert_true("module_registry_dispatch_common" in dispatch_body, "common module actions must use registry dispatch")
    for token in ["argo:menu)", "argo:restart)", "argo:show)", "argo:enable)", "argo:disable)", "argo:uninstall)", "argo:update_port)", "socks:menu)", "http:enable)"]:
        assert_true(token not in dispatch_body, f"common action remains hardcoded in module_dispatch: {token}")

def test_init_detection_rejects_unusable_managers_before_startup_writes():
    run_bash(r'''
        source ./xray_2go.sh
        check_root() { :; }
        cat() {
            if [[ $1 == /proc/1/comm ]]; then printf '%s\n' "$pid1";
            else command cat "$@"; fi
        }
        command() {
            if [[ $1 == -v ]]; then
                case $2 in
                    systemctl) [[ $tools == systemd ]]; return ;;
                    rc-service) [[ $tools == openrc || $tools == service-only ]]; return ;;
                    rc-update) [[ $tools == openrc || $tools == partial ]]; return ;;
                esac
            fi
            builtin command "$@"
        }
        platform_preflight() { touch "$WORK_DIR/unexpected-preflight"; return 23; }
        _module_xray_uninstall_locked() { touch "$WORK_DIR/unexpected-uninstall"; return 24; }
        prompt() { if [[ $1 == '选择操作'* ]]; then printf -v "$2" 1; else printf -v "$2" y; fi; }
        mkdir -p "$WORK_DIR" "$_X2G_ROOT/run/openrc"
        for spec in 'runit partial yes' 'runit openrc yes' 'systemd partial yes' \
                    'init partial yes' 'init service-only yes' 'init openrc no' \
                    'openrc-init partial yes' 'openrc-init service-only yes' 'unknown openrc yes'; do
            read -r pid1 tools marker <<< "$spec"
            if [[ $marker == yes ]]; then printf 'default\n' > "$_X2G_ROOT/run/openrc/softlevel";
            else : > "$_X2G_ROOT/run/openrc/softlevel"; fi
            for pending in no yes; do
                if [[ $pending == yes ]]; then printf keep-pending > "$_UNINSTALL_PENDING";
                else rm -f "$_UNINSTALL_PENDING"; fi
                for lock in no yes; do
                    if [[ $lock == yes ]]; then printf keep-lock > "$_LOCK_FILE";
                    else rm -f "$_LOCK_FILE"; fi
                    before_lock=$(stat -c '%s:%y:%z' "$_LOCK_FILE" 2>/dev/null || true)
                    before_pending=$(stat -c '%s:%y:%z' "$_UNINSTALL_PENDING" 2>/dev/null || true)
                    rc=0; ( main ) >/dev/null 2>&1 || rc=$?
                    [[ $rc != 0 && ! -e $WORK_DIR/unexpected-preflight &&
                       ! -e $WORK_DIR/unexpected-uninstall ]] || exit 41
                    [[ $(stat -c '%s:%y:%z' "$_LOCK_FILE" 2>/dev/null || true) == "$before_lock" &&
                       $(stat -c '%s:%y:%z' "$_UNINSTALL_PENDING" 2>/dev/null || true) == "$before_pending" ]] || exit 42
                    [[ $lock == no || $(<"$_LOCK_FILE") == keep-lock ]] || exit 43
                    [[ $pending == no || $(<"$_UNINSTALL_PENDING") == keep-pending ]] || exit 44
                done
            done
        done
        for spec in 'systemd systemd' 'init openrc' 'openrc-init openrc'; do
            read -r pid1 tools <<< "$spec"
            printf 'default\n' > "$_X2G_ROOT/run/openrc/softlevel"
            _G_INIT_SYS=''
            platform_detect_init >/dev/null 2>&1 || exit 45
            if [[ $tools == systemd ]]; then [[ $_G_INIT_SYS == systemd ]] || exit 46;
            else [[ $_G_INIT_SYS == openrc ]] || exit 47; fi
        done
    ''')


def test_init_failure_return_blocks_all_startup_entries():
    run_bash(r'''
        source ./xray_2go.sh
        check_root() { :; }
        platform_detect_init() { return 7; }
        _transaction_lock_acquire() { touch "$WORK_DIR/unexpected-lock"; return 1; }
        with_lock() { touch "$WORK_DIR/unexpected-lock"; return 1; }
        mkdir -p "$WORK_DIR"
        prompt() { printf -v "$2" y; }
        if main >/dev/null 2>&1; then exit 41; fi
        if module_xray_uninstall >/dev/null 2>&1; then exit 42; fi
        : > "$_UNINSTALL_PENDING"
        prompt() { printf -v "$2" 1; }
        if main >/dev/null 2>&1; then exit 43; fi
        [[ ! -e $WORK_DIR/unexpected-lock ]] || exit 44
        check_root() { exit 45; }
        main --help >/dev/null 2>&1 || exit 46
    ''')


def test_service_health_requires_consecutive_active_samples():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        is_systemd() { return 0; }
        sleeps=0 probes=0
        sleep() { [[ $1 == 1 ]]; sleeps=$((sleeps+1)); }
        svc_exec() {
            [[ $1 == status && $2 == "$_SVC_TUNNEL" ]]
            probes=$((probes+1))
            [[ ${samples[probes-1]} == active ]]
        }
        systemctl() { printf 'RAW_TUNNEL_DIAGNOSTICS\n'; }
        journalctl() { printf 'RAW_TUNNEL_DIAGNOSTICS\n'; }
        samples=(active failed failed)
        if svc_verify_health "$_SVC_TUNNEL" 3; then exit 41; fi
        [[ $probes == 3 && $sleeps == 3 ]]
        samples=(failed active failed active active)
        sleeps=0 probes=0
        svc_verify_health "$_SVC_TUNNEL" 5
        [[ $probes == 5 && $sleeps == 5 ]]
        samples=(active active)
        sleeps=0 probes=0
        if svc_verify_health "$_SVC_TUNNEL" 1; then exit 42; fi
        [[ $probes == 1 && $sleeps == 1 ]]
        sleeps=0 probes=0
        if svc_verify_health "$_SVC_TUNNEL" 0; then exit 43; fi
        [[ $probes == 0 && $sleeps == 0 ]]
        svc_exec_mut() { [[ $1 == enable || $1 == start ]]; }
        svc_enable_start_verify "$_SVC_TUNNEL" 0 required
        [[ $probes == 0 && $sleeps == 0 ]]
    ''')
    assert 'RAW_TUNNEL_DIAGNOSTICS' not in out, out


_SYSTEMD_SCOPE_FIXTURE = r'''
    source ./xray_2go.sh
    set -e
    _G_INIT_SYS=systemd
    st_init
    st_persist
    _fw_scope_begin() { :; }
    _fw_restore_managed_snapshot() { :; }
    systemctl() {
        case "$1" in
            is-enabled|enable|disable) command systemctl --root="$X2G_TEST_ROOT" "$@" ;;
            is-active) return 3 ;;
            daemon-reload) return 0 ;;
            show)
                if [[ $2 == --property=LoadState && $3 == --value ]]; then
                    if [[ -f $_SVC_SYSTEMD_DIR/$4 ]]; then echo loaded; else echo not-found; fi; return
                fi
                if [[ $2 == --property=ActiveState && $3 == --value ]]; then echo inactive; return; fi
                [[ $2 == -p && $3 == LoadState && $4 == --value ]] || return 89
                [[ ! -e $_SVC_SYSTEMD_DIR/$5.service ]] || return 89
                printf 'not-found\n' ;;
            *) return 89 ;;
        esac
    }
    mkdir -p "$_SVC_SYSTEMD_DIR"
    printf '%s\n' '[Unit]' 'Description=Sandbox boot target' > "$_SVC_SYSTEMD_DIR/multi-user.target"
    svc_apply_xray
    svc_apply_tunnel
    p_wants="$_SVC_SYSTEMD_DIR/multi-user.target.wants"
    r_wants="$X2G_TEST_ROOT/run/systemd/system/multi-user.target.wants"
    p="$p_wants/$name.service"
    r="$r_wants/$name.service"
    target="/etc/systemd/system/$name.service"
    unit="$_SVC_SYSTEMD_DIR/$name.service"
    mkdir -p "$p_wants" "$r_wants"
    assert_scopes() {
        local bits=00
        [[ ! -L $p ]] || bits=10
        [[ ! -L $r ]] || bits=${bits:0:1}1
        if [[ $bits != "$1" ]]; then printf 'expected %s got %s\n' "$1" "$bits"; return 1; fi
    }
'''


def test_uninstall_systemd_clears_both_scopes_and_preserves_foreign_links():
    for name in ('xray2go', 'tunnel2go'):
        run_bash(f'name={name}\n' + _SYSTEMD_SCOPE_FIXTURE + r'''
            for bits in 01 11; do
                ln -s "$target" "$r"
                [[ $bits == 01 ]] || ln -s "$target" "$p"
                _svc_stop_and_disable "$name"
                assert_scopes 00
            done
            ln -s /somewhere/else.service "$r"
            ! _svc_stop_and_disable "$name" || exit 1
            [[ $(readlink "$r") == /somewhere/else.service ]]
        ''')


def test_transaction_restores_systemd_enablement_scopes_with_real_systemctl():
    for service in ('xray2go', 'tunnel2go'):
        for before, after in (('10', '11'), ('11', '10'), ('01', '00'), ('01', '11'), ('11', '11')):
            result = run_bash_result(f'name={service} before={before} after={after}\n' + _SYSTEMD_SCOPE_FIXTURE + r'''
                # Relative links in both scopes, including a relative cross-tree runtime target.
                if [[ ${before:0:1} == 1 ]]; then ln -s "../$name.service" "$p"; fi
                if [[ ${before:1:1} == 1 ]]; then ln -s "../../../..$target" "$r"; fi
                assert_scopes "$before"
                rollback=0
                observe_link_mutation() {
                    [[ $rollback == 1 && ( $1 == "$p" || $1 == "$r" ) ]] || return 0
                    ! flock -n "$_SVC_LOCK_FILE" true || return 81
                    printf '%s\n' "$1" >> "$WORK_DIR/link-mutations"
                }
                ln() { observe_link_mutation "${@: -1}" && command ln "$@"; }
                rm() { observe_link_mutation "${@: -1}" && command rm "$@"; }
                : > "$WORK_DIR/link-mutations"
                change() {
                    if [[ ${before:0:1} != "${after:0:1}" ]]; then
                        local act=disable
                        [[ ${after:0:1} == 0 ]] || act=enable
                        svc_exec_mut "$act" "$name" || return 85
                    fi
                    if [[ ${before:1:1} != "${after:1:1}" ]]; then
                        local act=disable-runtime
                        [[ ${after:1:1} == 0 ]] || act=enable-runtime
                        svc_exec_mut "$act" "$name" || return 85
                    fi
                    assert_scopes "$after" || return 86
                    printf 'CHANGE_REACHED\n'
                    rollback=1
                    return 37
                }
                rc=0; _transaction_run 'two-scope enablement rollback' change || rc=$?
                assert_scopes "$before"
                [[ $rc == 37 && -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]]
                expected=''
                if [[ ${before:0:1} != "${after:0:1}" ]]; then expected=$p; fi
                if [[ ${before:1:1} != "${after:1:1}" ]]; then expected=$r; fi
                [[ $(grep -Fx -e "$p" -e "$r" "$WORK_DIR/link-mutations" || :) == "$expected" ]]
                if [[ ${before:0:1}${after:0:1} == 11 ]]; then [[ $(readlink "$p") == "../$name.service" ]]; fi
                if [[ ${before:1:1}${after:1:1} == 11 ]]; then [[ $(readlink "$r") == "../../../..$target" ]]; fi
            ''')
            assert result.returncode == 0 and 'CHANGE_REACHED' in result.stdout, (service, before, after, result.stdout)


def test_transaction_rejects_foreign_systemd_link_evidence():
    for service, issue in (('xray2go', 'wrong'), ('tunnel2go', 'foreign-dangling'), ('xray2go', 'regular'),
                           ('tunnel2go', 'other-target'), ('xray2go', 'own-dangling'), ('xray2go', 'other-dangling')):
        result = run_bash_result(f'name={service} issue={issue}\n' + _SYSTEMD_SCOPE_FIXTURE + r'''
            case "$issue" in
                wrong) printf 'foreign\n' > "$X2G_TEST_ROOT/foreign.service"; ln -s /foreign.service "$p" ;;
                foreign-dangling) rm "$unit"; ln -s /foreign.service "$r" ;;
                regular) printf 'not a link\n' > "$r" ;;
                other-target|other-dangling)
                    # An extra dependency can be hidden by enabled or by not-found.
                    mkdir "$_SVC_SYSTEMD_DIR/other.target.wants"
                    other="$_SVC_SYSTEMD_DIR/other.target.wants/$name.service"
                    ln -s "$target" "$other"
                    if [[ $issue == other-target ]]; then ln -s "$target" "$p"; else rm "$unit"; fi ;;
                own-dangling) rm "$unit"; ln -s "$target" "$p" ;;
            esac
            before=$(find "$X2G_TEST_ROOT/etc/systemd" "$X2G_TEST_ROOT/run/systemd" -printf '%p %y %l\n')
            callback() { : > "$WORK_DIR/called"; }
            if _transaction_run 'reject foreign evidence' callback; then exit 91; fi
            [[ ! -e $WORK_DIR/called && -z $_TXN_LOCK_FD && -z $_TXN_DIR ]]
            [[ $(find "$X2G_TEST_ROOT/etc/systemd" "$X2G_TEST_ROOT/run/systemd" -printf '%p %y %l\n') == "$before" ]]
        ''')
        assert result.returncode == 0, (service, issue, result.stdout)


def test_transaction_restores_systemd_enablement_of_originally_absent_unit():
    for service in ('xray2go', 'tunnel2go'):
        result = run_bash_result(f'name={service}\n' + _SYSTEMD_SCOPE_FIXTURE + r'''
            rm "$unit"
            change() {
                if [[ $name == "$_SVC_XRAY" ]]; then svc_apply_xray; else svc_apply_tunnel; fi || return 85
                svc_exec_mut enable "$name" && svc_exec_mut enable-runtime "$name" || return 86
                assert_scopes 11 || return 87
                printf 'CHANGE_REACHED\n'
                return 37
            }
            rc=0; _transaction_run 'absent-unit rollback' change || rc=$?
            assert_scopes 00
            [[ $rc == 37 && ! -e $unit && -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]]
        ''')
        assert result.returncode == 0 and 'CHANGE_REACHED' in result.stdout, (service, result.stdout)


def test_transaction_systemd_scope_rollback_reports_unrestored_links():
    for fault in ('false-success', 'foreign-dangling'):
        result = run_bash_result(f'name=tunnel2go fault={fault}\n' + _SYSTEMD_SCOPE_FIXTURE + r'''
            if [[ $fault == false-success ]]; then ln -s "$target" "$p"; else rm "$unit"; fi
            rm() {
                if [[ ${@: -1} == "$r" && $fault == false-success ]]; then
                    : > "$WORK_DIR/unlink-attempted"
                    return 0
                fi
                command rm "$@"
            }
            change() {
                if [[ $fault == false-success ]]; then
                    svc_exec_mut enable-runtime "$name" || return 85
                else
                    svc_apply_tunnel && ln -s /foreign.service "$r" || return 86
                fi
                printf 'CHANGE_REACHED\n'
                return 37
            }
            rc=0; _transaction_run 'unrestored links' change || rc=$?
            [[ $rc == 1 && -n $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]]
            if [[ $fault == false-success ]]; then
                [[ -e $WORK_DIR/unlink-attempted && $(svc_enabled_state "$name") == enabled ]]
                assert_scopes 11
            else
                [[ ! -e $unit && $(readlink "$r") == /foreign.service ]]
            fi
        ''')
        assert result.returncode == 0 and 'CHANGE_REACHED' in result.stdout, (fault, result.stdout)


_RUNTIME_ENABLED_FIXTURE = 'name=xray2go\n' + _SYSTEMD_SCOPE_FIXTURE + r'''
    ln -s "$target" "$r"
    fail_change() {
        svc_exec_mut "$change" "$name" || return 84
        if [[ $change == enable ]]; then
            [[ $(svc_enabled_state "$name") == enabled ]] && assert_scopes 11 || return 85
        else
            [[ $(svc_enabled_state "$name") == disabled ]] && assert_scopes 00 || return 87
        fi
        printf 'CHANGE_REACHED\n'
        return 37
    }
    rc=0; _transaction_run 'runtime enable rollback' fail_change || rc=$?
    [[ $rc == 37 && $(svc_enabled_state "$name") == enabled-runtime ]]
    [[ $_TXN_PRE_XRAY_ENABLED == 01:present && $_TXN_PRE_TUNNEL_ENABLED == 00:present ]]
    assert_scopes 01
    [[ $(svc_enabled_state "$_SVC_TUNNEL") == disabled ]]
    [[ -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]]
    printf 'RUNTIME_RESTORED\n'
'''


def test_transaction_restores_runtime_enable_after_disable():
    out = run_bash('change=disable-runtime\n' + _RUNTIME_ENABLED_FIXTURE)
    assert 'CHANGE_REACHED' in out and 'RUNTIME_RESTORED' in out, out


def test_transaction_restores_runtime_enable_after_persistent_enable():
    out = run_bash('change=enable\n' + _RUNTIME_ENABLED_FIXTURE)
    assert 'CHANGE_REACHED' in out and 'RUNTIME_RESTORED' in out, out


def test_transaction_rejects_unknown_enablement_before_callback():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        is_systemd() { return 0; }
        mkdir -p "$WORK_DIR"
        st_init
        st_persist
        printf 'old-config' > "$CONFIG_FILE"
        printf 'ufw:23456/tcp\n' > "$_FW_RULES_FILE"
        printf '23456/tcp\n' > "$_FW_PORTS_FILE"
        files=("$STATE_FILE" "$CONFIG_FILE" "$_FW_RULES_FILE" "$_FW_PORTS_FILE")
        for file in "${files[@]}"; do cp "$file" "$file.before"; done
        systemctl() {
            case "$1" in
                is-enabled)
                    # Reject either service, including after a valid first query.
                    if [[ $2 != $rejected ]]; then printf 'disabled\n'; return 1; fi
                    printf '%s' "$raw"
                    return "$raw_rc" ;;
                is-active) return 4 ;;
                *) : > "$WORK_DIR/unexpected-service-mutation"; return 99 ;;
            esac
        }
        mutate() {
            : > "$WORK_DIR/unexpected-callback"
            svc_exec_mut enable "$_SVC_XRAY"
            printf 'bad' > "$CONFIG_FILE"
            st_set '.argo.enabled=true'
            st_persist
            fw_reconcile
        }
        for rejected in "$_SVC_XRAY" "$_SVC_TUNNEL"; do
            for raw in unknown '' masked masked-runtime static indirect generated linked linked-runtime alias transient bad-state; do
                raw_rc=0
                case "$raw" in masked*|unknown|bad-state) raw_rc=1 ;; esac
                if _transaction_run 'unsupported enablement' mutate; then exit 41; fi
                [[ $_TXN_ACTIVE == 0 && -z $_TXN_DIR && -z $_FW_SCOPE_DIR && -z $_TXN_LOCK_FD ]]
                [[ ! -e $WORK_DIR/unexpected-callback && ! -e $WORK_DIR/unexpected-service-mutation ]]
                [[ -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]]
                flock -n "$_LOCK_FILE" true
                for file in "${files[@]}"; do cmp -s "$file" "$file.before"; done
            done
        done
    ''', timeout=45)


def test_service_enablement_exact_state_and_boolean_contract():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        is_systemd() { return 0; }
        systemctl() { [[ $1 == is-enabled && $2 == "$_SVC_XRAY" ]]; printf '%s' "$raw"; return "$raw_rc"; }
        for raw in enabled enabled-runtime disabled not-found; do
            raw_rc=0 expected=$raw bool_rc=0
            case "$raw" in
                disabled) raw_rc=1 bool_rc=1 ;;
                not-found) raw_rc=4 expected=disabled bool_rc=1 ;;
            esac
            [[ $(svc_enabled_state "$_SVC_XRAY") == "$expected" ]]
            rc=0; svc_is_enabled "$_SVC_XRAY" || rc=$?
            [[ $rc == "$bool_rc" ]]
            rc=0; svc_enabled_status "$_SVC_XRAY" || rc=$?
            [[ $rc == "$bool_rc" ]]
        done
        for raw in '' enabled disabled not-found; do
            raw_rc=126
            if svc_enabled_state "$_SVC_XRAY"; then exit 42; else [[ $? == 2 ]]; fi
        done
        is_systemd() { return 1; }
        is_openrc() { return 0; }
        rc-update() { [[ $1 == show && $2 == default ]]; printf '%s\n' "$runlevel"; return "$query_rc"; }
        query_rc=0 runlevel='xray2go | default'
        [[ $(svc_enabled_state "$_SVC_XRAY") == enabled ]]
        svc_is_enabled "$_SVC_XRAY"
        runlevel='peer | default'
        [[ $(svc_enabled_state "$_SVC_XRAY") == disabled ]]
        if svc_is_enabled "$_SVC_XRAY"; then exit 43; else [[ $? == 1 ]]; fi
        query_rc=1
        if svc_enabled_state "$_SVC_XRAY"; then exit 44; else [[ $? == 2 ]]; fi
    ''')


def test_service_rollback_rejects_unknown_and_verifies_enablement():
    run_bash('name=xray2go\n' + _SYSTEMD_SCOPE_FIXTURE + r'''
        svc_enabled_state() { printf '%s' "$current"; }
        ln() { : > "$WORK_DIR/ln-called"; return 0; }
        current=unknown
        if _transaction_restore_service "$name" 0 01:present; then exit 45; fi
        [[ ! -e $WORK_DIR/ln-called ]]
        current=enabled  # Disagrees with both missing links.
        if _transaction_restore_service "$name" 0 01:present; then exit 46; fi
        [[ ! -e $WORK_DIR/ln-called ]]
        current=disabled
        if _transaction_restore_service "$name" 0 unknown; then exit 46; fi
        [[ ! -e $WORK_DIR/ln-called ]]
        # A claimed success without creating the requested link must fail verification.
        if _transaction_restore_service "$name" 0 01:present; then exit 47; fi
        [[ -e $WORK_DIR/ln-called && ! -L $r ]]
    ''')


def test_service_enablement_confirms_empty_missing_unit_output():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        is_systemd() { return 0; }
        mkdir -p "$WORK_DIR"
        st_init
        st_persist
        systemctl() {
            case "$*" in
                "is-enabled $_SVC_XRAY"|"is-enabled $_SVC_TUNNEL") return "$raw_rc" ;;
                "show -p LoadState --value $_SVC_XRAY"|"show -p LoadState --value $_SVC_TUNNEL")
                    printf '%s' "$load_state"; return "$show_rc" ;;
                'is-active --quiet '*) return 4 ;;
                *) exit 81 ;;
            esac
        }
        callback() {
            [[ $_TXN_PRE_XRAY_ENABLED == 00:absent && $_TXN_PRE_TUNNEL_ENABLED == 00:absent ]]
            : > "$WORK_DIR/callback"
        }
        for raw_rc in 1 4; do
            load_state=not-found show_rc=0
            [[ $(svc_enabled_state "$_SVC_XRAY") == disabled ]]
            _transaction_run 'confirmed missing' callback
            [[ -e $WORK_DIR/callback ]]
            rm "$WORK_DIR/callback"
            for load_state in not-found loaded masked ''; do
                show_rc=0
                [[ $load_state != not-found ]] || show_rc=1
                if _transaction_run 'unconfirmed missing' callback; then exit 82; fi
                [[ ! -e $WORK_DIR/callback && $_TXN_ACTIVE == 0 && -z $_TXN_DIR && -z $_TXN_LOCK_FD ]]
                [[ -z $(find "$WORK_DIR" -maxdepth 1 -name '.txn_*' -print) ]]
                flock -n "$_LOCK_FILE" true
            done
        done
    ''', timeout=40)


def _workpage_ui_lines(output):
    return re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", output).splitlines()


def _workpage_ui_width(text):
    import unicodedata

    return sum(0 if unicodedata.combining(ch) else
               2 if unicodedata.east_asian_width(ch) in {"W", "F"} else 1
               for ch in text)


def test_workpage_ui_nine_plugins_and_three_modes():
    output = run_bash(r'''
        set -e
        source ./xray_2go.sh
        st_init
        export COLUMNS=60 NO_COLOR=1
        for m in argo ff reality vltcp vlquic cforigin socks http ss2022; do
            for mode in quick install runtime; do
                printf '\nPAGE:%s:%s\n' "$m" "$mode"
                _workpage_render "$m" "$mode" ''
            done
        done
    ''')
    pages = re.split(r"\nPAGE:([^:]+):([^\n]+)\n", output)
    assert len(pages) == 1 + 27 * 3
    for index in range(1, len(pages), 3):
        module, mode, page = pages[index:index + 3]
        lines = _workpage_ui_lines(page)
        assert all(_workpage_ui_width(line) <= 60 for line in lines), (module, mode, lines)
        assert "常用配置" in page and "当前值" in page
        assert "更多配置" not in page and "[+]" not in page and "[!]" not in page
        assert "0 返回" in page
        keys = re.findall(r"^\s*\[\s*(\d+)\]", page, re.MULTILINE)
        assert keys == [str(n) for n in range(1, len(keys) + 1)], (module, mode, keys)
        assert ("[v]" in page) == (mode == "runtime")
        action = {"quick": "回车部署", "install": "回车加入计划", "runtime": "回车保存并应用"}[mode]
        assert action in page, (module, mode)
        assert ("维护操作" in page) == (mode == "runtime"), (module, mode)
        assert "已保存 · 当前配置" not in page, "saved configuration must not imply applied runtime state"
        if module == "http":
            assert "明文 TCP" in page and "限制监听与访问范围" in page
        if module == "vltcp":
            assert "未加密" in page and "受信网络" in page


def test_workpage_ui_cjk_long_values_and_secret_redaction():
    output = run_bash(r'''
        set -e
        source ./xray_2go.sh
        st_init
        export COLUMNS=60 NO_COLOR=1
        st_set '.argo.mode="fixed" | .argo.domain=(("长域名"*16)+".example.org") |
            .argo.edge_address=(("edge-"*22)+".example.org") |
            .argo.token="TOKEN_MUST_NOT_RENDER" | .argo.trojan_password="PASSWORD_MUST_NOT_RENDER" |
            .argo.enc={enabled:true,auth:"x25519",encryption:"SECRET_ENCRYPTION",decryption:"SECRET_DECRYPTION"}'
        _workpage_render argo runtime '* 待保存'
    ''')
    lines = _workpage_ui_lines(output)
    assert all(_workpage_ui_width(line) <= 60 for line in lines), lines
    assert "待保存" in output and "尚未应用" in output
    assert "TOKEN_MUST_NOT_RENDER" not in output and "PASSWORD_MUST_NOT_RENDER" not in output
    assert "SECRET_ENCRYPTION" not in output and "SECRET_DECRYPTION" not in output
    for line in lines:
        if re.match(r"^  \[[^]]+\] ", line):
            width = 0
            for char in line:
                width += _workpage_ui_width(char)
                if width >= 20:
                    break
            assert width == 20, line
    assert any(line.startswith(" " * 20) and "长域名" in line for line in lines), lines
    assert "回源端口" in output and "[j]" in output and "[u]" in output


def test_workpage_ui_dual_export_enc_and_ws_xhttp_parity():
    output = run_bash(r'''
        set -e
        source ./xray_2go.sh
        st_init
        export COLUMNS=60 NO_COLOR=1
        for m in argo cforigin; do
            for protocol in ws xhttp; do
                st_set '.[$m].protocol=$p | .[$m].auth_protocol="vless" |
                    .[$m].edge_tls=true | .[$m].edge_dual=true |
                    .[$m].edge_port=2053 | .[$m].https_port=8443 |
                    .[$m].enc={enabled:true,auth:"x25519"}' --arg m "$m" --arg p "$protocol"
                printf '\nPAGE:%s:%s\n' "$m" "$protocol"
                _workpage_render "$m" runtime ''
            done
        done
        st_set '.argo.edge_dual=false | .argo.edge_port=2053 |
            .argo.enc={enabled:true,auth:"mlkem768",mode:"xorpub",vision:false} |
            .argo.heartbeat=25 | .argo.protocol="ws"'
        printf '\nSINGLE\n'
        _workpage_render argo quick ''
    ''')
    dual, single = output.split("\nSINGLE\n")
    pages = re.split(r"\nPAGE:([^:]+):([^\n]+)\n", dual)
    for index in range(1, len(pages), 3):
        module, protocol, page = pages[index:index + 3]
        assert re.search(r"\[-\]\s+节点入口\s+HTTP 80 · HTTPS 443", page), (module, protocol)
        assert all(text not in page for text in ("节点导出", "客户端 TLS", "8443", "2053"))
        assert "回源端口" in page
        assert "明文入口" in page and "Host" in page and "重定向" in page
        assert all(label in page for label in ("认证方式", "加密外观", "Vision", "轮换参数"))
        assert "x25519" in page and "native" in page and re.search(r"Vision.*开", page)
        assert ("WS 心跳" in page) == (protocol == "ws")
        if protocol == "ws":
            assert re.search(r"WS 心跳.*关闭", page)
    assert re.search(r"\[-\]\s+节点入口\s+HTTP 80 · HTTPS 443", single)
    assert all(text not in single for text in ("节点导出", "客户端 TLS", "8443", "2053"))
    assert "mlkem768" in single and "xorpub" in single and re.search(r"Vision.*关", single)
    assert re.search(r"WS 心跳.*25", single)


def test_workpage_ui_numbered_actions_and_dirty_guards():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        _manage_module_entry_check(){ :; }
        prompt(){ IFS= read -r "$2"; }
        _menu_nodes(){ echo nodes >> "$WORK_DIR/actions"; }
        _workpage_edit(){ echo "$2" >> "$WORK_DIR/actions"; st_set '.argo.protocol="xhttp"'; }
        before=$_G_STATE
        _workpage argo runtime <<< $'3\n+\n!\ng\nv\n0\nn\n0\ny' > "$WORK_DIR/page" 2>&1
        [[ $_G_STATE == "$before" ]]
        [[ $(<"$WORK_DIR/actions") == 2 ]]
        grep -q '请先保存或放弃当前修改' "$WORK_DIR/page"
        grep -q '请输入本页编号或操作键' "$WORK_DIR/page"
        grep -q '待保存' "$WORK_DIR/page"
    """)


def test_workpage_ui_save_feedback_for_each_mode():
    run_bash(r'''
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        export COLUMNS=60 NO_COLOR=1
        _manage_module_entry_check(){ :; }
        prompt(){ IFS= read -r "$2"; }
        _workpage_edit(){ st_set '.argo.protocol="xhttp"'; }
        _workpage_ready(){ :; }
        _transaction_run(){ echo applied >> "$WORK_DIR/actions"; }
        install_execute_current_plan(){ echo deployed >> "$WORK_DIR/actions"; }
        _install_check_port_conflicts(){ :; }
        _workpage argo runtime <<< $'3\n\n0' > "$WORK_DIR/runtime"
        grep -q '已保存' "$WORK_DIR/runtime"
        [[ $(st_get '.argo.protocol') == xhttp ]]
        _workpage argo install <<< '' > "$WORK_DIR/install"
        grep -q '已加入安装计划' "$WORK_DIR/install"
        _workpage argo quick <<< '' > "$WORK_DIR/quick"
        grep -q '部署完成' "$WORK_DIR/quick"
        [[ $(<"$WORK_DIR/actions") == $'applied\ndeployed' ]]
    ''')


def test_workpage_encryption_pair_and_rotation():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        mkdir -p "$WORK_DIR"
        cat > "$XRAY_BIN" <<'SH'
#!/bin/bash
[ "$1" = vlessenc ] || exit 1
echo gen >> "$HOME/count"
echo 'Authentication: ML-KEM-768, Post-Quantum'
printf '"decryption": "testprefix.native.600s.%086d"\n' 1
printf '"encryption": "testprefix.native.0rtt.%01579d"\n' 2
echo 'Authentication: X25519, not Post-Quantum'
printf '"decryption": "testprefix.native.600s.%043d"\n' 3
printf '"encryption": "testprefix.native.0rtt.%043d"\n' 4
SH
        chmod +x "$XRAY_BIN"; mkdir -p "$HOME"
        st_set '.argo.enabled=false|.vltcp.enabled=true|.vltcp.enc={enabled:true}'
        _enc_prepare
        [[ $(st_get '.vltcp.enc.encryption|length') -gt 1500 ]]
        _enc_prepare
        [[ $(wc -l < "$HOME/count") == 1 ]]
        st_set '.vltcp.enc={enabled:true,auth:"x25519"}'
        _enc_prepare
        [[ $(st_get '.vltcp.enc.encryption|length') -lt 100 ]]
        st_set 'del(.vltcp.enc.decryption)'
        if _enc_prepare; then exit 5; fi
        st_set 'del(.vltcp.enc.encryption)'
        st_persist
        if _enc_prepare; then exit 6; fi
        prompt(){ IFS= read -r "$2"; }
        _workpage_edit vltcp r <<< y
        _enc_prepare
        [[ $(wc -l < "$HOME/count") == 3 ]]
    """)


def test_workpage_enc_links_and_inbounds():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        mkdir -p "$WORK_DIR"
        plugin_refresh_runtime
        platform_get_realip(){ echo 192.0.2.15; }
        st_set '.argo.domain="a.example.org"|.cfip="a.example.org"|.cfport=80|.cforigin.domain="c.example.org"|.cforigin.origin_tls=false|.cforigin.edge_port=80|.reality.pbk="testpub"|.reality.sid="ad"|.reality.pvk="testprivate"|.ff.path="/test"'
        for m in argo cforigin ff vltcp reality; do
            st_set '.[$m].enabled=true|.[$m].edge_tls=false|.[$m].enc={enabled:true,auth:"x25519",decryption:("testprefix.native.600s."+("a"*43)),encryption:("testprefix.native.0rtt."+("b"*43))}' --arg m "$m"
            for proto in ws xhttp; do
                if [[ $m != vltcp && $m != reality ]]; then st_set '.[$m].protocol=$proto' --arg m "$m" --arg proto "$proto"; fi
                ib=$(plugin_call "$m" inbound)
                jq -e '.settings.decryption|startswith("testprefix.native.600s.")' <<<"$ib" >/dev/null
                link=$(plugin_collect_links "$m")
                [[ $link == *encryption=testprefix.native.0rtt.* && $link == *flow=xtls-rprx-vision* && $link != *600s* ]]
                if [[ $m == argo || $m == cforigin ]]; then
                    mapfile -t nodes <<< "$link"
                    [[ ${#nodes[@]} == 2 ]]
                    [[ ${nodes[0]} == *:443\?*security=tls* && ${nodes[0]} == *sni="$(st_get '.[$m].domain' --arg m "$m")"* ]]
                    [[ ${nodes[1]} == *:80\?*security=none* && ${nodes[1]} != *sni=* ]]
                elif [[ $m != reality ]]; then
                    [[ $link == *security=none* && $link != *sni=* ]]
                fi
                if [[ $m == reality || $m == vltcp ]]; then break; fi
                [[ $link == *type=$proto* ]]
                if [[ $proto == xhttp ]]; then [[ $link == *mode=auto* ]]; fi
            done
        done
    """, timeout=40)


def test_workpage_batch_and_cancel():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        # 最小系统没有 ss/netstat，提供沙箱内的空闲 TCP 表。
        mkdir -p "$_PROC_ROOT/net"
        printf 'sl local_address\n' > "$_PROC_ROOT/net/tcp"
        mkdir -p "$WORK_DIR"
        st_set '.argo.enabled=false|.vltcp.enabled=true'
        before=$_G_STATE
        prompt(){ IFS= read -r "$2"; }
        _transaction_run(){ echo commit >> "$WORK_DIR/count"; }
        _manage_module_entry_check(){ :; }
        _pause(){ :; }
        _workpage vltcp runtime <<< $'2\n24444\n0\ny'
        [[ $_G_STATE == "$before" && ! -e "$WORK_DIR/count" ]]
        _workpage vltcp runtime <<< $'2\n24444\n4\n127.0.0.1\n\n0'
        [[ $(wc -l < "$WORK_DIR/count") == 1 && $(port_of vltcp) == 24444 && $(st_get '.vltcp.listen') == 127.0.0.1 ]]
    """)


def test_workpage_cdn_quick_defaults():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        mkdir -p "$WORK_DIR"
        prompt(){ IFS= read -r "$2"; }
        _pause(){ :; }
        install_execute_current_plan(){ echo done > "$WORK_DIR/result"; }
        _install_check_port_conflicts(){ :; }
        _quick_deploy cforigin <<< $'2\n2\n\nsite.example.org\ny'
        test -f "$WORK_DIR/result"
        jq -e '.cforigin | .enabled and .enc.enabled and .enc.auth=="x25519" and .enc.mode=="random" and .enc.vision==false and .edge_dual and (.edge_tls==false) and (.origin_tls==false) and .protocol=="xhttp" and .domain=="site.example.org"' <<<"$_G_STATE" >/dev/null
        [[ $(st_get '.cforigin.path') != *"$(st_get '.uuid')"* ]]
    """)


def test_workpage_temporary_tunnel():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        mkdir -p "$WORK_DIR"
        st_set '.argo.mode="temporary"|.ports.argo=18088'
        _argo_prepare_fixed_tunnel_from_state
        for init in systemd openrc; do
            tpl=$("_svc_tpl_tunnel_$init")
            [[ $tpl == *"--url http://127.0.0.1:18088"* && $tpl != *TUNNEL_TOKEN* ]]
        done
        _bin=$ARGO_BIN
        _standalone_args
        [[ "${_args[*]}" == *"--url http://127.0.0.1:18088"* ]]
        svc_status(){ return 0; }
        echo 'https://first.trycloudflare.com' > "$WORK_DIR/quick.log"
        [[ $(_argo_domain) == first.trycloudflare.com ]]
        echo 'https://second.trycloudflare.com' >> "$WORK_DIR/quick.log"
        [[ $(_argo_domain) == second.trycloudflare.com ]]
        svc_status(){ return 1; }
        if _argo_domain; then exit 9; fi
    """)


def test_workpage_failed_save_keeps_original():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        # 最小系统没有 ss/netstat，提供沙箱内的空闲 TCP 表。
        mkdir -p "$_PROC_ROOT/net"
        printf 'sl local_address\n' > "$_PROC_ROOT/net/tcp"
        st_set '.argo.enabled=false|.vltcp.enabled=true'
        before=$_G_STATE
        prompt(){ IFS= read -r "$2"; }
        _transaction_run(){ return 23; }
        _manage_module_entry_check(){ :; }
        rc=0
        _workpage vltcp runtime <<< $'2\n24444\n\n0\ny' || rc=$?
        [[ $rc == 23 ]]
        [[ $_G_STATE == "$before" ]]
    """)


def test_workpage_all_plugins_cancel_and_custom_defaults():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        plugin_refresh_runtime
        install_plan_reset_defaults
        prompt(){ IFS= read -r "$2"; }
        for m in "${_BUILTIN_PLUGINS[@]}"; do
            before=$_G_STATE
            "${_MODULE_MENU_FN[$m]}" install <<< $'1\n0\ny'
            [[ $_G_STATE == "$before" ]]
        done
        _workpage ff install <<< $'1\n'
        [[ $(st_get '.ff.enabled') == true && $(st_get '.ff.protocol') == ws ]]
        _workpage ss2022 install <<< $'1\n'
        [[ $(st_get '.ss2022.server_key|length') -gt 0 ]]
        st_set '.cforigin.protocol="xhttp"'
        _workpage cforigin install <<< "$(_workpage_rows cforigin install "" | jq -r '.[]|select(.[4]=="x")|.[1]')"$'\n3\n0\n'
        [[ $(st_get '.cforigin.edge_h3') == true ]]
        _workpage cforigin install <<< $'4\n4\n'
        [[ $(st_get '.cforigin.edge_port') == 443 ]]
        st_set '.cforigin.edge_port=8443'
        _workpage cforigin install <<< $'4\n'
        [[ $(st_get '.cforigin.edge_port') == 8443 ]]
    """, timeout=40)


def test_workpage_argo_dynamic_host_and_tls():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        plugin_refresh_runtime
        svc_status(){ return 0; }
        echo 'https://new-name.trycloudflare.com' > "$WORK_DIR/quick.log"
        st_set '.argo.mode="temporary"|.argo.path="/opaque"|.argo.edge_tls=true|.argo.enc={
            enabled:true,auth:"x25519",encryption:("abc.native.0rtt."+("A"*43)),decryption:("abc.native.600s."+("B"*43))}'
        for n in ws xhttp; do
            st_set '.argo.protocol=$n' --arg n "$n"
            l=$(plugin_collect_links argo)
            [[ $l == *@new-name.trycloudflare.com:443* && $l == *sni=new-name.trycloudflare.com* && $l != *600s* ]]
            plugin_call argo inbound | jq -e '(.streamSettings.wsSettings // .streamSettings.xhttpSettings).path=="/opaque"' >/dev/null
        done
        st_set '.argo.edge_tls=false|.argo.edge_port=80|.argo.edge_address="edge.example.org"'
        _argo_xhttp_export_json normal | jq -e '.settings.vnext[0].address=="edge.example.org" and
            .streamSettings.security=="none" and (.streamSettings | has("tlsSettings")|not) and
            .streamSettings.xhttpSettings.host=="new-name.trycloudflare.com"' >/dev/null
    """, timeout=30)


def test_workpage_quick_argo_switch_to_fixed():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        prompt(){ IFS= read -r "$2"; }
        install_wizard_require_argo_auth(){ st_set '.argo.token="fixture"'; }
        install_execute_current_plan(){ :; }
        _install_check_port_conflicts(){ :; }
        _quick_deploy argo <<< $'2\n2\n\nfixed.example.org\ny'
        [[ $(st_get '.argo.mode') == fixed && $(st_get '.argo.domain') == fixed.example.org ]]
        [[ $(st_get '.argo.edge_address // .cfip') == fixed.example.org ]]
    """, timeout=20)


def test_lean_argo_change_scope():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        # 最小系统没有 ss/netstat，提供沙箱内的空闲 TCP 表。
        mkdir -p "$_PROC_ROOT/net"
        printf 'sl local_address\n' > "$_PROC_ROOT/net/tcp"
        mkdir -p "$WORK_DIR"
        touch "$ARGO_BIN"; chmod 700 "$ARGO_BIN"
        st_set '.argo.mode="temporary"|.argo.enabled=true'
        _manage_module_entry_check(){ :; }
        _transaction_run(){ shift; "$@"; }
        prompt(){ IFS= read -r "$2"; }
        st_persist(){ echo state >>"$WORK_DIR/ops"; }
        _commit_inner(){ echo server >>"$WORK_DIR/ops"; }
        argo_apply_fixed_tunnel_from_state(){ echo tunnel >>"$WORK_DIR/ops"; }
        address_key=$(_workpage_rows argo runtime "" | jq -r '.[]|select(.[4]=="5")|.[1]')
        protocol_key=$(_workpage_rows argo runtime "" | jq -r '.[]|select(.[4]=="2")|.[1]')
        _workpage argo runtime <<< "$address_key"$'\nedge.example.org\n\n'"$protocol_key"$'\n2\n\n0'
        [[ $(cat "$WORK_DIR/ops") == $'state\nserver' ]]
        [[ $(st_get '.argo.protocol') == xhttp ]]
        _workpage argo runtime <<< "$(_workpage_rows argo runtime "" | jq -r '.[]|select(.[4]=="p")|.[1]')"$'\n24562\n\n0'
        [[ $(tail -1 "$WORK_DIR/ops") == tunnel ]]
    """)


def test_lean_temporary_restart_fresh_log():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        st_set '.argo.mode="temporary"'
        svc_status(){ return 0; }
        svc_exec(){ :; }
        echo https://old.trycloudflare.com >"$WORK_DIR/quick.log"
        svc_exec_mut restart "$_SVC_TUNNEL"
        if _argo_domain; then exit 1; fi
        echo https://current.trycloudflare.com >>"$WORK_DIR/quick.log"
        [[ $(_argo_domain) == current.trycloudflare.com ]]
        svc_exec_mut start "$_SVC_TUNNEL"
        [[ $(_argo_domain) == current.trycloudflare.com ]]
    """)


def test_lean_native_certificate_tools():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        prompt(){ IFS= read -r "$2"; }
        platform_pkg_require(){ echo "$1" >>"$WORK_DIR/deps"; return 1; }
        _tls_cert_config cforigin <<< $'demo.example.org\n6'
        [[ ! -f $WORK_DIR/deps ]]
        if _tls_cert_config cforigin <<< $'demo.example.org\n4\n0'; then exit 9; fi
        [[ $(cat "$WORK_DIR/deps") == openssl ]]
    """)


def test_lean_plugin_filter_and_export():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        st_set '.argo.enabled=false|.vltcp.enabled=true|.vltcp.listen="127.0.0.1"|
            .vltcp.enc={enabled:true,auth:"x25519",decryption:("test.native.600s."+("a"*43)),encryption:("test.native.0rtt."+("b"*43))}'
        eval "$(declare -f plugin_call | sed '1s/plugin_call/original_call/')"
        plugin_call(){ echo "$1 $2" >>"$WORK_DIR/calls"; original_call "$@"; }
        _plg_extra_ports(){ echo 28877; }
        _plg_extra_inbound(){ :; }
        _PLUGIN_REGISTRY+=(extra)
        _plugin_snapshot_rebuild
        grep -qx 'extra inbound' "$WORK_DIR/calls"
        if grep -q '^argo ' "$WORK_DIR/calls"; then exit 6; fi
        _plg_http_ports(){ echo 29999; }
        _plugin_snapshot_rebuild
        grep -qx 'http ports' "$WORK_DIR/calls"
        eval "$(declare -f _enc_outbound | sed '1s/_enc_outbound/original_out/')"
        _enc_outbound(){ echo build >>"$WORK_DIR/build"; original_out "$@"; }
        _menu_node_health(){ :; }
        prompt(){ printf -v "$2" 0; }
        _pause(){ :; }
        _menu_nodes vltcp >/dev/null
        [[ $(wc -l <"$WORK_DIR/build") == 1 ]]
        jq(){ echo call >>"$WORK_DIR/jqs"; command jq "$@"; }
        _enc_prepare
        [[ $(wc -l <"$WORK_DIR/jqs") == 1 ]]
    """, timeout=25)


def test_lean_preview_rechecks_live_ports():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        st_set '.argo.enabled=false|.vltcp.enabled=true'
        _port_mgr_in_use_proto(){ echo "$2" >>"$WORK_DIR/probes"; return 1; }
        eval "$(declare -f fw_desired_rules | sed '1s/fw_desired_rules/original_rules/')"
        fw_desired_rules(){ echo build >>"$WORK_DIR/rules"; original_rules "$@"; }
        preview(){
            local _preview_stamp='' _preview_rules=''
            _install_check_port_conflicts preview
            _install_check_port_conflicts
            [[ $(wc -l <"$WORK_DIR/probes") == 2 && $(wc -l <"$WORK_DIR/rules") == 1 ]]
            st_set '.ports.vltcp=18181'
            _install_check_port_conflicts
            [[ $(tail -1 "$WORK_DIR/probes") == 18181 ]]
            _plg_vltcp_ports(){ echo 18182; }
            _install_check_port_conflicts
            [[ $(tail -1 "$WORK_DIR/probes") == 18182 ]]
        }
        preview
    """)


def test_lean_log_and_client_transaction():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        st_set '.argo.enabled=false|.cforigin.enabled=true|.cforigin.domain="demo.example.org"'
        echo log >"$WORK_DIR/quick.log"
        _transaction_collect_artifacts
        for f in "${_TXN_ARTIFACT_PATHS[@]}"; do [[ $f != "$WORK_DIR/quick.log" ]]; done
        base=$_G_STATE
        st_set '.cforigin.edge_port=8443'
        st_persist(){ echo saved >"$WORK_DIR/marker"; }
        _commit_inner(){ return 88; }
        _workpage_apply cforigin true "$base"
        [[ -f $WORK_DIR/marker ]]
        st_set '.cforigin.path="/new"'
        [[ $(_workpage_scope cforigin "$base") == server ]]
    """)


def test_lean_workpage_capabilities():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        page=$(_workpage_render vltcp runtime '')
        [[ $page == *TCP* && $page != *'1 TCP'* ]]
        st_set '.argo.mode="temporary"|.argo.protocol="ws"|.argo.enc.enabled=true'
        page=$(_workpage_render argo quick '')
        [[ $page != *分离设置* && $page != *凭证* && $page != *'t 认证'* ]]
        st_set '.argo.protocol="xhttp"|.argo.enc.enabled=false'
        page=$(_workpage_render argo runtime '')
        [[ $page == *分离设置* && $page == *高级设置* ]]
        page=$(_workpage_render cforigin install '')
        [[ $page != *'h H3'* ]]
        for m in reality argo ff cforigin vltcp; do _plugin_has_capability "$m" encryption; done
        if _plugin_has_capability http encryption; then exit 6; fi
        _plg_example_capabilities(){ echo "ws xhttp"; }
        _plg_example_workpage_edit(){ [[ $1 == z ]] && echo edited; }
        _plugin_has_capability example xhttp
        [[ $(_workpage_edit example z) == edited ]]
    """)


def test_lean_tunnel_credentials_only_and_timeout():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        st_set '.argo.enabled=true|.argo.mode="fixed"|.argo.domain="demo.example.org"'
        before=$_G_STATE
        st_set '.argo.token="fixture"'
        touch "$ARGO_BIN"; chmod 700 "$ARGO_BIN"
        _argo_prepare_fixed_tunnel_from_state(){ :; }
        svc_apply_tunnel(){ :; }
        svc_reload_daemon(){ :; }
        svc_exec_mut(){ :; }
        config_apply(){ return 91; }
        fw_reconcile(){ return 92; }
        st_persist(){ echo saved >>"$WORK_DIR/ops"; }
        _argo_activate_tunnel(){ echo "$1" >>"$WORK_DIR/ops"; }
        _workpage_apply argo true "$before"
        [[ $(cat "$WORK_DIR/ops") == $'restart\nsaved' ]]
        st_set '.argo.mode="temporary"'
        _argo_temporary(){ return 0; }
        svc_exec(){ :; }
        svc_status(){ :; }
        ticks=0
        sleep(){ ticks=$((ticks+1)); }
        if svc_verify_health "$_SVC_TUNNEL"; then exit 3; fi
        [[ $ticks == 25 ]]
        sleep(){ ticks=$((ticks+1)); if ((ticks==28)); then echo https://current.trycloudflare.com >"$WORK_DIR/quick.log"; fi; }
        svc_verify_health "$_SVC_TUNNEL"
        [[ $ticks == 28 ]]
    """)


def test_workpage_edit_modes_vision_heartbeat_and_dual_for_all_edges():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        prompt(){ IFS= read -r "$2"; }
        st_set '.argo.domain="demo.example.org"|.cfip="demo.example.org"|.cforigin.domain="demo.example.org"'
        for m in argo cforigin; do
            st_set '.[$m].enabled=true|.[$m].protocol="ws"|.[$m].edge_dual=false|.[$m].edge_port=80|.[$m].enc={enabled:true,auth:"x25519",pending:true}' --arg m "$m"
            _workpage_edit "$m" m <<< random
            _workpage_edit "$m" f <<< n
            _workpage_edit "$m" w <<< 45
            [[ $(st_get '.[$m].enc.mode' --arg m "$m") == random ]]
            [[ $(st_get '.[$m].enc.vision' --arg m "$m") == false ]]
            [[ $(st_get '.[$m].heartbeat' --arg m "$m") == 45 ]]
            st_set '.[$m].enc.decryption=("test.random.600s."+("a"*43))|.[$m].enc.encryption=("test.random.0rtt."+("b"*43))' --arg m "$m"
            links=$(plugin_collect_links "$m")
            [[ $(wc -l <<<"$links") == 2 && $links == *":80?"* && $links == *":443?"* ]]
            [[ $links != *flow=* ]]
        done
    """)


def test_workpage_edit_rejects_invalid_advanced_values():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        st_set '.argo.enabled=true|.argo.enc={enabled:true,auth:"x25519",mode:"native",vision:true,heartbeat:0}'
        before=$_G_STATE
        prompt(){ IFS= read -r "$2"; }
        _workpage_edit argo m <<< invalid || :
        _workpage_edit argo w <<< 3601 || :
        [[ $_G_STATE == "$before" ]]
        st_set '.argo.protocol="unsupported"'
        if _workpage_ready argo; then exit 3; fi
    """)


def test_workpage_mihomo_export_for_ws_and_xhttp():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        st_set '.cforigin.enabled=true|.cforigin.domain="demo.example.org"|.cforigin.edge_address="demo.example.org"|.cforigin.edge_port=443|.cforigin.protocol=$p|.cforigin.enc={enabled:true,auth:"x25519",mode:"random",vision:false,decryption:("test.random.600s."+("a"*43)),encryption:("test.random.0rtt."+("b"*43))}' --arg p ws
        out=$(_enc_outbound cforigin)
        yml=$(_outbound_to_mihomo cforigin "$out")
        [[ $yml == *proxies:* && $yml == *encryption:* && $yml == *ws-opts:* ]]
        st_set '.cforigin.protocol="xhttp"'
        out=$(_cforigin_xhttp_export_json normal)
        out=$(jq '.streamSettings.xhttpSettings.extra={xPaddingBytes:"100-300",xmux:{maxConnections:4}}' <<< "$out")
        yml=$(_outbound_to_mihomo cforigin "$out")
        [[ $yml == *x-padding-bytes:*100-300* && $yml == *reuse-settings:*max-connections* ]]
        [[ $yml == *xhttp-opts:* && $yml != *ws-opts:* && $yml == *mode:* ]]
    """)


def test_enc_modes_keep_native_key_shape_and_vision_heartbeat():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime; mkdir -p "$WORK_DIR"
        cat > "$XRAY_BIN" <<'SH'
#!/bin/bash
[ "$1" = vlessenc ] || exit 1
echo call >> "$HOME/vlessenc-calls"
echo 'Authentication: ML-KEM-768, Post-Quantum'
printf '"decryption": "testprefix.native.600s.%086d"\n' 1
printf '"encryption": "testprefix.native.0rtt.%01579d"\n' 2
echo 'Authentication: X25519, not Post-Quantum'
printf '"decryption": "testprefix.native.600s.%043d"\n' 3
printf '"encryption": "testprefix.native.0rtt.%043d"\n' 4
SH
        chmod +x "$XRAY_BIN"; mkdir -p "$HOME"; : >"$HOME/vlessenc-calls"
        for auth in mlkem768 x25519; do
            for mode in native random xorpub; do
                st_set '.argo.enabled=true|.argo.enc={enabled:true,pending:true,auth:$auth,mode:$mode,vision:false}|.argo.protocol="ws"|.argo.domain="demo.example.org"' --arg auth "$auth" --arg mode "$mode"
                _enc_prepare
                pair=$(st_get '.argo.enc|tojson')
                jq -e "$_ENC_CHECK"'valid_pair' <<< "$pair" >/dev/null
                [[ $(jq -r '.mode' <<< "$pair") == "$mode" ]]
                if [[ $auth == mlkem768 ]]; then
                    [[ $(jq -r '.decryption|split(".")[3]|length' <<< "$pair") == 86 ]]
                    [[ $(jq -r '.encryption|split(".")[3]|length' <<< "$pair") == 1579 ]]
                else
                    [[ $(jq -r '.decryption|split(".")[3]|length' <<< "$pair") == 43 ]]
                    [[ $(jq -r '.encryption|split(".")[3]|length' <<< "$pair") == 43 ]]
                fi
            done
        done
        [[ $(wc -l < "$HOME/vlessenc-calls") == 6 ]]
        for m in argo cforigin; do
            st_set '.[$m].enabled=true|.[$m].protocol="ws"|.[$m].domain="demo.example.org"|.[$m].origin_tls=false|.[$m].heartbeat=45|.[$m].enc={enabled:true,auth:"x25519",mode:"random",vision:false,decryption:("test.random.600s."+("a"*43)),encryption:("test.random.0rtt."+("b"*43))}' --arg m "$m"
            inbound=$(plugin_call "$m" inbound)
            jq -e '.heartbeatPeriod == 45' <<< "$(jq -c '.streamSettings.wsSettings' <<< "$inbound")"
            jq -e '.settings.clients[0].flow == null' <<< "$inbound"
            outbound=$(_enc_outbound "$m")
            jq -e '.settings.vnext[0].users[0].flow == null' <<< "$outbound"
            st_set '.[$m].enc.vision=true' --arg m "$m"
            inbound=$(plugin_call "$m" inbound)
            jq -e '.settings.clients[0].flow == "xtls-rprx-vision"' <<< "$inbound"
            st_set '.[$m].enc.enabled=false|.[$m].heartbeat=0' --arg m "$m"
            inbound=$(plugin_call "$m" inbound)
            jq -e '.streamSettings.wsSettings.heartbeatPeriod == null' <<< "$inbound"
        done
        st_set '.argo.enabled=true|.argo.auth_protocol="trojan"|.argo.enc.enabled=true'
        if _workpage_ready argo; then exit 7; fi
    """)


def test_workpage_legacy_vless_fields_do_not_control_exports_or_readiness():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        prompt(){ IFS= read -r "$2"; }
        st_set '.argo.mode="temporary" | .cforigin.domain="origin.example.test" |
            .cforigin.origin_tls=false | .ports.cforigin=28080'
        _argo_domain(){ echo edge.example.test; }
        for m in argo cforigin; do
            st_set '.[$m] += {enabled:true,protocol:"xhttp",edge_tls:false,edge_dual:true,
                edge_port:1234,http_port:8080,https_port:8443,enc:{enabled:true}}' --arg m "$m"
            key=3; [[ $m == argo ]] || key=5
            before=$_G_STATE
            _workpage_edit "$m" "$key" <<< y
            _workpage_ready "$m"
            jq -e --argjson before "$before" --arg m "$m" '
                (.[$m].enc.enabled==false) and (del(.[$m].enc.enabled)==($before|del(.[$m].enc.enabled)))
            ' <<< "$_G_STATE" >/dev/null
            uri=$(plugin_collect_links "$m")
            [[ $uri == *":443?"* && $uri != *":80?"* && $uri != *":8443?"* ]]
        done
        _cforigin_check_ready
        page=$(_install_plan_rows summary)
        [[ $page == *"HTTP 80 · HTTPS 443"* && $page != *8443* ]]
        hint=$(cforigin_print_cloudflare_hint)
        [[ $hint == *"HTTP 80 · HTTPS 443"* && $hint == *"Port Override: 28080"* && $hint != *8443* ]]
        st_set '.cforigin.edge_dual=false'
        _workpage_rows cforigin runtime '' | jq -e 'any(.[]; .[4]=="h")' >/dev/null
        st_set '.argo += {protocol:"ws",auth_protocol:"trojan",edge_tls:true,edge_port:8443}'
        _workpage_ready argo
        st_set '.argo.edge_port=8080'
        if _workpage_ready argo; then exit 7; fi
    """, timeout=45)


def test_workpage_control_invalid_inputs_preserve_state_and_defaults():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        prompt(){ IFS= read -r "$2"; }
        for m in argo cforigin; do
            st_set '.[$m].enabled=true|.[$m].edge_dual=false|.[$m].enc={enabled:true,mode:"native",vision:true}' --arg m "$m"
            _workpage_edit "$m" f <<< n
            [[ $(st_get '.[$m].enc.vision' --arg m "$m") == false ]]
            _workpage_edit "$m" f <<< y
            [[ $(st_get '.[$m].enc.vision' --arg m "$m") == true ]]
            _workpage_edit "$m" m <<< xorpub
            [[ $(st_get '.[$m].enc.mode' --arg m "$m") == xorpub ]]
            _workpage_edit "$m" w <<< 0
            [[ $(st_get '.[$m].heartbeat' --arg m "$m") == 0 ]]
            for key_value in 'm invalid' 'f maybe' 'w -1' 'w 3601' 'w nope'; do
                read -r key value <<< "$key_value"
                before=$_G_STATE
                _workpage_edit "$m" "$key" <<< "$value" || :
                [[ $_G_STATE == "$before" ]]
            done
        done
    """)


def test_doctor_checks_http_redirect_without_following_or_leaking_url():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.cforigin.enabled=true|.cforigin.edge_dual=true|.cforigin.http_port=8080|.cforigin.domain="demo.example.org"'
        curl(){
            [[ "$1" == -q && $* == *http://demo.example.org:80/* && $* != *--location* && $* != *" -L "* ]] || return 90
            printf '%s' "$response"
        }
        response='301 https://demo.example.org/private/path?secret=redact'
        rc=0; output=$(_doctor_edge_http cforigin) || rc=$?
        [[ $rc == 1 && $output == *HTTPS* && $output != *private* && $output != *secret* ]]
        response='403 '
        rc=0; _doctor_edge_http cforigin || rc=$?
        [[ $rc == 2 ]]
        response='200 '
        _doctor_edge_http cforigin
    """)


def test_edge_mihomo_plain_xhttp_leaves_alpn_unspecified():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        for m in argo cforigin; do
            st_set '.[$m] += {enabled:true,domain:"example.org",edge_address:"edge.example.org",
                protocol:"xhttp",edge_tls:false,edge_port:80,edge_dual:false,
                enc:{enabled:true,auth:"x25519",mode:"random",vision:false,
                    encryption:("test.random.0rtt."+("b"*43)),decryption:("test.random.600s."+("a"*43))}}' --arg m "$m"
            out=$("_${m}_xhttp_export_json" normal)
            yaml=$(_outbound_to_mihomo XHTTP "$out")
            [[ $yaml == *'encryption: "test.random.0rtt.'* && $yaml == *'xhttp-opts:'* ]]
            [[ $yaml != *'alpn:'* && $yaml != *'tls: true'* && $yaml != *'servername:'* && $yaml != *'600s.'* ]]
            for change in '.streamSettings.network="ws"' '.streamSettings.security="reality"'                 '.settings.vnext[0].users[0].encryption="none"' 'del(.settings.vnext[0].users[0].encryption)'; do
                yaml=$(_outbound_to_mihomo other "$(jq "$change" <<< "$out")")
                [[ $yaml != *'alpn:'* ]]
            done
        done
        tls=$(jq '.streamSettings |= (.security="tls" | .tlsSettings={serverName:"example.org",alpn:["h3"]})' <<< "$out")
        yaml=$(_outbound_to_mihomo TLS "$tls")
        [[ $yaml == *'alpn: ["h3"]'* ]]
    """)


def test_mihomo_yaml_is_available_from_node_export_menu():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        _menu_node_health(){ :; }
        prompt(){ IFS= read -r "$2"; }
        _pause(){ :; }
        _node_names=(CF-Origin-WS)
        _node_links=(vless://fixture)
        _node_kinds=(direct)
        _node_inputs=('{"protocol":"vless","settings":{"vnext":[{"address":"cf.example.org","port":443,"users":[{"id":"11111111-2222-4333-8444-555555555555","encryption":"x25519.random.0rtt.fixture"}]}]},"streamSettings":{"network":"ws","security":"tls","tlsSettings":{"serverName":"example.org","fingerprint":"chrome"},"wsSettings":{"path":"/ws","host":"ws.example.org"}}}')
        _menu_node_formats 0 <<< $'2\n0' >"$WORK_DIR/yaml"
        grep -q 'Mihomo YAML' "$WORK_DIR/yaml"
        grep -q 'ws-opts:' "$WORK_DIR/yaml"
        grep -q 'Host: "ws.example.org"' "$WORK_DIR/yaml"
    """)


def test_edge_links_default_to_http_and_https_without_export_toggle():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        st_set '.cforigin.enabled=true | .cforigin.domain="demo.example.org" |
            .cforigin.protocol="ws" | .cforigin.edge_address="198.51.100.8" |
            .cforigin.edge_dual=false | .cforigin.edge_tls=true |
            .cforigin.edge_port=2053 | .cforigin.http_port=8080 | .cforigin.https_port=8443 |
            .cforigin.enc={enabled:true,auth:"x25519",mode:"random",vision:false,
                decryption:("test.random.600s."+("a"*43)),
                encryption:("test.random.0rtt."+("b"*43))}'
        before=$_G_STATE
        links=$(plugin_collect_links cforigin)
        [[ $(wc -l <<<"$links") == 2 ]]
        [[ $links == *":443?"* && $links == *":80?"* ]]
        [[ $links != *":8443?"* && $links != *":8080?"* ]]
        [[ $_G_STATE == "$before" ]]

        st_set '.cforigin.enc.enabled=false'
        before=$_G_STATE
        links=$(plugin_collect_links cforigin)
        [[ $(wc -l <<<"$links") == 1 ]]
        [[ $links == *":443?"* && $links == *"security=tls"* ]]
        [[ $links != *":80?"* ]]
        [[ $_G_STATE == "$before" ]]

        _node_names=(); _node_links=(); _node_inputs=(); _node_kinds=()
        prompt(){ printf -v "$2" y; }
        _edge_nodes cforigin menu _menu_nodes_append
        [[ ${#_node_links[@]} == 2 ]]
        [[ ${_node_links[0]} == *":443?"* && ${_node_links[1]} == *":80?"* ]]

        _node_names=(); _node_links=(); _node_inputs=(); _node_kinds=()
        prompt(){ printf -v "$2" n; }
        _edge_nodes cforigin menu _menu_nodes_append
        [[ ${#_node_links[@]} == 1 && ${_node_links[0]} == *":443?"* ]]

        rows=$(_workpage_rows cforigin)
        [[ $rows != *节点导出* ]]

        st_set '.cforigin.enc.enabled=true'
        prompt(){ IFS= read -r "$2"; }
        _pause(){ :; }
        shown=$(_menu_nodes cforigin <<< $'0')
        [[ $(grep -o 'vless://' <<<"$shown" | wc -l) == 2 ]]
        [[ $shown == *":443?"* && $shown == *":80?"* ]]
    """)


def test_edge_default_ports_menu_and_bulk():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        prompt(){ IFS= read -r "$2"; }
        _menu_node_health(){ :; }
        _menu_node_formats(){
            [[ ${#_node_names[@]} == 2 && ${_node_names[0]} != "${_node_names[1]}" ]] || return 2
            local i
            for i in 0 1; do
                local out
                out=$(_render_xray "${_node_inputs[i]}") || return 3
                yaml=$(_outbound_to_mihomo "${_node_names[i]}" "$out") || return 3
                [[ $yaml == *proxies:* && $yaml == *test.random.0rtt.* && $yaml != *600s* && $yaml != *flow:* ]] || return 4
                [[ $(jq -r '.settings.vnext[0].port' <<<"$out") == "${ports[i]}" ]] || return 5
                [[ ${_node_links[i]} == *":${ports[i]}?"* && ${_node_links[i]} == *"security=${sec[i]}"* ]] || return 6
            done
            echo ok >"$WORK_DIR/seen-$m-$net"
        }
        ports=(443 80); sec=(tls none)
        for m in argo cforigin; do
            _PLUGIN_REGISTRY=("$m")
            st_set '.[$m].enabled=true|.[$m].domain="demo.example.org"|.[$m].edge_tls=false|.[$m].edge_port=8080|.[$m].enc={enabled:true,auth:"x25519",mode:"random",vision:false,decryption:("test.random.600s."+("a"*43)),encryption:("test.random.0rtt."+("b"*43))}' --arg m "$m"
            for net in ws xhttp; do
                st_set '.[$m].protocol=$n' --arg m "$m" --arg n "$net"
                before=$_G_STATE
                links=$(plugin_collect_links "$m")
                [[ $links == "$(plugin_collect_links)" && $(wc -l <<<"$links") == 2 ]]
                [[ $links == *":443?"* && $links == *":80?"* ]]
                [[ $links != *flow=* && $links != *600s* && $links == *type=$net* ]]
                _menu_nodes "$m" <<< $'1\n1\n0' >/dev/null
                test -s "$WORK_DIR/seen-$m-$net"
                [[ $_G_STATE == "$before" ]]
            done
        done
    """, timeout=50)


def test_edge_preserve_rotation_and_defaults():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        prompt(){ IFS= read -r "$2"; }
        _workpage(){ :; }
        _quick_deploy vltcp
        jq -e '.vltcp.enc.enabled and (.vltcp.enc.auth!="x25519") and .vltcp.enc.vision!=false' <<<"$_G_STATE" >/dev/null
        _quick_deploy argo
        _workpage_edit argo r <<< y
        jq -e '.argo.enc|.vision==false and .mode=="random" and .pending' <<<"$_G_STATE" >/dev/null
        _enc_generate(){ jq -nc --arg m "$2" '{auth:"x25519",mode:$m,enabled:true,decryption:("test."+$m+".600s."+("a"*43)),encryption:("test."+$m+".0rtt."+("b"*43))}'; }
        _enc_prepare
        jq -e '.argo.enc|.vision==false and .mode=="random" and (has("pending")|not)' <<<"$_G_STATE" >/dev/null
        before=$_G_STATE
        _workpage_edit argo 5 <<< 198.51.100.8
        [[ $(st_get '.argo.edge_address') == 198.51.100.8 ]]
        [[ $(_workpage_scope argo "$before") == client ]]
        st_set '.ff.enabled=true|.ff.protocol="ws"'
        _workpage_edit ff w <<< 25
        plugin_call ff inbound | jq -e '.streamSettings.wsSettings.heartbeatPeriod==25' >/dev/null
    """)


def test_workpage_global_summary_and_single_http_probe():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        clear(){ :; }
        page=$(install_plan_render_summary)
        [[ $page == *"[3]"* && $page == *"Reality"* && $page != *"进入 Argo 配置页"* ]]
        [[ $(grep -c Reality <<<"$page") == 1 ]]
        st_set '.argo.enabled=true|.argo.mode="temporary"|.argo.auth_protocol="trojan"|.argo.edge_tls=false|.argo.edge_port=8080'
        _argo_domain(){ echo demo.trycloudflare.com; }
        curl(){ [[ "$*" == *http://demo.trycloudflare.com:8080/* ]] || return 90;echo "308 HTTPS://example.org/secret"; }
        rc=0; reply=$(_doctor_edge_http argo) || rc=$?
        [[ $rc == 1 && $reply != *secret* ]]
    """)


def test_workpage_restore_ignores_legacy_dual_without_current_enc():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        st_set '.argo.enabled=false | .cforigin += {enabled:true,domain:"demo.example.org",
            origin_tls:false,edge_dual:true,enc:{enabled:true}}'
        st_persist; _backup_local
        st_set '.cforigin.edge_dual=false | .cforigin.enc.enabled=false'
        st_persist; before=$_G_STATE
        _restore_local_read
        jq -e --argjson before "$before" '.cforigin.edge_dual and
            (.cforigin.enc.enabled==false) and (.uuid==$before.uuid)' <<< "$_G_STATE" >/dev/null
        config_synthesize >/dev/null
    """)


def test_workpage_restore_missing_edge_fields():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; mkdir -p "$WORK_DIR"
        st_set '.cforigin.heartbeat=20|.argo.edge_port=443'
        st_persist; _backup_local
        st_set '.argo += {edge_dual:true,http_port:8080,https_port:8443,heartbeat:50,
            edge_port:8080,edge_tls:false,enc:{enabled:true}} |
            .cforigin.heartbeat=0 | .ff.heartbeat=60'
        st_persist; _restore_local_read
        jq -e '.argo.edge_dual==null and .argo.heartbeat==null and .ff.heartbeat==null and
            .argo.http_port==null and .argo.https_port==null and .argo.edge_tls==null and
            .argo.edge_port==443 and .argo.enc.enabled and .cforigin.heartbeat==20' <<< "$_G_STATE"
    """)


def test_workpage_reality_key_reset_confirmation():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        _manage_module_entry_check(){ :; }
        prompt(){ IFS= read -r "$2"; }
        _workpage_ui_table(){ :; }
        count=0
        module_reality_regenerate_keys(){ count=$((count+1)); }
        _workpage reality runtime <<< $'k\n\n0'
        [[ $count == 0 ]]
        _workpage reality runtime <<< $'k\nn\n0'
        [[ $count == 0 ]]
        _workpage reality runtime <<< $'k\ny\n0'
        [[ $count == 1 ]]
    """)


def test_workpage_single_port_scheme_and_legacy_doctor():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        prompt(){ IFS= read -r "$2"; }
        st_set '.argo.enabled=true|.argo.mode="fixed"|.argo.auth_protocol="trojan"|
            .argo.domain="demo.example.org"|.cfip="demo.example.org"|
            .cfport="8080"|.argo.edge_tls=false'
        curl(){ [[ $* == *http://demo.example.org:8080/* ]] || return 90; printf '308 https://demo.example.org/'; }
        rc=0; _doctor_edge_http argo || rc=$?
        [[ $rc == 1 ]]
        for m in argo cforigin; do
            st_set '.argo.mode="temporary"|.argo.auth_protocol="vless"|.[$m] += {enabled:true,domain:"demo.example.org",
                edge_port:8443,edge_tls:true,enc:{enabled:false}}' --arg m "$m"
            rows=$(_workpage_rows "$m" runtime '')
            [[ $rows == *"明文 VLESS"* && $rows != *"客户端 TLS"* ]]
            jq -e 'any(.[]; .[1]=="-" and .[2]=="节点入口" and .[3]=="HTTP 80 · HTTPS 443") and
                all(.[]; .[4]!="4" and .[4]!="6")' <<< "$rows" >/dev/null
            if _workpage_action - <<< "$rows" >/dev/null; then exit 3; fi
            before=$_G_STATE
            for key in 4 6; do
                if _workpage_edit "$m" "$key" <<< 443; then exit 4; fi
                [[ $_G_STATE == "$before" ]]
            done
            # 固定入口不读取旧字段，已保存的值不变。
            st_set '.[$m] += {edge_port:8080,edge_tls:false,enc:{enabled:true}}' --arg m "$m"
            _workpage_ready "$m"
            st_set '.[$m].edge_port=8443' --arg m "$m"
            _workpage_ready "$m"
            [[ $(st_get '.[$m].edge_port' --arg m "$m") == 8443 ]]
        done
        st_set '.argo += {auth_protocol:"trojan",protocol:"ws",edge_tls:true,enc:{enabled:false}}'
        rows=$(_workpage_rows argo runtime '')
        jq -e 'any(.[]; .[2]=="客户端 TLS" and .[4]=="4") and
            any(.[]; .[2]=="入口端口" and .[3]==8443 and .[4]=="6")' <<< "$rows" >/dev/null
        before=$_G_STATE
        if _workpage_edit argo 6 <<< 8080; then exit 7; fi
        [[ $_G_STATE == "$before" ]]
        _workpage_edit argo 6 <<< 2053
        [[ $(_edge_port argo) == 2053 ]]
        _workpage_edit argo 4 <<< 8080
        jq -e '.argo.edge_tls==false and .argo.edge_port==8080' <<< "$_G_STATE" >/dev/null
        before=$_G_STATE
        if _workpage_edit argo 4 <<< 80; then exit 5; fi
        [[ $_G_STATE == "$before" ]]
    """)


def test_workpage_ui_compact_all_modules_and_groups():
    output = run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init; plugin_refresh_runtime
        export NO_COLOR=1
        st_set '.argo.domain="longlonglonglonglonglong.example.org"|.argo.enc.enabled=true|.argo.edge_dual=true'
        for COLUMNS in 20 24 30 39 40 50 60 88; do
            echo "WIDTH=$COLUMNS"
            for m in argo ff reality vltcp vlquic cforigin socks http ss2022; do
                _workpage_render "$m" runtime '*'
            done
        done
    """, timeout=40)
    for page in output.split('WIDTH=')[1:]:
        cols, body = page.split('\n', 1)
        assert all(_workpage_ui_width(line) <= int(cols) for line in _workpage_ui_lines(body))
        assert body.count('[1]') == 9 and body.count('[u]') == 9
        assert '加密设置' in body and '连接设置' in body and 'WebSocket' in body
        assert 'ENC 已开启' not in body


# 分开执行三种模式，每个新进程仍遍历全部模块、传输和可见编号。
_WORKPAGE_NUMBERING = r"""
        set -e
        source ./xray_2go.sh
        st_init
        for m in argo reality ff vltcp vlquic cforigin socks http ss2022; do
            for net in ws xhttp; do
                st_set '.argo.enc.enabled=true|.cforigin.enc.enabled=true|.[$m].protocol=$net' --arg m "$m" --arg net "$net"
                rows=$(_workpage_rows "$m" "$mode" "")
                jq -e '[.[]|select(.[0]=="row" and (.[4]!=null))|.[1]|tonumber] as $n |
                    $n==[range(1;($n|length)+1)]' <<< "$rows" >/dev/null
                while IFS=$'\t' read -r key expected; do
                    [[ $(_workpage_action "$key" <<< "$rows") == "$expected" ]]
                done < <(jq -r '.[]|select(.[0]=="row" and .[4]!=null)|[.[1],.[4]]|@tsv' <<< "$rows")
                for key in + ! d 99; do
                    if _workpage_action "$key" <<< "$rows" >/dev/null; then exit 7; fi
                done
                [[ $(_workpage_action 1 <<< "$rows") == d ]]
            done
        done
    """


def test_workpage_numbering_matches_actions_quick():
    run_bash("mode=quick\n" + _WORKPAGE_NUMBERING, timeout=40)


def test_workpage_numbering_matches_actions_install():
    run_bash("mode=install\n" + _WORKPAGE_NUMBERING, timeout=40)


def test_workpage_numbering_matches_actions_runtime():
    run_bash("mode=runtime\n" + _WORKPAGE_NUMBERING, timeout=40)


def test_edge_resolved_plan_is_pure_and_ignores_inactive_argo_path():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        state=$(jq -c '.argo += {
            enabled:true, protocol:"ws", auth_protocol:"vless",
            path:"/stale-client-path", enc:{enabled:false},
            edge_dual:true, http_port:8080, https_port:8443
        }' <<< "$_STATE_DEFAULT")
        _G_STATE='{"sentinel":true}'
        before=$_G_STATE
        st_get() { return 97; }
        st_set() { return 97; }
        prompt() { return 97; }
        log_info() { return 97; }
        log_warn() { return 97; }
        log_error() { return 97; }
        platform_get_realip() { return 97; }
        _argo_domain() { return 97; }
        _edge_resolve_service_plan argo <<< "$state" \
            > "$X2G_TEST_ROOT/plan.json" 2> "$X2G_TEST_ROOT/plan.err"
        [[ $_G_STATE == "$before" ]]
        [[ ! -s "$X2G_TEST_ROOT/plan.err" ]]
        jq -e '
            .schema == 1 and
            .module == "argo" and (.service | not) and .enabled == true and
            .auth == {protocol:"vless", vless_encryption:false} and
            .transport.kind == "ws" and
            .transport.server_path == "/argo" and
            .transport.client_path == "/argo" and
            .transport.path_consistent == true
        ' "$X2G_TEST_ROOT/plan.json" >/dev/null
    """)


def test_edge_render_names_reflect_actual_encryption_and_tls():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled=true | .argo.domain="argo.example.test" | .cfip="edge.example.test" |
            .cforigin.enabled=true | .cforigin.domain="origin.example.test"'
        plugin_refresh_runtime
        for m in argo cforigin; do
            plain=$(plugin_collect_links "$m")
            [[ $plain == *"encryption=none"* && $plain == *"-HTTPS-443" && $plain != *"-ENC"* ]]
            st_set '.[$m].enc={enabled:true,auth:"x25519",mode:"random",vision:true,
                decryption:("test.random.600s."+("a"*43)),encryption:("test.random.0rtt."+("b"*43))}' --arg m "$m"
            encrypted=$(plugin_collect_links "$m")
            [[ $encrypted == *"-ENC-HTTPS-443"* && $encrypted == *"-ENC-HTTP-80"* ]]
            [[ $encrypted != *600s* ]]
        done
    """, timeout=35)


def test_edge_render_inputs_are_self_contained_across_formats():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled=true | .argo.domain="argo.example.test" | .argo.protocol="xhttp" |
            .cfip="edge.example.test" | .cfport=443 | .argo.xhttp.split={port:28443} |
            .reality.enabled=true | .reality.pbk="fixture-public" | .reality.sid="abcd" |
            .reality.sni="sni.example.test" | .cforigin.enabled=true |
            .cforigin.domain="origin.example.test" | .cforigin.protocol="xhttp" |
            .cforigin.path="/snapshot" | .cforigin.edge_h3=true |
            .cforigin.enc={enabled:true,auth:"x25519",mode:"random",vision:true,
                decryption:("test.random.600s."+("a"*43)),encryption:("test.random.0rtt."+("b"*43))}'
        platform_get_realip() { echo 192.0.2.8; }
        prompt() { printf -v "$2" n; }
        _node_names=(); _node_inputs=(); _node_links=(); _node_kinds=()
        _edge_nodes cforigin menu _menu_nodes_append
        _edge_nodes argo menu _menu_nodes_append
        [[ ${_node_kinds[*]} == "direct direct direct split" && ${#_node_inputs[@]} == 4 ]]
        _G_STATE='{}'
        unexpected() { echo called >>"$X2G_TEST_ROOT/unexpected"; return 1; }
        st_get() { unexpected; }
        platform_get_realip() { unexpected; }
        _argo_domain() { unexpected; }
        _argo_xhttp_export_json() { unexpected; }
        for i in 0 1 2 3; do
            input=${_node_inputs[i]}
            jq -e 'has("settings") == false and has("streamSettings")==false' <<< "$input" >/dev/null
            [[ $input != *600s* ]]
            out=$(_render_xray "$input")
            jq -e --argjson input "$input" '
                .settings.vnext[0]=={address:$input.address,port:$input.port,users:[$input.user]}
                and .streamSettings==$input.stream' <<< "$out" >/dev/null
            uri=$(_xhttp_link_from_outbound "$(jq -r .module <<< "$input")" "$input")
            [[ ${_node_links[i]} == "$uri"* ]]
            if [[ $i == 3 ]]; then
                provider=$(_render_split_mihomo "$input")
                jq -e '.proxies[0] | .server=="192.0.2.8" and .port==28443 and
                    .["xhttp-opts"]["download-settings"].server=="edge.example.test"' <<< "$provider" >/dev/null
                continue
            fi
            yaml=$(_outbound_to_mihomo test "$input")
            if [[ $i -lt 2 ]]; then
                [[ $yaml == *"test.random.0rtt"* && $yaml == *"/snapshot"* && $yaml == *xtls-rprx-vision* ]]
                [[ $uri == *"test.random.0rtt"* && $uri == *"%2Fsnapshot"* ]]
            fi
            if [[ $i == 0 ]]; then
                [[ $yaml == *'alpn: ["h3"]'* && $uri == *'alpn=h3'* ]]
            elif [[ $i == 1 ]]; then
                [[ $yaml != *'alpn:'* && $uri != *'alpn='* && $uri == *'security=none'* ]]
            fi
        done
        [[ $(_argo_trojan_uri edge.example.test 443 tls origin.example.test fixture) == trojan://fixture@* ]]
        [[ ! -e "$X2G_TEST_ROOT/unexpected" ]]
    """, timeout=40)


def test_edge_export_policy_is_pure_and_preserves_node_decisions():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.domain="argo.example.test" |
            .cfip="edge.example.test" | .argo.xhttp.split={port:28443} |
            .reality.enabled=true | .reality.pbk=""'
        catalog=$(_edge_node_catalog "$(_argo_service_plan)")
        _G_STATE='{}'
        unexpected() { echo called >>"$X2G_TEST_ROOT/unexpected"; return 1; }
        prompt() { unexpected; }
        log_warn() { unexpected; }
        st_get() { unexpected; }
        platform_get_realip() { unexpected; }
        _edge_resolve_service_plan() { unexpected; }
        batch=$(_edge_export_policy batch <<< "$catalog")
        menu=$(_edge_export_policy menu <<< "$catalog")
        jq -e --argjson catalog "$catalog" '
            (del(.nodes[].decision)==$catalog) and
            [.nodes[].decision]==[
                {action:"export",reason:null},
                {action:"skip",reason:"plaintext_vless"},
                {action:"skip",reason:"missing_reality_public_key"}]
        ' <<< "$batch" >/dev/null
        jq -e '[.nodes[].decision.action]==["export","confirm","skip"] and
            .nodes[1].decision.reason=="plaintext_vless"' <<< "$menu" >/dev/null
        encrypted=$(jq '.auth.vless_encryption=true | .nodes |= .[:2]' <<< "$catalog")
        for mode in menu batch; do
            decisions=$(_edge_export_policy "$mode" <<< "$encrypted")
            jq -e 'all(.nodes[]; .decision.action=="export")' <<< "$decisions" >/dev/null
            missing=$(jq '.nodes[1].availability={available:false,reason:"missing_address"}' <<< "$catalog")
            decisions=$(_edge_export_policy "$mode" <<< "$missing")
            jq -e '.nodes[1].decision=={action:"skip",reason:"missing_address"}' <<< "$decisions" >/dev/null
        done
        if _edge_export_policy unknown <<< "$catalog" >/dev/null; then exit 1; fi
        for expr in '.auth.vless_encryption="true"' '.nodes[1].security=null' '.nodes[1].availability={}' ; do
            invalid=$(jq "$expr" <<< "$catalog")
            if _edge_export_policy batch <<< "$invalid" >/dev/null; then exit 2; fi
        done
        [[ ! -e "$X2G_TEST_ROOT/unexpected" ]]
    """)


def test_edge_export_policy_applies_before_render_and_consent_is_local():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.cforigin.enabled=true | .cforigin.domain="origin.example.test"'
        plugin_refresh_runtime
        before=$_G_STATE
        prompt() {
            echo asked >>"$X2G_TEST_ROOT/prompts"
            printf -v "$2" '%s' "$reply"
            [[ $eof == false ]]
        }
        eval "$(declare -f _edge_normal_input | sed '1s/_edge_normal_input/_original_outbound/')"
        _edge_normal_input() {
            echo "$4" >>"$X2G_TEST_ROOT/ports"
            _original_outbound "$@"
        }
        reply=Y; eof=false
        for expected in 2 1 1; do
            _node_names=(); _node_links=(); _node_inputs=(); _node_kinds=()
            _edge_nodes cforigin menu _menu_nodes_append
            [[ ${#_node_links[@]} == "$expected" ]]
            if [[ $eof == true ]]; then reply=''; eof=false; else eof=true; fi
        done
        links=$(plugin_collect_links cforigin 2>"$X2G_TEST_ROOT/warn")
        [[ $links == *":443?"* && $links != *":80?"* ]]
        grep -q '明文 VLESS' "$X2G_TEST_ROOT/warn"
        [[ $(wc -l <"$X2G_TEST_ROOT/prompts") == 3 && $_G_STATE == "$before" ]]
        [[ $(grep -cx 80 "$X2G_TEST_ROOT/ports") == 1 ]]
        eval "$(declare -f _edge_export_policy | sed '1s/_edge_export_policy/_original_policy/')"
        _edge_export_policy() {
            _original_policy "$@" | jq '.nodes[0].decision={action:"skip",reason:"missing_address"}'
        }
        if links=$(plugin_collect_links cforigin 2>"$X2G_TEST_ROOT/warn"); then exit 1; fi
        [[ -z $links && $(grep -cx 443 "$X2G_TEST_ROOT/ports") == 4 ]]
    """, timeout=40)


def test_edge_node_catalog_describes_variants_without_credentials_or_rendering():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.uuid="PRIVATE-MARKER" | .argo.enabled=true | .argo.protocol="xhttp" |
            .argo.domain="origin.example.test" | .cfip="[2001:db8::1]" |
            .argo.xhttp.split={port:28443} | .argo.enc={enabled:false,encryption:"PRIVATE-MARKER"} |
            .reality.enabled=true | .reality.pvk="PRIVATE-MARKER" | .reality.pbk=""'
        prompt() { echo called >>"$X2G_TEST_ROOT/unexpected"; return 1; }
        log_warn() { prompt; }
        _argo_xhttp_export_json() { prompt; }
        _xhttp_export_vless_outbound() { prompt; }
        platform_get_realip() { prompt; }
        before=$_G_STATE
        plan=$(_edge_resolve_service_plan argo <<< "$_G_STATE")
        catalog=$(_edge_node_catalog "$plan")
        [[ $catalog != *PRIVATE-MARKER* && $catalog != *"://"* && $_G_STATE == "$before" ]]
        jq -e '.module=="argo" and .auth.protocol=="vless" and .transport=="xhttp" and
            .host=="origin.example.test" and .path=="/argo" and
            [.nodes[].id]==["argo:normal:https","argo:normal:http","argo:split"] and
            [.nodes[].security]==["tls","none","reality"] and
            [.nodes[].port]==[443,80,28443] and .nodes[0].address=="2001:db8::1" and
            .nodes[1].availability.available and
            .nodes[2].availability=={available:false,reason:"missing_reality_public_key"}' \
            <<< "$catalog" >/dev/null
        st_set '.reality.pbk="PRIVATE-MARKER"'
        platform_get_realip() { return 1; }
        catalog=$(_edge_node_catalog "$plan")
        jq -e '.nodes[2].availability.reason=="missing_public_address"' <<< "$catalog" >/dev/null
        platform_get_realip() { printf 192.0.2.9; }
        catalog=$(_edge_node_catalog "$plan")
        [[ $catalog != *PRIVATE-MARKER* ]]
        jq -e '.nodes[2].address=="192.0.2.9" and all(.nodes[]; .availability.available)' \
            <<< "$catalog" >/dev/null
        st_set '.argo.auth_protocol="trojan" | .argo.protocol="ws" | .argo.edge_port=8443'
        catalog=$(_edge_node_catalog "$(_argo_service_plan)")
        jq -e '.auth.protocol=="trojan" and (.nodes|length)==1 and
            .nodes[0].id=="argo:normal:legacy" and .nodes[0].port==8443' <<< "$catalog" >/dev/null
        st_set '.cforigin.enabled=true | .cforigin.domain="cf.example.test" |
            .cforigin.enc={enabled:true,encryption:"PRIVATE-MARKER"}'
        catalog=$(_edge_node_catalog "$(_edge_resolve_service_plan cforigin <<< "$_G_STATE")")
        [[ $catalog != *PRIVATE-MARKER* ]]
        jq -e 'all(.nodes[]; .availability=={available:false,reason:"invalid_encryption_material"})' \
            <<< "$catalog" >/dev/null
        _argo_domain() { return 1; }
        catalog=$(_edge_node_catalog "$(_argo_service_plan)")
        jq -e '.nodes[0].availability.reason=="missing_domain"' <<< "$catalog" >/dev/null
        st_set '.argo.enabled=false'
        _argo_domain() { prompt; }
        catalog=$(_edge_node_catalog "$(_argo_service_plan)")
        jq -e '.status=="disabled" and .nodes==[]' <<< "$catalog" >/dev/null
        [[ ! -e "$X2G_TEST_ROOT/unexpected" ]]
    """)


def test_edge_node_catalog_drives_menu_and_bulk_endpoints():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled=true | .argo.domain="argo.example.test" | .cfip="edge.example.test" |
            .cforigin.enabled=true | .cforigin.domain="cf.example.test"'
        plugin_refresh_runtime
        st_set '.argo.auth_protocol="trojan" | .argo.edge_address="[2001:db8::9]"'
        [[ $(plugin_collect_links argo) == *"@[2001:db8::9]:443?"* ]]
        st_set '.argo.auth_protocol="vless" | .argo.edge_address=null'
        eval "$(declare -f _edge_node_catalog | sed '1s/_edge_node_catalog/_original_catalog/')"
        _edge_node_catalog() {
            _original_catalog "$1" | jq -ce '.nodes[0].address="192.0.2.11" | .nodes[0].port=8443'
        }
        prompt() { printf -v "$2" n; }
        for mode in cforigin argo trojan; do
            module=$mode
            if [[ $mode == trojan ]]; then
                module=argo
                st_set '.argo.auth_protocol="trojan"'
            fi
            before=$_G_STATE
            _node_names=(); _node_links=(); _node_inputs=(); _node_kinds=()
            _edge_nodes "$module" menu _menu_nodes_append
            [[ ${#_node_links[@]} == 1 && ${_node_links[0]} == *"@192.0.2.11:8443?"* ]]
            [[ $(plugin_collect_links "$module") == "${_node_links[0]}" && $_G_STATE == "$before" ]]
            if [[ $mode == trojan ]]; then
                [[ ${_node_kinds[0]} == link && ${_node_links[0]} == trojan://* ]]
            else
                jq -e '.settings.vnext[0] | .address=="192.0.2.11" and .port==8443' \
                    <<< "$(_render_xray "${_node_inputs[0]}")" >/dev/null
            fi
        done
    """, timeout=35)


def test_edge_split_exports_and_conflicts_follow_plan():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        _PLUGIN_REGISTRY=(argo)
        source <(_plugin_write_argo)
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.auth_protocol="vless" |
            .argo.domain="edge.example.test" | .argo.xhttp.split={port:28443} |
            .cfip="203.0.113.8" | .cfport=443 | .reality.enabled=true |
            .reality.sni="edge.example.test" | .reality.sid="0123456789abcdef" |
            .reality.pbk="fixture-public" | .reality.pvk="fixture-private"'
        platform_get_realip() { printf 192.0.2.1; }
        prompt() { printf -v "$2" n; }
        before=$_G_STATE
        _node_names=(); _node_links=(); _node_inputs=(); _node_kinds=()
        _edge_nodes argo menu _menu_nodes_append
        [[ ${_node_kinds[*]} == "direct split" ]]
        links=$(plugin_collect_links argo)
        [[ $links == "$(printf '%s\n' "${_node_links[@]}")" && $links == *"@192.0.2.1:28443?"* ]]
        [[ $links == "$(plugin_collect_links)" && $_G_STATE == "$before" ]]
        st_set '.reality.pbk=""'
        links=$(plugin_collect_links 2>"$X2G_TEST_ROOT/warn")
        [[ $links == *":443?"* && $links != *":28443?"* ]]
        grep -q 'Reality 公钥' "$X2G_TEST_ROOT/warn"
        st_set '.reality.pbk="fixture-public"'
        platform_get_realip() { return 1; }
        [[ $(plugin_collect_links argo 2>"$X2G_TEST_ROOT/warn") == "$links" ]]
        grep -q '公网地址' "$X2G_TEST_ROOT/warn"
        st_set '.argo.enc.enabled=true'
        if _argo_xhttp_split_active; then exit 1; fi
        for fn in _edge_validate _plg_argo_inbound _plg_argo_ports; do
            if "$fn" >"$X2G_TEST_ROOT/out" 2>"$X2G_TEST_ROOT/warn"; then exit 2; fi
            [[ ! -s "$X2G_TEST_ROOT/out" ]]
            grep -q '分离' "$X2G_TEST_ROOT/warn"
        done
        st_set '.reality.enabled=false'
        _edge_validate argo
        _plg_argo_inbound | jq -e '.streamSettings.network=="xhttp"' >/dev/null
    """, timeout=40)


def test_edge_argo_split_and_trojan_consume_planned_endpoints():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        source <(_plugin_write_argo)
        st_set '.argo.enabled=true | .argo.protocol="xhttp" | .argo.auth_protocol="vless" |
            .argo.domain="edge.example.test" | .argo.xhttp.split={port:28443} |
            .cfip="203.0.113.8" | .cfport=443 | .reality.enabled=true |
            .reality.sni="edge.example.test" | .reality.sid="0123456789abcdef" |
            .reality.pbk="fixture-public" | .reality.pvk="fixture-private"'
        platform_get_realip() { printf 192.0.2.1; }
        eval "$(declare -f _edge_resolve_service_plan | sed '1s/_edge_resolve_service_plan/_original_edge_plan/')"
        _edge_resolve_service_plan() {
            _original_edge_plan "$@" | jq -ce '
                .origin.port=28889 | .origin.listen="127.0.0.3" |
                .topologies.split.port=28444 |
                if .auth.protocol=="trojan" then .edge.profiles[0].port=8443 else . end'
        }
        [[ $(_plg_argo_ports) == $'28889\n28444/tcp' ]]
        _plg_argo_inbound | jq -e '.[1].port==28444 and
            .[1].settings.fallbacks[0].dest=="127.0.0.3:28889"' >/dev/null
        _argo_xhttp_export_json split | jq -e '.settings.vnext[0].port==28444' >/dev/null
        st_set '.argo.auth_protocol="trojan" | .argo.protocol="ws"'
        [[ $(_plg_argo_ports) == 28889 ]]
        _plg_argo_inbound | jq -e '.protocol=="trojan" and .listen=="127.0.0.3"' >/dev/null
        link=$(_plg_argo_link)
        [[ $link == trojan://*":8443?security=tls"* && $link != *$'\n'* ]]
    """)


def test_edge_resolved_plan_fixed_profiles_and_split_contract():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        state=$(jq -c '
            .argo += {
                enabled:true, protocol:"xhttp", auth_protocol:"vless",
                path:"/encrypted-path", enc:{enabled:true},
                xhttp:{split:{port:24443}},
                edge_port:2053, edge_tls:true, edge_dual:false
            } |
            .reality.enabled=true
        ' <<< "$_STATE_DEFAULT")
        plan=$(_edge_resolve_service_plan argo <<< "$state")
        jq -e '
            .transport == {
                kind:"xhttp", server_path:"/encrypted-path",
                client_path:"/encrypted-path", path_consistent:true
            } and
            .edge.mode == "fixed-dual" and
            .edge.profiles == [
                {id:"https", port:443, tls:true},
                {id:"http", port:80, tls:false}
            ] and
            .topologies.normal.static_eligible == true and
            .topologies.split == {
                supported:true, configured:true,
                port:24443, static_eligible:false, reasons:["split_encryption_unsupported"]
            }
        ' <<< "$plan" >/dev/null

        state=$(jq -c '
            .argo += {
                enabled:true, protocol:"ws", auth_protocol:"vless",
                enc:{enabled:true}, xhttp:{split:{port:24443}}
            } |
            .reality.enabled=false
        ' <<< "$_STATE_DEFAULT")
        plan=$(_edge_resolve_service_plan argo <<< "$state")
        jq -e '
            .topologies.split.supported == true and
            .topologies.split.configured == true and
            .topologies.split.static_eligible == false and
            .topologies.split.reasons == ["transport-not-xhttp", "reality-disabled"]
        ' <<< "$plan" >/dev/null

        state=$(jq -c '
            .argo += {
                enabled:false, protocol:"xhttp", auth_protocol:"vless",
                enc:{enabled:false}, xhttp:{split:{port:24443}}
            } |
            .reality.enabled=true
        ' <<< "$_STATE_DEFAULT")
        plan=$(_edge_resolve_service_plan argo <<< "$state")
        jq -e '
            .topologies.split.static_eligible == false and
            .topologies.split.reasons == ["service-disabled"]
        ' <<< "$plan" >/dev/null
    """)


def test_edge_resolved_plan_cforigin_and_trojan_compatibility():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        state=$(jq -c '
            .ports.cforigin=29999 |
            .cforigin += {
                enabled:true, protocol:"ws", path:"/origin-custom",
                listen:"127.0.0.2", origin_tls:false,
                enc:{enabled:false}, edge_port:8443, edge_tls:true,
                edge_dual:true, http_port:8080, https_port:8443
            }
        ' <<< "$_STATE_DEFAULT")
        plan=$(_edge_resolve_service_plan cforigin <<< "$state")
        jq -e '
            .transport.server_path == "/origin-custom" and
            .transport.client_path == "/origin-custom" and
            .transport.path_consistent == true and
            .origin == {listen:"127.0.0.2", port:29999, tls:false} and
            .edge.mode == "fixed-dual" and
            (.edge.profiles | map(.port)) == [443,80] and
            .legacy_edge == {
                present:true, edge_port:8443, edge_tls:true,
                edge_dual:true, http_port:8080, https_port:8443,
                edge_h3:false, cfport:null
            }
        ' <<< "$plan" >/dev/null

        state=$(jq -c '
            .argo += {
                enabled:true, protocol:"ws", auth_protocol:"trojan",
                edge_port:8443, edge_tls:true, enc:{enabled:false}
            }
        ' <<< "$_STATE_DEFAULT")
        plan=$(_edge_resolve_service_plan argo <<< "$state")
        jq -e '
            .auth == {protocol:"trojan", vless_encryption:false} and
            .transport.server_path == "/argo" and
            .transport.client_path == "/argo" and
            .edge.mode == "legacy-single" and
            .edge.profiles == [{id:"legacy", port:8443, tls:true}] and
            .topologies.split.supported == false
        ' <<< "$plan" >/dev/null

        if _edge_resolve_service_plan reality <<< "$state" >/dev/null 2>&1; then
            exit 1
        fi
    """)


def test_edge_resolved_plan_rejects_invalid_explicit_input():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        for input in 'null' '[]' '{}' '{"argo":null}'; do
            if output=$(_edge_resolve_service_plan argo <<< "$input" 2>/dev/null); then
                exit 1
            fi
            [[ -z $output ]]
        done
        if output=$(_edge_resolve_service_plan argo </dev/null 2>/dev/null); then
            exit 1
        fi
        [[ -z $output ]]
        if output=$(printf '%s\n%s\n' \
            '{"argo":{"enabled":true}}' '{"argo":{"enabled":false}}' | \
            _edge_resolve_service_plan argo 2>/dev/null); then
            exit 1
        fi
        [[ -z $output ]]
        # 字符串中的数字样式、反斜线和转义引号不能改变后续数字的校验。
        _edge_read_strict_json_object <<< '{"x":"00 +1 1. \\ \"中文","n":-0.2e+3}' >/dev/null
        if output=$(_edge_read_strict_json_object <<< '{"x":"\\","n":1e+}'); then exit 1; fi
        [[ -z $output ]]
        if output=$(awk(){ return 27; }; _edge_read_strict_json_object <<< '{}'); then exit 1; fi
        [[ -z $output ]]
        for input in \
            '{"argo":{"edge_port":+443}}' \
            '{"argo":{"edge_port":00443}}' \
            '{"argo":{"edge_port":-00443}}' \
            '{"argo":{"edge_port":00.5}}' \
            '{"argo":{"edge_port":.5}}' \
            '{"argo":{"edge_port":1.}}' \
            '{"argo":{"x":"a\"b","edge_port":+443}}'; do
            if output=$(_edge_resolve_service_plan argo <<< "$input" 2>/dev/null); then
                exit 1
            fi
            [[ -z $output ]]
        done
        if output=$(printf '{"argo":{"enabled":true}}\0' | \
            _edge_resolve_service_plan argo 2>/dev/null); then
            exit 1
        fi
        [[ -z $output ]]
        for prefix in '\357\273\277' ' \n\357\273\277'; do
            if output=$({
                printf '%b' "$prefix"
                printf '%s' '{"argo":{"enabled":true}}'
            } | _edge_resolve_service_plan argo 2>/dev/null); then
                exit 1
            fi
            [[ -z $output ]]
        done
        for bytes in '\377' '\200' '\300\257' '\355\240\200' \
            '\364\220\200\200' '\302'; do
            if output=$({
                printf '%s' '{"argo":{"x":"'
                printf '%b' "$bytes"
                printf '%s' '"}}'
            } | _edge_resolve_service_plan argo 2>/dev/null); then
                exit 1
            fi
            [[ -z $output ]]
        done
        valid='{"argo":{"enabled":true,"edge_port":0},"extra":'
        valid+='[-1,1.5,1e2,"中文","\u4e2d","\n"]}'
        _edge_resolve_service_plan argo <<< "$valid" | \
            jq -e '.module == "argo" and .legacy_edge.edge_port == 0' >/dev/null
        for width in $(seq 4088 4104); do
            plan=$({
                printf "%${width}s" ''
                printf '%s' '{"argo":{"enabled":true,"protocol":"ws",'
                printf '%s' '"auth_protocol":"vless","path":"/中文",'
                printf '%s' '"enc":{"enabled":true}}}'
            } | _edge_resolve_service_plan argo 2>"$X2G_TEST_ROOT/strict.err")
            [[ ! -s "$X2G_TEST_ROOT/strict.err" ]]
            jq -e '.transport.client_path == "/中文"' <<< "$plan" >/dev/null
        done
        for invalid in \
            '{"argo":{"token":"TEST_MARKER"}}{}' \
            '{"argo":{"token":"TEST_MARKER",}}' \
            '{"argo":{"enabled":true},"ports":"TEST_MARKER"}' \
            '{"argo":{"enabled":true,"xhttp":1}}' \
            '{"argo":{"enabled":true},"reality":1}'; do
            if output=$(_edge_resolve_service_plan argo <<< "$invalid" \
                2>"$X2G_TEST_ROOT/strict.err"); then
                exit 1
            fi
            [[ -z $output && ! -s "$X2G_TEST_ROOT/strict.err" ]]
        done
        if output=$(_edge_resolve_service_plan reality <<< "$_STATE_DEFAULT" 2>/dev/null); then
            exit 1
        fi
        [[ -z $output ]]
    """)


def test_edge_normal_inbound_and_export_consume_service_plan():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.uuid="00000000-0000-4000-8000-000000000001" |
            .argo.enabled=true | .argo.domain="argo.example.test" | .cfip="edge.example.test" |
            .argo.path="/stored" | .argo.edge_tls=false | .argo.edge_port=8443 |
            .ports.cforigin=28888 | .cforigin.enabled=true |
            .cforigin.domain="origin.example.test" | .cforigin.origin_tls=false |
            .cforigin.path="/stored" | .cforigin.edge_tls=false | .cforigin.edge_port=8443'
        plugin_refresh_runtime
        eval "$(declare -f _edge_resolve_service_plan | sed '1s/_edge_resolve_service_plan/_original_edge_plan/')"
        _edge_resolve_service_plan() {
            _original_edge_plan "$@" | jq -ce '
                .transport.server_path="/planned" | .transport.client_path="/planned" |
                .origin.port=28889 | .origin.listen="127.0.0.3"'
        }
        prompt() { [[ $1 == *HTTP* ]] || return 1; printf -v "$2" y; }
        for transport in ws xhttp; do
            local_test() {
                local module=$1
                local before inbound links
                local -a _node_names=() _node_inputs=() _node_links=() _node_kinds=()
                st_set '.[$m].protocol=$t' --arg m "$module" --arg t "$transport"
                before=$_G_STATE
                inbound=$(plugin_call "$module" inbound)
                jq -e --arg t "$transport" '
                    .port == 28889 and .listen=="127.0.0.3" and .streamSettings.network == $t and
                    (.streamSettings.wsSettings // .streamSettings.xhttpSettings).path == "/planned"
                ' <<< "$inbound" >/dev/null
                [[ $(plugin_call "$module" ports) == 28889 ]]
                _edge_nodes "$module" menu _menu_nodes_append
                for input in "${_node_inputs[@]}"; do _render_xray "$input" || return 1; done | jq -es '
                    map(.settings.vnext[0].port) == [443, 80] and
                    map(.streamSettings.security) == ["tls", "none"] and
                    all(.[]; (.streamSettings.wsSettings // .streamSettings.xhttpSettings).path == "/planned")
                ' >/dev/null
                links=$(_plugin_collect_module_links "$module" 2>/dev/null)
                [[ $links == *":443?"* && $links == *"%2Fplanned"* && $links != *":80?"* ]]
                [[ $_G_STATE == "$before" ]]
            }
            local_test cforigin
            local_test argo
        done
    """, timeout=40)


def test_edge_argo_temporary_normal_exports_follow_active_path_and_host():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo += {enabled:true,mode:"temporary",path:"/saved",edge_tls:false,
            enc:{enabled:false}} | .cfip="unused.example.test"'
        plugin_refresh_runtime
        _argo_domain() { printf "temporary.example.test"; }
        for net in ws xhttp; do
            for preferred in "" "[2001:db8::7]"; do
                st_set '.argo.protocol=$n | .argo.edge_address=(if $a=="" then null else $a end)' \
                    --arg n "$net" --arg a "$preferred"
                before=$_G_STATE
                inbound=$(plugin_call argo inbound)
                jq -e '(.streamSettings.wsSettings // .streamSettings.xhttpSettings).path=="/argo"' \
                    <<< "$inbound" >/dev/null
                _node_names=() _node_inputs=() _node_links=() _node_kinds=()
                prompt() { printf -v "$2" n; }
                _edge_nodes argo menu _menu_nodes_append
                [[ ${#_node_links[@]} == 1 && ${_node_links[0]} == *"%2Fargo"* ]]
                jq -e --arg address "${preferred:-temporary.example.test}" '
                    .settings.vnext[0].address==($address|ltrimstr("[")|rtrimstr("]")) and
                    .settings.vnext[0].port==443 and
                    (.streamSettings | .security=="tls" and .tlsSettings.serverName=="temporary.example.test"
                        and ((.wsSettings // .xhttpSettings) | .host=="temporary.example.test" and .path=="/argo"))
                ' <<< "$(_render_xray "${_node_inputs[0]}")" >/dev/null
                [[ $_G_STATE == "$before" ]]
            done
        done
    """)


def test_edge_resolved_plan_matches_current_server_and_client_paths():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.uuid="00000000-0000-4000-8000-000000000001" |
            .argo.enabled=true | .argo.domain="argo.example.test" | .cfip="edge.example.test" |
            .cforigin.enabled=true | .cforigin.domain="origin.example.test" |
            .cforigin.listen="127.0.0.2" | .cforigin.origin_tls=false |
            .reality.enabled=false | .argo.xhttp.split={port:24443}'
        plugin_refresh_runtime

        for module in argo cforigin; do
            for transport in ws xhttp; do
                for enc in false true; do
                    st_set '.[$m].protocol=$t | .[$m].path=$p | .[$m].enc.enabled=$e |
                        .[$m].enc.auth="x25519" | .[$m].enc.mode="random" |
                        .[$m].enc.vision=false |
                        .[$m].enc.decryption=(if $e then
                            ("test.random.600s."+("a"*43)) else null end) |
                        .[$m].enc.encryption=(if $e then
                            ("test.random.0rtt."+("b"*43)) else null end)' \
                        --arg m "$module" --arg t "$transport" \
                        --arg p "/$module-$transport-$enc" --argjson e "$enc"

                    plan=$(_edge_resolve_service_plan "$module" <<< "$_G_STATE")
                    repeat=$(_edge_resolve_service_plan "$module" <<< "$_G_STATE")
                    [[ $plan == "$repeat" ]]
                    inbound=$(plugin_call "$module" inbound)

                    if [[ $module == argo && $transport == xhttp ]]; then
                        client=$(_argo_xhttp_client_stream normal)
                    elif [[ $module == cforigin && $transport == xhttp ]]; then
                        client=$(_cforigin_xhttp_client_stream)
                    else
                        client=$(_enc_outbound "$module" | jq -c '.streamSettings')
                    fi

                    jq -en --arg id "$module" --arg transport "$transport" \
                        --argjson enc "$enc" --argjson plan "$plan" \
                        --argjson inbound "$inbound" --argjson client "$client" '
                        def inbound_stream:
                            $inbound.streamSettings // $inbound[0].streamSettings;
                        def stream_path($stream):
                            $stream.wsSettings.path // $stream.xhttpSettings.path;
                        ($plan | keys) == [
                            "auth", "edge", "enabled", "legacy_edge", "module",
                            "origin", "schema", "topologies", "transport"
                        ] and
                        $plan.module == $id and
                        $plan.auth.protocol == "vless" and
                        $plan.auth.vless_encryption == $enc and
                        $plan.transport.kind == $transport and
                        $plan.transport.server_path == stream_path(inbound_stream) and
                        $plan.transport.client_path == stream_path($client) and
                        $plan.transport.path_consistent ==
                            (stream_path(inbound_stream) == stream_path($client)) and
                        $plan.origin.listen == $inbound.listen and
                        $plan.origin.port == $inbound.port and
                        $plan.origin.tls ==
                            ((inbound_stream.security // "none") == "tls")
                    ' >/dev/null
                done
            done
        done
    """, timeout=60)


def main():
    from probe_matrix import run_probe_matrix

    report = run_probe_matrix(Path(__file__))
    if report["failed"]:
        for failure in report["failed"]:
            print(f"FAIL {failure['name']} [{failure['category']}]\\n{failure['output']}")
        raise SystemExit(1)
    for result in report["results"]:
        print(f"PASS {result['name']}")


if __name__ == "__main__":
    main()


def test_lifecycle_required_backup_failure_preserves_destination():
    run_bash(r'''
        set -e
        source ./xray_2go.sh
        mkdir -p "$WORK_DIR"
        dest="$WORK_DIR/backup-target"
        for writer in atomic_write_with_backup atomic_write_secret_with_backup; do
            printf old > "$dest"
            chmod 644 "$dest"
            cp(){ return 42; }
            if "$writer" "$dest" new; then exit 7; fi
            [[ $(cat "$dest") == old ]]
            unset -f cp
        done
        chmod(){ return 42; }
        if atomic_write_secret_with_backup "$dest" new; then exit 8; fi
        [[ $(cat "$dest") == old ]]
        unset -f chmod
        atomic_write_secret_with_backup "$dest" new
        [[ $(cat "$dest") == new ]]
        shopt -s nullglob
        backups=("$dest".*.bak)
        [[ ${#backups[@]} == 1 && $(cat "${backups[0]}") == old ]]
        [[ $(stat -c '%a' "${backups[0]}") == 600 ]]
        # 新发布的必需备份不能被未来时间戳的历史文件挤掉。
        touch -t 209901010000 "${backups[0]}"
        atomic_write_secret_with_backup "$dest" newer 1
        backups=("$dest".*.bak)
        [[ ${#backups[@]} == 1 && $(cat "${backups[0]}") == new ]]
        [[ $(cat "$dest") == newer ]]
    ''')


def test_lifecycle_service_mutation_requires_lock():
    run_bash(r'''
        set -e
        source ./xray_2go.sh
        mutate(){ printf ran >> "$WORK_DIR/mutated"; }
        command(){ if [[ $* == '-v flock' ]]; then return 1; fi; builtin command "$@"; }
        if _svc_with_lock mutate; then exit 7; fi
        [[ ! -e $WORK_DIR/mutated ]]
        unset -f command
        flock(){ return 42; }
        if _svc_with_lock mutate; then exit 8; fi
        [[ ! -e $WORK_DIR/mutated ]]
        unset -f flock
        _svc_with_lock mutate
        [[ $(cat "$WORK_DIR/mutated") == ran ]]
    ''')


def test_lifecycle_openrc_sysctl_only_removes_exact_legacy_dropin():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        mkdir -p "$(dirname "$_SYSCTL_FILE")"
        original=$'# xray2go managed - do not edit manually\nnet.ipv4.ping_group_range = 0 0'
        printf '%s\n# local' "$original" >"$_SYSCTL_FILE"
        lifecycle_rollback_sysctl
        grep -qx '# local' "$_SYSCTL_FILE"
        printf '%s' "$original" >"$_SYSCTL_FILE"
        ln "$_SYSCTL_FILE" "$_SYSCTL_FILE.user"
        lifecycle_rollback_sysctl
        [[ -f $_SYSCTL_FILE ]]
        rm "$_SYSCTL_FILE"
        ln -s "$_SYSCTL_FILE.user" "$_SYSCTL_FILE"
        lifecycle_rollback_sysctl
        [[ -L $_SYSCTL_FILE ]]
        rm "$_SYSCTL_FILE"
        mv "$_SYSCTL_FILE.user" "$_SYSCTL_FILE"
        lifecycle_rollback_sysctl
        [[ ! -e $_SYSCTL_FILE ]]
    """)


def test_lifecycle_openrc_install_propagates_host_configuration_failures():
    run_bash(r'''
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled=false | .reality.enabled=false'
        for f in clear plugin_refresh_runtime _install_check_port_conflicts download_xray
        do
            eval "$f"'(){ :; }'
        done
        for f in _enc_prepare config_apply svc_apply_xray svc_reload_daemon
        do
            eval "$f"'(){ :; }'
        done
        for f in platform_fix_time_sync fw_reconcile svc_enable_start_verify st_persist
        do
            eval "$f"'(){ :; }'
        done
        _install_detect_existing_xray(){ return 1; }
        is_openrc(){ return 0; }
        mkdir -p "$(dirname "$_SYSCTL_FILE")" "$WORK_DIR"
        chmod 700 "$WORK_DIR"
        printf local > "$_SYSCTL_FILE"
        sysctl(){ touch "$WORK_DIR/sysctl-called"; return 42; }
        lifecycle_apply_hosts_patch(){ return 42; }
        if module_xray_install_core; then exit 7; fi
        [[ ! -e $WORK_DIR/sysctl-called ]]
        lifecycle_apply_hosts_patch(){ :; }
        module_xray_install_core
        [[ ! -e $WORK_DIR/sysctl-called && $(<"$_SYSCTL_FILE") == local ]]
        [[ $(stat -c %a "$WORK_DIR") == 700 ]]
    ''')


def test_single_file_builder_check_works_outside_repository_cwd():
    import shutil
    import tempfile

    with tempfile.TemporaryDirectory(prefix="x2g-readonly-build-", dir="/tmp") as temporary:
        checkout = Path(temporary)
        shutil.copytree(ROOT / "src", checkout / "src")
        (checkout / "tools").mkdir()
        shutil.copy2(ROOT / "tools" / "build-single-file.sh", checkout / "tools" / "build-single-file.sh")
        shutil.copy2(SCRIPT, checkout / "xray_2go.sh")
        for path in checkout.rglob("*"):
            path.chmod(0o555 if path.is_dir() else 0o444)
        checkout.chmod(0o555)

        def drop_privileges():
            os.setgroups([])
            os.setgid(65534)
            os.setuid(65534)

        try:
            cp = subprocess.run(
                ["bash", str(checkout / "tools" / "build-single-file.sh"), "--check"],
                cwd="/",
                env={**os.environ, "BASH_ENV": "", "TMPDIR": "/tmp"},
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=20,
                check=False,
                preexec_fn=drop_privileges if os.geteuid() == 0 else None,
            )
            assert_true(cp.returncode == 0, f"single-file check failed on read-only checkout: {cp.stdout}")
            assert_true(
                (checkout / "xray_2go.sh").read_bytes() == SCRIPT.read_bytes(),
                "read-only check changed the release artifact",
            )
        finally:
            for path in checkout.rglob("*"):
                path.chmod(0o755 if path.is_dir() else 0o644)
            checkout.chmod(0o700)


def test_single_file_builder_detects_stale_output_and_rebuilds():
    import shutil
    import tempfile

    builder = ROOT / "tools" / "build-single-file.sh"
    with tempfile.TemporaryDirectory(prefix="x2g-build-") as temporary:
        checkout = Path(temporary)
        shutil.copytree(ROOT / "src", checkout / "src")
        (checkout / "tools").mkdir()
        shutil.copy2(builder, checkout / "tools" / builder.name)
        shutil.copy2(SCRIPT, checkout / SCRIPT.name)
        module = checkout / "src" / "00_bootstrap.sh"
        module.write_text(module.read_text(encoding="utf-8") + "# build fixture\n", encoding="utf-8")
        artifact_before = (checkout / SCRIPT.name).read_bytes()
        stale = subprocess.run(
            ["bash", str(checkout / "tools" / builder.name), "--check"],
            cwd="/",
            env={**os.environ, "BASH_ENV": ""},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(stale.returncode == 1, f"stale artifact was accepted: {stale.stdout}")
        assert_true((checkout / SCRIPT.name).read_bytes() == artifact_before, "check mode modified the artifact")
        build = subprocess.run(
            ["bash", str(checkout / "tools" / builder.name)],
            cwd="/",
            env={**os.environ, "BASH_ENV": ""},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(build.returncode == 0, f"build failed: {build.stdout}")
        check = subprocess.run(
            ["bash", str(checkout / "tools" / builder.name), "--check"],
            cwd="/",
            env={**os.environ, "BASH_ENV": ""},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(check.returncode == 0, f"rebuilt artifact failed check: {check.stdout}")
        assert_true(
            not list(checkout.glob(".xray_2go.sh.*")),
            "builder left temporary files",
        )
        (checkout / "src" / "unlisted.sh").write_text("# unlisted\n", encoding="utf-8")
        unlisted = subprocess.run(
            ["bash", str(checkout / "tools" / builder.name), "--check"],
            cwd="/",
            env={**os.environ, "BASH_ENV": ""},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(unlisted.returncode == 1, f"unlisted source module was accepted: {unlisted.stdout}")
        (checkout / "src" / "unlisted.sh").unlink()
        (checkout / "src" / ".hidden.sh").write_text("# hidden unlisted\\n", encoding="utf-8")
        hidden = subprocess.run(
            ["bash", str(checkout / "tools" / builder.name), "--check"],
            cwd="/",
            env={**os.environ, "BASH_ENV": ""},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(hidden.returncode == 1, f"hidden source module was accepted: {hidden.stdout}")


def test_generated_script_help_runs_without_development_sources():
    import shutil
    import tempfile

    with tempfile.TemporaryDirectory(prefix="x2g-artifact-") as temporary:
        artifact = Path(temporary) / "xray_2go.sh"
        shutil.copy2(SCRIPT, artifact)
        cp = subprocess.run(
            ["bash", str(artifact), "--help"],
            cwd="/",
            env={**os.environ, "BASH_ENV": ""},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=False,
        )
        assert_true(cp.returncode == 0, f"standalone artifact failed: {cp.stdout}")
        assert_true("xray2go" in cp.stdout.lower(), "standalone artifact did not show its CLI")


# Column-zero definitions include the callbacks in the generated plugin templates.
_SHELL_FUNCTION = re.compile(r"^([A-Za-z_]\w*)\(\)[ \t]*[{(]", re.MULTILINE)
_SHELL_VARIABLE = re.compile(r"^(?:readonly[ \t]+)?(_[A-Z][A-Z0-9_]*)=", re.MULTILINE)


def _assert_source_owners(functions, variables=None):
    from collections import Counter

    modules = {p.name: p.read_text(encoding="utf-8") for p in (ROOT / "src").glob("*.sh")}
    for pattern, expected in ((_SHELL_FUNCTION, functions), (_SHELL_VARIABLE, variables or {})):
        if not expected:
            continue
        owners = {}
        for module, source in modules.items():
            for name in pattern.findall(source):
                owners.setdefault(name, []).append(module)
        counts = Counter(pattern.findall(TEXT))
        for module, names in expected.items():
            for name in names:
                actual = owners.get(name, [])
                assert_true(actual == [module], f"{name} owner is {actual}, expected {module}")
                assert_true(counts[name] == 1, f"{name} occurs {counts[name]} times in release")


def test_validation_helpers_have_one_development_source_owner():
    helpers = {
        "_edge_json_numbers_valid", "_edge_read_strict_json_object", "_edge_scheme",
        "_edge_utf8_valid", "cf_edge_port_valid", "ss2022_key_bytes", "ss2022_method_is_valid",
        "trojan_password_is_valid", "val_argo_auth_state", "val_argo_token", "val_domain",
        "val_listen_addr", "val_path", "val_plugin_name", "val_port", "val_ss2022_key",
        "val_ss2022_method", "val_trojan_password", "val_uuid",
    }
    helpers.update(name for name in _SHELL_FUNCTION.findall(TEXT)
                   if name.startswith("val_") or name.endswith("_is_valid"))
    _assert_source_owners({"03_validation.sh": helpers})


def test_state_store_has_one_development_source_owner():
    state_functions = {
        "st_get",
        "st_set",
        "xpad_of",
        "port_of",
        "_st_persist_inner",
        "_managed_certificate_domains",
        "_st_track_managed_certificates",
        "st_persist",
        "_st_normalize_schema",
        "_st_read_object",
        "_st_restore_backup",
        "_st_offer_recovery",
        "_st_read_optional_disk_state",
        "_st_check_disk_state",
        "_st_refresh_transaction_state",
        "st_init",
    }
    variables = {
        "_G_STATE", "_G_STATE_DISK", "_G_STATE_BASE", "_CFORIGIN_ISSUE", "_VLQUIC_ISSUE", "_STATE_DEFAULT",
    }
    _assert_source_owners({"04_state_store.sh": state_functions}, {"04_state_store.sh": variables})


def test_service_plan_file_lock_commit_and_hint_owners_are_separated():
    owners = {
        "03_atomic_files_and_locks.sh": {
            "atomic_write", "_secret_unchanged", "_atomic_backup",
            "atomic_write_with_backup", "atomic_write_secret",
            "atomic_write_secret_with_backup", "_transaction_lock_acquire",
            "_transaction_lock_release", "_deployment_lock_in_scope", "with_lock",
        },
        "05_service_plan.sh": {
            "_edge_port", "_edge_resolve_service_plan", "_argo_service_plan",
            "_argo_xhttp_split_active",
        },
        "10_transactions.sh": {"_commit_port_change_inner", "_commit_port_change"},
        "16_module_workbench.sh": {
            "_edge_single_port_valid", "_edge_toggle_tls",
            "cforigin_print_cloudflare_hint",
        },
    }
    _assert_source_owners(owners, {"05_service_plan.sh": {"_EDGE_PORT", "_EDGE_PROFILES"}})


def test_plugin_runtime_functions_have_layered_owners():
    owners = {
        "04a_plugin_loader.sh": {
            "_plugin_path_safe", "_plugin_drop_functions", "_plugin_stage_file",
            "plugin_load_all", "plugin_refresh_runtime", "plugin_install_builtins",
            "_plugin_is_managed_builtin", "_plugin_stage_functions",
        },
        "04b_client_renderers.sh": {
            "_enc_generate", "_enc_prepare", "_enc_inbound", "_enc_outbound",
            "_enc_link", "_render_xray", "_outbound_to_mihomo",
            "_enc_enabled", "_enc_link_from_outbound",
            "_render_split_mihomo", "_vless_client_input", "_vless_client_user",
        },
        "04c_plugin_registry.sh": {
            "_plugin_has_capability", "plugin_call", "plugin_filter_links",
            "_plugin_candidates", "plugin_collect_ports_raw", "plugin_collect_links",
            "plugin_collect_inbounds",
            "_plugin_collect_links", "_plugin_collect_module_links", "_plugin_port_rules",
            "_plugin_snapshot_ensure", "_plugin_snapshot_rebuild", "_plugin_snapshot_stamp",
            "_plugin_unchanged_builtin", "plugin_is_loaded",
        },
        "04d_edge_catalog_policy.sh": {
            "_edge_validate", "_edge_node_catalog", "_edge_export_policy",
            "_edge_export_accept", "_edge_nodes",
            "_argo_trojan_secret", "_argo_trojan_uri", "_edge_client_address",
            "_edge_nodes_supported",
        },
    }
    _assert_source_owners(owners, {
        "04b_client_renderers.sh": {"_ENC_CHECK", "_CLIENT_INPUT", "_MIHOMO_XHTTP"},
    })


def test_builtin_protocols_have_one_module_owner_each():
    owners = {
        "05_shared_client_transport.sh": {
            "_argo_xhttp_client_stream", "_argo_xhttp_download_settings",
            "_cforigin_xhttp_client_stream", "_edge_normal_input", "_ff_xhttp_client_stream",
            "_reality_xhttp_client_stream", "_vlquic_xhttp_client_stream", "_ws_heartbeat",
            "_xhttp_client_settings", "_xhttp_client_visible_server_extra",
            "_xhttp_export_vless_outbound", "_xhttp_link", "_xhttp_link_from_outbound",
            "_xhttp_server_extra", "_xhttp_saved_profile",
        },
        "05_reality_site_probe.sh": {
            "_reality_site_port", "_reality_target", "_reality_site_domain",
            "_reality_site_probe",
        },
        "05_builtin_argo.sh": {
            "_argo_xhttp_export_json", "_argo_xhttp_link", "_argo_xhttp_split_inbound",
            "_plg_argo_capabilities", "_plg_argo_enabled", "_plg_argo_inbound", "_plg_argo_link",
            "_plg_argo_ports", "_plg_argo_workpage_edit", "_plugin_write_argo",
        },
        "05_builtin_ff.sh": {
            "_plugin_write_ff", "_plg_ff_enabled", "_plg_ff_ports",
            "_plg_ff_inbound", "_plg_ff_link", "_ff_xhttp_link",
            "_ff_xhttp_export_json", "_plg_ff_capabilities",
        },
        "05_builtin_reality.sh": {
            "_plugin_write_reality", "_plg_reality_enabled", "_plg_reality_ports",
            "_plg_reality_inbound", "_plg_reality_link", "_reality_xhttp_link",
            "_plg_reality_capabilities", "_reality_xhttp_export_json",
        },
        "05_builtin_vltcp.sh": {
            "_plugin_write_vltcp", "_plg_vltcp_enabled", "_plg_vltcp_ports",
            "_plg_vltcp_inbound", "_plg_vltcp_link",
            "_plg_vltcp_capabilities",
        },
        "05_builtin_ss2022.sh": {
            "_plugin_write_ss2022", "_plg_ss2022_enabled", "_plg_ss2022_ports",
            "_plg_ss2022_inbound", "_plg_ss2022_link",
        },
        "05_builtin_socks.sh": {
            "_plugin_write_socks", "_plg_socks_enabled", "_plg_socks_ports",
            "_plg_socks_inbound", "_plg_socks_link",
        },
        "05_builtin_http.sh": {
            "_plugin_write_http", "_plg_http_enabled", "_plg_http_ports",
            "_plg_http_inbound", "_plg_http_link",
        },
        "05_builtin_cforigin.sh": {
            "_plugin_write_cforigin", "_cf_origin_tls_json",
            "_plg_cforigin_workpage_edit", "_plg_cforigin_enabled",
            "_plg_cforigin_ports", "_plg_cforigin_inbound",
            "_plg_cforigin_link", "_cforigin_xhttp_link",
            "_cforigin_xhttp_export_json", "_plg_cforigin_capabilities",
        },
        "05_builtin_vlquic.sh": {
            "_plugin_write_vlquic", "_plg_vlquic_enabled",
            "_plg_vlquic_ports", "_plg_vlquic_inbound",
            "_plg_vlquic_link", "_vlquic_xhttp_link",
            "_plg_vlquic_capabilities", "_vlquic_xhttp_export_json",
        },
    }
    _assert_source_owners(owners)

    # Check the callbacks in each writer's output, independently of the text scan.
    assert_true(len(owners) == 11, "nine protocol plugins and two shared helper groups expected")
    callbacks = set()
    for module, names in owners.items():
        if not module.startswith("05_builtin_"):
            continue
        plugin = module[len("05_builtin_"):-3]
        callbacks.update((plugin, name) for name in names
                         if name.startswith("_plg_") or name == "_cf_origin_tls_json")
    output = run_bash(r"""
        set -e
        source ./xray_2go.sh
        if compgen -A function _plg_ >/dev/null || declare -F _cf_origin_tls_json >/dev/null; then
            exit 1
        fi
        for plugin in argo ff reality vltcp ss2022 socks http cforigin vlquic; do
            (
                source <("_plugin_write_$plugin")
                while read -r _ _ name; do
                    case "$name" in
                        _plg_*|_cf_origin_tls_json) printf '%s %s\n' "$plugin" "$name" ;;
                    esac
                done < <(declare -F)
            )
        done
    """)
    actual = {tuple(line.split()) for line in output.splitlines()}
    assert_true(actual == callbacks, f"unexpected template callbacks: {actual ^ callbacks}")


def test_config_crypto_application_and_snapshot_owners_are_separated():
    owners = {
        "09_crypto_material.sh": {
            "crypto_gen_uuid", "crypto_gen_reality_keypair",
            "_crypto_random_hex", "crypto_gen_ss2022_key",
            "crypto_gen_reality_sid", "crypto_gen_trojan_password",
        },
        "09_config_synthesis.sh": {
            "_is_wild_listen", "config_build_inbounds",
            "config_synthesize", "config_print_nodes",
        },
        "09_config_application.sh": {"_config_apply_inner", "config_apply"},
        "10_transactions.sh": {
            "_transaction_collect_artifacts", "_transaction_snapshot_file",
            "_transaction_snapshot_argo_binary", "_transaction_snapshot_files",
        },
    }
    _assert_source_owners(owners)


def test_reality_keypair_state_write_failure_aborts_rotation():
    out = run_bash(r'''
        set -e
        source ./xray_2go.sh
        [[ "$WORK_DIR" == "$X2G_TEST_ROOT"/* ]]
        mkdir -p "$WORK_DIR"
        cat > "$XRAY_BIN" <<'CORE'
#!/bin/bash
[[ $1 == x25519 ]] || exit 1
printf 'Private: %043d\nPublic: %043d\n' 1 2
CORE
        chmod 755 "$XRAY_BIN"
        _G_STATE='{}'
        log_ok() { echo reported-success; }
        crypto_gen_reality_keypair
        jq -e '.reality | (.pvk | length) == 43 and (.pbk | length) == 43' <<< "$_G_STATE" >/dev/null
        st_set() { echo write-rejected; return 1; }
        _module_save_fields_inner() { echo sid-saved; }
        if _module_reality_regenerate_keys_inner; then echo accepted; else echo aborted; fi
    ''')
    assert out.splitlines() == ["reported-success", "write-rejected", "aborted"], out


def test_service_and_transaction_modules_have_single_responsibility_owners():
    owners = {
        "06_firewall.sh": {
            "fw_desired_rules",
            "_fw_read_managed_rules", "_fw_mark_rule", "_fw_unmark_rule",
            "_fw_has_nftables", "_fw_select_backend", "_fw_nft_handles",
            "_fw_rule_state", "_fw_nft_remove_empty", "_fw_change_backend",
            "_fw_state_matches", "_fw_apply_step", "_fw_ledger_snapshot_state",
            "_fw_restore_removed_rule_record", "_fw_undo_step", "_fw_scope_begin",
            "_fw_keep_snapshot", "_fw_finish_standalone", "_fw_run",
            "_fw_open_port_backend", "_fw_open_port_inner", "_fw_open_port",
            "_fw_close_port", "_fw_close_port_inner", "fw_reconcile",
            "_fw_restore_ledger", "_fw_restore_managed_snapshot", "fw_force_cleanup",
        },
        "07_lifecycle.sh": {
            "lifecycle_rollback_sysctl",
            "lifecycle_apply_hosts_patch", "lifecycle_rollback_hosts",
        },
        "08_service_adapters.sh": {
            "svc_exec", "_svc_systemd_inactive_state", "_svc_runtime_state",
            "_svc_systemd_unit_presence", "svc_status", "svc_enabled_state",
            "svc_enabled_status", "svc_is_enabled", "svc_reload_daemon",
            "svc_exec_mut", "_svc_with_lock", "_svc_openrc_confirm_stopped",
            "_svc_write_file", "svc_reload_xray",
            "_svc_remove_units", "_svc_stop_and_disable", "_svc_systemd_apply_enablement",
            "_svc_systemd_enablement_snapshot", "_svc_systemd_set_wants", "_svc_systemd_wants_ours",
        },
        "08_tunnel_runtime.sh": {
            "_standalone_identity", "_standalone_boot_id", "_standalone_status",
            "_argo_temporary", "_argo_quick_log_safe", "_argo_domain",
            "_argo_quick_args", "_argo_quick_template", "_standalone_args",
            "_argo_quick_start",
            "_standalone_service",
        },
        "08_web_service.sh": {
            "_web_binary_snapshot", "_web_prepare_binary", "_web_binary_owned",
            "_web_config", "_svc_tpl_web_systemd", "_svc_tpl_web_openrc",
            "_web_owned", "_web_config_owned", "_web_unit", "_web_snapshot", "_web_start",
            "_web_deb_binary",
        },
        "08_managed_services.sh": {
            "_svc_tpl_xray_systemd", "_svc_tpl_xray_openrc_legacy",
            "_svc_tpl_xray_openrc", "_svc_tpl_tunnel_systemd", "_svc_tpl_tunnel_openrc",
            "_svc_write_argo_env", "_openrc_supervision_available", "svc_apply_xray",
            "svc_apply_tunnel", "svc_restart_xray", "svc_enable_start_verify",
            "_xray_listeners_ready", "svc_verify_health",
        },
        "10_transactions.sh": {
            "_transaction_begin", "_transaction_restore_files", "_transaction_service_snapshot",
            "_transaction_enablement_snapshot", "_transaction_apply_service_enablement",
            "_transaction_restore_service", "_transaction_record_openrc_start",
            "_transaction_restore_openrc_before_files", "_transaction_rollback_stop_standalone",
            "_transaction_rollback",
            "_transaction_end", "_transaction_run", "_transaction_collect_artifacts",
            "_transaction_snapshot_file", "_transaction_snapshot_argo_binary",
            "_transaction_snapshot_files", "_commit_state_and_firewall", "_commit_inner",
            "_commit", "_commit_port_change", "_commit_port_change_inner",
        },
        "11_module_operations.sh": {
            "_module_disable_commit_inner", "_module_disable_commit",
            "_module_enable_commit_inner", "_module_enable_commit",
            "_module_save_fields", "_module_save_fields_inner",
            "_module_update_state_transaction", "_module_update_listen_transaction_inner",
            "_module_update_listen_transaction", "_module_enable_transaction_inner",
            "_module_enable_transaction", "_module_disable_transaction_inner",
            "_module_disable_transaction", "_module_enable_with_state",
            "_module_ff_enable_prepare", "_module_reality_enable_prepare",
            "_ss2022_validate_key_mode", "_ss2022_validate_credentials",
            "_ss2022_prepare_credentials", "_module_ss2022_enable_prepare",
            "_ss2022_disable_state", "_ss2022_select_method",
            "_ss2022_update_credentials", "_module_ss2022_apply_credentials",
            "_module_cforigin_enable_prepare", "_reality_uninstall_prepare",
            "_module_vltcp_uninstall_prepare", "_cforigin_read_transport",
            "_cforigin_save_transport", "_module_cforigin_save_domain",
            "_argo_activate_tunnel",
        },
        "16_module_actions.sh": {
            "module_update_port_action", "module_update_listen_action", "module_ff_enable",
            "module_ff_disable", "module_reality_enable", "module_reality_disable",
            "module_vltcp_enable", "module_vltcp_disable", "module_socks_action",
            "module_socks_enable", "module_socks_disable", "module_ss2022_enable",
            "module_ss2022_disable", "module_ss2022_uninstall", "module_http_action",
            "module_http_enable", "module_http_disable", "module_cforigin_enable",
            "module_cforigin_disable", "module_ff_uninstall", "module_reality_uninstall",
            "module_vltcp_uninstall", "module_socks_uninstall", "module_http_uninstall",
            "module_vlquic_uninstall", "module_cforigin_uninstall",
        },
    }
    _assert_source_owners(owners)


def test_certificate_tunnel_download_and_install_owners_are_separated():
    owners = {
        "12_certificate_integrations.sh": {
            "_cert_prompt_email", "_cert_prompt_secret", "_cert_prompt_file",
            "_tls_cert_config", "cforigin_config_cert", "_cforigin_check_ready",
            "_cforigin_check_origin_tls", "_check_tls_certificate",
            "vlquic_config_cert", "_vlquic_check_ready", "_vlquic_apply_cert",
        },
        "12_certificate_manager.sh": {
            "_cert_runtime_fingerprint", "_cert_resolve_path", "_cert_affected_inbounds",
            "_cert_write_paths", "_cert_check_destination", "_cert_check_impact",
            "_cert_apply_draft", "module_cforigin_update_cert", "_cert_read_draft",
            "_cert_preview", "_cert_submit_draft", "_module_update_certificate",
            "_cert_schedule_status", "module_vlquic_update_cert",
        },
        "15_service_lifecycle.sh": {
            "_install_detect_existing_xray", "_install_check_port_conflicts",
            "module_xray_install_core", "module_xray_uninstall",
            "_uninstall_certificate_domains", "_uninstall_managed_files",
            "_uninstall_service_is_managed", "_uninstall_script_is_managed",
            "_uninstall_pending", "_uninstall_write_pending", "_uninstall_finish_locked",
            "_web_uninstall", "_module_xray_uninstall_locked",
        },
        "14_xray_upgrade.sh": {
            "_xray_health_check", "_xray_latest_tag", "_xray_download_from_mirrors",
            "_xray_binary_tag", "_xray_stage_release", "_xray_upgrade_hash",
            "_xray_upgrade_no_pending_rollback", "_xray_upgrade_check_current",
            "_xray_upgrade_write_record", "_xray_upgrade_note_phase", "_xray_upgrade_cleanup",
            "_xray_upgrade_service_state", "_xray_upgrade_task", "_xray_upgrade_cancel_task",
            "_xray_upgrade_test_config", "_update_wait_for_go", "_xray_upgrade_locked",
            "_xray_upgrade_already_latest_locked", "_core_target", "_core_check",
            "module_xray_upgrade",
            "download_xray",
        },
        "15_script_handoff.sh": {
            "shortcut_is_managed", "_script_candidate_compatible",
            "_script_handoff_candidate_gate", "_install_main_script",
            "module_config_update_shortcut", "_module_config_save_uuid",
            "module_config_update_uuid",
        },
        "14_downloads.sh": {
            "_alpine_download_cloudflared", "download_cloudflared",
        },
        "13_tunnel_integration.sh": {
            "_argo_gen_yml_cred", "_argo_gen_yml_token", "_argo_prepare_fixed_tunnel_from_state",
            "_argo_read_transport", "_argo_sync_apply", "_argo_update_credential", "_argo_version",
            "_module_argo_update_auth_impl", "_module_argo_update_auth_protocol_impl",
            "_module_argo_update_domain_impl", "_module_argo_update_port_inner",
            "_module_argo_update_protocol_impl", "_module_argo_update_trojan_password_impl",
            "argo_apply_fixed_tunnel_from_state", "argo_check_health",
            "module_argo_update_action", "module_argo_update_auth",
            "module_argo_update_auth_protocol", "module_argo_update_domain",
            "module_argo_update_port", "module_argo_update_protocol",
            "module_argo_update_trojan_password",
        },
    }
    owners["13_tunnel_integration.sh"].update(
        name for name in _SHELL_FUNCTION.findall(TEXT)
        if name.startswith(("_module_argo_update_", "module_argo_update_"))
    )
    _assert_source_owners(owners)


def test_workbench_diagnostics_and_cli_owners_are_separated():
    owners = {
        "16_install_wizard.sh": {
            "install_plan_reset_defaults", "install_plan_has_enabled_module",
            "_install_plan_rows", "install_plan_validate", "_install_issue_certs_and_start",
            "install_execute_current_plan", "install_wizard_render", "install_wizard_confirm",
            "install_wizard_require_argo_domain", "install_wizard_require_argo_auth",
            "install_wizard_menu", "install_plan_menu", "module_xray_install", "_quick_deploy",
        },
        "16_node_exports.sh": {
            "module_show_nodes", "module_nodes_show",
            "_menu_node_health", "_menu_nodes_append", "_menu_node_formats", "_menu_nodes", "_menu_nodes_inner",
            "_argo_xhttp_export_mihomo", "_argo_xhttp_mihomo_warn_differences",
        },
        "16_module_workbench.sh": {
            "_workpage_scope", "_workpage_apply", "_workpage_ui_width", "_workpage_ui_table",
            "_workpage_rows", "_workpage_render", "_workpage_action", "_workpage_edit",
            "_workpage_ready", "_workpage", "_workbench_certificates", "_menu_certificates",
            "_edge_single_port_valid", "cforigin_print_cloudflare_hint", "_edge_toggle_tls",
        },
        "16_backup_restore.sh": {"_backup_local", "_restore_local_read", "_restore_local_apply"},
        "17_diagnostics.sh": {
            "_config_listeners", "_doctor", "_doctor_edge_http", "_doctor_listening_ports",
            "_doctor_resources", "_doctor_site_headers", "_doctor_site_listeners",
            "_doctor_transaction_rollbacks",
        },
        "18_cli.sh": {"usage", "parse_args", "cli_install", "cli_dispatch"},
        "18_entrypoint.sh": {"main"},
        "16_xhttp_workbench.sh": {
            "_argo_split_menu", "_argo_split_summary", "_argo_xhttp_check_profile_split",
            "_argo_xhttp_check_split_port", "_argo_xhttp_menu", "_argo_xhttp_render_status",
            "_argo_xhttp_set_profile", "_cforigin_xhttp_menu", "_cforigin_xhttp_render_status",
            "_cforigin_xhttp_set_profile", "_direct_xhttp_menu", "_ff_xhttp_render_status",
            "_ff_xhttp_set_profile", "_reality_xhttp_render_status", "_reality_xhttp_set_profile",
            "_unified_runtime_fn_or_plan", "_vlquic_xhttp_render_status",
            "_vlquic_xhttp_set_profile", "_xhttp_apply_profile", "_xhttp_edit_advanced",
            "_xhttp_edit_common", "_xhttp_edit_field", "_xhttp_legacy_padding",
            "_xhttp_render_status_with_legacy_padding",
            "_xhttp_set_profile", "_xhttp_store_profile", "_xhttp_validate_profile",
            "unified_menu_argo", "unified_menu_cforigin", "unified_menu_freeflow",
            "unified_menu_http", "unified_menu_reality", "unified_menu_socks",
            "unified_menu_ss2022", "unified_menu_vlquic", "unified_menu_vltcp",
        },
        "16_menus_and_workbench.sh": {
            "_menu_argo_sync", "_module_register_actions", "menu", "module_dispatch",
        },
    }
    _assert_source_owners(owners, {"16_backup_restore.sh": {"_LOCAL_BACKUP"}})


def test_transaction_temp_failure_restores_argo_files_before_returning():
    out = run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        mkdir -p "$WORK_DIR"
        printf 'original' > "$WORK_DIR/tunnel.yml"
        before=$_G_STATE
        svc_status() { return 1; }
        _transaction_enablement_snapshot() { printf disabled; }
        _svc_stop_and_disable() { :; }
        _svc_remove_units() { :; }
        _transaction_restore_service() { :; }
        _fw_restore_managed_snapshot() { :; }
        mktemp() {
            case "$*" in
                *'/.tmp_'*) touch "$WORK_DIR/failed"; return 1 ;;
                *) command mktemp "$@" ;;
            esac
        }
        if module_argo_uninstall; then exit 2; fi
        [[ -e $WORK_DIR/failed && $(cat "$WORK_DIR/tunnel.yml") == original ]]
        [[ $_TXN_ACTIVE == 0 && -z $_TXN_DIR && $_G_STATE == "$before" ]]
        echo ROLLED_BACK
    ''')
    assert "ROLLED_BACK" in out


def test_config_status_error_aborts_commit_and_restores_config():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        mkdir -p "$WORK_DIR"
        printf 'original' > "$CONFIG_FILE"
        before=$_G_STATE
        _transaction_enablement_snapshot() { printf disabled; }
        _transaction_restore_service() { :; }
        _fw_restore_managed_snapshot() { :; }
        _plugin_snapshot_ensure() { :; }
        config_synthesize() { printf '{}'; }
        svc_exec() {
            [[ $1 == status ]] || return 99
            if [[ $2 == "$_SVC_XRAY" && $(cat "$CONFIG_FILE") != original ]]; then
                touch "$WORK_DIR/checked"
                return "$status"
            fi
            return 0
        }
        svc_reload_xray() { touch "$WORK_DIR/reloaded"; }
        st_persist() { touch "$WORK_DIR/persisted"; }
        fw_reconcile() { touch "$WORK_DIR/reconciled"; }
        for status in 2 127; do
            if _module_save_fields ff '.ff.enabled=true | .ff.path="/new"'; then exit 2; fi
            [[ -f $WORK_DIR/checked && $(cat "$CONFIG_FILE") == original && $_G_STATE == "$before" ]]
            [[ ! -e $WORK_DIR/reloaded && ! -e $WORK_DIR/persisted && ! -e $WORK_DIR/reconciled ]]
        done
    ''')


def test_config_stopped_and_absent_services_do_not_start_on_apply():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        config_synthesize() { printf '{}'; }
        svc_reload_xray() { touch "$WORK_DIR/reloaded"; }
        for status in 1 3; do
            _svc_runtime_state() { return "$status"; }
            svc_exec() { return "$status"; }
            config_apply
            [[ ! -e $WORK_DIR/reloaded ]]
        done
        config_apply '' force
        [[ -f $WORK_DIR/reloaded ]]
    ''')


def test_service_restart_only_reports_success_and_records_hash_after_health():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        printf '{}' > "$CONFIG_FILE"
        printf 'original' > "$_CONFIG_HASH_FILE"
        svc_apply_xray() { :; }
        svc_reload_daemon() { :; }
        svc_exec_mut() { echo "$1" >> "$WORK_DIR/actions"; }
        svc_verify_health() { return "$health"; }
        log_ok() { touch "$WORK_DIR/success"; }
        health=1
        if svc_restart_xray; then exit 1; fi
        [[ ! -e $WORK_DIR/success && $(cat "$_CONFIG_HASH_FILE") == original ]]
        health=0
        svc_restart_xray
        [[ -e $WORK_DIR/success && $(cat "$_CONFIG_HASH_FILE") != original ]]
        svc_reload_xray
        svc_restart_xray
        [[ $(grep -c '^restart$' "$WORK_DIR/actions") == 3 ]]
    ''')


def test_standalone_reserved_ssh_port_blocks_cli_plan_and_preview():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        plugin_refresh_runtime
        is_standalone() { return 0; }
        SERVER_PORT=29473
        _transaction_run() { touch "$WORK_DIR/deployed"; }
        _port_mgr_in_use_proto() { return 1; }
        parse_args reality -p "$SERVER_PORT"
        if cli_install; then exit 1; fi
        [[ ! -e $WORK_DIR/deployed ]]
        preset_apply_reality_tcp_default 29474
        install_plan_validate
        st_set '.ports.reality=29473'
        if install_plan_validate; then exit 2; fi
        if _workpage_ready reality; then exit 3; fi
        fw_desired_rules() { echo 29473/tcp; }
        if _install_check_port_conflicts preview; then exit 4; fi
        SERVER_PORT=''
        install_plan_validate
    ''')


def test_random_port_fallback_retries_distinct_candidates_without_shuf():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        shuf() { return 127; }
        awk() { printf '20000'; }
        _port_mgr_in_use_proto() {
            [[ $1 == both && $2 -ge 10000 && $2 -le 60000 ]] || return 2
            if [[ ! -e $WORK_DIR/first ]]; then echo "$2" > "$WORK_DIR/first"; fi
            [[ $2 == "$(cat "$WORK_DIR/first")" ]]
        }
        port=$(port_mgr_random_proto both)
        [[ $port != "$(cat "$WORK_DIR/first")" ]]
    ''')


def test_state_read_returns_failure_for_jq_errors_but_not_missing_fields():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        _G_STATE='{"argo":true,"ff":{"enabled":false}}'
        value=$(st_get '.ff.missing')
        [[ -z $value && $(st_get '.ff.enabled') == false ]]
        if value=$(st_get '.argo.edge_address'); then exit 1; fi
        [[ -z $value ]]
        if st_get '.broken['; then exit 2; fi
        if _cert_runtime_fingerprint cforigin; then :; else exit 4; fi
        _G_STATE='{"cforigin":true,"ff":true}'
        if _cert_runtime_fingerprint cforigin; then exit 5; fi
        st_persist() { touch "$X2G_TEST_ROOT/unexpected"; }
        if _module_save_fields_inner ff '.'; then exit 6; fi
        [[ ! -e $X2G_TEST_ROOT/unexpected ]]
        _G_STATE='not-json'
        if st_get '.ff'; then exit 3; fi
    ''')


def test_governance_uuid_lookup_error_never_rotates_existing_identity():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        cp "$STATE_FILE" "$WORK_DIR/original"
        crypto_gen_uuid() { touch "$WORK_DIR/generated"; return 1; }
        st_get() { [[ $1 != .uuid ]] || return 5; }
        if st_init; then exit 1; fi
        _G_STATE_DISK=''
        _G_STATE_BASE=$_G_STATE
        if _st_refresh_transaction_state; then exit 2; fi
        [[ ! -e $WORK_DIR/generated ]]
        cmp "$STATE_FILE" "$WORK_DIR/original"
    """)


def test_governance_install_cannot_skip_invalid_enabled_module_on_query_error():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        plugin_refresh_runtime
        st_set '.argo.enabled=false | .ff.enabled=true | .ff.protocol="invalid_probe" |
                .http.enabled=true | .http.user="test" | .http.pass="test"'
        if install_plan_validate; then exit 1; fi
        st_set '.ff.protocol="ws"'
        install_plan_validate
        eval "$(declare -f st_get | sed '1s/st_get/_read_original/')"
        st_get() {
            if [[ $1 == *enabled* ]]; then
                touch "$X2G_TEST_ROOT/query-failed"
                return 5
            fi
            _read_original "$@"
        }
        if install_plan_validate; then exit 2; fi
        [[ -f $X2G_TEST_ROOT/query-failed ]]
        st_get() { _read_original "$@"; }
        jq() { return 5; }
        if install_plan_validate; then exit 3; fi
    """)


def test_governance_install_cannot_omit_certificate_snapshot_on_enabled_query_error():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        _CFORIGIN_ISSUE=(issue fixture origin.example.org)
        install_plan_validate() { :; }
        _transaction_run() { touch "$X2G_TEST_ROOT/transaction-started"; }
        eval "$(declare -f st_get | sed '1s/st_get/_read_original/')"
        st_get() { [[ $1 != '.cforigin.enabled' ]] || return 5; _read_original "$@"; }
        if install_execute_current_plan; then exit 1; fi
        [[ ! -e $X2G_TEST_ROOT/transaction-started ]]
    """)


def test_governance_hup_rolls_back_before_state_commit():
    with XraySandbox() as box:
        env = box.environment()
        env.pop("BASH_ENV", None)
        cp = subprocess.run(["bash", "--noprofile", "--norc", "-c", r"""
            source ./xray_2go.sh
            st_init || exit 1
            mkdir -p "$WORK_DIR"
            printf original > "$CONFIG_FILE"
            _transaction_enablement_snapshot() { printf disabled; }
            _transaction_restore_service() { :; }
            _fw_restore_managed_snapshot() { :; }
            _plugin_snapshot_ensure() { :; }
            config_synthesize() { printf '{}'; }
            svc_exec() { [[ $1 == status ]]; }
            svc_exec_mut() { return 1; }
            svc_reload_xray() { :; }
            fw_reconcile() { return 1; }
            st_persist() {
                [[ $(<"$CONFIG_FILE") == '{}' ]] || exit 3
                touch "$X2G_TEST_ROOT/window"
                kill -HUP "$BASHPID"
                return 1
            }
            _module_save_fields ff '.ff.enabled=true | .ff.path="/new"'
        """], cwd=ROOT, env=env, start_new_session=True, capture_output=True, timeout=15, check=False)
        assert (box.root / "window").exists()
        assert (box.root / "etc/xray2go/config.json").read_text() == "original"
        assert cp.returncode == 129


def test_governance_hup_after_script_handoff_rolls_back():
    with XraySandbox() as box:
        env = box.environment()
        env.pop("BASH_ENV", None)
        cp = subprocess.run(["bash", "--noprofile", "--norc", "-c", r"""
            source ./xray_2go.sh
            set -e
            st_init
            mkdir -p "$WORK_DIR"
            exec 9>"$_LOCK_FILE"
            flock -x 9
            _TXN_LOCK_FD=9 _TXN_LOCK_BORROWED=1
            _script_handoff_candidate_gate "$X2G_TEST_ROOT" 0
            [[ -f $X2G_TEST_ROOT/ready ]]
            printf original > "$CONFIG_FILE"
            svc_status() { return 1; }
            svc_enabled_state() { printf disabled; }
            _transaction_begin
            printf changed > "$CONFIG_FILE"
            kill -HUP "$BASHPID"
            exit 42
        """], cwd=ROOT, env=env, start_new_session=True, capture_output=True, timeout=15, check=False)
        assert cp.returncode == 129, cp.returncode
        assert (box.root / "etc/xray2go/config.json").read_text() == "original"


def test_governance_exit_during_transaction_restores_published_config():
    with XraySandbox() as box:
        env = box.environment()
        env.pop("BASH_ENV", None)
        cp = subprocess.run(["bash", "--noprofile", "--norc", "-c", r"""
            source ./xray_2go.sh
            st_init || exit 1
            mkdir -p "$WORK_DIR"
            printf original > "$CONFIG_FILE"
            _transaction_enablement_snapshot() { printf disabled; }
            svc_status() { return 1; }
            _fw_scope_begin() { :; }
            _transaction_begin || exit 2
            printf changed > "$CONFIG_FILE"
            exit 41
        """], cwd=ROOT, env=env, start_new_session=True, capture_output=True, timeout=15, check=False)
        assert cp.returncode == 41, (cp.returncode, cp.stderr)
        assert (box.root / "etc/xray2go/config.json").read_text() == "original"


def test_governance_plugin_refresh_preserves_private_directories():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$PLUGIN_DIR"
        chmod 750 "$WORK_DIR"
        chmod 700 "$PLUGIN_DIR"
        plugin_refresh_runtime
        [[ $(stat -c %a "$WORK_DIR") == 750 && $(stat -c %a "$PLUGIN_DIR") == 700 ]]
    """)


def test_edge_cforigin_catalog_does_not_evaluate_argo_split():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.cforigin.enabled=true | .cforigin.domain="origin.example.org" |
                .cforigin.edge_address="198.51.100.8" | .argo.enabled=false'
        plan=$(_edge_resolve_service_plan cforigin <<<"$_G_STATE")
        _argo_xhttp_split_active() { touch "$X2G_TEST_ROOT/incorrect-split-check"; return 0; }
        _edge_node_catalog "$plan" >/dev/null
        [[ ! -e $X2G_TEST_ROOT/incorrect-split-check ]]
    """)


def test_governance_encrypted_enabled_output_never_becomes_exported_node():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        _PLUGIN_REGISTRY=(fixture)
        _plg_fixture_capabilities() { printf 'encryption\n'; }
        _plg_fixture_link() { :; }
        _plg_fixture_enabled() { printf 'fixture://status\n'; return 0; }
        _enc_enabled() { return 0; }
        _enc_link() { printf 'fixture://actual\n'; }
        [[ $(plugin_collect_links fixture) == 'fixture://actual' ]]
        [[ $(plugin_collect_links) == 'fixture://actual' ]]
    """)



def test_governance_external_enabled_output_never_becomes_exported_node():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        _PLUGIN_REGISTRY=(fixture)
        _plg_fixture_enabled() { printf 'true\n'; return 0; }
        _plg_fixture_link() { printf 'fixture://valid\n'; }
        [[ $(plugin_collect_links fixture) == 'fixture://valid' ]]
        [[ $(plugin_collect_links) == 'fixture://valid' ]]
        [[ -z $(install_plan_has_enabled_module) ]]
    """)


def test_governance_disabled_plugin_never_emits_links():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        _PLUGIN_REGISTRY=(dummy)
        _plg_dummy_enabled() { return 1; }
        _plg_dummy_ports() { :; }
        _plg_dummy_inbound() { :; }
        _plg_dummy_link() { touch "$X2G_TEST_ROOT/called"; echo 'dummy://test'; }
        [[ -z $(_plugin_collect_links) && -z $(_plugin_collect_links dummy) ]]
        [[ ! -e $X2G_TEST_ROOT/called ]]
        _plg_dummy_enabled() { return 0; }
        [[ $(_plugin_collect_links) == dummy://test ]]
    """)


def test_governance_preflight_failure_allows_recovery_before_uninstall_only():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$_CERT_DIR"
        printf bad >"$STATE_FILE"
        printf '{}' >"$STATE_FILE.bak"
        _uninstall_service_is_managed() { exit 99; }
        if _module_xray_uninstall_locked; then exit 1; fi
        [[ ! -e $_UNINSTALL_PENDING ]]
        _st_restore_backup "$STATE_FILE.bak"
        printf bad >"$STATE_FILE"
        _uninstall_write_pending
        if _module_xray_uninstall_locked; then exit 2; fi
        [[ -f $_UNINSTALL_PENDING ]]
        if _st_restore_backup "$STATE_FILE.bak"; then exit 3; fi
    """)


def test_m15_secret_transport():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        set -e
        st_init
        plugin_refresh_runtime
        platform_get_realip() { echo 192.0.2.10; }
        secret='m15Sensitive+#"中文'
        prompt_secret() { printf -v "$2" '%s' "$secret"; }
        export REAL_JQ=$(type -P jq)
        cat > "$X2G_TEST_ROOT/jq" <<'WRAPPER'
#!/usr/bin/env bash
for arg; do
    case $arg in
        *Sensitive*|*b0c1d2e3-f456-4789-9123-0123456789ab*) echo hit >> "$X2G_TEST_ROOT/hits" ;;
    esac
done
exec "$REAL_JQ" "$@"
WRAPPER
        chmod 700 "$X2G_TEST_ROOT/jq"
        PATH=$X2G_TEST_ROOT:$PATH
        st_set '.uuid=$u | .argo.enabled=false | .vltcp.enabled=true | .http.enabled=true | .socks.enabled=true' \
            --arg u b0c1d2e3-f456-4789-9123-0123456789ab
        install_plan_http_update_pass
        install_plan_socks_update_pass
        config_synthesize > "$WORK_DIR/result.json"
        jq -e '[.inbounds[] | select(.protocol=="http" or .protocol=="socks") |
            (.settings.users // .settings.accounts) | length==1 and .[0].user=="xray2go"] |
            length==2 and all' "$WORK_DIR/result.json" >/dev/null
        passes=$(jq -r '.inbounds[] | if .protocol=="http" then .settings.users[0].pass elif .protocol=="socks" then .settings.accounts[0].pass else empty end' "$WORK_DIR/result.json")
        [[ $passes == "$secret"$'\n'"$secret" ]]
        links=$(plugin_collect_links)
        encoded=$(urlencode_path "$secret")
        [[ $links == *"$encoded"* && $links == *'socks://'* ]]
        if val_uuid $secret; then exit 4; fi
        if [[ -s $X2G_TEST_ROOT/hits ]]; then echo argv-hit; fi
    """)
    assert cp.returncode == 0
    assert "argv-hit" not in cp.stdout
    assert "m15Sensitive" not in cp.stdout


def test_m15_secret_transport_keeps_newlines_and_propagates_errors():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        pass=$'quote"\nline\n'
        st_set '.http.pass=$p | .http.user=$u' --arg p "$pass" --arg u 'a b'
        jq -e '.http.pass=="quote\"\nline\n" and .http.user=="a b"' <<< "$_G_STATE" >/dev/null
        old=$_G_STATE
        if st_set '.http.pass=$p' --arg p bad --argjson x '{'; then exit 2; fi
        [[ $old == "$_G_STATE" ]]
    """)


def test_m15_restore_normalizes_disk_without_backing_up_draft():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        st_set 'del(.ports.ss2022) | .ports.vltcp=1234'
        st_persist
        st_init
        st_set '.ports.vltcp=9999'
        _backup_local
        [[ $(port_of vltcp) == 9999 ]]
        _restore_local_read
        [[ $(port_of vltcp) == 1234 && $(port_of ss2022) == 8388 ]]
        jq -e '.ports.ss2022==null' "$STATE_FILE" >/dev/null
        snapshot=$(cat "$_LOCAL_BACKUP")
        st_set '.ports.vltcp=65536'
        st_persist
        if _backup_local; then exit 2; fi
        [[ $(cat "$_LOCAL_BACKUP") == "$snapshot" ]]
    """)
    assert cp.returncode == 0, cp.stdout


def test_m15_restore_tunnel_updates_local_origin_and_preserves_stopped():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR" "${XRAY_BIN%/*}"
        touch "$XRAY_BIN"
        chmod 700 "$XRAY_BIN"
        st_init
        st_set '.argo.domain="t.example.org" | .argo.enabled=true | .ports.argo=17801'
        st_persist
        _backup_local
        st_set '.ports.argo=17802'
        st_persist
        printf '{"TunnelID":"fixture123"}' > "$WORK_DIR/tunnel.json"
        _argo_gen_yml_cred t.example.org fixture123 "$WORK_DIR/tunnel.json"
        _uninstall_service_is_managed() { [[ $(port_of argo) == 17802 ]]; }
        svc_exec_mut() { exit 99; }
        svc_apply_tunnel() { exit 98; }
        config_apply() { [[ $(port_of argo) == 17801 ]]; }
        _commit_state_and_firewall() { st_persist; }
        _TXN_PRE_TUNNEL_ACTIVE=0
        _restore_local_apply
        grep -q 'localhost:17801$' "$WORK_DIR/tunnel.yml"
        [[ $(jq .ports.argo "$STATE_FILE") == 17801 ]]
        st_set '.ports.argo=17802 | .argo.token="synthetic"'
        if _restore_local_apply; then exit 2; fi
    """)
    assert cp.returncode == 0, cp.stdout


def test_m15_restore_temporary_and_active_tunnel():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR" "${XRAY_BIN%/*}"
        touch "$XRAY_BIN"
        chmod 700 "$XRAY_BIN"
        st_init
        st_set '.argo.mode="temporary" | .argo.enabled=true | .ports.argo=17801'
        st_persist
        _backup_local
        st_set '.ports.argo=17802'
        _TXN_PRE_TUNNEL_ACTIVE=1
        _uninstall_service_is_managed() { [[ $(port_of argo) == 17802 ]]; }
        svc_exec_mut() { exit 99; }
        svc_apply_tunnel() { [[ $(port_of argo) == 17801 ]] && echo template >> "$WORK_DIR/order"; }
        svc_reload_daemon() { echo reload >> "$WORK_DIR/order"; }
        config_apply() { echo apply >> "$WORK_DIR/order"; }
        _argo_activate_tunnel() { [[ $1 == restart ]] && echo restart >> "$WORK_DIR/order"; }
        _commit_state_and_firewall() { echo commit >> "$WORK_DIR/order"; }
        _restore_local_apply
        [[ $(cat "$WORK_DIR/order") == $'template\nreload\napply\nrestart\ncommit' ]]
    """)
    assert cp.returncode == 0, cp.stdout


def test_m15_cf_zone_authorization_is_not_in_argv():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        curl() {
            [[ $* != *fixtureSecret* ]] || return 42
            local header
            IFS= read -r header
            [[ $header == 'Authorization: Bearer fixtureSecret' ]] || return 43
            printf '%s\n200' '{"success":true,"result":[{"id":"fixture","name":"example.org"}]}'
        }
        [[ $(acme_cf_find_zone example.org fixtureSecret) == fixture ]]
    """)


def test_m15_session_retry_recovery_selection():
    with XraySandbox() as sandbox:
        pages = _console_pty(sandbox, r'''
source ./xray_2go.sh
mkdir -p "$WORK_DIR"
printf '{}' > "$STATE_FILE.bak"
printf '{' > "$STATE_FILE"
_st_offer_recovery || exit 1
_st_read_object "$STATE_FILE" >/dev/null || exit 1
        ''', [('回车退出）: ', '7'), ('回车退出）: ', '1')])
    assert '无效' in pages[1]


def test_m15_session_exit_only_after_complete_uninstall():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        _G_INIT_SYS=standalone
        _menu_collect_status() { _MENU_STATE=running; }
        _menu_render() { ((views+=1)); }
        _pause() { :; }
        _module_xray_uninstall_locked() { return "$result"; }
        prompt() { printf -v "$2" %s "${answers[i++]}"; }
        for mode in cancel success failure; do
            result=0 i=0 views=0
            answers=(3 5 y 0)
            case $mode in cancel) answers[2]=n ;; failure) result=1 ;; esac
            menu
            if [[ $mode == success ]]; then [[ $views == 1 ]]; else [[ $views == 2 ]]; fi
        done
    """)
    assert "再次执行 u" not in TEXT


def test_m15_service_doctor_tunnel_and_unknown_platform():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init >/dev/null
        st_set '.argo.enabled=true | .argo.mode="fixed" | .argo.domain="t.example.org"'
        st_persist
        platform_detect_init() { return "$platform"; }
        _doctor_resources() { :; }
        _doctor_edge_http() { :; }
        _config_listeners() { echo '443 tcp'; }
        _port_mgr_probe() { :; }
        _xray_upgrade_test_config() { :; }
        svc_status() { if [[ $1 == "$_SVC_TUNNEL" ]]; then return 1; fi; }
        platform=1 rc=0
        out=$(_doctor) || rc=$?
        [[ $rc == 2 && $out == *未确认* && $out != *服务未运行* ]]
        platform=0 rc=0
        out=$(_doctor) || rc=$?
        [[ $rc == 1 && $out == *Tunnel*未运行* ]]
        st_set '.argo.enabled=false'
        st_persist
        _doctor
    """)


def test_m15_service_prevent_last_inbound_removal():
    out = run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init >/dev/null
        config_build_inbounds() { echo '[]'; }
        _edge_validate() { :; }
        if _config_apply_inner; then exit 9; fi
        [[ ! -e $CONFIG_FILE ]]
    """)
    assert '至少一个入站' in out


def test_m15_service_stopped_save_feedback():
    out = run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init >/dev/null
        config_synthesize() { echo '{"inbounds":[{"port":1234}]}'; }
        svc_reload_xray() { echo unexpected; return 1; }
        _svc_runtime_state() { return 1; }
        _config_apply_inner
    """)
    assert "未重载" in out and "unexpected" not in out


def test_m15_draft_retry_after_rollback():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=false|.vltcp.enabled=true'
        before=$_G_STATE
        prompt(){ IFS= read -r "$2"; }
        _manage_module_entry_check(){ :; }
        n=0
        _transaction_run(){
            ((n+=1))
            [[ $(port_of vltcp) == 24680 ]] || return 12
            if ((n==1)); then _G_STATE=$before; _workpage_rolled_back=1; return 41; fi
            return 0
        }
        _workpage vltcp runtime <<< $'2\n24680\n\ny\n\n0'
        [[ $n == 2 && $(port_of vltcp) == 24680 ]]
        _install_check_port_conflicts(){ :; }
        install_execute_current_plan(){
            ((n+=1))
            [[ $(port_of reality) == 34567 ]] || return 12
            if ((n==3)); then _G_STATE=$before; _workpage_rolled_back=1; return 31; fi
            return 0
        }
        port_mgr_in_use(){ return 1; }
        _quick_deploy reality <<< $'3\n34567\n\ny\n\n'
        [[ $n == 4 && $(port_of reality) == 34567 ]]
    """)


def test_m15_draft_exit_and_reset_failure():
    out = run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        _CFORIGIN_ISSUE=(keep)
        st_get(){ return 7; }
        prompt(){ IFS= read -r "$2"; }
        _pause(){ :; }
        install_plan_render_summary(){ :; }
        install_plan_menu <<< $'9\n0'
        [[ ${_CFORIGIN_ISSUE[0]} == keep ]]
    """)
    assert "重置失败" in out and "已重置" not in out


def test_m15_node_authority_and_choice():
    from urllib.parse import urlsplit

    out = run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init >/dev/null
        plugin_refresh_runtime >/dev/null
        st_set '.http.enabled=true | .socks.enabled=true | .vltcp.enabled=true |
            .vltcp.listen="2001:db8::42" | .http.listen="127.0.0.1" | .socks.listen="::1"'
        platform_get_realip(){ echo 192.0.2.10; }
        _plg_http_link
        _plg_socks_link
        _plg_vltcp_link
        st_set '.http.listen="0.0.0.0"'
        _plg_http_link
        platform_get_realip(){ return 1; }
        [[ -z $(_plg_http_link 2>/dev/null) ]]
        _node_names=(alpha beta)
        _node_inputs=('' '')
        _node_kinds=(link link)
        _node_links=(first-link second-link)
        _pause(){ :; }
        _menu_node_formats 1
    """)
    links = [urlsplit(line) for line in out.splitlines() if line.startswith(("http://","socks://","vless://"))]
    assert [(link.hostname, link.port) for link in links] == [
        ("127.0.0.1", 1081), ("::1", 1080), ("2001:db8::42", 1234), ("192.0.2.10", 1081)]
    assert "beta" in out and "second-link" in out and "first-link" not in out


def test_m15_node_edge_consent_identifies_target():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        prompt(){ [[ $1 == *"$module"* && $1 == *"$host"* ]] || return 1; printf -v "$2" y; }
        for module in argo cforigin; do
            host=$module.example.org
            _edge_export_accept menu "$module" 80 confirm plaintext_vless "$host"
            if _edge_export_accept batch "$module" 80 confirm plaintext_vless "$host"; then exit 1; fi
        done
    """)


def test_m15_page_batch_and_query_failure():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.argo.enabled=false|.vltcp.enabled=true|.http.enabled=true|.http.user="PrivateUser"'
        _MENU_STATE=stopped
        prompt(){ printf -v "$2" 0; }
        mkdir -p "$WORK_DIR"
        jq(){ echo x >> "$WORK_DIR/count"; command jq "$@"; }
        for page in _menu_render _menu_inbounds; do
            : > "$WORK_DIR/count"
            out=$("$page")
            [[ $out == *VLESS-TCP*1234* && $out != *PrivateUser* ]]
            (( $(wc -l < "$WORK_DIR/count") <= 5 ))
        done
        jq(){ return 7; }
        for page in _menu_render _menu_inbounds; do
            out=$("$page" 2>&1) || :
            [[ $out == *无法读取* && $out != *未启用* ]]
        done
    """)


def test_m15_page_color_and_no_terminal():
    for opt in ("export NO_COLOR=1", "export TERM=dumb"):
        cp = run_bash_result(opt + r"""
            source ./xray_2go.sh
            log_info sample
            _uninstall_pending(){ return 0; }
            main
        """)
        assert cp.returncode != 0 and "终端" in cp.stdout
        assert "/dev/tty" not in cp.stdout and "\033" not in cp.stdout


def test_m15_nested_headers_stay_in_payload():
    cp = run_bash_result(r"""
        source ./xray_2go.sh
        set -e
        st_init
        plugin_refresh_runtime
        marker=m15PrivateHeader
        jq(){
            for arg; do
                if [[ $arg == *"$marker"* ]]; then echo hit >> "$WORK_DIR/hits"; fi
            done
            command jq "$@"
        }
        st_set '.cforigin.enabled=true | .cforigin.domain="edge.example.org" |
            .cforigin.origin_tls=false | .cforigin.protocol="xhttp" | .cforigin.xhttp.server.headers.Authorization=$h' --arg h "$marker"
        reply=$(_plg_cforigin_inbound)
        [[ $reply == *"$marker"* ]]
        _xhttp_render_status_with_legacy_padding cforigin
        [[ ! -s $WORK_DIR/hits ]]
    """)
    assert cp.returncode == 0
    assert "m15PrivateHeader" not in cp.stdout


def test_m15_plugin_refresh_and_plan_cost():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        plugin_refresh_runtime
        basename(){ echo bad >> "$WORK_DIR/basename"; command basename "$@"; }
        plugin_refresh_runtime
        jq(){ echo jq >> "$WORK_DIR/calls"; command jq "$@"; }
        _edge_resolve_service_plan argo <<< "$_G_STATE" >/dev/null
        [[ $(wc -l < "$WORK_DIR/calls") == 1 ]]
        [[ ! -e $WORK_DIR/basename ]]
        if _edge_resolve_service_plan argo <<< "$_G_STATE {}" >/dev/null; then exit 31; fi
    """)


def test_m15_workpage_disable_is_draft_only():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        prompt(){ printf -v "$2" y; }
        for id in argo ff reality vltcp http socks vlquic cforigin; do
            st_set '.[$m].enabled=true | .ff.protocol="ws"' --arg m "$id"
            _workpage_edit "$id" d
            [[ $(st_get '.[$m].enabled' --arg m "$id") == false && ! -e $STATE_FILE ]]
        done
    """)


def test_m15_wildcard_ipv6_uri_has_single_bracket_pair():
    from urllib.parse import urlsplit

    out = run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init >/dev/null
        plugin_refresh_runtime >/dev/null
        st_set '.http.enabled=true | .socks.enabled=true | .vltcp.enabled=true |
            .http.listen="0.0.0.0" | .socks.listen="::" | .vltcp.listen="0.0.0.0"'
        platform_get_realip(){ echo '[2001:db8::10]'; }
        _plg_http_link
        _plg_socks_link
        _plg_vltcp_link
    """)
    links = [urlsplit(line) for line in out.splitlines()
             if line.startswith(("http://", "socks://", "vless://"))]
    assert len(links) == 3, out
    assert {(link.hostname, link.port) for link in links} == {
        ("2001:db8::10", 1080), ("2001:db8::10", 1081), ("2001:db8::10", 1234)
    }


def test_m15_retry_preserves_fields_completed_by_readiness_prompt():
    source = (ROOT / "src/16_module_workbench.sh").read_text(encoding="utf-8")
    workpage = source.split("\n_workpage() {", 1)[1].split("\n_workpage_")[0]
    ready = workpage.index('_workpage_ready "$_id" || continue')
    snapshot = workpage.index("_previous=$_G_STATE", ready)
    assert snapshot > ready, "retry snapshot must include readiness-prompt edits"


def test_m15_backup_rejects_unrestorable_empty_inbounds():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        st_set '.vltcp.enabled=true'
        st_persist
        _backup_local
        previous=$(cat "$_LOCAL_BACKUP")
        st_set 'reduce ["argo","ff","reality","vltcp","vlquic","cforigin","socks","http","ss2022"][] as $m (. ; .[$m].enabled=false)'
        st_persist
        if _backup_local; then exit 2; fi
        [[ $(cat "$_LOCAL_BACKUP") == "$previous" ]]
    """)


def test_m15_backup_and_apply_reject_null_external_inbound():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.vltcp.enabled=true'
        st_persist
        _backup_local
        cp "$_LOCAL_BACKUP" "$TMPDIR/previous"
        st_set 'reduce ["argo","ff","reality","vltcp","vlquic","cforigin","socks","http","ss2022"][] as $m (. ; .[$m].enabled=false)'
        st_persist
        cat > "$PLUGIN_DIR/fixture.sh" <<'PLUGIN'
_plg_fixture_enabled(){ [[ $fixture_mode == valid ]]; }
_plg_fixture_ports(){ if _plg_fixture_enabled; then echo 28877; fi; }
_plg_fixture_link(){ :; }
_plg_fixture_inbound(){
    case $fixture_mode in
        null) echo null ;;
        valid) echo '{"listen":"127.0.0.1","port":28877,"protocol":"socks","settings":{"auth":"noauth"}}' ;;
    esac
}
PLUGIN
        fixture_mode=null
        plugin_refresh_runtime >/dev/null
        if plugin_call fixture enabled; then exit 2; fi
        inbounds=$(config_build_inbounds)
        jq -e '. == [null]' <<< "$inbounds" >/dev/null
        if _backup_local; then exit 3; fi
        cmp -s "$TMPDIR/previous" "$_LOCAL_BACKUP"
        if config_synthesize apply >/dev/null; then exit 4; fi

        fixture_mode=empty
        preview=$(config_synthesize)
        jq -e '.inbounds == []' <<< "$preview" >/dev/null
        if config_synthesize apply >/dev/null; then exit 5; fi

        fixture_mode=valid
        config=$(config_synthesize apply)
        jq -e '.inbounds | length == 1 and .[0].protocol == "socks" and .[0].port == 28877' <<< "$config" >/dev/null
        _backup_local
        jq -e '.state.vltcp.enabled == false' "$_LOCAL_BACKUP" >/dev/null
    """)


def test_m15_old_state_missing_module_still_renders_menus():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        st_set 'del(.vlquic) | del(.ports.vlquic) | .vltcp.enabled=true'
        st_persist
        st_init
        plugin_refresh_runtime >/dev/null
        _MENU_STATE=stopped
        _menu_render >/dev/null
        _menu_inbounds >/dev/null
        [[ $(jq -r '.vlquic.enabled | type' <<< "$_G_STATE") == boolean ]]
        [[ $(jq -r '.ports.vlquic' <<< "$_G_STATE") == 443 ]]
    """)


def test_m15_quick_preset_failure_preserves_custom_install_draft():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.vltcp.enabled=true | .ports.vltcp=4343'
        _CFORIGIN_ISSUE=(keep_cf)
        _VLQUIC_ISSUE=(keep_vl)
        reality_pick_default_tcp_port(){ return 2; }
        if _quick_deploy reality; then exit 2; fi
        [[ $(st_get '.vltcp.enabled') == true ]]
        [[ $(st_get '.ports.vltcp') == 4343 ]]
        [[ ${_CFORIGIN_ISSUE[0]} == keep_cf && ${_VLQUIC_ISSUE[0]} == keep_vl ]]
    """)


def test_m15_backup_rejects_enabled_module_without_generated_inbound():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        st_set '.vltcp.enabled=true'
        st_persist
        _backup_local
        previous=$(cat "$_LOCAL_BACKUP")
        st_set 'reduce ["argo","ff","reality","vltcp","vlquic","cforigin","socks","http","ss2022"][] as $m (. ; .[$m].enabled=false) |
            .reality.enabled=true | .reality.pvk=null | .reality.pbk=null | .reality.sid=null'
        st_persist
        if _backup_local; then exit 2; fi
        [[ $(cat "$_LOCAL_BACKUP") == "$previous" ]]
    """)


def test_m15_state_normalization_rejects_malformed_enabled_without_rewriting_state():
    run_bash(r"""
        source ./xray_2go.sh
        st_init
        _G_STATE=$(jq '.vlquic.enabled="false"' <<< "$_G_STATE")
        before=$_G_STATE
        if _st_normalize_schema; then exit 2; fi
        [[ $_G_STATE == "$before" ]]
    """)


def test_m15_reality_preset_output_failure_restores_custom_draft():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.vltcp.enabled=true | .ports.vltcp=4343'
        _CFORIGIN_ISSUE=(keep_cf "two words" "")
        _VLQUIC_ISSUE=("" keep_vl "tail words")
        before=$(declare -p _G_STATE)
        cf=$(declare -p _CFORIGIN_ISSUE)
        vl=$(declare -p _VLQUIC_ISSUE)
        if preset_apply_reality_tcp_default 2443 >/dev/full 2>&1; then exit 2; fi
        [[ $(declare -p _G_STATE) == "$before" ]]
        [[ $(declare -p _CFORIGIN_ISSUE) == "$cf" ]]
        [[ $(declare -p _VLQUIC_ISSUE) == "$vl" ]]
    """)


def test_m16_cforigin_batch_cost_and_client_fields():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.enabled=false | .cforigin.enabled=true |
            .cforigin.domain="origin.example.org" | .cforigin.edge_address="[2001:db8::4]" |
            .cforigin.protocol="xhttp" | .cforigin.edge_h3=true |
            .cforigin.xhttp={mode:"packet-up",server:{xPaddingBytes:"10-20",headers:{Authorization:"server-only"}},
                client:{xPaddingBytes:"20-30"}}'
        plugin_refresh_runtime
        jq(){ echo call >>"$X2G_TEST_ROOT/count"; command jq "$@"; }
        links=$(plugin_collect_links)
        [[ $links == *"@[2001:db8::4]:443?"* && $links == *'20-30'* && $links != *server-only* ]]
        [[ $links == *'packet-up'* && $links == *'h3'* && $links != *':80?'* ]]
        [[ $(wc -l <"$X2G_TEST_ROOT/count") -le 10 ]]
    """)


def test_m17_plugin_names_are_single_ascii_identifiers():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        for invalid in $'ok\nbad' $'ok\n' $'\nok' 'a b' '-leading' '中文' "$(printf '%065d' 0)"; do
            if val_plugin_name "$invalid" >/dev/null 2>&1; then exit 1; fi
        done
        for valid in _name-2 "$(printf '%064d' 0)"; do
            [[ $(val_plugin_name "$valid") == "$valid" ]]
        done
    """)


def test_m17_fresh_state_matches_schema_without_repeated_json_reads():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        [[ ! -d $WORK_DIR ]]
        jq(){ echo call >>"$X2G_TEST_ROOT/calls"; command jq "$@"; }
        st_init
        [[ $(wc -l <"$X2G_TEST_ROOT/calls") -le 2 ]]
        val_uuid "$(st_get .uuid)" >/dev/null
        original=$_G_STATE
        _st_normalize_schema
        jq -es 'length==2 and .[0]==.[1]' <<<"$original
        $_G_STATE" >/dev/null
        crypto_gen_uuid(){ return 18; }
        if st_init; then exit 1; fi
        [[ $_G_STATE_BASE == "$original" ]]
    """)


def test_m17_workpage_single_pass_matches_table():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        jq(){ echo call >>"$X2G_TEST_ROOT/calls"; command jq "$@"; }
        for COLUMNS in 40 80; do
            for m in cforigin argo vltcp; do
                rows=$(_workpage_rows "$m" runtime '*' '中文 notice')
                reference=$(_workpage_ui_table <<<"$rows")
                : >"$X2G_TEST_ROOT/calls"
                actual=$(_workpage_render "$m" runtime '*' '中文 notice')
                [[ $actual == "$reference" && $(wc -l <"$X2G_TEST_ROOT/calls") == 1 ]]
            done
        done
    """)


def test_m17_refresh_revalidates_files_and_dynamic_plugins():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        plugin_refresh_runtime >/dev/null
        stat(){ echo stat >> "$WORK_DIR/stats"; command stat "$@"; }
        plugin_refresh_runtime >/dev/null
        [[ $(wc -l <"$WORK_DIR/stats") -le 5 ]]
        printf '\0' >>"$PLUGIN_DIR/http.sh"
        chmod 666 "$PLUGIN_DIR/ff.sh"
        ln "$PLUGIN_DIR/argo.sh" "$WORK_DIR/shared"
        cat >"$PLUGIN_DIR/custom.sh" <<'PLUGIN'
_plg_custom_enabled(){ :; }
_plg_custom_link(){ echo version1; }
_plg_custom_ports(){ :; }
_plg_custom_inbound(){ :; }
PLUGIN
        plugin_refresh_runtime >/dev/null
        [[ $(plugin_call custom link) == version1 ]]
        _plugin_write_http | cmp - "$PLUGIN_DIR/http.sh"
        [[ $(stat -c %a "$PLUGIN_DIR/ff.sh") == 644 ]]
        [[ ! "$PLUGIN_DIR/argo.sh" -ef "$WORK_DIR/shared" ]]
        sed -i 's/version1/version2/' "$PLUGIN_DIR/custom.sh"
        plugin_refresh_runtime >/dev/null
        [[ $(plugin_call custom link) == version2 ]]
    """)


def test_m17_plugin_staging_isolates_assignments_and_only_publishes_new_functions():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        mkdir -p "$PLUGIN_DIR"
        cat >"$PLUGIN_DIR/sample.sh" <<'PLUGIN'
_before=1
_plugin_stage_before=1
_prefix=unrelated
set -- changed
port_of(){ echo unexpected; }
_plg_sample_enabled(){ :; }
_plg_sample_ports(){ :; }
_plg_sample_link(){ echo fixture://one; }
_plg_sample_inbound(){ :; }
PLUGIN
        original=$(declare -f port_of)
        _before=parent
        _plugin_stage_functions "$PLUGIN_DIR/sample.sh" sample >/dev/null
        [[ $_before == parent && $(declare -f port_of) == "$original" ]]
        if declare -F _plg_sample_link >/dev/null; then exit 1; fi
        plugin_refresh_runtime >/dev/null
        [[ $(plugin_call sample link) == fixture://one ]]
        [[ $(wc -w <<<"${_PLUGIN_FUNCTIONS[sample]}") == 4 ]]
        [[ $(declare -f port_of) == "$original" ]]
        plugin_refresh_runtime >/dev/null
        declare -F plugin_call >/dev/null
        declare -F port_of >/dev/null
        [[ $(plugin_call sample link) == fixture://one ]]
    """)


def test_m17_empty_or_whitespace_state_fails_builtin_predicates_and_port_lookup():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        plugin_refresh_runtime >/dev/null
        st_set 'reduce (.ports|keys[]) as $m (.; .[$m].enabled=true) | .ff.protocol="ws"'
        for module in argo ff reality vltcp vlquic cforigin socks http ss2022; do
            output=$(plugin_call "$module" enabled) || exit 1
            [[ -z $output ]] || exit 2
        done
        for state in '' $' \t\n  '; do
            _G_STATE=$state
            for module in argo ff reality vltcp vlquic cforigin socks http ss2022; do
                output=$(plugin_call "$module" enabled) && status=0 || status=$?
                [[ $status != 0 && -z $output ]] || {
                    echo "$module accepted blank state or emitted stdout" >&2
                    exit 3
                }
            done
            output=$(port_of vltcp) && status=0 || status=$?
            [[ $status != 0 && -z $output ]]
        done
        for state in '[]' 'null' $'{}\n{}'; do
            _G_STATE=$state
            for module in argo ff reality vltcp vlquic cforigin socks http ss2022; do
                output=$(plugin_call "$module" enabled) && status=0 || status=$?
                [[ $status != 0 && -z $output ]]
            done
        done
    """)


def test_m17_builtin_enabled_predicates_are_boolean_and_quiet():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        plugin_refresh_runtime >/dev/null
        st_set 'reduce (.ports|keys[]) as $m (.; .[$m].enabled="true") | .ff.protocol="ws"'
        for id in argo ff reality vltcp vlquic cforigin socks http ss2022; do
            if plugin_call "$id" enabled; then exit 1; fi
        done
        st_set 'reduce (.ports|keys[]) as $m (.; .[$m].enabled=true)'
        for id in argo ff reality vltcp vlquic cforigin socks http ss2022; do
            output=$(plugin_call "$id" enabled) || exit 2
            [[ -z $output ]] || exit 3
        done
        st_set '.ff.protocol="none"'
        if plugin_call ff enabled; then exit 4; fi
    """)


def test_m17_preview_uses_enabled_snapshot_and_rechecks_custom_ports():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        plugin_refresh_runtime >/dev/null
        st_set '.argo.enabled=false | .cforigin.enabled=true | .ports.cforigin=28881'
        jq(){ echo call >> "$X2G_TEST_ROOT/calls"; command jq "$@"; }
        [[ $(plugin_collect_ports_raw preview) == 28881/tcp ]]
        [[ $(wc -l <"$X2G_TEST_ROOT/calls") -le 2 ]]
        st_set '.cforigin.enabled=false'
        [[ -z $(_plg_cforigin_ports) ]]
        st_set '.cforigin.enabled=true | .ports.cforigin="28881"'
        [[ $(_plg_cforigin_ports) == 28881 ]]
        if _G_STATE='{}' _plg_cforigin_ports >/dev/null; then exit 2; fi
        _plg_cforigin_ports(){ echo 28882/udp; }
        [[ $(plugin_collect_ports_raw preview) == 28882/udp ]]
        _plg_cforigin_ports(){ return 3; }
        if plugin_collect_ports_raw preview; then exit 1; fi
    """)


def test_m17_cforigin_replaced_resolver_uses_state_for_enabled_and_plan_for_port():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        plugin_refresh_runtime >/dev/null
        st_set '.argo.enabled=false | .cforigin.enabled=true | .ports.cforigin=28881 |
            .cforigin.domain="origin.example.test" | .cforigin.origin_tls=false'
        _port_mgr_in_use_proto(){ return 1; }
        eval "$(declare -f _edge_resolve_service_plan | sed '1s/_edge_resolve_service_plan/_saved_resolver/')"
        _edge_resolve_service_plan(){ _saved_resolver "$@" | jq -ce 'del(.enabled) | .origin.port=30002'; }
        [[ $(fw_desired_rules preview) == 30002/tcp ]]
        _PLUGIN_SNAPSHOT_STAMP=''
        [[ $(fw_desired_rules) == 30002/tcp ]]
        plugin_collect_inbounds | jq -e 'map(.port) == [30002]' >/dev/null
        st_set '.cforigin.enabled=false'
        _edge_resolve_service_plan(){ return 23; }
        output=$(_plg_cforigin_ports)
        [[ -z $output ]]
    """)


def test_m17_menu_collects_external_links_once_and_filters_bad_output():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        _PLUGIN_REGISTRY=(fixture)
        _plg_fixture_enabled(){ echo checked >>"$X2G_TEST_ROOT/checks"; echo fixture://noise; }
        _plg_fixture_link(){ printf 'bad line\nfixture://good\n'; }
        _print_link(){ echo "$1" >>"$X2G_TEST_ROOT/links"; }
        _menu_node_formats(){ [[ $1 == 0 ]]; }
        _menu_nodes >/dev/null
        [[ $(cat "$X2G_TEST_ROOT/links") == fixture://good ]]
        [[ $(cat "$X2G_TEST_ROOT/checks") == checked ]]
        _plg_fixture_link(){ echo fixture://partial; return 41; }
        _pause(){ :; }
        _menu_nodes >/dev/null
        [[ $(cat "$X2G_TEST_ROOT/links") == fixture://good ]]
    """)



def test_m17_nine_modules_and_external_export_keep_private_fields_local():
    run_bash(r"""
set -e
source ./xray_2go.sh
st_init
mkdir -p "$PLUGIN_DIR"
cat > "$PLUGIN_DIR/sample.sh" <<'PLUGIN'
_plg_sample_enabled(){ echo sample://noise; }
_plg_sample_ports(){ echo 39555/tcp; }
_plg_sample_inbound(){ echo '{"port":39555,"protocol":"custom"}'; }
_plg_sample_link(){ echo sample://expected; }
PLUGIN
plugin_refresh_runtime >/dev/null
platform_get_realip(){ echo 192.0.2.10; }
st_set '.uuid="01234567-89ab-4def-8123-456789abcdef" |
    reduce (.ports|keys[]) as $m (.; .[$m].enabled=true) |
    .argo.domain="tunnel.example.org" | .argo.mode="fixed" |
    .cfip="192.0.2.10" | .cfport=443 |
    .cforigin.domain="origin.example.org" | .cforigin.edge_address="192.0.2.10" |
    .cforigin.protocol="xhttp" | .cforigin.xhttp.server.headers.Authorization="private-header" |
    .vlquic.domain="quic.example.org" | .ff.protocol="ws" |
    .reality.pvk="private-reality" | .reality.pbk="public-reality" |
    .reality.sid="0123456789abcdef" | .reality.sni="site.example.org" |
    .ss2022.server_key=(("A"*43)+"=") |
    .vltcp.enc={enabled:true,auth:"x25519",mode:"random",vision:false,
        decryption:("test.random.600s."+("a"*43)),encryption:("test.random.0rtt."+("b"*43))}'
jq(){ case "$*" in *private-header*|*private-reality*|*test.random.600s.*) echo hit >>"$X2G_TEST_ROOT/hit";; esac; command jq "$@"; }
before=$_G_STATE
links=$(plugin_collect_links 2>"$X2G_TEST_ROOT/diag")
[[ $_G_STATE == "$before" && ! -e "$X2G_TEST_ROOT/hit" ]]
[[ $links != *private-header* && $links != *private-reality* && $links != *test.random.600s.* && $links != *sample://noise* ]]
if grep -Eq 'private-header|private-reality|test.random.600s' "$X2G_TEST_ROOT/diag"; then exit 8; fi
[[ $(wc -l <<<"$links") == 10 ]]
for tag in argo-ws-HTTPS CF-Origin-XHTTP-HTTPS FreeFlow-WS HTTP-Proxy Reality-Vision sample://expected SOCKS5 Shadowsocks-2022 VLESS-XHTTP-H3 vltcp-tcp-ENC; do
    [[ $links == *"$tag"* ]] || exit 10
done
while IFS= read -r link; do
    case "$link" in
        *'#argo-'*|*'#CF-Origin-'*) [[ $link != *':80?'* ]] || exit 9 ;;
    esac
done <<< "$links"
    """)


def test_m17_port_lookup_distinguishes_query_failure_from_missing_value():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        _G_STATE='{"ports":{"vltcp":4322,"empty":"","legacy":"null","zero":0,"absent":null}}'
        [[ $(port_of vltcp) == 4322 ]]
        for name in empty legacy zero absent missing; do
            [[ $(port_of "$name") == 0 ]] || exit 1
        done
        for state in '' $' \t\n'; do
            if result=$(_G_STATE="$state" port_of vltcp); then exit 3; fi
            [[ -z $result ]]
        done
        jq(){ printf 4323; return 23; }
        if result=$(port_of vltcp); then exit 2; fi
        [[ -z $result ]]
    """)


def test_m17_workpage_read_failure_cannot_disable_or_commit():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.vltcp.enabled=true'
        base=$_G_STATE
        _module_disable_commit_inner(){ exit 11; }
        _commit_inner(){ exit 12; }
        st_persist(){ exit 13; }
        prompt(){ exit 14; }
        st_get(){ return 5; }
        if _workpage_apply vltcp true "$base"; then exit 15; fi
        if _workpage_apply vltcp false "$base"; then exit 16; fi
        if _workpage_edit vltcp d; then exit 17; fi
        if _workpage_ready vltcp; then exit 18; fi
        if _workpage vltcp install; then exit 19; fi
        [[ $_G_STATE == "$base" ]]
        st_get(){ printf true; }
        port_of(){ return 3; }
        if _workpage_ready vltcp; then exit 20; fi
    """)


def test_m17_workpage_transport_guards_and_extension_fields():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        st_init
        st_set '.argo.protocol="ws"|.argo.auth_protocol="trojan"'
        prompt(){ printf -v "$2" '%s' "$choice"; }
        before=$_G_STATE
        choice=2
        if _workpage_edit argo 2; then exit 1; fi
        [[ $_G_STATE == "$before" ]]
        st_set '.argo.auth_protocol="vless"'
        _workpage_edit argo 2
        [[ $(st_get .argo.protocol) == xhttp ]]
        st_set '.cforigin.protocol="xhttp"|.cforigin.edge_h3=true'
        choice=1
        _workpage_edit cforigin 1
        jq -e '.cforigin.protocol=="ws" and .cforigin.edge_h3==false' <<< "$_G_STATE" >/dev/null
        st_set '.ss2022.enc.enabled=true|.http.protocol="xhttp"|.socks.protocol="ws"'
        _workpage_rows ss2022 runtime "" | jq -e '[.[]|select(.[4]=="r")]|length==1' >/dev/null
        _workpage_rows http runtime "" | jq -e 'all(.[]; .[4]!="x")' >/dev/null
        _workpage_rows socks runtime "" | jq -e 'all(.[]; .[4]!="w")' >/dev/null
    """)


def test_m18_plugin_function_inventory_cannot_be_replaced_by_plugin():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        mkdir -p "$PLUGIN_DIR"
        sample(){ :; }
        cat >"$PLUGIN_DIR/sample.sh" <<'PLUGIN'
compgen(){ echo port_of; }
sample(){ echo changed; }
sample_extra(){ :; }
port_of(){ echo changed; }
_plg_sample_enabled(){ :; }
_plg_sample_ports(){ :; }
_plg_sample_link(){ echo fixture://one; }
_plg_sample_inbound(){ :; }
PLUGIN
        staged=$(_plugin_stage_functions "$PLUGIN_DIR/sample.sh" sample)
        _loaded=previous
        _plugin_stage_functions "$PLUGIN_DIR/sample.sh" sample load >"$X2G_TEST_ROOT/notice"
        [[ $_loaded == "$staged" && ! -s $X2G_TEST_ROOT/notice ]]
        if declare -F sample_extra >/dev/null; then exit 1; fi
        read -ra names <<<"$staged"
        [[ ${#names[@]} == 6 ]]
        for fn in compgen sample_extra _plg_sample_{enabled,ports,link,inbound}; do
            [[ " ${names[*]} " == *" $fn "* ]]
        done
        [[ $staged != *"echo changed"* ]]
        if (enable -n compgen; _plugin_stage_functions "$PLUGIN_DIR/sample.sh" sample) >"$X2G_TEST_ROOT/m18-out"; then
            exit 1
        fi
        [[ ! -s $X2G_TEST_ROOT/m18-out ]]
        printf 'return 42\n' >>"$PLUGIN_DIR/sample.sh"
        if _plugin_stage_functions "$PLUGIN_DIR/sample.sh" sample load; then exit 1; fi
        [[ $_loaded == "$staged" ]]
    """)


def test_m18_workpage_style_and_heading_keep_stdout_contract():
    run_bash(r"""
        set -e
        source ./xray_2go.sh
        [[ $(_workpage_ui_width 0037) == 37 ]]
        [[ $(module_label custom) == custom ]]
        _workpage_ui_width 0037 style >"$X2G_TEST_ROOT/out"
        [[ ! -s $X2G_TEST_ROOT/out && $_cols == 37 ]]
        module_label custom heading >"$X2G_TEST_ROOT/out"
        [[ ! -s $X2G_TEST_ROOT/out && $_heading == custom ]]
        module_label cforigin heading
        [[ $_heading == "$(module_label cforigin)" ]]
        unset COLUMNS
        tput(){ return 1; }
        _workpage_style
        [[ ${_style[2]} == 80 ]]
        _workpage_style 9999
        [[ ${_style[2]} == 88 ]]
        _workpage_style 0
        [[ ${_style[2]} == 20 ]]
    """)


def test_m21_workpage_renderer_matches_reference_rows():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        for m in argo cforigin reality ff vltcp ss2022; do
            for mode in quick install runtime; do
                [[ $m == argo || $m == cforigin || $mode != quick ]] || continue
                rows=$(_workpage_rows "$m" "$mode" '*' '中文 notice')
                reference=$(_workpage_ui_table <<<"$rows")
                _rows=''
                _workpage_render "$m" "$mode" '*' '中文 notice' interactive >"$X2G_TEST_ROOT/page"
                [[ $(<"$X2G_TEST_ROOT/page") == "$reference" ]]
                [[ $_rows == "$(jq -c . <<<"$rows")" ]]
            done
        done
    """)


def test_m21_backup_directory_never_receives_temp_file():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        mkdir -p "$WORK_DIR"
        st_init
        st_set '.vltcp.enabled=true'
        st_persist
        mkdir "$_LOCAL_BACKUP"
        if with_lock _backup_local; then exit 1; fi
        [[ -d $_LOCAL_BACKUP && -z $(ls -A "$_LOCAL_BACKUP") ]]
        if atomic_write "$_LOCAL_BACKUP" fixture; then exit 2; fi
        [[ -z $(ls -A "$_LOCAL_BACKUP") ]]
    ''')


def test_m21_rollback_xray_must_restore_listeners():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        _G_INIT_SYS=openrc
        svc_status(){ return "$status"; }
        svc_exec(){ [[ $1 == status ]]; }
        svc_exec_mut(){ echo "$1" >> "$X2G_TEST_ROOT/actions"; status=0; }
        svc_enabled_state(){ echo disabled; }
        sleep(){ :; }
        _xray_listeners_ready(){ return "$ready"; }
        for status in 0 1; do
            ready=1
            if _transaction_restore_service "$_SVC_XRAY" 1 disabled 1; then exit 1; fi
            ready=0
            _transaction_restore_service "$_SVC_XRAY" 1 disabled 1
        done
        [[ $(<"$X2G_TEST_ROOT/actions") == $'restart\nrestart\nstart\nrestart' ]]
        ready=1
        _transaction_restore_service "$_SVC_XRAY" 1 disabled 0
    ''')


def test_m21_quick_preset_write_error_keeps_install_draft():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        st_set '.vltcp.enabled=true | .ports.vltcp=4343'
        before=$_G_STATE
        _CFORIGIN_ISSUE=(keep_cf "" "a b")
        _VLQUIC_ISSUE=(keep_vl)
        is_standalone(){ return 1; }
        _crypto_random_hex(){ printf abcdef0123456789abcdef01; }
        st_set(){ touch "$X2G_TEST_ROOT/write"; return 1; }
        _workpage(){ exit 20; }
        for m in vltcp cforigin argo; do
            rm -f "$X2G_TEST_ROOT/write"
            if _quick_deploy "$m"; then exit 1; fi
            [[ -f $X2G_TEST_ROOT/write && $_G_STATE == "$before" ]]
            [[ ${#_CFORIGIN_ISSUE[@]} == 3 && ${_CFORIGIN_ISSUE[0]} == keep_cf &&
               ${_CFORIGIN_ISSUE[1]} == '' && ${_CFORIGIN_ISSUE[2]} == "a b" && ${_VLQUIC_ISSUE[0]} == keep_vl ]]
        done
    ''')


def test_m21_workpage_render_failure_never_confirms_deployment():
    run_bash(r'''
        source ./xray_2go.sh
        set -e
        st_init
        before=$_G_STATE
        _CFORIGIN_ISSUE=(keep)
        _workpage_render(){ renders=$((renders+1)); [[ $renders == 1 && $2 == quick ]]; }
        _workpage_ready(){ _G_STATE=changed; _CFORIGIN_ISSUE=(changed); }
        _install_check_port_conflicts(){ :; }
        prompt(){ [[ $1 != *确认开始部署* ]] || exit 31; printf -v "$2" ''; }
        install_execute_current_plan(){ exit 32; }
        _manage_module_entry_check(){ :; }
        for mode in quick install runtime; do
            renders=0; rc=0
            _workpage vltcp "$mode" >"$X2G_TEST_ROOT/out" 2>&1 || rc=$?
            [[ $rc == 1 && $_G_STATE == "$before" && ${_CFORIGIN_ISSUE[0]} == keep ]]
            if [[ $mode == quick ]]; then [[ $renders == 2 ]]; else [[ $renders == 1 ]]; fi
            grep -q '显示失败' "$X2G_TEST_ROOT/out"
        done
    ''')


def test_m21_install_plan_menu_propagates_workpage_display_failure():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        calls=0
        install_plan_render_summary(){ :; }
        prompt(){ calls=$((calls+1)); [[ $calls == 1 ]] || exit 35; printf -v "$2" 1; }
        _workpage(){ return 1; }
        _pause(){ :; }
        rc=0
        install_plan_menu || rc=$?
        [[ $rc == 1 && $calls == 1 ]]
    """)


def test_m21_custom_preview_failure_blocks_install_and_cancel_keeps_menu():
    run_bash(r"""
        source ./xray_2go.sh
        set -e
        st_init
        _pause(){ :; }
        _install_check_port_conflicts(){ :; }
        install_execute_current_plan(){ exit 30; }
        prompt(){ exit 31; }
        _install_plan_rows(){ return 1; }
        if install_wizard_confirm; then exit 32; fi
        if install_plan_menu; then exit 33; fi
        _install_plan_rows(){ :; }
        calls=0
        prompt(){
            calls=$((calls+1))
            case $calls in
                1) printf -v "$2" 11 ;;
                2) printf -v "$2" n ;;
                3) printf -v "$2" 0 ;;
                *) exit 34 ;;
            esac
        }
        install_plan_menu
        [[ $calls == 3 ]]
    """)
