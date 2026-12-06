#!/bin/sh
# G9209: 3 GiB zram swap（lz4），优先级高于 swapfile
# 3 GiB = 3221225472 字节。物理只有 2.8 GiB，靠 lz4 压缩比（实测约 3:1）
# 换取 ~9 GiB 的等效容量；swapfile(8G, prio 10) 只吃溢出。
set -u
modprobe zram 2>/dev/null
[ -e /dev/zram0 ] || exit 0
# 已有 swap 就跳过
if swapon --show=NAME --noheadings 2>/dev/null | grep -q '/dev/zram0'; then exit 0; fi
echo 1 > /sys/block/zram0/reset 2>/dev/null
echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null
# 二级压缩器(recompression)：必须在 disksize(初始化) 之前注册，init_done 之后就改不了
echo "algo=lz4hc priority=1" > /sys/block/zram0/recomp_algorithm 2>/dev/null
echo 3221225472 > /sys/block/zram0/disksize 2>/dev/null
mkswap /dev/zram0 >/dev/null 2>&1
swapon -p 100 /dev/zram0 2>/dev/null
logger -t zram-setup "zram0 $(cat /sys/block/zram0/disksize 2>/dev/null) bytes, comp=$(cat /sys/block/zram0/comp_algorithm 2>/dev/null)"
