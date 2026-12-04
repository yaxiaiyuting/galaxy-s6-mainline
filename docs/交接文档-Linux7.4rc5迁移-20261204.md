# 交接文档：SM-G9209 主线内核移植 — Linux 7.4-rc5 迁移

写于：2026-12-04
交付人：前一轮维护者
接收人：负责迁移到 **Linux 7.4-rc5** 的工程师
当前基线：**Linux 6.6.0-dirty #22（代号 p412）**，已在真机连续运行 **15.85 天**

---

# 0. 三十秒速览

```
设备:    Samsung Galaxy S6 (SM-G9209 / zeroflte)，Exynos 7420，2.8 GiB RAM，26 GiB UFS
现状:    主线 Linux 6.6 + 自写/改的 59 个文件，跑 Debian + GNOME + nginx + QQ 机器人
         WiFi / GPU(700MHz) / 显示(TE同步) / 触摸 / 触摸按键 / UFS(HS-G2) / 充电 / 电池 / 音频(部分) 可用
         **已经在当无头服务器用**，SSH 192.168.5.34，swap 11 GiB (zram 3G + swapfile 8G)
目标:    把同一套移植搬到 7.4-rc5

⚠️ 这个仓库里有 4 处改动「丢了就开不了机」或「丢了 WiFi 就废」，见第 4 节。先读那节。
```

---

# 1. 硬件与启动链

## 1.1 SoC / 板级
```
SoC:      Exynos 7420 (arm64, Cortex-A57×4 + A53×4)
RAM:      2.8 GiB 可用
存储:     UFS 2.0 (HS-G2)，根分区 ext4 26 GiB
显示:     Exynos DECON7 + 三星 panel，TE 信号同步
触摸:     STM FTSS (stmfts)
触摸按键: Cypress MBR
WiFi/BT:  Broadcom BCM4358 (PCIe + UART)，[14e4:43e9]
PMIC:     S2MPS15 (主) + S2MPB02 (相机) + MAX77843 (充电/MUIC/电量计)
```

## 1.2 启动链（**非常重要，7.4 也必须遵守**）
```
S-Boot (三星原厂，会校验 boot 镜像的 Samsung sha1)
  ↓
uniLoader (我们自己维护的裸机引导器，源码在 ~/linux7420/uniLoader/)
  - 加载地址 CONFIG_TEXT_BASE = 0x47000000
  - 内嵌一份 Linux Image + 一份 DTB（链接期固定位置）
  - USB CDC 控制台：VID:PID 1209:316d，115200 8N1，开机有 5 秒窗口
  - 命令：status | log | probe | boot | reboot [recovery] | watchdog | psci
          prevlog | setcmd | dump | mrd | mwr
  ↓
Linux Image (加载到 CONFIG_PAYLOAD_ENTRY = 0x90000000)
```

## 1.3 boot 分区镜像布局（**打包时必须精确遵守**）

```
偏移        内容
0x000800    ANDROID! 头（page_size=2048）
  +8        kernel_size  = 24,986,512   ← uniLoader 二进制总长（不是内核大小！）
  +12       kernel_addr  = 0x10008000
  +16       ramdisk_size = 95
  +20       ramdisk_addr = 0x11000000
  +36       page_size    = 2048
  +40       dt_size      = 139,264
  +576      Samsung sha1（20 字节）
  尾部      "SEANDROIDENFORCE\x02"

0x0018800   内嵌 Linux Image        ← 槽 = 22,790,144 字节
0x15D4800   内嵌 DTB (40,234)       ← uniLoader 的 dtb 指针，**位置绝不可动**
0x15DE52A   └─ 726 字节 0 填充
0x15DE800   ★ uniLoader 自己的 gzip 数据（1f8b08）—— **绝不能清零！**
0x17D4B58   uniLoader 的 kernel_size 变量（8 字节小端 = 0x15BB008 = 22,786,056）
0x17D4B90   kernel 段结束
```

## 1.4 两个尺寸约束（**搞错过，浪费了一整晚**）

| 约束 | 值 | 说明 |
|---|---|---|
| Image 槽（到 DTB 起点） | **22,790,144** | 超过就压到 DTB 上 |
| uniLoader 实际拷贝量 | **22,786,056** | 超出的部分**静默丢弃**，不看日志发现不了 |

**⇒ 真实约束是拷贝量 22,786,056。** 超出部分是 64 KB 对齐填充（残留 `.debug_*` 字节），
丢弃无害 —— 已用 vmlinux 段表核实：`.data` 结束于 0x1591e98，之后是 `__bug_table` →
`.mmuoff.data` → `.bss`(NOBITS) → `.debug_aranges`。

**⇒ 若将来 Image 超过 22,786,056 且尾部不是填充**：把 uniLoader 二进制 `0x17d4358`
那个 8 字节值改大（工具支持 `--fix-size`，**但该补丁尚未在真机验证**，慎重）。

