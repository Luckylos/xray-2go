# Refactor Implementation Log

> 本日志记录 `docs/REFACTOR_PLAN.md` 的实际执行证据。每个切片必须先 RED，再 GREEN/REFACTOR，完成规定验证后才能进入下一切片。

最新的工作区记录见文末的“服务计划与单文件开发”和“M12 模块职责拆分”。前文保留原仓库、分支和测试结果，以便追溯当时的实现。

## 基线

- 仓库：`/tmp/xray-2go-audit`
- 分支：`refactor/trojan-main-migration`
- 基线 commit：`a4c21d56a6b075ea3e74bf08713f3eab855cbff1` (`feat: add guided first-deployment wizard`)
- 本地回滚 ref：`backup/pre-refactor-phase0-a4c21d5`
- Phase 0 开始时间：`2026-08-19T17:48:56+08:00`
- 生产约束：不运行 `xray2go`，不启动 Xray/cloudflared/systemd/OpenRC，不触碰 `/etc/xray2go`、宿主防火墙、宿主 `/etc/hosts` 或公网链路。

## Phase 0：行为冻结与隔离测试基础设施

### 当前切片

- `phase0-slice1-runtime-root-boundary`
- 目标：为测试提供显式、仅测试模式可用的临时 root，使脚本派生的工作目录、state/config/plugin、服务脚本目标和备份路径落在 sandbox 内；生产默认路径保持 `/etc/xray2go`。

### RED

- 状态：进行中
- 计划测试：`test_runtime_harness_does_not_touch_host_root`
- 预期失败：现有脚本的路径常量固定为 `/etc/xray2go` 及宿主系统路径，尚无 `tests/sandbox_runner.py` 或测试 root 注入边界。

### GREEN / REFACTOR / 验证

- GREEN：新增 `tests/sandbox_runner.py` 的 `XraySandbox`，使用 `TemporaryDirectory` 提供临时 root，并在上下文退出时清理。
- GREEN：`xray_2go.sh` 增加显式 `X2G_TEST_MODE=1` + 绝对 `X2G_TEST_ROOT` 的测试边界；生产未设置测试变量时仍派生为原路径。
- GREEN：sandbox 下覆盖 `WORK_DIR`、Xray/Argo binary、config、state、plugin、shortcut、self destination、sysctl 目标及 workdir 内锁/备份相关路径。
- 安全边界：缺少 root、相对 root、`/` root 均 fail-closed；本切片没有调用 state/plugin/service/firewall 写入路径。
- RED 证据：新增测试首次执行因 `ModuleNotFoundError: No module named 'sandbox_runner'` 失败，确认缺失能力被实际捕获。
- 聚焦 GREEN：`test_runtime_harness_does_not_touch_host_root` 通过。
- 静态回归：不调用 `run_bash` / `subprocess.run` 的 `probe_regressions.py` 探针重新执行，`static_cases 47`。
- Bash 语法：`bash -n xray_2go.sh` 通过。
- Python 编译：`python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py` 通过。
- 生产默认路径：未设置测试变量时验证为 `/etc/xray2go`、`/usr/local/bin/s`、`/etc/sysctl.d/99-xray2go.conf`。
- 危险测试 root：相对路径和 `/` 均返回码 `2` 并拒绝加载。
- 工作树与临时物：`git diff --check`、未跟踪 sandbox 文件和实施日志的 `git diff --no-index --check` 通过；`tests/__pycache__` 已清理，未发现 `*.tmp`、`*.bak`、编辑器临时文件。
- 宿主边界：聚焦测试前后 `/etc/xray2go` 目录元数据未变化；未启动服务、未修改防火墙、未修改宿主 `/etc/hosts`，也未执行真实部署。

### 切片结论

- 状态：`completed-in-worktree`
- 本切片只改变测试模式路径派生和测试 harness，不改变生产默认入口。
- 下一切片：`phase0-slice2-state-config-backup-confinement`，先新增 state/config/env/tunnel/backup/tmp 文件树与权限的 RED 测试；在其 RED 之前不继续修改生产写入逻辑。

### 停止条件

- 若路径注入改变未设置测试变量时的生产默认值，立即回滚本切片代码，只保留失败测试和诊断证据。
- 若测试需要启动宿主服务、修改防火墙、修改 `/etc/hosts` 或写入 `/etc/xray2go`，停止并改为 stub/fixture；不以降低隔离标准换取通过。

## Phase 0 / Slice 2：state/config/env/tunnel/backup/tmp confinement

### 范围

- 切片：`phase0-slice2-state-config-backup-confinement`
- 目标：在 fresh sandbox 进程中验证 state、config、Argo env、Tunnel fixture、service unit target、backup 和 temporary workspace 的文件树及权限；禁止任何 service unit 写入宿主路径。
- 测试：`test_state_backup_and_restore_are_confined_to_sandbox`

### RED

- 首次执行结果为预期失败：

```text
escaped_service_path=/etc/systemd/system/xray2go.service
escaped_service_path=/etc/systemd/system/tunnel2go.service
xray_rc=1
tunnel_rc=1
```

- 失败原因已定位为 `svc_apply_xray()` / `svc_apply_tunnel()` 将 service unit 目标硬编码为宿主 `/etc/systemd/system`，sandbox adapter 正确拒绝了越界路径；测试过程未向宿主写入文件。
- 后续 GREEN 过程中又捕获到 `with_lock()` 在 flock 子 shell 内首次创建 `.tmp_*` 目录，父进程 EXIT trap 无法清理的真实临时目录泄漏。

### GREEN / REFACTOR / 验证

- 新增 `_SVC_SYSTEMD_DIR` 和 `_SVC_OPENRC_DIR`，均从显式测试 root 派生；未设置测试变量时仍分别解析为 `/etc/systemd/system` 和 `/etc/init.d`。
- `svc_apply_xray()`、`svc_apply_tunnel()` 及 Argo 卸载/安装回滚/整套卸载中的托管 service unit 路径统一使用上述目录，避免通过这些路径触碰宿主 service 文件。
- `with_lock()` 在进入 flock 子 shell 前调用 `_ensure_tmp_dir`，使临时 workspace 由父进程持有并由 EXIT trap 清理。
- 新测试实际执行：两次 state 持久化产生 state backup；两次 config 写入产生 config backup；写入 `.argo_env`、Tunnel fixture 和 systemd unit fixture；检查敏感文件及 backup 均为 `0600`；退出 fresh process 后无 `.tmp_*`/探针临时残留。
- 聚焦 GREEN：`test_state_backup_and_restore_are_confined_to_sandbox` 通过。
- sandbox 回归：`test_runtime_harness_does_not_touch_host_root` 与切片 2 测试共 `2` 项通过。
- 静态回归：不调用 `run_bash` / `run_bash_result` / subprocess sandbox 的探针重新执行，`static_cases 47`。
- Bash 语法：`bash -n xray_2go.sh` 通过。
- Python 编译：`python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py` 通过。
- `git diff --check` 通过。
- 生产默认路径：`WORK_DIR=/etc/xray2go`、`CONFIG_FILE=/etc/xray2go/config.json`、`STATE_FILE=/etc/xray2go/state.json`、service dirs 为 `/etc/systemd/system` 与 `/etc/init.d`、`SHORTCUT=/usr/local/bin/s`、sysctl 为 `/etc/sysctl.d/99-xray2go.conf`。
- 宿主边界：测试前后 `/etc/xray2go` 元数据一致；未启动 systemd/OpenRC、Xray 或 cloudflared，未修改防火墙和宿主 `/etc/hosts`，未执行真实部署。

### 切片结论

- 状态：`completed-in-worktree`
- 本切片只扩展测试 root 下的 artifact/service target 和临时 workspace 隔离，不改变生产默认路径或公开用户功能。
- 下一切片：`phase0-slice3-runtime-probe-matrix`，先为 runtime 探针建立 safe/static/sandbox 分类和 fresh-process 执行边界；在其 RED 前不进入 Phase 1。

## Phase 0 / Slice 3：runtime probe matrix

### 范围

- 切片：`phase0-slice3-runtime-probe-matrix`
- 目标：将现有 `probe_regressions.py` 探针按 `static`、`safe`、`sandbox` 分类，并保证完整入口逐项通过 fresh process 执行。
- 验收测试：`test_runtime_probe_matrix_runs_in_fresh_process`

### RED

- 首次执行失败为预期缺失能力：

```text
ModuleNotFoundError: No module named 'probe_matrix'
```

- 失败发生在新增的 harness 契约导入处，不是测试语法错误或业务断言失败。

### GREEN / REFACTOR / 验证

- 新增 `tests/probe_matrix.py`：
  - 使用 AST 发现测试函数并保持源文件定义顺序；
  - 明确划分 `static`、`safe`、`sandbox` 三类；
  - `static` 不调用 subprocess；
  - `safe` 为 subprocess 探针，由 runner 为每个 fresh process 注入一次性 `XraySandbox`；
  - `sandbox` 由探针自身持有显式 sandbox；
  - 每个探针使用独立 Python 子进程，并记录 PID、返回码和输出。
- `XraySandbox.environment()` 增加 sandbox 内 `TMPDIR`，避免 `mktemp` 等临时物落到宿主 `/tmp`。
- 将既有 runtime fixture 的证书测试路径从硬编码 `/tmp/cert.pem`、`/tmp/key.pem` 改为 `${WORK_DIR}` 内路径，并保留清理。
- `probe_regressions.py` 的 `main()` 改为只调用矩阵 runner，不再在当前进程直接遍历执行所有测试。
- 矩阵发现结果：`static=47`、`safe=31`、`sandbox=2`，合计 `80` 项。
- 聚焦 GREEN：`test_runtime_probe_matrix_runs_in_fresh_process` 通过。
- 独立矩阵验收：`executed=80`、`failed=0`、`unique_pids=80`。
- 完整入口验收：`python3 tests/probe_regressions.py` 返回码 `0`，输出 80 项 `PASS`。
- 聚合宿主边界验收：整套 80 项矩阵执行后 `host_unchanged=True`，`fixture_scraps_absent=True`。
- Bash 语法、Python 编译和 diff 检查在提交前继续执行。
- 未启动 Xray、cloudflared、systemd/OpenRC，未修改宿主防火墙、宿主 `/etc/hosts` 或真实 `/etc/xray2go`。

### 切片结论

- 状态：`completed-in-worktree`
- Phase 0 的三项测试切片均已达到各自验收目标；runtime 回归入口现在默认经过 fresh-process sandbox matrix，不再直接在主进程执行潜在副作用探针。
- 下一阶段：Phase 1 运行时 Action Layer 统一；必须重新从一个最小 dispatcher/action 行为 RED 开始。

## Phase 1 / Slice 1：SOCKS runtime action canonical owner

### 范围

- 切片：`phase1-slice1-socks-action-owner`
- 目标：先将一个低耦合模块的 runtime enable/disable 业务逻辑收敛到单一 canonical action owner，同时让 `module_dispatch()` 只负责路由。
- 验收测试：`test_socks_runtime_actions_have_single_canonical_owner`

### RED

- 新增测试后首次执行失败，原因是生产脚本尚不存在统一 action owner：

```text
bash: 行 1: module_socks_action: 未找到命令
```

- 失败发生在实际 sourced shell 的 runtime action 调用中，sandbox root 和 stubbed config/state/firewall 边界已生效。

### GREEN / 验证

- 在 `xray_2go.sh` 新增 `module_socks_action()`，集中处理 SOCKS `enable`、`disable` 和非法 action。
- 保留原有 `module_socks_enable()` / `module_socks_disable()` 作为无业务逻辑的薄包装，避免破坏既有函数边界测试和内部调用契约。
- 将 `module_dispatch()` 的 `socks:enable`、`socks:disable` 路由直接指向 `module_socks_action`；dispatcher 不再拥有 SOCKS 状态修改逻辑。
- 聚焦 GREEN：`test_socks_runtime_actions_have_single_canonical_owner` 通过，实际验证 enable、disable 及 dispatcher 路由。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，`81` 项 `PASS`。
- `bash -n xray_2go.sh` 通过。
- `git diff --check` 通过。
- 测试只使用 sandbox/stub，不启动服务、不触碰宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- 本切片只统一 SOCKS enable/disable action ownership，未改变 CLI、状态格式、服务名、生产默认路径或公开协议行为。
- 下一切片：Phase 1 `update_port`，仍需先写一个最小失败测试；若发现端口更新的外部契约在不同入口不一致，先补 BDD 场景再改实现。

## Phase 1 / Slice 2：同构 runtime update_port canonical owner

### 范围

- 切片：`phase1-slice2-update-port-action-owner`
- 目标：将 FreeFlow、Reality、VLESS-TCP、VLESS-XHTTP-H3 和 SOCKS5 的同构 runtime `update_port` 路径收敛到一个 canonical action；保留 Argo 与 CF Origin 的专用实现，因为它们分别包含 Tunnel/回源端口语义。
- 验收测试：`test_runtime_port_actions_have_single_canonical_owner`

### RED

- 新增测试后首次执行失败，原因是生产脚本没有统一端口 action：

```text
bash: 行 1: module_update_port_action: 未找到命令
```

- 失败来自实际 sourced shell 的 sandbox runtime 调用，而非静态字符串检查。

### GREEN / 验证

- 新增 `module_update_port_action()`，只接受同构模块 `ff|reality|vltcp|vlquic|socks`，统一调用既有 `_menu_update_port`。
- 统一保留各模块已有 `module_*_update_port()` 函数作为薄包装，保持现有函数边界和安装计划调用契约。
- `module_dispatch()` 对上述五个模块的 `update_port` 直接路由到 canonical action，并显式保留：
  - TCP：FreeFlow、Reality、VLESS-TCP、SOCKS5；
  - UDP + `udp` label：VLESS-XHTTP-H3。
