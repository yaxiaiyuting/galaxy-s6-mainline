# B1 审计 — 0.39–0.79 s 时间窗内“新写 / 大改 / 会摸硬件”的驱动（7.4-rc5 g9209 移植版）

审计员：src-drivers（只读审计；未修改任何源码，未接触真机，未发网络请求）
生成日期：2026-12-05

基线：

| 代号 | 路径 |
|---|---|
| **PORT** | `/home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209` |
| **VAN** | `/home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-vanilla`（净上游 v7.4-rc5） |
| **P412** | `/home/duanjb666/linux7420/linux-6.6`（同板、真机连续 15 天 uptime 的 6.6 版） |
| **BUILD** | `/home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209-build`（实际刷入构建） |

> 全文 `文件:行号` 默认指 **PORT**，另有标注者除外。所有“两版相同/不同”的结论都用 `diff -u` 或 `md5sum` 实测，不是估计。

---

## 结论摘要

| 编号 | 判定 | 一句话结论 |
|---|---|---|
| B1-1 | **[无问题]** | `cypress-mbr-touchkey.c` 与 P412 **逐字节相同**（md5 `44b77188…` 两版一致）。它在 P412 上的第一条可见日志是 0.5418 s 的 `dev_err_probe`，晚于死点 ⇒ 不可能主因。 |
| B1-2 | **[语义走样]** | `stmfts.c` 的 7.4 版 = 上游 7.4 重构（`guard()/scoped_guard()`、`devm_regulator_bulk_get_const`、拆函数、`dev_groups`）+ 我们加的 `reset_gpio` / `powered` 补丁。**没有**任何忙等/死循环；但有 4 类“静默失败”会让它 probe 后既不打印也不返回（见 §2.2、§5）。 |
| B1-3 | **[语义走样]** | `max77843-charger.c` / `max77843_fuelgauge.c` 相对 P412 的唯一代码改动是**删掉 `.remove` 回调**（7.4 把 `platform_driver.remove` 签名统一后的正确适配）。逻辑零改动；probe 首步就是单次 i2c 读并有 `dev_err`，失败必上屏。 |
| B1-4 | **[无问题]** | `s2mpb02-regulator.c` 与 P412 逐字节相同（md5 `a2237aa3…`），**且 DTS 里故意不挂节点**（`exynos7420-zeroflte.dts:1025-1031` 注释明说）⇒ 该驱动在本板上永不 probe。 |
| B1-5 | **[无问题]** | `dsh-s2mps15-cpu.c` 与 P412 逐字节相同（md5 `f2e9987f…`）；更关键的是 initcall 地址证明它跑在 `exynos_iommu_init` **之前**，而 `exynos_iommu_init` 的 `pr_emerg` 已经打出来了 ⇒ 它已完成，反证“没挂”。详见 §0。 |
| B1-6 | **[无问题]** | `s2mps11.c` 在本次构建里**根本没有编译**：`.config` 无 `CONFIG_REGULATOR_S2MPS11`、BUILD 里没有 `s2mps11.o`、DTS 里也没有 `samsung,s2mps11*` 节点。它与 6.6 的 1041 行差异 **全是死代码**，与本次死机无关。 |
| B1-7 | **[语义走样]** | `i2c-gpio.c` 的 7.4 差异 **100% 来自上游**（共享 SCL、非 devm `gpiod_get`、自带 `lock_ops`、`skip_bit_test`），我们只加了 `dsh_diag_note(0x71/0x72)` 两行（VAN↔PORT 的 diff 只有这两行 + 一个 include）。**定时参数一个没变**：`udelay=5 µs`、`timeout=msecs_to_jiffies(100)`、`retries=3`。 |
| B1-8 | **[语义走样]** | `i2c-algo-bit.c` 7.4 的**唯一行为变化**是 `if (bit_test && !bit_adap->skip_bit_test)`（`:642`）。本板四条 i2c-gpio 都写 `<scl-gpios = <&gpio N (FLAGS)>>`（2 个 cell）⇒ `skip_bit_test=1` ⇒ **`test_bus()` 在 7.4 被整段跳过**（6.6 会跑）。方向是“更宽松”，不会造成挂死。 |
| B1-9 | **[无问题]**（并修正任务前提） | 板级 DTS **源码**只差一行 `#include`（`dt-bindings/pinctrl/samsung.h` → `exynos-pinctrl.h`），且两个头文件的宏值**逐个相同**（`PULL_UP=3`、`FUNC_OUTPUT=1`、`FUNC_EINT=0xf`、`EXYNOS7_PIN_DRV_LV1=0`）。**编译后 DTB** 只差 34 行：`tmuctrl0` alias 消失 + 5 个节点多了个 `samsung,exynos7-*` 前缀 compatible——而这 5 个前缀在两个树里**都没有任何驱动匹配**，绑定不变。我这四个设备的节点在 DTB 里**完全一致**（§3 逐字节比对）。 |
| B1-10 | **[可致挂死]**（条件性，唯一一条） | 本范围内唯一能造成“静默永久停住”的机制是 **jiffies/tick 冻结**：`msleep(150)`（`cypress-mbr-touchkey.c:130`）、`msleep(20)/msleep(50)`（`stmfts.c:603/614`）、`wait_for_completion_timeout(1000 ms)`（`stmfts.c:329`）、`sclhi()` 里的 `time_after(jiffies, start + timeout)` 忙等（`i2c-algo-bit.c:88-102`）——全部以 tick 为时间基准。tick 活 ⇒ 全都有限；tick 死 ⇒ 全都永久。 |
| B1-11 | **[无问题]**（但给出更强上界） | 本范围内**第一条会 guaranteed 上屏的日志**是 `cypress-mbr-touchkey.c:151` 的 `dev_err_probe("touchkey controller does not respond")`（KERN_ERR=3 < loglevel 4，P412 实测在 0.5418 s 打出）。7.4 没打出 ⇒ **死点可收紧到 0.389947 s < T < 0.5418 s**，不必等到 0.79 s。 |

**一句话总因（本范围）**：任务书列的 8 组驱动在 7.4 上都不是“新写的坏代码”——`cypress-mbr-touchkey` / `s2mpb02-regulator` / `dsh-s2mps15-cpu` 与能跑的 6.6 **逐字节相同**；`max77843-{charger,fuelgauge}` 只删了一个空 `.remove`；`s2mps11.c` 未参与构建；`i2c-gpio.c` 只多了两行探针；改动最大的 `stmfts.c` 也只是上游重构 + 两个 inert 补丁。它们对本次死机的价值有两条：① 把上界从 0.79 s 收紧到 **0.5418 s**；② 提供 **0x71/0x72/0x80…0x85 六个已存在的地面探针**，配合 `do_one_initcall()` 里已有的 `dsh_mark(fn)`，可以在**不重刷诊断镜像**的前提下把死点定位到**单个 initcall**。

