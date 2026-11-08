#!/bin/sh
# g9209-hwinfo.sh — SM-G9209 (Exynos 7420) mainline 移植硬件体检
#
# 设计原则：
#   1. 只读。不写任何 sysfs/寄存器，不加载模块，不改配置。
#   2. 不碰死区。0x105D0000 / 0x10570000 / 0x14C80000 / 0x13650000 等地址
#      对 EL1 不响应（SEA），读一次就可能挂总线看门狗重启。
#      本脚本只通过 /sys 和 dmesg 间接判断，绝不用 devmem/mmap 探测。
#   3. 缺什么就报 "n/a"，不报错退出。
#
# 用法：
#   ./g9209-hwinfo.sh            # 全部
#   ./g9209-hwinfo.sh cpu mem    # 只跑指定章节
#   ./g9209-hwinfo.sh --check    # 只跑问题汇总（推荐日常用）
#   ./g9209-hwinfo.sh --list     # 列出章节名
#
# 章节：soc cpu mem storage display gpu audio power net input thermal
#       clock regulator kernel system

set -u
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ---------- 工具函数 ----------
r()  { cat "$1" 2>/dev/null; }
r0() { v=$(cat "$1" 2>/dev/null); [ -n "${v:-}" ] && echo "$v" || echo "n/a"; }
mb() { v=$(cat "$1" 2>/dev/null); [ -n "${v:-}" ] && echo "$((v/1048576))" || echo "0"; }
kv() { printf "  %-28s %s\n" "$1" "${2:-n/a}"; }
hdr() { printf "\n\033[1m== %s ==\033[0m\n" "$1"; }
warn() { printf "  \033[33m! %s\033[0m\n" "$1"; }
bad()  { printf "  \033[31m✗ %s\033[0m\n" "$1"; }
ok()   { printf "  \033[32m✓ %s\033[0m\n" "$1"; }
dg()   { dmesg 2>/dev/null; }

# 是否 root（很多 sysfs 需要）
IS_ROOT=0; [ "$(id -u)" = "0" ] && IS_ROOT=1

# ---------- 章节 ----------

