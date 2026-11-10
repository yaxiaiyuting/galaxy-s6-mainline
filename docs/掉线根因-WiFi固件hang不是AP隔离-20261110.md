# 手机掉线根因：不是 AP 隔离，是 brcmfmac 固件 hang 导致 PCIe 链路死亡

日期：2026-11-10
设备：SM-G9209 / Exynos 7420，内核 p409（`6.6.0-dirty #18`）

---

## 一、结论

**「AP 隔离」这个判断是错的。** 真正原因是**我们一直在追的那个 brcmfmac 固件 hang**：

```
开机 21.5 小时 → 固件 MSGBUF 环失步 → 所有固件命令超时
              → 芯片停止响应 PCIe → 链路断 → 芯片掉进 D3cold
              → 软件无法恢复，只有重启
              → 接口变 NO-CARRIER，但 NM 仍认为"已连接"
              → 所有 192.168.5.x 流量进黑洞 → 看起来像 AP 隔离
```

**⇒ 用户的逃生方案（DNS 改公网 + NapCat 走 USB + 防火墙放 USB 网段）是对的，
而且 USB 本来就该是主力链路（0.23ms vs 3.4ms）。但故障原因需要纠正。**

---

## 二、决定性证据：三处矛盾排除了 AP 隔离

| 判据 | AP 隔离的预期 | 实测 | 结论 |
|---|---|---|---|
| 笔记本 → 手机 | ✗ 不通 | ✗ 不通 | 符合 |
| **手机 → 网关** | **✓ 应该通**（隔离不挡 client→gateway） | **✗ 100% 丢包** | **矛盾** |
| **手机 DHCP** | **✓ 应能拿到地址** | **✗ 超时 90s 拿不到** | **矛盾** |
| **手机 ARP 邻居** | 部分可学 | **✗ 一个都学不到** | **矛盾** |
| 手机 → 公网 | — | ✓ 0% 丢包（走 USB） | 说明手机没坏 |

**⇒ AP 隔离绝不会挡「客户端→网关」和「DHCP 广播」。手机连网关都 ARP 不到，
说明它发出去的帧根本没被转发 —— 问题在手机侧，不在 AP。**

**⇒ 附注：ARP 表里 `192.168.5.27/.29` 显示 STALE 且 MAC 高位 bit1=1（随机 MAC），
是历史缓存残留，不是"现在通"。**

---

## 三、真正的证据链（全部实测）

### 3.1 时间点
```
首次 msgbuf_query_dcmd 超时 @ 77435 秒 = 开机 21.5 小时
之前的内核日志：干干净净，没有任何前兆事件
之后：只有 NM 周期性扫描在报错（dump_station / scan 全 -5）
```

### 3.2 接口状态
```
2: wlp1s0: <NO-CARRIER,BROADCAST,MULTICAST,UP> state DOWN mode DORMANT
   ⇒ 没有载波。`iw link` 曾显示 "Connected" 是主机侧残留状态
RX 2.87 GB / TX 359 MB 累计   ⇒ 曾经正常跑了很久
TX dropped=0 / tx_errors=0    ⇒ 驱动没丢包
```

### 3.3 固件死透
```
brcmf_msgbuf_query_dcmd: Timeout on response for query command   × 417→422
brcmf_run_escan: error (-5)          ← 扫描全挂
brcmf_cfg80211_scan: scan error (-5)
```

### 3.4 芯片掉电（最关键）
试图 unbind/bind 重载驱动，结果：
```
brcmf_msgbuf_delete_flowring: timed out waiting for txstatus
brcmfmac 0000:01:00.0: **Unable to change power state from D3cold to D0, device inaccessible**
brcmf_chip_recognition: **MMIO read failed: 0xffffffff**
brcmf_pcie_probe: failed 14e4:43e9
```
- `D3cold` = 最深的省电态（等于断电）
- `MMIO read 0xffffffff` = 读芯片返回全 1（总线悬空、设备不存在）
- **⇒ 芯片在软件层面已经不可达，unbind/bind 救不回来，只有整机断电重启**

---

## 四、排除的其他假设

| 假设 | 排除依据 |
|---|---|
| **AP 隔离** | 手机→网关也不通、DHCP 拿不到（隔离不挡这两项） |
| **不同 AP / mesh 分流** | 手机和笔记本连的 BSSID **完全相同**（`cc:29:bd:dd:47:0c`） |
| **静态 IP 与 DHCP 冲突** | 改回 DHCP 后连地址都拿不到（超时 90s），比静态更糟 |
| **驱动主动挂起链路** | `pci-exynos7420.c` 里**没有任何** runtime PM / suspend / clk_disable |
| **驱动关了 WiFi 电源** | `wl-en` GPIO 在 probe 时拉高（line 624）后**再没被碰过**；`err_power_off`/`remove` 路径都没走过 |
| **PCIe AER 电气错误** | AER 计数 0 |
| **PMIC 轨掉了** | regulator 框架里只有 `vdd_atlas`/`vdd_apollo`，WiFi 轨本来就不受管 |

