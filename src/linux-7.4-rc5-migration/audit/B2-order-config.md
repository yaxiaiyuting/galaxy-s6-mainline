# B2 — initcall 顺序 / 配置差异 / IOMMU 之后 MMIO 审计

目标：Samsung SM-G9209 / zeroflte（Exynos7420）。已知 6.6 移植版 p412 稳定，7.4-rc5 移植版真机静默死。

数据源（全部只读，未改源码、未碰真机）：

| 用途 | 路径 |
| --- | --- |
| 7.4 移植版 System.map | `src/linux-7.4-rc5-g9209-build/System.map` |
| 6.6 可用版 System.map | `/home/duanjb666/linux7420/linux-6.6/System.map` |
| 6.6 真机完整 dmesg | `/tmp/p412-dmesg.txt`（876 行，含全部 dev_info） |
| 7.4 DTB 反编译 | `src/linux-7.4-rc5-migration/7.4-sorted.dts` |
| 两份 config | `configs/g9209-6.6-p412.config`、`…/handoff/configs/g9209-7.4-rc5.config` |

方法：`__initcallN_start` 为界，取地址区间内全部 `__initcall_*` 符号按地址排序。level-6 槽是 4 字节 prel32 相对偏移项（不是 8 字节指针），所以必须按地址序而不是符号名字典序还原；`6.6` 得 440 项、`7.4` 得 452 项，link-order 即执行顺序。

---

## 结论摘要

1. **「7.4 在 0.79s 前死」这个上界不成立 —— 定界的那条 pwm 消息在 7.4 里被降级成不上屏。**
   6.6 在 `drivers/pwm/pwm-samsung.c:589` 用的是 `dev_err()`（KERN_ERR=3，loglevel=4 上屏）；7.4 同一处改成 `dev_err_probe()`（`drivers/pwm/pwm-samsung.c:575-576`），而 `dev_err_probe()` 对 `-EPROBE_DEFER` 走 `dev_dbg()`（`drivers/base/core.c:5114-5117`，KERN_DEBUG=7，**loglevel=4 不上屏**）。这条消息在 p412 里本来就是重复的 deferred-probe 重试（0.095119 首次 → 15.147460 末次，共 20 次），7.4 里它即使内核完全健康也不会出现。
   ⇒ 死亡点只有**下界 0.389947s**（`pr_emerg`，永远上屏）；**上界是开放的**，不再被 0.79s 约束。

2. **屏上那三行 `IOMMU: attach …` 不可能是 0.39s 的证据 —— 它们在 p412 里发生在 3.03s。**
   两份 config 都是 `CONFIG_DRM_EXYNOS=m`，decon 驱动在 `exynosdrm.ko` 里，由用户态加载。p412 实测：`IOMMU: attach master=13930000.decon` 在 **3.031128s**，`master_ready` / `__sysmmu_enable` 在 **3.148s**。所以这三行只能在模块加载后出现，比所谓死亡点晚 2.6s 以上。**这三行要么不属于这次 7.4 启动，要么说明内核早已活过 3s**——两种情况下都不能当作 0.39s 窗口内的证据。

3. **simpledrm 那条 G9209 打印是「补丁丢了」，不是「没跑到」。**
   6.6 在 `drivers/gpu/drm/tiny/simpledrm.c:486-487,764` 有 `G9209 fused XRGB8888-to-ARGB8888` 补丁；上游 7.x 把 simpledrm 从 `drivers/gpu/drm/tiny/` 移到 `drivers/gpu/drm/sysfb/`，**7.4 树里该补丁未随迁**（`drivers/gpu/drm/sysfb/simpledrm.c` 无任何 `G9209`/`fused` 字样）。而且这条是 `drm_info`（level 6），loglevel=4 本来就不上屏。**不能用它当进度标记。**