## 1.5 Samsung sha1 算法（**必须准确，否则 S-Boot 报 PAM 错误**）
```python
pos, h = page_size, hashlib.sha1()
for size in (kernel_size, ramdisk_size, second_size, dt_size):
    if size: h.update(data[pos:pos+size])
    h.update(struct.pack('<I', size))
    pos += (size + page_size - 1) // page_size * page_size
data[576:596] = h.digest()
# 校验尾部：data[pos:pos+16] == b'SEANDROIDENFORCE'
```

---

# 2. 仓库导航

```
g9209-mainline-port/
├── README.md                       项目总览（13 KB，先读这个）
├── docs/                           48 篇专题文档（见 2.1）
├── patches/
│   ├── 0001-linux-6.6-g9209-full.patch    ★ 全量 diff（59 文件，323 KB）
│   ├── arch-arm64-kernel.patch            head.S / setup.c / time.c / traps.c
│   ├── arch-arm64-boot-dts-exynos.patch   DTS
│   ├── drivers-*.patch                    各子系统拆分版（29 个）
│   └── peripheral/
│       ├── brcmfmac-txfinalize-null-guard.patch   ★ WiFi 必需
│       └── wifi-clock-msi-fix.patch               ★ WiFi 必需
├── configs/
│   └── g9209-6.6-p412.config             ★ 当前在跑的完整 .config（7941 行）
├── boot-images/
│   ├── boot-p412-working.img             ★ 30 MB，**能启动的完整镜像**（最可靠基准）
│   ├── boot-base-p411.img                29 MB，p411 基准
│   └── README.md                         打包步骤 + 布局约束
├── firmware/brcm/brcmfmac4358-pcie.bin   ★★ 591,440 字节，**唯一的原版固件，丢了 WiFi 就废**
├── device-config/                        设备上实际生效的配置（zram/sysctl/systemd/NM）
├── tools/
│   ├── g9209-mkboot.py                   ★ 打包工具（自动探测+校验，别手算）
│   └── g9209-hwinfo.sh                   14 段硬件体检脚本
├── rootfs/                               Debian 根文件系统构建
├── loader/                               uniLoader 相关
└── bringup/ drivers/                     各阶段实验代码
```

## 2.1 关键文档（按重要度）
```
★★★ docs/boot镜像打包工具与uniLoader剖析-20261117.md     打包必读 + 刷砖教训
★★★ docs/固件抢救与p409内核-20261009.md                  固件怎么从镜像里抠出来
★★★ docs/交接-Codex-20261020.md                          上一轮交接（历史背景）
★★  docs/WiFi掉线根治-时钟与MSI双修复-20261110.md          A 型故障
★★  docs/WiFi第二次故障-B型固件挂死与自动恢复-20261117.md  B 型故障
★★  docs/WiFi第三次故障-CPU热插拔打断MSI-Three故障型总结-20261119.md  C/D 型
★★  docs/服务器化调优-20261106.md                         swap/zram/sysctl 取值理由
★★  docs/exynos_drm移植-20261020.md                       显示
★★  docs/TE同步实现-20261024.md                           TE 同步（防撕裂）
★★  docs/避坑-*.md                                        各种踩坑记录（6 篇）
```

---

# 3. 完整编译流程（照着做，已验证多次）

## 3.1 准备源码树
```bash
cd ~/linux7420
# 干净源码（6.6 的 tarball 在 ~/src-dl/）
tar xJf ~/src-dl/linux-6.6.tar.xz          # → linux-6.6/

# 打全量补丁（59 文件）
patch -p1 -d linux-6.6 < ~/g9209-mainline-port/patches/0001-linux-6.6-g9209-full.patch
# ⚠️ 若某些 hunk FAILED，逐个看 patches/drivers-*.patch 里对应的子系统补丁
#    特别是 drivers/iommu/Kconfig 那个 hunk 历史上会 FAILED（非关键，可忽略）

# 再把两个 peripheral 补丁打上（WiFi 必需）
patch -p1 -d linux-6.6 < ~/g9209-mainline-port/patches/peripheral/wifi-clock-msi-fix.patch
patch -p1 -d linux-6.6 < ~/g9209-mainline-port/patches/peripheral/brcmfmac-txfinalize-null-guard.patch
```

## 3.2 固件就位（**内嵌固件必须放在这个路径**）
```bash
FD=linux-6.6/drivers/net/wireless/broadcom/brcm80211/brcmfmac/firmware/brcm
mkdir -p $FD
cp ~/g9209-mainline-port/firmware/brcm/brcmfmac4358-pcie.bin $FD/
cp ~/g9209-mainline-port/firmware/brcm/brcmfmac4358-pcie.txt $FD/
```

## 3.3 配置与编译
```bash
cd linux-6.6
cp ~/g9209-mainline-port/configs/g9209-6.6-p412.config .config
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j16 \
     Image exynos/exynos7420-zeroflte.dtb modules
```

**⚠️ `olddefconfig` 的陷阱：** 如果 Kconfig 里我们的条目丢了（例如 `PCI_EXYNOS7420`、
`REGULATOR_S2MPS15_CPU`、`FUEL_GAUGE_MAX77843`、`CHARGER_MAX77843`、
`KEYBOARD_CYPRESS_MBR_TOUCHKEY`、`SND_SOC_ZEROFLTE` 等），`olddefconfig` 会**静默删除**
这些符号，编出来的内核缺失驱动但**不报错**。

