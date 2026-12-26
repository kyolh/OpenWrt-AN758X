#!/usr/bin/env bash
# ================================================================
# diy-part1.sh —— 拉取可选插件到 package/custom 并校验索引
#
# 运行目录：ponwrt 源码根目录（feeds 安装之后、加载 .config 之前）
# 用法：把需要的插件开关改成 true，再到 configs/<机型>.config 里
#       把对应 "# CONFIG_PACKAGE_xxx is not set" 改成 "=y"
#
# 温度由 autocore 的 /sbin/tempinfo 提供（files/sbin/tempinfo）
# ================================================================

# 严格模式 + pipefail，任何命令失败都立即退出
# ⚠ 全局 IFS=$'\n\t' 不含空格：所有按空格分割的 read 必须局部覆盖 IFS
set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_START=$(date +%s)
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PKG_DIR="$(pwd)/package/custom"      # 绝对路径，中途 cd 不失效
readonly PKGINFO="tmp/.packageinfo"

# ---------------------------------------------------------
# 本机机型 config 文件名（用于精确检测架构 / 内核版本）
# ⚠ 修改机型时同步改这里
# ---------------------------------------------------------
readonly MACHINE_CONFIG="configs/AN758X.config"

# ---------------------------------------------------------
# 插件开关（显式声明每一个，避免未定义变量）
# ---------------------------------------------------------
readonly ADD_AIROHA_NPU=true        # luci-app-airoha-npu（Airoha SoC 状态页）
readonly ADD_PASSWALL=false         # luci-app-passwall（含依赖源）
readonly ADD_OPENCLASH=false        # luci-app-openclash ⚠ 依赖 Ruby/Rust，编译极慢
readonly ADD_MOSDNS=false           # luci-app-mosdns + v2ray-geodata
readonly ADD_LUCKY=false            # luci-app-lucky（DDNS + socat）
readonly ADD_TAILSCALE=false        # luci-app-tailscale
readonly ADD_OPENLIST=false         # luci-app-openlist2（alist/openlist 挂载）
readonly ADD_SMARTDNS=false         # luci-app-smartdns

# FlowCone（eBPF Full-Cone NAT）默认关闭：
# ⚠ FlowCone 与硬件流表卸载（PPE）互斥——开启 FlowCone 必须关 flow_offloading_hw，
# 040G 需要硬件加速，故默认走 nft fullcone 内核补丁路线（conntrack 层，PPE 兼容）。
# 仅当构建"关硬件加速的 eBPF 实验变体"时改为 true，并同步：
#   1) configs/<机型>.config 写 =y 三件套 2) yml 8.6 inject_flowcone 生效
#   3) uci-defaults 关闭 flow_offloading_hw + nft fullcone 互斥
readonly ADD_FLOWCONE=false

# ---------------------------------------------------------
# 插件清单——"开关 + 仓库 + 目录 + 分支"集中在这里
# 新增插件只需加一行，不再到处复制粘贴 if
# ---------------------------------------------------------
readonly PKG_LIST=(
    "luci-app-airoha-npu|${ADD_AIROHA_NPU}|https://github.com/luanmuc/luci-app-airoha-npu|main"
    "openwrt-passwall-packages|${ADD_PASSWALL}|https://github.com/xiaorouji/openwrt-passwall-packages|main"
    "openwrt-passwall|${ADD_PASSWALL}|https://github.com/xiaorouji/openwrt-passwall|main"
    "luci-app-mosdns|${ADD_MOSDNS}|https://github.com/sbwml/luci-app-mosdns|v5"
    "v2ray-geodata|${ADD_MOSDNS}|https://github.com/sbwml/v2ray-geodata|master"
    "luci-app-lucky|${ADD_LUCKY}|https://github.com/sirpdboy/luci-app-lucky|main"
    "luci-app-tailscale|${ADD_TAILSCALE}|https://github.com/asvow/luci-app-tailscale|main"
    "luci-app-openlist2|${ADD_OPENLIST}|https://github.com/sbwml/luci-app-openlist2|main"
    "luci-app-smartdns|${ADD_SMARTDNS}|https://github.com/pymumu/luci-app-smartdns|master"
    "smartdns|${ADD_SMARTDNS}|https://github.com/pymumu/smartdns|master"
)

