# G9209 Linux 7.4-rc5 移植「开不了机」根因与修正版

写于：2026-12-04（本轮：源码审计 + 真机取证 + 修正版构建）
结论状态：**主根因已证死（源码 + 真机证据双向闭合）**；另有一个"可能存在的挂死点"待一次真机启动判定。

---

## 0. 一句话结论

**内核一直是好的。** 7.4 移植版能完整启动到用户态；把它顶死的是**内核命令行里一个 8 个字符的裸参数 `nokaslr`** ——
7.4 删掉了它的消费者，于是它变成"未知裸参数"被塞进 init 的 `argv[1]`，使 `argc=2`；
initramfs 的 `/init` 第 101 行 `if (argc != 1 || getpid() != 1) return 2;` 立刻返回 2；
内核 `kernel/exit.c:934` 判定 "Attempted to kill init!" → panic；
而命令行里 `panic=10` 让它重启 → **无限 panic 重启循环**，所以 WiFi/SSH 永远起不来。

---

## 1. 证据链（每条都可复现）

### 1.1 真机取证通道（本轮打通，这是前提）

uniLoader 每次开机都会把**上一次内核**留在固定物理地址的诊断记录打到 USB CDC 控制台
（`loader/0001-uniloader-g9209-full.patch` → `boot_kernel()` → `dsh_previous_boot()` / `dsh_previous_record()`）。

抓取方法（宿主侧）：

```bash
# 反复打开出现的 /dev/ttyACM*，把 uniLoader 输出全部落盘
for i in $(seq 1 200); do
  for d in /dev/ttyACM0 /dev/ttyACM1; do
    [ -e "$d" ] || continue
    stty -F "$d" 115200 raw -echo -hupcl
    timeout 1 cat "$d" >> /tmp/serial.log
  done; sleep 0.2
done
```
> 注意：`/tmp` 是 tmpfs，看门狗复位后会被清空；工具与镜像请放 `/root/`。

### 1.2 原始记录（决定性）

串口抓到：

```
[NOTICE] [diagrec] previous build=18ee23f03ad37629 run=0 seq=2232 matching=0
[NOTICE] [diagrec] stage=0000000000009999 initcall=ffffffc0812ce73c caller=ffffffc080015074 fmt=ffffffc0810f2e37
[NOTICE] [diagrec] text: Attempted to kill init! exitcode=0x00000200
```

逐字段解码：

| 字段 | 值 | 含义 |
|---|---|---|
| `build_id` | `0x18ee23f03ad37629` = 1796412816053466665 ns = **2026-12-04 19:33:36 UTC** | 就是本轮构建出来的 instrumented 7.4 |
| `stage` | `0x9999` | `dsh_diag_panic()` 专用值 ⇒ 这是 **panic** 写的 |
| `exitcode` | `0x00000200` | 退出状态 **2**（`(2&0xff)<<8`） |
| `text` | `Attempted to kill init!` | `kernel/exit.c:934` 的 global-init 退出 panic |
| `fmt` | `0xffffffc0810f2e37` | 该 panic 的格式串（在 vmlinux 里实测位于 `0xffffffc0810f2e34`） |
| `seq` | 2232 | `dsh_mark()` 调用次数 —— 完整启动量级 |

**⇒ 内核跑到了用户态**，是 PID 1 以 status 2 退出才 panic 的。

### 1.3 谁返回 2

`/init` 源码：`bringup/pmsg-init.c`（initramfs 里那个 597,968 字节 glibc 静态程序）

```c
 97:  if (hash("hello") != 0x4f9f2cabU) return 1;      // 仅 --self-test
 99:  return 0;                                        // 仅 --self-test
101:  if (argc != 1 || getpid() != 1) return 2;        // ★ 唯一的 status 2
137:  _exit(127);                                       // exec /bin/sh 失败
239:  _exit(127);                                       // switch_root 失败
```
全函数没有别的出口，也没有把子进程退出码往上传 ⇒ **status 2 只能来自第 101 行**。
`getpid()==1` 由内核 `run_init_process()` 保证（`init/main.c`，直接 exec），排除 ⇒ **`argc != 1`**。

### 1.4 为什么 argc 变成 2 —— 6.6→7.4 的上游语义漂移

内核只把**命令行里未知的"裸参数"（不带 `=`）**塞进 `argv_init[1]`（`init/main.c` 的 `unknown_bootoption()`）。
本机命令行（uniLoader 硬编码写入 `/chosen/bootargs`）里的裸参数只有四个：
`clk_ignore_unused`、`pd_ignore_unused`、`keep_bootcon`、`nokaslr`。

