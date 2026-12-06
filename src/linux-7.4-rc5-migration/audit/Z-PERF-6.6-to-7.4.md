# 6.6 → 7.4 性能优化：本机可用性评估与落地记录（2026-12-05）

设备：Galaxy S6 SM-G9209 / Exynos7420（4×A57@2.1 + 4×A53@1.4，ARMv8.0）、Mali-T760、2.9GiB、UFS2.0、1440×2560、Debian 13 + 7.4.0-rc5 移植内核。

## 一、已落地并实测

### 1. CPU 调频 governor：powersave → schedutil（最大单项收益）
`CONFIG_CPU_FREQ_DEFAULT_GOV_POWERSAVE=y` 导致开机即钉在最低频：

| 簇 | powersave | schedutil（负载中） |
|---|---|---|
| policy0 (A53×4) | 1.00 GHz（上限 1.4） | **1.40 GHz** |
| policy1 (A57×4) | 1.20 GHz（上限 2.1） | **2.10 GHz** |

实测 8 线程 busy loop 时 `scaling_cur_freq=2100000`，空闲回落。⇒ **A57 +75%、A53 +40%**。
固化：`g9209-cpufreq-schedutil.service`（basic.target）。

### 2. mTHP 策略：全局 always(2MiB) → madvise + 64/128K always + 2M never
改前：`enabled=[always]`、全部尺寸 `inherit/never`
改后：`enabled=[madvise]`、`hugepages-64kB=always`、`hugepages-128kB=always`、`hugepages-2048kB=never`

实测：分配 512MiB 匿名内存（MAP_PRIVATE|ANON）→ `AnonHugePages=266240 kB`，说明 mTHP 在 64/128K 档真实生效，且不再走 2MiB 全量大页。释放后 `MemAvailable` 从 1.34GB 回到 1.87GB。
固化：`g9209-mm-tune.service`（basic.target）。

### 3. exynosdrm fbdev 关闭
`/etc/modprobe.d/g9209-display.conf` → `options exynosdrm fbdev=0`（下次启动生效，省 ~14.7MB 整屏 buffer）。

## 二、受限项（需重编内核，已派给 stage2 子代理）

- `panfrost.transparent_hugepage` 的 sysfs 是 **只读**（`-r--------`）→ 必须改驱动默认值
- `CONFIG_PSI` / `CONFIG_LRU_GEN(+ENABLED)` / `CONFIG_SCHED_CLUSTER` / `CONFIG_ARM64_HW_AFDBM` / `CONFIG_ZRAM_MULTI_COMP` / `CONFIG_ZRAM_TRACK_ENTRY_ACTIME` 等

## 三、7.4 已自动吃到（无需动作）

contpte（`ARM64_CONTPTE=y`）、PTE 屏障批处理（`asm/pgtable.h:42-72`，批量映射把 N 次 dsb+isb 合成 1 次）、LLC 感知负载均衡（`kernel/sched/topology.c:871`）、per-VMA lock 常开、KVfree RCU 批处理、zram 库直连后端、zsmalloc 重构、panfrost 多 run-queue。

## 四、硬件不支持（别再试）

LSE/SVE/MTE/PAC、`ARM64_LPA2`、`ARM64_TLB_RANGE`、`ARM64_HAFT`、UFS WriteBooster/内联加密/clock scaling、`drm_gpuvm`/`drm_exec`/per-file GEM accounting（panfrost 零引用）、`NUMA_BALANCING`。

## 五、内存泄漏线索（待验证）

`Shmem` 单调涨到 1.8GB 而 `bufinfo` 只有 3 个 dma-buf、进程 RSS 不涨 ⇒ 只能是 panfrost 的 shmem BO：

- **S1（最可能）tiler heap 页只进不出**：`panfrost_mmu.c:657` `mapping_set_unevictable()` + `:700` `heap_rss_size += SZ_2M`（只加不减）；`drm_gem_shmem_is_purgeable()` 要求 `shmem->sgt` 非空（`drm_gem_shmem_helper.h:130-135`），heap 走 `bo->sgts` → 永远不可 purge；shrinker 只扫 `madv_list`（`panfrost_gem_shrinker.c:74-82`）。
- **S2** mapping/job 引用没还 → `gpu_usecount≠0` 永不回收；`panfrost_gem.c:98` 的 WARN 抓不到。

验证工具已确认可用：`cat /sys/kernel/debug/dri/128/gems`（panfrost minor=128），输出含 `Total size / Total resident / Total reclaimable`。判据：`Total resident` 增量 ≈ `Shmem` 增量即为 panfrost BO 泄漏；某个 BO 的 `resident-size` 持续变大 → S1。