---

## 0. 决定性前提：initcall 顺序表（这是本报告后面所有“谁先谁后”的依据）

`_BUILD/System.map` 里各 initcall 槽的地址（同 level 内按地址递增执行）：

```
L4 (subsys)  0xffffffc081396db4  max77843_i2c_init4        (MFD，本板无 0x66 节点 → 不 probe)
             0xffffffc081396dfc  i2c_gpio_init4             ★ 四条 i2c-gpio 适配器在这里创建

L6 (device)  0xffffffc081397198  exynos5_usb3drd_phy_init6
             0xffffffc0813972cc  s2mpb02_driver_init6       (无节点 → 空)
             0xffffffc0813972d0  dsh_driver_init6           ★ dsh-s2mps15-cpu（本范围）
             0xffffffc081397334  exynos_iommu_init6         ← 打出 "IOMMU: platform_driver_register ret=0"
             0xffffffc08139734c  panfrost_driver_init6
             0xffffffc081397430  vfio_iommu_type1_init6
             0xffffffc081397500  mbr_touchkey_driver_init6  ★（本范围）
             0xffffffc08139750c  stmfts_driver_init6        ★（本范围，注意 PROBE_PREFER_ASYNCHRONOUS）
             0xffffffc08139752c  exynos5_i2c_driver_init6   ← hsi2c_7 控制器 probe（stmfts 的宿主总线）
             0xffffffc081397558  max77843_fg_init6          ★（本范围）
             0xffffffc08139755c  max77843_chg_init6         ★（本范围）
```

由此得到两条硬结论，后面反复用到：

1. **`exynos_iommu_init`（打出 0.389947 那条 pr_emerg 的 initcall）之前的全部 L6 项都已经返回**，其中包含 `dsh_driver_init`（dsh-s2mps15-cpu）和全部 L4（含 `i2c_gpio_init`）。⇒ 这两个东西**已被现有日志反证为“没挂”**，不需要再花真机时间验证。
2. 死点在 `exynos_iommu_init` 之后、`mbr_touchkey_driver_init` 的第一个可见日志之前。这一段里的 L6 项只有：`panfrost_driver_init`、`vfio_iommu_type1_init`、`mbr_touchkey_driver_init`、`stmfts_driver_init`、`exynos5_i2c_driver_init`。

---

## 1. Q1 — 每个驱动 probe 里“可能永不返回”的路径（逐函数）

判据：`while(!cond)` / `for(;;)` / 忙等状态位 / 原子上下文里的 `msleep` / 自旋锁里做 i2c / `regulator_get`+`enable` 死锁链 / `of_get_named_gpio` 失败后继续用。

| 驱动 | 位置 | 形态 | 是否有界 | 判定 |
|---|---|---|---|---|
| `cypress-mbr-touchkey.c` | `:130` `msleep(150)` | 睡眠 | **依赖 tick** | 条件性风险 |
| | `:149-152` `i2c_smbus_read_byte_data` | i2c 传输（底层是 `i2c-gpio` 位操作） | 依赖 `timeout=100 ms` + tick | 条件性风险（见 §4） |
| | `:187-193` `devm_request_threaded_irq` | 无自旋锁、无等待 | 是 | 无问题 |
| `stmfts.c` | `:603` `msleep(20)`、`:614` `msleep(50)`、`:553/:556` `msleep(20/50)`（仅当有 `reset-gpio`） | 睡眠 | **依赖 tick** | 条件性风险 |
| | `:322-334` `stmfts_command()` → `:329 wait_for_completion_timeout(1000 ms)` | 等 IRQ 完成量 | **依赖 tick**，且 probe 里最多连打 6 次 ⇒ 最坏 6 s 纯超时 | 条件性风险（不打印、不崩，看着就像挂死） |
| | `:309-318` 线程化 IRQ handler 里 `guard(mutex)` + i2c | 睡眠上下文，合法 | 是 | 无问题 |
| | `:329` 在 probe 里等 IRQ——**但 `:612` 之前就 `enable_irq()`** | 顺序正确 | 是 | 无问题 |
| `max77843-charger.c` | `:604-630` `max77843_chg_unlock()`：`for (i<10)` + `msleep(20)` | 有界循环（最坏 200 ms） | 是 | 无问题 |
| | `:639-676` `write_verify()`：`for(i<2)` + `usleep_range(1000,2000)` | 有界 | 是 | 无问题 |
| | `:823` `msleep(800)` | **只在 `charge_enable=1` 时**才走（`:324 static bool charge_enable;` 默认 false），且不在 probe 主路径（`max77843_chg_apply()` 由 sysfs/参数门控） | 是 | 无问题（probe 不会走到） |
| | `:953-975` probe 首步 `max77843_chg_read(CHG_INT_OK)`，失败 `dev_err` + 返回 `-ENODEV` | 单次 i2c 读 | 是 | 无问题 |
| `max77843_fuelgauge.c` | `:257` probe 首步单次 `i2c_smbus_read_word_data`，失败 `dev_err` + `-ENODEV` | 单次读 | 是 | 无问题 |
| | `:62` `mutex_lock(&fg->lock)` 包住 i2c 读 | 互斥量，非自旋锁 | 是 | 无问题 |
| `s2mpb02-regulator.c` | `:76` 单次 `regmap_read` | 单次读 | 是 | 无问题（且无 DTS 节点，永不 probe） |
| `dsh-s2mps15-cpu.c` | `:242` `dsh_read()`；`dsh_enable()`/`dsh_is_enabled()` 由 regulator core 在 `regulator_register()` 内因 `regulator-always-on` 触发 | 全部单次 i2c | 是 | 无问题 |
| `i2c-gpio.c` | `:94-99` `i2c_gpio_lock_bus()`：`rt_mutex_lock_nested(&adap->bus_lock)` + `rt_mutex_lock(&scl->lock)` | 两个 rt_mutex，固定加锁顺序 | 是（无环） | 无问题 |
| | `:236` `wait_for_completion_interruptible()`、`:252/:283` `udelay` | **只在 `CONFIG_I2C_GPIO_FAULT_INJECTOR` 里**（`.config` 未开） | — | 不参与编译 |
| | `:164-173` `udelay(bit_data->udelay/…)` | 每 bit 5 µs | 是 | 无问题 |
| `i2c-algo-bit.c`（i2c-gpio 的 xfer 内核） | `:76-110` `sclhi()`：`while (!getscl(adap))` + `time_after(jiffies, start + adap->timeout)` + `cpu_relax()` | **唯一的忙等** | **依赖 tick**：tick 活则 ≤100 ms/bit，tick 死则永久 | **条件性风险（本范围最重要的一条）** |
| | `:231-300` `test_bus()` | 7.4 因 `skip_bit_test` 被跳过 | — | 无问题 |

