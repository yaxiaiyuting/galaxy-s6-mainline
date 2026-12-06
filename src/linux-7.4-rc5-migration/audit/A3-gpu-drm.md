# A3 — GPU / DRM 内核源码审计（G9209 / Exynos7420 / Mali-T760 MP8）

审计对象：`boot-g9209-7.4-rc5-gpu-clock-test.img` 真机首次试刷即静默死机（最后可见行
`[0.389947] IOMMU: platform_driver_register ret=0`）。
基线：`linux-7.4-rc5-vanilla`（净上游）、`linux-7.4-rc5-g9209`（移植）、
`linux-7.4-rc5-g9209-gpu-test`（实际刷入的实验树）、`linux7420/linux-6.6`（p412，可跑）。
全程只读，未修改任何源码，未接触真机。

---

## 结论摘要

| # | 议题 | 判定 | 一句话结论 |
| --- | --- | --- | --- |
| 1 | 7.4 Panfrost power 模型 / `GPU_PM_RT` | **[致命]** | 7.4 的 probe **只 `clk_prepare()` 不 `clk_prepare_enable()`**（6.6 是 enable）；`GPU_PM_RT` 只作用于 runtime suspend/resume，probe 阶段没有任何一处把 core/bus 时钟真正打开。域由 `GENPD_FLAG_ALWAYS_ON` 保活、时钟却没人开——正是"域在上电、时钟关断"的 AXI 挂死状态。 |
| 2 | 移植新增的 G3D 变频序列 | **[可疑]** | 死亡镜像里 `samsung,g3d-fixed-rate-hz` 被注释掉，probe 阶段**不会**执行 `set_parent → set_rate → set_parent`，这条不是本次死因；但 `set_rate` 有 3 个实质缺陷（`clk_get_rate` 假校验、`clk_round_rate` 在带表 PLL 上必然相等、GATE 策略被禁后 `runtime_suspend` 仍是第二条关时钟路径）。 |
| 3 | `panfrost_devfreq_init/_target` 的 OPP 引用计数 | **[无问题]**（前提纠正） | 上游 7.4 本来就同时有 `dev_pm_opp_put()`（`panfrost_devfreq.c:187` 与 `:199`）；移植版**没有**新增任何 put。无 double-put、无 use-after-put、无泄漏。任务描述里的"移植版加的 put"与源码不符。 |
| 4 | DTB 里 gpu 节点 | **[无问题]** | 五路 clock id 全部正确（`aclk_g3d`/`pclk_sysreg_g3d`/`mout_aclk_g3d_400`/`fout_g3d_pll` + `fin_pll`=24 MHz）；`mali-supply` 指向本树内的 `regulator-gpu-vdd`；OPP 表**有** 700 MHz。但 **`power-domains` 被 `/delete-property/` 删掉了**，pd_g3d 对这个设备不存在——任务描述里的"GPU 挂在 pd-g3d 上"在成品 DTB 里不成立。 |
| 5 | DECON / TE 路径 | **[致命]**（独立于 GPU） | `decon_ctx_initialize()` → `decon_clear_channels()` 在**没有 `pm_runtime_get`** 的情况下 `readl(WINCON(win))`；DECON 的 clock 只在 `exynos7_decon_resume()` 里打开。而 `pd_disp` 没有 `GENPD_FLAG_ALWAYS_ON` 且无消费者 → `genpd_power_off_unused()` 会把它断电。 |
| 6 | `exynos_drm_dma.c` / probe 时序 | **[可疑]** | IOMMU 域缺失时 `-EPROBE_DEFER` 的改动在 7.4 上仍然成立且变更要紧（`aperture_remove_all_conflicting_devices()` 在 `drm_dev_alloc()` 之前就把 simpledrm 拆了）；`exynos_iommu_map_identity()` 只在 `atomic_enable` 里调用，晚于 `component_bind_all()` 的 `readl()`。 |
| 7 | initcall 顺序 | **[关键]** | 6 个 initcall 里**只有 `panfrost_driver_init` 会同步 probe 到 SoC 外设寄存器**。DSIM 在本 DTB 里没有任何设备节点（`samsung-dsim` 永不 probe）；simpledrm 只碰 DRAM 里的 `/chosen/framebuffer`。 |
| 8 | 两版镜像差异 | **[致命]** | 差异不足以"证明"死亡可归因于 GPU 实验，但**足以复现**：唯一的行为差异是 DTB compatible 选中 `default_pm_rt_data`；代码差异只有 `panfrost_g3d_strategy_set` +0x18 字节（仅 debugfs 可达）。真正共同根因在 **7.4 上游把 probe 的 `clk_prepare_enable` 改成了 `clk_prepare`**，两份镜像都吃这一刀。 |
| 9 | 证伪设计 | — | 见文末 5 组实验；第 0 组零成本、不需要重刷：读 `dsh_marker`。 |

**一句话根因（最可能）**：
`drivers/gpu/drm/panfrost/panfrost_device.c:90,105` 只 `clk_prepare()`，
而 6.6 的同一函数是 `clk_prepare_enable()`（`linux-6.6/.../panfrost_device.c:51,67`）。
于是 7.4 的 probe 在 **GPU core/bus 时钟从未被本驱动打开**的状态下去写
`GPU_INT_MASK`(0x14AC0028)、轮询 `GPU_INT_RAWSTAT`(0x14AC0020)
（`panfrost_gpu.c:67,72-74`）。本 SoC 对未开时钟的 IP 访问不 fault，直接挂死 AXI，
CPU 静默卡死 —— 与"无 panic、无栈、SSH 不回"完全一致，且发生在 0.389947 之后
的 panfrost probe 窗口内（6.6 同一位置在 0.398）。

---

## 逐条回答

### 1. 7.4 的 Panfrost power 模型

#### 1.1 `pm_features` 三位各做什么

`drivers/gpu/drm/panfrost/panfrost_device.h:42-50`：

```c
 * @GPU_PM_CLK_DIS:  Allow disabling clocks during system suspend
 * @GPU_PM_VREG_OFF: Allow turning off regulators during system suspend
 * @GPU_PM_RT: Allow disabling clocks and asserting the reset control during
 *  system runtime suspend
enum {
	GPU_PM_CLK_DIS,
	GPU_PM_VREG_OFF,
	GPU_PM_RT
};
```

只有 `GPU_PM_RT` 影响 **runtime**（autosuspend，50 ms）路径；另两位只影响
**系统睡眠**（`SYSTEM_SLEEP_PM_OPS`）。移植树 `panfrost_device.c` 与净上游
**逐字节相同**（`diff` 无输出），所以下面是上游 7.4 的行为：

`panfrost_device.c:526-547`：

```c
static int panfrost_device_runtime_resume(struct device *dev)
{
	if (pfdev->comp->pm_features & BIT(GPU_PM_RT)) {
		ret = reset_control_deassert(pfdev->rstc);      /* 532 */
		if (ret) return ret;
		ret = panfrost_clks_enable(pfdev, true);        /* 536 */
		if (ret) { reset_control_assert(pfdev->rstc); return ret; }
	}
	panfrost_device_reset(pfdev, true);                     /* 543 */
	panfrost_devfreq_resume(pfdev);
	return 0;
}
```

`panfrost_device.c:549-568`：

```c
static int panfrost_device_runtime_suspend(struct device *dev)
{
	if (!panfrost_jm_is_idle(pfdev)) return -EBUSY;          /* 553 ← 读 JM 寄存器 */
	panfrost_devfreq_suspend(pfdev);
	panfrost_jm_suspend_irq(pfdev);
	panfrost_mmu_suspend_irq(pfdev);
	panfrost_gpu_suspend_irq(pfdev);
	panfrost_gpu_power_off(pfdev);                          /* 560 ← 写 GPU_POWER */
	if (pfdev->comp->pm_features & BIT(GPU_PM_RT)) {
		panfrost_clks_disable(pfdev, true);                /* 563 ← 关 core+bus */
		reset_control_assert(pfdev->rstc);                 /* 564 ← 本板无 resets，空操作 */
	}
	return 0;
}
```

`panfrost_device.c:570-623`（系统睡眠）：`GPU_PM_VREG_OFF` → `dev_pm_opp_set_opp()/NULL`；
`GPU_PM_CLK_DIS` → `panfrost_clks_enable(false)` / `clks_disable(false)`，**不含 reset**。

`panfrost_device.c:40-74` 是 enable/disable 的唯一实现：

```c
static int panfrost_clks_enable(struct panfrost_device *pfdev, bool on_resume)
{
	err = clk_prepare_enable(pfdev->clock);          /* 44 */
	err = clk_prepare_enable(pfdev->bus_clock);      /* 48 */
	if (on_resume) err = clk_prepare_enable(pfdev->bus_ace_clock);  /* 53 */
	...
}
static void panfrost_clks_disable(struct panfrost_device *pfdev, bool on_suspend)
{
	if (on_suspend) clk_disable_unprepare(pfdev->bus_ace_clock);  /* 71 */
	clk_disable_unprepare(pfdev->bus_clock);                      /* 72 */
	clk_disable_unprepare(pfdev->clock);                          /* 73 */
}
```

#### 1.2 probe 里到底有没有 `clk_disable_unprepare` / `reset_control_assert`？

**没有。** probe 路径是 `panfrost_probe → panfrost_device_init`：

`panfrost_device.c:280-312`：

```c
	err = panfrost_reset_init(pfdev);      /* 280  → reset_control_deassert */
	err = panfrost_clk_init(pfdev);        /* 286  → 只有 clk_prepare！ */
	err = panfrost_devfreq_init(pfdev);    /* 292  → 此时 OPP/regulator 才起来 */
	...
	pfdev->iomem = devm_platform_ioremap_resource(...);   /* 306 */
	err = panfrost_gpu_init(pfdev);        /* 312  → 第一次碰 0x14AC0000 */
```

`panfrost_device.c:76-108`：

```c
	rate = clk_get_rate(pfdev->clock);
	dev_info(pfdev->base.dev, "clock rate = %lu\n", rate);   /* 88 — dev_info，loglevel=4 看不见 */
	err = clk_prepare(pfdev->clock);                          /* 90  ★ 只是 prepare */
	...
	if (pfdev->bus_clock) {
		rate = clk_get_rate(pfdev->bus_clock);
		dev_info(pfdev->base.dev, "bus_clock rate = %lu\n", rate);  /* 103 */
		err = clk_prepare(pfdev->bus_clock);                  /* 105 ★ 只是 prepare */
	}
```

`panfrost_device.c:338-353` 明确说明 probe 期间**没有走 runtime_resume**：

```c
	/* The reason we must manually set the PM status and usage counter is
	 * we have just powered the device up but did not go through the PM
	 * runtime resume callback, so we need to update these ourselves. */
	pm_runtime_get_noresume(pfdev->base.dev);       /* 338 */
	pm_runtime_set_active(pfdev->base.dev);         /* 339 ← 直接标记 active */
	pm_runtime_enable(pfdev->base.dev);             /* 341 */
	...
	err = drm_dev_register(&pfdev->base, 0);        /* 349 */
	pm_runtime_put_autosuspend(pfdev->base.dev);    /* 353 → 50ms 后第一次 suspend */
```

**结论**：`default_pm_rt_data`（`GPU_PM_RT`）在 probe 与第一次 suspend 之前的
**任何时刻都不会调用 `clk_prepare_enable()`**。7.4 的 probe 完全依赖
"bootloader 把 GPU 时钟开着"。`reset_control_assert()` 在本板是空操作——
成品 DTB 的 gpu 节点**没有 `resets` 属性**（见 §4），
`devm_reset_control_array_get_optional_exclusive()` 返回空，`reset_control_assert(NULL)` 直接返回 0。

> **【已作废，见文末「更正：panfrost 时钟使能结论作废」】** 本小节结论基于漏读
> `panfrost_device.c:121` 的 `panfrost_clks_enable(pfdev, true)`，保留原文仅供追溯。

#### 1.3 与 6.6 的对照（这是本次审计最关键的一条）

`linux7420/linux-6.6/drivers/gpu/drm/panfrost/panfrost_device.c:44-70`：

```c
	err = clk_prepare_enable(pfdev->clock);      /* 51  ★ 6.6 是 prepare_ENABLE */
	...
		err = clk_prepare_enable(pfdev->bus_clock);  /* 67 ★ */
```

6.6 的 `panfrost_device.c` 里**根本没有 `clks_disable()` 这个函数，也没有任何
runtime PM 回调，`panfrost_device.h` 里连 `GPU_PM_*` 枚举都不存在**
（`clk_disable_unprepare` 只出现在 `clk_init` 的错误回滚路径 `:75,82,83`）。
也就是说 p412 上 `aclk_g3d` 在整个开机期间被 panfrost 一直 enable，
这正是交接文档里"`aclk_g3d`、`pclk_sysreg_g3d`、`fout_g3d_pll` 使能计数均为 1"的来源
（PLL 的 enable 是从 gate 的父链 `clk_core_enable(core->parent)` 带上去的，
`clk.c:14-15`）。

7.4 把这一步移进了 runtime PM 回调，probe 只剩 `clk_prepare`。**这是两条内核之间
唯一与"GPU 时钟是否被打开"有关的差异**，也是 p412 能跑、7.4 在 panfrost probe
窗口里静默死的直接解释。

#### 1.4 和 `pd-g3d` 的 `GENPD_FLAG_ALWAYS_ON` 组合推演

先纠正一个事实：**成品 DTB 里 gpu 节点没有 `power-domains`**。

`arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dts:1357`：

```c
	/delete-property/ power-domains;
```

反编译两份出厂 DTB 确认（`/tmp/a3/{base,gpu}.dts`）：

```
gpu@14ac0000 {
	compatible = "samsung,exynos7420-mali", "arm,mali-t760";
	reg = <0x14ac0000 0x5000>;
	interrupts = ...;
	clock-names = "core", "bus", "g3d-mux", "g3d-pll", "g3d-safe";
	clocks = <0x46 0x05 0x46 0x06 0x46 0x02 0x46 0x01 0x12>;
	status = "okay";
	operating-points-v2 = <0x47>;
	mali-supply = <0x48>;
};
```

