# A2 — 电源域 / 时钟 / IOMMU 源码审计（只读）

审计对象：`linux-7.4-rc5-g9209`（移植版）
基线：`linux-7.4-rc5-vanilla`（干净上游 v7.4-rc5）、`/home/duanjb666/linux7420/linux-6.6`（p412，真机连续 15 天 uptime）、`linux-7.4-rc5-migration/vendor-*`（LineageOS 20 派生厂商源码）
生成日期：2026-12-04

> 全文只读，未修改任何源码。所有 `文件:行号` 均指 `linux-7.4-rc5-g9209`，另有标注者除外。

---

## 结论摘要

| 编号 | 判定 | 一句话 |
|---|---|---|
| C1 | **[致命]** | `exynos7420_disp_pre[2]` 无条件写 CMU_VPP（`0x13ed0800`）；厂商只在 pd-vpp 已上电时才写。VPP 断电时这一写就是 AXI 挂死。`exynos-pm-domains.c:176` |
| C2 | **[致命]** | `exynos7420_disp_pre[3..8]` 的 6 个 PMU 偏移 `0x1450/0x1490/0x14d0/0x1510/0x1550/0x1590` 间距 **0x40**；厂商 6 个 SYS_PWR 字段（CLKRUN/CLKSTOP/DISABLE_PLL/RESET_LOGIC/MEMORY/RESET_CMU）是同一域内 **+0x04** 连续。这 6 个偏移打到的几乎肯定不是 DISP 的 6 个字段，而是 6 个不同域。`exynos-pm-domains.c:177-182` |
| C3 | **[致命]** | `exynos_pd_power_off()` 对 7420 DISP 只有 `writel(0)`；厂商 `off_pre` 的三步（存 SFR、**先开 local clks 防 LPI stuck**、开 async-bridge、置 sys_pwr）全缺。"LPI stuck" 就是 AXI 挂住。`exynos-pm-domains.c:107-146` vs `vendor-pm_domains-exynos7420.c:285-332` |
| C4 | **[致命]** | 移植版把厂商 `local_clks_disp`（`ENABLE_ACLK_DISP[31:28]`）放进了 **post（上电后）**，厂商是放在 **off_pre（断电前）**；同时厂商 `on_post` 的 **`exynos_restore_sfr(save_list_disp)`（26 个 DISP SFR，含 `MUX_SEL_DISP0..5`）完全没实现**。断电再上电后 CMU_DISP 的 MUX 选择器和 DECON/DSIM 配置全是复位值 → 显示链路没有时钟源 → AXI 不死不活。`exynos-pm-domains.c:185-187` |
| C5 | **[致命]** | 移植版自己的注释说"CMU_TOP0 读就挂死"，而 `exynos7420_disp_pre[0..1]` 正是 **RMW CMU_TOP0（`0x105d080c` / `0x105d0a20`）**。代码和注释直接自相矛盾。真相是注释过时：`docs/死区不存在-CMU启用-20261024.md` 已实测 `0x105D0808=0xffffffff`、`0x105D0200=0x00011111` 可读，真正不可访问的只有**每个 CMU 的 `+0x000`**。所以 TOP0 那两条**本身安全**，但注释必须改，否则下一个人会照它删代码。`exynos-pm-domains.c:174-175` + `:208-213` |
| C6 | **[可疑]** | 7.4 **新增** `genpd_provider_sync_state()`（`drivers/pmdomain/core.c:3822-3850`）：`genpd->stay_on = false; genpd_power_off(...)`。6.6 内核**没有**这个函数，所以 6.6 里"开机就 ON"的域靠 `stay_on` 永不被断电；7.4 会主动清 `stay_on` 再强制断电。`pd_g3d` 现在**只靠**探测后补的 `GENPD_FLAG_ALWAYS_ON` 活着。`exynos-pm-domains.c:315-320` |
| C7 | **[可疑]** | `always_on` 在 `pm_genpd_init()` 之后补设，绕过了 `pm_genpd_init()` 的 "always-on 必须开机已上电" 校验（`core.c:2559-2565`）。若 `on == 0`（域实际断电），会得到 `status=OFF + ALWAYS_ON` 的非法组合，之后任何一次 runtime resume 会执行**残缺的** `exynos_pd_power_on()`（G3D 没有任何 pre 序列）→ p207 那个 SError / 或静默挂死。`exynos-pm-domains.c:302-320` |
| C8 | **[可疑]** | `exynos_sysmmu_irq()` 第一条 MMIO 是 `readl(int_status)`，**没有任何上电/时钟保护**；quirk 只挡住了 probe 期的版本寄存器读。SPI 176/179 若已被 S-Boot 拉成 asserted，`devm_request_irq()`（`:845`）武装后 handler 会在 `platform_driver_register()` 返回后立刻跑 —— 正好是 0.39s 之后。`exynos-iommu.c:622-660` |
| C9 | **[无问题]** | `drivers/clk/clk.c` 只改了 1 行 `#undef`→`#define CLOCK_ALLOW_WRITE_DEBUGFS`（`:3549`），只多给 debugfs 写属性，**不动** CCF 任何行为。6.6→7.4 的 CCF 差异（`clk_pm_runtime_get_all`）对 gate 关闭语义**完全等价**。 |
| C10 | **[无问题]** | `clk-exynos7.c` 与能跑的 p412（6.6）**逐字节等同**（`diff -bw` 零差异）。所有 `CLK_IS_CRITICAL` / 门控 / G3D PLL 拓扑都是 6.6 就有的，7.4 没改坏任何一项。 |
| C11 | **[无问题]** | `pinctrl-exynos.c` 只做了一件事：把 `irq_set_chained_handler_and_data()` 移到填完 `muxed_data->banks[]` **之后**（原来在之前，存在 `nr_banks==0` 的空窗），另加 `pr_err`/`pr_debug`。严格更安全，不可能造成静默死。 |

**一句话总因**：`pd_disp` 在板级 DTS 里是 `status = "disabled"`（`exynos7420-zeroflte.dts:695-697`），所以上面 C1–C5 这五条 DISP 致命项**当前全部处于休眠状态**；一旦有人按 `显示bring-up-20261019.md:433` 的建议把 `pd_disp` 打开或给 DECON 挂上 `power-domains`，第一次 `power_on` 就会死在 `exynos7420_disp_pre[2]`（CMU_VPP）或第一条 PMU 写错寄存器上。

---

## 逐条回答

### 1. 电源域寄存器表逐项核对

#### 1.1 四个基址

| 枚举 | 移植版值 | 厂商定义 | 判定 |
|---|---|---|---|
| `PD_BLK_TOP0` | `0x105d0000` | `EXYNOS_CLKREG_TOP0` → `/* PA : 0x105D0000 */`（`vendor-regs-clock-exynos7420.h:19`） | **正确，是 CMU_TOP0，不是 PMU_TOP0** |
| `PD_BLK_DISP` | `0x13ad0000` | `EXYNOS_CLKREG_DISP` → `/* PA : 0x13AD0000 */`（`:44`） | 正确（CMU_DISP） |
| `PD_BLK_VPP` | `0x13ed0000` | `EXYNOS_CLKREG_VPP` → `/* PA : 0x13ED0000 */`（`:38`） | 正确（CMU_VPP） |
| `PD_BLK_PMU` | `0x105c0000` | 板级 syscon `system-controller@105c0000`（`exynos7.dtsi:810-813`，`reg = <0x105c0000 0x5000>`） | 正确（PMU） |

```c
// linux-7.4-rc5-g9209/drivers/pmdomain/samsung/exynos-pm-domains.c:78-83
static const resource_size_t exynos7420_pd_blk_addr[PD_NUM_BLKS] = {
	[PD_BLK_TOP0] = 0x105d0000,
	[PD_BLK_DISP] = 0x13ad0000,
	[PD_BLK_VPP] = 0x13ed0000,
	[PD_BLK_PMU] = 0x105c0000,
};
```

**结论：4 个基址全部正确，没有一个是错的。** `0x105d0000` = CMU_TOP0（Exynos7420 的 PMU 在 `0x105c0000`，两者相邻但不同）。

#### 1.2 `0x080c` / `0x0a20` 是什么寄存器

| 移植版 off | 对应厂商宏 | 厂商行号 | 语义 | 移植版位 | 判定 |
|---|---|---|---|---|---|
| `TOP0 + 0x080C` | `EXYNOS7420_ENABLE_ACLK_TOP03` | `vendor-regs-clock-exynos7420.h:207` | ACLK_TOP03 门控（top→TOP0 的 ACLK 分支配） | `BIT(28)` | **一致** |
| `TOP0 + 0x0A20` | `EXYNOS7420_ENABLE_SCLK_TOP0_DISP` | `:213` | TOP0 → DISP 的 5 路 SCLK 门控 | `BIT(28)\|BIT(24)\|BIT(20)\|BIT(16)\|BIT(12)` | **一致** |
| `VPP + 0x0800` | `EXYNOS7420_ENABLE_ACLK_VPP` | `:455` | CMU_VPP 的 ACLK 门控 | `0xf` = BIT(3..0) | 位对，**条件错**（见 1.4） |
| `DISP + 0x0800` | `EXYNOS7420_ENABLE_ACLK_DISP` | `:523` | CMU_DISP 的 ACLK 门控 | `BIT(31)\|BIT(30)\|BIT(29)\|BIT(28)` | 位对，**位置错**（见 1.5） |

厂商 `top_clks_disp[]` 原文：

```c
// vendor-pm_domains-exynos7420-cal.h:354-361
static struct exynos_pd_clk top_clks_disp[] = {
	{ .reg = EXYNOS7420_ENABLE_ACLK_TOP03,		.bit_offset = 28, },
	{ .reg = EXYNOS7420_ENABLE_SCLK_TOP0_DISP,	.bit_offset = 28, },
	{ .reg = EXYNOS7420_ENABLE_SCLK_TOP0_DISP,	.bit_offset = 24, },
	{ .reg = EXYNOS7420_ENABLE_SCLK_TOP0_DISP,	.bit_offset = 20, },
	{ .reg = EXYNOS7420_ENABLE_SCLK_TOP0_DISP,	.bit_offset = 16, },
	{ .reg = EXYNOS7420_ENABLE_SCLK_TOP0_DISP,	.bit_offset = 12, },
};
```

#### 1.3 位有没有写反？

没有。`exynos_pd_apply_seq()` 的 set/clr 语义是对的：

```c
// exynos-pm-domains.c:91-104
	for (i = 0; i < n; i++, seq++) {
		void __iomem *base = pd->blk[seq->blk];
		u32 set = power_on ? seq->set : seq->clr;
		u32 clr = power_on ? seq->clr : seq->set;
		...
		v = readl_relaxed(base + seq->off);
		v |= set;
		v &= ~clr;
		writel_relaxed(v, base + seq->off);
	}
```

- TOP/VPP 条目 `set=BIT(...), clr=0` → 上电时置位 ✔（厂商 `reg |= (1 << bit)`，`vendor-pm_domains-exynos7420.c:96-98`）
- PMU 条目 `set=0, clr=BIT(...)` → 上电时清零 ✔（厂商 `reg &= ~(1 << bit)`，`:133-135`）
- 断电方向（`power_on=false`）set/clr 互换，语义也对；**但断电路径根本不跑 pre/post**（见 C3）。

#### 1.4 【致命】`exynos7420_disp_pre[2]` 无条件写 CMU_VPP

厂商这一条是**有条件的**：

```c
// vendor-pm_domains-exynos7420.c:102-123  exynos5_pd_enable_asyncbridge_clks()
	for (; nr_regs > 0; nr_regs--, ptr++) {
		exypd = exynos_pd_lookup_name(ptr->domain_name);   /* "pd-vpp" */
		if (!exypd)
			continue;
		mutex_lock(&exypd->access_lock);
		if ((__raw_readl(exypd->base+0x4) & LOCAL_PWR_CFG) == LOCAL_PWR_CFG) {
			reg = __raw_readl(ptr->reg);
			reg |= (1 << ptr->bit_offset);
			__raw_writel(reg, ptr->reg);
		}
		mutex_unlock(&exypd->access_lock);
	}
```

厂商的 async-bridge 列表明确挂在 `pd-vpp` 上：

```c
// vendor-pm_domains-exynos7420-cal.h:370-375
static struct exynos_pd_clk asyncbridge_clks_disp[] = {
	{ .reg = EXYNOS7420_ENABLE_ACLK_VPP, .bit_offset = 3, .domain_name = "pd-vpp", },
	{ .reg = EXYNOS7420_ENABLE_ACLK_VPP, .bit_offset = 2, .domain_name = "pd-vpp", },
	{ .reg = EXYNOS7420_ENABLE_ACLK_VPP, .bit_offset = 1, .domain_name = "pd-vpp", },
	{ .reg = EXYNOS7420_ENABLE_ACLK_VPP, .bit_offset = 0, .domain_name = "pd-vpp", },
};
```

移植版：

```c
// exynos-pm-domains.c:176
	{ PD_BLK_VPP, 0x0800, 0xf, 0 },
```

**问题**：`exynos_pd_apply_seq()`（`:91-104`）对每一条都先 `readl_relaxed()` 再 `writel_relaxed()`，**没有做任何 pd-vpp 上电检查**。CMU_VPP 在 pd-vpp 断电时是不可访问的 IP 寄存器块 —— 按本 SoC 的已知特性，这一读就挂住 AXI。厂商加那个 `if` 不是优化，是**安全前置条件**。

**修法**：要么把这条改成纯写固定值（`writel_relaxed(0xf, base+0x800)`，不做 RMW）并加上"pd-vpp 已上电"的前置；要么直接删掉，让 VPP 域自己上电时处理。

#### 1.5 【致命】PMU 的 6 个偏移 `0x1450/0x1490/0x14d0/0x1510/0x1550/0x1590` 间距是 0x40

厂商 DISP 域有 **11 条 `sys_pwr_regs`，但只落在 6 个不同寄存器上**：

