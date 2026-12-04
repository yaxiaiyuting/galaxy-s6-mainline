# 上游提交材料 —— 最终状态（2026-12-04 复验）

**6 个补丁 / 2 个 thread（thread A 2 个，thread B 4 个），全部 checkpatch 0 errors / 0 warnings，
全部可对干净 7.4-rc5 干净应用。**

复验基准一律是从 `src/linux-7.4-rc5.tar.gz` 重新提取的原始文件（**不是** `linux-7.4-rc5-g9209/`
里那些已改过的文件）：

| 补丁 | checkpatch | 对 tarball 原始文件单独应用 | 按序应用 |
|---|---|---|---|
| 0001 clocksource/arm_arch_timer | 0 / 0 | ✅ | ✅ |
| 0002 dt-bindings/timer | 0 / 0 | ✅ | ✅ |
| 0003 iommu/exynos | 0 / 0 | ✅ | ✅ |
| 0004 dt-bindings/iommu | 0 / 0 | ✅ | ✅ |
| 0005 drm/exynos DECON | 0 / 0 | ✅ | ✅ |
| 0006 iommu/exynos module_init | 0 / 0 | ✅ | ✅ |

0001–0004 已由你独立复验；0005–0006 是本次新增，按同样的方式验证（tarball 提取 + 单独应用 +
按序应用）。0001→0006 全序应用后的结果与工作树**逐字节一致**
（`exynos-iommu.c` / `exynos7_drm_decon.c` / 两个 yaml / `MAINTAINERS` / 新头文件）。

---

# 上游提交材料 v1 —— 可直接发送的补丁系列

基线：干净的 Linux **7.4-rc5**（`src/linux-7.4-rc5`）
作者 / DCO：**Jiang Tianyou <jiangtianyou189@qq.com>**
整理日期：2026-12-04

## 0. 结论

```
6 个补丁，分 2 个 thread 发送：

  thread A（arch_timer + binding）        0001 [1/2]  0002 [2/2]
  thread B（exynos-iommu + DECON 调用方） 0003 [1/4]  0004 [2/4]  0005 [3/4]  0006 [4/4]

checkpatch.pl --no-tree --strict : 6/6 通过，0 errors / 0 warnings
patch -p1 / git apply 对 tarball 原始文件 : 6/6 单独可应用，按序应用亦通过
```

## 1. 文件清单

| 文件 | 主题 | 改动 |
|---|---|---|
| `（无 cover letter；原 0/4 cover 已移到 ../cover-letter-reference.txt，**不要发送**）` | — | — |
| `0001-SUBMIT-clocksource-arm_arch_timer-honour-fw-configured-on-arm64.patch` | `clocksource/arm_arch_timer: honour arm,cpu-registers-not-fw-configured on arm64` | `drivers/clocksource/arm_arch_timer.c` +8/−1 |
| `0002-SUBMIT-dt-bindings-timer-arm-arch-timer-allow-fw-configured-on-arm64.patch` | `dt-bindings: timer: allow arm,cpu-registers-not-fw-configured on arm64` | `Documentation/devicetree/bindings/timer/arm,arch_timer.yaml` |
| `0003-SUBMIT-iommu-exynos-defer-probe.patch` | `iommu/exynos: do not touch a System MMU before its master is ready` | `drivers/iommu/exynos-iommu.c`、新增 `include/linux/soc/samsung/exynos-iommu.h`、`MAINTAINERS` |
| `0004-SUBMIT-dt-bindings-iommu-samsung-sysmmu-add-exynos7420.patch` | `dt-bindings: iommu: document samsung,exynos7420-sysmmu` | `Documentation/devicetree/bindings/iommu/samsung,sysmmu.yaml` |
| `0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch` | `drm/exynos: identity-map the framebuffer the bootloader left running` | `drivers/gpu/drm/exynos/exynos7_drm_decon.c` +81 |
| `0006-SUBMIT-iommu-exynos-module-init-boilerplate.patch` | `iommu/exynos: use module_init()/module_exit() and add MODULE_* tags` | `drivers/iommu/exynos-iommu.c` +12/−1 |