**编完必查：**
```bash
grep -E '^CONFIG_(PCI_EXYNOS7420|REGULATOR_S2MPS15_CPU|FUEL_GAUGE_MAX77843|CHARGER_MAX77843|KEYBOARD_CYPRESS_MBR_TOUCHKEY|SND_SOC_ZEROFLTE|BRCMFMAC)=' .config
# 全部应为 y
```

## 3.4 打包
```bash
python3 ~/g9209-mainline-port/tools/g9209-mkboot.py \
  --base  ~/g9209-mainline-port/boot-images/boot-p412-working.img \
  --image linux-6.6/arch/arm64/boot/Image \
  --dtb   linux-6.6/arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dtb \
  --out   /tmp/新镜像.img

# 只看布局（不动文件）
python3 .../g9209-mkboot.py --base .../boot-p412-working.img --check
```

## 3.5 刷入
```bash
# 方式 A：设备能 SSH（WiFi 或 USB 网 192.168.42.2）
scp /tmp/新镜像.img root@192.168.5.34:/tmp/
ssh root@192.168.5.34 'dd if=/tmp/新镜像.img of=/dev/disk/by-partlabel/BOOT bs=1048576 && sync
                        dd if=/dev/disk/by-partlabel/BOOT bs=1 skip=576 count=20 | od -A n -t x1
                        sync; echo b > /proc/sysrq-trigger'

# 方式 B：进 TWRP（adb）
adb devices   # 找到 recovery 设备
adb -s <serial> push /tmp/新镜像.img /tmp/
adb -s <serial> shell 'dd if=/tmp/新镜像.img of=/dev/block/by-name/BOOT bs=1048576 && sync'
adb -s <serial> reboot
```

**⚠️ `adb devices` 可能会有多个设备（本机还有 Cuttlefish 模拟器 10.177.0.2:5555），必须用 `-s` 指定。**

---

# 4. 必须移植、且**绝不能丢**的改动

## 4.1 `arch/arm64/kernel/head.S` —— 两处，丢了就开不了机

### (a) `clear_page_tables` 必须改成内联 8 字节零循环
```asm
/* 原版是  b __pi_memset  ——  在这台机器上会**挂死**（实测） */
```
**⇒ 必须保留我们的内联循环版本。** 这是 bring-up 阶段最关键的一处。

### (b) 必须保留 `dsh_vectors` 异常向量表 + `dsh_probe_checkpoint`
```asm
primary_entry 第一件事就装 dsh_vectors
  dsh_probe_c_entry  (第 ~1006 行)
  dsh_probe_exit     (第 ~1021 行)
  dsh_vectors        (第 ~1108 行)
```
**⇒ 没有它，早期异常会静默死循环，任何 bring-up 都无法调试。**
**⇒ 它配合 `dsh_regs[]`（magic `0x44534850524f4245` = "DSHPROBE"）供 uniLoader 的 `probe` 命令读现场。**

## 4.2 各子系统的 Kconfig 定义
补丁里散落着 `drivers/*/Kconfig` 的 `config XXX` 条目。**7.4 的 Kconfig 结构可能变**，
需要逐个复核对齐。清单：
```
drivers/pci/controller/dwc/Kconfig     PCI_EXYNOS7420
drivers/regulator/Kconfig              REGULATOR_S2MPS15_CPU, REGULATOR_S2MPB02
drivers/power/supply/Kconfig           FUEL_GAUGE_MAX77843, CHARGER_MAX77843
drivers/input/keyboard/Kconfig         KEYBOARD_CYPRESS_MBR_TOUCHKEY
sound/soc/samsung/Kconfig              SND_SOC_ZEROFLTE + MADERA/CS47L85/WM_ADSP 系列
drivers/iommu/Kconfig                  EXYNOS_IOMMU 相关
drivers/gpu/drm/exynos/Kconfig         我们的 DECON7 改动
```

## 4.3 各 Makefile 的 `obj-$(CONFIG_XXX) += xxx.o`
同上，7.4 里 Makefile 可能重排，需逐个确认。

## 4.4 DTS
`arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dts`（+ `exynos7.dtsi` 的改动）。
**⚠️ 特别重要的一处：pcie1 节点必须有 `clocks` / `clock-names`**
```dts
clocks = <&clock_fsys1 CLK_ACLK_FSYS1_200>,
         <&clock_fsys1 CLK_SCLK_PHY_FSYS1>,
         <&clock_fsys1 CLK_SCLK_PHY_FSYS1_26M>;
clock-names = "aclk", "sclk_phy", "sclk_phy_26m";
```
**⇒ 没有它，PCIe/WiFi 的 PHY 参考时钟没人持有（CCF 账本上 `enable_count=0`），
  随时可能被关掉 → 固件报 `No clock` → PCIe 端点死 → **只能重启整机**。**
  这条是 A 型故障的根因，详见 `docs/WiFi掉线根治-时钟与MSI双修复-20261110.md`。

