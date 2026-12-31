#!/bin/bash
#===============================================================================
# deepin-rockchip-installer-build.sh — deepin 25 Rockchip 安装器镜像 最终一键构建
#
# 基于官方 deepin-rockchip 构建链改造 (K2528358037/deepin-rockchip),
# 修复 Ubuntu 24.04 兼容问题, 支持 Armbian 内核/u-boot deb, 产出可烧录整盘镜像。
#
# 内核/u-boot 包按板卡名称归档: debs/<board-id>/  (4 个: image+dtb+headers+u-boot)
# 导入: ./debs/import-from-armbian.sh <board-id>   (从 Armbian 编译输出拷贝)
# 旧布局 packages/boot/ 仍兼容; 构建时按 --board/BOARD_ID 自动选目录。
#
# 用法:
#   sudo ./deepin-rockchip-installer-build.sh                交互菜单 (默认 0 = 完整流程)
#   sudo ./deepin-rockchip-installer-build.sh 0              完整流程 1→2→3→4→5
#   sudo ./deepin-rockchip-installer-build.sh --flavor desktop 1 2 9 10   建桌面版通用母本
#   sudo ./deepin-rockchip-installer-build.sh --board h96-m9 12           从母本出货
#   sudo ./deepin-rockchip-installer-build.sh --help         全部编号与选项
#
#   编号: [1]基础rootfs  [2]桌面DDE+安装器  [3]内核+u-boot  [4]打包ext4  [5]合成整盘
#         [6]=2+3  [7]修复半配置包  [8]清理  [9]rkmpp+mpv硬解栈
#         [10]打包通用母本(无内核)  [11]母本装本板内核  [12]=11+5 一步出货
#   可连写: "1 2 9 10" 等同 "12910" 之外的逐个执行; 也支持旧式 --base --pack ...
#
#   推荐流水线 (一次贵, 之后每板很便宜):
#     ① 一次性:  --flavor desktop 1 2 9 10   → deepin-25-desktop-base.root.ext4
#                --flavor server  1 10       → deepin-25-server-base.root.ext4
#     ② 每块板:  --board <id> 12             → 复制母本 + 装本板内核 + 合成整盘镜像
#
# 依赖: Debian/Ubuntu x86_64 构建机, 8GB+ 内存, 30GB+ 磁盘
#===============================================================================
set -euo pipefail

DIST_NAME="deepin"
DIST_VERSION="crimson"
ARCH="arm64"
BOARD_ID="${BOARD_ID:-${BOARD:-}}"   # 板卡 ID (= boards/<soc>/<id>.board 的文件名); 留空则从 u-boot deb 推断
BOARDS_DIR="./boards"
DEBS_ROOT="${DEBS_ROOT:-./debs}"     # 按板卡名归档的内核/u-boot 包: debs/<BOARD_ID>/
DEB_OVERRIDE_DIR=""                   # step_kernel 设置 → rootfs 的 /packages/boot 只放该板卡的 deb
ROOTFS_EXT4="${ROOTFS_EXT4:-}"        # 第 4 步的输入母本 root.ext4 (多板卡共用一份打包产物时指定)
# ---- 通用母本 (不含内核/u-boot) 相关 ----------------------------------------
FLAVOR="${FLAVOR:-desktop}"            # desktop | server —— 决定通用母本的口味与命名
FLAVOR_EXPLICIT=0                      # --flavor 显式指定过? (用于和 rootfs 实际内容校验)
BASE_EXT4="${BASE_EXT4:-}"             # 通用母本路径; 留空按 FLAVOR 自动命名
BASE_EXT4_EXPLICIT=0                   # --base-ext4 显式指定过? (否则按口味自动定名)
BASE_EXTRA_MB="${BASE_EXTRA_MB:-3584}" # 通用母本额外预留 (MiB), 给各板装内核用
MIN_HEADROOM_MB="${MIN_HEADROOM_MB:-3072}"  # 装内核前要求的最小可用空间, 不够自动扩容
KERNEL_TARGET_DIR=""                   # step_kernel 的目标目录 (留空=ROOTFS_DIR; ext4 装内核时=挂载点)
CHROOT_ROOT=""                         # chroot 目标 (留空=ROOTFS_DIR)
ROOTFS_DIR="./rootfs/${DIST_NAME}-${DIST_VERSION}"
LIVE_USER="deepin"
ROOT_PASSWD="deepin"
SIZE_EXTRA_PCT=110
# 调试用: 设为 "IP:端口" 时, 镜像内 journald 会把日志转发到该收集器,
# 并加装一个开机抓取 dbus 失败详情的临时服务。留空 = 正式版无副作用。
JOURNAL_REMOTE="${JOURNAL_REMOTE:-}"

SOURCES_FILE="config/apt/sources.list"
PACKAGES_FILE="config/packages.list/packages.list"
DEFAULT_PACKAGES="ca-certificates,locales,sudo,apt,systemd,systemd-sysv,\
dbus-daemon,bash,deepin-keyring,init,openssh-server,wpasupplicant,\
network-manager,linux-firmware,initramfs-tools,e2fsprogs,dosfstools"

#------------------------------- 日志系统 --------------------------------------
LOG_DIR="./logs"
mkdir -p "$LOG_DIR"
# logs 目录与日志文件归属调用 sudo 的用户 (避免 root 文件堆在用户目录里)
INVOKER_UID="${SUDO_UID:-$(id -u)}"
INVOKER_GID="${SUDO_GID:-$(id -g)}"
chown -R "$INVOKER_UID:$INVOKER_GID" "$LOG_DIR" 2>/dev/null || true
LOG_FILE="$LOG_DIR/build-$(date +%Y%m%d-%H%M%S).log"
touch "$LOG_FILE"
chown "$INVOKER_UID:$INVOKER_GID" "$LOG_FILE" 2>/dev/null || true
# 是否为交互终端 —— 必须在下面 exec 重定向之前探测 (之后 stdout 是管道, -t 1 永远为假)
_UI_TTY=0
if [ -t 1 ]; then _UI_TTY=1; fi

# 全部输出 (stdout+stderr) 同时送终端和日志文件
# stdbuf -oL: 强制 tee 行缓冲, 否则日志文件块缓冲导致"看不到进度"的假象
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1
log()  { echo -e "\033[47;30m [$(date +%H:%M:%S)] [build] $* \033[0m"; }
warn() { echo -e "\033[43;30m [$(date +%H:%M:%S)] [warn] $* \033[0m"; }
die()  { echo -e "\033[41;37m [$(date +%H:%M:%S)] [ERROR] $* \033[0m" >&2; exit 1; }

#-------------------------- 界面配色 (非终端时自动留空) ------------------------
if [ "$_UI_TTY" = "1" ]; then
    C_RST=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_CY=$'\033[36m'; C_GR=$'\033[32m'; C_YL=$'\033[33m'
else
    C_RST=""; C_BOLD=""; C_DIM=""; C_CY=""; C_GR=""; C_YL=""
fi
# 细分隔线 (宽度 = 66, 与标题框对齐)
_UI_RULE="${C_DIM}  ────────────────────────────────────────────────────────────${C_RST}"
# 任何命令失败时记录位置
trap 'echo -e "\033[41;37m [$(date +%H:%M:%S)] [ERROR] 命令失败: $BASH_COMMAND (行号 $LINENO) \033[0m" >&2' ERR

[ "$(id -u)" -eq 0 ] || die "请用 root 运行 (sudo $0)"
log "日志文件: $LOG_FILE"

#-------------------------- 板卡定义加载 (boards/) ------------------------------
# 板卡目录: boards/<soc>/<board-id>.board   (也接受 boards/<board-id>.board)
# 字段与 Armbian config/boards/*.csc 对齐 (BOARD_NAME/BOARD_VENDOR/BOARDFAMILY/
# BOOT_SOC/BOOTCONFIG/BOOT_FDT_FILE/BOOT_SCENARIO/...), 另加 deepin 构建期参数
# (SERIAL_CONSOLE / APPEND_EXTRA / GPU_DTBO / UBOOT_FORM / PART_START_MIB)。
#
# 只 grep KEY="value" 行, **绝不 source** —— 所以 Armbian 原始 .csc 可以原样放进来,
# 里面的 display_alert 等函数会被忽略, 也不会执行上游任意代码。
#
# 批量同步上游全部 rk35xx 板卡: ./boards/import-armbian-boards.sh <armbian>/build

#------------------- 预扫描 --board (必须早于板卡加载) --------------------------
# --board <id> / --board=<id> / BOARD_ID=<id> 三种写法等价; 提前摘出来,
# 其余参数原样留到脚本末尾的步骤解析。
_PRESCAN=()
while [ $# -gt 0 ]; do
    case "$1" in
        --board)
            [ -n "${2:-}" ] || die "--board 缺少板卡 ID (例: --board cm3588-nas)"
            BOARD_ID="$2"; shift 2 ;;
        --board=*)
            BOARD_ID="${1#--board=}"; shift ;;
        --rootfs-ext4)
            [ -n "${2:-}" ] || die "--rootfs-ext4 缺少文件路径 (例: --rootfs-ext4 deepin-25-h96-m9-20261031.root.ext4)"
            ROOTFS_EXT4="$2"; shift 2 ;;
        --rootfs-ext4=*)
            ROOTFS_EXT4="${1#--rootfs-ext4=}"; shift ;;
        --flavor)
            [ -n "${2:-}" ] || die "--flavor 缺少取值 (server|desktop)"
            FLAVOR="$2"; FLAVOR_EXPLICIT=1; shift 2 ;;
        --flavor=*)
            FLAVOR="${1#--flavor=}"; FLAVOR_EXPLICIT=1; shift ;;
        --base-ext4)
            [ -n "${2:-}" ] || die "--base-ext4 缺少文件路径 (例: --base-ext4 deepin-25-desktop-base.root.ext4)"
            BASE_EXT4="$2"; BASE_EXT4_EXPLICIT=1; shift 2 ;;
        --base-ext4=*)
            BASE_EXT4="${1#--base-ext4=}"; BASE_EXT4_EXPLICIT=1; shift ;;
        *)
            _PRESCAN+=("$1"); shift ;;
    esac
done
if [ ${#_PRESCAN[@]} -gt 0 ]; then set -- "${_PRESCAN[@]}"; else set --; fi

case "$FLAVOR" in
    desktop|server) ;;
    *) die "--flavor 只能是 desktop 或 server (收到: $FLAVOR)" ;;
esac
# 服务器版用独立工作目录: 避免"先做桌面版、再做服务器版"时互相清空 rootfs
[ "$FLAVOR" = "server" ] && ROOTFS_DIR="${ROOTFS_DIR}-server"

# 板卡参数默认值 (set -u 下必须先赋值)
APPEND_EXTRA_ENV="${APPEND_EXTRA:-}"   # 环境变量显式指定时优先级最高, 不被板卡文件覆盖
BOARD_NAME=""           # 人类可读名 (仅日志/列表用)
BOARD_VENDOR=""
BOARDFAMILY=""
BOOT_SOC=""
BOOTCONFIG=""
BOOT_FDT_FILE=""
BOOT_FDT_FILE_ALT=""
BOOT_SCENARIO=""
IMAGE_PARTITION_TABLE="gpt"
KERNEL_TARGET=""
UBOOT_PKG=""
UBOOT_FORM=""
SERIAL_CONSOLE="ttyS2,1500000n8"
APPEND_EXTRA="${APPEND_EXTRA:-cma=512M}"
GPU_DTBO=""
PART_START_MIB=16
BOARD_FILE=""

