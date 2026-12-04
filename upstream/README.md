# 上游提交材料

## 目录

```
v1/     ★ 可直接发送的补丁系列（6 个补丁 / 2 个 thread：A=0001-0002，B=0003-0006）
        说明与发送命令见 v1/README.md
raw/    整理前的原始 diff 与草稿，仅供参考，不要发送
```

## v1 一览

| 文件 | 主题 |
|---|---|
| `v1/0001-SUBMIT-clocksource-arm_arch_timer-honour-fw-configured-on-arm64.patch` | arm_arch_timer：arm64 上也认 `arm,cpu-registers-not-fw-configured` |
| `v1/0002-SUBMIT-dt-bindings-timer-arm-arch-timer-allow-fw-configured-on-arm64.patch` | 对应 binding 文档 |
| `v1/0003-SUBMIT-iommu-exynos-defer-probe.patch` | exynos-iommu：master 就绪前不碰 System MMU 寄存器 |
| `v1/0004-SUBMIT-dt-bindings-iommu-samsung-sysmmu-add-exynos7420.patch` | `samsung,exynos7420-sysmmu` binding |
| `v1/0005-SUBMIT-drm-exynos-decon-identity-map-boot-framebuffer.patch` | DECON 调用方：identity-map bootloader 留下的 framebuffer |
| `v1/0006-SUBMIT-iommu-exynos-module-init-boilerplate.patch` | iommu：module_init()/module_exit() + MODULE_* 清理项 |

- 全部通过 `checkpatch.pl --no-tree --strict`（0 errors / 0 warnings）
- 全部能对干净 7.4-rc5 干净应用（`patch -p1` / `git apply`）；按 0001→0006 全量应用的结果与
  `src/linux-7.4-rc5` 的当前状态逐字节一致
- cover letter 已移到 `cover-letter-reference.txt`（不是补丁，不要发送）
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
2. **其余显示改动**（TE 同步、i80 命令模式、DSIM 亮度等）仍然在
   `linux-7.4-rc5-g9209` 里，没有整理成上游补丁；0005 只取了 IOMMU 集成那 81 行。