4. **`exynos_iommu_init` 在构造上被排除，它不是凶手。**
   probe 只做 `devm_ioremap_resource()`（`:837`）不摸寄存器；版本读 `__sysmmu_get_version()`（`:571`）对 exynos7420 走 DT match data 直接跳过（`:885-895`，源码注释明确写了「AXI transaction never completes and the boot hangs silently」）。attach 路径（`:1213-1227`）本身零 MMIO，只有 `pm_runtime_active()` 为真才调 `__sysmmu_enable()`。第一条无条件 MMIO 在 `__sysmmu_enable` 的 `:740/:748/:749`，只由 `master_ready()`（`:1246`）或 active 状态下的 attach 触发。p412 在 attach 时 `active=0`，enable 被推迟到 3.148s。

5. **PCIe 被双重排除。** `pci-exynos7420.c` 内**没有** `delayed_work` / `INIT_WORK` / `schedule_work` / `kthread` / `devfreq` / timer，全部 `readl/writel` 都在 probe 同步路径上；且它的 level-6 序号在 6.6=124、7.4=158，**都早于** IOMMU 的 205 / 228。不存在「延迟到窗口内做 MMIO」这回事。

6. **initcall 顺序在功能上没有变坏。** 385 个共有的 level-6 initcall 中，只有 9 个相对 `exynos_iommu_init` 改变了一侧，**全部是 LED 子系统，且全部是从「IOMMU 之后」挪到「IOMMU 之前」**。**没有任何摸硬件的 initcall 被挪到 IOMMU 之后**。原先「顺序变了踩到没上电的块」这条假设被证伪。

7. 候选收敛为四条：`brcmfmac`（PCIe BAR）> `panfrost`（0x14AC0000，文档记载过 SError）> `dwc3_exynos`（0x15400000，且 7.4 新开 `USB_DWC3_GENERIC_PLAT`）> 边缘项。配套实验见最后一节，其中**最高性价比是 `loglevel=8 ignore_loglevel`**，一步就能把死亡点暴露出来。

---

## initcall 顺序对照

### 锚点对照（level 6，序号=本脚本从 `__initcall6_start` 起的 1-based 序）

| 项 | 6.6 序号 | 7.4 序号 | 相对 IOMMU | 说明 |
| --- | --- | --- | --- | --- |
| `samsung_ufs_phy_driver_init` | 99 | 123 | 前 → 前 | PHY 注册，无节点不绑 |
| `pwm_samsung_driver_init` | 112 | 136 | 前 → 前 | **顺序未变**，一直在 IOMMU 前 |
| `exynos7420_pcie_driver_init` | 124 | 158 | 前 → 前 | **顺序未变** |
| `exynos_iommu_init` | 205 | 228 | — | 锚点 |
| `drm_core_init` | 206 | 229 | 后 → 后 | |
| `drm_kms_helper_init` | 207 | 230 | 后 → 后 | 7.4 新出现（7.x 拆分） |
| `samsung_dsim_driver_init` | 208 | 232 | 后 → 后 | DTS 无 dsim 节点 → 空转 |
| `simpledrm_platform_driver_init` | 209 | 233 | 后 → 后 | 会真绑 `e2a00000.framebuffer` |
| `panfrost_driver_init` | 210 | 234 | 后 → 后 | 会真绑 `gpu@14ac0000` |
| `loop_init` | 214 | 238 | 后 → 后 | |
| `brcmfmac_module_init` | 268 | 289 | 后 → 后 | 会真绑 `0000:01:00.0` |
| `vfio_init` | 271 | 290 | 后 → 后 | |
| `dwc3_exynos_driver_init` | 277 | 296 | 后 → 后 | 会真绑 `usb@15400000` |
| `dwc3_generic_driver_init` | — | 299 | **新** | 7.4 新开，`snps,dwc3` 竞争绑定 |
| `ufshcd_core_init` | 373 | 391 | 后 → 后 | |

> 注意 6.6 的 `pwm_samsung`(112) 与 `exynos7420_pcie`(124) 都排在 `exynos_iommu`(205) **之前**，7.4 同样（136 / 158 对 228）。「pwm 或 PCIe 从 IOMMU 前被挪到后」这个具体怀疑不成立。

