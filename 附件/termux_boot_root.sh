#!/data/data/com.termux/files/usr/bin/bash
#
# SOG02 临时 root + Vector 开机自启  v3   (2026-11-27)
#
# ── v2 → v3 改了什么（每条都来自实测）───────────────────────────────
# 1) 快路径：ksud soft-reboot 会让系统重新广播 BOOT_COMPLETED，Termux:Boot 于是把
#    本脚本又跑一遍。v2 在这一轮**又完整跑了一次 exploit**（12:00:37 与 12:02:26
#    两份日志一模一样，3 分钟里吃了两次 kgsl 池）。v3 先探「kernelsu Live 且
#    su uid=0」，命中就整段跳过 —— 省约 60 s，也避免第二次碰 exploit
#    （exploit 最大的风险就是池耗尽，日志里有 "pool/race looks exhausted"）。
# 2) 收尾：v2 只做到「soft-reboot 已下发」就结束，既不验 Vector，也不管 SELinux。
#    而 exploit 自己会把 SELinux 置成 permissive，fracture.log 原文：
#        [+] SELinux is permissive for the exploit startup (KernelSU may re-enable enforcing)
#    实测 KernelSU 并不会自动切回来（每轮开机都是 Permissive）。v3 在第二轮
#    （框架已起、系统已稳）等 Framework Version → 切回 Enforcing → 再验一次 Vector。
#    2026-11-27 12:07 实测：静态切 Enforcing 后 Vector 2.2 正常、system_server /
#    SystemUI / launcher 全在、crash buffer 0 条 FATAL、短信 App 正常启动。
#    ⚠️ 但「切 Enforcing + 紧接着 soft-reboot」这个组合 12:00 触发过一次硬重启，
#    所以顺序固定为「先 soft-reboot，等框架起来，再切」，且中间不夹重启动作。
# 3) 状态落盘 ~/.boot_status.json：一条 cat 看全本次开机结果（根/版本/模块数/enforce）。
# 4) 日志带时间戳 + 超 256 KB 自动轮转到 boot_root.log.1（v2 无时间戳，看不出哪段慢）。
# 5) boot_id 标记改成「soft-reboot 真下发之后」才写。v2 是调 boot_zygisk 之前写，
#    post-fs-data 失败也会被标成已激活，本次开机就再也不重试了。
# 6) Vector 没起来自动重试一次（~/.zygisk_retry 计数，最多 1 次，防软重启循环）。
# 7) boot_completed 等满 240 s 视为失败并写 status 后退出，不再硬着头皮往下跑。
#
# ── 依赖（重启后仍在，无需重新推送）─────────────────────────────────
#   /data/local/tmp/kgsl_root_su      exploit
#   /data/local/tmp/kernelsu.ko       32737 版内核模块
#   /data/local/tmp/boot_zygisk.sh    特权段（post-fs-data → soft-reboot）
#   /data/adb/ksud                    KernelSU userspace
#   ~/.android/adbkey                 已配对私钥（与 /data/misc/adb/adb_keys 对应）
#   persist.adb.tcp.port=5555         init 开机读，adbd 自动监听 *:5555
#
# ── 开关 ────────────────────────────────────────────────────────────
#   touch ~/.no_zygisk     本次只做 root，不激活 Xposed 框架
#   bash ~/.termux/boot/boot_root.sh     手动跑一次（会自动走快路径收尾）
#
# 日志：~/boot_root.log   状态：~/.boot_status.json

set -u

LOG="$HOME/boot_root.log"
STATUS="$HOME/.boot_status.json"
MARK="$HOME/.last_zygisk_boot"
RETRY="$HOME/.zygisk_retry"
SKIPFRAME="$HOME/.no_zygisk"

ADB=/data/data/com.termux/files/usr/bin/adb
PORT=5555
DEV="127.0.0.1:$PORT"
EXP=/data/local/tmp/kgsl_root_su
KO=/data/local/tmp/kernelsu.ko
KSUD=/data/adb/ksud
TCPPORT=9999
MAX_TRIES=3
VEC=/data/adb/modules/zygisk_vector/cli
ZSH=/data/local/tmp/boot_zygisk.sh

BOOT_ID=""

# ---------- 日志：轮转 + 时间戳 ----------
if [ -f "$LOG" ]; then
    sz=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    if [ "$sz" -gt 262144 ]; then mv -f "$LOG" "$LOG.1"; fi
fi
exec >>"$LOG" 2>&1

lg() { echo "[$(date '+%H:%M:%S')] $*"; }

lg ""
lg "===== $(date '+%F %T') boot_root v3 start ====="