- Argo 继续使用 `module_argo_update_port`；CF Origin 继续使用 `module_cforigin_update_port`，未改变专用回源/Tunnel 逻辑。
- 更新两条静态回归断言，使其验证 canonical owner 的 TCP/UDP 参数，而不是已删除的 wrapper 直接调用细节。
- 聚焦 GREEN：`test_runtime_port_actions_have_single_canonical_owner` 通过，实际验证 Reality 端口更新和 dispatcher 到 VLESS-TCP 的路由。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `81` 项 `PASS`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过，测试缓存已清理。
- 本切片测试使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- 本切片未改变 CLI、状态格式、服务名称、生产默认路径或协议行为；只改变 runtime 同构端口 action 的内部 ownership/routing。
- 下一切片：Phase 1 `listen/path` action；继续先写一个最小 RED，若发现不同模块的输入/提交语义不一致则拆成独立 BDD 场景，不强行泛化。

## Phase 1 / Slice 3：同构 runtime update_listen canonical owner

### 范围

- 切片：`phase1-slice3-update-listen-action-owner`
- 目标：将 VLESS-TCP、VLESS-XHTTP-H3 和 SOCKS5 的同构 runtime `update_listen` 路径收敛到一个 canonical action；保留 CF Origin 的专用监听提示与 `update_path` owner。
- 验收测试：`test_runtime_listen_actions_have_single_canonical_owner`

### RED

- 新增测试后首次执行失败，原因是生产脚本没有统一监听地址 action：

```text
[INFO] 状态已初始化
bash: 行 1: module_update_listen_action: 未找到命令
```

- 失败来自实际 sourced shell 的 sandbox runtime 调用，而非静态字符串检查。

### GREEN / REFACTOR / 验证

- 新增 `module_update_listen_action()`，只接受 `socks|vltcp|vlquic`，统一完成监听地址输入、`val_listen_addr` 校验、state 更新、可选配置应用/持久化和节点输出。
- 保留 `module_socks_update_listen()`、`module_vltcp_update_listen()`、`module_vlquic_update_listen()` 作为薄包装；`module_dispatch()` 对三个 `update_listen` 动作直接路由到 canonical owner。
- GREEN 过程中发现并修复一个真实返回码边界：模块未启用时条件式节点输出会返回 `1`，在 `set -e` fresh shell 中把成功更新误报为失败；canonical action 现在显式 `return 0`。
- 更新事务静态测试，使共享提交断言落在 canonical owner，专用 CF Origin action 仍单独验证。
- 聚焦 GREEN：`test_runtime_listen_actions_have_single_canonical_owner` 通过，实际验证 VLESS-TCP 地址更新和 SOCKS dispatcher 路由。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `82` 项 `PASS`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过，测试缓存已清理。
- 本切片测试使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- 本切片未改变 CLI、状态格式、服务名称、生产默认路径或协议行为；只改变 runtime 同构监听地址 action 的内部 ownership/routing。
- `cforigin:update_listen`、`cforigin:update_path` 保持专用 owner，未被不安全地纳入通用 action。
- 下一切片：Phase 1 `show/summary` action；仍需先写最小 RED。

## Phase 1 / Slice 4：runtime show canonical owner

### 范围

- 切片：`phase1-slice4-show-action-owner`
- 目标：将各模块 runtime `show` 路由收敛到一个 canonical action，同时保留 CF Origin 的额外 Cloudflare 提示；全局 `nodes:show` 继续保留安装/运行检查。
- 验收测试：`test_runtime_show_actions_have_single_canonical_owner`

### RED

- 新增测试后首次执行失败，原因是生产脚本没有统一 show action：

```text
bash: 行 1: module_show_action: 未找到命令
```

- 失败来自实际 sourced shell 的 sandbox runtime 调用，而非静态字符串检查。

### GREEN / REFACTOR / 验证

- 新增 `module_show_action()`：普通模块调用 `config_print_nodes`，CF Origin 额外调用 `cforigin_print_cloudflare_hint`，非法模块显式失败。
- 保留 `module_show_nodes()` 与 `module_cforigin_show()` 作为兼容薄包装；`module_dispatch()` 的七个模块 `show` 路由直接指向 canonical owner。
- `module_summary()` 已是现有单一 summary owner，本切片没有复制或重写 summary 格式；`nodes:show` 的安装检查语义也未改变。
- 聚焦 GREEN：`test_runtime_show_actions_have_single_canonical_owner` 通过，实际验证节点输出、CF Origin 提示和 Reality dispatcher 路由。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `83` 项 `PASS`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过，测试缓存已清理。
- 本切片测试使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- 本切片未改变 CLI、状态格式、服务名称、生产默认路径、节点链接内容或 summary 格式；只改变 show action 的内部 ownership/routing。
- 下一切片：Phase 1 Argo protocol/auth/domain/password 专用 action 统一；继续先写最小 RED，保留 Trojan WS-only 和失败回滚边界。

## Phase 1 / Slice 5：Argo field action canonical owner

### 范围

- 切片：`phase1-slice5-argo-field-action-owner`
- 目标：将 Argo runtime 的 `update_protocol`、`update_auth_protocol`、`update_trojan_password`、`update_domain`、`update_auth` 五个字段动作收敛到统一 `module_argo_update_action` owner。
- 保留 `update_port` 专用实现；安装计划 helper 继续只修改 draft state，不与 runtime apply 混合。
- 验收测试：`test_runtime_argo_field_actions_have_single_canonical_owner`

### RED

- 初始测试先要求 canonical owner 存在，旧代码按预期失败：

```text
bash: 行 1: module_argo_update_action: 未找到命令
```

- 将测试临时改为验证旧 dispatcher 时，首个旧 runtime 路由在 Argo 未启用状态下输出：

```text
[WARN] 请先选项 1 启用 Argo
```

这确认 dispatcher 仍直接绑定旧动作 owner，而不是统一路由；该 RED 证据已保留在本记录，最终回归测试只保留 GREEN 契约。

### GREEN / REFACTOR / 验证

- 将五个原 runtime 实现重命名为内部实现：
  - `_module_argo_update_protocol_impl`
  - `_module_argo_update_auth_protocol_impl`
  - `_module_argo_update_trojan_password_impl`
  - `_module_argo_update_domain_impl`
  - `_module_argo_update_auth_impl`
- 新增 `module_argo_update_action()` 按字段动作路由到上述唯一实现；未知字段显式失败。
- 保留原有 `module_argo_update_*()` 函数作为兼容薄包装，直接委托 canonical owner，既不复制校验，也不绕过原 apply/rollback 逻辑。
- `module_dispatch()` 的五个 Argo runtime 字段路由已直接调用 `module_argo_update_action`。
- Trojan WS-only 守卫、独立密码校验、固定 Tunnel apply 失败回滚、域名失败回滚均保留在原内部实现中。
- 更新静态 transport guard 测试，使其检查 canonical 内部实现，而不是过时的薄包装函数体。
- 聚焦 GREEN：`test_runtime_argo_field_actions_have_single_canonical_owner` 通过，实际 sourced shell sandbox 验证五个 dispatcher action 均到达 canonical owner。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `84` 项 `PASS`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过，测试缓存已清理。
- 本切片仅执行 sandbox/stub 与静态测试，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- 未改变 CLI、状态格式、服务名称、生产默认路径、安装计划语义、Trojan WS-only 约束或失败回滚行为；只收敛 Argo runtime 字段动作的 ownership/routing。
- 下一切片：Phase 1 runtime restart/status 与跨 action 事务边界；继续先写最小 RED，不把真实服务启动作为本地验收。

## Phase 1 / Slice 6：runtime restart/status canonical owner

### 范围

- 切片：`phase1-slice6-restart-status-action-owner`
- 目标：将 runtime restart 与服务状态查询收敛到明确的 canonical owner，dispatcher 只负责 restart 路由，兼容函数不再复制动作逻辑。
- 验收测试：
  - `test_runtime_restart_status_actions_have_single_canonical_owner`
  - `test_runtime_restart_status_canonical_owner_preserves_failure_and_status_contract`

### RED

- 首次执行新增聚焦测试时，旧脚本按预期缺少 canonical owner；探针首先报告 restart owner 缺失：

```text
Traceback (most recent call last):
  ...
AssertionError: restart/status canonical-owner RED/GREEN probe failed: missing_restart_owner
```

- RED 发生在实际 sourced shell 的 sandbox 进程中，失败原因是 `module_restart_action` 尚未存在，而不是 Python 编译、测试导入或宿主路径错误。

### GREEN / REFACTOR / 验证

- 新增 `module_restart_action()`：
  - `xray` 委托既有 `svc_restart_xray`，保留配置文件、service unit、daemon reload、restart 与 health check 顺序；
  - `argo` 统一执行 `tunnel2go` restart 和 `svc_verify_health`；restart 或健康检查失败均返回非零并输出失败日志；
  - 非法目标 fail-closed。
- 新增 `module_status_action()`，统一承载 `xray` 与 `argo` 的状态文本和返回码：`running`、`stopped`、`not installed`、`disabled` 及既有错误码均保留。
- `module_xray_restart()`、`module_argo_restart()`、`check_xray()`、`check_argo()` 保留为兼容薄包装，仅委托 canonical owner；`_xray_runtime_status()` 也改为通过统一状态 owner 查询。
- `module_dispatch()` 的 Argo restart 及其他模块共享的 Xray restart 路由直接调用 `module_restart_action`，不再经过旧 restart wrapper。
- 聚焦 GREEN：
  - sourced shell sandbox 验证 dispatcher 的 Argo/Xray restart 路由与 status wrapper 路由；
  - 验证 wrapper 不复制业务逻辑；
  - 使用 stubbed service boundary 验证 Xray restart 失败、Argo health 失败均 fail-closed；
  - 验证 running/stopped 状态文本与返回码契约。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `87` 项 `PASS`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存在最终清理阶段删除。
- 本切片只使用 sandbox/stub 和静态源码断言，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- 未改变 CLI、状态格式、服务名称、生产默认路径、安装计划语义、协议行为或节点输出；只收敛 runtime restart/status 的内部 ownership/routing，并修复 `module_xray_restart()` 吞掉 restart 失败码的边界。
- 真实服务生命周期、systemd/OpenRC 和公网 Tunnel 仍未在宿主上验收，符合当前安全边界；后续需要在隔离 runtime fixture 中继续覆盖事务失败与跨 action rollback。
- 下一切片：Phase 1 失败路径与状态回滚；继续先写最小 RED。

## Phase 1 / Slice 7：runtime action failure state rollback

### 范围

- 切片：`phase1-slice7-action-failure-state-rollback`
- 目标：修复 runtime action 在 commit/apply 失败后只返回错误、却把内存 state 留在新值的问题。
- 本切片只覆盖 canonical SOCKS action 的 state 边界；配置、服务、Tunnel、firewall 等跨 artifact 事务回滚留到后续统一 transaction 阶段。
- 验收测试：`test_runtime_socks_disable_failure_restores_previous_state`

### RED

- 新增 sourced-shell sandbox 测试后，旧实现真实失败：

```text
AssertionError: failed SOCKS disable must restore committed state: rc=1 memory=false disk=true
```

- 失败语义正确：`_module_disable_commit` 被 stub 为失败后，action 返回非零，磁盘中的已提交 state 仍为 `true`，但 `_G_STATE` 已错误变成 `false`，形成内存/磁盘状态漂移。

### GREEN / REFACTOR / 验证

- `module_socks_action disable` 现在先保存 `.socks.enabled` 的原始 JSON 值，再尝试禁用和 commit。
- commit 失败时恢复原始 typed state，并返回非零；成功时保持原有禁用成功输出和调用路径。
- 使用原始 JSON 值而不是字符串参数，避免将 `true`/`false` 类型退化为字符串。
- 聚焦 GREEN：`test_runtime_socks_disable_failure_restores_previous_state` 通过，确认：
  - 返回码为 `1`；
  - 内存 state 仍为 `true`；
  - 磁盘 `state.json` 仍为 `true`。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `87` 项 `PASS`，`0` 项失败。
- 探针矩阵统计：`static=46`、`safe=31`、`sandbox=10`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存已清理。
- 本切片只使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- **fixed**：SOCKS disable 在 commit 失败时的内存 state 漂移已修复。
- **deferred**：如果失败发生在统一 commit 已经写入部分 config/state/artifact 之后，跨文件恢复仍需 Phase 3 transaction/apply/rollback 设计和失败注入测试；本切片没有伪装成完整事务回滚。
- 下一切片：继续覆盖另一个 canonical runtime action 的失败状态边界，仍需先写最小 RED。

## Phase 1 / Slice 8：runtime action enable failure state rollback

### 范围

- 切片：`phase1-slice8-action-enable-failure-state-rollback`
- 目标：补齐 canonical SOCKS action 的 enable 失败状态边界，避免重复 enable 失败时把原本已启用的 state 错误改成 disabled。
- 验收测试：`test_runtime_socks_enable_failure_restores_previous_state`

### RED

- 首次执行新增测试时，旧实现真实失败：

```text
AssertionError: failed SOCKS enable must restore committed state: rc=1 memory=false disk=true
```

- 同时在补测过程中发现上一切片的 README 测试函数定义被误放置在 SOCKS disable 测试体内，导致该测试未被 probe matrix 单独发现；已在本切片中修复函数边界，并通过矩阵数量和完整执行结果确认恢复。

### GREEN / REFACTOR / 验证