`iommu-raw.diff` / `timer-raw.diff` 是整理前的原始 diff，仅供参考，**不要发送**。
原来那个重复的 `0001-timer-arm64-...patch` 草稿已挪到 `../raw/0001-draft-timer-...patch`，
避免被 `*.patch` 通配符一起发出去。

## 2. 每个补丁的 To / Cc

### thread A —— 0001 + 0002（arch_timer 与 binding，同一 thread）

```
To:  Mark Rutland <mark.rutland@arm.com>
     Marc Zyngier <maz@kernel.org>
     Daniel Lezcano <daniel.lezcano@linaro.org>
Cc:  linux-arm-kernel@lists.infradead.org
     linux-kernel@vger.kernel.org
     devicetree@vger.kernel.org
     Rob Herring <robh@kernel.org>
     Jiang Tianyou <jiangtianyou189@qq.com>
```

### thread B —— 0003 + 0004 + 0005 + 0006（exynos-iommu、binding、DECON 调用方、清理项）

```
To:  Marek Szyprowski <m.szyprowski@samsung.com>
Cc:  Joerg Roedel <joro@8bytes.org>
     Will Deacon <will@kernel.org>
     iommu@lists.linux.dev
     linux-samsung-soc@vger.kernel.org
     linux-arm-kernel@lists.infradead.org
     Jiang Tianyou <jiangtianyou189@qq.com>
```

0005 改的是 `drivers/gpu/drm/exynos/`，但它是 0003 那两个 export 的调用方，跟 0003 强耦合
（0003 若没有 0005，DECON 的 System MMU 就没人打开），所以放在同一 thread；Inki Dae 只关心
显示侧的改动，是否单独抄送一份给他由你决定（建议：发给 DRM 的邮件可临时加
`--cc="Inki Dae <inki.dae@samsung.com>"`、`--cc="dri-devel@lists.freedesktop.org"`）。

## 3. 发送命令（复制即用；**不会自动发送任何邮件**）

`git send-email` 会在发信前逐封显示摘要并要求确认，`--annotate` 还会为每封邮件打开编辑器。
SMTP 密码 / QQ 邮箱授权码由 `git send-email` 在执行时**通过终端提示现场输入**（不回显、不落盘）。

### 3.1 thread A（0001 + 0002）

```bash
cd ~/g9209-mainline-port/upstream/v1

git send-email \
  --annotate \
  --from="Jiang Tianyou <jiangtianyou189@qq.com>" \
  --thread \
  --suppress-cc=all \
  --smtp-server smtp.qq.com \
  --smtp-server-port 465 \
  --smtp-encryption ssl \
  --smtp-user jiangtianyou189@qq.com \
  --to="Mark Rutland <mark.rutland@arm.com>" \
  --to="Marc Zyngier <maz@kernel.org>" \
  --to="Daniel Lezcano <daniel.lezcano@linaro.org>" \
  --cc="linux-arm-kernel@lists.infradead.org" \
  --cc="linux-kernel@vger.kernel.org" \
  --cc="devicetree@vger.kernel.org" \
  --cc="Rob Herring <robh@kernel.org>" \
  --cc="Jiang Tianyou <jiangtianyou189@qq.com>" \
  0001-SUBMIT-clocksource-arm_arch_timer-honour-fw-configured-on-arm64.patch \
  0002-SUBMIT-dt-bindings-timer-arm-arch-timer-allow-fw-configured-on-arm64.patch
```

### 3.2 thread B（0003 + 0004 + 0005 + 0006）

```bash
cd ~/g9209-mainline-port/upstream/v1

git send-email \
  --annotate \
  --from="Jiang Tianyou <jiangtianyou189@qq.com>" \
  --thread \
  --suppress-cc=all \
  --smtp-server smtp.qq.com \
  --smtp-server-port 465 \
  --smtp-encryption ssl \
  --smtp-user jiangtianyou189@qq.com \
  --to="Marek Szyprowski <m.szyprowski@samsung.com>" \
  --cc="Joerg Roedel <joro@8bytes.org>" \
  --cc="Will Deacon <will@kernel.org>" \
  --cc="iommu@lists.linux.dev" \
  --cc="linux-samsung-soc@vger.kernel.org" \
  --cc="Inki Dae <inki.dae@samsung.com>" \
  --cc="dri-devel@lists.freedesktop.org" \
  --cc="linux-arm-kernel@lists.infradead.org" \
  --cc="Jiang Tianyou <jiangtianyou189@qq.com>" \
  0003-SUBMIT-iommu-exynos-defer-probe.patch \
  0004-SUBMIT-dt-bindings-iommu-samsung-sysmmu-add-exynos7420.patch \
  0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch \
  0006-SUBMIT-iommu-exynos-module-init-boilerplate.patch
```