## 4.5 我们自写/大改的驱动（7.4 里 API 最可能变的地方）
```
drivers/pci/controller/dwc/pci-exynos7420.c    ★★ 自写 701 行 PCIe 主机控制器
drivers/regulator/dsh-s2mps15-cpu.c            ★ CPU DVFS（i2c 直写 BUCK2/BUCK3）
drivers/gpu/drm/exynos/exynos7_drm_decon.c     ★ DECON7 + TE 同步
drivers/gpu/drm/exynos/exynos_drm_dma.c
drivers/gpu/drm/exynos/exynos_drm_drv.c
drivers/gpu/drm/tiny/simpledrm.c               早期 bring-up 用（+ simpledrm-g9209-copy.h）
drivers/input/keyboard/cypress-mbr-touchkey.c  ★ 触摸按键
drivers/input/touchscreen/stmfts.c             ★ 触摸
drivers/power/supply/max77843-charger.c        ★ 充电（含 safe_bringup 参数）
drivers/power/supply/max77843_fuelgauge.c      ★ 电量计
drivers/regulator/s2mpb02-regulator.c
drivers/regulator/s2mps11.c                    加了 S2MPS15 支持
drivers/ufs/host/ufs-exynos.c                  ★ UFS HS-G2
drivers/phy/samsung/phy-exynos7-ufs.c
drivers/phy/samsung/phy-samsung-ufs.c
drivers/clk/samsung/clk-exynos7.c              ★ 很多 CMU 启用改动
drivers/pmdomain/samsung/exynos-pm-domains.c
drivers/clocksource/exynos_mct.c               ★ 有「DSH 非连续」等修正
drivers/clocksource/arm_arch_timer.c           ★ CNTVOFF 修正（trace 里有 DSH 标记）
drivers/iommu/exynos-iommu.c
drivers/i2c/busses/i2c-gpio.c                  用于 i2c-2 上的 S2MPS15
drivers/base/core.c  drivers/base/devtmpfs.c   devtmpfs/uevent 相关修正
drivers/char/mem.c                             /dev/mem 访问放宽（调试用）
drivers/tty/tty_io.c  drivers/tty/vt/vt.c      tty/vt 修正
arch/arm64/mm/mmu.c                            页表/内存布局
sound/soc/...                                  CS47L85 + MADERA + WM_ADSP + ZEROFLTE 机器驱动
```

## 4.6 两个 peripheral 补丁（WiFi 必需）
```
patches/peripheral/wifi-clock-msi-fix.patch
  (a) DT clocks + 驱动 clk_bulk_prepare_enable   → 修 A 型（时钟被抢）
  (b) MSI 循环分发（直到 PULSE 无待处理）         → 修 C 型（丢 MSI）

patches/peripheral/brcmfmac-txfinalize-null-guard.patch
  brcmf_txfinalize() 加 if (ifp) 守卫            → 修 B 型恢复路径上的内核 Oops
  （brcmf_get_ifp() 可能返回 NULL，而 6 个调用点直接传入，
    会在 ifp->ndev->stats.tx_errors++ 处读 NULL+0x10）
```

---

# 5. 设备验证清单

## 5.1 启动后 60 秒内
```bash
ssh root@192.168.5.34     # 或 192.168.42.2（USB 网）

uname -r                                  # 应含 -dirty（LOCALVERSION="-dirty"）
dmesg | grep -cE 'Oops|Kernel panic'      # 必须 0
dmesg | grep -c 'synchronous external abort'   # 必须 0
ls /sys/fs/pstore/                        # 应为空（有内容=上次崩溃过）
```

## 5.2 各子系统
```bash
# 显示 / TE
cat /sys/module/exynosdrm/parameters/te_sync            # Y
cat /sys/module/exynosdrm/parameters/te_fallbacks       # 0
awk '/drm_decon_te/{print $2}' /proc/interrupts         # 在增长

# GPU
cat /sys/class/devfreq/14ac0000.gpu/cur_freq            # 700000000

# CPU DVFS（注意逻辑编号≠DTS reg）
cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq   # 1400000 (A53)
cat /sys/devices/system/cpu/cpufreq/policy1/scaling_max_freq   # 2100000 (A57)
cat /sys/class/regulator/regulator.*/name | grep vdd           # vdd_atlas / vdd_apollo

# WiFi（**四个指标全绿才算好**）
iw dev wlp1s0 link                                     # Connected
cat /sys/class/net/wlp1s0/address                      # 必须 fc:db:b3:56:e8:51（永久 MAC）
dmesg | grep -oE 'version 7\.[0-9.]+ \([^)]*\)'         # 7.112.53.12
cat /sys/kernel/debug/clk/sclk_phy_fsys1_26m/clk_enable_count   # **必须 1**
dmesg | grep -c 'msgbuf_query_dcmd: Timeout'           # 0
dmesg | grep -c 'No clock'                             # 0

# UFS
dmesg | grep -oE 'G_[0-9] L_[0-9]' | tail -1            # G_2 L_2 (HS-G2)

# 触摸按键 / 充电 / 电量
ls /dev/input/by-path/*mbr* 2>/dev/null
cat /sys/class/power_supply/max77843-fuelgauge/capacity      # 有数值
cat /sys/module/max77843_charger/parameters/safe_bringup     # N（bring-up 完要设 N）

# zram / swap
swapon --show                                          # zram 3G(prio100) + swapfile 8G(prio10)
cat /proc/sys/vm/swappiness                            # 150
```

