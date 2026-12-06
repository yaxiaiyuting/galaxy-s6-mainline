#!/bin/bash
# stage2 上机验证清单（只读，不写 sysfs、不改设备状态）
# 用法（在 g9209 设备上跑）：bash verify-on-device.sh
# 预期内核：7.4.0-rc5-dirty（由 g9209-inst-build 编译）

set -u
echo "===== 0. 基线 ====="
uname -a
echo "Image sha256(期望 3c324db6987cf62edde5edff7ec85c0be3519f5f0da68d2b99d9b6c8a8bf9ebb):"
echo "  (设备上看不到 Image 本体，用 /proc/version + vermagic 对齐)"
cat /proc/version

echo
echo "===== 1. PSI ====="
ls -l /proc/pressure/ 2>&1
cat /proc/pressure/cpu 2>&1
# 判据：/proc/pressure/ 下有 cpu io memory irq 四个文件（irq 需要 IRQ_TIME_ACCOUNTING=y，本树已 y）
#       缺 irq 只说明 IRQ time accounting 没开，cpu/io/memory 在就说明 PSI=y 生效

echo
echo "===== 2. MGLRU ====="
cat /sys/kernel/mm/lru_gen/enabled 2>&1
ls /sys/kernel/mm/lru_gen/ 2>&1
# 判据：enabled 输出 0x0007（或 y）。0x0001=MM_WALK 0x0002=NONLEAF_YOUNG 0x0004=SWAP
#       三个位都为 1 才是全功能；在 Exynos7420（ARMv8.0，无硬件 AF）上通常仍可 RW 打开，
#       但 MM_WALK/NONLEAF_YOUNG 位会在运行时被清掉（arch_has_hw_pte_young()==false）

echo
echo "===== 2b. HW_AFDBM 是否被硬件接受 ====="
grep -c 'cpu_enable_hw_dbm' /proc/kallsyms 2>&1
dmesg | grep -iE 'CPU features: detected: Hardware dirty bit management' 2>&1
dmesg | grep -iE 'Hardware dirty bit' 2>&1
# 判据：kallsyms 里有 cpu_enable_hw_dbm 说明代码编进去了（CONFIG_ARM64_HW_AFDBM=y 生效）
#       dmesg 里**有** "detected: Hardware dirty bit management" -> 芯片真支持（7420 预期没有）
#       dmesg 里**没有** -> 预期结果，ARMv8.0 无 HAFDBS，MGLRU 退回 look_around 路径，功能正常

echo
echo "===== 3. SCHED_CLUSTER ====="
grep -c 'cpu_clustergroup_mask' /proc/kallsyms 2>&1
cat /sys/kernel/debug/sched/domains/cpu0/domain*/name 2>/dev/null
# 判据：kallsyms 计数 >=1 表示 CONFIG_SCHED_CLUSTER=y 编进来了
#       若 SCHED_DEBUG/DEBUG_FS 可用且是集群拓扑，domain 名前缀里会出现 CLS
#       （8 核 big.LITTLE：cpu0-3 域链 SMT?->CLS->MC->DIE）

echo
echo "===== 4. zram 多流压缩（注意：zram 是模块 =m，必须同时更新 zram.ko）====="
modinfo zram 2>&1 | grep -E '^(filename|version|vermagic|depends)'
cat /sys/block/zram0/comp_algorithm 2>&1
ls /sys/block/zram0/ 2>&1
# 判据：comp_algorithm 列出全部可用后端，当前值带方括号，期望形如
#         lzo lzo-rle lz4 lz4hc [lz4] zstd
#       /sys/block/zram0/ 下出现 recompress / idle（multi-comp 节点）
#       出现 recompress 才说明 CONFIG_ZRAM_MULTI_COMP=y 生效

echo
echo "===== 5. panfrost THP 默认值 ====="
cat /sys/module/panfrost/parameters/transparent_hugepage 2>&1
dmesg | grep -i 'Transparent Hugepage' 2>&1
# 判据：参数值 N（默认 false），且 dmesg 不再出现 "Using Transparent Hugepage"

echo
echo "===== 6. exynosdrm fbdev 默认值 ====="
cat /sys/module/exynosdrm/parameters/fbdev 2>&1
dmesg | grep -E 'DSH-DISP.*bind: (fbdev setup SKIPPED|drm_client_setup)' 2>&1
ls -l /dev/fb* 2>&1
# 判据：参数值 N；dmesg 出现 "fbdev setup SKIPPED (fbdev=0)"；
#       不再出现 "drm_client_setup()..."；/dev/fb0 不存在

echo
echo "===== 7. stmfts 4.5s 探测延迟已回退 ====="
dmesg -t | grep -iE 'input: stmfts' 2>&1
# 判据：input 子系统注册 stmfts 的时间戳应回到 ~1.5s 量级
#       回退前是 ~6s（1.4s probe + 4.5s msleep）；回退后与 6.6 的 ~1.05s 行为对齐
