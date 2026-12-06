#!/bin/bash
# G9209 上游补丁一键发送
#
# 授权码由 git send-email 在终端提示时输入（不回显、不落盘、不进 shell 历史）
# 拆成两个 thread 是因为收件人不同（clocksource/DT vs iommu/DRM）
set -u
cd "$(dirname "$0")" || exit 1

SMTP=(--smtp-server smtp.qq.com --smtp-server-port 465 --smtp-encryption ssl
      --smtp-user jiangtianyou189@qq.com
      --from="Jiang Tianyou <jiangtianyou189@qq.com>"
      --thread --suppress-cc=all --no-annotate --confirm=never)

THREAD_A=(0001-SUBMIT-*.patch 0002-SUBMIT-*.patch)
THREAD_B=(0003-SUBMIT-*.patch 0004-SUBMIT-*.patch 0005-SUBMIT-*.patch 0006-SUBMIT-*.patch)

RECIP_A=(
  --to="Mark Rutland <mark.rutland@arm.com>"
  --to="Marc Zyngier <maz@kernel.org>"
  --to="Daniel Lezcano <daniel.lezcano@linaro.org>"
  --cc="linux-arm-kernel@lists.infradead.org"
  --cc="linux-kernel@vger.kernel.org"
  --cc="devicetree@vger.kernel.org"
  --cc="Rob Herring <robh@kernel.org>"
  --cc="Jiang Tianyou <jiangtianyou189@qq.com>"
)
RECIP_B=(
  --to="Marek Szyprowski <m.szyprowski@samsung.com>"
  --cc="Joerg Roedel <joro@8bytes.org>"
  --cc="Will Deacon <will@kernel.org>"
  --cc="iommu@lists.linux.dev"
  --cc="linux-samsung-soc@vger.kernel.org"
  --cc="linux-arm-kernel@lists.infradead.org"
  --cc="Inki Dae <inki.dae@samsung.com>"
  --cc="dri-devel@lists.freedesktop.org"
  --cc="Jiang Tianyou <jiangtianyou189@qq.com>"
)

echo "═══ thread A：clocksource + DT（2 个补丁）═══"
git send-email --dry-run "${SMTP[@]}" "${RECIP_A[@]}" "${THREAD_A[@]}" 2>&1 | grep -vE "^$" | tail -20
echo
read -rp "上面收件人/线程没问题就回车继续真发 thread A（Ctrl-C 中断）... " _
git send-email "${SMTP[@]}" "${RECIP_A[@]}" "${THREAD_A[@]}" || { echo "thread A 失败"; exit 1; }

echo
echo "═══ thread B：iommu + DRM + DT（4 个补丁）═══"
git send-email --dry-run "${SMTP[@]}" "${RECIP_B[@]}" "${THREAD_B[@]}" 2>&1 | grep -vE "^$" | tail -24
echo
read -rp "确认无误就回车继续真发 thread B（Ctrl-C 中断）... " _
git send-email "${SMTP[@]}" "${RECIP_B[@]}" "${THREAD_B[@]}" || { echo "thread B 失败"; exit 1; }

echo
echo "✅ 两个 thread 都发出去了。去 QQ 邮箱「已发送」核对，共 6 封。"
echo "   维护者回复会到你收件箱；预计 1~3 周内有 review 意见。"