### 7.4 窗口内清单（序号 229 → 289，IOMMU 之后到 brcmfmac，共 61 项）与「本板是否真绑设备」

判据：7.4 DTS 里有没有 `status=okay` 且 compatible 能匹配的节点。**绑设备 + 摸寄存器 = 唯一能挂总线的东西。**

| 序号 | initcall | 绑本板设备？ | 会不会打 IP 寄存器 | 窗口内风险 |
| --- | --- | --- | --- | --- |
| 229 | `drm_core_init` | 否 | 否 | 无 |
| 230 | `drm_kms_helper_init` | 否 | 否 | 无 |
| 231 | `drm_sched_fence_slab_init` | 否 | 否 | 无 |
| 232 | `samsung_dsim_driver_init` | **否**（7.4 DTS **无** `dsim@13920000`） | 否 | 无（空转注册） |
| 233 | `simpledrm_platform_driver_init` | **是**（`e2a00000.framebuffer`） | 只碰 DRAM 帧缓冲 | 低（DRAM 不挂 AXI） |
| 234 | `panfrost_driver_init` | **是**（`gpu@14ac0000`，`arm,mali-t760`） | **是** 0x14AC0000 + CMU_G3D 0x14AA0000 | **高** |
| 235 | `topology_sysfs_init` | 否 | CPU 系统寄存器 | 无 |
| 236 | `cacheinfo_sysfs_init` | 否 | 同上 | 无 |
| 237 | `devcoredump_init` | 否 | 否 | 无 |
| 238 | `loop_init` | 否 | 否 | 无 |
| 239 | `virtio_blk_init` | 否 | 否 | 无 |
| 240–249 | `bd9571mwv` `cros_ec_dev` `tps65219` `axp20x_i2c` `max77620` `mt6360` `mt6397` `rk8xx_i2c` `rk8xx_spi` `vexpress_sysreg` | **否**（DTS 里这些 compatible 出现 0 次） | 否 | 无 |
| 250–251 | `hi6421_pmic` `nxp_nci_i2c` | **否** | 否 | 无 |
| 252–254 | `sas_transport_init` `sas_class_init` `init_sd` | 否 | 否 | 无 |
| 255–260 | `ahci*` `sil24` `ceva_ahci` `pata*` | 否（无 SATA 控制器） | 否 | 无 |
| 261–270 | `init_mtd` `ofpart` `mtdblock` `cfi_probe` `physmap` `dataflash` `sst25l` `denali` `spi_nor` `cqspi` | 否 | 否 | 无 |
| 271–286 | 11× `phy_module_init` + 5× `mdio_*` | 否（无以太网 MAC） | 否 | 无 |
| 287 | `tun_init` | 否 | 否 | 无 |
| 288 | `virtio_net_driver_init` | 否 | 否 | 无 |
| 289 | `brcmfmac_module_init` | **是**（PCIe `0000:01:00.0` BCM4358） | **是**，走 PCIe BAR 0x1c200000 | **高** |

窗口之后、但在「0.79s 等效时间」内还会发生：`vfio_init`(290)、`dwc3_driver_init`(295)、`dwc3_exynos_driver_init`(296)、`dwc3_haps`(297)、`dwc3_of_simple`(298)、`dwc3_generic_driver_init`(299)。`dwc3_exynos` **会**真绑 `usb@15400000`（`samsung,exynos7-dwusb3`），并摸 0x15400000 + PHY。p412 里这段在 0.5272–0.5400s。

### 7.4 新出现、6.6 根本没有的 initcall（56 项，分组）