```c
// vendor-pm_domains-exynos7420-cal.h:377-389
static struct exynos_pd_reg sys_pwr_regs_disp[] = {
	{ .reg = EXYNOS_PMU_CLKRUN_CMU_DISP_SYS_PWR_REG,	.bit_offset = 0, },
	{ .reg = EXYNOS_PMU_CLKSTOP_CMU_DISP_SYS_PWR_REG,	.bit_offset = 0, },
	{ .reg = EXYNOS_PMU_DISABLE_PLL_CMU_DISP_SYS_PWR_REG,	.bit_offset = 0, },
	{ .reg = EXYNOS_PMU_RESET_LOGIC_DISP_SYS_PWR_REG,	.bit_offset = 0, },
	{ .reg = EXYNOS_PMU_MEMORY_DISP_SYS_PWR_REG,		.bit_offset = 9, },
	{ .reg = EXYNOS_PMU_MEMORY_DISP_SYS_PWR_REG,		.bit_offset = 8, },
	{ .reg = EXYNOS_PMU_MEMORY_DISP_SYS_PWR_REG,		.bit_offset = 5, },
	{ .reg = EXYNOS_PMU_MEMORY_DISP_SYS_PWR_REG,		.bit_offset = 4, },
	{ .reg = EXYNOS_PMU_MEMORY_DISP_SYS_PWR_REG,		.bit_offset = 1, },
	{ .reg = EXYNOS_PMU_MEMORY_DISP_SYS_PWR_REG,		.bit_offset = 0, },
	{ .reg = EXYNOS_PMU_RESET_CMU_DISP_SYS_PWR_REG	,	.bit_offset = 0, },
};
```

即 6 个寄存器：`CLKRUN / CLKSTOP / DISABLE_PLL / RESET_LOGIC / MEMORY / RESET_CMU`。Exynos5 系（5420/5433/7420）的 PMU 布局把它们放在**同一个域的 0x20 字节块里，偏移 `+0x00/+0x04/+0x08/+0x0C/+0x10/+0x14`**（这也是 `local_pwr_cfg/status/option` 用 `base+0 / +4 / +8` 的原因）。

移植版却是 **0x40 步长**：

```c
// exynos-pm-domains.c:177-182
	{ PD_BLK_PMU, 0x1450, 0, BIT(0) },
	{ PD_BLK_PMU, 0x1490, 0, BIT(0) },
	{ PD_BLK_PMU, 0x14d0, 0, BIT(0) },
	{ PD_BLK_PMU, 0x1510, 0, BIT(0) },
	{ PD_BLK_PMU, 0x1550, 0, BIT(9) | BIT(8) | BIT(5) | BIT(4) | BIT(1) | BIT(0) },
	{ PD_BLK_PMU, 0x1590, 0, BIT(0) },
```

0x40 = 2 × 0x20。也就是说这 6 个偏移**隔一个域取一个**，各自极可能是**别的域的 CLKRUN**（或别的域块的首寄存器），而不是 DISP 的 6 个字段。

这是本次审计**最需要立刻用真值确认**的一条。本地没有厂商 PMU 寄存器头（全盘 `grep MEMORY_DISP_SYS_PWR_REG` 零命中），所以给出的是**结构性推断（置信度 medium-high）**，验证方法见第 9 节候选 #3 的实验 E3。

**若成立**，后果：DISP 真正需要的 `CLKSTOP/DISABLE_PLL/RESET_LOGIC/MEMORY/RESET_CMU` 一条都没被清 → 上电后 CMU_DISP 的 PLL 被强制 disable、logic 仍在 reset、记忆体保持断电 → DISP 域看起来"上电成功"（`LOCAL_PWR_CFG` 能置位），但**域内寄存器和它的 AXI 端口完全没有响应** → 第一次访问就是静默挂死。这恰好是"看起来上电成功、然后死"的形态。

#### 1.6 "访问 CMU_TOP0 会挂死 AXI"与代码里实际写 TOP0 是否矛盾

**矛盾，而且是硬矛盾。** 两处注释与两处代码直接对撞：

```c
// exynos-pm-domains.c:208-213（G3D 注释）
 * CMU_TOP0/TOPC1 registers hang the AXI bus when accessed on this board
 * (see board DTS), so the full sequence cannot be implemented safely yet.
```
```c
// exynos-pm-domains.c:174-175（DISP pre 第 1、2 条，就在同一文件上方 30 行）
	{ PD_BLK_TOP0, 0x080c, BIT(28), 0 },
	{ PD_BLK_TOP0, 0x0a20, BIT(28) | BIT(24) | BIT(20) | BIT(16) | BIT(12), 0 },
```

板级 DTS 也复述了这个说法：

```
// exynos7420-zeroflte.dts:746-749
 * 注意：仅打开 CMU_DISP 还不够 —— 它的上游时钟来自 CMU_TOP0
 * (0x105D0000)，而本板 TOP0 读就挂死（p69 实测）。zenlte 可以直接用
 * TOP0 的 aclk_disp_400，本板只能用 fixed-clock 顶替
```

**谁是对的？代码是对的，注释是过时的。** 证据在项目自己的复盘文档里：

```
// docs/死区不存在-CMU启用-20261024.md
**"AXI 死区"是误判。** ... 真正不可访问的只有**每个 CMU 的 `+0x000` 偏移**（secure/未实现）。
...
| `0x105D0004` | `0x0000012C` | TOP0 `ISP_LOCK` = 300 |
| `0x105D0200` | `0x00011111` | TOP0 `MUX_SEL_TOP00` |
| `0x105D0634` | `0x00900900` | **`DIV_TOP0_PERIC1`**，与 S-Boot 写值一字不差 |
| `0x105D0808` | `0xFFFFFFFF` | TOP0 ACLK 门控全开 |
```
> 那段是 6.6 上 p360 的实测（内核 #304），并已把 `clock-controller@105d0000` 改回 `status = "okay"`。

所以：
- `readl(0x105d080c)` / `readl(0x105d0a20)` **是安全的**，`exynos7420_disp_pre[0..1]` 不是挂死点。
- 真正不可访问的只有 `CMU + 0x000`（TOP0 的 `0x105d0000` 本身）。**移植版的 `exynos_pd_apply_seq()` 从不碰 `+0x000`**（最小 off 是 `0x0800`），所以这一点也躲开了。
- 但 `devm_ioremap(dev, 0x105d0000, 0x1000)`（`:285-287`）本身不做总线访问，`ioremap` 不会挂 —— 只有真正 load/store 才会。写法上安全，但**这是个只差一行就会踩雷的布局**。

**必须改的是注释**（`exynos-pm-domains.c:208-213`、`exynos7.dtsi:820-828`、`exynos7420-zeroflte.dts:746-749`），否则"C1–C5 休眠"这个事实会被下一个人当成"C1–C5 有风险所以要避开"，从而永远修不好 DISP。

---

### 2. G3D 域

#### 2(a) `always_on` 在 `pm_genpd_init()` 之后补设，7.4 允许吗？

**技术上"能生效"，但这是绕过校验的写法，属于制度性隐患。**

`GENPD_FLAG_ALWAYS_ON` 在 7.4 是纯数据位，每个决策点现读：

```c
// drivers/pmdomain/core.c:185
#define genpd_is_always_on(genpd)	(genpd->flags & GENPD_FLAG_ALWAYS_ON)
```
```c
// drivers/pmdomain/core.c:1013-1019  genpd_power_off()
	if (!genpd_status_on_unlocked(genpd) || genpd->prepared_count > 0 ||
	    genpd_is_always_on(genpd) || genpd_is_rpm_always_on(genpd) ||
	    genpd->stay_on || atomic_read(&genpd->sd_count) > 0)
		return;
```

所以 `pd->pd.flags |= GENPD_FLAG_ALWAYS_ON`（`exynos-pm-domains.c:319`）之后，`genpd_power_off()` 确实会早退。

**但被跳过的校验是真实存在的：**

```c
// drivers/pmdomain/core.c:2559-2565  pm_genpd_init()
	/* Always-on domains must be powered on at initialization. */
	if ((genpd_is_always_on(genpd) || genpd_is_rpm_always_on(genpd)) &&
			!genpd_status_on_unlocked(genpd)) {
		pr_err("always-on PM domain %s is not on\n", genpd->name);
		return -EINVAL;
	}
```

移植版把 flag 放到 `pm_genpd_init()` 之后（`:304` 之后 `:315-320`），正是为了躲开这个 `-EINVAL`。代价是：**`status = OFF` 且 `ALWAYS_ON` 的非法组合成为可能**，而这个组合的后果见 2(c)。

7.4 新加的 `genpd_provider_sync_state()` 又给这个写法加了一层依赖：它会把 `stay_on` 清掉再强断（见 C6），也就是说 G3D 现在**只剩 `ALWAYS_ON` 一根救命绳**。

#### 2(b) probe 时读 G3D 状态寄存器安全吗？

```c
// exynos-pm-domains.c:302
	on = readl_relaxed(pd->base + 0x4) & pd->local_pwr_cfg;
```

`pd->base = of_iomap(np, 0)`，DTS 是 `reg = <0x105c4100 0x20>`（`exynos7.dtsi:831`）→ 实际读 **`0x105c4104`，落在 PMU 块里**（PMU `0x105c0000..0x105c5000`，且是 always-on 的 syscon）。

**这一读本身安全**，因为它读的是 PMU 里的状态位，不是 G3D 内部的 SFR。三点提醒：
1. 主线上原来的值 `0x105c4060` 也落在 PMU 里，所以即使地址写错也不会挂 —— 这一读天然是安全的，不构成风险点。
2. 真正的风险是**读出来的值被误用**：`on == 0` 时进入 2(c) 的非法组合。部署前建议把 `on` 打出来（`pr_warn`，loglevel=4 可见）。
3. `readl_relaxed()` 后没有 `readl()` 屏障，也没必要 —— 这里只是取值。

#### 2(c) 如果 genpd 对 G3D 调用了 `power_off`，会发生什么？

**只要 `ALWAYS_ON` 在位，`genpd_power_off()` 一定早退（`core.c:1017`），不会发生。** 三条可能的绕过路径及后果：

| 路径 | 7.4 是否可绕过 ALWAYS_ON | 后果 |
|---|---|---|
| `genpd_power_off_unused()`（`core.c:1481-1501`，`late_initcall_sync`）→ `genpd_queue_power_off_work` → `genpd_power_off_work_fn` → `genpd_power_off` | 不能（走同一函数） | 安全 |
| `genpd_provider_sync_state()`（`core.c:3822-3850`，SIMPLE 分支） | 不能（也走 `genpd_power_off`） | 安全，但它是**唯一**清 `stay_on` 的地方，flag 一旦丢就是必死 |
| 系统 suspend 的 `genpd_sync_power_off()` | 需单独确认 | 待验（本轮未展开） |

如果 `ALWAYS_ON` 因为任何原因没设上（compatible 匹配跑了 fallback `samsung,exynos5433-pd`、或有人删了那 7 行），`power_off` 会执行：

```c
// exynos-pm-domains.c:117 + 126
	pwr = power_on ? pd->local_pwr_cfg : 0;
	writel_relaxed(pwr, base);          /* 0x105c4100 <= 0 */
```
G3D 域直接掉电。此后 panfrost 任何一次 `0x14AC0000` 访问：
- 若 VDD_G3D 还在、只是域内时钟被门控 → **AXI 挂住，静默死**（本 SoC 的已知特性）；
- 若电源也掉了 → `Asynchronous SError` + panic（这就是 p207 观测到的形态，见 `exynos7420-zeroflte.dts:1328-1336`）。

**更糟的一条**：如果域上电时 `on == 0`（`status=OFF`），之后 panfrost 的 `pm_runtime_get_sync` 会走 `genpd_power_on → _genpd_power_on → exynos_pd_power_on()`，而 `exynos7420_g3d_cfg` **没有任何 pre/post 序列**：

```c
// exynos-pm-domains.c:215-220
static const struct exynos_pm_domain_config exynos7420_g3d_cfg = {
	.local_pwr_cfg		= 0xf,
	/* vendor DT: pd-g3d has "pd-option = <0x1101>" (ctc_stock.dts:5806) */
	.local_pwr_option	= 0x1101,
	.always_on		= true,
};
```
→ `n_pre == 0` ⇒ `:281` 的 `if (pd->n_pre || pd->n_post)` 为假 ⇒ `pd->blk[]` **全部是 NULL** ⇒ `exynos_pd_apply_seq()` 全部 `continue`。也就是说上电动作退化成"写 `0x1101` 到 `base+0x8`、写 `0xf` 到 `base`"，**缺**：
- `ENABLE_SCLK_TOPC1` bit 9 = `0x10570a04`（top-to-local 时钟，`vendor-pm_domains-exynos7420-cal.h:20-22`）
- 7 个 `CMU_G3D` SYS_PWR 清零（`:28-36`）
- `save_list_g3d[]` 的 SFR 恢复（`DIV_G3D / G3D_* / MUX_SEL_G3D / ENABLE_*_G3D`，`:38-48`）

域"上电"了但没有任何时钟源、PLL 被 disable、logic 在 reset 状态 → GPU 访问就是 `SError` 或静默挂死。**这就是 p207 崩溃链的完整机制**，而 `always_on` 只是把这条路径的概率压到 0，没有修它。

---

### 3. DISP 域

#### 3.1 厂商 DISP 上电的完整顺序

`vendor-pm_domains-exynos7420.c` 里 `pd-disp` 注册了 `init / on_pre / on_post / off_pre / off_post` 全套（`:411-419`）。展开：

**A. `init`（开机一次性，`exynos_pd_power_init`，`:148-196`）**
1. `exynos5_pd_enable_ccf_clks(top_clks_disp)` → **用 CCF `clk_prepare_enable()` 拿住 6 个 top 时钟的引用**。注释写明动机："Enabling Top-to-Local clocks first (due to power-off unused)"（`:155`）—— 就是为了不让 `clk_disable_unused` 把域的前置时钟关掉。

**B. `on_pre`（每次上电，`:198-228`）**
2. 再 `clk_prepare_enable(top_clks_disp)`（引用计数 +1，幂等）
3. `exynos5_pd_enable_asyncbridge_clks(asyncbridge_clks_disp)` → **`ENABLE_ACLK_VPP[3:0]`，仅当 pd-vpp 已上电**
4. `exynos5_pd_set_sys_pwr_regs(sys_pwr_regs_disp)` → **清零** DISP 的 `CLKRUN[0] / CLKSTOP[0] / DISABLE_PLL[0] / RESET_LOGIC[0] / MEMORY[9,8,5,4,1,0] / RESET_CMU[0]`

