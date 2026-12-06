# C — 修正版移植补丁计划（源码 / 日志 / 构建，不含真机操作）

日期：2026-12-05
基线：`src/linux-7.4-rc5-g9209`（移植树）、`src/linux-7.4-rc5-vanilla`（上游 v7.4-rc5）、`/home/duanjb666/linux7420/linux-6.6`（p412，真机 15 天 uptime）
新增补丁：`audit/patches/0002…0005`（可直接 `patch -p1` / `git apply`）
前置文档：`audit/A2-power-clk-iommu.md`

---

## 0. 结论摘要

新证据（`stage=0x9999` + `Attempted to kill init! exitcode=0x00000200`）把结论改写成：

> **7.4 内核没有总线挂死。** 摘掉十个 initcall 之后内核完整走到用户态；失败点是 **PID 1（`/init`）以 status 2 主动退出**，而 PID 1 一旦 exit，内核必然 panic（`kernel/exit.c:934`）。`stage=0x9999` 记录的就是这次 panic，不是挂死。

因此本轮的修法重心从"找 AXI 死点"整体搬到"**让 PID 1 永不退出 + 把拒绝原因打出来**"，内核侧只需要几处低风险加固。

| # | 项 | 性质 | 是否阻塞启动到 Debian | 改动 | 补丁 |
|---|---|---|---|---|---|
| 1 | `/init` 的 `argc != 1 \|\| getpid() != 1 → return 2` | **阻塞** | **是** | 用户态放宽 + 诊断；loader 加 `rdinit=/init` 兜底 | `0005` + bootargs |
| 2 | `panic_print=0x1f` 在 7.4 **已被弃用** | 观测能力丢失 | 否（但会让下次 panic 看不到 dump） | bootargs 换 `panic_sys_info=` | bootargs |
| 3 | 7.4 新增 `genpd_provider_sync_state()` 清 `stay_on` | 潜在（G3D 只靠 `ALWAYS_ON` 一根绳） | 否 | `ALWAYS_ON` 移到 `pm_genpd_init()` 之前 + 拒绝"半死域" | `0002` |
| 4 | `PCLK_MCT` / 4 个 DISP SYSMMU gate 是裸 gate | 潜在（`clk_disable_unused` 会关） | 否（bootargs 有 `clk_ignore_unused`） | 加 `CLK_IGNORE_UNUSED` | `0003` |
| 5 | `EXYNOS_IOMMU` 被改成 `tristate` | 潜在（`=m` 会让 `master_ready()` 变空桩） | 否 | 回退 `bool` | `0004` |
| 6 | A2 的 DISP 电源序列五处错（C1–C5） | 休眠死代码 | 否（`pd_disp` 是 `disabled`） | 见 §6，**必须先修完再启用 `pd_disp`** | 暂无（缺厂商 PMU 头） |

---

## 1. 用户态交接（item a）

### 1.1 事实链：0x00000200 的唯一来源

`kernel/exit.c:927-936`：

```c
	group_dead = atomic_dec_and_test(&tsk->signal->live);
	if (group_dead) {
		/*
		 * If the last thread of global init has exited, panic
		 * immediately to get a useable coredump.
		 */
		if (unlikely(is_global_init(tsk)))
			panic("Attempted to kill init! exitcode=0x%08x\n",
				tsk->signal->group_exit_code ?: (int)code);
```

`code` 是 `do_exit()` 的原始 wait-status 形式：`exit(2)` → `do_exit((2 & 0xff) << 8)` = **`0x00000200`**。所以在 `g9209,command`/`stage=0x9999` 的文本里 `exitcode=0x00000200` 只意味着一件事：**`/init` 用 status 2 退出了**（不是信号杀，`group_exit_code` 为 0 才会走到 `?:` 右侧）。

再看 `/init` 的全部退出点（`bringup/pmsg-init.c` 的 `main()` 完整读过）：

| 位置 | 退出码 | 触发条件 |
|---|---|---|
| `:94-97` | 0 / 1 | `--self-test`（`argc == 2` 且 `argv[1]` 匹配） |
| **`:101`** | **2** | **`if (argc != 1 \|\| getpid() != 1) return 2;`** |
| `:238` | 127 | 拿到 88 之后 `execv("/bin/switch_root")` 失败 |
| `:250-253` | — | 正常路径进 `idle:` 无限 `pause()` **永不退出** |

**只有 `:101` 能产出 status 2。** 其余路径要么常驻、要么 127。⇒ 死点确认在 `bringup/pmsg-init.c:101`。

### 1.2 两个子条件，哪个被破坏？

```c
	if (argc != 1 || getpid() != 1) return 2;
```

**`getpid() != 1`** —— 只有在"内核没有把 `/init` 当 global init 跑"时才成立，属于内核级异常，7.4 没有这种改动（`init/main.c` 的 port diff 只加了 `dsh_*` 探针与 `dsh_diag_boot_complete()`，`run_init_process()` 里 `argv_init[0] = init_filename;` 一字未动）。

**`argc != 1`** —— 这条**完全可能**，而且是上游**有意为之**的行为：

```c
// init/main.c:636-643（7.4，未知参数兜底）
	} else {
		/* Command line option */
		unsigned int i;
		for (i = 0; argv_init[i]; i++) { … }
		argv_init[i] = param;
	}
```