没有 `power-domains`、没有 `resets`。所以 panfrost 与 pd_g3d 之间**不存在 device link**，
`panfrost_pm_domain_init()`（`panfrost_device.c:201-215`）因为 `num_domains < 2`
直接 `return 0`。pd_g3d 只是靠 `GENPD_FLAG_ALWAYS_ON`
（`drivers/pmdomain/samsung/exynos-pm-domains.c:315-320`）自己**保活**，
从 bootloader 留下的"on"状态开始，永不 power-off。

于是状态组合是：

* **域**：on（ALWAYS_ON，无人管）；
* **时钟**：7.4 probe 期间**没人 enable**；bootloader 若留了 on 就碰巧能用，
  若留了 off 就没有任何东西能补救。

问题的要害是：**"域 on + 时钟 off"这个组合在本 SoC 上等于 AXI 挂死**，
而 7.4 的 panfrost probe 正好在这个组合下做第一次寄存器访问：

`panfrost_gpu.c:62-95`（probe 的第一处物理访问）：

```c
int panfrost_gpu_soft_reset(struct panfrost_device *pfdev)
{
	gpu_write(pfdev, GPU_INT_MASK, 0);                       /* 67 → 0x14AC0028 写 */
	gpu_write(pfdev, GPU_INT_CLEAR, GPU_IRQ_RESET_COMPLETED); /* 68 → 0x14AC0024 */
	clear_bit(PANFROST_COMP_BIT_GPU, pfdev->is_suspended);
	gpu_write(pfdev, GPU_CMD, GPU_CMD_SOFT_RESET);            /* 72 → 0x14AC0030 */
	ret = readl_relaxed_poll_timeout(pfdev->iomem + GPU_INT_RAWSTAT,  /* 73-74 → 0x14AC0020 轮询 */
		val, val & GPU_IRQ_RESET_COMPLETED, 10, 10000);
```

偏移见 `panfrost_regs.h:11,12,24,26,47`（`GPU_ID 0x00`、`GPU_L2_FEATURES 0x04`、
`GPU_INT_RAWSTAT 0x20`、`GPU_INT_MASK 0x28`、`GPU_CMD 0x30`）。
`panfrost_gpu_init_features()` 的第一条是 `gpu_read(GPU_L2_FEATURES)`（`panfrost_gpu.c:259`）。

**回答**：会挂死。而且是"写一个未开时钟的 APB 从设备"这种最坏形态——
写不会得到 SLVERR，总线直接停摆，`readl_relaxed_poll_timeout` 也不会超时返回。

另有一条只属于死亡镜像的次生问题：`panfrost_device.c:339` 用 `pm_runtime_set_active()`
把设备标记成 active，却没走过 `runtime_resume`，所以 `panfrost_clks_enable()` 从未被调用；
50 ms 后第一次 `runtime_suspend` 会执行 `clk_disable_unprepare(pfdev->clock)`
（`device.c:73`）。此时 CCF 里该 clock 的 `enable_count == 0`，
`clk_core_disable()` 会命中 `WARN(core->enable_count == 0, "%s already disabled")`
（`drivers/clk/clk.c`，`clk_core_disable` 第 8 行）并直接返回——**硬件不会被关，但会打印一条
KERN_WARNING（level 4，`loglevel=4` 上屏）带调用栈**。
（前提是这次 suspend 真的走到 `clks_disable`：若 `panfrost_jm_is_idle()` 返回 false，
`runtime_suspend` 会在 `:553` 直接 `-EBUSY` 返回，连 WARN 都不会有。
所以"没有 WARNING"是一条**弱**证据，只能和 §8.3 的时间窗证据合用。）

---

### 2. 移植新增的 G3D 变频代码

代码在 `linux-7.4-rc5-g9209/drivers/gpu/drm/panfrost/panfrost_devfreq.c`（612 行，
上游 288 行），整块由主移植补丁引入；GPU 实验补丁
（`patches/gpu/linux-7.4-rc5-g9209-runtime-clock-test.patch`）只加了
`strategy_set()` 里那 4 行 `-EOPNOTSUPP`。

#### 2.1 probe 阶段会不会执行这套序列？

`panfrost_devfreq.c:445` 在 `panfrost_devfreq_init()` 一开始就调用
`panfrost_g3d_ramp_init()`；后者的"应用固定频率"分支在 `:206-214`：

```c
	if (!device_property_read_u32(dev, "samsung,g3d-fixed-rate-hz", &fixed) &&
	    fixed) {
		ret = panfrost_g3d_set_rate(pfdev, fixed);       /* 208 */
```

而 DTS 里这一行是**注释掉的**：

`exynos7420-zeroflte.dts:1392`：

```c
	/* samsung,g3d-fixed-rate-hz = <700000000>; */
```

反编译成品 DTB 也没有该属性（gpu 节点只有 §1.4 列出的那些 properties）。

**结论**：probe 阶段**不会**执行 `set_parent → set_rate → set_parent`。
`ramp_init` 在 probe 里只做四件事：`devm_clk_get_optional()` ×3、
`clk_get_rate()` ×4（纯 CCF 缓存读，见 §2.4）、`mutex_init`、
`debugfs_create_dir`。**所以"probe 阶段就去改 PLL"这个假设不成立**，它不是本次死因。

另外注意顺序问题：`panfrost_g3d_ramp_init()` 在 `panfrost_devfreq_init():445`
被调用，而 `panfrost_iomem` 到 `:306` 才 ioremap、`panfrost_gpu_init()` 到 `:312` 才跑。
也就是说变频代码在 **GPU 内部还没上电、iomem 还没映射** 时就执行了。
如果把 `samsung,g3d-fixed-rate-hz` 打开，probe 会在 `panfrost_gpu_init()` **之前**
就去改 PLL——那是真正危险的顺序。当前注释掉是安全的，但这是一个随时会被"打开试试"引爆的雷。

#### 2.2 `clk_set_parent` 会不会把正在跑的 PLL 关掉？

不会，有两个层面的证据。

**(a) 树结构上没有共享**。`drivers/clk/samsung/clk-exynos7.c:1438-1483`：

```c
static const struct samsung_pll_clock g3d_pll_clks[] __initconst = {
	PLL(pll_1452x, CLK_FOUT_G3D_PLL, "fout_g3d_pll", "fin_pll", ...),   /* 1439 */
};
PNAME(mout_aclk_g3d_400_p) = { "fout_g3d_pll", "fin_pll" };               /* 1443 */
static const struct samsung_mux_clock g3d_mux_clks[] __initconst = {
	MUX_F(CLK_MOUT_ACLK_G3D_400, "mout_aclk_g3d_400", mout_aclk_g3d_400_p, /* 1450 */
	      MUX_SEL_G3D, 8, 1, CLK_SET_RATE_PARENT | CLK_SET_RATE_NO_REPARENT, 0),
};
static const struct samsung_gate_clock g3d_gate_clks[] __initconst = {
	GATE(CLK_ACLK_G3D, "aclk_g3d", "mout_aclk_g3d_400", ENABLE_ACLK_G3D, 0,
	     CLK_SET_RATE_PARENT, 0),                                          /* 1477 */
	GATE(CLK_PCLK_SYSREG_G3D, "pclk_sysreg_g3d", "div_pclk_g3d",
	     ENABLE_PCLK_G3D, 0, CLK_IGNORE_UNUSED, 0),                        /* 1479 */
```

`fout_g3d_pll` 的**唯一**子节点就是这把 mux；display 用的是另一颗
`fout_disp_pll`（同文件 CMU_DISP 段，`:1516` 起）。所以切 mux 不可能影响 display。

**(b) CCF 语义上不会关父时钟**。`drivers/clk/clk.c` 的
`clk_core_set_parent_nolock()` 全文（我逐行看过）只做：
`if (core->parent == parent) return 0;` → `clk_fetch_parent_index` →
`__clk_speculate_rates` → `__clk_set_parent`（mux 的 `set_parent` 写
`MUX_SEL_G3D` bit8）→ `__clk_recalc_rates`。**没有一次 `clk_core_disable()`/`clk_disable()`
对父时钟**。它也不会去 enable 新父。

顺带一个实现细节：`panfrost_devfreq.c:104-108` 的"自愈"分支

```c
	if (clk_get_rate(pfdevfreq->g3d_pll) == rate) {
		if (pfdevfreq->g3d_strategy == PANFROST_G3D_STRATEGY_MUX)
			clk_set_parent(pfdevfreq->g3d_mux, pfdevfreq->g3d_pll);   /* 107 */
		goto out;
	}
```

在 mux 已经指向 `g3d_pll` 时，`clk_core_set_parent_nolock()` 第 13-14 行
`if (core->parent == parent) return 0;` 直接返回，**寄存器一次都不会写**。
devfreq 第一次 target()（266 MHz → 266 MHz）走的就是这条路，因此
"devfreq 一启动就写 MUX_SEL_G3D"这个担心也不成立。

#### 2.3 `PANFROST_G3D_STRATEGY_GATE` 被禁后还有没有别的路径能关时钟？

**有，而且就在主线代码里。** 实验补丁在 gpu-test 树的
`panfrost_devfreq.c:257-259` 加了

```c
	/* Runtime PM owns the core clock enable reference on these GPUs. */
	if (val == PANFROST_G3D_STRATEGY_GATE &&
	    (pfdev->comp->pm_features & BIT(GPU_PM_RT)))
		return -EOPNOTSUPP;
```

这只能挡住 **debugfs 手工配置**。真正会关 `pfdev->clock` 的是
`panfrost_device_runtime_suspend()` 的 `GPU_PM_RT` 分支
（`panfrost_device.c:562-565` → `panfrost_clks_disable()` → `device.c:73`
`clk_disable_unprepare(pfdev->clock)`）。也就是说：
**`-EOPNOTSUPP` 挡掉的是最不容易触发的路径，放过了每次 autosuspend 都会走的那条。**

而且补丁注释自己承认了这一点（"Runtime PM owns the core clock enable reference"），
却在同一轮实验里把 `pm_features` 切成了 `GPU_PM_RT`——两个改动方向相反。

#### 2.4 `panfrost_g3d_set_rate()` 的三个实质缺陷（不影响本次死机，但会影响后续 700 MHz 验收）

1. **`clk_round_rate()` 只能挡住表外值**。`panfrost_devfreq.c:96-102` 用
   `clk_round_rate(g3d_pll, rate) != rate` 判断"PLL 支持该频点"。
   `samsung_pll35xx_clk_ops.determine_rate` = `samsung_pll_determine_rate`
   （`clk-pll.c:50-70`），语义是"取表里**不大于**请求值的最大档"（表按降序），
   所以 650 MHz 会被取整成 600 MHz → 判定失败，这条检查是有效的；
   但 266/420/544/700 这些**表内值恒等返回**，于是"表里有、硬件跑不动、
   vendor 也禁用过"的档位（例如 772 MHz）会被放行。它挡不住"频点合法但硬件不接受"。

2. **`:149` 的"实测校验"是假校验**。
   ```c
   cur = clk_get_rate(pfdev->clock);            /* 149 */
   if (!ret && cur != rate) { ... ret = -EIO; }
   ```
   `clk_get_rate()` 走 `clk_core_get_rate_nolock()` 返回 **CCF 缓存值**，
   而缓存值在 `clk_set_rate(g3d_pll)` 成功时已经被写成 `rate`。
   这个分支永远不成立——它读不到"硬件实际是多少"。要真校验必须
   `readl(cmu_g3d + 0x100)` 自己解 PMS。

3. **失败回滚不对称**。`:113` 切到 `g3d_safe` 成功后，若 `:124` 的
   `clk_set_rate()` 失败，代码仍然会走到 `:137` 把 mux 切回一个**没改成功**的 PLL，
   并把 `ret` 保留为错误——此时 GPU 已经吃到了一次未完成的 PLL 重锁。
   正确做法是失败时保持在 `g3d_safe`（24 MHz）并只报错。

另外 `:120`/`:145` 的 GATE 分支（`clk_disable_unprepare`/`clk_prepare_enable`
`pfdev->clock`）与 `panfrost_device.c:44/73` 的引用计数**完全不共享所有权**：
GATE 分支关掉之后，`runtime_suspend` 再关一次 → 触发
`clk_core_disable()` 的 `WARN(core->enable_count == 0)`；
反过来 `runtime_resume` 先 enable，GATE 分支再 enable 一次 → 计数泄漏。
这就是补丁用 `-EOPNOTSUPP` 想挡的东西，但挡错了地方（应该挡在 `clks_disable` 那一层，
或者干脆让 GATE 走 `pm_runtime_get/put` 而不是自己动 clk）。

---

### 3. `panfrost_devfreq_init` / `_target` 的引用计数

**任务描述与源码不符，先纠正**：上游 7.4 原本就有这两个 `dev_pm_opp_put()`，
移植版没有新增。

净上游 `linux-7.4-rc5-vanilla/drivers/gpu/drm/panfrost/panfrost_devfreq.c:186-199`：

```c
	ret = dev_pm_opp_set_opp(dev, opp);        /* 186 */
	dev_pm_opp_put(opp);                       /* 187 ← 上游就有 */
	...
	opp = dev_pm_opp_find_freq_floor(dev, &freq);   /* 194 */
	if (IS_ERR(opp)) return PTR_ERR(opp);
	pfdevfreq->fast_rate = freq;                    /* 197 */
	dev_pm_opp_put(opp);                            /* 199 ← 上游就有 */
```

移植树 `panfrost_devfreq.c:429-545`，同一段逐行对照：

```c
	ret = panfrost_g3d_ramp_init(pfdev);   /* 445 ← 新增，插在函数最前 */
	if (ret) return ret;
	panfrost_g3d_debugfs_init(pfdev);      /* 449 ← 新增 */

	if (pfdev->comp->num_supplies > 1) {   /* 451 上游原来的第一段，被推后 */
		DRM_DEV_INFO(dev, "More than 1 supply is not supported yet\n");
		return 0;
	}
	...
	pfdevfreq->current_frequency = cur_freq;      /* 501 */
	ret = dev_pm_opp_set_opp(dev, opp);           /* 507 */
	dev_pm_opp_put(opp);                          /* 508 */
	...
	opp = dev_pm_opp_find_freq_floor(dev, &freq); /* 515 */
	if (IS_ERR(opp)) return PTR_ERR(opp);
	pfdevfreq->fast_rate = freq;                  /* 518 */
	dev_pm_opp_put(opp);                          /* 520 */
```

