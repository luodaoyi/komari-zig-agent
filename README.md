# komari-zig-agent

基于 Zig 编写的轻量级 [Komari](https://github.com/komari-monitor/komari) 监控 Agent。支持系统指标采集、网络 Ping 探测、Web SSH 与远程命令执行。**Web SSH 与远程命令执行默认开启**，兼容现有安装（不包含远程文件管理功能）。

[![Build](https://img.shields.io/github/actions/workflow/status/luodaoyi/komari-zig-agent/build.yml?branch=main&label=build&logo=githubactions&logoColor=white)](https://github.com/luodaoyi/komari-zig-agent/actions/workflows/build.yml?query=branch%3Amain)
[![Latest Release](https://img.shields.io/github/v/release/luodaoyi/komari-zig-agent?display_name=tag&sort=semver)](https://github.com/luodaoyi/komari-zig-agent/releases/latest)
[![Total Downloads](https://img.shields.io/github/downloads/luodaoyi/komari-zig-agent/total?label=downloads)](https://github.com/luodaoyi/komari-zig-agent/releases)
![Zig](https://img.shields.io/badge/Zig-0.16.0-f7a41d?logo=zig&logoColor=white)
![License](https://img.shields.io/github/license/luodaoyi/komari-zig-agent)
[![Telegram](https://img.shields.io/badge/Telegram-%E8%AE%A8%E8%AE%BA%E7%BE%A4-26A5E4?logo=telegram&logoColor=white)](https://t.me/+WzFdwPEN-qYwZDNh)

## 核心特性

- **轻量低占用**：无 GC 运行时与冗余依赖，`linux-amd64` `ReleaseSmall` 单静态二进制体积轻量，适合小内存 VPS、OpenWrt 及低功耗 ARM/MIPS 设备。
- **远程访问配置**：Web SSH 与远程命令执行默认开启。可通过 `--disable-web-ssh`、`AGENT_DISABLE_WEB_SSH=true` 或 JSON `"disable_web_ssh": true` 关闭。配置优先级为 `JSON 配置 > 环境变量 > CLI 参数 > 默认值`。显式布尔值无效或为空时按关闭处理，同一层的环境变量或 JSON 键冲突时也按关闭处理。安装、替换与自更新均强制校验 `SHA256SUMS`。
- **协议与配置兼容**：兼容 Komari v1 / v2 上报协议，支持 Linux Web SSH 断线恢复（需 Komari Server `>= 1.6.2`）、自动发现、HTTP/HTTPS 代理、自定义 DNS/IP、Cloudflare Access、GPU 指标采集与月流量统计。
- **跨平台全架构**：自动发布 20 个构建产物，覆盖 Linux（11 种架构）、FreeBSD（4 种架构）、macOS 与 Windows。

## 快速开始

### 首次安装

**Linux（systemd / OpenWrt 等系统服务）：**

```sh
curl -fsSL https://raw.githubusercontent.com/luodaoyi/komari-zig-agent/main/install.sh | sudo sh -s -- -e 'https://komari.example.com' -t 'YOUR_AGENT_TOKEN'
```

**Windows（管理员 PowerShell）：**

```powershell
Invoke-WebRequest -Uri 'https://raw.githubusercontent.com/luodaoyi/komari-zig-agent/main/install.ps1' -OutFile '.\install.ps1'
.\install.ps1 -e 'https://komari.example.com' -t 'YOUR_AGENT_TOKEN'
```

> 如需锁定指定版本，可追加 `--install-version vX.Y.Z`。

### 一键替换原 Go Agent

已安装官方 `komari-agent` 时，可直接替换为 Zig 版并保留原有面板地址、Token 与上报配置（脚本校验 SHA256 与二进制预检后再替换，不保留旧二进制备份）：

```sh
curl -fsSL https://raw.githubusercontent.com/luodaoyi/komari-zig-agent/main/replace.sh | sudo sh
```

国内网络可使用 jsDelivr CDN：

```sh
curl -fsSL https://cdn.jsdelivr.net/gh/luodaoyi/komari-zig-agent@main/replace.sh | sudo sh
```

### 更新已有 Zig Agent

```sh
curl -fsSL https://raw.githubusercontent.com/luodaoyi/komari-zig-agent/main/update-binary.sh | sudo sh
```

> 自定义服务名或二进制路径可传 `--service` / `--binary`；锁定版本可传 `--version vX.Y.Z`。

## 常用参数与子命令

| 参数 / 子命令 | 说明 |
| --- | --- |
| `-e`, `--endpoint` | Komari 面板地址 |
| `-t`, `--token` | 节点 Token |
| `--auto-discovery` | 自动发现注册密钥 |
| `-i`, `--interval` | 实时状态上报间隔（秒，默认 `3`） |
| `--info-report-interval` | 基础硬件信息上报间隔（分钟，默认 `5`） |
| `--protocol-version` | 上报协议版本（`1` 或 `2`，默认 `2`） |
| `--gpu` | 开启 GPU 信息与温度采集 |
| `--cgroup-cpu` | Linux 容器级 CPU 使用率（默认关闭，支持 `=true` / `=false`） |
| `--month-rotate` | 月流量统计重置日（`1`–`31`，`0` 为关闭） |
| `--include-nics` / `--exclude-nics` | 指定或排除统计的网卡列表（逗号分隔） |
| `--zfs-pools` | 可选 ZFS 池容量，池名以逗号或分号分隔，`*` 选择全部池；默认关闭 |
| `--include-mountpoint` | 指定监控的磁盘挂载点（逗号分隔） |
| `--custom-dns` | 自定义 DNS 服务器地址 |
| `--ignore-unsafe-cert` | 忽略自签名或异常 TLS 证书 |
| `--enable-web-ssh` | 兼容别名，显式开启 Web SSH 与远程命令执行 |
| `--disable-web-ssh` | 关闭默认开启的 Web SSH 与远程命令执行 |
| `--disable-auto-update` | 禁用 Agent 启动与后台自更新 |
| `list-disk` / `check-mem` | 查看磁盘分区或内存统计模式诊断输出 |

> **提示**：开启 `--gpu` 上报 NVIDIA 小数温度时，需搭配 Komari Server `>= 1.6.2`。

### Linux 容器级 CPU 使用率

LXC 等容器的 `/proc/stat` 可能反映宿主机负载。可通过以下任一方式显式开启容器级 CPU 统计：

- CLI：`komari-agent --cgroup-cpu`（也支持 `--cgroup-cpu=true`；显式关闭用 `--cgroup-cpu=false`）。
- 环境变量：`AGENT_CGROUP_CPU=true`。
- JSON 配置文件：`{"cgroup_cpu": true}`，通过 `--config agent.json` 指定文件。

配置优先级为 `JSON 配置 > 环境变量 > CLI 参数 > 默认值`；高优先级的 `false` 可覆盖低优先级的开启值。默认关闭，沿用原 CPU 统计且不读取 cgroup；非 Linux 平台仍使用原采集器。

开启后支持 cgroup v1 / v2，使用容器可见根组的累计 CPU 用量（包含子组），按可见核数、CPU 配额与 cpuset 中的最小有效核数归一化，使用率上限为 100%。只影响 Linux `cpu.usage`，硬件核心数和 load averages 保持不变。cgroup 文件读取失败或数据无效时回退 `/proc/stat`，并尊重 `HOST_PROC` / JSON `host_proc` 指定的 proc 路径；首次采样、时间无效、计数回退或 CPU 配额 / 有效核数变化时重建基线，当轮同样回退 `/proc/stat`。

## 自更新与网络代理

Agent 默认定时检查 `luodaoyi/komari-zig-agent` 最新 Release 并校验签名摘要；直连 GitHub 失败时自动回退内置代理池。可通过环境变量自定义代理池（支持空格、逗号或分号分隔）：

```sh
KOMARI_GITHUB_PROXIES="https://gh.llkk.cc https://gh-proxy.com https://ghproxy.net"
```

## 从源码构建与测试

需要 **Zig 0.16.0**：

```sh
# 本机优化构建
zig build -Doptimize=ReleaseSmall -Dversion=dev

# 交叉编译静态 Linux amd64 二进制
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSmall -Dversion=dev

# 全平台构建
./build_all.sh

# 运行单元测试
zig build test
```

> 排查问题需保留崩溃堆栈与调试符号时，可添加 `-Dcrash-trace=true`。

## 交流与反馈

使用中遇到问题、有功能建议或想参与讨论，欢迎点击链接或扫码加入 Telegram 讨论群：

- Telegram 群组：<https://t.me/+WzFdwPEN-qYwZDNh>

<a href="https://t.me/+WzFdwPEN-qYwZDNh">
  <img src="docs/assets/telegram-group-qr.jpg" alt="Telegram 讨论群二维码" width="240" />
</a>

## Star History

[![Star History Chart](https://raw.githubusercontent.com/luodaoyi/komari-zig-agent/star-history/star-history.svg)](https://github.com/luodaoyi/komari-zig-agent/tree/star-history)

## 相关项目

- 服务端：[komari-monitor/komari](https://github.com/komari-monitor/komari)
- 原版 Go Agent：[komari-monitor/komari-agent](https://github.com/komari-monitor/komari-agent)

### ZFS 存储池容量

Linux / FreeBSD 可通过 `--zfs-pools=tank,rpool`（也支持 `--zfs-pools tank`）、环境变量 `AGENT_ZFS_POOLS` 或 JSON 的 `"zfs_pools"` 启用。优先级为 JSON > 环境变量 > CLI > 默认值；高优先级显式空字符串会关闭低优先级设置。空值或仅含分隔符、空白时默认关闭，不查找工具、不启动子进程。`*` 选择全部池；名称保留大小写并去重。

采集固定命令 `zpool list -Hp -o name,size,alloc,free` 的池级 `size` / `alloc`，并非数据集的可用空间（配额、预留等可能导致差异）。默认只统计选中的池；与 `--include-mountpoint` 合用时，选中池内的数据集路径不重复累计，独立挂载点继续累加。列表显示 `<pool> (zfs pool)`。

部分池不存在时保留已匹配池并告警；全部未匹配、`zpool` 不可用、超时或输出过大时告警并回退到挂载点统计，失败结果不缓存，下次采集可立即恢复。工具仅从固定系统目录查找，池名不会进入命令参数或 shell。
