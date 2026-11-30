#!/usr/bin/env bash
# ===========================================================================
# 离线回归：组件注册表 + 运行时安装器（Node.js / JDK / Maven）
# ---------------------------------------------------------------------------
# 不联网、不需要 root、不写系统目录：
#   * curl 用 shell 函数打桩：下载 = 复制本地 tar.gz，校验清单 = 写本地文本；
#   * RUNTIME_PREFIX / RUNTIME_PROFILE_DIR / RUNTIME_LINK_DIR / SRC_CACHE_DIR /
#     STATE_DIR 全部指向 mktemp 目录；
#   * 覆盖：注册表字段 / 版本归一化 / URL 与架构映射 / dry-run 零写入 /
#     端到端假安装 / 幂等 / 版本探测 / 卸载路径 / 校验失败回滚 / 状态键。
# 用法：bash tests/test-runtime-offline.sh   （最后打印 PASS/FAIL 汇总）
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-runtime.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ "${1:-}" == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
# 用 stdin 传内容：内容超过约 128KB 时 <<<"$1" 会变成 grep 的命令行参数，
# 触发 "Argument list too long"，断言全部失败且原因极难看出
# （实测 oneghost 长到 132KB 后多个测试同时挂掉）。
# 两个坑叠在一起，必须同时避开：
#  1) <<<"$1" 在内容 >128KB 时变成 grep 命令行参数 → "Argument list too long"
#  2) `printf | grep -q` 在 pipefail 下：grep 命中即退出，printf 收到 SIGPIPE(141)，
#     管道整体判为失败 → 断言反向失败（看起来像「内容里没有」，实际是有的）
# 因此用 here-string 换成变量 + grep 直接读文件/stdin，不参与管道状态。
has() {
    local _content=${1:-} _pat=$2 _name=$3
    local _tmp
    _tmp=$(mktemp "${TMPDIR:-/tmp}/ws-assert.XXXXXX") || { bad "$_name（临时文件创建失败）"; return; }
    printf '%s' "$_content" >"$_tmp"
    if grep -qF -- "$_pat" "$_tmp"; then ok "$_name"; else bad "$_name（输出里没有：$_pat）"; fi
    rm -f "$_tmp"
}
hasnt() { if grep -qF -- "$2" <<<"${1:-}"; then bad "$3（不应出现：$2）"; else ok "$3"; fi; }
no()  { if [[ -e $2 ]]; then bad "$1（不应存在：$2）"; else ok "$1"; fi; }
yes_path() { if [[ -e $2 ]]; then ok "$1"; else bad "$1（不存在：$2）"; fi; }

# shellcheck source=/dev/null
. "$ROOT/lib/common.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/components.sh"
# shellcheck source=/dev/null
. "$ROOT/lib/runtime.sh"
# 两个配置都要加载：versions.conf 提供 nginx/php/db 的版本选项，
# runtimes.conf 提供 Node/JDK/Maven 的版本与下载源。
# shellcheck source=/dev/null
. "$ROOT/config/versions.conf"
# shellcheck source=/dev/null
. "$ROOT/config/runtimes.conf"

# ===========================================================================
# 0) 配置文件本身
# ===========================================================================
echo '== 0) config/runtimes.conf =='
eq "$RUNTIME_PREFIX" '/usr/local' 'RUNTIME_PREFIX 来自配置文件'
eq "$RUNTIME_PROFILE_DIR" '/etc/profile.d' 'RUNTIME_PROFILE_DIR 来自配置文件'
eq "$RUNTIME_CACHE_SUBDIR" 'runtimes' 'RUNTIME_CACHE_SUBDIR 来自配置文件'
eq "$NODE_VERSION_DEFAULT" '24' 'Node 默认版本'
eq "$JDK_VERSION_DEFAULT" '21' 'JDK 默认版本'
eq "$NODE_VERSION_POLICY" 'branch' 'Node 默认版本策略'
eq "$JDK_VERSION_POLICY" 'branch' 'JDK 默认版本策略'
eq "$MAVEN_VERSION_POLICY" 'branch' 'Maven 默认版本策略'
eq "$MAVEN_VERSION_DEFAULT" '3.9.16' 'Maven 默认版本'
eq "$JDK_VERIFY_CHECKSUM" 'yes' 'JDK 默认开启哈希校验'
has "$NODE_MIRROR_BASES" 'npmmirror' 'Node 国内镜像候选含 npmmirror'
has "$MAVEN_MIRROR_BASES" 'mirrors.tuna' 'Maven 国内镜像候选含清华'
has "$JDK_MIRROR_BASES" 'Adoptium' 'JDK 国内镜像候选含清华 Adoptium'
has "$NODE_VERSION_CHOICES" '26 24 22' 'Node 版本只列 LTS（26/24/22）'
hasnt "$NODE_VERSION_CHOICES" '20' 'Node 20（EOL）不再列入选择'
has "$NODE_URL_TEMPLATE" '%ARCH%' 'Node URL 模板含架构占位'
has "$MAVEN_URL_TEMPLATE" 'apache-maven-%VER%' 'Maven URL 模板含版本占位'
eq "$MAVEN_URL_TEMPLATE" 'maven/maven-3/%VER%/binaries/apache-maven-%VER%-bin.tar.gz' \
    'Maven URL 模板含 maven/maven-3 路径（真机 404 回归）'

# ===========================================================================
# 测试环境：全部路径指向临时目录；OPT/opt 模拟主入口的命令行参数表
# ===========================================================================
export RUNTIME_PREFIX="$TMP/prefix"
export RUNTIME_PROFILE_DIR="$TMP/profile.d"
export RUNTIME_LINK_DIR="$TMP/link-bin"
export SRC_CACHE_DIR="$TMP/cache"
export STATE_DIR="$TMP/state"
export OG_LOG="$TMP/oneghost.log"
: > "$OG_LOG"
RUNTIME_LINK_BIN=yes
NODE_VERIFY_CHECKSUM=no
MAVEN_VERIFY_CHECKSUM=no
JDK_VERIFY_CHECKSUM=no
JAVA_HOME=''
LOG_LEVEL=INFO
OG_QUIET=0
DRY_RUN=0
OG_TASK_TOTAL=0

declare -A OPT=()
opt() { printf '%s' "${OPT[$1]-${2-}}"; }

# ===========================================================================
# 1) 组件注册表
# ===========================================================================
echo '== 1) 组件注册表 =='
component_register_builtin
component_register_builtin       # 幂等：重复注册不应产生重复 id
eq "$(component_ids | tr '\n' ' ' | sed 's/ $//')" 'nginx php mariadb mysql' \
    'builtin 注册顺序（重复调用不重复）'