---

## 五、可疑的技术根因（待深挖）

`drivers/pci/controller/dwc/pci-exynos7420.c` 里用了**自定义 MSI 分发**：

```c
/* No chained MSI handler: the ELBI IRQ handler dispatches MSI itself */
pp->msi_irq[0] = -ENODEV;
```

**⇒ 丢一次 MSI，MSGBUF 的请求/完成环就会失步 → 之后每条命令都超时（永不自愈）。
这与观察到的「一旦开始超时就再也不恢复」完全吻合。**

**⇒ 21.5h / 72h 这种不定间隔，符合"某次竞争条件被触发"的特征，
而不是固定超时或固定计数溢出。**

**⇒ 深挖方向：**
1. 在 `exynos7420_pcie_irq_handler` 里加 MSI 计数的完整性检查（对比芯片侧 DBELL 计数）
2. 检查 ELBI IRQ 是否有丢失（电平触发 vs 脉冲触发的重入）
3. 给 MSGBUF 加恢复路径（brcmfmac 有 `brcmf_bus_reset`，但需要总线先能访问）

---

## 六、本次做的配置修正

### 6.1 WiFi 设为 never-default（永不再污染路由/DNS）

```bash
nmcli connection modify CMCC-YKPt-5G \
  ipv4.method manual \
  ipv4.addresses 192.168.5.34/24 \
  ipv4.gateway "" \
  ipv4.dns "223.5.5.5,119.29.29.29" \
  ipv4.never-default yes
```

**⇒ 即使 WiFi 再挂，也不会有 192.168.5.0/24 的路由把流量带进黑洞。**

**⇒ 顺带修掉一个隐患：**NM 里原来还留着 `ipv4.dns:192.168.5.1`**——
    手动改 `/etc/resolv.conf` 会在 NM 重连时被覆盖回去。**

### 6.2 WiFi 看门狗

```
/usr/local/bin/wifi-watchdog.sh         检测 msgbuf 超时增长 + carrier=0
/etc/default/wifi-watchdog              AUTO_REBOOT=no（默认只报警）
/etc/systemd/system/wifi-watchdog.{service,timer}   每 60 秒跑一次
```

检测到固件 hang 时：
1. 写 `/run/wifi-dead` 标记
2. syslog 明确写「芯片已进 D3cold，只有重启能恢复 WiFi」
3. `AUTO_REBOOT=yes` 时自动 `shutdown -r +5`

**⇒ 这样下次再挂，日志里会有明确结论，不用再猜是 AP 问题。**

---

## 七、当前网络布局（USB 为命脉）

```
usb0    192.168.42.2/24  ← 默认路由（default via 192.168.42.1）★ 唯一出口
wlp1s0  192.168.5.34/24  never-default（不参与路由竞争）
DNS     223.5.5.5 / 119.29.29.29（走 USB 到笔记本，由 FlClash 解析）
NapCat  ws://192.168.42.1:6199/ws
```

**⚠️ USB 线是唯一链路：上网出口、DNS、机器人通信全在上面。拔线 = 全断。**

**⇒ 想让手机脱离线运行，需要先解决固件 hang（第五节），或者换一个确认没有
  客户端隔离的 AP / 用手机热点——但目前 hang 与 AP 无关，换 AP 也治不了根。**

---

## 八、下次掉线怎么快速判定（三步）

```bash
# 1. 固件死了吗
dmesg | grep -c 'msgbuf_query_dcmd: Timeout'     # >10 且持续增长 = 死了

# 2. 载波还在吗
cat /sys/class/net/wlp1s0/carrier                # 0 = 链路死

# 3. 芯片还能访问吗（最终判定）
echo 0000:01:00.0 > /sys/bus/pci/drivers/brcmfmac/unbind
echo 0000:01:00.0 > /sys/bus/pci/drivers/brcmfmac/bind
dmesg | tail -3 | grep -E "D3cold|0xffffffff"    # 命中 = 只能重启
```

**⇒ 如果是「手机→网关也不通 + DHCP 拿不到 + ARP 学不到」→ 一定是本机固件挂，
不是 AP。若只有「笔记本↔手机不通但手机→网关通」→ 那才是真的 AP 隔离。**
