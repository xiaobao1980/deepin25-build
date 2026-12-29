#!/usr/bin/env bash
#===============================================================================
# build-kernel-uboot-local.sh —— 在构建机本地编译 Armbian 内核 / u-boot deb
#
# 与 .github/workflows/{build-kernel,build-uboot}.yml 同一套口径, 区别只是
# 跑在自己的构建机上 (Armbian 交叉编译在 x86_64 宿主原生进行, 不走 qemu,
# 编内核约 30-60 分钟, u-boot 约 10-30 分钟, 远快于镜像流水线)。
#
# 产物 → 自动调 debs/import-from-armbian.sh 归档进 debs/<board-id>/,
# 之后主构建脚本 step 3 / step 12 直接可用。
#
# 用法 (在仓库根目录):
#   sudo ./scripts/build-kernel-uboot-local.sh --board cm3588-nas          # 内核+u-boot 全编
#   sudo ./scripts/build-kernel-uboot-local.sh --board h96-m9 --target uboot
#   sudo ./scripts/build-kernel-uboot-local.sh --board cm3588-nas --target kernel-dtb   # 只重编 dtb
#   ./scripts/build-kernel-uboot-local.sh --list                           # 可构建板卡
#
# 选项:
#   --target all|kernel|kernel-dtb|uboot   编译目标 (默认 all = kernel + uboot)
#   --branch auto|vendor|edge|current      内核分支 (默认 auto: vendor 优先)
#   --ignore-cache                         禁用 armbian 构件缓存, 从源码重编
#   --no-import                            只编译, 不跑 import-from-armbian.sh
#   --armbian-dir DIR                      Armbian 源码树 (默认自动探测 ~/armbian-build 等常见路径)
#   --force / --keep-old / --no-link       透传给 import-from-armbian.sh
#
# 可选补丁: 存在 boards/userpatches/<board-id>/ 时整棵拷入
#   <armbian>/userpatches/boards/<BOARDFAMILY>/<board-id>/ (与 workflow 同步逻辑一致);
#   不存在则纯上游构建。改了补丁建议配 --ignore-cache。
#
# 依赖: armbian 源码树已 bootstrap 过 (首次 compile.sh 会自动装宿主依赖, 需要网)。
#===============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARMBIAN_DIR="${ARMBIAN_DIR:-}"
BOARD=""
TARGET="all"
IN_BRANCH="auto"
IGNORE_CACHE=0
NO_IMPORT=0
IMPORT_ARGS=()

c_info() { printf '\033[46;30m [kub] %s \033[0m\n' "$*"; }
c_warn() { printf '\033[43;30m [warn] %s \033[0m\n' "$*"; }
die()    { printf '\033[41;37m [ERROR] %s \033[0m\n' "$*" >&2; exit 1; }

usage() { awk 'NR==1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --board)       [ -n "${2:-}" ] || die "--board 缺少板卡 ID"; BOARD="$2"; shift 2 ;;
        --board=*)     BOARD="${1#*=}"; shift ;;
        --target)      [ -n "${2:-}" ] || die "--target 缺少值"; TARGET="$2"; shift 2 ;;
        --target=*)    TARGET="${1#*=}"; shift ;;
        --branch)      [ -n "${2:-}" ] || die "--branch 缺少值"; IN_BRANCH="$2"; shift 2 ;;
        --branch=*)    IN_BRANCH="${1#*=}"; shift ;;
        --ignore-cache) IGNORE_CACHE=1; shift ;;
        --no-import)   NO_IMPORT=1; shift ;;
        --armbian-dir) [ -n "${2:-}" ] || die "--armbian-dir 缺少路径"; ARMBIAN_DIR="$2"; shift 2 ;;
        --armbian-dir=*) ARMBIAN_DIR="${1#*=}"; shift ;;
        --force)       IMPORT_ARGS+=(--force); shift ;;
        --keep-old)    IMPORT_ARGS+=(--keep-old); shift ;;
        --no-link)     IMPORT_ARGS+=(--no-link); shift ;;
        --list)
            column -t -s$'\t' <(awk -F'\t' 'NR>1 && $1!="" {print $1, $2, $3}' "$REPO_ROOT/boards/index.tsv")
            exit 0 ;;
        -h|--help)     usage; exit 0 ;;
        *)             die "未知参数: $1 (--help 看用法)" ;;
    esac