- **DRM 基础设施（7.x DRM_CLIENT 重构，不绑设备）**：`drm_kms_helper_init`、`fixed_layout_layout_init`、`realm_sysfs_init`
- **加密/压缩算法注册（不摸硬件）**：`crypto_aes_mod_init`、`crypto_authenc*`、`crypto_cbc/ccm/cmac/ctr/cts/ecb/gcm`、`crypto_krb5*`、`cryptomgr_init`、`crypto_null/sha1/sha256/sha3/sha512`、`camellia_init`、`hmac_module_init`、`echainiv_module_init`、`ecdh_init`、`drbg_init`、`rsa_init`、`crc32c_mod_init`、`lz4/lz4hc/lzo/lzorle_mod_init`
- **新驱动（关键三条）**：
  - `arm_smmu_init` — 7.4 里 SMMUv1/v2 驱动改为内建；本板 DT 无 `arm,smmu` 节点 → 空转
  - `dwc3_generic_driver_init` — 见候选 #3
  - `chromeos_of_hw_prober_driver_init` / `cros_ec_hwmon_driver_init` — DTS 里 `google,` 出现 **0 次** → 不绑
- **平台噪声（本板无对应硬件）**：`arch_timer_mmio_*`、`gicv5_iwb_platform_driver_init`、`xgene_msi/reboot`、`npcm_udc`、`hidma_mgmt`、`mxpcie8250`、`xhci_pci_init`、`gpio_mmio_driver_init`、`gated_fixed_clk_driver_init`、`vmclock_platform_driver_init`、`optee_rng_driver_init`、`syscon_poweroff_driver_init`、`security_initcall_device`、`nfs4blocklayout_init`
- **调试（只走内存）**：`ptdump_init`、`ptdump_debugfs_init`、`rseq_debugfs_init`

### 从 level 6 消失的（44 项，均为「移除/搬迁」，只会降低风险）

- **Xen 全家**（`xenbus_*`、`xenfs_init`、`xlblk_init`、`gntdev/gntalloc/privcmd/evtchn`、`xen_hvc/xenkbd/xenfb`）——7.4 关掉了 XEN
- **Samsung PMIC**：`s2mps11_pmic_driver_init`、`sec_pmic_driver_init`（本板用 max77843，无关）
- **MMC**：`sdhci_drv_init`、`sdhci_pltfm_drv_init`、`dw_mci_init` —— 7.4 的 `drivers/mmc/host/sdhci.c` **已无任何 initcall 声明**（`module_init` 被上游重构掉），`CONFIG_MMC_SDHCI` 仍为 `=y`。属重构，不是风险源
- **crypto 旧式**：`cpu_feature_match_AES/SHA1/SHA2_init`、`sha256_mod_init`、`blake2s_mod_init`、`crc64_*`、`crc_t10dif_mod_init`
- 其余：`bgpio_driver_init`、`brcm_gisb_driver_init`、`blackhole_netdev_init`、`netif_init`、`net_failover_init`、`init_posix_timers`、`slab_debugfs_init`、`psci_idle_init`、`hypervisor_subsys_init`、`lg_*`、`sdhci_am654`、`hidma_mgmt_init`、`syscon_poweroff_register`、`optee_rng_mod_init`

### 唯一发生的「跨 IOMMU 位移」

385 个共有 initcall 中，相对 `exynos_iommu_init` 换边的仅 9 个，**全部是 LED，且全部是「6.6 在 IOMMU 之后 → 7.4 移到 IOMMU 之前」**：

`gpio_led_driver_init`、`led_pwm_driver_init`、`syscon_led_driver_init`、`ledtrig_cpu_init`、`ledtrig_disk_init`、`ledtrig_panic_init`、`ledtrig_heartbeat`/`heartbeat_trig_init`、`timer_led_trigger_init`、`defon_led_trigger_init`

- 方向是「变早」，不是「变晚」，不可能造成「踩到还没上电的块」。
- 但 `gpio_led_driver_init` 会去配 pinctrl 的 LED GPIO——pinctrl 常开，无 AXI 风险。
- **实用副作用**：`ledtrig_heartbeat` 在 7.4 里比 6.6 更早可用 → 正好可以拿来做「内核有没有跑到用户态」的观测器（见实验 E3）。

---

## 配置差异

方法：两份 config 各自归一化（把 `# CONFIG_X is not set` 也记成键），得 6.6 6030 键 / 7.4 6450 键；`=y` 的数量 6.6 1750 → 7.4 1851。

