# 内核源码（不进 git）

```
linux-7.4-rc5/        7.4.0-rc5 完整源码树（1.8 GB，103,725 文件）
linux-7.4-rc5.tar.gz  原始压缩包（263 MB，可删）
```

**获取方式：** 7.4 还在 RC 阶段，kernel.org 的 cdn **没有** tar 包，只能用 git tag：

```bash
git clone --depth 1 --branch v7.4-rc5 https://github.com/torvalds/linux.git linux-7.4-rc5
# 或
curl -L -o linux-7.4-rc5.tar.gz https://codeload.github.com/torvalds/linux/tar.gz/refs/tags/v7.4-rc5
```

版本：`VERSION=7 PATCHLEVEL=4 SUBLEVEL=0 EXTRAVERSION=-rc5`，NAME="Baby Opossum Posse"

迁移说明见 `../docs/交接文档-Linux7.4rc5迁移-20261204.md`（含实测兼容性报告）。

## 构建 SM-G9209 的 7.4-rc5 移植版

移植以本机 `linux-6.6` 的 p412 源码为基线。6.6 的 DTB 和 uniLoader 实际拷贝的 `Image` 字节均与 `boot-p412-working.img` 一致。7.4-rc5 的补丁包含这棵源码里已有的 PCIe 时钟和 MSI 修复。brcmfmac 的空接口保护沿用 7.4-rc5 自带实现。

从项目根目录执行以下命令，在新的源码和构建目录中复现。

```bash
(
    set -eu
    project=$PWD
    kernel=$project/src/linux-7.4-rc5-g9209-rebuild
    build=$project/src/linux-7.4-rc5-g9209-rebuild-out
    firmware=$kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac/firmware/brcm

    mkdir "$kernel" "$build"
    cp -a --reflink=auto "$project/src/linux-7.4-rc5/." "$kernel/"
    patch --fuzz=0 -d "$kernel" -p1 < "$project/patches/0001-linux-7.4-rc5-g9209-port.patch"

    install -Dm644 "$project/firmware/brcm/brcmfmac4358-pcie.bin" "$firmware/brcmfmac4358-pcie.bin"
    install -Dm644 "$project/firmware/brcm/brcmfmac4358-pcie.txt" "$firmware/brcmfmac4358-pcie.txt"
    cp "$project/configs/g9209-7.4-rc5.config" "$build/.config"

    make -C "$kernel" O="$build" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
    make -C "$kernel" O="$build" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$(nproc)" \
        Image exynos/exynos7420-zeroflte.dtb modules
)
```

配置保留 4 KiB 页、39 位 VA、LZ4 zram 和自写板级驱动。为适配 BOOT 容量，配置启用了 RELR 重定位压缩和 `-Os`，将 CPU 数上限设为 Exynos7420 的 8 核，并关闭 Xen。Type-C 支持已关闭，以便将 Exynos USB DRD PHY 保持为内建驱动。显示保留 7.4-rc5 自带的 simpledrm 和移植后的 DECON7，`exynosdrm` 与 `snd-soc-zeroflte` 随模块安装。旧触摸实验 DTS 与 p412 的供电标签及 PMIC 总线冲突，本轮交付 p412 使用的 `exynos7420-zeroflte.dtb`。

## 打包与验证

`CONFIG_G9209_P412_LOADER_ABI=y` 将四个诊断记录放在 p412 uniLoader 使用的物理地址。完整 `Image` 必须在 22,786,056 字节以内，DTB 必须在 40,960 字节以内，后面紧接 uniLoader 自带的 gzip 数据。

```bash
(
    set -eu
    build=src/linux-7.4-rc5-g9209-rebuild-out
    image=$build/arch/arm64/boot/Image
    dtb=$build/arch/arm64/boot/dts/exynos/exynos7420-zeroflte.dtb
    boot=$build/boot-g9209-7.4-rc5.img

    test "$(stat -c %s "$image")" -le 22786056
    test "$(stat -c %s "$dtb")" -le 40960
    python3 tools/g9209-mkboot.py --base boot-images/boot-p412-working.img \
        --image "$image" --dtb "$dtb" --out "$boot"
    python3 tools/g9209-mkboot.py --base "$boot" --check
)
```

本次验证产物在 `src/linux-7.4-rc5-g9209-build/`。`Image` 为 22,722,568 字节，DTB 为 40,373 字节。BOOT 镜像通过了独立的字节布局和 Samsung SHA-1 校验，`g9209-7.4-rc5-modules.tar.zst` 含同版本的 523 个模块。QEMU 中内核运行到了用户态 `/init`，从 `0x90000000` 进入时通过了探针检查点 1、4、6、9、12、26 的返回测试。真机启动和外设验证待完成。