**结论**：本范围**没有任何 `for(;;)`、没有自旋锁里做 i2c、没有 `of_get_named_gpio` 用法、没有 regulator 环**。全部风险都收敛到同一件事：**这些等待与超时都以 `jiffies` 为基准**。tick 一死，最先“静默消失”的正是本窗口的这几行——这正是 A1 审计第 9 条（“jiffies 冻结后任何 msleep/wait 永久挂死”）在驱动层的落点。

---

## 2. Q2 — 逐驱动逐行对照（6.6 → 7.4）

### 2.1 `drivers/input/keyboard/cypress-mbr-touchkey.c`

**代码差异：无。** `md5sum` 两版同为 `44b77188aa9d5290f3aeca6975550abd`（BUILD 里 `drivers/input/keyboard/cypress-mbr-touchkey.o` 存在，`System.map:46634 mbr_touchkey_probe`，确认编进去了）。

与 6.6 的差异**只可能来自外部**（regulator core / i2c core / GPIO / DTS）。逐项核对：

| 依赖 | P412 | PORT(7.4) | 影响 |
|---|---|---|---|
| `devm_regulator_get_enable(dev,"vdd")` `:124` | 缺 supply → **dummy regulator**，返回 0 | 同（`drivers/regulator/devres.c` 两版 `_devm_regulator_get_enable()` 语义相同，仅 `int get_type` → `enum regulator_get_type`） | 一致：拿不到真电源也**不会** defer，会继续往下走 |
| `msleep(150)` `:130` | tick 驱动 | 同 | 一致 |
| `i2c_smbus_read_byte_data` `:149` | 芯片没电 → `-ENXIO` | 同 | 一致：返回错误、`dev_err_probe` 上屏 |
| `client->irq <= 0` `:107` | DTS 有 `interrupts` | 同（DTB `interrupts = <0x00 0x02>`） | 一致 |

**语义走样清单：空。**
**结论：[无问题]** —— 代码零改动，DTS 节点字节一致，失败路径有 `dev_err` 上屏。它不但不是主因，还是**收紧死点上界的最好标尺**（见 B1-11）。

### 2.2 `drivers/input/touchscreen/stmfts.c`

`diff -u P412 PORT` 得到三类差异：**（A）上游 7.4 重构**、**（B）移植期新增的 reset/电源状态机**、**（C）DSH 探针**。逐条列（按“能否导致挂死”排序）：

| # | 类别 | 位置 | 内容 | 能否致挂死 |
|---|---|---|---|---|
| 1 | B | `:708-712` | **新增** `devm_gpiod_get_optional(dev,"reset",GPIOD_OUT_HIGH)`；`power_on()` `:606-607` 若拿到就 `stmfts_reset()`（`gpiod 1 → msleep(20) → gpiod 0 → msleep(50)`，`:550-557`） | 否。本板 DTS **没有** `reset-gpios`（`exynos7420-zeroflte.dts:1121-1148` 通篇无此属性；全树唯一的 `reset-gpios` 在 `:1974`，属别的设备）⇒ 恒为 NULL，整段 inert |
| 2 | B | `:107`+`:626`+`:640-645` | **新增** `bool powered`；`power_off()` 在 `!powered` 时直接返回（防止 resume 失败后二次 `disable_irq`+`regulator_bulk_disable`） | 否（是修 bug，不是引入 bug） |
| 3 | A | `:700-704` | `devm_regulator_bulk_get(&dev,n,sdata->regulators)` → `devm_regulator_bulk_get_const(dev,n,stmfts_supplies,&sdata->supplies)`；`stmfts_supplies[]` 变成 `static const`（`:74-77`） | 否。语义等价（都是 non-optional，缺 supply → `-ENODEV`） |
| 4 | A | `:312` `:351` `:385` | `mutex_lock/unlock` → `guard(mutex)` / `scoped_guard(mutex,…)` | 否（自动释放，比原来更安全） |
| 5 | A | `:529-548` `:550-557` `:559-587` `:590-627` | `stmfts_power_on()` 被拆成 `read_system_info()` / `reset()` / `configure()` / `power_on()` 四段 | 否。**执行顺序与 6.6 完全相同**：`regulator_bulk_enable → msleep(20) → [reset] → read_info → enable_irq → msleep(50) → SYSTEM_RESET/SLEEP_OUT/…`（6.6 里是同一序列，只是写在一个函数里） |
| 6 | A | `:457-462` | `if (err)` → `if (err < 0)` + `if (err != sizeof(status)) return -EIO;`（sysfs 读状态，不在 probe 路径） | 否 |
| 7 | A | `:859-866` | sysfs 属性改用 `ATTRIBUTE_GROUPS` + `.dev_groups`（去掉 `devm_device_add_group`） | 否 |
| 8 | A | `:690` `:806` | `devm_kzalloc` → `devm_kzalloc_obj`；`sprintf` → `sysfs_emit` | 否 |
| 9 | A | `:867` | `probe_type = PROBE_PREFER_ASYNCHRONOUS`（6.6 也有，非新增） | **间接有关**：见 §5.3（异步 probe 与 initcall 顺序解耦） |
| 10 | C | `:683 :706 :752 :762 :764` | `dsh_diag_note(0x80…0x85)` 六个探针 | 否（但这是本次实验的主要抓手） |

**probe 失败的可观测性（关键）**：`:762-767`

```c
	dsh_diag_note(0x83, "stmfts:power_on_begin");
	err = stmfts_power_on(sdata);
	dsh_diag_note(err ? 0x84 : 0x85, err ? "stmfts:power_on_fail" : "stmfts:power_on_ok");
	if (err)
		return err;          /* ← 裸 errno，没有 dev_err！ */
```

⇒ `stmfts_power_on()` 里的任何 i2c 失败（例如触摸 IC 没上电 → `stmfts_read_system_info()` `:536` 返回 `-ENXIO`）在**屏幕上完全不可见**（loglevel 4 看不到，而且连 KERN_ERR 都没有）。6.6 同一处也是裸 `return err`，所以这不是移植退化，而是原生设计的盲区——但它解释了为什么“7.4 没打触摸相关错误”不能证明“触摸没 problem”。

### 2.3 `drivers/power/supply/max77843-charger.c`

`diff -u P412 PORT` 全文只有两处：

```diff
@@ -1057,11 +1057,6 @@
-static int max77843_chg_platform_remove(struct platform_device *pdev)
-{
-	return 0;
-}
@@ -1070,7 +1065,6 @@
 	.probe = max77843_chg_platform_probe,
-	.remove = max77843_chg_platform_remove,
```

