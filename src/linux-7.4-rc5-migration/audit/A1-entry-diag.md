# A1 审计：入口 / 诊断段 / 时钟源（7.4-rc5 g9209 移植版）

审计员：audit-entry（只读审计，未修改任何源码树）
基线：
- 上游：`/home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-vanilla`（v7.4-rc5）
- 移植：`/home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5-g9209`
- 能跑的同板 6.6：`/home/duanjb666/linux7420/linux-6.6`
- 实测工件：`.../work/G9209-Linux7.4-rc5-handoff/artifacts/base/{Image,System.map}`、`evidence/{base-boot-verify.log,p412-boot-markers.log,7.4-gpu-screen.txt,7.4-gpu-initcall-order.txt}`
- 实际构建配置：`src/linux-7.4-rc5-g9209-build/.config`

已核对的关键硬数据（用于后面所有"落没落在 Image 里"的结论）：

```
Image 文件大小          = 22,722,568 = 0x15AB808  == _edata - _text（完全相等）
uniLoader kernel_size   = 22,786,056 = 0x15BB008（lds 里 ASSERT 的上限，见 base-boot-verify.log）
_text (链接 VA)         = 0xffffffc080000000    (KIMAGE_VADDR = _PAGE_END(39)+SZ_2G)
_stext                  = 0xffffffc080010000
_etext                  = 0xffffffc080c20000
_data                   = 0xffffffc081450000
__init_begin            = 0xffffffc081290000
_edata == __bss_start   = 0xffffffc0815ab808
_end                    = 0xffffffc081620000
vectors                 = 0xffffffc080010800   (0x800 对齐)
dsh_vectors             = 0xffffffc080042800   (0x800 对齐，偏移 0x42800)
dsh_sync_handler        = 0xffffffc080043000   (= dsh_vectors + 0x800，证明表长正好 2048)
dsh_diag                = 0xffffffc081493700   (_text+0x1493700)
dsh_marker              = 0xffffffc081493960   (_text+0x1493960)
dsh_regs                = 0xffffffc081493968   (_text+0x1493968)
dsh_diag_test_mode      = 0xffffffc081493a50   (_text+0x1493a50)
```

对 Image 逐字节核对（偏移 = 物理地址 - 0x90000000）：

```
off 0x1493700 : 00..00 01..00 60 02 00 00 3e 40 92 62 5a 18 ee 18   → {magic=0, version=1, bytes=0x260, build_id=0x18ee185a6292403e}
off 0x1493960 : 0x1111                                              → dsh_marker 初值
off 0x1493968 : 0xdead ×4 ... 0x14939e0 == 0xdead                   → dsh_regs[0..3]、dsh_regs[15]
off 0x1493a50 : 0x0                                                 → dsh_diag_test_mode 初值 0
```

即：**四个诊断符号确实是 PROGBITS、确实被 Image 携带、初值就是源码里写的值**。这条是后面 Q1/Q4/Q7 的事实基础。

构建配置（`.config` 实测，不是猜）：
`CONFIG_G9209_P412_LOADER_ABI=y`、`CONFIG_RELOCATABLE=y`、`# CONFIG_RANDOMIZE_BASE is not set`、`CONFIG_ARM64_VA_BITS=39`、`CONFIG_ARM64_4K_PAGES=y`、`CONFIG_HZ=250`、`CONFIG_SMP=y`、`CONFIG_NR_CPUS=8`、
`# CONFIG_LOCKDEP/# CONFIG_PROVE_LOCKING/# CONFIG_DEBUG_LOCK_ALLOC/# CONFIG_DEBUG_SPINLOCK is not set`、
`# CONFIG_ARM64_PTR_AUTH / BTI / SHADOW_CALL_STACK / KASAN is not set`、`CONFIG_STACKPROTECTOR=y`、`CONFIG_UNMAP_KERNEL_AT_EL0=y`、`CONFIG_CMDLINE_FROM_BOOTLOADER=y`。

---

## 结论摘要

1. [`可疑`] `dsh_vectors` 在**正常启动也装了**（7.4 head.S:104-106，条件 `_text==0x90000000 && EL1 && SCTLR_EL1.M==0` 在我们这条引导链上恒真），到 `__primary_switched` 才按 `dsh_regs[15]` 换回 `vectors`；窗口期 = `primary_entry` → `__primary_switched` 全部早期启动。正常启动**不会**永久滞留（Image 里 `dsh_regs[15]=0xdead`），但只要该槽被写成魔数，任何异常就变成 `wfe` 静默停尸 —— 与"无 panic 静默死"完全同形。
2. [`无问题`+`可疑` 各半] 向量表本身合法（`dsh_vectors` 实测 0x42800 即 2048 对齐，`dsh_sync_handler = +0x800` 证明 16×128 布局正确、每项落在 0x000/0x080/…/0x780）；但 16 个 entry **全部** `b dsh_sync_handler`，sync/IRQ/FIQ/SError 同一处理，SError 会被当同步异常"记录后吞掉"，ESR 语义也可能是脏的。
3. [`可疑`] `.dsh_p412` 落在 `.data`（`_text+0x1493700`，在 `__init_end` 之后、`_edata` 之前），MMU off / idmap / 线性映射 / `free_initmem` 之后四个阶段都可写可 cache 操作；`dc cvac` 作用于这些地址不会异常。真正的坑在**没有 `CONFIG_G9209_P412_LOADER_ABI` 时**：`__dsh_loader_data()` 退化成 `__section(".data")`，四个符号变成浮动地址、lds 的 ASSERT 也一并消失 → 探针 ABI 静默失效而构建不报错。
4. [`无问题`] 四个绝对地址全部在 Image 实际字节范围内，且余量很大：`.dsh_p412` 结束于偏移 0x1493A58=21,576,280，距 `_edata`（22,722,568）还有 1,146,288 字节，距 loader 的 `kernel_size`（22,786,056）还有 1,209,776 字节；`.bss` 从 `_edata` 开始，诊断变量**不在** NOBITS 里。所有 `dsh_regs[]` 下标最大 23（数组 24 项），无越界。
5. [`无问题`] `rodata=off` **不是** `dsh_*` 写入的硬依赖（四个符号全在 `.data`；无一处 `dsh_*` 落在 `.rodata`）。`rodata=off` 的真实作用是把 `[_stext,_etext)` 映射成 `PAGE_KERNEL_EXEC`（给调试器下断点用），与诊断无关。
6. [`可疑`] `init/main.c` 的插桩在语义上基本安全（`dsh_probe_c_entry` 无栈、不需要 `.data` 之外的任何东西；`dsh_diag_prepare()` 会自愈），但有三个真问题：① 全部早期 `dsh_mark()`（main.c:1133–1222）跑在 `local_irq_enable()`（main.c:1238）**之前**，即中断关闭上下文里做 `dc civac`+`dsb sy`；② `dsh_mark()` 在 `lockdep_init()`（main.c:1256）之前就拿 raw spinlock，只因为本配置把 lockdep/debug-spinlock 全关了才没炸；③ `do_one_initcall()`（main.c:1487/1494）对**每个** initcall 前后各做一次 `dsb sy` + 10 次 `dc cvac`。
7. [`可疑`] `traps.c:219-228`：`dsh_diag_test_mode == 1` 时 `die()` 改走 `dsh_diag_panic()`。其初值在 Image 里是 **0**、位于 `.dsh_p412.test_mode`、内核里**没有任何代码写它**（只有 uniLoader 会写）。正常启动下 die() 行为与上游一致。风险全在"被写成 1"之后：WDT 已武装 → 任何 WARN/oops 都变静默 PMU 复位；WDT 未武装 → `dsh_diag_restart()` 因 `!dsh_pmu` 直接返回（反而无害）；但若 die() 恰好发生在持有 `dsh_diag_lock` 期间 → 自锁死。
8. [`无问题`+`可疑`] `primary_entry` 的入口判定在本配置下成立（`CONFIG_RANDOMIZE_BASE=n` ⇒ `kaslr_offset` 恒 0；`_text` 运行期就是装载地址 0x90000000；`adr_l` 是 PC 相对，PIE/RELR 不影响）。7.4 确实把 6.6 里 head.S 的 `clear_page_tables`/`create_kernel_mapping`/`__relocate_kernel` 整段搬进了 `pi/map_kernel.c`（`__pi_early_map_kernel`），执行环境（TTBR1 空、只有 idmap）与 6.6 的 asm 版不同，但端口已经用 `__pi_dsh_probe_c` 别名正确接上了 `--prefix-symbols=__pi_`。可疑点是**这个判定把"探针向量"绑到了装载地址**：换地址就静默失去探针能力（6.6 是无条件安装）。
9. [`可疑`] `time.c`/`timekeeping.c` 是纯插桩（无逻辑改动）；`arm_arch_timer.c` 的 CNTVOFF workaround（按 DT 属性名匹配 `ate_match_dt`→`of_property_read_bool`）在 7.4 上机制仍然成立；`exynos_mct.c` 的 `rating=500` 与 6.6 完全相同。**但**"时钟事件注册成功却永不触发"仍然是完全静默的：`arch_timer_rate==0` 会 `panic()`（可见），而 MCT local timer 的 PPI 不响则毫无输出，jiffies 冻结后任何 `msleep`/`wait_for_*` 永久挂死。
10. [`无问题`] `drivers/clk/clk.c` 只改了 `clk.c:3549`：把上游的 `#undef CLOCK_ALLOW_WRITE_DEBUGFS` 改成 `#define`。**没有**碰 `clk_core_disable` 引用计数、**没有**碰 `clk_disable_unused`、没有碰任何 CCF 通用路径。唯一影响：debugfs 的 `clk_rate`/`clk_parent`/`clk_prepare_enable` 变成可写，运行期误写才可能关掉关键时钟。

**一句话**：本审计范围内的代码没有一处能够单独解释"0.389s 之后完全静默"，但它们共同构成了一个**没有任何失败可见性**的启动路径（早期向量被换、中断关闭期做 `dsb sy`、initcall 逐条落盘）。真正能把这次死亡钉死的证据已经在内存里：`dsh_marker` / `dsh_diag`（0x91493960 / 0x91493700），下次 loader 启动时读 6 个字即可定位到具体 initcall。

---

## 逐条回答

### Q1 `dsh_vectors` 在正常启动路径上到底装没装

**装了。在 `arch/arm64/kernel/head.S:90-107`，正常启动也装。**

```asm
 90: SYM_CODE_START(primary_entry)
 91: 	/*
 92: 	 * uniLoader enters the G9209 payload at 0x90000000 in EL1, with
 93: 	 * translation disabled. Leave other firmware entry paths alone.
 94: 	 */
 95: 	adr_l	x9, _text
 96: 	mov_q	x10, 0x90000000
 97: 	cmp	x9, x10
 98: 	b.ne	.Lrecord_mmu_state
 99: 	mrs	x9, CurrentEL
100: 	cmp	x9, #CurrentEL_EL1
101: 	b.ne	.Lrecord_mmu_state
102: 	mrs	x9, sctlr_el1
103: 	tbnz	x9, #0, .Lrecord_mmu_state
104: 	adr_l	x9, dsh_vectors
105: 	msr	vbar_el1, x9
106: 	isb
107: 	dsh_probe_checkpoint 1
108: .Lrecord_mmu_state:
```

这个判定想表达的是"只在 uniLoader 的入口环境里装"，但**我们这条引导链的入口环境恰好就是它描述的那个**：uniLoader 把 Image 拷到 0x90000000、EL1 进入、MMU off。所以三个条件恒真 ⇒ 每次正常启动都会在 `primary_entry` 里把 VBAR_EL1 指向 `dsh_vectors`。