- `module_socks_action enable` 现在保存 `.socks.enabled` 的原始 JSON 值，再执行 `_module_enable_with_state`。
- enable/commit 失败时恢复原始 typed state 并返回非零；原本为 `false` 的 enable 失败行为也保持不变。
- 聚焦 GREEN：`test_runtime_socks_disable_failure_restores_previous_state` 与 `test_runtime_socks_enable_failure_restores_previous_state` 均通过。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `89` 项 `PASS`，`0` 项失败。
- 最终探针矩阵：`static=47`、`safe=31`、`sandbox=11`、`total=89`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存已清理。
- 本切片只使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- **fixed**：SOCKS enable 在 commit 失败时不再把原有 `true` 状态错误恢复为 `false`；README regression test 的函数边界也已恢复。
- **deferred**：跨 config/state/service/Tunnel/firewall artifact 的统一事务回滚仍属于 Phase 3，不由本切片宣称完成。
- 下一切片：继续按 failure-injection 顺序覆盖下一个 canonical runtime action，仍需先写最小 RED。

## Phase 1 / Slice 9：VLESS-TCP enable failure state rollback

### 范围

- 切片：`phase1-slice9-vltcp-enable-failure-state-rollback`
- 目标：覆盖非 SOCKS canonical runtime action 的 enable 失败状态边界，确认 `_module_enable_commit` 失败后 VLESS-TCP 不会留下内存/磁盘 state 漂移。
- 验收测试：`test_runtime_vltcp_enable_failure_restores_previous_state`

### RED

- 首次执行新增 sourced-shell sandbox 测试时，旧实现真实失败：

```text
AssertionError: failed VLESS-TCP enable must restore committed state: rc=1 memory=false disk=true
```

- 失败发生在 `_module_enable_commit` 被 stub 为失败后：action 返回非零，磁盘 state 仍为 `true`，但 `_G_STATE` 被旧的固定 `false` 回滚逻辑错误覆盖。

### GREEN / REFACTOR / 验证

- `module_vltcp_enable` 现在先保存 `.vltcp.enabled` 的原始 JSON 值。
- enable commit 失败时恢复原始 typed state 并返回非零；成功路径、dispatcher 路由和公共行为保持不变。
- 聚焦验证通过：
  - `test_runtime_socks_disable_failure_restores_previous_state`
  - `test_runtime_socks_enable_failure_restores_previous_state`
  - `test_runtime_vltcp_enable_failure_restores_previous_state`
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `90` 项 `PASS`，`0` 项失败。
- 最终探针矩阵：`static=47`、`safe=31`、`sandbox=12`、`total=90`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存已清理。
- 本切片只使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- **fixed**：VLESS-TCP enable commit 失败时的内存 state 漂移。
- **deferred**：SOCKS、VLESS-TCP、FreeFlow、Reality、VLQUIC、CF Origin 等模块仍存在不同程度的局部 rollback 实现；统一的 state/config/service/Tunnel/firewall transaction 仍应按计划在后续边界集中设计，未通过逐模块补丁宣称完成。
- 下一切片：优先评估并以 RED 测试确定共享 enable rollback/transaction 边界，不继续无条件复制模块级补丁。

## Phase 1 / Slice 10：共享 enable helper failure rollback

### 范围

- 切片：`phase1-slice10-shared-enable-helper-failure-rollback`
- 目标：将简单 enable action 的 commit 失败恢复逻辑收敛到 `_module_enable_with_state`，避免每个调用方复制 state snapshot/restore。
- 验收测试：`test_shared_enable_helper_restores_state_on_commit_failure`

### RED

- 共享 helper 测试首次执行时，旧实现真实失败：

```text
AssertionError: shared enable helper must restore prior state: rc=1 memory=false disk=true
```

- 失败语义确认 `_module_enable_with_state` 在 `st_set` 成功、`_module_enable_commit` 失败后只返回错误，没有恢复调用前 `_G_STATE`；磁盘 state 仍保持旧值。

### GREEN / REFACTOR / 验证

- `_module_enable_with_state` 现在在修改前保存完整 `_G_STATE`。
- `_module_enable_commit` 失败时恢复完整内存 state 并返回非零；成功路径不变。
- `module_socks_action enable` 和 `module_vltcp_enable` 已改为直接复用该 helper，删除重复的局部 snapshot/restore 逻辑。
- 聚焦验证通过：
  - `test_shared_enable_helper_restores_state_on_commit_failure`
  - `test_runtime_socks_disable_failure_restores_previous_state`
  - `test_runtime_socks_enable_failure_restores_previous_state`
  - `test_runtime_vltcp_enable_failure_restores_previous_state`
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `91` 项 `PASS`，`0` 项失败。
- 最终探针矩阵：`static=47`、`safe=31`、`sandbox=13`、`total=91`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存已清理。
- 本切片只使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- **fixed**：共享 enable helper 的内存 state rollback，以及 SOCKS/VLESS-TCP 两个调用方的重复实现。
- **deferred**：helper 只覆盖其调用时已经进入 `_module_enable_with_state` 的状态变更；FreeFlow、Reality、CF Origin 等在调用 helper 前还会修改默认值或生成材料的复杂路径，仍需独立 transaction/全量快照设计和失败注入测试。
- 下一切片：继续以 failure-injection 覆盖复杂 enable 前置变更，或进入统一 transaction 设计；必须先建立对应 RED，不得直接扩大修改范围。

## Phase 1 / Slice 11：FreeFlow enable 前置状态失败回滚

### 范围

- 切片：`phase1-slice11-freeflow-enable-precommit-state-rollback`
- 目标：修复 FreeFlow enable 在调用共享 commit 前修改默认传输协议、随后 commit 失败时的完整状态恢复；本切片只覆盖 FreeFlow 的 pre-commit 内存 state 边界，不扩展为跨 config/state/service/Tunnel/firewall 的统一事务。
- 验收测试：`test_runtime_ff_enable_failure_restores_complete_previous_state`

### RED

- 新增 sourced-shell sandbox failure-injection 测试后，旧实现真实失败：

```text
AssertionError: failed FreeFlow enable must restore complete prior state: rc=1 memory=false/none/old.example disk=true/tcphttp/old.example
```

- 失败链路已确认：`module_ff_enable()` 会先把 `.ff.protocol` 从 `none`/空值调整为 `ws`，再设置 `.ff.enabled` 并进入 commit；commit 失败时旧分支只把内存 state 强制改成 `enabled=false, protocol=none`，没有恢复调用前的完整 `.ff` 对象。磁盘 state 仍是原提交值，形成内存/磁盘漂移。

### GREEN / REFACTOR / 验证

- 新增 `_module_ff_enable_prepare()`，只负责 FreeFlow enable 前置默认值和 `.ff.enabled = true` 的 state 修改。
- 将 `_module_enable_transaction()` 提取为通用的 prepare → commit → 内存 state restore 边界，并让 `_module_enable_with_state()` 保持为兼容薄包装；`module_ff_enable()` 调用 `_module_enable_transaction FreeFlow _module_ff_enable_prepare`。因此前置 state 修改失败或 `_module_enable_commit` 失败时，均恢复调用前完整 `_G_STATE` 并返回非零。
- 删除旧的固定回滚 `.ff.enabled = false | .ff.protocol = "none"`，避免覆盖原有协议、host 及其他 FreeFlow 字段。
- 聚焦 GREEN：`test_runtime_ff_enable_failure_restores_complete_previous_state` 通过，确认返回码为 `1`，且内存与磁盘同时保持 `true/tcphttp/old.example`。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `92` 项 `PASS`，`0` 项失败。
- 最终探针矩阵：`static=47`、`safe=31`、`sandbox=14`、`total=92`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存已清理。
- 本切片只使用 sandbox/stub，不启动 Xray、cloudflared、systemd/OpenRC，不修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- **fixed**：FreeFlow enable 的 pre-commit 失败不再把原有协议和内存 state 强制改成 `false/none`；完整调用前 state 会恢复，失败码仍保留。
- **deferred**：`_module_enable_transaction` 当前只保证其负责的内存 state 快照边界；若 commit 内部已经部分写入 config/state/service/firewall 等 artifact，跨 artifact 恢复仍需 Phase 3 的统一 transaction/apply/rollback 设计和失败注入测试。
- 下一切片：继续以最小 RED 覆盖下一个复杂 enable 路径的前置变更，或在证据充分后进入统一 transaction 设计；不得把本切片宣称为完整事务回滚。

## Phase 1 / Slice 12：Reality enable 生成材料失败回滚

### 范围

- 切片：`phase1-slice12-reality-enable-generated-material-rollback`
- 目标：修复 Reality enable 在 commit 前生成 x25519 密钥对和 short ID、随后 commit 失败时只恢复 enabled 标志而遗留新材料的问题；本切片只覆盖 Reality 的 pre-commit 内存 state 边界，不扩展为跨 config/state/service/firewall 的统一事务。
- 验收测试：`test_runtime_reality_enable_failure_restores_generated_material`

### RED

- 新增 sourced-shell sandbox failure-injection 测试，并以 sandbox 内 stub Xray 的 `x25519` 输出模拟密钥生成；旧实现真实失败：

```text
AssertionError: failed Reality enable must restore generated material and prior state: rc=1 memory=false/NEWPRIVATEKEY_1234567890/NEWPUBLICKEY_1234567890/da81dfa4767da91b disk=false/null/null/oldsid
```

- 失败链路已确认：`module_reality_enable()` 在 commit 前由 `crypto_gen_reality_keypair()` 写入 `.reality.pvk/.reality.pbk`，随后生成 `.reality.sid` 并启用 Reality；`_module_enable_commit` 失败时旧分支只写回 `.reality.enabled = false`，导致内存 state 保留新密钥和新 SID，而磁盘 state 仍保持旧提交值。

### GREEN / REFACTOR / 验证

- 新增 `_module_reality_enable_prepare()`，集中 Reality enable 的前置状态准备：必要时生成密钥对和 SID，最后设置 `.reality.enabled = true`。
- `module_reality_enable()` 保留 Xray 可执行文件前置检查，并改为调用 `_module_enable_transaction Reality _module_reality_enable_prepare`；prepare 或 `_module_enable_commit` 失败时恢复调用前完整 `_G_STATE`，删除旧的只恢复 enabled 标志的局部回滚。
- 聚焦 GREEN：`test_runtime_reality_enable_failure_restores_generated_material` 通过，确认返回码为 `1`，且内存与磁盘同时保持 `false/null/null/oldsid`。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `93` 项 `PASS`，`0` 项失败。
- 最终探针矩阵：`static=47`、`safe=31`、`sandbox=15`、`total=93`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存已清理。
- 本切片只使用 sandbox/stub，未启动真实 Xray、cloudflared、systemd/OpenRC，未修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- **fixed**：Reality enable 的 pre-commit 失败会恢复生成前完整内存 state，不再遗留新密钥和新 SID；失败码仍保留，已提交 state 不被覆盖。
- **deferred**：`_module_enable_transaction` 当前只保证其负责的内存 state 快照边界；若 commit 内部已经部分写入 config/state/service/firewall 等 artifact，跨 artifact 恢复仍需 Phase 3 的统一 transaction/apply/rollback 设计和失败注入测试。
- 下一切片：继续以最小 RED 覆盖下一个复杂 enable 路径的前置变更；不得把本切片宣称为完整事务回滚。

## Phase 1 / Slice 13：CF Origin enable 前置默认值失败回滚

### 范围

- 切片：`phase1-slice13-cforigin-enable-precommit-state-rollback`
- 目标：修复 CF Origin enable 在 commit 前补齐协议、path、listen 和 edge port 默认值、随后 commit 失败时只恢复 enabled 标志而遗留默认值的问题；本切片只覆盖 CF Origin 的 pre-commit 内存 state 边界，不扩展为跨 config/state/service/firewall 的统一事务。
- 验收测试：`test_runtime_cforigin_enable_failure_restores_precommit_defaults`

### RED

- 新增 sourced-shell sandbox failure-injection 测试，预置 CF Origin 的多个可选字段为 `null` 并注入 `_module_enable_commit` 失败；旧实现真实失败：

```text
AssertionError: failed CF Origin enable must restore pre-commit defaults and prior state: rc=1 memory=false/ws//origin/::/443/old.example disk=false/null/null/null/null/old.example
```

- 失败链路已确认：`module_cforigin_enable()` 在进入 `_module_enable_with_state` 前依次补齐协议 `ws`、path `/origin`、listen `::` 和 edge port `443`；共享 helper 的快照从默认值已写入之后才开始，commit 失败时旧分支又只设置 `.cforigin.enabled = false`，导致内存 state 遗留默认值，而磁盘 state 仍保持旧提交值。

### GREEN / REFACTOR / 验证