sec_soc() {
    hdr "SoC / 平台"
    kv "型号"            "$(tr -d '\0' < /proc/device-tree/model 2>/dev/null)"
    kv "compatible"      "$(tr -d '\0' < /proc/device-tree/compatible 2>/dev/null | tr '\0' ' ' )"
    kv "内核"            "$(uname -r)"
    kv "内核版本行"      "$(r /proc/version | cut -c1-80)"
    kv "启动时间"        "$(uptime -p 2>/dev/null)"
    kv "内核命令行"      "$(r /proc/cmdline | cut -c1-120)"
    # 是否为本项目构建
    if dg | grep -q "DSHUFS-PLT\|DSH-DISP\|DSH-PREBOOT"; then
        ok "检测到本项目 DSH 系列调试打印（UFSPLT/DISP/PREBOOT）"
    fi
    SEC=""; for f in /sys/devices/system/cpu/vulnerabilities/*; do
        [ -e "$f" ] || continue
        n=$(basename "$f"); v=$(r "$f" | cut -c1-40)
        case "$v" in
            *Not\ affected*|*Mitigation*) : ;;
            *) SEC="$SEC $n" ;;
        esac
    done
    kv "未缓解的漏洞"    "${SEC:-无}"
}

sec_cpu() {
    hdr "CPU（A57 ×4 + A53 ×4）"
    kv "在线核心"        "$(r /sys/devices/system/cpu/online)"
    kv "可能核心"        "$(r /sys/devices/system/cpu/possible)"
    # 逐核型号：runtime 编号 0=A53, 1-4=A57, 5-7=A53
    i=0; while [ $i -lt 8 ]; do
        P=$(awk -v n=$i '/^processor/{p=$3} /^CPU part/{if(p==n) print $4}' /proc/cpuinfo 2>/dev/null)
        C=$(r /sys/devices/system/cpu/cpu$i/cpufreq/scaling_cur_freq)
        M=$(r /sys/devices/system/cpu/cpu$i/cpufreq/scaling_max_freq)
        G=$(r /sys/devices/system/cpu/cpu$i/cpufreq/scaling_governor)
        CAP=$(r /sys/devices/system/cpu/cpu$i/cpu_capacity)
        case "$P" in
            0xd07) T="A57" ;; 0xd03) T="A53" ;; *) T="?" ;;
        esac
        [ -n "$C" ] && C=$((C/1000)) || C="n/a"
        [ -n "$M" ] && M=$((M/1000)) || M="n/a"
        printf "  cpu%d %-4s cap=%-5s cur=%-6s max=%-6s gov=%s\n" \
            "$i" "$T" "${CAP:-n/a}" "${C}MHz" "${M}MHz" "${G:-n/a}"
        i=$((i+1))
    done
    if [ -d /sys/devices/system/cpu/cpufreq ]; then
        for p in /sys/devices/system/cpu/cpufreq/policy*; do
            [ -d "$p" ] || continue
            kv "  $(basename $p) cpus"   "$(r $p/affected_cpus)"
            kv "    可用频率"            "$(r $p/scaling_available_frequencies)"
        done
    else
        bad "没有 cpufreq（CPU 频率固定）"
    fi
    kv "拓扑"            "$(r /sys/devices/system/cpu/cpu0/topology/cluster_cpus 2>/dev/null)"
    # 简易频率实测（可选，很快）
    if [ -x /tmp/freqbench ]; then
        kv "实测 A57"    "$(taskset -c 1 /tmp/freqbench 2>/dev/null | grep -oE '[0-9.]+ GHz')"
        kv "实测 A53"    "$(taskset -c 0 /tmp/freqbench 2>/dev/null | grep -oE '[0-9.]+ GHz')"
    fi
}

sec_mem() {
    hdr "内存 / swap"
    kv "MemTotal"     "$(awk '/MemTotal/{printf "%d MiB", $2/1024}' /proc/meminfo)"
    awk '/MemTotal|MemFree|MemAvailable|Buffers|Cached|SwapTotal|SwapFree/{
        printf "  %-28s %d MiB\n", $1, $2/1024}' /proc/meminfo
    kv "swap 设备"     "$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | tr '\n' ' ')"
    kv "zram"          "$(ls /dev/zram* 2>/dev/null | wc -l) 个"
    kv "swappiness"    "$(r /proc/sys/vm/swappiness)"
    kv "dirty_ratio"   "$(r /proc/sys/vm/dirty_ratio)/$(r /proc/sys/vm/dirty_background_ratio)"
    kv "vfs_cache_pressure" "$(r /proc/sys/vm/vfs_cache_pressure)"
    kv "CMA/预留"      "$(awk '/CmaTotal/{printf "%d MiB", $2/1024}' /proc/meminfo)"
}

sec_storage() {
    hdr "存储（UFS 2.0）"
    L=$(dg | grep -oE "Power mode changed to : .*" | tail -1)
    kv "链路档位"      "${L:-n/a}"
    case "$L" in
        *G_3*) kv "  说明" "HS-G3（理论 1.45 GB/s）" ;;
        *G_2*) kv "  说明" "HS-G2（理论 725 MB/s，S6 的硬件版本）" ;;
        *G_1*) kv "  说明" "HS-G1（很慢，异常）" ;;
    esac
    for d in /sys/block/sda; do
        [ -d "$d" ] || continue
        kv "队列深度(nr_req)" "$(r $d/queue/nr_requests)"
        kv "device queue_depth" "$(r $d/device/queue_depth)"
        kv "rotational"       "$(r $d/queue/rotational)"
        kv "scheduler"        "$(r $d/queue/scheduler | tr -d '[]')"
        kv "read_ahead"       "$(r $d/queue/read_ahead_kb) KB"
    done
    echo "  --- 挂载 ---"
    findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS / 2>/dev/null | sed 's/^/  /'
    awk '$3!="tmpfs" && $1!="proc" && $1!="sysfs" && $1!="devtmpfs" && $1!~/^#/ && NF>=4{
        printf "  %-24s %-10s %s\n", $2, $3, $4}' /etc/fstab 2>/dev/null | head -8
    echo "  --- 分区 ---"
    lsblk -o NAME,SIZE,TYPE,MOUNTPOINT 2>/dev/null | head -20 | sed 's/^/  /'
    echo "  --- 用量 ---"
    df -h / 2>/dev/null | sed 's/^/  /'
    echo "  --- 大目录 ---"
    du -sh /var/log /var/cache /usr /root 2>/dev/null | sed 's/^/  /'
    M=$(dg | grep -oE "ufshcd.*errors|PHY Adapter.*" | head -1)
    kv "UFS 错误"      "${M:-无异常}"
}

sec_display() {
    hdr "显示（DECON i80 + 面板 S6E3HF2）"
    D=/sys/class/drm/card0-VGA-1
    kv "DPMS"          "$(r0 $D/dpms)"
    kv "状态"          "$(r0 $D/status)"
    kv "模式"          "$(r0 $D/modes)"
    kv "背光"          "$(r0 /sys/class/backlight/s6e3hf2/brightness)/$(r0 /sys/class/backlight/s6e3hf2/max_brightness)"
    kv "背光设备"      "$(ls /sys/class/backlight/ 2>/dev/null | tr '\n' ' ')"
    kv "active VT"     "$(r /sys/class/tty/tty0/active)"
    # exynosdrm 参数
    P=/sys/module/exynosdrm/parameters
    if [ -d "$P" ]; then
        ok "exynosdrm 已加载"
        for k in te_sync te_debug te_edges te_triggers te_fallbacks frame_done spurious_irq; do
            kv "  $k" "$(r0 $P/$k)"
        done
        kv "  dcs_send 可用" "$([ -e $P/dcs_send ] && echo yes || echo no)"
    else
        bad "exynosdrm 未加载"
    fi
    # TE 中断率（1 秒采样）
    T1=$(awk '/drm_decon_te/{s=0; for(i=2;i<=9;i++) if($i~/^[0-9]+$/) s+=$i; print s; exit}' /proc/interrupts 2>/dev/null)
    if [ -n "${T1:-}" ]; then
        sleep 1
        T2=$(awk '/drm_decon_te/{s=0; for(i=2;i<=9;i++) if($i~/^[0-9]+$/) s+=$i; print s; exit}' /proc/interrupts 2>/dev/null)
        kv "  TE 中断率" "$(( ${T2:-0} - ${T1:-0} )) 次/秒（面板 60Hz 时应≈60）"
    fi
    kv "drm_decon 中断"  "$(awk '/drm_decon$/{print $2; exit}' /proc/interrupts 2>/dev/null)"
    # 面板 tear-on 状态（dmesg 会被轮转，所以也看服务与 sysfs）
    N=$(dg | grep -c "DCS send")
    SVC=$(systemctl is-active panel-tear-on 2>/dev/null)
    kv "0x35 tear-on (dmesg)" "$N 次"
    kv "panel-tear-on 服务"   "${SVC:-n/a}"
    if [ "$N" -eq 0 ] && [ "${SVC:-}" != "active" ]; then
        warn "0x35 未发送且服务未运行 —— 面板 TE 锁存可能没开（会撕裂）"
    fi
}

sec_gpu() {
    hdr "GPU（Mali-T760 + panfrost）"
    G=/sys/class/devfreq/14ac0000.gpu
    if [ -d "$G" ]; then
        ok "panfrost 已加载"
        kv "cur_freq"        "$(r0 $G/cur_freq)"
        kv "min/max_freq"    "$(r0 $G/min_freq)/$(r0 $G/max_freq)"
        kv "governor"        "$(r0 $G/governor)"
        kv "可用频率"        "$(r0 $G/available_frequencies)"
    else
        bad "panfrost 未加载"
    fi
    kv "GPU_ID"          "$(dg | grep -oE 'mali-t760 id 0x[0-9a-f]+.*' | head -1)"
    kv "features"        "$(dg | grep -oE 'Features: L2:.*' | head -1)"
    kv "runtime_status"  "$(r0 /sys/bus/platform/devices/14ac0000.gpu/power/runtime_status)"
    kv "js fault 累计"   "$(dg | grep -c 'js fault')"
    kv "sched timeout"   "$(dg | grep -c 'sched timeout')"
    # G3D PLL 状态（debugfs）
    for f in /sys/kernel/debug/panfrost-g3d/state; do
        [ -e "$f" ] && kv "G3D PLL" "$(tr '\n' ' ' < $f)"
    done
    kv "devfreq 全部"    "$(ls /sys/class/devfreq/ 2>/dev/null | tr '\n' ' ')"
}

sec_audio() {
    hdr "音频（WM1840 / CS47L85）"
    C=$(r /proc/asound/cards)
    if echo "$C" | grep -q "no soundcards"; then
        bad "没有声卡（/proc/asound/cards: no soundcards）"
    else
        ok "声卡存在"
        echo "$C" | sed 's/^/  /'
    fi
    kv "madera probe"    "$(dg | grep -oE 'madera.*(probe of.*failed|Codec.*ready|BOOT_DONE.*timed out)' | tail -1)"
    kv "MCLK2 警告"      "$(dg | grep -c 'Missing MCLK2')"
    kv "BOOT_DONE 超时"  "$(dg | grep -c 'BOOT_DONE_STS timed out')"
    kv "LDO1 EEXIST"     "$(dg | grep -c 'Failed to add LDO1 child')"
    kv "SPI 设备"        "$(ls /sys/bus/spi/devices/ 2>/dev/null | tr '\n' ' ')"
    kv "spi1.0 已绑定"   "$([ -L /sys/bus/spi/devices/spi1.0/driver ] && echo yes || echo no)"
    kv "/dev/snd"        "$(ls /dev/snd/ 2>/dev/null | tr '\n' ' ')"
}

sec_power() {
    hdr "电源 / 充电 / PMIC"
    F=/sys/class/power_supply/max77843-fuelgauge
    C=/sys/class/power_supply/max77843-charger
    if [ -d "$F" ]; then
        CAP=$(r0 $F/capacity); UV=$(r0 $F/voltage_now); UA=$(r0 $F/current_now)
        [ "$UV" != "n/a" ] && UV="$((UV/1000)) mV"
        if [ "$UA" != "n/a" ]; then
            MA=$((UA/1000))
            [ "$MA" -lt 0 ] && UA="$MA mA（净放电）" || UA="+$MA mA（净充电）"
        fi
        kv "电量"        "${CAP}%"
        kv "电压"        "$UV"
        kv "电流"        "$UA"
        kv "状态"        "$(r0 $F/status)"
    else
        bad "fuelgauge 不可用"
    fi
    if [ -d "$C" ]; then
        kv "充电器 online/type" "$(r0 $C/online)/$(r0 $C/type)"
        kv "输入限流"           "$(r0 $C/input_current_limit) uA"
        kv "快充电流"           "$(r0 $C/constant_charge_current_max) uA"
    fi
    # 三层限流开关（这是我们踩过的坑，必须能一眼看到）
    M=/sys/module/max77843_charger/parameters
    if [ -d "$M" ]; then
        kv "safe_bringup"    "$(r0 $M/safe_bringup)   （Y=限流 500mA）"
        kv "charge_enable"   "$(r0 $M/charge_enable)  （N=只读模式，不打开充电）"
        kv "ignore_muic_cap" "$(r0 $M/ignore_muic_cap) （N=SDP 时按 500mA 封顶）"
        kv "initstate"       "$(r0 /sys/module/max77843_charger/initstate)"
    fi
    kv "charger-unlimit 服务" "$(systemctl is-enabled charger-unlimit 2>/dev/null)/$(systemctl is-active charger-unlimit 2>/dev/null)"
    # PMIC 关键电压
    #
    # 优先走 regulator 框架：如果内核里有 dsh-s2mps15-cpu 这样的 regulator 驱动，
    # 它会占用 i2c-2 的 0x66，userspace 的 i2cget 会报 "Device or resource busy"。
    # 那种情况下 regulator 列表里的 vdd_atlas / vdd_apollo 才是真相。
    PMIC_VIA_REG=0
    for d in /sys/class/regulator/regulator.*/; do
        case "$(r $d/name)" in
            vdd_atlas|vdd_apollo) PMIC_VIA_REG=1 ;;
        esac
    done
    if [ "$PMIC_VIA_REG" = "1" ]; then
        ok "PMIC 由内核 regulator 驱动接管（i2c 0x66 被占用，属正常）"
        for d in /sys/class/regulator/regulator.*/; do
            case "$(r $d/name)" in
                vdd_atlas|vdd_apollo)
                    kv "  $(r $d/name)" "$(( $(r0 $d/microvolts) / 1000 )) mV ($(r $d/state))" ;;
            esac
        done
    elif command -v i2cget >/dev/null 2>&1; then
        echo "  --- S2MPS15（i2c-2 0x66）---"
        for reg in 1c 1e 43 4c; do
            V=$(i2cget -y 2 0x66 0x$reg 2>/dev/null)
            if [ -n "${V:-}" ]; then
                case "$reg" in
                    1c) N="BUCK2 (A57 vdd_atlas)" ;;
                    1e) N="BUCK3 (A53 vdd_apollo)" ;;
                    43) N="LDO16 (codec 1.8V)" ;;
                    4c) N="LDO26 (codec 1.2V)" ;;
                esac
                VS=$((V))
                case "$reg" in
                    1c|1e) MV=$(( (400000 + 6250*VS) / 1000 )) ;;
                    *)     MV="?" ;;
                esac
                kv "  $N" "reg=0x$(printf %02x $VS) ≈ ${MV} mV"
            else
                kv "  reg 0x$reg" "读失败"
            fi
        done
    else
        warn "i2cget 不可用（i2c-tools 未装）"
    fi
    # regulators 汇总
    echo "  --- regulator（非 fixed 的）---"
    for d in /sys/class/regulator/regulator.*/; do
        N=$(r $d/name); S=$(r $d/state); MV=$(r $d/microvolts)
        [ -z "$N" ] && continue
        [ "$MV" = "0" ] && continue
        printf "  %-32s %-12s %s mV\n" "$N" "${S:-—}" "$(( ${MV:-0} / 1000 ))"
    done | head -12
    kv "thermal 最大温" "$(cat /sys/class/thermal/thermal_zone*/temp 2>/dev/null | sort -n | tail -1 | awk '{if($1>1000) printf "%.1f °C", $1/1000; else printf "%d °C", $1}')"
}

