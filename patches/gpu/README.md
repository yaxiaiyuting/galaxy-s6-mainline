# GPU DVFS patch 集（Exynos 7420 / Mali-T760 MP8，SM-G9209）

配文档：`文档/05-专项/GPU-DVFS实现方案-20261023.md`

## 应用顺序

```sh
cd <linux-6.6 tree>
git apply patches/gpu/0001-panfrost-exynos-g3d-safe-ramp.patch
git apply patches/gpu/0002-clk-exynos7-real-pll1452x-and-hpm-div.patch
git apply patches/gpu/0003-dts-zeroflte-g3d-opp-devfreq.patch
```

| patch | 改什么 | 基线 |
|---|---|---|
| 0001 | panfrost devfreq：`target()` 走 "mux→fin_pll → 改 PLL → 等 50µs → mux→PLL"，加 `/sys/kernel/debug/panfrost-g3d/{state,rate,strategy}` | 原生 linux-6.6 `panfrost_devfreq.{c,h}` |
| 0002 | CMU_G3D：`fout_g3d_pll` 从 `FRATE(700MHz)` 改成真 `pll_1452x` + vendor `table_g3d[]` 全档；补 `sclk_hpm_g3d`(DIV_G3D[9:8]) 注册 | 原生 linux-6.6 `clk-exynos7.c` |
| 0003 | 板级 DTS：`&gpu` 加 OPP 表 / `mali-supply`(fixed 900mV) / `g3d-mux`,`g3d-pll`,`g3d-safe` 三个时钟 / 可选 `samsung,g3d-fixed-rate-hz` | 本项目 `patches/arch-arm64-boot-dts-exynos.patch` 之后的 `exynos7420-zeroflte.dts` |

## 一句话原理

CMU_G3D 的 GPU 时钟路径没有分频器（`g3d_pll`/`fin_pll` → mux → `aclk_g3d` gate → GPU），
变频 = 改 PLL；而在线改 PLL 会让 GPU 吃 PLL 重锁窗口里最长 37.5µs 的坏时钟（实测 266→700 一渲染就 SError）。
vendor 的解法是把 mux 先切到 24MHz 的 fin_pll、改完 PLL 再切回（`gpu_exynos7420.c:gpu_set_clock()`），本 patch 照做。

## 回滚

```sh
git apply -R patches/gpu/0001-panfrost-exynos-g3d-safe-ramp.patch
git apply -R patches/gpu/0002-clk-exynos7-real-pll1452x-and-hpm-div.patch
git apply -R patches/gpu/0003-dts-zeroflte-g3d-opp-devfreq.patch
```

注意：单独退 0002 会退回 `FRATE(700000000)`，那时 CCF 又开始谎报频率（硬件仍是 266MHz），不建议单独退。

## 注意：同目录的重复 patch

如果本目录里还出现 `clk-exynos7-gpu-pll.patch` / `gpu-opp-table.patch`，
那是同一次改动导出的**整文件 diff**（里面混着无关的 top0/topc/peric1 CMU 改动、
触摸/触摸键/UFS 的 DTS 改动），与本目录 `0002` / `0003` 重复。
**二选一，不要同时 apply。** 本 README 上面的 0001~0003 是裁剪过的 g3d-only 版本。

## Linux 7.4-rc5 空闲时钟实验

在 `patches/0001-linux-7.4-rc5-g9209-port.patch` 已应用的源码树上追加 `patches/gpu/linux-7.4-rc5-g9209-runtime-clock-test.patch`，使用 `configs/g9209-7.4-rc5.config` 构建 `Image` 和 `exynos/exynos7420-zeroflte-gpu-clock-test.dtb`。实验 DTB 通过 `samsung,exynos7420-mali` 选择 Panfrost 的 `GPU_PM_RT`。该路径在 GPU 空闲并停用中断后关闭 core 和 bus 时钟，在 GPU soft reset 前重新开启时钟。G3D 电源域使用现有的 always-on 配置，变频使用 24 MHz 旁路序列。

实验镜像 `boot-g9209-7.4-rc5-gpu-clock-test.img` 位于 `src/linux-7.4-rc5-g9209-gpu-test-build/`。BOOT 字节布局和 Samsung SHA-1 校验通过，QEMU 启动到了用户态 `/init`。`Image` 为 22,722,568 字节，DTB 为 40,353 字节，均在 p412 uniLoader 上限以内。

p412 运行 `6.6.0-dirty` 时实测 GPU 处于 `runtime_status=suspended`，`aclk_g3d` 和 `pclk_sysreg_g3d` 的 `clk_enable_count` 均为 1，G3D 域为 `on`。实验镜像的真机验收包括空闲时两个计数都降到 0、渲染唤醒后恢复，以及反复渲染和回到空闲时无 SError 或 GPU timeout。`gpu-freq-max.service` 将活跃频率下限设为 700 MHz，两组测试可使用同一限频配置。

首轮真机试刷前，p412 连续三次通过 Mali-T760 的离屏渲染，每轮均产生 Panfrost 作业中断。实验镜像写入 BOOT 后，整分区回读的 SHA-256 与镜像一致。重启后 Wi-Fi 和 SSH 在自动回退窗口结束后仍未恢复。回退计时器要等 7.4 进入 Debian 用户态后才会触发，当前启动阶段和 GPU 状态均待 USB 控制台确认。回滚文件 `boot-before.img` 与仓库的 `boot-p412-working.img` 逐字节一致。

完整的 G3D 断电和恢复需要另行补齐。p412 上 `sclk_bus0_pll_a` 的硬件状态可以通过 CCF 读取，它使用 `0x10570a04` 的 bit 4。厂商 G3D 序列使用同一寄存器的 bit 9，该位的门控需在真机验证。厂商序列还包含 PMU 电源准备、`OPTION` 与 `base + 0x10` 的时序设置 `0xffff00c0`、CMU 保存与恢复，以及 DVS 和 TMU 处理。启用 `CONFIG_EXYNOS_MBOX` 的厂商内核在 G3D 下电前还会通知 APM，移植时需核对该依赖。7.4 的 Exynos5433 G3D CMU 提供可参考的 runtime PM 实现。7420 的 CMU 改用此接口后还需释放 Panfrost 留在时钟上的长期 `prepare` 引用，才能让 CMU 随域进入断电。
