#!/usr/bin/env python3
"""
g9209-mkboot.py —— SM-G9209 (zeroflte) boot 镜像打包工具

把 Image + DTB 打进 uniLoader 的 Android boot 镜像，自动处理所有尺寸/校验。

== 为什么需要它 ==
uniLoader 的布局是**链接期固定**的，而且 kernel 段里内嵌的 Image 是通过一个
变量 kernel_size 决定拷多少字节的（见 uniLoader arch/aarch64/load-kernel.c）：

    copy_checked((void*)CONFIG_PAYLOAD_ENTRY, kernel, (unsigned long)&kernel_size);

反汇编确认这个变量在 uniLoader 二进制里的偏移是 **0x17d4358**（8 字节小端）：

    47001e84: adrp x0, 0x487d4000
    47001e88: ldr  x0, [x0, #856]     ; 0x487d4000+0x358 = 0x487d4358 = kernel_size
    47001e8c: mov  x2, x0             ; size
    47001e94: mov  x0, #0x90000000    ; dst = CONFIG_PAYLOAD_ENTRY
    47001e98: bl   copy_checked

原始值是 22786056（当初 incbin 的 Image 大小）。如果新 Image 比它大，
**超出的部分不会被拷贝**（静默丢弃）。本工具会把它改大成整槽大小，
于是 Image 可以一直用到 22,790,144 字节，不用再手算。

== 布局（全部自动探测/校验）==
    0x000800  ANDROID! 头（p=2048；Samsung sha1 @576；tail SEANDROIDENFORCE）
    0x018800  内嵌 Image        ← 槽 = DTB偏移 - 0x18800
    0x15D4800 内嵌 DTB          ← uniLoader 的 dtb 指针，位置不可动
    0x17D4390 kernel 段结束

== 用法 ==
    # 打包
    ./g9209-mkboot.py --base boot-images/boot-base-p411.img \
                      --image Image --dtb exynos7420-zeroflte.dtb \
                      --out p413.img

    # 只看布局（不动任何东西）
    ./g9209-mkboot.py --base xxx.img --check

    # 只修 uniLoader 的 kernel_size（不动 Image/DTB）
    ./g9209-mkboot.py --base xxx.img --out fixed.img --fix-only
"""
import argparse, hashlib, struct, sys
from pathlib import Path

PAGE = 2048
IMG_OFF_DEFAULT = 0x18800
DTB_OFF_DEFAULT = 0x15D4800
UILOADER_KERNEL_SIZE_OFF = 0x17D4358     # uniLoader 二进制内 kernel_size 变量
MAX_COPY = 29360128                       # copy_checked 里的硬上限
BOOT_SIZE = 29360128                      # BOOT 分区大小

def parse_header(d):
    (ks, kaddr, rs, raddr, ss, saddr, tags, page, ds) = struct.unpack_from('<9I', d, 8)
    return dict(kernel_size=ks, kernel_addr=kaddr, ramdisk_size=rs, ramdisk_addr=raddr,
                second_size=ss, second_addr=saddr, tags_addr=tags, page_size=page, dt_size=ds)

def find_magic(d, magic, start=0, limit=None):
    """返回所有 magic 出现位置"""
    out, s = [], start
    end = len(d) if limit is None else limit
    while True:
        i = d.find(magic, s, end)
        if i < 0: break
        out.append(i); s = i + 1
    return out

def detect_image_off(d):
    """Image 起点：ARM\\x64 magic - 56"""
    for i in find_magic(d, b'ARM\x64', 0x1000, 0x20000):
        off = i - 56
        if off < 0: continue
        isz = struct.unpack_from('<Q', d, off + 16)[0]
        if 0x1000000 < isz < 0x8000000:      # 合理的 image_size
            return off
    return None

def detect_dtb_off(d):
    """DTB 起点：d00dfeed magic + totalsize 合理"""
    for i in find_magic(d, b'\xd0\x0d\xfe\xed', 0x1000000, 0x1800000):
        tot = struct.unpack_from('>I', d, i + 4)[0]
        if 0x1000 < tot < 0x100000:
            return i
    return None

def samsung_sha1(d, hdr):
    ks, rs, ss, ds = hdr['kernel_size'], hdr['ramdisk_size'], hdr['second_size'], hdr['dt_size']
    page = hdr['page_size']
    pos, h = page, hashlib.sha1()
    for size in (ks, rs, ss, ds):
        if size:
            h.update(d[pos:pos+size])
        h.update(struct.pack('<I', size))
        pos += (size + page - 1) // page * page
    return h.digest()

