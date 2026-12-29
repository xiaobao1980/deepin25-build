#!/usr/bin/env bash
#===============================================================================
# import-from-armbian.sh —— 从 Armbian 编译输出导入板卡内核/u-boot deb
#
# 按板卡名称归档: debs/<board-id>/  (4 个包, 构建脚本按 BOARD_ID 自动调用)
#   linux-image-*   内核
#   linux-dtb-*     设备树 (内含全部板卡的 dtb, 构建时再精简)
#   linux-headers-* 内核头
#   linux-u-boot-<board>[-vendor]_*   u-boot (板卡独有, 不可混用)
#
# 三件套必须同一次内核构建 (文件名 __ 后的版本串完全一致), 否则 dtb/模块错配。
# 本脚本按 mtime 从新到旧挑**第一组配齐的三件套**, 不会把不同构建的包混在一起。
#
# 用法:
#   ./debs/import-from-armbian.sh h96-m9
#   ./debs/import-from-armbian.sh cm3588-nas --armbian-out /path/to/build/output/debs
#   ./debs/import-from-armbian.sh --list              # 列出可导入的板卡
#   ./debs/import-from-armbian.sh h96-m9 --force      # 覆盖同名包
#   ./debs/import-from-armbian.sh h96-m9 --keep-old   # 保留旧版本包
#   ./debs/import-from-armbian.sh h96-m9 --no-link    # 不硬链接复用, 强制真拷贝
#===============================================================================
set -euo pipefail

DEBS_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ARMBIAN_OUT="${ARMBIAN_OUT:-/home/xiaobao/U24/build/output/debs}"
BOARD=""
UBOOT_PKG=""
KERNEL_ID=""
FORCE=0
KEEP_OLD=0
NO_LINK=0
LIST=0

c_info() { printf '\033[46;30m [import] %s \033[0m\n' "$*"; }
c_warn() { printf '\033[43;30m [warn] %s \033[0m\n' "$*"; }
c_err()  { printf '\033[41;37m [ERROR] %s \033[0m\n' "$*" >&2; }

usage() {
    awk 'NR==1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

die() { c_err "$*"; exit 1; }

# 文件名里的内核版本串: linux-image-vendor-rk35xx_26.11.0-trunk_arm64__<KID>.deb
pkg_kid() {
    local b
    b=$(basename "$1" .deb)
    case "$b" in
        *__*) printf '%s' "${b#*__}" ;;
        *)    printf '%s' "" ;;
    esac
}

# 挑一组完整的三件套 (image + dtb + headers 同 KID)
pick_kernel_set() {
    local f kid dtb hdr
    while IFS= read -r f; do
        [ -n "$f" ] && [ -f "$f" ] || continue
        kid=$(pkg_kid "$f")
        [ -n "$kid" ] || continue
        if [ -n "$KERNEL_ID" ] && [ "$kid" != "$KERNEL_ID" ]; then continue; fi
        dtb=$(ls "$ARMBIAN_OUT"/linux-dtb-*__"$kid".deb 2>/dev/null | head -1 || true)
        hdr=$(ls "$ARMBIAN_OUT"/linux-headers-*__"$kid".deb 2>/dev/null | head -1 || true)
        if [ -n "$dtb" ] && [ -n "$hdr" ]; then
            K_IMAGE="$f"; K_DTB="$dtb"; K_HDR="$hdr"; K_KID="$kid"
            return 0
        fi
        c_warn "跳过不完整的一组: $(basename "$f") (dtb=$([ -n "$dtb" ] && echo 有 || echo 缺), headers=$([ -n "$hdr" ] && echo 有 || echo 缺))"
    done < <(ls -t "$ARMBIAN_OUT"/linux-image-*.deb 2>/dev/null || true)
    return 1
}