`_target()`（`panfrost_devfreq.c:329-358`）：

```c
	opp = devfreq_recommended_opp(dev, freq, flags);   /* 336 */
	if (IS_ERR(opp)) return PTR_ERR(opp);
	dev_pm_opp_put(opp);                               /* 339 ← 上游原本就在这里 */
	if (pfdev->pfdevfreq.g3d_ramp_ok) {                /* 347 ← 新增块 */
		err = panfrost_g3d_set_rate(pfdev, *freq);
		if (err) return err;
	}
	err = dev_pm_opp_set_rate(dev, *freq);             /* 353 */
	if (!err) pfdev->pfdevfreq.current_frequency = *freq;   /* 355 */
```

**逐项核对结论**：

| 检查项 | 结论 |
| --- | --- |
| double-put | 无。`505-508` 一对、`515-520` 一对、`336-339` 一对，各自 `get` 一次 `put` 一次 |
| use-after-put | 无。`dev_pm_opp_put(opp)` 之后只用 `*freq`（`unsigned long` 值拷贝），不再解引用 `opp` |
| 泄漏 | 无。`find_freq_floor` 失败路径（`516-517`）返回 PTR_ERR，此时手上没有待释放的 opp |
| 新增插入点是否破坏语义 | 不破坏，但**引入了一个行为变化**：`g3d_set_rate` 失败时 `_target()` 直接 return，`dev_pm_opp_set_rate()` 不再执行，于是 `opp-microvolt` 不会被应用、`current_frequency` 不更新。devfreq 会把它当成一次失败的目标设置，下一轮 50 ms 再试 |
| `current_frequency` 写入时机 | `:355`，仅在 `dev_pm_opp_set_rate()` 成功后写；`g3d_set_rate` 成功但 `set_rate` 失败时不会更新——与上游一致（上游也只有 `:45` 一处） |
| `fast_rate` 写入时机 | `:518`，在 `find_freq_floor(ULONG_MAX)` 之后。它只被 `panfrost_device_resume()`（`device.c:576`，`GPU_PM_VREG_OFF` 路径）读；本板没有 VREG_OFF，所以是死字段 |
| 与 `num_supplies > 1` 早退的顺序 | **有副作用**：`ramp_init`（含 `mutex_init`、debugfs 建目录）在 `:445` 先执行，`:451` 才可能早退。多 supply 平台上会留下一个只用一半的状态；本板 `num_supplies=1`，不受影响。`debugfs_remove_recursive` 只在 `panfrost_devfreq_fini()`（`:547-551`）里，早退路径不会调用它 |

**判定：[无问题]**（引用计数本身干净）。任务描述里"移植版在 `dev_pm_opp_set_opp()` 之后
加了 `dev_pm_opp_put(opp)`"这一条不成立，源码里那个 put 属于上游 v7.4-rc5。

---

### 4. DTB 里 gpu 节点对不对

从出厂 DTB 反编译得到 gpu 节点（`artifacts/gpu-experiment/exynos7420-zeroflte-gpu-clock-test.dtb`）：

```
gpu@14ac0000 {
	compatible = "samsung,exynos7420-mali", "arm,mali-t760";
	reg = <0x14ac0000 0x5000>;
	interrupts = <0x00 0xf1 0x04 0x00 0xf2 0x04 0x00 0xf0 0x04>;
	interrupt-names = "job", "mmu", "gpu";
	clocks = <0x46 0x05 0x46 0x06 0x46 0x02 0x46 0x01 0x12>;
	clock-names = "core", "bus", "g3d-mux", "g3d-pll", "g3d-safe";
	status = "okay";
	operating-points-v2 = <0x47>;
	mali-supply = <0x48>;
};
```

#### 4.1 五路 clock 的解析

* phandle `0x46` = `clock-controller@14aa0000`，
  `compatible = "samsung,exynos7-clock-g3d"`（`exynos7.dtsi:866-870`），
  反编译确认 `#clock-cells = <0x01>`。
* 参数 `0x05 / 0x06 / 0x02 / 0x01` 对 `include/dt-bindings/clock/exynos7-clk.h:218-226`：

```c
/* G3D */
#define CLK_FOUT_G3D_PLL		1
#define CLK_MOUT_ACLK_G3D_400		2
#define CLK_DIV_ACLK_G3D		3
#define CLK_DIV_PCLK_G3D		4
#define CLK_ACLK_G3D			5
#define CLK_PCLK_SYSREG_G3D		6
#define CLK_PCLK_PMU_G3D		7
```

| `clock-names` | DTB 值 | id | 驱动符号 |
| --- | --- | --- | --- |
| `core` | `<0x46 0x05>` | 5 | `CLK_ACLK_G3D` → `"aclk_g3d"`（`clk-exynos7.c:1477`） |
| `bus` | `<0x46 0x06>` | 6 | `CLK_PCLK_SYSREG_G3D` → `"pclk_sysreg_g3d"`（`:1479`） |
| `g3d-mux` | `<0x46 0x02>` | 2 | `CLK_MOUT_ACLK_G3D_400` → `"mout_aclk_g3d_400"`（`:1450`） |
| `g3d-pll` | `<0x46 0x01>` | 1 | `CLK_FOUT_G3D_PLL` → `"fout_g3d_pll"`（`:1439`） |
| `g3d-safe` | `<0x12>` | — | 见下 |

**五路 id 全部正确**，没有一路错位。

#### 4.2 `<0x12>` 是什么

反编译 `gpu.dts` 里 phandle `0x12` 解析到：

```
clock {
	compatible = "fixed-clock";
	#clock-cells = <0x00>;
	clock-frequency = <0x16e3600>;   /* 24000000 = 24 MHz */
	clock-output-names = "fin_pll";
};
```

`0x16e3600 = 24 000 000`。对应源码 `exynos7.dtsi:37-42`：

```c
	fin_pll: clock {
		/* XXTI */
		compatible = "fixed-clock";
		clock-output-names = "fin_pll";
		#clock-cells = <0>;
	};
```

（`clock-frequency` 由板级 dts 或 dtc 预处理补上；反编译值 24 MHz 与
`g3d_pll_rate_table` 里 `PLL_35XX_RATE(24000000, ...)` 的父频一致。）

所以 `g3d-safe` = **24 MHz 晶振 fin_pll**，是 mux 的第二个父（`PNAME` 第 2 项，
`clk-exynos7.c:1443`）。`panfrost_g3d_ramp_init()` 还会校验它必须恰好是 24 MHz
（`panfrost_devfreq.c:190-195`），否则整个 ramp 自禁用。这条校验会通过。

#### 4.3 `mali-supply` 与 OPP 表

* `mali-supply = <0x48>` → `regulator-gpu-vdd`（`exynos7420-zeroflte.dts:1451-1458`）：
  `regulator-fixed`，`900000/900000 µV`，`regulator-always-on` + `regulator-boot-on`。
  **在本 DTS 里，能找到**。
* OPP 表（`:1412-1442`）四个频点，反编译确认：

| opp | `opp-hz` 原值 | 频率 |
| --- | --- | --- |
| `opp-266000000` | `0x00 0xfdad680` | 266 MHz |
| `opp-420000000` | `0x00 0x1908b100` | 420 MHz |
| `opp-544000000` | `0x00 0x206cc800` | 544 MHz |
| `opp-700000000` | `0x00 0x29b92700` | 700 MHz |

**700 MHz 频点存在**。`opp-microvolt` 全档 `0xdbba0 = 900000 µV`。
`opp-100000000` 被注释掉（`:1424`）。

#### 4.4 但有两个真正的坑

1. **`power-domains` 被删**（`exynos7420-zeroflte.dts:1357` `/delete-property/ power-domains;`）。
   DTS 注释（`:1339-1356`）说"保留 power-domains + ALWAYS_ON"，但代码实际是把整条
   property 删了。**注释与代码矛盾**，后来者极易误判。后果：
   * panfrost 与 pd_g3d 之间没有 device link，panfrost 不参与域的引用计数；
   * 域只靠 ALWAYS_ON 活着，没有任何东西保证它真的上电——`exynos_pd_probe()`
     只是在 `:302` 读了一次状态，`:316-317` 发现"always-on 域初始是 off"时**只打印一条
     dev_warn**，不会补救。
2. **没有 `resets`**。这使 `GPU_PM_RT` 里 `reset_control_assert()/deassert()`
   （`device.c:532,538,564`）全部退化为空操作。也就是说 `GPU_PM_RT` 在这个板上
   只剩"关时钟"一半语义，而"关时钟"正是最危险的那一半。

---

### 5. DECON / TE 路径

#### 5.1 probe 阶段：不碰寄存器

`exynos7_drm_decon.c:1554` `decon_probe()`：

```c
	ctx->suspended = true;                       /* 1569-ish */
	dsh_decon_find_boot_fb(ctx);                 /* 只读 /chosen，不读寄存器 */
	ctx->regs = of_iomap(dev->of_node, 0);       /* 只建映射 */
	ctx->pclk = devm_clk_get(dev, "pclk_decon0");
	ctx->aclk = devm_clk_get(dev, "aclk_decon0");
	ctx->eclk = devm_clk_get(dev, "decon0_eclk");
	ctx->vclk = devm_clk_get(dev, "decon0_vclk");
	platform_get_irq_byname(pdev, ctx->i80_if ? "lcd_sys" : "vsync");
	devm_request_irq(dev, ret, decon_irq_handler, 0, "drm_decon", ctx);
	decon_te_init(dev, ctx);                     /* 只 gpiod_get/gpiod_to_irq/request_irq */
	dsh_bl_register(ctx);
	ctx->encoder = exynos_dpi_probe(dev);
	pm_runtime_enable(dev);                     /* 1639 */
	component_add(dev, &decon_component_ops);
```

probe **没有 pm_runtime_get、没有 clk_prepare_enable、没有 readl/writel**。
`decon_te_init()` 只有 `devm_gpiod_get_optional(dev,"te",GPIOD_IN)` /
`gpiod_to_irq()` / `devm_request_irq()`，无寄存器。

#### 5.2 `decon_ctx_initialize()` 的问题：无 `pm_runtime_get` 就 `readl()`

`exynos7_drm_decon.c:1170` `decon_bind()` → `:1179` `decon_ctx_initialize()`：

```c
static int decon_ctx_initialize(struct decon_context *ctx, struct drm_device *drm_dev)
{
	ctx->drm_dev = drm_dev;
	if (dsh_disp_clear) {
		decon_clear_channels(ctx);              /* 384 ← 没有任何 pm_runtime_get */
	} else { ... }
	ret = exynos_drm_register_dma(drm_dev, ctx->dev, &ctx->dma_priv);   /* 390 */
	return ret;
}
```

`decon_clear_channels()`（`:342-368`）的第一条语句就是读寄存器：

```c
static void decon_clear_channels(struct decon_context *ctx)
{
	for (win = 0; win < WINDOWS_NR; win++) {
		val = readl(ctx->regs + WINCON(win));       /* 349 ★ 第一处物理访问 */
		...
		decon_shadow_protect_win(ctx, win, true);   /* → :317 readl(SHADOWCON) */
		writel(val, ctx->regs + WINCON(win));
	}
	val = readl(ctx->regs + DECON_UPDATE);          /* 365 */
	writel(val, ctx->regs + DECON_UPDATE);
```

而 DECON 的时钟只在这里打开：`exynos7_decon_resume()`（`:1688-1731`）
`clk_prepare_enable(pclk/aclk/eclk/vclk)`，由 `exynos7_decon_pm_ops`
（`:1733` `DEFINE_RUNTIME_DEV_PM_OPS`）挂到 `pm_ptr`（`:1741`），
唯一的调用点是 `decon_atomic_enable()`：

```c
static void decon_atomic_enable(struct exynos_drm_crtc *crtc)
{
	...
	ret = pm_runtime_resume_and_get(ctx->dev);      /* 999 ★ 时钟在这里才开 */
	...
	if (ctx->i80_if && dsh_disp_sysmmu) {
		phys_addr_t addr = readl(ctx->regs + VIDW_BUF_START(...));   /* 1020 */
		...
		exynos_iommu_map_identity(ctx->dev, fb, map_size);           /* 1047 */
		exynos_iommu_master_ready(ctx->dev);                         /* 1051 */
	}
	decon_init(ctx);                                /* 1057 */
	decon_commit(ctx->crtc);                        /* 1065 */
```

**顺序上 `atomic_enable` 是对的**（先 `pm_runtime_resume_and_get` 再 `readl`），
**`bind` 是错的**（`decon_clear_channels()` 在 `runtime_suspend` 状态下读 DECON SFR）。

#### 5.3 DISP 域和 DECON 时钟到底谁打开

* **DECON clock**：只由 `exynos7_decon_resume()` 打开，即只有 `atomic_enable()` 之后才开。
  probe/bind 期间是 **off**（CCF 上 `enable_count == 0`，bootloader 留下的硬件位是唯一希望）。
* **DISP 域**：`decon` 节点**没有 `power-domains`**（`exynos7.dtsi:980-994` 与反编译 DTB 都确认）。
  所以 `pd_disp`（`exynos7.dtsi:836-842`，`compatible = "samsung,exynos7420-pd"`）
  **没有任何消费者**。它对应的 config 是 `exynos7420_disp_cfg`
  （`drivers/pmdomain/samsung/exynos-pm-domains.c:189-196`），**没有 `always_on`**。
  `pm_genpd_init(&pd->pd, NULL, !on)`（`:304`）→ 域初始 on（bootloader 留的），
  然后在 `late_initcall` 的 `genpd_power_off_unused()` 里被**正常断电**（走
  `exynos_pd_power_off()` → `:126 writel_relaxed(0, base)` + `:131` 轮询 STATUS）。

