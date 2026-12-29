#!/usr/bin/env bash
#===============================================================================
# boards/import-armbian-boards.sh — 从 Armbian 上游板卡定义批量生成 deepin 板卡文件
#
# 数据源: <armbian>/config/boards/*.csc|*.conf
#         (https://github.com/armbian/build/tree/main/config/boards)
# 输出:   boards/<soc>/<board-id>.board   每个板卡一个文件, 字段与 Armbian 对齐
#         boards/index.tsv                列表缓存, 供 --list-boards 使用
#
# 用法:
#   ./boards/import-armbian-boards.sh /path/to/armbian/build
#   ./boards/import-armbian-boards.sh --force /path/to/armbian/build   # 覆盖已存在文件
#   ./boards/import-armbian-boards.sh --soc rk3588,rk3576 /path/to/armbian/build
#   ./boards/import-armbian-boards.sh --dry-run /path/to/armbian/build
#
# 设计要点:
#   1. 只 grep 白名单 KEY="value", **不 source** 上游 .csc —— 里面是 bash 函数,
#      source 需要 Armbian 的 display_alert 等运行时, 而且是任意代码执行。
#   2. 默认**不覆盖**已有 .board: 你在文件里手改的 SERIAL_CONSOLE / APPEND_EXTRA
#      等参数不会被上游同步冲掉。要重置某个板卡用 --force 或删掉该文件。
#   3. SOC 归一化: rk3588s 归入 rk3588 目录 (同族, 只是封装差异)。
#===============================================================================
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FORCE=0
DRY_RUN=0
SOC_FILTER=""
ARMBIAN_DIR=""

usage() {
    sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --force)    FORCE=1 ;;
        --dry-run)  DRY_RUN=1 ;;
        --soc)      SOC_FILTER="${2:-}"; shift ;;
        -h|--help)  usage 0 ;;
        -*)         echo "未知选项: $1" >&2; usage 1 ;;
        *)          ARMBIAN_DIR="$1" ;;
    esac
    shift
done

[ -n "$ARMBIAN_DIR" ] || { echo "缺少 armbian 源码目录" >&2; usage 1; }
BOARDS_SRC="$ARMBIAN_DIR/config/boards"
[ -d "$BOARDS_SRC" ] || { echo "找不到 $BOARDS_SRC" >&2; exit 1; }

# 上游版本, 写进生成文件头部便于追溯
ARMBIAN_REV=$(git -C "$ARMBIAN_DIR" log -1 --format='%h %ad' --date=short 2>/dev/null || echo "unknown")
NOW=$(date '+%Y-%m-%d %H:%M')

# 只取这些字段; 其余 (函数定义/私有变量) 一律忽略
KEYS="BOARD_NAME BOARD_VENDOR BOARDFAMILY BOOT_SOC BOOTCONFIG BOOT_FDT_FILE BOOT_SCENARIO IMAGE_PARTITION_TABLE KERNEL_TARGET"

# 取值: 只认行首 KEY="...", 去掉引号与行尾注释
get_val() {
    local f="$1" k="$2"
    awk -v k="$k" '
        index($0, k "=") == 1 {
            sub("^" k "=", "")
            gsub(/^"|"[ \t]*(#.*)?$/, "")
            sub(/[ \t]+#.*$/, "")
            print; exit
        }' "$f"
}

# SOC 归一化: BOOT_SOC → BOOT_FDT_FILE → BOARDFAMILY → BOOTCONFIG
derive_soc() {
    local soc fdt fam bc
    soc=$(get_val "$1" BOOT_SOC); fdt=$(get_val "$1" BOOT_FDT_FILE)
    fam=$(get_val "$1" BOARDFAMILY); bc=$(get_val "$1" BOOTCONFIG)
    if [ -z "$soc" ]; then soc=$(printf '%s' "$fdt" | grep -oE 'rk35[0-9]{2}[a-z]?' | head -1 || true); fi
    if [ -z "$soc" ]; then soc=$(printf '%s' "$bc"  | grep -oE 'rk35[0-9]{2}[a-z]?' | head -1 || true); fi
    if [ -z "$soc" ]; then soc=$(printf '%s' "$fam" | grep -oE 'rk35[0-9]{2}[a-z]?' | head -1 || true); fi
    case "$soc" in
        rk3588s) soc="rk3588" ;;   # 同族, 合并目录
        rk3566|rk3568|rk3576|rk3588|rk3528|rk3562) : ;;
        *) soc="" ;;
    esac
    printf '%s' "$soc"
}

# BOOT_SCENARIO → u-boot 打包形态
#   spl-blobs              : U-Boot 自己输出 idbloader + u-boot.itb (老 BSP)
#   tpl-blob-atf-mainline  : binman 合成单个 u-boot-rockchip.bin (mainline)
scenario_to_uboot_form() {
    case "${1:-}" in
        spl-blobs)              echo "spl" ;;
        tpl-blob-atf-mainline)  echo "single" ;;
        *)                      echo "" ;;
    esac
}

# 调试串口默认值: rk3588/rk3576/rk3568/rk3566 绝大多数是 ttyS2@1500000
default_console() { echo "ttyS2,1500000n8"; }

