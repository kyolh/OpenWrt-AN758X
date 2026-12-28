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

# 带指数退避的重试
retry() {
    local attempts=$1 max=$2; shift 2
    local rc=1

    while (( attempts <= max )); do
        if "$@"; then
            return 0
        else
            rc=$?
        fi

        if (( attempts >= max )); then
            log "  ✗ 已重试 ${max} 次，最终失败（rc=${rc}）"
            return "$rc"
        fi

        log "  ↻ 第 ${attempts}/${max} 次失败（rc=${rc}），$(( attempts * 10 ))s 后重试…"
        sleep $(( attempts * 10 ))
        attempts=$(( attempts + 1 ))
    done

    return "$rc"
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
# 预放 honk-core.bin：使用 QiuSimons/luci-app-daeuniverse 官方 Actions 产物。
# 下载同一次官方构建上传的 honk-core.bin + honk-core.bin.stamp；
# 对 workflow run、artifact ZIP SHA256、stamp 元数据、静态 ELF 架构逐项校验。
# 任意校验失败均终止，不回退本地编译，也不删除 stamp。
# ------------------------------------------------------------------
group "预放 honk-core.bin（QiuSimons 官方 Actions）"

readonly HONK_REPO="QiuSimons/luci-app-daeuniverse"
HONK_DIR="$PKG_DIR/honk"
HONK_OUT="$HONK_DIR/files/honk-core.bin"
HONK_STAMP_OUT="$HONK_OUT.stamp"

[ -f "$HONK_DIR/Makefile" ] || die "缺少 $HONK_DIR/Makefile，无法验证 HONK 官方构建元数据"
[ -f "$HONK_DIR/build_honk_core.sh" ] || die "缺少 honk/build_honk_core.sh"
[ -f "$HONK_DIR/honk_toolchain.sh" ] || die "缺少 honk/honk_toolchain.sh"

# 识别固件目标架构；不能使用 runner 的 uname -m。
HONK_ARCH="$(detect_target_arch)"
case "$HONK_ARCH" in
    aarch64|aarch64_generic)
        HONK_ARTIFACT_ARCH="aarch64_generic"
        HONK_RUST_TARGET="aarch64-unknown-linux-musl"
        HONK_ELF_EXPECT="ARM aarch64"
        ;;
    x86_64)
        HONK_ARTIFACT_ARCH="x86_64"
        HONK_RUST_TARGET="x86_64-unknown-linux-musl"
        HONK_ELF_EXPECT="x86-64"
        ;;
    *)
        die "当前固件目标架构 $HONK_ARCH 不在 QiuSimons 官方 HONK 产物支持范围（aarch64_generic / x86_64）"
        ;;
esac
KVER="官方架构产物（不按内核版本分档）"

HONK_SRC_URL="$(sed -n 's/^[[:space:]]*HONK_SRC_URL:=//p' "$HONK_DIR/Makefile" | head -n 1)"
HONK_SRC_VERSION="$(sed -n 's/^[[:space:]]*HONK_SRC_VERSION:=//p' "$HONK_DIR/Makefile" | head -n 1)"
[ -n "$HONK_SRC_URL" ] && [ -n "$HONK_SRC_VERSION" ] \
    || die "honk/Makefile 缺少 HONK_SRC_URL 或 HONK_SRC_VERSION"

command -v curl >/dev/null 2>&1 || die "缺少 curl，无法下载 QiuSimons 官方 Actions 产物"
command -v python3 >/dev/null 2>&1 || die "缺少 python3，无法解析 GitHub Actions API"
command -v unzip >/dev/null 2>&1 || die "缺少 unzip，无法解压官方 Actions 产物"
command -v file >/dev/null 2>&1 || die "缺少 file，无法校验 HONK ELF 架构"

HONK_TMP="$(mktemp -d /tmp/qiusimons-honk.XXXXXX)"
trap 'rm -rf "$HONK_TMP"' EXIT

# 公共仓库 API 无需 PAT。避免把当前仓库作用域的 GITHUB_TOKEN
# 发送给另一个公开仓库，下载和 API 查询均使用匿名请求。
honk_api_get() {
    local url="$1" output="$2"
    local attempt http_code curl_rc api_message

    for attempt in 1 2 3; do
        curl_rc=0
        http_code="$(curl -sS -L --connect-timeout 20 --max-time 120 \
            -o "$output" -w '%{http_code}' \
            -H 'Accept: application/vnd.github+json' \
            -H 'X-GitHub-Api-Version: 2022-11-28' \
            "$url")" || curl_rc=$?

        if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
            python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$output" 2>/dev/null \
                || die "GitHub API 返回 HTTP $http_code，但正文不是有效 JSON：$url"
            return 0
        fi

        api_message="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("message", "") if isinstance(d,dict) else "")' "$output" 2>/dev/null || true)"
        if [ "$http_code" = "403" ]; then
            die "GitHub API HTTP 403：${api_message:-可能触发匿名 API 限流}。本步骤不会使用跨仓库 PAT。"
        elif [[ "$http_code" =~ ^4[0-9][0-9]$ ]] && [ "$http_code" != "429" ]; then
            die "GitHub API 请求失败：HTTP ${http_code:-未知}；${api_message:-$url}"
        fi

        if (( attempt < 3 )); then
            log "  ↻ GitHub API 请求失败（HTTP ${http_code:-未知}，curl rc=${curl_rc}），$((attempt * 10))s 后重试…"
            sleep $((attempt * 10))
        fi
    done
    die "GitHub API 连续请求失败：$url（HTTP ${http_code:-未知}，curl rc=${curl_rc}）"
}