### 3.3 先发给自己做一次预演（推荐）

```bash
# 只发给自己，检查编码/换行/线程是否正确；不会打扰任何维护者
git send-email --annotate \
  --from="Jiang Tianyou <jiangtianyou189@qq.com>" \
  --to="jiangtianyou189@qq.com" \
  --smtp-server smtp.qq.com --smtp-server-port 465 --smtp-encryption ssl \
  --smtp-user jiangtianyou189@qq.com \
  0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch

# 或者只做语法检查，完全不发信
git send-email --dry-run 0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch
```

### 3.4 补丁编号

编号已经按 thread 写好：thread A 是 `[PATCH 1/2]`、`[PATCH 2/2]`，
thread B 是 `[PATCH 1/4]`…`[PATCH 4/4]`（**按 thread 计数，不是按 v1 目录里的文件名**）。
文件名前缀（0001…0006）只是本地排序用的，发送时以 subject 里的编号为准，两者不一致是预期行为。

## 4. 发送前检查清单

```bash
# ① checkpatch：每个补丁都要 0 errors / 0 warnings
cd ~/g9209-mainline-port/src/linux-7.4-rc5
for p in ~/g9209-mainline-port/upstream/v1/000[1-6]-*.patch; do
    echo "== $(basename "$p")"
    ./scripts/checkpatch.pl --no-tree --strict --patch "$p" | tail -3
done
# 期望：6 个 "total: 0 errors, 0 warnings"

# ② 干净应用：对一份干净 7.4-rc5 校验（不要在已打补丁的树上做）
git -C /path/to/clean/linux-7.4-rc5 apply --check \
    ~/g9209-mainline-port/upstream/v1/0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch
# 期望：无输出（= 可以干净应用）
# 逐个 dry-run 也可以：
#   patch -p1 --dry-run < 0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch

# ③ DCO：From 的姓名/邮箱必须与 Signed-off-by 完全一致
grep -c 'Signed-off-by: Jiang Tianyou <jiangtianyou189@qq.com>' \
    ~/g9209-mainline-port/upstream/v1/000[1-6]-*.patch
git config --get user.name    # 当前是 yaxiaiyuting（昵称，DCO 不合规）
git config --get user.email   # jiangtianyou189@qq.com
# 两种修法，任选其一（命令里已经写了 --from=，所以默认用第 2 种）：
#   git config user.name "Jiang Tianyou"        # 改本地身份
#   --from="Jiang Tianyou <jiangtianyou189@qq.com>"   # 发送时覆盖 From

# ④ 调试代码零残留（必须没有输出）
grep -nE '^\+.*(DSH|dsh_|pr_emerg\("(IOMMU|DSH))' \
    ~/g9209-mainline-port/upstream/v1/*.patch
```

```
□ checkpatch --strict 6/6：0 errors, 0 warnings
□ 6 个补丁都能对干净 7.4-rc5 干净应用（git apply --check / patch --dry-run）
□ 每个补丁都有 Signed-off-by: Jiang Tianyou <jiangtianyou189@qq.com>
□ From 是 Jiang Tianyou <jiangtianyou189@qq.com>（本地 user.name 是 yaxiaiyuting，
  必须靠命令里的 --from= 覆盖，或先 git config user.name "Jiang Tianyou"）
□ 没有 DSH/dsh_/pr_emerg 调试残留（见 ④）
□ cover-letter-reference.txt 不要发；iommu-raw.diff / timer-raw.diff 不要发
□ 先 3.3 发给自己预演一次，确认纯文本、无附件、线程正确
□ SMTP 授权码只在 git send-email 的提示符里现场输入
```

