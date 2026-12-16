# 独立 Xray / XHTTP 节点

原 sing-box 核心、配置、LM 快捷命令、原协议编号、中转及落地模块维持不变。
main / relay 的普通节点菜单增加 **13**；relay 的 sb.sh 综合菜单增加 **11**。
Xray 子菜单不依赖 sing-box 核心。已有 LM 缓存需在将来用户主动重新运行对应分支的安装入口后更新；
本次代码提交不会对任何 VPS 下发命令或重启服务。

## 运行要求

Linux x86_64 或 aarch64，root、systemd、Python 3.8+、curl、OpenSSL、ss、CA 证书。
当选择 Xray 子菜单时，自动检测上述依赖并仅安装缺失或不可运行的包（Debian/Ubuntu: APT；Rocky: DNF；Alpine: APK，但仍要求 systemd）。
Debian/Ubuntu 使用 iproute2，Rocky 使用 iproute；已满足依赖时无需刷新软件源。安装失败或安装后仍不满足要求时，停止进入 Xray 菜单，不覆盖原有节点或启动服务。
不执行全系统升级，不主动重启服务；系统包管理器自身的安装钩子仍按发行版规则运行。Alpine/OpenRC 原 sing-box 功能仍保留；本新增子模块不支持 OpenRC。
从完全缺少 curl 的系统启动远程入口时，仍须先通过发行版包管理器安装 curl（或将脚本下载到本地）。
首次新增节点从 XTLS 官方稳定版下载 ZIP 和 .dgst，强制 SHA256 校验并执行版本检测。
安装到 /etc/singbox-deploy-xray/cores/<version>/xray；已有节点绑定原版本绝对路径。
缓存核心不被覆盖。没有自动升级或自动重启现有 Xray 节点的行为。

| 模式 | 客户端 → 接入点 | 本地 Xray | 前提 |
|---|---|---|---|
| REALITY | TCP + REALITY + XHTTP | TCP | 公网 IPv4/域名、合适的 REALITY target（同 SNI，443，支持 TLS 1.3/H2） |
| TLS H3 | UDP + QUIC + XHTTP | UDP | 客户端支持 H3；已有受信任证书和私钥 |
| Argo H2 | TLS H2 | 127.0.0.1 HTTP/TCP | 新建 Cloudflare Tunnel；cloudflared → CF 强制 HTTP/2 |
| Argo H3 | TLS H3/QUIC | 127.0.0.1 HTTP/TCP | 新建 Cloudflare Tunnel；cloudflared → CF 强制 QUIC |

四种模式使用 VLESS + XHTTP packet-up，flow 留空。H3 仅使用 ALPN h3，不代表全程 UDP。
TLS H3 不提供跳过证书校验；证书及私钥被复制到节点私有目录，续期时需手动按新证书重新创建节点。
直连监听 IPv4，外部访问端口默认与监听端口一致；NAT 用户需自行配置端口映射。
新模块的 Xray 节点走独立 freedom 出站，原 relay 模块仍管理原 sing-box 节点，不会将 Xray 节点自动接入现有中转或落地配置。

## Argo 配置

1. 预先独立安装官方 cloudflared 2025.4.0 或更新版本（需要 --token-file）。
2. 在 Cloudflare 控制台新建独立远程管理 Tunnel，不复用现有 Tunnel。
3. 选择 Xray 子菜单 3 或 4，输入公开域名、Token 和本地端口。
4. 按菜单提示设置公开主机名的 HTTP 回源地址 127.0.0.1:端口；绕过缓存、避免交互式挑战，
   H3 在域名边缘开启 HTTP/3。不要关闭全站安全功能。客户端需支持 XHTTP 和指定 ALPN。
5. 输入 YES 后安装；H2 需 TCP 7844 出站，H3 需 UDP 7844 出站。无需开启本地回源端口公网入站。
   Token 只写入权限 0600 的独立文件，服务通过 --token-file 读取。不会安装或覆盖 cloudflared.service。
   tunnel /ready 检查通过表示连接已建立，不等同于公开域名和客户端代理功能已验证。

## 管理和安全回滚

- 每个节点随机独立 ID，文件存放 /etc/singbox-deploy-xray/nodes/node-*/。
- systemd 服务 singbox-xray-node-*.service；Argo 另有 singbox-xray-node-*-tunnel.service。
- 临时端口冲突检测、Xray 配置检查、服务及进程监听检查、Argo readiness；全部通过才设置开机启动。
- 失败时停止/禁用本次创建的服务、清理独立配置；如果停止/禁用失败则保留配置并告警，便于人工处理。
  已校验的版本化核心缓存保留，不删除其他服务、配置、证书、隧道或防火墙规则。
- 子菜单 5 可查看链接、校验当前配置和删除指定 Xray 节点。outbound.json 是 Xray 客户端出站对象；
  link.txt 与 JSON 包含 UUID 等敏感信息。完整配置/Token 不要公开。
- Cloudflare 控制台中的 DNS 和 Tunnel 由用户管理，脚本不自动修改/删除。
- Egern/Loon 等客户端是否支持 XHTTP/H3 取决于客户端实际版本与导入能力，不保证 URI 所有字段均被识别。

## 测试

在仓库根目录：
```sh
PYTHONPATH=. python3 tests/test_xray_manager.py
XRAY_TEST_BIN=/path/to/official/xray PYTHONPATH=. python3 tests/test_xray_manager.py
bash -n install.sh
bash tests/test-xray-deps.sh install.sh
bash tests/test-xray-deps.sh sb.sh
bash tests/test-core-repair.sh install.sh
```

配置测试使用真实 Xray v26.11.9（服务端及客户端各四种）；测试用临时私有证书只用于配置验证。
单元测试覆盖端口冲突、SHA256 拒绝、参数校验、出站配置、独立回滚和回滚失败保留。
本地容器没有生产 systemd/Cloudflare Token，不能代替真实 VPS 与 Cloudflare 连接验收。
官方参考：
- https://github.com/XTLS/Xray-core/discussions/4113
- https://xtls.github.io/en/config/transports/reality.html
- https://github.com/XTLS/Xray-core/discussions/716
- https://developers.cloudflare.com/tunnel/reference/run-parameters/
- https://developers.cloudflare.com/speed/optimization/protocol/http3/

可选真实传输冒烟测试（使用本地 blackhole 的 HTTP 403 响应检查双向传输，不向外网发请求）：
```sh
XRAY_TEST_BIN=/path/to/official/xray PYTHONPATH=. python3 tests/test_xray_smoke.py
```
分别验证 H3 UDP 直连、Argo 的本地 HTTP 回源。未实测 Cloudflare 边缘或 REALITY 外部目标握手。