**C. 通用上电（`:117-137`）**
5. `writel(local_pwr_option, base+0x8)`（DT `pd-option`）
6. `writel(LOCAL_PWR_CFG, base)` + 轮询 `base+0x4`

**D. `on_post`（`:230-283`）**
7. **`exynos_restore_sfr(save_list_disp, ...)`** —— 恢复 **26 个 DISP SFR**：`DIV_DISP / DISP_LOCK / DISP_CON / DISP_CON1 / DISP_CON2 / DPHY_LOCK / DPHY_CON / DPHY_CON1 / MUX_SEL_DISP0..5 / ENABLE_ACLK_DISP / ENABLE_ACLK_DISP_RO_SMMU / ENABLE_ACLK_DISP_RW_SMMU / ENABLE_ACLK_DISP_RO_SFW / ENABLE_ACLK_DISP_RW_SFW / ENABLE_PCLK_DISP / ENABLE_PCLK_DISP_RO_SMMU / ENABLE_PCLK_DISP_RW_SMMU / ENABLE_PCLK_DISP_RO_SFW / ENABLE_PCLK_DISP_RW_SFW / ENABLE_SCLK_DISP1 / ENABLE_SCLK_DISP2 / ENABLE_SCLK_DISP4`（`-cal.h:391-419`）
8. `exynos_smc(MC_FC_SET_CFW_PROT, ..., CFW_DISP_RW, 0)` —— TZPC 重新开放（`:246-252`）
9. `exynos7_disp_notify_power_status()` 通知 bus DVFS（`:271`）

**E. `off_pre`（每次断电，`:285-332`）**
10. `exynos_save_sfr(save_list_disp)`
11. **`exynos5_pd_enable_clks(local_clks_disp)` = `ENABLE_ACLK_DISP[31:28]` 置 1**，注释："Enable local clocks to prevent LPI stuck"（`:311-312`）
12. `exynos5_pd_enable_asyncbridge_clks(...)`
13. `exynos5_pd_set_sys_pwr_regs(...)`
→ 然后才是 `writel(0, base)`

#### 3.2 缺哪一步会导致"上电后寄存器不可访问"

按危险程度排序，**移植版缺了 3 步**：

| # | 缺失步骤 | 厂商位置 | 移植版 | 后果 |
|---|---|---|---|---|
| **① 最致命** | `exynos_restore_sfr(save_list_disp)`（26 个 SFR） | `vendor-...-exynos7420.c:239` | **完全没有** | 断电再上电后 `MUX_SEL_DISP0..5` 回到复位值 0 → CMU_DISP 内部没有任何时钟源；`DISP_LOCK/CON/CON1/CON2`、`DPHY_*`、`ENABLE_SCLK_DISP1/2/4`、`ENABLE_*_DISP_*_SMMU/SFW` 全 0。此时 DISP 内的 DECON / SYSMMU / DSIM 的寄存器访问**不会返回** → AXI 挂住。 |
| **②** | `off_pre` 里的 `ENABLE_ACLK_DISP[31:28]` 置位（防 LPI stuck） | `:312` | 被放到了 **`post`（上电后）**，`:186` | 断电时这些 local clk 是关的，LPI 被"卡住"（厂商注释原话）。移植版把该动作的时序整体错位了一个相位。 |
| **③** | TZPC SMC（`CFW_DISP_RW`） | `:247` | 没有（`exynos7420-zeroflte.dts:522-523` 也承认 "缺 TZPC SMC，实际用会挂"） | 上电后防火墙仍拦着 DISP 的读写端口 → 访问被拒，可能表现为 SEA 或挂死。 |

移植版实际写的 post 只有一条：

```c
// exynos-pm-domains.c:185-187
static const struct exynos_pd_seq exynos7420_disp_post[] = {
	{ PD_BLK_DISP, 0x0800, BIT(31) | BIT(30) | BIT(29) | BIT(28), 0 },
};
```

这一条的内容 = 厂商 `local_clks_disp`（`-cal.h:363-368`，`ENABLE_ACLK_DISP` bit31/30/29/28），**位完全正确**，但它是厂商 `off_pre` 的第 11 步，被放成了 `on_post`。

#### 3.3 PMU `0x1450/0x1490/0x14d0/0x1510/0x1550/0x1590` 到底属不属于 DISP？

**结构性判断：不属于（至少不是 DISP 的 6 个 SYS_PWR 字段）。** 依据见 1.5：这 6 个偏移是 0x40 步长，而同一域的 6 个字段必须是 +0x04 步长。

附带一条独立线索：`0x105c0000 + 0x1550` 的 `BIT(9)|BIT(8)|BIT(5)|BIT(4)|BIT(1)|BIT(0)` 这个位型，**和 `sys_pwr_regs_vpp[]` 的 MEMORY 位型完全相同**（`-cal.h:334-339`：9/8/5/4/1/0），也和 `sys_pwr_regs_disp[]` 的 MEMORY 位型（`:382-387`）相同 —— 说明 Exynos7420 各域的 MEMORY 掩码是同一套（9/8/5/4/1/0）。所以移植版是把"域 X 的 MEMORY 掩码"套在了一个 0x40 步长的序列上，位型对、**地址档位对不上**。

**判定：[致命]，但需一个真值实验定案（E3）。**

---

### 4. 谁会在 0.39s 之后真正给 DISP 上电？

**答案：没有人。Linux 侧在整个启动过程中从不给 DISP 上电，也从不给它断电 —— DISP 完全依赖 S-Boot 留下的状态。** 逐条追完：

| 路径 | 结论 | 证据 |
|---|---|---|
| `pd_disp` 的 genpd provider | **不注册** | 板级 DTS 覆盖成 `status = "disabled"`：`exynos7420-zeroflte.dts:695-697`（`&{/soc@0/power-domain@105c4080} { status = "disabled"; };`）。`exynos7.dtsi:836-842` 里是 `okay`，但板级覆盖生效（后包含者胜）。⇒ `exynos_pd_probe()` 根本不跑，`exynos7420_disp_pre/post` 是**死代码**。 |
| DECON probe → `pm_runtime_get_sync` → genpd `power_on` | **不成立（三重不成立）** | ①`decon` 节点**没有** `power-domains` 属性（`exynos7.dtsi:980-994` 只有 `iommus`，板级 `:525-527` 只改 status/reg/te-gpios）；板级注释明确"刻意不接 pd_disp"（`:522-523`）。②`CONFIG_DRM_EXYNOS=m`（`configs/g9209-7.4-rc5.config`）⇒ DECON 是模块，**device_initcall 阶段根本不 probe**（`System.map` 的 initcall 表里没有 `exynos_drm`）。③ 即使 probe，也只走 `genpd_dev_pm_attach`，没有 `power-domains` 就永不 attach。 |
| `13a00000.sysmmu` / `13a10000.sysmmu` probe → 寄存器访问 | **不加电、也不访问** | 两个节点**都没有** `power-domains`（`exynos7.dtsi:955-978`）。quirk 生效（compatible `samsung,exynos7420-sysmmu` 在 `exynos-iommu.c:1011-1013` 有 `.data`）⇒ probe 里**不读** `REG_MMU_VERSION`（`:876-887`）。`devm_ioremap_resource()` 只建映射，不发总线事务。⇒ **probe 全程零 MMIO**（这是该 quirk 唯一真正的成果）。 |
| `13ad0000` / `13ed0000` 的 sysmmu | **不存在** | DTS 里只有上面两个 sysmmu 节点。`0x13ad0000` 是 **CMU_DISP**（`exynos7.dtsi:928-932`，`samsung,exynos7-clock-disp`），`0x13ed0000` 是 CMU_VPP，都不是 SYSMMU。 |
| `pd_ignore_unused` 在 7.4 是否仍生效 | **仍生效，但本板用不上** | `drivers/pmdomain/core.c:1470-1476`（`__setup("pd_ignore_unused", ...)`）+ `:1481-1501`（`late_initcall_sync(genpd_power_off_unused)`）。`pd_ignore_unused` 只影响"已注册的 genpd"，而 `pd_disp` 压根没注册 ⇒ 与本问题无关。 |
| `genpd_power_off_unused` 会不会断电 DISP | **不会** | 同上：`pd_disp` 不在 `gpd_list` 里。 |
| DECON 的 `exynos_iommu_master_ready()` | **不调用** | 调用点在 `exynos7_drm_decon.c:1051`，DECON 是模块、开机不 probe。 |

**顺带一个副作用**：因为 `pd_disp` 被 disable，`exynos_pd_probe()` 也不会执行 `:281-291` 的 `devm_ioremap` —— 也就是说 `0x105d0000 / 0x13ad0000 / 0x13ed0000 / 0x105c0000` 这四块**开机根本没人映射**。C1/C2 的写操作确实不会发生。

**结论**：DISP 域不是本次静默挂死的直接原因。但它是**最大的未爆弹**：`docs/显示bring-up-20261019.md:433` 那条"要么改 7420 DISP 序列、要么干脆不挂 power-domains（靠 pd_ignore_unused）"的建议，前半句现在是**照抄不了**的（C1–C5 五处错），后半句恰好是当前状态。

---

### 5. `drivers/clk/clk.c` 的移植改动

#### 5.1 diff 全文

```diff
--- a/drivers/clk/clk.c
+++ b/drivers/clk/clk.c
@@ -3531,7 +3531,22 @@
 DEFINE_SHOW_ATTRIBUTE(clk_dump);
 
-#undef CLOCK_ALLOW_WRITE_DEBUGFS
+/*
+ * DSH 2026-10-23: 打开时钟 debugfs 写入能力（clk_rate / clk_parent /
+ * clk_prepare_enable 变为可写）。
+ *
+ * 上游这里是 #undef，注释写着 "This can be dangerous, therefore don't
+ * provide any real compile time configuration option for this feature.
+ * People who want to use this will need to modify the source code directly."
+ * 我们正是按它说的做法，在本树里直接改源码打开。
+ *
+ * 用途：Exynos7420 GPU 的 aclk_g3d 频率只能通过 CMU_G3D 的 PLL 改，
+ * 打开后可以用
+ *   echo 160000000 > /sys/kernel/debug/clk/aclk_g3d/clk_rate
+ * 做受控的频率实验，不需要额外的内核态调频驱动。
+ * 不写它就完全等同于上游行为。
+ */
+#define CLOCK_ALLOW_WRITE_DEBUGFS
 #ifdef CLOCK_ALLOW_WRITE_DEBUGFS
```

（`clk.c` 只有这一处 hunk；`diff` 总行数 1 增 14 注释、1 删，见 `diff -u` 输出。）

#### 5.2 每一处的解释

| 改动 | 影响面 | 是否触碰 CCF 通用行为 |
|---|---|---|
| `#undef` → `#define CLOCK_ALLOW_WRITE_DEBUGFS`（`clk.c:3549`） | 让 `clk_rate` / `clk_parent` / `clk_prepare_enable` / `clk_flags` 等 debugfs 文件变成 **可写**，并编译进 `CLOCK_ALLOW_WRITE_DEBUGFS` 那一整段 debugfs 处理代码 | **不触碰** |

具体不受影响的点，逐项核对：
- **引用计数**：`clk_core_prepare/enable`、`clk_core_disable_unprepare` 一行未动。
- **`clk_disable_unused`**（`:1541-1629`）：一行未动。
- **`clk_core_set_rate` / `clk_set_rate`**：一行未动。
- **prepare/enable 语义**：一行未动。
- 被新编译进来的 `clk_rate_write()` 等只有用户往 debugfs 写东西时才执行；开机路径没有任何调用者。

**判定：[无问题]。** 这个改动对启动行为零影响。副作用是它给了运维一个"一条 `echo` 就能把关键时钟关掉"的能力（例如 `echo 0 > /sys/kernel/debug/clk/aclk_g3d/clk_prepare_enable`），**只在本机人工实验时构成风险**，与本次静默死无关。

#### 5.3 7.4 与 6.6 的 CCF 差异，是否让这个改动从"无害"变"关键时钟被提前关掉"？

**不会。** 两条实证：

**(a) `clk_disable_unused` 的 6.6 → 7.4 差异是纯重构，语义等价。**

7.4 把逐时钟的 `clk_pm_runtime_get()/put()` 换成了 `clk_disable_unused()` 入口处的 `clk_pm_runtime_get_all()`：

```c
// 7.4  clk.c:1590-1605
static int __init clk_disable_unused(void)
{
	if (clk_ignore_unused) {
		pr_warn("clk: Not disabling unused clocks\n");
		return 0;
	}
	pr_info("clk: Disabling unused clocks\n");
	ret = clk_pm_runtime_get_all();
	if (ret)
		return ret;
	clk_prepare_lock();
	...
```
```c
// 6.6  clk.c:1431-1443
static int __init clk_disable_unused(void)
{
	if (clk_ignore_unused) {
		pr_warn("clk: Not disabling unused clocks\n");
		return 0;
	}
	pr_info("clk: Disabling unused clocks\n");
	clk_prepare_lock();
	...
```

真正决定"要不要关这个 gate"的三行，两版**一字不差**：

```c
// clk.c:1555-1573（7.4，与 6.6:1392-1416 等价）
	if (core->enable_count)
		goto unlock_out;
	if (core->flags & CLK_IGNORE_UNUSED)
		goto unlock_out;
	if (clk_core_is_enabled(core)) {
		if (core->ops->disable_unused)
			core->ops->disable_unused(core->hw);
		else if (core->ops->disable)
			core->ops->disable(core->hw);
	}
```
`late_initcall_sync(clk_disable_unused)` 两版也一样（7.4 `:1629`，6.6 `:1460`）。

**(b) 挂在 `clk_disable_unused` 上的那次"关时钟"，两版完全一样。**

