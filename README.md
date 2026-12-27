# Xray-2go

Xray-2go 是一个面向 Linux VPS 的交互式 Xray 安装与管理脚本，支持通过菜单部署、更新和卸载多种入站协议，并自动生成客户端分享链接。

## 功能特性

- 无参数运行需要控制终端。首次运行选择部署方案，回车默认 Reality，选 5 自定义。安装后进入管理首页
- 支持 `reality` 非交互一键安装（默认参数 + 443 冲突自动随机端口）
- 交互式安装后管理菜单
- 支持 systemd 与 OpenRC，自动识别 PID 1 为 `tini` 的沙盒（实验性）
- 支持 Debian / Ubuntu / RHEL 系 / Alpine
- 内置协议：
  - Argo：VLESS + WS / XHTTP，或 Trojan + WS + TLS，通过 Cloudflare Tunnel 转发
  - FreeFlow：VLESS + WS / XHTTP
  - Reality：VLESS + Reality TCP Vision / XHTTP Reality
  - VLESS-TCP：可选原生 VLESS Encryption + Vision，未启用时为明文 TCP
  - CF Origin：WebSocket 或 XHTTP，支持单独配置客户端 TLS 与回源 TLS
  - VLESS-XHTTP-H3：UDP 直连，使用 TLS
  - SOCKS5：账号密码认证，可配置监听端口与地址
  - HTTP 代理：账号密码认证，可配置监听端口与地址；协议本身为明文 TCP，公开监听前请确认防火墙与网络边界
  - Shadowsocks 2022：复用 Xray-core 内置实现，支持 AES-128-GCM、AES-256-GCM、ChaCha20-Poly1305、TCP/UDP 与节点分享链接
- 交互部署后在首页选 1 查看节点。非交互部署完成后尝试打印分享链接。分享链接包含凭据，请勿转发到公开渠道
- 支持修改 UUID、端口、路径、域名、Reality 目标站点等常用参数
- xPadding 支持按协议独立开关，可实现 Argo 开启、Reality 关闭等组合
- 防火墙规则采用托管标记文件记录，只删除脚本实际创建的规则，避免误删其它服务或管理员手动规则
- 完整卸载会清理托管服务、配置、状态、Tunnel 文件、快捷命令和防火墙规则，保留归属不明的资源

### CDN 与 Argo 双入口

快捷 CDN 和 Argo 默认使用 X25519、random 外观并关闭 Vision。CF Origin 和 Argo 使用 VLESS WS 或 XHTTP 时，每个模块都有 HTTPS/443 和 HTTP/80 两个固定的客户端入口。这两个入口共用该模块的回源入站，不改变服务端监听端口。Argo Trojan 保留单入口。

启用 VLESS Encryption 后，查看节点和批量导出都会列出两个普通节点。关闭加密后，HTTP/80 会传输明文 VLESS。交互查看时，只有输入 `y` 或 `Y` 才会在本次查看中显示该节点。批量导出会跳过明文节点，并将原因写到标准错误，分享链接仍从标准输出返回。

需要 No TLS 时请确认 CDN 不会将 HTTP 请求重定向到 HTTPS。`xray2go doctor` 只读检查 HTTP 根路径，不跟随跳转，也不修改 DNS 或站点规则。根路径响应正常仍需用客户端验证传输。Mihomo 的明文 XHTTP 未指定 `alpn` 时默认使用 h2c，并不会自动回退到 HTTP/1.1。脚本不强制指定 HTTP 版本，由客户端采用默认行为；仅支持 HTTP/1.1 的入口需要在客户端配置中显式加入 `alpn: ["http/1.1"]`。

部署事务回滚失败时会保留私有快照，后续运行 `xray2go doctor` 可查看其目录。快照可能包含敏感配置，请勿公开；脚本不会自动重放旧快照。

### VLESS Encryption

九个入站使用同一套工作台。终端宽度为 20 至 39 列时，字段和值上下排列。配置项在同页按顺序连续编号，输入当前显示的编号即可修改。加密、连接和维护操作直接可见，无需展开。查看节点用 `v`，卸载用 `u`，Argo 的连接检查和重启分别用 `h`、`j`。传输或认证变化可能改变后续编号，请以当前页面为准。重置 Reality 密钥与 Short ID 需要二次确认，确认后旧客户端需重新导入。回车按页尾提示保存或加入安装计划，`0` 返回，未保存的改动会提示确认放弃。

VLESS-TCP 的传输固定为 TCP。CF Origin 选择 XHTTP 后显示 H3 选项，该选项只影响 HTTPS/443 客户端入口。

仅修改 Argo 或 CF Origin 的客户端入口地址、端口或 TLS 时，保存不会重启 Xray 或隧道。切换 WS/XHTTP 或轮换 VLESS 加密参数需要更新 Xray。修改隧道类型、固定隧道凭证或本地回源端口会重新配置隧道。仅更换固定隧道凭证时，无需重新应用 Xray 配置和防火墙。

