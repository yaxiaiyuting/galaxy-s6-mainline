# 上游提交材料

## 目录
```
v1/0001-SUBMIT-clocksource-arm_arch_timer-honour-fw-configured-on-arm64.patch
    ★ 提交就绪。checkpatch: 0 errors, 0 warnings
    ★ 可对干净 7.4-rc5 干净应用
v1/iommu-raw.diff    exynos-iommu 的原始 diff（含调试打印，需清理后才能提）
v1/timer-raw.diff    arm_arch_timer 的原始 diff（已弃用，改用上面的 1 行方案）
raw/                 从 6.6 全量补丁里切出来的两个文件 diff
```

## 发送命令

```bash
cd ~/g9209-mainline-port/upstream/v1

# 交互式（推荐：密码/授权码由你现场输入，不回显不落盘）
git send-email \
  --smtp-server smtp.qq.com --smtp-server-port 465 --smtp-encryption ssl \
  --smtp-user jiangtianyou189@qq.com \
  --to "Mark Rutland <mark.rutland@arm.com>" \
  --to "Marc Zyngier <maz@kernel.org>" \
  --to "Daniel Lezcano <daniel.lezcano@linaro.org>" \
  --cc "linux-arm-kernel@lists.infradead.org" \
  --cc "linux-kernel@vger.kernel.org" \
  --cc "devicetree@vger.kernel.org" \
  --cc "Rob Herring <robh@kernel.org>" \
  --cc "Jiang Tianyou <jiangtianyou189@qq.com>" \
  --annotate \
  0001-SUBMIT-clocksource-arm_arch_timer-honour-fw-configured-on-arm64.patch
```

## 发送前必须补的两件事
1. **binding 文档也要改**（去掉 "Only supported for 32-bit systems..."）
   `Documentation/devicetree/bindings/timer/arm,arch_timer.yaml:86`
   → 应作为同一系列的 0002 patch
2. **板级 DTS 要带属性**（否则 workaround 不触发）：
   ```dts
   timer {
       compatible = "arm,armv8-timer";
       arm,cpu-registers-not-fw-configured;
   };
   ```