log()      { echo "[$(date '+%H:%M:%S')] $*"; }
die()      { echo "::error::$*" >&2; exit 1; }
group()    { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

#临时加入诊断
echo "========== XPON SOURCE INFO =========="
git -C feeds/pon_drivers rev-parse HEAD
grep -n 'PKG_RELEASE' feeds/pon_drivers/airoha-xpon/Makefile

echo "========== PLOAM HEAD =========="
sed -n '1,45p' feeds/pon_drivers/airoha-xpon/src/airoha-xpon-ploam.c

echo "========== DIAGNOSTICS =========="
sed -n '480,530p' feeds/pon_drivers/airoha-xpon/src/airoha-xpon-diagnostics.c

echo "========== PRIVATE HEADER =========="
sed -n '230,275p' feeds/pon_drivers/airoha-xpon/src/airoha-xpon-private.h

echo "========== SOURCE STATUS =========="
git -C feeds/pon_drivers status --short
echo "======================================"

# ---------------------------------------------------------
# Airoha XPON：multicast GEM RX gate（pbs05/ponwrt XPON r72）
# feeds 已在 workflow 前一步更新并安装；仅修改 XPON 驱动 feed，
# 不覆盖整个驱动，不改动 MF / MD 机型配置。
# 目标 feed commit: 342bb3ae83251e93ef39e12a5885baa31c44855a
# ---------------------------------------------------------
apply_airoha_xpon_mcast_patch() {
    local feed_dir="feeds/pon_drivers"
    local driver_dir="$feed_dir/airoha-xpon/src"
    local patch_file="$SCRIPT_DIR/patches/airoha-xpon-r77-multicast-gem-rx-gate.patch"
    local expected_commit="342bb3ae83251e93ef39e12a5885baa31c44855a"
    local actual_commit=""

    [ -f "$patch_file" ] || die "XPON r72 补丁文件不存在: $patch_file"
    [ -f "$feed_dir/airoha-xpon/Makefile" ] || die "PON 驱动 feed 未找到: $feed_dir/airoha-xpon/Makefile"
    [ -f "$driver_dir/airoha-xpon-ploam.c" ] || die "XPON 驱动源码不完整: $driver_dir"

    actual_commit="$(git -C "$feed_dir" rev-parse HEAD 2>/dev/null)" \
        || die "无法读取 pon_drivers feed commit，拒绝对未知版本应用 XPON 补丁"
    [ "$actual_commit" = "$expected_commit" ] \
        || die "XPON feed 版本不匹配：期望 $expected_commit，实际 $actual_commit；未修改驱动"

    group "应用 Airoha XPON r77 multicast GEM RX gate 补丁"
    if git -C "$feed_dir" apply --reverse --check "$patch_file" >/dev/null 2>&1; then
        log "  ↷ r72 补丁已存在，跳过重复应用"
    else
        if ! git -C "$feed_dir" apply --check "$patch_file"; then
            die "XPON r72 补丁与当前驱动源码不匹配；已停止构建，未强行修改驱动"
        fi
        git -C "$feed_dir" apply "$patch_file" \
            || die "XPON r77 补丁应用失败"
        log "  ✅ 已将 multicast GEM RX gate 应用到 XPON r77 驱动"
    fi

    grep -q 'multicast_gem_rx_show' "$driver_dir/airoha-xpon-control.c" \
        || die "XPON 补丁校验失败：缺少 multicast_gem_rx sysfs 接口"
    grep -q 'airoha_xpon_mcast_work' "$driver_dir/airoha-xpon-ploam.c" \
        || die "XPON 补丁校验失败：缺少 multicast GEM 定时任务"
    endgroup
}

apply_airoha_xpon_mcast_patch

# 带指数退避的重试
retry() {
    local attempts=$1 max=$2; shift 2
    while (( attempts <= max )); do
        if "$@"; then return 0; fi
        local rc=$?
        log "  ↻ 第 ${attempts}/${max} 次失败（rc=${rc}），${attempts}0s 后重试…"
        sleep $(( attempts * 10 ))
        attempts=$(( attempts + 1 ))
    done
    return 1
}

# git clone：正确处理退出码，日志写文件，失败时全量输出
clone() {
    # clone <url> <dest> [branch] [filter]
    local url="$1" dir="$2" br="${3:-}" filter="${4:---depth=1}"
    # 目录里含 .git 才算"已克隆"，半成品目录清掉重来
    if [ -d "$dir/.git" ]; then
        log "  ↷ 已存在，跳过: $dir"
        return 0
    fi
    rm -rf "$dir"

    local log_file
    log_file="$(mktemp /tmp/clone-XXXXXX.log)"
    local args=(git clone --progress $filter)
    [ -n "$br" ] && args+=(-b "$br")
    args+=("$url" "$dir")

    log "  ⤓ $(basename "$url") -> $dir"
    if ! retry 1 3 "${args[@]}" >"$log_file" 2>&1; then
        echo "--- git clone 失败，完整日志 ---" >&2
        cat "$log_file" >&2
        echo "-----------------------------------" >&2
        rm -f "$log_file"
        return 1
    fi
    rm -f "$log_file"

    if [ ! -f "$dir/Makefile" ]; then
        log "  ⚠ $dir 无根 Makefile，视为源仓库/子包容器"
    fi
    local commit
    commit=$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || echo "unknown")
    log "  ✅ $(basename "$dir") @ ${commit}"
}

