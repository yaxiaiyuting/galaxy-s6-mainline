# G9209 Linux 7.4-rc5 移植与真机试刷交接

2026-12-04。设备是 Samsung Galaxy S6 SM-G9209，SoC 是 Exynos7420，GPU 是 Mali-T760 MP8。当前真机已恢复 Linux `6.6.0-dirty #22`（p412），Wi-Fi、SSH、nginx 和离屏 GPU 渲染已验证。7.4-rc5 的移植已能构建和打包。第一轮真机刷入的是 GPU 空闲时钟实验版，重启后 SSH 未上线，故障原因待查。普通 7.4 移植版仍待首次真机启动。

## 补丁和产物

| 文件 | 用途及验证 |
| --- | --- |
| `patches/0001-linux-7.4-rc5-g9209-port.patch` | 应用到净版 7.4-rc5 的主移植补丁，共 66 个文件。包含 p412 的 arm64 入口与 uniLoader 探针 ABI、DTS，以及 Exynos 时钟、电源域、UFS、PCIe/Wi-Fi、显示、触摸、充电和声音等板级代码。 |
| `configs/g9209-7.4-rc5.config` | 两份 7.4 镜像共用的 ARM64 配置。使用 4 KiB 页、39 位 VA、8 核上限、`-Os` 和 RELR。交叉编译器 GCC 16.2.0，GNU Binutils 2.47。 |
| `patches/gpu/linux-7.4-rc5-g9209-runtime-clock-test.patch` | 在主补丁上追加的 5 文件实验。独立 DTB 用 `samsung,exynos7420-mali` 选择 Panfrost `GPU_PM_RT`，空闲关 core/bus 时钟并在软复位前重新开启。实验在 G3D 电源域持续上电的条件下验证时钟管理，保留 24 MHz 旁路变频。调试接口中先关核心时钟再改频的策略对这个模式禁用。 |
| `boot-images/boot-g9209-7.4-rc5.img` | 普通移植候选。`Image` 22,722,568 字节，DTB 40,373 字节。BOOT 校验通过，QEMU 启动到 `/init`，p412 布局探针 1、4、6、9、12、26 返回预期结果。 |
| `boot-images/boot-g9209-7.4-rc5-gpu-clock-test.img` | 实际刷入过的实验镜像。`Image` 22,722,568 字节，DTB 40,353 字节。BOOT 校验和通用 QEMU `/init` 验证通过。真机未完成 GPU 验收。 |
| `artifacts/g9209-7.4-rc5-modules.tar.zst` | `7.4.0-rc5-dirty` 的 523 个模块。两份构建配置逐字节一致，实验和普通构建的 13,628 条 vmlinux 导出符号记录一致。 |
| `boot-images/boot-p412-working.img` | 回滚镜像和打包模板。与试刷前完整备份及回滚后的 BOOT 分区逐字节一致。 |

两份 7.4 BOOT 镜像各为 29,360,128 字节。保留 p412 uniLoader 的 Image 实际拷贝上限 `22,786,056`，DTB 的上限为 `40,960`。BOOT 内嵌 DTB 后紧接旧 initramfs 的 gzip 数据。用随包提供的 `tools/g9209-mkboot.py` 替换内核并重算 Samsung SHA-1。包内 `SHA256SUMS` 可核验所有文件。

本机源码与产物位于 `/home/duanjb666/g9209-mainline-port/src/`。净源码目录是 `linux-7.4-rc5`，移植目录是 `linux-7.4-rc5-g9209`，GPU 实验目录是 `linux-7.4-rc5-g9209-gpu-test`。各自的构建目录末尾带 `-build`。两份编译后的 `Image`、DTB 和 `System.map` 已随包提供，便于比对启动函数和重新打包。

## 真机试刷经过

1. 试刷前，p412 的 Mali-T760 用 GBM/EGL 离屏渲染连续通过三轮。每轮都产生 Panfrost 作业中断，读回像素为 `[255, 128, 0, 255]`。GPU 空闲时 runtime PM 已挂起，`aclk_g3d`、`pclk_sysreg_g3d`、`fout_g3d_pll` 的使能计数均为 `1`，G3D 域为 `on`。`gpu-freq-max.service` 将活跃频率的下限设置为 700 MHz。
2. 备份并校验 BOOT，安装新内核的模块，通过 SSH 写入 GPU 实验 BOOT。整分区回读的 SHA-256 为 `96e2ea9b4acf4a1fb8bb7db94553a205bec3ef47b55403ff89d5f60410a09947`，与本地镜像一致。经 p412 项目记录的 SysRq 路径重启。Wi-Fi 和 SSH 未恢复。进入 TWRP 后再次读取 BOOT，仍是这份实验镜像。设置在 Debian 用户态启动后执行的四分钟回退计时器未完成回退。
3. 在 TWRP 3.7.0 中读取了 `/proc/last_kmsg`、`/sys/fs/pstore` 和 Debian 的持久日志。`pstore` 没有记录，2 MiB 的 `last_kmsg` 包含 S-Boot 数据，未找到 7.4 的版本、panic 或有效的 Linux ramoops 控制台记录。Debian 的 system journal 只列出刷机前的 p412 启动，回退脚本也未留下完成文件。无法据此确认 7.4 是否走到了 initramfs，或是否短暂启动过 Debian。
4. 通过 TWRP 恢复 p412。回读 SHA-256 为 `15a9ba9bfa16b5a6b0cf9da85103f777f107d4009012d1293769a2505c46e3fb`。系统正常回到 `6.6.0-dirty`，SSH、NetworkManager、nginx 和 GPU 限频服务均为 `active`，并再次通过两轮真机离屏渲染。已撤销这次试刷的回退计时器。7.4 的模块目录留在设备上供后续试验使用。

