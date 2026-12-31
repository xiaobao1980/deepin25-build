本目录放预编硬解栈 deb,主脚本第 2c 步捷径自动识别:
  单包模式: rkmpp-stack_<ver>_arm64.deb (+.sha256) —— build-rkmpp.yml (ARM runner) 自编档, 含 mpv
  双包模式: 再放 mpv-rkmpp_<ver>_arm64.deb (rkmpp-deb-scaffold 拆分档) —— 自动切 dual,
            rkmpp-stack + mpv-rkmpp 同一 apt 事务安装。
候选包选取按文件名 sort -V 取最高版本(不看 mtime),同号多份时请删除旧件。

版本注意:
  -4 及以前: 带 Conflicts: mpv / librockchip-mpp1,crimson 发行版 libavcodec60 硬依赖
             librockchip-mpp1 → apt 级联卸载 kwin/dde-cc/pulseaudio 等 46 个桌面包,
             母本出货必然首启黑屏(2026-12-29 CM3588 事故,见说明书复盘)。已作废,
             227 上的 -4 已移入 rkmpp/debs/.old/,勿再用于母本链。
  -5 起:     Conflicts 全部移除(包内文件全在 /usr/local,与发行版零重叠,PATH 序天然优先),
             与桌面栈共存属预期;主脚本捷径另有装前 apt -s 模拟守卫,见 ^Remv 命中
             桌面关键包即放弃捷径回落源码编译。
  -12(release v2026.10.25-13): 默认 hwdec=rkmpp 零拷贝(rev10 撤 pitch 补丁后四条 4K
             片源实测全通);AV1 强制原生解码器;mpv sysconfdir 钉回 /etc。

捷径流程: 检出包 → 模拟守卫 → chroot 内安装 → 与源码编译同一道复核门槛 (hwdec>=1 且 _rkmpp 解码器>=8)
→ 过了跳过编译; 不过自动清半装状态回落源码编译。
RKMPP_DEB=no 强制源码编译; RKMPP_DEB_DIR=<目录> 可换检出目录。