脚本启动或重启临时隧道时会更换日志文件，等到新域名出现才允许导出。事务备份不复制或恢复临时日志。若绕过脚本直接重启 cloudflared，请确认域名已经重新分配后再导出。

VLESS-TCP、Reality、CF Origin、Argo 和 FreeFlow 的工作台提供加密开关。WebSocket 和 XHTTP 均支持加密。Trojan 和 Argo 上下行分离请关闭此开关。客户端及服务端需使用支持相应传输、Vision 和 VLESS Encryption 的内核。

- 脚本通过官方 vlessenc 为每个入站生成独立参数。自定义部署仍默认 ML-KEM-768、native 和 Vision；快捷 CDN/Argo 默认 X25519、random，关闭 Vision，并导出 TLS 与 HTTP 两种入口。在“加密设置”中可修改认证方式、选择加密外观（native/random/xorpub）、切换 Vision 或轮换参数。确认保存后需重新导入节点。
- 节点页可导出 Xray 出站 JSON；启用 ENC 的 VLESS WS 节点和 VLESS XHTTP 节点也可导出 Mihomo YAML。Argo XHTTP 分离继续提供专用 Mihomo provider。妥善保管链接和 JSON。手动本机备份不保存加密参数，恢复时沿用当前身份。
- 单入口模式下，CDN 回源页的“客户端 TLS” 控制客户端到 CDN 的 TLS，“回源证书”管理 CDN 到源站的证书和 TLS。使用 HTTP 入口时仍需启用 VLESS Encryption，Host、路径等 HTTP 元数据仍然可见。请核对 CDN 路由、HTTPS 重定向、缓存和请求缓冲，按需配置回源端口。入口地址可以与 Host 不同。
- 临时 Argo 依赖 cloudflared 返回的域名。重启可能更换域名，请重新导出。单入口模式下可在“客户端 TLS”切换 HTTP 和 HTTPS，与 Tunnel 自身的连接独立。长期使用建议配置固定隧道。
- 新 XHTTP 配置默认使用 `auto`，由内核按配置选择模式。保留手动设置，不保证连接失败后会重试其他模式。在“WS 心跳”设置 0–3600 秒心跳，0 为关闭。

### Argo 入站认证：VLESS / Trojan

在 Argo 工作台选择 WebSocket 并关闭 VLESS Encryption 后，选择“认证”切换 VLESS 与 Trojan。

- Trojan 仅支持 WS 传输。当入站认证为 Trojan 时，脚本会拒绝把传输协议切换为 XHTTP；同样地，传输协议不是 WS 时也拒绝切换为 Trojan
- 切换到 Trojan 会自动生成一个独立的随机 Trojan 密码，与 VLESS 使用的 UUID 无关
- 使用 Trojan 时，选择“Trojan 密码”可单独设置或重新生成密码，输入时不回显
- 密码限制为 8-128 位 URL-safe 字符（`A-Z a-z 0-9 . _ ~ -`），避免 `#`、`?`、`@` 等字符破坏 `trojan://` 分享链接结构
- 若状态中的 Trojan 密码为空，则回退使用 UUID 作为密码；载入状态时检测到非法存量密码会清空并回退为使用 UUID
- 停用 Argo 会保留配置。卸载 Argo 会把入站认证重置为 VLESS、传输重置为 WS，并清空 Trojan 密码

### Shadowsocks 2022

Shadowsocks 2022 通过 Xray-core 的 shadowsocks inbound 提供服务，不额外安装独立 Shadowsocks 二进制：

- 默认监听 8388，同时开放 TCP 与 UDP；可在安装计划或运行时工作台修改端口和监听地址
- 新部署默认使用单密钥 `2022-blake3-aes-256-gcm`。工作台的“算法”也可选择单密钥 `2022-blake3-aes-128-gcm` 或 `2022-blake3-chacha20-poly1305`，以及两种 AES-GCM 的双密钥模式
- 已有双密钥节点升级后保留原密钥和分享链接。选择加密配置或手动轮换密钥会生成新密钥，之后需重新导入节点
- 单密钥节点使用 SIP002 规定的百分号编码生成 `ss://` 分享链接。请像管理密码一样保管链接

## 安全与实现原则

- Xray 下载只使用官方 GitHub Release，并校验官方 SHA256 摘要；校验失败或无法获取摘要时拒绝继续
- Cloudflare Tunnel 遵循官方运行方式：
  - 临时隧道无需凭证，按当前回环端口启动，从 `quick.log` 读取分配的 `trycloudflare.com` 域名。
  - Token / remote-managed：通过环境变量 `TUNNEL_TOKEN` 传入，运行 `cloudflared tunnel --no-autoupdate run`，避免在进程参数里暴露凭据。
  - Credentials / local-managed：`cloudflared tunnel --no-autoupdate --config tunnel.yml run`