（`:1066-1072`）。即 **`.remove` 回调被删**——这是 7.4 把 `platform_driver.remove` 统一成 `void (*)(struct platform_device *)` 之后的正确适配（原函数 `return 0`，删掉等价）。**逻辑零改动**。

**语义走样清单**：仅 #1（`.remove` 删除），无挂死可能。

**可观测性**：probe 首步 `:968-975` 单次读 `CHG_INT_OK`，失败 `dev_err("charger does not respond")` ⇒ 必上屏。后续 `dump_regs()` 16 个寄存器（`:717-760`）在每次读失败时也 `dev_err`。所以“充电器 probe 跑到过”一定会在屏幕上留下痕迹。

### 2.4 `drivers/power/supply/max77843_fuelgauge.c`

同 2.3：唯一差异是删 `.remove`（`:320-330`）+ 一行注释换行（`:275`）。`max77843_fg_probe_common()` `:241-262` 首步单次读 `MAX77843_FG_REG_STATUS`，失败 `dev_err("fuel gauge does not respond")` ⇒ 必上屏。

**注意一处历史坑（两版都有，与 7.4 无关）**：`:281-287` 的注释说明必须传 `drv_data`，否则 `power_supply_changed_work → get_property` 里 NULL 解引用。两版都已修好。

### 2.5 `drivers/regulator/s2mpb02-regulator.c`

与 P412 **逐字节相同**（md5 `a2237aa3db65f518f0cb3aff86238564`）。
**且永不 probe**：DTS 的 `i2c-s2mpb02`（`:1014-1031`）里**故意没有子节点**，注释原文：

```
		 * S2MPB02 只用到 LDO17（tsp_avdd）。mainline 有
		 * drivers/regulator/s2mpb02-regulator.c，但只支持 LDO17。
		 * 这里不挂驱动节点 —— 用用户态 i2cset 写，避免驱动
		 * probe 失败导致整个总线设备注册中断。
```

⇒ **[无问题]**，且不占用任何启动时间。

### 2.6 `drivers/regulator/dsh-s2mps15-cpu.c`

与 P412 **逐字节相同**（md5 `f2e9987faa6ec4fdab1a62d27106afd5`）。这是本范围里**唯一在 0.389947 s 之前就摸硬件**的驱动（L6 地址 `0x813972d0` < `exynos_iommu_init` 的 `0x81397334`），其 probe（`:187-250`）做：

