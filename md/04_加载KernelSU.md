# 04 加载 KernelSU

> 目标：把临时 root 升级成「KernelSU 管理下的常规 root」——`su` 命令可用、能装模块、能授权给 app。
> 耗时：约 10 分钟。
> 前置：第 03 章的 root shell 必须还活着（`root shell pid=...` 那条日志之后没重启过）。

---

## 4.1 为什么不能直接 `insmod`

先看错误，这样后面不会怀疑自己：

```powershell
adb forward tcp:9999 tcp:9999
python D:\sog02\out\ask_root.py "insmod /data/local/tmp/kernelsu.ko; echo rc=$?"
```

会失败。翻 dmesg 是真正的原因：

```powershell
python D:\sog02\out\ask_root.py "dmesg | grep -i kernelsu | tail -24"
```

预期看到一长串：

```
kernelsu: Unknown symbol sys_call_table (err -2)
kernelsu: Unknown symbol aarch64_insn_patch_text (err -2)
kernelsu: Unknown symbol security_hook_heads (err -2)
kernelsu: Unknown symbol avtab_search_node (err -2)
kernelsu: Unknown symbol do_mount (err -2)
kernelsu: Unknown symbol alloc_uid (err -2)
kernelsu: Unknown symbol __arm64_sys_init_module (err -2)
...
```

**这 22 个符号在 4.19 上都没有 `EXPORT_SYMBOL`**，标准模块加载器解析不了。

KernelSU 的设计是用 userspace 读 `/proc/kallsyms` 拿到这些符号的真实地址，
自己给 `kernelsu.ko` 打重定位 —— 这个活由 `ksud` 干。

---

## 4.2 准备 ksud

`ksud` 是 KernelSU 的用户态 CLI（约 6.4 MB，arm64）。

来源二选一：

**A. 从 KernelSU 官方 release 拿**

```powershell
cd D:\sog02\out
Invoke-WebRequest -Uri "https://github.com/tiann/KernelSU/releases/download/v3.3.1/ksud-aarch64-linux-android" -OutFile ksud
```

**B. 从 Fracture APK 里拿**

本教程包**不附**上游 `fracture-2.0.7.apk`；包内 `软件\ksud` 已经给好，直接用就不必看这条。
若你自己下载了那个 APK，用 7-Zip 打开，`assets/` 下若有 `ksud` 可直接提取。

验证一下是不是 aarch64 ELF：

```powershell
$f = [System.IO.File]::ReadAllBytes("D:\sog02\out\ksud")
"magic: " + [BitConverter]::ToString($f[0..3])
"machine: " + [BitConverter]::ToUInt16($f, 18) + " (183=aarch64)"
```

预期 `7F-45-4C-46` 和 `183`。

推上去：

```powershell
adb push D:\sog02\out\ksud /data/local/tmp/ksud
adb shell "chmod 755 /data/local/tmp/ksud"
```

---

## 4.3 装 userspace，再加载模块（顺序不能反）

### 第一步：`ksud install`

这一步把 ksud 自己复制到 `/data/adb/`，并建好 `/data/adb/ksu/bin/`。

```powershell
adb forward tcp:9999 tcp:9999
python D:\sog02\out\ask_root.py "/data/local/tmp/ksud install; echo INSTALL_RC=$?"
```

预期：

```
Install KernelSU userspace component
...
INSTALL_RC=0
```

验证：

```powershell
python D:\sog02\out\ask_root.py "ls -l /data/adb/ksu/bin/"
```

预期至少看到：

```
ksud -> /data/adb/ksud
resetprop -> /data/adb/ksud
bootctl
busybox
```

> 注意这里**没有 `su`**。KernelSU 的 `su` 不是文件，是内核模块拦 `execve("/system/bin/su")` 时接管，
> 不依赖磁盘上的文件。所以不需要找 `su` 二进制。

### 第二步：`ksud insmod`

```powershell
python D:\sog02\out\ask_root.py "/data/adb/ksud insmod /data/local/tmp/kernelsu.ko allow_shell=1; echo INSMOD_RC=$?"
```

预期：

```
Loaded kernel module: /data/local/tmp/kernelsu.ko
INSMOD_RC=0
```

`allow_shell=1` 的作用：允许 `shell` 域（uid 2000）使用 su，不写它的话
`adb shell su` 会被拒。

### 第三步：确认模块活着

```powershell
adb shell "cat /proc/modules | grep kernelsu"
```

预期：

```
kernelsu 192512 0 - Live 0x0000000000000000 (OE)
```

---

## 4.4 验证 su

模块加载的瞬间 KernelSU 会把自己的 SELinux policy 装进去，**enforcing 会从 Permissive 变回 Enforcing**——
这是正常行为，不要去关。

```powershell
adb shell "getenforce"
adb shell "su -c 'id; grep -E \"^Cap(Prm|Eff|Bnd)\" /proc/self/status'"
```

预期：

```
Enforcing
uid=0(root) gid=0(root) groups=0(root) context=u:r:ksu:s0
CapPrm:	0000003fffffffff
CapEff:	0000003fffffffff
CapBnd:	0000003fffffffff
```