- 敏感文件使用原子写入并限制权限为 `0600`，包括 `state.json`、Tunnel env、Tunnel credentials 等
- 服务状态变更通过统一互斥接口执行，避免并发操作造成状态竞争
- 配置生成前校验端口、UUID、域名、路径、监听地址等输入，降低配置注入风险
- 不内置执行第三方 root 网络调优脚本
- 主菜单 `s` 从官方仓库的 `main` 分支通过 HTTPS 下载管理脚本，并检查 Bash 语法。`main` 的内容会以 root 权限运行，请在信任该仓库的情况下使用。

## 支持系统

- Debian / Ubuntu
- RHEL 系发行版
- Alpine Linux

Alpine / OpenRC 启用 Argo 时会优先复用已有副本或系统安装的 `cloudflared`。若本机没有，脚本会从 Cloudflare 官方 GitHub Releases 下载对应架构的稳定版，校验 SHA256 和版本后安装到 `/etc/xray2go/argo`。无法访问 GitHub 或缺少对应架构的发布文件时，可手动预装 `cloudflared`。未启用 Argo 时不会下载。

### PRoot 沙盒（实验性）

PID 1 为 `tini` 时，直接使用下方的首次部署命令。脚本自动选择用户目录和后台进程管理方式，无需指定运行模式。若平台设置了 `SERVER_PORT`，快速部署 Reality 时会提示填写**分配给 Reality 的 TCP 端口**。请保留 SSH 使用的端口。平台端口映射和放行规则由用户在面板管理。

- 系统需提供 Bash、支持 HTTPS 的 curl、可信 CA 和基础 Linux 工具。脚本沿用系统信任链，不下载私有 curl 或 CA。
- 需要本人拥有、可写且允许执行程序的 HOME，以及可用的 `/proc`、`flock`、`setsid` 和 `nohup`。数据保存在权限为 0700 的 `$HOME/.xray2go`。首次进入菜单需要 jq，下载 Xray 时需要 unzip，使用已有 TLS 证书时需要 OpenSSL。缺少这些工具时，Debian 13 amd64 可通过隔离的 APT 索引和 Debian 签名校验按需下载，用 dpkg-deb 私有解包，不执行软件包安装脚本。私有工具不会随系统更新，服务卸载后仍保留。
- 重新运行同一命令即可管理服务。沙盒不会修改系统软件包、防火墙、内核参数或平台启动命令，也不提供托管建站、ACME 调度和进程自动拉起。平台重启后，如果数据仍在，可在「维护 → 重启 Xray」恢复 Xray。已在 Debian 13 PRoot 中验证 Reality TCP，其他协议尚未在该环境逐一实测。
- `doctor` 只读显示可见的 cgroup v2 内存、CPU 和 PID 限制。脚本更新会核对候选版本的沙盒目录支持和实际工作目录，拒绝切换到系统目录。

## 快速使用

### 首次部署：快速向导

首次运行时可直接按回车选择 Reality。选好方案后会显示配置页，按编号修改，回车部署。缺少域名或凭证时，向导会补问并让你核对。请先确认端口和监听范围。

| 选择 | 初始配置 | 操作 |
| --- | --- | --- |
| 1 Reality | TCP + Vision，优先 443，占用时尝试其他端口 | 回车部署 |
| 2 VLESS Encryption | TCP + Vision，默认 443 | 可先选择“端口”修改 |
| 3 CDN 回源 | WebSocket + Encryption，默认 HTTP/80 回源，导出 HTTPS 和 HTTP | 填写已接入 CDN 的域名。在“传输方式”中可改用 XHTTP |
| 4 Argo | 临时隧道、WebSocket + Encryption、导出 HTTPS 和 HTTP | 在“传输方式”中切换协议，选择“隧道”可改用固定隧道并填写域名和凭证 |
| 5 自定义部署 | 自选一个或多个入站 | 在每页选择“启用状态”开启入站，回车加入计划，最后选 `11` 预览并部署 |

平台沙盒如提示填写端口，请使用分配给该服务的 TCP 端口，避开 SSH 端口。在 standalone 模式下，如果平台用 `SERVER_PORT` 标明了 SSH 端口，工作台、安装预览和命令行部署都会拒绝使用该端口。

服务启动后，从首页 `1` 查看与导出节点。复制分享链接，在支持该协议和传输方式的客户端中从剪贴板导入，然后用自己的设备访问一个网页来验证连接。

systemd 和 OpenRC 环境安装需要 root 权限。可切换到 root，或使用下面的“下载后运行”方式配合 `sudo`。用 `bash xray_2go.sh --help` 或已安装的 `xray2go --help` 查看命令帮助，无需 root 权限。

已安装 `bash` 和 `curl` 时，在 Bash 中运行以下命令即可进入向导。

```bash
bash <(curl -Ls https://raw.githubusercontent.com/Luckylos/xray-2go/refs/heads/main/xray_2go.sh)
```

如果新购的 Alpine VPS 已有 `curl` 但缺少 Bash，请以 root 身份在默认的 `ash` 中运行下面这一行。`apk` 会先安装 Bash，安装成功后再启动向导。