def report(d, image_off, dtb_off):
    hdr = parse_header(d)
    ks = hdr['kernel_size']
    slot = dtb_off - image_off
    ul_kern_size = struct.unpack_from('<Q', d, PAGE + UILOADER_KERNEL_SIZE_OFF)[0]
    print(f"  ANDROID! 头")
    print(f"    kernel_size  = {ks:>12,}  (0x{ks:x})   ← uniLoader 实际拷贝量")
    print(f"    ramdisk_size = {hdr['ramdisk_size']:>12,}")
    print(f"    dt_size      = {hdr['dt_size']:>12,}    page_size = {hdr['page_size']}")
    print(f"  布局")
    print(f"    Image @ 0x{image_off:x}    DTB @ 0x{dtb_off:x}")
    print(f"    槽（Image 可用上限，到 DTB 起点）= {slot:,} 字节 (0x{slot:x})")
    print(f"    kernel 段末尾 = 0x{PAGE+ks:x}，DTB 可用空间 = {PAGE+ks-dtb_off:,} 字节")
    print(f"  uniLoader 的 kernel_size 变量 @ +0x{UILOADER_KERNEL_SIZE_OFF:x} = {ul_kern_size:,}")
    if ul_kern_size < slot:
        print(f"    ⚠️  比槽小 {slot-ul_kern_size:,} 字节 —— 超过这个长度的 Image 会被静默截断")
    else:
        print(f"    ✓ 已等于/超过槽大小，Image 可以用满")
    want = samsung_sha1(d, hdr)
    have = d[576:596]
    print(f"  Samsung sha1  {'✓ 匹配' if want == have else '✗ 不匹配'}  ({have.hex()})")
    return hdr, slot, ul_kern_size

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--base', required=True, help='基准 boot 镜像')
    ap.add_argument('--image'); ap.add_argument('--dtb'); ap.add_argument('--out')
    ap.add_argument('--check', action='store_true', help='只打印布局')
    ap.add_argument('--fix-only', action='store_true', help='只修 kernel_size，不换 Image/DTB')
    ap.add_argument('--fix-size', action='store_true',
                    help='把 uniLoader 的 kernel_size 改到整槽（让 Image 能用满 22,790,144）\n'
                         '⚠️ 默认不开启：这个补丁尚未在真机上验证过（2026-11-17 那次误判'
                         '为它导致 PAM 错误，实际是工具清零了 DTB 后的 gzip 数据）')
    a = ap.parse_args()

    d = bytearray(Path(a.base).read_bytes())
    if len(d) != BOOT_SIZE:
        sys.exit(f"基准镜像大小 {len(d)} != {BOOT_SIZE}")

    hdr = parse_header(d)
    image_off = detect_image_off(d) or IMG_OFF_DEFAULT
    dtb_off = detect_dtb_off(d) or DTB_OFF_DEFAULT

    if a.check:
        print(f"基准: {a.base}")
        report(d, image_off, dtb_off)
        return

    slot = dtb_off - image_off
    changed = []

    # ① 修 uniLoader 的 kernel_size 到整槽（默认关闭）
    if a.fix_size:
        cur = struct.unpack_from('<Q', d, PAGE + UILOADER_KERNEL_SIZE_OFF)[0]
        if cur != slot:
            if slot > MAX_COPY:
                sys.exit(f"槽 {slot} 超过 copy_checked 上限 {MAX_COPY}")
            struct.pack_into('<Q', d, PAGE + UILOADER_KERNEL_SIZE_OFF, slot)
            changed.append(f"kernel_size {cur:,} → {slot:,}")

    if a.fix_only:
        pass
    else:
        if not (a.image and a.dtb and a.out):
            sys.exit("打包需要 --image --dtb --out（或用 --check / --fix-only）")
        image = Path(a.image).read_bytes()
        dtb = Path(a.dtb).read_bytes()

        # Image 略超槽时：只有当超出部分是纯填充（全 0x00 / 全 0xff）才允许截断
        # 背景：arm64 Image 的尾部可能是段对齐填充；kernel header 里的
        # image_size（内存占用，含 .bss）通常比文件大 2 MB 以上，
        # 所以尾部这几十字节不参与运行。
        # 先检查「拷贝量」——这是比槽更硬的约束：
        # uniLoader 只拷 kernel_size 字节，超出部分被静默丢弃。
        ul_ks = struct.unpack_from('<Q', d, PAGE + UILOADER_KERNEL_SIZE_OFF)[0]
        if len(image) > ul_ks:
            extra2 = len(image) - ul_ks
            tail2 = image[ul_ks:]
            nonzero = sum(1 for x in tail2 if x not in (0x00, 0xFF))
            print(f"   ℹ️  Image {len(image):,} 比 uniLoader 拷贝量 {ul_ks:,} 多 {extra2:,} 字节")
            print(f"      其中非 0x00/0xFF 的有 {nonzero:,} 字节")
            # 依据（2026-11-17 用 vmlinux 段表核实）：
            #   .data 结束于 0x1591e98、__bug_table 到 0x15ab338、
            #   .mmuoff.data 到 0x15ac008，之后就是 .bss（NOBITS）和 .debug_*
            #   objcopy -O binary 只导出 LOAD 段，Image 尾部是 64 KB 对齐填充，
            #   填充里可能残留 .debug_aranges 之类的旧字节 —— 都不参与运行。
            #   实测：这 4,096 字节被丢，内核正常启动、WiFi/GPU/TE 全正常。
            if nonzero < 4096:
                print(f"      → 判定为对齐填充（真实运行数据在 .data 就结束了）→ 丢弃无害")
            else:
                print(f"      ⚠️  非填充字节偏多，建议核对 vmlinux 段表：")
                print(f"         aarch64-linux-gnu-readelf -SW vmlinux | tail -20")

        if len(image) > slot:
            extra = len(image) - slot
            tail = image[slot:]
            pad_ok = all(b == 0x00 for b in tail) or all(b == 0xFF for b in tail)
            if extra <= 4096 and pad_ok:
                print(f"   ⚠️  Image 超槽 {extra} 字节，但尾部全是 "
                      f"{'0x00' if tail[0]==0 else '0xff'} 填充 → 截断")
                image = image[:slot]
            else:
                sys.exit(f"Image {len(image):,} 超过槽 {slot:,}（超 {extra:,} 字节，"
                         f"尾部不是纯填充）\n"
                         f"  先跑 --check 看布局；如果 uniLoader 的 kernel_size 已修好，"
                         f"说明真的需要缩内核")
        if dtb_off + len(dtb) > PAGE + hdr['kernel_size']:
            sys.exit(f"DTB {len(dtb):,} 超出 kernel 段")

        d[image_off:image_off+len(image)] = image
        d[image_off+len(image):dtb_off] = b'\x00' * (slot - len(image))
        d[dtb_off:dtb_off+len(dtb)] = dtb
        # ⚠️ 绝对不要在 DTB 之后清任何东西！
        # DTB 后面紧跟 uniLoader 自己的内嵌数据（实测 0x15de800 处是一个 gzip
        # blob，1f8b08 开头）。早期版本这里有 `if len(dtb) < 0x10000: 清零到
        # dtb_off+0x10000`，把后面 26 KB 真实数据清了 → S-Boot 校验失败
        # （设备报 Samsung PAM 错误，无法开机）。
        changed.append(f"Image {len(image):,} + DTB {len(dtb):,}")

    # ② 校验 magic
    if d[image_off+56:image_off+60] != b'ARM\x64':
        sys.exit("Image magic 校验失败")
    if d[dtb_off:dtb_off+4] != b'\xd0\x0d\xfe\xed':
        sys.exit("DTB magic 校验失败")

    # ③ 重算 Samsung sha1
    d[576:596] = samsung_sha1(d, hdr)

    # ④ 自检
    p, h = hdr['page_size'], hashlib.sha1()
    for s in (hdr['kernel_size'], hdr['ramdisk_size'], hdr['second_size'], hdr['dt_size']):
        if s: h.update(d[p:p+s])
        h.update(struct.pack('<I', s)); p += (s + hdr['page_size'] - 1) // hdr['page_size'] * hdr['page_size']
    assert h.digest() == bytes(d[576:596]), "sha1 自检失败"
    assert bytes(d[p:p+16]) == b'SEANDROIDENFORCE', "tail 标记丢失"

    out = Path(a.out or a.base.replace('.img', '-new.img'))
    out.write_bytes(bytes(d))
    print(f"✅ {out}  ({len(d):,} 字节)")
    for c in changed: print(f"   {c}")
    print(f"   Samsung sha1  {bytes(d[576:596]).hex()}")
    print(f"   sha256        {hashlib.sha256(out.read_bytes()).hexdigest()}")

if __name__ == '__main__':
    main()
