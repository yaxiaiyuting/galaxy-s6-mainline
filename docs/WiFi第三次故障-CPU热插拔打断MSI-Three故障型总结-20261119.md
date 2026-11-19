# WiFi 第三次故障：CPU 热插拔打断 PCI-MSI 亲和性

日期：2026-11-19
设备：SM-G9209，内核 p412（`6.6.0-dirty #22`）

---

## 一、三种故障型终于凑齐了

| 型 | 触发 | 特征 | 恢复方式 |
|---|---|---|---|
| **A** | 时钟被抢（驱动没向 CCF 持有 PHY refclk） | 时钟 `enable_count`=0 → `No clock` → LTSSM 失败 → `D3cold` → MMIO `0xffffffff` | **只能重启整机** |
| **B** | 固件 MSGBUF 环失步（Broadcom 固件内部，主机侧无法根治） | `msgbuf_query_dcmd: Timeout` × 数百，`carrier=0`，时钟/链路/驱动都正常 | `unbind`/`bind` 重新下载固件 |
| **C** | **CPU 热插拔打断 PCI-MSI 亲和性** | `carrier=0`，但 **msgbuf 超时=0**、时钟在、驱动绑着；dmesg 有 `IRQ47/57: set affinity failed(-22)` | **`nmcli disconnect` + `up`** |

**A 型已在 p411 修掉**（`clk_bulk_prepare_enable` 持有 `sclk_phy_fsys1` 等 3 个时钟），之后跑了 4 天没再出现。

---

## 二、C 型的证据链（2026-11-19）

```
[64728] CPU1..CPU7: Booted secondary processor        ← cpu-idle 脚本在热插拔
[64759] DSH-DPMS: atomic_disable CRTC37 / panel display OFF   ← 灭屏
[64766] IRQ48: set affinity failed(-22).              ← PCIe PME/AER
[64766] IRQ57: set affinity failed(-22).              ← ★ IRQ57 = brcmf_pcie_intr
        ...反复 12+ 次
之后   carrier=0
       msgbuf_query_dcmd: Timeout 计数 = **0**
       No clock = 0，fw_crashed = 0
       时钟 sclk_phy_fsys1_26m enable_count = **1**
       brcmfmac 仍绑定 0000:01:00.0
```

**⇒ 判定：中断投递断了，固件根本没被调用（所以没有超时）。**

### 为什么改不了 smp_affinity
```
IRQ47（exynos7420-pcie, GIC）      → echo 1 > smp_affinity 成功
IRQ48 / IRQ57（PCI-MSI）           → 失败
```
**⇒ PCI-MSI 走 managed affinity，用户态不能改；内核在 CPU 热插拔时负责迁移，迁失败就 `-22 EINVAL`。**

### 为什么无头服务器特别容易踩
`g9209-cpu-idle-v2.sh` 的策略是「灭屏 5 秒下线 A57（cpu1-4），30 秒再下线 cpu6-7」，
而这台机器**屏幕常年灭着** → 几乎每次灭屏都会触发一次热插拔 → 每次都有机会踩到。

---

## 三、恢复实测：不用重启

```bash
nmcli device disconnect wlp1s0
nmcli connection up CMCC-YKPt-5G
# → carrier=1，IP 回来，brcmf_pcie_intr 开始增长，ping 网关 0% 丢包
```

**⇒ 一次完整的 ifdown/ifup 就够**——因为它会重新走 `brcmf_pcie_setup`，把中断路径重建。

**⇒ 而且验证了：稳态下只有 2 个 CPU 在线（{0,5}）时 WiFi 也完全正常。
问题只在「热插拔那个事件」，不在「CPU 少」。**

---

## 四、两个修复

### 4.1 熔断热插拔（根除触发源）

```bash
touch /var/lib/g9209/hotplug.bad
systemctl restart g9209-cpu-idle-v2.service
```

脚本自带这个熔断分支：
```sh
if ! hotplug_selftest; then
    log "hotplug 不可用 → 本服务只保留 cpuidle 联锁功能，退出策略循环"
    while :; do sleep 3600; done
fi
```

**⇒ 只停热插拔策略，**保留 cpuidle 联锁**（防 P300 那种 CPU 挂死）。比直接 disable 服务更安全。**

日志确认：
```
g9209-cpu-idle: 热插拔已标记不可用，跳过
g9209-cpu-idle: hotplug 不可用 → 本服务只保留 cpuidle 联锁功能，退出策略循环
在线 CPU: 0-7
```

**代价：** 灭屏不再省那几个核的电。对一台常年插电的无头服务器来说，可靠性 > 这点功耗。

### 4.2 看门狗升级到 v2（三级恢复阶梯）

**旧版的缺陷：** 触发条件是「`msgbuf` 超时增长」——C 型超时是 0，所以它每 60 秒 SKIP 一次，
白等了 18 分钟什么都没做（日志里 18 条 `SKIP: carrier=0 但超时没增长`）。

**新版逻辑：**
```
carrier=1                     → 更新基线，退出（不写日志）
carrier=0，第 1~2 次           → 记日志等待（共 3 分钟确认，避免误判正常断开）
carrier=0，第 3 次：
   ① nmcli disconnect + up    → 对 C 型有效
   ② 仍不通 → unbind/bind     → 对 B 型有效（p412 的 NULL 守卫保证不会 Oops）
   ③ 仍不通 → 记 FAIL，明确提示需要重启整机（A 型）
```

**部署：** `/usr/local/bin/wifi-recover.sh` + `wifi-recover.timer`（60 秒）
**日志：** `/var/log/wifi-recover.log` + syslog（`-t wifi-recover`）

---

## 五、当前状态

```
内核 p412 #22
WiFi  carrier=1，192.168.5.34/24，ping 网关 0% 丢包
      brcmf_pcie_intr 稳定增长
CPU   0-7 全部在线（热插拔已熔断，不会再变）
服务  g9209-cpu-idle-v2 active（只剩 cpuidle 联锁）
      wifi-recover.timer active（三级恢复）
```

---

## 六、剩余风险

**B 型（固件 MSGBUF 失步）没有根治**——它是 Broadcom 固件内部行为，主机侧改不了。
现在靠 `wifi-recover` 的 ② 级自动重新下载固件绕过，代价是约 3~4 分钟断网。

**如果要彻底避免，只有两条路：**
1. 换成不挂 WiFi 的方案（USB 网卡 / 以太网）
2. 逆向 Broadcom 固件修 MSGBUF（不现实）

**A 型**理论上已被 p411 的时钟持有修掉，但还需要更长时间验证（目前跑了 4 天后遇到的是 B 型，A 型未复现）。
