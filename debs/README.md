# debs/ —— 按板卡名称归档的内核 / u-boot 包

每个板卡一个目录，目录名 = `boards/` 里的板卡 ID，构建脚本按 `BOARD_ID` 自动取对应目录。

```
debs/
├── cm3588-nas/
│   ├── linux-image-vendor-rk35xx_*.deb      # 内核
│   ├── linux-dtb-vendor-rk35xx_*.deb        # 设备树 (500+ dtb)
│   ├── linux-headers-vendor-rk35xx_*.deb    # 内核头
│   ├── linux-u-boot-cm3588-nas-vendor_*.deb # u-boot (板卡独有)
│   └── MANIFEST.txt
├── h96-m9/
│   ├── linux-image-vendor-rk35xx_*.deb
│   ├── linux-dtb-vendor-rk35xx_*.deb
│   ├── linux-headers-vendor-rk35xx_*.deb
│   ├── linux-u-boot-h96-m9-vendor_*.deb
│   └── MANIFEST.txt
└── import-from-armbian.sh                   # 从 Armbian 编译输出导入
```

## 为什么按板卡分目录

- u-boot 包天然与板卡一对一（`linux-u-boot-<board>[-vendor]`），放错必砖。
- 内核 image/dtb/headers 三件套**必须同一次构建**（文件名里那段
  `6.1.172-Sxxxx-Dxxxx-Pxxxx-...` 版本串完全一致），否则 dtb 与内核模块错配。
- 板卡目录自包含 → 换板卡只换目录，不用改脚本、不会误用别的板卡的 u-boot。

## 导入（在构建机 192.168.60.160 上执行）

```bash
cd /home/xiaobao/U24/deepin25
./debs/import-from-armbian.sh h96-m9
./debs/import-from-armbian.sh cm3588-nas
./debs/import-from-armbian.sh --list           # 看 Armbian 输出里有哪些板卡可导入
```

默认从 `/home/xiaobao/U24/build/output/debs` 取包，可用 `--armbian-out` 或
`ARMBIAN_OUT=` 覆盖。脚本只拷 **最新一组三件套 + 该板 u-boot** 共 4 个 deb，
旧版本包移到 `debs/<board>/.old/`（`--keep-old` 保留）。

同一内核版本被多块板卡共用时，脚本自动 **硬链接复用**（`--no-link` 关闭）：
`debs/h96-m9/` 与 `debs/cm3588-nas/` 的三件套指向同一个 inode，只占一份磁盘。

### 本地（macOS）与构建机的分工

| 位置 | 内容 |
|------|------|
| 构建机 `192.168.60.160:/home/xiaobao/U24/deepin25/debs/` | 真实的 4 个 deb（每板约 515MB） |
| 本地 `build/debs/` | 脚本 + README + 每个板卡的 `MANIFEST.txt`（包名/版本/sha256） |

deb 包体量大且构建只在 160 上跑，所以本地不同步二进制，只保留清单用于核对
"这块板当前用的是哪一版内核/u-boot"。需要换版本时在 160 上重跑 import 即可。

## 构建脚本怎么选包

优先级：

1. `debs/<BOARD_ID>/*.deb`（推荐，本目录）
2. `packages/boot/*.deb`（旧布局，向后兼容）

`DEBS_ROOT=<dir>` 可整体换掉目录名。命中哪个目录会在第 2b 步日志里打印。

板卡文件里还可以用 `UBOOT_PKG="linux-u-boot-xxx-vendor"` 强制指定 u-boot 包名前缀，
适用于板卡 ID 与 deb 名不一致的情况（例如 `neardi-lz200` 用 `-vendor` 后缀）。

## 大小提示

单板 4 个包约 515MB（image 298M + dtb 122M + headers 97M + u-boot 1-2M）。
不同板卡若共用同一内核版本，三件套内容相同，可用硬链接省空间：

```bash
ln debs/h96-m9/linux-image-vendor-rk35xx_*.deb debs/cm3588-nas/
```

脚本按文件名匹配，硬链接/软链接都能正常工作。
