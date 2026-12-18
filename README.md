# singbox-deploy
轻量级 sing-box 一键部署与管理脚本。
支持 Alpine Linux、Debian、Ubuntu 和 Rocky Linux，兼容普通 VPS 和 NAT VPS。
## 一键安装
使用 SSH 登录 VPS，切换至 root 用户后执行：
```bash
bash <(wget -qO- https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/main/install.sh)
```
## 主要功能
- 自动识别 Linux 系统及 CPU 架构
- 自动检测 VPS 公网 IP
- 支持 VLESS + Reality 协议
- 支持 NAT VPS 自定义公网映射端口
- 自动生成节点分享链接
- 针对低内存 VPS 进行基础优化
## 使用说明
1. SSH 登录服务器。
2. 使用 root 用户执行安装命令。
3. 按提示完成安装。
4. NAT VPS 确认 TCP 端口映射。
5. 保存生成的节点链接。
## 注意事项
脚本目前处于测试阶段，部分系统可能需要额外配置 sing-box 软件源。NAT VPS 的公网入口 IP 不一定等于出口 IP。

## LM 节点链接工具

- 普通 Linux LM 菜单选 **14**；relay 综合入口 `sb.sh` 选 **12**（普通节点子菜单仍为 14）。
- 新建节点前自动校验 URI（协议、地址、端口、认证、REALITY/XHTTP 参数、Base64/百分号编码等），拒绝含内部换行的链接。
- 选节点可以查看链接、生成终端二维码和 PNG，或导出单节点 TXT；输入 `a` 导出全部通过校验的节点。
- 支持本项目普通 sing-box 节点、独立 Xray 节点、relay 落地节点。只扫描项目自己的保存目录，不读取其他服务配置。
- 导出位于 `/root/singbox-node-exports/`（目录 700、文件 600）。TXT 每行一个完整 URI，PNG 与 TXT 包含认证信息，使用 SFTP 私下下载。
- 链接工具使用 Python 3.8+；需要时自动安装 Python。首次下载校验 SHA256，缓存后离线可用。选择二维码时如无 qrencode，会询问是否安装系统软件包（二维码本地生成）。
- 链接校验仅验证格式，不代表客户端兼容性或网络已连通。保留原有脚本的所有 Linux 功能；不会因为导出而重启服务。

已有缓存 LM 的更新方法（执行后进入菜单，选择 14 或 0，不要选重启或安装节点）：

```bash
tmp=$(mktemp) && curl -fsSL https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/main/install.sh -o "$tmp" && bash -n "$tmp" && bash "$tmp"; rm -f "$tmp"
```

relay 用户将 URL 中的 main 改为 relay；综合中转菜单可直接运行 relay 分支的 sb.sh。