- 新增 `_module_cforigin_enable_prepare()`，集中 CF Origin enable 的前置默认值和 `.cforigin.enabled = true` 状态修改。
- `module_cforigin_enable()` 改为调用 `_module_enable_transaction "CF Origin" _module_cforigin_enable_prepare`，成功后继续执行原有 `cforigin_print_cloudflare_hint`；prepare 或 commit 失败时恢复调用前完整 `_G_STATE`，删除旧的局部 enabled-only 回滚。
- 聚焦 GREEN：`test_runtime_cforigin_enable_failure_restores_precommit_defaults` 通过，确认返回码为 `1`，且内存与磁盘同时保持 `false/null/null/null/null/old.example`。
- 完整 fresh-process 回归：探针矩阵返回码 `0`，共 `94` 项 `PASS`，`0` 项失败。
- 最终探针矩阵：`static=47`、`safe=31`、`sandbox=16`、`total=94`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；测试缓存已清理。
- 本切片只使用 sandbox/stub，未启动真实 Xray、cloudflared、systemd/OpenRC，未修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`
- **fixed**：CF Origin enable 的 pre-commit 失败会恢复调用前完整内存 state，不再遗留自动补齐的协议、path、listen 和 edge port 默认值；失败码仍保留，已提交 state 不被覆盖。
- **deferred**：`_module_enable_transaction` 当前只保证其负责的内存 state 快照边界；若 commit 内部已经部分写入 config/state/service/firewall 等 artifact，跨 artifact 恢复仍需 Phase 3 的统一 transaction/apply/rollback 设计和失败注入测试。
- 下一切片：`phase3-slice1-core`，先以最小 RED 证明跨 artifact rollback 缺口，再实现统一事务快照；不得把本切片宣称为完整事务回滚。

## Phase 3 / Slice 1：统一事务快照与回滚核心

### 范围

- 切片：`phase3-slice1-core`
- 目标：建立可复用的事务边界，快照并恢复内存 state、持久化 state/config、服务单元、Argo/ACME/Tunnel 文件、防火墙 managed artifact、sysctl 及相关 backup 文件；事务失败时只删除事务中新建的路径，并保留原文件内容、权限和存在性。
- 入口：`_transaction_run`、`_transaction_begin`、`_transaction_rollback`、`_transaction_end`。
- 集成范围：普通 `_commit`、`_module_enable_commit`、`_module_disable_commit` 与 `_module_enable_transaction` 已通过事务包装接入；本切片不宣称所有 module action 都已在状态修改前建立外层事务。

### RED

- 新增 `test_runtime_transaction_restores_cross_artifact_state_after_commit_failure` 后，旧实现真实失败：commit stub 在失败前写入新 config、state、service、Argo env、Tunnel 与 firewall marker，结果仅返回非零，工件全部保留新值。
- 初始失败输出：

```text
rc=1
memory=false
config=new-config
state={"socks":{"enabled":true}}
service=new-service
env=new-env
tunnel=new-tunnel
fw=iptables:9999/tcp
ports=9999
```

- 修正 probe 的 JSON 输出为 `jq -c` 后，确认失败断言表达的是事务行为而非多行输出格式。
- 新增 `test_runtime_transaction_restores_service_enabled_state_after_commit_failure` 后，旧实现再次形成有效 RED：

```text
AssertionError: failed commit must restore service active and enabled state: rc=1 active=1 enabled=0
```

- 该失败隔离了此前快照只记录 active 状态、未记录 service enable 状态的缺口。

### GREEN / REFACTOR / 验证

- 新增 `_transaction_collect_artifacts`、`_transaction_snapshot_files`、`_transaction_restore_files`，使用事务目录 `files/` 与 tab 分隔 `manifest` 保存路径、存在性及 `cp -a` 文件快照；原先不存在的路径在失败回滚时被删除。
- 新增事务锁获取/释放和嵌套事务复用：事务内 `with_lock` 不重复申请同一锁；事务外继续使用原有 read-modify-write 锁。
- 新增 firewall managed snapshot 恢复：关闭事务新增规则、重新打开快照缺失规则，并保留失败标记。
- `_transaction_rollback` 先恢复 firewall managed rules 和文件 artifact，再恢复 state 及服务运行/enable 状态；中断 trap 在活动事务中执行 rollback 后以 `130` 退出。
- 新增 `svc_is_enabled`：systemd 使用 `systemctl is-enabled --quiet`，OpenRC 使用 `rc-update show default` 解析 enable 状态；服务快照同时记录 active 与 enabled 两个维度。
- `_commit`、`_module_enable_commit`、`_module_disable_commit` 拆分为 `*_inner` 实现与统一事务包装；`_module_enable_transaction` 复用相同核心。
- 聚焦 GREEN：
  - `test_runtime_transaction_restores_cross_artifact_state_after_commit_failure`
  - `test_runtime_transaction_restores_service_enabled_state_after_commit_failure`
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，当前输出共 `95` 项 `PASS`，`0` 项失败。
- 矩阵分类：`static=47`、`safe=31`、`sandbox=17`、`total=95`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；`tests/__pycache__` 已清理。
- 全部测试仅使用 sandbox/stub；未启动 Xray、cloudflared、systemd/OpenRC，未修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`（待独立提交）。
- **fixed**：事务失败时恢复当前覆盖范围内的跨 artifact 文件、managed firewall marker、内存/持久化 state，以及服务 active/enabled 状态；提交辅助函数保持 firewall fail-closed。
- **carried-forward**：disable action 的 pre-mutation 边界、Argo Tunnel 健康/中断/并发失败注入及外部真实 init/service 行为不属于本核心切片的原始验收范围；前两类由后续 `phase3-slice1-integrate` 切片继续收敛，真实 init/service 仍保持隔离，不在宿主验收。

## Phase 3 / Slice 1 Integrate：disable pre-mutation 与 Argo 失败边界

### 范围

- 切片：`phase3-slice1-integrate`
- 目标：将模块 disable/uninstall 的首次 state mutation 纳入统一事务；补齐 Argo enable/disable/uninstall 的跨 artifact 失败回滚、启动后健康检查、SIGINT 回滚和并发事务互斥验证。
- 保持边界：只使用 `X2G_TEST_MODE=1`、绝对 `X2G_TEST_ROOT`、`XraySandbox` 和 service/config/firewall stub；不启动真实 Xray、cloudflared、systemd/OpenRC 或公网 Tunnel。

### RED

- 新增 `test_argo_enable_health_failure_rolls_back` 后，首次执行捕获到真实缺口：

```text
AssertionError: Argo enable must verify Tunnel health after start
```

- 该失败位于 `svc_exec_mut start` 成功后的行为边界：旧路径直接持久化 state，没有调用 `svc_verify_health`，因此健康失败不能触发事务回滚。
- disable/uninstall 和普通 commit 的跨 artifact failure-injection probes 继续验证事务前置边界：失败路径必须恢复内存/持久化 state、config、service、Tunnel/env、firewall marker 及 service active/enabled 状态。

### GREEN / REFACTOR / 验证

- 新增 `_module_disable_transaction_inner` / `_module_disable_transaction`，在执行 prepare/state mutation 前进入 `_transaction_run`；FreeFlow、Reality、VLESS-TCP、SOCKS5、CF Origin、VLESS-XHTTP-H3 及各自 uninstall 路径均改为使用该入口。
- `module_socks_action disable` 也收敛到同一 disable transaction；Argo 保留专用 `module_argo_*_inner`，由公共 transaction wrapper 包裹。
- Argo enable 在 Tunnel service `start` 成功后、`st_persist` 前调用 `svc_verify_health "${_SVC_TUNNEL}" 6`；健康检查失败返回非零，由外层事务执行完整回滚。
- 已通过的聚焦探针：
  - `test_argo_enable_health_failure_rolls_back`
  - `test_runtime_argo_enable_restores_cross_artifact_state_after_start_failure`
  - `test_runtime_argo_disable_restores_service_state_after_commit_failure`
  - `test_runtime_argo_uninstall_restores_deleted_artifacts_after_commit_failure`
  - `test_transaction_interrupt_restores_files_and_state`
  - `test_concurrent_transactions_serialize_failure_and_commit`
- SIGINT 验证：事务中修改 config/state 后收到 `INT`，子进程返回 `130`，config 与 persisted state 恢复到事务前内容。
- 并发验证：两个 fresh subprocess 竞争同一 sandbox lock；timeline 无交叠，失败事务返回 `1`，等待中的成功事务返回 `0` 并保留其最终 config。
- 完整 fresh-process 回归：`python3 tests/probe_regressions.py` 返回码 `0`，共 `105` 项 `PASS`，`0` 项失败。
- 矩阵分类：`static=47`、`safe=32`、`sandbox=26`、`total=105`。
- `bash -n xray_2go.sh` 通过。
- `python3 -m py_compile tests/probe_regressions.py tests/sandbox_runner.py tests/probe_matrix.py` 通过。
- `git diff --check` 通过；未启动真实服务，未修改宿主 `/etc/xray2go`、防火墙、`/etc/hosts` 或公网链路。

### 切片结论

- 状态：`completed-in-worktree`（待独立提交）。
- **fixed**：模块 disable/uninstall 的 pre-mutation 已进入统一事务；Argo health failure、跨 artifact failure、SIGINT 和并发互斥均有 sandbox/fresh-process 证据。
- **deferred**：真实 init/service 行为、真实 cloudflared/Tunnel 健康和公网互通仍未验收；继续保持隔离，不以宿主运行态替代验证。
- 下一切片：`phase3-slice1-finalize`，复核最终 diff、清理临时物、提交本切片，并保留上述真实环境边界为后续独立验收项。

## Phase 3 / Slice 1 Argo lifecycle follow-up：安装与重启健康边界

### 范围

- 切片：`phase3-slice1-argo`
- 目标：补齐 Argo Tunnel 安装启动与 runtime restart 的 service 生命周期、健康检查和失败回滚；验证必须通过真实 sourced shell + sandbox，而不是只做静态 owner 检查。
- 保持边界：继续使用 `X2G_TEST_MODE=1`、绝对 `X2G_TEST_ROOT`、`XraySandbox` 及 service/config/firewall stub；不启动真实 Xray、cloudflared、systemd/OpenRC 或公网 Tunnel。

### RED

- `test_argo_install_tunnel_failure_rolls_back_before_state_commit` 在旧实现中观察到：

```text
svc-call=tunnel2go max=0 mode=optional
state-persist-called
install-rc=0
```

- 该路径会吞掉 Argo Tunnel 启动失败，继续持久化 state 并报告安装成功，违反健康验证完成后再提交的事务顺序。
- `test_argo_restart_health_failure_restores_service_lifecycle` 在旧实现中观察到：

```text
rc=1 active=0 enabled=1
```

- Argo restart 健康检查失败虽然返回非零，但没有恢复重启已改变的 service active 状态，留下服务生命周期漂移。

### GREEN / 验证

- Argo 安装现在使用 `svc_enable_start_verify "${_SVC_TUNNEL}" 6 required`；启动或健康检查失败时停止 Tunnel、调用既有 `_install_rollback`，并在 `st_persist` 前返回非零。
- Argo runtime restart 抽出 `_module_argo_restart_inner`，由 canonical `module_restart_action argo` 通过 `_transaction_run` 执行；restart 或健康检查失败时恢复事务前 service active/enabled 状态。
- 新增测试均通过真实 sourced shell 和临时 sandbox 执行；未依赖宿主服务状态。
- 最新完整 fresh-process 回归、语法、Python 编译和 diff 检查结果以本切片最终验证命令为准。

### 切片结论

- **fixed**：Argo 安装 Tunnel 启动/健康失败不再伪成功；Argo restart 健康失败不再留下 service active/enabled 漂移；相关失败边界有隔离运行态证据。
- **deferred**：真实 init/service 行为、真实 cloudflared/Tunnel 健康和公网互通仍未验收；继续保持隔离，不以宿主运行态替代验证。

## 服务计划与单文件开发

这组记录以 `main` 的 `731128f` 为基线。前面记载的旧协议测试只反映当时的功能。当前 FreeFlow、Argo VLESS、CF Origin 的 CDN 传输为 WS 和 XHTTP。

- 边缘节点的入站和客户端候选共享服务计划。节点目录补充运行时地址和可用性，导出策略再按菜单或批量模式决定是否确认、跳过或导出。明文 VLESS HTTP 需要逐次明确确认，批量默认跳过。Split 单独判断。
- 旧入口字段不再左右固定双入口的可用性、工作台和诊断。Argo VLESS 与 CF Origin 的 HTTPS 443 和 HTTP 80 是客户端入口，保持原回源端口和入站数量。Argo Trojan 继续使用 WS 单入口。
- 事务要求必要备份和服务锁成功。回滚失败时保留快照供诊断，卸载重试重新核实资源归属。第十阶段最终隔离矩阵通过 404/404。
- M11 引入开发模块和确定性构建器。拆分状态存储时曾把旧 `ff.host` 带回新状态，随后清理该字段和多余逗号。定向 3/3 通过，新状态端口为 80，原 8080 保留。21 个模块的最终矩阵通过 409/409，普通用户 2/2，当时工作流选中的 129 项按名称核对全部覆盖。

## M12 模块职责拆分

### M12.1 至 M12.4

- 先检查清单顺序、顶层语句、模板和动态调用，再分离文件锁、状态存储、服务计划与交互提示。因工具执行窗口中断的 14 项回归已完整重跑，14/14 通过。
- 插件加载、注册分派、客户端渲染和边缘节点选择各归一个模块。九个内置协议分别保留自己的插件模板。插件装载、扩展接口和渲染定向测试通过 6/6。
- 配置合成、应用、密钥材料和事务快照分开。测试捕获了迁移时重复的单行 `config_apply`。REALITY 换钥曾在状态写入失败后继续保存 short ID，现在立即返回失败。故障注入相关回归通过 3/3。

### M12.5 至 M12.7

- 拆分服务适配、独立运行、Web 服务、Xray 与隧道单元。事务核心保留快照、回滚和提交，协议操作及菜单动作分别迁出。服务、事务和备份定向回归通过 10/10。
- 分离证书签发、协议适配、草稿管理、隧道更新、核心升级、托管服务卸载和脚本交接。证书、升级、隧道与卸载定向回归通过 12/12。
- 安装计划、节点导出、XHTTP 设置、模块工作台和本地备份分开。诊断、命令行分派及入口分别装配，`main` 仍在末尾。交互、计划、导出与备份等定向回归通过 21/21。

### M12.8 至 M12.9

- 更新[构建说明](SOURCE_BUILD.md)和[模块化审计](SOURCE_MODULARIZATION_AUDIT.md)，将八个新增的结构或故障注入用例加入兼容性工作流。
- 首轮矩阵通过 415/417。修正旧菜单归属断言。首次部署的证书复检暴露了状态模块丢失两项顶层初始化。曾临时在测试内补数组，已撤回该调整。还原原用例并补充变量检查后，先确认两项均失败，再在 `04_state_store.sh` 恢复两个空数组，两项均通过。
- 补全单行和子 Shell 定义检查，明确列出 37 个 XHTTP 工作台函数，并在沙箱中分别加载九份插件输出。共享输入、渲染、传输及服务函数调整归属后，相关定向回归通过 11/11。逐项结果见[审计记录](SOURCE_MODULARIZATION_AUDIT.md)。
- 最终候选的 417 项子进程回归全部通过，普通用户入口 2/2。工作流筛选在本地断网单独运行 137/137，未选择的 281 项不计入该组。没有触发远端工作流、生产部署或服务变更。