runtime_register_components
runtime_register_components
eq "$(component_ids | tr '\n' ' ' | sed 's/ $//')" 'nginx php mariadb mysql node jdk maven' \
    'runtime 注册顺序（重复调用不重复）'
eq "$(component_selected_count 'nginx,php')" '2' 'component_selected_count 基本计数'

eq "$(component_label nginx)" 'Nginx（源码编译）' 'nginx label'
eq "$(component_kind nginx)" 'service' 'nginx kind'
eq "$(component_version_opt nginx)" 'nginx_version' 'nginx version_opt'
eq "$(component_choices nginx)" "$NGINX_VERSION_CHOICES" 'nginx choices 间接展开'
eq "$(component_default_version nginx)" "$NGINX_VERSION_DEFAULT" 'nginx 默认版本间接展开'
eq "$(component_weight nginx)" '1' 'nginx weight 缺省 1'
eq "$(component_deps nginx)" '' 'nginx 无依赖'
eq "${COMP_INSTALL_FN[nginx]}" 'nginx_install' 'nginx 安装函数登记'

eq "$(component_kind php)" 'service' 'php kind'
eq "$(component_choices php)" "$PHP_VERSION_CHOICES" 'php choices'
eq "$(component_kind mariadb)" 'db' 'mariadb kind=db'
eq "$(component_choices mariadb)" "$MARIADB_VERSION_CHOICES" 'mariadb choices'
eq "$(component_default_version mariadb)" "$MARIADB_VERSION_DEFAULT" 'mariadb 默认版本'
eq "${COMP_INSTALL_FN[mariadb]}" 'db_install' 'mariadb 与 mysql 共用 db_install'
eq "$(component_choices mysql)" "$MYSQL_VERSION_CHOICES" 'mysql choices'

eq "$(component_kind node)" 'runtime' 'node kind=runtime'
eq "$(component_label node)" 'Node.js' 'node label'
eq "$(component_version_opt node)" 'node_version' 'node version_opt'
eq "$(component_default_version node)" "$NODE_VERSION_DEFAULT" 'node 默认版本'
eq "${COMP_INSTALL_FN[node]}" 'runtime_install' 'node 安装函数登记'
eq "$(component_deps node)" '' 'node 无依赖'
eq "$(component_deps maven)" 'jdk' 'maven 依赖 jdk'
eq "$(component_weight maven)" '1' 'maven weight 缺省 1'
eq "$(component_version_opt maven)" 'maven_version' 'maven version_opt'

if component_exists nginx; then ok 'component_exists 已注册组件'; else bad 'component_exists 误判未注册'; fi
if component_exists no-such; then bad 'component_exists 误判未知组件'; else ok 'component_exists 未知组件返回 1'; fi
eq "$(component_label no-such)" '' '未注册组件 label 输出空'
eq "$(component_kind no-such)" '' '未注册组件 kind 输出空'

eq "$(component_selected_ids 'php, node maven none unknown' | tr '\n' ' ' | sed 's/ $//')" \
    'php node maven' 'selected_ids 按注册顺序过滤、忽略 none/未知'
eq "$(component_selected_ids 'MySQL mariadb')" $'mariadb\nmysql' 'selected_ids 大小写归一且按注册顺序'
if [[ -z $(component_selected_ids 'none') ]]; then ok '只给 none 时无组件'; else bad 'none 未被忽略'; fi
eq "$(component_selected_count 'php,node,maven')" '3' 'component_selected_count 过滤后计数'

# 版本解析：opt 优先，php/mariadb/mysql 再做 major.minor 归一化
OPT[php_version]='8.5.2'
eq "$(component_version_of php)" '8.5' 'php 版本归一化为 major.minor'
OPT[db_version]='12.3.0'
eq "$(component_version_of mariadb)" '12.3' 'mariadb 版本归一化'
unset 'OPT[php_version]' 'OPT[db_version]'
eq "$(component_version_of nginx)" "$NGINX_VERSION_DEFAULT" 'nginx 版本回落到默认值'
eq "$(component_version_of mysql)" "$MYSQL_VERSION_DEFAULT" 'mysql 版本回落到默认值'
eq "$(component_version_of node)" "$NODE_VERSION_DEFAULT" 'runtime 版本回落到默认值'
eq "$( ( unset -f opt; component_version_of nginx ) 2>/dev/null )" "$NGINX_VERSION_DEFAULT" \
    '没有 opt 时回退读配置变量'

# CHOICES_VAR / DEFAULT_VAR 指向不存在的变量：必须输出空且不触发 unbound
eq "$( ( component_register ghost Ghost runtime ghost_version NO_SUCH_CHOICES NO_SUCH_DEFAULT noop_fn
           component_choices ghost ) )" '' '未定义的 choices 变量输出空'
eq "$( ( component_register ghost2 Ghost2 runtime ghost2_version NO_SUCH_CHOICES2 NO_SUCH_DEFAULT2 noop_fn
           component_default_version ghost2 ) )" '' \
    '未定义的 default 变量输出空'

eq "$(component_help_rows | wc -l | tr -d ' ')" '7' 'component_help_rows 覆盖全部组件'
has "$(component_help_rows | head -n 1)" 'nginx|Nginx（源码编译）|' 'component_help_rows 格式 id|label|choices|default'

# 安装分发：签名与参数拼接
eq "$( ( nginx_install() { printf 'NGINX:%s\n' "$1"; }; component_install_one nginx ) 2>/dev/null )" \
    "NGINX:$NGINX_VERSION_DEFAULT" 'nginx 分发只传版本'
eq "$( ( php_install() { printf 'PHP:%s|%s|%s\n' "$1" "$2" "$3"; }
           OPT[php_cache]='opcache,apcu'; OPT[php_ext]='gd'
           component_install_one php ) 2>/dev/null )" \
    "PHP:$PHP_VERSION_DEFAULT|opcache,apcu|gd" 'php 分发传缓存/扩展清单'
eq "$( ( db_install() { printf 'DB:%s:%s\n' "$1" "$2"; }
           OPT[db_version]='11.8'
           component_install_one mariadb ) 2>/dev/null )" \
    'DB:mariadb:11.8' 'db 分发传类型与版本'
eq "$( ( runtime_install() { printf 'RT:%s:%s\n' "$1" "$2"; }
           component_install_one jdk ) 2>/dev/null )" \
    "RT:jdk:$JDK_VERSION_DEFAULT" 'runtime 分发传 id 与版本'