**推演**：只要启动命令行里没有 `pd_ignore_unused`，
`pd_disp` 会在 `late_initcall` 被断电；随后 `exynosdrm.ko`（`CONFIG_DRM_EXYNOS=m`）
加载 → `decon_bind()` → `decon_clear_channels()` → `readl(0x13930000 + WINCON(0))`
→ **AXI 挂死**。这是一条独立于 GPU 的、可复现的显示路径死法，只是它发生在模块加载时，
不是 0.389947 那一刻。

**结论**：`exynos_drm` 确实存在"在没有 `pm_runtime_get` 的情况下就 `readl()`"，
位置是 `exynos7_drm_decon.c:349`（经由 `:384` ← `:1179`）。这条是上游遗留
（净上游 `exynos7_drm_decon.c:547` 附近同样是 `decon_clear_channels()` 先于
`pm_runtime_resume_and_get()`），但对本板是致命的，因为本板的 DISP 域会被 genpd 主动断掉。

#### 5.4 TE 中断

`decon_te_init()`（probe 内）只申请 GPIO 中断，`decon_te_irq()` 在
`ctx->suspended == true` 期间被 `decon_te_irq_disable` 关掉；`atomic_enable()`
末尾通过 `decon_trigger_i80()`（`:769-776` 写 `TRIGCON`）与 TE 中断配合推进帧。
probe 阶段不会因为 TE 中断而读寄存器（中断源是 GPIO，不是 DECON）。

---

### 6. `exynos_drm_dma.c` 改动与 probe 时序

#### 6.1 dma-buf 隐式同步那次修复是否仍适用

`exynos_drm_dma.c:94-145` 的改动在 7.4 上**仍然适用且更要紧**：

```c
		else if (IS_ENABLED(CONFIG_IOMMU_DMA)) {
			mapping = iommu_get_domain_for_dev(dev);
			/* The device is wired to a SYSMMU in DT but the IOMMU
			 * provider has not attached a domain yet. ... */
			if (!mapping &&
			    (of_property_present(dev->of_node, "iommus") ||
			     of_property_present(drm_dev_dma_dev(drm)->of_node, "iommus")))
				return -EPROBE_DEFER;                 /* ★ 新增 */
		} else
			mapping = ERR_PTR(-ENODEV);
		if (!mapping) return -ENODEV;
		priv->mapping = mapping;
	...
	ret = drm_iommu_attach_device(drm, dev, dma_priv);
```

* 上游 7.4 的 `else if (IS_ENABLED(CONFIG_IOMMU_DMA))` **没有 `else`**，
  `mapping` 未初始化就会走到 `if (!mapping) return -ENODEV`——移植版补的
  `else mapping = ERR_PTR(-ENODEV);` 是必要的（否则编译告警/未定义行为）。
* `-EPROBE_DEFER` 改变了 probe 顺序：`component_bind_all()` 会因 decon 的
  dma 注册失败而回滚，`exynos_drm` 的 master bind 延后重试。这使
  "`decon_clear_channels()` 在时钟未开时读 SFR" 的时机变得更晚、更不可控
  （每次 defer 重试都会重跑一遍 `decon_bind`）。

#### 6.2 `exynos_drm_drv.c` probe 顺序与 `exynos_iommu_map_identity()` 时序

`exynos_drm_drv.c:258-334`（移植版新增了大量 `pr_err` 追踪）：

```c
	if (dsh_disp_aperture) {
		ret = aperture_remove_all_conflicting_devices(exynos_drm_driver.name);  /* 271 */
		if (ret) return ret;
	}
	drm = drm_dev_alloc(&exynos_drm_driver, dev);
	...
	ret = component_bind_all(drm->dev, drm);        /* 309  → decon_bind → decon_clear_channels() */
	...
	drm_kms_helper_poll_init(drm);
	ret = drm_dev_register(drm, 0);                 /* 324 */
	drm_client_setup(drm, NULL);                    /* 331 → 触发第一次 atomic modeset */
```

关键时序：**`aperture_remove_all_conflicting_devices()` 在 `drm_dev_alloc()` 之前**
就把 simpledrm 拆掉（`:271`）。也就是说 framebuffer console 的载体在这一刻消失，
之后所有 console 输出都上不了屏，直到 exynos 自己的 fbdev 起来。
`exynos_iommu_map_identity()` 只在 `decon_atomic_enable()`（`exynos7_drm_decon.c:1047`）
里被调用，而 `atomic_enable` 由 `drm_client_setup()` 的 modeset 触发——
**远晚于 `component_bind_all()` 里那次裸 `readl()`**。

---

### 7. initcall 顺序逐个判定

`evidence/7.4-gpu-initcall-order.txt` 的 24 条只是 `System.map` 里 450 条
level-6 initcall 的前 24 条（我按地址排过序，`exynos_iommu_init6` 在 227/450）。
`do_initcall_level()` 按链接地址升序执行，所以下表就是真实执行顺序。

| # | initcall | 会不会在 `platform_driver_register()` 时同步 probe 到硬件 | 第一处物理寄存器访问 |
| --- | --- | --- | --- |
| 1 | `drm_core_init`（`drm_drv.c:1266-1306`） | **不会**。只做 `drm_sysfs_init()`（class_create）、`drm_debugfs_init_root()`、`register_chrdev(DRM_MAJOR)`、`accel_core_init()`、`drm_panic_init()`、`drm_ras_genl_family_register()` | 无（软件对象） |
| 2 | `drm_kms_helper_init`（`drm_kms_helper_common.c:71-74`） | **不会**。`return drm_panic_helper_init();` 只是往 notifier 链注册 | 无 |
| 3 | `drm_sched_fence_slab_init`（`scheduler/sched_fence.c:36-43`） | **不会**。`KMEM_CACHE(drm_sched_fence, SLAB_HWCACHE_ALIGN)` | 无 |
| 4 | `samsung_dsim_driver_init`（`bridge/samsung-dsim.c:2319` `module_platform_driver`） | **不会**——**本 DTB 里没有任何 DSI 设备节点**。`grep -i dsi` 在反编译 DTB 中只命中 decon 的 `dsh,dsim-backlight` 属性；`exynos7.dtsi` 没有 dsi 节点（板级 dts `:531-532` 明确写了"samsung-dsim 从未 probe，DSIM 是 S-Boot 配好的孤儿"）。registered driver 无 device → 不 probe | 无（只有 `platform_driver_register`） |
| 5 | `simpledrm_platform_driver_init`（`drm/sysfb/simpledrm.c:967`） | **会**。DTB 有 `/chosen/framebuffer@e2a00000`（`compatible = "simple-framebuffer"`，`reg = <0xe2a00000 0x1000000>`，1440×2560，`a8r8g8b8`）。`simpledrm_probe()`（`:921`）→ `drm_dev_register()` → `drm_client_setup()` | 只访问 **DRAM** 0xe2a00000（显存），不碰任何 IP 寄存器。`reserved-memory/framebuffer@e2a00000` 已 `no-map` |
| 6 | `panfrost_driver_init`（`panfrost_drv.c:1018` `module_platform_driver`） | **会，而且是本组里唯一碰 SoC 外设的**。compatible `samsung,exynos7420-mali` → `default_pm_rt_data` → `panfrost_probe()` → `panfrost_device_init()` | **`panfrost_gpu.c:67` `gpu_write(pfdev, GPU_INT_MASK, 0)` = 写 0x14AC0028**；紧接着 `:72` 写 0x14AC0030、`:73` 轮询 0x14AC0020。地址来自 `panfrost_regs.h:24,26,47` |

**推论**：

* 屏幕上最后一条可见行是 `[0.389947] IOMMU: platform_driver_register ret=0`，
  6.6 同一位置之后 43.5 ms（0.354969 → 0.398490）就是 panfrost 的第一条 `dev_info`。
  所以 panfrost probe 的窗口正好压在 0.39–0.44 s，与"死机时刻"重合。
* `panfrost ... clock rate = ...` 是 `dev_info`（`panfrost_device.c:88`，level 6），
  `loglevel=4` 本来就不上屏——**"看不到这行"不能证明 probe 没跑**；
  反过来，probe 若成功，`:88` 之后还有 `:103`（bus_clock）、`panfrost_g3d_ramp_init`
  的 `:201`（ramp ready）、`panfrost_gpu.c` 的 `mali-t760 id 0x750`（6.6 日志里在 0.399112），
  这些**全是 dev_info，同样不上屏**。所以可见输出无法区分"probe 成功"与"probe 卡住"，
  但可以靠**下一条 level<4 消息的缺失**来卡时间窗（见 §8）。

---

### 8. 两版镜像的差异是否足以解释死亡

#### 8.1 实测差异（不是任务描述里的"4 字节"）

```
base/Image      22722568  sha256 9955cab949cba7f16c6e5e00ef9382fe403cd12265683e5890a189edaf92ab84
gpu-exp/Image   22722568  sha256 6f7d190a3b4867996ef162684aa6a7fcaeb5cd72f3a8eaf6901b287c152e6e83
base/…zeroflte.dtb              40373
gpu-exp/…-gpu-clock-test.dtb    40353
```

两份 `System.map` 的差异是 **129 593 行**（不是 4 行），但那是**一处 4 字节级位移引起的级联**：

```
panfrost_g3d_strategy_set    base ffffffc080665fa8   gpu-test ffffffc080665fa8   （相同）
panfrost_g3d_set_rate        base ffffffc080666258   gpu-test ffffffc080666270   （+0x18）
panfrost_devfreq_target      base ffffffc080666440   gpu-test ffffffc080666458   （+0x18）
panfrost_probe               base ffffffc080664394   gpu-test ffffffc080664394   （相同）
```

即 **`panfrost_g3d_strategy_set()` 因为那 4 行 `-EOPNOTSUPP` 判断长大了 0x18 字节**，
之后所有符号整体后移。Image 总大小不变，是被对齐填充吸收了。

DTB 反编译 diff（`evidence/7.4-dtb-difference.diff` 与我自己的复现一致）只有一行：

```
-	compatible = "samsung,exynos7-mali", "samsung,exynos5433-mali", "arm,mali-t760";
+	compatible = "samsung,exynos7420-mali", "arm,mali-t760";
```

#### 8.2 这个差异意味着什么

`panfrost_drv.c` 的匹配表（关键两行）：

```c
	{ .compatible = "samsung,exynos7420-mali", .data = &default_pm_rt_data },   /* 983 */
	{ .compatible = "arm,mali-t760", .data = &default_data, },                  /* 990 */
```

`of_match_device()` 按**设备节点 compatible 列表的顺序**逐个比对，取第一个命中：

| 镜像 | DTB compatible[0] 命中 | `data` | `pm_features` |
| --- | --- | --- | --- |
| `boot-g9209-7.4-rc5-gpu-clock-test.img`（死了） | `samsung,exynos7420-mali`（:983） | `default_pm_rt_data`（:904-909） | `BIT(GPU_PM_RT)` |
| `boot-g9209-7.4-rc5.img`（**从未启动过**） | `samsung,exynos7-mali` 未收录 → 跳过；`samsung,exynos5433-mali` 未收录 → 跳过；`arm,mali-t760`（:990） | `default_data`（:897-902） | `0` |

**所以两份镜像在运行期的唯一行为差异就是 `pm_features`：死的那份带 `GPU_PM_RT`。**
（那 0x18 字节只在写 `/sys/kernel/debug/panfrost-g3d/strategy` 时可达，开机不执行。）

> **【结论部分已作废】** §8.3 的"7.4 不 enable 时钟"这条论证链作废；
> "两版在 panfrost probe 处行为等价、普通版极可能同点死"这个**结论**仍成立，
> 但依据换成了文末更正后的 §1–§3。

### 8.3 这个差异**不足以**解释死亡

理由：`GPU_PM_RT` 只在 `panfrost_device_runtime_suspend/resume` 里生效
（`panfrost_device.c:531`、`:562`），而这两个回调**在 probe 之后 50 ms
（autosuspend）才会第一次跑**。可是：

1. 可见输出在 0.389947 之后**一条都没有**（6.6 在 0.789 就有 `samsung-pwm` 的 level-3
   报错重复出现）。也就是说死点 < 0.79 s，而 `panfrost_g3d_ramp_init` 里那三条
   `dev_info`（level 6）与 6.6 的 0.398490 位置对齐，说明死点在 probe 窗口内。
2. 若活到第一次 autosuspend，`clk_disable_unprepare(pfdev->clock)` 会命中
   `clk_core_disable()` 的 `WARN(core->enable_count == 0, "%s already disabled")`
   ——KERN_WARNING 是 level 4，`loglevel=4` **会上屏**，还会带调用栈。
   照片上没有任何 WARNING（弱证据：`panfrost_jm_is_idle()` 提前 `-EBUSY` 也能造成
   "没有 WARN"，所以这一条只作旁证，不作判据）。
3. 因此死亡发生在 `panfrost_clk_init()` 之后、第一次 autosuspend 之前的
   **`panfrost_gpu_init()` 第一次寄存器访问**——而这一段代码两份镜像**完全相同**。

**共同根因判断**：两版会以同一方式死在同一个地方。根因不在 `GPU_PM_RT`，而在
**7.4 上游把 probe 的 `clk_prepare_enable()` 改成了 `clk_prepare()`**：

| | 6.6（p412，可跑） | 7.4（两版都是） |
| --- | --- | --- |
| `panfrost_clk_init()` | `clk_prepare_enable(clock)` / `clk_prepare_enable(bus_clock)`（`:51,:67`） | `clk_prepare(clock)` / `clk_prepare(bus_clock)`（`:90,:105`） |
| probe 时 GPU 时钟 | 由驱动显式打开 | **没人打开**，全靠 bootloader |
| `panfrost_gpu_init()` 第一次写 0x14AC0028 | 时钟确定在 | 时钟可能关 → AXI 挂死 |

**判定**：`boot-g9209-7.4-rc5.img`（普通版）**极可能也会死在同一处**。
"实验版才死"这个直觉不成立——实验版只是恰好多了一个（此时还轮不到的）`GPU_PM_RT`。
必须先验普通版；如果普通版同样停在 0.389947 之后，就确认是共同根因，与 GPU 变频无关。

---

### 9. 每个候选的证伪设计（详见文末）

见 `## 实验设计`。第 0 组是**零成本、不需要重刷**的：读 `dsh_marker`。