1. `of_get_child_by_name(np,"buck2"/"buck3")`（纯 DT 解析）；
2. `devm_regulator_register()` → 因 DTS 带 `regulator-always-on`（`:1085/`:1095`）→ `set_machine_constraints()` 内部会调 `_regulator_do_enable()` → `dsh_enable()` → **i2c 读+写**（`:134-138`）；
3. `dsh_read(p, b->ctrl2, &v)` 再读一次并 `dev_info`（`:242-245`）。

全部单次 i2c，走 `i2c_s2mps15`（gpg3-0/1 位操作）。**而 `exynos_iommu_init` 的 pr_emerg 已经打出来了 ⇒ 这个 probe 已经返回** ⇒ 对本死机**无嫌疑**（这是 §0 推论 1 的直接应用，不需要再做真机实验）。

### 2.7 `drivers/regulator/s2mps11.c`

| 证据 | 事实 |
|---|---|
| `BUILD/.config` | 只有 `CONFIG_REGULATOR_S2MPS15_CPU=y`、`CONFIG_REGULATOR_S2MPB02=y`；**没有** `CONFIG_REGULATOR_S2MPS11` |
| `BUILD/drivers/regulator/` | 有 `s2mpb02-regulator.o`、`dsh-s2mps15-cpu.o`；**没有 `s2mps11.o`** |
| `BUILD/System.map` | 无任何 `s2mps11` 相关符号 |
| DTS | `grep "samsung,s2mps"` 在整个 `exynos7420-zeroflte.dts` 里 **0 命中** |
| 行数 | P412 1253 行 → PORT 2294 行，但 PORT 与 VAN 的 `diff` **为空**（即这 1041 行全是上游 6.6→7.4 的演进：s2mps13/14/15/16/17 合并 + `s2mps11_regulator_irq` 重构） |

⇒ **P412 开 `=y`、7.4 关掉了**，是本板构建配置的一处**变化**（值得记录），但**不可能导致本次挂死**：没有节点就没有 probe，没有代码就没有执行。[无问题]

### 2.8 `drivers/i2c/busses/i2c-gpio.c`（+ `drivers/i2c/algos/i2c-algo-bit.c`）

**先厘清责任**：`diff VAN PORT` 只有 3 处，全是我们加的探针：

```diff
+#include <linux/dsh_diag.h>
+	dsh_diag_note(0x71, "i2c-gpio:get_sda");   /* DSH 探针 */
+	dsh_diag_note(0x72, "i2c-gpio:sda_ok");
```

（`:12`、`:563`、`:567`）。**其余 P412→PORT 的 167 行差异 100% 是上游 6.6→7.4 的演进**，不是我们改的。逐条（按“能否致挂死”排序）：

| # | 位置 | 6.6 | 7.4 | 判定 |
|---|---|---|---|---|
| 1 | `:390-518` `i2c_gpio_create_scl/lookup_scl/cleanup_scl` | 无（`priv->scl` 是裸 `gpio_desc*`） | 新增“共享 SCL”机制：`struct i2c_gpio_scl_data`（含 `rt_mutex lock`）+ 全局链表 + `refcount`；`lookup_scl()` 在“条目已存在但 `scl->gpio` 还是 NULL”时返回 **`-EPROBE_DEFER`**（`:496-497`） | **本板不触发**：`i2c_gpio_scl_matches()`（`:451-459`）要求 `args.fwnode` 相同且 `args.args` 相同；本板四条总线分别是 `gpd1-3` / `gpg3-3` / `gpg3-1` / `gpd2-3`（DTB `scl-gpios` 实测，见 §3），**两两不同** ⇒ 永不共享、永不 defer |
| 2 | `:94-99` `i2c_gpio_lock_ops` | 无（用 core 默认 `rt_mutex_lock_nested(&adap->bus_lock,…)`） | 新增 `lock_bus/trylock_bus/unlock_bus`：**先** `adap->bus_lock` **再** `scl->lock`，两处顺序一致 | 无环、无自反，不会死锁。SCL 不共享时 `scl->lock` 只被本适配器用 |
| 3 | `:358-390` `i2c_gpio_get_desc()` | `devm_gpiod_get()` / `devm_gpiod_get_index()` | `gpiod_get()` / `gpiod_get_index()`（**手动生命周期**，配 `:646-650` 的 `gpiod_put`） | 只影响 remove 路径；`i2c-gpio` 在这里是 `subsys_initcall` 注册的内建驱动，不 remove ⇒ 无影响 |
| 4 | `:584` | — | `bit_data->skip_bit_test = !!priv->scl->args.fwnode;` | 见 §4.2：**跳过 `test_bus()`**，方向是更快、更宽松 |
| 5 | `:612` | `adap->class = I2C_CLASS_HWMON \| I2C_CLASS_SPD` | `adap->class = I2C_CLASS_HWMON` | 只影响 legacy `i2c_detect`，本板无 `new_device` 用法 ⇒ 无影响 |
| 6 | `:593-604` | `udelay/timeout` 计算 | **逐行相同** | `delay-us=5` → 5 µs；`timeout-ms=100` → `msecs_to_jiffies(100)` |
| 7 | `i2c-algo-bit.c:642` | `if (bit_test)` | `if (bit_test && !bit_adap->skip_bit_test)` | 见 §4.2 |
| 8 | `i2c-algo-bit.c:620-625` | `.master_xfer/.master_xfer_atomic` | `.xfer/.xfer_atomic` | 纯改名 |

---

## 3. Q3 — DTS 匹配检查表

### 3.1 我这四个设备的 DTB 节点在 P412 与 PORT 之间**完全一致**

用编译产物直接比（`linux-7.4-rc5-migration/p412-sorted.dts` vs `7.4-sorted.dts`，dtc 反编译后排序）：

| 节点 | P412 | PORT | 结论 |
|---|---|---|---|
| `i2c-touchkey` | `:546-566`，`scl-gpios=<0x53 3 0x06>`、`sda-gpios=<0x53 2 0x06>`、`delay-us=5`、`timeout-ms=0x64`、`pinctrl-0=<0x52>` | `:545-565`，逐属性相同 | **一致** |
| `touchkey@20` | `compatible="cypress,mbr31x5-touchkey"`、`reg=0x20`、`interrupt-parent=<0x31>`、`interrupts=<0 2>`、`linux,keycodes=<0x8b 0x9e>`、`pinctrl-0=<0x54>` | 同 | **一致** |
| `touchscreen@49` | `compatible="st,stmfts"`、`reg=0x49`、`interrupt-parent=<0x35>`、`interrupts=<6 8>`、`vdd-supply=<0x37>`、`avdd-supply=<0x38>`、`pinctrl-0=<0x36>`、`touchscreen-size-x/y=0x1000` | 同 | **一致** |
| `i2c-max77843` | `scl-gpios=<0x56 3 6>`、`sda-gpios=<0x56 2 6>`、`charger@69`、`fuelgauge@36` | 同 | **一致** |
| `pmic-cpu@66` | `compatible="dsh,s2mps15-cpu-regulators"`、`buck2/buck3` 带 `always-on`+`boot-on` | 同 | **一致** |

（全 DTB 差异只有 34 行，见 B1-9；其中 5 个 `samsung,exynos7-*` 前缀 compatible 在两个树里**都没有驱动匹配**——`grep -rn "samsung,exynos7-{pwm,rtc,uart,mali,chipid}"` 在 PORT 和 P412 的 `drivers/` 里都是 0 命中——所以它们只是“排在前面但匹配不上”，绑定仍落在后面的 `samsung,exynos4210-*`/`arm,mali-t760` 上，行为不变。）

### 3.2 驱动要求 vs DTS 实际

| 驱动 | 驱动硬要求（代码位置） | DTS 实际 | 缺了会怎样 |
|---|---|---|---|
| `cypress-mbr-touchkey` | ① `I2C_FUNC_SMBUS_BYTE_DATA`（i2c-gpio 提供 `I2C_FUNC_SMBUS_EMUL`✔）② `client->irq > 0`（`:107`）③ `reg`/`compatible` | 全有 | 缺 irq → `-ENODEV` 打印退出 |
| | ④ `vdd-supply` | **注释掉了！** `exynos7420-zeroflte.dts:491`：`/* vdd-supply = <&touchkey_ldo21>; */`，且 `touchkey_ldo21` 全树**不存在** | 按 `devm_regulator_get_enable()` 语义**不报错**（拿到 dummy），然后 `msleep(150)` → i2c 读 → 芯片没电 → `-ENXIO` → `dev_err_probe` 上屏。**不会是忙等** |
| `stmfts` | ① `vdd`+`avdd` 两个 supply（non-optional，`:700`）② `client->irq` ③ `touchscreen-size-x/y` | 全有（`reg_tsp_io`/`reg_tsp_avdd` 是 `regulator-fixed` + `always-on`，`:140-155`） | 缺 supply → `-ENODEV`（**不打印**，见 §2.2）|
| | ④ `reset-gpios`（7.4 新增，`:708`） | **没有** | `devm_gpiod_get_optional` → NULL，`stmfts_reset()` 整段跳过（不影响，但意味着 7.4 版多出来的 70 ms 睡眠在这块板上不发生） |
| `max77843-charger` | 只需 `compatible`+`reg`；`muic_init` 用 `devm_i2c_new_dummy_device(0x25)`，失败仅 `dev_info`（`:417-440`） | 有 | 无 |
| `max77843-fuelgauge` | 只需 `compatible`+`reg` | 有 | 无 |
| `dsh-s2mps15-cpu` | `buck2`/`buck3` 子节点（`:206-210`，缺了只 `dev_warn` 跳过） | 有 | 无 |
| `i2c-gpio` ×4 | `sda-gpios`/`scl-gpios`（或 `gpios` 双项） | 全部用 `*-gpios` 形式 | 缺 → `-EPROBE_DEFER`/`-EINVAL`，`dev_err` 上屏 |

**哪一个属性的缺失会让驱动走进忙等或未初始化路径？** —— **一个都没有**。本板 DTS 在这四组节点上是“超额匹配”的：唯一“缺”的是 `touchkey` 的 `vdd-supply`，而它的后果是**快速失败并打印**，不是忙等。反过来说：**如果有人在 7.4 上看到挂死，把矛头指向“DTS 没配好”，方向是错的**。

**一处需要记录的真实缺陷（不影响启动）**：`cypress-mbr-touchkey.c:111-123` 的注释说“由驱动通过 vdd-supply 显式上电”，但 DTS 里这行被注释掉了，注释与现实脱节；`touchkey@20` 因此**永远 probe 失败**（P412 0.5418 s 实证）。两版都一样，不是回归。

---

## 4. Q4 — i2c 总线本身

### 4.1 四条 i2c-gpio 的参数在两个版本里完全相同

| 参数 | 来源 | 值 | 6.6 vs 7.4 |
|---|---|---|---|
| `udelay` | DTS `i2c-gpio,delay-us = <5>` → `:593-594` | 5 µs/半周期 ≈ 100 kHz | 相同 |
| `timeout` | DTS `i2c-gpio,timeout-ms = <100>` → `pdata->timeout = msecs_to_jiffies(100)` → `:600-601`；HZ=250 ⇒ **25 jiffies** | 100 ms | 相同 |
| `retries` | `i2c-algo-bit.c:648` `adap->retries = 3` | 3 | 相同 |
| `getsda/getscl` | `:588-591`（除非 `*-output-only`） | 都开 | 相同 |
| `can_do_atomic` | `:579-582`（GPIO 不 cansleep 时） | 置位 | 相同 |

### 4.2 7.4 唯一的行为差异：`test_bus()` 被跳过

`i2c-algo-bit.c:642`：

```c
	if (bit_test && !bit_adap->skip_bit_test) {
		ret = test_bus(adap);
```

`bit_test` 默认 1（`:36`）；`skip_bit_test` 由 `i2c-gpio.c:584` 置位：`!!priv->scl->args.fwnode`。本板 `scl-gpios = <&gpd1 3 (GPIO_ACTIVE_HIGH|GPIO_OPEN_DRAIN)>` 有 2 个 cell ⇒ `args.nargs = 2 ≥ 1` ⇒ `sharable = true` ⇒ `fwnode` 非空 ⇒ **`skip_bit_test = 1`**。

后果：6.6 开机时 `test_bus()` 会把 SDA/SCL 各拉一次、读回、必要时 `sclhi()`；7.4 完全不做。**这是“少了 9 个 GPIO 翻转”，方向是减少硬件访问，不可能制造挂死。**

### 4.3 “某条总线上有设备不应答”时会不会进入更长的忙等？

不会变得更长，但会变成**很长的有限等待**——机制在 `i2c-algo-bit.c:76-110`：

```c
static int sclhi(struct i2c_algo_bit_data *adap)
{
	setscl(adap, 1);
	if (!adap->getscl) goto done;
	start = jiffies;
	while (!getscl(adap)) {
		if (time_after(jiffies, start + adap->timeout)) {   /* 25 jiffies */
			if (getscl(adap)) break;
			return -ETIMEDOUT;
		}
		cpu_relax();
	}
done:
	udelay(adap->udelay);
	return 0;
}
```

- **从设备不应答（NAK）**：SDA 被从设备放开，SCL 由主机自己拉高 ⇒ `getscl()` 立刻为 1 ⇒ **不进入循环**，一个 bit 5 µs，一次 2 字节读 ≈ 200 µs。这是 P412 的实际情况（fuelgauge/charger 在 0.7065/0.7077 顺利完成）。
- **SCL 被钉死为低**（引脚没 mux 成 GPIO / 外部拉死 / GPIO 控制器不可达）：每 bit 先烧 **100 ms**（25 jiffies 超时）再失败。一次 `i2c_smbus_read_word_data` ≈ 2 message × 9 bit × 2 byte ≈ 40 bit ⇒ **≈ 4 s**；charger 的 `dump_regs()` 16 个寄存器 ⇒ **≈ 64 s**。表现为“启动极慢/像挂死”，但**tick 活着就一定会返回**。
- **tick 死了**：`time_after(jiffies, start+timeout)` 永远为假 ⇒ **`while(!getscl())` 变成真正的死循环**，在 EL1 用 `cpu_relax()` 烧 CPU，无打印、无 panic。这就是 B1-10 那条“可致挂死”。

> 注意一个容易误判的点：`sclhi()` 的忙等**不调用 `cond_resched()`**（6.6 与 7.4 都一样，7.4 用 `cpu_relax()`）。所以一旦踩进“SCL 钉死 + tick 冻结”，它连 RCU stall 都刷不出来——**完全静默**。

### 4.4 7.4 会不会因为 `i2c_gpio_lookup_scl()` 而“永不 probe”？

理论上会（`:496-497` 返回 `-EPROBE_DEFER`），但**本板四条总线的 SCL 两两不同**（`gpd1-3` / `gpg3-3` / `gpg3-1` / `gpd2-3`），`i2c_gpio_scl_matches()` 永远 false ⇒ 不可能命中“已存在但 gpio 为空”的分支。**已排除**。

---

## 5. Q5 — `stmfts_power_on()` 与中断注册路径

### 5.1 逐行对照（P412 → PORT）

| 步骤 | P412（`stmfts_power_on`，单函数） | PORT |
|---|---|---|
| 1 | `regulator_bulk_enable(2, sdata->regulators)` | `:594` `regulator_bulk_enable(2, sdata->supplies)`（等价） |
| 2 | `msleep(20)` | `:603` 同 |
| 3 | — | `:606-607` **新增** `if (reset_gpio) stmfts_reset()`（本板 NULL，跳过） |
| 4 | `i2c_smbus_read_i2c_block_data(READ_INFO, 8, reg)`；`<0` → 卸电源 | `:539` 同（抽成 `read_system_info()` `:529-548`） |
| 5 | `enable_irq(client->irq)` | `:612` 同 |
| 6 | `msleep(50)` | `:614` 同 |
| 7 | `SYSTEM_RESET` → `SLEEP_OUT` → `MS_CX_TUNING` → `MS_X_TUNE` → `MS_Y_TUNE` → `MS_XX_TUNE` → `MS_YY_TUNE` → `FULL_FORCE_CALIBRATION` | `:559-587` `stmfts_configure()`，**同序同参** |
| 8 | `i2c_smbus_write_byte(SLEEP_IN)`（忽略返回值） | `:624` 同 |
| 9 | — | `:626` **新增** `sdata->powered = true` |
| 错误路径 | `err_disable_irq:` → `disable_irq` → `err_disable_regulators:` → `regulator_bulk_disable` | `:628-632` **同** |

**结论：语义完全等价**，唯一的实质新增是 `reset_gpio` 分支（本板 inert）和 `powered` 标志。**没有“缺 `pm_runtime_get`”这类走样**——`pm_runtime_enable(dev)` 在 probe 末尾 `:790`，与 6.6 相同；`stmfts_power_on()` 本来就是 probe 内直接调用的，不走 runtime PM。

### 5.2 中断注册路径

`:752-756`：

```c
	err = devm_request_threaded_irq(dev, client->irq, NULL, stmfts_irq_handler,
					IRQF_ONESHOT | IRQF_NO_AUTOEN, "stmfts_irq", sdata);
```

与 6.6 **逐字符相同**。`IRQF_NO_AUTOEN` + `stmfts_power_on()` 里手动 `enable_irq()` 的顺序也相同（这是必要设计：避免在 IC 还没初始化完就进中断）。

### 5.3 触摸控制器不在线时会不会死等？

不会“死等”，但会**长时间静默**：

- `stmfts_read_system_info()`（`:539`）在 IC 不应答时返回 `-ENXIO` → `power_on` 立刻走 `err_disable_regulators` → probe `return err`（`:`764-766）→ **无任何打印**。
- 如果 IC **ACK 但不回 ATTN**（例如 `tsp_attn_pin` 没配成 EINT、或 IRQ 号错），那么 `stmfts_command()` 每个命令烧满 **1000 ms**（`:329`），probe 里连打 **6 个**命令 ⇒ **≈ 6 s** 的纯超时。这 6 秒里：无打印、无 panic、光标不动 —— **和挂死的外观完全一样**，但 tick 一恢复就会继续走到用户态。

> 这是本报告给实验设计的一条重要提醒：**“屏幕不动”必须配合“是否最终到达用户态”来判**，否则 stmfts 的 6 秒超时会伪装成挂死。

### 5.4 一个容易被忽略的时序事实

`stmfts` 的 `probe_type = PROBE_PREFER_ASYNCHRONOUS`（`:867`）。而 `exynos5_i2c_driver_init`（`0x8139752c`）排在 `stmfts_driver_init`（`0x8139750c`）**之后** ⇒ 注册 stmfts i2c driver 时宿主适配器还不存在；等 `hsi2c_7` 控制器 probe 完、适配器一注册，`stmfts@49` 立刻（异步）probe。所以 **stmfts 的实际执行点 = `exynos5_i2c_driver_init` 内部**，而不是 `stmfts_driver_init`。这一点对用 `dsh_diag.initcall` 反解死点很关键（见 §6）。

---

## 6. Q6 — 候选清单、排序与证伪实验

### 6.1 排序（按“能否解释 0.39–0.54 s 静默挂死”）

| 排序 | 候选 | 触发条件 | 精确到行号的硬件访问 | 置信度 |
|---|---|---|---|---|
| **C0**（不属本范围，但必须先排掉） | `panfrost` probe 在时钟未 enable 的状态下写 GPU 寄存器 | 7.4 上游把 `clk_prepare_enable` 改成 `clk_prepare` | `GPU_INT_MASK 0x14AC0028` 等（A3 报告） | 高（A3 已论证） |
| **C1** | **jiffies/tick 冻结 ⇒ 本窗口内任一 `msleep`/`wait_for_completion_timeout`/`sclhi` 永久停住** | clockevent 不触发（MCT/arch_timer） | `cypress:130`、`stmfts:603/614`、`stmfts:329`、`i2c-algo-bit:88-102` | 中（A1 已指出机制，需实测确认） |
| **C2** | `exynos5_i2c` 控制器 probe（`hsi2c_7` @ `0x14e10000`）在读控制器寄存器时 AXI 不应答 | 该 IP 时钟门控在 CMU_PERIC1（`0x14C80000`，属死区），S-Boot 若关了就挂 | `i2c-exynos5.c` probe 里的 `readl(HSI2C_FUNCSTAT/INT_ENABLE)` | 中低（P412 同一 DTS 能用 ⇒ 门控当时是开的） |
| **C3** | `mbr-touchkey` probe 在 `msleep(150)` 里停住 | tick 冻结（= C1 的具体落点） | 无硬件访问，纯调度 | 中低 |
| **C4** | i2c-gpio 四条总线全部 `-EPROBE_DEFER`，设备树子节点在窗口内**根本不存在** ⇒ 本范围一个日志都不会有 | GPIO provider 未就绪 | 无（静默 defer） | 低（L4 早于 IOMMU 那行，若 defer 会在 late_initcall 才重试） |
| **C5** | `stmfts` 6 秒超时被误判成挂死 | ATTN 线/EINT 配置问题 | `stmfts.c:329` × 6 | 低（只是“看起来像”，实际会到用户态） |
| — | `max77843-charger` / `max77843_fuelgauge` / `s2mpb02` / `dsh-s2mps15-cpu` / `s2mps11` | — | — | **已排除**（§0 推论 1 + §2.3/2.4/2.5/2.6/2.7） |

### 6.2 实验设计（无串口、无屏幕 ⇒ 只有两个观测手段）

**手段 A：`dsh_diag` 记录（已经编进 Image，零成本，不需要新镜像）**

`init/dsh_debug.c` 把它放在 `.dsh_p412.record`（`_text+0x1493700`，A1 已逐字节核对过），uniLoader 下次启动能读出来。关键字段：

- `dsh_diag.stage`：最后一次 `dsh_mark()`/`dsh_diag_note()` 的值；
- `dsh_diag.initcall`：**只由 `dsh_mark((unsigned long)fn)` 写**（`init/dsh_debug.c:127` `if ((long)value < 0) dsh_diag.initcall = value;`，内核 text 地址在 64 位下有符号意义为负 ⇒ 每次 initcall 都会更新，而 `dsh_diag_note()` 不会覆盖它）；
- `dsh_diag.text`：最后一次 note 的文字。

而 `init/main.c:1487` 已经有：

```c
	/* DSH: 把即将执行的 initcall 函数地址写进标记 … 下次 loader 读到的 marker 就是这个函数地址 */
	{ extern void dsh_mark(unsigned long); dsh_mark((unsigned long)fn); }
```

⇒ **下一次挂死重启后，直接读 `dsh_diag.initcall`，用 System.map 反查，就能定到“哪一个 initcall 没返回”**。按 §0 的表，取值与含义是：

| `initcall` 值 | 含义 | 对应本报告的判断 |
|---|---|---|
| `0xffffffc081397334` | `exynos_iommu_init` 没返回 | 与本报告矛盾，需重审 §0 |
| `0xffffffc08139734c` | `panfrost_driver_init` 没返回 | **证实 C0（A3）** |
| `0xffffffc081397430` | `vfio_iommu_type1_init` | 新线索 |
| `0xffffffc081397500` | `mbr_touchkey_driver_init` | **证实 C3**（本范围） |
| `0xffffffc08139750c` | `stmfts_driver_init` | 只可能是 i2c 匹配阶段（罕见） |
| `0xffffffc08139752c` | `exynos5_i2c_driver_init` | **证实 C2 或 §5.4 的 stmfts 异步 probe** |
| `0xffffffc081397558/55c` | fg / chg | 本范围，但需解释为何 0.54 s 之前的可见日志缺失 |

配套：`stage` 若为 `0x71/0x72`（`i2c-gpio.c:563/567`）说明死在某条 i2c-gpio 的 SDA 获取上；若为 `0x80…0x85`（`stmfts.c`）说明死在 stmfts probe 内部，`0x83` vs `0x84/0x85` 直接区分“进 power_on 后卡住”还是“power_on 已返回错误”。

**手段 B：只用“是否到达用户态”判生死**（无 dsh 记录时的退路）

判据不是屏幕，而是**可外部观测的副作用**，任选其一（都不需要串口）：

1. `CONFIG_CMDLINE_FROM_BOOTLOADER`，在 cmdline 里加 `init=/bin/sh` 之外的**可控副作用**：例如把 `console=` 关掉、只用一条 `pstore`/`ramoops` 记录；
2. 更稳的做法：让内核在 `kernel_init` 里 `dsh_diag_boot_complete()`（`init/dsh_watchdog.c:122`）——它在 `test_mode==1` 时会写 `"exec loaded: …"` 到记录里，**这句话出现 ⇔ 内核跑到了用户态之前最后一步**。这是现成的“到达用户态”判据，不需要新代码。
3. 极端降级：把可疑驱动全部 `status="disabled"` / 从 Makefile 摘掉，二分。但**本报告的结论是：摘掉本范围这五个驱动不会有任何变化**（§0 推论 1），所以二分应该从 `panfrost` 开始，不要浪费时间在本范围。

**手段 C：把 C1 单独钉死（如果要区分“tick 死”与“AXI 死”）**

`init/dsh_watchdog.c:59-120` 的 `dsh_diag_tick_test()` 已经是现成仪器：它在 `test_mode==1` 时读两次 `CNTPCT_EL0`、`CNTFRQ_EL0`、`CNTCTL_EL0`、jiffies、IRQ 计数，把结果写进记录（`0x44a0/0x44a1`），并做一次 `schedule_timeout_uninterruptible(5)`（用硬件 WDT 兜底）。它由 loader 通过 `dsh_diag_test_mode=1` 触发。
⇒ **如果记录里 `0x44a1` 的 `delta=0`（jiffies 不涨）或 `CNTPCT` 两次相同，则 C1 证实；如果 `delta>0` 且 `remaining=0`，则 tick 正常，C1 排除，回到 C0/C2。**

### 6.3 若要再加探针，加在哪（一次性清单，避免反复刷机）

只加 3 个点，就能把本范围彻底闭合（都在**已有 note 风格**上延续，不动逻辑）：

1. `cypress-mbr-touchkey.c:124` 前 → `dsh_diag_note(0x90,"touchkey:enter")`；`:130` 后 → `0x91 "touchkey:after_msleep150"`；`:149` 后 → `0x92/0x93`。用于区分“没 probe / 卡在 msleep / 卡在 i2c 读”。
2. `i2c-gpio.c:563` 的 note 文本里带上适配器名：`dsh_diag_note(0x71, dev_name(dev))`（现在四条总线都写同一句 `"i2c-gpio:get_sda"`，无法区分是哪条）。
3. `max77843-charger.c:968` / `max77843_fuelgauge.c:257` 之前各加一个 note（`0x94/0x95`），把“探针入口”和“首次 i2c 读”分开。

---

## 7. 与任务书里已确立事实的偏差（需要 lead 知晓）

| 任务书说法 | 实测 | 影响 |
|---|---|---|
| “7.4 的 DTS 与 p412 的 DTS 只差 compatible 字符串和一个 alias” | **源码** DTS 只差**一个 `#include` 行**（pinctrl 头文件换名，宏值全同）；**编译后 DTB** 差 34 行：1 个 alias 消失 + 5 个节点前面多一个 `samsung,exynos7-*` compatible（这 5 个前缀**没有驱动匹配**，绑定不变） | 结论不变（DTS 不是死因），但“compatible 字符串”要精确成“前置装饰性 compatible，且无人匹配” |
| “这几个驱动是 7.4 里**由我们新写或大改**” | `cypress-mbr-touchkey.c`、`s2mpb02-regulator.c`、`dsh-s2mps15-cpu.c` 与 6.6 **逐字节相同**；`max77843-{charger,fuelgauge}.c` 只删了 `.remove`；`stmfts.c`/`i2c-gpio.c` 的改动主要是**上游**演进 | “大改”应集中在 `stmfts.c`（上游重构 + reset/powered 补丁）与 `i2c-gpio.c`（上游共享 SCL）。其余是“照搬” |
| “`i2c-gpio` 在 7.4 里被我们改过” | 我们只加了 `0x71/0x72` 两行探针（VAN↔PORT diff 仅 3 行）；167 行差异全是上游 | 追因应从**上游 7.4 的共享 SCL / skip_bit_test** 入手，不是我们改坏的 |
| 死点上界 0.79 s | 本范围给出**更强上界 0.5418 s**（`cypress` 的 `dev_err_probe` 必上屏，7.4 没打） | 可选窗口从 ~400 ms 收窄到 ~150 ms，且区间内只剩 `panfrost / vfio / touchkey / stmfts / exynos5_i2c` 五项 |
| `s2mps11.c` 的改动 | 7.4 构建里**未编译**、DTS 里**无节点** | 1041 行 diff 全部是死代码，不用再读 |

---

## 附：本报告用到的可复现命令

```bash
# 1) 逐字节同一性
md5sum /home/duanjb666/linux7420/linux-6.6/drivers/input/keyboard/cypress-mbr-touchkey.c \
       /home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209/drivers/input/keyboard/cypress-mbr-touchkey.c

# 2) 6.6 → 7.4 语义差异
diff -u /home/duanjb666/linux7420/linux-6.6/drivers/input/touchscreen/stmfts.c \
        .../linux-7.4-rc5-g9209/drivers/input/touchscreen/stmfts.c
diff -u /home/duanjb666/linux7420/linux-6.6/drivers/i2c/busses/i2c-gpio.c \
        .../linux-7.4-rc5-g9209/drivers/i2c/busses/i2c-gpio.c

# 3) 我们到底改了 i2c-gpio 什么（只有探针）
diff -u .../linux-7.4-rc5-vanilla/drivers/i2c/busses/i2c-gpio.c \
        .../linux-7.4-rc5-g9209/drivers/i2c/busses/i2c-gpio.c

# 4) initcall 顺序（本报告 §0 的全部依据）
grep -nE '__initcall.*(panfrost|iommu|i2c_gpio|s2mpb02|stmfts|cypress|max77843|s2mps15|exynos5)' \
     .../linux-7.4-rc5-g9209-build/System.map | sort -k2

# 5) s2mps11 是否参与构建
grep -E 'REGULATOR_S2MP' .../linux-7.4-rc5-g9209-build/.config
ls .../linux-7.4-rc5-g9209-build/drivers/regulator/s2mps11.o        # → 不存在

# 6) DTB 级差异（比源码 DTS 更有说服力）
diff -u .../linux-7.4-rc5-migration/p412-sorted.dts \
        .../linux-7.4-rc5-migration/7.4-sorted.dts
```