**7.4 新 `=y` 共 229 项，但其中约 200 项是 Kconfig 推导符号**（`ARCH_HAS_*`、`CC_HAS_*`、`HAVE_*`、`AS_HAS_*`、`PGTABLE_*`、各种 `*_ERRATUM_*`），不是驱动。真正的驱动/子系统级新项如下：

| 新 `=y` 项 | 是什么 | 本板会 probe 吗 | 判定 |
| --- | --- | --- | --- |
| `DRM_CLIENT` `DRM_CLIENT_LIB` `DRM_CLIENT_SETUP` `DRM_CLIENT_SELECTION` `DRM_CLIENT_DEFAULT_FBDEV` `DRM_SYSFB_HELPER` `DRM_BRIDGE` `DRM_BRIDGE_CONNECTOR` `DRM_DISPLAY_*_HELPER` | 7.x DRM client/bridge 重构 | 不直接 probe | **间接影响最大**：正是这次重构把 simpledrm 从 `tiny/` 挪到 `sysfb/`，导致移植补丁丢失（见摘要 3） |
| `USB_DWC3_GENERIC_PLAT` | 通用 `snps,dwc3` glue 驱动 | **可能会**（DTS `usb@15400000/usb@0` 是 `compatible="snps,dwc3"`、`reg=<0 0x10000>`、有 `ranges`） | **需关注**，见候选 #3 |
| `CHROMEOS_OF_HW_PROBER` + `SENSORS_CROS_EC` | ChromeOS EC 硬件探测 | **不会**（DTS `google,` 0 次） | 排除 |
| `MFD_ROHM_PWRBUTTON` | ROHM PMIC 电源键 | **不会**（DTS 无 rohm/bd718/bd9571 节点） | 排除 |
| `USB_XHCI_PCI`、`USB_CHIPIDEA_NPCM`、`SERIAL_8250_MOXA_PCIE`、`PTP_1588_CLOCK_VMCLOCK`、`QCOM_NET_PHYLIB`、`EEPROM_93CX6` | 异构平台驱动 | 不会 | 排除 |
| `PTDUMP` + `ARCH_HAS_PTDUMP` | 页表 dump | 只读内存 | 排除 |
| `PHY_PACKAGE`、`GPIOLIB_LEGACY`、`GPIO_SHARED`、`I3C_OR_I2C`、`FB_SYSMEM_FOPS` | 基础设施 | 不 probe | 排除 |
| `G9209_P412_LOADER_ABI` | 移植自定义符号 | — | 记录 |

**没有新增的** PCIe / IOMMU / CLK / regulator / thermal / watchdog 驱动：`CONFIG_PCI`、`CONFIG_PCI_HOST_GENERIC`、`CONFIG_PCIE_DW`、`CONFIG_IOMMU_SUPPORT`、`CONFIG_EXYNOS_IOMMU`、`CONFIG_ARM_SMMU`、`CONFIG_PM_GENERIC_DOMAINS(_OF)` 在两份 config 里**完全相同**（均 `=y`），`CONFIG_PCI_EXYNOS` 两边均 `=m`。

窗口内那批 PMIC i2c 驱动（`bd9571mwv`/`tps65219`/`axp20x`/`max77620`/`mt6360`/`mt6397`/`rk8xx`/`hi6421`/`nxp_nci`/`cros_ec`）在**两份 config 里逐项相同**，不是 7.4 新开的；而 7.4 DTS 里对应 compatible 出现 **0 次**，所以它们只注册驱动不绑定任何设备 → 与本次死机无关。

> 顺带否定一条猜测：「7.4 新开了一堆 PMIC/thermal/watchdog 驱动导致摸到没上电的 IP」——**不成立**，7.4 在这几类上没有新增 `=y`。

---

## IOMMU 之后的 MMIO 逐条清单

`drivers/iommu/exynos-iommu.c`（7.4 移植版）全部 MMIO 访问点：