out=$( ( component_register broken Broken runtime broken_version '' '' no_such_install_fn
          component_install_one broken ) 2>&1 ); rc=$?
if (( rc != 0 )); then ok '安装函数缺失时返回非 0'; else bad '安装函数缺失却返回 0'; fi
has "$out" '组件安装函数缺失：no_such_install_fn' '错误信息点名缺失的函数'

# ===========================================================================
# 2) 架构映射与下载 URL
# ===========================================================================
echo '== 2) 架构映射 / URL 构造 =='
eq "$(rt_arch node x86_64)" 'x64' 'node x86_64 → x64'
eq "$(rt_arch node amd64)" 'x64' 'node amd64 → x64'
eq "$(rt_arch node aarch64)" 'arm64' 'node aarch64 → arm64'
eq "$(rt_arch node arm64)" 'arm64' 'node arm64 → arm64'
eq "$(rt_arch jdk x86_64)" 'x64' 'jdk x86_64 → x64'
eq "$(rt_arch jdk aarch64)" 'aarch64' 'jdk aarch64 → aarch64'
eq "$(rt_arch jdk arm64)" 'aarch64' 'jdk arm64 → aarch64'
eq "$(rt_arch maven aarch64)" 'x64' 'maven 用 x64 占位（模板不含架构）'
if rt_arch node mips64 >/dev/null 2>&1; then bad '不支持的架构应返回非 0'; else ok '不支持的架构返回非 0'; fi

RT_MACHINE=x86_64
eq "$(runtime_url node 24.0.0 https://nodejs.org/dist)" \
    'https://nodejs.org/dist/v24.0.0/node-v24.0.0-linux-x64.tar.gz' 'Node x64 URL'
eq "$(runtime_url jdk 21 https://api.adoptium.net/v3/binary)" \
    'https://api.adoptium.net/v3/binary/latest/21/ga/linux/x64/jdk/hotspot/normal/eclipse' 'JDK x64 URL'
eq "$(runtime_url maven 3.9.11 https://archive.apache.org/dist)" \
    'https://archive.apache.org/dist/maven/maven-3/3.9.11/binaries/apache-maven-3.9.11-bin.tar.gz' 'Maven URL'
RT_MACHINE=aarch64
eq "$(runtime_url node 22.0.0 https://npmmirror.com/mirrors/node/)" \
    'https://npmmirror.com/mirrors/node/v22.0.0/node-v22.0.0-linux-arm64.tar.gz' \
    'Node arm64 URL（base 尾部斜杠不重复）'
eq "$(runtime_url jdk 17 https://api.adoptium.net/v3/binary)" \
    'https://api.adoptium.net/v3/binary/latest/17/ga/linux/aarch64/jdk/hotspot/normal/eclipse' 'JDK aarch64 URL'
if [[ -z $(runtime_url node 24.0.0 '') ]]; then ok '空 base 返回空 URL'; else bad '空 base 未返回空'; fi

echo '== 2.1) 国内 / 国际网络：镜像顺序 =='
MIRROR_PROFILE=off
eq "$(_rt_bases node | head -n1)" 'https://nodejs.org/dist' '国际：下载源首项是官方 Node'
if _rt_bases node | grep -q npmmirror; then bad '国际网络仍混入国内镜像'; else ok '国际网络不使用国内镜像'; fi
MIRROR_PROFILE=cn
eq "$(_rt_bases node | head -n1)" 'https://npmmirror.com/mirrors/node' '国内：下载源首项是 npmmirror'
_rt_bases node | grep -qx 'https://nodejs.org/dist' && ok '国内网络保留官方源兜底' || bad '国内网络缺少官方回落'
eq "$(_rt_bases_resolve node | head -n1)" 'https://nodejs.org/dist' '国内：版本解析仍先读官方（拿最新补丁）'
MIRROR_PROFILE=off
eq "$(_rt_bases maven | head -n1)" 'https://archive.apache.org/dist' '国际：Maven 只用官方'
if _rt_bases maven | grep -q mirrors.tuna; then bad '国际网络 Maven 混入镜像'; else ok '国际网络 Maven 不使用镜像'; fi
# JDK 国内镜像：由 Adoptium API 解析文件名后拼 TUNA 路径
_rt_jdk_asset_name() { printf 'OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13_9.tar.gz'; }
RT_MACHINE=aarch64
MIRROR_PROFILE=cn
out=$(_rt_urls_for jdk 21 0 | head -n1)
eq "$out" \
    'https://mirrors.tuna.tsinghua.edu.cn/Adoptium/21/jdk/aarch64/linux/OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13_9.tar.gz' \
    'JDK 国内镜像 URL'
# Maven 国内镜像 URL 必须带 maven/maven-3 前缀（缺 maven/ 段真机 404）
MIRROR_PROFILE=cn
out=$(_rt_urls_for maven 3.9.16 0 | head -n1)
eq "$out" \
    'https://mirrors.tuna.tsinghua.edu.cn/apache/maven/maven-3/3.9.16/binaries/apache-maven-3.9.16-bin.tar.gz' \
    'Maven 国内镜像 URL 路径完整'
MIRROR_PROFILE=off
out=$(_rt_urls_for maven 3.9.16 0 | head -n1)
eq "$out" \
    'https://archive.apache.org/dist/maven/maven-3/3.9.16/binaries/apache-maven-3.9.16-bin.tar.gz' \
    'Maven 官方 URL 路径完整'
out=$(_rt_urls_for jdk 21 0 | grep -c 'api.adoptium.net')
(( out >= 1 )) && ok 'JDK 国内镜像保留官方回落' || bad 'JDK 国内镜像缺官方回落'
MIRROR_PROFILE=off
out=$(_rt_urls_for jdk 21 0)
case $out in
    *'mirrors.tuna'*) bad '国际网络 JDK 仍走国内镜像' ;;
    *'api.adoptium.net'*) ok '国际网络 JDK 只走官方' ;;
    *) bad "国际网络 JDK URL 异常：$out" ;;
esac
unset -f _rt_jdk_asset_name
MIRROR_PROFILE=off
RT_MACHINE=x86_64