## 5.3 一键体检
```bash
g9209-hwinfo.sh --check      # 14 段只读硬件检查（已部署到 /usr/local/bin/）
```

---

# 6. 四种已知 WiFi 故障型（**必读**）

| 型 | 判据 | 恢复 |
|---|---|---|
| **A** 时钟被抢 | `sclk_phy_fsys1_26m` 的 `enable_count=0`；dmesg 有 `No clock`；`D3cold`；MMIO 读 `0xffffffff` | **只能重启整机** |
| **B** 固件 MSGBUF 失步 | `msgbuf_query_dcmd: Timeout` × 数百；时钟/链路/驱动都正常 | `unbind`/`bind` 重下固件 |
| **C** CPU 热插拔打断 MSI | `carrier=0` 但 msgbuf 超时=0；dmesg `IRQ57: set affinity failed(-22)` | `nmcli disconnect`+`up` |
| **D** NM 的 MAC 随机化 | 一天几十次 `set-hw-addr: set MAC address`；大量 `ASSOC-REJECT status_code=16` | 关掉 `wifi.scan-rand-mac-address` |

**当前防护：**
```
/var/lib/g9209/hotplug.bad                存在 → CPU 热插拔已熔断（防 C 型）
/etc/NetworkManager/conf.d/99-wifi-no-rand-mac.conf   防 D 型
/usr/local/bin/wifi-recover.sh + .timer   60 秒跑一次，v3 保守模式：
    前 10 分钟只观察 → msgbuf 增长则 unbind/bind → D3cold 则只报警
    **绝不主动 disconnect**（v2 那样做反而制造了 70 次 ASSOC-REJECT）
```

**⇒ 7.4 迁移后务必重新部署这些（device-config/ 里有源文件）。**

---

# 7. 迁移到 7.4-rc5 的具体建议

## 7.1 推荐策略：**不要在原地 diff，要重新打补丁**
```bash
# ❌ 不要：把 6.6 的树直接换 7.4 的内核源码（59 个文件会大面积冲突）
# ✅ 要做：
tar xJf linux-7.4-rc5.tar.xz → linux-7.4/
# 先打架构/驱动的「整文件替换」部分，再逐个子系统解冲突
```

## 7.2 按风险排序推进

| 阶段 | 内容 | 风险 |
|---|---|---|
| 1 | `arch/arm64/kernel/head.S`（dsh_vectors + clear_page_tables） | **高** — 7.4 的 head.S 变化历来大，需手工移植 |
| 2 | DTS + `exynos7.dtsi` | 中 — 主要看 binding 有没有改名 |
| 3 | `clk-exynos7.c` / `exynos-pm-domains.c` / `exynos_mct.c` / `arm_arch_timer.c` | 中高 — 时钟框架 API 常变 |
| 4 | `pci-exynos7420.c`（自写 701 行） | **高** — DW PCIe 的 `dw_pcie_rp` / `msi_irq` / `dw_handle_msi_irq` 签名变过多次 |
| 5 | `exynos_drm` 系列（DECON7 + TE） | **高** — DRM 原子提交 API 变过多次 |
| 6 | `ufs-exynos.c` / `phy-*ufs.c` | 中 — UFS 框架 6.9 后有重构（`ufshcd-pltfrm` 拆分） |
| 7 | `max77843-*` / `s2mps11` / `s2mpb02` | 低 |
| 8 | `stmfts.c` / `cypress-mbr-touchkey.c` | 低 |
| 9 | `sound/soc`（CS47L85/MADERA/WM_ADSP） | 中 — ASoC 组件化改动频繁，且**音频本来就是部分工作** |
| 10 | `brcmfmac` 的 NULL 守卫 | 低 — 上游可能已经修了，先查 |

## 7.3 逐项要注意的 API 变化（6.6 → 7.4，需自己核对）
```
PCIe DWC:   dw_pcie_rp.pp    可能改为 dw_pcie_rp 直接成员
            pp->msi_irq[]    可能被 msi 域重构替代
            dw_handle_msi_irq(pp) 签名/存在性
DRM:        drm_simple_display_pipe / atomic helpers / drm_crtc_state
            exynos_drm 的 crtc/plane 回调签名
            dma-buf 隐式同步（我们踩过：窗口闪烁，见 docs/避坑-窗口闪烁-dma-buf隐式同步缺失-20261025.md）
CLK:        clk_hw_register / clk_parent_data / .determine_rate 回调
            CLK_SET_RATE_NO_REPARENT 等 flag 语义
PM domain:  genpd 的 attach_dev / power_on 回调
UFS:        6.9 起 ufshcd-pltfrm 被拆，host 驱动要跟着改
Timer:      arm_arch_timer 的 CNTVOFF 处理（我们做过 DSH 修正）
regulator:  regulator_ops 的 get/set_voltage 系列
```