# ================================================================
# 目标架构推断
# ⚠ 绝不能用 uname -m：脚本跑在 GitHub Actions runner（x86_64）上，
#   那是宿主机架构，不是固件目标机架构。
# 推断顺序：
#   1) 本机机型 config（MACHINE_CONFIG）中的 CONFIG_ARCH
#   2) 根目录 .config（若已生成）
#   3) configs/ 全局扫描
#   4) 兜底：aarch64（040G-mf/md = Airoha AN7581，恒为 ARM64）
# ================================================================
detect_target_arch() {
    local arch=""
    # 1) 本机机型 config 优先（避免扫到其他机型的配置）
    if [ -f "$MACHINE_CONFIG" ]; then
        arch="$(grep -oP 'CONFIG_ARCH="\K[^"]+' "$MACHINE_CONFIG" 2>/dev/null || true)"
        [ -n "$arch" ] && { echo "$arch"; return; }
    fi
    # 2) 根目录 .config
    if [ -f .config ]; then
        arch="$(grep -oP 'CONFIG_ARCH="\K[^"]+' .config 2>/dev/null || true)"
        [ -n "$arch" ] && { echo "$arch"; return; }
    fi
    # 3) configs/ 全局扫描
    if [ -d configs ]; then
        arch="$(grep -rhoP 'CONFIG_ARCH="\K[^"]+' configs/ 2>/dev/null | sort -u | head -1 || true)"
        [ -n "$arch" ] && { echo "$arch"; return; }
    fi
    echo "aarch64"
}

# ================================================================
# 固件内核版本检测
# honk-inbound release 命名中的 -6.12- / -6.6- 表示
# "适用于该内核版本及以上"（BPF CO-RE 向后兼容高版本内核）：
#   固件内核 >= 6.12 → 用 -6.12- 包
#   固件内核 >= 6.6  且 < 6.12 → 用 -6.6- 包
# 优先读本机机型 config，读不到再全局扫描（取最大版本）。
# ================================================================
detect_target_kver() {
    local kver=""
    if [ -f "$MACHINE_CONFIG" ]; then
        kver="$(grep -oP 'CONFIG_LINUX_\K\d+_\d+(?==y)' "$MACHINE_CONFIG" 2>/dev/null | head -1 | tr '_' '.' || true)"
        [ -n "$kver" ] && { echo "$kver"; return; }
    fi
    if [ -d configs ]; then
        # 全局扫描时按版本号排序取最大，避免随机抽中旧版本
        kver="$(grep -rhoP 'CONFIG_LINUX_\K\d+_\d+(?==y)' configs/ 2>/dev/null \
            | tr '_' '.' | sort -V | tail -1 || true)"
    fi
    echo "$kver"
}

# ================================================================
# 主流程
# ================================================================

group "拉取可选插件 (diy-part1.sh)"
mkdir -p "$PKG_DIR"
endgroup

group "克隆插件仓库（共 ${#PKG_LIST[@]} 项清单）"
ENABLED_COUNT=0
FAILED_PKGS=()
for entry in "${PKG_LIST[@]}"; do
    IFS='|' read -r name enabled url branch <<<"$entry"
    if [ "$enabled" != "true" ]; then
        log "  ⊘ $name 未启用"
        continue
    fi
    ENABLED_COUNT=$((ENABLED_COUNT + 1))
    if ! clone "$url" "$PKG_DIR/$name" "$branch"; then
        FAILED_PKGS+=("$name")
        echo "::error::克隆失败: $name ($url)"
    fi
done
endgroup

# 特殊处理：passwall 仓库里嵌套了 luci-app-passwall2，需要剔除
if [ "$ADD_PASSWALL" = "true" ] && [ -d "$PKG_DIR/openwrt-passwall/luci-app-passwall2" ]; then
    rm -rf "$PKG_DIR/openwrt-passwall/luci-app-passwall2"
    log "  ✂ 已剔除 luci-app-passwall2"
fi

(( ${#FAILED_PKGS[@]} == 0 )) || die "以下插件克隆失败: ${FAILED_PKGS[*]}"

group "清理重复嵌套目录"
# 个别仓库会在根目录 + 同名子目录里各放一份，会把扫描打断。
while IFS= read -r mkfile; do
    pkg_dir="$(dirname "$mkfile")"
    pkg_name="$(basename "$pkg_dir")"
    nested="$pkg_dir/$pkg_name"
    if [ -d "$nested" ] && [ -f "$nested/Makefile" ]; then
        rm -rf "$nested"
        log "  ✂ 已移除重复嵌套目录: $pkg_name/$pkg_name"
    fi
done < <(find "$PKG_DIR" -mindepth 2 -maxdepth 2 -type f -name Makefile)
endgroup

# ================================================================
# 覆盖 feeds/luci 中的 dae / honk，集成 luci-app-daeuniverse
# ⚠ 必须放在「重建包索引」之前，否则 prepare-tmpinfo 扫不到，
#   defconfig 会把 .config 里的 =y 静默剔除
#
# QiuSimons 仓库结构（容器无根 Makefile，子包带 Makefile）：
#   dae/  honk/  luci-app-daeuniverse/
# 注意子包 luci-app-daeuniverse 与仓库同名，因此容器必须用
# 临时目录名 clone，子包搬完后删容器，避免"mv 目录进自身"冲突。
# ================================================================
group "集成 luci-app-daeuniverse（覆盖 feeds 中的 dae / honk）"

rm -rf feeds/luci/applications/luci-app-dae feeds/luci/applications/luci-app-honk
rm -rf feeds/packages/net/dae feeds/packages/net/honk
rm -rf package/feeds/*/dae package/feeds/*/honk \
       package/feeds/*/luci-app-dae package/feeds/*/luci-app-honk

SRC="$PKG_DIR/.daeuniverse-src"
rm -rf "$SRC"
clone https://github.com/QiuSimons/luci-app-daeuniverse.git "$SRC" "" --depth=1

# ------------------------------------------------------------------
# buildroot 只扫 package/<feed>/<pkg>/Makefile 三层深度，
# 所有带 Makefile 的一级子包提升到 package/custom 顶层（目录名=包名）
# ------------------------------------------------------------------
promoted=0
PROMOTED_NAMES=()
for sub in "$SRC"/*/; do
    sub="${sub%/}"
    name="$(basename "$sub")"
    case "$name" in .*) continue ;; esac   # 跳过隐藏目录
    [ -f "$sub/Makefile" ] || continue
    rm -rf "$PKG_DIR/$name"
    mv "$sub" "$PKG_DIR/$name"
    log "  ⇪ 提升子包: $name"
    PROMOTED_NAMES+=("$name")
    promoted=$((promoted + 1))
done
(( promoted > 0 )) || die "daeuniverse 仓库未找到任何带 Makefile 的子包，仓库结构可能已变"
rm -rf "$SRC"
log "  ✅ 子包提升完成: ${PROMOTED_NAMES[*]}（临时容器已清理）"
endgroup

# ------------------------------------------------------------------
# FlowCone：官方提供 openwrt/{flowcone,nat6,luci-app-flowcone} 三个包目录
# ⚠ 默认关闭（ADD_FLOWCONE=false）：与硬件流表卸载（PPE）互斥，
#   040G 走 nft fullcone 内核补丁 + 硬件加速路线。
# 仅 eBPF 实验变体改为 true；且必须在「重建包索引」之前复制。
# ------------------------------------------------------------------
FLOWCONE_INTEGRATED=false
if [ "$ADD_FLOWCONE" = "true" ]; then
    group "集成 FlowCone（eBPF Full-Cone NAT 三件套）"
    if [ ! -d "$PKG_DIR/flowcone" ]; then
        SRC_FC="$PKG_DIR/.flowcone-src"
        rm -rf "$SRC_FC"
        clone https://github.com/QiuSimons/FlowCone.git "$SRC_FC" "" --depth=1
        for sub in flowcone nat6 luci-app-flowcone; do
            [ -f "$SRC_FC/openwrt/$sub/Makefile" ] \
                || die "FlowCone 仓库结构已变：openwrt/$sub/Makefile 缺失"
            rm -rf "$PKG_DIR/$sub"
            cp -r "$SRC_FC/openwrt/$sub" "$PKG_DIR/$sub"
            log "  ⇪ 已就位: $sub"
        done
        rm -rf "$SRC_FC"
        log "  ✅ FlowCone 三件套已就位: flowcone nat6 luci-app-flowcone"
        log "  ⚠ 提醒：FlowCone 与 PPE 硬件加速互斥，uci-defaults 必须关闭 flow_offloading_hw"
    fi
    FLOWCONE_INTEGRATED=true
    endgroup
else
    log "  ⊘ FlowCone 未启用（默认走 nft fullcone + PPE 硬件加速路线）"
    # 防御：万一之前 CI 缓存/工作区残留了 FlowCone 目录而本次已关闭，
    # 清理掉，避免"包在索引里但 config 没选"的歧义
    for sub in flowcone nat6 luci-app-flowcone; do
        if [ -d "$PKG_DIR/$sub" ]; then
            rm -rf "$PKG_DIR/$sub"
            log "  ✂ 已清理残留 FlowCone 包目录: $sub"
        fi
    done
fi

# ------------------------------------------------------------------
# HONK 核心由 luci-app-daeuniverse 自身的 build_honk_core.sh 构建。
# 不再从其他仓库预下载 honk-core.bin，也不删除 .stamp：上游构建脚本
# 会校验源码、架构、构建参数和二进制 SHA256；无匹配 stamp 时应使用
# workflow 安装的 Rust / Zig / bpf-linker / cargo-zigbuild 从源码构建。
# ------------------------------------------------------------------
HONK_ARCH="$(detect_target_arch)"
KVER="$(detect_target_kver)"
HONK_TAG="source-build (upstream pinned toolchain)"
log "  🎯 HONK 核心将按源码包自身版本构建: arch=$HONK_ARCH kernel=${KVER:-unknown}"

# ------------------------------------------------------------------
# PKG_HASH 大写 SKIP 占位改为小写 skip（scripts/download.pl 只识别小写）。
# 大写 SKIP 会触发 "Cannot find appropriate hash command ..."。
# 只匹配纯占位行，不会误伤真实哈希。
# ------------------------------------------------------------------
if [ -d "$PKG_DIR/luci-app-daeuniverse" ] || [ -d "$PKG_DIR/honk" ] || [ -d "$PKG_DIR/dae" ]; then
    group "修正 daeuniverse 家族 Makefile 哈希占位"
    hash_patched=0
    for dir in "$PKG_DIR/luci-app-daeuniverse" "$PKG_DIR/honk" "$PKG_DIR/dae"; do
        [ -d "$dir" ] || continue
        while IFS= read -r -d '' mkfile; do
            if grep -qE '^[[:space:]]*PKG_(HASH|MIRROR_HASH)[[:space:]]*:?=[[:space:]]*SKIP[[:space:]]*$' "$mkfile"; then
                sed -i -E 's/^([[:space:]]*PKG_(HASH|MIRROR_HASH)[[:space:]]*:?=[[:space:]]*)SKIP[[:space:]]$/\1skip/' "$mkfile"
                log "  ✏ 修正 $(basename "$(dirname "$mkfile")")/Makefile：PKG_*HASH SKIP → skip"
                hash_patched=$((hash_patched + 1))
            fi
        done < <(find "$dir" -type f -name Makefile -print0)
    done
    log "  ✅ Makefile 哈希占位修正: ${hash_patched} 处"
    endgroup
fi

# OpenClash update to latest version
#rm -rf feeds/luci/applications/luci-app-openclash
#git clone --depth=1 -b dev https://github.com/vernesong/OpenClash.git \
#    feeds/luci/applications/luci-app-openclash

group "重建包索引"
# 必须连 stamp 一起删：prepare-tmpinfo 有 scan_unchanged 优化，
# stamp 不删的话索引不会真正重建
rm -rf tmp/info/.packageinfo-* tmp/info/.files-packageinfo.mk
rm -f tmp/.packageinfo tmp/.targetinfo
rm -f tmp/info/.scan-packageinfo.stamp tmp/info/.scan-targetinfo.stamp
rm -f tmp/.config-package.in tmp/.config-target.in
make -s prepare-tmpinfo OPENWRT_BUILD= 2>&1 | tail -5 || true
[ -s "$PKGINFO" ] || die "$PKGINFO 为空，prepare-tmpinfo 失败"
log "  ✅ tmp/.packageinfo 共 $(grep -c '^Package: ' "$PKGINFO") 个包"
endgroup

group "包索引校验"
INDEX_MISS=()
for d in "$PKG_DIR"/*; do
    [ -d "$d" ] || continue
    n="$(basename "$d")"
    [ -f "$d/Makefile" ] || { log "  ⊘ $n（无根 Makefile，跳过）"; continue; }
    if grep -qx "Package: $n" "$PKGINFO"; then
        log "  ✅ $n"
    else
        log "  ❌ $n 未进索引"
        INDEX_MISS+=("$n")
        for f in "logs/package/$n/dump.txt" "logs/package/custom/$n/dump.txt"; do
            [ -f "$f" ] && { echo "===== $f ====="; tail -25 "$f"; }
        done
    fi
done
endgroup

group "必装插件硬校验"
# config 里已写 =y 的包都必须出现在索引里，否则 defconfig 会静默剔除
# FlowCone 三件套仅在 ADD_FLOWCONE=true 时加入必装清单
# （nft fullcone 是内核补丁，不是包，不在此清单；由 yml 内核符号校验兜底）
CRITICAL_PKGS=(luci-app-airoha-npu)
if [ "$FLOWCONE_INTEGRATED" = "true" ]; then
    CRITICAL_PKGS+=(flowcone nat6 luci-app-flowcone)
fi

[ -f feeds/luci/luci.mk ] || die "feeds/luci/luci.mk 缺失，LuCI app 无法解析"

HARD_MISS=()
for r in "${CRITICAL_PKGS[@]}"; do
    grep -qx "Package: $r" "$PKGINFO" || HARD_MISS+=("$r")
done
if (( ${#HARD_MISS[@]} > 0 )); then
    for m in "${HARD_MISS[@]}"; do
        echo "::error::必装插件 $m 未进索引，defconfig 会静默剔除 =y"
    done
    exit 1
fi
log "  ✅ 必装插件全部就绪: ${CRITICAL_PKGS[*]}"

# daeuniverse 家族三件套专项兜底（luci-app + 两个核心二进制包）
DAEU_FAMILY=(luci-app-daeuniverse dae honk)
FAM_MISS=()
for r in "${DAEU_FAMILY[@]}"; do
    grep -qx "Package: $r" "$PKGINFO" || FAM_MISS+=("$r")
done
if (( ${#FAM_MISS[@]} > 0 )); then
    for m in "${FAM_MISS[@]}"; do
        echo "::error::daeuniverse 家族包 $m 未进索引（检查目录名 / Makefile 位置 / 子包提升）"
    done
    exit 1
fi
log "  ✅ daeuniverse 家族包就绪: ${DAEU_FAMILY[*]}"

# FlowCone 家族专项兜底（仅在集成时校验，与 CRITICAL_PKGS 二重保险）
FLOWCONE_FAMILY=(flowcone nat6 luci-app-flowcone)
if [ "$FLOWCONE_INTEGRATED" = "true" ]; then
    FC_MISS=()
    for r in "${FLOWCONE_FAMILY[@]}"; do
        grep -qx "Package: $r" "$PKGINFO" || FC_MISS+=("$r")
    done
    if (( ${#FC_MISS[@]} > 0 )); then
        for m in "${FC_MISS[@]}"; do
            echo "::error::FlowCone 家族包 $m 未进索引（检查 $PKG_DIR/$m/Makefile 是否存在及包名是否匹配）"
        done
        exit 1
    fi
    log "  ✅ FlowCone 家族包就绪: ${FLOWCONE_FAMILY[*]}"
else
    log "  ⊘ FlowCone 家族未集成（nft fullcone + 硬件加速路线）"
fi
endgroup

# ================================================================
# 输出 GitHub Step Summary，Actions 页面直接看结果
# ================================================================
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    HONK_VER_DISPLAY="${HONK_TAG:-}"
    if [ -z "$HONK_VER_DISPLAY" ] && [ -f "$HONK_VER_FILE" ]; then
        HONK_VER_DISPLAY="$(cat "$HONK_VER_FILE")（缓存）"
    fi
    {
        echo "## diy-part1.sh 执行报告"
        echo ""
        echo "| 项目 | 值 |"
        echo "|---|---|"
        echo "| 启用插件 | ${ENABLED_COUNT} / ${#PKG_LIST[@]} |"
        echo "| honk-core 目标架构 | ${HONK_ARCH} |"
        echo "| honk-core 固件内核 | ${KVER:-未知} |"
        echo "| honk-core 版本 | ${HONK_VER_DISPLAY:-未知} |"
        echo "| 索引缺失 | ${INDEX_MISS[*]:-无} |"
        echo "| 必装校验 | ✅ 通过（${CRITICAL_PKGS[*]}） |"
        echo "| daeuniverse 家族 | ✅ 就绪（${DAEU_FAMILY[*]}） |"
        if [ "$FLOWCONE_INTEGRATED" = "true" ]; then
            echo "| FlowCone 家族 | ✅ 就绪（${FLOWCONE_FAMILY[*]}）⚠ 需关硬件加速 |"
        else
            echo "| Full-Cone 路线 | nft fullcone 补丁 + PPE 硬件加速（FlowCone 未集成） |"
        fi
        echo "| 耗时 | $(( $(date +%s) - SCRIPT_START ))s |"
    } >> "$GITHUB_STEP_SUMMARY"
fi

log "🎉 diy-part1.sh 执行完毕"