done

[ -n "$BOARD" ] || die "必须 --board <board-id> (--list 看可选板卡)"
case "$TARGET" in all|kernel|kernel-dtb|uboot) ;; *) die "--target 只能是 all|kernel|kernel-dtb|uboot (收到: $TARGET)" ;; esac
INDEX="$REPO_ROOT/boards/index.tsv"
[ -r "$INDEX" ] || die "缺少 $INDEX"

#--- 1. 解析板卡声明 (只 grep 白名单 KEY, 绝不 source .board) ------------------
BF="$(awk -F'\t' -v b="$BOARD" 'NR>1 && $1==b {print $8; exit}' "$INDEX")"
{ [ -n "$BF" ] && [ -r "$REPO_ROOT/boards/$BF" ]; } || die "板卡 '$BOARD' 不在 index.tsv 或 .board 不可读 (--list 看清单)"
BOARD_FILE="$REPO_ROOT/boards/$BF"
FAMILY="$(sed -n 's/^BOARDFAMILY="\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' "$BOARD_FILE" | head -1)"
KT="$(sed -n 's/^KERNEL_TARGET="\([^"]*\)".*/\1/p' "$BOARD_FILE" | head -1 | tr ',' ' ')"
[ -n "$FAMILY" ] || die "$BF 缺 BOARDFAMILY"
[ -n "$KT" ]     || die "$BF 缺 KERNEL_TARGET, 无法确定内核分支"

# 分支: auto = vendor 优先 (镜像实际烘的是 vendor deb), 否则取首分支; 强制值必须在列表里
if [ "$IN_BRANCH" = "auto" ]; then
    if printf '%s\n' ${KT} | grep -Fxq vendor; then BRANCH=vendor
    else BRANCH="$(printf '%s' "$KT" | awk '{print $1}')"; fi
else
    printf '%s\n' ${KT} | grep -Fxq "$IN_BRANCH" || die "板卡 $BOARD 不支持分支 '$IN_BRANCH' (KERNEL_TARGET=\"$KT\")"
    BRANCH="$IN_BRANCH"
fi
c_info "板卡 $BOARD: FAMILY=$FAMILY BRANCH=$BRANCH (KERNEL_TARGET=\"$KT\", 声明文件 $BF)"

#--- 2. Armbian 源码树检查 (未指定时按常见位置自动探测) --------------------------
if [ -z "$ARMBIAN_DIR" ]; then
    for _d in "$HOME/armbian-build" /home/xiaobao/armbian-build /home/xiaobao/U24/armbian-build \
              "$REPO_ROOT/../armbian-build" ./armbian-build; do
        [ -x "$_d/compile.sh" ] && { ARMBIAN_DIR="$_d"; break; }
    done
fi
if [ -z "$ARMBIAN_DIR" ] || [ ! -x "$ARMBIAN_DIR/compile.sh" ]; then
    die "找不到 armbian 源码树 (--armbian-dir / ARMBIAN_DIR / 常见路径均未命中)。首次使用请克隆到与本仓库平级的独立目录: git clone --depth=1 https://github.com/armbian/build ~/armbian-build"
fi
c_info "armbian 树: $ARMBIAN_DIR"

#--- 3. 注入本板可选补丁 (与 workflow 同步逻辑逐字对齐) ------------------------
if [ -d "$REPO_ROOT/boards/userpatches/$BOARD" ]; then
    DEST="$ARMBIAN_DIR/userpatches/boards/$FAMILY/$BOARD"
    mkdir -p "$DEST"
    cp -a "$REPO_ROOT/boards/userpatches/$BOARD/." "$DEST/"
    c_info "已注入 userpatches: boards/userpatches/$BOARD → $DEST"
    find "$DEST" -type f | head -20 | sed 's/^/    /'
else
    c_info "无 boards/userpatches/$BOARD/, 纯上游构建"
fi

#--- 4. 编译 (root 由 compile.sh 自身要求; 非 root 提前给中文根因) --------------
[ "$(id -u)" -eq 0 ] || die "armbian compile.sh 需要 root, 请用 sudo 运行"

LOG_DIR="$REPO_ROOT/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/kub-$(printf '%s' "$TARGET" | tr ',' '-')-$BOARD-$(date +%Y%m%d-%H%M%S).log"
touch "$LOG_FILE"; chown "${SUDO_UID:-$(id -u)}:${SUDO_GID:-$(id -g)}" "$LOG_FILE" 2>/dev/null || true
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1
c_info "日志: $LOG_FILE"

EXTRA_ARGS=()
[ "$IGNORE_CACHE" = "1" ] && EXTRA_ARGS+=(ARTIFACT_IGNORE_CACHE=yes)

run_armbian() {
    local cli_target="$1"
    c_info "===== 开始 compile.sh ${cli_target} (BOARD=$BOARD BRANCH=$BRANCH) ====="
    ( cd "$ARMBIAN_DIR" && ./compile.sh \
        BOARD="$BOARD" \
        BRANCH="$BRANCH" \
        BUILD_DESKTOP=no \
        KERNEL_CONFIGURE=no \
        KERNEL_BTF=no \
        EXPERT=yes \
        SHARE_LOG=yes \
        DOWNLOAD_MIRROR=china \
        "${EXTRA_ARGS[@]}" \
        "${cli_target}" )
    c_info "===== 完成 ${cli_target} ====="
}

case "$TARGET" in
    all)        run_armbian kernel; run_armbian uboot ;;
    kernel)     run_armbian kernel ;;
    kernel-dtb) run_armbian kernel-dtb ;;
    uboot)      run_armbian uboot ;;
