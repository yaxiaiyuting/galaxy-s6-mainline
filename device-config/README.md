# 设备运行时配置（从设备取回，防清理丢失）

这些是设备上**实际生效**的配置。2026-11-02 那次清理丢掉 WiFi 固件就是因为
归档过滤规则不含 `.bin`/无扩展名文件 —— 所以重要的东西必须回仓库。

## 目录
```
zram-setup.sh                                 /usr/local/bin/zram-setup.sh
60-g9209-server.conf                          /etc/sysctl.d/60-g9209-server.conf
wifi-recover.sh                               /usr/local/bin/wifi-recover.sh  (v3)
wifi-recover.service / .timer                 /etc/systemd/system/
NetworkManager-conf.d/99-wifi-no-rand-mac.conf   ★ 修 D 型（MAC 随机化）
NetworkManager-conf.d/99-wifi-powersave-off.conf
NetworkManager-CMCC-YKPt-5G.nmconnection        含 cloned-mac-address=permanent
```

## 关键取值与理由

### zram 3 GiB + swapfile 8 GiB = 11 GiB
```
disksize = 3221225472 (3 GiB), comp = lz4, prio = 100
/swapfile 8 GiB, prio = 10（只吃溢出）
```
物理只有 2.8 GiB。lz4 实测压缩比约 3:1，3 GiB zram 实际只占 ~1 GiB 物理内存，
等效提供约 9 GiB 交换空间。QQ（Electron）峰值会涨到 1.5~2.1 GB，靠这个兜住。

### swappiness = 150（故意调高）
swap 第一层是 zram（内存里的压缩块设备），换出成本远低于换到 UFS。
让匿名页早点进 zram，比让它挤占 page cache 更划算。

### dirty_ratio = 10 / dirty_background_ratio = 5
默认 20%/10% 在 2.8G 上意味着最多 560 MB 脏页，一次 writeback 会造成秒级停顿。

### /var/lib/g9209/hotplug.bad（熔断文件，不在本目录）
存在 → g9209-cpu-idle-v2.sh 只保留 cpuidle 联锁，不再热插拔 CPU。
**理由：** CPU 上下线会让内核迁移 PCI-MSI 亲和性，实测 `IRQ57: set affinity failed(-22)`
→ brcmf_pcie_intr 中断投递失效 → WiFi 收发全停（C 型故障）。

### NetworkManager 的 MAC 随机化关闭
**理由：** NM 默认 `wifi.scan-rand-mac-address=yes`，每次扫描换随机 MAC →
必须 down/up 接口 → 必然断连 → AP 回 status_code=16 → 雪崩。
实测一天改 55 次 MAC、70 次 ASSOC-REJECT。关掉后 12 天 0 次改 MAC。

## 恢复方法
```bash
scp zram-setup.sh wifi-recover.sh root@<phone>:/usr/local/bin/ && chmod +x ...
scp 60-g9209-server.conf root@<phone>:/etc/sysctl.d/
scp NetworkManager-conf.d/*.conf root@<phone>:/etc/NetworkManager/conf.d/
scp NetworkManager-CMCC-YKPt-5G.nmconnection root@<phone>:/etc/NetworkManager/system-connections/
scp wifi-recover.* root@<phone>:/etc/systemd/system/
ssh root@<phone> 'systemctl daemon-reload; systemctl restart zram-setup wifi-recover.timer NetworkManager; sysctl --system'
touch /var/lib/g9209/hotplug.bad    # 熔断 CPU 热插拔
```