## 7.4 迁移期间的自保措施
1. **保留 p412 的 `boot-p412-working.img`** —— 任何新镜像刷坏了，TWRP 里 dd 回去即可
2. **每次刷机前 dump 一份当前 BOOT**：`dd if=/dev/disk/by-partlabel/BOOT of=/tmp/rb.img`
3. **打包后与 `boot-p412-working.img` 逐字节对比**：应该只有 Image/DTB 区域 + sha1 不同
4. **串口控制台保持可用**（115200 8N1 on ttyACM0），这是最后的救命通道
5. **uniLoader 的 5 秒窗口**：开机时可打断进 CLI，用 `prevlog` 抓上次崩溃现场

---

# 8. 未解决问题 / 待办

## 8.1 WiFi 短周期抖动（当前最大遗留）
```
现象：稳定期正常，但会成组出现 4~30 秒的 connect/disconnect 抖动
      今天 40 次断连、58 次 ASSOC-REJECT、28 次 SSID-TEMP-DISABLED
      reason=0 / locally_generated=1（本机发起）
硬件：完全正常（15.85 天 uptime，msgbuf 超时 0，No clock 0，D3cold 0）
怀疑：wpa_supplicant 的 bgscan（simple:30:-70:86400）+ NM 周期扫描 + 驱动 roam 的组合
      信号 -59~-66 dBm，bgscan 阈值 -70，处在边界
建议：① 试 `iw dev wlp1s0 set power_save off`（已 off）
      ② 试关 bgscan：NM 的 `wifi.bgscan` 或 wpa_supplicant conf
      ③ 试 `/sys/module/brcmfmac/parameters/roamoff = 1`
      ④ 换一个 AP 验证是不是环境问题
```

## 8.2 音频只有部分工作
`sound/soc` 那套（CS47L85 + MADERA + WM_ADSP）能加载但没声音输出。
详见 `docs/避坑-Electron应用崩溃桌面-20261023.md` 附近的历史记录。

## 8.3 B 型（固件 MSGBUF 失步）无法根治
Broadcom 固件内部行为，主机侧改不了。当前靠 `wifi-recover` 的 unbind/bind 绕过，
代价约 3~4 分钟断网。

## 8.4 内存碎片需要定期重启
2.8 GiB 机器 + QQ(Electron) 峰值 1.5~2.1 GB → 碎片化快。
预期周期 **2 周**（判断标准：`compact_fail/compact_stall > 95%` 且
`awk '{print $NF}' /proc/buddyinfo` 的 order-10 块数 < 2）。
QQ 侧有 `snowluma-daily-recycle.timer` 每天 10:00 回收，能显著拉长周期。

## 8.5 `--fix-size` 补丁未验证
`tools/g9209-mkboot.py --fix-size` 会把 uniLoader 的 `kernel_size` 改到整槽。
代码上安全（`copy_checked` 有上限 29,360,128 和重叠检查），但**尚未在真机验证**。
当前不需要（填充丢弃无害）。

---

# 9. 紧急恢复预案

## 9.1 刷坏了开不了机（S-Boot 报 PAM 错误 / 卡 logo）
```
① 长按电源 10 秒强制关机
② 音量上 + Home + 电源 → 进 TWRP
③ adb push boot-p412-working.img /tmp/ && adb shell dd if=/tmp/boot-p412-working.img \
     of=/dev/block/by-name/BOOT bs=1048576 && sync
④ reboot
```

## 9.2 能开机但没网络
```
串口 ttyACM0 115200：直接有 root shell（ttyGS0 上跑 getty）
若串口 shell 也没了：开机打断进 uniLoader（5 秒窗口），用 prevlog 看崩溃现场
```

## 9.3 WiFi 死了但系统活着
```bash
# 先看是哪一型
cat /sys/kernel/debug/clk/sclk_phy_fsys1_26m/clk_enable_count   # 0=A型
dmesg | grep -c 'msgbuf_query_dcmd: Timeout'                    # >20=B型
dmesg | grep -c 'set affinity failed'                           # >0 =C型
# 恢复：先试 nmcli，再试 unbind/bind，都不行就重启
```

---

# 10. 数据交接（验证基线）

```
内核 p412 (6.6.0-dirty #22) 连续运行 15.85 天：
  硬件全绿: msgbuf 超时 0 / No clock 0 / fw_crashed 0 / D3cold 0 / SEA 0 / Oops 0
  时钟持有: sclk_phy_fsys1_26m enable_count = 1（全程稳定）
  MAC:      fc:db:b3:56:e8:51，12 天 **0 次**改动（修复前 55 次/天）
  中断:     brcmf_pcie_intr 36,542,659 次
  内存:     used 1583 MiB / available 1305 MiB / swap 540 MiB(共 11263)
  碎片:     compact_stall 58 / fail 52（12 天，对比之前 71 小时 6840/6819）
  状态:     GPU 700MHz，温度 30°C，电量 100%，失败服务 0 个
```