---

## panfrost power 路径推演表

前提（本板实际拓扑，来自成品 DTB + 源码）：

* G3D 域：`pd_g3d` 带 `GENPD_FLAG_ALWAYS_ON`（`exynos-pm-domains.c:315-320`），
  **无消费者**（gpu 节点已 `/delete-property/ power-domains`），起始状态 = bootloader 留的 "on"。
* 时钟：`aclk_g3d`(gate) ← `mout_aclk_g3d_400`(mux) ← `fout_g3d_pll` / `fin_pll`；
  `pclk_sysreg_g3d` 带 `CLK_IGNORE_UNUSED`，`aclk_g3d` **不带**（`clk-exynos7.c:1477,1479`）。
* `resets` 属性不存在 → `reset_control_*` 全部空操作。
* CCF 起点：probe 时 `prepare_count=1, enable_count=0`（只有 `clk_prepare`）。

| 阶段 | 域状态 | `aclk_g3d` 硬件门 | CCF 认为 | 谁做的 | 此时访问 0x14AC0000 会不会挂 AXI |
| --- | --- | --- | --- | --- | --- |
| bootloader 退出 | **on** | **on**（S-Boot 留） | 无记录 | S-Boot | 不会 |
| `panfrost_device_init` → `clk_init`（`device.c:86-108`） | on | on | `prepare=1, enable=0` | `clk_prepare()` | 不会（硬件仍是 on） |
| `panfrost_gpu_init`（`device.c:312` → `gpu.c:62-95`） | on | on（靠 bootloader） | `prepare=1, enable=0` | 首次写 `GPU_INT_MASK` | **不会——但完全取决于 bootloader 状态**。若 S-Boot/uniLoader 门了这路时钟，就在这里静默挂死（**最可能的死点**） |
| `pm_runtime_enable` + `set_active`（`device.c:338-343`） | on | on | `prepare=1, enable=0` | 无 | 不会 |
| 第一次 `runtime_suspend`（probe 后 ~50 ms） | on | on | `prepare=0, enable=0`（`clk_core_disable` 命中 `WARN already disabled` 后提前返回，**不写硬件**） | `panfrost_gpu_power_off` → `clks_disable` | 不会（硬件门没动），但**会打印一条 level-4 WARNING** |
| 第一次 `runtime_resume`（用户态 open `/dev/dri`） | on | on | `prepare=1, enable=0`（`clk_core_enable` 因 `enable_count` 已被 WARN 保护成 0 → 走正常路径写 gate=1，是幂等写） | `clks_enable(on_resume=true)` | 不会 |
| 系统睡眠 + `GPU_PM_CLK_DIS`（本板**没有**这个 flag） | on | — | — | — | 不适用 |
| `clk_disable_unused()`（`clk.c:1590-1629`，`late_initcall_sync`） | on | **若命令行没有 `clk_ignore_unused`：被框架写 0 关断**（`clk_core_is_enabled()` 读硬件为 true → 调 `ops->disable`） | `enable=0` | CCF 框架 | **会。而且驱动完全不知道时钟被关了** |
| `genpd_power_off_unused()`（`late_initcall`） | pd_g3d：on（ALWAYS_ON 跳过）；**pd_disp：off** | — | — | genpd | G3D 不受影响；**DECON 从此刻起不可访问** |
| `exynosdrm.ko` 加载 → `decon_bind` → `decon_clear_channels()`（`decon.c:384→349`） | pd_disp **off** | DECON clk **off** | `enable=0` | 无 `pm_runtime_get` | **会（0x13930000 侧）** |
| `decon_atomic_enable()`（`decon.c:999`） | pd_disp off（genpd 只在有 device link 时才被拉起来） | 由 `resume()` 打开（`decon.c:1693-1714`） | `enable=1` | `pm_runtime_resume_and_get` | 时钟开了，但**域还是 off** → 仍然挂 |

**表里两条结论**：

1. `GPU_PM_RT` 在本板的**第一次** suspend/resume 是 CCF 记账上的空转（会打 WARN），
   唯一真实产生"域 on + 时钟 off"状态的是 `clk_disable_unused()`（前提：命令行无
   `clk_ignore_unused`）和 **7.4 probe 从来不 enable 时钟**这件事本身。
2. 真正立刻致命的是**"从未 enable"**：只要 bootloader 没留，probe 第一笔写就挂。
   这与"6.6 能跑"完全自洽（6.6 在 probe 里 `clk_prepare_enable`）。

---

## 实验设计

按"信息量 / 成本"排序。第 0 组不花钱、不刷机。

### 实验 0（零成本，先做）：读 `dsh_marker`，让内核自己指认死在哪

移植版已经把 `do_one_initcall()` 改成了会写标记（`init/main.c`）：

```c
static int __init_or_module do_one_initcall(initcall_t fn)
{
	/* DSH: 把即将执行的 initcall 函数地址写进标记（带缓存写回，保证复位后可读）。*/
	{ extern void dsh_mark(unsigned long); dsh_mark((unsigned long)fn); }
	...
	ret = fn();
	{ extern void dsh_mark(unsigned long); dsh_mark(0x4204); }
```

`dsh_mark()` 会 `dc cvac` 把缓存行写回 DRAM（`init/dsh_debug.c:114` 起），
所以静默挂死后复位，这个值仍在。地址（gpu-experiment 构建）：

```
ffffffc081493960 D dsh_marker
ffffffc081493968 D dsh_regs
```

uniLoader 侧已经会无条件打印它（`loader/0001-uniloader-g9209-full.patch`）：

```
+	unsigned long marker = *(volatile unsigned long *)DSH_MARKER_PHYS;
+	printk(KERN_WARNING, "[prev] marker@%08lx=%016lx (may be stale)\n", ...);
+	/* DSH: 无条件打印全部 dsh_regs ... */
```

**判据**：

| `marker` 值 | 含义 |
| --- | --- |
| `0x...8139734c`（= `__initcall__kmod_panfrost__706_1019_panfrost_driver_init6`） | **死在 panfrost probe 内** → 直接坐实 §1.3 的结论 |
| `0x4204` | 上一个 initcall 正常返回；死点在两者之间（需要 `fsync` 之外的手段） |
| `0x...81397348`（simpledrm） | 死在 simpledrm probe |
| `0x...81397334`（exynos_iommu） | 死在 IOMMU 注册内部 |
| 更早的值 | 与屏幕最后一行矛盾，说明屏幕内容比实际死点更早（`loglevel=4` 的原因） |

映射命令：

```bash
addr2line -e artifacts/gpu-experiment/Image -f -i 0x$(printf '%x' $((MARKER)))
# 或
grep -w "$(printf 'ffffffc0%08x' ...)" artifacts/gpu-experiment/System.map
```

同时把 `dsh_regs[0..23]` 全部贴出来（`dsh_regs[14]` 是最后一个检查点，
`[15]` 是 magic，`[20..22]` 是 DT 物理地址/虚拟地址/大小）。
~~这一组不需要重刷~~：只要再刷一次同一镜像并让它死，就会在**下一次上电**时打印。
（如果上一次死机后已经重启过并刷了 p412，那一次的 marker 已被 p412 覆盖，只能重做。）

### 实验 1：把 panfrost 整个摘掉，做一次二分

**目的**：确认死点在不在 panfrost 之内。这是最干净的二分，1 次刷机。

改动（任选其一，**只改构建，不动源码树**）：

```bash
# 方案 A：把 gpu 节点关掉（最小改动，复用同一份 DTB 流程）
#   exynos7420-zeroflte.dts:1338  status = "okay"  →  status = "disabled"
# 方案 B：配置里关掉驱动
scripts/config --file ../configs/g9209-7.4-rc5.config -d DRM_PANFROST
```

**判据**：

* 能进 Debian / SSH 起来 → 死点确定在 panfrost，直接做实验 3 验证根因；
* 仍然停在 `IOMMU: platform_driver_register ret=0` → 死点在别的 initcall
  （下一个硬件访问候选：`dwc3_exynos_driver_init` @0x81397444、
  `dw_mci_exynos` @0x813975a4、`ufshcd_core_init` @0x813975c0），
  用实验 0 的 marker 直接指认，不要再猜。

### 实验 2：恢复 6.6 的 `clk_prepare_enable`（核心验证）

**目的**：验证"7.4 probe 不 enable 时钟"这个根因。这是**唯一能证明因果**的实验。

改 `drivers/gpu/drm/panfrost/panfrost_device.c:90,105` 两处（**只读审计建议，不在本次执行**）：

```c
-	err = clk_prepare(pfdev->clock);
+	err = clk_prepare_enable(pfdev->clock);
 	...
-		err = clk_prepare(pfdev->bus_clock);
+		err = clk_prepare_enable(pfdev->bus_clock);
```

并在 `panfrost_device_fini()` / 错误回滚路径补对应的 `clk_disable_unprepare()`，
否则 `clk_disable_unused()` 会看到 `enable_count=1` 而放行（正是我们要的）。

**判据**：

* 能启动并进 Debian，且 `clk_summary` 里 `aclk_g3d` 的 `enable_cnt` 为 1
  （与 p412 的现象一致）→ **根因确认**；
* 仍然死 → 说明 bootloader 本来就开着时钟，死因另有其人，回到实验 0 的 marker。

### 实验 3：`GPU_PM_RT` 单独对照（确认它不是根因，但会带来 WARN）

**目的**：把 `pm_features` 与"probe 不 enable 时钟"两件事彻底解耦。

用**普通版 DTB**（`compatible = "samsung,exynos7-mali","samsung,exynos5433-mali","arm,mali-t760"`
→ 命中 `default_data`，`pm_features = 0`）刷同一份 `Image`。

**判据**：

* 普通版也死在同一处 → §8.3 的共同根因成立，`GPU_PM_RT` 无罪，
  后续 700 MHz 实验可以放心做；
* 普通版能起来、实验版不能 → 那才是 `GPU_PM_RT` 的问题，此时**必须**在
  `dmesg` 里找 `clk: aclk_g3d already disabled` 这条 WARNING
  （`clk_core_disable()` 的 WARN，level 4，一定上屏也一定进 dmesg）。

### 实验 4：把死点从"猜"变成"看"——`initcall_debug` + `keep_bootcon`

现有命令行 `loglevel=4 panic=10 panic_print=0x1f ... keep_bootcon`。
`initcall_debug` 会让每个 initcall 打印 `calling  fn+0x0/0x... @ N`（`pr_debug`？不，
`do_one_initcall_debug()` 用的是 `pr_info`，level 6 → **`loglevel=4` 看不到**）。
所以必须同时把 `loglevel` 提到 7 或 8：

```
console=tty0 loglevel=8 ignore_loglevel initcall_debug keep_bootcon nokaslr kpti=off \
panic=10 panic_print=0x1f rodata=off
```

**注意**：`/chosen/bootargs` 会被 uniLoader 重写（交接文档："现用 uniLoader 重写
`/chosen/bootargs`，`setcmd` 写的是 `/chosen/g9209,command`"）。必须先确认改的是
**真正生效的早期命令行**，否则这一组全是白跑。DTB 内置的默认值是

```
bootargs = "console=tty0 maxcpus=1 loglevel=8 clk_ignore_unused pd_ignore_unused deferred_probe_timeout=0 rodata=off";
```

——注意它**带 `clk_ignore_unused pd_ignore_unused`**，而照片对应的实际命令行
（`loglevel=4 panic=10 panic_print=0x1f ... nokaslr kpti=off`）**看不到这两个开关**。
这本身就是一条必须先核实的事实：**如果 `clk_ignore_unused` 真的丢了，
`clk_disable_unused()` 就会把 `aclk_g3d` 从驱动脚下抽走**（见推演表倒数第 4 行）。

**判据**：屏幕上最后一条 `calling ...` 就是死点。`keep_bootcon` 保证
simpledrm 被拆掉之后早期 console 仍然可用（但注意 §6.2：`aperture_remove_all_conflicting_devices()`
在 `drm_dev_alloc()` 之前执行，`keep_bootcon` 只能保住 console 结构，保不住 framebuffer——
所以**同时挂一个串口或 USB 控制台**才可靠；本板 DSHPHY/USB 有专门通路）。

### 实验 5：区分"时钟没开"和"域没上电"

若实验 1/2 证明是 panfrost 内部，但想进一步区分是"时钟"还是"域"：

* 在 `panfrost_gpu_init()` 之前插一句 `dev_info(dev, "G3D: aclk=%lu pclk=%lu",
  clk_get_rate(pfdev->clock), clk_get_rate(pfdev->bus_clock));`
  —— `clk_get_rate` 是缓存值，看不出硬件真相，**不要用它判断**；
* 真正有效的探针是直接读 CMU_G3D（0x14AA0000，本板可访问）：
  `ENABLE_ACLK_G3D`(offset 0x0800) bit0 与 `MUX_SEL_G3D`(0x0200) bit8。
  在 `panfrost_gpu_init()` 前后各读一次并 `dev_info`：
  * bit0 == 0 → 时钟确实关着 → 是 §1.3 的根因；
  * bit0 == 1 → 时钟开着，问题在别处（域/复位/总线），回头查 marker。
* **禁止**在此处 `readl(0x14AC0000)` 做探针——那正是会挂死的操作。

---

## 附：本次审计读过的、与任务描述不符的三个前提

1. "移植版在 `dev_pm_opp_set_opp()` 之后加了 `dev_pm_opp_put(opp)`" —— 不成立，
   那是上游 v7.4-rc5 的代码（`vanilla:187`、`:199`）。
2. "GPU 节点保留 `power-domains = <&pd_g3d>`，pd_g3d 带 `GENPD_FLAG_ALWAYS_ON`" ——
   不成立，`exynos7420-zeroflte.dts:1357` 把整条 property 删掉了，成品 DTB 里没有。
   pd_g3d 的 ALWAYS_ON 是真的，但它对这个设备**不构成任何链路**。
3. "System.map 相差 4 字节" —— 实际是**一处 0x18 字节的位移**（`panfrost_g3d_strategy_set`
   因 4 行 `-EOPNOTSUPP` 判断变长），导致 129 593 行级联差异；Image 总大小因对齐不变。