dev()     { "$ADB" -s "$DEV" shell "$1" 2>/dev/null | tr -d '\r'; }
root_sh() { "$ADB" -s "$DEV" shell "su -c '$1'" 2>/dev/null | tr -d '\r'; }
up_now()  { dev "cut -d' ' -f1 /proc/uptime" | cut -d. -f1 | tr -d ' \r\n'; }

# ---------- 充电上限（Sony LRC 95% 窗口 + input_suspend 兜底）----------
# 2026-12-04 新增：sysfs 重启即清空，必须每次开机重新下发。
# 幂等：start.sh 会先杀旧实例再拉起，重复调用无副作用。
# ⚠️ 2026-12-04 冷启动实测踩坑：存在性判断必须放进 su 里做。
#    /data/adb 权限是 700 root，Termux 用户态 `[ -f ... ]` 永远为假，
#    会误报“未安装”（日志 [CG] 未安装 charge_guard，跳过）。
apply_charge_guard() {
    out=$(root_sh "if [ -f /data/adb/charge_guard/start.sh ]; then sh /data/adb/charge_guard/start.sh 2>&1 | tail -1; else echo \"MISSING charge_guard\"; fi")
    lg "[CG] ${out:-<no output>}"
}

# ---------- 无线 ADB 自动开启（按 WiFi 白名单，2026-12-04）----------
# 只确保白名单 SSID 下 5555 可用，不做关闭动作，避免打断本开机链。
apply_wifi_adb_guard() {
    out=$(root_sh "if [ -f /data/adb/wifi_adb_guard/start.sh ]; then sh /data/adb/wifi_adb_guard/start.sh 2>&1 | tail -1; else echo \"MISSING wifi_adb_guard\"; fi")
    lg "[WIFIADB] ${out:-<no output>}"
}

write_status() {
    _stage="$1"; _root="$2"; _vec="$3"; _mods="$4"; _se="$5"
    _up=$(up_now)
    printf '{"ts":"%s","boot_id":"%s","stage":"%s","root":%s,"vector":"%s","modules":%s,"selinux":"%s","uptime":%s}\n' \
        "$(date '+%F %T')" "$BOOT_ID" "$_stage" "$_root" "$_vec" "${_mods:-0}" "$_se" "${_up:-0}" >"$STATUS"
    lg "[S] $(cat "$STATUS" 2>/dev/null)"
}

probe_root() {
    m=$(dev "grep -c '^kernelsu ' /proc/modules")
    if [ "$m" != "1" ]; then
        lg "[P] kernelsu 未加载 (grep -c=$m)"
        return 1
    fi
    r=$(dev "su -c 'id -u'")
    if [ "$r" != "0" ]; then
        lg "[P] kernelsu Live 但 su uid=${r:-none}"
        return 1
    fi
    return 0
}

# ---------- 1. 等开机完成 ----------
# ⚠️ 这里必须用**本地** getprop，不能走 dev()（adb shell）——adb 连接在 [2] 才建立。
#    v3 第一版写成 dev "getprop ..."，结果 [1] 永远读不到 1，240s 后误判
#    boot_timeout 直接 abort（2026-11-27 12:10:23 实测踩过）。
bc=0
i=0
while [ "$i" -lt 80 ]; do
    if [ "$(getprop sys.boot_completed 2>/dev/null | tr -d ' \r\n')" = "1" ]; then bc=1; break; fi
    i=$((i + 1))
    sleep 3
done

if [ "$bc" != "1" ]; then
    lg "[1] FAILED: 240s 内未见 sys.boot_completed=1"
    write_status boot_timeout false "" 0 ""
    lg "===== abort ====="
    exit 1
fi
lg "[1] boot_completed=1 after ${i}x3s"

# ---------- 2. 连本机 adb（socket 层，不依赖 USB 和无线调试）----------
# 注意 sleep 40（等 kgsl 池落定）不在这里，挪到「确认需要跑 exploit」之后 ——
# 快路径（soft-reboot 重播那一轮）root 已经在了，没必要白等 40 秒。
# 2026-11-27 12:17 实测：这一挪把第二轮从 70 s 压到 ~30 s。
connected=0
i=0
while [ "$i" -lt 20 ]; do
    "$ADB" connect "$DEV" >/dev/null 2>&1
    if "$ADB" devices | grep -q "^$DEV[[:space:]]*device"; then connected=1; break; fi
    i=$((i + 1))
    sleep 3
done

if [ "$connected" != "1" ]; then
    lg "[2] FAILED: adb connect"
    "$ADB" devices
    write_status adb_fail false "" 0 ""
    lg "===== abort ====="
    exit 1