**什么时候换回去：`head.S:244-262`（`__primary_switched`，MMU 已开、已经跑在高 VA）**

```asm
244: SYM_FUNC_START_LOCAL(__primary_switched)
245: 	dsh_probe_checkpoint 7
246: 	adr_l	x4, init_task
247: 	init_cpu_task x4, x5, x6
248: 	dsh_probe_checkpoint 8
249:
250: 	/* Keep armed probe vectors reachable once setup_arch drops TTBR0. */
251: 	adr_l	x9, dsh_regs
252: 	ldr	x10, [x9, #120]			// dsh_regs[15] == magic?
253: 	mov_q	x11, 0x44534850524f4245		// "DSHPROBE"
254: 	cmp	x10, x11
255: 	b.ne	.Lprobe_linux_vectors
256: 	adr_l	x8, dsh_vectors
257: 	b	.Lprobe_set_vectors
258: .Lprobe_linux_vectors:
259: 	adr_l	x8, vectors
260: .Lprobe_set_vectors:
261: 	msr	vbar_el1, x8
262: 	isb
```

- 魔数读的时刻：`__primary_switched` 开头（`init_cpu_task` 之后），此时 `map_kernel()` 已经把 `[_data,_end)` 用 `PAGE_KERNEL`（RW）映射进 `init_pg_dir` 并复制到 `swapper_pg_dir` 装上 TTBR1（`pi/map_kernel.c:94-99, 140-143`），所以 **`.data` 已可读可写**，这次读不会 fault。
- 正常启动的结果：Image 里 `dsh_regs[15]` 初值是 **0xdead**（见开头逐字节核对），≠ 魔数 ⇒ 走 `.Lprobe_linux_vectors` ⇒ `vectors` 恢复。**6.6 完全相同的逻辑**（`linux-6.6/arch/arm64/kernel/head.S:526-538`）。
- 永久滞留可能性：**正常启动为 0**，唯一入口是那个 8 字节魔数被写成 `0x44534850524f4245`。这个槽只有 uniLoader 会写（`dsh_debug.c:20-22` 的注释、`dsh_watchdog.c:189-192` 的 `READ_ONCE(dsh_regs[15]) == DSH_PROBE_MAGIC` 判定都印证）。所以只要某次探针启动留下的魔数没被下一次装载覆盖，或者 loader 的"普通启动"分支忘了清它，**这一次普通启动就会永久停在 `dsh_vectors` 上**，之后任何一次异常（包括随便一个 WARN、一次 page fault、一次 SError）都走 `head.S:735-762`：

```asm
735: .Lprobe_no_fault_return:
738: 	mrs	x9, sctlr_el1
739: 	tbnz	x9, #0, 3f			// MMU on → 跳过 framebuffer
...
749: 3:
750: 	mov	x16, #5
751: 	adr_l	x15, dsh_regs
752: 	str	x16, [x15, #88]
753: 	dc	cvac, x15
...
758: 	dsb	sy
759: 2:	wfe
760: 	wfi
761: 	b	2b
```

**没有任何 printk、没有 panic、没有调用栈，CPU 就停在 `wfe/wfi` 循环里** —— 正好是"屏幕定住、网络再也起不来"的形态。这是本报告里"静默死"的第一号模板。

窗口期的量化：从 `primary_entry`（head.S:105）到 `__primary_switched`（head.S:261），中间包含 `__pi_create_init_idmap`、`init_kernel_el`、`__cpu_setup`、`__enable_mmu`、`__pi_early_map_kernel`（含 BSS 清零 + KASLR + map_kernel）。**这一段里任何异常都不上屏**。本次事故最后可见行是 0.389s，已经远过这个窗口，所以本次不是这个机制；但它解释了"如果换成早期死，会死得一声不响"。

### Q2 `dsh_vectors` 表本身是否合法

```asm
694: 	.pushsection .text, "ax"
695: 	.align	11
696: dsh_vectors:
697: 	.rept	16
698: 	b	dsh_sync_handler
699: 	.align	7
700: 	.endr
701:
702: dsh_sync_handler:
```

- **2048 对齐**：`.align 11` 在 aarch64 GNU as 里是 2^11=2048。实测 `dsh_vectors = 0xffffffc080042800`，`0x42800 & 0x7ff == 0` ✓。
- **16×128=2048**：`.rept 16 { b …; .align 7 }`，每项 4 字节指令 + 补到 128 字节。实测 `dsh_sync_handler = 0xffffffc080043000 = dsh_vectors + 0x800` ✓ —— 表尾正好是 2048，没有多也没有少。
- **偏移**：entry i 落在 `i*0x80`，即 0x000/0x080/…/0x780 ✓，与 arm64 `VBAR_EL1` 的 4×4 布局一致（Current EL with SP_EL0 / SP_ELx × Sync/IRQ/FIQ/SError）。
- [`可疑`] **16 项全部 `b dsh_sync_handler`**：四类异常共用同一个 handler。后果：
  - SError（异步）被当成同步异常"记录后吞掉"，`esr_el1` 在 SError 场景可能无效 ⇒ 记录下来的 ESR 是脏的；
  - handler 里没有 `esb`/`CSDB`，也没有清 `SPSR`/`DAIF`，不会返回；
  - 一旦触发，`head.S:759` 的 `wfe` 永久停尸，**"SError 被静默吞掉"成立**。
- 表在 `.text`（不是 `.idmap.text`）：实测 0x42800 落在 `[_stext=0x10000, _etext=0xc20000)` 内 ⇒ 早期 idmap（`create_init_idmap` 把 `[_stext,__initdata_begin)` 映射成 ROX，`pi/map_range.c:91-106`）覆盖得到，MMU off / MMU on 两种状态下都能取指 ✓。
- 附带风险（非本问）：`dsh_sync_handler` 在 MMU **off** 时会往物理 `0xe2a00000` 写 368,640 字节（`head.S:740-748`）。如果这个地址在这块板子上不是 framebuffer 而是 DRAM，那就是**在异常处理里踩内存**（虽然 MMU off 下不会 fault）。

### Q3 `.dsh_p412.*` 在各阶段是否可写、`dc cvac` 会不会异常

布局（`arch/arm64/kernel/vmlinux.lds.S:324-352`）：

```ld
324: 	_data = .;
325: 	_sdata = .;
326: #ifdef CONFIG_G9209_P412_LOADER_ABI
327: 	.data..p412_prefix : ALIGN(PAGE_SIZE) {
328: 		RW_DATA_PREFIX(L1_CACHE_BYTES, PAGE_SIZE, THREAD_ALIGN)
329: 	}
...
332: 	ASSERT(. <= _text + 0x1493700, "G9209 p412 diagnostics overlap kernel data")
333: 	. = _text + 0x1493700;
334: 	.dsh_p412 : SUBALIGN(8) {
335: 		KEEP(*(.dsh_p412.record))
336: 		KEEP(*(.dsh_p412.marker))
337: 		KEEP(*(.dsh_p412.regs))
338: 		. = 0x350;
339: 		KEEP(*(.dsh_p412.test_mode))
340: 	}
341: 	.data : AT(ADDR(.data) - LOAD_OFFSET) {
342: 		DATA_DATA
343: 		CONSTRUCTORS
344: 	}
345: 	BUG_TABLE
346: 	ASSERT(dsh_diag   - _text == 0x1493700, ...)
347: 	ASSERT(dsh_marker - _text == 0x1493960, ...)
348: 	ASSERT(dsh_regs   - _text == 0x1493968, ...)
349: 	ASSERT(dsh_diag_test_mode - _text == 0x1493a50, ...)
```

`RW_DATA_PREFIX` 是**移植新增**的宏，上游 7.4 没有（`include/asm-generic/vmlinux.lds.h:1183-1198` 把原来的 `RW_DATA` 拆成 `RW_DATA_PREFIX` + `RW_DATA`，`RW_DATA` 内部改成调用 `RW_DATA_PREFIX`）。效果：把 `INIT_TASK_DATA/NOSAVE_DATA/PAGE_ALIGNED_DATA/CACHE_HOT_DATA/CACHELINE_ALIGNED_DATA/READ_MOSTLY_DATA` 提前到单独的输出段，给 `.dsh_p412` 腾出 `_text+0x1493700` 这个固定位置。

**四个阶段的可写性**：

| 阶段 | 映射来源 | `0x91493700`（物理）/ `0xffffffc081493700`（VA）是否可写 |
|---|---|---|
| MMU off（head.S chk 1/2/3） | 无翻译，物理直访 | 可写（DRAM，且 Image 已拷入） |
| idmap 生效（chk 4/5/6） | `create_init_idmap`：`[_stext,__initdata_begin)`=ROX，`[__initdata_begin,_end)`=PAGE_KERNEL（`pi/map_range.c:91-106`） | 可写（0x91493700 落在第二段） |
| 线性映射建立后（`paging_init` 之后） | `map_kernel`：`_data.._end` = `PAGE_KERNEL`（`pi/map_kernel.c:94-95`） | 可写 |
| `free_initmem()` 之后 | `_data`/`.dsh_p412` 位于 `__init_end` 之后，不被放进 initmem | 可写 |

`dc cvac` 作用在这些地址：MMU off 时不做翻译、直接按 PA 操作（合法）；MMU on 时 VA 必须在当前页表里且**有写权限**（DC CVAC 对只读映射可能产生 permission fault），而 `.data` 恒为 RW ⇒ 不会 fault。**注意**：`dsh_diag_publish()`（`init/dsh_debug.c:92-96`）按 64 字节步进清洁 `[&dsh_diag, &dsh_diag+608)`，最后一步会清洁到 `0x...940` 那一行，**覆盖 `dsh_marker`(0x960) 与 `dsh_regs[0..3]`(0x968-0x980)**。单核（cmdline `maxcpus=1`）无害；多核并发时是"顺手 clean 别人的脏行"，仍然无害（clean 不丢数据），但会让 `dsh_marker` 的写入顺序与 `dsh_diag` 的发布产生耦合，属于设计气味而非 bug。

**`__dsh_loader_data` 两种配置落点**（`include/linux/dsh_diag.h:5-9`）：

```c
 6: #ifdef CONFIG_G9209_P412_LOADER_ABI
 7: #define __dsh_loader_data(name)	__section(".dsh_p412." #name)
 8: #else
 9: #define __dsh_loader_data(name)	__section(".data")
```

- **配置开**（本次构建就是开的）：四个符号被 lds 钉死在 `_text+0x1493700/0x1493960/0x1493968/0x1493a50`，并有 4 条 ASSERT 兜底 ✓。
- **配置关**：四处退化成普通 `.data`，lds 的 `.dsh_p412` 与那 4 条 ASSERT **整段消失**（`vmlinux.lds.S:326` 的 `#ifdef` 外层），头文件里 `DSH_DIAG_*` 宏仍在。此时：
  - uniLoader 按固定物理地址读到的就是**别的内核数据**；
  - `head.S:251-255` 的魔数判定读到的是别人的 8 字节，几乎必然 ≠ 魔数（探针失效），但也可能**碰巧等于**魔数（此时内核永久停在 `dsh_vectors`，见 Q1）;
  - 构建完全成功、没有任何告警。
  ⇒ 结论：**这个宏是"必须开"的，但没有任何编译期约束保证它开着**。建议加 `static_assert`/`#error` 或在 `dsh_debug.c` 里加 `BUILD_BUG_ON(!IS_ENABLED(CONFIG_G9209_P412_LOADER_ABI))`。

### Q4 绝对地址是否落在 22,786,056 字节拷贝范围内

是，余量很大。逐项：