即：命令行里**任何**「没被任何 `__setup`/`early_param`/`module_param` 认领、且不含 `=`、不含 `.`」的 token，都会被追加成 `/init` 的 **argv**。`argv_init[0]` 由 `run_init_process()` 设成 `/init`，于是 `argc = 1 + 野 token 数`。

用 `loader/0001-uniloader-g9209-full.patch:4683-4692` 里的那串 bootargs 逐个核对（不含 `=` 的就 4 个）：

| 裸 token | 7.4 里是否注册 | 结论 |
|---|---|---|
| `clk_ignore_unused` | `drivers/clk/clk.c:1583-1588` `__setup` | 被吃掉，不进 argv |
| `pd_ignore_unused` | `drivers/pmdomain/core.c:1470-1476` `__setup` | 被吃掉 |
| `keep_bootcon` | `kernel/printk/printk.c:3887` `early_param` | 被吃掉 |
| `nokaslr` | `arch/arm64/kernel/kaslr.c:41` `early_param` | 被吃掉 |

⇒ 用**那一串** bootargs 时 `argc == 1`。但真机实际命令行与它**不一致**：lead 记录的是 `… panic_print=0x1f …`，而 loader 补丁里的串**没有** `panic_print`。说明真机跑的是另一版 loader/另一版 bootargs，**因此 `argc` 到底是不是 1 无法静态断定**。

> 这一条不需要先定案 —— 下面的修法**同时覆盖两种子条件**，并且会让下一次启动自己把答案打出来（这是唯一能定案的实验，且不需要额外刷机）。

### 1.3 修法 (i)：内核侧

| 方案 | 机制 | 能修 `argc` | 能修 `getpid` | 风险 |
|---|---|---|---|---|
| **`rdinit=/init`（推荐）** | `init/main.c:665-672` `rdinit_setup()` 把 `argv_init[1..MAX_INIT_ARGS]` **全部置 NULL** | ✅ 归零 | ❌ | **零**（一个 bootargs token，不动代码、不动 DTB、不丢其它参数） |
| `CONFIG_CMDLINE_FORCE=y` | 用 `CONFIG_CMDLINE` **整体替换** loader 的 bootargs | ✅ | ❌ | **高**：会丢掉 `console=ttyGS0` / `loglevel=4` / `nohz=off` / `clk_ignore_unused` … 等于把已经调好的串口与电源域策略一次废掉 |
| `CONFIG_CMDLINE_EXTEND=y` | loader 串 **+ 追加** 内核内置串 | ❌ 更糟 | ❌ | **高**：多出一堆 token（`maxcpus=1 loglevel=8 …`）反而把 `argc` 顶大、把 `loglevel` 顶高 |
| 改 `run_init_process()` 强制 `argv_init[1] = NULL` | 代码硬截断 | ✅ | ❌ | 中：违背上游"未知参数交给 init"的契约，且改内核 |
| 任何内核改动 | — | — | ❌ | `getpid()` 对 PID 1 恒为 1，内核侧没有可改的点 |

**结论：内核侧唯一可接受的是 `rdinit=/init`（bootargs 级，不算代码改动）。`FORCE`/`EXTEND` 两个 config 都不要碰。**

### 1.4 修法 (ii)：用户态侧（**推荐为主方案**）

`audit/patches/0005-initramfs-init-pid1-guard.patch`（已生成、已交叉编译通过，见 §5.2）：

```diff
@@ int main(int argc, char **argv)
 	int tty;
 	int saved;
+	int i;
 	char command[1024] = {0}, line[512], buffer[512];
@@
-	if (argc != 1 || getpid() != 1) return 2;
+	/*
+	 *  1) argc 不保证是 1：内核会把"没被认领、且不含 '='"的命令行 token
+	 *     追加成 init 的 argv（init/main.c:636-643）。
+	 *  2) PID 1 绝不能退出（kernel/exit.c:934 -> panic）。
+	 */
+	if (getpid() != 1) {
+		dprintf(2, "G9209 /init: not PID 1 (pid=%d), refusing\n",
+			(int)getpid());
+		return 2;
+	}
+	for (i = 1; i < argc; i++)
+		dprintf(2, "G9209 /init: extra argv[%d]=%s (ignored)\n",
+			i, argv[i] ? argv[i] : "(null)");
```

三条语义变化：
1. `argc > 1` 从**致命**降级为**公告**（并在 console 上列出真实 argv）。这正是上游对 init 的要求：init 必须容忍任意多的参数。
2. `getpid() != 1` 保留退出，但**先说明原因**（人工手动跑一次的情形）。
3. 复核后确认：`--self-test` 分支（`:94`）在守卫**之前**，行为不变；`idle:` 兜底循环（`:250`）不变，PID 1 仍然不会退出。

### 1.5 推荐组合与理由

**推荐：`0005`（用户态）为主 + bootargs 加 `rdinit=/init` 兜底。不采用任何 `CONFIG_CMDLINE_*` 改动。**

