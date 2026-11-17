# BOOT 分区镜像基准

## boot-base-p411.img (29,360,128 字节)
从设备 dump 的完整 BOOT 分区（当时跑 p411）。

```
sha1   d93550d98ecee47bc31a081a91a7c1e6b3acbec2   （镜像头里存的 Samsung sha1）
sha256 4a52562824bb64802a63f5be4de6c593           （整文件）
```

**用途：** 打新内核时当基准。布局是 uniLoader 链接期固定的：

```
0x000800  ANDROID! 头（2048 字节，Samsung sha1 在偏移 576，尾部 SEANDROIDENFORCE）
0x018800  内嵌 Image        ← 槽 = 0x15d4800 - 0x18800 = 22,790,144 字节
0x15D4800 内嵌 DTB          ← uniLoader 的 dtb 符号引用
0x17D4390 kernel 段结束
```

**重新生成：**
```bash
ssh root@<phone> 'dd if=/dev/disk/by-partlabel/BOOT of=/tmp/base.img bs=1048576'
scp root@<phone>:/tmp/base.img boot-images/boot-base-$(date +%F).img
```

## 打包步骤（Python，已验证）

```python
img = bytearray(open('boot-images/boot-base-p411.img','rb').read())
ks,_,rs,_,ss,_,_,page,ds = struct.unpack_from('<9I', img, 8)   # +8,12,16,20,24,28,32,36,40
IMG_OFF, DTB_OFF = 0x18800, 0x15d4800
SLOT = DTB_OFF - IMG_OFF

# 写 Image（若超 SLOT 8 字节以内，用 DTB 覆盖尾部哨兵，再把 DTB 完整写回）
img[IMG_OFF:IMG_OFF+SLOT] = image[:SLOT]
if len(image) > SLOT: img[IMG_OFF+SLOT:IMG_OFF+len(image)] = image[SLOT:]
img[DTB_OFF:DTB_OFF+len(dtb)] = dtb

# 重算 Samsung sha1
pos, h = page, hashlib.sha1()
for size in (ks, rs, ss, ds):
    h.update(img[pos:pos+size]); h.update(struct.pack('<I', size))
    pos += (size + page - 1) // page * page
img[576:596] = h.digest()
```

**关键约束：**
- Image 文件大小必须 ≤ 22,790,144，或最多超 8 字节（尾部是 `ff ff ff ff ff ff ff ff` 哨兵，
  header 的 `image_size` 比文件大 2 MiB，所以这 8 字节不被使用）
- DTB 可增长，后面还有 ~1.5 MB 空闲
- DTB 在 kernel 段的 sha1 覆盖范围内，改 DTB 必须重算 sha1