**⇒ 这就是 7.4 迁移成功后的对照基准。任何指标明显变差都说明移植有问题。**

---
---

# 附录 A：7.4-rc5 源码已就位 + 实测兼容性报告

**（2026-12-04 补充。以下全部是对着真实 7.4-rc5 源码核查的结果，不是推测。）**

## A.1 源码位置

```
/home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5/
  VERSION=7 PATCHLEVEL=4 SUBLEVEL=0 EXTRAVERSION=-rc5
  NAME = "Baby Opossum Posse"
  1.8 GB，103,725 个文件
  压缩包: src/linux-7.4-rc5.tar.gz (263 MB)
```

**获取方式（重要：kernel.org 的 cdn 上没有 7.4-rc5 的 tar 包）：**
```bash
# ❌ 这些都不行（7.4 还在 RC，cdn 只打正式版）
#   https://cdn.kernel.org/pub/linux/kernel/v7.x/testing/linux-7.4-rc5.tar.xz   → 404
#   https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.4-rc5.tar.xz            → 404

# ✅ 用 git tag（7.4-rc5 只以 tag 形式存在）
git clone --depth 1 --branch v7.4-rc5 https://github.com/torvalds/linux.git linux-7.4-rc5

# ✅ 或 snapshot 打包（更快，无 git 历史；但服务器不支持断点续传，断了要重下）
curl -L -o linux-7.4-rc5.tar.gz \
  https://codeload.github.com/torvalds/linux/tar.gz/refs/tags/v7.4-rc5
#   备选: https://git.kernel.org/torvalds/t/linux-7.4-rc5.tar.gz
#   263 MB，实测约 3.5 MB/s

# 校验
gzip -t linux-7.4-rc5.tar.gz && tar tzf linux-7.4-rc5.tar.gz | head -1
# → linux-7.4-rc5/
```

`src/` 已加入 `.gitignore`，源码树不进 git。

---

## A.2 兼容性实测：**关键 API 全部没变**（好消息）

| 我们依赖的 API | 7.4-rc5 状态 |
|---|---|
| `dw_handle_msi_irq(struct dw_pcie_rp *pp)` | ✅ **签名完全一致**（`pcie-designware.h:866`） |
| `struct dw_pcie_rp::msi_irq[MAX_MSI_CTRLS]` | ✅ 还在（`pcie-designware.h:454`） |
| `struct dw_pcie_rp::msi_irq_domain` | ✅ 还在（:455） |
| `struct dw_pcie_rp::msi_irq_chip` / `msi_irq_in_use` | ✅ 还在（:457/:462） |
| `devm_clk_bulk_get_optional()` | ✅ 在 |
| `clk_bulk_prepare_enable()` / `struct clk_bulk_data` | ✅ 在 |
| `struct exynos_drm_crtc_ops` 成员 | ✅ 完整（atomic_enable/disable、enable_vblank、mode_valid、mode_fixup、atomic_check、atomic_begin、update_plane、disable_plane） |
| **`te_handler` 回调 + `exynos_drm_crtc_te_handler()`** | ✅ **都在**（`exynos_drm_drv.h:152`、`exynos_drm_crtc.c:234`） |
| `drivers/ufs/host/ufshcd-pltfrm.c` | ✅ 还在（6.9 那次拆分没有影响文件名） |
| `drivers/ufs/host/ufs-exynos.c` | ✅ 在（69,499 字节） |
| `arch/arm64/boot/dts/exynos/exynos7.dtsi` | ✅ 在（20,891 字节） |
| `include/dt-bindings/clock/exynos7-clk.h` | ✅ 在 |
| `drivers/clk/samsung/clk-exynos7.c` | ✅ 在（48,467 字节） |

**⇒ 我们最大的两个风险点（自写 701 行 `pci-exynos7420.c`、TE 同步）几乎不用改。**
**⇒ 第 4.6 节那两个 WiFi 补丁理论上可以直接套用。**

---

## A.3 我们改过的 59 个文件：43 个原位存在，16 个缺失

### 缺失清单与处理方式

| 文件 | 性质 | 处理 |
|---|---|---|
| `arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dts` | 自建 | **新建**（7.4 里一个 exynos7420 DTS 都没有，21 个 .dts 只有 2200/5433/7870/7885/850/axis） |
| `...-zeroflte-touch-{gpio,power,power-test,test}.*` | 自建测试 DTS | 新建（或放弃，只是调试用） |
| `drivers/pci/controller/dwc/pci-exynos7420.c` | 自写 701 行 | **新建**（API 兼容，直接拷 + 改 Kconfig/Makefile） |
| `drivers/input/keyboard/cypress-mbr-touchkey.c` | 自写 | 新建 |
| `drivers/power/supply/max77843-charger.c` | 自写 | 新建 |
| `drivers/power/supply/max77843_fuelgauge.c` | 自写 | 新建 |
| `drivers/regulator/s2mpb02-regulator.c` | 自写 | 新建 |
| `include/linux/dsh_diag.h` / `init/dsh_debug.c` / `init/dsh_watchdog.c` | 自建调试设施 | 新建 + 在 `init/Makefile` 加条目（当前 7.4 里 0 处 dsh） |
| `drivers/gpu/drm/tiny/simpledrm-g9209-copy.h` | 自写（早期 bring-up） | 可放弃（现在用真 DECON 驱动了） |
| **`drivers/char/mem.c`** | **上游搬家** | 见 A.4 |
| **`drivers/gpu/drm/tiny/simpledrm.c`** | **上游搬家** | 见 A.4 |