# ===========================================================================
# 2c) JDK 安全基线兜底：候选低于修复构建时抬到基线，并按精确构建下载
# ===========================================================================
echo '== 2c) JDK 安全基线兜底 =='
# 基线数据：Java4Shell 的修复构建是 21.0.13.1+2 / 17.0.21.1+2 / 25.0.5.1+2
JDK_SECURITY_MIN_17=17.0.21.1
JDK_SECURITY_MIN_21=21.0.13.1
JDK_SECURITY_MIN_25=25.0.5.1
jdk_security_min() { local k="JDK_SECURITY_MIN_${1//[^0-9A-Za-z_]/_}"; printf '%s' "${!k-}"; }
RT_MACHINE=x86_64
# 探测用桩：只有 .1+2 存在（与上游一致），其余构建查不到
_rt_jdk_asset_name() {
    local ver=${1:-} arch=${2:-} exact=${3:-}
    [[ -n $exact ]] || return 1
    case $exact in
        *.1+2) printf 'OpenJDK%s-jdk_%s_linux_hotspot_%s.tar.gz' 21 "$arch" "${exact//+/.}" ;;
        *) return 1 ;;
    esac
}
# 候选缺 .1（上游 latest 指回旧构建）→ 必须抬到 .1 并解析出 +2
eq "$(_rt_jdk_security_floor 21 '21.0.13+9')" '21.0.13.1+2' '候选 21.0.13+9 抬到修复构建'
eq "$(_rt_jdk_security_floor 17 '17.0.21+9')" '17.0.21.1+2' '候选 17.0.21+9 抬到修复构建'
eq "$(_rt_jdk_security_floor 25 '25.0.5+2')" '25.0.5.1+2' '候选 25.0.5+2 抬到修复构建'
# 已达标 → 原样
eq "$(_rt_jdk_security_floor 21 '21.0.13.1+2')" '21.0.13.1+2' '已达标候选保持不变'
eq "$(_rt_jdk_security_floor 21 '21.0.14+1')" '21.0.14+1' '更高补丁保持原样'
# 无基线数据 → 不干预
eq "$(_rt_jdk_security_floor 30 '30.0.1')" '30.0.1' '无基线分支不干预'
# 精确查询失败不能回落到 latest（否则任何构建号都会被 latest 证明存在）
if _rt_jdk_asset_name 21 x86_64 '21.0.13.1+9' >/dev/null 2>&1; then
    bad '不存在的构建号被误判为可用（精确查询回落了 latest）'
else
    ok '不存在的构建号正确失败'
fi
# 精确构建会进入镜像 URL 的文件名解析
MIRROR_PROFILE=cn
RT_JDK_EXACT='21.0.13.1+2'
out=$(_rt_urls_for jdk 21 0 | head -n1)
case $out in
    *21.0.13.1.2.tar.gz*) ok '按精确构建解析镜像文件名' ;;
    *) bad "镜像 URL 未使用精确构建：$out" ;;
esac
RT_JDK_EXACT=''
MIRROR_PROFILE=off
unset -f _rt_jdk_asset_name jdk_security_min

# ===========================================================================
# 3) dry-run 零写入
# ===========================================================================
echo '== 3) dry-run 零写入 =='
DRY_RUN=1
out=$(runtime_install node 24.0.0 2>&1); rc=$?
eq "$rc" '0' 'dry-run 返回 0'
has "$out" '[dry-run]' 'dry-run 给出动作预览'
has "$out" '将下载' 'dry-run 说明将下载'
has "$out" 'oneghost-node.sh' 'dry-run 说明将写环境脚本'
no 'dry-run 未创建安装前缀' "$RUNTIME_PREFIX"
no 'dry-run 未创建缓存目录' "$SRC_CACHE_DIR"
no 'dry-run 未创建 profile 目录' "$RUNTIME_PROFILE_DIR"
no 'dry-run 未创建软链目录' "$RUNTIME_LINK_DIR"
# 走完整分发链路：component_install_one node → runtime_install（仍是 dry-run）
out=$(component_install_one node 2>&1); rc=$?
eq "$rc" '0' 'component_install_one 分发到 runtime_install 返回 0'
has "$out" '运行时：Node.js 24' '分发链路带上进度标题与解析后的版本'
has "$out" '[dry-run]' '分发链路同样不落盘'
no '分发链路 dry-run 未创建安装前缀' "$RUNTIME_PREFIX"
DRY_RUN=0

# ===========================================================================
# 4) 端到端假安装（stub curl 从本地文件复制）
# ===========================================================================
CURL_HITS="$TMP/curl-hits"
: > "$CURL_HITS"
FIXTURE_TARBALL=''
CURL_SUMS_MODE=good

# 造一个带 bin/<命令> 的 tar.gz；顶层目录用于验证 --strip-components=1
make_tarball() {  # <顶层目录名> <输出 tar.gz> <bin 命令...>
    local top=$1 out=$2; shift 2
    local dir="$TMP/build-$top"
    rm -rf "$dir"
    mkdir -p "$dir/$top/bin"
    local b
    for b in "$@"; do
        case $b in
            node) printf '#!/bin/sh\necho v24.0.0\n' > "$dir/$top/bin/node" ;;
            java) printf '#!/bin/sh\necho openjdk version "21.0.1" 2025-10-21 >&2\n' > "$dir/$top/bin/java" ;;
            *)    printf '#!/bin/sh\nexit 0\n' > "$dir/$top/bin/$b" ;;
        esac
        chmod +x "$dir/$top/bin/$b"
    done
    tar -czf "$out" -C "$dir" "$top"
}