| 参数 | 6.6 里的消费者 | 7.4 里的消费者 |
|---|---|---|
| `clk_ignore_unused` | `drivers/clk/clk.c` `__setup` | `clk.c:1588` ✅ |
| `pd_ignore_unused` | `drivers/pmdomain/core.c` `__setup` | `core.c:1476` ✅ |
| `keep_bootcon` | `kernel/printk/printk.c` `early_param` | `printk.c:3887` ✅ |
| **`nokaslr`** | **`arch/arm64/kernel/idreg-override.c:190-195`：`static int __init parse_nokaslr(char*)` + `early_param("nokaslr", parse_nokaslr);`** | **消费者被删**，只剩 `arch/arm64/kernel/pi/idreg-override.c:262` 的 alias 表 `{ "nokaslr","arm64_sw.nokaslr=1" }`，而 `__parse_cmdline()` 只把 token 拷到栈上比对、**从不回写或删除** |

补充：`arch/arm64/kernel/Makefile:62` `obj-$(CONFIG_RANDOMIZE_BASE) += kaslr.o`，本构建 **`CONFIG_RANDOMIZE_BASE is not set`**
⇒ `kaslr.c:41` 的 `early_param("nokaslr", …)` 也**不在二进制里**。两条消费者都没了。

**⇒ `nokaslr` 无人消费 → `argv_init[1]="nokaslr"` → `argc=2` → `/init` 返回 2 → panic → `panic=10` 重启循环。**

### 1.5 为什么"看起来像静默挂死"

- `loglevel=4` 只显示 level<4 的消息；`fbcon` 接管前 tty0 是 dummy console，**画面要等 simpledrm 在 ≈0.38–0.41s 接管后一次性回放**。
- 因此屏幕照片"止于 `[0.389947] IOMMU: platform_driver_register ret=0`"**不是挂死证据**，只是 VT 回放快照（p412 日志里 IOMMU 0.354969 → `Console: switching` 0.378949 之间 24ms 内全是 level 6 消息，loglevel=4 不上屏）。
- 屏幕关着 / 背光由 DECON 模块稍后才接管 ⇒ panic 文本没人看见；`panic=10` 让它重启，于是表现为"重启后 SSH 不上线"。

---

## 2. 本轮同时证伪/排空的旧假设（避免后人重走）

| 旧假设 | 结论 | 依据 |
|---|---|---|
| panfrost probe 没使能 GPU 时钟 | **错** | `panfrost_device.c:121` 有 `panfrost_clks_enable(pfdev,true)`；`ramp_init` 在 probe 里不执行（DTB 无 `samsung,g3d-fixed-rate-hz`）；`dev_pm_opp_set_opp` 请求 266 MHz 被 CCF 早退 |
| `clear_page_tables` / `dsh_vectors` 静默吞异常 | 错 | 正常启动 `dsh_regs[15]` 是 `0xdead` → 会换回 `vectors`；且屏幕上没有 `Internal error:`（`__die()` 是 pr_emerg，loglevel=4 也会上屏） |
| pstore/ramoops 能跨复位取证 | **错** | 做过真实 panic 测试，重启后 `/sys/fs/pstore` 一条记录都没有（S-Boot 每次重写 `0x46d80000`） |
| kexec 可以当实验通道 | **错** | 用**已知能跑的 6.6 自身 Image** 校准：复位时刻 = 复位后 127.6s = 看门狗 32s + S-Boot ≈95s，说明新内核根本没走到 panic（PSCI 0.1 上交接不可靠） |
| 窗口内 pwm 那条 dev_err 能当上界 | 弱 | 7.4 把 `pwm` 的报错改成 `dev_err_probe`（`-EPROBE_DEFER` 走 `dev_dbg`），loglevel=4 不上屏 |
| 窗口内驱动的"新写的坏代码" | 基本排除 | `cypress-mbr-touchkey` / `s2mpb02-regulator` / `dsh-s2mps15-cpu` 与 6.6 **md5 逐字节相同**；`max77843-*` 只删了一个空 `.remove`；`s2mps11.c` 根本没编译 |

---

## 3. 曾被怀疑的"第二个 bug"：**已用真机证明不存在**

早期怀疑"原始镜像在 0.39–0.54 s 还挂了一次"，并为此准备了 `g9209,skip` 黑名单机制。
**2026-12-04 真机实测结论：不存在第二个 bug。**

| 刷入 | 结果 |
|---|---|
| `boot-g9209-7.4-rc5-fixed.img`（10 项 skip） | `7.4.0-rc5-dirty` 起来，SSH 通，panic 0 |
| `boot-g9209-7.4-rc5-fixed-noskip.img`（**全驱动**，skip 为空） | **同样起来**，`7.4.0-rc5-dirty`，SSH 通，panic 0 |