fi
lg "[2] adb connected (try $((i + 1)))"
lg "[2] remote id: $(dev id)"

BOOT_ID=$(dev "cat /proc/sys/kernel/random/boot_id" | tr -d ' \r\n')
MARK_ID=$(cat "$MARK" 2>/dev/null || echo "")
lg "[2] boot_id=${BOOT_ID:-none} mark=${MARK_ID:-none}"

# ---------- 3. 快路径判定 ----------
if probe_root; then
    lg "[2.5] 快路径命中：kernelsu Live + su uid=0 → 本次跳过 exploit"
    if [ -n "$BOOT_ID" ] && [ "$BOOT_ID" = "$MARK_ID" ]; then
        FAST=1
    else
        lg "[2.5] 本次开机尚未激活框架 → 直接进 [6]"
        FAST=0
    fi
else
    lg "[2.5] root 不可用 → 走完整链路"
    FAST=0
fi

# ---------- 收尾分支（框架重启之后的那一轮）----------
finish_branch() {
    lg "[F] 收尾：等 Vector 框架就绪（这些动作都在 soft-reboot 之后，不会夹重启）"
    i=0
    vec=""
    while [ "$i" -lt 45 ]; do
        vec=$(root_sh "$VEC status 2>&1 | head -1")
        case "$vec" in
            "Framework Version"*) break ;;
        esac
        i=$((i + 1))
        sleep 2
    done

    vver=""
    mods=0
    case "$vec" in
        "Framework Version"*)
            vver=$(echo "$vec" | sed 's/^Framework Version:[[:space:]]*//')
            mods=$(root_sh "$VEC modules ls 2>&1 | grep -c enabled")
            [ -n "$mods" ] || mods=0
            lg "[F] Vector OK: version=$vver modules=$mods (等 ${i}x2s)"
            rm -f "$RETRY"
            ;;
        *)
            lg "[F] Vector 未就绪（等 ${i}x2s），最后输出: ${vec:-<empty>}"
            rc=$(cat "$RETRY" 2>/dev/null || echo 0)
            case "$rc" in ''|*[!0-9]*) rc=0 ;; esac
            if [ "$rc" -lt 1 ] && [ ! -f "$SKIPFRAME" ]; then
                echo $((rc + 1)) >"$RETRY"
                lg "[F] 触发第 $((rc + 1)) 次重试：清 boot_id 标记 → 重跑 post-fs-data + soft-reboot"
                root_sh "rm -f /data/local/tmp/sr.log" >/dev/null 2>&1
                root_sh "sh $ZSH" >/dev/null 2>&1 &
                n=""
                j=0
                while [ "$j" -lt 90 ]; do
                    n=$(root_sh "grep -c SOFT_REBOOT_SENT /data/local/tmp/sr.log 2>/dev/null")
                    [ "$n" = "1" ] && break
                    j=$((j + 1))
                    sleep 2
                done
                lg "[F] 重试 marker=[${n:-?}] after ${j}x2s"
                if [ "$n" = "1" ]; then
                    rm -f "$MARK"
                    write_status retried true "" 0 "$(dev getenforce)"
                    lg "===== DONE (retry issued) ====="
                else
                    write_status vector_fail true "" 0 "$(dev getenforce)"
                    lg "===== DONE (retry failed) ====="
                fi
                exit 0
            fi
            lg "[F] 已到重试上限（或 ~/.no_zygisk 存在），不再重试"
            write_status vector_fail true "" 0 "$(dev getenforce)"
            lg "===== DONE (vector failed) ====="
            exit 0
            ;;
    esac

    # 恢复 SELinux：exploit 把系统置成 permissive，KernelSU 不会自动切回
    se=$(dev "getenforce" | tr -d ' \r\n')
    if [ "$se" != "Enforcing" ]; then
        lg "[F] SELinux=$se → 切回 Enforcing（此时框架已起、无重启动作，实测安全）"
        root_sh "echo 1 > /sys/fs/selinux/enforce" >/dev/null 2>&1
        sleep 3
        se=$(dev "getenforce" | tr -d ' \r\n')
        lg "[F] SELinux 现在 = $se"
    else
        lg "[F] SELinux 已是 Enforcing"
    fi

    # 框架重启会杀掉上一轮拉起的守护，这里再拉一次（幂等）
    apply_charge_guard
    apply_wifi_adb_guard

    # 切完 enforce 再验一次，确认框架没被 sepolicy 卡住
    sleep 2
    vec2=$(root_sh "$VEC status 2>&1 | head -1")
    mods2=$(root_sh "$VEC modules ls 2>&1 | grep -c enabled")
    [ -n "$mods2" ] || mods2=0

    if [ "$se" = "Enforcing" ] && echo "$vec2" | grep -q "Framework Version"; then
        write_status done true "$vver" "$mods2" "$se"
        lg "[F] 全绿：root + Vector $vver(${mods2} 模块) + Enforcing，开机 $(up_now)s 就绪"
        lg "===== DONE (all green) ====="
    else
        write_status done_partial true "$vver" "$mods2" "$se"
        lg "[F] 非全绿：selinux=$se vector=${vec2:-<empty>}"
        lg "===== DONE (partial) ====="
    fi
    exit 0
}