mkdir -p "$SCRIPT_DIR"
IDX="$SCRIPT_DIR/index.tsv"
IDX_TMP=$(mktemp)
trap 'rm -f "$IDX_TMP"' EXIT
printf 'board_id\tsoc\tname\tvendor\tbootconfig\tdtb\tuboot_form\tfile\n' > "$IDX_TMP"

n_new=0; n_skip=0; n_total=0
for f in "$BOARDS_SRC"/*.csc "$BOARDS_SRC"/*.conf; do
    [ -f "$f" ] || continue
    soc=$(derive_soc "$f")
    [ -n "$soc" ] || continue
    if [ -n "$SOC_FILTER" ] && ! printf ',%s,' "$SOC_FILTER" | grep -q ",$soc,"; then
        continue
    fi

    id=$(basename "$f"); id="${id%.csc}"; id="${id%.conf}"
    name=$(get_val "$f" BOARD_NAME)
    vendor=$(get_val "$f" BOARD_VENDOR)
    fam=$(get_val "$f" BOARDFAMILY)
    bc=$(get_val "$f" BOOTCONFIG)
    dtb=$(get_val "$f" BOOT_FDT_FILE)
    scen=$(get_val "$f" BOOT_SCENARIO)
    ptab=$(get_val "$f" IMAGE_PARTITION_TABLE)
    ktgt=$(get_val "$f" KERNEL_TARGET)
    uform=$(scenario_to_uboot_form "$scen")
    outdir="$SCRIPT_DIR/$soc"
    out="$outdir/$id.board"
    n_total=$((n_total+1))

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$id" "$soc" "$name" "$vendor" "$bc" "$dtb" "$uform" "$soc/$id.board" >> "$IDX_TMP"

    if [ -f "$out" ] && [ "$FORCE" -eq 0 ]; then
        n_skip=$((n_skip+1)); continue
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "  [dry-run] would write $soc/$id.board"
        n_new=$((n_new+1)); continue
    fi

    mkdir -p "$outdir"
    {
        echo "#==============================================================================="
        echo "# $id — $name"
        echo "# 自动生成: boards/import-armbian-boards.sh"
        echo "# 来源: armbian/build config/boards/$(basename "$f") @ $ARMBIAN_REV"
        echo "# 生成时间: $NOW"
        echo "#"
        echo "# 只解析 KEY=\"value\" 行; 手改 SERIAL_CONSOLE / APPEND_EXTRA / GPU_DTBO 等"
        echo "# 参数不会被下次导入覆盖 (要重置用 --force)。"
        echo "#==============================================================================="
        echo
        echo "#--- Armbian 原始字段 ---"
        [ -n "$name" ]  && echo "BOARD_NAME=\"$name\""
        [ -n "$vendor" ] && echo "BOARD_VENDOR=\"$vendor\""
        [ -n "$fam" ]   && echo "BOARDFAMILY=\"$fam\""
        echo "BOOT_SOC=\"$soc\""
        [ -n "$bc" ]    && echo "BOOTCONFIG=\"$bc\""
        [ -n "$scen" ]  && echo "BOOT_SCENARIO=\"$scen\""
        [ -n "$ptab" ]  && echo "IMAGE_PARTITION_TABLE=\"$ptab\""
        [ -n "$ktgt" ]  && echo "KERNEL_TARGET=\"$ktgt\""
        echo
        echo "#--- DTB (构建时严格按此路径匹配, 找不到即报错并列出候选) ---"
        if [ -n "$dtb" ]; then
            echo "BOOT_FDT_FILE=\"$dtb\""
        else
            echo "BOOT_FDT_FILE=\"\"   # 上游未定义, 构建时按板卡 ID 模糊匹配"
        fi
        echo "BOOT_FDT_FILE_ALT=\"\""
        echo
        echo "#--- u-boot ---"
        echo "UBOOT_PKG=\"\"        # 留空=按 packages/boot/linux-u-boot-${id}[-vendor]_*.deb 自动匹配"
        echo "UBOOT_FORM=\"$uform\"  # 由 BOOT_SCENARIO=\"${scen:-}\" 推导; 留空=按 deb 内容自动识别"
        echo
        echo "#--- deepin 构建期参数 ---"
        echo "SERIAL_CONSOLE=\"$(default_console)\""
        echo "APPEND_EXTRA=\"cma=512M\""
        echo "GPU_DTBO=\"\"          # 留空=自动探测 rockchip/overlay/*gpu*.dtbo"
        echo "PART_START_MIB=16"
    } > "$out"
    n_new=$((n_new+1))
done

if [ "$DRY_RUN" -eq 1 ]; then
    echo "dry-run: $n_total 个板卡匹配, 其中 $n_new 个待写入, $n_skip 个已存在"
    exit 0
fi

mv "$IDX_TMP" "$IDX"
trap - EXIT
echo "板卡导入完成: 匹配 $n_total, 新写 $n_new, 跳过(已存在) $n_skip"
echo "索引: $IDX"
echo "目录分布:"
for d in "$SCRIPT_DIR"/rk35*; do
    [ -d "$d" ] || continue
    printf '  %-10s %3d 块\n' "$(basename "$d")" "$(find "$d" -name '*.board' | wc -l)"
done
echo
echo "下一步: sudo ./deepin-rockchip-installer-build.sh --board <board-id> 0"
echo "        sudo ./deepin-rockchip-installer-build.sh --list-boards"