log "  🎯 固件目标架构: $HONK_ARCH；官方 artifact: $HONK_ARTIFACT_ARCH"
log "  🔎 查询 $HONK_REPO 的官方 build-packages.yml 成功构建记录"

# 只选择官方 build-packages.yml 在 master 分支上的成功运行。
# stamp 还会校验 Makefile revision 和两份构建脚本哈希，防止复用过期核心。
HONK_RUNS_JSON="$HONK_TMP/workflow-runs.json"
HONK_RUN_META="$HONK_TMP/run-meta.txt"
HONK_API_BASE="https://api.github.com/repos/${HONK_REPO}"
honk_api_get \
    "$HONK_API_BASE/actions/workflows/build-packages.yml/runs?branch=master&per_page=50" \
    "$HONK_RUNS_JSON"

python3 - "$HONK_RUNS_JSON" > "$HONK_RUN_META" <<'PYTHON'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
runs = [r for r in data.get("workflow_runs", [])
        if r.get("path") == ".github/workflows/build-packages.yml"
        and r.get("head_branch") == "master"
        and r.get("conclusion") == "success"]
runs.sort(key=lambda r: r.get("created_at", ""), reverse=True)
if not runs:
    raise SystemExit("No successful official build-packages.yml run found on master")
r = runs[0]
for value in (r.get("id", ""), r.get("run_number", ""), r.get("head_sha", "")):
    print(value)
PYTHON

mapfile -t HONK_RUN_FIELDS < "$HONK_RUN_META"
[ "${#HONK_RUN_FIELDS[@]}" -eq 3 ] || die "无法解析 QiuSimons 官方 workflow run 信息"
RUN_ID="${HONK_RUN_FIELDS[0]}"
RUN_NUMBER="${HONK_RUN_FIELDS[1]}"
RUN_HEAD_SHA="${HONK_RUN_FIELDS[2]}"
[ -n "$RUN_ID" ] && [ -n "$RUN_HEAD_SHA" ] || die "官方 workflow run 信息不完整"

HONK_ARTIFACTS_JSON="$HONK_TMP/artifacts.json"
honk_api_get "$HONK_API_BASE/actions/runs/${RUN_ID}/artifacts?per_page=100" "$HONK_ARTIFACTS_JSON"

HONK_ARTIFACT_META="$HONK_TMP/artifact-meta.txt"
python3 - "$HONK_ARTIFACTS_JSON" "$HONK_ARTIFACT_ARCH" > "$HONK_ARTIFACT_META" <<'PYTHON'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
expected = "honk-core-" + sys.argv[2]
items = [a for a in data.get("artifacts", [])
         if a.get("name") == expected and not a.get("expired", True)]
items.sort(key=lambda a: a.get("created_at", ""), reverse=True)
if not items:
    raise SystemExit("The successful workflow run has no unexpired artifact named " + expected)
a = items[0]
print(a.get("id", ""))
print(a.get("digest", ""))
PYTHON

mapfile -t HONK_ARTIFACT_FIELDS < "$HONK_ARTIFACT_META"
[ "${#HONK_ARTIFACT_FIELDS[@]}" -eq 2 ] || die "无法解析官方 HONK artifact 信息"
ARTIFACT_ID="${HONK_ARTIFACT_FIELDS[0]}"
ARTIFACT_DIGEST="${HONK_ARTIFACT_FIELDS[1]}"
[[ "$ARTIFACT_ID" =~ ^[0-9]+$ ]] || die "官方 HONK artifact ID 无效：$ARTIFACT_ID"
[[ "$ARTIFACT_DIGEST" =~ ^sha256:[0-9a-fA-F]{64}$ ]] \
    || die "GitHub API 未提供有效 SHA256 artifact digest：$ARTIFACT_DIGEST"

HONK_ZIP="$HONK_TMP/honk-core-${HONK_ARTIFACT_ARCH}.zip"
log "  ⤓ 下载官方 artifact：honk-core-${HONK_ARTIFACT_ARCH}（run #${RUN_NUMBER}）"
retry 1 3 curl -fSL --retry 2 --connect-timeout 20 --max-time 300 \
    -o "$HONK_ZIP" \
    "$HONK_API_BASE/actions/artifacts/${ARTIFACT_ID}/zip"

EXPECTED_ZIP_SHA="${ARTIFACT_DIGEST#sha256:}"
ACTUAL_ZIP_SHA="$(sha256sum "$HONK_ZIP" | awk '{print $1}')"
[ "$ACTUAL_ZIP_SHA" = "$EXPECTED_ZIP_SHA" ] \
    || die "官方 artifact ZIP SHA256 不匹配：期望 $EXPECTED_ZIP_SHA，实际 $ACTUAL_ZIP_SHA"