## M13 可靠性与内部接口

### M13.1 至 M13.5

- 初次故障注入共七项，六项复现问题，一项确认已停止或尚未安装的服务不会因普通配置更新而启动。
- 临时目录创建失败返回到事务边界。模拟 Argo 卸载中途失败后，真实沙箱中的隧道文件、内存状态和事务上下文均恢复。已有失败快照仍只供诊断，不自动重放。
- 配置更新遇到未知或失败的服务状态时返回错误。手动重启复用强制重载，健康检查通过后才写入哈希并报告成功。保留无 init 测试根的专用状态桩。
- standalone 工作台、预览与安装计划共用保留端口判断。安装计划依据插件申报的端口规则校验。没有 shuf 时从随机起点依次探测不同端口，探测异常立即返回。
- st_get 对缺失字段和 null 成功返回空值，保留 false 和 0，jq 执行失败时丢弃部分输出并返回错误。模块保存与证书指纹读取检查返回值。新增回归和状态归属联合检查通过 8/8。

### M13.6 至 M13.9

- 边缘节点按组传给菜单，名称、链接、客户端输入、类型由同一处追加。Argo 共用临时域名和优选地址选择规则，保留 Split 下行的独立覆盖设置。导出、策略与格式定向回归通过 9/9。
- 清理无调用的端口、菜单、防火墙及旧隧道辅助函数。移除 CF Origin 无效入口端口编辑与分派，保留已保存的旧字段和 Trojan 单入口。旧动作回归检查拒绝操作、无交互、无事务和固定 443/80。分派测试不再用相邻注释作边界，相关回归通过 14/14。
- 共享传输模块负责读取与规范化 XHTTP 配置。菜单完成部署后显式延后展示节点，CLI 保留导出，直接调用 interactive 仍可确认连接。配置、安装与归属定向回归通过 8/8。
- 兼容性工作流沿用原筛选条件，并覆盖本轮新增用例。脚本交接的 EXIT 清理仍需要子进程内的生命周期状态，插件快照仍按注册表和当前状态失效。

### M13.10 本地验收

- 断网逐进程矩阵 425/425，其中 static 47、safe 333、sandbox 45。pytest 额外收集调度器一项。本地按兼容性工作流筛选独立执行 146/146，包含九项新增测试。两组均按名称核对，无漏项。
- 首次降权运行时无法遍历 /root。改用可遍历的临时副本并逐字节核对脚本和测试，UID/GID 65534 下入口测试通过 2/2。
- 52 个有序模块在两个空目录分别生成相同的独立脚本，直接运行与进程替换的帮助输出相同。Bash 语法、构建器完整 ShellCheck、源码和发布物 ShellCheck error 级别、工作流语法与差异检查均通过。
- 以上结果来自本地隔离环境。服务操作使用测试桩，未运行远端 Actions、跨发行版容器或公网端到端部署。
- 独立复核通过。复核人比较了 23 个开发模块的改动，核对生成一致性与插件接口，并另跑合成端口、Argo Split、预览和工作台隔离探针，未发现阻断项。

## M14 性能与可靠事务治理

### M14.1 至 M14.6

- 首轮六个故障注入均复现了问题。后续补充异常退出、升级交接、证书快照、插件输出和 CF Origin 节点测试，并把旧 sysctl 写入测试改为托管文件清理测试。
- 初始化和事务刷新在局部副本中准备状态。UUID 查询失败时停止操作，保留原身份和基线。安装计划一次读取启用模块列表，在证书快照前再次检查 CF Origin 的启用状态，查询失败时中止部署。
- 活动事务收到 HUP 或执行 exit 时尝试回滚。新版脚本通过部署锁交接后恢复 HUP 处理器。测试验证原配置恢复、HUP 退出码 129 和主动退出码 41。
- 首次卸载先检查证书归属，预检失败仍可恢复备份。已开始的卸载保留重试门禁。新部署不再写入全局 ping_group_range。卸载仅删除 root 所有、单链接、内容与旧托管模板逐字节相同的常规文件。
- 安装保留工作目录已有的 0700 权限。插件加载和刷新先检查目录归属、链接及写权限。插件的 enabled 只提供退出状态，普通和加密链接均隔离该回调的标准输出。

### M14.7 至 M14.11

- 批量导出采用与节点菜单相同的候选筛选，跳过已关闭且实现未变的内置插件。复用已有的内置函数比对逻辑。外部插件仍独立加载和检查。CF Origin 不再计算 Argo Split 条件。
- 复查工作台草稿、XHTTP 运行态分支和节点数组后，保留仍由调用方传递的局部状态。目录权限测试改用不安全目录和实际加载行为，移除对特定函数调用文本的依赖。
- 在固定 UUID 和测试地址下，对照 M13 和 M14 的 Argo、CF Origin、FreeFlow 和 VLESS-TCP 组合，WS 与 XHTTP 两轮共导出 17 条链接，结果逐字节相同。

### M14.12 本地验收

