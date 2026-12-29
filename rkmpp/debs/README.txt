本目录放预编硬解栈 deb,主脚本第 2c 步捷径自动识别:
  单包模式: rkmpp-stack_<ver>_arm64.deb (+.sha256) —— build-rkmpp.yml (ARM runner) 自编档, 含 mpv
  双包模式: 再放 mpv-rkmpp_<ver>_arm64.deb (rkmpp-deb-scaffold 拆分档) —— 自动切 dual,
            rkmpp-stack + mpv-rkmpp 同一 apt 事务安装。注意: scaffold 档 Conflicts:
            mpv / librockchip-mpp1, 安装会连带移除发行版 mpv、ffmpeg 全家与
            gstreamer1.0-rockchip1 (227 chroot 实测通过, 复核 hwdec=20 decoders=10)
捷径流程: 检出包 → chroot 内安装 → 与源码编译同一道复核门槛 (hwdec>=1 且 _rkmpp 解码器>=8)
→ 过了跳过编译; 不过自动清半装状态回落源码编译。
RKMPP_DEB=no 强制源码编译; RKMPP_DEB_DIR=<目录> 可换检出目录。