## 已确认的启动线索

7.4 屏幕照片先记录 `DSHPHY: clks_init ret=0`，随后 `samsung-pwm 136c0000.pwm` 因取不到 `timers` 时钟返回 `-ENOENT`，`exynos-clkout` 因父设备无法匹配返回 `-EINVAL`。两条错误在成功启动的 p412 新鲜启动日志里也能复现。7.4 随后继续初始化给 DECON 使用的 `13a00000.sysmmu` 和 `13a10000.sysmmu`，两个设备注册及整个 Exynos IOMMU 驱动注册均返回 `0`。最后可见的一行是 `[    0.389947] IOMMU: platform_driver_register ret=0`。照片上未显示 panic 或调用栈。

按实验构建的 `System.map`，IOMMU 之后依次进入 DRM core、DRM KMS helper、GPU scheduler、Samsung DSIM、simpledrm、Panfrost，后面还有 UFS 和其他驱动。正常命令行使用 `loglevel=4`，因此最后一条**可见**日志只能作为下界。Panfrost 的时钟信息通常是 `dev_info`，故照片上看不到这行无法证明函数尚未执行。启动停止的具体函数、是否进入 Panfrost，以及 `GPU_PM_RT` 对故障有无影响均待实测。

证据目录包括手机原始照片、可见报错转写、链接后的 initcall 顺序、p412 启动日志、刷机前后 GPU 测试、BOOT 回读和 QEMU 验证。TWRP 的结果另有摘要，范围限定在这次启动的取证。

## 建议优先排查的实验

1. 用已连接的 USB/TWRP 先试普通 7.4 BOOT，将基础移植和 GPU 时钟改动拆开。运行到 Debian 后验证 SSH、UFS 根分区、显示和 Panfrost，再决定是否切换实验 DTB。两份 DTB 的反编译差异只在 GPU `compatible`，适合做控制比较。
2. 如果普通版也停在相似画面，在 `drm_core_init` 到 `panfrost_driver_init` 前后加启动标记，再继续覆盖 UFS 主控制器与 initramfs 交接。也可用独立诊断构建启用 `initcall_debug`。现用 uniLoader 重写 `/chosen/bootargs`，`setcmd` 写的是 `/chosen/g9209,command`，由 initramfs 使用。诊断用内核参数应通过真正的早期命令行生效。
3. 如果普通版能启动，单独比较 `GPU_PM_RT` 和既有 profile。GPU 时钟验收包括空闲时 core/bus 使能计数归零、重复真实渲染后复位和恢复、无 SError 或作业超时。另行验证整域断电时，参考 Exynos5433 CMU 的 runtime PM 及 7420 厂商顺序，核对 TOPC1 bit 9、`G3D_OPTION` 和 `base + 0x10` 的 `0xffff00c0` 时序、CMU 状态恢复、DVS、TMU 和 APM 通知。设计上还要释放 Panfrost 对时钟的长期 `prepare` 引用。

## 复现入口

净源码使用 `v7.4-rc5`，本地源码压缩包的 PAX commit 为 `fe6ff8d5d675c01793b9f051d16055dd4aa75244`，原始 `linux-7.4-rc5.tar.gz` 的 SHA-256 为 `f0571c1b8c3d456aba382c78b3e797ff586532074f06a4650bf4a5347c490899`。压缩包可从原工作区 `/home/duanjb666/g9209-mainline-port/src/linux-7.4-rc5.tar.gz` 复用。普通构建与打包命令见包内 `docs/构建与打包.md`。另建源码和输出目录再追加 GPU 补丁，DTB 目标改为 `exynos/exynos7420-zeroflte-gpu-clock-test.dtb`。两个构建都使用包内的 Broadcom `brcmfmac4358-pcie.bin` 和 `.txt`。

完整的旧交接也随包提供，包含 p412 启动布局、硬件说明和 TWRP 回滚流程。厂商上下电时序参考 Exynos7420 原厂派生内核的两个文件。[PMU 电源时序](https://github.com/Exynos7420/android_kernel_samsung_universal7420/blob/lineage-20.0/arch/arm64/mach-exynos/pm_domains.c#L77-L87) · [G3D 上下电回调](https://github.com/Exynos7420/android_kernel_samsung_universal7420/blob/lineage-20.0/arch/arm64/mach-exynos/pm_domains-exynos7420.c#L198-L332)