```sh
apk add --no-cache bash && bash <(curl -fsSL https://raw.githubusercontent.com/Luckylos/xray-2go/refs/heads/main/xray_2go.sh)
```

原生环境普通启动会检查 `flock` 和 `jq`，缺少时尝试通过系统包管理器安装。无法加锁时停止写入。Alpine 还会检查 `mktemp` 能否创建带 `.json` 后缀的临时文件。缺少命令或不支持该格式时，原生模式普通启动会尝试安装 `coreutils` 并复验。standalone 模式和脚本更新交接期间不会安装系统包。下载 Xray 时再检查 `curl`、`unzip` 和 `sha256sum`。系统自带的工具能完成操作就直接复用，生成随机值无需额外安装 `xxd`。使用 acme.sh 签发时会检查 `openssl` 和 `curl`，HTTP-01 独立签发还需要 `socat`。

RHEL 系统会检查时间同步状态。遇到提示时请检查系统时钟和现有同步服务，脚本不会自动安装或启用 chrony。

### 非交互一键安装：Reality

```bash
bash <(curl -Ls https://raw.githubusercontent.com/Luckylos/xray-2go/refs/heads/main/xray_2go.sh) reality
```

### 非交互一键安装：Reality + 自定义监听端口

```bash
bash <(curl -Ls https://raw.githubusercontent.com/Luckylos/xray-2go/refs/heads/main/xray_2go.sh) reality -p 2443
```

说明：
- 仅 `reality` 会直接触发非交互安装
- `reality`：默认优先尝试 `443`，若 `443` 已被占用，则自动切换到随机高位 TCP 端口
- `reality -p <port>`：使用你指定的 Reality TCP 监听端口，不再自动优先尝试 `443`
- `-p` 后必须显式传入合法端口号，例如 `2443`、`8443`

### 下载后运行

```bash
curl -Lo xray_2go.sh https://raw.githubusercontent.com/Luckylos/xray-2go/refs/heads/main/xray_2go.sh
chmod +x xray_2go.sh
sudo ./xray_2go.sh
```

### 已安装控制台

首页显示 Xray 状态和已启用的入站。`1` 查看与导出节点，`2` 管理入站，`3` 进入维护，`0` 退出。子菜单按 `0` 返回上一级。

- **查看与导出节点**。选择节点后可导出支持的格式。单个节点会跳过节点选择，只支持分享链接时直接显示链接。多个节点可一次导出全部分享链接。服务停止或状态未知时，仍可导出配置完整的已启用节点，临时隧道需要运行中才能取得当前域名。同一次打开节点页时，同一 XHTTP 节点的各格式使用相同连接参数。Argo 分离节点暂不可用时会显示提示，可继续导出可用的普通节点。
- **管理入站**。已启用的入站排在前面。在同一页按编号修改端口、传输和域名，选择“启用状态”开关入站。出现“待保存”时，回车一次性应用，按 `0` 或 `c` 确认放弃。证书、网站、服务操作及卸载有独立流程，请先保存或放弃草稿。
- **维护**。可重启 Xray、更新脚本或内核、更新 UUID、卸载整套服务。重启和卸载需输入 `y` 确认。

如需重装，请先在维护页完成卸载。安装失败后可以重试，已下载且通过检查的 Xray 可执行文件可复用。

### 创建快捷命令并更新管理脚本

从首页选择 `3` 维护，再选 `2` 更新脚本。脚本会下载官方 `main` 的最新内容，安装为 `/usr/local/bin/xray2go`，并创建 `/usr/local/bin/s`。成功后同一终端会进入新版菜单，重新读取现有状态并加载插件。以后可用 `sudo s` 打开管理菜单。

旧版本的 `s` 若提示自更新已禁用，先按上面的下载方式运行当前 `main`，再从维护页选择更新脚本。如果快捷命令路径已被其他文件占用，菜单会提示冲突。成功替换已有脚本时，上一版保存在 `/usr/local/bin/xray2go.bak`。替换失败或更新过程中收到 `SIGINT`、`SIGTERM` 时会恢复原脚本和原备份。

### 升级 Xray 内核

从首页选择 `3` 维护，再选 `3` 更新 Xray 内核。脚本会显示已安装版本和 Xray-core 官方最新稳定版。已有版本相同或更高时直接返回。输入 `y` 后，脚本会校验发布包的 SHA256、下载版本及现有配置，再替换内核。

运行中的 Xray 会短暂重启。若新版启动或健康检查失败，脚本会恢复旧内核并尝试恢复服务。原本停止的服务升级后仍保持停止。

### 小内存 VPS

可以先选单个 Reality TCP 入站，按需启用 Argo。启用 Argo 后会额外运行 cloudflared。建议在空闲和高峰时分别运行 `xray2go doctor`，观察可用内存和两个进程的 RSS。管理脚本退出后不常驻。脚本保留 Go 默认运行参数，`GOMEMLIMIT` 是软目标，不能保证进程 RSS 低于指定值。

### 诊断和维护

