#!/bin/bash
# =============================================================================
# LineageOS Build Script for pearl device (MTK 6895)
# Usage:
#   ./build.sh                 - 自动模式，顺序编译 VANILLA + GAPPS 两个版本
#   ./build.sh auto            - 同 ./build.sh
#   ./build.sh V               - 仅编译 VANILLA (无GMS)
#   ./build.sh G               - 仅编译 GAPPS (带GMS)
#   ./build.sh manual          - 生成可执行的命令脚本
#   ./build.sh manual V        - 生成 VANILLA 的命令脚本
#   ./build.sh manual G        - 生成 GAPPS 的命令脚本
# 线程数 (可放在任意位置):
#   ./build.sh -j8             - 用 8 个线程编译
#   ./build.sh V -j4           - 用 4 个线程编译 VANILLA
#   不加 -j 参数时使用系统默认线程数
# 上传控制:
#   ./build.sh --no-upload     - 编译后不上传到服务器
#   上传失败不会直接退出脚本：删除服务端所有文件后重新上传整组文件，
#   默认重试 3 次；仍失败则询问是否继续重试，回答 n 才退出
# tzdata 控制 (默认: 每次编译前自动联网检查并更新到 IANA 最新版):
#   ./build.sh --tzdata-off    - 跳过 tzdata 检查，直接使用当前源码版本
#   ./build.sh --tzdata-pin    - 只用本地缓存/兜底版本，不联网
#   ./build.sh --tzdata-only   - 只更新 tzdata 后退出，不编译
#   ./build.sh --tzdata-strict - 无法联网确认最新版本时直接失败
# =============================================================================

set -eo pipefail

# --- 配置区 -----------------------------------------------------------
export USE_CCACHE=1
export CCACHE_DIR=/run/media/admin/565d494e-b6bb-406f-9549-995c855bda33/CCACHE/
export CCACHE_EXEC=/usr/bin/ccache
export CCACHE_MAXSIZE=80G

LINEAGE_VER="23.2"
LUNCH_TARGET="lineage_pearl-bp4a-user"
BUILD_DATE=$(date -u +%Y%m%d)  # 使用 UTC 日期，与 LineageOS 源码 version.mk 保持一致
KEY_DIR="/run/media/admin/565d494e-b6bb-406f-9549-995c855bda33/LineageOS_Pearl/.android-certs/"
MY_TMP="/run/media/admin/565d494e-b6bb-406f-9549-995c855bda33/TMP/"
OUTPUT_BASE="/run/media/admin/565d494e-b6bb-406f-9549-995c855bda33/LineageOS_Pearl/Android-ROMs"

# --- tzdata 配置 --------------------------------------------------------
# latest: 每次编译前联网检查 IANA 最新版本，必要时自动重新生成（首次约 10~30 分钟）
# pin   : 不联网，只使用本地补丁缓存或 TZDATA_FALLBACK
# off   : 完全不检查
TZDATA_MODE="latest"
TZDATA_FALLBACK="2026f"   # 离线且无缓存时的兜底版本
TZDATA_STORE="/run/media/admin/565d494e-b6bb-406f-9549-995c855bda33/LineageOS_TZDATA"
TZDATA_URL="https://data.iana.org/time-zones"
TZDATA_TIMEOUT=20         # 联网检查超时（秒）；超时/失败会自动降级
TZDATA_REPOS=(system/timezone external/icu)
TZDATA_ENSURED=0
TZDATA_ONLY=false
TZDATA_STRICT=false

# --- 上传配置 -----------------------------------------------------------
UPLOAD_ENABLED=true
UPLOAD_HOST="cloud"
UPLOAD_DIR="/home/server/LineageOS/Pearl/full/"

GAPPS_OTA_NAME="GAPPS-lineage-${LINEAGE_VER}-${BUILD_DATE}-UNOFFICIAL-pearl"
VANILLA_OTA_NAME="VANILLA-lineage-${LINEAGE_VER}-${BUILD_DATE}-UNOFFICIAL-pearl"

GAPPS_OUTPUT_DIR="${OUTPUT_BASE}/${GAPPS_OTA_NAME}"
VANILLA_OUTPUT_DIR="${OUTPUT_BASE}/${VANILLA_OTA_NAME}"

# --- 辅助函数 ---------------------------------------------------------
green()  { echo -e "\033[1;32m$*\033[0m"; }
cyan()   { echo -e "\033[1;36m$*\033[0m"; }
yellow() { echo -e "\033[1;33m$*\033[0m"; }
red()    { echo -e "\033[1;31m$*\033[0m"; }

header() {
    echo -e "\n\033[1;33m================================================================\033[0m"
    echo -e "\033[1;33m  $*\033[0m"
    echo -e "\033[1;33m================================================================\033[0m"
}

# --- 参数解析 ---------------------------------------------------------
JOBS=""
POSITIONAL=()

while [ $# -gt 0 ]; do
    case "$1" in
        -j)
            if [ -n "$2" ] && [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -gt 0 ]; then
                JOBS="$2"
                shift 2
            else
                red "错误: -j 参数后面必须跟正整数 (例如: -j 8)"
                exit 1
            fi
            ;;
        -j*)
            JOBS="${1#-j}"
            if ! [[ "$JOBS" =~ ^[0-9]+$ ]] || [ "$JOBS" -le 0 ]; then
                red "错误: -j 参数必须是正整数 (例如: -j8，当前为: $1)"
                exit 1
            fi
            shift
            ;;
        --no-upload|--no_upload)
            UPLOAD_ENABLED=false
            shift
            ;;
        --tzdata-off|--no-tzdata)
            TZDATA_MODE="off"
            shift
            ;;
        --tzdata-pin)
            TZDATA_MODE="pin"
            shift
            ;;
        --tzdata-only)
            TZDATA_ONLY=true
            shift
            ;;
        --tzdata-strict)
            TZDATA_STRICT=true
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [-jN] [--no-upload] [--tzdata-off|--tzdata-pin|--tzdata-only|--tzdata-strict] [auto|V|G|manual [V|G]]"
            exit 0
            ;;
        -*)
            red "错误: 未知选项 '$1'"
            echo "Usage: $0 [-jN] [--no-upload] [--tzdata-off|--tzdata-pin|--tzdata-only|--tzdata-strict] [auto|V|G|manual [V|G]]"
            exit 1
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

