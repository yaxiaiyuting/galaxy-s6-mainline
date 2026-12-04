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