# 找板卡文件: boards/<id>.board → boards/*/<id>.board
board_find_file() {
    local id="$1" f
    for f in "$BOARDS_DIR/$id.board" "$BOARDS_DIR"/*/"$id".board; do
        [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

# 取字段值: 只认行首 KEY=, 去掉引号与行尾注释
board_get() {
    local f="$1" k="$2"
    awk -v k="$k" '
        index($0, k "=") == 1 {
            sub("^" k "=", "")
            gsub(/^"|"[ \t]*(#.*)?$/, "")
            sub(/[ \t]+#.*$/, "")
            print; exit
        }' "$f" 2>/dev/null
}

# 载入板卡定义; 成功返回 0 且填充全部 BOARD_*/构建参数
board_load() {
    local id="$1" f v
    f=$(board_find_file "$id") || return 1
    BOARD_FILE="$f"
    BOARD_ID="$id"
    v=$(board_get "$f" BOARD_NAME);          [ -n "$v" ] && BOARD_NAME="$v"
    v=$(board_get "$f" BOARD_VENDOR);        [ -n "$v" ] && BOARD_VENDOR="$v"
    v=$(board_get "$f" BOARDFAMILY);         [ -n "$v" ] && BOARDFAMILY="$v"
    v=$(board_get "$f" BOOT_SOC);            [ -n "$v" ] && BOOT_SOC="$v"
    v=$(board_get "$f" BOOTCONFIG);          [ -n "$v" ] && BOOTCONFIG="$v"
    v=$(board_get "$f" BOOT_FDT_FILE);       [ -n "$v" ] && BOOT_FDT_FILE="$v"
    v=$(board_get "$f" BOOT_FDT_FILE_ALT);   [ -n "$v" ] && BOOT_FDT_FILE_ALT="$v"
    v=$(board_get "$f" BOOT_SCENARIO);       [ -n "$v" ] && BOOT_SCENARIO="$v"
    v=$(board_get "$f" IMAGE_PARTITION_TABLE); [ -n "$v" ] && IMAGE_PARTITION_TABLE="$v"
    v=$(board_get "$f" KERNEL_TARGET);       [ -n "$v" ] && KERNEL_TARGET="$v"
    v=$(board_get "$f" UBOOT_PKG);           [ -n "$v" ] && UBOOT_PKG="$v"
    v=$(board_get "$f" UBOOT_FORM);          [ -n "$v" ] && UBOOT_FORM="$v"
    v=$(board_get "$f" SERIAL_CONSOLE);      [ -n "$v" ] && SERIAL_CONSOLE="$v"
    v=$(board_get "$f" APPEND_EXTRA);        [ -n "$v" ] && APPEND_EXTRA="$v"
    v=$(board_get "$f" GPU_DTBO);            [ -n "$v" ] && GPU_DTBO="$v"
    v=$(board_get "$f" PART_START_MIB);      [ -n "$v" ] && PART_START_MIB="$v"
    return 0
}

# 列出可用板卡 (优先用 index.tsv, 没有就 glob)
board_list() {
    local idx="$BOARDS_DIR/index.tsv" f
    if [ -f "$idx" ]; then
        printf '%-30s %-8s %-10s %-42s %s\n' "BOARD_ID" "SOC" "VENDOR" "DTB" "NAME"
        awk -F'\t' 'NR>1 { printf "%-30s %-8s %-10s %-42s %s\n", $1, $2, $4, $6, $3 }' "$idx"
        echo
        echo "共 $(awk 'END{print NR-1}' "$idx") 块板卡 (索引: $idx)"
        return 0
    fi
    echo "boards/ 下无索引, 按文件列举:"
    for f in "$BOARDS_DIR"/*.board "$BOARDS_DIR"/*/*.board; do
        [ -f "$f" ] || continue
        [ "$(basename "$f")" = "_template.board" ] && continue
        printf '  %-30s %s\n' "$(basename "$f" .board)" "$f"
    done
}

#-------------------------------------------------------------------------------
# 板卡对应的内核/u-boot deb 目录 (按板卡名称归档)
#   ① debs/<BOARD_ID>/*.deb   ← 推荐: 与板卡一一对应, u-boot 不会串板
#   ② packages/boot/*.deb     ← 旧布局, 向后兼容
# 为什么按板卡分目录: u-boot 包是一板一包 (刷错必砖); 内核 image/dtb/headers
# 三件套必须同一次构建, 混放很容易出现 dtb 与内核模块错配。
#-------------------------------------------------------------------------------
board_deb_dir() {
    local d
    for d in "${DEBS_ROOT%/}/$BOARD_ID" "packages/boot"; do
        [ -d "$d" ] || continue
        ls "$d"/*.deb >/dev/null 2>&1 || continue
        printf '%s\n' "$d"
        return 0
    done
    return 1
}

# 在给定 deb 目录里挑本板 u-boot 包: UBOOT_PKG 优先 → <board>-vendor → <board>
board_uboot_deb() {
    local d="$1" f
    if [ -n "$UBOOT_PKG" ]; then
        f=$(ls "$d/${UBOOT_PKG}"_*.deb 2>/dev/null | head -1 || true)
        [ -n "$f" ] && { printf '%s\n' "$f"; return 0; }
        return 1
    fi
    f=$(ls "$d/linux-u-boot-${BOARD_ID}-vendor"_*.deb 2>/dev/null | head -1 || true)
    if [ -z "$f" ]; then
        f=$(ls "$d/linux-u-boot-${BOARD_ID}"_*.deb 2>/dev/null | head -1 || true)
    fi
    [ -n "$f" ] && { printf '%s\n' "$f"; return 0; }
    return 1
}

# 未指定板卡 ID 时的推断顺序:
#   ① debs/ 下只有一个板卡目录 → 直接用它 (按板卡名归档后的主用法)
#   ② packages/boot/linux-u-boot-<id>[-vendor]_*.deb → 从包名推断 (旧布局)
#   ③ 都没有 → generic
# 注意: debs/ 下有多个板卡时必须显式 --board, 绝不猜 (猜错 = u-boot/z 板卡错配)
if [ -z "$BOARD_ID" ]; then
    _debs_dirs=$(ls -d "${DEBS_ROOT%/}"/*/ 2>/dev/null || true)
    _debs_n=$(printf '%s\n' "$_debs_dirs" | grep -c . || true)
    if [ "${_debs_n:-0}" = "1" ]; then
        BOARD_ID=$(basename "${_debs_dirs%/}")
        log "debs/ 下只有一个板卡目录, 自动选用: $BOARD_ID"
    elif [ "${_debs_n:-0}" -gt 1 ]; then
        warn "debs/ 下有 $_debs_n 个板卡目录, 必须用 --board <id> 指定 (现有: $(printf '%s\n' "$_debs_dirs" | xargs -n1 basename | tr '\n' ' '))"
    fi
fi
if [ -z "$BOARD_ID" ]; then
    _uboot_deb=$(ls packages/boot/linux-u-boot-*.deb 2>/dev/null | head -1 || true)
    if [ -n "$_uboot_deb" ]; then
        _id=$(basename "$_uboot_deb")
        _id=${_id#linux-u-boot-}
        _id=${_id%%_*}
        _id=${_id%-vendor}
        BOARD_ID="$_id"
        log "从 u-boot deb 推断板卡 ID: $BOARD_ID"
    else
        BOARD_ID="generic"
        warn "未找到 u-boot deb, 板卡 ID 回退为 generic (也可 --board <id> 指定)"
    fi
fi

if board_load "$BOARD_ID"; then
    log "板卡: $BOARD_ID = ${BOARD_NAME:-?} | SOC ${BOOT_SOC:-?} | ${BOARDFAMILY:-?} | 定义 $BOARD_FILE"
    [ -n "$BOOT_FDT_FILE" ] && log "DTB: $BOOT_FDT_FILE"
    log "串口 $SERIAL_CONSOLE | 内核参数 $APPEND_EXTRA | u-boot 形态 ${UBOOT_FORM:-自动}"
else
    warn "boards/ 下找不到 $BOARD_ID 定义 —— 用通用默认值"
    warn "DTB 只能按板卡 ID 模糊匹配; 建议加板卡文件或跑 boards/import-armbian-boards.sh"
fi

# 本次会用的内核/u-boot deb 目录 (换板卡时最先确认的一行)
if _DEB_DIR_SHOW=$(board_deb_dir); then
    log "内核/u-boot 包: $_DEB_DIR_SHOW ($(ls "$_DEB_DIR_SHOW"/*.deb 2>/dev/null | wc -l) 个 deb)"
else
    warn "debs/$BOARD_ID/ 与 packages/boot/ 都没有 deb —— 先跑 ./debs/import-from-armbian.sh $BOARD_ID"
fi

# 构建日期 (YYYYMMDD), 用于镜像名后缀, 方便区分每日构建
BUILD_DATE=$(date +%Y%m%d)
# 镜像名: deepin-25[-server]-<板卡ID>-<构建日期>.img
_NAME_PREFIX="deepin-25"
[ "$FLAVOR" = "server" ] && _NAME_PREFIX="deepin-25-server"
OUT_EXT4="${_NAME_PREFIX}-${BOARD_ID}-${BUILD_DATE}.root.ext4"
OUT_IMG="${_NAME_PREFIX}-${BOARD_ID}-${BUILD_DATE}.img"
# 通用母本名: 不含板卡 ID / 日期 —— 它是通用件, 换板卡不用改
BASE_EXT4="${BASE_EXT4:-deepin-25-${FLAVOR}-base.root.ext4}"

KEYRING_DIR="/usr/share/keyrings"
# 30ACC3A7C01F41BB = ci.deepin.com ports 仓库签名密钥 (独立于 beige 主源)
DEEPIN_KEYS="425956BB3E31DF51 F5575F0BCD17A2D3 30ACC3A7C01F41BB"

# 校验 keyring 是否已包含全部 deepin 签名密钥
keyring_ok() {
    local kr="$1"
    [ -f "$kr" ] || return 1
    local kid
    for kid in $DEEPIN_KEYS; do
        gpg --no-default-keyring --keyring "$kr" --list-keys "$kid" >/dev/null 2>&1 || return 1
    done
}

prepare_keyring() {
    local kr="${KEYRING_DIR}/deepin-archive-camel-keyring.gpg"
    if keyring_ok "$kr"; then
        log "keyring 已就绪且密钥完整: $kr"
        return 0
    fi
    log "准备 deepin GPG keyring (合并官方 keyring 全部密钥)..."
    command -v gpg >/dev/null || { apt update; DEBIAN_FRONTEND=noninteractive apt install -y gpg; }

    local tmp merged
    tmp=$(mktemp -d)
    merged="$tmp/pubring.kbx"

    # 1) 解包官方 deepin-keyring deb, 导入其中所有密钥文件
    local url ver f
    for ver in 2025.08.12 2024.01.16; do
        url="https://community-packages.deepin.com/beige/pool/main/d/deepin-keyring/deepin-keyring_${ver}_all.deb"
        if curl -fSL --retry 3 -o "$tmp/deepin-keyring.deb" "$url" \
           || wget -qO "$tmp/deepin-keyring.deb" "$url"; then
            dpkg -x "$tmp/deepin-keyring.deb" "$tmp/x"
            while IFS= read -r f; do
                gpg --no-default-keyring --keyring "$merged" --import "$f" 2>/dev/null || true
            done < <(find "$tmp/x" -type f \( -name "*.gpg" -o -name "*.kbx" \))
            break
        fi
    done

    # 2) 兜底: 从密钥服务器补齐缺失的密钥
    for kid in $DEEPIN_KEYS; do
        if ! gpg --no-default-keyring --keyring "$merged" --list-keys "$kid" >/dev/null 2>&1; then
            log "keyring 中缺少 $kid, 尝试从 keyserver.ubuntu.com 获取..."
            gpg --no-default-keyring --keyring "$merged" \
                --keyserver hkps://keyserver.ubuntu.com --recv-keys "$kid" || true
        fi
    done

    # 3) 导出为 apt 兼容的 OpenPGP keyring 并做最终校验
    gpg --no-default-keyring --keyring "$merged" --export > "$kr.tmp"
    if ! keyring_ok "$kr.tmp"; then
        rm -rf "$tmp"
        die "keyring 准备失败: 缺少密钥 $DEEPIN_KEYS. 可手动执行: \
gpg --no-default-keyring --keyring /root/deepin.gpg --keyserver hkps://keyserver.ubuntu.com \
    --recv-keys $DEEPIN_KEYS \
&& gpg --no-default-keyring --keyring /root/deepin.gpg --export > $kr"
    fi
    mv "$kr.tmp" "$kr"
    rm -rf "$tmp"
    log "keyring 就绪: $kr"
}

#===============================================================================
# 第 1 步: mmdebstrap 构建基础 rootfs
#===============================================================================
step_base() {
    log "第 1 步: 构建基础 rootfs (mmdebstrap, ${ARCH}/${DIST_VERSION})"

    apt update
    # 注意: usrmerge 在 Ubuntu 23.04+ 已废弃 (默认即 merged-usr), 故不在此安装
    DEBIAN_FRONTEND=noninteractive apt install -y \
        mmdebstrap qemu-user-static binfmt-support systemd-container curl

    # 开启异架构 (arm64) 支持
    systemctl start systemd-binfmt || true

    prepare_keyring

    # 源列表 (跳过注释行/空行; 自定义 sources.list 时建议自行加入 signed-by)
    if [ -f "$SOURCES_FILE" ]; then
        mapfile -t REPOS < <(grep -vE '^\s*(#|$)' "$SOURCES_FILE")
        [ "${#REPOS[@]}" -gt 0 ] || die "$SOURCES_FILE 无有效源配置行"
    else
        REPOS=("deb [signed-by=${KEYRING_DIR}/deepin-archive-camel-keyring.gpg] https://community-packages.deepin.com/beige/ crimson main commercial community")
    fi

    # 基础包列表
    if [ -f "$PACKAGES_FILE" ]; then
        PACKAGES=$(grep -v "^-" "$PACKAGES_FILE" | xargs | sed -e 's/ /,/g')
    else
        PACKAGES="$DEFAULT_PACKAGES"
    fi

    # 目录非空会导致 mmdebstrap 报错, 自动清空残留
    # 关键: 上次中断可能留下 bind mount (/proc /sys /dev 等), 必须先 umount 再 rm
    if [ -d "$ROOTFS_DIR" ] && [ -n "$(ls -A "$ROOTFS_DIR" 2>/dev/null)" ]; then
        log "检测到 $ROOTFS_DIR 非空, 先卸挂载再清空..."
        # 1) 杀掉占用该目录的进程 (--kill -KILL 强制)
        fuser -k -KILL "$ROOTFS_DIR" 2>/dev/null || true
        sleep 1
        # 2) 懒卸载所有可能残留的挂载点 (proc / sys / dev / dev/pts / run / tmp)
        for _m in proc sys dev dev/pts run tmp boot/efi; do
            umount -l "$ROOTFS_DIR/$_m" 2>/dev/null || true
        done
        # 3) 把该目录自身如果被当挂载点挂出去, 也懒卸一次
        umount -l "$ROOTFS_DIR" 2>/dev/null || true
        # 4) 删除所有内容, 含隐藏文件 (.DS_Store / ._* 之类 macOS 元数据会被 SMB 共享带过来)
        shopt -s dotglob nullglob
        rm -rf -- "$ROOTFS_DIR"/* 2>/dev/null || true
        shopt -u dotglob nullglob
        # 5) 兜底: 再有残留就报错并指出手动解法
        if [ -n "$(ls -A "$ROOTFS_DIR" 2>/dev/null)" ]; then
            die "$ROOTFS_DIR 仍有残留, 自动清理失败. 手动解法:
    sudo fuser -km $ROOTFS_DIR
    sudo umount -l $ROOTFS_DIR/{proc,sys,dev,dev/pts,run,tmp} 2>/dev/null
    sudo rm -rf $ROOTFS_DIR/*
    若 mountpoint busy:  sudo umount -lfR $ROOTFS_DIR
    确认清空后再重跑:    sudo $0 1"
        fi
    fi
    mkdir -p "$ROOTFS_DIR"

    # 关键: deepin-keyring 的 postinst 会问 "是否替换 trusted.gpg.d 里现存 keyring"
    # 这是 debconf 交互, 在 non-tty 环境会卡住超时 → dpkg error → mmdebstrap 失败
    # 解法: 强制 DEBIAN_FRONTEND=noninteractive (我们的 setup-hook 已经把 keyring 拷过去了,
    # postinst 那个 prompt 默选 "no" 也无所谓, 不影响后续 apt 验证)
    export DEBIAN_FRONTEND=noninteractive

    # 关键: mmdebstrap 在 chroot 装 essential packages 时, 沿用 rootfs/etc/resolv.conf
    # 如果宿主 /etc/resolv.conf 是 systemd-resolved 的 stub (127.0.0.53), chroot 后访问不到
    # 报 "Could not resolve 'community-packages.deepin.com'" 这种假阴性
    # 修法: 临时把真实 DNS 写一份到 rootfs (chroot 后能解析)
    # 优先用 /run/systemd/resolve/resolv.conf (upstream 上游, 不是 stub)
    seed_resolv_conf "$ROOTFS_DIR"
    # ★ 删掉原来的 setup-hook (cp keyring 触发 dpkg conffile 冲突 → deepin-keyring 永远 "not configured"
    #   → apt 反过来依赖 deepin-keyring 也装不上 → 整个 mmdebstrap 链式 fail)
    # 正确做法: 让 dpkg 自己装 deepin-keyring 包, conffile 由包维护者提供, 无冲突
    mmdebstrap \
        --hook-dir=/usr/share/mmdebstrap/hooks/merged-usr \
        --include="$PACKAGES" \
        --components="main,commercial,community" \
        --variant=minbase \
        --architectures="$ARCH" \
        ${CUSTOMIZE_HOOK:+--customize-hook="$CUSTOMIZE_HOOK"} \
        "$DIST_VERSION" \
        "$ROOTFS_DIR" \
        "${REPOS[@]}" \
    || die "mmdebstrap 失败. 常见原因:
    1. 网络不通 (apt 源连不上 / HTTPS 证书问题)
    2. DEBIAN_FRONTEND 没设为 noninteractive, debconf 卡在交互
    3. rootfs 目录有陈年残留 (bind mount / 文件锁)
    4. GPG keyring 缺失 (上面 prepare_keyring 应该已经处理)
    5. dpkg conffile 冲突 (包想装的文件已被脚本/hook 提前放了)
    查看详细: tail -100 $LOG_FILE 或 tail -100 /tmp/build-step*.log"

    log "基础 rootfs 完成: $ROOTFS_DIR"
}

#===============================================================================
# 第 2 步: chroot 定制 —— 装 DDE + 安装器 + 自动登录进安装向导
#===============================================================================
#===============================================================================
# chroot 辅助函数: 挂载环境 → 执行传入脚本 → 卸载
#===============================================================================
# macOS 经 SMB/共享盘拷进 overlay、packages 的目录会带 ._* (AppleDouble 资源叉)
# 和 .DS_Store, 对 Linux 完全无用, 但会被打进镜像。打包前统一清掉。
purge_apple_junk() {
    local d="${1:-${CHROOT_ROOT:-$ROOTFS_DIR}}"
    [ -d "$d" ] || return 0
    find "$d" \( -name '._*' -o -name '.DS_Store' \) -type f -delete 2>/dev/null || true
}

# 给 chroot 目标写一份能用的 resolv.conf。两个坑 (2026-12-26 cm3588-nas 实测):
#   1) 宿主 /etc/resolv.conf 常是 systemd-resolved 的 stub (127.0.0.53),
#      原样拷进 chroot 后没有 resolved 监听, DNS 永远解析失败 (假"断网");
#   2) 目标若已是悬空软链 (rootfs 里 resolv.conf -> ../run/.../stub-resolv.conf),
#      cp 跟随软链直接 ENOENT, 一次都没写成功过。先 rm 再写实体文件。
seed_resolv_conf() {
    local R="$1"
    rm -f "$R/etc/resolv.conf"
    if [ -f /run/systemd/resolve/resolv.conf ] && ! grep -q '127\.0\.0\.53' /run/systemd/resolve/resolv.conf 2>/dev/null; then
        cp -f /run/systemd/resolve/resolv.conf "$R/etc/resolv.conf"
    else
        # 退而求其次: 公网 DNS (8.8.8.8 国内可能慢, 配 223.5.5.5 / 114.114.114.114)
        cat > "$R/etc/resolv.conf" <<'EOF'
nameserver 223.5.5.5
nameserver 114.114.114.114
nameserver 8.8.8.8
EOF
    fi
}

chroot_run() {
    local script_file="$1"; shift
    # chroot 目标: 默认 rootfs 目录; 从通用母本 ext4 装内核时由调用方设为挂载点
    local R="${CHROOT_ROOT:-$ROOTFS_DIR}"

    # 上次中断可能残留挂载/进程, 先清理 (幂等)
    if mountpoint -q "$R/proc" 2>/dev/null; then
        log "检测到残留挂载, 先杀掉残留进程并卸载..."
        fuser -k -TERM "$R" 2>/dev/null || true
        sleep 2
        fuser -k -KILL "$R" 2>/dev/null || true
        umount -l "$R"/{proc,sys,dev/pts,dev} 2>/dev/null || true
        sleep 1
    fi

    seed_resolv_conf "$R"   # 不能用 cp -b /etc/resolv.conf: 宿主是 stub, 且目标软链会让 cp 直接失败
    cp -b /usr/bin/qemu-aarch64-static "$R/usr/bin/"

    # 关掉 apt 的 cnf-update-db 收尾钩子 (APT::Update::Post-Invoke-Success)
    # 它在 qemu 下用 python 解析 150MB+ 的 Contents/Packages, 单核 100% 跑 10-40 分钟,
    # 每次 apt-get update 都要付这个代价, 而镜像里根本用不到 command-not-found 数据库。
    # 打包前会删掉这个文件, 不影响设备上的正常行为。
    mkdir -p "$R/etc/apt/apt.conf.d"
    cat > "$R/etc/apt/apt.conf.d/99-build-no-cnf" <<'EOC'
// 构建期临时文件 —— 由 deepin-rockchip-installer-build.sh 生成, 打包前删除
// 目的: 跳过 command-not-found 数据库重建 (qemu 下极慢, 与镜像功能无关)
APT::Update::Post-Invoke-Success { ""; };
EOC

    # /packages: post-install 脚本等基础内容 (沿用旧行为, 合并拷贝)
    if [ -d packages ]; then
        mkdir -p "$R/packages"
        cp -rpf packages/. "$R/packages/" 2>/dev/null || true
        purge_apple_junk "$R/packages"
    fi
    # 板卡 deb 覆盖 (step_kernel 设置 DEB_OVERRIDE_DIR 时生效):
    #   /packages/boot 只保留本板卡的 4 个包, 避免 packages/boot 里的旧内核/
    #   别的板卡 u-boot 被 `dpkg -i /packages/boot/*.deb` 一起装进去 (混装 = 砖)。
    if [ -n "${DEB_OVERRIDE_DIR:-}" ] && [ -d "$DEB_OVERRIDE_DIR" ]; then
        rm -rf "$R/packages/boot"
        mkdir -p "$R/packages/boot"
        cp -f "$DEB_OVERRIDE_DIR"/*.deb "$R/packages/boot/"
        log "rootfs /packages/boot ← $DEB_OVERRIDE_DIR ($(ls "$R/packages/boot"/*.deb 2>/dev/null | wc -l) 个 deb)"
    fi

    mount -t proc  /proc     "$R/proc"
    mount -t sysfs /sys      "$R/sys"
    mount --bind   /dev      "$R/dev"
    mount --bind   /dev/pts  "$R/dev/pts"
    trap 'umount -l "$R"/{proc,sys,dev/pts,dev} 2>/dev/null || true' EXIT

    local rc=0
    chroot "$R" /usr/bin/env LIVE_USER="$LIVE_USER" ROOT_PASSWD="$ROOT_PASSWD" JOURNAL_REMOTE="$JOURNAL_REMOTE" "$@" bash "$script_file" || rc=$?

    umount -l "$R"/{proc,sys,dev/pts,dev}
    trap - EXIT

    # ★ 必须显式回传内层退出码。入口是 `run_step_num "$_a" || RC=1` 这种 || 上下文,
    #   bash 在这种调用链里会**递归关闭 errexit**, 所以 chroot 中途失败不会终止本函数,
    #   紧接着的 umount 返回 0 就把失败盖掉 —— 半定制镜像照样打印"步骤完成"。
    #   (2026-12-24 cm3588-nas 实测踩中: 2a 的 apt 因 DNS 抖动中断, 后续 OEM 段全部没跑,
    #    日志却报 "完成: 2a-DDE+安装器 (耗时 5665s)", 残品一路出货到 img。)
    return $rc
}

#===============================================================================
# 第 2a 步: chroot 装 DDE + 安装器 + 硬解栈 + 安装器会话配置
#===============================================================================
step_desktop() {
    [ -d "$ROOTFS_DIR/etc" ] || die "未找到 $ROOTFS_DIR, 请先运行 --base"

    log "第 2a 步: chroot 装 DDE + 安装器"

    [ -d overlay ] && cp -rpf overlay/. "$ROOTFS_DIR/" 2>/dev/null || true

    cat > "$ROOTFS_DIR/.step-desktop.sh" <<'INNER'
set -e
export DEBIAN_FRONTEND=noninteractive

# --- ★ 网络抖动兜底 (2026-12-24 cm3588-nas 实测教训) ---
# 2a 跑到一半 community-packages.deepin.com / ci.deepin.com 突然解析不出来, apt 退出 100,
# 内层 set -e 把后面的建用户 / OEM 配置 / systemctl enable lightdm 整段掐掉, 成品镜像
# 既没 deepin-installer 也没图形登录, 却照样打印"2a 完成"。这里对关键批次做 DNS 等待 + 重试。
# systemd-resolved / resolvconf 这类包的 postinst 会在安装中途把 /etc/resolv.conf
# 改回指向 stub 的软链 (12-26 实测 12:41 发作, 桌面批次还好好, 之后全线"断网")。
# chroot 里没有 resolved 守护进程 = 悬空链接, 所以每次重试用前先修回来。
repair_resolv() {
    if [ ! -r /etc/resolv.conf ] || grep -q '127\.0\.0\.53' /etc/resolv.conf 2>/dev/null; then
        rm -f /etc/resolv.conf
        printf 'nameserver 223.5.5.5\nnameserver 114.114.114.114\nnameserver 8.8.8.8\n' > /etc/resolv.conf
        echo "[info] /etc/resolv.conf 被 postinst 改成 stub 软链, 已重写为实体 DNS 配置"
    fi
}
wait_dns() {
    local h i
    repair_resolv
    command -v getent >/dev/null 2>&1 || return 0
    for h in community-packages.deepin.com ci.deepin.com; do
        for i in 1 2 3 4 5 6; do
            getent hosts "$h" >/dev/null 2>&1 && break
            echo "[info] DNS 未解析 $h, 第 $i 次等待 5s"
            sleep 5
        done
    done
}
apt_retry() {
    local n=0
    while [ "$n" -lt 3 ]; do
        n=$((n + 1))
        if apt-get -o Acquire::Retries=5 -o Acquire::http::Timeout=30 \
               install -fy --allow-downgrades "$@"; then
            return 0
        fi
        echo "[warn] apt install $* 第 $n 次失败, 等待网络后重试"
        wait_dns
        apt-get -o Acquire::Retries=5 update || true
    done
    return 1
}
wait_dns

# --- ports 源签名密钥 (ci.deepin.com) ---
# keyserver 获取并写入 trusted.gpg.d; 全部失败则对该源降级 [trusted=yes] 不阻塞多媒体包
PORTS_KEY_OK=0
# 注意: 必须验证文件非空且真的包含该密钥 (上次失败可能留下空文件)
if [ -s /etc/apt/trusted.gpg.d/deepin-ports.gpg ] && \
   gpg --no-default-keyring --keyring /etc/apt/trusted.gpg.d/deepin-ports.gpg \
       --list-keys 30ACC3A7C01F41BB >/dev/null 2>&1; then
    PORTS_KEY_OK=1
    echo "[info] ports 密钥已存在, 跳过获取"
elif [ -f /root/.ports-key-unavailable ]; then
    echo "[info] keyserver 此前已判定不可达 (标记文件存在), 直接用 [trusted=yes]"
else
    rm -f /etc/apt/trusted.gpg.d/deepin-ports.gpg
    rm -f /tmp/ports.kbx
    for ks in hkps://keyserver.ubuntu.com hkps://keys.openpgp.org hkps://keys.gnupg.net; do
        if gpg --no-default-keyring --keyring /tmp/ports.kbx \
               --keyserver-options timeout=15 \
               --keyserver "$ks" --recv-keys 30ACC3A7C01F41BB 2>/dev/null; then
            if gpg --no-default-keyring --keyring /tmp/ports.kbx --list-keys 30ACC3A7C01F41BB >/dev/null 2>&1; then
                PORTS_KEY_OK=1
                break
            fi
        fi
    done
    if [ "$PORTS_KEY_OK" = "1" ]; then
        gpg --no-default-keyring --keyring /tmp/ports.kbx --export 30ACC3A7C01F41BB \
            | gpg --dearmor -o /etc/apt/trusted.gpg.d/deepin-ports.gpg
        echo "[info] ports 密钥 30ACC3A7C01F41BB 已导入"
    else
        touch /root/.ports-key-unavailable   # 留标记, 后续运行跳过 45s keyserver 重试
        echo "[warn] keyserver 全部不可达, ports 源将用 [trusted=yes] 降级 (已留标记)"
    fi
    rm -f /tmp/ports.kbx
fi

# --- 官方 deepin-ports 源 (提供 mpp/rga/gst-rkmpp/打过补丁的 ffmpeg) ---
# 先删掉旧文件再写, 避免上一轮残留的无 trusted=yes 版本被读到
rm -f /etc/apt/sources.list.d/deepin-ports.list
if [ "$PORTS_KEY_OK" = "1" ]; then
    cat > /etc/apt/sources.list.d/deepin-ports.list <<'POR'
deb https://ci.deepin.com/repo/deepin/deepin-ports/repo/ ports ports-board-rockchip ports-apps ports-kernel ports-profiles
POR
else
    cat > /etc/apt/sources.list.d/deepin-ports.list <<'POR'
deb [trusted=yes] https://ci.deepin.com/repo/deepin/deepin-ports/repo/ ports ports-board-rockchip ports-apps ports-kernel ports-profiles
POR
fi
apt update || true   # 主源更新失败不阻塞; ports 源已按需降级, 不会再卡 NO_PUBKEY

# --- 安装 DDE 桌面 ---
apt_retry deepin-desktop-environment-core \
             deepin-desktop-environment-base \
             deepin-desktop-environment-cli \
             deepin-desktop-environment-extras \
             deepin-movie firefox chromium gparted cloud-guest-utils

# --- Chromium 启动器走 /usr/local/bin/chromium 封装(强制 --use-gl=angle --use-angle=gl 走 Mali-G610) ---
# 该封装来自 overlay; 上面装包会把自带 .desktop 覆盖掉, 故这里再 patch 一次 Exec。
# (封装存在才改, 避免无 overlay 构建时指向不存在的路径)
if [ -x /usr/local/bin/chromium ] && [ -f /usr/share/applications/chromium.desktop ]; then
    sed -i 's|^Exec=/usr/bin/chromium %U|Exec=/usr/local/bin/chromium %U|' /usr/share/applications/chromium.desktop
fi

# --- 明确不装 vlc: 播放器统一用 deepin 影院 (deepin-movie) ---
# 本脚本从不主动装 vlc; 若被桌面元包依赖带进来, 在这里清掉, 避免抢占视频文件关联。
# 只在"删 vlc 不会连带卸载 DDE 元包"时才真删, 防止破坏桌面。
if dpkg -l 2>/dev/null | awk '$1=="ii"{print $2}' | grep -qx vlc; then
    if ! apt-get -s remove vlc vlc-bin 2>/dev/null | grep -qE '^Remv +deepin-desktop-environment'; then
        apt remove -fy vlc vlc-bin >/dev/null 2>&1 || true
        echo "[info] 已移除 vlc (播放器统一用 deepin-movie)"
    else
        echo "[warn] vlc 与桌面元包强绑定, 保留不删 (避免破坏 DDE)"
    fi
fi

# --- deepin 影院 (deepin-movie) 走 rkmpp 硬解 (三段缺一不可, 板上实测) ---
# 背景: 本构建 DTKCORE_CLASS_DConfigFile 已定义 => 影院 getPlayProperty 读 DConfig
#   org.deepin.movie.minimode 的 playConfigHandling 键, 而非 /etc/mpv/play.conf 文件。
# ① /etc/mpv/play.conf: 兜底写 hwdec=rkmpp-copy (万一某构建走文件分支也能用)。
#    X11 下 rkmpp 零拷贝(drmprime)会失败, 必须用 copy 变体 rkmpp-copy。
# ② dsg 元数据默认值: 把 playConfigHandling 默认 "" 改成 "hwdec=rkmpp-copy"。
#    HARDWARE 分支会用它覆盖 hwdec=auto -> rkmpp-copy; 改元数据默认值无需 daemon 会话,
#    新用户首启即生效 (DConfig 无用户覆盖时回退到此默认)。
# ③ 用户级 config.conf: base.decode.select=1 (HARDWARE) + set.start.crash=0
#    (解除"崩溃安全"重置: 否则只要 set.start.crash==1, 主程序会强制把 select 改回 0 AUTO 软解)。
#    注意: 影院自定义解析器只认"段格式" [key]\nvalue=, 扁平行会被忽略成空值 => 两段都写。

# ① play.conf 兜底
install -d -m 755 /etc/mpv
cat > /etc/mpv/play.conf <<'PLAY'
hwdec=rkmpp-copy
PLAY
chmod 644 /etc/mpv/play.conf

# ② dsg 元数据默认值改写: ★ 不在这里做!
#    这里跑在 arm64 chroot 内, 而 deepin 基础 rootfs **不保证有 python3**(实测该 rootfs 连 perl 都没有)。
#    若在此调用 python3, 缺失时只会 warn 跳过 => rkmpp 改动"静默失效"而构建仍报成功, 比直接报错更糟。
#    改由 step_desktop 末尾在**宿主**上用宿主 python3 改 $ROOTFS_DIR 里的同一文件(见函数下方)。

# ③ 用户级 config.conf: ★ 也不在这里做!
#    本段执行时 useradd -m (约第 560 行) 还没跑, /home/$LIVE_USER 不存在,
#    write_dm_config 里的 [ -d "$home" ] 判假直接 return => config.conf 从未落地,
#    而构建照样报成功 (2026-10-30 h96 构建实测踩中: 镜像 /home/deepin 下无 .config)。
#    已移到 /home/$LIVE_USER/.config 创建之后 (见"跳过 DDE 首次运行向导"那段下方)。

# --- ★ ffmpeg 必须来自 ports 源, 否则整条硬解链路是断的 ---
# 主源 ffmpeg 6.1.5 版本号更高(apt 高者胜)但**不带 --enable-rkmpp**;
# ports 源(ci.deepin.com)的 6.1.1 才编了 h264_rkmpp / hevc_rkmpp / vp9_rkmpp 等。
# 不 pin 的后果(实测, CM3588-NAS):
#   ffmpeg -decoders | grep rkmpp   → 空
#   mpv --hwdec=rkmpp               → "Unsupported hwdec: rkmpp" 并静默回落软解
#                                     (4K 60Mbps 时 mpv 吃满 300% CPU)
# 而 mpv 本身是支持 rkmpp 的(mpv --hwdec=help 里就有 rkmpp / rkmpp-copy),
# 它只是运行时去 ffmpeg 里找解码器 => 锅在 ffmpeg, 不在 mpv。
# 降级前后实测 300 帧 4K: 硬解 user 5.3s vs 软解 user 15.2s, 差 65% CPU。
cat > /etc/apt/preferences.d/99-rkmpp-ffmpeg <<'EOF'
Package: *
Pin: origin "ci.deepin.com"
Pin-Priority: 1001
EOF

# --- Rockchip 硬解多媒体栈 (官方 ports-board-rockchip 源) ---
apt_retry librockchip-mpp1 librockchip-mpp-dev librga2 \
             gstreamer1.0-rockchip1 ffmpeg mpv || \
    echo "[warn] 多媒体包安装失败, 检查 deepin-ports 源可达性"

# --- ★ MPP 硬解设备权限: 普通 user(video 组)可访问 ---
# 不加的话只有 root 能硬解, 桌面用户跑 mpv/ffmpeg 会报:
#   mpp_dma_heap: os allocator dma_heap_open dma_heap type 0 system failed!
#   vcodec_service: open vcodec_service /dev/mpp_service failed
# 注意: /dev/dma_heap/* 必须和 /dev/mpp_service 一起给权 ——
# RK3588 的解码缓冲区走 dma-heap 分配, 只给 mpp_service 权限照样挂;
# 且这些节点是 udev 动态创建(0600 root:root), 重启后手改的权限会被冲掉, 必须用 udev 规则。
# 版本用 video 组 + 0660 (不是 0666): 桌面用户本就在 video 组, 权限够用且更干净。
# /dev/rga (2D 加速, 视频缩放/格式转换) 和 /dev/dri/{card*,renderD*} (Chromium 硬解要的
# DRM 主控 + 离屏渲染节点) 也必须一起放开, 否则同样被打回软解。
# ★ 网上流传的 99-rk-device-permissions.rules 里有
#   RUN+="/usr/bin/create-chromium-vda-vea-devices.sh" —— 该脚本来自 amazingfated PPA,
#   本镜像没有, 照抄会让 udev 报 "script not found"; 别拷。
# ★ TAG+="uaccess" 是 OEM 场景的关键补充 (实测 2026-09-10):
#   只设 video 组 0660 时, 镜像自带的 live 用户(构建脚本里 gpasswd 加过 video)能硬解,
#   但 OEM 首次启动【新建】的用户不在 video 组 -> 打不开 /dev/mpp_service、dma_heap,
#   mpv/ffmpeg 静默回退软解 (表现为 CPU 飙到 300%)。
#   uaccess 让 systemd-logind 给【当前本地登录会话】的用户动态下发 ACL,
#   与用户在不在 video 组无关, 对任何 OEM 新建用户都自动生效。
cat > /etc/udev/rules.d/99-rk-mpp-permissions.rules <<'EOF'
SUBSYSTEM=="dma_heap", GROUP="video", MODE="0660", TAG+="uaccess"
KERNEL=="mpp_service", GROUP="video", MODE="0660", TAG+="uaccess"
KERNEL=="rga", GROUP="video", MODE="0660", TAG+="uaccess"
SUBSYSTEM=="drm", KERNEL=="card*", GROUP="video", MODE="0660", TAG+="uaccess"
SUBSYSTEM=="drm", KERNEL=="renderD*", GROUP="video", MODE="0660", TAG+="uaccess"
EOF

# --- 安装安装器 (关键!) ---
# ★ dbus-x11 必须一起装: 它提供 /usr/bin/dbus-launch。
#   实测 (2026-09-10, CM3588-NAS): 缺 dbus-launch 时 kwin_x11 起不来,
#   deepin-installer-core 会一直卡在 "waiting for kwin", 屏幕全黑。
#   日志特征: "Could not connect to D-Bus server" +
#             "/usr/bin/dbus-launch terminated abnormally"
#   这是 OEM 界面黑屏的真根因, 别往 dbus session 上下文方向查。
apt_retry deepin-installer dbus-x11

# --- ★ 硬校验: 这三样缺任何一样, 后面的建用户/OEM/lightdm 段就是白做 ---
# 必须在这里就炸, 而不是等装机时才发现没有首启界面。
for _need in /usr/bin/deepin-installer /usr/bin/dbus-launch /usr/bin/dde-session; do
    if [ ! -x "$_need" ]; then
        echo "[FATAL] 缺少 $_need —— 桌面/安装器包未装成, 中止 2a (此 rootfs 不可用于打包)"
        exit 1
    fi
done
echo "[info] 2a 关键组件校验通过: deepin-installer / dbus-launch / dde-session 均在位"

# --- 新建用户默认附加 video/audio 组 (uaccess 之外的双保险) ---
# Debian 的 adduser(perl) 读 /etc/adduser.conf; 桌面系统里 video/audio 组必然存在。
# 这样即使 uaccess 因故没生效, OEM 新建用户也能直接拿到 VPU 硬解权限。
# 注意: Debian 默认这两行是注释掉的 (#EXTRA_GROUPS=""), sed 要能匹配 # 前缀。
if [ -f /etc/adduser.conf ]; then
    sed -i 's/^#\?EXTRA_GROUPS=.*/EXTRA_GROUPS="video audio"/'   /etc/adduser.conf
    sed -i 's/^#\?ADD_EXTRA_GROUPS=.*/ADD_EXTRA_GROUPS=yes/'      /etc/adduser.conf
    grep -q '^EXTRA_GROUPS='      /etc/adduser.conf || echo 'EXTRA_GROUPS="video audio"' >> /etc/adduser.conf
    grep -q '^ADD_EXTRA_GROUPS='  /etc/adduser.conf || echo 'ADD_EXTRA_GROUPS=yes'       >> /etc/adduser.conf
fi

# --- 新用户默认带 mpv 硬解配置 (/etc/skel 模板) ---
# 不放 skel 的话, OEM 首次启动新建的用户家目录里没有任何 mpv 配置, 会走默认软解
# (表现: 4K 片 CPU 飙满)。放这里后任何新用户创建即自动继承。
install -d -m 755 /etc/skel/.config/mpv
cat > /etc/skel/.config/mpv/mpv.conf <<'EOF'
# mpv 配置 —— deepin 25 / RK3588: Mali-G610 (Panfrost/mesa) + VPU (rkmpp)
# 由镜像构建脚本写入 /etc/skel, 新用户自动继承

vo=gpu
gpu-api=opengl
gpu-context=auto
# 全屏时绕过合成器, 少一层拷贝、消除撕裂 (DDE 的 kwin 支持)
x11-bypass-compositor=yes

# 启动即全屏 (按 f 可切回窗口)
fullscreen=yes
# 播完自动退出。注意: keep-open=yes 会停在最后一帧(全屏下就是卡住), 必须 no
keep-open=no
# 不记断点, 下次仍从头播; 想续播改 yes
save-position-on-quit=no

# 默认 rkmpp-copy: VPU 硬解 + 帧回拷, CPU 仍远低于软解。
# 勿用回退链 "rkmpp,rkmpp-copy,auto-safe"——10bit 片源 rkmpp 零拷贝解码是成功的,
# 失败发生在渲染层(panfrost 无 NV15 dmabuf 映射、RGA 被内核拒映射 MPP 缓冲),
# mpv 只在解码建立失败时才走链, 结果永远停在 rkmpp → 蓝屏
# (2026-12-29 CM3588 三条 10bit HDR 片源实测)。真零拷贝修复等内核 RGA/MPP 域问题,
# 8bit-only 环境想省带宽可手工改回 hwdec=rkmpp。
hwdec=rkmpp-copy

deinterlace=auto
swapchain-depth=8
# RK3588 的 Mali-G610 在 mesa/panfrost 软件渲染管线下, 4K 分辨率缩放 + 后处理开销极大,
# 必须开 profile=fast 降低 GPU 负载, 否则 4K60 严重掉帧 (nyanmisaka wiki 基础命令: mpv --profile=fast --hwdec=rkmpp)
profile=fast

# [10bit 片源] AFBC 解码 + RGA 转 P010/P210:
# vd-lavc-o=afbc=on
# vf=scale_rkrga=force_yuv=auto

cache=yes
demuxer-max-bytes=200MiB
demuxer-max-back-bytes=100MiB

alang=zh,chi,zho,eng
slang=zh,chi,zho,eng
sub-auto=fuzzy

volume-max=150
screenshot-format=png
osd-level=1
osd-duration=2000
EOF
chmod 644 /etc/skel/.config/mpv/mpv.conf

# --- 安装器自动登录: 创建 live 用户 (空密码, 幂等) ---
if ! id "$LIVE_USER" >/dev/null 2>&1; then
    useradd -m -s /bin/bash "$LIVE_USER"
fi
passwd -d "$LIVE_USER"
id -nG "$LIVE_USER" | grep -qw video || gpasswd -a "$LIVE_USER" video
id -nG "$LIVE_USER" | grep -qw audio || gpasswd -a "$LIVE_USER" audio

# --- 登录后自动弹安装器 (xdg autostart, 官方 live 镜像同款做法) ---
# ★ OEM 首次启动模式下【不要】放这个 autostart:
#   1) OEM 流程由 lightdm 的 greeter-setup-script 拉起, 不依赖桌面自启;
#   2) 它会作为 /etc/xdg/autostart 全局项, 对 OEM 新建的用户同样生效,
#      而 OEM 收尾时 deepin-installer 已被 purge, Exec 指向空 -> 每次登录报错。
# 保留下面这段仅用于"live 自动登录 + 桌面内启动安装器"的备选方案, 默认注释。
# mkdir -p /etc/xdg/autostart
# cat > /etc/xdg/autostart/deepin-installer.desktop <<'EOF'
# [Desktop Entry]
# Type=Application
# Name=Deepin Installer
# Exec=/usr/bin/deepin-installer
# X-GNOME-Autostart-enabled=true
# NoDisplay=true
# EOF

# --- deepin 用户免密 sudo (安装器提权写分区用) ---
# 注意: 必须双引号! 单引号会把 $LIVE_USER 当成字面字符串写进 sudoers, 导致用户完全不能用 sudo
echo "$LIVE_USER ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/installer-nopasswd
chmod 440 /etc/sudoers.d/installer-nopasswd
# 兜底: 确保 live 用户在 sudo 组 (sudoers.d 万一没生效还有组权限)
id -nG "$LIVE_USER" | grep -qw sudo || gpasswd -a "$LIVE_USER" sudo

# --- 安装器日志目录 / live 挂载点 (缺了会 file not exist 刷屏) ---
mkdir -p /var/log/deepin-installer
# installer 的 DI_LIVE_DIR_ENV 默认指向 /usr/lib/live/mount/medium (live ISO 挂载点),
# 我们是普通 rootfs 没有它, 建空目录避免 OEM 定制路径报错。
mkdir -p /usr/lib/live/mount/medium

# --- ★ OEM 首次启动: 生成安装器配置并修正两个致命默认值 ---
# 不生成这个文件, installer 每次读配置都会报
#   file not exist. "/etc/deepin-installer/deepin-installer.conf"
# 更要命的是这两个默认值 (实测 2026-09-10, CM3588-NAS):
#   1) DI_INSTALL_MODE 默认 "no-first-boot"
#      -> is_have_first_boot() 见到 "no-first-boot" 就返回假, 直接跳过用户配置界面,
#         正好和我们要的 OEM 相反。必须改成 "default" (有后配置界面)。
#   2) DI_IMMUTABLE_SYSTEM 默认 true
#      -> 我们是普通 ext4 rootfs, 不是不可变系统/ostree, 必须改成 false。
DI_CONF=/etc/deepin-installer/deepin-installer.conf
if [ -x /usr/bin/deepin-installer-config ]; then
    mkdir -p /etc/deepin-installer
    ( source /usr/share/deepin-installer/tools/scripts/init_environment.sh 2>/dev/null
      deepin-installer-config init "$DI_CONF" ) >/dev/null 2>&1
    if [ -s "$DI_CONF" ]; then
        sed -i 's/^DI_INSTALL_MODE=.*/DI_INSTALL_MODE="default"/'        "$DI_CONF"
        sed -i 's/^DI_IMMUTABLE_SYSTEM=.*/DI_IMMUTABLE_SYSTEM=false/'    "$DI_CONF"
        # ★ 换掉安装器默认的 UOS 商业源 (packages.chinauos.cn eagle):
        #   deepin-installer 首装会用 DI_APT_SOURCE_DEB 生成 /etc/apt/sources.list,
        #   默认值是 chinauos -> 官方 rootfs 用的却是社区源 (community-packages.deepin.com
        #   beige/crimson)。实测 (2026-09-11) chinauos CDN 还会整段抽风 (https 握手失败、
        #   http 403), 换成官方源后 update_source job 立即 succeed, 与官方 rootfs 对齐。
        sed -i 's|^DI_APT_SOURCE_DEB=.*|DI_APT_SOURCE_DEB="deb https://community-packages.deepin.com/deepin/beige/ crimson main community commercial"|' "$DI_CONF"
        echo "[OEM] 安装器配置已生成: $(grep -c . $DI_CONF) 行"
        grep -E '^DI_INSTALL_MODE|^DI_IMMUTABLE_SYSTEM|^DI_LOCALE|^DI_TIMEZONE' "$DI_CONF" || true
    else
        echo "[FATAL] 安装器配置生成失败: $DI_CONF 为空 —— 没有 DI_INSTALL_MODE=default, OEM 首启界面不会出现" >&2
        exit 1
    fi
else
    echo "[FATAL] 未找到 /usr/bin/deepin-installer-config, 安装器本体没装上, 中止 2a" >&2
    exit 1
fi

# --- 磁盘防膨胀: journal 限 100MB, coredump 限 200MB ---
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-size-limit.conf <<'EOF'
[Journal]
SystemMaxUse=100M
RuntimeMaxUse=50M
EOF
mkdir -p /etc/systemd/coredump.conf.d
cat > /etc/systemd/coredump.conf.d/99-limit.conf <<'EOF'
[Coredump]
Storage=external
MaxUse=200M
EOF

# --- 首次启动自动扩容: root 分区+文件系统扩到整张盘 ---
# 实测踩坑 (2026-09-10, CM3588-NAS / 57.6G eMMC):
#   1) 镜像 10.4G 烧到 57.6G 盘上, GPT 备份表还停在 10.4G 处 → 不先修 GPT, 任何扩容工具都会失败
#      (fdisk 会报 "GPT PMBR size mismatch" / "backup GPT table is not on the end of the device")
#   2) growpart 来自 cloud-guest-utils, 该包经常装不上 → 不能依赖它, 用 base 自带的 parted
#   3) 原来 growpart/resize2fs 都 2>/dev/null || exit 0 静默失败, 盘没扩也不知道 → 改成带日志
#   4) chroot 里 systemctl enable 可能失败 → 直接建 wants 软链接更可靠
cat > /usr/local/sbin/expand-root.sh <<'EOF'
#!/bin/bash
# 首次启动自动扩容: 把 root 分区和文件系统扩到整张盘 (仅执行一次)
MARK=/etc/.root-expanded
[ -f "$MARK" ] && { echo "expand-root: 已扩容过, 跳过"; exit 0; }

ROOT_PART=$(findmnt -no SOURCE /)
[ -z "$ROOT_PART" ] && { echo "expand-root: 找不到根分区设备, 放弃"; exit 0; }

# /dev/mmcblk0p1 → /dev/mmcblk0 + 1 ; /dev/nvme0n1p1 → /dev/nvme0n1 + 1 ; /dev/sda1 → /dev/sda + 1
case "$ROOT_PART" in
    *mmcblk*|*nvme*|*loop*) DISK="${ROOT_PART%p[0-9]*}"; PARTNUM="${ROOT_PART##*p}" ;;
    *)                      DISK="${ROOT_PART%%[0-9]*}"; PARTNUM="${ROOT_PART##*[!0-9]}" ;;
esac
echo "expand-root: ROOT_PART=$ROOT_PART DISK=$DISK PARTNUM=$PARTNUM"
[ -b "$DISK" ] || { echo "expand-root: $DISK 不是块设备, 放弃"; exit 0; }

# 1) 修 GPT: 把 GPT 头和备份表搬到盘尾 (只改分区表元数据, 不动分区内容/文件系统)
printf 'w\n' | fdisk "$DISK" >/dev/null 2>&1
echo "expand-root: GPT 已修正"

# 2) 扩分区到 100%
printf 'Yes\n' | parted ---pretend-input-tty "$DISK" resizepart "$PARTNUM" 100% 2>&1 | tail -3
partprobe "$DISK" 2>/dev/null
udevadm settle 2>/dev/null

# 3) 扩文件系统
resize2fs "$ROOT_PART" 2>&1 | tail -3 || resize2fs -f "$ROOT_PART" 2>&1 | tail -3

touch "$MARK"
echo "expand-root: 完成 -> $(df -h / | tail -1)"
EOF
chmod +x /usr/local/sbin/expand-root.sh

cat > /etc/systemd/system/expand-root.service <<'EOF'
[Unit]
Description=Expand root partition to full disk (first boot)
DefaultDependencies=no
After=local-fs.target systemd-udev-settle.service
Before=lightdm.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/expand-root.sh
RemainAfterExit=yes
StandardOutput=journal+console

[Install]
WantedBy=multi-user.target
EOF
# chroot 环境里 systemctl enable 不可靠, 直接建 wants 软链接
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf /etc/systemd/system/expand-root.service \
       /etc/systemd/system/multi-user.target.wants/expand-root.service

# --- ★ lightdm: 走 OEM 首次启动 (用户+密码设置界面), 不是自动登录进桌面 ---
# 机制: deepin-installer-first-boot.service (Before=lightdm.service)
#   -> preinit -> init_lightdm() 覆盖 /etc/lightdm/lightdm.conf, 挂上
#      display-setup-script = .../deepin-installer-init      (起 kwin)
#      greeter-setup-script = .../deepin-installer-core first-boot  (起界面, 等 kwin 就绪)
#      原配置备份成 /etc/lightdm/lightdm.conf.real
#   -> 用户在界面填用户名/密码/主机名 -> hooks/user_config/02_setup_user_info.job 建用户
#   -> hooks/first_boot_cleanup/ 恢复 lightdm.conf + purge deepin-installer + 重启 lightdm
#   -> 进入正常登录界面 (自动收尾, 不用手工回退)
#
# ★ 必须去掉 autologin-user: 一旦自动登录, lightdm 根本不进 greeter,
#   greeter-setup-script 不会执行, OEM 界面永远不会出现 (表现为直接进桌面)。
mkdir -p /etc/lightdm/lightdm.conf.d
cat > /etc/lightdm/lightdm.conf.d/99-installer-autologin.conf <<'EOF'
[Seat:*]
greeter-session=lightdm-deepin-greeter
user-session=deepin
EOF
# init_lightdm 只在 .real 不存在时才备份, 这里确保留一份干净原件
if [ -f /etc/lightdm/lightdm.conf ] && [ ! -e /etc/lightdm/lightdm.conf.real ]; then
    cp -a /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.real
fi

# 启用 OEM 首次启动服务 (chroot 里 systemctl enable 不可靠, 直接建 wants 软链接)
FB_UNIT=""
for _u in /usr/lib/systemd/system/deepin-installer-first-boot.service \
          /lib/systemd/system/deepin-installer-first-boot.service; do
    [ -f "$_u" ] && FB_UNIT="$_u" && break
done
if [ -n "$FB_UNIT" ]; then
    mkdir -p /etc/systemd/system/basic.target.wants
    ln -sf "$FB_UNIT" /etc/systemd/system/basic.target.wants/deepin-installer-first-boot.service
    echo "[OEM] 已启用 deepin-installer-first-boot.service <- $FB_UNIT"
else
    echo "[FATAL] 未找到 deepin-installer-first-boot.service —— OEM 首启界面不会自动出现, 中止 2a" >&2
    dpkg -L deepin-installer 2>/dev/null | grep -a "systemd" | head -5 >&2
    exit 1
fi

# --- 跳过 DDE 首次运行向导 ---
install -d -o "$LIVE_USER" -g "$LIVE_USER" /home/$LIVE_USER/.config
echo "Generate by deepin-installer." > /home/$LIVE_USER/.config/not_first_run_dde
chown $LIVE_USER:$LIVE_USER /home/$LIVE_USER/.config/not_first_run_dde

# --- deepin 影院 rkmpp ③: 用户级 config.conf ---
# 必须放在 useradd -m 之后! 之前放在文件前部(约 406 行)时 home 尚不存在 => 静默跳过 (已踩坑)。
# 影院自定义解析器只认"段格式" [key]\nvalue=, 扁平行会被解析成空值 => 两种格式都写。
write_dm_config() {
    local home="$1"
    [ -d "$home" ] || return 0
    local owner
    owner=$(stat -c '%U' "$home" 2>/dev/null) || owner="$LIVE_USER"
    install -d -m 700 -o "$owner" -g "$owner" "$home/.config/deepin/deepin-movie"
    cat > "$home/.config/deepin/deepin-movie/config.conf" <<'CFG'
base.decode.select=1
base.decode.Decodemode=6
base.decode.Videoout=0
base.decode.Effect=0
set.start.crash=0

[base.decode.select]
value=1
[base.decode.Decodemode]
value=6
[base.decode.Videoout]
value=0
[base.decode.Effect]
value=0
[set.start.crash]
value=0
CFG
    chown -R "$owner:$owner" "$home/.config/deepin/deepin-movie"
}
for u in /home/*/; do
    write_dm_config "$u"
done
write_dm_config "/home/$LIVE_USER"
# 落地自检: 不静默 (缺这个文件 => 影院回落 AUTO 软解)
if [ -f "/home/$LIVE_USER/.config/deepin/deepin-movie/config.conf" ]; then
    echo "[info] deepin 影院 config.conf 已写入 /home/$LIVE_USER"
else
    echo "[ERROR] deepin 影院 config.conf 写入失败, 影院将回落软解" >&2
fi

# --- root 密码 / 主机名 / 时区 / 中文 locale ---
echo "root:$ROOT_PASSWD" | chpasswd
echo "deepin-rockchip" > /etc/hostname
ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
sed -i 's/^# *zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' /etc/locale.gen
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
# 强制校验: locale 生成失败必须报错 (不能静默, 否则 LANG 指向不存在 locale 会搞挂图形会话)
if ! locale-gen 2>&1 | tail -2; then
    echo "[ERROR] locale-gen 失败, 图形会话可能无法启动" >&2
    exit 1
fi
if ! locale -a 2>/dev/null | grep -qi "zh_CN.utf8\|zh_CN.UTF-8"; then
    echo "[ERROR] zh_CN.UTF-8 locale 未生成成功" >&2
    exit 1
fi
echo 'LANG=zh_CN.UTF-8' > /etc/default/locale

# --- ★ lightdm 设为默认显示管理器 ---
# chroot 里 systemctl 常因没有 systemd bus 而失败, 裸调用会被 set -e 连带掐掉后面的收尾段;
# 真正起作用的就是那两个软链, 直接幂等落下再让 systemctl 试一次。
# 缺 display-manager.service 的后果: 开机停在 tty 控制台, 既没登录界面也没 OEM 首启界面。
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf /lib/systemd/system/lightdm.service /etc/systemd/system/display-manager.service
ln -sf /lib/systemd/system/lightdm.service /etc/systemd/system/multi-user.target.wants/lightdm.service
systemctl enable lightdm >/dev/null 2>&1 || echo "[info] systemctl 在 chroot 内不可用, 已手工落软链"
if [ ! -e /etc/systemd/system/display-manager.service ]; then
    echo "[FATAL] display-manager.service 未就位, 开机不会有图形登录界面" >&2
    exit 1
fi
echo "[info] lightdm 已启用: display-manager.service + multi-user.target.wants 软链就位"

# --- ★ dbus.socket 手工落链 (2026-12-27 cm3588-nas 上机实测教训) ---
# deepin crimson 的 dbus 1.16.2-2deepin1 打包怪癖: dbus.socket 单元没有 [Install] 段,
# postinst 也没有 deb-systemd-helper enable (Debian 上游有), 结果系统里没有任何东西
# 把它挂进 sockets.target.wants。dbus.service 是 Type=notify + --address=systemd:
# 的 socket 激活服务, socket 不在 = 开机 D-Bus 系统总线永远起不来,
# logind / NetworkManager / DDE / 首启向导全线连锁 FAILED。
# 没有 [Install] 所以 systemctl enable 也救不了, 只能直接 ln。
mkdir -p /etc/systemd/system/sockets.target.wants
ln -sf /usr/lib/systemd/system/dbus.socket /etc/systemd/system/sockets.target.wants/dbus.socket
if [ ! -e /etc/systemd/system/sockets.target.wants/dbus.socket ]; then
    echo "[FATAL] dbus.socket 未启用, 开机将无 D-Bus 系统总线 (桌面/首启必挂)" >&2
    exit 1
fi
echo "[info] dbus.socket 已启用: sockets.target.wants 软链就位"

# --- ★ dbus 单元 override (2026-12-27 第二轮上机实测) ---
# 补了 wants 链后重烧, socket 能 Listening, 但 dbus.service 仍反复 FAILED,
# 且日志尾部出现一次 "Failed to listen on dbus.socket"。deepin 的 dbus.socket
# 被砍成只剩 ListenStream 一行: 没有 RuntimeDirectory, /run/dbus 全靠
# tmpfiles 建, 与 socket 绑定存在时序竞争 -> 偶发 ENOENT 监听失败。
# 另 dbus.service 是 Type=notify, 若板上 dbus-daemon 不发 READY 会卡满 90s
# 超时判死; Type=exec 在 exec 成功即判启动, 对 socket 激活客户端无损
# (连接先排 socket 队列), 两种失败形态一并兜住。
mkdir -p /etc/systemd/system/dbus.socket.d
cat > /etc/systemd/system/dbus.socket.d/override.conf <<'EOV'
[Socket]
RuntimeDirectory=dbus
RuntimeDirectoryMode=0755
EOV
mkdir -p /etc/systemd/system/dbus.service.d
cat > /etc/systemd/system/dbus.service.d/override.conf <<'EOV'
[Service]
Type=exec
EOV
if [ ! -s /etc/systemd/system/dbus.socket.d/override.conf ] || \
   [ ! -s /etc/systemd/system/dbus.service.d/override.conf ]; then
    echo "[FATAL] dbus 单元 override 未写入, 首启 D-Bus 可能超时/监听竞态复发" >&2
    exit 1
fi
echo "[info] dbus.socket/dbus.service override 已写入 (RuntimeDirectory + Type=exec)"

# --- ★ dbus-daemon-launch-helper 属主/权限强制校正 (2026-12-28 cm3588-nas 实测) ---
# deepin crimson 的 dbus postinst 在 chroot 批量装包语境下把 helper 属组写成了
# root:kvm (-rwsr-xr--), messagebus 作为 other 只有 r 没有 x ->
# 安装器私有系统总线 (lightdm session-child 拉起的无 systemd 集成 dbus-daemon)
# 走 servicehelper 激活 org.freedesktop.login1 时 "Launch helper exited with
# unknown return code 1" -> pam_systemd 建会话失败 -> 首启向导报错。
# systemd 直通的请求 (第一次 fprintd 激活) 不经 helper, 所以现象是"时好时坏"。
for _lh in /usr/lib/dbus-1.0/dbus-daemon-launch-helper \
           /usr/libexec/dbus-1/dbus-daemon-launch-helper; do
    if [ -f "$_lh" ]; then
        chown root:messagebus "$_lh"
        chmod 4750 "$_lh"
        _mode=$(stat -c '%U:%G %a' "$_lh")
        case "$_mode" in
            "root:messagebus 4750") echo "[info] $_lh -> $_mode" ;;
            *) echo "[FATAL] $_lh 权限校正失败: $_mode (期望 root:messagebus 4750)" >&2; exit 1 ;;
        esac
    fi
done

# --- ★ ssh 主机密钥权限收敛 (2026-12-28 cm3588-nas 实测) ---
# ssh-keygen -A / postinst 生成的私钥若被 other/group 可读, sshd 会
# "This private key will be ignored" -> "no hostkeys available -- exiting",
# 表现为 enable 了也连不上 22 端口。打包前统一压到 600/644。
if ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
    chmod 600 /etc/ssh/ssh_host_*_key
    chmod 644 /etc/ssh/ssh_host_*_key.pub 2>/dev/null || true
    if [ -n "$(find /etc/ssh -maxdepth 1 -name 'ssh_host_*_key' ! -perm 600 2>/dev/null)" ]; then
        echo "[FATAL] 仍有 others 可读的 ssh 主机私钥, sshd 将拒绝启动" >&2
        exit 1
    fi
    echo "[info] ssh 主机密钥权限已收敛 (私钥 600 / 公钥 644)"
fi

# --- ★ sshd 的 PAM 认证栈绕开 pam_deepin_authentication (2026-12-28 cm3588-nas 实测) ---
# deepin crimson 的 common-auth 首行是 pam_deepin_authentication.so (default=die):
# 它必须先连上 D-Bus 系统总线才能出结果。实测装机后总线一旦被卡死的激活拖垮
# (见 diskencrypt 屏蔽块), sshd 侧就会连抛
# "Failed to connect to system bus: Connection refused" -> 密码全被拒,
# 而桌面登录走的是另一条时序还能凑合。NAS 场景 ssh 是命脉, 给 /etc/pam.d/sshd
# 换成标准 pam_unix 三件套, 不再依赖 deepin 认证服务; 桌面/oem 栈保持原样。
# ★ 必须用 [success=1] 而非传统 [success=2]: crimson 的 PAM 实现把 skip=2 越界
# 处理成默认拒绝 (实测同一三件套 success=2 被拒、success=1 通过, 且 journal 里
# 只有 "username obtained" 一行、pam_unix 从不打密码相关日志)。success=1 只跳过
# 紧随其后的 requisite pam_deny, 恰好落在 required pam_permit 上, 语义安全。
# 也不用 try_first_pass: 该栈只有 pam_unix 一个取密模块, 加它反而误导无 token 可用。
sed -i 's|^@include common-auth|auth        [success=1 default=ignore]       pam_unix.so nullok\nauth        requisite                       pam_deny.so\nauth        required                        pam_permit.so|' /etc/pam.d/sshd
if ! grep -q 'success=1 default=ignore.*pam_unix.so nullok' /etc/pam.d/sshd; then
    echo "[FATAL] /etc/pam.d/sshd 改写失败, 远程登录将依赖 deepin 认证总线" >&2
    exit 1
fi
echo "[info] /etc/pam.d/sshd 已改为 pam_unix 直验 (success=1 三件套, 绕开 pam_deepin_authentication)"

# --- ★ 密码哈希算法降级为 SHA512 (2026-12-28 cm3588-nas 实测) ---
# crimson 的 /etc/login.defs 默认 ENCRYPT_METHOD YESCRYPT, passwd/chpasswd
# 强制写 $y$ 哈希; 但卡上 libcrypt.so.1.1.0 验不了 $y$, 一切走 pam_unix 的
# 认证 (sshd/sudo) 必失败——桌面登录因走 pam_deepin_authentication 守护进程
# 自校验而幸存, 极具迷惑性。改成 SHA512 后向导建的用户哈希直接可被 pam_unix 校验。
if [ -f /etc/login.defs ]; then
    sed -i 's/^ENCRYPT_METHOD[[:space:]]\+.*/ENCRYPT_METHOD SHA512/' /etc/login.defs
    if ! grep -q '^ENCRYPT_METHOD SHA512' /etc/login.defs; then
        echo "[FATAL] /etc/login.defs ENCRYPT_METHOD 改写失败, 新用户将写 \$y\$ 哈希导致 sshd/sudo 全灭" >&2
        exit 1
    fi
    echo "[info] /etc/login.defs ENCRYPT_METHOD -> SHA512"
fi

# --- ★ common-auth 里 pam_deepin 失败不再 die (2026-12-28 cm3588-nas 实测) ---
# 原行 [success=3 auth_err=done new_authtok_reqd=ok ignore=ignore default=die]:
# deepin-authentication 守护进程或系统总线一挂, 所有 @include common-auth 的
# 服务 (sudo/oem 栈) 直接 PAM 严重错误中止。改 default=ignore 让认证降级继续
# 走后面的 pam_unix, 与 sshd 栈同一思路。注意选项在模块名之前, 正则按行匹配再替换。
sed -i '/pam_deepin_authentication/ s/default=die/default=ignore/' /etc/pam.d/common-auth
if grep -q 'pam_deepin_authentication' /etc/pam.d/common-auth && \
   grep 'pam_deepin_authentication' /etc/pam.d/common-auth | grep -q 'default=die'; then
    echo "[FATAL] /etc/pam.d/common-auth 仍保留 default=die, 总线故障时 sudo 将整体不可用" >&2
    exit 1
fi
echo "[info] /etc/pam.d/common-auth pam_deepin 已降级为 default=ignore"

# --- ★ 屏蔽 diskencrypt 假死单元 (2026-12-28 cm3588-nas 实测) ---
# deepin-filemanager-diskencrypt.service 是 Type=dbus, 进程能起但从不认领
# org.deepin.Filemanager.DiskEncrypt 名 (ARM 上无加密任务, ResumeEncryptWorker
# 空转), systemd 侧 start job 挂 350s+, dbus 侧每次激活吃满 25s 超时;
# 首启会话被拖垮后 lightdm session-child 会退化成给每个会话拉一个
# 私有假系统总线 (无 systemd 集成, servicehelper 全 Permission denied),
# 后续一切会话内 D-Bus 服务连锁烂掉。直接 mask, 让激活请求秒失败。
ln -sf /dev/null /etc/systemd/system/deepin-filemanager-diskencrypt.service
echo "[info] deepin-filemanager-diskencrypt.service 已 mask"

# --- ★ USB 自动挂载兜底 (2026-12-29 cm3588-nas 实测) ---
# DDE 会话栈 (dsg/DConfig 资源缺失 + xsettings DPI 坏值) 导致文件管理器
# 不会自动拉起, U 盘插入后无人挂载。不依赖桌面组件, 用 udev 给 USB 分区
# 挂 systemd 实例单元, 经 udisks2 挂载到 /media/<标签> (DFM 打开后同样可见)。
mkdir -p /etc/udev/rules.d /usr/local/sbin
cat > /etc/udev/rules.d/80-usb-automount.rules <<'UDEV'
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[a-z][0-9]", SUBSYSTEMS=="usb", ENV{ID_FS_USAGE}=="filesystem", TAG+="systemd", ENV{SYSTEMD_WANTS}+="usb-automount@%k.service"
UDEV
cat > /usr/local/sbin/usb-automount <<'AMNT'
#!/bin/bash
op=mount
if [ "$1" = "--umount" ]; then op=umount; shift; fi
[ -b "/dev/${1:-}" ] || exit 0
for i in 1 2 3 4 5 6 7 8 9 10; do systemctl is-active --quiet udisks2 && break; sleep 1; done
exec udisksctl $op -b "/dev/$1"
AMNT
chmod 755 /usr/local/sbin/usb-automount
cat > /etc/systemd/system/usb-automount@.service <<'AUNIT'
[Unit]
Description=Auto-mount USB device %i
After=udisks2.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/usb-automount %i
ExecStop=/usr/local/sbin/usb-automount --umount %i
AUNIT
echo "[info] USB 自动挂载 (udev + usb-automount@.service) 已就位"

# --- ★ 强制 GDK 缩放, 绕开坏 xsettings DPI (2026-12-29 cm3588-nas 实测) ---
# 会话里 xsettings 的 Qt/DPI 与 Xft/DPI 均为无效值, GTK 按 0 尺寸请求图标,
# librsvg 报 "rendering error: InvalidSize", gedit 在 ensure_surface_for_gicon
# 处 g_assert 直接 abort (控制中心闪退同源)。GDK_SCALE 环境变量优先级高于
# xsettings, 写进 /etc/environment 让所有 PAM 会话继承。
if ! grep -q '^GDK_SCALE=' /etc/environment 2>/dev/null; then
    printf 'GDK_SCALE=1\nGDK_DPI_SCALE=1\n' >> /etc/environment
fi
echo "[info] /etc/environment 已注入 GDK_SCALE/GDK_DPI_SCALE"

# --- ★ 补齐安装器首启依赖的两个 etc 文件 (2026-12-27 cm3588-nas 实测) ---
# deepin-installer 的 first-boot-preinit 开头 source init_environment.sh, 里面:
#   DI_OS_VERSION_ENV="V$(cat /etc/deepin-version | grep Version | awk -F= '{print $2}')"
#   DI_REPO_BASE_NAME_ENV=$(cat /etc/immutable.conf/base-name)
# /etc/deepin-version 本应由 deepin-desktop-base postinst 的 update-alternatives 建链
# (目标 /usr/lib/deepin/desktop-version 里就是 Version=25), 但 chroot 批量装包时
# configure 分支没跑到, 链缺失 -> DI_OS_VERSION_ENV 变空壳 "V";
# /etc/immutable.conf/base-name 则是官方 ISO 构建期产物, deb 仓库根本不提供。
# 两者缺失会让首启向导 preinit 拿不到版本/仓库上下文, 安装器界面不弹。
if [ -f /usr/lib/deepin/desktop-version ]; then
    update-alternatives --install /etc/deepin-version \
        deepin-version /usr/lib/deepin/desktop-version 50 2>/dev/null \
        || ln -sf /usr/lib/deepin/desktop-version /etc/deepin-version
else
    printf '[Release]\nVersion=25\nType=Desktop\n' > /etc/deepin-version
fi
mkdir -p /etc/immutable.conf
[ -s /etc/immutable.conf/base-name ] || echo "deepin" > /etc/immutable.conf/base-name
# 2026-12-31 实测: crimson 上游 deepin-desktop-base 已把 desktop-version 升到 Version=27,
# 写死 ^Version=25 校验会误杀整条 2a。安装器只需要拿得到一个非空版本号(自行拼 "V<数字>"),
# 故校验放宽为任意数字版本; 文件缺失的兜底仍按交付基线写 25。
VNUM=$(grep -m1 '^Version=' /etc/deepin-version 2>/dev/null | awk -F= '{print $2}')
if ! printf '%s' "$VNUM" | grep -qE '^[0-9]+$'; then
    echo "[FATAL] /etc/deepin-version 无效 (Version='$VNUM'), 首启安装器将拿不到版本号" >&2
    exit 1
fi
[ "$VNUM" = "25" ] || echo "[warn] 上游 desktop-version 是 V$VNUM (非交付基线 V25), 按上游值出货"
echo "[info] deepin-version (V$VNUM) / immutable.conf/base-name 已就位"

# --- 调试模式 (仅当 JOURNAL_REMOTE 非空): journald 远程转发 + dbus 失败现场落盘 ---
if [ -n "${JOURNAL_REMOTE}" ]; then
    mkdir -p /etc/systemd/journald.conf.d
    cat > /etc/systemd/journald.conf.d/99-remote-log.conf <<EOJ
[Journal]
RemoteWrite=${JOURNAL_REMOTE}
EOJ
    cat > /etc/systemd/system/dbus-debug-capture.service <<EOD
[Unit]
Description=Capture dbus failure details to /root/dbus-debug.txt
After=dbus.service network-online.target
Wants=dbus.service

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'sleep 25; { echo "=== status ==="; systemctl status dbus.service dbus.socket --no-pager -l; echo "=== journal ==="; journalctl -b -u dbus.service -u dbus.socket --no-pager; } > /root/dbus-debug.txt 2>&1'

[Install]
WantedBy=multi-user.target
EOD
    mkdir -p /etc/systemd/system/multi-user.target.wants
    ln -sf /etc/systemd/system/dbus-debug-capture.service \
        /etc/systemd/system/multi-user.target.wants/dbus-debug-capture.service
    echo "[info] 调试模式已启用: journald -> ${JOURNAL_REMOTE}, dbus-debug-capture 已挂载"
fi

# --- 放置 VA-API 硬解 post-install 脚本 (板子上首次启动后手动执行) ---
if [ -d /packages/post-install ]; then
    install -d -m 755 /opt/post-install
    cp /packages/post-install/*.sh /opt/post-install/
    chmod +x /opt/post-install/*.sh
    for u in /home/*/; do
        install -d -m 755 "$u/Desktop" 2>/dev/null || true
    done
fi

# --- 清理 ---
apt clean
rm -rf /var/lib/apt/lists/*
history -c
INNER

    chroot_run /.step-desktop.sh || die "2a chroot 脚本中途失败 (桌面/安装器包没装齐?) —— 后续定制未生效, 不要继续打包"
    rm -f "$ROOTFS_DIR/.step-desktop.sh"

    # --- deepin 影院 rkmpp: 改 dsg 元数据默认值 (★ 宿主侧, 不依赖 chroot 内 python3) ---
    # deepin-movie 装完(上面的 chroot)后 $ROOTFS_DIR 里才有这个文件; 此时用**宿主 python3**改写,
    # 宿主一定能访问 $ROOTFS_DIR, 且避免"chroot 内无 python3 导致静默跳过"的坑。
    # 作用: DConfig 无用户覆盖时回退到此默认 => 新用户首启即 hwdec=rkmpp-copy, 无需 daemon 会话。
    MINIMODE_JSON="$ROOTFS_DIR/usr/share/dsg/configs/org.deepin.movie/org.deepin.movie.minimode.json"
    if [ ! -f "$MINIMODE_JSON" ]; then
        warn "未找到 $MINIMODE_JSON (deepin-movie 未装上?), 跳过 playConfigHandling 默认值改写"
    elif ! command -v python3 >/dev/null 2>&1; then
        warn "宿主无 python3, 跳过 playConfigHandling 默认值改写"
    else
        python3 - "$MINIMODE_JSON" <<'PY'
import json, sys
p = sys.argv[1]
try:
    with open(p, encoding='utf-8') as f:
        d = json.load(f)
    # ★ DSG 格式: 顶层只有 magic/version/contents, 真正的配置项嵌在 **contents** 之下
    #   (实测: /usr/share/dsg/configs/org.deepin.movie/org.deepin.movie.minimode.json)
    #   直接取 d['playConfigHandling'] 会得到 None => 静默跳过, rkmpp 固化失效。
    #   兼容两种结构: 有 contents 用它, 没有则按扁平结构处理。
    holder = d.get('contents') if isinstance(d.get('contents'), dict) else d
    node = holder.get('playConfigHandling')
    if isinstance(node, dict) and node.get('value', '') == '':
        node['value'] = 'hwdec=rkmpp-copy'
        with open(p, 'w', encoding='utf-8') as f:
            json.dump(d, f, ensure_ascii=False, indent=2)
        print('[info] playConfigHandling.value 已改为 hwdec=rkmpp-copy')
    else:
        print('[info] playConfigHandling 已是目标值或结构不符, 跳过')
except Exception as e:
    print('[warn] 修改 dsg 元数据失败(不影响构建):', e)
PY
        # 校验: 改完必须真的能读到目标值, 否则视为失败并显式告警(不做静默跳过)
        if grep -q '"playConfigHandling"' "$MINIMODE_JSON" 2>/dev/null &&
           grep -q 'hwdec=rkmpp-copy' "$MINIMODE_JSON" 2>/dev/null; then
            log "deepin 影院 rkmpp: playConfigHandling 默认值已固化为 hwdec=rkmpp-copy"
        else
            warn "deepin 影院 rkmpp: playConfigHandling 改写后校验未通过, 请检查 $MINIMODE_JSON"
        fi
    fi

    log "第 2a 步完成"
}

#===============================================================================
# 第 2b 步: chroot 装内核 + u-boot deb (debs/<board>/ 优先, packages/boot/ 兼容)
#===============================================================================
step_kernel() {
    # 目标: rootfs 目录 (默认) 或 通用母本 ext4 的挂载点 (由 step_kernel_ext4 设置)
    local T="${KERNEL_TARGET_DIR:-$ROOTFS_DIR}"
    [ -d "$T/etc" ] || die "未找到 $T, 请先运行 --base"
    if [ "$T" != "$ROOTFS_DIR" ]; then
        log "第 2b 步: chroot 装内核 + u-boot (目标: ext4 挂载点 $T)"
    else
        log "第 2b 步: chroot 装内核 + u-boot"
    fi

    # 板卡 deb 目录: debs/<BOARD_ID>/ 优先 (按板卡名称归档), packages/boot/ 兜底
    local DEB_DIR N_DEB
    DEB_DIR=$(board_deb_dir) || die "找不到板卡 $BOARD_ID 的内核/u-boot deb
    需要: debs/$BOARD_ID/*.deb  (推荐, 按板卡名归档)  或  packages/boot/*.deb
    导入: ./debs/import-from-armbian.sh $BOARD_ID"
    N_DEB=$(ls "$DEB_DIR"/*.deb 2>/dev/null | wc -l | tr -d ' ')
    [ "$N_DEB" -ge 2 ] || die "$DEB_DIR 下只有 $N_DEB 个 deb, 至少需要 linux-image + linux-dtb"
    log "内核/u-boot deb: $DEB_DIR ($N_DEB 个)"
    ls "$DEB_DIR"/*.deb 2>/dev/null | sed 's/^/      /'
    board_uboot_deb "$DEB_DIR" >/dev/null 2>&1 || \
        warn "$DEB_DIR 里没有匹配本板的 u-boot 包 (第 4 步合成镜像会失败)"

    [ -d overlay ] && cp -rpf overlay/. "$T/" 2>/dev/null || true

    cat > "$T/.step-kernel.sh" <<'INNER'
set -e
export DEBIAN_FRONTEND=noninteractive
APT_INSTALL="apt install -fy --allow-downgrades"

apt update

# --- deepin 的 update-initramfs 是双层包装 (wrapper → .real → .real.real),
#     chroot 里缺 .real.real 真身, 用 mkinitramfs 写兼容层 (内核 postinst 依赖) ---
if [ -f /usr/sbin/update-initramfs.real ] && [ ! -e /usr/sbin/update-initramfs.real.real ]; then
    cat > /usr/sbin/update-initramfs.real.real <<'UEOF'
#!/bin/sh
# update-initramfs.real.real 兼容层: 把调用转给 mkinitramfs
KVER=""; MODE=""
prev=""
for a in "$@"; do
    [ "$prev" = "-k" ] && KVER="$a"
    case "$a" in -c|-u) MODE="$a" ;; -d) MODE="-d" ;; esac
    prev="$a"
done
[ "$KVER" = "all" ] && KVER=$(ls /lib/modules 2>/dev/null | sort -V | tail -1)
[ -z "$KVER" ] && KVER=$(ls /lib/modules 2>/dev/null | sort -V | tail -1)
[ -z "$KVER" ] && exit 0
if [ "$MODE" = "-d" ]; then
    rm -f "/boot/initrd.img-$KVER"
else
    mkinitramfs -o "/boot/initrd.img-$KVER" "$KVER" || true
fi
exit 0
UEOF
    chmod +x /usr/sbin/update-initramfs.real.real
    echo "[info] 已创建 update-initramfs.real.real 兼容层"
fi

# --- ★ 先放一个安全占位 hook (必须在 dpkg -i 之前!) ---
# 内核包的 postinst 里就会跑 update-initramfs; 若此时 /etc/initramfs-tools/hooks/
# 里还留着旧版 hook (缺 source hook-functions → copy_exec not found), 第一次生成
# initrd 必然失败:
#   /etc/initramfs-tools/hooks/deepin-fix-root: 6: copy_exec: not found
#   E: /etc/initramfs-tools/hooks/deepin-fix-root failed with return 127
# 完整版 (带 local-premount 兜底) 在 dpkg -i 之后覆盖写入; 这里只保证 postinst
# 阶段不炸 (实测 2026-10-31: 有占位后 postinst 一路干净, 最终 initrd 仍含兜底)。
mkdir -p /etc/initramfs-tools/hooks
cat > /etc/initramfs-tools/hooks/deepin-fix-root <<'HF0'
#!/bin/sh
[ -r /usr/share/initramfs-tools/hook-functions ] && . /usr/share/initramfs-tools/hook-functions
exit 0
HF0
chmod +x /etc/initramfs-tools/hooks/deepin-fix-root

# --- 安装 packages/boot/ 下全部 deb (内核 + dtb + u-boot 包) ---
dpkg -i /packages/boot/*.deb || $APT_INSTALL

# --- Rockchip 多媒体相关 deb (可选, packages/ 子目录) ---
for d in /packages/*.deb /packages/rga2/*.deb /packages/mpp/*.deb /packages/gst-rkmpp/*.deb; do
    [ -e "$d" ] && $APT_INSTALL $d || true
done

# --- ★ 恢复 deepin-fix-root initramfs hook (2026-09-12 回归修复) ---
# 完整版 (占位版已在 dpkg -i 之前写入, 保证 postinst 那次 initrd 生成不失败)。
# 9/11 加过、后续脚本改动中丢失。作用: 在 initramfs 的 local-premount 阶段主动
# 补齐 /dev/disk/by-label、by-uuid、by-partuuid 软链并解析 cmdline 的 root= 兜底,
# 避开 eMMC GPT 主备错位时 udev 软链晚于 initramfs 解析的窗口, 让 LABEL/UUID/
# PARTUUID 都能稳定挂载。设备名 root=/dev/mmcblk0p1 也会被这里的等待循环兜底。
mkdir -p /etc/initramfs-tools/hooks /etc/initramfs-tools/scripts/local-premount
cat > /etc/initramfs-tools/hooks/deepin-fix-root <<'HF'
#!/bin/sh
# 必须自己 source hook-functions —— initramfs-tools 的 hook 是当独立脚本执行的,
# 不会预先把 copy_exec 等函数导入环境。缺这一行会报:
#   .../deepin-fix-root: 6: copy_exec: not found
#   E: .../deepin-fix-root failed with return 127
# 而 mkinitramfs 一旦非零退出, 本次 initrd 就不会重新生成,
# local-premount/00-deepin-fix-root 也就永远进不了 initramfs (实测 2026-10-30)。
[ -r /usr/share/initramfs-tools/hook-functions ] && . /usr/share/initramfs-tools/hook-functions
# 不用 set -e、不做硬失败: 本 hook 只是"锦上添花", 绝不能拖垮整次 mkinitramfs
for b in blkid findfs; do
    if command -v "$b" >/dev/null 2>&1 && command -v copy_exec >/dev/null 2>&1; then
        copy_exec "$b" "/sbin/$b" || true
    fi
done
exit 0
HF
chmod +x /etc/initramfs-tools/hooks/deepin-fix-root

cat > /etc/initramfs-tools/scripts/local-premount/00-deepin-fix-root <<'LP'
#!/bin/sh
# 主动补齐 /dev/disk/by-label,by-uuid,by-partuuid 软链, 并解析 cmdline root= 兜底,
# 避开 eMMC GPT 主备错位导致 udev 软链晚于 initramfs 解析的窗口。
PRIMARY_ROOT=""
for x in $(cat /proc/cmdline 2>/dev/null); do
    case "$x" in root=*) PRIMARY_ROOT="${x#root=}" ;; esac
done

# 让 blkid 扫全盘并触发 udev 规则建软链
blkid >/dev/null 2>&1 || true

# 重试至多 30s, 等 by-label/by-uuid/by-partuuid 软链出现
i=0
while [ "$i" -lt 30 ]; do
    if [ -e "/dev/disk/by-partuuid/$PRIMARY_ROOT" ] || \
       [ -e "/dev/disk/by-label/$PRIMARY_ROOT" ] || \
       [ -e "/dev/disk/by-uuid/$PRIMARY_ROOT" ]; then
        break
    fi
    blkid >/dev/null 2>&1 || true
    i=$((i+1)); sleep 1
done

# 兜底: 若 cmdline 是设备名(如 /dev/mmcblk0p1), 直接等内核枚举出块设备节点
if echo "$PRIMARY_ROOT" | grep -q '^/dev/'; then
    i=0
    while [ ! -b "$PRIMARY_ROOT" ] && [ "$i" -lt 30 ]; do
        i=$((i+1)); sleep 1
    done
fi
LP
chmod +x /etc/initramfs-tools/scripts/local-premount/00-deepin-fix-root

# --- 刷新 initramfs (内核安装一般已自动触发, 双保险) ---
KVER=$(ls /lib/modules/ | sort -V | tail -1)
[ -n "$KVER" ] && update-initramfs -u -k "$KVER" || true

# 自检: initrd 是否真的生成 / 是否真的带上了 00-deepin-fix-root 兜底脚本
if [ -n "$KVER" ]; then
    if [ ! -s "/boot/initrd.img-$KVER" ]; then
        echo "[warn] initrd 缺失: /boot/initrd.img-$KVER (mkinitramfs 失败?)"
    elif command -v lsinitramfs >/dev/null 2>&1; then
        if lsinitramfs "/boot/initrd.img-$KVER" 2>/dev/null | grep -q 'local-premount/00-deepin-fix-root'; then
            echo "[info] initramfs 已含 local-premount/00-deepin-fix-root (root= 兜底生效)"
        else
            echo "[warn] initramfs 未含 00-deepin-fix-root, root= 兜底不会生效"
        fi
    fi
fi

# --- ★ 系统更新防护 (2026-09-11 实测教训) ---
# GUI 更新走 deepin-immutable-ctl, 其更新清单自己定版本 (apt download pkg=ver),
# apt pin 拦不住, 会把 SIG 版 ffmpeg (带 rkmpp) 顶成主线版; hwe-25 源本质是
# 推新内核的通道。三道防线: hold(1) + rkmpp-guard 自愈(2), pin 已在桌面段写过。
HWE_LINE="deb https://community-packages.deepin.com/hwe-25/ unstable main community commercial"
grep -q "hwe-25" /etc/apt/sources.list || echo "$HWE_LINE" >> /etc/apt/sources.list
dpkg -l 2>/dev/null | awk '/^ii  linux-(image|headers|dtb)-vendor/{print $2}' | xargs -r apt-mark hold
apt-mark hold ffmpeg libavcodec60 libavformat60 libavfilter9 libavdevice60 \
              libavutil58 libpostproc57 libswresample4 libswscale7 2>/dev/null || true

install -m 755 /dev/stdin /usr/local/sbin/rkmpp-guard.sh <<'GUARD'
#!/bin/bash
# rkmpp-guard: 检测 rkmpp 解码器被系统更新顶掉后自动降级回 SIG 版
N=$(ffmpeg -decoders 2>/dev/null | grep -c rkmpp)
[ "$N" -ge 10 ] && exit 0
# 版本号优先取 apt pin (1001) 指向的 SIG 版, 取不到再用硬编码兜底
V=$(apt-cache policy ffmpeg 2>/dev/null | grep -oE '\*{3} [^ ]+' | awk '{print $2}')
[ -z "$V" ] && V=7:6.1.1-2deepin5.1
logger -t rkmpp-guard "rkmpp 解码器=$N, 自动降级回 $V"
{
    echo "[$(date '+%F %T')] rkmpp=$N, 降级开始 -> $V"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades \
        ffmpeg=$V libavcodec60=$V libavformat60=$V libavfilter9=$V \
        libavdevice60=$V libavutil58=$V libpostproc57=$V \
        libswresample4=$V libswscale7=$V
    echo "[$(date '+%F %T')] rc=$?, 现在 $(ffmpeg -decoders 2>/dev/null | grep -c rkmpp) 个 rkmpp 解码器"
} >> /var/log/rkmpp-guard.log 2>&1
exit 0
GUARD
install -m 644 /dev/stdin /etc/systemd/system/rkmpp-guard.service <<'GSVC'
[Unit]
Description=Restore rkmpp-enabled ffmpeg if system update downgraded it

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rkmpp-guard.sh
GSVC
install -m 644 /dev/stdin /etc/systemd/system/rkmpp-guard.timer <<'GTMR'
[Unit]
Description=Daily guard: ffmpeg rkmpp must survive system updates

[Timer]
OnBootSec=10min
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
GTMR
# chroot 里 systemctl enable 不可靠, 直接建 timers.target.wants 软链接
mkdir -p /etc/systemd/system/timers.target.wants
ln -sf /etc/systemd/system/rkmpp-guard.timer \
       /etc/systemd/system/timers.target.wants/rkmpp-guard.timer

apt clean
rm -rf /var/lib/apt/lists/*
history -c
INNER

    DEB_OVERRIDE_DIR="$DEB_DIR"
    local SAVED_ROOT="${CHROOT_ROOT:-}"
    [ "$T" != "$ROOTFS_DIR" ] && CHROOT_ROOT="$T"
    chroot_run /.step-kernel.sh || die "2b chroot 脚本失败 (内核/u-boot 安装未完成)"
    CHROOT_ROOT="$SAVED_ROOT"
    DEB_OVERRIDE_DIR=""
    rm -f "$T/.step-kernel.sh"
    # 从 ext4 装内核时: 清掉 chroot 临时文件, 否则 qemu 静态二进制会留在镜像里
    if [ "$T" != "$ROOTFS_DIR" ]; then
        rm -f "$T/usr/bin/qemu-aarch64-static" "$T/etc/resolv.conf.bak" \
              "$T/etc/apt/apt.conf.d/99-build-no-cnf"
    fi
    # rootfs 里的 /packages 仅是中转站, 清掉避免 ~600MB deb 被打进镜像
    if [ "${CLEAN_ROOTFS_PACKAGES:-yes}" = "yes" ]; then
        rm -rf "$T/packages"
        log "已清理 rootfs /packages (中转 deb 不进镜像; 关闭: CLEAN_ROOTFS_PACKAGES=no)"
    fi
    log "第 2b 步完成"
}

#===============================================================================
# 第 2c 步: RKMPP + mpv 硬解栈 (源码编译)
#-------------------------------------------------------------------------------
# 为什么必须自编译 (2026-10-30 h96 构建实测):
#   本脚本原本依赖 deepin-ports 源里带 rkmpp 的 SIG 版 ffmpeg + rkmpp-guard 兜底。
#   但实测该源 GPG 校验失败 (`NO_PUBKEY 30ACC3A7C01F41BB`) => apt 直接忽略该源
#   => SIG ffmpeg 从未装上 => 成品镜像里 ffmpeg 是普通 VAAPI 版(2025-07-02, 330KB),
#   没有 rkmpp 解码器、没有 librockchip_mpp、更没有 mpv, rkmpp-guard 全程空转。
#   故改用资料库实测通过的路线(rockchip RK35xx X11 RKMPP+mpv 一键硬解栈):
#     mpp(jellyfin-mpp) -> rkrga(jellyfin-rga) -> ffmpeg-rockchip -> mpv(v0.41.0 + mpp.patch)
#
# 耗时: qemu 模拟下约 3-5 小时 (mpp ~20m / rkrga ~2m / ffmpeg-rockchip ~3h / mpv ~1h)。
# 前置: 与本脚本同目录的 rkmpp/ (rk35xx-rkmpp-mpv-build.sh + mpp.patch)
# 产物: /usr/local/bin/{mpv,ffmpeg} + /usr/local/lib/ffmpeg-rkmpp + /etc/mpv/mpv.conf
# 关闭: RKMPP_STACK=no (完整流程会跳过本步)
# 捷径: rkmpp/debs/ 下有预编硬解栈 deb 时, 先安装再走同一道复核门槛;
#       单包 rkmpp-stack_*_arm64.deb (build-rkmpp.yml ARM runner 产物, 含 mpv),
#       或加放 mpv-rkmpp_*_arm64.deb 成双包 (rkmpp-deb-scaffold 拆分档) 均可;
#       复核不过自动回落源码编译 (RKMPP_DEB=no 强制编译)。
#===============================================================================
step_rkmpp() {
    local SCRIPT_DIR ASSET_DIR
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    ASSET_DIR="${RKMPP_ASSET_DIR:-$SCRIPT_DIR/rkmpp}"
    [ -f "$ASSET_DIR/rk35xx-rkmpp-mpv-build.sh" ] || die "缺少 rkmpp 资产: $ASSET_DIR/rk35xx-rkmpp-mpv-build.sh"
    [ -f "$ASSET_DIR/mpp.patch" ]                 || die "缺少 rkmpp 补丁: $ASSET_DIR/mpp.patch"
    [ -d "$ROOTFS_DIR/etc" ]                      || die "未找到 $ROOTFS_DIR, 请先跑第 1/2a/2b 步"

    log "第 2c 步: RKMPP + mpv 硬解栈 (优先预编 deb 捷径, 否则 qemu 模拟源码编译 3-5 小时)"

    # --- 共用复核 (不采信自报; 预编包捷径与源码编译同一门槛) ---
    rkmpp_verify() {
        cat > "$ROOTFS_DIR/.step-rkmpp-verify.sh" <<'VIN'
H=$(/usr/local/bin/mpv --hwdec=help 2>/dev/null | grep -c rkmpp)
D=$(/usr/local/bin/ffmpeg -hide_banner -decoders 2>/dev/null | grep -c '_rkmpp')
[ -x /usr/local/bin/mpv ] || H=0
[ -x /usr/local/bin/ffmpeg ] || D=0
echo "RKMPP_VERIFY hwdec=${H:-0} decoders=${D:-0}"
exit 0
VIN
        local vout hwdec dec
        vout=$(chroot_run /.step-rkmpp-verify.sh 2>&1 | tr -d '\r')
        rm -f "$ROOTFS_DIR/.step-rkmpp-verify.sh"
        hwdec=$(echo "$vout" | sed -n 's/.*hwdec=\([0-9]*\).*/\1/p' | tail -1)
        dec=$(echo "$vout" | sed -n 's/.*decoders=\([0-9]*\).*/\1/p' | tail -1)
        log "复核: mpv hwdec rkmpp 项=$hwdec, ffmpeg *_rkmpp 解码器=$dec"
        # 门槛: hwdec>=1 且 解码器>=8 (h264/hevc/vp9/av1 及其变体)
        [ "${hwdec:-0}" -ge 1 ] && [ "${dec:-0}" -ge 8 ]
    }

    # --- 共用收尾 ---
    rkmpp_finish() {
        # 保留构建日志, 清掉编译中间产物 (约 2-3G, 不能进镜像)
        mkdir -p logs
        [ -f "$ROOTFS_DIR/root/rkmpp-build/build.log" ] && \
            cp -f "$ROOTFS_DIR/root/rkmpp-build/build.log" "logs/rkmpp-build-$(date +%Y%m%d-%H%M%S).log" || true
        rm -rf "$ROOTFS_DIR/root/rkmpp-build" "$ROOTFS_DIR/root/rkmpp-src"

        # CMA 兜底: 4K 流畅前提 (deepin 走 extlinux APPEND, 主流程已含 cma=512M; 这里只做校验)
        if [ -f "$ROOTFS_DIR/boot/extlinux/extlinux.conf" ]; then
            grep -q 'cma=' "$ROOTFS_DIR/boot/extlinux/extlinux.conf" \
                || warn "extlinux.conf 无 cma=512M, 4K 播放可能掉帧"
        fi

        log "第 2c 步完成: /usr/local/bin/mpv (rkmpp 后端) + ffmpeg-rockchip 已就绪"
    }

    # --- 预编 deb 捷径: 单包模式 (CI 自编 rkmpp-stack, 含 mpv) 或
    #     双包模式 (scaffold 拆分档: rkmpp-stack 不含 mpv + mpv-rkmpp 依赖同版本锁) ---
    if [ "${RKMPP_DEB:-auto}" != "no" ]; then
        local DEB_DIR="${RKMPP_DEB_DIR:-$ASSET_DIR/debs}" cand mpvcand mode
        cand="$(ls -1 "$DEB_DIR"/rkmpp-stack_*_arm64.deb 2>/dev/null | sort -V | tail -1 || true)"
        mpvcand="$(ls -1 "$DEB_DIR"/mpv-rkmpp_*_arm64.deb 2>/dev/null | sort -V | tail -1 || true)"
        mode=none
        [ -n "$cand" ] && mode=single
        [ -n "$cand" ] && [ -n "$mpvcand" ] && mode=dual
        if [ "$mode" != none ]; then
            log "发现预编硬解栈 ($mode 模式): $(basename "$cand")${mpvcand:+ + $(basename "$mpvcand")} → 先走安装捷径 (RKMPP_DEB=no 强制源码编译)"
            mkdir -p "$ROOTFS_DIR/root"
            install -m 644 "$cand" "$ROOTFS_DIR/root/rkmpp-stack.deb"
            [ "$mode" = dual ] && install -m 644 "$mpvcand" "$ROOTFS_DIR/root/mpv-rkmpp.deb"
            cat > "$ROOTFS_DIR/.step-rkmpp-deb.sh" <<'DEBIN'