MAKE_FLAGS=()
if [ -n "$JOBS" ]; then
    MAKE_FLAGS=("-j${JOBS}")
fi

MODE="${POSITIONAL[0]:-auto}"
case "$MODE" in
    auto|A|a|V|v|G|g)
        if [ ${#POSITIONAL[@]} -gt 1 ]; then
            red "错误: 多余的未知参数 '${POSITIONAL[1]}' (当前模式 '$MODE' 不需要额外参数)"
            echo "Usage: $0 [-jN] [--no-upload] [auto|V|G]"
            exit 1
        fi
        ;;
    manual)
        if [ ${#POSITIONAL[@]} -gt 2 ]; then
            red "错误: 多余的未知参数 '${POSITIONAL[2]}'"
            echo "Usage: $0 [-jN] manual [V|G]"
            exit 1
        fi
        ;;
    *)
        red "错误: 未知的构建模式 '$MODE'"
        echo "Usage: $0 [-jN] [--no-upload] [auto|V|G|manual [V|G]]"
        exit 1
        ;;
esac

# --- 上传函数 -----------------------------------------------------------
clean_remote_old_builds() {
    local prefix="$1"

    if [ "$UPLOAD_ENABLED" != "true" ]; then
        yellow "[*] 上传已禁用 (--no-upload)，跳过清理: ${UPLOAD_DIR}${prefix}*"
        return 0
    fi

    cyan "清理服务器旧版本: ${UPLOAD_DIR}${prefix}*.zip* ..."
    ssh "$UPLOAD_HOST" "rm -f ${UPLOAD_DIR}${prefix}*.zip ${UPLOAD_DIR}${prefix}*.zip.prop ${UPLOAD_DIR}${prefix}*.zip.metadata ${UPLOAD_DIR}${prefix}*.zip.sha256sum" 2>/dev/null || true
}

upload_ota() {
    local zip_file="$1"
    local zip_name=$(basename "$zip_file")

    if [ "$UPLOAD_ENABLED" != "true" ]; then
        yellow "[*] 上传已禁用 (--no-upload)，跳过: ${zip_name}"
        return 0
    fi

    cyan "上传 ${zip_name} 到 ${UPLOAD_HOST}:${UPLOAD_DIR}..."
    if scp "$zip_file" "${UPLOAD_HOST}:${UPLOAD_DIR}"; then
        green "[✓] 上传成功: ${zip_name}"
    else
        red "[!] 上传失败: ${zip_name}"
        return 1
    fi
}

# 上传整组文件：任一文件失败，就回到开头重新执行
#「删除服务端所有旧文件 + 重新上传全部文件」，重试 3 次仍失败则询问是否继续
upload_ota_group() {
    local prefix="$1"
    shift
    local retry=0 file ok answer

    while true; do
        clean_remote_old_builds "$prefix"

        ok=1
        for file in "$@"; do
            if ! upload_ota "$file"; then
                ok=0
                break
            fi
        done
        if [ "$ok" = "1" ]; then
            return 0
        fi

        retry=$((retry + 1))
        if [ "$retry" -le 3 ]; then
            yellow "[!] 上传失败，删除服务端所有文件后重新上传 (重试 ${retry}/3)..."
            continue
        fi

        red "[!] 上传失败：已重试 3 次仍失败"
        while true; do
            read -r -p "是否继续重试? [y/n] (直接回车默认 y): " answer || answer="n"
            case "$answer" in
                y|Y|"") retry=0; break ;;
                n|N) red "[!] 已放弃重试，退出脚本"; exit 1 ;;
                *) red "[!] 请输入 y 或 n" ;;
            esac
        done
    done
}

# ==========================================================================
# tzdata 自动更新
# ==========================================================================
# 版本号格式: <数据格式版本>|<IANA 版本>|<Android 修订号>，例如 009.001|2026f|001
# 补丁缓存目录: ${TZDATA_STORE}/<IANA 版本>/{INFO,SHA256SUMS,*.patch}

tzdata_repo_paths() {
    # 每个仓库中与 tzdata 相关、允许纳入补丁的路径
    case "$1" in
        system/timezone) printf '%s\n' input_data output_data testing input_tools ;;
        external/icu)    printf '%s\n' icu4c/source icu4j/main ;;
    esac
}

tzdata_cur_ver() {
    local f="system/timezone/output_data/version/tz_version"
    [ -f "$f" ] || return 0
    awk -F'|' 'NF >= 2 { print $2; exit }' "$f"
}

tzdata_icu_ver() {
    local f="external/icu/icu4c/source/data/misc/zoneinfo64.txt"
    [ -f "$f" ] || return 0
    awk -F'"' '/TZVersion[[:space:]]*\{/ { print $2; exit }' "$f"
}

tzdata_output_ver() {   # output_data/iana/tzdata 文件头记录的版本（如 tzdata2026f）
    local f="system/timezone/output_data/iana/tzdata"
    [ -f "$f" ] || return 0
    head -c 12 "$f" | tr -d '\0' | sed -n 's/^tzdata\([0-9]\{4\}[a-z]\)$/\1/p'
}

tzdata_ver_gt() {   # $1 比 $2 新则返回 0
    [ "$1" != "$2" ] || return 1
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -n1)" = "$1" ]
}

tzdata_max() {      # 输出参数中最大的版本号（忽略空值和非法值），可能为空
    local v max=""
    for v in "$@"; do
        [[ "$v" =~ ^[0-9]{4}[a-z]$ ]] || continue
        if [ -z "$max" ] || tzdata_ver_gt "$v" "$max"; then
            max="$v"
        fi
    done
    printf '%s' "$max"
}

tzdata_online_ver() {
    command -v curl >/dev/null 2>&1 || return 1
    curl -fsSL --max-time "$TZDATA_TIMEOUT" "$TZDATA_URL/tzdb/version" 2>/dev/null | tr -d '[:space:]'
}