安装快捷命令后，可用 `sudo xray2go doctor` 只读检查状态文件、Xray 配置、服务、证书和本机监听。检查不会安装依赖或重启服务。系统支持时还会显示可用内存、磁盘空间、工作目录占用，以及与托管二进制匹配的进程常驻内存（RSS）和累计 CPU 时间。未显示进程数据时，请结合服务状态判断。端口有监听只能说明本机有进程使用它，外部连通性仍需单独确认。用 `xray2go check-update` 查询当前内核和官方最新稳定版。直接下载脚本的用户可将命令中的 `xray2go` 换成 `bash xray_2go.sh`。

维护菜单的 `6` 查询内核版本，`7` 接受稳定版标签 `vX.Y.Z` 或 `reinstall`。降级可能丢失安全修复，安装前会用目标内核测试现有配置。`8` 显示系统和托管 cloudflared 的版本，确认后复制系统版本。Alpine 上只有托管副本时，可从同一入口更新至官方稳定版。内容一致时跳过替换，实际更新时运行中的 Tunnel 会短暂重启。

`9` 覆盖本机备份 `/etc/xray2go/local-backup.json`（权限 0600），`10` 从备份参数重新生成配置。备份包含证书路径和防火墙账本，恢复时会重新计算规则。请保留当前证书、密钥和凭据，恢复时会复用它们。Tunnel 身份、启用状态或证书路径变更时会拒绝恢复。旧备份中的入口端口不改变 VLESS 的固定 HTTPS/443 与 HTTP/80，也不要求恢复时开启 VLESS Encryption。未加密 HTTP 节点仍按导出规则处理；Argo Trojan 仍校验单入口。旧备份未记录的 WS 心跳默认关闭。备份可能包含自定义插件数据，请妥善保管，卸载后仍会保留。

Cloudflare Token、Global API Key 和 HTTP-01 签发均沿用 acme.sh 默认密钥策略。脚本在每次签发时指定 CA 和邮箱，不切换全局默认 CA，也不直接改写 acme.sh 的账户文件。已有账户的联系邮箱请通过 acme.sh 管理。若 acme.sh 跳过签发且原因不明，脚本会停止，请先核对证书有效期和续期设置。

使用 Token 时，只有 Cloudflare 返回空列表才会继续查询父域名。若查询超时或被限流，请稍后重试。若提示认证或权限问题，请核对 Token 及其可访问的 Zone。

脚本在默认的 `~/.acme.sh` 下核对本次更新的证书，安装前检查域名、有效期和私钥匹配。若 acme.sh 跳过签发，仅复用来源唯一且与当前托管证书链一致的证书。其他情况可在证书页选择“使用已有证书文件”。注册续期回调时，只接受与当前已部署证书链一致的唯一来源。旧目录若仅有域名叶证书，请先通过 acme.sh 恢复 `fullchain.cer`，或手动指定完整证书链和私钥。

证书页显示当前用户的 acme.sh 定时任务是否可见，实际续期结果需要单独核对。安装支持回调的管理脚本后，新签发的 ACME 证书会先暂存再校验。已有证书可从证书页选 `3` 注册回调并应用。若影响运行中的入站，脚本会重启 Xray 并检查服务状态，失败时尝试恢复旧文件和服务。未安装管理脚本时沿用 acme.sh 直接写入方式。暂存文件位于 acme.sh 目录，卸载不会清理该目录或撤销外部续期任务。

OpenRC 启动前会测试配置。新模板使用 `supervise-daemon`，重试间隔 5 秒，600 秒内最多重试 2 次。正在运行的旧服务继续使用原 PID 文件，停服后再次写入模板时切换。 缺少监督器时，新服务使用带配置预检的后台模式，无法自动重启。已有监督服务保留原模板，需先恢复监督器。

systemd 会区分已停止、启动失败和状态未知。状态不明时暂停写入。Xray 启动后需连续两次处于运行状态，并通过 `/proc` 核对进程持有的监听端口和传输协议。无法确认时健康检查失败。此检查不验证公网可达性。

### Argo XHTTP 配置

在 Argo 工作台选择 VLESS + XHTTP，关闭 VLESS Encryption 后再配置分离。“分离设置”可启停分离、改模式和 REALITY 上行端口，并显示当前配置。“高级设置”会显示模式、Padding 和 XMUX，按 `7` 可逐项修改，输入 `-` 清除对应覆盖。

分离节点的上行使用 **XHTTP + REALITY**，直连服务器的独立公网 TCP 端口。下行使用 **XHTTP + TLS**，通过 Cloudflare CDN 和 Tunnel 回源。两条链路汇入同一个本机 `/argo` 入站。启用分离时，请为 REALITY 上行选一个可从公网访问的 TCP 端口，并在云平台安全组放行。

启用 REALITY 和分离后，查看节点与批量导出都会在普通节点之后列出分离节点。缺少 REALITY 公钥或无法获取公网地址时，脚本会保留普通节点并提示跳过分离节点。分离与 VLESS Encryption 不能同时启用。关闭 REALITY 会暂停分离并保留其设置。

