# 附件

直接能用的脚本，不用手抄。

| 文件 | 放到哪 | 用途 |
|---|---|---|
| `ask_root.py` | 电脑上任意位置 | 向 exploit 的 root shell 发命令，验证 id / caps |
| `termux_boot_root.sh` | 手机 `~/.termux/boot/boot_root.sh`（chmod 755） | 开机自启主脚本，**v3**（2026-11-27，含 12-04 两个守护的接入） |
| `boot_zygisk.sh` | 手机 `/data/local/tmp/boot_zygisk.sh`（chmod 755） | v3 的特权段：`post-fs-data` → `ksud soft-reboot` → 收尾 |
| `termux.properties` | 手机 `~/.termux/termux.properties` | 只需一行 `allow-external-apps=true` |

---

## ask_root.py 用法

```powershell
# 先转发端口（adb server 重启后 forward 会丢，所以每次都要做）
adb forward tcp:9999 tcp:9999

# 默认查 id + 五组 caps + getenforce
python ask_root.py

# 执行任意命令
python ask_root.py "ls /data/data | head -5"
python ask_root.py "id" "getenforce" "head -2 /proc/kallsyms"
```

---

## termux_boot_root.sh（v3）部署

18,483 B / MD5 `4f6bca975b55699681c8d1ca14c401c1`。它还要一个特权段脚本 `boot_zygisk.sh`（2,865 B）配合。

```powershell
adb push termux_boot_root.sh /sdcard/boot_root.sh
adb push boot_zygisk.sh      /sdcard/boot_zygisk.sh
adb shell "cp /sdcard/boot_zygisk.sh /data/local/tmp/boot_zygisk.sh"
adb shell "chmod 755 /data/local/tmp/boot_zygisk.sh"
```

然后在 Termux 里：

```bash
mkdir -p ~/.termux/boot ~/.termux/boot_bak
cp /sdcard/boot_root.sh ~/.termux/boot/boot_root.sh
chmod 755 ~/.termux/boot/boot_root.sh
ls -l ~/.termux/boot/          # 只能有 boot_root.sh 一个文件
```

前置（重启不丢，推一次即可）：`/data/local/tmp/kgsl_root_su`（第 02 章）、`/data/local/tmp/kernelsu.ko`、
`/data/adb/ksud`（第 04 章）、`~/.android/adbkey`（§6.4 准备 3）。

脚本里的参数（一般不用改）：

| 变量 | 默认 | 说明 |
|---|---|---|
| `PORT` | 5555 | adbd 监听端口，和 `persist.adb.tcp.port` 一致 |
| `TCPPORT` | 9999 | exploit 起的 root shell 端口 |
| `MAX_TRIES` | 3 | exploit 最多重试几轮 |
| `sleep 40` | 40 秒 | 开机后等内存落稳；v3 之后还有 mem gate（`MemAvailable ≥ 3.5 GB`，最多再等 120 s） |
| `~/.no_zygisk` | 无 | `touch` 出来则本次只做 root，不激活 Xposed |

日志写在 `~/boot_root.log`（超 256 KB 轮转），状态在 `~/.boot_status.json`。查看：

```powershell
adb shell "run-as com.termux cat files/home/boot_root.log"
adb shell "su -c 'cat /data/data/com.termux/files/home/.boot_status.json'"
```

> v3 与第 1 版的差别（快路径、`NEED_INSMOD` 闸、boot_id 标记、mem gate、Enforcing 收尾、单实例）
> 见正文 §6.10；两个常驻守护见 §6.11。