set -x
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq || true
# 双包必须同一事务: mpv-rkmpp 用 Depends: rkmpp-stack (= 同版本) 锁死配对。
# scaffold -5 起已去掉 Conflicts (包内文件全在 /usr/local, 与发行版零重叠);
# 旧 deb (-4 及以前) 带 Conflicts: librockchip-mpp1, 而 crimson 发行版
# libavcodec60 硬依赖 librockchip-mpp1 —— apt -y 会把 kwin/dde-cc/pulseaudio
# 等桌面全家级联移除 (2026-12-29 CM3588 母本首启黑屏事故实证)。
# 故装前先模拟, 见到桌面关键包被顶就直接放弃捷径回落源码编译。
PKGS="/root/rkmpp-stack.deb"
[ -f /root/mpv-rkmpp.deb ] && PKGS="$PKGS /root/mpv-rkmpp.deb"
if apt-get -s install -y $PKGS 2>/dev/null \
   | grep -E '^Remv +(dde-kwin|kwin-|dde-control-center|dde-file-manager|pulseaudio|deepin-desktop-environment|libasound2-plugins|ffmpeg)( |$)'; then
    echo "[deb-shortcut] 检测到旧 deb 的 Conflicts 会级联移除桌面栈, 放弃捷径"
    exit 1