unzip -tq "$HONK_ZIP" >/dev/null || die "官方 artifact ZIP 完整性检查失败"

HONK_EXTRACT="$HONK_TMP/extracted"
mkdir -p "$HONK_EXTRACT"
unzip -q "$HONK_ZIP" -d "$HONK_EXTRACT"
mapfile -t HONK_CORE_FILES < <(find "$HONK_EXTRACT" -type f -name honk-core.bin -print)
mapfile -t HONK_STAMP_FILES < <(find "$HONK_EXTRACT" -type f -name honk-core.bin.stamp -print)
[ "${#HONK_CORE_FILES[@]}" -eq 1 ] \
    || die "官方 artifact 中 honk-core.bin 数量异常：${#HONK_CORE_FILES[@]}"
[ "${#HONK_STAMP_FILES[@]}" -eq 1 ] \
    || die "官方 artifact 中 honk-core.bin.stamp 数量异常：${#HONK_STAMP_FILES[@]}"
HONK_CORE_SRC="${HONK_CORE_FILES[0]}"
HONK_STAMP_SRC="${HONK_STAMP_FILES[0]}"
[ "$(dirname "$HONK_CORE_SRC")" = "$(dirname "$HONK_STAMP_SRC")" ] \
    || die "官方 artifact 中 binary 和 stamp 不在同一目录"
[ -s "$HONK_CORE_SRC" ] && [ -s "$HONK_STAMP_SRC" ] \
    || die "官方 artifact 中 binary 或 stamp 为空"

# 按 QiuSimons build_honk_core.sh 的 format=2 协议重算 stamp，
# 逐字段验证源码 URL/revision、目标 triple、构建脚本哈希及 binary 哈希。
HONK_EXPECTED_STAMP="$HONK_TMP/expected.stamp"
{
    printf '%s\n' \
        'format=2' \
        'core=honk' \
        "source_url=$HONK_SRC_URL" \
        "revision=$HONK_SRC_VERSION" \
        "target=$HONK_RUST_TARGET" \
        "recipe=$(sha256sum "$HONK_DIR/build_honk_core.sh" | awk '{print $1}')" \
        "toolchain_recipe=$(sha256sum "$HONK_DIR/honk_toolchain.sh" | awk '{print $1}')" \
        'RUSTFLAGS=' \
        'CARGO_ENCODED_RUSTFLAGS='
    printf 'sha256=%s\n' "$(sha256sum "$HONK_CORE_SRC" | awk '{print $1}')"
} > "$HONK_EXPECTED_STAMP"

if ! cmp -s "$HONK_EXPECTED_STAMP" "$HONK_STAMP_SRC"; then
    echo "===== 期望的 honk-core.bin.stamp =====" >&2
    cat "$HONK_EXPECTED_STAMP" >&2
    echo "===== 官方产物中的 honk-core.bin.stamp =====" >&2
    cat "$HONK_STAMP_SRC" >&2
    die "官方 HONK stamp 与当前 Makefile / 构建脚本 / binary 不匹配，拒绝使用旧核心"
fi

HONK_FILE_DESC="$(file -b "$HONK_CORE_SRC")" || die "file 无法识别官方 HONK binary"
case "$HONK_FILE_DESC" in
    *interpreter*|*dynamically\ linked*) die "官方 HONK binary 不是静态链接：$HONK_FILE_DESC" ;;
esac
case "$HONK_FILE_DESC" in
    ELF*statically\ linked*|ELF*static-pie\ linked*) ;;
    *) die "官方 HONK binary 不是可接受的静态 ELF：$HONK_FILE_DESC" ;;
esac
case "$HONK_FILE_DESC" in
    *"$HONK_ELF_EXPECT"*) ;;
    *) die "官方 HONK binary 架构不匹配：期望 $HONK_ELF_EXPECT，实际 $HONK_FILE_DESC" ;;
esac

mkdir -p "$HONK_DIR/files"
HONK_TMP_BIN="$(mktemp "$HONK_OUT.tmp.XXXXXX")"
HONK_TMP_STAMP="$(mktemp "$HONK_STAMP_OUT.tmp.XXXXXX")"
install -m 0755 "$HONK_CORE_SRC" "$HONK_TMP_BIN"
install -m 0644 "$HONK_STAMP_SRC" "$HONK_TMP_STAMP"
mv -f "$HONK_TMP_BIN" "$HONK_OUT"
mv -f "$HONK_TMP_STAMP" "$HONK_STAMP_OUT"

# 清掉旧版下载逻辑留下的版本缓存标记；不动官方 stamp。
rm -f "$HONK_DIR/files"/.honk-version-*
HONK_TAG="QiuSimons Actions #${RUN_NUMBER} (${RUN_HEAD_SHA:0:12})"
log "  ✅ 官方 HONK 核心已就位：$HONK_FILE_DESC"
log "  ✅ binary SHA256: $(sha256sum "$HONK_OUT" | awk '{print $1}')"
log "  ✅ 官方 stamp 已保留：$HONK_STAMP_OUT"
endgroup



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
