# WiFi 第四型故障：NetworkManager 的 MAC 随机化导致自我断连循环

日期：2026-11-22（2026-12-04 复核）
内核：p412（`6.6.0-dirty #22`）

---

## 一、现象

```
WiFi 反复掉线：两天内 8 次，每次几分钟
但所有硬件指标全正常：
  msgbuf 超时 0 / No clock 0 / fw_crashed 0 / D3cold 0 / MMIO 0xff 0
  link down 0 / affinity fail 0（热插拔已熔断）
  时钟 sclk_phy_fsys1_26m enable_count = 1
```

**⇒ 既不是 A 型（时钟）、也不是 B 型（固件）、也不是 C 型（热插拔）。**

---

## 二、根因

`NetworkManager 1.42.4` 默认 **`wifi.scan-rand-mac-address=yes`**：

```
① NM 后台扫描 → 为隐私换一个随机 MAC
② 换 MAC 必须 down/up 接口 → **必然断开连接**
   （日志：CTRL-EVENT-DISCONNECTED ... locally_generated=1）
③ 立刻重连 → AP 需要冷静期 → 回 status_code=16（暂时拒绝）
④ wpa_supplicant 累加 auth_failures → 2 次后 SSID-TEMP-DISABLED 20 秒
⑤ 我们的 wifi-recover v2 每 3 分钟又 nmcli disconnect + up → 火上浇油
⑥ 雪崩
```

**证据（2026-11-22 当天）：**
```
set MAC address to ...            55 次（其中 20 次是恢复真实 MAC，其余随机）
CTRL-EVENT-ASSOC-REJECT           70 次，全部 status_code=16
CTRL-EVENT-SSID-TEMP-DISABLED     55 次，auth_failures=2 有 19 次
CTRL-EVENT-DISCONNECTED           28 次，全部 locally_generated=1
```

**⇒ 关键判据：所有断连都是 `locally_generated=1` —— 本机主动断开，不是 AP 踢。**

---

## 三、修复

### 3.1 禁止扫描时随机 MAC（全局）
`/etc/NetworkManager/conf.d/99-wifi-no-rand-mac.conf`
```ini
[device]
wifi.scan-rand-mac-address=no
```

### 3.2 锁定永久 MAC（连接级）
```bash
nmcli connection modify CMCC-YKPt-5G wifi.cloned-mac-address permanent
# 写入 /etc/NetworkManager/system-connections/CMCC-YKPt-5G.nmconnection:
#   cloned-mac-address=permanent
```

### 3.3 重启 NM
```bash
systemctl restart NetworkManager
```
**⚠️ 注意：`nmcli -f wifi.cloned-mac-address connection show` 在 NM 1.42 会报"无效字段"，
  但 `modify` 是有效的；验证要看 nmconnection 文件里有没有 `cloned-mac-address=`。**

### 3.4 看门狗 v2 → v3（重要）
v2 的触发条件（`msgbuf 超时增长`）对 C/D 型永远不成立；
而且 v2 的 `nmcli device disconnect` **本身就是有害动作**（制造 locally_generated 断连）。

v3 原则：
```
- 绝不主动 disconnect
- 前 10 分钟只观察（NM/wpa_supplicant 自己会重试，实测 67 秒~2 分钟能自愈）
- msgbuf 超时增长 → B 型 → unbind/bind
- D3cold / No clock / MMIO 0xff → A 型 → 只报警
- 其余 → 最多一次温和的 nmcli connection up
```

---

## 四、效果（12 天复核，2026-12-04）

```
                    修复前（11-22 当天）    修复后（11-22 22:00 → 12-04）
改 MAC 次数               55 次            **0 次**（11-23/25/28/12-01/12-04 全 0）
MAC 值                  FA:BE:43:.. 乱跳   fc:db:b3:56:e8:51 恒定
ASSOC-REJECT              70 次            显著下降（仍有余量，见下）
SSID-TEMP-DISABLED        55 次            显著下降
内核 uptime               —                **15.85 天**（历史最长，之前 4 天）
硬件故障                   —                0（msgbuf/No clock/D3cold/SEA/Oops 全 0）
```

---

## 五、仍有残留（未解决）

```
2026-12-04 当天：断连 40 次、ASSOC-REJECT 58 次、SSID-TEMP-DISABLED 28 次
模式：成组抖动，每次 4~30 秒，之后自愈（wifi-recover 日志 OBSERVE → OK）
硬件指标：全绿

怀疑：
  wpa_supplicant 的 bgscan "simple:30:-70:86400"
  + NM 周期扫描
  + 驱动 roamoff=0（允许漫游）
  当前信号 -59~-66 dBm，bgscan 阈值 -70，处在边界

待验证的调整：
  ① echo 1 > /sys/module/brcmfmac/parameters/roamoff
  ② 关 bgscan
  ③ 换 AP 验证是否环境问题
```
