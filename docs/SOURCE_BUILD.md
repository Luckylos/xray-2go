# 开发源码与单文件构建

用户只需要 `xray_2go.sh`。开发时只修改 [src/](../src/) 中对应的 Bash 模块。[构建清单](../src/modules.list) 逐行指定装配顺序，文件名中的数字仅帮助定位。发布物由[构建脚本](../tools/build-single-file.sh)生成，请勿在两处同时改动。

## 构建与检查

以下命令从仓库根目录执行。身处其他目录时，请改用构建脚本的绝对路径。

```bash
bash tools/build-single-file.sh
bash tools/build-single-file.sh --check
```

构建器从自身路径定位仓库，按清单逐字节拼接源文件。需要更新时，它先在仓库根目录创建临时文件，再原子替换发布物。`--check` 在 `/tmp` 生成比较文件，可用于只读检出目录。发布物过期时返回非零，原文件保持不变。

新增模块要在清单中写入 `src/文件名.sh`，确保文件非空且以换行结束。重复、缺失、符号链接、非法路径以及清单遗漏的 `.sh` 文件都会导致构建失败。

## 按职责定位

| 修改内容 | 从哪里开始 |
| --- | --- |
| 参数校验、持久状态、原子写入和锁 | `03_validation.sh`、`04_state_store.sh`、`03_atomic_files_and_locks.sh` |
| 边缘入站、客户端入口和导出选择 | `05_service_plan.sh`、`04d_edge_catalog_policy.sh` |
| 插件加载、分派、渲染 | `04a_plugin_loader.sh`、`04c_plugin_registry.sh`、`04b_client_renderers.sh` |
| 具体协议与共享传输 | `05_builtin_*.sh`、`05_shared_client_transport.sh`、`05_reality_site_probe.sh` |
| 防火墙、宿主变更和原生服务 | `06_firewall.sh`、`07_lifecycle.sh`、`08_*.sh` |
| 凭据、配置、事务与模块操作 | `09_*.sh`、`10_transactions.sh`、`11_*.sh` |
| 证书、隧道、下载升级与安装卸载 | `12_*.sh` 至 `15_*.sh` |
| 工作台、诊断、命令行与启动 | `16_*.sh`、`17_diagnostics.sh`、`18_cli.sh`、`18_entrypoint.sh` |

`00_bootstrap.sh` 必须最先装配，`18_entrypoint.sh` 在动作表注册后才按启动方式调用 `main`。移动函数时一起检查顶层赋值、调用方的局部数组和模板正文。插件回调要保留在各自的 `_plugin_write_*` 输出内。服务模板中的函数也只应在相应模板里出现。

## 本地验证

先检查发布物、模块和构建器。下面的 ShellCheck 命令对构建器实行完整检查，对发布物和模块采用项目的 error 级别。

```bash
bash tools/build-single-file.sh --check
bash -n tools/build-single-file.sh
bash -n xray_2go.sh
for module in src/*.sh; do bash -n "$module" || exit 1; done
shellcheck tools/build-single-file.sh
shellcheck -S error xray_2go.sh
shellcheck -s bash -S error src/*.sh
```

在允许创建网络命名空间的 Linux 测试环境运行完整子进程矩阵。只选择调度用例可以避免 pytest 再单独执行全部子用例。部分卸载测试会读取仓库内的 Git 历史。

```bash
unshare -n env -u BASH_ENV --default-signal=HUP,INT,QUIT,TERM PYTHONDONTWRITEBYTECODE=1 \
  python3 -B -m pytest -p no:cacheprovider -q \
  tests/probe_regressions.py::test_runtime_probe_matrix_runs_in_fresh_process
```

上例使用 GNU env 恢复信号默认行为。Bash 启动的后台任务可能继承忽略 SIGINT 的设置，单独使用 setsid 仍会影响 Ctrl+C 和事务中断测试。

运行态探针还要使用 `XraySandbox` 提供一次性文件根。仅关闭网络无法隔离主机文件和服务。不要在实际安装目录手动调用状态初始化、插件刷新或服务管理函数。

[兼容性工作流](../.github/workflows/compatibility.yml)另行检查只读仓库、脚本帮助、选定回归和普通用户入口。历史结果、适用范围和仍需单独验证的环境见[模块化审计](SOURCE_MODULARIZATION_AUDIT.md)。