| 行号 | 函数 | 访问 | 何时可达 | 风险 |
| --- | --- | --- | --- | --- |
| `:837` | `exynos_sysmmu_probe` | `devm_ioremap_resource()` | probe | **无**（只建映射，不产生总线事务） |
| `:571` | `__sysmmu_get_version` | `readl(REG_MMU_VERSION)` | probe | **7.4 已跳过**：exynos7420 走 DT match data（`:885-895`），无寄存器读 |
| `:552`, `:559` | `__sysmmu_has_capa1` | `readl(REG_V7_CAPA0/1)` | v7 变体才走 | 本板 v6，不走 |
| `:704`, `:706` | `__sysmmu_enable_vid` | `readl/writel(REG_V7_CTRL_VM)` | v7 变体才走 | 本板不走 |
| `:736` | `__sysmmu_enable` | `writel(CTRL_BLOCK, REG_MMU_CTRL)`（条件路径后重开） | `__sysmmu_enable` | 见下 |
| **`:740`** | `__sysmmu_enable` | **`writel(CTRL_ENABLE, REG_MMU_CTRL)`** | `__sysmmu_enable` | **本驱动第一条无条件 MMIO** |
| `:748`, `:749` | `__sysmmu_enable` | `readl(REG_MMU_CTRL)`、`readl(REG_MMU_STATUS)` | 同上 | 读回，同样要求块已上电 |
| `:524` | `__sysmmu_set_ptbase` | `writel(pt_base, pt_base)` | `__sysmmu_enable` | 同上 |
| `:694` | `__sysmmu_init_config` | `writel(cfg, REG_MMU_CFG)` | `__sysmmu_enable` | 同上 |
| `:493`,`:503-511` | `__sysmmu_tlb_invalidate*` | `writel(flush_*)` | map/unmap 时 | 需块已上电 |
| `:673-674` | `__sysmmu_disable` | `writel(CTRL_DISABLE/CFG=0)` | suspend/resume | 需块已上电 |
| `:634`, `:656` | `exynos_sysmmu_irq` | `readl(int_status)`、`writel(int_clear)` | 中断上下文 | 只在 fault 时 |
| `:333`,`:358`,`:367-369` | `show_fault_information` | `readl(fault_*)` | fault 时 | 只在 fault 时 |
| `:528-540` | `__sysmmu_enable_clocks` | `clk_prepare_enable`（CMU 寄存器） | `__sysmmu_enable` | CMU 常开，本身安全 |
| `:470-483` | `sysmmu_block/unblock` | `writel/readl(CTRL/STATUS)` | enable 过程中 | 同上 |

**谁在窗口里可能走到 `:740`？** 只有两条路径：

1. `exynos_iommu_attach_dev()`（`:1193-1236`）→ 它对每个 controller 打印 `attach sysmmu=… active=%d` 后，**仅当 `pm_runtime_active()` 为真**才 `__sysmmu_enable()`（`:1221-1224`）。
2. `exynos_iommu_master_ready()`（`:1246-1264`）→ `owner->ready` 置位后对 `data->domain && !data->active` 的 sysmmu 调 `__sysmmu_enable()`。

两条路径的触发者都是 **master 设备驱动**（decon / exynos-drm），而 `CONFIG_DRM_EXYNOS=m` ⇒ 只能在用户态 `modprobe exynosdrm` 之后。p412 实测：attach 3.031s（`active=0`，**没有**走 enable），`master_ready` 3.148s（此时 DISP 域已由 decon 驱动上电，`ctrl=0x5 status=0x0`）。

**结论（本驱动自身清白）**：`exynos_iommu_init` 从进入 `init enter`（`:1739`）到 `platform_driver_register ret=0`（`:1741`）之间，除了 `devm_ioremap_resource`、`devm_clk_get_optional`、`devm_request_irq`、`iommu_device_sysfs_add`、`iommu_device_register`、`pm_runtime_enable` 之外**没有任何一次寄存器读写**。sysmmu 的第一次真实寄存器访问被源码注释明确推迟到 master 上电之后。