fi
if apt-get install -y $PKGS; then
    exit 0
fi
# 安装失败: 清掉半装状态, 让后面的源码编译从干净栈开始 (build 模式自带 do_uninstall)
dpkg -r mpv-rkmpp rkmpp-stack >/dev/null 2>&1 || true
apt-get -fy install -y || true
exit 1
DEBIN
            if chroot_run /.step-rkmpp-deb.sh && rkmpp_verify; then
                rm -f "$ROOTFS_DIR/.step-rkmpp-deb.sh" "$ROOTFS_DIR/root/rkmpp-stack.deb" "$ROOTFS_DIR/root/mpv-rkmpp.deb"
                log "预编包 ($mode 模式) 安装并复核通过, 跳过源码编译 (省约 2.5-3 小时)"
                rkmpp_finish
                return 0
            fi
            warn "预编包安装或复核未通过 (可能是发行版/ABI 漂移或版本配对不符), 回落源码编译"
            rm -f "$ROOTFS_DIR/.step-rkmpp-deb.sh" "$ROOTFS_DIR/root/rkmpp-stack.deb" "$ROOTFS_DIR/root/mpv-rkmpp.deb"
        else
            log "$DEB_DIR 下无 rkmpp-stack_*_arm64.deb, 走源码编译"
        fi
    fi

    local SRC="$ROOTFS_DIR/root/rkmpp-src"
    install -d "$SRC"
    install -m 755 "$ASSET_DIR/rk35xx-rkmpp-mpv-build.sh" "$SRC/rk35xx-rkmpp-mpv-build.sh"
    install -m 644 "$ASSET_DIR/mpp.patch"                 "$SRC/mpp.patch"

    # mpv 源码 tarball: 板上 github 被网络层封锁, 必须在宿主先下好再拷进 rootfs
    local TB="$SRC/mpv-0.41.0.tar.gz"
    if [ ! -s "$TB" ]; then
        log "下载 mpv v0.41.0 源码 (宿主)..."
        curl -fsSL --retry 3 -o "$TB" \
            https://github.com/mpv-player/mpv/archive/refs/tags/v0.41.0.tar.gz \
          || curl -fsSL --retry 3 -o "$TB" \
            https://gitee.com/mirrors/mpv/repository/archive/v0.41.0.tar.gz \
          || die "mpv 源码下载失败 (github/gitee 均不可达), 请手工放到 $TB"
    fi
    log "mpv tarball 就绪: $(du -h "$TB" 2>/dev/null | cut -f1)"

    # 在 chroot 内编译 (v3 脚本自带依赖安装 + libplacebo 版本校验 + 补丁应用)
    cat > "$ROOTFS_DIR/.step-rkmpp.sh" <<'INNER'