sec_net() {
    hdr "网络"
    for i in /sys/class/net/*; do
        N=$(basename "$i")
        [ "$N" = "lo" ] && continue
        S=$(r $i/operstate); M=$(r $i/address)
        A=$(ip -4 -o addr show "$N" 2>/dev/null | awk '{print $4}' | tr '\n' ' ')
        printf "  %-10s %-8s %-18s %s\n" "$N" "$S" "$M" "${A:-无IP}"
    done
    if lsmod 2>/dev/null | grep -q brcmfmac; then
        kv "WiFi 驱动" "brcmfmac (模块)"
    elif [ -d /sys/module/brcmfmac ]; then
        kv "WiFi 驱动" "brcmfmac (built-in)"
    else
        kv "WiFi 驱动" "n/a"
    fi
    kv "WiFi 连接"      "$(iw dev wlp1s0 link 2>/dev/null | head -2 | tr '\n' ' ')"
    kv "WiFi 省电"      "$(iw dev wlp1s0 get power_save 2>/dev/null | awk '{print $3}')"
    kv "brcmfmac 固件错" "$(dg | grep -c 'brcmf_msgbuf_query_dcmd: Timeout')"
    kv "USB gadget"     "$(ls /sys/class/udc/ 2>/dev/null | tr '\n' ' ')"
    kv "USB 串口"       "$(ls /dev/ttyGS* 2>/dev/null | tr '\n' ' ')"
    kv "默认路由"       "$(ip route show default 2>/dev/null | tr '\n' ' ')"
    # USB 路由劫持是我们踩过的坑
    ip route show default 2>/dev/null | grep -q "dev usb0" && \
        warn "usb0 抢了默认路由（外部网络会不通，需 ip route del default dev usb0）"
}

sec_input() {
    hdr "输入设备"
    for d in /sys/class/input/input*; do
        [ -d "$d" ] || continue
        N=$(r $d/name); E=$(r $d/event* 2>/dev/null)
        [ -z "$N" ] && continue
        printf "  %-28s %s\n" "$N" "$(basename $d)"
    done
    echo "  --- GPIO 占用 ---"
    if [ -r /sys/kernel/debug/gpio ]; then
        grep -E "gpio-[0-9]+" /sys/kernel/debug/gpio 2>/dev/null | \
            grep -vE "unused|^ *$" | head -14 | sed 's/^/  /'
    else
        warn "/sys/kernel/debug/gpio 不可读（需 root 且 debugfs 已挂）"
    fi
    kv "TE 引脚"  "$(grep -E 'gpg0' /sys/kernel/debug/gpio 2>/dev/null | grep -oE 'gpio-[0-9]+.*te.*' | head -1)"
}

sec_thermal() {
    hdr "温度"
    for z in /sys/class/thermal/thermal_zone*; do
        [ -d "$z" ] || continue
        T=$(r $z/temp); N=$(r $z/type)
        [ -z "$T" ] && continue
        if [ "$T" -gt 1000 ] 2>/dev/null; then
            printf "  %-24s %.1f °C\n" "${N:-$(basename $z)}" "$(echo "$T" | awk '{print $1/1000}')"
        else
            printf "  %-24s %s °C\n" "${N:-$(basename $z)}" "$T"
        fi
    done
    kv "cooling devices" "$(ls /sys/class/thermal/cooling_device* 2>/dev/null | wc -l)"
}

sec_clock() {
    hdr "关键时钟"
    for c in aclk_g3d sclk_ufsunipro20 aclk_peric1_66 mout_aclk_peric1_66; do
        R=$(r /sys/kernel/debug/clk/$c/clk_rate)
        [ -n "${R:-}" ] && kv "$c" "$((R/1000000)) MHz"
    done
    kv "时钟总数" "$(ls /sys/kernel/debug/clk 2>/dev/null | grep -c '^[a-z]')"
    # CMU 使能情况（我们启用过 TOPC/TOP0/PERIC1）
    echo "  --- CMU 节点状态（DTS）---"
    for a in 10570000 105d0000 105e0000 105b0000 13610000 14c80000; do
        N=$(ls -d /sys/bus/platform/devices/*$a* 2>/dev/null | head -1)
        [ -n "$N" ] && kv "  $a" "$( [ -e "$N/driver" ] && echo "已绑定 $(basename $(readlink -f $N/driver))" || echo 未绑定)"
    done
    warn "不要用 devmem 探测 0x105D0000/0x10570000/0x14C80000 —— EL1 访问会 SEA 挂总线"
}

sec_kernel() {
    hdr "内核关键配置"
    CFG=/proc/config.gz
    if [ -e "$CFG" ]; then
        for K in ANDROID_BINDER_IPC PSI DMABUF_HEAPS SW_SYNC SECURITY_SELINUX ZRAM \
                 F2FS_FS EXT4_FS DRM_PANFROST DRM_EXYNOS SND_SOC_CS47L85 MFD_MADERA \
                 CPU_FREQ_DEFAULT_GOV_POWERSAVE CPU_FREQ_DEFAULT_GOV_SCHEDUTIL; do
            V=$(zcat $CFG 2>/dev/null | grep -E "^CONFIG_$K=|^# CONFIG_$K is not set" | head -1)
            case "$V" in
                *"is not set"*) printf "  \033[31m%-32s %s\033[0m\n" "$K" "no" ;;
                "")             : ;;
                *)              printf "  \033[32m%-32s %s\033[0m\n" "$K" "$(echo "$V" | sed 's/^CONFIG_[A-Z0-9_]*=//')" ;;
            esac
        done
    else
        warn "无 /proc/config.gz（CONFIG_IKCONFIG_PROC 未开）"
    fi
    echo "  --- 内核异常计数 ---"
    kv "SEA（external abort）" "$(dg | grep -c 'synchronous external abort')"
    kv "Oops / panic"          "$(dg | grep -cE 'Oops|Kernel panic|Unable to handle')"
    kv "ramoops 已注册"        "$(dg | grep -c 'ramoops')"
    kv "pstore 条目"           "$(ls /sys/fs/pstore/ 2>/dev/null | wc -l)"
    kv "上次启动次数"          "$(journalctl --list-boots 2>/dev/null | wc -l)"
}

sec_system() {
    hdr "系统 / 服务 / 桌面"
    kv "主机名"   "$(hostname)"
    kv "根文件系统已用" "$(df -h / 2>/dev/null | awk 'NR==2{print $3" / "$2" ("$5")"}')"
    kv "loadavg"  "$(cut -d' ' -f1-3 /proc/loadavg)"
    echo "  --- 本项目自建服务 ---"
    for s in gpu-freq-max panel-tear-on charger-unlimit cpu-dvfs-boost g9209-cpu-idle-v2 g9209-powerkey; do
        E=$(systemctl is-enabled $s 2>/dev/null); A=$(systemctl is-active $s 2>/dev/null)
        [ -n "${E:-}" ] && printf "  %-24s %-10s %s\n" "$s" "${E}" "${A}"
    done
    echo "  --- 关键运行服务 ---"
    for s in nginx ssh NetworkManager gdm; do
        A=$(systemctl is-active $s 2>/dev/null)
        [ -n "${A:-}" ] && printf "  %-24s %s\n" "$s" "$A"
    done
    echo "  --- GNOME 扩展（踩过 disable-user-extensions 的坑）---"
    export XDG_RUNTIME_DIR=/run/user/0
    export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus
    kv "  disable-user-extensions" "$(gsettings get org.gnome.shell disable-user-extensions 2>/dev/null)"
    for e in keyboard-size@dsh kbd-ime-guard@dsh dash-to-dock@micxgx.gmail.com; do
        S=$(gnome-extensions info $e 2>/dev/null | grep -iE "状态|State" | head -1 | sed 's/.*: //')
        [ -n "${S:-}" ] && printf "  %-32s %s\n" "$e" "$S"
    done
    kv "  shell 进程数" "$(pgrep -c gnome-shell 2>/dev/null)"
    kv "  active VT"    "$(r /sys/class/tty/tty0/active)"
    echo "  --- 监听端口 ---"
    ss -tlnp 2>/dev/null | awk 'NR>1{printf "  %-22s %s\n", $4, $6}' | head -10
}

sec_check() {
    hdr "问题汇总（--check）"
    N=0
    add() { N=$((N+1)); printf "  \033[31m[%d] %s\033[0m\n" "$N" "$1"; [ -n "${2:-}" ] && printf "      → %s\n" "$2"; }

    # 显示
    dg | grep -q "DCS send" || add "面板 0x35 (SET_TEAR_ON) 未见发送记录" \
        "systemctl restart panel-tear-on（不发会撕裂）"
    [ "$(r0 /sys/module/exynosdrm/parameters/te_sync)" = "Y" ] || add "TE 同步未开启（te_sync != Y）" \
        "echo Y > /sys/module/exynosdrm/parameters/te_sync 或检查 /etc/modprobe.d/exynosdrm-te.conf"
    T=$(r0 /sys/module/exynosdrm/parameters/te_fallbacks)
    [ "${T:-0}" -gt 100 ] 2>/dev/null && add "TE 兜底触发次数偏高（$T）" "TE 中断可能断流，检查 gpg0 引脚与 0x35"

    # 供电
    M=/sys/module/max77843_charger/parameters
    if [ -d "$M" ]; then
        [ "$(r0 $M/safe_bringup)" = "Y" ] && add "充电器仍在 500mA 限流（safe_bringup=Y）" \
            "systemctl restart charger-unlimit（否则净放电，重载会 UVLO 硬复位）"
        [ "$(r0 $M/charge_enable)" = "N" ] && add "充电器处于只读模式（charge_enable=N）" \
            "systemctl restart charger-unlimit"
        [ "$(r0 $M/ignore_muic_cap)" = "N" ] && add "MUIC 会把电流封顶到 500mA（ignore_muic_cap=N）" \
            "systemctl restart charger-unlimit"
    fi
    UA=$(r0 /sys/class/power_supply/max77843-fuelgauge/current_now)
    if [ "$UA" != "n/a" ] && [ $((UA/1000)) -lt -300 ]; then
        add "净放电 $((UA/1000)) mA（插着充电器时不应该）" "检查充电器/线材，或看 safe_bringup"
    fi
    CAP=$(r0 /sys/class/power_supply/max77843-fuelgauge/capacity)
    if [ "$CAP" != "n/a" ] && [ "$CAP" -lt 15 ]; then
        add "电量偏低（${CAP}%）" "低于 10% 会进入 UVLO 硬复位，先充电"
    fi

    # 扩展（我们踩过 disable-user-extensions 的坑）
    export XDG_RUNTIME_DIR=/run/user/0 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus
    if [ "$(gsettings get org.gnome.shell disable-user-extensions 2>/dev/null)" = "true" ]; then
        add "disable-user-extensions = true（所有用户扩展静默不加载）" \
            "gsettings set org.gnome.shell disable-user-extensions false && systemctl restart gdm"
    fi
    for e in kbd-ime-guard@dsh keyboard-size@dsh; do
        S=$(gnome-extensions info $e 2>/dev/null | grep -iE "状态|State" | head -1 | sed 's/.*: //')
        case "${S:-}" in
            INITIALIZED|ENABLED|ACTIVE) : ;;   # ENABLED = 已启用待 shell 重启加载
            *) add "扩展 $e 未加载（状态=${S:-未知}）" \
                   "gnome-extensions enable $e 后 systemctl restart gdm" ;;
        esac
    done

    # CPU / GPU
    [ -d /sys/devices/system/cpu/cpufreq ] || add "没有 cpufreq（CPU 频率固定）" "检查 CONFIG_CPUFREQ_DT + CPU 节点 operating-points-v2"
    FA=$(dg | grep -c "js fault")
    [ "${FA:-0}" -gt 50 ] && add "panfrost js fault 累积 ${FA} 次" "通常由 GL 客户端触发，观察是否影响渲染"
    [ "$(r0 /sys/class/devfreq/14ac0000.gpu/min_freq)" = "266000000" ] && \
        warn "GPU min_freq 是 266MHz（合成会慢）—— systemctl start gpu-freq-max"

    # 音频
    r /proc/asound/cards | grep -q "no soundcards" && \
        add "没有声卡（codec 未启动）" "见 文档/05-专项/音频*.md，boot 时钟问题未解"

    # 存储 / 内存
    swapon --show 2>/dev/null | grep -q . || add "没有 swap" "dd if=/dev/zero of=/swapfile bs=1M count=2048 && mkswap && swapon"
    L=$(dg | grep -oE "G_[0-9] L_[0-9]" | tail -1)
    case "$L" in *G_1*) add "UFS 链路降到 HS-G1（$L）" "可能是链路训练失败" ;; esac

    # 内核异常
    SEA=$(dg | grep -c "synchronous external abort")
    [ "${SEA:-0}" -gt 0 ] && add "检测到 ${SEA} 次 SEA（同步外部中止）" "不要用 devmem 探测死区地址"
    OO=$(dg | grep -cE "Oops|Kernel panic|Unable to handle")
    [ "${OO:-0}" -gt 0 ] && add "检测到 ${OO} 次 Oops/panic" "journalctl -k | grep -A20 Oops"

    # 网络
    ip route show default 2>/dev/null | grep -q "dev usb0" && \
        add "usb0 抢了默认路由（外部网络不通）" "ip route del default dev usb0"

    echo
    if [ "$N" -eq 0 ]; then
        ok "没有发现问题"
    else
        printf "  \033[1m共 %d 个问题。\033[0m\n" "$N"
    fi
}

# ---------- 主入口 ----------
ALL="soc cpu mem storage display gpu audio power net input thermal clock kernel system"

case "${1:---all}" in
    --list)  echo "$ALL" | tr ' ' '\n'; exit 0 ;;
    --check) SET="check" ;;
    --all|"") SET="$ALL" ;;
    *) SET="$*" ;;
esac

printf "\033[1m\033[36m"
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║  SM-G9209 (Exynos 7420) mainline 硬件体检                     ║"
echo "║  $(date '+%Y-%m-%d %H:%M:%S %Z')   root=$IS_ROOT                          ║"
echo "╚══════════════════════════════════════════════════════════════╝"
printf "\033[0m"

for s in $SET; do
    case "$s" in
        soc|cpu|mem|storage|display|gpu|audio|power|net|input|thermal|clock|kernel|system|check)
            "sec_$s" ;;
        *) echo "  未知章节: $s（--list 查看）" ;;
    esac
done

printf "\n\033[1m体检完成。\033[0m 提示：本脚本只读，不探测死区地址。\n"
exit 0