| 符号 | 镜像内偏移 | 距 `_edata`(22,722,568) | 距 loader 上限(22,786,056) |
|---|---|---|---|
| `dsh_diag` | 0x1493700 = 21,575,424 | 1,147,144 | 1,210,632 |
| `dsh_marker` | 0x1493960 = 21,575,776 | 1,146,792 | 1,210,280 |
| `dsh_regs` | 0x1493968 = 21,575,784 | 1,146,784 | 1,210,272 |
| `.dsh_p412` 尾 `0x1493a58` | 21,576,280 | 1,146,288 | 1,209,776 |

三条独立佐证：
1. `base-boot-verify.log`：`uniLoader 的 kernel_size 变量 @ +0x17d4358 = 22,786,056`，且 `Image copy margin: 63488 bytes`（22,786,056 − 22,722,568 = 63,488 = 0xF800）。
2. 我按偏移直接读 `Image`，四个位置的值与源码初值一致（见开头）。
3. `lds:385` 的 `ASSERT(_edata - _text <= 0x15bb008)` 在构建时通过（Binutils 2.47 的 ASSERT 是硬失败）。

`.bss`（NOBITS）从 `_edata=0x815ab808` 开始，诊断变量在 `_edata` **之前**，所以不会被"Image 不携带 NOBITS"影响。**写出界**：`dsh_regs[24]`（192 字节）后面是 `SUBALIGN(8)` 补到 0x350 的洞，再往后才是 `test_mode`；即使写 `dsh_regs[23]`（= +184，`head.S:612/615`）也仍在本段内。全树 `dsh_regs[]` 下标实测最大 23（`head.S` 用 0/5/8/11/12/13/14/15/17/23，C 侧 `setup.c:182-187` 用 20-22、`mmu.c:120-123` 用 16-18），**无越界**。

唯一的"出界"风险是把 `dsh_regs[29]` 及以后写进去 —— 没有任何代码这么写（源码注释 `dsh_debug.c:19-25` 已经记过一次这个坑）。

### Q5 `rodata=off` 是否是硬依赖

**不是。** 四处 `dsh_*` 全部落在 `.data`（`.dsh_p412` 在 `__init_end` 之后、`_edata` 之前），没有一处落在 `.rodata` 或 `_stext.._etext`。

`rodata=off` 在这套代码里真正影响的是 `pi/map_kernel.c:56-62`：

```c
	if (arm64_test_sw_feature_override(ARM64_SW_FEATURE_OVERRIDE_RODATA_OFF))
		text_prot = PAGE_KERNEL_EXEC;		// 否则 PAGE_KERNEL_ROX
```

⇒ 把内核正文映射成 RWX（给调试器/自修改用），并在后续 `mark_rodata_ro()` 里跳过只读化。`dsh_vectors` 虽然在 `.text`，但它只被**执行**、从不被写。

**但有一条隐性依赖值得记一笔**：如果哪天有人把 `dsh_*` 塞进 `.rodata`（或 `.data..ro_after_init`），那么
- `map_kernel` 会把它映射成 ROX（有 `rodata=off` 时是 RWX，侥幸能写）→ **只有带 `rodata=off` 才不 fault**；
- `mark_rodata_ro()` 之后即使 RWX 也会被 `set_memory_ro` 改回只读 → 写入变 fault。
目前没有这种情况，`rodata=off` 因此是"调试便利"而不是"诊断必需"。

### Q6 `init/main.c` 几十处插桩有没有语义事故

先说没问题的：

- `dsh_probe_c_entry()`（`main.c:1072`）在 `start_kernel` 第一行调用。它是 `head.S:574-577` 的裸 asm（`mov w12,#12; b dsh_probe_stage`），**不碰栈、不用栈**，只读 `dsh_regs[15]` 并比较，`.data` 此时已被 `map_kernel` 映射 ✓。调用点在 C 函数 prologue 之后，x9-x12 都是调用者可以破坏的临时寄存器 ✓。
- 每次写之前都有 `dsh_diag_prepare()`（`dsh_debug.c:57-72`）自检 magic/version/bytes/build_id，不符合就整体 memset 重建 ⇒ "结构体还没初始化就写"不成立。
- `dsh_mark()` 在 `console_init()`（`main.c:1249`）**之前**被调用多次，但它只写 `.data`，不 printk ⇒ 安全。
- `dsh_diag_heartbeat()` 在 `dsh_wdt_ready==false` 时直接返回（`dsh_watchdog.c:142-146`），普通启动下 `dsh_wdt_ready` 恒 false ⇒ 每次 `dsh_mark` 不会碰 MMIO。

有问题/可疑的（按严重度）：

1. [`可疑`] **中断关闭上下文里做 cache 维护 + `dsb sy`**。`main.c:1083-1084` `local_irq_disable(); early_boot_irqs_disabled = true;`，直到 `main.c:1237-1238` 才 `local_irq_enable()`。此区间内的 `dsh_mark()`：1133、1136、1140、1154、1167、1176、1181、1186、1193、1197、1200、1203、1212、1219、1222 —— 全部是"raw_spin_lock_irqsave → 10×`dc cvac` → `dsb sy` → 写 marker `dc civac` → `dsb sy`"。`dsb sy` 会等**全系统**的显式内存访问完成；如果此前某个 Device 写卡在互连上（比如某个电源域已关的 SYSMMU/G3D 寄存器），这条 `dsb` 就永远不返回，且**中断是关的、没有任何东西能打断它** ⇒ 静默挂死。
2. [`可疑`] **在 `lockdep_init()` 之前拿锁**。`main.c:1256` 才是 `lockdep_init()`，而 1133 的 `dsh_mark()` 已经在 `raw_spin_lock_irqsave(&dsh_diag_lock, …)`。本配置 `# CONFIG_LOCKDEP/# CONFIG_PROVE_LOCKING/# CONFIG_DEBUG_LOCK_ALLOC/# CONFIG_DEBUG_SPINLOCK is not set`，所以目前是裸的 `ldaxr/stxr`，安全。**一旦有人把 lockdep 打开，这条路径会在 lockdep 未初始化时进入锁校验**。这是"配置一动就炸"的隐雷，建议把第一处 `dsh_mark` 移到 `lockdep_init()` 之后，或改用 `arch_spin_lock` 级别的原语。
3. [`可疑`] **每个 initcall 两次全量发布**。`do_one_initcall()`：
   ```c
   1487:	{ extern void dsh_mark(unsigned long); dsh_mark((unsigned long)fn); }
   1488:
   1489:	if (initcall_blacklisted(fn))
   1490:		return -EPERM;
   1491:
   1492:	do_trace_initcall_start(fn);
   1493:	ret = fn();
   1494:	{ extern void dsh_mark(unsigned long); dsh_mark(0x4204); }
   ```
   即每个 initcall 前后各：一次 raw spinlock + `dsh_diag_prepare()` 的 4 次比较 + 608 字节 FNV-1a 哈希 + 10 次 `dc cvac` + `dsb sy` + 写 marker + `dc civac` + `dsb sy`。~1000 个 initcall ⇒ 2 万次 cache 维护 + 2 千次全系统 `dsb`。功能上没问题，**但它把上面第 1 条的风险放大了 2000 倍**，并且让"最后一个 initcall"成为最可能卡死的位置。
4. [`无问题但值得记`] `run_init_process()`（`main.c:1608-1622`）：`ret = kernel_execve(...); if (!ret) dsh_diag_boot_complete();` —— `kernel_execve` 成功时不返回，这段是死代码，所以 `dsh_diag_boot_complete()` 永远不会跑，`dsh_diag` 里永远不会出现 0x4500。想用它判定"用户态起来了"是判不出来的。
5. [`无问题`] `dsh_diag_early_guard()`（`main.c:1217`，在 `timekeeping_init()` 之前）：内部就是 `dsh_diag_watchdog_init()`，第一件事是 `of_machine_is_compatible("samsung,zeroflte")` 和 `READ_ONCE(dsh_diag_test_mode) != 1` 的短路判断（`dsh_watchdog.c:186-192`）。普通启动在这里直接 return 0，**不会**调用 `ioremap` ✓（这点很重要：`timekeeping_init` 之前 vmalloc 还没完全就绪）。

### Q7 `traps.c` 里 `die()` 的改动会不会让任何 die 变静默复位

代码（`arch/arm64/kernel/traps.c:209-228`）：

```c
209: void die(const char *str, struct pt_regs *regs, long err)
210: {
...
214: 	char dsh_message[160];
215:
216: 	/* The controlled bootstrap run must retain the exception before oops
217: 	 * console output or die_lock can hide the original fault. Normal boots
218: 	 * retain the standard oops path without any diagnostic reset. */
219: 	if (READ_ONCE(dsh_diag_test_mode) == 1) {
220: 		unsigned long esr = read_sysreg(esr_el1);
221: 		unsigned long far = read_sysreg(far_el1);
222:
223: 		scnprintf(dsh_message, sizeof(dsh_message),
224: 			  "die: %.72s ESR=%016lx FAR=%016lx",
225: 			  str ? str : "(null)", esr, far);
226: 		dsh_diag_panic(dsh_message, esr,
227: 			       regs ? instruction_pointer(regs) : 0);
228: 	}
229:
230: 	raw_spin_lock_irqsave(&die_lock, flags);
```

逐项核对：

- **初值**：`dsh_watchdog.c:50` `unsigned long dsh_diag_test_mode __dsh_loader_data(test_mode) = 0;`，Image 实测 `off 0x1493a50 = 0x0` ✓。
- **所在段**：`.dsh_p412.test_mode`，即 `.data`，`_text+0x1493a50`，**不在 BSS**（不会被 `early_map_kernel` 的清零循环碰到），也不在 `.rodata` ✓。
- **谁可能写它**：内核里**没有任何代码写**（全树 grep 只有读：`traps.c:219`、`dsh_watchdog.c:75/126/133/191`）。只有 uniLoader 会写。⇒ 普通启动下恒为 0，`die()` 走标准路径，`__die()` 的 `pr_emerg("Internal error: …")`（`traps.c:183`）级别是 0，**在 `loglevel=4` 下照样上屏**。
  ⇒ **反过来说：如果 7.4 的这次死亡真的走了 `die()`，屏幕上一定有 `Internal error:`。现在没有，说明根本不是 die/oops 路径。** 这是本次事故最重要的排除项。
- **会不会变静默复位**：只有在 `dsh_diag_test_mode == 1` **且** `dsh_diag_watchdog_init()` 已经成功武装（`dsh_wdt_ready=true`，`dsh_pmu/dsh_wdt` 非 NULL，`dsh_guard.result==0`）时才成立 —— 那时 `dsh_diag_panic()` → `dsh_diag_restart()`（`dsh_watchdog.c:150-177`）写 PMU `INFORM2/3` + WDT 4096 + `SWRESET`，然后 `for(;;) cpu_relax()`；**任何一次 WARN/oops 都变成静默复位/静默死**。
- 若 `test_mode==1` 但 WDT 没武装：`dsh_diag_restart()` 在 `if (!dsh_pmu || !dsh_wdt) return;`（`dsh_watchdog.c:154-155`）直接返回 ⇒ 回到标准 oops 路径，**反而无害**。
- [`可疑`] 真死锁风险：`dsh_diag_panic()` 第一件事是 `raw_spin_lock_irqsave(&dsh_diag_lock, …)`（`dsh_debug.c:172`）。如果这次 die 恰好发生在 `dsh_mark()`/`dsh_diag_note()` 的临界区内（例如 `dsh_diag_publish()` 里的 `dc cvac` 触发 fault），同一个 CPU 会自锁，**test 模式下变成"什么都不打印的死锁"** —— 比复位更糟。普通模式不受影响（根本不进这个分支）。
- 额外一条（不在 10 问内但同源）：`kernel/panic.c:648-656` **无条件**调用 `dsh_diag_panic()`（不判 test_mode）。普通启动下 `dsh_pmu/dsh_wdt` 为 NULL ⇒ `dsh_diag_restart()` 直接返回 ⇒ panic 正常打印。**但如果 `panic()` 被调用的那一刻 `dsh_diag_lock` 正被本 CPU 持有，同样是自锁**；另外它会在 `pr_emerg("Kernel panic…")` **之前**先做一遍 608 字节哈希 + 6 次 cache 维护，panic 路径上多了一段不可中断的窗口。