export BUILD_BASE=/root/rkmpp-build
export MPV_TARBALL=/root/rkmpp-src/mpv-0.41.0.tar.gz
export MPV_PATCH=/root/rkmpp-src/mpp.patch
export VIDEO_DIR=/root
bash /root/rkmpp-src/rk35xx-rkmpp-mpv-build.sh build
INNER
    # 失败即中止: 绝不能产出"构建成功但硬解静默失效"的镜像
    # MKJOBS: 编译并行度, 默认 2 —— 构建机是小内存虚机 (3G + swap), qemu 用户态模拟下
    #         -j$(nproc) 会把峰值内存顶穿; 实测 -j2 时 swap 只用十几 MiB, 整段约 2.6 小时。
    chroot_run /.step-rkmpp.sh MKJOBS="${MKJOBS:-2}" \
        || die "RKMPP 栈编译失败, 详见 $ROOTFS_DIR/root/rkmpp-build/build.log"
    rm -f "$ROOTFS_DIR/.step-rkmpp.sh"

    # --- 独立复核 (与捷径共用 rkmpp_verify, 不采信编译脚本自报) ---
    rkmpp_verify || die "RKMPP 栈验证未通过, 拒绝产出无硬解的镜像"

    rkmpp_finish
}

#===============================================================================
# 第 2 步 (兼容): = 2a + 2b 连续执行
#===============================================================================
step_custom() {
    step_desktop
    step_kernel
}

#===============================================================================
# --repair: 修复中断遗留的半配置包 (dpkg --configure -a + apt -fy)
#===============================================================================
step_repair() {
    [ -d "$ROOTFS_DIR/etc" ] || die "未找到 $ROOTFS_DIR"

    log "修复 dpkg 半配置状态..."
    cat > "$ROOTFS_DIR/.step-repair.sh" <<'INNER'
set -x   # 打开详细输出, 失败时能看出卡在哪个包
export DEBIAN_FRONTEND=noninteractive
dpkg --configure -a || true
apt install -fy --allow-downgrades || true
INNER
    chroot_run /.step-repair.sh || warn "repair chroot 返回非零 (内层已逐条容错, 继续核对半配置包)"
    rm -f "$ROOTFS_DIR/.step-repair.sh"

    # 列出仍半配置的包
    log "剩余半配置包:"
    awk '/^Package:/{p=$2} /^Status:.*(half-configured|unpacked|half-installed)/{print p}' \
        "$ROOTFS_DIR"/var/lib/dpkg/status 2>/dev/null | sort -u || true
    log "修复完成, 可重跑中断的步骤"
}