# --- curl 桩 ---------------------------------------------------------------
# 有 -o：下载文件（tar.gz 复制固定样本；SHASUMS256.txt / .sha512 按模式写文本）
# 无 -o：_ws_http_size 的 HEAD 探测，返回一个 Content-Length
curl() {
    local -a args=("$@")
    local i=0 out='' url='' a=''
    while (( i < ${#args[@]} )); do
        a=${args[i]}
        if [[ $a == -o ]]; then
            i=$(( i + 1 ))
            out=${args[i]:-}
        fi
        i=$(( i + 1 ))
    done
    url=${args[${#args[@]}-1]:-}
    if [[ -z $out ]]; then
        printf 'content-length: 4096\r\n'
        return 0
    fi
    case $url in
        *SHASUMS256.txt)
            local v='' arch='' h=''
            arch=$(rt_arch node)
            if [[ $url =~ latest-v([0-9]+)\.x ]]; then
                # 主版本解析清单：模拟上游把 24 解析成当前最新补丁版本
                case ${BASH_REMATCH[1]} in
                    24) v='24.11.0' ;;
                    22) v='22.12.0' ;;
                    20) v='20.19.5' ;;
                    *)  v="${BASH_REMATCH[1]}.0.0" ;;
                esac
            else
                v=$(printf '%s' "$url" | sed -n 's#.*/v\([0-9][0-9.]*\)/SHASUMS256.txt#\1#p')
            fi
            if [[ ${CURL_SUMS_MODE:-good} == bad ]]; then
                h=$(printf '%064d' 0)
            else
                [[ -n ${FIXTURE_TARBALL:-} && -f $FIXTURE_TARBALL ]] && \
                    h=$(sha256sum -- "$FIXTURE_TARBALL" | awk '{print $1}')
                h=${h:-$(printf '%064d' 0)}
            fi
            printf '%s  node-v%s-linux-%s.tar.gz\n' "$h" "$v" "$arch" > "$out"
            return 0 ;;
        *.sha512)
            local h512=''
            [[ -n ${FIXTURE_TARBALL:-} && -f $FIXTURE_TARBALL ]] && \
                h512=$(sha512sum -- "$FIXTURE_TARBALL" | awk '{print $1}')
            h512=${h512:-$(printf '%0128d' 0)}
            printf '%s  %s\n' "$h512" "$(basename "$url" .sha512)" > "$out"
            return 0 ;;
        *.tar.gz|*adoptium*|*normal/eclipse*)
            [[ -n ${FIXTURE_TARBALL:-} && -f $FIXTURE_TARBALL ]] || return 22
            cp -- "$FIXTURE_TARBALL" "$out" || return 1
            printf 'hit\n' >> "$CURL_HITS"
            return 0 ;;
        *)
            return 22 ;;
    esac
}

echo '== 4) 端到端假安装 =='
FIXTURE_TARBALL="$TMP/node24.tgz"
make_tarball 'node-v24.0.0-linux-x64' "$FIXTURE_TARBALL" node npm npx
out=$(runtime_install node 24.0.0 2>&1); rc=$?
eq "$rc" '0' 'node 假安装返回 0'
has "$out" '安装完成' 'node 安装完成提示'
yes_path 'node 版本目录已解压' "$RUNTIME_PREFIX/node/24.0.0/bin/node"
eq "$(stat -c '%a' "$RUNTIME_PREFIX/node/24.0.0" 2>/dev/null || stat -f '%Lp' "$RUNTIME_PREFIX/node/24.0.0" 2>/dev/null)" '755' \
    '版本目录权限 0755（普通用户可执行）'
eq "$(cat "$RUNTIME_PREFIX/node/24.0.0/.oneghost-version")" '24.0.0' '写入 .oneghost-version'
if [[ -L "$RUNTIME_PREFIX/node/current" ]]; then ok 'current 是软链'; else bad 'current 不是软链'; fi
eq "$(readlink -- "$RUNTIME_PREFIX/node/current")" '24.0.0' 'current 指向版本目录'
if runtime_present node; then ok 'runtime_present 判定已安装'; else bad 'runtime_present 误判未安装'; fi
yes_path '安装包进入缓存' "$SRC_CACHE_DIR/runtimes/node-24.0.0.tar.gz"
no '缓存中无 .part 残留' "$SRC_CACHE_DIR/runtimes/node-24.0.0.tar.gz.part"

NODE_PROFILE="$RUNTIME_PROFILE_DIR/oneghost-node.sh"
yes_path '生成 node 环境脚本' "$NODE_PROFILE"
eq "$(stat -c '%a' "$NODE_PROFILE" 2>/dev/null || stat -f '%Lp' "$NODE_PROFILE" 2>/dev/null)" '644' \
    '环境脚本权限 0644'
has "$(head -n 1 "$NODE_PROFILE")" "$MANAGED_MARKER" '环境脚本首行含托管标记'
pcontent=$(cat "$NODE_PROFILE")
has "$pcontent" 'NODE_HOME' 'node 环境脚本导出 NODE_HOME'
has "$pcontent" "$RUNTIME_PREFIX/node/current/bin" 'node 环境脚本把 bin 前置进 PATH'
has "$pcontent" 'PATH' 'node 环境脚本包含 PATH 去重逻辑'

for b in node npm npx; do
    if [[ -L "$RUNTIME_LINK_DIR/$b" ]]; then ok "bin 软链已创建：$b"; else bad "bin 软链缺失：$b"; fi
    has "$(readlink -- "$RUNTIME_LINK_DIR/$b" 2>/dev/null)" "$RUNTIME_PREFIX/node" \
        "bin 软链指向本安装前缀：$b"
done

yes_path '状态键 runtime-node-24.0.0' "$STATE_DIR/state/runtime-node-24.0.0"
eq "$(state_get runtime-node-profile)" "$NODE_PROFILE" '状态键记录环境脚本路径'
eq "$(state_get runtime-node-policy)" 'branch' '状态键记录 branch 策略'
eq "$(runtime_detect node)" '24.0.0' 'detect 从版本标记读到版本'
out=$(runtime_status_line node); has "$out" '24.0.0' 'status 行含版本'
out=$(runtime_report_lines node); has "$out" '安装目录' 'report 行含安装目录'
has "$out" '环境脚本' 'report 行含环境脚本'
out=$(runtime_status_line maven); has "$out" '未安装' '未安装时 status 行给出提示'

# --- JDK：覆盖 JAVA_HOME 环境脚本；命令软链保证非登录 shell / zsh 可用 ---
FIXTURE_TARBALL="$TMP/jdk21.tgz"
make_tarball 'jdk-21.0.1' "$FIXTURE_TARBALL" java javac
out=$(runtime_install jdk 21 2>&1); rc=$?
eq "$rc" '0' 'jdk 假安装返回 0'
yes_path 'jdk 版本目录已解压' "$RUNTIME_PREFIX/jdk/21/bin/java"
JK_PROFILE="$RUNTIME_PROFILE_DIR/oneghost-jdk.sh"
yes_path '生成 jdk 环境脚本' "$JK_PROFILE"
has "$(cat "$JK_PROFILE")" 'JAVA_HOME' 'JDK 环境脚本导出 JAVA_HOME'
if [[ -L "$RUNTIME_LINK_DIR/java" ]]; then ok 'JDK 默认创建 java 软链'; else bad 'JDK java 软链缺失'; fi
has "$(readlink -- "$RUNTIME_LINK_DIR/java" 2>/dev/null)" "$RUNTIME_PREFIX/jdk" \
    'java 软链指向本安装前缀'
if [[ -L "$RUNTIME_LINK_DIR/javac" ]]; then ok 'JDK 默认创建 javac 软链'; else bad 'JDK javac 软链缺失'; fi
eq "$(runtime_detect jdk)" '21' 'detect 读到 JDK 版本'

