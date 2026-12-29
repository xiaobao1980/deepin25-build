#!/usr/bin/env bash
# =============================================================================
# mkdeb-rkmpp-stack.sh —— 把已安装的 RK35xx RKMPP+mpv 硬解栈打包成 .deb
#
# 与 rk35xx-rkmpp-mpv-build.sh 配套 (pack 子命令 / BUILD_DEB=yes 调用的就是本脚本),
# 也是 .github/workflows/build-rkmpp.yml 在 ARM runner 上的产物生成器。
#
# 用法 (在栈已 make install 的系统/chroot 内, root 运行):
#   bash mkdeb-rkmpp-stack.sh [--outdir DIR]
#
# 说明:
#   · 打包对象: /usr/local 下的 mpv/ffmpeg/ffprobe/mpv-desktop + ffmpeg-rkmpp 库目录
#     + mpp/rga 共享库 + mpv.conf/udev 规则/ld 配置/桌面项/图标/build-info。
#   · Depends 由 dpkg-shlibdeps 从「当前发行版」SONAME 算出 —— deb 绑定
#     发行版+架构, 跨档复用会在主脚本复核门槛处被拦下并回落源码编译。
#   · 包内自带的 ffmpeg-rkmpp/mpp/rga 库写入 shlibs.local, 避免 shlibdeps
#     把 rpath 引到的自有库误报成外部依赖。
# =============================================================================
set -euo pipefail

OUTDIR="."
while [ $# -gt 0 ]; do
    case "$1" in
        --outdir)    [ -n "${2:-}" ] || { echo "[mkdeb] --outdir 缺少目录"; exit 1; }
                     OUTDIR="$2"; shift 2 ;;
        --outdir=*)  OUTDIR="${1#*=}"; shift ;;
        -h|--help)   sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)           echo "[mkdeb] 未知参数: $1" >&2; exit 1 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || { echo "[mkdeb] 需要 root 运行 (chroot 内直接跑即可)"; exit 1; }
command -v dpkg-deb >/dev/null || { echo "[mkdeb] 缺少 dpkg-deb (装 dpkg-dev)"; exit 1; }
command -v dpkg-shlibdeps >/dev/null || { echo "[mkdeb] 缺少 dpkg-shlibdeps (装 devscripts)"; exit 1; }

ARCH="$(dpkg --print-architecture)"
# dpkg Version 的 upstream 段必须数字开头: mpv 报 "v0.41.0-dev-gXXXX-dirty"、
# ffmpeg 报 "n7.1.1-dirty", 须剥掉 v/n 前缀与 -dev/-dirty 后缀 (run 52467815718 实证)
MPV_VER="$(/usr/local/bin/mpv --version 2>/dev/null | head -1 | awk '{print $2}' | sed 's/^v//' | cut -d- -f1)"
[ -n "$MPV_VER" ] || { echo "[mkdeb] 读不到 /usr/local/bin/mpv 版本 —— 栈还没编译安装?"; exit 1; }
FF_VER="$(/usr/local/bin/ffmpeg -hide_banner -version 2>/dev/null | head -1 | awk '{print $3}' | sed 's/^n//' | cut -d- -f1)"
VER="${MPV_VER}+rkmpp.ff${FF_VER:-0}.$(date +%Y%m%d)"
PKG="rkmpp-stack_${VER}_${ARCH}.deb"

STAGE="$(mktemp -d /tmp/rkmpp-mkdeb.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT

# --- 必需文件 (缺任何一个说明栈不完整, 拒绝出包) -------------------------------
REQ_FILES=(
    /usr/local/bin/mpv
    /usr/local/bin/ffmpeg
    /usr/local/bin/ffprobe
    /usr/local/bin/mpv-desktop
    /usr/local/lib/ffmpeg-rkmpp
    /usr/local/share/rkmpp-stack
    /usr/local/etc/mpv
    /etc/mpv/mpv.conf
    /etc/ld.so.conf.d/99-ffmpeg-rockchip.conf
    /etc/udev/rules.d/99-mpp.rules
    /usr/share/applications/mpv.desktop
    /usr/share/icons/hicolor/scalable/apps/rkmpp-mpv.svg
)
missing=0
for f in "${REQ_FILES[@]}"; do
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then
        echo "[mkdeb] 缺必需文件: $f" >&2
        missing=1
    fi
done
[ "$missing" -eq 0 ] || { echo "[mkdeb] 栈不完整, 拒绝出包"; exit 1; }

copy_into() {
    local f dest_dir
    for f in "$@"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        dest_dir="$STAGE$(dirname "$f")"
        mkdir -p "$dest_dir"
        cp -a "$f" "$dest_dir/"
    done
}

copy_into "${REQ_FILES[@]}"