#===============================================================================
# 判断 rootfs 内某路径是否真实存在。绝对路径软链必须相对 rootfs 根解析:
# 直接 [ -e "$ROOTFS_DIR/link" ] 会拿链接值里的 /lib/... 去宿主机根解析,
# 宿主没装 lightdm 就误判"缺失" (2026-12-26 打包前校验实测翻车)。
rootfs_path_ok() {
    local R="$2" p="${1#/}" t i=0
    while [ "$i" -lt 8 ]; do
        if [ -L "$R/$p" ]; then
            t=$(readlink "$R/$p") || return 1
            case "$t" in
                /*) p="${t#/}" ;;
                *)  if [ "$p" = "${p%/*}" ]; then p="$t"; else p="${p%/*}/$t"; fi ;;
            esac
            i=$((i + 1))
        else
            [ -e "$R/$p" ] && return 0
            return 1
        fi
    done
    return 1
}

#===============================================================================
# mkfs.ext4 -d 会把"源目录自身"的模式/属主原样拷进新文件系统根 inode。
# mmdebstrap 源目录常是 0700 普通用户属主, 带进 img 后所有 User= 服务
# 切用户后 chdir("/") 直接 200/CHDIR, dbus/logind 全灭 (2026-12-29 CM3588 首启事故)。
# 故 mkfs 之后一律用 debugfs 把根 inode 强制封成 040755 root:root。
seal_fs_root() {
    local fs="$1" _info
    debugfs -w "$fs" >/dev/null 2>&1 <<'SEALEOF'
set_inode_field <2> i_mode 040755
set_inode_field <2> i_uid 0
set_inode_field <2> i_gid 0
SEALEOF
    _info=$(debugfs -R 'stat <2>' "$fs" 2>/dev/null | head -3)
    # stat 回显是 "Mode:  0755" (不含文件类型高位) + 第三行 User/Group, 按此校验
    echo "$_info" | grep -qE 'Mode:\s+0755' &&
    echo "$_info" | grep -qE 'User:\s+0\s+Group:\s+0' ||
        die "根 inode 封印失败: $fs ($_info)"
    log "根目录 inode 已封印 040755 root:root ($(basename "$fs"))"
}

#===============================================================================
# 第 3 步: 打包 root.ext4
#===============================================================================
step_pack() {
    [ -d "$ROOTFS_DIR/etc" ] || die "未找到 $ROOTFS_DIR, 请先运行 --base/--custom"

    log "第 3 步: 打包 $OUT_EXT4"

    [ -d overlay ] && cp -rpf overlay/. "$ROOTFS_DIR/" 2>/dev/null || true

    # --- ★ 打包前硬校验: 首启链路缺任何一环都不要出货 ---
    # 2026-12-24 那次就是 2a 中途 apt 失败却照报"完成", 打出一个既无安装器又无图形登录的 img。
    local _miss="" _f _lhmode _badkey
    for _f in usr/bin/deepin-installer usr/bin/dbus-launch usr/bin/dde-session \
              etc/lightdm/lightdm.conf.d/99-installer-autologin.conf \
              etc/systemd/system/display-manager.service \
              etc/systemd/system/sockets.target.wants/dbus.socket \
              etc/systemd/system/dbus.socket.d/override.conf \
              etc/systemd/system/dbus.service.d/override.conf \
              etc/deepin-version \
              etc/immutable.conf/base-name \
              etc/systemd/system/basic.target.wants/deepin-installer-first-boot.service \
              etc/deepin-installer/deepin-installer.conf \
              usr/local/sbin/expand-root.sh \
              home/$LIVE_USER/.config/not_first_run_dde; do
        rootfs_path_ok "$_f" "$ROOTFS_DIR" || _miss="$_miss $_f"
    done
    [ -n "$_miss" ] && die "打包中止, rootfs 缺少首启必备文件:$_miss  —— 请先重跑第 2a 步 (--desktop)"
    # helper/主机密钥权限复核 (2026-12-28: mkfs -d 原样保留权限, rootfs 源被污染则 img 直接带病出货)
    # 2026-12-29 实测: 第 2 步校正后, 后续任何 apt 事务都可能延后触发 trigproc dbus ->
    # postinst 把属组写回 root:kvm。故这里不 die, 而是打包临界点就地再校正 + 复核, 时序无关。
    for _lh in "$ROOTFS_DIR/usr/lib/dbus-1.0/dbus-daemon-launch-helper" \
               "$ROOTFS_DIR/usr/libexec/dbus-1/dbus-daemon-launch-helper"; do
        [ -e "$_lh" ] || continue
        _lhmode=$(stat -c '%U:%G %a' "$_lh" 2>/dev/null)
        if [ "$_lhmode" != "root:messagebus 4750" ]; then
            chown root:messagebus "$_lh" 2>/dev/null || sudo chown root:messagebus "$_lh"
            chmod 4750 "$_lh" 2>/dev/null || sudo chmod 4750 "$_lh"
            _lhmode=$(stat -c '%U:%G %a' "$_lh" 2>/dev/null)
            log "打包前补正 launch-helper: $_lhmode (${_lh#$ROOTFS_DIR})"
        fi
        [ "$_lhmode" = "root:messagebus 4750" ] || die "打包中止: launch-helper 权限 $_lhmode != root:messagebus 4750"
    done
    _badkey=$(find "$ROOTFS_DIR/etc/ssh" -maxdepth 1 -name 'ssh_host_*_key' ! -perm 600 2>/dev/null)
    [ -z "$_badkey" ] || die "打包中止: ssh 主机私钥权限过宽: $_badkey"
    log "打包前校验通过: 安装器/OEM 配置/lightdm 启用/扩容服务/首启标记/dbus helper/ssh 私钥齐备"

    rm -f "$ROOTFS_DIR/usr/bin/qemu-aarch64-static" \
          "$ROOTFS_DIR/etc/resolv.conf.bak" \
          "$ROOTFS_DIR/etc/apt/apt.conf.d/99-build-no-cnf"
    purge_apple_junk "$ROOTFS_DIR"

    SIZE_MB=$(( $(du -sh -m "$ROOTFS_DIR" | cut -f1) ))
    SIZE_MB=$(( SIZE_MB * SIZE_EXTRA_PCT / 100 ))
    log "镜像大小: ${SIZE_MB} MiB (内容 x ${SIZE_EXTRA_PCT}%)"

    rm -f "$OUT_EXT4"
    dd if=/dev/zero of="$OUT_EXT4" bs=1M count=0 seek="$SIZE_MB"
    mkfs.ext4 -d "$ROOTFS_DIR" -L root "$OUT_EXT4"
    seal_fs_root "$OUT_EXT4"

    e2fsck -fy "$OUT_EXT4" || true
    log "完成: $(ls -lh "$OUT_EXT4" | awk '{print $5, $9}')"
}

#===============================================================================
# 第 5 步: 打包"通用 root.ext4" —— 不含内核 / u-boot
#-------------------------------------------------------------------------------
# 为什么单独做一步 (2026-10-31 重构):
#   1(基础 rootfs) + 2a(DDE) + 2c(rkmpp 源码编译) 是整条链最贵的一段 (3-5 小时),
#   但它们跟板卡完全无关 —— 只有 内核 / dtb / u-boot 是板卡相关的。
#   所以把这一段固化成一个"通用母本 ext4":
#       deepin-25-desktop-base.root.ext4   桌面版 (DDE + 安装器 + 可选 rkmpp)
#       deepin-25-server-base.root.ext4    服务器版 (minbase, 无桌面)
#   之后每块板只需: 复制母本 → chroot 装本板 4 个 deb → 合成整盘镜像,
#   而且 rootfs 目录可以随时清掉腾磁盘 (母本能长期留存/分发/换机器用)。
#
# 关键约束: 母本里**必须没有内核** (boot/vmlinuz-*), 否则"通用"就是假的 ——
#   某块板的 /lib/modules + initrd 会被带到所有板卡上。误在装过内核的 rootfs 上
#   打包时默认 die; 确实要打包"含内核"的版本请显式 BASE_ALLOW_KERNEL=yes。
#
# 余量: 默认多留 BASE_EXTRA_MB=2048MiB 给各板装内核 (image+dtb+headers+modules
#   约 700-1000MiB); 万一仍不够, 第 6 步会先自动扩容再装, 不会装一半爆盘。
#===============================================================================

# 从 rootfs 内容判断口味: 装了 DDE 核心包 = desktop, 否则 server
# 用 dpkg status 判断而不是找可执行文件 —— deepin 的 DDE 入口 (startdde 之类)
# 不一定在 /usr/bin, 按包名判断才稳 (实测 2026-10-31: 文件探测全部落空)
detect_flavor() {
    local d="$1" st="$1/var/lib/dpkg/status"
    if [ -f "$st" ]; then
        if grep -qE '^Package: (dde-daemon|dde-desktop|dde-control-center|dde-file-manager|dde-session-shell)$' "$st"; then
            echo desktop; return 0
        fi
        echo server; return 0
    fi
    # 兜底: dpkg 数据库缺失时按文件判
    if [ -e "$d/usr/share/applications/dde-control-center.desktop" ] \
       || [ -e "$d/usr/bin/dde-file-manager" ]; then
        echo desktop
    else
        echo server
    fi
}

# ext4 未使用空间 (MiB); 读不到就返回 0 (调用方会保守扩容)
ext4_free_mb() {
    local f="$1" bs free
    bs=$(dumpe2fs -h "$f" 2>/dev/null | awk -F: '/^Block size/{gsub(/ /,"",$2);print $2}' || true)
    free=$(dumpe2fs -h "$f" 2>/dev/null | awk -F: '/^Free blocks/{gsub(/ /,"",$2);print $2}' || true)
    if [ -z "$bs" ] || [ -z "$free" ]; then echo 0; return 0; fi
    echo $(( free * bs / 1048576 ))
}

# 文件扩容 + resize2fs (必须在未挂载状态调用)
grow_ext4() {
    local f="$1" add_mb="$2" cur
    cur=$(stat -c %s "$f")
    log "扩容 $f +${add_mb}MiB (${cur} → $((cur + add_mb*1048576)) 字节)"
    truncate -s $(( cur + add_mb * 1048576 )) "$f"
    e2fsck -fy "$f" >/dev/null 2>&1 || true
    resize2fs "$f" >/dev/null
}

# 挂载中在线扩容: 文件变长 → losetup -c 刷新容量 → resize2fs 在线扩
# (实测 2026-10-31: 服务器版 minbase 里装 linux-headers 会现拉 gcc/make/python3,
#  比预估多吃 1.5G; 有这个兜底就不会装到一半 ENOSPC)
grow_ext4_mounted() {
    local f="$1" mnt="$2" add_mb="$3" L
    L=$(losetup -j "$f" 2>/dev/null | cut -d: -f1 | head -1 || true)
    if [ -z "$L" ]; then warn "找不到 $f 的 loop 设备, 跳过在线扩容"; return 0; fi
    log "在线扩容 $f +${add_mb}MiB ($L 挂载于 $mnt)"
    truncate -s "+${add_mb}M" "$f"
    losetup -c "$L" 2>/dev/null || true
    if resize2fs "$L" >/dev/null 2>&1; then
        log "扩容完成, 可用空间 $(df -m "$mnt" | awk 'NR==2{print $4}') MiB"
    else
        warn "resize2fs 在线扩容失败 (继续尝试安装)"
    fi
}

step_pack_base() {
    [ -d "$ROOTFS_DIR/etc" ] || die "未找到 $ROOTFS_DIR, 请先跑 1 (桌面版还要跑 2 和 9)"

    # 口味: --flavor 显式指定时以 rootfs 实际内容校验, 不一致直接停 (防止打错标签)
    local DET
    DET=$(detect_flavor "$ROOTFS_DIR")
    if [ "$FLAVOR_EXPLICIT" = "1" ] && [ "$FLAVOR" != "$DET" ]; then
        die "--flavor $FLAVOR 与 $ROOTFS_DIR 实际内容不符 (检测为 $DET)
    桌面版请用: --flavor desktop  (需要先跑 1 2 9)
    服务器版请用: --flavor server (只需要跑 1; 工作目录 $ROOTFS_DIR-server)"
    fi
    FLAVOR="$DET"
    # 口味确定后再定母本名 (--base-ext4 显式指定的不覆盖)
    [ "$BASE_EXT4_EXPLICIT" = "1" ] || BASE_EXT4="deepin-25-${FLAVOR}-base.root.ext4"

    log "第 5 步: 打包通用母本 ($FLAVOR) → $BASE_EXT4"

    # 母本必须无内核, 否则不是"通用件"
    if ls "$ROOTFS_DIR"/boot/vmlinuz-* >/dev/null 2>&1; then
        warn "rootfs 里已经有内核: $(cd "$ROOTFS_DIR" && ls boot/vmlinuz-* | tr '\n' ' ')"
        if [ "${BASE_ALLOW_KERNEL:-no}" != "yes" ]; then
            die "拒绝打包: 这份 rootfs 已装内核, 打出来的 ext4 不通用
    正确做法: 用「只跑过 1 [2] [9]、还没跑 3」的 rootfs 打包
    强行打包: BASE_ALLOW_KERNEL=yes sudo $0 --flavor $FLAVOR 10"
        fi
        warn "BASE_ALLOW_KERNEL=yes: 仍然打包 (这份母本只能给同内核版本的板卡用)"
    fi

    [ -d overlay ] && cp -rpf overlay/. "$ROOTFS_DIR/" 2>/dev/null || true
    rm -f "$ROOTFS_DIR/usr/bin/qemu-aarch64-static" \
          "$ROOTFS_DIR/etc/resolv.conf.bak" \
          "$ROOTFS_DIR/etc/apt/apt.conf.d/99-build-no-cnf"
    purge_apple_junk "$ROOTFS_DIR"

    local SIZE_MB
    SIZE_MB=$(du -sm "$ROOTFS_DIR" | cut -f1 | tr -d ' ')
    local CONTENT_MB=$SIZE_MB
    SIZE_MB=$(( SIZE_MB * SIZE_EXTRA_PCT / 100 + BASE_EXTRA_MB ))
    log "内容 ${CONTENT_MB} MiB → 母本 ${SIZE_MB} MiB (x${SIZE_EXTRA_PCT}% + 预留 ${BASE_EXTRA_MB}MiB 装内核)"

    rm -f "$BASE_EXT4"
    dd if=/dev/zero of="$BASE_EXT4" bs=1M count=0 seek="$SIZE_MB" status=none
    mkfs.ext4 -q -d "$ROOTFS_DIR" -L deepin-base "$BASE_EXT4"
    seal_fs_root "$BASE_EXT4"
    e2fsck -fy "$BASE_EXT4" || true

    log "完成: $(ls -lh "$BASE_EXT4" | awk '{print $5, $9}')  可用空间 $(ext4_free_mb "$BASE_EXT4") MiB"
    log "下一步: 换任意板卡跑  11 5  (或 --board <id> 12)"
}

#===============================================================================
# 第 6 步: 从通用母本装本板内核 + u-boot → 板卡专属 root.ext4
#-------------------------------------------------------------------------------
# 母本**只读使用**: 先原样复制成 deepin-25-<板卡>-<日期>.root.ext4, 再在副本里
# chroot 装本板的 4 个 deb。这样：
#   · 母本永远干净, 可以给 N 块板反复用 (不会被第一块板改成"带 h96 内核")
#   · 每块板拿到的是真实的 /lib/modules + initrd, 不存在"借母本内核"的隐患
# 耗时: 复制 ~1-2 分钟 + 装内核 ~15-25 分钟 (headers postinst 在 qemu 下最慢)
#===============================================================================
step_kernel_ext4() {
    BASE_EXT4="${BASE_EXT4:-deepin-25-${FLAVOR}-base.root.ext4}"
    [ -f "$BASE_EXT4" ] || die "找不到通用母本: $BASE_EXT4
    先生成一份: sudo $0 --flavor $FLAVOR 1 2 9 10   (服务器版去掉 2 9)
    或指定:     --base-ext4 <file>"

    local SRC_FLAVOR
    SRC_FLAVOR=$(echo "$BASE_EXT4" | grep -o 'deepin-25-[a-z]*-base' | sed 's/deepin-25-//;s/-base//' || true)
    if [ -n "$SRC_FLAVOR" ] && [ "$SRC_FLAVOR" != "$FLAVOR" ]; then
        die "母本口味不符: $BASE_EXT4 是 $SRC_FLAVOR 版, 当前 --flavor $FLAVOR
    要么加 --flavor $SRC_FLAVOR, 要么换母本 --base-ext4 <file>"
    fi

    log "第 6 步: 从通用母本装内核 + u-boot ($FLAVOR)"
    log "母本: $BASE_EXT4 ($(ls -lh "$BASE_EXT4" | awk '{print $5}'), 可用 $(ext4_free_mb "$BASE_EXT4") MiB)"
    log "目标: $OUT_EXT4 (板卡 $BOARD_ID)"

    # 1) 原样复制 (稀疏保留; 文件系统支持 reflink 时自动秒级克隆)
    log "复制母本 → $OUT_EXT4 ..."
    rm -f "$OUT_EXT4"
    cp --sparse=always --reflink=auto "$BASE_EXT4" "$OUT_EXT4" \
        || die "复制母本失败 (磁盘空间?)"
    log "复制完成: $(ls -lh "$OUT_EXT4" | awk '{print $5}')"

    # 2) 空间不足先扩容, 避免装到一半爆盘 (装内核约需 700-1000MiB)
    local free_mb
    free_mb=$(ext4_free_mb "$OUT_EXT4")
    if [ "$free_mb" -lt "$MIN_HEADROOM_MB" ]; then
        warn "母本余量不足: ${free_mb}MiB < ${MIN_HEADROOM_MB}MiB, 自动扩容"
        grow_ext4 "$OUT_EXT4" $(( MIN_HEADROOM_MB - free_mb + 512 ))
    fi

    # 3) 挂载副本 → chroot 装本板 deb
    local MNT="./.mnt-kernel"
    if mountpoint -q "$MNT" 2>/dev/null; then umount -l "$MNT" 2>/dev/null || true; fi
    rm -rf "$MNT"; mkdir -p "$MNT"
    mount -o loop "$OUT_EXT4" "$MNT" || die "挂载 $OUT_EXT4 失败"
    trap 'umount -l "$MNT" 2>/dev/null || true; rm -rf "$MNT"' EXIT

    if ls "$MNT"/boot/vmlinuz-* >/dev/null 2>&1; then
        warn "母本里已带内核 $(cd "$MNT" && ls boot/vmlinuz-* | tr '\n' ' ') —— 将被本板 deb 覆盖"
    fi

    # 挂载后再兜一次底: 装内核 + headers 编译依赖 (gcc/make/python3) 实测要 1.5G+
    local free_after
    free_after=$(df -m "$MNT" 2>/dev/null | awk 'NR==2{print $4}' || true)
    if [ "${free_after:-0}" -lt 1024 ]; then
        warn "挂载后可用空间仅 ${free_after:-?}MiB, 在线扩容"
        grow_ext4_mounted "$OUT_EXT4" "$MNT" $(( MIN_HEADROOM_MB - ${free_after:-0} ))
    fi

    KERNEL_TARGET_DIR="$MNT" step_kernel

    # 4) 验收: 内核 / 模块 / dtb 三件齐全才算成功
    local KVER
    KVER=$(cd "$MNT/lib/modules" 2>/dev/null && ls -1 | sort -V | tail -1 || true)
    [ -n "$KVER" ] || { umount -l "$MNT"; die "装完仍无 /lib/modules —— 内核 deb 没装进去"; }
    ls "$MNT/boot/vmlinuz-$KVER" >/dev/null 2>&1 || \
        { umount -l "$MNT"; die "缺 /boot/vmlinuz-$KVER"; }
    ls "$MNT/boot/initrd.img-$KVER" >/dev/null 2>&1 || \
        warn "缺 /boot/initrd.img-$KVER (initramfs 没生成?)"
    local NDTB
    NDTB=$(find "$MNT"/boot/dtb* -name '*.dtb' 2>/dev/null | wc -l | tr -d ' ' || true)
    [ "${NDTB:-0}" -ge 1 ] || { umount -l "$MNT"; die "装完仍无 dtb —— linux-dtb 包没装进去"; }

    # 4b) launch-helper 临界点自愈 (2026-12-29 母本出货实测: 派发 12 的装内核 apt 事务
    # 会延后触发 trigproc dbus -> postinst 把属组写回 root:kvm, 而 step_pack 的守卫
    # 只护 rootfs 路线, 母本路线必须在卸载前就地再校正一道)
    for _lh in "$MNT/usr/lib/dbus-1.0/dbus-daemon-launch-helper" \
               "$MNT/usr/libexec/dbus-1/dbus-daemon-launch-helper"; do
        [ -e "$_lh" ] || continue
        _lhmode=$(stat -c '%U:%G %a' "$_lh" 2>/dev/null)
        if [ "$_lhmode" != "root:messagebus 4750" ]; then
            chown root:messagebus "$_lh" 2>/dev/null || sudo chown root:messagebus "$_lh"
            chmod 4750 "$_lh" 2>/dev/null || sudo chmod 4750 "$_lh"
            _lhmode=$(stat -c '%U:%G %a' "$_lh" 2>/dev/null)
            log "装内核后补正 launch-helper: $_lhmode (${_lh#$MNT})"
        fi
        [ "$_lhmode" = "root:messagebus 4750" ] || \
            { umount -l "$MNT"; die "出货中止: launch-helper 权限 $_lhmode != root:messagebus 4750"; }
    done

    # 5) 收尾: 卸载 + 一致性检查
    sync
    umount "$MNT"
    rm -rf "$MNT"
    trap - EXIT
    # chroot 装内核期间 vendor deb 维护脚本会把根 inode 改回 0700:1000
    # (2026-12-31 实测: 母本 0755:root, 装完内核板级副本又变脏), 卸载后一律重封。
    seal_fs_root "$OUT_EXT4"
    e2fsck -fy "$OUT_EXT4" >/dev/null 2>&1 || true

    log "完成: $OUT_EXT4"
    log "  内核 $KVER / dtb $NDTB 个 / 剩余空间 $(ext4_free_mb "$OUT_EXT4") MiB"
    log "下一步: 合成整盘镜像 → 5"
}

# 第 7 步: 从母本一步出货 (6 + 4)
step_ship_from_base() {
    step_kernel_ext4
    step_full
}

#===============================================================================
# 清理
#===============================================================================
#===============================================================================
step_clean() {
    log "清理 rootfs 与构建产物"
    # 杀进程 + 懒卸载 + 清空 (和 step_base 的清理逻辑一致)
    fuser -k -KILL "$ROOTFS_DIR" 2>/dev/null || true
    sleep 1
    for _m in proc sys dev dev/pts run tmp boot/efi; do
        umount -l "$ROOTFS_DIR/$_m" 2>/dev/null || true
    done
    umount -l "$ROOTFS_DIR" 2>/dev/null || true
    shopt -s dotglob nullglob
    rm -rf -- "$ROOTFS_DIR"/* 2>/dev/null || true
    shopt -u dotglob nullglob
    rm -rf rootfs "$OUT_EXT4" "$OUT_IMG"
    # 通用母本不在清理范围 —— 它是"一次贵、反复用"的资产, 要删请手动 rm
    [ -f "${BASE_EXT4:-}" ] && log "保留通用母本: $BASE_EXT4 (要删请手动 rm)" || true
    if [ -d "$ROOTFS_DIR" ] && [ -n "$(ls -A "$ROOTFS_DIR" 2>/dev/null)" ]; then
        warn "$ROOTFS_DIR 仍有残留, 列出供手动处理:"
        ls -la "$ROOTFS_DIR"
    else
        log "清理完成"
    fi
}

#===============================================================================
# 第 4 步: 合成整盘可烧录镜像 (Armbian u-boot + deepin rootfs)
#   u-boot 包从 board_uboot_deb 取 (debs/<BOARD_ID>/ 优先)
#===============================================================================
PART_START_MIB="${PART_START_MIB:-16}"   # 板卡定义可覆盖 (默认 16)

# 只保留当前板卡的 dtb, 删掉内核包里其它板子的 .dtb (rockchip 内核通常带 500+ 个, ~100MB)
# 保留: 选中 dtb + 全部 .dtbo (fdtoverlays 要用) + 目录结构
# 关闭: KEEP_ONLY_BOARD_DTB=no
prune_other_dtbs() {
    local src="$1" keep="$2"
    local keep_real f f_real n_all=0 n_del=0 n_match=0 kb_before kb_after
    [ -n "$src" ] && [ -n "$keep" ] && [ -f "$keep" ] || return 0
    if [ "${KEEP_ONLY_BOARD_DTB:-yes}" != "yes" ]; then
        log "KEEP_ONLY_BOARD_DTB=no: 保留全部 dtb"
        return 0
    fi
    # 按文件字节求和统计 (du 会把 /boot/dtb 符号链接与 dtb-<kver> 重复计算)
    # GNU find 走 -printf; 非 GNU 环境退回 du -ck。|| true 防 pipefail 误杀。
    dtb_kb() {
        local n
        n=$(find "$1"/boot/dtb* -type f -name '*.dtb' -printf '%s\n' 2>/dev/null \
            | awk '{s+=$1} END{if (NR) printf "%d", s/1024}' || true)
        if [ -z "$n" ]; then
            n=$(find "$1"/boot/dtb* -type f -name '*.dtb' -print0 2>/dev/null \
                | xargs -0 -r du -ck 2>/dev/null | tail -1 | awk '{print $1+0}' || true)
        fi
        printf '%s' "${n:-0}"
    }
    # /boot/dtb 往往是指向 dtb-<kver> 的符号链接, 必须用 realpath 比对,
    # 否则字符串前缀不一致 → 会把要保留的那个也删掉 (镜像直接起不来)
    keep_real=$(readlink -f "$keep" 2>/dev/null || printf '%s' "$keep")

    # 第一遍: 确认待保留的 dtb 确实在扫描集内, 匹配不到就整个放弃, 绝不盲删
    while IFS= read -r -d '' f; do
        f_real=$(readlink -f "$f" 2>/dev/null || printf '%s' "$f")
        [ "$f_real" = "$keep_real" ] && n_match=$((n_match+1))
    done < <(find "$src"/boot/dtb* -type f -name '*.dtb' -print0 2>/dev/null)
    if [ "$n_match" -eq 0 ]; then
        warn "精简 dtb 跳过: 在 $src/boot/dtb* 里没找到要保留的 $keep"
        return 0
    fi

    kb_before=$(dtb_kb "$src")
    while IFS= read -r -d '' f; do
        n_all=$((n_all+1))
        f_real=$(readlink -f "$f" 2>/dev/null || printf '%s' "$f")
        [ "$f_real" = "$keep_real" ] && continue
        rm -f "$f" && n_del=$((n_del+1)) || warn "删除失败: $f"
    done < <(find "$src"/boot/dtb* -type f -name '*.dtb' -print0 2>/dev/null)
    kb_after=$(dtb_kb "$src")
    [ -f "$keep" ] || die "保留的 dtb 在精简过程中消失了: $keep"
    log "DTB 精简: 保留 $(basename "$keep"), 删除 $n_del/$n_all 个其它 dtb (.dtb 占用 $((kb_before/1024))MB → $((kb_after/1024))MB)"
}

step_full() {
    log "第 4 步: 合成整盘镜像 $OUT_IMG  [口味: $FLAVOR]"

    [ -f "$OUT_EXT4" ] || [ -d "$ROOTFS_DIR/etc" ] || \
        die "无 rootfs 来源, 请先运行 --pack 生成 $OUT_EXT4"

    # --- 4.1 解包 Armbian u-boot deb (板卡目录优先: debs/<BOARD_ID>/) ---
    # u-boot 一板一包, 刷错必砖 → 严格按板卡 ID 匹配, 不跨板混用。
    local DEB_DIR
    DEB_DIR=$(board_deb_dir) || die "找不到板卡 $BOARD_ID 的内核/u-boot deb
    需要: debs/$BOARD_ID/*.deb  或  packages/boot/*.deb
    导入: ./debs/import-from-armbian.sh $BOARD_ID"
    UBOOT_DEB=$(board_uboot_deb "$DEB_DIR") || UBOOT_DEB=""
    if [ -z "$UBOOT_DEB" ]; then
        # 兜底: 取目录里第一个 u-boot 包 (老行为), 但明确告警有刷错板卡风险
        UBOOT_DEB=$(ls "$DEB_DIR"/linux-u-boot-*.deb 2>/dev/null | head -1 || true)
        [ -n "$UBOOT_DEB" ] && \
            warn "没匹配到本板 u-boot 包, 兜底使用 $(basename "$UBOOT_DEB") —— 确认它属于 $BOARD_ID!"
    fi
    [ -n "$UBOOT_DEB" ] || die "$DEB_DIR 下没有 linux-u-boot-*.deb
    放一个: linux-u-boot-${BOARD_ID}[-vendor]_*.deb → debs/$BOARD_ID/"
    log "u-boot 包: $(basename "$UBOOT_DEB")  [$DEB_DIR]"
    tmp=$(mktemp -d)
    dpkg -x "$UBOOT_DEB" "$tmp/x"
    UBOOT_DIR=$(find "$tmp/x" -maxdepth 4 -type d -name "linux-u-boot-*" 2>/dev/null | head -1 || true)
    [ -n "$UBOOT_DIR" ] || die "u-boot deb 内未找到 linux-u-boot-* 目录"

    # 三种打包形态自动识别:
    #   A) idbloader.img + u-boot.itb     → SPL 两段式 (seek=64 / seek=16384)
    #   B) u-boot-rockchip.bin            → 合并镜像, 单文件 seek=64 (RK 官方 SDK 标准)
    #   C) 仅 u-boot.bin                  → 单文件 seek=64 (兜底)
    IDBLOADER=$(find "$UBOOT_DIR" \( -name "idbloader*.img" \) ! -name "*spi*" 2>/dev/null | head -1 || true)
    UBOOT_ITB=$(find "$UBOOT_DIR" -name "u-boot.itb" 2>/dev/null | head -1 || true)
    UBOOT_RK_BIN=$(find "$UBOOT_DIR" -name "u-boot-rockchip.bin" 2>/dev/null | head -1 || true)
    UBOOT_BIN=$(find "$UBOOT_DIR" -name "u-boot.bin" 2>/dev/null | head -1 || true)

    # 打包形态: 板卡定义 UBOOT_FORM 优先 (spl|single), 留空则按 deb 内容自动识别
    USE_SINGLE=""
    case "${UBOOT_FORM:-}" in
        spl)
            if [ -n "$IDBLOADER" ] && [ -n "$UBOOT_ITB" ]; then
                USE_SINGLE=0
            else
                die "板卡 $BOARD_ID 定义 UBOOT_FORM=spl, 但 deb 内缺 idbloader/u-boot.itb (有: $(find "$UBOOT_DIR" -maxdepth 1 -type f -printf '%f ' 2>/dev/null))"
            fi
            ;;
        single)
            if [ -n "$UBOOT_RK_BIN" ]; then USE_SINGLE=1; UBOOT_BIN="$UBOOT_RK_BIN"
            elif [ -n "$UBOOT_BIN" ]; then USE_SINGLE=1
            else die "板卡 $BOARD_ID 定义 UBOOT_FORM=single, 但 deb 内无 u-boot-rockchip.bin / u-boot.bin"
            fi
            ;;
    esac

    if [ -z "$USE_SINGLE" ]; then
        if [ -n "$IDBLOADER" ] && [ -n "$UBOOT_ITB" ]; then
            USE_SINGLE=0
        elif [ -n "$UBOOT_RK_BIN" ]; then
            USE_SINGLE=1; UBOOT_BIN="$UBOOT_RK_BIN"
        elif [ -n "$UBOOT_BIN" ]; then
            USE_SINGLE=1
        else
            log "u-boot deb 内容清单:"
            find "$UBOOT_DIR" -type f | sed 's/^/    /'
            die "无法识别的 u-boot 打包形态 (无 idbloader+u-boot.itb / u-boot-rockchip.bin / u-boot.bin), 把上方清单发给我"
        fi
    fi
    log "u-boot 解包: $([ "$USE_SINGLE" = 0 ] && echo "idbloader(seek=64) + u-boot.itb(seek=16384)" || echo "单文件 $(basename "$UBOOT_BIN") (seek=64)")"

    # --- 4.1.5 清理上次中断残留的 loop 挂载 ---
    for m in ./.mnt-src ./.mnt-dst; do
        if mountpoint -q "$m" 2>/dev/null; then
            log "卸载残留挂载点 $m ..."
            umount -l "$m" 2>/dev/null || true
            sleep 1
        fi
    done
    # 注意: 管道在 pipefail 下, losetup 对不存在文件返回非零会导致 set -e 杀脚本,
    # 必须加 || true 兜底 (2>/dev/null 只吞错误信息, 不吞退出码)
    for _e in "$OUT_EXT4" ${ROOTFS_EXT4:+"$ROOTFS_EXT4"}; do
        [ -f "$_e" ] || continue
        { losetup -j "$_e" 2>/dev/null | cut -d: -f1 | while read -r _l; do
            losetup -d "$_l" 2>/dev/null || true
        done; } || true
    done
    log "残留清理完成"

    # --- 4.2 选择输入 rootfs ---
    # 优先级: --rootfs-ext4 / ROOTFS_EXT4 > 本板 OUT_EXT4 > 目录里唯一的一份 *.root.ext4
    # 目的: 一次 step_pack / step_kernel_ext4 的产物当"多板卡共用母本", 各板出货只换
    #       u-boot + dtb + extlinux, 母本始终只读, 不会被第一块板"改花"。
    # 口味二选一: 镜像名带 -server- 前缀 (服务器版) / 不带 (桌面版), 各自独立,
    #             **不会**互相覆盖; 母本按 $BASE_EXT4 单独挑, 也不混用。
    EXT4_IN="${ROOTFS_EXT4:-}"
    if [ -n "$EXT4_IN" ] && [ ! -f "$EXT4_IN" ]; then
        die "--rootfs-ext4 指定的文件不存在: $EXT4_IN"
    fi
    if [ -z "$EXT4_IN" ] && [ ! -f "$OUT_EXT4" ]; then
        # 排除 *-base.root.ext4: 通用母本没有内核, 拿来合成会直接报"无 vmlinuz"
        _cands=$(ls -1 deepin-25-*.root.ext4 2>/dev/null | grep -v -- '-base\.root\.ext4' || true)
        _n=$(printf '%s\n' "$_cands" | grep -c . || true)
        if [ "${_n:-0}" = "1" ]; then
            EXT4_IN="$_cands"
            log "本板未单独打包, 自动复用已有母本: $EXT4_IN"
        elif [ "${_n:-0}" -gt 1 ]; then
            warn "发现 $_n 份 root.ext4, 请用 --rootfs-ext4 <file> 指定母本:"
            printf '%s\n' "$_cands" | sed 's/^/      /'
            warn "(服务器版 / 桌面版各一份; 也可直接用 --flavor server|desktop 让脚本按口味挑)"
        fi
    fi
    [ -n "$EXT4_IN" ] || EXT4_IN="$OUT_EXT4"

    # 口味一致性提醒 (文件名带 -server- 即服务器版): 不阻断, 但命名已按 $FLAVOR
    case "$EXT4_IN" in
        *-server*) _EXT4_FLAVOR="server" ;;
        *)         _EXT4_FLAVOR="desktop" ;;
    esac
    if [ "$_EXT4_FLAVOR" != "$FLAVOR" ]; then
        warn "口味不一致: 输入 $EXT4_IN 看起来是 $_EXT4_FLAVOR 版, 当前 --flavor $FLAVOR"
        warn "镜像会按 $FLAVOR 命名, 若确实要 $_EXT4_FLAVOR 请加 --flavor $_EXT4_FLAVOR"
    fi

    if [ ! -f "$EXT4_IN" ]; then
        log "未检测到 root.ext4 ($EXT4_IN), 直接从 rootfs 目录合成 (--pack 可选)"
        [ -d overlay ] && { log "应用 overlay..."; cp -rpf overlay/. "$ROOTFS_DIR/" 2>/dev/null || true; }
        rm -f "$ROOTFS_DIR/usr/bin/qemu-aarch64-static" \
              "$ROOTFS_DIR/etc/resolv.conf.bak" \
              "$ROOTFS_DIR/etc/apt/apt.conf.d/99-build-no-cnf"
        purge_apple_junk "$ROOTFS_DIR"
        log "overlay/残留文件处理完成"
    else
        log "rootfs 来源: $EXT4_IN (只读挂载, 不改母本)"
    fi

    MNT="./.mnt-src"; rm -rf "$MNT" 2>/dev/null || true; mkdir -p "$MNT"
    FROM_EXT4=0
    if [ -f "$EXT4_IN" ]; then
        # 只读挂载: 母本可能被多块板卡复用, 任何写入(extlinux/dtb 精简)
        # 都会让第二块板拿到的母本"变花"。所有修改都在目标分区 MNT2 上做。
        mount -o loop,ro "$EXT4_IN" "$MNT"; FROM_EXT4=1
    fi
    SRC_DIR="$MNT"; [ $FROM_EXT4 -eq 0 ] && SRC_DIR="$ROOTFS_DIR"

    # || true 兜底: ls/find 被 head 截断时收 SIGPIPE (141), pipefail 下会让赋值失败杀脚本
    VMLINUZ=$(ls "$SRC_DIR"/boot/vmlinuz-* 2>/dev/null | head -1 || true)
    [ -n "$VMLINUZ" ] || { [ $FROM_EXT4 -eq 1 ] && umount "$MNT"; die "/boot 无 vmlinuz, 内核 deb 未装 (--custom)"; }

    # --- 复用母本前的内核一致性提醒 ---
    # root.ext4 绑定 /lib/modules + initramfs, 只有"同一内核版本"的板卡才能共用:
    #   ✓ cm3588-nas / h96-m9 都是 6.1.172-vendor-rk35xx → 可直接复用
    #   ✗ 换成 6.6 内核的板卡 → 必须自己跑 step_kernel(3) + step_pack(4), 不能借这份母本
    _kv=$(basename "$VMLINUZ"); _kv=${_kv#vmlinuz-}
    _img_deb=$(ls "$DEB_DIR"/linux-image-*.deb 2>/dev/null | head -1 || true)
    if [ -n "$_img_deb" ]; then
        _dkv=$(basename "$_img_deb" .deb); _dkv=${_dkv#*__}; _dkv=${_dkv%%-S*}
        case "$_kv" in
            "$_dkv"*) log "内核一致性: 母本 $_kv ↔ debs/$BOARD_ID $_dkv ✓" ;;
            *) warn "内核不一致: 母本 $_kv ↔ debs/$BOARD_ID $_dkv —— /lib/modules 与 initrd 可能不匹配!"
               warn "该板必须自己跑 3(装内核) + 4(打包) 生成专属 root.ext4" ;;
        esac
    fi

    EXTLINUX="$tmp/extlinux.conf"
    # 每次强制重新生成 (脚本托管, 覆盖历史错误版本; 避免路径漂移)
    # 先写临时文件, 等 rootfs 内容拷进目标分区后再落盘 —— 因为 OUT_EXT4 是
    # "多板卡共用的只读母本", 直接往里写会污染它: 第二块板复用时就会带着
    # 上一块板的 extlinux.conf 和被删光的 dtb。
    log "生成 extlinux.conf (临时文件, 拷盘后写入目标分区)..."
    VBASE=$(basename "$VMLINUZ")
    _ITMP=$(ls "$SRC_DIR"/boot/initrd.img-* 2>/dev/null | head -1 || true)
    IBASE=${_ITMP##*/}
    # --- DTB 解析: 严格按板卡定义匹配 (与 Armbian 的 BOOT_FDT_FILE 同义) ---
    # 挑错 dtb 的后果是镜像起不来/外设全废, 比构建直接失败更糟, 所以默认**不猜**:
    #   ① BOOT_FDT_FILE 精确路径  ② BOOT_FDT_FILE_ALT 备选
    #   ③ 按板卡 ID 模糊匹配       ④ 全落空 → 列出同 SOC 候选并 die
    # 应急放行: ALLOW_ANY_DTB=yes (会取第一个 dtb, 仅供调试)
    DTB=""
    if [ -n "$BOOT_FDT_FILE" ]; then
        for _p in "$SRC_DIR"/boot/dtb*/"$BOOT_FDT_FILE" "$SRC_DIR"/boot/dtb*/"$(basename "$BOOT_FDT_FILE")"; do
            [ -f "$_p" ] && { DTB="$_p"; break; }
        done
        if [ -z "$DTB" ]; then
            DTB=$(find "$SRC_DIR"/boot/dtb* -name "$(basename "$BOOT_FDT_FILE")" 2>/dev/null | head -1 || true)
        fi
        [ -n "$DTB" ] && log "DTB 命中 BOOT_FDT_FILE: ${DTB#"$SRC_DIR"}"
    fi
    if [ -z "$DTB" ] && [ -n "$BOOT_FDT_FILE_ALT" ]; then
        for _alt in $BOOT_FDT_FILE_ALT; do
            DTB=$(find "$SRC_DIR"/boot/dtb* -name "$(basename "$_alt")" 2>/dev/null | head -1 || true)
            [ -n "$DTB" ] && { log "DTB 命中备选: ${DTB#"$SRC_DIR"}"; break; }
        done
    fi
    if [ -z "$DTB" ] && [ "$BOARD_ID" != "generic" ]; then
        DTB=$(find "$SRC_DIR"/boot/dtb* -iname "*${BOARD_ID}*.dtb" 2>/dev/null | head -1 || true)
        [ -n "$DTB" ] && warn "DTB 按板卡 ID 模糊匹配: ${DTB#"$SRC_DIR"} (建议在 boards/ 里写准 BOOT_FDT_FILE)"
    fi
    if [ -z "$DTB" ] && [ "${ALLOW_ANY_DTB:-no}" = "yes" ]; then
        DTB=$(find "$SRC_DIR"/boot/dtb* -name "*.dtb" 2>/dev/null | head -1 || true)
        [ -n "$DTB" ] && warn "ALLOW_ANY_DTB=yes: 兜底取第一个 dtb ${DTB#"$SRC_DIR"} —— 极可能起不来, 仅调试用"
    fi
    if [ -z "$DTB" ]; then
        echo "  板卡 ID     : $BOARD_ID"
        echo "  期望 DTB    : ${BOOT_FDT_FILE:-<板卡定义未写 BOOT_FDT_FILE>}"
        echo "  内核 dtb 目录: $(ls -d "$SRC_DIR"/boot/dtb* 2>/dev/null | sed 's/^/ /' || echo 无)"
        echo "  ${BOOT_SOC:-同 SOC} 候选:"
        _cands=$(find "$SRC_DIR"/boot/dtb* -ipath '*rockchip*' -name "*${BOOT_SOC:-rk3}*.dtb" 2>/dev/null | sed "s|^$SRC_DIR||" | sort | head -30 || true)
        [ -n "$_cands" ] || _cands=$(find "$SRC_DIR"/boot/dtb* -name '*.dtb' 2>/dev/null | sed "s|^$SRC_DIR||" | head -20 || true)
        [ -n "$_cands" ] && echo "$_cands" | sed 's/^/    /'
        [ $FROM_EXT4 -eq 1 ] && umount "$MNT"
        die "找不到板卡 $BOARD_ID 的 dtb —— 拒绝猜测 (改 boards/*/$BOARD_ID.board 的 BOOT_FDT_FILE, 或放匹配该板的内核 deb)"
    fi
    DTB_REL="${DTB#"$SRC_DIR"}"; DTB_REL="${DTB_REL#/}"; DTB_REL="/$DTB_REL"

    # --- GPU overlay (关键!) ---
    # RK3588/RK3576 的 Mali GPU 在主 dtb 里默认关闭, 不加 *panthor-gpu.dtbo 的话
    # glxinfo 会显示 "llvmpipe (LLVM ...)" 软件渲染, 桌面合成/视频播放全靠 CPU 硬扛。
    # 实测(CM3588-NAS): 加 /boot/dtb-*/rockchip/overlay/rockchip-rk3588-panthor-gpu.dtbo
    #   后 OpenGL renderer 从 llvmpipe 变成 "Mali-G610 (Panfrost)"。
    # 只在 dtbo 确实存在时追加 —— RK3568 等 GPU 常在主 dtb 里已启用, 没有这个文件,
    # 写死路径会让 extlinux 找不到 overlay 而启动失败。
    GPU_DTBO_FILE=""
    DTB_DIR=$(dirname "$DTB")
    if [ -n "$GPU_DTBO" ]; then
        # 板卡定义里写死了 overlay (相对 /boot/dtb-<ver>/), 优先用
        for _p in "$SRC_DIR"/boot/dtb*/"$GPU_DTBO" "$SRC_DIR"/boot/dtb*/"$(basename "$GPU_DTBO")" "$DTB_DIR"/"$(basename "$GPU_DTBO")"; do
            [ -f "$_p" ] && { GPU_DTBO_FILE="$_p"; break; }
        done
        [ -n "$GPU_DTBO_FILE" ] || warn "板卡定义 GPU_DTBO=$GPU_DTBO 在 dtb 目录里不存在, 回落自动探测"
    fi
    if [ -z "$GPU_DTBO_FILE" ]; then
        for _cand in "$DTB_DIR"/overlay/*panthor-gpu.dtbo "$DTB_DIR"/overlay/*gpu.dtbo; do
            [ -f "$_cand" ] && { GPU_DTBO_FILE="$_cand"; break; }
        done
    fi
    FDTOVERLAY_LINE=""
    if [ -n "$GPU_DTBO_FILE" ]; then
        _G="${GPU_DTBO_FILE#"$SRC_DIR"}"; _G="${_G#/}"; _G="/$_G"
        FDTOVERLAY_LINE="    fdtoverlays $_G"
        log "GPU overlay: $_G"
    else
        warn "未找到 GPU overlay dtbo, 该板可能只能 llvmpipe 软件渲染"
    fi

    mkdir -p "$(dirname "$EXTLINUX")"
    # CMA 连续内存预留: RK3588 的 VPU(rkmpp) 解 4K 需要大块连续物理内存做帧缓冲,
    # 默认 CMA 太小会逼迫 VPU 走"非连续内存 + CPU 回拷"慢路径, 导致 4K 播放严重掉帧。
    # 预留 512M 连续内存后 rkmpp 可走零拷贝/快路径, 4K60 流畅。
    # 取值优先级: 环境变量 > boards/<soc>/<id>.board 的 APPEND_EXTRA > cma=512M
    APPEND_EXTRA="${APPEND_EXTRA_ENV:-${APPEND_EXTRA:-cma=512M}}"
    # 调试串口按板卡定义走 (RK3588/RK3576 多 ttyS2@1500000, 部分 RK3566/3568 板不同)
    SERIAL_CONSOLE="${SERIAL_CONSOLE:-ttyS2,1500000n8}"
    # 注意: extlinux 的 LINUX/INITRD 路径相对分区根, /boot 必须带前缀!
    # (在 boot 分区独立时才是 /vmlinuz; 我们是单 root 分区+ /boot 子目录结构)
    cat > "$EXTLINUX" <<EOF
# Generated by deepin-rockchip-installer-build.sh
DEFAULT deepin
LABEL deepin
    LINUX /boot/$VBASE
    INITRD /boot/$IBASE
    FDT $DTB_REL
$FDTOVERLAY_LINE
    # 关键: plymouth.ignore_serial_consoles —— RK 板 ttyFIQ0(FIQ 调试串口)会被内核注册成
    # active console, plymouth 一旦检测到"串口控制台"就会强制退回 details(纯文本)插件,
    # 表现为开机满屏代码行而非 deepin-logo 动画。加这个参数让 plymouth 忽略串口控制台、
    # 走图形化主题。quiet 隐藏内核日志, splash 启用 plymouth, vt.global_cursor_default=0 隐藏光标。
    # 关键: root= 必须用 PARTUUID, 不能写死 /dev/mmcblk0p1 ——
    # 有 eMMC 的板子 (如 CM3588 NAS) 上 mmcblk0=板载 eMMC、mmcblk1=SD 卡,
    # 写死设备名会挂到 eMMC 的旧分区 (mount: Invalid argument 直接 panic),
    # 表现为"SD 卡上的修复永远不生效"。initramfs 的 resolve_device 用
    # blkid -t 解析 PARTUUID=, 与介质枚举顺序无关。@RP@ 由 4.3 建盘后回填。
    APPEND root=PARTUUID=@RP@ rootwait rw earlycon console=tty1 console=${SERIAL_CONSOLE} coherent_pool=2M irqchip.gicv3_pseudo_nmi=0 quiet splash vt.global_cursor_default=0 plymouth.ignore_serial_consoles $APPEND_EXTRA
EOF
    # 没匹配到 GPU overlay 时上面会留下一个空行, 清掉
    [ -z "$FDTOVERLAY_LINE" ] && sed -i '/^[[:space:]]*$/d' "$EXTLINUX"
    log "extlinux: /boot/$VBASE + $DTB_REL" 

    # --- 4.2.5 dtb 精简 ---
    # 改到 4.4 在"目标分区"上做: 母本 ext4 / rootfs 目录都保持全量 dtb,
    # 这样同一份 rootfs.ext4 还能继续给其它板卡出货。见 4.4。

    # --- 4.3 建盘 ---
    log "统计 rootfs 大小 (10GB 约 1-2 分钟, 无输出属正常)..."
    SIZE_MB=$(du -sh -m "$SRC_DIR" | cut -f1)
    SIZE_MB=$(( SIZE_MB * SIZE_EXTRA_PCT / 100 + 100 ))
    log "镜像大小: ${SIZE_MB} MiB"
    rm -f "$OUT_IMG"
    dd if=/dev/zero of="$OUT_IMG" bs=1M count=0 seek="$SIZE_MB"

    if [ "$USE_SINGLE" = "1" ]; then
        log "写入 u-boot (seek=64)..."
        dd if="$UBOOT_BIN" of="$OUT_IMG" bs=512 seek=64 conv=notrunc,fsync
    else
        log "写入 idbloader (seek=64)..."
        dd if="$IDBLOADER" of="$OUT_IMG" bs=512 seek=64 conv=notrunc,fsync
        log "写入 u-boot.itb (seek=16384)..."
        dd if="$UBOOT_ITB" of="$OUT_IMG" bs=512 seek=16384 conv=notrunc,fsync
    fi

    parted --script "$OUT_IMG" mklabel gpt
    parted --script "$OUT_IMG" mkpart primary ext4 "${PART_START_MIB}MiB" 100%
    parted --script "$OUT_IMG" name 1 root

    LOOP=$(losetup -f --show -P "$OUT_IMG")
    trap 'losetup -d "$LOOP" 2>/dev/null; [ $FROM_EXT4 -eq 1 ] && umount "$MNT" 2>/dev/null; rm -rf "$tmp" "$MNT" ./.mnt-dst' EXIT
    sleep 2
    PART="${LOOP}p1"; [ -b "$PART" ] || PART="$LOOP"

    ROOT_PARTUUID=$(blkid -s PARTUUID -o value "$PART")
    [ -n "$ROOT_PARTUUID" ] || { losetup -d "$LOOP" 2>/dev/null; die "读不到分区 PARTUUID, 无法生成 root=PARTUUID=  cmdline"; }
    sed -i "s/@RP@/$ROOT_PARTUUID/" "$EXTLINUX"
    # 占位符必须已被回填, 否则板子上拿到的是字面 @RP@ 直接起不来
    grep -q '@RP@' "$EXTLINUX" && die "extlinux.conf 仍残留 @RP@ 占位符: $EXTLINUX"
    log "root=PARTUUID=$ROOT_PARTUUID"

    mkfs.ext4 -F -L root "$PART"
    MNT2="./.mnt-dst"; rm -rf "$MNT2" 2>/dev/null || true; mkdir -p "$MNT2"
    mount "$PART" "$MNT2"
    log "拷贝 rootfs..."
    if [ $FROM_EXT4 -eq 1 ]; then
        cp -a "$MNT"/. "$MNT2"/
    else
        # --info=progress2: 每秒一行总进度 (百分比/速度/剩余时间)
        rsync -a --info=progress2 "$ROOTFS_DIR"/ "$MNT2"/
    fi

    # --- ★ 属主/权限审计 (2026-12-28 实测教训) ---
    # 宿主机侧手工热修/overlay 写入的文件会以构建用户 (而非 root) 身份落盘,
    # 其 mkdir -p 还会把 700 权限一路带到 /usr、/etc 顶层。镜像内降权用户
    # (messagebus 等) 因此 exec 直接 EACCES:
    #   dbus.service → status=203/EXEC "Failed to execute /usr/bin/dbus-daemon: Permission denied"
    # 在目标分区 (最终镜像) 上统一纠偏: 系统目录内 uid>=1000 全部归还 root,
    # 700 目录/文件补 a+rX。/home 不动 (live 用户合法属主)。
    log "rootfs 属主权限审计..."
    find "$MNT2"/etc "$MNT2"/usr "$MNT2"/bin "$MNT2"/sbin "$MNT2"/lib "$MNT2"/boot \
         -xdev -uid +999 -print0 2>/dev/null | xargs -0 -r chown root:root
    find "$MNT2"/etc "$MNT2"/usr "$MNT2"/var "$MNT2"/boot "$MNT2"/bin "$MNT2"/sbin \
         -xdev -type d -perm 700 -exec chmod 755 {} + 2>/dev/null || true
    find "$MNT2"/etc "$MNT2"/usr "$MNT2"/var "$MNT2"/boot \
         -xdev -type f -perm 700 -exec chmod 755 {} + 2>/dev/null || true
    # 构建残留目录不进出货镜像 (里面全是不该随镜像分发的 deb 副本)
    rm -rf "$MNT2/packages"
    _bad=$(find "$MNT2/usr" "$MNT2/etc" -xdev \( -uid +999 -o -type d -perm 700 \) 2>/dev/null | wc -l)
    [ "${_bad:-0}" = "0" ] || warn "属主审计后 $MNT2 仍有 $_bad 个异常条目, 请人工复查"

    # --- 4.4 在目标分区写 extlinux + 只留本板 dtb ---
    # 关键: 全部改动都落在 MNT2 (本次镜像), 母本 OUT_EXT4 / rootfs 目录保持原样,
    # 所以同一份 root.ext4 可以被 cm3588-nas / h96-m9 ... 反复出货。
    mkdir -p "$MNT2/boot/extlinux"
    cp -f "$EXTLINUX" "$MNT2/boot/extlinux/extlinux.conf"
    log "extlinux.conf 已写入镜像: /boot/extlinux/extlinux.conf"
    prune_other_dtbs "$MNT2" "$MNT2$DTB_REL"

    sync
    umount "$MNT2"
    [ $FROM_EXT4 -eq 1 ] && umount "$MNT"
    losetup -d "$LOOP"
    rm -rf "$tmp" "$MNT" "$MNT2"
    trap - EXIT

    log "完成: $(ls -lh "$OUT_IMG" | awk '{print $5, $9}')"
    echo "烧录: sudo dd if=$OUT_IMG of=/dev/sdX bs=4M status=progress conv=fsync"
}

#===============================================================================
run_timed() {
    local label="$1"; shift
    local t0 t1
    t0=$(date +%s)
    log "===== 开始: $label ====="
    "$@"
    t1=$(date +%s)
    log "===== 完成: $label (耗时 $((t1-t0))s) ====="
}

#===============================================================================
# 步骤封装: 完整流程 = 1 → 2(2a+2b) → 4(打包) → 5(整盘)
#===============================================================================
step_all() {
    # 每个环节都要显式拦失败: 被 `run_timed ... || RC=1` 这种 || 上下文调用时 errexit
    # 整条链是失效的, 裸调用会让失败的环节之后继续跑, 拿半套 rootfs 去打包出砖。
    step_base || die "1-基础 rootfs 失败, 终止完整流程"
    step_custom || die "2(2a+2b) 失败, 终止完整流程"
    # 2c: 硬解栈 (默认开; RKMPP_STACK=no 可跳过, 约省 3-5 小时但成品无 mpv/rkmpp)
    if [ "${RKMPP_STACK:-yes}" = "yes" ]; then
        step_rkmpp || die "2c-rkmpp 硬解栈失败, 终止完整流程"
    else
        warn "RKMPP_STACK=no: 跳过 rkmpp+mpv 硬解栈 —— 成品镜像将没有 mpv, 也无 rkmpp 硬解"
    fi
    step_pack || die "3-打包 root.ext4 失败, 终止完整流程"
    step_full || die "4-合成整盘镜像失败, 终止完整流程"
}

#===============================================================================
# 开跑前置检查: 凡是要用内核/u-boot deb 的步骤, 进门就把 deb 齐不齐查清楚
#   (2026-12-24 实测: packages/boot 里 4 个 deb 开跑前被移走, 脚本照样跑完 5665s 的 2a,
#    到 2b 才报 "找不到板卡 generic 的内核/u-boot deb" —— 白烧一个半小时)
#===============================================================================
preflight_debs() {
    # 只拦真正消费板卡 deb 的派发: 0 全链 / 3 装内核 / 5 合成 / 6=2+3 / 11、12 母本出货。
    # 2 (step_desktop) 本身不碰板卡 deb: 显式 --board 时仍早检 (保住"板号写错别白烧
    # 1.5 小时 2a"的初衷); 空板/generic = 母本链 1 2 9 10, 放行 (2026-12-29 实测
    # 不带 --board 会按 generic 假阳性拦截)。
    case "$1" in
        0|3|5|6|11|12) ;;
        2) [ -n "$BOARD_ID" ] && [ "$BOARD_ID" != "generic" ] || return 0 ;;
        *) return 0 ;;
    esac
    local d n
    if ! d=$(board_deb_dir 2>/dev/null); then
        die "开跑前检查失败: 板卡 $BOARD_ID 找不到内核/u-boot deb (查 debs/$BOARD_ID/ 或 packages/boot/)"
    fi
    n=$(ls "$d"/*.deb 2>/dev/null | wc -l | tr -d ' ')
    [ "${n:-0}" -ge 1 ] || die "开跑前检查失败: $d 里没有 .deb"
    log "开跑前检查通过: 内核/u-boot deb ← $d ($n 个)"
}

# $1 = 编号
run_step_num() {
    preflight_debs "$1"
    case "$1" in
        0) run_timed "完整流程(1→2→3→4→5)" step_all ;;
        1) run_timed "1-基础rootfs"        step_base ;;
        2) run_timed "2a-DDE+安装器"       step_desktop ;;
        3) run_timed "2b-内核+u-boot"      step_kernel ;;
        4) run_timed "3-打包root.ext4"     step_pack ;;
        5) run_timed "4-合成整盘镜像"      step_full ;;
        6) run_timed "2-desktop+kernel"    step_custom ;;
        7) step_repair ;;
        8) step_clean ;;
        9) run_timed "2c-rkmpp+mpv硬解栈"  step_rkmpp ;;
        10) run_timed "5-打包通用root.ext4" step_pack_base ;;
        11) run_timed "6-母本装内核+u-boot" step_kernel_ext4 ;;
        12) run_timed "7-母本出货(装内核+合成)" step_ship_from_base ;;
        *) return 1 ;;
    esac
}

flavor_cn() { [ "$FLAVOR" = "server" ] && echo "服务器版" || echo "桌面版"; }

show_menu() {
    local _fc _base _pkg _board_line _n _deb_now
    _fc=$(flavor_cn)
    _board_line="$BOARD_ID"
    [ -n "${BOARD_NAME:-}" ] && _board_line="$_board_line  $BOARD_NAME"
    [ -n "${BOOT_SOC:-}" ]   && _board_line="$_board_line  · $BOOT_SOC"

    # 备料状态实时刷新: [K]/[I] 跑完回到菜单时自动变 ✓
    _deb_now=$(board_deb_dir || true)
    if [ -n "$_deb_now" ]; then
        _n=$(ls "$_deb_now"/*.deb 2>/dev/null | wc -l | tr -d ' ')
        _pkg="${C_GR}✓${C_RST} ${_deb_now}  ${C_DIM}(${_n} 个 deb)${C_RST}"
    else
        _pkg="${C_YL}✗ 无 deb${C_RST}  ${C_DIM}按 [K] 本地编译, 或 [I] 从 armbian 输出导入${C_RST}"
    fi

    if [ -f "${BASE_EXT4:-}" ]; then
        _base="${C_GR}✓${C_RST} ${BASE_EXT4}  ${C_DIM}$(ls -lh "$BASE_EXT4" | awk '{print $5}')${C_RST}"
    else
        _base="${C_YL}✗ 未生成${C_RST}  ${C_DIM}建好母本后 [12] 每板出货只要 20 分钟${C_RST}"
    fi

    cat <<EOF

  ${C_BOLD}deepin 25 · Rockchip 镜像构建${C_RST}        ${C_DIM}$(date '+%Y-%m-%d %H:%M')${C_RST}
$_UI_RULE
  板卡   ${C_CY}${_board_line}${C_RST}
  口味   ${C_CY}${_fc}${C_RST}    DTB ${C_DIM}${BOOT_FDT_FILE:-按板卡 ID 模糊匹配}${C_RST}
  内核包 ${_pkg}
  母本   ${_base}
  镜像   ${C_DIM}${OUT_IMG}${C_RST}
$_UI_RULE
  ${C_CY}${C_BOLD}▍推荐路线${C_RST}
   ${C_BOLD}[ 0]${C_RST}  完整流程     1→2→3→9→4→5 一把出整盘 img    ${C_DIM}约 6–8 小时${C_RST}
   ${C_BOLD}[12]${C_RST}  从母本出货   复制母本→装本板内核→合成 img  ${C_DIM}约 20–30 分钟${C_RST}

  ${C_CY}${C_BOLD}▍备料 · 内核 / u-boot deb${C_RST}
   ${C_BOLD}[ K]${C_RST}  本地编 armbian 内核+u-boot → 自动归档 debs/ ${C_DIM}约 40–90 分钟${C_RST}
   ${C_BOLD}[ I]${C_RST}  从 armbian 输出目录导入现成 deb

  ${C_CY}${C_BOLD}▍通用母本${C_RST}
   ${C_BOLD}[10]${C_RST}  打包通用 root.ext4 (不含内核)  ${C_DIM}桌面 1→2→9→10 ｜ 服务器 1→10${C_RST}
   ${C_BOLD}[11]${C_RST}  母本 → 装本板内核 → 打板卡专属 ext4

  ${C_CY}${C_BOLD}▍分步 (按执行顺序)${C_RST}
   ${C_BOLD}[ 1]${C_RST}  基础 rootfs       ${C_BOLD}[ 2]${C_RST}  桌面 DDE+安装器    ${C_BOLD}[ 9]${C_RST}  rkmpp 硬解栈
   ${C_BOLD}[ 3]${C_RST}  装内核+u-boot     ${C_BOLD}[ 4]${C_RST}  打包 root.ext4     ${C_BOLD}[ 5]${C_RST}  合成整盘镜像
   ${C_BOLD}[ 6]${C_RST}  = 2+3 连跑 (旧用法)

  ${C_CY}${C_BOLD}▍工具${C_RST}
   ${C_BOLD}[ 7]${C_RST}  修复半配置包      ${C_BOLD}[ 8]${C_RST}  清理构建产物       ${C_BOLD}[ q]${C_RST}  退出
$_UI_RULE
  ${C_DIM}回车 = 0 ｜ 数字可连写 (345 / 1 2 9 10) ｜ K·I = 内核/u-boot 备料 ｜ --help 全部选项${C_RST}
EOF
}

# 菜单项 K: 本地编译 armbian 内核/u-boot deb 并归档进 debs/<board>/
menu_kub() {
    local s="scripts/build-kernel-uboot-local.sh"
    [ -r "$s" ] || s="$(dirname "$0")/scripts/build-kernel-uboot-local.sh"
    [ -r "$s" ] || { warn "找不到 $s —— 请先把仓库(含 scripts/)同步到本机"; return 0; }
    if [ -z "$BOARD_ID" ] || [ "$BOARD_ID" = "generic" ]; then
        warn "当前板卡为 generic, 无法定位 KERNEL_TARGET —— 请用 --board <id> 重启 (--list-boards 看清单)"
        return 0
    fi
    log "本地编译内核+u-boot: $s --board $BOARD_ID (日志另见 logs/kub-*)"
    bash "$s" --board "$BOARD_ID" || warn "本地编译未成功完成, 可查上面的报错处理后重按 K"
}

# 菜单项 I: 从已有 armbian 编译输出导入 deb (不触发编译)
menu_import() {
    local s="debs/import-from-armbian.sh"
    [ -r "$s" ] || s="$(dirname "$0")/debs/import-from-armbian.sh"
    [ -r "$s" ] || { warn "找不到 $s"; return 0; }
    if [ -z "$BOARD_ID" ] || [ "$BOARD_ID" = "generic" ]; then
        warn "当前板卡为 generic —— 请用 --board <id> 重启后再导入"
        return 0
    fi
    bash "$s" "$BOARD_ID" || warn "导入未完成, 确认 armbian 输出目录后重按 I (--armbian-out 可覆盖路径)"
}

usage() {
    local S="sudo $0"
    cat <<EOF

  ${C_BOLD}deepin 25 · Rockchip 镜像构建${C_RST}
$_UI_RULE
  ${C_DIM}用法${C_RST}  $S [编号...] [选项]

  ${C_DIM}编号（可连写 1 2 9 10 或 345；不带编号 = 弹菜单）${C_RST}
   0   完整流程 1→2→3→4→5（含 2c 硬解栈；RKMPP_STACK=no 可跳过）
   1   基础 rootfs              2   桌面 DDE + 安装器       3   内核 + u-boot
   4   打包 root.ext4           5   合成整盘镜像            6   = 2 + 3（兼容）
   7   修复中断的半配置包       8   清理构建产物
   9   rkmpp + mpv 硬解栈（3-5 小时）
   10  打包通用 root.ext4（不含内核/u-boot，即"母本"）
   11  母本 → 装本板内核/u-boot → 板卡专属 root.ext4
   12  = 11 + 5（从母本一步出货，最常用）
   K / I 仅交互菜单内可用: K=本地编 armbian 内核+u-boot deb; I=导入现成 deb

  ${C_DIM}通用母本流水线（一次贵，之后每块板很便宜）${C_RST}
   # ① 一次性（3-5 小时），得到不含内核的通用母本
   $S --flavor desktop 1 2 9 10     # → deepin-25-desktop-base.root.ext4
   $S --flavor server  1 10         # → deepin-25-server-base.root.ext4
   # ② 每块板（20-30 分钟）
   $S --flavor desktop --board h96-m9 12
   BASE_EXTRA_MB=3072 $S 10         母本预留空间（默认 2048 MiB）
   --base-ext4 <file>               指定另一份母本

  ${C_DIM}口味${C_RST}（二选一；母本 / 镜像 / rootfs 目录各自独立）
   --flavor desktop    桌面版：DDE + 安装器 + 可选 rkmpp     (rootfs/deepin-crimson)
   --flavor server     服务器版：minbase，无桌面              (rootfs/deepin-crimson-server)
   镜像名 deepin-25[-server]-<板卡>-<日期>.img；不指定时按 rootfs 内容自动判定

  ${C_DIM}板卡${C_RST}（boards/<soc>/<id>.board，字段对齐 Armbian config/boards）
   $S --board cm3588-nas 0         指定板卡（决定 u-boot / DTB / 串口 / 内核参数）
   $S --list-boards                列出全部板卡
   BOARD_ID=h96-m9 $S 0            环境变量等价写法
   不指定时从 debs/*/ 或 packages/boot/ 的 u-boot 包名推断

  ${C_DIM}内核/u-boot 包${C_RST}（按板卡名归档，一板一目录）
   debs/<board-id>/                优先；4 个包 = image + dtb + headers + u-boot
   packages/boot/                  旧布局，仍兼容
   ./debs/import-from-armbian.sh <board-id>    从 Armbian 输出导入
   ./debs/import-from-armbian.sh --list        看可导入的板卡
   DEBS_ROOT=/data/debs $S ...     换归档目录

  ${C_DIM}多板共用 root.ext4${C_RST}（母本只读；出货时只换 u-boot / DTB / extlinux）
   $S --board cm3588-nas --rootfs-ext4 deepin-25-h96-m9-20261031.root.ext4 5
   前提：两板内核主版本相同（root.ext4 绑 /lib/modules + initramfs）
   不指定时：本板没有自己的 .root.ext4 且目录里只有一份 → 自动复用

  ${C_DIM}旧式长选项${C_RST}
   --base --desktop --kernel --rkmpp --custom --pack --full --repair --clean
   --pack-base --kernel-ext4 --ship --flavor <server|desktop>

  ${C_DIM}环境变量${C_RST}
   KEEP_ONLY_BOARD_DTB=no   保留全部 dtb（默认只留本板，省 ~100MB）
   APPEND_EXTRA="cma=512M"  覆盖内核参数
   ALLOW_ANY_DTB=yes        允许乱选 dtb（调试）
   BASE_ALLOW_KERNEL=yes    允许把带内核的 rootfs 打成"通用"母本
   MKJOBS=4                 第 9 步(2c)源码编译并行度, 默认 2 (小内存虚机别调高)
   RKMPP_DEB=no             第 9 步(2c)禁用预编 deb 捷径, 强制源码编译
   RKMPP_DEB_DIR=DIR        预编硬解栈 deb 目录 (默认 rkmpp/debs/):
                            单包 rkmpp-stack_*.deb = Actions 自编档 (含 mpv);
                            再放 mpv-rkmpp_*.deb 则切双包模式 (scaffold 拆分档,
                            同事务安装; 复核不过自动回落源码编译)