> 需要盯的**唯一**残余风险：`pm_runtime_enable()` 之后 `runtime_status` 默认是 `RPM_ACTIVE`，若某个 master 恰好在 sysmmu 尚未 runtime-suspend 时 attach，`pm_runtime_active()` 会返回真 → `__sysmmu_enable()` 立刻在 DISP 域仍关的情况下写 0x13a00000 → **AXI 挂死且不报错**。p412 里观察到的是 `active=0`，所以没踩到；7.4 上必须确认同一个 attach 时刻 `active` 仍为 0（`IOMMU: attach sysmmu=… active=?` 这行就是探针）。这也是为什么「attach 三行发生在 0.39s」如果为真会非常危险——但摘要 2 已证明它不可能在 0.39s。

---

## 候选排序与实验设计

### 排序（只用「0.39s 之后、等效 0.79s 之前会执行到 + 会摸没上电的 IP」两个条件筛）

| # | 候选 | 具体哪一行 / 哪一次忙等 | 为什么会挂住总线 | 置信度 |
| --- | --- | --- | --- | --- |
| **1** | **`brcmfmac` 摸 PCIe BAR** | `brcmfmac_pcie_probe()` → `brcmf_chip_recognition()` 首次 config/BAR 读（p412: 0.410138 `enabling device` → 0.523699 固件请求） | PCIe 链路若在 LTSSM up 之后掉线（WiFi 模块供电/PERST 时序），对 dead link 的 MMIO **永远不 completion**，CPU 在 `readl` 里死等，无异常 | 中高 |
| **2** | **`panfrost` 读 GPU_ID @0x14AC0000** | `panfrost_gpu_init()` → `gpu_read(pfdev, GPU_ID)`（7.4 `panfrost_device.c:312` 调用链；GD 寄存器在 0x14AC0000） | G3D 域若未真正上电，读 GPU 寄存器 → 该 SoC 上「挂总线不报错」。**6.6 的 DTS 注释已记载同一地址发生过 Asynchronous SError**（p207 事故） | 中高 |
| **3** | **`dwc3_exynos` / 新增 `dwc3_generic` 重复绑定 @0x15400000** | `dwc3_exynos_driver_init`(296) 建子设备 → `dwc3_driver_init`(295) 已在先；7.4 新开 `dwc3_generic_driver_init`(299) 也匹配 `snps,dwc3` | 若 generic glue 抢先/重复初始化 DWC3 核心寄存器，而此时 exynos PHY 未配好 → USB3 块寄存器访问挂死 | 中 |
| **4** | `simpledrm` probe | `simpledrm_probe()` → `devm_ioremap` + `drm_aperture_remove_conflicting_devices()` | 只碰 DRAM 帧缓冲，**不构成 AXI 挂死**；且它的打印已因补丁丢失而消失（假信号） | 低（基本排除） |
| — | `samsung_dsim` | `samsung_dsim_driver_init` | 7.4 DTS **没有 dsim 节点** → 空转 | 排除 |
| — | `exynos_iommu` / PCIe host | 见上两节 | 构造上无窗口内 MMIO | 排除 |

> 排序理由补充：候选 1、2 都符合「有真实 MMIO + 目标块可能没上电 + 无异常只停顿」。候选 2 还有历史事故记录背书（同一地址、同一 SError 形态），只是那次是 `pm_runtime_resume` 后的 SError 而非 probe 期挂死，所以排在 1 之后。

### 实验设计（判据只有一条：内核有没有跑到用户态）

前提：无串口、无可用 pstore（被 S-Boot 擦）、loglevel=4 只放 level≤3 上屏。因此**先把观测通道打开**，再用「用户态可观测信号」做最终判据。

**E0（先做，性价比最高，不改代码）——把窗口内的消息放上屏**
`loglevel=8 ignore_loglevel`（或 `debug`）。这样 `dev_info` 级全部上屏，`simpledrm`、`panfrost clock rate`、`brcmfmac enabling device`、`dwc3` 这些全都会出现，**死亡点一步定位**。
- 期望：屏幕上出现 `panfrost … clock rate = 266000000` → 说明 panfrost 已进入 probe；若停在 `enabling device (0000 -> 0002)` 之前，凶手在 brcmfmac 之前。
- 若这条被 S-Boot 吞掉，退到 E1。