### Q8 `primary_entry` 的入口判定在本配置下是否成立

条件逐项：

| 条件 | 本配置下的实际值 | 结论 |
|---|---|---|
| `adr_l x9,_text == 0x90000000` | `adr_l` 是 `adrp+add`，PC 相对。uniLoader 把 Image 拷到 0x90000000，MMU off ⇒ 运行期 `&_text` 就是 0x90000000 | ✓ 成立 |
| `CurrentEL == EL1` | uniLoader 已降到 EL1 | ✓ |
| `SCTLR_EL1.M == 0` | 进内核时 MMU off | ✓ |
| PIE / RELOCATABLE / RELR | `CONFIG_RELOCATABLE=y`，但这几行全是 PC 相对寻址，RELA/RELR 只修 `.data` 里的绝对指针，不影响 `adr_l` | ✓ 无影响 |
| `-Os` | `pi/` 目录才用 `-Os`（`arch/arm64/kernel/pi/Makefile:3`），head.S 是汇编，无关 | ✓ 无影响 |
| 39-bit VA | `CONFIG_ARM64_VA_BITS=39` ⇒ `KIMAGE_VADDR = _PAGE_END(39)+SZ_2G = 0xffffffc080000000`，与 System.map 的 `_text` 完全一致 | ✓ |
| KASLR | `# CONFIG_RANDOMIZE_BASE is not set` ⇒ `kaslr_offset` 恒 0，`va_base = KIMAGE_VADDR` | ✓ |

**不成立时会怎样**：跳过 `msr vbar_el1`，VBAR 保持 loader 留下的值（未定义）。后果不是"内核跑不了"，而是**探针/诊断能力静默消失**：早期异常会跳到垃圾向量（大概率是 fault 循环），`dsh_regs` 里不会留下任何东西。6.6 是无条件安装（`linux-6.6/arch/arm64/kernel/head.S:110-117`），所以这是相对 6.6 的**可诊断性回归**。

**7.4 的 `pi/` 阶段与 6.6 的执行环境差异**（这是本问的重点）：

- 6.6：`__primary_switch` 里 `bl __enable_mmu` → 内联写 `dsh_regs[0..4]`/`dsh_marker` → `bl clear_page_tables` → `bl create_kernel_mapping` → `load_ttbr1` → `bl __relocate_kernel` → `dsh_probe_checkpoint 6` → `br __primary_switched`。**BSS 清零在 `__primary_switched` 里用 `__pi_memset` 做**（`linux-6.6/arch/arm64/kernel/head.S:552-559`）。全部是 asm，天生位置无关。
- 7.4：`__primary_switch` 变成 `bl __enable_mmu` → `dsh_probe_checkpoint 4` → `bl __pi_early_map_kernel` → `dsh_probe_checkpoint 6` → `br x8`（`head.S:545-562`）。`__pi_early_map_kernel` 是 **C 代码**（`pi/map_kernel.c`），在 **TTBR1 还是空 `reserved_pg_dir`、只有 TTBR0 idmap** 的环境里跑，要做 BSS 清零、解析 FDT、`kaslr_early_init`、`map_kernel`（含 `memcpy` 到 `swapper_pg_dir`）。它由 `arch/arm64/kernel/pi/Makefile` 用 `-fpie -Os` + 链接时 `--prefix-symbols=__pi_` 特制。
- 端口的对接方式是对的：`head.S:564-567` 提供了
  ```asm
  564: 	.pushsection .text, "ax"
  565: SYM_FUNC_START(__pi_dsh_probe_c)
  566: 	b	dsh_probe_c
  567: SYM_FUNC_END(__pi_dsh_probe_c)
  ```
  正好对上 `--prefix-symbols=__pi_` 之后 `map_kernel.c:22` 的 `extern void dsh_probe_c(unsigned int stage);`。System.map 里 `__pi_dsh_probe_c = 0xffffffc0800420a8` 与 `dsh_probe_c = 0xffffffc0800420b0` 都存在，**说明这条链路是接通的**。
- [`可疑`] **真正走样的地方**：7.4 把 BSS 清零从 head.S 的 `__pi_memset` 移进了 `map_kernel.c`，而端口把上游的 `memset()` 换成了手写标量循环：
  ```c
  250: 	dsh_probe_c(10);
  251:
  252: 	/*
  253: 	 * The Exynos7420 hangs in the early optimized page-table clear.
  254: 	 * Clear the aligned BSS and tables with scalar 8-byte stores and
  255: 	 * keep the compiler from replacing the loop with memset.
  256: 	 */
  257: 	for (; word < end; word++)
  258: 		WRITE_ONCE(*word, 0);
  259: 	dsb(ishst);
  260: 	dsh_probe_c(9);
  ```
  功能上与上游 `memset(__bss_start, 0, init_pg_end - __bss_start)` 等价（范围相同、对齐相同）。**这条 workaround 是有来历的，但证据链不能直接搬过来**：
  - 6.6 树里对应的是 `clear_page_tables`（`linux-6.6/arch/arm64/kernel/head.S:210-221`），注释写着"原实现是 `b __pi_memset` 尾调用，**实测会挂死（标记停在 0x2401 之后再无进展）**"，改成了 8 字节/次内联清零；
  - 但 6.6 的 **BSS 清零仍然用 `bl __pi_memset`**（`head.S:552-559`），而且能跑完 —— 也就是说"会挂死"的观测只覆盖了 [init_pg_dir, init_pg_end) 这几十 KB 的**页表清零**，从来没覆盖过 22MB 的 BSS；
  - 7.4 把两者合并成一处 `[__bss_start, init_pg_end)`（22MB+），然后把整段换成标量循环。**证据范围（几十 KB 页表）与改动范围（22MB BSS）不匹配**，而且标量循环放在 MMU 已开、idmap 生效的 `early_map_kernel` 里，逐 8 字节写 22MB 本身就是可观的启动延迟。
  **建议：在 7.4 上做 A/B —— 只把"页表区间"保留标量循环、"BSS 区间"恢复 `memset`（或反过来），各刷一次**。这能确认 0x2401 那个挂死到底是 `dc zva` 类优化在有问题的映射上出事，还是当初对 6.6 的误判。

### Q9 时间/时钟源的改动在 7.4 上是否成立

三处逐一核对（**全部与 6.6 逐字相同**，只是行号不同）：

1. `arch/arm64/kernel/time.c:56-85`：纯插桩，`of_clk_init`/`timer_probe`/`tick_setup_hrtimer_broadcast`/`arch_timer_get_rate`/`pv_time_init` 一行逻辑都没改。
2. `kernel/time/timekeeping.c:2062-2110`：纯插桩（`dsh_probe_c(50..57)`），其中 54-57 在 `guard(raw_spinlock_irqsave)(&tk_core.lock)` 作用域内 —— 但这些是**裸 asm 调用，不取任何锁**，安全。
3. `drivers/clocksource/arm_arch_timer.c:411-465`：两条 `ate_match_dt` 的 erratum，`read_cntvct_el0 = arch_counter_get_cntpct`。7.4 的匹配函数是
   ```c
   bool arch_timer_check_dt_erratum(wa, arg)
   { const struct device_node *np = arg; return of_property_read_bool(np, wa->id); }
   ```
   ⇒ 用**属性名**（而不是 compatible）匹配，`"arm,cpu-registers-not-fw-configured"` / `"use-physical-timer"` 这种写法是有效的；调用点 `arch_timer_of_init()` 里 `arch_timer_check_ool_workaround(ate_match_dt, np)` 在 7.4 仍然存在（同函数内，`pi` 无关）。**机制成立**。
   另：`arm_arch_timer.c:877-900` 加了一段 `pr_info("DSH: CPU%u CNTVCT=…")`，`pr_info`=6，`loglevel=4` 下不上屏（不影响，但也别指望它当证据）。
4. `drivers/clocksource/exynos_mct.c:471-477`：
   ```c
   473: 	evt->rating = MCT_CLKEVENTS_RATING;
   474: 	/* The stock zeroflte firmware uses MCT for clockevents. Prefer it to
   475: 	 * the architectural timer (450) while retaining arch counter reads. */
   476: 	if (of_machine_is_compatible("samsung,zeroflte"))
   477: 		evt->rating = 500;
   ```
   注意 `MCT_CLKEVENTS_RATING` 在 arm64 上是 350（`exynos_mct.c:59-60` 的 `#else` 分支），arch timer 是 450（`arm_arch_timer.c:734`）⇒ **这条改动让 MCT 抢到了 clockevent**。**但 6.6 有完全一样的一行**（`linux-6.6/drivers/clocksource/exynos_mct.c:477`），6.6 能跑 ⇒ 这本身不是 7.4 的回归。

**能不能出现"jiffies 不走 / 时钟事件不触发"的静默挂死？能，而且这是本报告排第二的候选机制：**

- 失败模式 A（**响亮**）：`timer_probe()` 找不到任何 timer ⇒ `arch_timer_rate == 0` ⇒ `time.c:80` `panic("Unable to initialise architected timer.\n")`。会打印、会 `panic=10` 重启。**不是我们这次的现象。**
- 失败模式 B（**完全静默**）：clockevent 注册成功（`clockevents_config_and_register` 不校验中断是否真的会来），但 MCT local timer 的 PPI 永远不触发。此时：
  - `jiffies` 冻结；
  - 所有 `msleep()`/`schedule_timeout()`/`wait_for_completion_timeout()` 永久阻塞；
  - **没有任何 printk**（除非 RCU stall 检测器在 21s 后（`CONFIG_RCU_CPU_STALL_TIMEOUT=21`）报 `pr_err`，那要 RCU 还在跑、且 console 没被卡住）；
  - 现象 = "initcall 之后完全静默、SSH 起不来"。
- 失败模式 C：MCT 的 parent clock 没被使能（7.4 的 CCF/CMU 驱动与 6.6 不同）⇒ 计数值不动 ⇒ 同上。

**现成的判别工具已经在树里**：`dsh_diag_tick_test()`（`init/dsh_watchdog.c:69-120`）。它以 `dsh_diag_test_mode==1` 为门，读 `cntpct/cntfrq/cntp_ctl/cntp_cval`、`jiffies`、`kstat_cpu_irqs_sum()`，然后做一次 `schedule_timeout_uninterruptible(5)`，把 `remaining` 写进记录（`0x44a3` = 被唤醒 ⇒ tick 活；`0x44a4` = 超时未醒 ⇒ tick 死）。**这是验证 tick 是否工作的最便宜实验。**

### Q10 `drivers/clk/clk.c` 改了什么

**只改了一行**（`drivers/clk/clk.c:3541-3549`）：

```c
3541: /*
3542:  * DSH 2026-10-23: 打开时钟 debugfs 写入能力 …
...
3549: #define CLOCK_ALLOW_WRITE_DEBUGFS
3550: #ifdef CLOCK_ALLOW_WRITE_DEBUGFS
```