| 理由 | 说明 |
|---|---|
| 只有用户态能消除"PID 1 退出即 panic"这个**根本**风险 | 内核侧无论怎么修，只要 `/init` 下次因为任何新理由（缺 `/bin/sh`、mount 失败、`switch_root` 失败）走到 `return`，内核就是 panic。而 `/init` 现在有 5 条退出路径。 |
| 诊断价值不可替代 | 新代码把 `argc`/`argv[]`/`pid` 直接打到 console。**下一次启动一次就能定案**是 `argc` 还是 `getpid`，不需要额外刷机、不需要 bisect。 |
| `rdinit=/init` 是零成本的数量级保证 | 一个 token 把 `argc` 风险归零，不动代码、不动 DTB、不丢任何已有参数。 |
| `FORCE`/`EXTEND` 都会破坏已调好的参数 | 见 §1.3 风险列。`console=ttyGS0` 是唯一可用的观测通道，不能拿来赌。 |
| 用户态改动**可以在宿主机上完整验证** | 交叉编译 + `--self-test` + 参数行为，全部可离线跑（§5.2）。内核侧 `run_init_process()` 改动则必须真机才能证。 |

### 1.6 loader bootargs 新串（对应 `loader/0001-…patch:4683-4692`）

```c
	static const char args[] =
		"console=tty0 console=ttyGS0 loglevel=4 nohz=off panic=10 "
		"clocksource=arch_sys_counter rcu_cpu_stall_suppress=1 "
		"rcupdate.rcu_cpu_stall_suppress=1 "
		"systemd.log_level=warning systemd.log_target=kmsg "
		"systemd.log_color=0 systemd.show_status=0 "
		"clk_ignore_unused pd_ignore_unused deferred_probe_timeout=0 "
		"rdinit=/init "
		"rodata=off keep_bootcon mitigations=off nokaslr kpti=off "
		"panic_sys_info=tasks,mem,timers,locks,ftrace panic_console_replay";
```

相对现串的三处改动：

| 改动 | 原因 |
|---|---|
| `+ rdinit=/init` | 强制 `argc == 1`（§1.3）。注意 `rdinit_setup()` 同时会把 `ramdisk_execute_command` 设成 `/init`，与默认值相同，无副作用 |
| `panic_print=0x1f` → `panic_sys_info=tasks,mem,timers,locks,ftrace` | **7.4 已弃用 `panic_print`**：`kernel/panic.c:86-88` 打 `pr_info_once("… 'panic_print' parameter is now deprecated. Please use 'panic_sys_info' and 'panic_console_replay' instead.")`，全树只剩 `__setup("panic_sys_info=", …)`（`:226-233`）与 `core_param(panic_console_replay,…)`（`:1228`），**没有** `core_param(panic_print,…)`。可接受 token 由 `lib/sys_info.c` 的 `si_names[]` 决定：`tasks / mem / timers / locks / ftrace / all_bt / blocked_tasks`。旧 `0x1f` 的位定义 = tasks+mem+timers+locks+ftrace，所以上表是**逐位等价**替换 |
| `+ panic_console_replay` | 旧 `panic_print` 的第 5 位包含"控制台回放"，7.4 把它拆成独立 `core_param`（`kernel/panic.c:1228`）。不加就丢掉"panic 前屏幕内容" |

> 长度检查：新串比旧串长约 70 字节，仍远小于 loader 的 `char args[]` 容量与 `fdt_setprop` 限制。

---

## 2. 7.4 相对 6.6 的语义漂移清单（item b）

按"是否影响启动到用户态"排序。每条给「现象 → 源码位置 → 改法」。