# --- Maven：覆盖第三个分支、MAVEN_HOME 与 mvn 软链、.sha512 校验成功 ---
FIXTURE_TARBALL="$TMP/maven.tgz"
make_tarball 'apache-maven-3.9.11' "$FIXTURE_TARBALL" mvn
MAVEN_VERIFY_CHECKSUM=yes
out=$(runtime_install maven 3.9.11 2>&1); rc=$?
eq "$rc" '0' 'maven 假安装返回 0'
has "$out" 'SHA512 校验通过' 'maven .sha512 校验通过'
has "$(cat "$RUNTIME_PROFILE_DIR/oneghost-maven.sh")" 'MAVEN_HOME' 'Maven 环境脚本导出 MAVEN_HOME'
if [[ -L "$RUNTIME_LINK_DIR/mvn" ]]; then ok 'mvn 软链已创建'; else bad 'mvn 软链缺失'; fi
MAVEN_VERIFY_CHECKSUM=no

# ===========================================================================
# 5) 幂等：同版本第二次调用不重新下载
# ===========================================================================
echo '== 5) 幂等 =='
: > "$CURL_HITS"
FIXTURE_TARBALL="$TMP/node24.tgz"
out=$(runtime_install node 24.0.0 2>&1); rc=$?
eq "$rc" '0' '重复安装同版本返回 0'
has "$out" '跳过' '重复安装明确提示跳过'
if [[ ! -s $CURL_HITS ]]; then ok '同版本未重新下载（curl 零命中）'; else bad '同版本仍触发了下载'; fi
eq "$(cat "$RUNTIME_PREFIX/node/current/.oneghost-version")" '24.0.0' '幂等后版本不变'

# 同版本重跑还应补齐「上次中断 / 手工删掉」的环境脚本与软链（不重新下载）
echo '== 5b) 同版本补齐缺失文件 =='
rm -f -- "$NODE_PROFILE" "$RUNTIME_LINK_DIR/node"
: > "$CURL_HITS"
out=$(runtime_install node 24.0.0 2>&1); rc=$?
eq "$rc" '0' '同版本补齐返回 0'
yes_path '重跑补齐被删的环境脚本' "$NODE_PROFILE"
if [[ -L "$RUNTIME_LINK_DIR/node" ]]; then ok '重跑补齐被删的 node 软链'; else bad '重跑未补齐 node 软链'; fi
if [[ ! -s $CURL_HITS ]]; then ok '补齐缺失文件不重新下载'; else bad '补齐缺失文件触发了下载'; fi

# ===========================================================================
# 6) 版本探测（标记优先，其次执行 bin 探测）
# ===========================================================================
echo '== 6) 版本探测 =='
eq "$(runtime_detect node)" '24.0.0' 'detect 读到标记版本'
rm -f -- "$RUNTIME_PREFIX/node/current/.oneghost-version"
eq "$(runtime_detect node)" '24.0.0' '无标记时回落到 node --version'
printf '24.0.0\n' > "$RUNTIME_PREFIX/node/current/.oneghost-version"
eq "$(runtime_detect jdk)" '21' 'detect 读到 JDK 标记版本'
eq "$(runtime_detect maven)" '3.9.11' 'detect 读到 Maven 标记版本'
eq "$(runtime_arg_name node)" 'node_version' 'runtime_arg_name node'
eq "$(runtime_arg_name jdk)" 'jdk_version' 'runtime_arg_name jdk'
eq "$(runtime_arg_name maven)" 'maven_version' 'runtime_arg_name maven'
eq "$(runtime_ids | tr '\n' ' ' | sed 's/ $//')" 'node jdk maven' 'runtime_ids 三个运行时'
has "$(runtime_help_text)" '--node-version' '帮助片段含 --node-version'
has "$(runtime_help_text)" '--maven-version' '帮助片段含 --maven-version'

# ===========================================================================
# 7) 卸载路径 / 状态键
# ===========================================================================
echo '== 7) 卸载路径 / 状态键 =='
out=$(runtime_uninstall_items node)
has "$out" "dir|$RUNTIME_PREFIX/node|" '卸载项含安装目录'
has "$out" "file|$NODE_PROFILE|" '卸载项含环境脚本'
has "$out" "file|$RUNTIME_LINK_DIR/node|" '卸载项含 node 软链'
has "$out" "file|$RUNTIME_LINK_DIR/npx|" '卸载项含 npx 软链'
outj=$(runtime_uninstall_items jdk)
has "$outj" "dir|$RUNTIME_PREFIX/jdk|" 'jdk 卸载项含目录'
has "$outj" "file|$RUNTIME_LINK_DIR/java|" 'jdk 卸载项含 java 软链'
has "$outj" "file|$RUNTIME_LINK_DIR/javac|" 'jdk 卸载项含 javac 软链'
outm=$(runtime_uninstall_items maven)
has "$outm" "file|$RUNTIME_LINK_DIR/mvn|" 'maven 卸载项含 mvn 软链'

out=$(runtime_state_keys node)
has "$out" 'runtime-node-24.0.0' 'state_keys 含版本键'
has "$out" 'runtime-node-profile' 'state_keys 含环境脚本键'
out=$(runtime_state_keys jdk)
has "$out" 'runtime-jdk-21' 'jdk state_keys 含版本键'
out=$(runtime_state_keys maven)
has "$out" 'runtime-maven-3.9.11' 'maven state_keys 含版本键'

# ===========================================================================
# 8) 校验失败：必须失败、不留半成品、不切 current
# ===========================================================================
echo '== 8) 校验失败回滚 =='
NODE_VERIFY_CHECKSUM=yes
CURL_SUMS_MODE=bad
FIXTURE_TARBALL="$TMP/node22.tgz"
make_tarball 'node-v22.0.0-linux-x64' "$FIXTURE_TARBALL" node npm npx
out=$( (runtime_install node 22.0.0) 2>&1 ); rc=$?
if (( rc != 0 )); then ok 'SHA256 不符时返回非 0'; else bad 'SHA256 不符却返回 0'; fi
has "$out" 'SHA256 校验不通过' '错误信息点明 SHA256 校验失败'
no '校验失败未留下版本目录' "$RUNTIME_PREFIX/node/22.0.0"
no '校验失败删除了坏包' "$SRC_CACHE_DIR/runtimes/node-22.0.0.tar.gz"
no '校验失败未留下 .part' "$SRC_CACHE_DIR/runtimes/node-22.0.0.tar.gz.part"
eq "$(runtime_detect node)" '24.0.0' '校验失败后 current 仍指向旧版本'

