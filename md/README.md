# SOG02 临时 root 保姆级教程

> 面向：手里有一台 **BL 锁死**的 Sony Xperia 5 II（SOG02 / au 版），想在不刷机、不解锁的前提下拿到
> 一个能用的 root，并且希望它**每次开机自己回来**的人。
>
> 全程只用公开工具（Fracture 2.0.7 + KernelSU），不碰分区，不做任何不可逆操作。

---

## 这套教程能给你什么

| 能力 | 拿得到 | 说明 |
|---|---|---|
| `su` 命令，uid=0 | ✅ | `context=u:r:ksu:s0`，五组 capability 全满 |
| 读任意 app 的 `/data/data` | ✅ | 主用户数据全部可读 |
| `dd` 读任意块设备（含 boot） | ✅ | 能自己 dump 固件做分析 |
| 改 `/proc/sys/kernel/kptr_restrict` 读 kallsyms | ✅ | 真内核地址 |
| KernelSU 模块、su 授权管理 | ✅ | KernelSU 32737 |
| Xposed 框架（Vector 2.2） | ✅ | ZygiskNext + Vector，开机自动激活（§6.10） |
| 长期插电把电量卡在 95% | ✅ | Sony 内核 LRC 窗口 + `input_suspend` 兜底（§6.11） |
| 连指定 WiFi 自动开无线 ADB | ✅ | 白名单 SSID，只有端口/监听，不重启 adbd（§6.11） |
| 开机自动重拿 root | ✅ | 冷启动实测 111 s 拿 root、164 s 全绿，全程无人值守、不联网 |
| 改 /system（remount rw） | ❌ | dm-verity + 只读，root 也不行 |
| 解 BL / 刷机 / 永久 root | ❌ | au 定制机没有这条路 |

**重启后 root 必然消失**，靠第 6 章的机制自动重建。这是漏洞利用的固有属性，不是配置没做对。

---

## 适用机型（必须全中，差一项就别往下走）

| 项 | 要求值 | 怎么查 |
|---|---|---|
| 型号 | `SOG02`（Xperia 5 II / au 版） | `adb shell getprop ro.product.model` |
| 固件 | `58.2.C.3.127` | `adb shell getprop ro.build.display.id` |
| 内核 | `4.19.157-perf+` | `adb shell uname -r` |
| 架构 | arm64 (aarch64) | `adb shell getprop ro.product.cpu.abi` |
| BL 状态 | **锁定**（`unlocked:no`） | 见 01 章 |

> 同内核的 Xperia 1 II（SO-51A / SOG01）Fracture 也支持，但偏移表不同。
> 其它固件版本**不要试**，target.h 里的 cred/task_struct 偏移会错，轻则失败重则 panic。

---

## 目录

| 文件 | 内容 | 什么时候读 |
|---|---|---|
| `01_环境准备.md` | 核对机型、装 adb 与 NDK、拉源码、建目录 | 第一次，按顺序读 |
| `02_编译exploit.md` | 一条 clang 命令编出 `kgsl_root_su`，含两个必踩的坑 | 第 2 步 |
| `03_首次root.md` | 推送、重启清池、跑 exploit、看日志判成功 | 第 3 步 |
| `04_加载KernelSU.md` | 为什么不能裸 `insmod`、`ksud insmod` 的正确姿势、`su` 验证 | 第 4 步 |
| `05_验证与边界.md` | 拿到 root 后逐项验能力、明确做不到什么、回滚方法 | 第 5 步 |
| `06_开机自启.md` | `persist.adb.tcp.port` + Termux + Termux:Boot；v3 脚本六条硬规则、实测时间线、两个常驻守护 | 想让 root 自动回来时 |
| `07_排错速查.md` | 30+ 条「现象 → 原因 → 解法」 | 出问题时先查这张表 |
| `08_鸣谢与资料来源.md` | 漏洞/工具出处、SHA256、致谢名单 | 最后一章 |
| `附件\` | 直接能用的脚本：ask_root、开机自启 v3（含 `boot_zygisk.sh`）、termux.properties | 照抄即可 |
| `软件\` | 用到的 6 个文件：exploit、ko、ksud、3 个 APK | 照包里的版本用最稳 |
| `SOG02临时root教程.html` | 单文件版：侧边栏目录 + 主题 + 复制按钮 + 附件/软件下载 | 分享给别人直接发这个（连 `软件\` 一起发） |

---

## 全流程一张图

```
[一次性准备，约 60~90 分钟]
  核对机型 → 装 adb/NDK → 拉 Fracture 源码 → 编译 kgsl_root_su

[每次开机要做的事，约 2 分钟]
  重启清 kgsl 池 → 跑 exploit 拿 uid=0 → ksud insmod 加载 KernelSU → su 可用

[配好开机自启后，每次开机 0 操作]
  开机 → adbd 自动监听 5555 → Termux:Boot 跑脚本 → 自动跑完上面那三步
```

---

## 三条铁律（不懂先照做）

1. **每次跑 exploit 前必须重启手机**。上一次跑完会留下 256 MB 不回收的 GPU 对象，
   不重启必然全轮 `ENOMEM`。
   ⚠️ **开机自启报 `ENOMEM` 时先别急着重启**：`~/.termux/boot/` 下的备份脚本也会被
   Termux:Boot 执行，多个实例同抢 256 MB 对象，现象和"池子占死"一模一样
   （2026-12-04 踩坑，见 §6.8）。该目录**只放一个** `boot_root.sh`，备份放 `boot_bak/`。
2. **`kernelsu.ko` 只能用 `ksud insmod` 加载**，裸 `insmod` 一定失败（缺 22 个未导出符号）。
3. **跑 exploit 的进程必须处在 shell 域**（`u:r:shell:s0`）。用 Termux 直接跑必失败，
   这是实测过的域差异，不是运气问题。

---

## 出处与版本

| 组件 | 版本 | 来源 |
|---|---|---|
| 漏洞利用 | Fracture 2.0.7 | `github.com/miyoubi/CVE-2023-33107` |
| 漏洞 | CVE-2023-33107（高通 KGSL UAF） | — |
| 内核模块 | KernelSU LKM `32737` | Fracture 自带 `kernelsu.ko`，版本常量已对齐 |
| 管理器 | KernelSU `v3.3.1-57-geeb3bbf8 (32737)` | `nightly.link/tiann/KernelSU/workflows/build-manager.yml/main/manager.zip` |
| 编译工具 | Android NDK r26d | 官方 |
| 自动化宿主 | Termux 0.118.3 + Termux:Boot 0.8.1 | GitHub release |
| 开机脚本 | v3（2026-11-27，含 12-04 守护集成） | 本项目实测产物，附件 + 06 章 §6.10 |

本教程所有命令与输出均来自 2026-11-26 的真机实测（SOG02 / `58.2.C.3.127` / `4.19.157-perf+`），
开机链部分在 2026-11-27 与 2026-12-04 两次加实测（v3、两个守护），
**2026-12-06 又补了一次真冷启动复核**（111 s root / 164 s 全绿，无人接力）。未实测的步骤会明确标注。