| # | 项 | 6.6 | 7.4 | 影响 | 改法 | 状态 |
|---|---|---|---|---|---|---|
| B1 | `panic_print` 弃用 | `core_param(panic_print, panic_print, ulong, 0644)`（6.6 `kernel/panic.c:776`） | 只剩 `__setup("panic_sys_info=")`（7.4 `:226-233`）+ `panic_console_replay`（`:1228`） | panic 时**不再输出** tasks/mem/locks/ftrace dump；旧的 `panic_print=0x1f` 静默失效 | bootargs 换成 `panic_sys_info=tasks,mem,timers,locks,ftrace panic_console_replay` | **bootargs（§1.6）** |
| B2 | `genpd_provider_sync_state()` 新增 | **不存在**（6.6 `drivers/base/power/domain.c` 无 `GENPD_SYNC_STATE_*`）；开机就 ON 的域靠 `stay_on` 永不被断 | `drivers/pmdomain/core.c:3830-3850`，SIMPLE 分支 `genpd->stay_on = false; genpd_power_off(genpd, false, 0);`，由 `late_initcall`（`core.c:1296-1301`）/ `late_initcall_sync`（`drivers/of/platform.c:606-611`）触发 | `pd_g3d` 现在**只靠** `GENPD_FLAG_ALWAYS_ON`（`core.c:1017`）活着 | flag 移到 `pm_genpd_init()` 之前，并拒绝 `on == 0` 的半死域 | **`0002`** |
| B3 | `pm_genpd_init()` 一致性校验被绕过 | 6.6 同样有 `pm_genpd_init` 的 `-EINVAL`（`6.6 drivers/base/power/domain.c:2095`）；但 6.6 没有 B2，所以绕过不致命 | `core.c:2559-2565` 的 `always-on PM domain %s is not on` 校验被 port 的"init 之后再 `\|=`"绕过 | 可能出现 `status=OFF + ALWAYS_ON`，下一次 resume 会跑**残缺的** `exynos_pd_power_on()`（G3D 无 pre 序列）→ SError / AXI 挂死 | 与 B2 同一处 | **`0002`** |
| B4 | `EXYNOS_IOMMU` 被改成 `tristate` | 上游/6.6 都是 `bool` | port 改成 `tristate`（`drivers/iommu/Kconfig:261`），且驱动尾改成 `module_init()/module_exit()` | 一旦有人写 `=m`：`include/linux/soc/samsung/exynos-iommu.h` 的 `IS_REACHABLE(CONFIG_EXYNOS_IOMMU)` 对**内置**的 `exynos_drm` 为假 ⇒ `exynos_iommu_master_ready()` 变成空桩 ⇒ DECON 做了 identity map 却永不 enable SYSMMU ⇒ DECON 取帧全 fault。当前 `.config` 是 `=y`，暂未发作 | 回退 `bool` | **`0004`** |
| B5 | `exynos_iommu_of_xlate()` 的 `-EPROBE_DEFER` 消失 | 6.6 返回 `-EPROBE_DEFER`（`6.6 exynos-iommu.c:1639-1642`） | 7.4 上游就是 `-ENODEV`（`7.4 vanilla` 同），port 跟随：`exynos-iommu.c:1672` `if (!data) return -ENODEV;` | 主设备在 sysmmu 尚未 bind 时**不再重试**，会静默地"不翻译"继续跑（DMA 走物理地址）。本板 DECON 是模块、在 3.0s 才 probe，sysmmu 早已 bind，**当前无影响** | 若将来有 master 早于 sysmmu probe：把 `:1672` 改回 `-EPROBE_DEFER`（一行）。注意反面风险：sysmmu 永不 bind 的平台上会永久 defer | 观察项，不入补丁 |
| B6 | `clk_disable_unused` 内部重构 | 6.6：逐 clk `clk_pm_runtime_get/put`（`6.6 clk.c:1392-1416`） | 7.4：入口一次 `clk_pm_runtime_get_all()`（`clk.c:1590-1605`），关闸三行（`enable_count` / `CLK_IGNORE_UNUSED` / `clk_core_is_enabled`）**一字未变** | **语义等价**，`clk_ignore_unused` 仍然完全有效 | 无需改；但 bootargs 里的 `clk_ignore_unused` **必须保留** | 无需改 |
| B7 | `PCLK_MCT` 是裸 gate | 6.6 移植树同样有（两树 `clk-exynos7.c` 逐字节相同） | `clk-exynos7.c:908-909`，`flags = 0`，且 `CONFIG_CLKSRC_EXYNOS_MCT` 未设 ⇒ 没有消费者 | `clk_disable_unused` 会写关一个 S-Boot 开着、没人认领的 APB gate。目前只影响未使用的 MCT | 加 `CLK_IGNORE_UNUSED` | **`0003`** |
| B8 | 4 个 DISP SYSMMU gate 是裸 gate | 同上（6.6 也一样；靠 bootargs `clk_ignore_unused` 兜着） | `clk-exynos7.c:1582-1593`，`flags = 0` | S-Boot 留着在跑的两个 SYSMMU 的 aclk/pclk 可被 `clk_disable_unused` 关掉；一旦去掉 `clk_ignore_unused` 就会踩 | 加 `CLK_IGNORE_UNUSED`（厂商是用 `clk_prepare_enable()` 引用钉住的，我们没有） | **`0003`** |
| B9 | `dev_err_probe()` 的 `-EPROBE_DEFER` 静默 | 6.6 同样静默 | 7.x 继续：`dev_err_probe()` 对 `-EPROBE_DEFER` 只在 `%pV` debug 级留下 "deferred probe pending" | 启动日志里"某设备没 probe 上来"变成**无输出**；配合 `loglevel=4` 更容易漏 | 调试期临时加 `initcall_debug`，或 `deferred_probe_timeout=0` 之外再看 `cat /sys/kernel/debug/devices_deferred` | 观察项 |
| B10 | `dsh_diag_boot_complete()` 触发过早 | 6.6 同样有 | `init/main.c:1609/1621`：`ret = kernel_execve(...); if (!ret) dsh_diag_boot_complete();` —— **`kernel_execve` 成功返回 0 就记为"启动完成"**，而 `/init` 之后立刻 `return 2` 也被记成"完成" | 诊断记录会给出"boot complete"紧接着 panic，误导"内核 OK、用户态才挂"这一判断（这次正是这样）。**建议改成在 `switch_root` 成功之后（例如 `/etc/rc` 的 exit 88 路径）再记**，或至少在 `dsh_diag_boot_complete()` 里带上 PID1 的 argv/pid | 单独修（见 §6 第 6 项） | 建议修，非阻塞 |
| B11 | `dsh_mark()` 被塞进 `do_one_initcall()` | 6.6 同样有 | `init/main.c:1487`：`dsh_mark((unsigned long)fn);` 每个 initcall 一次带 cache 写回的标记写 | 实测 boot 有 ~900 个 initcall，每次一次 `dc cvac` + `dsb`，是纯启动开销（本次 0.39s→0.79s 里占比未知但不可忽略） | 调试期保留；出货前用 `CONFIG_DSH_DIAG` 包起来 | 观察项 |
| B12 | `CONFIG_CMDLINE` 完全无效 | 6.6 同样 | `configs/g9209-7.4-rc5.config:603` 写着 `CONFIG_CMDLINE="… clk_ignore_unused pd_ignore_unused …"`，但 `CONFIG_CMDLINE_FROM_BOOTLOADER=y` 且未设 `FORCE` ⇒ 该串**根本不生效**，真正生效的只有 loader 写的 `/chosen/bootargs` | 反复误导人以为"bootargs 在 DTS/config 里已经加好了"（A2 报告里也踩过这个坑） | 把 `CONFIG_CMDLINE` 改成一句注释掉的说明，或设 `CONFIG_CMDLINE=""` | 建议改，非阻塞 |
| B13 | `nohz=off` 是 p412 的硬要求 | 6.6 实测：8 核不带 `nohz=off` 静默挂死 | 7.4 未验证 | 若 loader 串丢了 `nohz=off`，可能重现"8 核静默挂" | **bootargs 必须保留 `nohz=off`** | 已在新串中 |
| B14 | `simpledrm` 的 G9209 fused-copy 补丁缺失 | 6.6 有：`drivers/gpu/drm/tiny/simpledrm-g9209-copy.h` + `simpledrm.c:764` 打 `G9209 fused XRGB8888-to-ARGB8888 framebuffer copy enabled` | 7.4 移植树的 `drivers/gpu/drm/sysfb/simpledrm.c` 与上游**逐字节相同**，没有该补丁 | 不阻塞启动；但 7.4 上 simpledrm 会按 DTB 的 `format = "a8r8g8b8"` 直接映射，可能出现 R/B 通道错位（p412 靠那个 fused copy 修的） | 若屏幕颜色不对再移植（4.332 里的 `simpledrm-g9209-copy.h` 可直接搬） | 观察项 |