这三个前提如果不纠正，后续排查会朝错误方向走（去查 OPP 引用计数、去查 genpd 上下电序列、
去数 System.map 的行数），而真正的差异是
**7.4 上游 probe 只 `clk_prepare` 不 `clk_prepare_enable`**。

---

## 更正：panfrost 时钟使能结论作废

### 0. 更正声明

上文 §1.2 / §1.3 / §8.3 的核心 [致命] 结论**作废**。原因是我只读了
`panfrost_device.c:76-120`，漏掉了函数尾部：

```c
   117		err = clk_prepare(pfdev->bus_ace_clock);
   118		if (err)
   119			goto unprepare_bus_clock;
   120
   121		err = panfrost_clks_enable(pfdev, true);      /* ★ 漏读的就是这一行 */
   122		if (err)
   123			goto unprepare_bus_ace_clock;
   124
   125		return 0;
```

`panfrost_clks_enable(pfdev, true)`（`:40-58`）内部是 `clk_prepare_enable(pfdev->clock)`
（`:44`）与 `clk_prepare_enable(pfdev->bus_clock)`（`:48`）。**probe 阶段 GPU 的 core/bus
时钟是开着的。**

作废的部分：

* "7.4 只 prepare 不 enable、和 6.6 不同" —— 错，7.4 在 `:121` 统一 enable，
  与 6.6 在 `:51/:67` 分别 enable 等价；
* "probe 在时钟关断状态下写 `GPU_INT_MASK` 导致 AXI 挂死" —— 错，前提不成立；
* 由此推出的"普通版也会同点死"这个**结论本身**仍待验（见 §3 的新排序），
  但**论证链要换**。

另外纠正 `panfrost_clk_fini()`（`:137-143`）与 probe 错误回滚（`:127-132`）
用的是 `clk_unprepare` + `panfrost_clks_disable`，即 enable/unprepare 是配平的，
不存在我上文推测的 `enable_count` 下溢。**§1.4 与 §8.3 里关于
`clk_core_disable()` WARN 的那段推理一并作废**（那段本来也只有弱证据价值）。

---

### 1. probe 路径上的全部 clock / reset / 寄存器操作（逐条）

`panfrost_device_init()`（`panfrost_device.c:260` 起）的顺序与每一处硬件动作：

| 步 | 位置 | 操作 | 是否触碰硬件 | 挂死风险判定 |
| --- | --- | --- | --- | --- |
| 0 | `:265` | `of_device_get_match_data()` | 否 | — |
| 1 | `:269` | `device_get_dma_attr()` | 否 | — |
| 2 | `:276` → `:201-258` `panfrost_pm_domain_init()` | 读 `power-domains` phandle 个数。DTB 里该属性已被 `/delete-property/` 删除 ⇒ `num_domains = 0`，`comp->num_pm_domains = 1`，两者都 `< 2` ⇒ `:214` 直接 `return 0` | **否** | **无风险**（不建 device link，也不碰 genpd 寄存器） |
| 3 | `:280` → `:24-33` `panfrost_reset_init()` | `devm_reset_control_array_get_optional_exclusive()`；DTB 无 `resets` ⇒ `rstc` 为空；`reset_control_deassert(NULL)` 立即返回 | 否（空操作） | **无风险** |
| 4 | `:286` → `:76-135` `panfrost_clk_init()` | ① `clk_get_rate(pfdev->clock)`（`:87`）：**首次真正读硬件**——`aclk_g3d` 无 `recalc_rate` → 上溯 mux（`clk-mux` 的 `get_parent` → `readl(MUX_SEL_G3D)` = 0x14AA0200）→ `fout_g3d_pll` 的 `samsung_pll35xx_recalc_rate()` → `readl(PLL_CON0)` = 0x14AA0100。② `clk_prepare(clock/bus/bus_ace)`。③ **`:121` `panfrost_clks_enable(pfdev, true)`** → `clk_prepare_enable(core)` → 父链 enable：mux 无 enable → **`samsung_pll3xxx_enable()`**（`clk-pll.c:100-110`：RMW `CON0 |= BIT(enable_offs)`，随后 `samsung_pll_lock_wait()`）→ 再写 gate `ENABLE_ACLK_G3D`(0x14AA0800) bit0；`clk_prepare_enable(bus)` → 写 `ENABLE_PCLK_G3D`(0x14AA0900) bit0 | **是**，但全部落在 **CMU_G3D**（0x14AA0000，本板可访问），**一个字节都不在 GPU 0x14ACxxxx** | **无风险**。且与 6.6 完全等价（6.6 `:51,:67` 同样 `clk_prepare_enable`，同样 RMW CON0 + 写 gate） |
| 5 | `:292` → `panfrost_devfreq_init()`（`panfrost_devfreq.c:429`） | ① `:445` `panfrost_g3d_ramp_init()` —— 见 §2.1；② `:464` `devm_pm_opp_set_regulators()`（取 `mali-supply`，纯 regulator 框架）；③ `:474` `devm_pm_opp_of_add_table()`（解析 OPP，纯软件；`:481` 置 `opp_of_table_added`）；④ `:487` `cur_freq = clk_get_rate(pfdev->clock)`（**CCF 缓存命中，不再读硬件**）；⑤ `:501` `current_frequency`；⑥ **`:507` `dev_pm_opp_set_opp(dev, opp)` —— 见 §2.2**；⑦ `:515` `find_freq_floor`；⑧ `:529` `devm_devfreq_add_device()` → `DEVFREQ_GOV_START` → `devfreq_monitor_start()` **只挂 50 ms 延时的 delayed work，不同步调 target()** | ④否；⑥**可能**；⑧否 | 取决于 ⑥，见 §2.2 |
| 6 | `:300-304` → `panfrost_regulator_init()` | **不执行**：`opp_of_table_added == true`（`:481` 置位）⇒ `:300` 的 `if (!...opp_of_table_added)` 为假，跳过 | 否 | **无风险** |
| 7 | `:306` `devm_platform_ioremap_resource()` | 只建 ioremap 映射，**不解引用** | 否 | **无风险** |
| 8 | `:312` → `panfrost_gpu.c:1-37` `panfrost_gpu_init()` | ① `panfrost_gpu_soft_reset()`（`gpu.c:62-95`）：`write GPU_INT_MASK`(0x14AC0028)、`write GPU_INT_CLEAR`(0x14AC0024)、`write GPU_CMD`(0x14AC0030)、`readl_relaxed_poll_timeout(GPU_INT_RAWSTAT)`(0x14AC0020)，超时后**新增** `GPU_CMD_HARD_RESET` 重试（`gpu.c:79-85`，6.6 没有这段）；② `panfrost_gpu_init_features()`（`:250-`）：读 0x04/0x08/… 一串 feature 寄存器（与 6.6 **同一份寄存器清单**，只少了 6.6 里重复的两次读，见下）；③ `dma_set_mask_and_coherent()`；④ `platform_get_irq_byname("gpu")` + `devm_request_irq`；⑤ `panfrost_gpu_power_on()`（`gpu.c:454-483`）：写 `L2_PWRON_LO`(0x14AC01A0)/`SHADER_PWRON_LO`(0x14AC0180)/`TILER_PWRON_LO`，各自 `readl_relaxed_poll_timeout(*_READY_LO)` | **是，全部在 GPU 0x14AC0020–0x14AC01A0** | 时钟已由第 4 步打开 ⇒ **无风险** |

**第 8 步的寄存器清单与 6.6 逐条比对**（`panfrost_gpu_init_features()`）：

```
7.4（panfrost_gpu.c:259-268, 270, 290, 292-294, 300, ...）：
	GPU_L2_FEATURES / CORE_FEATURES / TILER_FEATURES / MEM_FEATURES / MMU_FEATURES /
	THREAD_FEATURES / THREAD_MAX_THREADS / THREAD_MAX_WORKGROUP_SIZE /
	THREAD_MAX_BARRIER_SIZE / (条件) COHERENCY_FEATURES / AFBC_FEATURES /
	TEXTURE_FEATURES(i) / AS_PRESENT / JS_PRESENT / JS_FEATURES(i) /
	SHADER_PRESENT_LO|HI / TILER_PRESENT_LO|HI / L2_PRESENT_LO|HI / STACK_PRESENT_LO|HI /
	THREAD_TLS_ALLOC / GPU_ID
6.6（同函数）：同一份清单，只是 COHERENCY_FEATURES 无条件读、且重复读了几个 present 寄存器
```

⇒ **7.4 的 probe 没有引入任何 6.6 没读过/没写过的 GPU 寄存器。**
（`panfrost_mmu_init` / `panfrost_jm_init` / `panfrost_perfcnt_init` 在 `:316/:320/:324`，
同属"时钟已开、地址在 0x14AC0000 窗口内"的常规访问，机制与第 8 步同类，不单列。）

**本节结论**：在这条路径上，唯一"可能"把总线挂住的候选只有两个，都在第 5 步里：
`panfrost_g3d_ramp_init()`（下 §2.1）与 `dev_pm_opp_set_opp()`（下 §2.2）。
其余各处要么不碰硬件，要么只碰 CMU_G3D，要么在时钟确定已开之后才碰 GPU。

---

### 2. 两条自研代码的逐条核查

#### 2.1 `panfrost_g3d_ramp_init()`：机制成立，但 probe 阶段**不执行那三句**

先把"切 mux / 改 PLL 会不会让 aclk_g3d 停振"这个问题**在机制层面**答清楚（它的答案是"会"）：

**(a) mux 切换没有 glitch-free 处理。** `clk-exynos7.c:1450` 的 `MUX_F` 走的是
`__MUX` 宏（`clk.h:144-155`）→ `samsung_clk_register_mux()`（`clk.c:189-209`）→
**通用 `clk_hw_register_mux()`**（`drivers/clk/clk-mux.c`），其 `set_parent` 是
`clk_mux_set_parent()`（`clk-mux.c:99-127`）：

```c
	reg = clk_mux_readl(mux);
	reg &= ~(mux->mask << mux->shift);
	val = val << mux->shift;
	reg |= val;
	clk_mux_writel(mux, reg);        /* 119：一次裸写，没有握手、没有等待 */
	return 0;
```

也就是说 `MUX_SEL_G3D` bit8 是**直接改写**的。而这块硬件专门为一件事留了两个寄存器：
`MUX_ENABLE_G3D`(0x0300) 与 `MUX_STAT_G3D`(0x0400)（`clk-exynos7.c:1390-1391`）——
**Samsung 的 glitch-free mux 语义是"先写 MUX_ENABLE，再轮询 MUX_STAT 确认，然后才换源"**。
我们的驱动**一次都没碰这两个寄存器**。所以：在 GPU 正在被 aclk_g3d 供时钟、
AXI 上还有在途事务时切这条 mux，等于把 IP 的时钟从 266 MHz 瞬间换成 24 MHz（或反之），
且没有 MUX_STAT 保护 ⇒ **时钟会出现 runt/停振窗口，AXI 挂死是本 SoC 的预期后果**。

**(b) PLL 在线改写同样危险，而且有实测。** `samsung_pll35xx_set_rate()`
（`clk-pll.c:244-298`）的写序是：读 CON0（`:265`）→ 若 M/P 不变只改 S（`:267-274`）→
否则写 `PLL_LOCK`（`:278-282`）→ 写 PMS（`:284-291`）→ **仅当 CON0 的 enable 位是 1 才
`samsung_pll_lock_wait()`**（`:293-295`）。而 `samsung_pll_lock_wait()`（`:73-95`）用
`readl_relaxed_poll_timeout_atomic()` 轮询 **CON0 的 LOCK 位**——写的瞬间 LOCK 还是 1，
第一次读就满足，**直接返回**。移植补丁自己的注释（`panfrost_devfreq.c:41-47`）记录了
2026-10-22 的实测：在 266 MHz 的 CON0 上直接写 700 MHz，"PLL 立刻回读已锁定，GPU 挂起
两秒无异常，但一发起真实渲染就 SError → panic"。⇒ 在线改 PLL = 给 GPU 喂一段不稳定时钟。

**(c) 但 probe 阶段这两件事都不会发生。** 三条独立证据：

1. **`panfrost_devfreq.c:206-214` 的入口条件不满足**：`samsung,g3d-fixed-rate-hz`
   在 DTS 里是注释掉的（`exynos7420-zeroflte.dts:1392`），成品 DTB 也没有该属性
   （反编译确认）。所以 `panfrost_g3d_ramp_init()` 走到 `:216 return 0` 就结束。
2. **devfreq 的第一次 `target()` 不在 probe 内**：`DEVFREQ_GOV_START` →
   `devfreq_monitor_start()` 只 `queue_delayed_work(..., polling_ms)`，
   而 `polling_ms = 50`（`panfrost_devfreq.c` 的 `panfrost_devfreq_profile`）。
   即 `panfrost_g3d_set_rate()` 最早在 probe **返回后 50 ms** 才可能被调用；
   而且第一次 target 的目标频率是 `scaling_min_freq` = 266 MHz = 当前频率，
   `panfrost_devfreq.c:104-109` 会走"频率没变"的早退分支，那一句
   `clk_set_parent(mux, g3d_pll)` 又因为 `clk_core_set_parent_nolock()` 开头
   `if (core->parent == parent) return 0;`（`clk.c`）连寄存器都不写。
3. **6.6 基线反证**：`clk-exynos7.c` 的 CMU_G3D 整段（`g3d_pll_rate_table` /
   `g3d_pll_clks` / `g3d_mux_clks` / `g3d_div_clks` / `g3d_gate_clks` / `cmu_info`）
   在 6.6 与 7.4 两棵树里**逐字节相同**（`diff` 无输出），且 6.6 的
   `panfrost_g3d_ramp_init()` 在 probe 里同样被调用（6.6 `panfrost_devfreq.c:438`），
   p412 的 dmesg 也确实打了 `G3D safe ramp ready`。**同一份代码、同一份 DTB 时钟、
   同一颗芯片，6.6 在 probe 阶段没挂。** 所以这条路径不是 7.4 独有的凶手。