按 `2` 打开高级 Extra 编辑。当前配置显示在提示上方，可直接粘贴新的单行 JSON，空行返回。校验失败会指出对应字段，可修正后重新粘贴。`server` 配置入站 Extra，`client` 配置普通客户端和分离上行 Extra，`split.download` 覆盖分离下行参数。

```json
{
  "mode": "auto",
  "server": { "scMaxEachPostBytes": 1000000 },
  "client": { "scMinPostsIntervalMs": 30, "xmux": { "maxConcurrency": "16-32" } },
  "split": {
    "port": 28443,
    "mode": "auto",
    "download": { "xhttpSettings": { "extra": { "xmux": { "maxConnections": 2 } } } }
  }
}
```

上行自动使用本机公网地址、`split.port` 和 Reality 的 SNI、公钥及 Short ID。下行默认使用 Argo 的 CDN 地址、端口和域名，域名同时用作 TLS SNI 和 HTTP Host。`split.download` 可覆盖 CDN 地址、端口、路径、Host 和 TLS 参数。覆盖路径时，转发后的请求仍需进入同一个 `/argo` 入站。新建分离配置默认保存 `auto`，也可显式选择 `packet-up` 或 `stream-up`。历史分离配置省略模式时仍使用 `packet-up`，已有显式模式继续生效。

升级后请重新导出并替换已导入的分离节点。旧版下行安全层会自动切换为 TLS。如果曾在 `split.download` 中手工指定 REALITY 直连地址或端口，请清除这些覆盖，或改为实际的 CDN 参数。

更新固定隧道的域名、凭证、传输或回源端口时，脚本会在保存状态及同步防火墙前确认本地隧道服务已启动。服务启用、重启或健康检查失败时，事务会尝试恢复旧配置与服务状态。

Argo 工作台的 `h` 探测域名根路径，HTTP 请求上限为 15 秒。菜单会显示返回状态码，例如 `404`，并单独提示 `5xx` 和未收到 HTTP 响应。请通过客户端验证节点连通。

### Reality 复用本机 HTTPS 网站（偷自己）

快速部署默认仍使用第三方网站。已有网站的用户可以在自定义部署或安装后的 **Reality 工作台 → 5 网站与目标管理 → 2 复用本机已有 HTTPS 网站** 中填写域名和本机 HTTPS 端口（默认 `8443`）。

- 域名的 A / AAAA 记录应直接指向这台服务器。如果用 Cloudflare DNS，请关闭该记录的代理。公网 TCP 443 通常由 Reality 监听，网站须使用另一个端口。脚本不会迁移已有的 443 网站。
- 建议让网站仅监听 `127.0.0.1:8443`。它需要支持 TLS 1.3，提供域名匹配、受本机信任的完整证书链，首页接受 GET 并返回 2xx 或 3xx。脚本用 curl 直接连接本机，保留域名和 SNI，不跟随重定向。检查不验证公网 DNS、外部访问或网站端口是否已经对外开放。
- TCP、XHTTP 和启用的 Argo XHTTP 分离上行共用网站目标。客户端仍使用域名，SNI 改变后请重新导出并替换这些节点。使用本机网站时，在工作台修改 SNI 也会重新检查证书。
- 选项 `5 → 3` 检查网站，启用 Reality 后也可运行 `xray2go doctor`。选项 `5 → 1` 恢复默认第三方 SNI。请勿把直连本机的域名直接填入第三方模式，否则连接可能回到自身。
- 网站、私钥与续期任务由原有服务管理。脚本不会安装、重启或删除 Web 服务，不为后端单独开放防火墙端口。备份记录域名和端口，不包含网站内容或证书。恢复已启用的本机网站前会重新检查 HTTPS。

对复用和托管的本机网站，`xray2go doctor` 会用 `ss` 或 `netstat` 核对后端 TCP 端口的 IPv4 / IPv6 监听范围。发现非回环监听时，请核对同端口的其他服务和防火墙。缺少可用工具时会显示“监听范围未确认”。诊断还会检查首页响应中的 `Alt-Svc`。标准 443 通告视为正常，即使后端也使用 443。其他端口通告会提示核对，解析工具失败时显示“未确认”。同一协议有多个入站时，诊断会合并查询，失败后逐端口复查。检查不会修改网站或防火墙。

### Reality 自动创建 HTTPS 网站

安装当前版本的管理脚本并启用 Reality 后，进入 **Reality 工作台 → 5 网站与目标管理 → 4 自动创建 HTTPS 网站**。输入独立域名、本机空闲端口（默认 `8443`）和 ACME 邮箱，确认后脚本会申请证书并切换目标。切换后请重新导入 Reality 和分离上行节点。