---

## 3. 补丁清单（item c）

目录：`audit/patches/`。全部已用 `patch -p1` 在临时目录里验证过「能干净应用且产物与预期文件逐字节一致」。

| 文件 | 目标 | 生效范围 | 需要真机才知道？ |
|---|---|---|---|
| `0002-genpd-always-on-before-init.patch` | `drivers/pmdomain/samsung/exynos-pm-domains.c` | 把 `GENPD_FLAG_ALWAYS_ON` 移到 `pm_genpd_init()` 之前；`on == 0` 时 `dev_err` + `return -ENODEV` 而不是注册一个半死域；检查 `pm_genpd_init()` 返回值 | 否（只在 `on != 0xf` 时改变行为，属"更安全"方向） |
| `0003-clk-mct-disp-sysmmu-ignore-unused.patch` | `drivers/clk/samsung/clk-exynos7.c` | `PCLK_MCT` + 4 个 DISP SYSMMU gate 加 `CLK_IGNORE_UNUSED` | 否（与自带 `clk_ignore_unused` 的 bootargs 叠加后，行为等价；去掉该 bootargs 时是净改善） |
| `0004-iommu-kconfig-bool.patch` | `drivers/iommu/Kconfig` | `tristate` → `bool`，消除 `=m` 时 `master_ready()` 变空桩的坑 | 否（`.config` 是 `=y`，编译产物不变） |
| `0005-initramfs-init-pid1-guard.patch` | `bringup/pmsg-init.c`（**内核树外**） | `/init` 容忍额外 argv + 打印真实 `argc/argv/pid`；只有 `getpid() != 1` 才退出 | 否（已交叉编译 + `--self-test` 通过，见 §5.2） |
| bootargs | `loader/0001-uniloader-g9209-full.patch:4683-4692` | 加 `rdinit=/init`；`panic_print=0x1f` → `panic_sys_info=…`；加 `panic_console_replay` | 否（但 `rdinit=` 的实际效果建议在 QEMU 上确认，见 §5.3） |

应用方式（**本轮不应用、不刷机**）：

```bash
# 内核侧三项（在 linux-7.4-rc5-g9209 里）
cd /home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209
for p in 0002-genpd-always-on-before-init 0003-clk-mct-disp-sysmmu-ignore-unused 0004-iommu-kconfig-bool; do
    patch -p1 --dry-run < ../linux-7.4-rc5-migration/audit/patches/$p.patch && \
    patch -p1          < ../linux-7.4-rc5-migration/audit/patches/$p.patch
done

# 用户态一项（在内核树外，路径前缀是 bringup/）
cd /home/duanjb666/g9209-mainline-port
patch -p1 --dry-run < src/linux-7.4-rc5-migration/audit/patches/0005-initramfs-init-pid1-guard.patch && \
patch -p1          < src/linux-7.4-rc5-migration/audit/patches/0005-initramfs-init-pid1-guard.patch
```

> 顺序无关。三项内核补丁互不重叠、不共享文件；`0005` 在内核树外。

---

## 4. 构建与打包约束

`src/linux-7.4-rc5-g9209-build/boot-verify.log` 给出的实测布局（**以它为准，别手算**）：

