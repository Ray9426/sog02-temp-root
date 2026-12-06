# SOG02 临时 root 教程（BL 锁死 · Xperia 5 II au 版）

在不解 BL、不刷机、不碰分区的前提下，用公开漏洞给 **Sony Xperia 5 II（`SOG02` / au 版 / 固件 `58.2.C.3.127`）** 拿到一个可用的临时 root，并让它在**每次开机自动回来**（冷启动实测 111 s 拿 root、164 s 全绿，无人值守、不联网）。

全程只用公开工具（Fracture 2.0.7 + KernelSU 32737 + Termux:Boot），所有命令与输出均来自 2026-11-26 ~ 12-06 的真机实测。

> ⚠️ **仅限你自己的设备**。这是漏洞利用教程，拿到的是临时 root（重启即消失，靠第 6 章机制重建），不是永久 root，也解不了 BL。请勿用于任何非授权设备。

## 适用机型（差一项就别往下走）

| 项 | 要求值 | 怎么查 |
|---|---|---|
| 型号 | `SOG02`（Xperia 5 II / au 版） | `adb shell getprop ro.product.model` |
| 固件 | `58.2.C.3.127` | `adb shell getprop ro.build.display.id` |
| 内核 | `4.19.157-perf+` | `adb shell uname -r` |
| 架构 | arm64 (aarch64) | `adb shell getprop ro.product.cpu.abi` |
| BL 状态 | 锁定（`unlocked:no`） | 见 01 章 |

同内核的 Xperia 1 II（`SO-51A` / `SOG01`）Fracture 也支持，但偏移表不同。**其它固件版本不要试**：`target.h` 里的 cred / task_struct 偏移会错，轻则失败重则内核 panic。

## 能拿到什么 / 拿不到什么

| 能力 | 拿得到 | 说明 |
|---|---|---|
| `su`（uid=0） | ✅ | `context=u:r:ksu:s0`，五组 capability 全满，SELinux Enforcing |
| 读任意 app 的 `/data/data`、`dd` 读块设备 | ✅ | 可自行 dump 固件分析 |
| KernelSU 模块 / su 授权管理 / Xposed（Vector 2.2） | ✅ | 开机自动激活 |
| 插电长期把电量卡在 95% | ✅ | Sony 内核 LRC 窗口 + `input_suspend` 兜底 |
| 连指定 WiFi 自动开无线 ADB | ✅ | 白名单 SSID，不重启 adbd |
| 开机自动重拿 root | ✅ | Termux:Boot + v3 脚本 |
| `remount /system rw` | ❌ | dm-verity + 只读 |
| 解 BL / 刷机 / 永久 root | ❌ | au 定制机没有这条路（无 `oem` 命令） |

**重启后 root 必然消失**，这是漏洞利用的固有属性，靠第 6 章的机制自动重建。

## 下载

Releases 里两个资产（文件名 ASCII）：

| 资产 | 说明 |
|---|---|
| `SOG02-temp-root-tutorial_v1.0.zip` | **完整包**（约 148.8 MB / 12 项）：单文件 HTML + 4 个附件脚本 + 6 个软件（exploit、ko、ksud、KernelSU 管理器 32737、Termux、Termux:Boot） |
| `SOG02-temp-root-tutorial_v1.0.html` | 单文件 HTML（9.3 MB），侧边栏目录 + 主题 + 复制按钮，附件与小软件 base64 内嵌 |

也可以直接在本仓读 `md/` 下的 Markdown 章节。

## 仓库结构

```
README.md            本文件（机型核对 / 能力边界 / 结构 / 合规）
md/                  教程正文 9 章（README + 01~08），改内容改这里
  01_环境准备.md      核对机型、装 adb 与 NDK、拉源码
  02_编译exploit.md   一条 clang 命令编出 kgsl_root_su，含两个必踩坑
  03_首次root.md      推送、重启清池、跑 exploit、看日志判成功
  04_加载KernelSU.md  为什么不能裸 insmod、ksud insmod 的正确姿势
  05_验证与边界.md    逐项验能力、明确做不到什么、回滚
  06_开机自启.md      persist.adb.tcp.port + Termux:Boot；v3 六条规则、实测时间线、两个守护
  07_排错速查.md      30+ 条「现象 → 原因 → 解法」
  08_鸣谢与资料来源.md 出处、SHA256、致谢
附件/                 直接能用的脚本
  ask_root.py         向 root shell 发命令、验 id/caps
  termux_boot_root.sh 开机自启主脚本 v3
  boot_zygisk.sh      v3 的特权段（post-fs-data → soft-reboot → 收尾）
  termux.properties   一行 allow-external-apps=true
LICENSE               MIT（正文与脚本）
```

二进制软件**不进仓库**（Termux APK 单个就 117 MB），都在 Release 的完整包里。

## 三条铁律（不懂先照做）

1. **每次跑 exploit 前必须重启手机**。上次跑完会留下 256 MB 不回收的 GPU 对象，不重启必然全轮 `ENOMEM`。⚠️ 但开机自启报 `ENOMEM` 时先别急着重启：`~/.termux/boot/` 下的备份脚本也会被 Termux:Boot 执行，多实例抢同一块内存，现象和「池子占死」一模一样（§6.8）。该目录**只放一个** `boot_root.sh`。
2. **`kernelsu.ko` 只能用 `ksud insmod` 加载**，裸 `insmod` 一定失败（缺 22 个未导出符号）。
3. **跑 exploit 的进程必须处在 shell 域**（`u:r:shell:s0`）。Termux 里直接跑必失败——实测过的域差异，不是运气。

## 出处与版本

| 组件 | 版本 | 来源 |
|---|---|---|
| 漏洞利用 | Fracture 2.0.7 | `github.com/miyoubi/CVE-2023-33107` |
| 漏洞 | CVE-2023-33107（高通 KGSL UAF） | — |
| 内核模块 | KernelSU LKM `32737` | Fracture 自带 `kernelsu.ko`，版本常量已对齐 |
| 管理器 | KernelSU `v3.3.1-57-geeb3bbf8 (32737)` | `nightly.link/tiann/KernelSU/...` |
| 编译工具 | Android NDK r26d | 官方 |
| 自动化宿主 | Termux 0.118.3 + Termux:Boot 0.8.1 | GitHub release |
| 开机脚本 | v3（2026-11-27，含 12-04 守护） | 本仓 `附件/` |

## 许可与合规

- 教程正文与脚本：**MIT**，见 [LICENSE](LICENSE)
- 完整包里的第三方软件各自遵循原许可（KernelSU GPL-3.0、Termux GPLv3、Fracture 见上游），仅作原样分发
- 仅为**自有设备**的维修与学习整理；不提供任何绕过他人设备、规避法律用途的支持
- 刷机与漏洞利用有变砖风险，后果自负
