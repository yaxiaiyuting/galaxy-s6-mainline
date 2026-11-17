# boot 镜像打包工具 + uniLoader 内部剖析

日期：2026-11-17
产出：`tools/g9209-mkboot.py`（再也不用数 boot 分区大小）

---

## 一、为什么要这个工具

之前每次换内核都要手工算：
- Image 槽有多大（`0x15d4800 - 0x18800`）
- 会不会撞 DTB
- 超了 8 字节怎么办
- sha1 怎么重算

而且 **uniLoader 还有个更隐蔽的限制**：它只拷贝 `kernel_size` 字节，
超出部分**静默丢弃**，不看日志根本不知道。

---

## 二、uniLoader 剖析（源码 + 反汇编双重确认）

### 2.1 源码（`arch/aarch64/load-kernel.c`）
```c
printk("[copy] kernel: src=%016lx dst=%08x bytes=%lu\n",
       (unsigned long)kernel, CONFIG_PAYLOAD_ENTRY, (unsigned long)&kernel_size);
copy_checked((void*)CONFIG_PAYLOAD_ENTRY, kernel, (unsigned long)&kernel_size);
```
`kernel_size` 是链接期符号，`&kernel_size` 的**值**就是大小。

```c
static void copy_checked(void *dst, const void *src, unsigned long size)
{
	if (!size || size > 29360128UL || ...          // 硬上限 29,360,128
	    || (copy_dst < copy_src + size && copy_src < copy_dst + size))  // 重叠检查
	{ printk("[copy] invalid range/size: %lu; stopped\n", size);
	  for (;;) asm volatile("wfe"); }              // 不满足就死等
```

### 2.2 反汇编（确认 `kernel_size` 在二进制里的位置）
```
47001e84: adrp x0, 0x487d4000
47001e88: ldr  x0, [x0, #856]      ; 0x487d4000 + 0x358 = 0x487d4358
47001e8c: mov  x2, x0              ; size = kernel_size
47001e90: ldr  x1, [sp, #40]       ; src
47001e94: mov  x0, #0x90000000     ; dst = CONFIG_PAYLOAD_ENTRY
47001e98: bl   copy_checked
```

**⇒ `kernel_size` 变量在 uniLoader 二进制内的偏移 = `0x17d4358`（8 字节小端）**
**⇒ boot 镜像内偏移 = `0x800 + 0x17d4358 = 0x17d4B58`**

原值 = **22,786,056**（0x15BB008，当初 incbin 的 Image 大小）

### 2.3 完整布局（全部实测）
```
0x000800  ANDROID! 头，p=2048
          +8  kernel_size = 24,986,512   ← uniLoader 二进制总长
          +12 kernel_addr = 0x10008000
          +16 ramdisk_size = 95
          +20 ramdisk_addr = 0x11000000
          +36 page_size = 2048
          +40 dt_size = 139,264
          +576 Samsung sha1 (20 字节)；自检 tail 有 SEANDROIDENFORCE
0x0018800 内嵌 Image          ← ARM\x64 magic 在 +56；槽 = 22,790,144
0x15D4800 内嵌 DTB (40,234)   ← uniLoader 的 dtb 指针，位置不可动
0x15DE52A └─ 726 字节 0 填充
0x15DE800 **uniLoader 自己的 gzip 数据（1f8b08 开头）**
0x17D4B58 ← kernel_size 变量
0x17D4B90 kernel 段结束
```

### 2.4 Image 实际能有多大
```
槽（到 DTB 起点）        = 22,790,144
uniLoader 拷贝量         = 22,786,056   ← 比槽小 4,088，这才是真约束
```

**超出拷贝量的部分不会被加载。** 那 4,096 字节是什么？用 vmlinux 段表核实：

```
.data            0x1470000 .. 0x1591e98   ← 最后一个真实运行数据段
__bug_table      0x1591e98 .. 0x15ab338
.mmuoff.data.*   0x15ab800 / 0x15ac000
.bss             0x15ac008 ..             ← NOBITS，不在文件里
.debug_aranges   0x15ac010 .. 0x15d4080   ← DWARF 调试段
```

**⇒ 拷贝边界 0x15bb008 之后的全是 64 KB 对齐填充（里面残留 `.debug_aranges` 的旧字节），
丢弃无害。实测：p412 丢了这 4,096 字节，内核正常启动，WiFi/GPU/TE 全正常。**

---

## 三、工具用法

```bash
# 只看布局（不动任何文件）
./tools/g9209-mkboot.py --base boot-images/boot-base-p411.img --check

# 打包（默认：不碰 uniLoader，自动校验一切）
./tools/g9209-mkboot.py --base boot-images/boot-base-p411.img \
                        --image Image --dtb exynos7420-zeroflte.dtb \
                        --out p414.img
```

它会自动：
- 用 `ARM\x64` magic 探测 Image 起点、用 `d00dfeed` 探测 DTB 起点
- 解析 ANDROID! 头拿 `kernel_size` / `ramdisk_size` / `dt_size` / `page_size`
- 报告槽大小、uniLoader 拷贝量、DTB 可用空间
- 判断 Image 超出拷贝量的部分是不是填充（并给出 vmlinux 段表的核实方法）
- 重算 Samsung sha1 并自检（重算一遍比对、检查 `SEANDROIDENFORCE` tail）
- 校验 Image/DTB 的 magic

`--fix-size` 可以把 `kernel_size` 改到整槽（22,790,144），**默认关闭**——
没必要，因为超出的部分本来就是填充。

---

## 四、⚠️ 血泪教训：我把它刷砖了一次

**症状：** 刷完重启，S-Boot 报 **Samsung PAM 错误**，设备无法开机。

**原因：** 工具早期版本里有这段"防御性清零"：
```python
if len(dtb) < 0x10000:
    d[dtb_off+len(dtb):dtb_off+0x10000] = b'\x00' * (0x10000 - len(dtb))
```
而 DTB 后面**紧跟 uniLoader 自己的 gzip 数据**（`0x15de800`，`1f8b08` 开头）——
这段代码把后面 26 KB 真实内容全清了，sha1 虽然重算了，但 uniLoader 已被破坏。

**修复：** 删掉那段清零，只清「Image 尾 → DTB 头」之间的区域。
**以后绝对不要在 DTB 之后写任何东西。**

**验证方法（重要）：** 打包后跟一个**已知能启动**的镜像逐字节对比：
```python
a = open('rollback-p412.img','rb').read()
b = open('新镜像','rb').read()
diffs = [i for i in range(len(a)) if a[i] != b[i]]
print(len(diffs))   # 只应该是 sha1 那 20 字节（或 0）
```
修复后的工具输出与 p412 **差异 0 字节**。

---

## 五、顺带：uniLoader 源码可用（但编不了）

```
/home/duanjb666/linux7420/uniLoader/    源码完整（含我们加的 main/diag.c）
  缺：Kconfig、configs/*defconfig        ← 所以无法重编
  有：Makefile、arch/aarch64/load-kernel.c、main/boot.c、board/samsung/...
```

**⇒ 想改 uniLoader 的行为，只能改二进制里的变量（如 `kernel_size`），或者补回 Kconfig/defconfig 后重编。**