# --- 可选文件 (存在即带上, 不存在不算错) ---------------------------------------
shopt -s nullglob
copy_into /usr/local/lib/librockchip_mpp.so* \
          /usr/local/lib/librga.so* \
          /usr/local/lib/libmpv.so* \
          /usr/local/lib/pkgconfig/rockchip_mpp.pc \
          /usr/local/lib/pkgconfig/librga.pc \
          /usr/local/share/doc/rkmpp-stack 2>/dev/null || true
shopt -u nullglob

# --- DEBIAN 元数据 -------------------------------------------------------------
mkdir -p "$STAGE/DEBIAN" "$STAGE/debian"

# dpkg-shlibdeps 从工作目录的 debian/control 认二进制包名 (排除自依赖),
# 缺这个文件直接 "cannot read debian/control" 报错 (run 52466605918 实证)
cat > "$STAGE/debian/control" <<EOF
Source: rkmpp-stack
Build-Version: $VER

Package: rkmpp-stack
Architecture: $ARCH
EOF

# 包内自带库登记为 shlibs, 让 dpkg-shlibdeps 把 rpath 引到的自有依赖识别为包内提供
{
    for so in "$STAGE"/usr/local/lib/ffmpeg-rkmpp/lib*.so.* \
              "$STAGE"/usr/local/lib/librockchip_mpp.so.* \
              "$STAGE"/usr/local/lib/librga.so.* \
              "$STAGE"/usr/local/lib/libmpv.so.*; do
        [ -e "$so" ] || continue
        base="$(basename "$so")"
        name="${base%%.so.*}"
        soname="${base#*.so.}"
        echo "$name $soname rkmpp-stack (>= $VER)"
    done
} | sort -u > "$STAGE/debian/shlibs.local"

# 必须在 $STAGE 内运行: debian/shlibs.local 与 debian/control 都按 cwd 相对定位,
# -l 只是库搜索目录 (之前误把文件路径传给 -l).
# 另外手工 dpkg-deb --build 不会像 dpkg-buildpackage 那样展开 ${shlibs:Depends},
# 所以要读回 substvars 自己填进 DEBIAN/control。
( cd "$STAGE" && dpkg-shlibdeps -Tdebian/substvars \
    -l"/usr/local/lib:/usr/local/lib/ffmpeg-rkmpp" \
    /usr/local/bin/mpv /usr/local/bin/ffmpeg /usr/local/bin/ffprobe ) \
  || { echo "[mkdeb] dpkg-shlibdeps 失败 (装 devscripts 并在目标发行版 chroot 内运行)"; exit 1; }
# 剔除指向本包自身的依赖 (shlibs.local 登记的包内自带库会漏进来)
SHLIBS_DEPS="$(sed -n 's/^shlibs:Depends=//p' "$STAGE/debian/substvars" 2>/dev/null \
    | tr ',' '\n' | sed 's/^[[:space:]]*//' | grep -vE '^rkmpp-stack ' | paste -sd, - | sed 's/,/, /g' || true)"
echo "[mkdeb] shlibs Depends: ${SHLIBS_DEPS:-<空>}"

. /etc/os-release 2>/dev/null || true
{
    echo "Package: rkmpp-stack"
    echo "Version: $VER"
    echo "Architecture: $ARCH"
    echo "Maintainer: deepin25 rockchip build pipeline <localhost>"
    [ -n "$SHLIBS_DEPS" ] && echo "Depends: $SHLIBS_DEPS"
    echo "Built-Distro: ${VERSION_CODENAME:-${UBUNTU_CODENAME:-unknown}}"
    cat <<EOF
Description: RK35xx RKMPP hardware decoding stack (mpv + ffmpeg-rockchip + mpp + rga)
 自编译的 RK35xx X11 硬解栈: mpv $MPV_VER (rkmpp 后端补丁) +
 ffmpeg-rockchip (隔离于 /usr/local/lib/ffmpeg-rkmpp) + jellyfin mpp/rga 库,
 含 /etc/mpv/mpv.conf、udev 规则与桌面菜单项。
 本包绑定构建时的发行版与架构, 换档请在目标 chroot 重编。
EOF
} > "$STAGE/DEBIAN/control"

cat > "$STAGE/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
ldconfig 2>/dev/null || true
if command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
fi
exit 0
EOF
cat > "$STAGE/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
ldconfig 2>/dev/null || true
exit 0
EOF
chmod 755 "$STAGE/DEBIAN/postinst" "$STAGE/DEBIAN/postrm"

# --- 出包 ----------------------------------------------------------------------
mkdir -p "$OUTDIR"
dpkg-deb --root-owner-group --build "$STAGE" "$OUTDIR/$PKG"
( cd "$OUTDIR" && sha256sum "$PKG" > "$PKG.sha256" )

echo "[mkdeb] 完成: $OUTDIR/$PKG ($(du -h "$OUTDIR/$PKG" | cut -f1))"