上游是 `#undef CLOCK_ALLOW_WRITE_DEBUGFS`，这里改成 `#define`。

- **没有**改 `clk_core_disable()` 的引用计数（`clk.c` 里该函数一字未动）；
- **没有**改 `clk_disable_unused()` / `clk_disable_unused_subtree()`（`late_initcall_sync` 的关时钟逻辑完全保持上游行为）；
- **没有**改 `clk_core_prepare/enable`、`clk_set_rate`、`clk_set_parent` 的判定路径；
- 唯一影响面：`#ifdef CLOCK_ALLOW_WRITE_DEBUGFS` 包住的四个 debugfs 属性变成 `0200` 可写 —— `clk_rate`、`clk_parent`、`clk_prepare_enable`（`clk.c:3743/3842/3910` 附近的 `clk_prepare_enable_fops` 等）。只有 root 在运行期 `echo ... > /sys/kernel/debug/clk/<name>/clk_rate` 才会走到。

⇒ **7.4 与 6.6 的 CCF 差异不会因为这个改动变成"关键时钟被关掉"**。这个改动与本次启动死亡无关。真正需要盯的时钟问题是"7.4 的 exynos CMU 驱动是否给 MCT/G3D 的 parent 上了电/开了门"，那是别的审计员的范围。

---

## 与 6.6 p412 的差异

同名文件在 6.6 树里怎么写、7.4 版有没有走样：

### 1. `arch/arm64/kernel/head.S`

| 项 | 6.6（能跑） | 7.4（死） | 走样？ |
|---|---|---|---|
| 装探针向量 | **无条件**（`head.S:110-117`） | **有条件**（`head.S:90-107`，`_text==0x90000000 && EL1 && M off`） | 是（可诊断性回归） |
| checkpoint 实现 | **内联宏**（`head.S:78-98`，`adr_l/ldr/cmp/str/b dsh_probe_exit` 展开在调用点） | `bl dsh_probe_stage`（`head.S:85-88` + `580-596`） | 是（改成了函数调用，x9-x11 被约定为可破坏） |
| checkpoint 编号 | 1-12（9/10/11 在 `__primary_switched` 里，12 在 `dsh_probe_c_entry`） | 1-11 在 asm + 5/9/10 在 `map_kernel.c` + 12 在 `dsh_probe_c_entry` + 13-69 在 C | 是（编号体系重排） |
| 换回 `vectors` | `head.S:527-537` 同款魔数判定 | `head.S:251-262` | **否，逻辑一致** |
| 向量表 | `.align 11` + 16×`b dsh_sync_handler`（`head.S:1107-1112`） | `head.S:695-700` | **否，逐字一致** |
| BSS 清零 | 在 `__primary_switched` 用 `bl __pi_memset`（`head.S:552-559`）；页表清零另用标量循环（`head.S:210-221`，注释记录了标记 0x2401 的挂死观测） | 两者合并成一处，全部改成标量循环（`pi/map_kernel.c:250-259`） | 是（见 Q8：证据范围与改动范围不匹配） |
| 内核映射 | `create_kernel_mapping`/`clear_page_tables`/`__relocate_kernel` 全在 head.S（asm） | `__pi_early_map_kernel`（C，`pi/map_kernel.c:245-303`） | 是（上游 7.x 的架构变化，端口已正确接 `__pi_dsh_probe_c`） |
| checkpoint 4 处的寄存器快照 | 在 `__primary_switch` 里写 `dsh_regs[0..4]` + `dsh_marker=0x2221`（`head.S:948-966`） | 删掉了（只在 probe 退出时写） | 是（普通启动不再留早期寄存器快照） |

### 2. 段布局 / 链接脚本

| 项 | 6.6 | 7.4 |
|---|---|---|
| `.dsh_p412` 输出段 | **不存在** | `vmlinux.lds.S:334-340`，钉死在 `_text+0x1493700` |
| 绝对地址 ASSERT | 无 | `vmlinux.lds.S:346-349` 四条 |
| Image 大小 ASSERT | 无 | `vmlinux.lds.S:385` `<= 0x15bb008` |
| `RW_DATA_PREFIX` 拆分 | 无（上游 `RW_DATA` 原样） | 新增（`asm-generic/vmlinux.lds.h:1183-1198`），`.data` 被拆成 `.data..p412_prefix` + `.data` |
| 变量定义 | `volatile unsigned long dsh_marker = 0x1111;`（`init/dsh_debug.c:17`，普通 `.data`）；`dsh_diag_test_mode __section(".data")`（`init/dsh_watchdog.c:50`） | `__dsh_loader_data(...)` → `.dsh_p412.*`（`include/linux/dsh_diag.h:5-9`） |

**这是 7.4 相对 6.6 最大的一处结构性改动**：6.6 靠"布局碰巧对上"让 loader 读到诊断变量，7.4 改成显式钉地址 + 链接期校验 —— 方向是对的，但代价是 `.data` 里凭空多出 ~1.2MB 的零洞（`RW_DATA_PREFIX` 结束 → `0x1493700`），这 1.2MB 是**实打实写进 Image 的**（因为 `_edata - _text == Image 大小 == 0x15AB808`，完全吻合），也是 Image 能从 6.6 的规模涨到 22.7MB 的原因之一。

### 3. `init/dsh_debug.c` / `init/dsh_watchdog.c` / `include/linux/dsh_diag.h`

逻辑（`dsh_diag_prepare/publish/mark/note/panic`、WDT/PMU 复位路径、`dsh_diag_tick_test`）与 6.6 相同；差别只有段属性（`__dsh_loader_data`）和 `include/linux/dsh_diag.h` 里新增的宏。**6.6 的 `init/dsh_debug.c` 里没有 `__dsh_loader_data`**。

### 4. `arch/arm64/kernel/traps.c` / `kernel/panic.c`

**逐字相同**（6.6 `traps.c:208/222/229`，`panic.c:339`；7.4 `traps.c:208/219/226`，`panic.c:653`）。不是回归。

### 5. `arch/arm64/kernel/setup.c` / `arch/arm64/mm/mmu.c` / `init/main.c`

插桩点基本相同（7.4 多了 `dsh_probe_c(5)`、`dsh_probe_c(9/10)` 落在 `map_kernel.c` 里，6.6 对应位置是 head.S 的 checkpoint 5/9）。`mmu.c` 的 `dsh_trace_pgtable_alloc()`（7.4 `mmu.c:107-128`）在 6.6 里没有 —— 7.4 新增的页表分配追踪。

### 6. `arch/arm64/kernel/time.c` / `kernel/time/timekeeping.c` / `drivers/clocksource/*` / `drivers/clk/clk.c`

**全部与 6.6 相同**（逐段对比过；`exynos_mct.c` 的 `rating=500`、`arm_arch_timer.c` 的 `ate_match_dt` erratum、`clk.c` 的 `#define CLOCK_ALLOW_WRITE_DEBUGFS` 在 6.6 都存在）。⇒ **这三块不是 7.4 的回归源**。

---

## 能解释"静默死"的候选机制（按可能性排序）

先把已确证的事实摆出来，它们是下面所有排序的依据：

- 7.4 屏幕最后一行是 `[ 0.389947] IOMMU: platform_driver_register ret=0`，即 `exynos_iommu_init()`（`drivers/iommu/exynos-iommu.c:1739-1741`，`module_init` = device_initcall 6）**正常返回 0**。
- 6.6 的同一位置是 `[ 0.354969] IOMMU: platform_driver_register ret=0`，**44ms 之后**就是 `[ 0.398490] panfrost 14ac0000.gpu: clock rate = 266000000`（`evidence/p412-boot-markers.log`）。
- 7.4 的 initcall 顺序（`evidence/7.4-gpu-initcall-order.txt`）：`… exynos_iommu_init6 → drm_core_init6 → drm_kms_helper_init6 → drm_sched_fence_slab_init6 → samsung_dsim_driver_init6 → simpledrm_platform_driver_init6 → panfrost_driver_init6 → …`。
- `die()`/`__die()` 的输出是 `pr_emerg`（级别 0，`traps.c:183`），`loglevel=4` **照样上屏**。
- 7.4 的屏幕上有 6.6 没有的 `IOMMU: probe_device … link-ok` / `IOMMU: attach … active=0 domain=1` 系列行 ⇒ 7.4 的 IOMMU 驱动在 probe 阶段**多做了 attach 动作**（写了 SYSMMU 寄存器）。

### M1 `exynos_iommu_init` 返回后的第一个 `dsh_mark()` 卡在互连上 —— 静默死（可能性最高）

`do_one_initcall()`（`init/main.c:1487-1494`）在 `fn()` 返回后**立刻**执行 `dsh_mark(0x4204)`，而 `dsh_mark()` 会做 10 次 `dc cvac` + `dsb sy`。`dsb sy` 要等全系统显式内存访问完成。如果 7.4 新增的 `IOMMU: attach` 路径往某个**电源域已关/时钟已门控**的 SYSMMU 寄存器写了值，这笔 Device 写会永久 pending，紧接着的 `dsb sy` 就永远不返回 —— **没有异常、没有 panic、没有输出，CPU 硬停**，与现象完全一致。而且这条路径上 `local_irq` 是开的，但 `dsb` 不吃中断。

**如何证实/证伪（一次真机实验，不需要改代码）**：让 uniLoader 在下次启动时读 `0x91493960`（`dsh_marker`）和 `0x91493700`（`dsh_diag` 前 6 个字）。
- 若 `dsh_marker == 0x4204` ⇒ `dsh_mark(0x4204)` **完成**了，M1 排除，死点在后一个 initcall（M1b：`drm_core_init`/`panfrost` 内部）。
- 若 `dsh_marker` 是一个 `0xffffffc08xxxxxxx` 形式的地址，且等于 `exynos_iommu_init` 的地址 ⇒ `dsh_mark(fn)` 是在进 `fn()` 之前写的，说明死点在 `exynos_iommu_init` 内部**或**紧随其后的 `dsh_mark(0x4204)`，M1 基本坐实。
- 若 `dsh_marker == 0x1111`（Image 初值）⇒ 整个 `dsh_mark` 机制没生效过（DRAM 被复位清掉，或根本没跑到），需要换用 JTAG/UART。

**交叉验证（更强但更贵）**：把 `exynos_iommu_init()` 临时改成 `return 0;`（不注册驱动）再刷一次。若内核能过 0.389s 并出现 panfrost 的行 ⇒ 死点在 IOMMU 驱动；若照样静默死 ⇒ M1 排除。

### M1b `drm_core_init` / `samsung_dsim` / `panfrost` 内部无限等待（与 M1 共用同一实验）

若 `dsh_marker == 0x4204`，下一批 initcall 是 DRM 家族。7.4 的 panfrost 在 probe 里要 `clk_get_rate`/`clk_prepare_enable`/`pm_runtime_get_sync`，任何一环拿到 7.4 新 CCF 的坏时钟都可能死等（比如 `clk_core_prepare` 里等 PLL lock 的轮询没有超时）。6.6 的 panfrost 有 "G3D safe ramp ready" 这类端口日志，7.4 是上游代码、**没有任何中间输出**，所以死在 probe 里就是纯静默。

**实验**：把 `loglevel=4` 改成 `ignore_loglevel`（或 `loglevel=8`）+ `initcall_debug` 再刷一次。`initcall_debug` 会在每个 initcall 前后打印耗时（`do_trace_initcall_start/finish`），能直接看到**最后一个进入但没有 finish 的是谁**。这是成本最低、信息量最大的一次实验，**建议第一个做**。

### M2 VBAR 永久停在 `dsh_vectors` —— 任何异常 = 静默 `wfe`

