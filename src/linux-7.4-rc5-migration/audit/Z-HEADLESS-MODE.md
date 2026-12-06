# 无头服务器模式（2026-12-05）

把机器临时当无头服务器跑时的开关与状态记录。

## 一键切换（已装在 `/usr/local/sbin/`）

| 命令 | 作用 |
|---|---|
| `g9209-headless-on` | 背光归零、`fb0/blank=1`、光标闪烁关；**解绑 stmfts**；**切断触摸两路供电**（S2MPS15 `0x66[0x42]`=0x3c tsp_io 1.85V、S2MPB02 `0x59[0x2e]`=0x3c tsp_avdd 3.3V）；启用 `arris-screen-off.service`（开机熄屏）；禁用 `g9209-touch-power.service` / `g9209-touch-repower.service` |
| `g9209-headless-off` | 恢复反向操作：供电回 `0xee`/`0xec`、重新 bind stmfts、`blank=0`、背光 200、解锁会话；禁用 `arris-screen-off`，重新启用两个触摸服务 |

## 为什么触摸要"断供电"而不是只解绑

本板 DTS 里 `tsp_io`/`tsp_avdd` 是 `regulator-fixed + always-on` 的占位轨，
驱动 `power_off()` 在电气上无效；真正的电源是 S2MPS15 LDO15 / S2MPB02 LDO17，
只能用户态 `i2cset` 直接写。只解绑驱动不会省电，芯片照样在扫描、照样发中断。

## 实测

切到无头模式后：`backlight=0`、`fb0/blank=1`、`stmfts` 未绑定、
`current_now = 81 mA`（GNOME 仍在前台运行时的电流）。
要进一步省电还可以 `systemctl stop gdm3`（能释放约 400MB 内存与 shell 的 CPU 开销），
需要图形时 `systemctl start gdm3` 即可。

## 提醒

- `arris-screen-off.service` 已恢复为 **enabled**（这就是原设计里的"当服务器用，熄屏省电"）。
- 恢复图形界面：先 `g9209-headless-off`，必要时再 `systemctl start gdm3`。
- `panel-power off`（切 VCC_DISPLAY/LCD）能再省一点，但面板 DDI 会掉电复位、
  S-Boot 的初始化序列没人重放，**画面要重启才能回来**，所以本次没有用。

---

# 追加：内存"爆红"的真正原因是 mutter 的 shmem 泄漏（2026-12-05）

截图里 `Memory: 2.74 GiB / 2.88 GiB (95%)` 看着像是 GNOME 太重，**其实不是**：

| 观测 | 数值 |
|---|---|
| GNOME 全家桶 RSS 合计 | 仅 **125 MB**（`top` 里完全看不出来） |
| `/proc/meminfo` 的 `Shmem` | **1887 MB** ← 元凶 |
| `free` 的 `shared` | 1886 MB |
| `MemAvailable` | **204 MB** |
| 各进程 `Shmem` 字段 | 都很小，没有单个进程占大头 |
| `/dev/shm`、`/tmp`、`/run` | 合计只有 ~14 MB |
| dma-buf（`/sys/kernel/debug/dma_buf/bufinfo`） | 3 个，最大 33 MB，挂在 `13930000.decon` |

## 泄漏速率

重启 gdm3 后连续采样：

```
t= 12s  Shmem=  36 MB   MemAvailable=2056 MB
t= 24s  Shmem=  59 MB   MemAvailable=1466 MB
t= 36s  Shmem=  80 MB   MemAvailable=1114 MB
t=108s  Shmem=  71 MB   MemAvailable=1324 MB   ← 静止桌面时稳定在 ~71MB
```

而运行 1 小时后涨到 **1887 MB** ⇒ 只有"有画面活动"（窗口、动画、截图流程）时才涨，
**约 30 MB/分钟**。属于 exynos-DRM / panfrost 这条移植路径上的缓冲区泄漏
（每次提交/翻页分配的 shmem 没有释放），不是 GNOME 本身臃肿。

## 处置

无头服务器用途下直接停掉合成器即可，问题彻底消失：

```
systemctl stop gdm3; systemctl disable gdm3
```

| | 停之前 | 停之后 |
|---|---|---|
| MemAvailable | **204 MB** | **2357–2438 MB** |
| `shared` | 1886 MB | **0** |
| swap 已用 | 1242 MB | **234 MB** |
| QQ（随会话退出） | 238 MB | 0 |

⇒ `g9209-headless-on` / `g9209-headless-off` 已同步加入 `stop/disable gdm3` 与 `enable/start gdm3`。

## 待修（记在账上）

- 该 shmem 泄漏需要在 `drivers/gpu/drm/exynos/` 与 panfrost 的 buf 释放路径上定位；
  修复前，长时间使用图形界面会在一小时内把 2.9GB 内存吃光（然后靠 zram 顶着）。

---

# 追加二：zram 二级压缩（recompression）落地与实测（2026-12-06）

## 为什么之前设不进去

7.4（上游 6.15+）的 API 变了：
- `comp_algorithm` 的 store 只写 **PRIMARY**(prio 0)（`zram_drv.c:1834-1841`）
- 二级压缩器要用 **新属性 `recomp_algorithm`**（`zram_drv.c:1864-1903`），语法 `algo=lz4hc priority=1`
- **必须在 `disksize`（init）之前注册**——`init_done` 之后 `__comp_algorithm_store` 直接 -EBUSY（实测 rc=1）
- `recompress` 在 `comps[prio]` 为空时返回 -EINVAL（`zram_drv.c:1816-1817`）

## 落地做法

改 `/usr/local/bin/zram-setup.sh`，在 `comp_algorithm` 与 `disksize` 之间插入：
```sh
echo "algo=lz4hc priority=1" > /sys/block/zram0/recomp_algorithm
```
结果：`recomp_algorithm = #1: lzo-rle lzo lz4 [lz4hc] zstd`

新增 `g9209-zram-recompress.service` + `.timer`（OnBootSec=10min，之后每小时）：
```sh
echo 86400 > /sys/block/zram0/idle    # 24h 未访问视为冷页
echo "type=huge_idle priority=1 max_pages=8192" > /sys/block/zram0/recompress
```
（`Nice=19` + `IOSchedulingClass=idle`，每次最多 8192 页，避免长尾）

## 实测（2.3GB 压力下，1.34GiB 已换出）

| | 重压缩前 | 重压缩后 | 提升 |
|---|---|---|---|
| zram 压缩后占用 | 274.4 MiB | **218.2 MiB** | **−20.5%（省 58.9 MB 物理内存）** |
| `pages_compacted` | 0 | 23,921 | — |

按 3 GiB zram 满量外推，冷页全部转 lz4hc 大约能再省 100–130 MB 物理内存。

## 顺带修掉的一个真问题：gdm3 其实一直没被真正禁掉

`gdm3.service` 是 **static 单元**（`UnitFileState=static`），且被
`g9209-powerkey.service`、`g9209-cpu-idle-v2.service` 通过 `WantedBy` 拉起，
`systemctl disable gdm3` 只删了 `display-manager.service` 这条别名链 —— 所以每次重启图形会话又回来了，`Shmem` 泄漏随之复活。

正确做法：
```sh
systemctl mask gdm3.service display-manager.service
```
mask 后：`MemAvailable 2542 MB`、`Shmem 1.1 MB`、无 gnome-shell / 无 qq。
`g9209-headless-on` / `g9209-headless-off` 已相应加入 mask / unmask。