CURL_SUMS_MODE=good
out=$(runtime_install node 22.0.0 2>&1); rc=$?
eq "$rc" '0' '校验通过后安装成功'
has "$out" 'SHA256 校验通过' '正常路径输出校验通过'
eq "$(runtime_detect node)" '22.0.0' '新版本切换成功'

out=$(runtime_state_keys node)
has "$out" 'runtime-node-22.0.0' '新版本状态键已写入'

# ===========================================================================
# 9) Node 主版本号解析：配置默认值 24 必须能装成 24.x.y
# ===========================================================================
echo '== 9) Node 主版本号解析 =='
NODE_VERIFY_CHECKSUM=no
CURL_SUMS_MODE=good
FIXTURE_TARBALL="$TMP/node24full.tgz"
make_tarball 'node-v24.11.0-linux-x64' "$FIXTURE_TARBALL" node npm npx
: > "$CURL_HITS"
out=$(runtime_install node 24 2>&1); rc=$?
eq "$rc" '0' '主版本号 24 也能安装（自动解析补丁版本）'
has "$out" '主版本 24 → 最新补丁 24.11.0' '主版本解析结果有明确提示'
eq "$(runtime_detect node)" '24.11.0' '解析后 current 指向完整补丁版本'
yes_path '缓存文件名使用解析后的完整版本' "$SRC_CACHE_DIR/runtimes/node-24.11.0.tar.gz"
: > "$CURL_HITS"
out=$(runtime_install node 24 2>&1); rc=$?
eq "$rc" '0' '同主版本重复安装返回 0'
has "$out" '跳过' '同主版本重复安装明确提示跳过'
if [[ ! -s $CURL_HITS ]]; then ok '同主版本未重新下载（补丁号匹配）'; else bad '同主版本重复触发了下载'; fi

# ===========================================================================
# 10) 校验严格模式 / JDK checksum
# ===========================================================================
echo '== 10) 校验严格模式 / JDK checksum =='
FAKE_PKG="$TMP/fake.pkg"
printf 'payload\n' >"$FAKE_PKG"
_rt_fetch_text() { return 1; }
RUNTIME_VERIFY_STRICT=yes
if ( _rt_verify_node 24.1.0 "$FAKE_PKG" ) >/dev/null 2>&1; then
    bad '严格模式下拿不到 SHASUMS 却放行'
else
    ok '严格模式下拿不到 SHASUMS 直接失败'
fi
RUNTIME_VERIFY_STRICT=no
if ( _rt_verify_node 24.1.0 "$FAKE_PKG" ) >/dev/null 2>&1; then
    ok '宽松模式下拿不到 SHASUMS 只告警继续'
else
    bad '宽松模式下仍被中止'
fi
# JDK：Adoptium assets API 的 checksum 命中
FAKE_SHA=$(sha256sum "$FAKE_PKG" | awk '{print $1}')
_rt_fetch_text() {
    local url=${1:-} out=${2:-}
    [[ -n $out ]] || return 1
    printf '{"binary":{"package":{"checksum":"%s"}}}\n' "$FAKE_SHA" >"$out"
    return 0
}
RUNTIME_VERIFY_STRICT=yes JDK_VERIFY_CHECKSUM=yes _rt_verify_jdk 21 "$FAKE_PKG" >/dev/null 2>&1
eq "$?" '0' 'JDK checksum 命中时校验通过'
# 校验和不符：删除坏包并失败
FAKE_SHA=0000000000000000000000000000000000000000000000000000000000000000
printf 'payload\n' >"$FAKE_PKG"
( RUNTIME_VERIFY_STRICT=yes JDK_VERIFY_CHECKSUM=yes _rt_verify_jdk 21 "$FAKE_PKG" ) >/dev/null 2>&1
[[ $? -ne 0 ]] && ok 'JDK checksum 不符时失败' || bad 'JDK checksum 不符却通过'
[[ ! -e $FAKE_PKG ]] && ok 'JDK 坏包被删除' || bad 'JDK 坏包未被删除'
unset -f _rt_fetch_text
RUNTIME_VERIFY_STRICT=yes
NODE_VERIFY_CHECKSUM=yes
JDK_VERIFY_CHECKSUM=no

# ===========================================================================
# 11) JDK 补丁解析 / 缓存命名 / 已装补丁跳过
# ===========================================================================
echo '== 11) JDK 补丁解析与缓存命名 =='
_rt_fetch_text() {
    printf '{"release_name":"jdk-25.0.5.1+2","semver":"25.0.5+100000002.0.LTS"}\n' >"${2:-}"
    return 0
}
eq "$(_rt_jdk_latest_version 25)" '25.0.5.1' 'JDK 补丁解析优先 release_name（保留第四段）'
unset -f _rt_fetch_text

# 上游补丁变化时不能复用旧的 jdk-21.tar.gz；缓存、标记、状态键都带完整补丁。
# 本用例只验证补丁命名机制，与安全基线兜底无关：清掉基线变量，避免 21.0.13 被抬到
# 21.0.13.1（兜底行为由 2c) 单独覆盖）。
JDK_SECURITY_MIN_21=''
JDK_VERIFY_CHECKSUM=no
CURL_SUMS_MODE=good
FIXTURE_TARBALL="$TMP/jdk21patch.tgz"
make_tarball 'jdk-21.0.13' "$FIXTURE_TARBALL" java javac
# 模拟线上问题：缓存里残留了按主版本命名的旧包；不能拿它当新补丁使用。
printf 'stale jdk cache\n' >"$SRC_CACHE_DIR/runtimes/jdk-21.tar.gz"
_rt_jdk_latest_version() { printf '21.0.13'; }
: > "$CURL_HITS"
out=$(runtime_install jdk 21 2>&1); rc=$?
eq "$rc" '0' 'JDK 主版本 + 上游补丁假安装返回 0'
has "$out" '上游最新补丁 21.0.13' '输出解析出的 JDK 补丁'
yes_path 'JDK 缓存使用完整补丁命名' "$SRC_CACHE_DIR/runtimes/jdk-21.0.13.tar.gz"
eq "$(cat "$RUNTIME_PREFIX/jdk/21/.oneghost-version" 2>/dev/null)" '21.0.13' \
    'JDK 版本标记写入完整补丁'