全驱动版的实测状态（真机，`uname -a` = `7.4.0-rc5-dirty #6 SMP PREEMPT`）：

```
[0.388422] [drm] Initialized simpledrm 1.0.0 for e2a00000.framebuffer on minor 0
[0.458829] Console: switching to colour frame buffer device 180x160
[0.493990] panfrost 14ac0000.gpu: clock rate = 266000000
[0.494810] panfrost 14ac0000.gpu: mali-t760 id 0x750 major 0x0 minor 0x1 status 0x1
[1.785743] EXT4-fs (sda20): mounted filesystem ... r/w
[1.937001] G9209 PID1 HANDOVER root=/mnt init=/sbin/init
[2.713237] EXT4-fs (sda20): re-mounted
```

| 项 | 值 |
|---|---|
| panic / oops / Internal error / SError | **0** |
| 显示 | simpledrm + exynos-drm，`/dev/fb0`、`/dev/dri/card0,card1,renderD128,129` |
| GPU | panfrost 1.7.0，`mali-t760 id 0x750`，devfreq 档位 266/420/544/700 MHz，governor `simple_ondemand` |
| 触摸 / 触摸按键 | `stmfts` → `/dev/input/event1`；`mbr-touchkey`（fw 0x0d）→ `event0` |
| 充电 / 电量 | MAX77843 `99% / Charging` |
| UFS | `G_2 L_2`（HS-G2） |
| WiFi | `wlp1s0` 连上 `CMCC-YKPt-5G`，192.168.5.34 |
| ssh / nginx | active / active，失败单元 0 |

**⇒ 之前"0.39 s 冻屏"完全是幻象：** simpledrm 在 0.388 s 初始化、0.4588 s 完成 fbcon 接管，
照片正好是 VT 回放那一刻的快照；随后内核一路跑到用户态、被 `/init` 的 `argc` 守卫打死、
`panic=10` 循环重启，于是屏幕上永远停在同一条 `IOMMU: platform_driver_register ret=0`。

因此**推荐交付的就是全驱动版**（`boot-g9209-7.4-rc5-fixed-noskip.img`），`g9209,skip` 机制保留但置空，
以后调试任何"疑似挂死"仍可用它做 DTB 级二分。

---

## 4. 修正版产物

同一份内核 Image，两个 DTB 变体（差异仅在 `/chosen/g9209,skip`）：

| 镜像 | 内容 | sha256 | 用途 |
|---|---|---|---|
| `boot-images/boot-g9209-7.4-rc5-fixed.img` | 内核已打 `argv_init[1]=NULL` 补丁；`g9209,skip` = 上述 10 项 | `55a234416a6d8be7f80cefa1a3b5a79b9979f1c73abda44c62dace3ecbc4951f` | **保证能跑到用户态**（保守可用版） |
| `boot-images/boot-g9209-7.4-rc5-fixed-noskip.img` | 同上内核；`g9209,skip` 为空 | `84ad4a3b5e0ea61ca4e65ff69dc5f8fb438a46f7f431083f162dbabcef111665` | **判定第二个 bug 是否存在**（全驱动启用） |

### 4.1 最终修法：一行内核补丁（已用 QEMU 端到端验证）

`init/main.c` 的 `run_init_process()`：

```c
 	argv_init[0] = init_filename;
+	/* G9209: 把 unknown_bootoption() 塞进来的多余参数清掉，保证 argc==1。
+	 * 与 rdinit_setup() 的做法一致；不依赖 Kconfig，也不依赖 loader 的命令行。 */
+	argv_init[1] = NULL;
 	pr_info("Run %s as init process\n", init_filename);
```

为什么选这条而不用 `CONFIG_CMDLINE_*`：
- 7.4 把 arm64 的命令行选择搬到了 `arch/arm64/kernel/pi/idreg-override.c:404-407`，而 `CMDLINE_BOOL/EXTEND/FORCE` 在 7.4 的 Kconfig 里**已不存在**（`.config` 里那些是 6.6 遗留的孤儿符号），行为不可预期；
- 真机 loader 的命令行与我们手上的 loader 补丁**不是同一版**（真机有 `panic_print`/`keep_bootcon`，补丁里的 bootargs 串没有），任何"静态断定 argc"的方案都不可靠；
- 这一行与 `rdinit_setup()` 语义完全一致（它也是把 `argv_init[1..]` 清空），且零 Kconfig 依赖。

