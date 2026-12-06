#!/system/bin/sh
# boot_zygisk.sh —— 由 termux_boot_root.sh 通过 adb(shell) + su 调起
#
# 为什么单独成脚本：
#   Termux 里的 `su` 是 $PREFIX/bin/su 假 shim（只会打印 "No su program found"），
#   `$PREFIX/bin/su` 又会遮蔽 /system/bin/su；而通过 adb shell（uid=2000 shell 域）
#   再 su 是已验证可用的路径。把这个阶段整个搬到设备端，省掉多层引号地狱。
#
# 顺序（不能换，2026-11-27 实测）：
#   post-fs-data（前台跑完，写 PFD_RC）
#   → 成功才写 boot_id 标记
#   → 再 setsid ksud soft-reboot（写 SOFT_REBOOT_SENT 供上层轮询）
#   绝对不要用 setprop ctl.restart zygote：本机必内核 panic。
#
# 🔴 v3（2026-11-27 12:28）关键改动：boot_id 标记在这里写，不在 Termux 侧写。
#   soft-reboot 会立刻杀 Termux，Termux 那侧「收到 marker → 写标记」是竞态，
#   12:21 实测标记就这样丢了，第二轮读到 mark=none 于是又完整跑了一遍
#   （重复 insmod → 硬重启）。设备端在 soft-reboot 之前写完并 sync，稳。
#
# v2 加的诊断保留：sr.log 记录 post-fs-data 前后 SELinux 状态与耗时。

set -u
LOG=/data/local/tmp/pfd.log
SR=/data/local/tmp/sr.log
MARK=/data/data/com.termux/files/home/.last_zygisk_boot
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)

: >"$SR"
echo "BOOT_ID=$BOOT_ID" >>"$SR"
echo "ENFORCE_PRE=$(getenforce 2>/dev/null)" >>"$SR"

for m in zygisksu zygisk_vector; do
    if [ -e "/data/adb/modules/$m/disable" ]; then
        rm -f "/data/adb/modules/$m/disable"
        echo "CLEARED_DISABLE=$m" >>"$SR"
    fi
done

rm -f "$LOG"
T0=$(date +%s)
/data/adb/ksud post-fs-data >"$LOG" 2>&1
rc=$?
T1=$(date +%s)
echo "PFD_RC=$rc PFD_SECONDS=$((T1 - T0))" >>"$LOG"
echo "PFD_RC=$rc PFD_SECONDS=$((T1 - T0)) ENFORCE_MID=$(getenforce 2>/dev/null)" >>"$SR"

if [ "$rc" -eq 0 ]; then
    # ⚠️ 这里曾经加过「把 SELinux 从 permissive 切回 Enforcing 再 soft-reboot」，
    #    2026-11-27 12:00 实测：这套组合触发了一次硬重启（原因未核实）。
    #    静态切换（不夹重启动作）是安全的——12:07 实测切回 Enforcing 后
    #    Vector 2.2 正常、system_server/SystemUI/launcher 全在、0 条 FATAL。
    #    所以 enforce 的恢复交给上层脚本在「框架起来之后」做，这里**不做**。

    # 先落标记，再软重启。顺序不能反：soft-reboot 一起来就开始杀进程了。
    if [ -n "$BOOT_ID" ]; then
        echo "$BOOT_ID" >"$MARK"
        chown 10321:10321 "$MARK" 2>/dev/null
        chmod 600 "$MARK" 2>/dev/null
        sync
        echo "MARK_WRITTEN=$(cat "$MARK" 2>/dev/null)" >>"$SR"
    fi

    setsid /data/adb/ksud soft-reboot >"$SR.sr" 2>&1 &
    echo "SOFT_REBOOT_SENT" >>"$SR"
else
    echo "SKIP_SOFT_REBOOT rc=$rc" >>"$SR"
fi
exit 0