eq "$(runtime_detect jdk)" '21.0.13' 'runtime_detect 读到 JDK 完整补丁'
yes_path 'JDK 状态键带完整补丁' "$STATE_DIR/state/runtime-jdk-21.0.13"
: > "$CURL_HITS"
out=$(runtime_install jdk 21 2>&1); rc=$?
eq "$rc" '0' '同一 JDK 补丁重复安装返回 0'
has "$out" '已是最新补丁' '同一 JDK 补丁重复安装明确跳过'
if [[ ! -s $CURL_HITS ]]; then ok '同一 JDK 补丁未重新下载'; else bad '同一 JDK 补丁触发了下载'; fi
unset -f _rt_jdk_latest_version

# ===========================================================================
# 清理与汇总
# ===========================================================================
rm -rf "$TMP" 2>/dev/null || true
echo '== Node.js 下载 URL 必须用完整补丁版本 =='
# 实测 Rocky 10 aarch64：主版本 24 解析出最新补丁 24.22.3 后，只有 ver 被更新，
# download_ver 仍是 24，于是 URL 拼成 /dist/v24/node-v24-linux-arm64.tar.gz，
# 四个国内镜像 + 官方源全部 404，安装中断。
RT=$(cat "$ROOT/lib/runtime.sh")
has "$RT" 'download_ver=$resolved' 'patch 解析后同步 download_ver'
# 行为验证：完整版本号拼出的 URL 必须能被上游接受（离线只检查形状）
if grep -qE '^NODE_URL_TEMPLATE="v%VER%/node-v%VER%-linux-%ARCH%\.tar\.gz"' "$ROOT/config/runtimes.conf"; then
    ok 'NODE_URL_TEMPLATE 形状正确'
else
    bad 'NODE_URL_TEMPLATE 形状异常'
fi
# 用 runtime_url 实测，而不是手工 sed（sed 的 %VER% 替换容易只换到第一个）
_u=$(. "$ROOT/lib/common.sh" 2>/dev/null; . "$ROOT/lib/runtime.sh" 2>/dev/null; \
     rt_arch() { printf arm64; }; \
     NODE_URL_TEMPLATE='v%VER%/node-v%VER%-linux-%ARCH%.tar.gz'; \
     runtime_url node 24.22.3 https://nodejs.org/dist 2>/dev/null)
has "$_u" 'v24.22.3/node-v24.22.3-linux-arm64.tar.gz' '完整版本拼 URL 正确'

echo '== safe_install 的 skipped 不等于失败 =='
# PHP 配置目标是用户自定义文件时 safe_install 返回 3（正常保护），
# 原实现把它当 [FAIL] 上报，让用户以为安装失败却无从下手。
PHPSRC=$(cat "$ROOT/lib/php.sh")
has "$PHPSRC" '保留用户自定义的' 'PHP 配置被跳过时按 warn 处理'
has "$PHPSRC" 'PHP 托管配置写入失败' '真失败仍报 error'
if grep -q 'PHP 托管配置未能写入' "$ROOT/lib/php.sh"; then
    bad '仍用「未能写入」描述跳过（误导）'
else
    ok '不再把跳过描述成「未能写入」'
fi

echo '== 必须写入的配置被挡住时，消息要给出处理办法 =='
for f in lib/db.sh lib/https.sh lib/vhost.sh; do
    if grep -q '被用户自定义文件挡住' "$ROOT/$f"; then
        ok "$(basename "$f") 区分「被挡住」与「写入失败」"
    else
        bad "$(basename "$f") 未区分 skipped 与失败"
    fi
done

echo '== 下载进度日志不应用 [OK] =='
# 原来「即将尝试」用 log_info（打 [OK]），紧跟一句「下载源不可用」，
# 同一个 URL 看起来既成功又失败。
if grep -qF 'log_info "下载 ${desc}：$url"' "$ROOT/lib/runtime.sh"; then
    bad '尝试下载仍用 log_info（会显示 [OK]）'
else
    ok '尝试下载不再用 log_info'
fi
has "$RT" 'log_raw STEP "下载 ${desc}' '尝试下载用 STEP 级别'

echo '== 架构名映射与上游要求一致 =='
# Adoptium 用 aarch64，Node 用 arm64；写反会 404（实测）
has "$RT" "aarch64|arm64)    printf 'arm64'" 'Node 用 arm64'
has "$RT" "aarch64|arm64)    printf 'aarch64'" 'JDK 用 aarch64'

echo '== Maven ↔ JDK 版本兼容性 =='
# 依据 maven.apache.org/docs/history.html：3.9.x / 3.10.x 要求 Java 8+，
# 4.0.x 要求 Java 17+。本脚本 JDK 选择题 17/21/25 都满足 3.9/3.10。
has "$RT" 'maven_min_java_major' '提供最低 Java 版本判定'
has "$RT" '_rt_java_major' '提供 java 版本归一'
has "$RT" 'runtime_maven_jdk_compat' '提供兼容性判定'
has "$RT" 'runtime_check_maven_java' '安装时检查当前 java'
has "$RT" 'v =~ ^1\.([0-9]+)' '正确处理 1.8.0_xxx 形式'

_c=$( . "$ROOT/lib/common.sh" 2>/dev/null; . "$ROOT/lib/runtime.sh" 2>/dev/null
      printf '%s|' "$(maven_min_java_major 3.9.16)" "$(maven_min_java_major 3.10.2)" \
                     "$(maven_min_java_major 4.0.0)" "$(_rt_java_major 1.8.0_392)" \
                     "$(_rt_java_major 21.0.13)" )
if [[ $_c == '8|8|17|8|21|' ]]; then ok '版本判定实测正确'; else bad "版本判定异常：$_c"; fi

# 兼容 / 不兼容各一例
if ( . "$ROOT/lib/common.sh" 2>/dev/null; . "$ROOT/lib/runtime.sh" 2>/dev/null
     runtime_maven_jdk_compat 3.9.16 21.0.13 ) >/dev/null 2>&1; then
    ok 'Java 21 + Maven 3.9.16 判定兼容'
else
    bad 'Java 21 + Maven 3.9.16 应兼容'
fi
if ( . "$ROOT/lib/common.sh" 2>/dev/null; . "$ROOT/lib/runtime.sh" 2>/dev/null
     runtime_maven_jdk_compat 3.9.16 1.7.0 ) >/dev/null 2>&1; then
    bad 'Java 7 + Maven 3.9.16 应判不兼容'
else
    ok 'Java 7 + Maven 3.9.16 判定不兼容'
fi
has "$(cat "$ROOT/lib/runtime.sh")" 'Maven 会装上，但执行 mvn 时可能失败' '告警说明后果'

trap - EXIT
printf '\n===== 汇总：%d passed, %d failed =====\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