只在 `dsh_regs[15] == 0x44534850524f4245` 时成立。本次 Image 里该槽是 `0xdead`，所以**前提是 loader 在一次普通启动里留下了魔数**（比如上一次探针运行的残留没被覆盖）。
**实验**：loader 读 `0x914939e0`（= `dsh_regs[15]`）。
- `0xdead` ⇒ 普通启动，M2 排除。
- `0x44534850524f4245` ⇒ M2 坐实：内核从 `primary_entry` 起就一直用探针向量，0.389s 之后某个异常（哪怕是一个 WARN 或一次 page fault）被 `dsh_sync_handler` 吞掉，停在 `wfe`。此时 `dsh_regs[8]`(ESR)、`dsh_regs[9]`(FAR)、`dsh_regs[10]`(ELR)、`dsh_regs[11]`(计数器) 会留下**完整现场**，读出来就能定位。
**廉价旁证**：`dsh_marker` 会停在 `0x2800`（handler 第一步写的值，`head.S:704-706`）—— 这个值非常独特，一眼可辨。

### M3 clockevent 不触发 → jiffies 冻结 → 所有等待永久挂住

`exynos_mct.c:476-477` 让 MCT（rating 500）压过 arch timer（450）成为 clockevent。注册成功不保证中断会来。7.4 的 CCF/CMU 与 6.6 不同，MCT 的 parent clock（`fin_pll`/`mct`）没被使能 ⇒ 计数值不动 ⇒ tick 死。
**实验**：用 `dsh_diag_test_mode = 1` 触发 `dsh_diag_tick_test()`（`dsh_watchdog.c:69-120`），它会把 `cntpct` 两次读数、`cntfrq`、`cntp_ctl`、`jiffies` 前后值、IRQ 计数增量、以及 `schedule_timeout_uninterruptible(5)` 的返回值写进 `dsh_diag`。
- `remaining == 0` 且 `jiffies` 增长 ⇒ tick 活，M3 排除。
- `remaining > 0` 或 jiffies 不增 ⇒ tick 死，M3 坐实。
**注意**：这个实验要求 loader 能在普通启动时把 `test_mode` 写成 1 并读回记录，也就是走一次"探针启动"。

### M4 早期异常（`__primary_switched` 之前）被探针向量吞掉

与"0.389s 已经打印了 20 多行"矛盾 —— 那时 `vectors` 早已恢复。**只有在 M2 成立时**才会出现"早期没死、后期死"的组合。**优先级最低**，且被 M2 的同一实验覆盖。

### M5 `dsh_mark()` 在中断关闭期做 `dsb sy`

`main.c:1133-1222` 的 15 处 `dsh_mark()` 都在 `local_irq_enable()`（`main.c:1238`）之前。如果这些位置里任何一次 `dsb sy` 卡住，就是硬停。但它发生在 0.389s **之前**，与现象不符（0.389s 是 initcall 阶段，早已过 `local_irq_enable()`）。⇒ **只作为"未来会更早死"的隐患记录，不是本次的解释**。

### 建议的实验顺序（从最便宜到最贵）

1. `ignore_loglevel` + `initcall_debug` + `panic=0`（不自动重启）刷一次 —— 一次实验同时鉴别 M1/M1b/M3，并且如果真有 oops 会立刻现形。
2. loader 读 `0x914939e0`（magic）、`0x91493960`（marker）、`0x91493700`（record 前 6 字）—— 零成本，直接给出"停在哪个 initcall"。
3. `echo 1 > /proc/sys/kernel/...` 不可行（没起来），所以改用 `dsh_diag_test_mode=1` 跑 `dsh_diag_tick_test()` 专测 M3。
4. 把 `exynos_iommu_init()` 临时短路 / 把 `drm`+`panfrost` 从 defconfig 里摘掉，二分定位。
5. 最后做 `map_kernel.c:250-259` 的 A/B：只对 `[init_pg_dir, init_pg_end)` 或只对 BSS 恢复 `memset`，验证 6.6 里 0x2401 那个观测到底属于哪一段。

---

## 更新：IOMMU 之后到下一个 initcall 的精确指令链

依据的新事实：死点窗口 `0.389947s < T < 0.79s`（下界 = `IOMMU: platform_driver_register ret=0` 的 `pr_emerg`，`drivers/iommu/exynos-iommu.c:1741`；上界 = p412 在 `0.789503s` 打的 `samsung-pwm ... failed to get timer base clk`，7.4 屏上没有）；`dsh_vectors` 在正常启动已换回 `vectors` ⇒ 走标准 oops ⇒ 与"没有 `Internal error:`"自洽。

### U1. `exynos_iommu_init()` 返回 0 之后到下一条 initcall 的完整序列

`exynos_iommu_init()` 的最后三条语句（`drivers/iommu/exynos-iommu.c:1738-1746`）：

```c
1738: 	pr_emerg("IOMMU: init enter\n");
1739: 	ret = platform_driver_register(&exynos_sysmmu_driver);
1740: 	pr_emerg("IOMMU: platform_driver_register ret=%d\n", ret);   ← 屏幕上最后一行
1741:
1742: 	if (ret) { ... goto err_reg_driver; }
1743:
1744: 	return 0;
```

`pr_emerg` 是**最后一条有副作用的语句**，之后就是 `if (ret)`（假）→ `return 0`。所以"最后一行"之后，序列是：

```
 1  exynos_iommu_init 尾声：mov w0,#0 ; ldp/ret          （无 MMIO、无内存写）
 2  do_one_initcall 的 ret = fn(); 返回            init/main.c:1493
 3  dsh_mark(0x4204)                              init/main.c:1494   ← 见下 3.1~3.8
 4  do_trace_initcall_finish(fn, 0)               init/main.c:1495
      → trace_initcall_finish → 静态键未开 ⇒ 分支不取；开了 initcall_debug 才走
        trace_initcall_finish_cb（读 ktime，无 MMIO）
 5  msgbuf[0]=0; preempt_count 比较; irqs_disabled 比较;   init/main.c:1497-1506
 6  WARN(msgbuf[0], ...)                          init/main.c:1507（条件为假 ⇒ 只读判断）
 7  add_latent_entropy()                          init/main.c:1509（写 entropy 池，无 MMIO）
 8  return ret
 9  do_initcall_level 的循环体：fn++ ; initcall_from_entry(fn)  init/main.c:1555-1556
      → offset_to_ptr(entry)：一次 load（.initcall6.init）+ add      include/linux/init.h:115-118
10  do_one_initcall(drm_core_init)
11  dsh_mark((unsigned long)&drm_core_init)        init/main.c:1487
12  initcall_blacklisted(fn)                       init/main.c:1489
13  do_trace_initcall_start(fn)                    init/main.c:1492
14  drm_core_init()  ← 下一条 initcall 自己的第一句
```

`dsh_mark(0x4204)` 逐段拆开（`init/dsh_debug.c`）：

```
3.1 raw_spin_lock_irqsave(&dsh_diag_lock, flags)      dsh_debug.c:118
      → daifset #2（关 IRQ）+ ldaxr/stxr 于 dsh_diag_lock（.data）
3.2 if (dsh_diag_fatal) …                              dsh_debug.c:119
3.3 dsh_diag_prepare()                                 dsh_debug.c:123
      → 4 次 load+cmp：magic / version / bytes / build_id        dsh_debug.c:59-63
      → 本时刻四项全中（见 U3）⇒ 快路径，不 memset
3.4 dsh_diag.stage = 0x4204; dsh_diag.sequence++       dsh_debug.c:124-125
3.5 dsh_diag_publish()                                 dsh_debug.c:74-97
      magic=…; checksum=0                              dsh_debug.c:81-82
      608 次 FNV-1a 循环（load+eor+mul，约 1800 条）     dsh_debug.c:83-86
      checksum=hash                                     dsh_debug.c:87
      10 × dc cvac（0x700/0x740/…/0x940）                dsh_debug.c:94-95
      asm("dsb sy")                                     dsh_debug.c:96   ← 挂点 #1
3.6 dsh_mark_legacy(0x4204)                            dsh_debug.c:129
      str x, [&dsh_marker]                              dsh_debug.c:101
      dc civac, &dsh_marker                             dsh_debug.c:102
      asm("dsb sy")                                     dsh_debug.c:103  ← 挂点 #2
3.7 raw_spin_unlock_irqrestore（daif 恢复）             dsh_debug.c:130
3.8 dsh_diag_heartbeat()                               dsh_debug.c:131
      smp_load_acquire(&dsh_wdt_ready) == false ⇒ ret   dsh_watchdog.c:144-145
```

**结论**：整条链上**唯一可能"挂住 CPU"的原语只有两个 `dsb sy`（`dsh_debug.c:96`、`:103`）**，其余全是寄存器/内存读写与一条确实有界的 608 次哈希循环。`drm_core_init()` 自己的第一句要到第 14 步才跑，而在它之前还有一次 `dsh_mark(&drm_core_init)`（第 11 步）。

### U2. `dsh_mark()` 在 0.42s 能否自己挂住

**(a) 映射：一定已经是 Normal cacheable。** `paging_init()` → `map_mem()`（`arch/arm64/mm/mmu.c:1497-1505`）里有专门一句：

```c
1247: 	/* Map the kernel data/bss so it can be remapped later */
1248: 	__map_memblock(init_end, kernel_end, pgprot_tagged(PAGE_KERNEL), flags);
```

`init_end = __pa_symbol(__init_end) = 0x91450000`、`kernel_end = __pa_symbol(__bss_stop) = 0x91606000`（`mmu.c:1206-1209`），`0x91493700` 落在其中 ⇒ 属性为
`PAGE_KERNEL = __pgprot(_PAGE_KERNEL)`（`pgtable-prot.h:108`）、`_PAGE_KERNEL = (PROT_NORMAL | PTE_DIRTY)`（`pgtable-prot.h:55`）、`_PAGE_DEFAULT` 含 `PTE_ATTRINDX(MT_NORMAL)`（`pgtable-prot.h:53`）、`MT_NORMAL = 0`（`memory.h:171`）⇒ **Normal, Inner/Outer WB, read/write-allocate, shareable**。`pgprot_tagged()` 只在 MTE 开启时加 tag 位，本配置 MTE 关闭 ⇒ 与 `PAGE_KERNEL` 完全等价。
同一物理页还有第二张映射（镜像映射 `_data.._end`，`pi/map_kernel.c:94-95`，同样是 `PAGE_KERNEL`）—— 两张别名属性一致，不会产生 attribute aliasing。`mark_rodata_ro()`（`mmu.c:1277` 起）在 0.42s 还没跑，而且只管 rodata，不碰 `.data`。

**(b) `dc cvac/civac` 作用在未映射地址**：产生 translation fault（data abort, same EL），走 `do_mem_abort` → `die()` → `pr_emerg("Unable to handle kernel paging request")`（`traps.c:183` 一族）——**会上屏**。前面已确认屏上没有 `Internal error:` ⇒ 不存在这种 fault。
**作用在 Device/nGnRnE 地址**：架构上缓存维护对 Device 内存"效果不可预测"、实现上被忽略且**不产生 fault**（前提是有翻译且权限允许）；但我们这条是 Normal，此路不通。