能不能成为"静默死"的关键，取决于**有没有哪个 gate 被关了而背后有活着的 IP**。这个门面完全由 `clk-exynos7.c` 的表格决定，而它（见第 6 条）**与 p412 逐字节相同**。所以 6.6 上会关的，7.4 上也一样关；6.6 活下来了，7.4 不会因为这一处而死。

**结论：`clk.c` 不是本次故障的原因；6.6→7.4 的 CCF 变化也没有改变这个判断。**

> 但请把下面这条记进待办（第 6 条也会提）：`clk-exynos7.c:1582-1593` 的 4 个 DISP SYSMMU gate（`aclk_smmu_disp_ro/rw`、`pclk_smmu_disp_ro/rw`）**既没有 `CLK_IGNORE_UNUSED` 也没有 `CLK_IS_CRITICAL`**，而厂商是用 `top_clks/local_clks` 的 `clk_prepare_enable()` 引用把它们钉住的。这是移植版相对厂商"漏掉的一项"，属于**潜在**风险（6.6 上同样存在，故不是本次差异）。

---

### 6. `clk-exynos7.c` 的改动逐条核对

#### 6.1 先给一个决定性事实

```
$ diff -bw linux7420/linux-6.6/drivers/clk/samsung/clk-exynos7.c \
          linux-7.4-rc5-g9209/drivers/clk/samsung/clk-exynos7.c | wc -l
0
$ diff -u ... | head
-*/
+ */
```
**移植版 7.4 的 `clk-exynos7.c` 与能跑的 p412（6.6）逐字节等价**（1978 行对 1978 行，忽略空白只有一行 license 注释的 `*/` 位置差异）。

⇒ **7.4 版本没有把任何一项改坏或漏掉。** 下面列的是"相对干净上游 v7.4-rc5"的完整新增清单（这些在 6.6 上已经验证过能跑 15 天），以及**相对厂商**仍然缺的项。

#### 6.2 相对上游 v7.4-rc5 的新增/修改（全部为 p412 已有行为）

| # | 改动 | 行号 | 判定 |
|---|---|---|---|
| 1 | `top0_clk_regs[]` 加 `MUX_SEL_TOP0_DISP(0x0220)` / `DIV_TOP0_DISP(0x0620)` / `ENABLE_ACLK_TOP03(0x080C)` / `ENABLE_SCLK_TOP0_DISP(0x0A20)` | `:273-291`（定义 `:224-232`） | 必要。这 4 个偏移都属于 CMU_TOP0 的可读区（`+0x000` 之外），`samsung_clk_save()` 读它们安全（对照 `docs/死区不存在-CMU启用-20261024.md`） |
| 2 | 新增 DISP 时钟树：`mout_aclk_disp_400`(MUX_SEL_TOP03 bit28 w3) / `mout_sclk_decon_int_eclk`(MUX_SEL_TOP0_DISP bit28 w2) / `mout_sclk_decon_vclk`(bit20 w2) 及对应 DIV | `:334-370` | 正常 |
| 3 | 新增 TOP0 gate：`top_aclk_disp_400`(ENABLE_ACLK_TOP03 bit28) / `top_sclk_decon_int_eclk`(ENABLE_SCLK_TOP0_DISP bit28) / `top_sclk_decon_vclk`(bit20) | `:413-419` | 与厂商 `top_clks_disp[]` 的 3 个位对得上 |
| 4 | **`CLK_IS_CRITICAL` 加到 `aclk_peric0_66` / `aclk_peric1_66`** | `:377-385` | **关键且正确**。注释理由成立："disabling a PERIC child clock gates the CMU register interface and the next access hangs the bus"。这是防静默死的正解 |
| 5 | CCORE：`ENABLE_ACLK_CCORE0(0x0800)` 进 `ccore_clk_regs`；新增 `aclk_lh_g3d0/1`（bit22/23，`CLK_IS_CRITICAL`） | `:638`, `:649`, `:666-669` | 对应厂商 G3D async-bridge。**必须 critical**，否则 `clk_disable_unused` 会关掉 G3D 的总线桥 |
| 6 | `MUX_SEL_TOP03` / `DIV_TOP03` 早已存在；新增 `CLK_MOUT/DOV_*DISP*` id 到 `include/dt-bindings/clock/exynos7-clk.h` | 另一文件 | 正常 |
| 7 | G3D：完整的 PLL1452X + `g3d_pll_rate_table`（含 266MHz 校准）、`mout_aclk_g3d_400`(MUX_SEL_G3D bit8, `SET_RATE_PARENT\|NO_REPARENT`)、`sclk_hpm_g3d`(DIV_G3D bit8 w2)、`div_pclk_g3d`(bit4 w3)、`aclk_g3d`(ENABLE_ACLK_G3D bit0)、`pclk_sysreg_g3d`/`pclk_pmu_g3d`(ENABLE_PCLK_G3D bit0/1，`CLK_IGNORE_UNUSED`) | `:1386-1514` | 修掉了上游"编造分频器 + FRATE(700MHz) 假反馈"的错，方向正确 |
| 8 | DISP：完整 CMU_DISP 驱动（`pll_1460x`、`DISP_PLL_CON0`、`MUX_SEL_DISP3`、`DIV_DISP`、门控表 `disp_gate_clks[]` `:1569`） | `:1516-1641` | 见 6.3 的注意事项 |
| 9 | CPU DVFS：`armclk_atlas` / `armclk_apollo` 自定义 `clk_hw` + `CLK_OF_DECLARE`（`:1974`/`:1977`），`recalc_rate` 直接读 CON0/MUX_SEL0/DIV0 | `:1643-1978` | **注意**：`exynos7_cpuclk_register()` 末尾 `clk_hw_get_rate()` 会**在 `of_clk_init()` 阶段读 CMU_ATLAS(0x11800000)/CMU_APOLLO(0x11900000)**。这两个地址不在已知 SEA 名单里，6.6 上也验过，属可接受风险；但它是"开机极早期的一次 MMIO"，值得列入观察 |
| 10 | `PCLK_MCT` gate 新增（`ENABLE_PCLK_PERIS` bit5，无任何 flag） | `:908-909` | 见 6.3 |
| 11 | `PCLK_UART` / `SCLK_UART` 给了 id（原来 `GATE(0, ...)`） | `:1341`, `:1351` | 无害 |
| 12 | `MOUT_ACLK_PERIC1_66_USER` 给 mux 建了 DT lookup id | `:784-786` | 无害 |
| 13 | `dsh_diag_note(0x70a0/0x70a1, "peric1:...")` 诊断桩 | `:876-881` | 仅诊断 |

#### 6.3 相对厂商仍然缺的两项

**(a) 4 个 DISP SYSMMU gate 没有 `CLK_IGNORE_UNUSED` / `CLK_IS_CRITICAL`**

```c
// clk-exynos7.c:1582-1593
	GATE(CLK_ACLK_DISP_RO_SYSMMU, "aclk_smmu_disp_ro",
		"top_aclk_disp_400", ENABLE_ACLK_DISP_RO_SMMU, 0,
		0, 0),
	GATE(CLK_ACLK_DISP_RW_SYSMMU, "aclk_smmu_disp_rw",
		"top_aclk_disp_400", ENABLE_ACLK_DISP_RW_SYSMMU, 0,
		0, 0),
	GATE(CLK_PCLK_DISP_RO_SYSMMU, "pclk_smmu_disp_ro",
		"dout_pclk_disp", ENABLE_PCLK_DISP_RO_SMMU, 0,
		0, 0),
	GATE(CLK_PCLK_DISP_RW_SYSMMU, "pclk_smmu_disp_rw",
		"dout_pclk_disp", ENABLE_PCLK_DISP_RW_SYSMMU, 0,
		0, 0),
```

flags = 0 意味着：只要硬件位是 1 而 CCF 的 `enable_count == 0`，`clk_disable_unused()`（`clk.c:1629`）就会把它们写 0。

厂商的对应保护是隐式的：`top_clks_disp` / `local_clks_disp` 在 `exynos_pd_power_init()` 里被 `clk_prepare_enable()` 拿住引用（`vendor-pm_domains-exynos7420.c:156`），**并且** `save_list_disp[]` 会在 `on_post` 里恢复这些 gate 寄存器（`-cal.h:407-415`）。

移植版两套都没有 ⇒ gate 完全裸奔。**S-Boot 把 SYSMMU 留着在跑、并且在给 DECON 的扫描做地址翻译**，`clk_disable_unused` 一关它的 ACLK，显示侧的 AXI 读就再也收不到响应。这是"漏掉的项"，但注意：**6.6 上同样裸奔且活了 15 天**，所以它单独不足以解释本次差异，只能算放大器。

**(b) `PCLK_MCT` 是新增的裸 gate**

```c
// clk-exynos7.c:908-909
	GATE(PCLK_MCT, "pclk_mct", "mout_aclk_peris_66_user",
		ENABLE_PCLK_PERIS, 5, 0, 0),
```
上游没有这个 gate。`CONFIG_EXYNOS_MCT` 在本板**未设置**（`.config` 里没有该符号），所以没有消费者会 `enable` 它；硬件位若为 1，`clk_disable_unused` 就会把它关掉。目前看只影响一个未使用的 IP，**但这是"在 late_initcall 阶段去动一个没人用的 gate"的典型写法，建议直接给 `CLK_IGNORE_UNUSED` 或删掉。**

**判定：`clk-exynos7.c` [无问题]（相对 6.6 零差异）；(a)(b) 是相对厂商的遗漏项，列 [可疑]。**

---

### 7. IOMMU

#### 7(a) `samsung,exynos7420-sysmmu` quirk 是否对所有 7420 sysmmu 节点生效

**是，全覆盖。** DTS 里一共只有两个 sysmmu 节点，两个都改了：

```
// exynos7.dtsi:955-965
		sysmmu_disp_ro: sysmmu@13a00000 {
			compatible = "samsung,exynos7420-sysmmu",
				     "samsung,exynos-sysmmu";
// exynos7.dtsi:968-978
		sysmmu_disp_rw: sysmmu@13a10000 {
			compatible = "samsung,exynos7420-sysmmu",
				     "samsung,exynos-sysmmu";
```

匹配侧：

```c
// exynos-iommu.c:1008-1016
static const struct of_device_id sysmmu_of_match[] = {
	{ .compatible	= "samsung,exynos7420-sysmmu",
	  .data		= &exynos7420_sysmmu_desc, },
	{ .compatible	= "samsung,exynos-sysmmu", },
	{ },
};
```
`of_match_node()` 按"node compatible 列表里越靠前、得分越高"打分，两个节点都把 `samsung,exynos7420-sysmmu` 放在第一位 ⇒ 必然命中带 `.data` 的那条 ⇒ `of_device_get_match_data()` 非 NULL ⇒ 跳过 `__sysmmu_get_version()`（`:876-887`）。

**残留缺陷**：`exynos7.dtsi` 里没有其他 sysmmu，**但 Exynos7420 芯片上还有 FSYS/MFC/MSCL/G2D/ISP/CAM 的十几个 SYSMMU**，将来一旦补进 DTS 而忘了加 compatible（只写 `samsung,exynos-sysmmu`），probe 就会去读 `REG_MMU_VERSION` → 那些块在对应域断电时就是静默挂死。**这是一个等着被踩的坑**，建议在 `sysmmu_of_match` 加一个 `soc_device_match()` 级兜底，或至少在驱动里对 `exynos7420` SoC 一律走 quirk。

#### 7(b) `exynos_iommu_attach_device()` 在 DISP 未上电时是否会直接读写 sysmmu 寄存器

**会，而且是立即的。**

```c
// exynos-iommu.c:1206-1230
	list_for_each_entry(data, &owner->controllers, owner_node) {
		pr_emerg("IOMMU: attach sysmmu=%s active=%d domain=%d\n",
			 dev_name(data->sysmmu),
			 pm_runtime_active(data->sysmmu),
			 !!data->domain);
		pm_runtime_get_noresume(data->sysmmu);
		if (pm_runtime_active(data->sysmmu)) {
			pr_emerg("IOMMU: attach enabling %s now\n",
				 dev_name(data->sysmmu));
			__sysmmu_enable(data);
		}
		pm_runtime_put(data->sysmmu);
	}
```

关键：`pm_runtime_active(data->sysmmu)` 在本驱动里**几乎恒为真**。sysmmu 设备 probe 完就 `pm_runtime_enable(dev)`（`:934`），而 `sysmmu_runtime_suspend` 只在 `data->domain && data->active` 时才真正做事（`:965`），开机从没被挂起过 ⇒ `runtime_status == RPM_ACTIVE` ⇒ 分支必进 ⇒ 立刻 `__sysmmu_enable(data)` ⇒ `__sysmmu_enable_clocks()` + `readl/writel(data->sfrbase + ...)`，即**对 `0x13a00000` / `0x13a10000` 的真实 MMIO**。

这两个块在 DISP 域里（DTS 注释 `:942-949` 自己写着）⇒ **DISP 未上电时，这就是一次 AXI 挂死。**

而且 `__sysmmu_enable()` 还会 `clk_prepare_enable(data->clk_master)`，把 **`cmu_disp CLK_ACLK_DECON0`（DECON 的 ACLK）**打开，函数末尾再 `clk_disable_unprepare(data->clk_master)` 关掉（`:709-760` 区段，配合 `:743` 的注释"keeps master's clock enabled only for the short time"）。**在 DECON 正在扫描时把它的 ACLK 关一下**，是第二个独立的静默挂死点。DTS 的注释 `:951-953` 已经点出了这个风险（"without it enabling the pclk gate wedges CCF"），但代码没做任何防护。

**当前之所以没炸**：DECON 是模块（`CONFIG_DRM_EXYNOS=m`），开机不 probe ⇒ `iommu_probe_device` / `attach_dev` 都不会被调用 ⇒ 这条路径在 0.39s 时刻**是哑的**。

#### 7(c) `__sysmmu_enable_clocks()` 的 4 个 `BUG_ON` 会不会有 clock 拿不到