EOF
}

# 把 "345" 拆成 3 4 5 逐位执行 (纯 bash, 不依赖 fold)
run_step_digits() {
    local s="$1" i n
    for (( i=0; i<${#s}; i++ )); do
        n="${s:i:1}"
        case "$n" in
            [0-9]) run_step_num "$n" || { RC=1; break; } ;;
            *) echo "未知编号: $n (在 \"$s\" 中)"; return 1 ;;
        esac
    done
}

menu_pick() {
    local _pick
    while :; do
        show_menu
        printf "  ${C_BOLD}选择${C_RST} [0]: "
        # 输入被关闭 (nohup/管道/EOF) 时直接退出 —— 绝不能兜底成 0 跑 5 小时完整流程
        if ! read -r _pick; then
            printf "\n  ${C_DIM}输入已关闭 (EOF)，未做任何操作${C_RST}\n"
            exit 0
        fi
        [ -z "${_pick:-}" ] && _pick=0
        case "$_pick" in
            q|Q|quit|exit) printf "  ${C_DIM}已退出${C_RST}\n"; exit 0 ;;
            k|K)           menu_kub ;;
            i|I)           menu_import ;;
            10|11|12)      run_step_num "$_pick" || RC=1; break ;;
            [0-9])         run_step_num "$_pick" || RC=1; break ;;
            [0-9][0-9]*)   run_step_digits "$_pick" || RC=1; break ;;
            *)             printf "  ${C_YL}无效输入: %s${C_RST}  ${C_DIM}(0-12 / K / I / q)${C_RST}\n" "$_pick" ;;
        esac
    done
    printf "\n  ${C_DIM}本次结束。再运行一次可继续下一步${C_RST}\n"
}