---

## A.4 两处上游搬家（必须改路径）

### (1) `/dev/mem`：`drivers/char/mem.c` → 没了

```
7.4-rc5 现状：
  drivers/char/ 只有 26 个 .c，**没有 mem.c**
  drivers/char/Kconfig 里 `config DEVMEM` 还在（default y）—— 只是为了兼容旧 .config
  drivers/char/Makefile 里**没有 mem.o 了**（6.6 是 `obj-y += mem.o random.o`）
  find 全树 */char/mem.c → 不存在
  kernel/resource.c 里有 devmem 相关逻辑（新实现位置）

我们的 patch 内容（只有 4 行，bring-up 调试桩）：
  +	extern void dsh_mark(unsigned long);
  +	extern void dsh_diag_tick_test(void);
  +	dsh_mark(0x4401);
  +	dsh_diag_tick_test();
⇒ **7.4 迁移直接放弃这个 patch**（如果需要 dsh_mark，改到 kernel/resource.c 的对应位置）
```

### (2) simpledrm：`drivers/gpu/drm/tiny/` → `drivers/gpu/drm/sysfb/`

```
6.6:  drivers/gpu/drm/tiny/simpledrm.c
7.4:  drivers/gpu/drm/sysfb/simpledrm.c   ← 连带 Makefile 一起搬
      drivers/gpu/drm/sysfb/Makefile
⇒ patch 里的路径要改。不过我们现在用真的 exynos DECON 驱动了，
  simpledrm 只在最早 bring-up 阶段有用，**可以考虑整个放弃**。
```

---

## A.5 建议的迁移顺序（基于实测修正）

| 顺序 | 内容 | 实测难度 |
|---|---|---|
| 1 | 拷入 12 个自建文件（PCIe/触摸按键/充电/电量计/regulator/s2mpb02/dsh_*/DTS） | **低** — 直接用 |
| 2 | 各子系统 Kconfig + Makefile 加条目 | 低 |
| 3 | `arch/arm64/kernel/head.S` 的两处改动（`clear_page_tables` 内联 + `dsh_vectors`） | **中高** — 需手工对位，7.4 的 head.S 结构可能变 |
| 4 | DTS（新建 `exynos7420-zeroflte.dts`，并给 `exynos7.dtsi` 加我们的节点） | 中 |
| 5 | `drivers/pci/controller/dwc/pci-exynos7420.c` + 两个 WiFi 补丁 | **低** — API 兼容 |
| 6 | `clk-exynos7.c` / `exynos-pm-domains.c` / `exynos_mct.c` / `arm_arch_timer.c` | 中 |
| 7 | `exynos_drm` 系列（DECON7 + TE） | **低-中** — ops 结构没变 |
| 8 | `ufs-exynos.c` / `phy-*ufs.c` | 中 |
| 9 | `max77843-*` / `s2mps11.c` | 低 |
| 10 | `stmfts.c` | 低 |
| 11 | `sound/soc`（CS47L85/MADERA/WM_ADSP） | 中（音频本来就部分工作） |
| 12 | **放弃** `drivers/char/mem.c`、`simpledrm.c`、`simpledrm-g9209-copy.h` 三个 patch | — |

---

## A.6 编译前必做

```bash
cd src/linux-7.4-rc5
# 1. 先确认可以用我们的 config 起底（会有一堆 new symbol 需要回答）
cp ~/g9209-mainline-port/configs/g9209-6.6-p412.config .config
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig

# 2. ⚠️ 立刻检查我们的关键符号有没有被 olddefconfig 静默删掉
grep -E '^CONFIG_(PCI_EXYNOS7420|REGULATOR_S2MPS15_CPU|FUEL_GAUGE_MAX77843|CHARGER_MAX77843|KEYBOARD_CYPRESS_MBR_TOUCHKEY|SND_SOC_ZEROFLTE|BRCMFMAC|ZRAM|F2FS_FS)=' .config
# 全部应为 y 或 m。有缺的就是 Kconfig 条目没搬过来

# 3. 编
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j16 \
     Image exynos/exynos7420-zeroflte.dtb modules
```

**⇒ 打包/刷机流程不变，见第 3.4 / 3.5 节（`tools/g9209-mkboot.py` 照用，它以
  `boot-images/boot-p412-working.img` 为基准时完全不依赖内核版本）。**