```c
// exynos-iommu.c:528-540
static void __sysmmu_enable_clocks(struct sysmmu_drvdata *data)
{
	pr_emerg("IOMMU: enable_clocks %s master=%s\n", dev_name(data->sysmmu),
		 data->clk_master ? "yes" : "NULL");
	BUG_ON(clk_prepare_enable(data->clk_master));
	...
	BUG_ON(clk_prepare_enable(data->clk));
	...
	BUG_ON(clk_prepare_enable(data->pclk));
	...
	BUG_ON(clk_prepare_enable(data->aclk));
	...
}
```

逐个判定（clock 全从 `&cmu_disp` 取，DTS `:960-963` / `:973-976`）：

| 形参 | DTS `clock-names` | 实际时钟 | 拿得到吗 | `BUG_ON` 风险 |
|---|---|---|---|---|
| `data->clk_master` | `"master"` | `cmu_disp CLK_ACLK_DECON0` | 拿得到（CMU_DISP 是 `status="okay"`，`exynos7420-zeroflte.dts:784-786` 由 `DSH_ENABLE_DISP_IOMMU 1` 打开） | 低。但 `clk_prepare_enable()` 成功后会**去动 CMU_DISP 的 gate 寄存器**，这是 MMIO |
| `data->clk` | 无（`"sysmmu"` 不存在） | `NULL` | `devm_clk_get_optional()` 返回 `NULL`；`clk_prepare_enable(NULL)` **返回 0** | 无 |
| `data->pclk` | `"pclk"` | `cmu_disp CLK_PCLK_DISP_RO/RW_SYSMMU` | 拿得到 | 低 |
| `data->aclk` | `"aclk"` | `cmu_disp CLK_ACLK_DISP_RO/RW_SYSMMU` | 拿得到 | 低 |

**结论：4 个 `BUG_ON` 在本板上都不会触发**（`clk_master` 因为 `clk_disable_unprepare()` 里同样容忍 NULL，也安全）。如果拿不到，`BUG_ON` 会打 `kernel BUG at ...` + 调用栈上屏 —— 那**不是**静默死，与本故障现象不符。所以这条可以排除。

**但有个更细的问题**：`clk_prepare_enable(clk_master)` 若 `cmu_disp` 的 gate 被 `clk_disable_unused` 提前关过，这里会重新打开 —— 一切正常。真正的危险还是 7(b) 说的"开了又关 DECON 的 ACLK"。

#### 7(d) `exynos_iommu_master_ready()` 与 DECON 的调用时序

```c
// exynos-iommu.c:1246-1267
void exynos_iommu_master_ready(struct device *master)
{
	struct exynos_iommu_owner *owner = dev_iommu_priv_get(master);
	...
	if (!owner->ready) {
		owner->ready = true;
		list_for_each_entry(data, &owner->controllers, owner_node) {
			if (data->domain && !data->active) {
				pr_emerg("IOMMU: master_ready enabling %s\n", ...);
				__sysmmu_enable(data);
			}
		}
	}
	...
}
```

调用点在 DECON 里：

```c
// drivers/gpu/drm/exynos/exynos7_drm_decon.c:1047-1052
			map_ret = exynos_iommu_map_identity(ctx->dev, fb, map_size);
		}
		pr_err(DSH_DISP_TAG " decon: identity fb=%pa boot_fb=%pa ret=%d, enabling sysmmu...\n",
		       &fb, &ctx->boot_fb.base, map_ret);
		exynos_iommu_master_ready(ctx->dev);
		pr_err(DSH_DISP_TAG " decon: sysmmu enabled\n");
```

时序是：**先把 S-Boot 的物理帧缓冲 1:1 映射进 IOVA（`exynos_iommu_map_identity`）→ 再放行 SYSMMU（`master_ready`）→ 然后 `decon_init()`**。设计意图正确（避免 DECON 还在扫物理地址时 SYSMMU 开始翻译从而 fault），三个 `pr_err` 使得这条路径**每一步都会上屏**（loglevel=4 可见）。

**当前状态**：DECON 是模块，`exynos7_drm_decon.c:1047/1051` 在开机过程中**不执行**。所以 `master_ready` 从未被调用，`owner->ready` 恒为 false，`sysmmu_runtime_resume`（`:993`）的 `owner->ready` 门也恒不成立 ⇒ 开机期 SYSMMU 完全不动。

这条设计是对的，**但有个隐患**：`owner->ready` 是单向门（`if (!owner->ready) { owner->ready = true; ... }`），没有复位路径。一旦 DECON 卸载或 suspend，`ready` 仍为 true，`sysmmu_resume` 就会在 `data->domain && owner->ready && !data->active` 时无条件 `__sysmmu_enable()` —— 若这时 DISP 域被断电，就是静默挂死。建议让 DECON 在 `pm_runtime_suspend` 里清掉 `ready`。

---

### 8. `pinctrl-exynos.c` 的改动

diff 全文只有三件事：

```
// drivers/pinctrl/samsung/pinctrl-exynos.c:787-880
-	if (!wkup_np)
+	if (!wkup_np) {
+		pr_err("DSH-EINT: no wakeup-interrupt-controller child for %s\n",
+		       dev_name(dev));
 		return -ENODEV;
+	}
+	pr_debug("DSH-EINT: found wkup child %pOFn\n", wkup_np);
...
+		pr_debug("DSH-EINT: bank %s eint_type=%d pins=%u\n", ...);
...
+			pr_debug("DSH-EINT: bank %s -> WKUP_MUX (no interrupts prop)\n", ...);
...
-		dev_err(dev, "irq number for muxed EINTs not found\n");
+		dev_err(dev, "DSH-EINT: irq number for muxed EINTs not found\n");
...
+	pr_debug("DSH-EINT: parent chained IRQ = %d\n", irq);
...
-	irq_set_chained_handler_and_data(irq, exynos_irq_demux_eint16_31,
-					 muxed_data);
-
 	bank = d->pin_banks;
 	idx = 0;
 	for (...) { ... muxed_data->banks[idx++] = bank; }
+	irq_set_chained_handler_and_data(irq, exynos_irq_demux_eint16_31,
+					 muxed_data);
+	pr_debug("DSH-EINT: chained handler registered, %u banks\n", muxed_banks);
```

1. `wkup_np` 缺失时先 `pr_err` 再 `return -ENODEV` —— 返回值不变，只多一条**可见**日志。
2. 一批 `pr_debug`（`CONFIG_DYNAMIC_DEBUG` 未开 ⇒ 编译期就不产生输出，零影响）。
3. **把 `irq_set_chained_handler_and_data()` 从"填 `banks[]` 之前"挪到"之后"** —— 这是修 bug：原代码注册 handler 的瞬间 `muxed_data->nr_banks == 0`，若此时有 EINT 触发，`exynos_irq_demux_eint16_31()` 会因为 `nr_banks==0` 什么都不做、且不清 pending ⇒ 中断风暴。

**判定：[无问题]，且是净改善。** 没有任何新增寄存器访问，没有改 irq 号/触发类型/掩码逻辑。

**唯一要留意**：第 1 条那条 `pr_err` 在 `loglevel=4` 下**会**上屏。如果真机上没看到 `DSH-EINT: no wakeup-interrupt-controller child`，说明 `pinctrl_alive` 的 wkup 子节点是有的、`samsung_pinctrl` 走到了后面（这条可作为"启动到哪了"的一个额外观测点）。

**不可能是静默死的来源。**

---

### 9. 静默挂死候选排序 + 证实实验

排序依据：①该路径在本构型下**是否真的会执行**；②是否 7.4 相对 6.6 的**新增行为**；③若执行是否**必然** AXI 挂住。

#### #1 【最高】`exynos_sysmmu_irq()` —— 无保护的 `int_status` 读

**(a) 触发条件**
`devm_request_irq(dev, irq, exynos_sysmmu_irq, 0, ...)`（`exynos-iommu.c:845`）为 `SPI 176`（`13a00000`）/ `SPI 179`（`13a10000`）注册 handler。若这两个 GIC 线在 S-Boot 收尾时**已经是 asserted 电平**（SYSMMU 的 `INT_STATUS` 有位、且 `INT_CONTROL` 允许），`request_irq` 一武装、CPU 一开中断，handler 立刻被调用。**这正好发生在 `platform_driver_register()` 返回（即最后可见那行日志）之后的极短时间窗内**，与 0.39s 的时序完全吻合。

**(b) 精确到行号的寄存器访问**

```c
// drivers/iommu/exynos-iommu.c:622-634
static irqreturn_t exynos_sysmmu_irq(int irq, void *dev_id)
{
	...
	WARN_ON(!data->active);          /* :631  —— 会打一条 WARN（可见） */
	spin_lock(&data->lock);
	clk_enable(data->clk_master);    /* :633  —— 动 CMU_DISP gate = MMIO */
	itype = __ffs(readl(SYSMMU_REG(data, int_status)));  /* :634 ← 致命：0x13a00018 / 0x13a10018 */
```
`SYSMMU_REG(data, int_status)` = `data->sfrbase + 0x60`（`sysmmu_v5_variant.int_status = 0x60`，`:396`）⇒ **`readl(0x13a00060)` / `readl(0x13a10060)`**。
后续还有 `:656 writel(1 << itype, SYSMMU_REG(data, int_clear))`、`:367/:369` 的 `fault_info`/`fault_va` 读。

**(c) 真机实验**

- **E1a（最省事，先做）**：在 `:845` 的 `devm_request_irq` 前把 IRQ 号打出来，并在 `:634` 之前加一行 `pr_emerg("IOMMU: irq %d enter\n", irq);`。
  - 期望：若屏幕上出现 `IOMMU: irq 176 enter` 之后就没了 ⇒ **坐实 #1**。
  - 若连 `WARN_ON` 的 `WARNING: ... at exynos-iommu.c:631` 都没出现 ⇒ 排除 #1，去 #2。
- **E1b（决定性 A/B）**：临时把 `devm_request_irq` 换成 `devm_request_irq(..., IRQF_NO_AUTOEN, ...)`（只注册、不自动使能），重启。
  - 若能跑过 0.39s ⇒ IRQ 是原因，进入 E1c 修法验证。
- **E1c（修法）**：在 handler 开头加"域必须已上电"的守卫，例如
  ```c
  if (!pm_runtime_active(data->master) || !dev_pm_genpd_is_on(data->master))
          return IRQ_HANDLED;   /* 或先 return IRQ_NONE 让 core 报 spurious */
  ```
  更彻底的做法是只在 `__sysmmu_enable()` 之后才 `enable_irq()`（probe 时申请但 `disable_irq()`，由 `master_ready` 打开）。

#### #2 【高】`exynos_pd_power_on()` → `exynos7420_disp_pre[2]` 写 CMU_VPP（C1）

**(a) 触发条件**：`pd_disp` 被启用（把 `exynos7420-zeroflte.dts:695-697` 的 `disabled` 改回 `okay`），或任何代码路径调到 `genpd_power_on(pd_disp)`。当前**哑火**。

**(b) 寄存器访问**：`exynos-pm-domains.c:100` `readl_relaxed(0x13ed0800)` → CMU_VPP，在 pd-vpp 断电时不可访问。

**(c) 实验**：
- **E2a**：保留 `pd_disp` disabled，只在 `exynos_pd_power_on()` 入口加 `pr_emerg("PD %s on\n", domain->name)`。重启看是否**从未**打印 `PD DISP on` ⇒ 证实第 4 条的"没人给 DISP 上电"。
- **E2b（在 E2a 证实前提后，用离线构建 + 独立 DTB 做）**：把 `pd_disp` 打开，同时把 `pre[2]` 临时改成纯写：
  ```c
  { PD_BLK_VPP, 0x0800, 0xf, 0 },   →   /* 临时删除 */
  ```
  如果"不删就死、删了能过" ⇒ **坐实 C1**。

#### #3 【高】PMU `0x1450..0x1590` 偏移错档（C2）

**(a) 触发条件**：同 #2（需要 `pd_disp` 被启用）。

**(b) 寄存器访问**：`exynos-pm-domains.c:178-182` 的 6 次 `readl_relaxed` + `writel_relaxed`，作用在 `0x105c1450/0x105c1490/.../0x105c1590`。注意这里读的是 PMU（**always-on**），所以**这一组本身不会 AXI 挂**；真正的伤害是"清错了寄存器"→ DISP 域看起来上电成功，但 PLL 被 disable、logic 在 reset、MEMORY 断电 → 域内 SFR/AXI 端口无响应。所以它的表现是**延后挂死**（在第一次访问 `0x13930000` 或 `0x13a00000` 时）。

**(c) 实验**：
- **E3a（先定案，不需要真机）**：拿到厂商 `arch/arm64/mach-exynos/include/mach/pmu-regs.h`（或 `regs-pmu-exynos7420.h`）里的 `EXYNOS_PMU_*_DISP_SYS_PWR_REG` 定义，把 6 个真值列出来。**这是本轮唯一必须补的外部材料。** 一旦确认，把 `:177-182` 的 6 个偏移替换成真值即可。
- **E3b（无头文件时的旁证）**：在 `exynos_pd_apply_seq()` 里对每个 `(blk, off)` 打印 `pr_emerg("PDseq %d off=%#x before=%#x\n", blk, off, v)`，读出 `0x105c1450` 附近的原始值，与厂商 `pd-option`/`SYS_PWR` 的已知默认值对照（`0xffffffff`/`0x00000000` 模式能反推域边界）。

#### #4 【中】`enabled` 前提下的 `exynos_pd_power_off()` 缺 `off_pre`（C3/C4）

**(a) 触发条件**：`pd_disp` 被启用，且无消费者 ⇒ `genpd_power_off_unused()`（`core.c:1481-1501`，`late_initcall_sync`）或 `genpd_provider_sync_state()`（`core.c:3840`）把它断电。

**(b) 寄存器访问**：`exynos-pm-domains.c:126` `writel_relaxed(0, 0x105c4080)`，**之后**显示链路的任何一个访问（`0x13930000` / `0x13a00000` / `0x13ad0000`）。

**(c) 实验**：E2b 之后再往前推一步：只把 `pd_disp` 打开、**不**修 `off_pre`，但给 genpd 加 `pd_ignore_unused` 到 cmdline。
- 若"加 `pd_ignore_unused` 就活、不加就死" ⇒ **坐实 C3**（即 `power_off` 是杀手，`power_on` 只是次因）。
- 反向验证 C4：在 `power_off` 前后各访问一次 `0x13ad0000`，对比 `MUX_SEL_DISP0..5`（`0x13ad0200` 起）是否被清零。

