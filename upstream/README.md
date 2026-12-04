# 上游提交材料

## 目录

```
v1/     ★ 可直接发送的补丁系列（4 个补丁 / 2 个 thread），说明与发送命令见 v1/README.md
raw/    整理前的原始 diff 与草稿，仅供参考，不要发送
```

## v1 一览

| 文件 | 主题 |
|---|---|
| `v1/0000-SUBMIT-cover-letter.patch` | 系列说明（不是补丁，不要单独发送） |
| `v1/0001-SUBMIT-clocksource-arm_arch_timer-honour-fw-configured-on-arm64.patch` | arm_arch_timer：arm64 上也认 `arm,cpu-registers-not-fw-configured` |
| `v1/0002-SUBMIT-dt-bindings-timer-arm-arch-timer-allow-fw-configured-on-arm64.patch` | 对应 binding 文档 |
| `v1/0003-SUBMIT-iommu-exynos-defer-probe.patch` | exynos-iommu：master 就绪前不碰 System MMU 寄存器 |
| `v1/0004-SUBMIT-dt-bindings-iommu-samsung-sysmmu-add-exynos7420.patch` | `samsung,exynos7420-sysmmu` binding |

- 全部通过 `checkpatch.pl --no-tree --strict`（0 errors / 0 warnings）
- 全部能对干净 7.4-rc5 干净应用（`patch -p1` / `git apply`）；按 0001→0004 全量应用的结果与
  `src/linux-7.4-rc5` 的当前状态逐字节一致
- 收件人、两条 `git send-email` 命令、发送前检查清单：见 **[v1/README.md](v1/README.md)**
- 本目录（含 v1、raw）不含任何邮件凭据；SMTP 授权码发送时现场输入

## 还没做的

1. **板级 DTS 要带属性**，否则 arm_arch_timer 的 workaround 不触发：
   ```dts
   timer {
       compatible = "arm,armv8-timer";
       arm,cpu-registers-not-fw-configured;
   };
   ```
2. **DECON 侧调用方**：`drivers/gpu/drm/exynos/exynos7_drm_decon.c` 调
   `exynos_iommu_map_identity()` / `exynos_iommu_master_ready()` 的代码还没整理成补丁，
   维护者可能会问 0003 里的 export 谁用（见 v1/README.md 第 5 节）。
