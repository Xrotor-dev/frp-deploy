# frp 纯中转一键部署

在 VPS 上部署 frp 服务端（frps），并导出两端电脑的客户端包。两端都只连接 VPS，流量全部经 VPS 中转（STCP），不打洞，两端都不需要公网 IP 或端口映射。frp 程序全部在线从 [GitHub 官方 Releases](https://github.com/fatedier/frp/releases) 下载，并校验官方 SHA256。

```
被访问端 TARGET ──TLS──► VPS（frps）◄──TLS── 访问端 VISITOR
  本机 TCP 3389          只开放 TCP 7500       本机 127.0.0.1:9969
```

## 一键部署

以 root 登录 VPS 后执行：

```bash
wget -O deploy.sh https://raw.githubusercontent.com/Xrotor-dev/frp-deploy/main/deploy.sh && bash deploy.sh
```

没有 wget 时：

```bash
curl -fsSL -o deploy.sh https://raw.githubusercontent.com/Xrotor-dev/frp-deploy/main/deploy.sh && bash deploy.sh
```

- 系统：Debian 11 / 12 / 13，Ubuntu 20.04 及以上；amd64 / arm64；VPS 需能访问 `github.com`
- 按提示确认节点名称、公网 IP、frp 版本（默认最新）、端口等，回车使用默认值；确认摘要后才开始部署
- 不支持 `curl ... | bash` 方式执行（交互输入需要终端）
- 系统更新、防火墙与 SSH 加固请先用 [server-hardening](https://github.com/Xrotor-dev/server-hardening) 完成

## 放行端口

| 端口 | 用途 |
|------|------|
| TCP 7500 | frps 服务端口（必须） |
| TCP 8000 | WebUI（HTTPS，可选），建议只对自己的 IP 放行 |

- 在服务商的云防火墙 / 安全组放行；本机 UFW 已启用时，脚本自动放行（规则注释 `frp-deploy`，卸载时删除）
- 不需要放行其它端口：3389、9969 都是客户端电脑的本机端口，VPS 上不开放映射端口

## 安装客户端

用 scp / SFTP 下载 `/root/<节点名称>/frpc-<节点名称>.zip`，解压后 `TARGET` 目录放到被访问的电脑，`VISITOR` 目录放到访问的电脑：

| 系统 | 安装 | 卸载 |
|------|------|------|
| Windows | 双击 `run.bat` | 双击 `uninstall.bat` |
| Linux（systemd） | `sudo bash install.sh` | `sudo bash install.sh --uninstall` |

- 安装脚本从 GitHub 下载与服务端同版本的 frpc 并校验 SHA256，设为开机自启：Windows 计划任务与 Linux 服务都名为 `frpc-<节点名称>-target`（VISITOR 为 `-visitor`）
- 旧版本客户端包创建的计划任务（末尾带 `-autostart`）会在安装或卸载时自动删除
- Windows 先把目录放到固定位置（如 `C:\frpc\<节点名称>-target`），安装后不要移动
- 下载完成后删除服务器上的导出目录（含密钥）：`rm -rf /root/<节点名称>`

在访问端连接 `127.0.0.1:9969` 即到达被访问端的 TCP 3389。远程桌面：运行 `mstsc`，「计算机」填 `127.0.0.1:9969`。

## 常用命令

| 命令 | 说明 |
|------|------|
| `bash deploy.sh` | 重新部署 / 升级 frp（生成新密钥，两端需安装新导出的客户端包） |
| `bash deploy.sh --uninstall` | 卸载 frps |
| `bash deploy.sh --self-test` | 只在临时目录生成配置并自检，不修改系统 |
| `journalctl -u frps -f` | VPS 日志 |
| `journalctl -u frpc-<节点名称>-target -f` | Linux 客户端日志（VISITOR 为 `-visitor`） |

## 中转更多端口

在 TARGET 的 `frpc.toml` 中复制一段 `[[proxies]]`（修改 `name`、`localPort`），在 VISITOR 的 `frpc.toml` 中复制一段 `[[visitors]]`（`serverName` 指向新的 `name`，修改 `bindPort`），然后两端重新运行安装脚本。

## 安全

- 客户端与 VPS 之间强制 TLS，证书由部署时生成的私有 CA 签发，CA 私钥签发后立即删除
- Token 认证（心跳与工作连接也校验）；STCP 数据另用访问密钥加密
- 客户端额外添加的 tcp / udp 映射只监听 VPS 本机回环地址，不对公网开放
- 持有 Token 与访问密钥即可连接被访问端的服务，请妥善保管客户端包；被访问端服务须使用强密码，远程桌面建议开启网络级别身份验证（NLA）

## 文件位置

| 用途 | 路径 |
|------|------|
| frps 配置与证书 | `/etc/frp/` |
| frps 程序 / 服务 | `/usr/local/bin/frps`、`/etc/systemd/system/frps.service` |
| 客户端包与部署摘要 | `/root/<节点名称>/` |
| Linux 客户端 | `/opt/frpc-<节点名称>-target/`（VISITOR 为 `-visitor`） |

## 常见问题

**客户端连不上**：确认云防火墙已放行 7500（本机 UFW 由脚本放行，可用 `ufw status` 查看）。客户端日志出现 `login to server success` 即已连上 VPS。Windows 可先运行 `uninstall.bat`，在目录中执行 `frpc.exe -c frpc.toml` 查看实时日志，排查后重新运行 `run.bat`。

**下载 frpc 失败**：两端电脑需能访问 `github.com`，失败时按提示重试。

**frpc.exe 消失**：被杀毒软件（含 Windows Defender）误删，为客户端目录添加排除项后重新运行 `run.bat`。

**WebUI 提示证书不受信任**：证书由私有 CA 签发，属正常现象；可导入客户端包中的 `ca.crt`。
