#!/bin/sh
# G9209 WiFi 恢复（v3 —— 保守模式）
#
# 2026-11-22 教训：v2 每 3 分钟 nmcli device disconnect + up，
# 制造 28 次 locally_generated 断连 + 70 次 ASSOC-REJECT status_code=16
# （AP 断开后有冷静期，立刻重连必被暂时拒绝），auth_failures 累加后
# wpa_supplicant 把 SSID 临时禁用 → 雪崩。
# 而日志里有 3 次**没动手就自己恢复**（67 秒 / 2 分钟 / 1 分钟）。
#
# 另：真正的元凶是 NetworkManager 默认 wifi.scan-rand-mac-address=yes，
# 每次扫描换随机 MAC → 必须 down/up 接口 → 断连。已用
# /etc/NetworkManager/conf.d/99-wifi-no-rand-mac.conf 关闭。
#
# v3 原则：
#   - 绝不主动 disconnect
#   - 前 10 分钟只观察（NM/wpa_supplicant 自己会重试）
#   - msgbuf 超时增长 → B 型 → unbind/bind
#   - D3cold/No clock/MMIO 0xff → A 型 → 只报警
#   - 其余 → 最多一次温和的 nmcli connection up
set -u
DEV=0000:01:00.0
IF=wlp1s0
CON=CMCC-YKPt-5G
ST=/run/wifi-recover.state
LOG=/var/log/wifi-recover.log

log() { echo "$(date '+%F %T') $*" >> "$LOG"; logger -t wifi-recover "$*"; }

[ -d "/sys/class/net/$IF" ] || { log "SKIP: $IF 不存在"; exit 0; }

CARRIER=$(cat /sys/class/net/$IF/carrier 2>/dev/null || echo 1)
TO=$(dmesg 2>/dev/null | grep -c 'msgbuf_query_dcmd: Timeout')
PREV_TO=$(cat /run/wifi-recover.to 2>/dev/null || echo "$TO")
echo "$TO" > /run/wifi-recover.to
GROW=$((TO - PREV_TO))

if [ "$CARRIER" = "1" ]; then
    [ -f "$ST" ] && { log "OK: carrier 恢复（自动重连成功）"; rm -f "$ST"; }
    exit 0
fi

N=$(cut -d' ' -f1 "$ST" 2>/dev/null || echo 0); [ -z "$N" ] && N=0
N=$((N + 1)); echo "$N $TO" > "$ST"

if [ "$N" -le 10 ]; then
    [ "$N" = 1 ] && log "OBSERVE: carrier=0，先等 NM 自己重连（msgbuf=$TO 增量=$GROW）"
    exit 0
fi

if dmesg 2>/dev/null | tail -200 | grep -qE "D3cold|No clock|0xffffffff"; then
    log "FAIL-A: D3cold/No clock/MMIO —— 时钟或链路已死，只能重启整机"
    echo "A $(date +%s)" > "$ST"; exit 0
fi

if [ "$GROW" -gt 0 ] || [ "$TO" -gt 20 ]; then
    log "RECOVER-B: msgbuf 超时增长（$TO，+$GROW）→ unbind/bind 重下固件"
    echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/unbind 2>/dev/null
    sleep 3
    echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/bind 2>/dev/null
    sleep 20
    if [ "$(cat /sys/class/net/$IF/carrier 2>/dev/null || echo 0)" = "1" ]; then
        log "SUCCESS-B: 固件重新下载救回"
        nmcli connection up "$CON" >/dev/null 2>&1
        rm -f "$ST"; exit 0
    fi
    log "FAIL-B: unbind/bind 无效"
    echo "B $(date +%s)" > "$ST"; exit 0
fi

if [ "$N" = 11 ]; then
    log "NUDGE: 10 分钟无 carrier 且硬件正常 → 温和 nmcli connection up（不 disconnect）"
    nmcli connection up "$CON" >/dev/null 2>&1
elif [ "$N" -ge 20 ]; then
    log "GIVEUP: 20 分钟不通，硬件指标正常 —— 疑似 AP 侧问题，继续等"
    echo "G $(date +%s)" > "$ST"
fi