**判定**：机制成立（切 mux / 在线改 PLL 确实能让 aclk_g3d 停振 → AXI 挂死），
**但 probe 阶段没有触发**。它是"随时会被打开 `samsung,g3d-fixed-rate-hz` 引爆的雷"，
不是本次死因。

#### 2.2 `dev_pm_opp_set_opp(dev, opp)`：请求是 266 MHz，会被 CCF 早退挡住

**这一步确实会一路传到 PLL**——传导链是真实的：

```
dev_pm_opp_set_opp(dev, opp)                     panfrost_devfreq.c:507
  → _set_opp_clock() → clk_set_rate(opp_table->clk, freq)      drivers/opp/core.c:1075
      （opp_table->clk 就是 pfdev->clock = aclk_g3d）
  → clk_set_rate(aclk_g3d, 266000000)
  → aclk_g3d 带 CLK_SET_RATE_PARENT（clk-exynos7.c:1477-1478）
  → mout_aclk_g3d_400 带 CLK_SET_RATE_PARENT（:1450-1452）
  → fout_g3d_pll → samsung_pll35xx_set_rate()
```

**但它在改 PLL 之前就被早退掉了**，三处都对得上：

1. **请求的频点就是当前频点**。移植树 `panfrost_devfreq.c:487`
   `cur_freq = clk_get_rate(pfdev->clock)`（6.6 同一句在 `:480`）：此时 CCF 缓存里 `aclk_g3d` 的 rate
   来自第 4 步那次 `readl(PLL_CON0)` 解析出的真实值。p412 的 dmesg 把它打了出来：
   `panfrost 14ac0000.gpu: clock rate = 266000000`、`pll=266000000 Hz core=266000000 Hz`。
   接着 `devfreq_recommended_opp(dev, &cur_freq, 0)` 把 266 MHz 归到 OPP 表里
   最接近的档（表里有 `opp-266000000`），**仍是 266 MHz**。
2. **CCF 有"无事可做"早退**：`clk_core_set_rate_nolock()`（`drivers/clk/clk.c`）：

   ```c
   	rate = clk_core_req_round_rate_nolock(core, req_rate);
   	/* bail early if nothing to do */
   	if (rate == clk_core_get_rate_nolock(core))       /* 14 */
   		return 0;                                    /* 15 */
   ```
   266 MHz 请求 → `samsung_pll_determine_rate()` 在表里精确命中 266 MHz → 等于当前值
   → `return 0`，**`clk_change_rate()` 不会被调用，`samsung_pll35xx_set_rate()` 不执行**。
3. **6.6 也有这同一句**：6.6 `panfrost_devfreq.c:492` 就是
   `ret = dev_pm_opp_set_opp(dev, opp);`，位置、参数、前后文一致，p412 照样跑通。

**判定**：这条**不能**解释 probe 内静默挂死。它只在"OPP 请求频率 ≠ 当前 PLL 频率"时才会
真正改 PLL，而本板的当前值是 S-Boot 留下的 266 MHz，正好是 OPP 表里的最低档。

补充一个**未来会踩的坑**（供后续 700 MHz 实验参考，与本次无关）：
`panfrost_devfreq_target()`（`:347-351`）在 `devfreq` 第一次真正降/升频时会先走
`panfrost_g3d_set_rate()`；若那时把 `samsung,g3d-fixed-rate-hz` 打开、或让
simple_ondemand 选中 700 MHz，就会走到 §2.1(a) 那条没有 MUX_STAT 握手的 mux 切换 +
在线 PLL 改写，那才是真正的引爆点。

---

### 3. 修正后的候选排序与判定

**先给结论：panfrost 不是本次静默死的凶手。**

依据（三条，互相独立）：

1. **probe 路径与 6.6 等价**：§1 的 8 步清单里，凡触碰硬件的操作都与
   `linux-6.6` 同函数同位置同寄存器；7.4 唯一"新增"的 `GPU_CMD_HARD_RESET` 重试
   （`gpu.c:79-85`）只在软复位超时后执行，而软复位在 6.6 上是成功的。
2. **两条自研代码都不在 probe 内生效**：§2.1（DT 属性被注释掉）、§2.2（CCF 早退）。
3. **CMU_G3D 的代码在 6.6/7.4 两棵树里逐字节相同**，且 p412 在同一颗芯片上把
   probe 全程跑通并打出了 `mali-t760 id 0x750`。

如果坚持要"是 panfrost"，唯一还站得住的位置只有一处，且需要额外证据：
**`panfrost_gpu_init()` 的 `panfrost_gpu_soft_reset()`（`panfrost_gpu.c:67-74`）**——
但 6.6 在同一点做过同样的写，除非 7.4 引导链把 GPU 留在了另一种状态
（例如 S-Boot→uniLoader 在 7.4 的 `Image` 尺寸/加载布局下没跑完 GPU 上电序列），
那属于引导链差异，不是驱动差异。**这一条我判定为"待验，不作为结论"。**

修正后的排序（按"窗口内、且 6.6 与 7.4 之间有差异"筛选）：

| 排名 | 候选 | 窗口位置 | 与 6.6 的差异 | 机制 |
| --- | --- | --- | --- | --- |
| 1 | **dwc3-exynos / xhci（USB3 DRD，0x154xxxxx）** | `__initcall…dwc3_exynos_driver_init6` @ `0xffffffc081397444`，紧跟 panfrost 之后约 10 条 | 端口改过 `drivers/phy/samsung/*`、`pci-exynos7420`、`CMU_FSYS1` 相关；**7.4 的 USB 栈是全新启用**的一层 | 端口自己的注释（`exynos7420-zeroflte.dts:1300-1305`）记载过"`clk_get` 能成功、然后挂死在 `clk_enable` 写某个 CMU_FSYS1 gate 寄存器"——**这是本工程已实测过的同一类死法** |
| 2 | **ufshcd / dw_mci_exynos（UFS 0x15500000、eMMC 0x15560000）** | `ufshcd_core_init6` @ `0x813975c0`、`dw_mci_exynos` @ `0x813975a4` | 端口大改 `ufs-exynos.c`/`ufshcd-pltfrm.c`/`phy-exynos7-ufs.c`，两个 PHY 的 probe 已在 0.09 s 跑过（DSHPHY） | 同一 CMU_FSYS1 gate 家族；且是 rootfs 路径，实验判据要特殊设计（见 §4） |
| 3 | **simpledrm / sysfb** | `simpledrm_platform_driver_init6` @ `0x81397348` | 7.4 把 simpledrm 移到了 `drivers/gpu/drm/sysfb/`，并新增 `drm_panic`/`drm_aperture` 两条子系统 | 只碰 DRAM 0xe2a00000（`reserved-memory` 已 `no-map`），挂 AXI 的可能性低；但它会 `drm_aperture_remove_conflicting_framebuffers()`，与 S-Boot 留下的扫描面重叠 |
| 4 | **exynos_iommu 的延迟动作** | 最后一条可见行就是它的 `platform_driver_register ret=0` | 端口大改 `drivers/iommu/exynos-iommu.c`（新增 `master_ready`/`map_identity`），日志里 `active=0 domain=1` | 若 SYSMMU 侧寄存器（0x13a00000/0x13a10000）在其 DISP 域/时钟未就绪时被访问 → 挂 AXI。它恰好是"最后一条日志"，需要排除 |
| 5 | **i2c-exynos5 / exynos_adc / mtd-spi-nor** | 更晚（`0x8139752c` 之后） | 端口新增 `i2c-gpio`、`s3c2410` 等 | 依赖控制器先 probe，窗口更靠后 |
| — | ~~panfrost~~ | 0.398 附近 | **无实质差异** | **排除**（§1/§2 三条依据） |

---

### 4. 实验设计（唯一判据：内核有没有跑到用户态）

**先把判据定义死**（无串口、无屏幕、pstore 被擦）：

* **O = 是**：满足任一 —— ① 设备在网络上出现（`ping` / `ssh` / `:80`）；
  ② 事后用 TWRP 挂 rootfs，`last-boot-kernel.txt` 里的版本串是
  `7.4.0-rc5-dirty`（或本次构建的 UTS_VERSION）。
* **O = 否，但设备在重启循环**（USB 反复重枚举 / TWRP 里 uptime 归零）：
  说明走到了 `panic=10` 的 panic 路径，**不是 AXI 挂死**。
* **O = 否，且设备完全不重启**：AXI 停顿或死循环（本次症状）。

每组只改一处，刷机后等 3 分钟，先看网络，再用 TWRP 读 `last-boot-kernel.txt`。

| 实验 | 改动（只改构建，不动源码树） | O=是 的结论 | O=否 的结论 |
| --- | --- | --- | --- |
| **E1** | `exynos7420-zeroflte.dts:1338` `&gpu { status = "disabled"; }`（= 不 probe panfrost） | **panfrost 在致命路径上**，转 E2/E3 定位到子步骤 | panfrost 洗清，转 E4/E5 |
| **E2** | 保留 `&gpu`，但删掉 `operating-points-v2` 与 `mali-supply`（`dts:1384-1385`）⇒ `devfreq_init` 在 `devm_pm_opp_of_add_table()` 返回 `-ENODEV` 后于 `:157-159` 返回 0，**`dev_pm_opp_set_opp` 与整条 OPP/clk_set_rate 路径被跳过**，而 `gpu_init` 的寄存器序列照跑 | O=是 ⇒ 死点在 **OPP/clk_set_rate**（§2.2 那条链），而非寄存器访问 | O=否 ⇒ 死点在 **`panfrost_gpu_init()` 的寄存器操作**（`gpu.c:67-95`） |
| **E3** | 保留 `&gpu`，但从 `clocks`/`clock-names` 里删掉 `g3d-mux`/`g3d-pll`/`g3d-safe` 三路（`dts:1376-1381`）⇒ `ramp_init` 走 `panfrost_devfreq.c:185-188` 的"三缺一"分支返回 0，`g3d_ramp_ok = false`，devfreq 完全退回上游行为 | O=是 ⇒ 死点在 **ramp_init 那三条 clk 调用**（§2.1）——这将是对"自研变频代码有罪"的**唯一**支持 | O=否 ⇒ ramp_init 无罪，与 E1/E2 交叉确认 |
| **E4** | `CONFIG_DRM_SIMPLEDRM=n` + 删掉 `/chosen/framebuffer`（`dts` 的 `chosen` 段） | simpledrm 在致命路径上 | simpledrm 洗清 |
| **E5** | `CONFIG_USB_DWC3=n`、`CONFIG_USB_XHCI_HCD=n`、`CONFIG_USB_DWC3_EXYNOS=n` | **USB 栈是凶手**（对应 §3 排名 1） | 转 UFS/MMC 组 |
| **E6** | `CONFIG_DRM_PANFROST=n`（与 E1 机制不同的同一目的，交叉验证 E1 不是 DTS 写错造成的假阳性） | 与 E1 一致 ⇒ E1 可信 | E1、E6 不一致 ⇒ 回去检查 DTS 改动是否引入了别的副作用 |

**E2/E3 的 2×2 判读表**（这是本次最省刷机次数的设计，2 次刷机就能把
`panfrost_devfreq_init` 的三个子步骤切干净）：

| | E2 = 是（OPP 路径去掉就好） | E2 = 否（去掉 OPP 仍死） |
| --- | --- | --- |
| **E3 = 是** | 死点在 `ramp_init` 或 `set_opp`，且 ramp 有份 | 死点在 `ramp_init` |
| **E3 = 否** | 死点在 `set_opp`（§2.2 的链） | 死点在 `gpu_init` 的寄存器访问，与 devfreq 无关 |

**关于 UFS/MMC（§3 排名 2）的特殊说明**：它们的 probe 就是 rootfs 通路，
"关掉它"会让 O 必然为否，实验无判别力。对这两个候选只能用
**"是否进入 panic 重启循环"** 这个二级判据：
内核若走到"找不到 rootfs"会 `panic=10` 后自动重启（设备反复重枚举）；
若卡在 UFS 控制器寄存器访问上，则**永不重启**。两者在"设备是否反复重枚举"上可分辨，
不需要屏幕。若 E1/E2/E3/E4/E5 全为否，下一步就是这一组。

**最后**：若要一次性定位而不做 6 次刷机，优先用 E1（1 次）——
它是唯一能把"panfrost 有没有罪"变成二值事实的实验，而 §1–§3 的源码审计只能给出
"应当无罪"的推断。

---

## 收口：0.389947s 之后到底发生了什么

### 1. 判定：(a) —— 内核确实在 0.39 s 之后停住了；但照片本身不能证明，靠的是"照片里有什么"

#### 1.1 照片不是实时画面，是 VT 回放快照

`console=tty0` 的可见性只有在 fbcon 接管之后才成立。p412（6.6）的完整 dmesg 给了这条链的
每一环（`/tmp/p412-dmesg.txt`，行号为该文件行号）：

| 行 | 时间戳 | 内容 | 含义 |
| --- | --- | --- | --- |
| 306 | `0.354969` | `IOMMU: platform_driver_register ret=0` | 与 7.4 照片最后一行**同一条消息** |
| 307 | `0.355179` | `[drm] G9209 fused XRGB8888-to-ARGB8888 framebuffer copy enabled` | simpledrm 建 device（6.6 专有补丁） |
| 308 | `0.355478` | `[drm] Initialized simpledrm 1.0.0 ... for e2a00000.framebuffer on minor 0` | `drm_dev_register()` 完成 |
| 309 | `0.378949` | `Console: switching to colour frame buffer device 180x160` | **fbcon 接管（可见性起点）** |
| 310 | `0.398082` | `fb0: simpledrmdrmfb frame buffer device` | `register_framebuffer()` 收尾 |
| 311 | `0.398490` | `panfrost 14ac0000.gpu: clock rate = 266000000` | panfrost probe 开始 |

**306 → 309 是 23.98 ms**，其中 307/308/309 全是 `drm_info`/`pr_info`（level 6），
在 `loglevel=4` 下**一条都不上屏**。也就是说在 7.4 上，`0.389947` 之后到 fbcon 接管之间
**不会有任何可见输出**，接管时 fbcon 做的是
`redraw_screen()`——把 VT 核心这期间攒下的整屏字符缓冲（`vc->vc_screenbuf`）
一次性刷到 framebuffer 上。

