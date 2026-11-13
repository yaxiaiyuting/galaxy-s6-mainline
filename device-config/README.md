# 设备运行时配置备份

这些是**设备上实际生效**的配置，从设备取回以防清理丢失。

## zram-setup.sh → `/usr/local/bin/zram-setup.sh`
由 `zram-setup.service` 开机调用。

```
disksize = 3221225472 (3 GiB)
comp     = lz4
prio     = 100        （高于 /swapfile 的 10）
```

**为什么 3 GiB 而物理只有 2.8 GiB：** lz4 实测压缩比约 3:1，
3 GiB 的 zram 实际只占 ~1 GiB 物理内存，等效提供 ~9 GiB 交换空间。
配合 `/swapfile`（8 GiB，prio 10）作为溢出层，总 swap = 11 GiB。

## 60-g9209-server.conf → `/etc/sysctl.d/60-g9209-server.conf`
由 systemd-sysctl 开机加载。

```
vm.swappiness            = 150   # 故意调高：zram 优先，匿名页早压缩进 RAM
vm.dirty_ratio           = 10    # 默认 20% 在 2.8G 上 = 560MB 脏页，writeback 会卡秒级
vm.dirty_background_ratio= 5
vm.vfs_cache_pressure    = 50
```

**swappiness=150 的理由：** swap 的第一层是 zram（内存里的压缩块设备），
换出成本远低于换到 UFS。让匿名页早点进 zram，比让它挤占 page cache 更划算。

## 恢复方法

```bash
scp zram-setup.sh root@<phone>:/usr/local/bin/ && chmod +x /usr/local/bin/zram-setup.sh
scp 60-g9209-server.conf root@<phone>:/etc/sysctl.d/
systemctl restart zram-setup.service && sysctl --system
```
