# 上游提交材料 —— 最终状态（2026-12-04 复验）

**4 个补丁 / 2 个 thread，全部 checkpatch 0 errors / 0 warnings，全部可对干净 7.4-rc5 干净应用。**

独立的复验（不是我自己的报告，是从 `linux-7.4-rc5.tar.gz` 重新提取原始文件后实测）：

| 补丁 | checkpatch | 对原始文件应用 |
|---|---|---|
| 0001 clocksource/arm_arch_timer | 0 errors / 0 warnings | ✅ |
| 0002 dt-bindings/timer | 0 errors / 0 warnings | ✅ |
| 0003 iommu/exynos | 0 errors / 0 warnings | ✅ |
| 0004 dt-bindings/iommu | 0 errors / 0 warnings | ✅ |

应用后与工作树**逐字节一致**（`exynos-iommu.c` / 两个 yaml / `MAINTAINERS` / 新头文件）。

---

# 上游提交材料 v1 —— 可直接发送的补丁系列

基线：干净的 Linux **7.4-rc5**（`src/linux-7.4-rc5`）
作者 / DCO：**Jiang Tianyou <jiangtianyou189@qq.com>**
整理日期：2026-12-04

## 0. 结论

```
4 个补丁，分 2 个 thread 发送：

  thread A（arch_timer + binding）  0001  0002
  thread B（exynos-iommu）          0003  0004

checkpatch.pl --no-tree --strict : 4/4 通过，0 errors / 0 warnings
patch -p1 / git apply 对干净 7.4-rc5 : 4/4 干净应用
    按 0001→0004 顺序全量应用后的结果，与 src/linux-7.4-rc5 的当前状态逐字节一致
```

## 1. 文件清单

| 文件 | 主题 | 改动 |
|---|---|---|
| `（无 cover letter；原 0/4 cover 已移到 ../cover-letter-reference.txt，**不要发送**）` | `[PATCH 0/4] arm64 timer property and Exynos System MMU fixes` | 系列说明（**不是补丁，不要单独发送**） |
| `0001-SUBMIT-clocksource-arm_arch_timer-honour-fw-configured-on-arm64.patch` | `clocksource/arm_arch_timer: honour arm,cpu-registers-not-fw-configured on arm64` | `drivers/clocksource/arm_arch_timer.c` +8/−1 |
| `0002-SUBMIT-dt-bindings-timer-arm-arch-timer-allow-fw-configured-on-arm64.patch` | `dt-bindings: timer: allow arm,cpu-registers-not-fw-configured on arm64` | `Documentation/devicetree/bindings/timer/arm,arch_timer.yaml` |
| `0003-SUBMIT-iommu-exynos-defer-probe.patch` | `iommu/exynos: do not touch a System MMU before its master is ready` | `drivers/iommu/exynos-iommu.c`、新增 `include/linux/soc/samsung/exynos-iommu.h`、`MAINTAINERS` |
| `0004-SUBMIT-dt-bindings-iommu-samsung-sysmmu-add-exynos7420.patch` | `dt-bindings: iommu: document samsung,exynos7420-sysmmu` | `Documentation/devicetree/bindings/iommu/samsung,sysmmu.yaml` |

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

### thread B —— 0003 + 0004（exynos-iommu 与它的 binding，同一 thread）

```
To:  Marek Szyprowski <m.szyprowski@samsung.com>
Cc:  Joerg Roedel <joro@8bytes.org>
     Will Deacon <will@kernel.org>
     iommu@lists.linux.dev
     linux-samsung-soc@vger.kernel.org
     linux-arm-kernel@lists.infradead.org
     Jiang Tianyou <jiangtianyou189@qq.com>
```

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

### 3.2 thread B（0003 + 0004）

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
  --cc="linux-arm-kernel@lists.infradead.org" \
  --cc="Jiang Tianyou <jiangtianyou189@qq.com>" \
  0003-SUBMIT-iommu-exynos-defer-probe.patch \
  0004-SUBMIT-dt-bindings-iommu-samsung-sysmmu-add-exynos7420.patch
```

### 3.3 先发给自己做一次预演（推荐）

```bash
# 只发给自己，检查编码/换行/线程是否正确；不会打扰任何维护者
git send-email --annotate \
  --from="Jiang Tianyou <jiangtianyou189@qq.com>" \
  --to="jiangtianyou189@qq.com" \
  --smtp-server smtp.qq.com --smtp-server-port 465 --smtp-encryption ssl \
  --smtp-user jiangtianyou189@qq.com \
  0003-SUBMIT-iommu-exynos-defer-probe.patch