## 5. 系列内的几个决定（维护者问起来时有话说）

**分层问题（0003）**：我们 6.6 树里把 `exynos_iommu_master_ready()` /
`exynos_iommu_map_identity()` 声明在 `drivers/gpu/drm/exynos/exynos_drm_drv.h`，
等于让 iommu 驱动反向依赖 DRM 头文件，属于分层违规（7.4 树里则根本没有声明）。
现改为新建 `include/linux/soc/samsung/exynos-iommu.h`（与 `exynos-pmu.h` 等 SoC 头文件同级），
用 `IS_ENABLED(CONFIG_EXYNOS_IOMMU)` 提供 no-op / `-ENODEV` stub，master 侧可在
`CONFIG_EXYNOS_IOMMU=n` 下独立编译；`MAINTAINERS` 的 `EXYNOS SYSMMU (IOMMU) driver`
条目同步登记了这个新头文件。之所以不放进 `include/linux/iommu.h`：那是通用 IOMMU API，
不该出现 Exynos 专用符号。

**为什么有 0004**：`checkpatch` 对"同一补丁里既改 binding 又改代码"会报
`DT binding docs and includes should be a separate patch`
（见 `Documentation/devicetree/bindings/submitting-patches.rst`）。所以 0003 只留驱动，
`compatible` 的文档改动单独成 0004，两者同一 thread 一起发。

**0005 的取舍（+943/−51 → +81）**：`linux-7.4-rc5-g9209` 里 DECON 是 +943/−51 的整个显示移植
（TE 同步、i80 命令模式、DSIM 亮度、`dsh_*` 打印、boot_fb 解析……）。0005 只取 IOMMU 集成：
`decon_iommu_bringup()`（/chosen 的 `simple-framebuffer` 取 base/size，取不到再回退读
`VIDW_BUF_START`）、`struct decon_context` 里一个 `bool iommu_ready`、`decon_atomic_enable()`
里一次性调用，共 81 行新增、0 行删除。TE/i80/亮度/打印那些改动一行都没带
（`grep -E '^\+.*(DSH|dsh_|pr_emerg)'` 对全部补丁为空）。

**0006 的 initcall 结论（原推测被源码否定）**：查过了，`core_initcall` 并不是本修复的障碍。
`core_initcall` 是 level 1、`device_initcall`（built-in 的 `module_init`）是 level 6
（`include/linux/init.h:295/306`、`include/linux/module.h:123`），但平台设备直到
`arch_initcall_sync`（level 3）才由 `of_platform_default_populate_init()` 建出来
（`drivers/of/platform.c:604`），而 probe 对时钟缺失的处理是
`devm_clk_get_optional()` → `clk_get_optional()` 只把 `-ENOENT` 变成 NULL、
`-EPROBE_DEFER` 原样返回（`include/linux/clk.h`），由 deferred probe
（`late_initcall(deferred_probe_initcall)`，`drivers/base/dd.c:372`）重试。
所以改 `module_init` 与本修复无关，按独立清理项拆成 0006，提交信息写明"无功能变化，
为将来可编译成模块做准备"。**如果维护者反对这条，直接丢 0006，不影响 0003–0005。**

**已知的 review 风险**：
1. 0003 的 `exynos_iommu_master_ready()` 现在有 0005 作为调用方，同 thread 一起发即可自洽；
   若拆开发送，0003 会短暂变成"加了没人用的 export"。
2. 0003 里 `panic()` → `dev_err()` 那条是板级 stopgap（bootloader→DRM 交接时的瞬时 fault），
   维护者可能要求单独讨论；它和其余改动在同一补丁里，请看是否要再拆。
3. 0005 的 64 MB 默认映射范围（拿不到 /chosen 时）是经验值，reviewer 可能问依据。

## 6. 凭据

**本目录不含任何邮件凭据**：没有 SMTP 密码、没有 QQ 授权码、没有 `~/.git-credentials`、
没有任何 token。发送时密码由使用者现场输入，不写入本目录的任何文件。