if [ "$FAST" = "1" ]; then
    finish_branch
fi

# ---------- 4. 反复跑 exploit ----------
# 🔴 NEED_INSMOD 这道闸是 2026-11-27 12:22 那次硬重启换来的：
#    第二轮快路径命中后如果还往下走，会**再 insmod 一次同一个 ko**
#    （日志 `module: kernelsu 192512 0 - Live` → `192512 1 - Live`，use count 被加到 1），
#    紧接着 post-fs-data + soft-reboot 就把内核送下去了。
#    规则：本次没跑 exploit，就绝不碰 insmod。
NEED_INSMOD=0
if probe_root; then
    lg "[3] root 已在，跳过 exploit 与 insmod（NEED_INSMOD=0）"
else
    # 只在真要跑 exploit 时才等：开机后 kgsl 池要落一落，
    # 太早跑会 8 轮全 "reclaim missed"。
    lg "[3] 无 root，先等 40s 让 kgsl 池落定"
    sleep 40
    # 2026-12-04 实测：开机 ~50s 时 MemAvailable 只剩 1.3 GB，exploit 连 256 MB
    # GPU 对象都分不到（"KGSL returned ENOMEM on every try"），与池子脏无关。
    # 加一道内存门槛：等 MemAvailable ≥ 3.5 GB 再跑，最多再等 120s。
    i=0
    ma=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null)
    case "$ma" in ''|*[!0-9]*) ma=0 ;; esac
    while [ "$ma" -lt 3584000 ] && [ "$i" -lt 24 ]; do
        i=$((i + 1)); sleep 5
        ma=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null)
        case "$ma" in ''|*[!0-9]*) ma=0 ;; esac
    done
    lg "[3] mem gate: MemAvailable=${ma} kB（额外等了 $((i * 5))s）"
    NEED_INSMOD=1
    ok=0
    try=0
    for try in $(seq 1 $MAX_TRIES); do
        lg "[3] try $try: starting exploit"
        dev "pkill -9 kgsl_root_su" >/dev/null 2>&1
        dev "rm -f /data/local/tmp/rsh" >/dev/null 2>&1
        sleep 2
        # 2026-12-04：连 3 次开机都 "task_struct not found (reclaim missed)"，
        # 即喷淋没抢回 UAF 页。KGSL_PRESSURE_HOLD=1 让内存压力在 fork 期间保持，
        # 让 8192 个子进程从剩余空闲页里分配 → 更容易命中那一页。
        dev "rm -f /data/local/tmp/fracture.log; nohup env ROOT_SHELL=$TCPPORT INJECT_KO=0 LATE_LOAD=0 KGSL_PRESSURE_HOLD=1 $EXP > /data/local/tmp/fracture.log 2>&1 < /dev/null &" >/dev/null 2>&1
        lg "[3] exploit launched"

        up=0
        i=0
        while [ "$i" -lt 40 ]; do
            n=$(dev "grep -c 'root shell pid=' /data/local/tmp/fracture.log")
            case "$n" in
                ''|0) ;;
                *) up=1; lg "[3] root shell up (try $try, ${i}x5s)"; break ;;
            esac
            i=$((i + 1))
            sleep 5
        done

        if [ "$up" = "1" ]; then ok=1; break; fi

        lg "[3] try $try failed, tail:"
        dev "tail -4 /data/local/tmp/fracture.log" | tail -5
        if dev "grep -c 'pool/race looks exhausted' /data/local/tmp/fracture.log" | grep -qv '^0'; then
            lg "[3] KGSL pool exhausted → 必须重启，放弃本次"
            break
        fi
        sleep 15
    done

    if [ "$ok" != "1" ]; then
        lg "[3] FAILED after $try tries"
        write_status root_fail false "" 0 "$(dev getenforce)"
        lg "===== abort ====="
        exit 1
    fi
    sleep 3
fi

# ---------- 5. 通过 root shell 加载 KernelSU ----------
already=$(dev "grep -c '^kernelsu ' /proc/modules")
if [ "$NEED_INSMOD" != "1" ] || [ "$already" = "1" ]; then
    lg "[4] 跳过 insmod（NEED_INSMOD=$NEED_INSMOD, kernelsu 已加载=$already）"