三个关键点：

1. `context=u:r:ksu:s0` —— 不是 `shell` 域，是 KernelSU 自己的特权域
2. `CapEff` 全满 —— 这是内核直接 `commit_creds` 给的，不受 nosuid 影响
3. `Enforcing` —— 不需要关 SELinux，KSU 的 policy 让 `ksu` 域合法

接下来能做什么：

```powershell
adb shell "su -c 'ls /data/data | head -3'"
adb shell "su -c 'ls -l /data/data/com.android.settings'"
adb shell "su -c 'head -2 /proc/kallsyms'"
adb shell "su -c 'dd if=/dev/block/by-name/boot_a of=/dev/null bs=4096 count=2'"
```

预期分别：列出 app 目录、能进 `drwx------ system system`、出真地址、`8192 bytes copied`。

---

## 4.5 管理器（可选，但建议装）

没有管理器也能用 `su`，但装了才能给其它 app 授权、装模块、看日志。

### 主程序

```powershell
cd D:\sog02\out
Invoke-WebRequest -Uri "https://nightly.link/tiann/KernelSU/workflows/build-manager.yml/main/manager.zip" -OutFile manager.zip
Expand-Archive manager.zip -DestinationPath manager -Force
Get-ChildItem manager\*.apk
```

拿到类似 `KernelSU_v3.3.1-57-geeb3bbf8_32737-release.apk` 的文件，然后：

```powershell
adb install -r -d (Get-ChildItem manager\*.apk | Select-Object -First 1).FullName
```

> 这个构建用的是官方 keystore 签名，可以覆盖安装官方 tag 版，不用先卸载。
> 如果报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，说明签名不同，先 `adb uninstall me.weishu.kernelsu` 再装。

打开看状态：

```powershell
adb shell "am start -n me.weishu.kernelsu/.ui.MainActivity"
```

首页应该显示：

```
工作中 [越狱模式]
版本：32737-6
管理器版本  v3.3.1-57-geeb3bbf8 (32737-6)
内核版本    4.19.157-perf+
SELinux 状态 强制执行
```

**两边版本号必须一致**。不一致会显示「需要更新管理器」或「需要更新内核」。

### 版本不一致怎么对齐

差在 `kernelsu.ko` 里两处 `movz` 立即数（KernelSU 的 versionCode 就是 git commit 数）：

| 偏移 | 32731（Fracture 自带） | 32680 | 32737 |
|---|---|---|---|
| `0xcb48`（Rd=w11） | `0x528ffb6b` | `0x528ff50b` | `0x528ffc2b` |
| `0xcc1c`（Rd=w9） | `0x528ffb69` | `0x528ff509` | `0x528ffc29` |

公式：`0x52800000 | (versionCode << 5) | Rd`。

用 Python 改（以 32737 为例）：

```python
import struct

p = r"D:\sog02\fracture\kernelsu.ko"
d = bytearray(open(p, "rb").read())
for off, rd in ((0xCB48, 11), (0xCC1C, 9)):
    struct.pack_into("<I", d, off, 0x52800000 | ((32737 & 0xFFFF) << 5) | rd)
open(p, "wb").write(d)

# 回读校验
d2 = open(p, "rb").read()
for off in (0xCB48, 0xCC1C):
    w = struct.unpack_from("<I", d2, off)[0]
    print(hex(off), (w >> 5) & 0xFFFF)   # 应该都是 32737
```

改完重新 `adb push` + 重新 `ksud insmod`（要先重启，模块卸载不干净）。

> 改版本常量不影响模块功能，`ksud insmod` 照样返回 0。

---

## 4.6 常用操作

| 操作 | 命令 |
|---|---|
| 看模块 | `adb shell "cat /proc/modules \| grep kernelsu"` |
| 看 su 是否可用 | `adb shell "su -c id"` |
| 装模块（KernelSU 模块，不是 ko） | 用管理器 App 装 zip |
| 卸载 KSU | `adb shell "su -c '/data/adb/ksud unload'"` |
| 看 KSU 日志 | `adb shell "su -c 'dmesg \| grep -i kernelsu \| tail -20'"` |

> **`ksud unload` 之后 `su` 立刻失效**，因为 su 就是模块提供的。要恢复只能重启重跑整个流程。

---

## 本章检查清单

- [ ] `ksud install` 返回 0，`/data/adb/ksu/bin/` 有 ksud 和 busybox
- [ ] `ksud insmod` 返回 0 并打印 `Loaded kernel module`
- [ ] `/proc/modules` 里有 `kernelsu`
- [ ] `su -c id` 返回 `uid=0` 且 `context=u:r:ksu:s0`
- [ ] `CapEff` 全满
- [ ] （可选）管理器装好且版本号与内核一致

---

## 4.7 这一步之后 root 仍然会随重启消失

`kernelsu.ko` 是运行时加载的，不是刷进 boot 的。重启后模块没了、`su` 也没了。

想让它每次开机自动回来，进 `06_开机自启.md`。