# 或者只做语法检查，完全不发信
git send-email --dry-run 0003-SUBMIT-iommu-exynos-defer-probe.patch
```

### 3.4 可选：统一补丁编号

0001 是既有文件，subject 固定为 `[PATCH]`；0002–0004 目前也是 `[PATCH]`（`--thread` 负责归线程）。
若希望 LKML 上显示为 `1/2`、`2/2`，发送前改这三行 subject 即可（不改也不影响应用）：

```bash
sed -i 's/^Subject: \[PATCH\] clocksource/Subject: [PATCH 1\/2] clocksource/' \
  0001-SUBMIT-clocksource-*.patch
sed -i 's/^Subject: \[PATCH\] dt-bindings: timer/Subject: [PATCH 2\/2] dt-bindings: timer/' \
  0002-SUBMIT-dt-bindings-timer-*.patch
sed -i 's/^Subject: \[PATCH\] iommu\/exynos/Subject: [PATCH 1\/2] iommu\/exynos/' \
  0003-SUBMIT-iommu-exynos-defer-probe.patch
sed -i 's/^Subject: \[PATCH\] dt-bindings: iommu/Subject: [PATCH 2\/2] dt-bindings: iommu/' \
  0004-SUBMIT-dt-bindings-iommu-*.patch
```

## 4. 发送前检查清单

```bash
# ① checkpatch：每个补丁都要 0 errors / 0 warnings
cd ~/g9209-mainline-port/src/linux-7.4-rc5
for p in ~/g9209-mainline-port/upstream/v1/000[1-4]-*.patch; do
    echo "== $(basename "$p")"
    ./scripts/checkpatch.pl --no-tree --strict --patch "$p" | tail -3
done
# 期望：4 个 "total: 0 errors, 0 warnings"

# ② 干净应用：对一份干净 7.4-rc5 校验（不要在已打补丁的树上做）
git -C /path/to/clean/linux-7.4-rc5 apply --check \
    ~/g9209-mainline-port/upstream/v1/0003-SUBMIT-iommu-exynos-defer-probe.patch
# 期望：无输出（= 可以干净应用）
# 逐个 dry-run 也可以：
#   patch -p1 --dry-run < 0003-SUBMIT-iommu-exynos-defer-probe.patch

# ③ DCO：From 的姓名/邮箱必须与 Signed-off-by 完全一致
grep -c 'Signed-off-by: Jiang Tianyou <jiangtianyou189@qq.com>' \
    ~/g9209-mainline-port/upstream/v1/000[1-4]-*.patch
git config --get user.name    # 当前是 yaxiaiyuting（昵称，DCO 不合规）
git config --get user.email   # jiangtianyou189@qq.com
# 两种修法，任选其一（命令里已经写了 --from=，所以默认用第 2 种）：
#   git config user.name "Jiang Tianyou"        # 改本地身份
#   --from="Jiang Tianyou <jiangtianyou189@qq.com>"   # 发送时覆盖 From
```

```
□ checkpatch --strict 4/4：0 errors, 0 warnings
□ 4 个补丁都能对干净 7.4-rc5 干净应用（git apply --check / patch --dry-run）
□ 每个补丁都有 Signed-off-by: Jiang Tianyou <jiangtianyou189@qq.com>
□ From 是 Jiang Tianyou <jiangtianyou189@qq.com>（本地 user.name 是 yaxiaiyuting，
  必须靠命令里的 --from= 覆盖，或先 git config user.name "Jiang Tianyou"）
□ 0000 cover letter 不要当补丁发；iommu-raw.diff / timer-raw.diff 不要发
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

**已知的 review 风险**：7.4-rc5 树里还没有调用 `exynos_iommu_master_ready()` 的 DRM 侧代码
（DECON 移植是另一条线），维护者可能会问"这个 export 谁用"。0003 的提交信息里已写明
调用方补丁另发；如果希望一次发全，需要先把 `drivers/gpu/drm/exynos/exynos7_drm_decon.c`
那一侧也整理成补丁。

## 6. 凭据

**本目录不含任何邮件凭据**：没有 SMTP 密码、没有 QQ 授权码、没有 `~/.git-credentials`、
没有任何 token。发送时密码由使用者现场输入，不写入本目录的任何文件。