#### #5 【中】G3D `always_on` 依赖链（C6/C7）

**(a) 触发条件**：`exynos7420_g3d_cfg.always_on` 因任何原因失效（compatible 匹配跑 fallback、DTS 被改、代码被删），或 probe 时 `on == 0`。

**(b) 寄存器访问**：
- 断电：`exynos-pm-domains.c:126` `writel_relaxed(0, 0x105c4100)`
- 之后 panfrost 读 GPU：`0x14AC0000`（`panfrost_gpu_soft_reset`）

**(c) 实验**：
- **E5a**：在 `:302` 后加 `pr_warn("PD %s on=%d\n", pd->pd.name, on)`。看 G3D 那行 `on` 是不是 `0xf`。
  - `on != 0` ⇒ ALWAYS_ON 是冗余保险，无风险。
  - `on == 0` ⇒ **C7 成立**，panfrost 那次 resume 会跑残缺的 `power_on`，随时可能 SError/挂死。
- **E5b**：临时把 `exynos7420_g3d_cfg.always_on` 改成 `false`，重现 p207 的 SError，以确认"ALWAYS_ON 是当前唯一的保险"这一判断。

#### #6 【中】panfrost probe 读 `0x14AC0000`（G3D 是否真的在 S-Boot 手里已上电）

**(a) 触发条件**：`CONFIG_DRM_PANFROST=y`、`gpu@14ac0000 status="okay"`（`exynos7420-zeroflte.dts:1338`）、`power-domains` 被 delete（`:1357`）。panfrost 在 `panfrost_driver_init`（`System.map` initcall #599，紧随 `simpledrm` #598 之后）probe，`pm_runtime_get_sync` 之后 `panfrost_device_reset()` → `panfrost_gpu_soft_reset()` **读写 `0x14AC0000`**。
**(b)** 若 G3D 在 S-Boot 退出时并未真正上电（只是 PMU 状态位写着"on"），这就是第一次碰 GPU。

**(c) 实验**：在 `panfrost_gpu_soft_reset()` 的第一条 `gpu_write` 之前加 `pr_emerg`，或直接临时 `status = "disabled"` 掉 `&gpu`，看能否跑过 0.39s。
- **注意**：这一条**不能**只看 0.39s——panfrost 在 initcall #599，比 `clk_disable_unused`(#907)、`genpd_power_off_unused`(#908) 早得多。如果 `&gpu` disabled 后系统能继续往下走（出现 #907 之后的任何 `pr_err`），就锁定了 panfrost 段。

#### #7 【低，但值得记】`clk_disable_unused` 关掉 DISP SYSMMU gate（第 6.3(a)）

**(a)** 无条件发生（`clk.c:1629`，`late_initcall_sync`）。**(b)** `clk-exynos7.c:1582-1593` 的 4 个 gate → 写 `0x13ad0804/0808/0904/0908` 的 bit0。**(c)** 实验：给这 4 个 gate 加 `CLK_IGNORE_UNUSED`，或 cmdline 加 `clk_ignore_unused`（注意本板 `CONFIG_CMDLINE_FROM_BOOTLOADER=y`，`CONFIG_CMDLINE` 被 uniLoader 覆盖，**必须真的改 uniLoader 的 bootargs 或 `CONFIG_CMDLINE_FORCE=y` 才有效**）。

#### 已排除

| 候选 | 排除理由 |
|---|---|
| `clk.c` 的 `CLOCK_ALLOW_WRITE_DEBUGFS` | 只影响 debugfs 写属性，无调用者，见第 5 条 |
| `clk-exynos7.c` 的时钟表 | 与 p412 逐字节相同，见第 6.1 |
| `pinctrl-exynos.c` | 只重排 handler 注册顺序 + 加日志，见第 8 条 |
| `__sysmmu_enable_clocks()` 的 4 个 `BUG_ON` | 本板上 4 个 clock 都拿得到；即使触发也是 `kernel BUG` + 调用栈上屏，不是静默 |
| CMU_TOP0 访问（`0x105d080c`/`0x105d0a20`） | `docs/死区不存在-CMU启用-20261024.md` 已实测可读；且当前 `pd_disp` disabled，根本没人执行 |
| `0x105d0000`（CMU_TOP0 +0x000） | 是全片唯一真不可访问的偏移之一，但 `exynos_pd_apply_seq()` 从不碰 `+0x000` |
| `devm_ioremap` 四个块（`exynos-pm-domains.c:285-287`） | ioremap 不产生总线事务；且 `pd_disp` disabled，这段根本不执行 |

---

## 厂商序列对照表

> 期望值 = 厂商 `vendor-pm_domains-exynos7420.c` + `-cal.h` 推出的语义；移植版实际值取 `linux-7.4-rc5-g9209/drivers/pmdomain/samsung/exynos-pm-domains.c`。
> "一致" 只判**地址/偏移/位**，不判**执行条件与时序**（后者单独一列）。

### A. DISP 上电（`on_pre` + 通用 + `on_post`）

| 阶段 | 寄存器 | 位 | 期望动作 | 移植版实际 | 是否一致 |
|---|---|---|---|---|---|
| init | `CMU_TOP0 + 0x080C`（ACLK_TOP03） | 28 | `clk_prepare_enable()` 长期持引用（防 `clk_disable_unused`） | `set BIT(28)`，**一次性 raw 写，无引用** | 位✔ / **引用✘** |
| init | `CMU_TOP0 + 0x0A20`（SCLK_TOP0_DISP） | 28,24,20,16,12 | 同上 | `set` 这 5 位，无引用 | 位✔ / **引用✘** |
| on_pre | `CMU_TOP0 + 0x080C` | 28 | 再 enable（幂等） | 已合并在 pre[0] | 等价 |
| on_pre | `CMU_TOP0 + 0x0A20` | 28,24,20,16,12 | 再 enable（幂等） | 已合并在 pre[1] | 等价 |
| on_pre | `CMU_VPP + 0x0800`（ACLK_VPP） | 3,2,1,0 | **仅当 pd-vpp 已上电**才置位 | 无条件置位 | **位✔ / 条件✘ [致命]** |
| on_pre | PMU `CLKRUN_CMU_DISP_SYS_PWR` | 0 | 清零 | `0x1450`，清 bit0 | 位✔ / **偏移?** |
| on_pre | PMU `CLKSTOP_CMU_DISP_SYS_PWR` | 0 | 清零 | `0x1490`，清 bit0 | 位✔ / **偏移?** |
| on_pre | PMU `DISABLE_PLL_CMU_DISP_SYS_PWR` | 0 | 清零 | `0x14d0`，清 bit0 | 位✔ / **偏移?** |
| on_pre | PMU `RESET_LOGIC_DISP_SYS_PWR` | 0 | 清零 | `0x1510`，清 bit0 | 位✔ / **偏移?** |
| on_pre | PMU `MEMORY_DISP_SYS_PWR` | 9,8,5,4,1,0 | 清零 | `0x1550`，清这 6 位 | 位✔ / **偏移?** |
| on_pre | PMU `RESET_CMU_DISP_SYS_PWR` | 0 | 清零 | `0x1590`，清 bit0 | 位✔ / **偏移?** |
| 通用 | PMU `pd_disp + 0x8`（OPTION） | — | `writel(pd-option)` | `writel(0x0102, 0x105c4088)` | 值未核实（无 vendor DT 原文） |
| 通用 | PMU `pd_disp + 0x0`（LOCAL_PWR_CFG） | 3,0 | `writel(0xf)` | `writel(0xf, 0x105c4080)` | ✔ |
| 通用 | PMU `pd_disp + 0x4`（STATUS） | 3,0 | 轮询到 `0xf` | 轮询 `&0xf == 0xf`，10 次 × ~100us | ✔ |
| on_post | 26 个 DISP SFR | — | `exynos_restore_sfr(save_list_disp)` | **无** | **✘ [致命]** |
| on_post | TZPC SMC `CFW_DISP_RW` | — | `exynos_smc(MC_FC_SET_CFW_PROT, ...)` | **无** | **✘ [致命]** |
| on_post | bus DVFS 通知 | — | `exynos7_disp_notify_power_status(true)` | **无** | ✘（非致命） |
| on_post | `CMU_DISP + 0x0800`（ACLK_DISP） | 31,30,29,28 | **厂商在 `off_pre` 做**，不在 `on_post` | 放在 `post` | **位✔ / 相位✘ [致命]** |

### B. DISP 断电（`off_pre`）

| 阶段 | 寄存器 | 位 | 期望动作 | 移植版实际 | 是否一致 |
|---|---|---|---|---|---|
| off_pre | 26 个 DISP SFR | — | `exynos_save_sfr(save_list_disp)` | **无** | **✘** |
| off_pre | `CMU_DISP + 0x0800` | 31,30,29,28 | **置 1**（防 LPI stuck） | **无**（被错放到 `post`） | **✘ [致命]** |
| off_pre | `CMU_VPP + 0x0800` | 3,2,1,0 | 置 1（带 pd-vpp 条件） | **无** | ✘ |
| off_pre | PMU 6 个 SYS_PWR | 见 A 表 | 置 1（恢复默认） | **无** | ✘ |
| 通用 | `pd_disp + 0x0` | — | `writel(0)` | `writel(0, 0x105c4080)` | ✔ |
| off_post | `CMU_TOP0` 的 top 时钟 | 28 / 28..12 | `clk_disable_unprepare()` 释放引用 | **无** | ✘（不致命，只泄漏引用） |

### C. G3D

| 阶段 | 寄存器 | 位 | 厂商 | 移植版 | 是否一致 |
|---|---|---|---|---|---|
| power_init | `CMU_TOPC + 0x0A04`（ENABLE_SCLK_TOPC1） | 9 | `clk_prepare_enable()` | **无**（`n_pre==0`，`blk[]` 全 NULL） | ✘ |
| on_pre | PMU `CLKRUN/CLKSTOP/DISABLE_PLL/RESET_LOGIC/MEMORY[1,0]/RESET_CMU_CMU_G3D` | 0/0/0/0/1,0/0 | 全部清零（7 条） | **无** | ✘ |
| on_pre | TMU core + BUCK6EN GPIO | — | `exynos_tmu_core_control(false)` + `g3d_pin_config_set()` | **无** | ✘ |
| 通用 | `pd_g3d + 0x8`（OPTION） | — | `writel(pd-option)` | `writel(0x1101)` | 值✔ |
| 通用 | `pd_g3d + 0x0` | 3,0 | `writel(0xf)` | `writel(0xf)` | ✔ |
| on_post | `save_list_g3d`（9 个 SFR：`DIV_G3D/G3D_LOCK/G3D_CON/…/ENABLE_SCLK_G3D`） | — | `exynos_restore_sfr` | **无** | ✘ |
| off_pre | 存 SFR + local clks + asyncbridge + sys_pwr | — | 全套 | **无** | ✘ |
| 全程 | `GENPD_FLAG_ALWAYS_ON` | — | 厂商无此概念（用 runtime PM 真上/下电） | 探测后补设，**永不 power_off** | 策略差异，见 C6/C7 |

---

## 静默挂死候选排序

| 排名 | 候选 | 当前是否真的会执行 | 7.4 相对 6.6 是否新增 | 若执行是否必然挂 | 关键位置 | 证实实验 |
|---|---|---|---|---|---|---|
| **#1** | `exynos_sysmmu_irq()` 读 `0x13a00060` | **是**（IRQ 已在 probe 中武装，且最后可见日志正好在该 probe 结束处） | 否（两版都有），但**只有它是"最后一行之后立刻可能发生"的** | 是（若块未上电/未开时钟） | `exynos-iommu.c:622-634`，申请点 `:845` | E1a / E1b |
| **#2** | `panfrost` probe 读 `0x14AC0000` | **是**（initcall #599） | 否 | 是（若 S-Boot 未真上电 G3D） | `panfrost_gpu_soft_reset()`；DTS `:1338`/`:1357` | #6 实验 |
| **#3** | `enabled` 后 `power_off` 的 DISP（缺 `off_pre`） | 否（`pd_disp` disabled） | 否 | 是 | `exynos-pm-domains.c:126` + `:107-146` | E2b + `pd_ignore_unused` A/B |
| **#4** | `exynos7420_disp_pre[2]` 写 CMU_VPP | 否（`pd_disp` disabled） | 否（两版同错） | 是 | `exynos-pm-domains.c:176` | E2b |
| **#5** | PMU `0x1450..0x1590` 偏移错档 | 否（`pd_disp` disabled） | 否 | 延后挂（域"假上电"） | `exynos-pm-domains.c:177-182` | E3a（拿头文件）/ E3b |
| **#6** | `always_on` 失效 → G3D 被断电 | 否（flag 在位） | **是**（7.4 新增 `genpd_provider_sync_state` 清 `stay_on`） | 是 | `core.c:3840` + `exynos-pm-domains.c:315-320` | E5a / E5b |
| **#7** | `on==0` 时的残缺 `power_on`（G3D 无 pre） | 取决于 `on` 的实测值 | 否 | 是 | `exynos-pm-domains.c:215-220` + `:120-121` | E5a |
| **#8** | `exynos_iommu_attach_device` 直接 `__sysmmu_enable` | 否（DECON 是模块，开机不 attach） | 否 | 是 | `exynos-iommu.c:1221-1224` | 需先让 DECON 内置 |
| **#9** | `clk_disable_unused` 关 DISP SYSMMU gate | **是**（`clk.c:1629`） | 否（6.6 同样） | 可能（6.6 上活了 15 天，故存疑） | `clk-exynos7.c:1582-1593` | 加 `CLK_IGNORE_UNUSED` A/B |

### 建议的执行顺序（不改源码前提下最省真机次数）

