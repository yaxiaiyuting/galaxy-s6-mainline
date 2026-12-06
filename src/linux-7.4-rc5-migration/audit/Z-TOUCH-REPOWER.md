# 触摸在 7.4 上失效的根因与修复（2026-12-05 真机验证）

## 现象
`stmfts` 驱动绑定正常、`/dev/input/eventN` 带 `ID_INPUT_TOUCHSCREEN=1`、GNOME 也打开了它，
但用户触摸时**一个 input 事件都没有**，`stmfts_irq` 中断计数冻结。

## 根因：触摸复位跑在显示初始化之前，且断电时长不足

本板**没有触摸复位脚**，芯片只能靠切断 LDO15（S2MPS15 @0x66 reg0x42，
`0x3c`=关 / `0xee`=开，tsp_io 1.85V）再做一次真正的上电复位 ——
这一点原维护者在 `g9209-touch-power.sh` 里已注明。

原 `g9209-touch-power.service` 在开机 **1~2 秒**就执行该复位，而
`exynos-drm/DECON` 要到 **约 4 秒**才 probe 并初始化面板：

```
[1.15] stmfts 4-0049: probe ... failed with error -110
[3.83] DSH-DISP decon: backlight registered
[3.97] DSH-DPMS: atomic_enable CRTC41 / panel display ON
[5.90] input: stmfts ...（重试成功）
```

面板初始化会把触摸控制器弄哑（`failed to read events: -6` = ENXIO），
而 DTS 里 `tsp_io`/`tsp_avdd` 还是 `regulator-fixed + always-on` 占位轨，
驱动 `power_off/power_on` 在电气上无效 ⇒ 之后再没有任何代码给它断电，芯片就一直是死的。

## 第二个坑：脚本里断电只有 0.3 秒

实测同一台机器：0.3 秒断电有时能复位成功、有时失败（2 次里 1 次失败）；
改成 **2 秒**后稳定复现成功。

## 修复（纯 userspace，未改内核）

1. `/usr/local/libexec/g9209-touch-power.sh`：LDO15 断电 `sleep 0.3` → **`sleep 2`**，上电后再等 2 秒。
2. 新增 `g9209-touch-repower.service`：**等 `/dev/dri/card1` 出现后再等 3 秒**才跑上述脚本，
   保证"面板已经稳定"之后才做复位。
   ```ini
   After=g9209-touch-power.service multi-user.target
   ExecStart=/bin/sh -c "for i in $(seq 1 60); do [ -e /dev/dri/card1 ] && break; sleep 0.5; done; sleep 3; /usr/local/libexec/g9209-touch-power.sh"
   ```

## 验证
- 修复前：`read(/dev/input/eventN)` 40 秒 → **0 事件**，IRQ 冻结。
- 修复后：同样 40 秒 → **11,067 事件**，IRQ 与触摸同步增长（+389/+413/+419/+419）。
- 单独复验：12 秒 → 806 事件。

## 遗留
- `tsp_io`/`tsp_avdd` 仍是占位轨；要彻底解决应把 S2MPS15 LDO15 / S2MPB02 LDO17
  做成真正的 regulator 驱动（或 DTS 用 `regulator-gpio`/`gpio-regulator` 绑到 PMIC），
  这样 stmfts 的 `power_off/power_on` 才有电气意义，不再依赖 userspace 脚本。
- 面板 DPMS 关/开是否也会弄哑芯片尚未单独验证；若复现，把 repower 挂到 DPMS-on 事件上。