tzdata_cached_ver() {   # 缓存目录中最新且补丁完整的版本，可能为空
    local d v max=""
    [ -d "$TZDATA_STORE" ] || { printf '%s' ""; return 0; }
    for d in "$TZDATA_STORE"/*/; do
        [ -d "$d" ] || continue
        [ -f "$d/system-timezone.patch" ] && [ -f "$d/external-icu.patch" ] || continue
        v="$(basename "$d")"
        [[ "$v" =~ ^[0-9]{4}[a-z]$ ]] || continue
        if [ -z "$max" ] || tzdata_ver_gt "$v" "$max"; then
            max="$v"
        fi
    done
    printf '%s' "$max"
}

tzdata_apply_pin() {
    local ver="$1" dir="$TZDATA_STORE/$1" repo patch curv f
    local -a paths
    for repo in "${TZDATA_REPOS[@]}"; do
        case "$repo" in
            system/timezone) curv="$(tzdata_cur_ver)" ;;
            external/icu)    curv="$(tzdata_icu_ver)" ;;
            *)               curv="" ;;
        esac
        if [ "$curv" = "$ver" ]; then
            green "[tzdata] ${repo} 已是 ${ver}，跳过"
            continue
        fi

        patch="$dir/${repo//\//-}.patch"
        if [ ! -f "$patch" ]; then
            red "[tzdata] 缺少补丁: ${patch}"
            return 1
        fi

        mapfile -t paths < <(tzdata_repo_paths "$repo")
        if [ ${#paths[@]} -eq 0 ]; then
            red "[tzdata] 未知仓库路径: ${repo}"
            return 1
        fi

        # 补丁是「基线 HEAD → 目标版本」的累积 diff，先恢复到基线再套用，
        # 这样从任意中间版本（如 2026f → 2026g）都能离线升级。
        cyan "[tzdata] 重置 ${repo} 的 tzdata 路径到补丁基线"
        git -C "$repo" checkout -- "${paths[@]}" 2>/dev/null || true
        git -C "$repo" clean -fdq -- "${paths[@]}" 2>/dev/null || true

        cyan "[tzdata] git apply -> ${repo}"
        if ! git -C "$repo" apply --whitespace=nowarn "$patch"; then
            red "[tzdata] 补丁套用失败: ${repo}"
            red "  常见原因: 源码版本与补丁基线不一致（已 repo sync 到新 tag / 手工改过）"
            return 1
        fi

        # 源文件 mtime 必须比 out/ 里的旧产物新，否则 Soong 会跳过重编
        while IFS= read -r f; do
            [ -n "$f" ] && [ -e "$repo/$f" ] && touch "$repo/$f"
        done < <(git -C "$repo" diff --name-only)
    done
    return 0
}

tzdata_export_patches() {
    local ver="$1" dir="$TZDATA_STORE/$1" repo name size
    local -a paths
    mkdir -p "$dir" || return 1
    for repo in "${TZDATA_REPOS[@]}"; do
        name="${repo//\//-}.patch"
        mapfile -t paths < <(tzdata_repo_paths "$repo")
        if [ ${#paths[@]} -eq 0 ]; then
            red "[tzdata] 未知仓库路径: ${repo}"
            return 1
        fi
        git -C "$repo" add -A -- "${paths[@]}" || return 1
        if ! git -C "$repo" diff --cached --binary > "$dir/$name"; then
            git -C "$repo" reset -q || true
            return 1
        fi
        git -C "$repo" reset -q || return 1
    done

    {
        echo "pin=${ver}"
        echo "generated=$(date -u +%FT%TZ)"
        for repo in "${TZDATA_REPOS[@]}"; do
            echo "${repo}=$(git -C "$repo" rev-parse HEAD)"
        done
    } > "$dir/INFO"

    ( cd "$dir" && sha256sum ./*.patch > SHA256SUMS ) || return 1

    size="$(du -sh "$dir" | awk '{print $1}')"
    green "[tzdata] 补丁缓存已写入 ${dir} (${size})"
    return 0
}

tzdata_sync_countryzones() {
    local ver="$1" cz="system/timezone/input_data/android/countryzones.txt"
    local tarball="system/timezone/input_data/iana/tzdata${ver}.tar.gz"
    local cur tmp missing

    [ -f "$cz" ] || { yellow "[tzdata] 找不到 countryzones.txt，跳过版本同步"; return 0; }
    cur="$(awk -F'"' '/^ianaVersion:/ { print $2; exit }' "$cz")"
    if [ "$cur" = "$ver" ]; then
        green "[tzdata] countryzones.txt 已是 ${ver}"
        return 0
    fi

    # 预检: 新版本是否引入了 countryzones.txt 未映射的时区 ID
    if [ ! -f "$tarball" ]; then
        red "[tzdata] 缺少 ${tarball}，无法预检 countryzones"
        return 1
    fi
    tmp="$(mktemp -d)"
    if ! tar -xzf "$tarball" -C "$tmp" zone.tab 2>/dev/null; then
        red "[tzdata] 无法从 ${tarball} 解出 zone.tab"
        rm -rf "$tmp"
        return 1
    fi
    grep -v '^#' "$tmp/zone.tab" | awk -F'\t' 'NF >= 3 { print $3 }' | sort -u > "$tmp/zones" || true
    grep -oE '(id|alternativeIds)[[:space:]]*:[[:space:]]*"[^"]*"' "$cz" \
        | sed -E 's/.*"([^"]*)"/\1/' | sort -u > "$tmp/mapped" || true
    if [ ! -s "$tmp/mapped" ]; then
        red "[tzdata] 无法从 countryzones.txt 解析出任何时区映射"
        rm -rf "$tmp"
        return 1
    fi
    missing="$(comm -23 "$tmp/zones" "$tmp/mapped")"
    rm -rf "$tmp"

    if [ -n "$missing" ]; then
        red "[tzdata] ${ver} 引入了 countryzones.txt 未映射的时区 ID，需要人工处理:"
        echo "$missing" | sed 's/^/    /'
        red "  参考 AOSP 的 tzdata 更新提交补充 countryzones.txt 后重试"
        return 1
    fi

    cyan "[tzdata] 同步 countryzones.txt ianaVersion: ${cur:-?} -> ${ver}"
    sed -i "s/^ianaVersion:\"[^\"]*\"/ianaVersion:\"${ver}\"/" "$cz"
    if [ "$(awk -F'"' '/^ianaVersion:/ { print $2; exit }' "$cz")" != "$ver" ]; then
        red "[tzdata] countryzones.txt 版本同步失败"
        return 1
    fi
    green "[tzdata] countryzones.txt 已同步到 ${ver}"
}

tzdata_ensure_env() {
    # latest 模式在 lunch 之后调用时环境已就绪；--tzdata-only 时按需初始化
    if [ -n "${ANDROID_BUILD_TOP:-}" ] && [ -n "${TARGET_PRODUCT:-}" ]; then
        return 0
    fi
    cyan "[tzdata] 初始化构建环境 (envsetup + lunch)"
    mkdir -p "$MY_TMP" || return 1
    export TMPDIR="$MY_TMP"
    source build/envsetup.sh || return 1
    lunch "$LUNCH_TARGET" || return 1
}

tzdata_run_tail() {
    # 只重跑 tzdata 流水线的后半段（tzlookup / telephonylookup / 版本号 / 测试数据），
    # 跳过耗时的 host ICU 重编。$2 为已有的临时目录（可省略，省略时重新解包）。
    local ver="$1" tmpdir="${2:-}" helper tarball created=0

    mkdir -p "$MY_TMP" || return 1
    if ! command -v python3 >/dev/null 2>&1; then
        red "[tzdata] 缺少 python3"
        return 1
    fi
    tzdata_ensure_env || return 1

    if [ -z "$tmpdir" ] || [ ! -f "$tmpdir/iana_data/zone.tab" ]; then
        tarball="$(ls -1 system/timezone/input_data/iana/tzdata*.tar.gz 2>/dev/null | head -n1)"
        if [ -z "$tarball" ]; then
            red "[tzdata] 找不到 tzdata*.tar.gz，无法补跑尾段"
            red "  联网后执行: ./build.sh --tzdata-only"
            return 1
        fi
        tmpdir="$(mktemp -d "$MY_TMP/tzdata-tail-XXXXXX")" || return 1
        created=1
        cyan "[tzdata] 解包 $(basename "$tarball") 用于补跑尾段"
        mkdir -p "$tmpdir/iana_data" || { rm -rf "$tmpdir"; return 1; }
        if ! tar -xzf "$tarball" -C "$tmpdir/iana_data"; then
            red "[tzdata] 解包失败"
            rm -rf "$tmpdir"
            return 1
        fi
    fi

    helper="$MY_TMP/tzdata-tail.py"
    cat > "$helper" <<'PYEOF'
import importlib.util
import os
import re
import subprocess
import sys

ver, tmp = sys.argv[1], sys.argv[2]
top = os.environ.get('ANDROID_BUILD_TOP') or os.getcwd()

# update-tzdata.py 正常情况下以 system/timezone 为工作目录运行，
# 它依赖同目录的 tzdatautil.py，这里手动补进 sys.path。
tz_source_dir = os.path.join(top, 'system/timezone')
sys.path.insert(0, tz_source_dir)
sys.path.insert(0, os.path.join(top, 'external/icu/tools'))

spec = importlib.util.spec_from_file_location(
    'update_tzdata', os.path.join(tz_source_dir, 'update-tzdata.py'))
utz = importlib.util.module_from_spec(spec)
spec.loader.exec_module(utz)
try:
    os.rmdir(utz.tmp_dir)          # 模块导入时 mkdtemp 出来的空目录，本项目用不到
except OSError:
    pass
utz.tmp_dir = tmp

cz = os.path.join(top, 'system/timezone/input_data/android/countryzones.txt')
zone_tab = os.path.join(tmp, 'iana_data', 'zone.tab')
xml_out = os.path.join(utz.timezone_output_data_dir, 'android', 'tzlookup.xml')
tzids_out = os.path.join(utz.timezone_output_data_dir, 'android', 'tzids.prototxt')

if not os.path.isfile(zone_tab):
    print('[tzdata] 缺少 %s' % zone_tab, file=sys.stderr)
    sys.exit(1)

print('[tzdata] 编译 tzlookup_generator ...')
utz.tzdatautil.InvokeSoong(utz.android_build_top, ['tzlookup_generator'])
gen = os.path.join(utz.android_host_out, 'bin', 'tzlookup_generator')

offset_re = re.compile(
    r'Raw offset for (\S+) is (-?\d{1,2}):(\d{2}) and not (-?\d{1,2}):(\d{2})')
block_re = re.compile(r'timeZoneMappings:<(.*?)>', re.S)


def fmt_offset(hours, minutes):
    return '%d:%s' % (int(hours), minutes)


def apply_fixes(path, fixes):
    text = open(path, encoding='utf-8').read()
    applied = []

    def repl(match):
        body = match.group(1)
        mid = re.search(r'\bid:"([^"]+)"', body)
        if not mid or mid.group(1) not in fixes:
            return match.group(0)
        tzid = mid.group(1)
        new_body, count = re.subn(
            r'utcOffset:"[^"]*"', 'utcOffset:"%s"' % fixes[tzid], body, count=1)
        if count:
            applied.append((tzid, fixes[tzid]))
        return 'timeZoneMappings:<' + new_body + '>'

    new_text = block_re.sub(repl, text)
    if applied:
        with open(path, 'w', encoding='utf-8') as f:
            f.write(new_text)
    for tzid, offset in applied:
        print('  utcOffset %-24s -> %s' % (tzid, offset))
    return len(applied)


ok = False
for attempt in range(1, 5):
    proc = subprocess.run([gen, cz, zone_tab, xml_out, tzids_out],
                          capture_output=True, text=True)
    output = (proc.stdout or '') + (proc.stderr or '')
    if proc.returncode == 0:
        ok = True
        break
    fixes = {}
    for m in offset_re.finditer(output):
        fixes[m.group(1)] = fmt_offset(m.group(2), m.group(3))
    if not fixes:
        sys.stderr.write(output)
        print('[tzdata] tzlookup_generator 失败，且不是 utcOffset 不一致', file=sys.stderr)
        break
    print('[tzdata] 第 %d 轮: 修正 %d 处 utcOffset 不一致' % (attempt, len(fixes)))
    if not apply_fixes(cz, fixes):
        print('[tzdata] 解析到不一致但未能改写 countryzones.txt', file=sys.stderr)
        break

if not ok:
    sys.exit(1)

print('[tzdata] 生成 telephonylookup.xml ...')
utz.BuildTelephonylookup()

print('[tzdata] 写入 tz_version ...')
utz.CreateTzVersion(ver, 1,
                    os.path.join(utz.timezone_output_data_dir, 'version', 'tz_version'))

print('[tzdata] 更新 testing/data ...')
try:
    utz.UpdateTestFiles()
except Exception as exc:
    print('[tzdata] 警告: 更新测试数据失败 (%s)，不影响 ROM' % exc, file=sys.stderr)

print('[tzdata] 尾段补跑完成')
PYEOF

    if ! python3 -u "$helper" "$ver" "$tmpdir"; then
        red "[tzdata] 尾段补跑失败"
        red "  临时目录: ${tmpdir}"
        red "  回滚: git -C system/timezone checkout -- . ; git -C external/icu checkout -- ."
        return 1
    fi
    [ "$created" = "1" ] && rm -rf "$tmpdir"
    return 0
}

tzdata_regenerate() {
    local ver="$1" iana="system/timezone/input_data/iana" gpglog log tmpdir
    yellow "[tzdata] 目标版本 ${ver} 无可用缓存补丁，开始生成..."

    if ! command -v python3 >/dev/null 2>&1; then
        red "[tzdata] 缺少 python3，无法运行 update-tzdata.py"
        return 1
    fi

    tzdata_ensure_env || return 1

    mkdir -p "$iana" || return 1
    # update-tzdata.py 要求该目录内只有一个 tzdata*.tar.gz；
    # 只清理非目标版本，目标版本已存在则复用（离线也能重新生成）
    find "$iana" -maxdepth 1 -type f -name 'tzdata*.tar.gz*' \
        ! -name "tzdata${ver}.tar.gz" ! -name "tzdata${ver}.tar.gz.asc" -delete || return 1

    if [ -s "$iana/tzdata${ver}.tar.gz" ]; then
        green "[tzdata] 复用已下载的 tzdata${ver}.tar.gz"
    else
        if ! command -v curl >/dev/null 2>&1; then
            red "[tzdata] 本地缺少 tzdata${ver}.tar.gz 且找不到 curl"
            return 1
        fi
        cyan "[tzdata] 下载 tzdata${ver}.tar.gz"
        curl -fL --retry 3 --connect-timeout 15 -o "$iana/tzdata${ver}.tar.gz" \
            "$TZDATA_URL/releases/tzdata${ver}.tar.gz" || { red "[tzdata] 下载失败"; return 1; }
    fi

    if [ ! -s "$iana/tzdata${ver}.tar.gz.asc" ]; then
        curl -fL --retry 3 --connect-timeout 15 -o "$iana/tzdata${ver}.tar.gz.asc" \
            "$TZDATA_URL/releases/tzdata${ver}.tar.gz.asc" 2>/dev/null \
            || yellow "[tzdata] 无法下载签名文件，将跳过签名校验"
    fi

    if [ -s "$iana/tzdata${ver}.tar.gz.asc" ] && ! gpg --list-keys ED97E90E62AA7E34 >/dev/null 2>&1; then
        yellow "[tzdata] 未找到 IANA 维护者公钥，尝试导入..."
        gpg --keyserver hkps://keyserver.ubuntu.com --receive-keys ED97E90E62AA7E34 >/dev/null 2>&1 || true
    fi

    if [ -s "$iana/tzdata${ver}.tar.gz.asc" ] \
       && gpg --list-keys ED97E90E62AA7E34 >/dev/null 2>&1; then
        gpglog="$(mktemp)"
        if ! gpg --verify "$iana/tzdata${ver}.tar.gz.asc" "$iana/tzdata${ver}.tar.gz" >"$gpglog" 2>&1; then
            red "[tzdata] GPG 签名校验失败:"
            tail -n 5 "$gpglog"
            rm -f "$gpglog"
            return 1
        fi
        rm -f "$gpglog"
        green "[tzdata] 签名校验通过"
    else
        yellow "[tzdata] 跳过签名校验（无签名文件或无法导入公钥）"
    fi

    # countryzones.txt 的 ianaVersion 必须与 ICU 版本一致，否则 tzlookup 生成会失败
    tzdata_sync_countryzones "$ver" || return 1

    yellow "[tzdata] 运行 update-tzdata.py（会编译 host ICU，约 10~30 分钟）..."
    log="$MY_TMP/tzdata-update.log"
    mkdir -p "$MY_TMP" 2>/dev/null || true
    if ! ( cd system/timezone && python3 -u update-tzdata.py 2>&1 | tee "$log" ); then
        if grep -q 'Offset mismatch:' "$log" 2>/dev/null; then
            yellow "[tzdata] 新版 tzdata 改变了若干时区的 utcOffset，自动修正后补跑剩余步骤"
            tmpdir="$(sed -n 's/^Intermediate \/ working dir: //p' "$log" | tail -n1)"
            if [ -n "$tmpdir" ] && [ -f "$tmpdir/iana_data/zone.tab" ]; then
                tzdata_run_tail "$ver" "$tmpdir" || { red "[tzdata] utcOffset 自动修正失败"; return 1; }
            else
                tzdata_run_tail "$ver" || { red "[tzdata] utcOffset 自动修正失败"; return 1; }
            fi
        else
            red "[tzdata] update-tzdata.py 执行失败"
            red "  完整日志: ${log}"
            red "  回滚: git -C system/timezone checkout -- . ; git -C external/icu checkout -- ."
            return 1
        fi
    fi

    if [ "$(tzdata_cur_ver)" != "$ver" ] || [ "$(tzdata_icu_ver)" != "$ver" ]; then
        red "[tzdata] 生成后版本不符: system/timezone=$(tzdata_cur_ver) external/icu=$(tzdata_icu_ver) 期望=${ver}"
        return 1
    fi
    green "[tzdata] 数据已生成: ${ver}"

    tzdata_export_patches "$ver" || { red "[tzdata] 写入补丁缓存失败"; return 1; }
}

ensure_tzdata() {
    local cur icu remote cached target

    if [ "$TZDATA_MODE" = "off" ]; then
        yellow "[tzdata] 已跳过 (--tzdata-off)"
        return 0
    fi

    cur="$(tzdata_cur_ver)"
    icu="$(tzdata_icu_ver)"
    cached="$(tzdata_cached_ver)"

    if [ "$TZDATA_MODE" = "pin" ]; then
        remote=""
        target="$(tzdata_max "$TZDATA_FALLBACK" "$cached")"
    else
        remote="$(tzdata_online_ver || true)"
        [[ "$remote" =~ ^[0-9]{4}[a-z]$ ]] || remote=""
        target="$(tzdata_max "$cur" "$icu" "$cached" "$remote" "$TZDATA_FALLBACK")"
        if [ -z "$remote" ]; then
            if [ "$TZDATA_STRICT" = "true" ]; then
                red "[tzdata] 无法联网确认 IANA 最新版本 (--tzdata-strict)"
                return 1
            fi
            yellow "[tzdata] 无法联网，使用已知最新版本: ${target:-未知}"
        elif [ -n "$target" ] && [ "$target" != "$remote" ]; then
            yellow "[tzdata] 注意: 本地已知版本 ${target} 比 IANA 远端 ${remote} 还新"
        fi
    fi

    if [ -z "$target" ]; then
        red "[tzdata] 无法确定目标版本（无网络且无缓存）"
        return 1
    fi

    if [ "$cur" = "$target" ] && [ "$icu" = "$target" ]; then
        if [ ! -f "$TZDATA_STORE/$target/system-timezone.patch" ] \
           || [ ! -f "$TZDATA_STORE/$target/external-icu.patch" ]; then
            yellow "[tzdata] 已是最新 ${target}，但补丁缓存缺失，正在补写..."
            tzdata_export_patches "$target" || return 1
        else
            green "[tzdata] 已是最新版本 ${target}"
        fi
        return 0
    fi

    yellow "[tzdata] 当前 system/timezone=${cur:-?} external/icu=${icu:-?}，目标=${target}"

    if [ -f "$TZDATA_STORE/$target/system-timezone.patch" ] \
       && [ -f "$TZDATA_STORE/$target/external-icu.patch" ]; then
        cyan "[tzdata] 使用缓存补丁: ${TZDATA_STORE}/${target}"
        if ! tzdata_apply_pin "$target"; then
            if [ -n "$remote" ] \
               || [ -s "system/timezone/input_data/iana/tzdata${target}.tar.gz" ]; then
                yellow "[tzdata] 缓存补丁与当前源码不匹配，改为重新生成"
                tzdata_regenerate "$target" || return 1
            else
                red "[tzdata] 缓存补丁套用失败（离线模式）"
                red "  回滚: git -C system/timezone checkout -- . ; git -C external/icu checkout -- ."
                red "  联网后执行: ./build.sh --tzdata-only"
                return 1
            fi
        fi
    elif [ "$icu" = "$target" ] && [ "$(tzdata_output_ver)" = "$target" ]; then
        # 上一次运行已完成最耗时的 ICU 与 zic 阶段，只剩衍生文件没生成（例如中途失败）。
        # 这里只补跑后半段，约 1~2 分钟，而不是重编 ICU 的 10~30 分钟。
        yellow "[tzdata] external/icu 与 output_data/iana/tzdata 已是 ${target}，只补跑衍生数据"
        tzdata_sync_countryzones "$target" || return 1
        tzdata_run_tail "$target" || return 1
    elif [ -n "$remote" ] \
         || [ -s "system/timezone/input_data/iana/tzdata${target}.tar.gz" ]; then
        tzdata_regenerate "$target" || return 1
    else
        red "[tzdata] 缺少 ${target} 的补丁缓存和本地数据包"
        if [ "$TZDATA_MODE" = "pin" ]; then
            red "  当前为 --tzdata-pin（不联网）；联网后执行: ./build.sh --tzdata-only"
        else
            red "  且当前无法联网下载；联网后执行: ./build.sh --tzdata-only"
        fi
        return 1
    fi

    if [ "$(tzdata_cur_ver)" != "$target" ] || [ "$(tzdata_icu_ver)" != "$target" ]; then
        red "[tzdata] 校验失败: system/timezone=$(tzdata_cur_ver) external/icu=$(tzdata_icu_ver) 期望=${target}"
        return 1
    fi

    if [ ! -f "$TZDATA_STORE/$target/system-timezone.patch" ] \
       || [ ! -f "$TZDATA_STORE/$target/external-icu.patch" ]; then
        cyan "[tzdata] 写入补丁缓存..."
        tzdata_export_patches "$target" || return 1
    fi
    green "[tzdata] 已更新到 ${target}"
}

# --tzdata-only: 只处理 tzdata，不编译
if [ "$TZDATA_ONLY" = "true" ]; then
    header "tzdata 更新"
    ensure_tzdata
    exit 0
fi

# ==========================================================================
# 手动模式: 打印编译命令到终端
# ==========================================================================
if [ "$MODE" = "manual" ]; then
    MANUAL_TARGET="${POSITIONAL[1]:-all}"
    case "$MANUAL_TARGET" in
        all|V|v|G|g)
            ;;
        *)
            red "错误: 未知的 manual 目标 '${MANUAL_TARGET}' (仅支持: all, V, G)"
            echo "Usage: $0 [-jN] manual [V|G]"
            exit 1
            ;;
    esac

    yellow "================================================================================"
    yellow " 手动模式 — 已解析参数的编译命令 (可直接逐条复制执行)"
    yellow " 配置摘要: CCACHE=${CCACHE_DIR}  KEY=${KEY_DIR}  TMP=${MY_TMP}  JOBS=${JOBS:-默认}"
    yellow "================================================================================"
    echo ""

    MKA_FLAGS=""
    if [ -n "$JOBS" ]; then
        MKA_FLAGS=" -j${JOBS}"
    fi

    TZDATA_MANUAL_FLAG=""
    case "$TZDATA_MODE" in
        off) TZDATA_MANUAL_FLAG=" --tzdata-off" ;;
        pin) TZDATA_MANUAL_FLAG=" --tzdata-pin" ;;
    esac

    cyan "# === 环境设置 ==="
    echo "export USE_CCACHE=1"
    echo "export CCACHE_DIR=${CCACHE_DIR}"
    echo "export CCACHE_EXEC=${CCACHE_EXEC}"
    echo "export CCACHE_MAXSIZE=${CCACHE_MAXSIZE}"
    echo "mkdir -p ${MY_TMP}"
    echo "export TMPDIR=${MY_TMP}"
    echo "mkdir -p ${OUTPUT_BASE}"
    echo "source build/envsetup.sh"
    cyan "# --- 确保 tzdata 为 IANA 最新版本（已是最新则立即跳过；--tzdata-only 会自行处理环境）---"
    echo "./build.sh --tzdata-only${TZDATA_MANUAL_FLAG} || exit 1"
    echo ""

    if [ "$MANUAL_TARGET" = "all" ] || [ "$MANUAL_TARGET" = "V" ] || [ "$MANUAL_TARGET" = "v" ]; then
        cyan "# ========== 编译 VANILLA (无GMS) =========="
        echo "export WITH_GMS=false"
        echo "export RELEASE_TYPE=VANILLA"
        echo "lunch ${LUNCH_TARGET}"
        echo "mka target-files-package dist WITH_GMS=false${MKA_FLAGS}"
        echo "RAW_TARGET_ZIP=\$(ls -t out/dist/lineage_pearl-target_files-*.zip 2>/dev/null | head -n1)"
        echo "sign_target_files_apks -v -d ${KEY_DIR}/ \"\${RAW_TARGET_ZIP}\" signed-target-files-VANILLA.zip"
        echo "mkdir -p ${VANILLA_OUTPUT_DIR}"
        echo "ota_from_target_files -v -k ${KEY_DIR}/releasekey signed-target-files-VANILLA.zip ${VANILLA_OUTPUT_DIR}/${VANILLA_OTA_NAME}.zip"
        echo "unzip -j -q signed-target-files-VANILLA.zip IMAGES/boot.img IMAGES/vendor_boot.img -d ${VANILLA_OUTPUT_DIR}"
        echo "cd ${VANILLA_OUTPUT_DIR} && sha256sum ${VANILLA_OTA_NAME}.zip boot.img vendor_boot.img > SHA256.txt && cd - > /dev/null"
        echo "rm -f signed-target-files-VANILLA.zip"
        if [ "$MANUAL_TARGET" = "all" ]; then
            echo "mka installclean${MKA_FLAGS}"
        fi
        echo ""
    fi

    if [ "$MANUAL_TARGET" = "all" ] || [ "$MANUAL_TARGET" = "G" ] || [ "$MANUAL_TARGET" = "g" ]; then
        cyan "# ========== 编译 GAPPS (带GMS) =========="
        echo "export WITH_GMS=true"
        echo "export RELEASE_TYPE=GAPPS"
        echo "lunch ${LUNCH_TARGET}"
        echo "mka target-files-package dist WITH_GMS=true${MKA_FLAGS}"
        echo "RAW_TARGET_ZIP=\$(ls -t out/dist/lineage_pearl-target_files-*.zip 2>/dev/null | head -n1)"
        echo "sign_target_files_apks -v -d ${KEY_DIR}/ \"\${RAW_TARGET_ZIP}\" signed-target-files-GAPPS.zip"
        echo "mkdir -p ${GAPPS_OUTPUT_DIR}"
        echo "ota_from_target_files -v -k ${KEY_DIR}/releasekey signed-target-files-GAPPS.zip ${GAPPS_OUTPUT_DIR}/${GAPPS_OTA_NAME}.zip"
        echo "unzip -j -q signed-target-files-GAPPS.zip IMAGES/boot.img IMAGES/vendor_boot.img -d ${GAPPS_OUTPUT_DIR}"
        echo "cd ${GAPPS_OUTPUT_DIR} && sha256sum ${GAPPS_OTA_NAME}.zip boot.img vendor_boot.img > SHA256.txt && cd - > /dev/null"
        echo "rm -f signed-target-files-GAPPS.zip"
        echo ""
    fi

    yellow "================================================================================"
    yellow " 产物目录: ${VANILLA_OUTPUT_DIR}/"
    yellow " 产物目录: ${GAPPS_OUTPUT_DIR}/"
    yellow "================================================================================"
    exit 0
fi

# ==========================================================================
# 自动模式: 从此以下只在 auto 模式运行
# ==========================================================================
set -e

# 依赖检查
if ! command -v unzip >/dev/null 2>&1; then
    red "[!] 找不到系统工具: unzip"
    exit 1
fi
if [ ! -d "$KEY_DIR" ]; then
    red "[!] 找不到密钥目录: ${KEY_DIR}"
    exit 1
fi

# 自动修补 version.mk（确保 VANILLA/GAPPS 在白名单中）
VERSION_MK="vendor/lineage/config/version.mk"
if [ -f "$VERSION_MK" ]; then
    if ! grep -q 'VANILLA GAPPS' "$VERSION_MK"; then
        yellow "[*] ${VERSION_MK} 缺少 VANILLA/GAPPS 白名单，自动修补..."
        sed -i 's/\$(filter RELEASE NIGHTLY SNAPSHOT EXPERIMENTAL,$(LINEAGE_BUILDTYPE))/$(filter RELEASE NIGHTLY SNAPSHOT EXPERIMENTAL VANILLA GAPPS,$(LINEAGE_BUILDTYPE))/' "$VERSION_MK"
        if grep -q 'VANILLA GAPPS' "$VERSION_MK"; then
            green "[✓] ${VERSION_MK} 已修补"
        else
            red "[!] ${VERSION_MK} 自动修补失败，请手动修改"
            exit 1
        fi
    fi
fi

# 环境初始化
mkdir -p "$MY_TMP"
mkdir -p "$OUTPUT_BASE"
export TMPDIR="$MY_TMP"

header "初始化构建环境"
cyan "source build/envsetup.sh"
source build/envsetup.sh

# ====================== 构建函数 ======================
build_variant() {
    local with_gms="$1"
    local ota_name="$2"
    local output_dir="$3"
    local label

    if [ "$with_gms" = "true" ]; then
        label="GAPPS (带GMS)"
        export RELEASE_TYPE=GAPPS
    else
        label="VANILLA (无GMS)"
        export RELEASE_TYPE=VANILLA
    fi

    header "编译 ${label}"

    cyan "export WITH_GMS=${with_gms}"
    cyan "export RELEASE_TYPE=${RELEASE_TYPE}"
    export WITH_GMS="${with_gms}"

    cyan "lunch ${LUNCH_TARGET}"
    lunch ${LUNCH_TARGET}

    if [ "$TZDATA_ENSURED" != "1" ]; then
        header "检查 tzdata"
        ensure_tzdata
        TZDATA_ENSURED=1
    fi

    cyan "mka target-files-package dist WITH_GMS=${with_gms} ${MAKE_FLAGS[*]:-默认线程数}"
    mka target-files-package dist "WITH_GMS=${with_gms}" "${MAKE_FLAGS[@]}"

    cyan "定位 target-files 产物..."
    local raw_target_zip
    raw_target_zip=$(ls -t out/dist/lineage_pearl-target_files-*.zip 2>/dev/null | head -n1)
    if [ -z "$raw_target_zip" ] || [ ! -f "$raw_target_zip" ]; then
        red "[!] 未找到 target-files 产物: out/dist/lineage_pearl-target_files-*.zip"
        exit 1
    fi
    cyan "找到 target-files: ${raw_target_zip}"

    cyan "签名 target-files"
    sign_target_files_apks -v -d "$KEY_DIR/" "$raw_target_zip" "signed-target-files-${label}.zip"

    cyan "创建输出目录: ${output_dir}"
    mkdir -p "$output_dir"

    cyan "生成 OTA 包: ${output_dir}/${ota_name}.zip"
    ota_from_target_files -v -k "$KEY_DIR/releasekey" "signed-target-files-${label}.zip" "${output_dir}/${ota_name}.zip"

    if [ ! -f "${output_dir}/${ota_name}.zip" ]; then
        red "[!] OTA 包生成失败: ${output_dir}/${ota_name}.zip"
        exit 1
    fi

    cyan "提取 boot.img 和 vendor_boot.img"
    unzip -j -q "signed-target-files-${label}.zip" IMAGES/boot.img IMAGES/vendor_boot.img -d "$output_dir"

    cyan "生成 SHA256 校验文件"
    (
        cd "$output_dir"
        sha256sum "${ota_name}.zip" boot.img vendor_boot.img > SHA256.txt
    )
    green "${label} SHA256:"
    cat "${output_dir}/SHA256.txt"

    cyan "生成 OTA 侧车文件 (.prop + .metadata)"
    (
        cd "$output_dir"
        python3 -c "
import zipfile, sys
z = zipfile.ZipFile('${ota_name}.zip')
try:
    meta = z.read('META-INF/com/android/metadata').decode()
    with open('${ota_name}.zip.metadata', 'w') as f:
        f.write(meta)
except:
    pass
release_type = '${RELEASE_TYPE}'
with open('${ota_name}.zip.prop', 'w') as f:
    f.write('ro.lineage.releasetype=' + release_type + '\n')
    f.write('ro.lineage.device=pearl\n')
"
    )

    cyan "清理中间文件"
    rm -f "signed-target-files-${label}.zip"

    green "${label} 编译完成！产物: ${output_dir}/"

    # 清理服务器旧版本 + 上传（任一文件失败则删掉服务端所有文件重新上传整组）
    upload_ota_group "${label%% *}-" \
        "${output_dir}/${ota_name}.zip" \
        "${output_dir}/${ota_name}.zip.prop" \
        "${output_dir}/${ota_name}.zip.metadata"
}

# ====================== 编译调度 ======================
case "$MODE" in
    V|v)
        build_variant "false" "$VANILLA_OTA_NAME" "$VANILLA_OUTPUT_DIR"
        ;;
    G|g)
        build_variant "true" "$GAPPS_OTA_NAME" "$GAPPS_OUTPUT_DIR"
        ;;
    auto|A|a)
        # 1. 编译 VANILLA
        build_variant "false" "$VANILLA_OTA_NAME" "$VANILLA_OUTPUT_DIR"

        # 中间清理
        header "清理构建缓存 (installclean)"
        mka installclean "${MAKE_FLAGS[@]}"

        # 2. 编译 GAPPS
        build_variant "true" "$GAPPS_OTA_NAME" "$GAPPS_OUTPUT_DIR"
        ;;
esac

# ====================== 完成 ======================
case "$MODE" in
    V|v)
        built_dirs=("$VANILLA_OUTPUT_DIR")
        ;;
    G|g)
        built_dirs=("$GAPPS_OUTPUT_DIR")
        ;;
    *)
        built_dirs=("$VANILLA_OUTPUT_DIR" "$GAPPS_OUTPUT_DIR")
        ;;
esac

header "编译完成！"

for dir in "${built_dirs[@]}"; do
    if [ "$dir" = "$VANILLA_OUTPUT_DIR" ]; then
        label="VANILLA (无GMS)"
    else
        label="GAPPS (带GMS)"
    fi
    green "${label}:"
    ls -lh "$dir/" 2>/dev/null || red "[!] 未找到产物目录: $dir"
    echo ""
done

if [ ${#built_dirs[@]} -eq 1 ]; then
    yellow "产物结构:"
    echo "  ${built_dirs[0]}/"
    echo "    ├── *.zip"
    echo "    ├── *.zip.prop"
    echo "    ├── *.zip.metadata"
    echo "    ├── boot.img"
    echo "    ├── vendor_boot.img"
    echo "    └── SHA256.txt"
fi