esac

#--- 5. 核验产物清单 -----------------------------------------------------------
OUT_DEBS="$ARMBIAN_DIR/output/debs"
[ -d "$OUT_DEBS" ] || die "编译成功但找不到 $OUT_DEBS"
echo "=== output/debs 中的相关产物 ==="
find "$OUT_DEBS" -name '*.deb' \( -name 'linux-image-*' -o -name 'linux-dtb-*' -o -name 'linux-headers-*' -o -name "linux-u-boot-*" \) -printf '%9s  %p\n' 2>/dev/null | sort -k2 | tail -20 \
  || ls -lh "$OUT_DEBS"/*/*.deb 2>/dev/null | tail -20
if [ "$TARGET" != "uboot" ]; then
    ls "$OUT_DEBS"/kernel/*/linux-image-*.deb "$OUT_DEBS"/linux-image-*.deb 2>/dev/null | grep -q . \
        || c_warn "没见着 linux-image deb (kernel 模式应产出); 若报 'no linux-image' 且缓存复用成功, 检查 armbian 输出目录是否被清过"
fi
if [ "$TARGET" != "kernel" ] && [ "$TARGET" != "kernel-dtb" ]; then
    find "$OUT_DEBS" -name "linux-u-boot-*${BOARD}*" 2>/dev/null | grep -q . \
        || c_warn "没见着 linux-u-boot-${BOARD}* deb, import 会失败"
fi

#--- 6. 归档进 debs/<board>/ ----------------------------------------------------
if [ "$NO_IMPORT" = "1" ]; then
    c_info "--no-import: 跳过归档。之后手动跑: ./debs/import-from-armbian.sh $BOARD --armbian-out $OUT_DEBS"
else
    c_info "归档: import-from-armbian.sh $BOARD --armbian-out $OUT_DEBS ${IMPORT_ARGS[*]:-}"
    "$REPO_ROOT/debs/import-from-armbian.sh" "$BOARD" --armbian-out "$OUT_DEBS" ${IMPORT_ARGS[@]+"${IMPORT_ARGS[@]}"}
    echo
    c_info "完成。debs/$BOARD/ 现状:"
    ls -lh "$REPO_ROOT/debs/$BOARD/" | sed 's/^/    /'
    c_info "下一步: sudo ./deepin-rockchip-installer-build.sh --board $BOARD 3 4 5  (单板) 或 --board $BOARD 12 (母本路线)"
fi