1. **E1a**：在 `exynos-iommu.c:634` 前加 `pr_emerg("IOMMU: irq %d enter\n", irq);`，`:845` 前打出 IRQ 号。一次刷机即可判定 #1。
2. 同时打开 **`initcall_debug`**（注意：必须真正改 uniLoader 的 bootargs 或设 `CONFIG_CMDLINE_FORCE=y`，因为本板 `CONFIG_CMDLINE_FROM_BOOTLOADER=y`，`CONFIG_CMDLINE` 里的 `clk_ignore_unused/pd_ignore_unused` **根本没生效**）。`initcall_debug` 会用 `pr_debug` 逐条打 initcall 耗时 —— 需要 `loglevel=8` 才看得见，同时能一举定位挂在哪个 initcall。
3. **E5a**：`:302` 后加 `pr_warn("PD %s on=%d\n", ...)`，一次刷机拿到 G3D/DISP 的真实上电状态，同时判定 #6/#7。
4. `#2` 用 `&gpu status = "disabled"` 做 A/B（改 DTB 不改内核，最便宜）。
5. `#3–#5` 需要**先把 `pd_disp` 打开**才有意义，建议放到"确认 #1/#2 都不是"之后，并且必须先补 E3a（厂商 PMU 寄存器头）——否则打开 `pd_disp` 等于主动踩一颗已知未修的雷。

---

## 附录：本次审计用到的关键证据

- 上游 vs 移植版 diff：`drivers/pmdomain/samsung/exynos-pm-domains.c`（+179 行）、`drivers/iommu/exynos-iommu.c`（+206 行）、`drivers/clk/clk.c`（+15/-1）、`drivers/clk/samsung/clk-exynos7.c`（+663 行）、`drivers/pinctrl/samsung/pinctrl-exynos.c`（+17/-7）、`drivers/iommu/Kconfig`（`bool`→`tristate`）
- 6.6(p412) vs 7.4-port 逐文件 `diff -bw` 行数：`clk-exynos7.c` **0**、`exynos-pm-domains.c` 34（全是 API 现代化 + 富余的 exynos4210 分支）、`exynos-iommu.c` 244（7.4 IOMMU core API 重写：`domain_alloc_paging`、三参 `attach_dev`、identity domain、`no_block`、`iommu_alloc_pages_sz`）、`clk.c` 800（上游 6.6→7.4 演进）、`pinctrl-exynos.c` 583（上游演进）
- initcall 顺序（`linux-7.4-rc5-g9209-build/System.map`）：
  ```
  #593 __initcall__kmod_exynos_iommu__544_1762_exynos_iommu_init6      ← 最后可见日志
  #594 drm_core_init6
  #595 drm_kms_helper_init6
  #596 drm_sched_fence_slab_init6
  #597 samsung_dsim_driver_init6      （exynos7.dtsi 无 dsi 节点，不 probe）
  #598 simpledrm_platform_driver_init6
  #599 panfrost_driver_init6
  ...
  #907 clk_disable_unused7s
  #908 genpd_power_off_unused7s
  #909 regulator_init_complete7s
  #910 of_platform_sync_state_init7s   （→ genpd_provider_sync_state）
  #911 con_initcon
  ```
- 配置：`CONFIG_DRM_EXYNOS=m`（DECON 开机不 probe）、`CONFIG_EXYNOS_IOMMU=y`（p412 也是 `=y`，**不是差异**）、`CONFIG_PM_GENERIC_DOMAINS{,OF}=y`、`CONFIG_CMDLINE_FROM_BOOTLOADER=y`（DTS 的 `bootargs` 被 uniLoader 覆盖）
- 项目内在证据：`docs/死区不存在-CMU启用-20261024.md`（TOP0 可读的实测）、`docs/GPU加速-20261020.md:84/107-108`（`pd_ignore_unused` 依赖）、`docs/显示bring-up-20261019.md:428/433/446`（当年对 TOP0 的误判及其"不要照抄"的结论）、`docs/移植交接-G9209-Linux7.4rc5-真机试刷-20261204.md`（试刷经过与 initcall 序列）

---

## 更新：死点窗口与 genpd 时序复核

> 依据两条新硬约束：①死点 `0.389947s < T < ~0.79s`，无 `Internal error:`/`__die()` ⇒ AXI 停顿或死循环；②p412 dmesg（`/tmp/p412-dmesg.txt`）全量时间戳。
> 结论先行：**本次审计范围内，0.39–0.70s 之间不存在任何可执行的致命 MMIO 路径。** 下面五条逐项给出排除依据。

### 0. 先把上界收紧到 0.702651s（新增实证）

`loglevel=4` 的真实语义是 `suppress_message_printing()` 判 `level >= console_loglevel`，即只放行 0..3（EMERG/ALERT/CRIT/ERR）——**KERN_WARNING(4) 也被压掉**。据此重扫 p412 dmesg：

| 时间 | 报文 | 源码级别 | loglevel=4 可见？ |
|---|---|---|---|
| 0.523773 / 0.524005 / 0.524059 | `Direct firmware load for brcm/... failed with error -2` | **`dev_warn`**，`drivers/base/firmware_loader/main.c:894-895` | **不可见** |
| **0.702651** | `mbr-touchkey 0-0020: error -ENXIO: touchkey controller does not respond` | **`dev_err_probe`**，`drivers/input/keyboard/cypress-mbr-touchkey.c:150-152` | **可见** |
| 0.789503 | `samsung-pwm ... failed to get timer base clk` | `dev_err`，`drivers/pwm/pwm-samsung.c:576` | 可见 |

⇒ 0.389947 与 0.702651 之间，p412 **一条 KERN_ERR 都没有**。所以更硬的上界是 **T < 0.702651s**（比 0.79 收紧 87ms），窗口 **(0.389947, 0.702651)**。这与 lead 给的 0.79 不冲突，只是更紧；同时**顺带排除 0.70–0.79s 整段**（pwm / genpd / clk_disable_unused 全在这个被排除的区间里）。

### 1. `genpd_provider_sync_state()` 的调用时机 —— 时序上不可能，排除

**它挂在两个 initcall 上，都晚于全部 `device_initcall`：**

```c
// drivers/base/core.c:1296-1301
static int sync_state_resume_initcall(void)
{
	device_links_supplier_sync_state_resume();
	return 0;
}
late_initcall(sync_state_resume_initcall);          /* level 7  */
```
```c
// drivers/of/platform.c:606-611
static int __init of_platform_sync_state_init(void)
{
	device_links_supplier_sync_state_resume();
	return 0;
}
late_initcall_sync(of_platform_sync_state_init);    /* level 7s */
```
真正执行 `driver->sync_state` 的是 `dev_sync_state()`（`drivers/base/core.c:1246-1258` `device_links_flush_sync_list()`），只在上面两个 `sync_state_resume` 里被 `__device_links_queue_sync_state()` 排出。

**p412 实测 7/7s 段的位置：**
```
[0.790217] PM: genpd: Not disabling unused power domains     ← genpd_power_off_unused (7s)
[0.795720] clk: Not disabling unused clocks                  ← clk_disable_unused      (7s)
```
7 段与 7s 段是紧邻的（p412 前一条 device_initcall 级输出是 0.772761 的 X.509）。⇒ **`sync_state` 最早也在 ≈0.78s**，比窗口上界 0.702651s 还晚 80ms，更远晚于 panfrost probe。

**就算它跑了，也断不了电：**
```c
// drivers/pmdomain/core.c:3842-3847
	case GENPD_SYNC_STATE_SIMPLE:
		genpd_lock(genpd);
		genpd->stay_on = false;
		genpd_power_off(genpd, false, 0);      ← 门口第一道闸
		genpd_unlock(genpd);
```
```c
// drivers/pmdomain/core.c:1013-1019
	if (!genpd_status_on_unlocked(genpd) || genpd->prepared_count > 0 ||
	    genpd_is_always_on(genpd) || genpd_is_rpm_always_on(genpd) ||
	    genpd->stay_on || atomic_read(&genpd->sd_count) > 0)
		return;                                 ← GENPD_FLAG_ALWAYS_ON 在这里挡住
```

**时序判断（明确回答"断电在前还是 probe 在后"）：断电只可能在后，且不可能发生。**
- panfrost 首次碰 G3D 是 **0.3985s**（p412 实测 `panfrost 14ac0000.gpu: clock rate = 266000000`）；
- 最早可能的 G3D 断电时刻是 **≈0.78s**，且被 `ALWAYS_ON` 挡；
- ⇒ 「先断电、再被 panfrost 访问」这条链**时间上是倒的，不成立**。

**顺带一条仍要保留的风险**（不是本次死因，但别删）：DTB 里 `power-domains` 属性 **0 个**（见第 3 条）⇒ `pd_g3d.device_count == 0`。若没有 `GENPD_FLAG_ALWAYS_ON`，`genpd_power_off` 在 0.78s 首轮就允许关掉 G3D；那时唯一还在跑的是 UFS/用户态，下一次 panfrost resume 就会 SError（即 p207 形态）。所以 `exynos7420_g3d_cfg.always_on` 必须留着，但它**与 0.4s 的死点无关**。

### 2. `exynos_sysmmu_irq()` —— 从 #1 降级为**排除**

**(a) 中断在什么条件下才来。** DTB 硬数据（`g9209-inst-build/.../exynos7420-zeroflte.dtb` 反编译）：
```
sysmmu@13a00000 { interrupts = <0x00 0xb0 0x04>; ... };   /* SPI 176, flags=0x4 = LEVEL_HIGH */
sysmmu@13a10000 { interrupts = <0x00 0xb3 0x04>; ... };   /* SPI 179, LEVEL_HIGH */
```
电平高有效。要它触发，SYSMMU 的 IRQ 输出必须**被拉高**，条件是 `INT_CONTROL` 使能了某类事件且 `INT_STATUS` 里有对应位（fault / security violation）。

**(b) 窗口内不可能"新"产生一条。** 两种情形都不成立：
- *残留 pending*：若 S-Boot 已把某位置起，线路在 `devm_request_irq()`（`exynos-iommu.c:845`）**武装的那一刻**就是高电平 ⇒ 中断在 **0.389947s 的微秒级**发生，而不是 +400ms。无法解释延迟。
- *新 fault*：需要 DECON 的访问落到未映射地址。窗口内 DECON **完全没被 Linux 触碰**——`decon@13930000` 在 DTB 里 `status="okay"`，但 `CONFIG_DRM_EXYNOS=m`，`System.map` 的 initcall 表里没有 exynos_drm；p412 实测 `IOMMU: of_xlate master=13930000.decon` 发生在 **3.025320s**（模块加载），窗口内根本没有 master 参与。S-Boot 的页表与扫描地址不变 ⇒ **不可能产生新 fault**。

**(c) handler 的 MMIO 在窗口内是可访问的。** handler 第一条是 `itype = __ffs(readl(SYSMMU_REG(data, int_status)))`，即 `readl(0x13a00060)`（`exynos-iommu.c:634`，`sysmmu_v5_variant.int_status = 0x60`，`:396`）。而 `CMU_DISP(0x13AD0000)` 在 `of_clk_init()` 阶段被 `samsung_clk_save()` 成功读过（第 4 条）⇒ **DISP 电源域在窗口内是上电的**；S-Boot 让 SYSMMU 在跑，其 gate 也是开的（唯一能关它的 `clk_disable_unused` 在 0.7957s）⇒ 0x13a00060 可读，handler 挂不住。

**(d) 最强反证：p412 在更早的位置跑了完全相同的序列并活下来。**
```
[0.354427] IOMMU: init enter
[0.354587] IOMMU: probe 13a00000.sysmmu: fixed version 6.0, no register read
[0.354694] IOMMU: probe 13a00000.sysmmu iommu_device_register ret=0
[0.354910] IOMMU: probe 13a10000.sysmmu iommu_device_register ret=0
[0.354969] IOMMU: platform_driver_register ret=0     ← p412 的同一行，比 7.4 早 35ms
```
7.4 的同一行在 0.389947s。同一份 `exynos-iommu.c`、同一份 DTB、同样的 `request_irq` 与同样的 0 MMIO probe，p412 从 0.3549s 一路跑到用户态。

**判定：排除。** 唯一残留的假想（"S-Boot 把 SYSMMU 的 ACLK 关着却让线路 asserted"）物理上说不通——输出逻辑没有时钟就产生不了电平。一行证伪实验见第 5 节 E-C。

### 3. DTB 硬核对（`g9209-inst-build/arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dtb`）

`dtc -I dtb -O dts` 反编译后逐条核对，`7.4-sorted.dts` 结论一致：

```dts
power-domain@105c4100 {                       /* G3D */
	compatible = "samsung,exynos7420-g3d-pd", "samsung,exynos5433-pd";
	reg = <0x105c4100 0x20>;
	#power-domain-cells = <0x00>;
	label = "G3D";
	status = "okay";                          /* ← 会 probe */
};

power-domain@105c4080 {                       /* DISP */
	compatible = "samsung,exynos7420-pd";
	reg = <0x105c4080 0x20>;
	#power-domain-cells = <0x00>;
	label = "DISP";
	status = "disabled";                      /* ← 不 probe */
};
```
```
$ grep -c "power-domains"  exynos7420-zeroflte.dts(反编译)   → 0
$ grep -c "power-domains"  7.4-sorted.dts                    → 0
```

即：**整棵 DTB 里没有任何设备节点带 `power-domains` 属性**（`gpu@14ac0000` 的 `power-domains` 已被 `/delete-property/` 删掉，见 `exynos7420-zeroflte.dts:1357`）。

**这条决定了 `exynos_pd_power_on/off` 的调用面：**

| 域 | `exynos_pd_probe()` | genpd 注册 | `power_on` 可达？ | `power_off` 可达？ |
|---|---|---|---|---|
| DISP (`0x105c4080`) | **不执行**（status=disabled） | 无 | **永不**（且无消费者） | **永不** |
| G3D (`0x105c4100`) | 执行 | 有，`ALWAYS_ON` | **永不**（`device_count==0`，没有消费者可 attach） | 仅 `genpd_power_off_unused`/`sync_state`（≈0.78s），且被 `ALWAYS_ON` 挡 |

⇒ **本文正文 C1–C5 五条 `[致命]` 全部确认为休眠死代码；并且整个审计范围内没有任何代码路径能在 0.39–0.70s 写 `0x105c408x` / `0x105c410x`。**

### 4. `of_clk_init` 阶段读 CMU 的推理 —— 成立，并给出两条新推论

