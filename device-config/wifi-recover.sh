#!/bin/sh
# G9209 WiFi 自动恢复（v2）
#
# 三种已知故障（都实测过）：
#   A) 时钟被抢 → D3cold / MMIO 0xffffffff → 芯片死透
#      （p411 用 clk_bulk_prepare_enable 修了，之后没再出现）
#   B) 固件 MSGBUF 环失步 → 数百次 msgbuf_query_dcmd Timeout，carrier=0
#      （p412 修了 unbind/bind 时的 Oops，可以靠重新下载固件救回来）
#   C) **CPU 热插拔打断 PCI-MSI 亲和性** → carrier=0，但 msgbuf 超时=0、
#      时钟在、驱动绑着；dmesg 有 "IRQ47/57: set affinity failed(-22)"
#      （PCI-MSI 是 managed affinity，用户态改不了 smp_affinity）
#      ⇒ 实测最有效的恢复是 nmcli disconnect + up（一次完整的 ifdown/ifup）
#
# 恢复阶梯（每一级失败才进下一级）：
#   ① nmcli disconnect + up        —— 对 C 型有效（实测 2026-11-19）
#   ② unbind/bind 重新下载固件      —— 对 B 型有效
#   ③ 放弃并明确报警                —— A 型只能重启整机
set -u
DEV=0000:01:00.0
IF=wlp1s0
CON=CMCC-YKPt-5G
ST=/run/wifi-recover.state
LOG=/var/log/wifi-recover.log
mkdir -p /run

log() { echo "$(date '+%F %T') $*" >> "$LOG"; logger -t wifi-recover "$*"; }

[ -d "/sys/class/net/$IF" ] || { log "SKIP: $IF 不存在（A型或驱动未加载）"; exit 0; }

CARRIER=$(cat /sys/class/net/$IF/carrier 2>/dev/null || echo 1)
TO=$(dmesg 2>/dev/null | grep -c 'msgbuf_query_dcmd: Timeout')

if [ "$CARRIER" = "1" ]; then
    [ -f "$ST" ] && { log "OK: carrier 恢复，清除状态"; rm -f "$ST"; }
    echo "$TO" > /run/wifi-recover.to
    exit 0
fi

PREV_TO=$(cat /run/wifi-recover.to 2>/dev/null || echo 0)
echo "$TO" > /run/wifi-recover.to
GROW=$((TO - PREV_TO))

# 连续确认次数（不依赖 msgbuf 超时——C 型超时是 0）
N=$(cut -d' ' -f1 "$ST" 2>/dev/null || echo 0)
[ -z "$N" ] && N=0
N=$((N + 1))
echo "$N $TO" > "$ST"
if [ "$N" -lt 3 ]; then
    log "WAIT: carrier=0，第 $N/3 次确认（msgbuf 超时 $TO，增量 $GROW）"
    exit 0
fi

# ---------- ① nmcli 重连 ----------
log "RECOVER-1: nmcli disconnect/up（carrier=0, msgbuf=$TO, 增量=$GROW）"
nmcli device disconnect "$IF" >/dev/null 2>&1
sleep 3
nmcli connection up "$CON" >/dev/null 2>&1
sleep 12
if [ "$(cat /sys/class/net/$IF/carrier 2>/dev/null || echo 0)" = "1" ]; then
    log "SUCCESS-1: nmcli 重连救回（carrier=1）"
    rm -f "$ST"; exit 0
fi

# ---------- ② unbind/bind 重新下载固件 ----------
log "RECOVER-2: nmcli 无效 → unbind/bind 重新下载固件"
echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/unbind 2>/dev/null
sleep 3
echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/bind 2>/dev/null
BIND_RC=$?
sleep 20
if [ "$(cat /sys/class/net/$IF/carrier 2>/dev/null || echo 0)" = "1" ]; then
    log "SUCCESS-2: 固件重新下载救回（bind rc=$BIND_RC）"
    nmcli connection up "$CON" >/dev/null 2>&1
    rm -f "$ST"; exit 0
fi

# ---------- ③ 放弃 ----------
log "FAIL: 两级恢复都无效（bind rc=$BIND_RC）—— A 型故障，需要重启整机"
echo "FAILED $(date +%s)" > "$ST"