**E1（不改代码，无需重编）——`initcall_blacklist` 二分**
在 cmdline 上逐个屏蔽候选，屏蔽后能跑到用户态就锁定该驱动：
```
initcall_blacklist=brcmfmac_module_init
initcall_blacklist=panfrost_driver_init
initcall_blacklist=dwc3_generic_driver_init
initcall_blacklist=dwc3_exynos_driver_init
initcall_blacklist=simpledrm_platform_driver_init
```
组合顺序：先 `brcmfmac` 单独 → 若无改善再 `panfrost` 单独 → 再 `dwc3_generic`（只在 panfrost 排除后才试）。**一次只屏蔽一个**，否则无法归因。

**E2（最直接的定位手段，需重编但改动极小）——把窗口内的 `dev_info` 升成 `pr_emerg`**
在 `simpledrm_probe` / `panfrost_clk_init` / `panfrost_gpu_init` / `brcmfmac_pcie_probe` / `dwc3_exynos_probe` 的入口各插一行 `pr_emerg("B2: <name> enter\n")`，重编后按屏上最后一行判定。这相当于把 loglevel 问题绕开、且不依赖 S-Boot 是否转发 console。**推荐与 E1 并行**。

**E3（用户态判据 A）——通知 LED / heartbeat**
7.4 里 `ledtrig_heartbeat`、`gpio_led_driver_init` 被挪到 IOMMU **之前**，因此用户态一起来就能用：
```
sh -c 'for i in $(seq 1 6); do echo 255 > /sys/class/leds/*/brightness; sleep 0.3; echo 0 > /sys/class/leds/*/brightness; sleep 0.3; done'
```
判据：看到 6 次快闪 = 用户态活了；全黑 = 没到用户态。**与显示栈完全无关**，最适合当最终判据。

**E4（用户态判据 B）——framebuffer 填充**
bootloader 一直在扫 `e2a00000` 那块 framebuffer（所以 pr_emerg 才能上屏），因此用户态只要 `mmap /dev/fb0` 填满一个纯色就能在屏上看到突变：
```
dd if=/dev/zero of=/dev/fb0 bs=1M count=8     # 或小工具 memset 成 0xFF
```
判据：屏幕从文字变成纯色 = 用户态到了。注意 fbcon 可能会在下次 printk 时重绘，所以填完就 `dmesg -n 1` 静音。

**E5（用户态判据 C）——`reboot -f` 自证**
用户态起来 8 秒后 `reboot -f`。判据：设备自行重启（开机 Logo 重现）= 用户态到了。适合 E3/E4 因硬件差异不可靠时兜底。

**建议执行顺序**：E0 → （若无效）E1 逐项 + E3 判据 → E2 并行确认 → 锁定后回到对应驱动做定点核对（候选 1 看 LTSSM/iATU，候选 2 看 G3D 域状态寄存器 0x105C4100，候选 3 看 `snps,dwc3` 到底被谁 bound：`/sys/bus/platform/drivers/*/` 下比对）。

---

## 附：本次审计纠正的三个「前提」

| 原前提 | 实际 | 影响 |
| --- | --- | --- |
| 7.4 死在 `0.389947 < T < 0.79` | 上界来自一条在 7.4 里已被降级为 `dev_dbg` 的消息；上界不存在 | 窗口从「0.39–0.79」变为「0.39 之后，开放」；候选范围变大而非变小 |
| 屏上 `attach …` 三行是 0.39s 附近的证据 | `DRM_EXYNOS=m`，这三行只能在模块加载后（p412: 3.031s）出现 | 这三行不能用来定位窗口；但它们是 `pm_runtime_active()` 状态的好探针 |
| 7.4 没打 simpledrm 行 ⇒ 死在 simpledrm 之前 | 该打印的补丁在 `tiny/`→`sysfb/` 迁移中丢失，且本就是 level 6 不上屏 | 不能再用它当进度标记；同时暴露一个**独立的移植缺陷**（显示回退路径少了一次格式转换补丁） |