### 4.2 QEMU 复现与验证（不需要真机，本机已完成）

用真实 initramfs（`0x15DE800` 处 gzip 解出的 4,332,032 字节 cpio）在 `qemu-system-aarch64 -M virt` 上跑：

```bash
# 复现（原始 Image，命令行带野参数 nokaslr）
qemu-system-aarch64 -M virt -cpu max -smp 2 -m 2048 -nographic -no-reboot \
  -kernel artifacts/base/Image -initrd initramfs.cpio \
  -append "console=ttyAMA0 earlycon=pl011,mmio32,0x9000000 loglevel=8 nokaslr panic=-1"
```
输出（与真机 `[diagrec]` 一字不差）：
```
[0.000000] Unknown kernel command line parameters "nokaslr", will be passed to user space.
[1.496099] Run /init as init process
[1.547855] Kernel panic - not syncing: Attempted to kill init! exitcode=0x00000200
```

```bash
# 验证（打了 argv_init[1]=NULL 补丁的 Image，同样的野参数）
```
输出：
```
[1.193995] Run /init as init process
G9209 REPORT BEGIN version=1 ... kernel=7.4.0-rc5-dirty machine=aarch64
panic 次数: 0
```

⇒ **根因被复现、修法被验证，全程没有碰真机。**

内核侧改动（都在 `src/g9209-inst`）：

1. `CONFIG_CMDLINE_FORCE=y` + 内置命令行（**不含 `nokaslr`**，全为已知参数，含 `loglevel=8 initcall_debug`）：
   ```
   console=tty0 console=ttyGS0 loglevel=8 initcall_debug panic=10 panic_print=0x1f \
   clocksource=arch_sys_counter clk_ignore_unused pd_ignore_unused \
   deferred_probe_timeout=0 rodata=off keep_bootcon mitigations=off kpti=off
   ```
   —— 注意 `CONFIG_RANDOMIZE_BASE is not set`，`nokaslr` 本来就是空操作，删掉零代价。
2. `init/main.c`：新增 `dsh_apply_board_cfg()`，从 `/chosen/g9209,loglevel` 与 `/chosen/g9209,skip` 读板级调试配置；
   黑名单**用 `kmalloc` 自己解析**（不能复用 `initcall_blacklist()`：它在 `do_initcalls()` 时刻走 `memblock_alloc_or_panic()`，
   而 memblock 早已 `free_all` —— 本轮真机就是被这个踩死过一次）。
3. DTB：`arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dts` 的 `/chosen` 增加 `g9209,loglevel` / `g9209,skip`。

尺寸与校验（已核对）：

```
Image 22,722,568 字节  ≤ 22,786,056（uniLoader 实际拷贝量）
DTB      40,651 字节  ≤ 40,960
DTB 结束 0x15de6cb，距 uniLoader gzip(0x15de800) 余 309 字节
Samsung sha1 由 tools/g9209-mkboot.py 重算并自校验通过
```

### 后续怎么"只改 DTB 就做二分"

`g9209,skip` 是**普通 DT 属性**，uniLoader 只覆盖 `/chosen/bootargs`，不会碰它 ⇒ 换实验只需改这一行 → `make … exynos/exynos7420-zeroflte.dtb` → 重新打包（秒级），**不用重编内核**。

---

## 5. 还需要的一次真机启动（唯一剩下的验收）

1. 刷 `boot-g9209-7.4-rc5-fixed-noskip.img`。
2. 观察：能否 SSH 上来（`uname -r` 应为 `7.4.0-rc5-dirty`）。
   - **能** ⇒ 第二个 bug 不存在，问题**只有 `nokaslr` 一个**，可以直接把 `g9209,skip` 清空长期使用。
   - **不能** ⇒ 挂死真实存在；把 `g9209,skip` 二分（先只留 `dwc3_driver_init,dwc3_exynos_driver_init`，再只留 `simpledrm_platform_driver_init` …）。
     每次挂死重启后，用 §1.1 的串口抓取读 `[diagrec]`，`initcall=` 字段就是死点函数地址，用 `System.map` 反查即可。
3. 若挂死需要"无人值守自愈"：看门狗可用（实测 `WTCNT` 速率 **2033.7 Hz**，`WTCON=0xff39`，上限 **32 s**；
   PMU `AUTO_DISABLE=0xfe7fffff`/`RESET_MASK=0xfeffffff` 的 ATLAS/APOLLO 位本来就是放开的），
   已实测"武装 → 挂死 → 硬复位 → 自动回到 BOOT 的内核"这条链可用（复位后 S-Boot 路径约 95 s）。