- **签发和续期**。域名的 A / AAAA 记录须直连本机，公网 TCP 80 须可达且空闲，供 acme.sh 进行 HTTP-01 验证。请使用未被其他入站或外部 ACME 任务占用的域名。续期回调校验证书后才发布，并重启原先运行的托管站。用 `xray2go doctor` 检查网站和续期调度，调度可见不代表续期已成功。
- **服务与端口**。独立服务 `xray2go-web` 随系统启动，用 `/etc/xray2go/web.conf` 提供静态首页，只监听回环地址并使用 TLS 1.3。无需开放后端端口。脚本不改系统 `nginx.conf`，也不控制已有的 `nginx` 服务。
- **Nginx 来源**。优先复用 `/usr/sbin/nginx`。缺失时，APT 系统从发行版软件包校验 SHA256 后单独提取程序，避免安装脚本启动默认站点。该副本不会随系统软件包更新，建议预装并维护系统 Nginx。其他系统按需安装 `nginx` 包。软件包、签发记录和外部定时任务不随事务回滚。
- **切换和清理**。停用 Reality 会保留托管站。用 `5 → 5` 移除托管站并恢复第三方目标，再选择其他网站。移除网站保留证书及 ACME 记录。完整卸载会清理已确认归属的托管证书，保留系统软件包和外部 acme.sh 目录。模板或程序归属无法确认时会停止清理。本地备份不含证书或网站文件，无法跨托管站变更恢复。

### Reality 分享链接与 Mihomo

重新导出的直连 Reality TCP Vision 和 XHTTP 链接包含 `&support-x25519mlkem768=true`。Mihomo v1.19.34 和支持该参数的 MiSub 内置转换器会将它写为 `reality-opts.support-x25519mlkem768: true`。请重新导出并替换订阅源里的旧链接，再刷新客户端订阅。

从首页 `1` 查看与导出节点，选择 Argo 分离节点及 `Mihomo provider`。将输出保存为 JSON 文件，作为本地 `proxy-provider` 使用，也可把其中的节点加入现有 Mihomo 配置的 `proxies` 列表。配置在上行 `reality-opts` 下启用 ML-KEM 兼容开关，并在 `xhttp-opts.download-settings` 中显式清除下行继承的 REALITY 公钥。菜单会提示 Mihomo 无法等效表示的下行覆盖。Mihomo 1.19.34 的下行 Padding 继承上行，拨号设置由两路共享。

### Reality XHTTP 配置

在 Reality 工作台将“传输”设为 XHTTP，再选“高级设置”。已安装的工作台和高级部署计划都提供这个入口。默认使用 `auto` 和根路径 `/`。切回 TCP Vision 后，保存的 XHTTP 配置可在下次切换时继续使用。

按 `1` 选择模式，按 `2` 查看当前 Extra 并粘贴新的单行 JSON，按 `5` 逐项设置 Padding 和 XMUX，在首页节点页导出分享链接或客户端出站 JSON。设置服务端 Extra 后，该配置优先于上一级的旧版 xPadding 开关。在 XHTTP 页面按 `4` 可恢复 `auto` 和旧版 Padding 行为。

### FreeFlow 与直连 VLESS-XHTTP-H3 配置

FreeFlow 在“传输方式”选择 XHTTP 后进入“高级设置”，直连 VLESS-XHTTP-H3 可直接进入“高级设置”。两者都默认使用 `auto`。按 `1` 选择模式，按 `2` 编辑 Extra JSON，按 `5` 设置常用 Padding 和 XMUX，在首页节点页导出分享链接或客户端出站 JSON，按 `4` 恢复默认。FreeFlow 的旧版 xPadding 在未设置服务端 Extra 时生效。

直连 H3 使用 UDP、根路径 `/` 和 TLS `alpn=h3`。请使用支持 XHTTP over HTTP/3 的客户端。高级部署计划会在最终确认后签发 ACME 证书。从 H3 工作台的“域名与证书”或 CF Origin 工作台的“回源证书” 进入证书页，可查看证书状态和到期时间。两者都默认使用 Cloudflare API Token，也可选其他签发方式或导入现有文件。提交前会预览域名、证书来源和可能受影响的已启用入站。两种入站共用证书或私钥时，换证会校验受影响入站的域名、证书有效期和私钥配对。已启用入站的证书内容或引用有变化时，Xray 会重载一次，已停止的 Xray 可能因此启动。另一会话扩大影响范围时须重新确认。失败后会尝试恢复变更前的文件、配置及服务状态，证书草稿可以继续重试。

### CF Origin XHTTP 配置

手动导入或复用证书时，脚本会按需准备 OpenSSL。只读诊断不会安装工具。使用 TLS 回源时，脚本会检查证书覆盖的域名、有效期和私钥配对，支持 Cloudflare Origin CA。更换域名时，如果现有证书不覆盖新域名，请从 CF Origin 工作台的“回源证书” 导入或签发证书，与域名一同保存。

在 CF Origin 工作台将“传输方式”设为 XHTTP，再选“高级设置”。高级部署计划和已安装的工作台都提供该入口，页面会显示当前模式、Padding、XMUX 和 Edge HTTP/3 状态。按 `5` 逐项设置常用参数，输入 `-` 恢复该项默认值。从首页 `1` 进入“查看节点”时会直接显示分享 URI；选择节点后可查看 Xray 出站 JSON 或 Mihomo YAML。默认传输模式为 `auto`。