#-------------------------------------------------------------------------------
# 参数处理: 无参数 + 交互式终端 → 弹菜单; 无参数且非交互 → 跑完整流程 (兼容)
#-------------------------------------------------------------------------------
RC=0
if [ $# -eq 0 ]; then
    if [ -t 0 ]; then
        menu_pick
        exit $RC
    else
        set -- 0
    fi
fi

for _a in "$@"; do
    case "$_a" in
        # 两位数步骤必须先判断, 否则 "10" 会被 run_step_digits 拆成 1 和 0
        # 任一步失败即中止后续步骤: 继续跑只会拿半套 rootfs 打包出砖品
        10|11|12)          run_step_num "$_a" || { RC=1; break; } ;;
        0|1|2|3|4|5|6|7|8|9) run_step_num "$_a" || { RC=1; break; } ;;
        [0-9][0-9]*)       run_step_digits "$_a" || { RC=1; break; } ;;
        -m|--menu)         menu_pick ;;
        --list-boards)     board_list; exit 0 ;;
        --base)            run_timed "1-基础rootfs"     step_base ;;
        --desktop)         run_timed "2a-DDE+安装器"    step_desktop ;;
        --kernel)          run_timed "2b-内核+u-boot"   step_kernel ;;
        --rkmpp)           run_timed "2c-rkmpp+mpv硬解栈" step_rkmpp ;;
        --custom)          run_timed "2-desktop+kernel" step_custom ;;
        --pack)            run_timed "3-打包root.ext4"  step_pack ;;
        --full)            run_timed "4-合成整盘镜像"   step_full ;;
        --pack-base)       run_timed "5-打包通用root.ext4" step_pack_base ;;
        --kernel-ext4)     run_timed "6-母本装内核+u-boot" step_kernel_ext4 ;;
        --ship)            run_timed "7-母本出货"       step_ship_from_base ;;
        --repair)          step_repair ;;
        --clean)           step_clean ;;
        all)               run_timed "完整流程" step_all ;;
        -h|--help)         usage; exit 0 ;;
        "")                : ;;
        *)                 echo "未知参数: $_a"; usage; exit 1 ;;
    esac
done
exit $RC