| 量 | 实测值 | 约束 |
|---|---|---|
| `Image` 当前大小 | **22,722,568** B | — |
| `uniLoader` 的 `kernel_size` 变量 @ `0x17d4358` | **22,786,056** B | **硬上限**；超了会被**静默截断**（比槽小 4,088 B） |
| Image 槽上限（到 DTB 起点 `0x15bc000`） | 22,790,144 B | 槽本身不是上限，`kernel_size` 才是 |
| `Image` @ | `0x18800` | — |
| `DTB` @ | `0x15d4800` | — |
| `DTB` 当前大小 | **40,373** B（`g9209-inst-build` 里是 **40,651** B） | **≤ 40,960**；余量 **309 B** |
| `ramdisk_size`（ANDROID! 头） | 95（只是头字段，真正 initramfs 在 `0x15DE800` 的 gzip，4,332,032 B） | 换 initramfs 时别动这个字段的语义 |
| Samsung SHA-1 | 由 `tools/g9209-mkboot.py` 重算 | 必须匹配，否则不开机 |

**本计划对尺寸的影响**：
- `0002`：纯 C 代码，新增一个 `dev_err` 字符串 + 一个错误返回 + 一个赋值检查 ⇒ 预估 **+< 1 KiB**。余量 63,488 B ⇒ 安全（仍要用 §5.4 的断言实测）。注释不计入大小。
- `0003`：只改 `.flags` 数据字段，代码段基本不变。
- `0004`：Kconfig 一行，`.config` 仍 `=y`，产物不变。
- `0005`：只进 initramfs，**不进 `Image`**；`Image`/`DTB` 尺寸完全不受影响。
- bootargs：改的是 **loader 镜像里的字符串常量**，不进 `Image` 也不进 `DTB`。

**⇒ 本套改动不触碰 DTS，DTB 大小保持 40,373（或 40,651），309 B 余量原样保留。**

打包命令（不执行，仅备查）：

```bash
# 1) 内核
cd /home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209
make -C ../linux-7.4-rc5-g9209-build ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- Image -j"$(nproc)"
make -C ../linux-7.4-rc5-g9209-build ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
     exynos/exynos7420-zeroflte.dtb

# 2) initramfs（会顺带交叉编译 pmsg-init.c 并跑 --self-test）
python3 /home/duanjb666/g9209-mainline-port/bringup/build_pmsg_ramdisk.py \
        <原 initramfs.gz> <新 initramfs.gz>

# 3) 断言 + 打包（--check 先看布局，绝不加 --fix-size）
python3 /home/duanjb666/g9209-mainline-port/tools/g9209-mkboot.py \
        --base <boot-p412-working.img> --check
python3 /home/duanjb666/g9209-mainline-port/tools/g9209-mkboot.py \
        --base <boot-p412-working.img> \
        --image .../arch/arm64/boot/Image \
        --dtb   .../arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dtb \
        --out   boot-g9209-7.4-rc5-p413.img
```

> ⚠️ **不要加 `--fix-size`**：工具自己的帮助文字就写着这个补丁尚未真机验证，且 2026-11-17 那次判"它导致 PAM 错误"是误判（真因是工具清零了 DTB 之后的 gzip 数据）。

---

## 5. 验证计划（不需要真机）

### 5.1 编译验证（宿主即可）

```bash
cd /home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209-build
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- Image -j"$(nproc)" 2>&1 | tee /tmp/build-p413.log
grep -nE "error:|Error [0-9]|warning: .*(implicit|uninitialized)" /tmp/build-p413.log
```
期望：`0 error`。特别注意三处容易出 warning 的点：
- `0002` 里 `pm_genpd_init()` 的返回值必须在 `ret` 已声明之后使用（补丁保留了原有的 `int on, ret;`）；
- `0002` 的 `return -ENODEV` 在 `pd->base` 已 `of_iomap` 之后，**会泄漏一次 iomap**（`of_iomap` 不是 devm）。若在意，改成 `devm_ioremap`——但那会改动现有语义，本轮不改，只在 §6 记为已知瑕疵；
- `0003` 的 `CLK_IGNORE_UNUSED` 需要 `<linux/clk-provider.h>` 已经引入（`clk-exynos7.c:7` 已 include，且同文件 `:1580` 已有 `CLK_IGNORE_UNUSED` 用法）。

### 5.2 initramfs 验证（**已在本轮实际跑过**）

```bash
aarch64-linux-gnu-gcc -std=c11 -O2 -Wall -Wextra -Werror -static -s \
    -o /tmp/init-after /tmp/p5-after.c     # → OK，零 warning
qemu-aarch64 /tmp/init-after --self-test
# → "pmsg-init self-test PASS (no mounts or device access)"  exit=0
qemu-aarch64 /tmp/init-before            # 打补丁前，手动运行
# → 无任何输出，exit=2      ← 这就是真机看到的行为（黑盒）
qemu-aarch64 /tmp/init-after             # 打补丁后，手动运行
# → stderr: "G9209 /init: not PID 1 (pid=…), refusing"，exit=2
```
⇒ **可观测性改善已被证实**；`--self-test` 未受影响；`-Werror` 编译干净。

### 5.3 QEMU virt 端到端验证（**不需要真机，且能复现本次故障签名**）

这是本轮最关键的验证手段：**同一个 `Image` 在 QEMU virt 上能跑到 `/init`**（handoff 文档已确认），而 QEMU 的 `-append` 就是内核命令行。于是可以**人为制造 `argc > 1`**：