**(c) `dc civac` 打在未 64 字节对齐的 `dsh_marker` 上是否合法**：合法。`dsh_marker = _text+0x1493960`（物理 `0x91493960`），**32 字节对齐但不是 64**。按 ARM ARM，`DC CVAC/CIVAC`（by VA）**没有对齐要求**，作用于包含该地址的那条 cache line；要求对齐的是 **`DC ZVA`**（必须是 4×2^DminLine 的整数倍，否则 alignment fault）。这里没有 ZVA。副作用只是：那条 civac 作用在 `[0x…940, 0x…980)` 这一行上，而这一行同时装着 `dsh_diag` 的尾巴（record 到 0x960 为止）、`dsh_marker`（0x960）和 `dsh_regs[0..3]`（0x968-0x980）。clean+invalidate 不丢数据，单核（`maxcpus=1`）无并发脏副本 ⇒ 安全。

**(d) 所以 dsh_mark 自己挂住的唯一现实机制**：`dsb sy`（`dsh_debug.c:96/103`）在等一个**永远不会完成的显式内存访问**。而这个挂起写不一定是 `dsh_mark` 自己发的 —— 更可能是前一条 `pr_emerg` 的 fbcon 写（见 U4）或 IOMMU attach 阶段发的 SYSMMU 写。

### U3. `dsh_diag_prepare()` 的四项校验：会不会读到脏东西 / 写越界

**(a) 冷启动必然不匹配**（所以第一次 `dsh_mark` 一定 memset 一次）：Image 里 `dsh_diag` 的 `magic = 0`（逐字节核对过，`off 0x1493700 = 0x0`），而 `dsh_diag_prepare()` 的第一条要求就是 `magic == DSH_DIAG_MAGIC`（`dsh_debug.c:59`）。何况 uniLoader 每次启动都把 Image 整段拷进去（`kernel_size = 22,786,056` 覆盖 `0x1493700`）⇒ 每次冷启动 re-copy 后 magic 必为 0。
⇒ **第一次 `dsh_mark`（`main.c:1133`）会走 memset**；此后 magic 已被 `dsh_diag_publish()` 置位（`dsh_debug.c:81`），四项恒中 ⇒ **0.42s 这次 `dsh_mark` 走的是快路径，不 memset**。

**(b) 万一匹配（≈2^-128）**：`build_id` 是 `date +%s%N` 的纳秒值（`init/Makefile` 的 `cmd_dsh_id`，实测 `0x18ee185a6292403e`），要与 magic(64b)+version+bytes 同时命中才可能跳过 memset。即便命中，后果也只是**把上一轮残留当本轮记录发布**（`run_id`/`sequence`/`text` 是旧的），FNV 循环仍然只读 `[&dsh_diag, &dsh_diag+608)` 这 608 字节，**不会越界读**。这是"取证误导"而不是"内存安全"。若要更稳，可在 `prepare()` 里把 `run_id`/`sequence` 也纳入判定，或先无条件清 `magic` 再校验。

**(c) 不匹配时写 608 字节会不会踩到邻居**：不会。三方对齐：
- `static_assert(sizeof(struct dsh_diag_record) == 608)`（`init/dsh_debug.c:44`，还有 `offsetof(checksum)==88`、`offsetof(text)==96`）；
- lds 把 record/marker/regs 顺序排成 `0x0 / 0x260 / 0x268`，`test_mode` 补到 `0x350`（`vmlinux.lds.S:334-340`）+ 四条绝对偏移 ASSERT（`:346-349`）；
- System.map 实测 `dsh_diag=…700 / dsh_marker=…960 / dsh_regs=…968 / dsh_diag_test_mode=…a50`。
⇒ `memset(&dsh_diag, 0, 608)` 恰好覆盖 `[0x700, 0x960)`，**不碰** `dsh_marker`(0x960)、`dsh_regs`(0x968-0xa28)、`test_mode`(0xa50)。

**(d) 新发现：这个 memset 会走 `dc zva` 路径。** 7.4 的 `memset` 实现（`arch/arm64/lib/memset.S`）在"清零且 `count >= 128`"时启用 ZVA：
```asm
146: 	cmp	count, #128
147: 	b.lt	.Lnot_short
149: 	mrs	tmp1, dczid_el0
150: 	tbnz	tmp1, #4, .Lnot_short          // DZP=1 则禁用
152: 	and	zva_len, tmp1w, #15
153: 	lsl	zva_len, tmp3w, zva_len
...
168: 	sub	zva_bits_x, zva_len_x, #1
169: 	neg	tmp2, dst
170: 	ands	tmp2, tmp2, zva_bits_x
171: 	b.eq	2f                              // dst 已对齐 ⇒ 直接 zva
198: 	dc	zva, dst
```
608 ≥ 128 且 `dsh_diag` 64 字节对齐 ⇒ 走 `2f` ⇒ 执行 9 条 `dc zva` + 32 字节尾巴。
**这条与 6.6 在 `clear_page_tables` 上记录的"`__pi_memset` 挂死、标记停在 0x2401"是同一个机制族**（同样的 zva 路径、同样的"清零"场景）。本次 0.42s 处不会执行（快路径），所以**不是本次死点**；但它是"任意一次 `memset(&dsh_diag,…)` 都可能复现 0x2401"的第一嫌疑，值得做一次替换实验（见 U5-E4）。

### U4. `pr_emerg` 之后 printk 路径会不会睡死

调用链（`console=tty0`）：`pr_emerg` → `vprintk` → `console_flush_all(do_cond_resched)`（`kernel/printk/printk.c:3343`）→ `console_flush_one_record`（`:3236`）→ `con->write` → `con_write`（`drivers/tty/vt/vt.c:3781`）→ `do_con_write`（`vt.c:3396`，开头 `guard(console_lock)()`，`vt.c:3410`）→ `par->bitops->putcs`（`drivers/video/fbdev/core/fbcon.c:1396-1404`）→ 帧缓冲写入。

逐个阻塞点评估：

| 阻塞点 | 是否会"睡死" | 依据 |
|---|---|---|
| `do_con_write` 内部 | **否**：函数体内无 `msleep`/`cond_resched`/`schedule`，只有 `schedule_console_callback()`（只排队不睡） | `vt.c:3396-3620` 区间 grep |
| `guard(console_lock)` | 只在**被别的上下文持有**时阻塞；`maxcpus=1` 且 printk 是唯一持有者 ⇒ 不阻塞 | `vt.c:3410` |
| `printk.c` 的 `cond_resched()` | 只在 `console_may_schedule==1` 时走；正常 printk 路径它是 0 | `printk.c:3306-3307`、`:2045`、`:2920` |
| fbcon 的帧缓冲写 | **可能**：`putcs` → `cfb_imageblit`/`sys_imageblit` 写 ioremap 的 decon 帧缓冲；若该设备已挂死，写会在 WC 缓冲刷出时卡在**下一条 `dsb`** | `fbcon.c:1396-1404` |
| `keep_bootcon` 带来的第二条控制台 | **可能**：`printk.c:3877-3887/4224/4478`，`keep_bootcon` 让 bootconsole 不被注销 ⇒ 每条 printk 多写一个控制台；如果它的写地址在 7.4 上已被 decon 接管（`upstream/v1/0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch` 正在改这块），它就是"最后一行"的天然候选 | 需另一路审计 |

**关键判断**：屏幕上的 `[ 0.389947] IOMMU: platform_driver_register ret=0` 是**完整一行**（连时间戳都在），说明这一行的 `putcs` 已经把字符送出去了 ⇒ printk **没有卡在渲染里**。但"送出去"是 post 语义：那笔 Device 写会在**紧随其后的 `dsh_mark(0x4204)` 的第一条 `dsb sy`（`dsh_debug.c:96`）**上兑现。⇒ **printk 更像"制造挂起写的人"，而不是"挂点"。** 这与 U2(d) 完全吻合：挂点只有一个，制造者有两个（fbcon 写 / IOMMU attach 的 SYSMMU 写）。

### U5. 修正后的候选排序与判别实验

| 排序 | 机制 | 与死点窗口的一致性 |
|---|---|---|
| **1** | **M1′**：`dsh_mark(0x4204)` 的 `dsb sy`（`dsh_debug.c:96` 或 `:103`）兑现了一个挂起的 Device 写。制造者二选一：(a) 上一行 `pr_emerg` 的 fbcon/decon 写；(b) `IOMMU: attach …` 阶段对 SYSMMU 寄存器的写（7.4 新增，6.6 日志里没有 attach 行） | **完美**：最后一行 = IOMMU 那行，之后 CPU 卡在 `dsb`，无异常无输出 |
| 2 | **M1b**：`drm_core_init` / `samsung_dsim` / `panfrost` 内部死等（时钟/regulator/runtime pm 轮询无超时） | 一致（0.4~0.79s 之间没输出） |
| 3 | **M4′**：printk 路径本身卡住（`console_lock` 被长期持有 / bootconsole 写地址已失效） | 需要解释"为什么这一行是完整的" |
| 4 | **M2**：VBAR 滞留 `dsh_vectors` | 已被 `dsh_regs[15]=0xdead` 排除，除非 loader 残留魔数 |
| 5 | **M3**：tick 死 | 时间上可能（MCT 的 PPI 若在 0.4s 前后停），但 0.389s 的时间戳只证明计数器在走，不证明 tick 在走；需 tick test |

**判别实验（按代价排序）**

- **E0（零成本，先做这个）**：让 uniLoader 读 5 个字——`0x914939e0`(regs[15] magic)、`0x91493960`(marker)、`0x91493700`(record.magic)、`0x91493730`(record.stage, +48)、`0x91493728`(record.sequence, +40)。判读表：

| 读到的 marker | record.stage | 结论 |
|---|---|---|
| `&exynos_iommu_init`（`0xffffffc0…`） | `0x4204` | 卡在 **挂点 #1**（`dsh_debug.c:96`）：publish 已写完 checksum、cvac 已跑、卡在 `dsb` ⇒ M1′ 成立 |
| `&exynos_iommu_init` | ≠`0x4204` | 卡在 **pr_emerg 的 console 写**里 ⇒ M4′ 成立 |
| `0x4204` | `0x4204` | publish + legacy 都完成 ⇒ 卡在 `:103` 的 `dsb`、`do_trace_initcall_finish`、或第 11 步的 `dsh_mark(&drm_core_init)` |
| `&drm_core_init` | `&drm_core_init` | 卡在 `drm_core_init` 内部 ⇒ M1b |
| `0x2800` | 任意 | 进过探针向量的 handler ⇒ M2（`head.S:705`） |
| `0x1111` | `0x0` | 记录根本没落过盘（DRAM 被复位清掉 / loader 没读）⇒ E0 无效，改走 E1 |

- **E1**：`ignore_loglevel initcall_debug` 再刷一次。`do_trace_initcall_start/finish` 会为每个 initcall 打开始/结束行；若看到 `exynos_iommu_init` 的 **finish** 行而没有下一条 `drm_core_init` 的 start 行 ⇒ 死点在两步之间（即 `dsh_mark`/`dsh_mark` 链上）；若 start 行出现 ⇒ M1b。
- **E2**：把 `console=tty0` 拿掉（例如只留 `earlycon` 或 `console=null`），保留 `keep_bootcon` 的对照各刷一次。若死点位置随 console 配置移动 ⇒ 是 console 写路径（M4′）；若纹丝不动 ⇒ 是 M1′/M1b。
- **E3**：临时把 `init/main.c:1494` 的 `dsh_mark(0x4204)` 注释掉（只改这一行）再刷。若不再挂在同一位置 ⇒ 那两个 `dsb` 就是挂点（M1′ 成立）；若照样静默 ⇒ 排除 `dsh_mark`，指向 M1b/M4′。**注意**：这一改会改变 Image 大小/布局，正好也验证 `.dsh_p412` 的 ASSERT 是否如设计般拦住。
- **E4**（专测 0x2401 同源假说）：把 `dsh_diag_prepare()` 的 `memset(&dsh_diag, 0, sizeof(dsh_diag))` 换成 8 字节显式循环（与 6.6 `clear_page_tables` 的写法一致），再刷。若"第一次 dsh_mark 挂死"的现象消失 ⇒ `dc zva` 在这块板子上确实不可靠，应把所有早期 `memset` ≥128B 的调用点逐个替换。