- 后台运行时，非交互 Bash 让子进程继承了忽略 SIGINT 的设置，导致四项信号测试失败。用 GNU env 恢复默认信号处理后，四项均通过。启动方式见[构建说明](SOURCE_BUILD.md#本地验证)。
- 断网矩阵按项目分类，用 5 个并发任务逐项调用原有的子进程测试入口。437/437 通过，其中 static 47、safe 342、sandbox 48，逐项核对名称和子进程。另按本地兼容性工作流筛选执行 159/159，UID/GID 65534 入口测试 2/2。
- 52 个模块逐一通过 Bash 语法检查。两个空目录构建结果与发布物逐字节一致，直接运行和进程替换的帮助输出相同。构建器完整 ShellCheck、模块和发布物的 error 级检查、Python 语法、工作流 YAML 和差异检查均通过。额外运行 Ruff，M13 与 M14 的回归文件各有 19 条既有提示，按检查编号、消息和数量对照无新增。
- 独立复核先后发现证书快照漏项、升级交接后丢失 HUP 处理器、普通和加密插件的启用回调输出污染。修复后对最终脚本做了独立静态复核，未发现阻断项。验证限本地沙箱，未运行远端 Actions、跨发行版容器或现网服务。
- 发布物 `xray_2go.sh` 共 11,682 行、505,814 字节，SHA-256 为 `c1d11e7730b2d7ee8894e34b2730383e416aed5d7abb9f15f0201ee6d77d4b98`。

### 同机性能对照

在 Bash 5.2.15 和 jq 1.6 下交替运行 M13 与 M14，每次启动独立沙箱。使用固定测试地址、启用 CF Origin、关闭 Argo。下表是每版五轮耗时的中位数，单位为毫秒。另跑一轮统计 jq 调用次数。

| 操作 | M13 | M14 |
| --- | ---: | ---: |
| 状态初始化 | 239 | 247 |
| 首次插件刷新 | 865 | 872 |
| 再次刷新 | 245 | 239 |
| 工作台渲染 | 176 | 190 |
| 端口预览 | 417 | 415 |
| 服务计划解析 | 204 | 202 |
| WS 导出 | 939 | 889 |
| XHTTP 导出 | 1,238 | 1,188 |
| 批量导出 | 1,524 | 1,031 |

批量导出中位耗时减少 32.3%，jq 调用从 24 次降至 16 次。WS 从 15 次降至 14 次，XHTTP 从 20 次降至 19 次。六次运行结束时，管理脚本 Bash 进程的 RSS 中位数从 12,994 KiB 升至 13,070 KiB。该读数不含子进程峰值或常驻服务。工作台渲染与初始化的中位耗时也有上升。数据只代表本机这组输入。

## M15 安全、可用性和性能实施记录

M15 按[实施计划](superpowers/plans/2026-12-26-m15.md)推进。源码仍以 `src/` 为唯一开发源，52 个模块构建的 `xray_2go.sh` 已同步共享工作区，计 11,803 行、512,143 字节，SHA-256 为 `b0dd14de2ba0551a3f4115e31731dbd719aa5fd46d91463786e9a1a5740756a2`。

### 变更概述

- 敏感 JSON/凭据从 jq argv 移至 stdin、进程替换或受控文件读取，覆盖状态更新、HTTP/SOCKS、内置 inbound、复合 XHTTP 配置、Cloudflare Zone 请求头及 UUID 校验。状态读取失败保留错误语义。
- 本机备份以已提交磁盘状态规范化，恢复前检查备份归属、结构、端口、身份与兼容性；Argo 本地回源同步保持 Tunnel 原活动状态。卸载完成后退出旧菜单，损坏备份选择支持重试。
- 服务诊断区分平台未知与已确认停服，写入前拒绝空入站；停止服务时只报告保存，不报告已加载。失败回滚后可按条件保留草稿重试，安装计划重置失败不伪报成功。
- 节点 URI 使用实际监听地址、正确编码 IPv6；通配公网 IPv6 保留单层方括号。明文授权提示标明目标。首页和入站页批量读取状态，不把查询错误伪装成未启用。
- 菜单尊重 NO_COLOR、非交互门禁和终端宽度；插件刷新删除无必要外部 basename，Edge 计划与严格 JSON 对象验证合并一次 jq。删除无内部调用且无已知兼容职责的八个旧安装 toggle、module_cforigin_show 与 _MENU_CX 检查；保留 SS2022、XHTTP 和动态插件接口。

### M15 本地验证

- 最近一次独立复核曾报告 **FAIL**：真实外部插件 `enabled` 返回非零而 `inbound` 输出 `null` 时，全内置关闭仍生成 `[null]`，旧实现允许应用并覆盖有效备份。已修复并经新的独立复核 **PASS**：备份与应用共用正向校验，只接受一个非空数组，元素必须是含非空协议字符串的对象；`[]`、`[null]`、`[{}]`、非法 JSON 和空输入均拒绝，正常外部入站仍接受。Reality 预设输出失败回归已启用 `set -e`，用 `declare -p` 分别比对状态和两个数组；独立复核确认三项失败均能触发回归。
- 断网 fresh-process 探针矩阵 466/466（static 48、safe 369、sandbox 49，466 个不同 PID，失败 0）；pytest 另收集 1 个矩阵调度器。共享工作区实际工作流兼容筛选 169/169，普通 UID/GID 65534 的入口 2/2。
- 针对两项独立复核发现分别加入回归：通配 IPv6 公网地址只出现一对方括号；_workpage_ready 完成用户补充后才保存失败重试快照。修复后焦点筛选 5/5，包含 IPv6、草稿重试和已有行为。
- 本次修复焦点 4/4，`m15_` 专项 29/29；新的独立 verifier 对空入站门禁、外部插件 ABI、malformed enabled、预设失败回归及单文件一致性报告 PASS。此前修正 PTY 测试器后卸载生命周期/重试/信号五项 5/5。52 模块、构建器与发布物逐个 `bash -n`，构建 `--check`、两次空目录构建比对、两种帮助入口比对、构建器完整 ShellCheck、源码和发布物 error 级、Python AST、工作流 YAML 和脚本语法检查均通过。Ruff 对 `tests/probe_regressions.py` 报 19 条，对 `tests/` 共报 24 条，均退出 1，与冻结基线相同。
- 下表为同机基线与**此前候选**各 20 轮纯计时（毫秒中位数/P95），另以轮次 0 统计 jq；未对本次修复后的发布物重测性能：

| 操作 | M14 中位/P95 | M15 中位/P95 | jq M14→M15 |
|---|---:|---:|---:|
| 状态初始化 | 248 / 255 | 251 / 260 | 4→4 |
| 首次/再次插件刷新 | 880 / 905；244 / 247 | 840 / 860；214 / 219 | 0；0 |
| 工作台 / 端口预览 / 服务计划 | 188 / 192；414 / 425；203 / 211 | 185 / 193；362 / 373；162 / 169 | 2→2；5→4；2→1 |
| WS / XHTTP / 批量导出 | 953 / 970；1257 / 1265；1327 / 1343 | 904 / 924；1200 / 1236；1285 / 1342 | 15→14；20→19；21→20 |
| 单模块首页 / 列表 | 931 / 946；947 / 968 | 76 / 86；101 / 103 | 15→1；15→1 |
| 混合首页 / 列表 | 1591 / 1622；1608 / 1640 | 156 / 169；172 / 175 | 26→2；26→2 |

### 未达成和限制

首页、列表改善显著；批量导出约 1.285 秒、20 次 jq，未达到 600 ms/10 次预算。状态初始化、工作台、预览、计划及链接导出等目标也未全部达成，不以局部提速宣称整体性能达标。

此前候选的断网单核亲和性抽样不能替代受限 1 vCPU、256 MiB、无 swap 环境测试，该环境未测。`idle2.out` 记录根进程全程最大 RSS，中位 12,876 KiB、最大 12,960 KiB，并非空闲 RSS；启动子树抽样峰值中位 47,344 KiB、最大 47,704 KiB。`pressure2.out` 菜单批量查询峰值 79,504 KiB，`rollback-pressure.out` 模拟事务保存失败峰值 79,900 KiB，两者均包含 Python worker，后者不是真实回滚压力测试。抽样总 RSS 不是 PSS/cgroup 峰值。未运行组合及空闲 RSS 仍未测。未测 OOM、实际安装峰值、真实 Xray/cloudflared 常驻资源。没有真人授权，用户任务完成率、手机 SSH、真实网络及客户端导入均未测。未验证远端 Actions、六种容器发行版及真实 systemd/OpenRC 部署。

## M16 跨发行版兼容与导出性能

基线为 `2ce1fa0`。本轮先核对远端兼容工作流，再复现六个失败用例，测量受限资源和导出热点，最后做隔离回归及独立复核。七项目标仍按[验收口径](REFACTOR_PLAN.md#当前项目目标与验收口径)分别判断。

### M16.1 与 M16.2 兼容性

- GitHub Actions 运行 `51933751907` 的三个 Alpine、两个 Debian 和一个 Ubuntu 作业均失败。旧版在宿主通过的 169 项筛选未能覆盖这些环境差异。
- Alpine 3.24.1 的 Bash 5.3.9 在 musl 的 C locale 中将高位字节映射到 U+DFxx。原校验拒绝合法中文。现在取低八位，再检查 UTF-8 序列，保留过长编码、代理区、越界码点、NUL 和截断输入检查。
- 纯 ASCII 直接通过 UTF-8 步骤。数字检查改用项目已有的 awk，按行遮去字符串后拒绝外部 BOM 和非标准数字，每次解析增加一个 awk 进程。解析器仍要求单个对象。180 组转义、中文、数字样本与修正字节读取后的 Bash 实现判定一致。增加 awk 失败及转义边界回归。
- 缺少 ss 和 netstat 时，三个工作台用例原本读不到沙箱 TCP 表。补充空闲表后从 3 个失败变为 3 个通过。独立服务用复制的 Bash 等待 FIFO，避免复制多调用程序后按错误名称启动，仍检查真实 PID、inode、中断和回滚。加密测试显式执行 `valid_pair`，此前仅定义函数。
- 本地无网络 Alpine 容器配合宿主 jq 1.6 重跑六项均通过。远端矩阵各自安装的软件版本尚未重跑。

### M16.3 同机性能对照

固定合成 UUID、入口 `192.0.2.10` 和域名 `origin.example.org`，仅启用 CF Origin。新建沙箱，初始化并刷新插件，依次执行 WS 指定模块、XHTTP 指定模块和 XHTTP 全插件收集。基线和候选每轮交换先后顺序。第 0 轮独立统计 jq，随后各 20 轮纯计时，P95 取升序第 19 个。表内时间为中位数 / P95，单位 ms。

| 操作 | 2ce1fa0 | M16 候选 | jq 次数 | 中位数预算 |
| --- | ---: | ---: | ---: | ---: |
| WS | 935 / 999 | 474 / 501 | 14 → 7 | ≤500 |
| XHTTP | 1,224 / 1,370 | 480.5 / 519 | 19 → 7 | ≤700 |
| 全插件批量 | 1,311 / 1,396 | 554.5 / 617 | 20 → 8 | ≤600，jq ≤10 |

目录合并读取计划与本次状态。客户端投影共用 VLESS 身份校验、可见字段白名单和 XHTTP 设置。仅在授权后生成客户端输入，保留 Argo 运行时域名、分离节点、加密校验及外部插件分派。三项中位数和批量 jq 预算通过，批量 P95 仍高于 600 ms。结果只覆盖上述输入，不外推到九模块同时启用或真实网络。

同机另做 20 轮配对，初始化后设置同一 CF Origin WS 样本，端口探测模拟空闲。下表也是中位数 / P95，单位 ms。只有服务计划达到对应预算。

| 操作 | 2ce1fa0 | M16 候选 | 两侧 jq 次数 | 中位数预算 |
| --- | ---: | ---: | ---: | ---: |
| 新状态初始化 | 254 / 267 | 251.5 / 267 | 4 | ≤150 |
| 首次插件刷新 | 847 / 861 | 842 / 866 | 0 | ≤500 |
| 再次插件刷新 | 213.5 / 225 | 211.5 / 217 | 0 | ≤100 |
| 工作台行生成与表格渲染 | 182.5 / 202 | 182 / 192 | 2 | ≤100 |
| 端口预览 | 366 / 403 | 288.5 / 299 | 4 | ≤200 |
| 服务计划 | 164 / 170 | 80 / 83 | 1 | ≤100 |

### 受限资源复测

本地 Alpine 镜像仅提供隔离容器，使用只读挂载的 Bash 5.2.15、jq 1.6 和合成夹具。cgroup v2 的 CPU 配额为 100000 / 100000，内存上限 268435456 字节，swap 上限与用量均为 0。单 VLESS-TCP 和五模块混合分别跑 20 轮，混合组另含 Argo WS、FreeFlow WS、Reality TCP、CF Origin WS。基线与候选分批测量，候选两组各用独立容器并行执行。

每轮经 PTY 进入首页，稳定等待后将端口从 1234 改为 4322，导出并返回，再改为 4323。在配置和状态均写入后令防火墙操作失败。两版本各 40 轮均验证真实事务回滚、两份文件逐字节恢复、内存恢复和事务目录清理，未观察到 OOM、挂死或遗留进程。服务、端口探测、公网地址及防火墙使用替身。

下表为候选 RSS，单位 KiB，每格为中位数 / P95 / 最大值。末列按单模块、五模块分别列出超标轮数。空闲测根 Bash，其余阶段加总采样时仍存活的管理进程，排除监控器。最大采样间隔约 44 ms，可能漏掉短时峰值。

| 阶段 | 单模块 | 五模块 | 超标轮数（各 20 轮） |
| --- | ---: | ---: | ---: |
| 空闲，目标 ≤12,288 | 12,422 / 12,488 / 12,516 | 12,416 / 12,476 / 12,524 | 19、19 |
| 启动树，目标 ≤65,536 | 47,062 / 47,608 / 54,196 | 48,436 / 55,856 / 56,492 | 0、0 |
| 编辑保存树 | 64,288 / 65,048 / 65,100 | 64,692 / 72,260 / 72,300 | 0、3 |
| 菜单导出树 | 76,164 / 77,008 / 77,036 | 75,962 / 76,508 / 76,600 | 20、20 |
| 失败回滚树 | 64,600 / 65,312 / 65,344 | 64,982 / 72,504 / 73,008 | 0、4 |

基线空闲中位数分别为 12,446、12,432 KiB，导出树最大值为 77,064、76,684 KiB。候选仍未达到 RSS 目标。RSS 加总重复统计共享页，整批容器的 `memory.peak` 分别为 15,855,616 和 16,777,216 字节。五模块菜单从选择导出到返回首页，含两次自动确认，基线中位数 5,432.5 ms，候选 4,195 ms。此路径包含交互及七条链接，不能套用单 CF Origin 批量计时。

### M16.4 集成与验收边界

- 52 个模块生成 `xray_2go.sh`，11,802 行，513,133 字节，SHA-256 为 `a3e9bbbc23d181805532382d28b72409e921ed8f51611bd822c73d5ca4ec669e`。
- 只读独立复核通过。35 个合成场景、57 条对照记录覆盖五模块 XHTTP、旧占位、覆盖项、Argo 分离与加密、CF Origin H3、IPv6、WS 和无效材料。与基线的输出、诊断和退出码差异为 0，监测的合成敏感标记在非预期输出和 jq 参数中命中 0 次。最终数字校验追加宿主 awk 与 BusyBox awk 对照，17 组 JSON、8 个节点场景均无差异。
- 40、60、80、120 列各 24 行的无颜色 PTY 下，以单个 VLESS-TCP IPv6 入站重放首页、入站列表、工作台、维护、节点查看和返回。状态与健康检查使用替身。四种宽度均可完成，未在其他页面发现分享链接。真人任务、手机 SSH、剪贴板和客户端导入未测。
- 断网新进程矩阵 467/467，含 static 48、safe 370、sandbox 49，共 467 个不同 PID。按工作流表达式实际收集的 170 个用例全部包含在通过集合中。另以 UID/GID 65534 重跑两个入口，2/2 通过。
- 逐模块 Bash 语法、源码和单文件 ShellCheck 错误级检查、构建器 ShellCheck、构建一致性、空目录复建与帮助比对、工作流 YAML 和脚本语法、Git 差异空白检查均通过。Ruff 仍退出 1，修改的探针文件 19 条与基线一致，测试目录共 24 条。
- 未统计各操作的进程创建总数。安装与生产服务、真实发行版服务管理、多人无协助完成率及全组合资源压力尚无完整验收证据，暂不能判为七项全面达标。

## M17 插件刷新、工作台和事务验证

对照为未提交的 M16 单文件（见上一节），不是 Git HEAD。开发源仍是 `src/modules.list` 指定的 52 个模块，不直接维护拼装文件。未添加运行时依赖、后台服务或第二套发布入口。

- 初始化：仅新建状态直接验证 UUID 并填入已与规范化结果比对的模板；已有状态仍按原流程迁移。端口查询失败不再冒充成功的 0。
- 刷新：批量核对文件元数据、内置模板和已发布定义，差异逐个复查。外部插件每次隔离加载，保留文件归属、链接、权限和加载失败时的旧实现保护。名称按完整 ASCII 标识符校验。
- 工作台：同一次 jq 生成行和表格，保留显示编号所用的原始行。读取启用状态失败不能触发停用或提交。菜单采集不重复调用外部 enabled，link 失败时不发布部分结果。
- 验收中间版本 `52bf895280f9` 虽通过 479 个独立探针，仍被独立复核否决：插件顶层变量可能污染函数归属、替换解析器省略 enabled 时端口规则与入站不一致、jq 1.6 空白输入可能被视作启用。最终验证不能沿用该版本的绿灯。

### 动作与状态归属

`src/16_module_workbench.sh` 的 `_workpage_rows → _workpage_action → _workpage_edit` 共用同一行的内部动作键。表中列出条件动作，不是固定显示编号。模块字段归 `.<id>`，端口归 `.ports.<id>`。测试名省略 `test_`。

| 模块 | 配置动作及主处理器 | 专项回归 |
| --- | --- | --- |
| Argo | 模式、传输、入口地址、TLS、端口、心跳、加密由工作台处理；固定域名、凭证、回源端口、认证、Trojan 密码转 `install_plan_argo_*`；分离和高级项转 `_argo_split_menu`、`_argo_xhttp_menu` | `workpage_argo_dynamic_host_and_tls`、`argo_xhttp_menu_and_runtime_rollback`、`lean_argo_change_scope` |
| CF Origin | 传输走 `_cforigin_save_transport`；域名、回源、路径、监听、H3 走 `install_plan_cforigin_*`；入口地址、心跳、加密、证书、高级项分别走工作台、`_workbench_certificates`、`_cforigin_xhttp_menu` | `cforigin_xhttp_menu_profiles_and_links`、`console_pty_cert_from_workbench_retries_after_rollback` |
| Reality | `install_plan_reality_*` 处理传输、端口、SNI；加密、目标网站和高级项走工作台、`_reality_site_menu`、`_direct_xhttp_menu` | `reality_site_workbench_and_checked_changes`、`workpage_reality_key_reset_confirmation` |
| FreeFlow | `install_plan_ff_*` 处理模式、端口、路径；心跳、加密和高级项走工作台及 `_direct_xhttp_menu` | `freeflow_and_direct_h3_xhttp_workbench_profiles` |
| VLESS TCP | `install_plan_vltcp_update_port/listen` 及工作台加密 | `workpage_batch_and_cancel`、`console_pty_stopped_exports_and_port_edit` |
| VLESS XHTTP H3 | `install_plan_vlquic_update_port/listen`、`_workbench_certificates`、`_direct_xhttp_menu` | `freeflow_and_direct_h3_xhttp_workbench_profiles` |
| SOCKS5 | `install_plan_socks_update_*` 处理端口、监听、用户、密码 | `socks5_module_option_and_plugin_contract` |
| HTTP | `install_plan_http_update_*` 处理端口、监听、用户、密码 | `http_proxy_module_option_and_plugin_contract` |
| SS2022 | `install_plan_ss2022_*` 处理端口、监听、算法和密钥重置；密钥模式只读 | `ss2022_runtime_switch_and_rotation_preserve_profile` |

- 共用启停键只改草稿；VLESS 加密的认证、模式、Vision 和轮换归 `.enc`，由 `_enc_prepare` 准备材料。高级 XHTTP 的模式、服务端及客户端 Extra、Padding、XMUX 和 Argo 分离经 `_xhttp_validate_profile`、`_xhttp_store_profile`；工作台子菜单不自行提交。仅改 XHTTP 客户端字段仍保守地执行完整校验，不把它当作已证实无服务端影响的入口字段。
- `_workpage_ready` 后，install 只留草稿，quick 走 `install_execute_current_plan` 部署事务（正式入口仅 Reality、VLESS TCP、CF Origin、Argo），runtime 走 `_transaction_run → _workpage_apply`。后者区分仅持久化、停用、固定隧道变更及 `_commit_inner`。正常状态发布汇合到 `st_persist → _st_persist_inner → atomic_write_secret_with_backup`，不包括事务恢复、卸载和其他文件。
- 运行态有未保存输入时阻止维护动作。节点查看走 `_menu_nodes`，卸载、Argo 重启、Reality 密钥重置经 `module_dispatch`，Argo 检查走 `argo_check_health`，运行态证书及网站走独立提交。编号探针按三种模式分进程，避免单进程 60 秒上限，保留九模块 × WS/XHTTP × 全部显示编号和非法键断言。结合 `common_module_actions_are_owned_by_registry_metadata`、`workpage_ui_numbered_actions_and_dirty_guards`、`workpage_encryption_pair_and_rotation` 检查分派。此映射不是逐键真实部署、重启和故障注入的证明。

### 同机配对数据

固定合成 UUID、origin.example.org、192.0.2.10，只有 CF Origin 启用，端口替身返回空闲；工作台为 WS 运行态，指定导出后切换 XHTTP，批量为全插件收集入口。菜单另用 VLESS TCP 单模块或加 Argo、CF Origin、FreeFlow、Reality 五模块。每版本各 20 次，新沙盒交替顺序。时间为中位数/P95（排序第 19 项），单位 ms。另用无计时轮跟踪子进程创建和 exec 事件，不读取命令参数；jq 调用包装器另计。计数列为 M16 → M17。

| 场景 | M16 | M17 | 子进程 | exec | jq |
| --- | ---: | ---: | ---: | ---: | ---: |
| 初始化 | 251.0/256 | 62.0/65 | 13 → 7 | 5 → 3 | 4 → 1 |
| 首次刷新 | 848.5/861 | 500.5/509 | 129 → 130 | 71 → 71 | 0 → 0 |
| 再次刷新 | 215.0/217 | 92.0/94 | 91 → 38 | 51 → 23 | 0 → 0 |
| 工作台 | 188.5/195 | 130.0/135 | 9 → 6 | 3 → 2 | 2 → 1 |
| 端口预览 | 286.0/295 | 176.5/189 | 22 → 13 | 6 → 4 | 4 → 2 |
| 服务计划 | 81.5/89 | 81.0/84 | 2 → 2 | 2 → 2 | 1 → 1 |
| WS指定 | 462.5/480 | 456.0/473 | 20 → 18 | 10 → 10 | 7 → 7 |
| XHTTP指定 | 466.5/485 | 459.0/466 | 20 → 18 | 10 → 10 | 7 → 7 |
| XHTTP批量 | 543.5/558 | 533.5/540 | 30 → 22 | 11 → 11 | 8 → 8 |
| 单首页 | 76.0/80 | 76.0/79 | 6 → 6 | 2 → 2 | 1 → 1 |
| 单列表 | 101.0/111 | 103.5/111 | 14 → 14 | 2 → 2 | 1 → 1 |
| 五首页 | 158.0/162 | 158.0/163 | 14 → 14 | 3 → 3 | 2 → 2 |
| 五列表 | 170.5/178 | 173.0/181 | 18 → 18 | 3 → 3 | 2 → 2 |

### M17 最终验收

- 发布物由 52 个顺序源模块生成，11,922 行、518,489 字节，SHA-256 为 67fc8f1f9ef65cb26335b0ff24a7b2c0daccba8b9acde43b2635b87708359b61. 相对冻结 M16 增加 120 行、5,356 字节；无新增运行时依赖、常驻进程或第二种发布入口。
- 最终 fresh-process 矩阵 483/483、483 个不同 PID，分类 static 48、safe 386、sandbox 49，所有 rc 为 0。当前 CI 筛选收集 186 项，实际执行 186 passed、298 deselected；其中 14 个 M17 探针全部包含。
- PostgreSQL 本地镜像内 Alpine/BusyBox 加宿主 jq 的隔离兼容探针 21/21；最终以 UID/GID 65534 在可遍历临时副本重跑两个无特权入口，2/2 通过。逐模块 Bash 语法、ShellCheck 错误级、Ruff、工作流 YAML 和 run 脚本语法、AST、独立目录构建比对、help、build --check、git diff --check 均通过。
- M17 的 enabled 空状态测试会先 plugin_refresh_runtime 并验证九个已加载 predicate 的 boolean-true 静默正例；空/纯空白/空数组/null/多 JSON 负例与 port_of 空白失败另测。独立复核按同一生成物 SHA 对 staging、替换 resolver、enabled 谓词和四项工作台动作保护通过。
- 组合导出覆盖九内置模块加一外部插件。与冻结 M16 的 10 条合成链接 SHA-256 均为 4a8953cd11e0f6ce6f404d6eef120b56baaf6b27637bd6087a0812b550bc13d8；客户端白名单、IPv6/H3、敏感请求头和密钥不进入非授权 argv、链接或诊断。此为合成材料，不表示真实服务端导入验证。
- PTY 无色界面以 40/60/80/120 列各跑一次，每种均完成导航且未发现过宽行；80 列另对 M16 与 M17 各 20 轮，全部 40 轮无过宽。以同一回放完成单 VLESS-TCP IPv6 首页、列表、工作台、维护、节点查看和返回，状态/服务依赖用替身。一次回放从首页至节点查看为两个选择；不替代真实终端、手机 SSH 或真人可用性任务。
- 独立 verifier 对上列 SHA 给出 PASS；它没有复核生产服务部署，也不代表外部 CI 已成功。

### 受限容器 RSS（KiB）

每版本 20 轮，每轮分别启动一个和五个模块；测量树内仍存活的管理进程 VmRSS 采样和。fixture SHA-256 为 cff76616e63aa5e9c00e800d4a9f6e108577b16f7ef4ddfb6776ba3a8a32dd51. 每容器 1 CPU、256 MiB，memory-swap 同限且 swap 使用为 0。共 40/40 条记录逐轮配置与链接验证通过，OOM、kill、回滚残留均为 0。表项为中位数/P95/最大值（超过目标轮数）；空闲目标 12,288 KiB，其余目标 65,536 KiB。

| 阶段 | M16 单模块 | M17 单模块 | M16 五模块 | M17 五模块 |
| --- | ---: | ---: | ---: | ---: |
| 空闲 | 12242/12284/12348 (1) | 12550/12668/12684 (20) | 12240/12284/12348 (1) | 12576/12624/12688 (20) |
| 启动 | 46570/53932/54216 (0) | 57124/58148/58344 (0) | 48084/55848/55984 (0) | 57248/58148/58228 (0) |
| 编辑保存 | 62848/70768/70868 (5) | 51804/59900/60652 (0) | 70560/71024/71296 (20) | 67308/71900/72412 (10) |
| 导出 | 62630/70928/71036 (5) | 63218/71292/71732 (4) | 70226/71000/71076 (18) | 63816/72292/72320 (9) |
| 失败回滚 | 62964/70804/70924 (6) | 51864/60988/60996 (0) | 70804/71268/71460 (19) | 64570/72040/72496 (9) |

候选树空闲单/五模块中位数 12,550/12,576 KiB，均 20/20 轮超过 12 MiB；启动树未超 64 MiB。编辑和回滚树相较 M16 有改善，但五模块编辑、导出、回滚仍分别 10/20、9/20、9/20 轮超 64 MiB。最大采样间隔 24,328 微秒。RSS 对共享页按进程相加可能重复；未以容器 memory.peak 替代该门槛。


### 未达预算与外部验收缺口

重复 20 轮的首次插件刷新中位/P95 为 500.5/509 和 501/510 ms，仍略高于 500 ms 中位预算。工作台行/表格为 130/135 和 129/133 ms，高于 100 ms；预览、批量导出、WS/XHTTP 和菜单路径的已测预算满足。进程事件与 jq 计数分别在独立无计时采样轮测量，未把计数包装的时间当作纯计时结果。

本地测量、矩阵绿灯和独立 PASS 不能关闭以下门禁：未重新触发 Debian/Ubuntu/Alpine 原生 GitHub Actions；没有 systemd/OpenRC 的真实安装、服务启动与故障恢复；没有生产常驻资源数据；没有 5 名新手与 5 名熟练用户各 10 项任务、手机 SSH、真实网络和客户端导入。未操作宿主配置/服务/证书/DNS/Tunnel，未提交、推送或部署。七项目标仍按下方计划逐项判定，不宣称全部生产验收完成。

## M18 首次刷新与工作台复测

本轮从未提交的 M17 单文件 `67fc8f1f9ef65cb26335b0ff24a7b2c0daccba8b9acde43b2635b87708359b61` 出发，保留 52 模块、Bash 单文件入口、插件接口与服务管理方式。最终生成物 `ade86748d63a1e449e0cb46f756a19048ad6c505a8868ef4b1bcbb4dce04d95d`，11,943 行、519,300 字节，增加 21 行、811 字节。

### 实现与取舍

- `src/04a_plugin_loader.sh` 在隔离的命令替换中读取插件。先保存原有函数名，加载后用 Bash 内建 `compgen` 直接把第二份清单送入 awk，保留精确名称差集、逐插件语法检查和失败传播。普通调用仍输出定义，加载路径成功后才填充调用方的局部变量。插件顶层赋值与 `set --` 不回流。
- Bash 字符串差集实验未通过隔离测试，已弃用。用 Bash 数组代替 cat 输出模板也未观察到提速。早期管道版 `d6b83ba1` 的 40 次启动全部超过 64 MiB，最终版去掉加载时重复的命令替换，保留一次隔离。
- `src/16_module_workbench.sh` 与 `src/16_menus_and_workbench.sh` 在同一调用栈传递列宽和标题，保留原单参数输出。字符宽度计算对码点低于 768 的字符提前返回。工作台仍以一次 jq 生成行和表格，无跨页缓存。一次诊断中空输入执行该 jq 也需约 109 ms，保留中文折行、脱敏与动作编号校验。
- 九内置模块在 40、60、80、120 列运行态下，表格和交互动作 JSON 合计 60,344 字节，两版 SHA-256 均为 `2f6ba2213ab43ecb4b87cb39c45eda94422ebc90e6e6859edb7ee5c5beef16de`。输入含中文、控制字符、组合字符和 emoji。这组对照直接调用渲染器，PTY 另由回归探针覆盖。

### 同轮时延

使用独立断网 XraySandbox，固定 UUID、CF Origin WS、合成域名和入口地址，关闭 Argo。每轮每版新 Bash，交替顺序各 20 轮，`EPOCHREALTIME` 计时，列出中位数和第 19 个排序样本，单位 ms。每步输出摘要相同。资源和计数另测。

| 操作 | M17 中位/P95 | M18 中位/P95 | 子进程 / exec / jq，M17 → M18 |
| --- | ---: | ---: | --- |
| 首次刷新 | 502/519 | 450/461 | 130/71/0 → 121/71/0 |
| 再次刷新 | 92/98 | 92/93 | 38/23/0 → 38/23/0 |
| 工作台行表 | 134/149 | 123.5/135 | 6/2/1 → 4/2/1 |
| WS 状态批量导出 | 533/577 | 532/559 | 22/11/8 → 22/11/8 |

另轮用 ptrace 只计子进程创建和 exec 事件，jq 包装器只写调用次数。单次及两次执行 /bin/true 分别校准为 1/1 和 2/2。首次刷新满足 500 ms，工作台中位仍超过 100 ms 目标 23.5 ms。此处批量为 WS 状态，不沿用 M17 的 XHTTP 批量数字。宿主在导出后再绘制首页的根 Bash RSS 中位为 13,806 → 13,846 KiB，与容器启动后空闲的采样点不同。

### 新夹具资源对照

重新构建非 PTY 夹具，输入清单 SHA-256 为 `b1d6317edffae65bca1b82b48d997804eceb4a8be318604af8271807b8f4d3f7`。两版在同一新夹具重测，不拼接历史结果。每版单 VLESS-TCP 和五模块各 20 个独立容器，最多四个并行，每容器 1 vCPU、256 MiB、禁 swap、断网、只读根和 tmpfs。使用本地 postgres:17-alpine 与宿主 Bash、jq、GNU mktemp 和所需库。单用该镜像的 BusyBox mktemp 时，带 .json 后缀的临时文件模板在基线保存时返回 Invalid argument。工作流安装 coreutils，本项未验证纯 BusyBox 下的配置保存。

在合成根初始化并持久化状态后重新读取，刷新插件、渲染首页，空闲 0.4 秒。工作台编辑 1234 → 4322，核对入站、状态并导出 1 或 5 条链接。再写 4323，防火墙替身核实配置与状态均已落盘才报错，要求两文件逐字节恢复、内存状态一致且无事务目录。服务、端口、地址和防火墙使用替身，不启动 Xray 或 Tunnel。启动含合成状态准备。监视器每次扫描后休眠 1.8 ms，空闲取根 Bash，其他阶段合计容器内除监视器外各进程的 VmRSS。共享页可能重复计入，短峰可能漏采。单位 KiB，列为中位/P95/最大（超标次数），空闲上限 12,288，其余 65,536。

| 阶段 | M17 单 | M18 单 | M17 五 | M18 五 |
| --- | ---: | ---: | ---: | ---: |
| 启动 | 57026/57732/57812（0） | 57224/57988/58196（0） | 57146/57644/57816（0） | 57144/57692/57708（0） |
| 空闲 | 12552/12660/12688（20） | 12566/12676/12704（20） | 12572/12676/12684（20） | 12528/12612/12696（20） |
| 编辑保存 | 51908/59912/60908（0） | 52206/60276/61124（0） | 64408/72120/72376（7） | 71262/72092/72372（12） |
| 批量导出 | 63454/71908/72196（7） | 63362/72248/72356（3） | 71690/72384/72440（13） | 71102/71836/72260（13） |
| 失败回滚 | 51898/60724/60844（0） | 52184/60084/60620（0） | 71598/72576/72720（12） | 71806/72156/72760（16） |

两版最大采样间隔依次为 27,648、34,472 微秒。80 轮均通过导出条数与回滚检查，容器 OOM 和监视器检测到的残留子进程均为 0。

为复查五模块编辑与回滚，沿用同一夹具再各跑 20 轮，仅将调度范围缩至五模块。第二批 M17 → M18 编辑超标 10 → 14 次，导出 17 → 19 次，回滚 9 → 12 次。两批合计各 40 轮，编辑 17 → 26 次，导出 30 → 32 次，回滚 21 → 28 次。第二批 40 次恢复检查也全部通过。两批编辑和回滚超标频次均增加，按资源回退记录。瞬时峰值接近，采样间隔有波动，尚不能确定原因。最终版 60 次启动均达标，60 次空闲均超标。

另一次仅用于归因的五模块采样中，编辑、导出和回滚峰值分别为 72,224、72,152、72,300 KiB，均为六个同时存活的 Bash 进程。根 Bash 空闲为 12,524 KiB。优化首刷和渲染没有消除事务与导出路径的嵌套命令替换。保留插件隔离、失败时丢弃部分输出、事务回滚和权限检查。未通过取消校验、降低门槛或改用容器占用数值来判定达标。

### 回归和边界

- 断网 fresh-process 485/485，485 个不同 PID，48 static、388 safe、49 sandbox。新增 `test_m18_plugin_function_inventory_cannot_be_replaced_by_plugin`、`test_m18_workpage_style_and_heading_keep_stdout_contract` 均先验证失败再修复。本地按工作流筛选实际执行 188 项全部通过，另有 298 项未选。独立复核最终插件加载路径通过，覆盖改写已有函数、清单、隔离与失败发布。
- 本地 Alpine 3.24.1 原生 Bash 5.3.9、BusyBox 与宿主 jq 的混合容器中，14 个 M17 和 2 个 M18 探针通过。UID/GID 65534 两个入口通过。无色 PTY 下合成已安装 VLESS-TCP IPv6，在四种宽度回放首页、入站、工作台、返回及节点查看，均无非链接行超宽或链接出现在其他页面。
- 逐模块 Bash 语法、构建器 ShellCheck、模块和生成物 ShellCheck 错误级、Ruff、Python AST、工作流 YAML 和 run 脚本语法、构建一致性、独立目录重建比对、帮助入口与差异空白检查通过。
- 六个原生发行版的远端 CI、真实内核与服务管理器、生产安装峰值及常驻资源、真人任务、手机 SSH 和客户端导入均未重验。本阶段没有提交、推送或部署。

## M19 外部依赖兼容性

本地候选 `8916e129c2a7b9df888f93bbe38944d74f2d678c43dfaade35d90ee0a5a210d1` 保留 52 个模块和单文件入口。ACME 按请求指定 CA 和邮箱，不直接改写账户文件，未知跳过原因停止签发。Cloudflare 只在查询成功且结果为空时继续查父域。Xray 密钥、版本、发布摘要和 cloudflared 日志按已知格式校验，脚本回调优先检查能力版本。初版断网回归 494/494 通过，后续独立复核发现错误日志可触发临时隧道健康误报，已在 M20 补测并修正。

## M20 五模块进程树与失败处理

M19 为本轮基线。M20 单文件 SHA-256 为 `01f37abea30ea3e45b9677dde0cb6a1d9cf3173ed93e508f89fe0be0b8a01a77`。

- 临时隧道只接受合法主机和可选的根路径斜杠，排除申请接口 `api.trycloudflare.com`。申请超时后域名查询和健康检查均须失败，后续取得有效域名可恢复。
- 插件端口调用仍隔离，校验完成后直接给调用方局部变量赋值。预览与快照共用这一步，避免再开一层 Bash。修正中间版本传输协议匹配仍引用旧变量的问题，并在排序失败时中止快照。
- CF Origin 未启用回源 TLS 时不查询证书字段，启用时一次读取域名、证书和私钥路径。独立复核发现仅检查长度会接受纯换行，已改为每项都必须是含非空白字符的字符串。
- 合并边缘地址选择，减少临时隧道判断、客户端监听和 FreeFlow 路径编码的嵌套命令替换。保留通配地址回退、IPv6 括号和路径转义。工作台字符清洗与宽度简化试验未显示稳定收益，未改动渲染逻辑。

### 受限容器结果

两版各 20 轮，按交替顺序提交，最多四个容器并发。使用本地 `postgres:17-alpine` 覆盖入口，宿主 Bash、jq、GNU mktemp，断网、只读根、1 vCPU、256 MiB、无 swap。静态监视器作为 PID 1，每轮扫描后休眠 2.5 ms。空闲取 0.25 秒窗口的根 Bash 最大 VmRSS，其他阶段取除监视器外的进程 VmRSS 之和。共享页会重复计数，短峰可能漏采。夹具与调度文件校验清单摘要为 `8c123446f88e2e3e74d456a7794eb1bbc1932879ddf229950941722c4f7006f4`。本轮与 M18 监视器和输入不同，仅在本轮内对照。

| 阶段 | M19 中位 / 最大 KiB | M20 中位 / 最大 KiB | 超标次数 M19 → M20 |
|---|---:|---:|---:|
| 启动及准备 | 58226 / 58880 | 57988 / 58708 | 0 → 0 |
| 空闲根 Bash | 12716 / 12832 | 12714 / 12776 | 20 → 20 |
| 工作台 | 28102 / 34712 | 28074 / 35292 | 0 → 0 |
| 保存 | 68248 / 72976 | 60786 / 61308 | 10 → 0 |
| 导出 | 71342 / 73412 | 61034 / 61496 | 11 → 0 |
| 回滚 | 64932 / 73680 | 60884 / 61572 | 7 → 0 |

五模块为 Argo、CF Origin、FreeFlow、Reality、VLESS TCP。合成状态保存端口 4322，检查五个入站和五条链接，再尝试改为 4323，在配置及状态文件均发生变化后模拟防火墙失败。40 轮均核对配置、磁盘状态和内存恢复，未发生 OOM kill。另在宿主断网沙箱对比两版输出，合成配置、五条链接和状态逐字节一致。服务停用，未执行真实内核预检。空闲根 Bash 中位仍高于 12288 KiB 目标 426 KiB，未验证真实服务常驻资源。

### 时延与验证

同机断网、各 20 个全新沙箱，交替两版先后顺序，固定 UUID、CF Origin WS、80 列无色工作台及中文提示。计时脚本 SHA-256 为 `823eca38848ed7705f9365309e85ef4e7149194e1113e8c6561caf710880eb27`，直接调用交互渲染并将结果写入文件。两版 40 轮页面和链接各自哈希一致。P95 取排序后第 19 项。另轮用 ptrace 统计子进程与 exec，独立包装 jq 计数。

| 操作 | M19 中位 / P95 ms | M20 中位 / P95 ms | 两版子进程 / exec / jq |
|---|---:|---:|---:|
| 首次刷新 | 450.28 / 465.38 | 448.92 / 465.20 | 121 / 71 / 0 |
| 再次刷新 | 91.66 / 93.58 | 92.30 / 98.51 | 38 / 23 / 0 |
| 工作台 | 119.37 / 128.39 | 121.69 / 130.14 | 2 / 1 / 1 |
| WS 批量导出 | 535.87 / 552.73 | 538.14 / 561.79 | 22 / 11 / 8 |

工作台仍超 100 ms 目标 21.69 ms。未发现中位数同时回退超过 5% 且超过 10 ms 的路径。工作台调用方式与 M18 有别，进程数只比较本轮。保留此次改动的主要依据是五模块进程树峰值下降与异常处理修复。

最终候选断网独立进程回归 497/497，静态 48、沙箱环境 400、自管沙箱 49，覆盖本地工作流筛选 199 项。中间候选一次并发运行出现 Argo XHTTP 共享入站测试失败，单独重跑和最终四并发均通过，初次失败原因未确认。Alpine 原生 Bash、BusyBox 搭配宿主 jq 执行 M19、M20 新增测试 8/8 通过。逐文件 Bash 语法、ShellCheck 错误级、构建器 ShellCheck、Ruff、工作流 YAML 与 run 脚本语法、独立重建和差异空白检查通过。远端原生发行版、真实签发和续期、生产服务及真人交互未复验。

最终独立复验限定于两处已发现的回归。CF Origin 三个 TLS 字段分别输入换行、空格、制表符和混合空白，12 例均拒绝且未输出配置，合法输入通过。临时隧道仅有申请接口错误、已有域名后出现申请接口错误时，域名查询与模拟健康检查均失败，合法尾斜杠地址通过。

## M21 失败恢复与安装预览

冻结的 M20 单文件 SHA-256 为 `01f37abea30ea3e45b9677dde0cb6a1d9cf3173ed93e508f89fe0be0b8a01a77`。M21 从 52 个模块生成，SHA-256 为 `756648a41c115f6288fffd314be77d0256bcec0a624fb514f3371e609c5d8700`，共 12116 行、526593 字节。

### 故障与恢复

- 原子写入提前拒绝目录，文件和备份发布使用 `mv -T`，避免将临时文件移入同名目录后报告成功。
- 回滚仅在实际启动或重启原本运行的 Xray 后调用 `svc_verify_health`，等待进程稳定和监听恢复。验证失败沿用回滚失败路径保留快照。事务结束释放两份旧状态引用。
- 快速预设重置或写入失败时，恢复原有安装草稿及两个证书申请数组。工作台首屏或二次确认页显示失败时返回 1，恢复进入页面前的草稿。正常取消快速部署仍返回 2。
- 自定义计划未能显示时停止编辑。九个模块的工作台错误返回上级向导。最终预览未能显示时不询问是否部署，正常取消预览仍留在计划菜单。
- 四项故障在冻结 M20 上均可复现。早期回滚和确认页夹具分别在服务状态检查、首次渲染时提前退出，已修正并复验。另补自定义计划错误传播、预览失败与取消、渲染文本和交互 JSON 对照，共七项新增探针。

### 冗余与性能取舍

四个模块的 enabled 缺省值由统一状态规范化处理。每个入站只判断一次通配监听，再按 TCP 和 UDP 分别核对冲突。早期版本放在协议循环内，双协议仍会执行两次，已移出循环。

宿主诊断样本中，空 Bash、加载脚本、刷新插件后的根进程 RSS 分别约 3620、12576、13504 KiB。模块加载占主要增量，未证明删除内置插件源码和函数快照能安全达标，保留变更检测。仅编译 CF Origin 字段的临时试验未覆盖全部模块，另一组完整表达式调整的工作台中位数从 115.61 变为 117.08 ms。均未采用，保留单次 jq 生成表格与交互数据。

### 同轮资源对照

M20 和 M21 各 20 轮交替，最多四个容器并发。本地 postgres:17-alpine 镜像覆盖入口，断网、只读根、1 CPU、256 MiB、无 swap，挂载宿主 Bash、jq、GNU mktemp。静态 PID 1 监视器按约 2.5 ms 间隔采样，空闲只计根 Bash，其余阶段合计进程树 VmRSS。共享页可能重复计入，短峰可能漏采。下表单位为 KiB，P95 取升序第 19 项。

| 阶段 | M20 中位 / P95 / 最大 | M21 中位 / P95 / 最大 | 超标轮数 M20 → M21 |
|---|---:|---:|---:|
| 启动 | 57674 / 58392 / 58456 | 57844 / 58428 / 58520 | 0 → 0 |
| 空闲根 Bash | 12688 / 12800 / 12856 | 12726 / 12768 / 12816 | 20 → 20 |
| 工作台 | 28226 / 35292 / 35496 | 28186 / 34492 / 35376 | 0 → 0 |
| 保存 | 61108 / 61516 / 61584 | 61214 / 61664 / 61668 | 0 → 0 |
| 导出 | 61074 / 61520 / 61728 | 61050 / 61524 / 61636 | 0 → 0 |
| 回滚 | 61340 / 61800 / 61860 | 61340 / 62028 / 62224 | 0 → 0 |

五模块启用 Argo、CF Origin、FreeFlow、Reality、VLESS-TCP，服务模拟停用。保存 4322 后核对五个入站及五条唯一链接。改为 4323，在配置及状态已更新后注入防火墙失败。40 轮均验证配置、磁盘、内存和工作目录文件摘要恢复，未发生 OOM 或遗留子进程。两版配置、状态、链接和页面摘要一致。空闲中位仍高出 12 MiB 目标 438 KiB。正式夹具脚本 SHA-256 为 `a49211a71020d7698d46605520d601bea645688d8b9b642b2cb209698e427ca1`。

较早候选另有一批采用 Alpine Bash 和配置替身，采样口径不同，已排除。该夹具曾在宿主调试，不能确认是否触发公网地址查询。最终批次仅在断网容器运行。

### 同轮时延与验收

全量矩阵和容器批次结束后，在同机断网沙箱交替先后顺序各运行 20 次。固定 UUID、CF Origin WS、80 列无色、中文提示，40 轮页面和链接分别具有相同摘要。计时脚本 SHA-256 为 `b4f816d7e4845112229219ddae6ae301f1c686eb1847370ec96a890185c7b9fc`。另轮 ptrace 计数，四次外部 true 校准均为一个子进程和一次 exec。

| 操作 | M20 中位 / P95 / 最大 ms | M21 中位 / P95 / 最大 ms | 两版子进程 / exec / jq |
|---|---:|---:|---:|
| 首刷 | 452.43 / 462.02 / 463.00 | 454.28 / 462.86 / 465.07 | 121 / 71 / 0 |
| 二刷 | 91.32 / 95.61 / 107.66 | 91.77 / 95.24 / 97.01 | 38 / 23 / 0 |
| 工作台 | 120.86 / 125.90 / 131.47 | 117.93 / 121.54 / 122.08 | 2 / 1 / 1 |
| WS 批量导出 | 536.54 / 549.32 / 561.96 | 529.10 / 565.22 / 587.32 | 22 / 11 / 8 |

没有路径的中位数同时回退超过 5% 和 10 ms。工作台仍高于 100 ms 目标 17.93 ms。保留改动的主要依据是故障处理和消除重复逻辑。

- 断网四并发独立进程 504/504，504 个不同 PID，静态 48、沙箱环境 407、自管沙箱 49。工作流筛选的 206 项均包含在成功集合。独立复核覆盖九个安装入口失败返回、预览失败不确认和取消预览返回计划菜单。
- 九模块、三模式、40/60/80/120 列、彩色和两种无色环境，真实交互与待保存渲染各 324 组。与 M20 比较，文本和交互 JSON 均无差异。两版普通用户帮助入口 6/6。Alpine 3.24.1 原生 Bash、BusyBox 和宿主 jq 混合环境新增探针 7/7。
- 逐文件 Bash 语法、独立重建比对、ShellCheck 错误级、构建器 ShellCheck、Ruff、Python AST、工作流 YAML 和 run 脚本语法、差异空白检查通过。模块全级别 ShellCheck 仍有 218 条提示，按文件、代码和消息统计无新增。
- 未在远端 CI、生产服务、真实签发续期、手机 SSH 或真人任务中验收。终端回放只验证文本与交互数据。