```bash
# 1) 从 BOOT 镜像里取出 initramfs（偏移以 --check 打印的布局为准，别手算）
python3 tools/g9209-mkboot.py --base <boot.img> --check      # 先确认 DTB 结束位置
dd if=<boot.img> of=/tmp/rd.gz bs=1 skip=$((0x15DE800)) count=4332032 status=none
gzip -t /tmp/rd.gz && echo "initramfs gzip OK"

# 2) 复现故障：给 /init 塞一个野 token
qemu-system-aarch64 -M virt -cpu cortex-a72 -smp 4 -m 3072 -nographic -no-reboot \
  -kernel .../linux-7.4-rc5-g9209-build/arch/arm64/boot/Image \
  -initrd /tmp/rd-old.gz \
  -append "console=ttyAMA0 loglevel=8 panic=10 bogus_token"
# 期望（未打 0005）：panic: Attempted to kill init! exitcode=0x00000200

# 3) 验证修法：同一个野 token + 打好的 /init
qemu-system-aarch64 … -initrd /tmp/rd-new.gz -append "console=ttyAMA0 loglevel=8 panic=10 bogus_token"
# 期望：打印 "G9209 /init: extra argv[1]=bogus_token (ignored)" 后继续往下跑

# 4) 验证 rdinit=/init 的兜底
qemu-system-aarch64 … -initrd /tmp/rd-old.gz -append "console=ttyAMA0 loglevel=8 panic=10 bogus_token rdinit=/init"
# 期望（未打 0005 也能过）：不再 panic，/init 正常拿到 argc==1
```

> 这三条把 item (a) 的**两种子条件都单向验证了**：`argc>1` 路径可复现、可修；`rdinit=` 兜底可用。剩下只有"真机 cmdline 到底喂了什么"必须真机才知道（§5.5）。

### 5.4 `System.map` / 尺寸断言

```bash
SM=.../linux-7.4-rc5-g9209-build/System.map

# (1) 关键符号必须存在且唯一
grep -cE " __initcall.*exynos_iommu_init[0-9]" $SM          # 期望 1
grep -cE " __initcall.*exynos4_pm_init_power_domain[0-9]" $SM # 期望 1
grep -cE " __initcall.*clk_disable_unused[0-9]s" $SM        # 期望 1
grep -cE " __initcall.*genpd_power_off_unused[0-9]s" $SM    # 期望 1
grep -q " genpd_provider_sync_state$" $SM || echo "MISSING genpd_provider_sync_state"
grep -q " exynos_iommu_master_ready$" $SM || echo "MISSING exynos_iommu_master_ready"

# (2) 0002 是否真的进了内核：错误串必须在 .rodata
strings -a .../arch/arm64/boot/Image | grep -F "always-on domain is powered off"

# (3) initcall 相对顺序（A2 的时序结论依赖它）：iommu 之后仍是 drm_core → panfrost，
#     late_initcall_sync 段仍是 clk_disable_unused → genpd_power_off_unused
awk '$3 ~ /__initcall/ {print NR": "$3}' $SM | grep -nE "exynos_iommu_init|panfrost_driver_init|clk_disable_unused|genpd_power_off_unused"

# (4) 尺寸断言（硬门槛，必须全绿）
test "$(stat -c%s .../arch/arm64/boot/Image)" -le 22786056 || echo "IMAGE TOO BIG"
test "$(stat -c%s .../exynos7420-zeroflte.dtb)" -le 40960   || echo "DTB TOO BIG"

# (5) 打包后二次断言（mkboot 会打印，但仍自己算一遍）
python3 tools/g9209-mkboot.py --base <boot.img> --image <Image> --dtb <DTB> --out /tmp/b.img --check
```

### 5.5 必须靠一次真机启动才能确认的清单

| # | 结论 | 为什么 QEMU 不能替代 | 观测点（一次启动即可） |
|---|---|---|---|
| H1 | 真机 cmdline 到底有几个裸 token（`argc` 的真实值） | QEMU 用的是我们手写的 `-append`，与 uniLoader 的串无关 | `/init` 新打印的 `extra argv[i]=…` 列表；为空 = `argc==1`，那 `getpid()` 分支才是原凶（需继续查） |
| H2 | `rdinit=/init` 在 uniLoader 串里是否被完整送达 | loader 用 `fdt_setprop` 写 `/chosen/bootargs`，长度上限与字符串截断只有真机能证 | `/proc/cmdline`（起得来之后）或 `/init` 打印出的 `argv` |
| H3 | `panic_sys_info` 是否真的在 panic 时产出 dump | 需要在真机触发一次 panic | panic 输出里是否出现 tasks/mem/locks 段 |
| H4 | 那 10 个被黑名单的 initcall（panfrost/simpledrm/dsim/nfc/dwc3×2/touchkey/stmfts/max77843×2）恢复后是否仍不挂 | QEMU virt 没有这些 IP | 逐一解除黑名单，每次只看"能不能到用户态"（判据见 H5） |
| H5 | 是否真的跑到 Debian | 只有真机有 `/dev/sda20`、USB gadget、PMIC | 统一判据：`pr_emerg("DSH: entering userspace")`（建议加在 `init/main.c` `kernel_init_freeable()` 末尾，KERN_EMERG 在 `loglevel=4` 必上屏）+ `G9209 PID1 HANDOVER root=… init=/sbin/init` 是否出现 |
| H6 | `nohz=off` 在 7.4 上是否仍必需 | 8 核 SMP 是 SoC 特性 | 去掉 `nohz=off` 起一次，看 `smp: Brought up … 8 CPUs` 之后是否静默 |
| H7 | simpledrm 颜色是否正确（B14） | 需要真实面板 | 屏幕是否 R/B 错位 |