else
    "$ADB" -s "$DEV" forward "tcp:$TCPPORT" "tcp:$TCPPORT" >/dev/null 2>&1
    sleep 1

    # 注意：这里必须保持 `exec 3<>... || { ... }` 的写法。
    # 非交互 bash 下 exec 重定向失败会直接把 shell 干掉，用 `if ! exec` 也一样，
    # 反而吞掉 [4] FATAL 这行日志；v2 用这个写法实测一直能进到 [5]。
    exec 3<>/dev/tcp/127.0.0.1/$TCPPORT || {
        lg "[4] FATAL: cannot open tcp $TCPPORT"
        write_status insmod_fail false "" 0 ""
        lg "===== abort ====="
        exit 1
    }
    printf '%s\n' "$KSUD insmod $KO allow_shell=1; echo KSU_INSMOD_DONE" >&3
    lg "[4] insmod sent, waiting"
    sleep 25
    exec 3<&-
    exec 3>&-

    "$ADB" -s "$DEV" forward --remove "tcp:$TCPPORT" >/dev/null 2>&1
fi

# ---------- 6. 验证 root ----------
mod=$(dev "cat /proc/modules | grep kernelsu")
ver=$(dev "su -c 'id'" 2>/dev/null)
se1=$(dev "getenforce" | tr -d ' \r\n')

lg "[5] module: ${mod:-<none>}"
lg "[5] su: ${ver:-<none>}"
lg "[5] selinux（exploit 造成的 permissive，收尾阶段会切回）: ${se1:-?}"

if [ -z "$mod" ] || ! echo "$ver" | grep -q "uid=0"; then
    lg "[5] FAILED"
    write_status root_fail false "" 0 "$se1"
    lg "===== abort ====="
    exit 1
fi
lg "[5] SUCCESS: root 就绪，开机 $(up_now)s"
apply_charge_guard
apply_wifi_adb_guard

# ---------- 7. 激活 Xposed（ZygiskNext + Vector）----------
# 要点（2026-11-27 实测，4 次内核崩溃换来的）：
#   · post-fs-data 输出几百行 sepolicy，必须后台跑 + 轮询 DONE_RC，不能 kill
#   · 第三步必须 ksud soft-reboot；setprop ctl.restart zygote 在本机必内核 panic
#   · soft-reboot 会重启 zygote，Termux 自己也会被杀 —— 脚本到此为止属正常
if [ -f "$SKIPFRAME" ]; then
    lg "[6] 跳过：存在 ~/.no_zygisk（要关掉框架自启就 touch 这个文件）"
    write_status root_only true "" 0 "$se1"
    lg "===== DONE (zygisk skipped) ====="
    exit 0
fi

lg "[6] 调 boot_zygisk.sh（post-fs-data → soft-reboot，全程在 shell 域执行）"
root_sh "rm -f /data/local/tmp/sr.log" >/dev/null 2>&1
root_sh "sh $ZSH" >/dev/null 2>&1 &

n=""
i=0
while [ "$i" -lt 90 ]; do
    n=$(root_sh "grep -c SOFT_REBOOT_SENT /data/local/tmp/sr.log 2>/dev/null")
    [ "$n" = "1" ] && break
    i=$((i + 1))
    sleep 2
done
lg "[6] zygisk 阶段 marker=[${n:-?}] after ${i}x2s"

if [ "$n" = "1" ]; then
    # boot_id 标记由设备端 boot_zygisk.sh 在 soft-reboot **之前**写。
    # 原因：soft-reboot 会立刻杀掉 Termux，本脚本写完 marker 再写标记是竞态，
    # 2026-11-27 12:21 实测标记就这样丢了（第二轮读到 mark=none 又重跑一遍）。
    got=$(cat "$MARK" 2>/dev/null || echo "")
    lg "[6] boot_id 标记（由设备端写入）= ${got:-<未写>}，期望 $BOOT_ID"
    write_status zygisk_requested true "" 0 "$se1"
    lg "[7] soft-reboot 已下发（框架重启约 40s，本脚本随后被杀属正常）"
    lg "===== DONE (zygisk requested) ====="
    exit 0
fi

lg "[7] boot_zygisk.sh 未回报 → 不写 boot_id 标记，本脚本下次运行会重试"
lg "[7] sr.log: $(root_sh "tail -3 /data/local/tmp/sr.log 2>/dev/null")"
write_status zygisk_skip true "" 0 "$se1"
lg "===== DONE (zygisk skipped) ====="