⇒ **照片里那一整屏（从 `DSHPHY: phy probe enter` 到 `[0.389947] IOMMU: ...`）就是这次回放的内容**，
它天然止于"接管那一刻之前最后一条消息"，也就是 `0.389947`。**这不构成任何"冻结"证据**，
只是 `loglevel=4` + VT 回放的必然结果。

#### 1.2 但"照片里有这屏"反过来证明 console 是活的

回放本身要靠一次全屏 blit：`drm_sysfb_plane_helper_atomic_update()`
（`drivers/gpu/drm/sysfb/drm_sysfb_modeset.c:329-371`）把 DRM fb 拷到
`sysfb->fb_addr`（= `/chosen/framebuffer@e2a00000` 的 `devm_memremap(MEMREMAP_WC)` 映射，
`drivers/gpu/drm/sysfb/simpledrm.c:764-768`），而那正是 S-Boot 配好、DECON 正在扫描的 DRAM。
**照片上能看到正常的 console 字形 ⇒ 这次 blit 成功了 ⇒ fbcon 从 ~0.414 s 起是活的。**
（若 7.4 的 blit 通路坏了，屏幕上只会留着 S-Boot 的画面，绝不会出现内核文字。）

#### 1.3 所以"没有 panic"是有效证词

fbcon 活着 ⇒ 之后任何 `level<4` 的消息都会上屏。而 `panic()` 的第一句是
`pr_emerg`（`kernel/panic.c`，本移植还额外加了 `dsh_diag_panic()`），
`panic=10` 还会在 10 s 后重启——观察到的是"屏幕冻结、不重启"，不是"打印 panic 后重启"。
⇒ **用户态那条 `Attempted to kill init!` 在原始镜像上并没有发生。**

#### 1.4 把上界从 0.7895 收紧到 0.5238

p412 在 `0.399` 之后第一条 **level 3（dev_err，`loglevel=4` 可见）** 的消息**不是** pwm 那条，
而是更早的一条：

```
334  [    0.702651] mbr-touchkey 0-0020: error -ENXIO: touchkey controller does not respond
```
——但比它更早的还有：

```
323  [    0.523773] brcmfmac 0000:01:00.0: Direct firmware load for brcm/brcmfmac4358-pcie.samsung,zeroflte.bin failed with error -2
```
这条来自 `request_firmware_direct()` 的 `dev_err()`（`drivers/base/firmware_loader/main.c`），
**level 3，`loglevel=4` 一定上屏**。它在 7.4 的 initcall 顺序里也一定存在：

```
__initcall__kmod_exynos_iommu__544_..._exynos_iommu_init6        ffffffc081397334   ← 最后可见行
__initcall__kmod_samsung_dsim__683_..._samsung_dsim_driver_init6 ffffffc081397344
__initcall__kmod_simpledrm__692_..._simpledrm_platform_driver_init6 ffffffc081397348
__initcall__kmod_panfrost__706_..._panfrost_driver_init6         ffffffc08139734c   ← panfrost
__initcall__kmod_loop__707_..._loop_init6                        ffffffc08139735c
__initcall__kmod_tun__..._tun_init6                              ffffffc081397420
__initcall__kmod_brcmfmac__767_..._brcmfmac_module_init6         ffffffc081397428   ← 0.5238 哨兵
__initcall__kmod_dwc3__712_..._dwc3_driver_init6                 ffffffc081397440
__initcall__kmod_dwc3_exynos__665_..._dwc3_exynos_driver_init6   ffffffc081397444
__initcall__kmod_cypress_mbr_touchkey__667_..._mbr_touchkey_driver_init6 ffffffc081397500
```
（`CONFIG_BRCMFMAC=y` + `CONFIG_BRCMFMAC_PCIE=y`，见 `configs/g9209-7.4-rc5.config`，
所以它确实是启动期 initcall，不是模块；6.6 同样 `=y`，两版可对齐。）

⇒ **修正后的死亡窗口：`0.389947 s < T < ≈0.5238 s`**（以 6.6 时间为代理，同一相对顺序），
宽度只有约 134 ms，里面真正会碰硬件的只剩三个 initcall：

```
samsung_dsim  （本 DTB 无 DSI 节点 → 空转）
simpledrm     （只碰 DRAM）
panfrost      （碰 0x14AC0000）
brcmfmac      （碰 PCIe BAR / 0x1c200000 + 其 config 空间）
```

**结论：继续找"挂死"这个 bug 是有意义的**，但要找的范围已经不是"panfrost 附近一大片"，
而是这 134 ms 之内、能碰外设总线的三个 initcall（加 `dwc3` 作边界外 3 ms 的邻近候选）。

---

### 2. (a) 前提下 simpledrm 与 dwc3 的具体机制

#### 2.1 simpledrm：**挂不了总线**（唯一后果是慢）

它一次 IP 寄存器访问都没有：

* `simpledrm.c:764` `screen_base = devm_memremap(dev->dev, mem->start, resource_size(mem), MEMREMAP_WC)`
  → 目标 `0xe2a00000`，DTB 里 `reserved-memory { framebuffer@e2a00000 { ...; no-map; } }`，
  是 DRAM，不是 MMIO；
* 另一条分支 `simpledrm.c:770-808` 用 `devm_ioremap_wc()`，只有 `mem` 不是 system RAM 时才走，
  本板不走；
* 每次刷新只是 `drm_sysfb_modeset.c:356-363`：`iosys_map_incr(&dst, ...)` 后
  `blit_to_crtc(...)`，写的是同一块 DRAM；
* `drm_aperture_acquire_from_firmware()` / `drm_aperture_remove_conflicting_framebuffers()`
  只是内核里的资源登记，不产生总线事务。

**唯一代价**：fbcon 接管时的一次全屏 blit = 1440×2560×4 = **14.7 MB** 的 WC 拷贝。
在 6.6 上这段花了 `0.355478 → 0.378949` = 23.5 ms（行 308→309）。7.4 因为丢了融合拷贝补丁
（见 §3）会退化成"逐行 staging + memcpy_toio"，可能慢几倍——**是慢，不是死**。

⇒ **simpledrm 排除**。（它若失败会是 `simpledrm_probe()` 返回错误，`dev_err` 上屏，而不是静默。）

#### 2.2 dwc3 / dwc3-exynos：机制成立，但落点正好在收紧后的哨兵之外

真要挂，落点会很具体：

* `drivers/usb/dwc3/dwc3-exynos.c:61-79`：`devm_clk_get()` 后**逐个 `clk_prepare_enable()`**；
  这些 clock 的父在 **CMU_FSYS1**。本工程已经在 `exynos7420-zeroflte.dts:1296-1306`
  记录过同类死法："`clk_get` 能成功，然后挂死在 `clk_enable` 写某个 CMU_FSYS1 gate 寄存器
  的时候"。即**挂点在 `clk_prepare_enable()` 写 CMU_FSYS1，而不是 USB 寄存器**。
* `drivers/usb/dwc3/core.c:2310` `devm_ioremap_resource()` 之后，`:1008`
  `reg = dwc3_readl(dwc, DWC3_GSNPSID);` 是**第一处 USB 寄存器读**（0x1540C100 一带）。
  若 `apb_clk`/`ref_clk` 没真正开，这一读会让 AXI 停摆，且 stalling 不会返回错误码。
* 之后 `dwc3_core_init()` 还会 `readl_poll_timeout()` 轮询软复位——那个会超时返回，
  **不是**静默挂死；静默挂死只可能发生在 `:1008` 那一读或 `clk_prepare_enable()` 那几写。

**但 6.6 在同一块板上把 dwc3 跑通了**：p412 行 327-328
`[0.527169] exynos-dwc3 soc@0:usb@15400000: supply vdd33 not found, using dummy regulator`
（`supply ... not found` 是 `dev_warn`，level 4，**`loglevel=4` 不上屏**），
随后 USB 正常（行 329 `usbcore: registered new interface driver usb-storage`）。⇒ 硬件通。
7.4 侧唯一的差异是 DT/PHY（`phy-exynos7-ufs.c` 等端口改动）与上游 dwc3 本身的版本差，
端口**没有**动 `drivers/usb/dwc3/`。

⇒ **dwc3 保留为候选，但排在"窗口内三个"之后**：按 §1.4 收紧的时间线，它出现在
`0.527169`，比 `0.523773` 的 brcmfmac 哨兵晚 3 ms。3 ms 在测量噪声内，所以既不能宣告无罪，
也不能当第一嫌疑。

#### 2.3 顺带说明：为什么 i2c 那四个（touchkey / stmfts / max77843×2）证据偏弱

它们都会打 `dev_err`：`drivers/input/keyboard/cypress-mbr-touchkey.c:149-152`
`i2c_smbus_read_byte_data()` 失败即
`dev_err_probe(..., "touchkey controller does not respond")`（level 3，上屏），
p412 行 334 就是它，在 `0.702651`。而 7.4 的照片里没有这一条 —— 但按 §1.4，
`0.5238` 的哨兵比它更早，所以**这一条缺席不能用来给 touchkey 定罪**，
只能说明死在 `0.5238` 之前，那时它们还没轮到。

---

### 3. `simpledrm-g9209-copy.h` 丢失的影响：**只影响性能，不影响 console 初始化/fbcon 接管**

#### 3.1 6.6 里它是什么

`drivers/gpu/drm/tiny/simpledrm.c`（6.6）：

* `:491-520` `simpledrm_g9209_blit()`：把 `simpledrm_blit()` 的
  "转换 + `memcpy_toio()`"融合成一个循环；
* `:502-504` 的入口守卫：`!sdev->g9209_fast_blit || src->is_iomem ||
  fb->format->format != DRM_FORMAT_XRGB8888` → `return false`（**退回通用路径**）；
* `:761-764` 使能条件：`of_machine_is_compatible("samsung,zeroflte") &&
  format->format == DRM_FORMAT_ARGB8888`，并打印
  `"G9209 fused XRGB8888-to-ARGB8888 framebuffer copy enabled"`（= p412 行 307）。

它的注释自己写清了定位（`:486-490`）：

```
/* The G9209 firmware scans ARGB8888 RAM, while Mutter supplies XRGB8888.
 * The generic helper stages and converts every line before memcpy_toio().
 * Fuse these operations for this board's Normal-NC/WC framebuffer RAM; the
 * opaque alpha is still required by the firmware's existing display setup. */
```

**关键在 "Fuse these operations"**：说明**通用路径本来就会做转换并把像素送进
framebuffer RAM**，这个补丁只是把"逐行 staging 缓冲区 + `memcpy_toio`"合成一趟。
它是一个**性能补丁**，不是"让画面能显示"的功能补丁。

#### 3.2 7.4 的对应分层

7.4 把 simpledrm 移到了 `drivers/gpu/drm/sysfb/`，并且把 blit 抽成共享层：

* `sysfb/drm_sysfb_modeset.c:201` `drm_sysfb_get_blit_func(dst_format, src_format)`
  —— 按 (目标格式, 源格式) 选 blit 函数；
* `:268-275` 在 atomic_check 里选好存进 `sysfb_plane_state->blit_to_crtc`；
* `:329-371` `drm_sysfb_plane_helper_atomic_update()` 按 damage 逐块
  `blit_to_crtc(&dst, &dst_pitch, shadow_plane_state->data, fb, &damage,
  &shadow_plane_state->fmtcnv_state)`，`dst` 起点就是 `sysfb->fb_addr`。

也就是说：**"把像素送进 DECON 扫描的那块 RAM"这件事在 7.4 的上游代码里照样有**，
只是没有 G9209 的融合优化。丢了补丁的后果是：

1. 每次刷新走 `drm_fb_blit()` 的通用实现（逐行 staging + `memcpy_toio`），
   14.7 MB 全屏重绘会明显变慢（6.6 是 23.5 ms，7.4 可能 50–100 ms 量级）；
2. 格式转换仍然正确：`drm_fb_blit()` 的 XRGB→ARGB 路径同样把 alpha 置 `0xff`
   （这正是 6.6 注释里 "opaque alpha is still required" 那句话的意思）；
3. **`fbcon` 接管与 console 初始化完全不依赖它**：接管由
   `register_framebuffer()` → `fbcon_fb_registered()` → `do_take_over_console()` 驱动，
   与 blit 用哪套实现无关。

⇒ **不会造成"屏幕黑掉但内核还活着"。** 唯一残余的理论风险是"alpha 字节被写成 0 且 DECON 做
alpha blending"，但照片证明文字正常上屏（§1.2），这条也被实测否掉了。

**建议（不在本次执行）**：把 6.6 的 `simpledrm-g9209-copy.h` + `simpledrm_g9209_blit()`
按 7.4 的新分层移植成 `drm_sysfb_get_blit_func()` 的一个特化项（在
`drm_sysfb_modeset.c:201` 那张表里加 XRGB8888→ARGB8888 的融合实现），
而不是塞回 `simpledrm.c`——7.4 里 simpledrm 已经不管 blit 了。

---

### 4. 本次收口的三条可执行结论

1. **不要再用"屏幕冻结"当判据**：`loglevel=4` 下 `0.3899` 之后到 `0.5238` 之间的所有消息
   都是 level ≥ 6，本来就看不见；照片内容 = VT 回放，天生止于 `0.389947`。
   判据只有两个：**下一次启动时 uniLoader 打出的 `dsh_marker`**（`do_one_initcall` 会写入
   即将执行的 initcall 函数地址，见 §实验 0），以及**是否出现 `0.5238` 那条 brcmfmac `dev_err`**。
2. **窗口已收到 134 ms**（`0.389947 ~ 0.5238`），硬件候选只剩 simpledrm（可排除）、
   panfrost（§前文已排除）、**brcmfmac/PCIe**；dwc3 在窗口外 3 ms 处待定。
   下一步该做的是给这三个各刷一次"只关一个"的镜像，而不是继续在 panfrost 里找。
3. **显示/GPU 路径本身不需要修**（simpledrm 只碰 DRAM、panfrost probe 与 6.6 等价、
   copy 补丁缺失只影响性能）。真正要修的是 §1.3 排除掉的那条用户态交接问题
   （`/init` 的 `argc != 1` 守卫）——它和显示/GPU 无关。