---

## 6. A2 里必须修、但本轮还没修的项（item 3）

`audit/A2-power-clk-iommu.md` 的 C1–C5 **全部仍在**。它们是 `pd_disp` 的休眠死代码（DTB 里 `power-domain@105c4080` = `disabled`，且整棵 DTB 里 `power-domains` 属性 **0 个**），所以**不阻塞本次启动**；但只要有人按 `docs/显示bring-up-20261019.md:433` 去启用 `pd_disp` 或给 DECON 挂 `power-domains`，第一次 `power_on` 就会死。**启用 `pd_disp` 之前必须先把下面五项改完：**

| # | 位置 | 现状 | 必须改成 |
|---|---|---|---|
| A2-C1 | `exynos-pm-domains.c:176` `{ PD_BLK_VPP, 0x0800, 0xf, 0 },` | 无条件 RMW CMU_VPP | 要么改成纯写 `writel_relaxed(0xf, base+0x800)`（不做 `readl`），要么加上"pd-vpp 已上电"的前置判断（厂商 `vendor-pm_domains-exynos7420.c:111-121` 就是这么做的） |
| A2-C2 | `:177-182` 六个 PMU 偏移 `0x1450/0x1490/0x14d0/0x1510/0x1550/0x1590`（步长 **0x40**） | 与"同一域六个 `SYS_PWR` 字段 `+0x04` 连续"的布局矛盾，几乎肯定打错域 | **必须先拿到厂商 `arch/arm64/mach-exynos/include/mach/pmu-regs.h`（或 `regs-pmu-exynos7420.h`）里的 `EXYNOS_PMU_*_DISP_SYS_PWR_REG` 真值**，再按真值替换。这是唯一还缺的外部材料 |
| A2-C3 | `:107-146` `exynos_pd_power()` 断电分支 | 只 `writel(0)` | 补厂商 `off_pre`：存档 SFR、**先开 `ENABLE_ACLK_DISP[31:28]` 防 LPI stuck**、开 async-bridge、置 `SYS_PWR`（`vendor-…-exynos7420.c:285-332`） |
| A2-C4 | `:185-187` `exynos7420_disp_post[]` | 只有一条 `ENABLE_ACLK_DISP[31:28]`（被错放在 power-on 之后） | ①把这条移到断电前；②补 `exynos_restore_sfr(save_list_disp)` 的 26 个 SFR（`vendor-…-cal.h:391-419`）；③上电后补 TZPC SMC `CFW_DISP_RW` |
| A2-C5 | `:208-213` / `exynos7.dtsi:820-828` / `exynos7420-zeroflte.dts:746-749` 的注释 | 声称"CMU_TOP0 读就挂死" | **改成事实**：只有每个 CMU 的 `+0x000` 不可访问，`0x105D0808/0x105D0200/0x105D0634` 均已实测可读（`docs/死区不存在-CMU启用-20261024.md`）。不改注释，下一个人会照它删掉正确的代码 |

另外两条本轮新发现、建议一并修：

| # | 位置 | 问题 | 改法 |
|---|---|---|---|
| C-N1 | `init/main.c:1621` `if (!ret) dsh_diag_boot_complete();` | `/init` 一 exec 成功就记"启动完成"，紧接着 PID1 退出 panic，会误导为"内核没问题"（本次判断被它带偏过） | 移到 `switch_root` 成功之后；并让 `dsh_diag_*` 记录带 `argc/argv/pid` |
| C-N2 | `exynos-pm-domains.c:268-270` `pd->base = of_iomap(np, 0);` + 新增的 `return -ENODEV` | `of_iomap` 不是 devm，早退会泄漏一次 iomap（仅 1 页，且只在 G3D 断电这种异常路径触发） | 换成 `devm_ioremap(dev, res->start, resource_size(res))`，或把 `return` 改成 `goto` 到统一清理 |

---

## 7. 回滚

```bash
# 内核三项
cd /home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209
for p in 0002-genpd-always-on-before-init 0003-clk-mct-disp-sysmmu-ignore-unused 0004-iommu-kconfig-bool; do
    patch -p1 -R --dry-run < ../linux-7.4-rc5-migration/audit/patches/$p.patch && \
    patch -p1 -R          < ../linux-7.4-rc5-migration/audit/patches/$p.patch
done

# 用户态一项
cd /home/duanjb666/g9209-mainline-port
patch -p1 -R < src/linux-7.4-rc5-migration/audit/patches/0005-initramfs-init-pid1-guard.patch
```

每个补丁都是**单文件、纯增删、无上下文跨文件依赖**，`-R` 一定干净。bootargs 改动回滚 = 把 loader 那 12 行字符串还原。闪回镜像：`boot-images/boot-p412-working.img`（sha256 `15a9ba9b…`，已验证可开机）。