# 挑该板卡的 u-boot 包: <board>-vendor 优先, 再裸 <board>, 再 UBOOT_PKG
pick_uboot() {
    local b="$1" f pat
    if [ -n "$UBOOT_PKG" ]; then
        f=$(ls -t "$ARMBIAN_OUT/${UBOOT_PKG}"_*.deb 2>/dev/null | head -1 || true)
        [ -n "$f" ] && { U_DEB="$f"; return 0; }
        c_warn "指定的 UBOOT_PKG=$UBOOT_PKG 在 $ARMBIAN_OUT 下不存在"
    fi
    for pat in "linux-u-boot-${b}-vendor" "linux-u-boot-${b}"; do
        f=$(ls -t "$ARMBIAN_OUT/${pat}"_*.deb 2>/dev/null | head -1 || true)
        [ -n "$f" ] && { U_DEB="$f"; return 0; }
    done
    return 1
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        printf 'n/a'
    fi
}

size_of() { wc -c < "$1" | tr -d ' '; }

# 拷贝到板卡目录; 若别的板卡目录已有同名同大小文件, 直接硬链接复用 (省空间)。
# 同一内核版本被多块板卡共用时, 三件套 (~515MB) 只占一份磁盘; 构建读的是普通文件路径。
link_or_copy() {
    local src="$1" dest="$2" base other d
    base=$(basename "$src")
    if [ "$NO_LINK" -eq 0 ]; then
        for other in "$DEBS_ROOT"/*/"$base"; do
            [ -f "$other" ] || continue
            d=$(dirname "$other")
            [ "$d" = "$(dirname "$dest")" ] && continue
            if [ "$(size_of "$other")" = "$(size_of "$src")" ] && ln -f "$other" "$dest" 2>/dev/null; then
                c_info "硬链接复用 $(basename "$d")/$base (同版本, 省 $(human "$(size_of "$src")"))"
                return 0
            fi
        done
    fi
    cp -f "$src" "$dest"
}

human() {
    awk -v b="$1" 'BEGIN{ split("B KB MB GB TB",u," "); i=1;
        while (b>=1024 && i<5) { b/=1024; i++ } printf "%.0f%s", b, u[i] }'
}

list_boards() {
    [ -d "$ARMBIAN_OUT" ] || die "Armbian 输出目录不存在: $ARMBIAN_OUT"
    echo "Armbian 输出: $ARMBIAN_OUT"
    echo
    printf '%-24s %-58s %s\n' "BOARD" "最新 U-BOOT 包" "导入状态"
    _seen=" "
    ls -t "$ARMBIAN_OUT"/linux-u-boot-*.deb 2>/dev/null | while IFS= read -r f; do
        b=$(basename "$f" .deb)
        b=${b#linux-u-boot-}
        b=${b%%_*}
        b=${b%-vendor}
        # 同一板卡有多个 u-boot 版本时只显示最新的一个
        case "$_seen" in *" $b "*) continue ;; esac
        _seen="$_seen$b "
        if [ -d "$DEBS_ROOT/$b" ] && ls "$DEBS_ROOT/$b"/*.deb >/dev/null 2>&1; then
            st="已归档 $(ls "$DEBS_ROOT/$b"/*.deb 2>/dev/null | wc -l | tr -d ' ') 个"
        else
            st="-"
        fi
        printf '%-24s %-58s %s\n' "$b" "$(basename "$f")" "$st"
    done
    echo
    echo "导入: $0 <board>   例: $0 h96-m9"
}

#------------------------------- 参数解析 -------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --armbian-out)  [ -n "${2:-}" ] || die "--armbian-out 缺少目录"; ARMBIAN_OUT="$2"; shift 2 ;;
        --armbian-out=*) ARMBIAN_OUT="${1#*=}"; shift ;;
        --uboot-pkg)    [ -n "${2:-}" ] || die "--uboot-pkg 缺少包名前缀"; UBOOT_PKG="$2"; shift 2 ;;
        --uboot-pkg=*)  UBOOT_PKG="${1#*=}"; shift ;;
        --kernel-id)    [ -n "${2:-}" ] || die "--kernel-id 缺少版本串"; KERNEL_ID="$2"; shift 2 ;;
        --kernel-id=*)  KERNEL_ID="${1#*=}"; shift ;;
        --force|-f)     FORCE=1; shift ;;
        --keep-old)     KEEP_OLD=1; shift ;;
        --no-link)      NO_LINK=1; shift ;;
        --list|-l)      LIST=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        -*)             die "未知参数: $1 (--help 看用法)" ;;
        *)              if [ -z "$BOARD" ]; then BOARD="$1"; else die "多余参数: $1"; fi; shift ;;
    esac
done

if [ "$LIST" -eq 1 ]; then list_boards; exit 0; fi
[ -n "$BOARD" ] || { usage; exit 1; }
[ -d "$ARMBIAN_OUT" ] || die "Armbian 输出目录不存在: $ARMBIAN_OUT"

c_info "板卡: $BOARD"
c_info "来源: $ARMBIAN_OUT"

K_IMAGE=""; K_DTB=""; K_HDR=""; K_KID=""; U_DEB=""
pick_kernel_set || die "在 $ARMBIAN_OUT 找不到配齐 image+dtb+headers 的内核组 (可用 --kernel-id 指定版本串)"
pick_uboot "$BOARD" || die "在 $ARMBIAN_OUT 找不到 u-boot 包: linux-u-boot-${BOARD}[-vendor]_*.deb (可用 --uboot-pkg 指定)"

DEST="$DEBS_ROOT/$BOARD"
mkdir -p "$DEST"

# 旧版本包清理: 目标目录里不属于本次 4 个包的 *.deb 移到 .old/
if [ "$KEEP_OLD" -eq 0 ]; then
    mkdir -p "$DEST/.old"
    for f in "$DEST"/*.deb; do
        [ -e "$f" ] || continue
        case "$(basename "$f")" in
            "$(basename "$K_IMAGE")"|"$(basename "$K_DTB")"|"$(basename "$K_HDR")"|"$(basename "$U_DEB")") ;;
            *) mv -f "$f" "$DEST/.old/" && c_warn "旧包归档: $(basename "$f") → $BOARD/.old/" ;;
        esac
    done
fi

c_info "内核版本串: $K_KID"
copied=0; skipped=0
for src in "$K_IMAGE" "$K_DTB" "$K_HDR" "$U_DEB"; do
    base=$(basename "$src")
    if [ -f "$DEST/$base" ] && [ "$FORCE" -eq 0 ]; then
        c_info "已存在, 跳过: $base"
        skipped=$((skipped+1)); continue
    fi
    link_or_copy "$src" "$DEST/$base"
    c_info "归档 $(human "$(size_of "$src")"): $base"
    copied=$((copied+1))
done

# MANIFEST: 记录来源与校验和, 便于日后核对镜像里装的是哪套包
MAN="$DEST/MANIFEST.txt"
{
    echo "# board          : $BOARD"
    echo "# imported       : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "# armbian output : $ARMBIAN_OUT"
    echo "# kernel id      : $K_KID"
    echo "# u-boot pkg     : $(basename "$U_DEB")"
    echo "#"
    echo "# sha256                                                            size        file"
    for src in "$K_IMAGE" "$K_DTB" "$K_HDR" "$U_DEB"; do
        base=$(basename "$src")
        [ -f "$DEST/$base" ] || continue
        printf '%s  %10s  %s\n' "$(sha256_of "$DEST/$base")" "$(size_of "$DEST/$base")" "$base"
    done
} > "$MAN"

echo
c_info "归档完成: $DEST  (新拷 $copied, 跳过 $skipped)"
ls -la "$DEST"/*.deb | awk '{ printf "    %10s  %s\n", $5, $9 }'
echo
echo "构建时自动生效:"
echo "    cd $(cd "$DEBS_ROOT/.." && pwd)"
echo "    sudo BOARD_ID=$BOARD ./deepin-rockchip-installer-build.sh 3 4 5"