按 `2` 查看当前高级 Extra JSON，可直接粘贴下面的单行示例。其中 `server` 设置入站 Padding，`client` 设置客户端 XMUX，省略 `mode` 时沿用当前模式。

```json
{"server":{"xPaddingBytes":"128-768"},"client":{"xmux":{"maxConnections":4}}}
```

分享链接和出站 JSON 使用指定入口地址（默认 CF Origin 域名）。VLESS 客户端节点固定显示 HTTPS `443` 与 HTTP `80`；未启用 VLESS Encryption 时，交互查看会先警告 HTTP 是明文 VLESS，非交互导出只生成 HTTPS。高级设置中的 `3` 可切换实验性的 Edge HTTP/3，启用后导出会把 HTTP/3 标记和自定义 Extra 合并。Argo 的 `split` 分离配置用于 Cloudflare Tunnel 模式。

## 安装后的主要路径

- 工作目录：`/etc/xray2go`
- Xray 二进制：`/etc/xray2go/xray`
- Cloudflared 二进制：`/etc/xray2go/argo`
- Xray 配置：`/etc/xray2go/config.json`
- 状态文件：`/etc/xray2go/state.json`
- 插件目录：`/etc/xray2go/plugins`
- 快捷命令：`/usr/local/bin/s`
- 主脚本安装位置：`/usr/local/bin/xray2go`

当 `state.json` 无法读取为 JSON 对象时，交互启动会列出可读取的备份。选择一个编号恢复，损坏文件会保留为 `state.json.corrupt.*`。回车退出可保留现场。

内置插件名由脚本保留。启动时会刷新有对应托管标记的内置插件文件。同名文件缺少托管标记时会保留原件，运行时仍使用脚本自带的实现。自定义插件请使用独立文件名。

插件的 `ports` 接口每行返回一个 `端口` 或 `端口/tcp`、`端口/udp`，省略协议时按 TCP 处理。`link` 接口每行返回一个 `scheme://…` 分享链接，支持插件自定义的 scheme。诊断信息写到标准错误。首页 `1` 汇总可用节点，插件返回的多条链接均可选择或一并导出。

### 插件扩展

插件需提供 `inbound`、`link`、`ports`、`enabled` 四个方法。节点菜单和导出根据 `enabled` 的退出状态判断是否启用。返回 0 时可以导出，返回非零时跳过该插件。`enabled` 的标准输出不会进入分享链接。脚本只对明确关闭且实现未变的内置插件省略检查，外部插件始终由自己的 `enabled` 判断。

可选的 `_plg_<名称>_capabilities` 输出以空格分隔的能力名。内置 VLESS 插件通过 `encryption` 使用共享的入站和链接处理。新增协议仍需接入密钥准备和对应的客户端导出逻辑。工作台将未被公共操作处理的按键传给可选的 `_plg_<名称>_workpage_edit`，第一个参数为按键。回调只修改草稿，保存和取消由工作台统一处理。

Tunnel Token 继续通过权限为 0600 的环境文件交给 cloudflared，而不放在命令参数中。官方 --token-file 要求 cloudflared 2025.4.0 或更新版本；为兼容旧版和不同系统后端，本版不依赖该参数。

## 服务名称

- Xray 服务：`xray2go`
- Cloudflare Tunnel 服务：`tunnel2go`

systemd 系统可使用：

```bash
systemctl status xray2go
systemctl status tunnel2go
```

OpenRC 系统可使用：

```bash
rc-service xray2go status
rc-service tunnel2go status
```

## 卸载说明

从首页选择 `3` 维护，再选 `5` 卸载整套 Xray-2go 并确认后，脚本停止、禁用托管服务，清理托管防火墙规则，再移除托管配置、状态、Tunnel 文件和管理入口。导入证书的原始路径、`~/.cloudflared` 中的独立 Tunnel 文件，以及归属不明的文件和防火墙规则会保留。

如果防火墙后端拒绝清理，菜单会列出待处理规则并保留托管记录和管理入口。恢复防火墙后端后，重新运行脚本，选择 `1` 继续卸载并确认。清理完成前，运行 `reality` 会提示先完成卸载。
防火墙清理只针对脚本记录为“已托管”的规则，不会盲目按端口删除系统中已有的其它规则。

## 开发与构建

安装和运行只需 `xray_2go.sh`。修改脚本时，请编辑 `src/` 下的对应模块，再从仓库根目录执行 `bash tools/build-single-file.sh` 重新生成发布文件。模块顺序和验证方法见[单文件构建说明](docs/SOURCE_BUILD.md)。

## 免责声明

本项目仅供学习研究使用。使用者应遵守服务器所在地及用户所在国家和地区的相关法律法规。因使用本项目造成的任何后果由使用者自行承担，项目作者不对使用者的不当行为承担责任。