**时序链（源码硬证据）：**
```c
// init/main.c:1221
	time_init();                    /* ← of_clk_init 在这里面 */
// init/main.c:1249
	console_init();                 /* ← 在 time_init 之后 28 行 */
```
```c
// arch/arm64/kernel/time.c:63-65
	of_clk_init(NULL);
	dsh_probe_c(41);		/* ★★★ of_clk_init 返回（时钟驱动探测完成）*/
```
```c
// drivers/clk/samsung/clk.c:24-36  —— 注册时确实逐条 readl
void samsung_clk_save(void __iomem *base, struct regmap *regmap,
		      struct samsung_clk_reg_dump *rd, unsigned int num_regs)
{
	for (; num_regs > 0; --num_regs, ++rd) {
		if (base)
			rd->value = readl(base + rd->offset);      /* ← 真实总线读 */
```
（调用点 `drivers/clk/samsung/clk.c:397`，在 `samsung_clk_register_*` 路径上。）

**推理成立**：只要 0.389947s 还有输出，就证明 `clk_regs` 里所有 CMU 窗口都读通了。DTB 里 `status="okay"` 的 CMU 及其被扫的偏移：

| CMU | PA | 首个可疑偏移 | 结论 |
|---|---|---|---|
| `clock-controller@13ad0000` (DISP) | `0x13AD0000` | `0x0800/0x0804/0x0808/0x0904/0x0908`（14 条） | **读通** |
| `clock-controller@14aa0000` (G3D) | `0x14AA0000` | `PLL_CON0 0x0100`、`MUX_SEL_G3D 0x0200`（6 条） | **读通** |
| `clock-controller@105d0000` (TOP0) | `0x105D0000` | `0x0220/0x0620/0x080C/0x0A20`（新增 4 条） | **读通** |
| `@10570000` TOPC / `@14c80000` PERIC1 / `@10040000` PERIS / `@10e90000` FSYS0 / `@156e0000` FSYS1 | — | — | 读通 |
| `@11800000` ATLAS / `@11900000` APOLLO | — | `PLL_CON0 0x0100`（`clk_hw_get_rate()` 触发） | 读通 |
| `@114c0000` AUD | `0x114C0000` | — | DTB 里竟也是 `okay`（见下） |

**推论 A**：**DISP 电源域在 ~0.05s 就已是上电状态**（否则 `0x13AD0000` 的 14 次读早挂了，连 console 都注册不了）。而第 3 条证明窗口内没人能关它 ⇒ **DISP 内所有 IP 寄存器（含两个 SYSMMU）在整个窗口内可访问**。这条同时否掉了第 2 条的 IRQ handler，也再次确认 C1–C5 是"休眠死代码"而非"已触发死因"。

**推论 B**：`CMU_G3D` 在 ~0.05s 可读 ⇒ **G3D 电源域当时上电**，且窗口内没人能关它。

**"有没有别的 CMU 窗口在窗口期内才第一次被访问"——没有。** 逐条排查：

1. 全部 `status="okay"` 的 CMU 都已在 `of_clk_init` 被 `samsung_clk_save()` 扫过（上表）。
2. **`CMU_VPP(0x13ED0000)` 在 DTB 里连 `clock-controller` 节点都没有**，也没有任何驱动 ⇒ 永远不会被读；唯一会碰它的是 `exynos7420_disp_pre[2]`，而 DISP pd 是 disabled ⇒ **死代码**。
3. 窗口内唯一"首次**写**"CMU 的路径是 panfrost：
   ```c
   // drivers/gpu/drm/panfrost/panfrost_device.c:76-129  panfrost_clk_init()
   	rate = clk_get_rate(pfdev->clock);          /* 读 CMU_G3D，已扫过，安全 */
   ...
   	err = panfrost_clks_enable(pfdev, true);    /* :121 */
   // → clk_prepare_enable(clock)  → 写 CMU_G3D 0x14AA0800 bit0
   // → clk_prepare_enable(bus_clock) → 写 CMU_G3D 0x14AA0900 bit0
   ```
   ```c
   // drivers/gpu/drm/panfrost/panfrost_devfreq.c:162-210  panfrost_g3d_ramp_init()
   	dev_info(dev, "G3D safe ramp ready: pll=%lu Hz core=%lu Hz safe=%lu Hz\n", ...);
   ```
   注意它**只做 `clk_get_rate`（读 `MUX_SEL_G3D 0x14AA0200`、`DIV_G3D 0x14AA0600`、`PLL_CON0 0x14AA0100`），不做 `clk_set_rate`** —— DTB 里 `gpu` 节点没有 `samsung,g3d-fixed-rate-hz`，p412 日志也印证：只有 `G3D safe ramp ready`，**没有** `G3D fixed rate applied`。所以 G3D 的 PLL 在窗口内**不会被写**（`clk_set_rate` 那条路径要等用户态 `gpu-freq-max.service`，在 3s 之后）。
   ⇒ 窗口内对 CMU_G3D 的首次写只有**两个本来就该是 1 的 gate 使能位**，块已上电、可读 ⇒ 不构成挂死。
4. `panfrost_device_reset()`（`panfrost_device.c:510-514`）→ `panfrost_gpu_soft_reset()`（`panfrost_gpu.c:62-95`）是窗口内**第一次写 GPU SFR（`0x14AC0000`+）**：
   ```c
   	gpu_write(pfdev, GPU_INT_MASK, 0);
   	gpu_write(pfdev, GPU_INT_CLEAR, GPU_IRQ_RESET_COMPLETED);
   	gpu_write(pfdev, GPU_CMD, GPU_CMD_SOFT_RESET);
   	ret = readl_relaxed_poll_timeout(pfdev->iomem + GPU_INT_RAWSTAT,
   					 val, val & GPU_IRQ_RESET_COMPLETED, 10, 10000);
   	if (ret)
   		dev_err(pfdev->base.dev, "gpu soft reset timed out, attempting hard reset\n");
   ```
   **这里有个很好的判别器**：轮询是**有界**的（10us × 10000 = 10ms），失败会打 `dev_err`（loglevel=4 可见）。所以「G3D 上电但 GPU 未响应」会打出 `gpu soft reset timed out` 上屏 —— 实测没有这条。⇒ 只有两种情况：panfrost 顺利通过，**或**第一条 `gpu_write` 就把 AXI 卡住（静默）。而第 1/3 条已证明窗口内没人关 G3D ⇒ 前者。
5. 顺带记录一条**不属于本次审计但正好在边界上**的 6.6→7.4 差异：p412 在 `0.355179`（紧接 IOMMU 那行之后 0.2ms）打
   `[drm] G9209 fused XRGB8888-to-ARGB8888 framebuffer copy enabled`
   —— 这是 6.6 树里的 `drivers/gpu/drm/tiny/simpledrm-g9209-copy.h` 补丁（`linux7420/linux-6.6/drivers/gpu/drm/tiny/simpledrm.c:764`）。**7.4 移植树没有这个补丁**（`drivers/gpu/drm/sysfb/simpledrm.c` 与上游逐字节相同）。少做一件事不会挂死，但它说明 7.4 在窗口起点处走的是**另一条**代码路径，建议交给 DRM 审计核对 simpledrm/fbdev 交接。

### 5. 修正后的候选排序

判据统一为"**内核有没有跑到用户态**"（见下方实验设计）。"窗口内具体 MMIO"列只列**真正会执行**的行。

| 排名 | 候选 | 窗口内具体 MMIO（文件:行号） | 判定 | 排除依据 |
|---|---|---|---|---|
| — | genpd 断电 G3D → panfrost 撞死 | 无（最早 0.78s，被 `core.c:1017` 挡） | **排除** | 第 1 条：时序倒置 |
| — | `clk_disable_unused` 关 DISP SYSMMU gate | 无（0.795720s） | **排除** | 第 0 条：p412 实测在窗口外 |
| — | `exynos_pd_power_on/off`（DISP） | 无（`pd_disp` disabled） | **排除** | 第 3 条：DTB 硬证据 |
| — | `exynos_sysmmu_irq` 读 `0x13a00060` | `exynos-iommu.c:634`（仅当中断到来时） | **排除** | 第 2 条 (b)(c)(d) |
| — | `of_clk_init` 扫 CMU 时挂死 | `clk.c:24-36` × 各 CMU | **排除** | 第 4 条：0.389s 有输出即证明读通 |
| **1** | **panfrost 首次写 G3D SFR**：`0x14AA0800/0900` → `0x14AC0000`+ | `panfrost_device.c:121` → `panfrost_gpu.c:67-71`（0.3985s） | **唯一残留（低）** | 只能由"S-Boot 交给内核时的 G3D 已是半死状态"（PMU 位=on 但 VDD_G3D/CMU_G3D 实际未起）解释；这不是本审计范围内的代码错误。判别实验 E-A |
| **2** | **0.410–0.697s 的 brcmfmac/PCIe 段**（占窗口 0.31s 中的 0.29s） | PCIe DBI/ELBI、PHY、config space、firmware DMA（`drivers/pci/controller/dwc/pci-exynos7420.c` 等） | **范围外，建议外派** | 窗口内最重的 MMIO 段，且是 DSH 新增驱动；本审计未覆盖 |

**结论：审计范围内的候选已被清空。** 若 E-A 否掉 panfrost，剩下的时间几乎全在 PCIe/brcmfmac 段，必须交给 PCIe/WiFi 审计（`pci-exynos7420.c` 的 clocks/power-domain/reset、`phy` 的 `clk_bulk`、`brcmfmac` 的 firmware DMA），并把 6.6→7.4 的内核核心差异（PCIe 枚举、`dwc` 版本、`IORESOURCE` 窗口）一起过一遍。

### 6. 实验设计（唯一判据：内核有没有跑到用户态）

> 判据不要用"屏幕有没有新行"（`dev_info` 全被 `loglevel=4` 压掉，会误判）。用下面任一条**确定能上屏**的 pr_emerg，或用户态落地。

**E-0（一次性，性价比最高）：把 `initcall_debug` 真正打开。**
本板 `CONFIG_CMDLINE_FROM_BOOTLOADER=y`、`CONFIG_CMDLINE_FORCE` 未设 ⇒ `configs/g9209-7.4-rc5.config:603` 里的 `clk_ignore_unused pd_ignore_unused` **根本不生效**，唯一的命令行来源是 uniLoader 写的 `/chosen/bootargs`。所以必须：
- 改 uniLoader 的 bootargs 加 `initcall_debug loglevel=8`（或临时 `CONFIG_CMDLINE_FORCE=y`），然后照常 `dmesg`；
- `initcall_debug` 会用 `pr_debug` 逐条打 `calling <fn>+0x0/0x...` 与 `initcall <fn> returned 0 after N usecs`。**最后一个 "calling" 没有对应 "returned" 的函数就是死点**，一次刷机直接定位。

**E-A：panfrost/G3D 二分（改 DTB，不改内核）。**
在 `exynos7420-zeroflte.dts` 里 `&{/soc@0/gpu@14ac0000} { status = "disabled"; };`，重新打包 BOOT。
- 判据：`kernel_init()` 之前那条 pr_emerg 是否出现（见 E-B）。
- 若"禁用 GPU 就能过 0.39–0.70" ⇒ 锁定 panfrost/G3D 状态假设，转去查 VDD_G3D（BUCK6）与 CMU_G3D 在 S-Boot 交接时的真实状态。
- 若仍死 ⇒ panfrost 无罪，直接跳到 E-D。

**E-B：在窗口终点打一条一定上屏的标记。**
`init/main.c` `kernel_init_freeable()` 末尾（`prepare_namespace()` 之后）加
```c
	pr_emerg("DSH: entering userspace\n");
```
这是 KERN_EMERG(0)，`loglevel=4` 必上屏，而且是"内核已跑完全部 initcall"的唯一确定判据。
- 出现但 SSH 不回来 ⇒ 死因在 initramfs 之后，与本审计无关。
- 不出现 ⇒ 死因在 initcall 阶段，回到 E-0。

**E-C：`exynos_sysmmu_irq` 的一行证伪（即使已排除，成本极低）。**
`exynos-iommu.c:845` 的 `devm_request_irq()` 之后紧跟
```c
	disable_irq(irq);      /* 临时：只注册不使能 */
```
能过窗口即说明是它；不能过则彻底结案。

**E-D：brcmfmac/PCIe 二分（范围外，建议由 PCIe 审计执行）。**
三档，从便宜到贵：
1. `&{/soc@0/pcie@...} { status = "disabled"; };`（DTB 级，不改内核）；
2. brcmfmac 不加载（initramfs 里不放 `.bin`/不放模块）——注意 p412 的 firmware 是**从 0.523s 开始**加载的，正好在窗口内；
3. 在 `pci-exynos7420.c` 的 probe 里逐段加 `pr_emerg`（`clk_bulk_prepare_enable` 前后、`dwc` 初始化前后、`config space` 首次访问前后）。

**E-E：确认 G3D/DISP 电源域在交接时刻的真实状态（只读，安全）。**
在 `exynos_pd_probe()` 的 `:302` 之后加
```c
	/* 注意必须用 pr_emerg：loglevel=4 下 pr_warn 也不上屏 */
	pr_emerg("PD %s on=%#x status=%#x\n", pd->pd.name, on,
		 readl_relaxed(pd->base + 0x4));
```
这一步同时给出 G3D 的 `on` 值（`on == 0xf` ⇒ `ALWAYS_ON` 只是冗余保险；`on == 0` ⇒ C7 的非法组合成立，panfrost 那次 resume 会跑残缺的 `power_on`），是判断 C6/C7 还需不需要修的唯一依据。DISP 那行不会打印（`pd_disp` disabled），这本身又是一条对第 3 条的现场确认。

---

**后续：修正版移植补丁清单、7.4 语义漂移全表与无真机验证计划见 [`C-plan.md`](C-plan.md)（`audit/patches/0002…0005`）。本文 C1–C5 的定位不变，但已被确认**不阻塞启动**（`pd_disp` 为 `disabled`），且新的真机证据表明本次失败的真正原因是 PID 1 退出而非 AXI 挂死，见 `C-plan.md` §0/§1。**