---

## 收口：status 2 的来源

新的确凿证据（串口读到的 DSH 记录）：`stage=0x9999`（`dsh_diag_panic` 专用）、`fmt≈"Attempted to kill init! exitcode=0x%08x\n"`（`kernel/exit.c:934`）、`exitcode=0x00000200`（= 2）、`seq=2232`（完整启动量级）。
⇒ **内核没挂，一路跑到用户态；是 PID 1 以 status 2 退出触发 `panic()`，再被 `panic=10` 变成重启循环。** 下面把 status 2 的来源穷尽掉。

### V1. argc 侧：`nokaslr` 是**唯一**泄漏的裸参数（代码级闭合）

argv 的构造链：

```c
init/main.c:201   static const char *argv_init[MAX_INIT_ARGS+2] = { "init", NULL, };
init/main.c:1611  argv_init[0] = init_filename;            // run_init_process()
init/main.c:1619  ret = kernel_execve(init_filename, argv_init, envp_init);
init/main.c:171   static char *ramdisk_execute_command = "/init";
init/main.c:1730  ret = run_init_process(ramdisk_execute_command);
```

裸参数（不带 `=`）进 `argv_init[]` 的唯一入口：

```c
init/main.c:632   } else {
init/main.c:633   	/* Command line option */
init/main.c:635   	for (i = 0; argv_init[i]; i++) { ... }
init/main.c:641   	argv_init[i] = param;
```

`argv_init[0]` 初值是 `"init"`（非 NULL）⇒ 第一个泄漏参数落在 **`argv_init[1]`** ⇒ `argc = 2`。

cmdline 里四个裸参数逐个核对消费状态：

| 裸参数 | 消费者 | `文件:行号` | 本构建是否真的存在 |
|---|---|---|---|
| `clk_ignore_unused` | `__setup` | `drivers/clk/clk.c:1588` | ✓ `CONFIG_COMMON_CLK=y` |
| `pd_ignore_unused` | `__setup` | `drivers/pmdomain/core.c:1476` | ✓ `CONFIG_PM_GENERIC_DOMAINS=y` |
| `keep_bootcon` | `early_param` | `kernel/printk/printk.c:3887` | ✓ 无条件编入 |
| **`nokaslr`** | `early_param` | `arch/arm64/kernel/kaslr.c:41` | **✗ 整个 kaslr.o 没编** |

决定性的一行：

```make
arch/arm64/kernel/Makefile:62   obj-$(CONFIG_RANDOMIZE_BASE)		+= kaslr.o
```
本构建 `# CONFIG_RANDOMIZE_BASE is not set` ⇒ **`kaslr.o` 不参与链接 ⇒ `early_param("nokaslr", parse_nokaslr)`（`kaslr.c:41`）在二进制里根本不存在**。

那 `pi/idreg-override.c:262` 的 alias 呢？**它不消费参数**，只读：

```c
arch/arm64/kernel/pi/idreg-override.c:378   for (i = 0; parse_aliases && i < ARRAY_SIZE(aliases); i++)
arch/arm64/kernel/pi/idreg-override.c:379   	if (!memcmp(buf, aliases[i].alias, len + 1))
arch/arm64/kernel/pi/idreg-override.c:380   		__parse_cmdline(aliases[i].feature, false);
```
`__parse_cmdline()`（`:348-382`）从头到尾只做"拷 token 到栈上 `buf` → `match_options(buf)` → 命中 alias 就递归解析 alias 的**替换串**"，`cmdline += len` 动的是局部指针，**从不写回、从不删除原 token**。而且它产出的是 `arm64_sw.nokaslr=1` 这个 **feature override**，与内核参数表（`__setup/__param`）是两套东西。
⇒ `nokaslr` 仍完整留在 `saved_command_line` 里，等 "Booting kernel" 那一轮 `parse_args()` 处理。

`unknown_bootoption()` 的其余过滤条件也都不成立（`init/main.c:586-644`）：
- `sysctl_is_alias(param)`（`:598`）→ 否；
- bootloader 标识 `BOOT_IMAGE=`/`kexec`（`:595, 604-607`）→ 否；
- `obsolete_checksetup()`（`:610`）→ 没有同名 `__setup` 条目，返回 0；
- `strnchr(param, len, '.')`（`:614`）→ `"nokaslr"` 里没有 `.`，不跳过。

⇒ **`argv_init[1] = "nokaslr"`，`argv = {"/init", "nokaslr", NULL}`，`argc = 2`。**
**判断：确定，不需要真机验证**（代码路径闭合；前提只是"真机 cmdline 与给定的一致"）。

补充：含 `=` 的未知参数（`rodata=off`、`systemd.*=…`）走的是 `envp_init`（`main.c:620-631`），**不影响 argc**；`systemd.log_*` 还因为含 `.` 在 `:614` 被直接跳过。`rodata=off` 本身由 pi alias（`idreg-override.c:263`）生效，不依赖参数表。

### V2. getpid 侧：**不可能**失败

- `/init` 由 `kernel_init` 直接 `kernel_execve`（`init/main.c:1730` → `:1619`），进程始终是 PID 1；exec 不改 PID。
- 初始 PID namespace 自映射，`getpid()` 返回 `task_tgid_vnr(current)` = 1；`CONFIG_PID_NS=y` 只影响子 namespace，内核不会给 PID 1 套一个非初始 ns。
- `CONFIG_BASE_SMALL` 未设置（本次 `.config` 里无此项），即使设置也只改 PID_MAX 上限，不影响 1 号。
⇒ `getpid() != 1` 恒为假。

### V3. `status 2` 的唯一性：`pmsg-init.c` 全部出口枚举

| 行号 | 出口 | 条件 | 能否产生 PID1 的 status 2 |
|---|---|---|---|
| `bringup/pmsg-init.c:97` | `return 1` | 仅 `--self-test` 且 hash 失败 | 否 |
| `:99` | `return 0` | `--self-test` 通过 | 否 |
| **`:101`** | **`return 2`** | `argc != 1 \|\| getpid() != 1` | **是（唯一）** |
| `:137` | `_exit(127)` | fork 出的子进程里 execve 失败 | 否（不是 PID1） |
| `:239` | `_exit(127)` | PID1 的 `execv("/bin/switch_root")` 失败 | 否（127 → 0x7F00） |
| `:251` | `reboot(RB_AUTOBOOT)` | `automatic` 为真 | 否（不退出） |
| `:254-259` | `idle:` `for(;;){waitpid(-1,WNOHANG); pause();}` | 其余全部情况 | 否（**永不退出**） |

关键：**没有 `return WEXITSTATUS(status)` 这类把子进程状态当自己退出码的路径**。子进程的 `status` 只在 `:177` 与 88 比较一次（`WIFEXITED(status) && WEXITSTATUS(status) == 88`），其它情况一律落到 `:242` 的报告 + `:254` 的 `pause()` 死循环。
⇒ **PID1 的 exit status 只可能是 0/1/2/127，其中 2 只能来自 `:101`**；而 `argc=2` 时 `:96` 的 `--self-test` 分支也不会命中（`argv[1]` 是 `"nokaslr"` 不是 `"--self-test"`）。

### V4. switch_root / systemd 侧：**排除**

1. `/etc/rc` 是 `pmsg-init` 的**子进程**（`pmsg-init.c:128-138`：`fork()` → `execve("/bin/sh", {"sh","/etc/rc"})`），PID ≥ 2。它无论退出几，都**不可能**触发 `kernel/exit.c:934` 的 "Attempted to kill init"。
2. 真正的 PID1 交接是"rc 写 `/tmp/dsh-handover` 后 `exit 88`"（`/tmp/initrd/root/etc/rc` 的 `dsh_try_switch_root` 末段）→ `pmsg-init.c:177` 捕获 88 → `:223 execv("/bin/switch_root", …)`。失败则 `:239 _exit(127)`（exitcode 会是 0x7F00），成功则 `switch_root` 自己失败时的退出码（busybox 通常 1 → 0x0100）。
3. 观测 `exitcode=0x00000200 = 2`，既不是 0x7F00 也不是 0x0100 ⇒ **switch_root 之后才死**这一支被数值直接排除。
4. 何况 `switch_root` 只在 `DSH_SWITCH=1`（`chosen/g9209,command` 为空或含 `bootdebian`）时才走；本次连 `:101` 都没过，压根没 fork 出 `/etc/rc`。
5. systemd 侧（`/sbin/init --version` 预检、`chroot` 超时 15s 等）全部在 `dsh_try_switch_root` 内，同样到不了。

### V5. 唯一结论 + 修法

**结论（唯一）**：`argc` 侧。`nokaslr` 因 `CONFIG_RANDOMIZE_BASE=n` 失去唯一消费者（`kaslr.o` 不编），作为裸参数落进 `argv_init[1]` ⇒ `/init` 的 `argc=2` ⇒ `pmsg-init.c:101` 返回 2 ⇒ PID 1 退出 ⇒ `kernel/exit.c:934` panic ⇒ `panic=10` 重启循环。
与全部观测吻合：`stage=0x9999`（panic 钩子）、`fmt`（exit.c 的格式串）、`exitcode=0x200`（status 2 << 8）、`seq=2232`（完整启动量级，说明确实跑完了所有 initcall 才 exec `/init`）。

**修法（双保险，任一都能单独救活；建议两条都做）**

1. **cmdline 删掉 `nokaslr`（零成本，1 分钟即可验证本结论）**
   `CONFIG_RANDOMIZE_BASE is not set` ⇒ KASLR 根本没编进来，`nokaslr` 是纯多余参数。删掉后 `argv_init[1] == NULL` ⇒ `argc == 1` ⇒ `/init` 正常往下走。**这也是对 V1 结论最便宜的真机 A/B**：只改 cmdline、不动任何二进制，若启动立刻越过 userspace，argc 假说即被证实。

2. **initramfs 侧根治（对未来任何裸参数免疫）**
   把 `bringup/pmsg-init.c:101`
   ```c
   if (argc != 1 || getpid() != 1) return 2;
   ```
   改成
   ```c
   if (getpid() != 1) return 2;   /* 内核会把未识别的裸参数塞进 argv[1..]，不代表调用方式错误 */
   ```
   重新编译并重打包 initramfs（`/init` 为 glibc 静态 597,968 字节；boot.img 里 gzip 位于 `0x15DE800`，解出 4,332,032 字节 cpio）。这样以后再往 cmdline 里加任何裸参数，都不会把 PID 1 打死。

3. **（可选，内核侧）让 `nokaslr` 始终有消费者**
   把 `early_param("nokaslr", parse_nokaslr)` 从 `arch/arm64/kernel/kaslr.c:41` 挪到一个无条件编译的文件（或 `obj-y += kaslr-noop.o`）。否则"裸参数泄漏成 argv"这一类 bug 会在下一个参数上重现——注意它影响的是**所有** initramfs，不只这一份。

**风险提示**：本结论只解释"status 2"，不保证删掉 `nokaslr` 后系统就完全正常；`/init` 继续往下走还会经过 `/etc/rc` 的 USB gadget、UFS switch_root 等尚未验证的环节（`/etc/rc` 里已有 `exit 88`/`_exit(127)` 两个已知的 PID1 退出点，也可能再触发同一条 panic，只是 exitcode 会变成 0x7F00/0x0100）。
