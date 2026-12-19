#!/usr/bin/env bash
# ===========================================================================
# tests/test-mirror-speed-offline.sh
# ---------------------------------------------------------------------------
# 离线回归：镜像择优按实测速度排序
#   1) 只「能连上」但很慢的镜像，不能把更快的候选挤掉（线上 remi 事故）；
#   2) 官方上游也参与比较，所有镜像都慢时选官方并报出实测速度；
#   3) 慢源给出可操作的提示，快源不提示；
#   4) --mirror-check 输出实测速度列；
#   5) remi 源改写后做真实下载测速，明显偏慢时给出建议。
#
# 全程不联网：curl 用桩替代，只按 URL 返回预设耗时。
# 用法：bash tests/test-mirror-speed-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-speed.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# 宿主机是 arm64、线上部署机是 x86_64：架构相关路径一律按 x86_64 断言
uname() { printf 'x86_64\n'; }

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望：${2:-}，实际：${1:-}）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
hasnt(){ case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }
no_path() { if [[ -e $2 ]]; then bad "$1（存在：$2）"; else ok "$1"; fi; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/mirror.sh"

OG_LOG=$TMP/ws.log
: >"$OG_LOG"
log_info()  { printf 'info:%s\n'  "$*" >>"$OG_LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$OG_LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$OG_LOG"; }
log_debug() { :; }
# state_get 读的是真实状态目录：测试里直接给空执行体
state_get() { printf ''; }

echo '== 1) mirror_speed_bps 换算 =='
eq "$(mirror_speed_bps 0.5 524288)" '1048576' '512KB / 0.5s = 1MB/s'
eq "$(mirror_speed_bps 0)" '0' '耗时为 0 不除零'
eq "$(mirror_speed_bps '')" '0' '空耗时返回 0'

echo '== 2) 择优按实测速度，而不是「谁先能连上」 =='
# curl 桩：按 URL 里出现的域名返回预设 time_total，用于模拟「连得上但很慢」
CURL_STUB=$TMP/stub
mkdir -p "$CURL_STUB"
cat >"$CURL_STUB/curl" <<'STUB'
#!/bin/sh
url=''
for a in "$@"; do case $a in http://*|https://*) url=$a ;; esac; done
case $url in
    *slow.example*) printf '5.000000'; exit 0 ;;
    *fast.example*) printf '0.200000'; exit 0 ;;
    *down.example*) exit 28 ;;
    *)              printf '0.300000'; exit 0 ;;
esac
STUB
chmod +x "$CURL_STUB/curl"
PATH="$CURL_STUB:$PATH"

MIRROR_PROFILE=cn
MIRROR_MEASURE_SPEED=yes
MIRROR_WARN_SPEED=81920
MIRROR_PROBE_ENABLED=no          # 探活交给测速结果体现，避免额外分支
MIRROR_PROBE_CACHE=()
MIRROR_CHOSEN=()
mirror_register remi_base \
    'https://slow.example/remi/ https://fast.example/remi/ https://down.example/remi/' \
    'https://rpms.remirepo.net/' \
    'enterprise/%MAJOR%/php84/%ARCH%/repodata/repomd.xml'
got=$(mirror_pick remi_base 'MAJOR=9' 'ARCH=x86_64' 2>/dev/null)
eq "$got" 'https://fast.example/remi/' '跳过慢镜像，选最快的那个'
has "$(cat "$OG_LOG")" '镜像择优（remi_base）' '记录择优结果'
has "$(cat "$OG_LOG")" 'KB/s' '记录实测速度'

echo '== 3) 镜像全慢时官方也要参与比较 =='
: >"$OG_LOG"
MIRROR_PROBE_CACHE=()
mirror_register remi_base \
    'https://slow.example/remi/' 'https://rpms.remirepo.net/' \
    'enterprise/%MAJOR%/php84/%ARCH%/repodata/repomd.xml'
got=$(mirror_pick remi_base 'MAJOR=9' 'ARCH=x86_64' 2>/dev/null)
# 桩里官方地址回 0.3s，比 slow.example 的 5s 快：必须选官方而不是「镜像优先、不看速度」
eq "$got" 'https://rpms.remirepo.net/' '官方更快时选官方'
has "$(cat "$OG_LOG")" 'pms.remirepo.net' '日志里能看出最终来源'

echo '== 4) 慢源给出可操作提示，快源不提示 =='
: >"$OG_LOG"
MIRROR_CHOSEN=()
mirror_probe_url() { return 0; }
mirror_log_speed '镜像择优（remi_base）' 'https://slow.example/remi/' '80'
has "$(cat "$OG_LOG")" '偏慢' '慢源提示偏慢'
has "$(cat "$OG_LOG")" 'mirrors.conf' '提示可调整候选顺序'
: >"$OG_LOG"
mirror_log_speed '镜像择优（remi_base）' 'https://fast.example/remi/' '0.5'
hasnt "$(cat "$OG_LOG")" '偏慢' '快源不提示偏慢'

echo '== 5) --mirror-check 输出实测速度列 =='
# 记录 curl 实际请求的 URL，确认 remi 的测速探针落在 php84 仓库上
REQ_LOG=$TMP/curl-urls.log
cat >"$CURL_STUB/curl" <<STUB
#!/bin/sh
url=''
for a in "\$@"; do case \$a in http://*|https://*) url=\$a ;; esac; done
printf '%s\n' "\$url" >>"$REQ_LOG"
case \$url in
    *safe/*) printf '5.000000'; exit 0 ;;
    *)       printf '0.300000'; exit 0 ;;
esac
STUB
chmod +x "$CURL_STUB/curl"
MIRROR_PROBE_CACHE=()
: >"$REQ_LOG"
: >"$OG_LOG"
MIRROR_URLS[remi_base]='https://fast.example/remi/ https://slow.example/remi/'
MIRROR_OFFICIAL[remi_base]='https://rpms.remirepo.net/'
MIRROR_PROBE[remi_base]='enterprise/%MAJOR%/php84/%ARCH%/repodata/repomd.xml'
OS_FAMILY=rhel
OS_MAJOR=9
mirror_probe_url() { return 0; }
out=$(mirror_check 2>&1)
has "$out" 'KB/s' '列出实测速度'
has "$out" 'fast.example' '列出镜像候选'
has "$(cat "$REQ_LOG")" "enterprise/9/php84/x86_64/repodata/repomd.xml" '按约定路径测速（变量已替换）'
has "$out" 'remi_base' '列出 remi 候选'

echo '== 5b) 候选里重复的官方地址只列一次 =='
# remi_base 的候选表把官方地址也写了进去，mirror_raw_candidates 还会再追加一次兜底：
# 旧输出会把 https://rpms.remirepo.net/ 列两遍（线上 --mirror-check 实测就是这样）。
: >"$REQ_LOG"
MIRROR_PROBE_CACHE=()
MIRROR_URLS[remi_base]='https://fast.example/remi/ https://rpms.remirepo.net/'
MIRROR_OFFICIAL[remi_base]='https://rpms.remirepo.net/'
MIRROR_PROBE[remi_base]='enterprise/%MAJOR%/php84/%ARCH%/repodata/repomd.xml'
out=$(mirror_check 2>&1)
eq "$(grep -c 'rpms.remirepo.net' <<<"$out")" '1' '官方地址只出现一次'
eq "$(grep -c 'fast.example' <<<"$out")" '1' '镜像候选各出现一次'

echo '== 6) remi 改写后做真实下载测速 =='
# shellcheck disable=SC1091
. "$ROOT/lib/php.sh"
OS_MAJOR=9
# remi 测速走真实的 curl：桩 curl 里 *slow.example* → 5s（约 100KB/s，不算慢），
# *safe/* → 5s；这里改用另一个桩，只把 safe 仓库模拟成龟速，PHP 仓库正常。
cat >"$CURL_STUB/curl" <<STUB
#!/bin/sh
url=''
for a in "\$@"; do case \$a in http://*|https://*) url=\$a ;; esac; done
case \$url in
    *php84*|*/safe/*) printf '80.000000'; exit 0 ;;
    *)                printf '0.200000'; exit 0 ;;
esac
STUB
chmod +x "$CURL_STUB/curl"
: >"$OG_LOG"
php_remi_speed_check 'https://slow.example/remi/' '8.4'
has "$(cat "$OG_LOG")" 'remi 源下载偏慢' '识别出 remi 源偏慢'
has "$(cat "$OG_LOG")" 'dnf.conf' '给出 dnf 超时/限速建议'
: >"$OG_LOG"
cat >"$CURL_STUB/curl" <<STUB
#!/bin/sh
printf '0.200000'
STUB
chmod +x "$CURL_STUB/curl"
: >"$OG_LOG"
php_remi_speed_check 'https://fast.example/remi/' '8.4'
hasnt "$(cat "$OG_LOG")" 'remi 源下载偏慢' '快源不告警'

echo '== 7) 关掉测速仍能工作（回到首个可达） =='
: >"$OG_LOG"
MIRROR_MEASURE_SPEED=no
MIRROR_PROBE_CACHE=()
MIRROR_PROBE_ENABLED=no
mirror_register remi_base 'https://slow.example/remi/' 'https://rpms.remirepo.net/' ''
got=$(mirror_pick remi_base 2>/dev/null)
eq "$got" 'https://slow.example/remi/' '不测速时沿用原行为'

echo '== 8) 源文件原子写入与登记表 =='
STATE_DIR=$TMP/mirror-state
OG_BACKUP_DIR=$TMP/mirror-backup
mkdir -p "$STATE_DIR" "$OG_BACKUP_DIR"
repo=$TMP/oneghost-test.list
printf 'deb https://deb.debian.org/debian bookworm main\n' >"$repo"
chmod 0640 "$repo"
mirror_rewrite_repo_file "$repo" 'https://deb.debian.org/debian' 'https://mirrors.aliyun.com/debian'
has "$(cat "$repo")" 'https://mirrors.aliyun.com/debian' '仓库前缀已替换为镜像'
[[ -f "$repo.oneghost-orig" ]] && ok '保留 .oneghost-orig' || bad '未保留原始文件'
eq "$(stat -c '%a' "$repo")" '640' '原子替换后保留权限位'
reg=$(mirror_registry_file)
[[ -f $reg ]] && grep -qxF "$repo.oneghost-orig" "$reg" \
    && ok '登记表记录被改写的源文件' || bad '登记表未记录源文件'
# dry-run 不得改写源文件
printf 'deb https://deb.debian.org/debian bookworm main\n' >"$repo"
DRY_RUN=1
mirror_rewrite_repo_file "$repo" 'https://deb.debian.org/debian' 'https://mirrors.aliyun.com/debian'
DRY_RUN=0
hasnt "$(cat "$repo")" 'mirrors.aliyun.com' 'dry-run 不改写源文件'
grep -qF 'cat "${tmp}.2" > "$f"' "$ROOT/lib/mirror.sh" \
    && bad '仍存在非原子 cat > 写入' || ok '源文件写入已改为原子替换'
grep -qF 'done < "$reg"' "$ROOT/lib/mirror.sh" \
    && ok '恢复只遍历登记表' || bad '恢复仍在扫描 glob'

echo '== 9) remi_base 的 speed probe 占位符必须由调用方传值 =='
# 模板里 enterprise/%MAJOR%/php84/%ARCH%/... 的占位只有 mirror_tpl 收到
# KEY=VALUE 才会被替换。生产调用不带它们时探测 URL 带字面量 %MAJOR%，
# 所有候选 HEAD 失败 → 候选空 → 静默回落官方 rpms.remirepo.net（真机踩坑）。
has "$(cat "$ROOT/lib/php.sh")" 'mirror_pick remi_base \' 'remi_base 择优带占位参数'
has "$(cat "$ROOT/lib/php.sh")" '"MAJOR=$(os_el_major' '传 MAJOR'
has "$(cat "$ROOT/lib/php.sh")" '"ARCH=$(uname -m)"' '传 ARCH'
: >"$OG_LOG"
MIRROR_CHOSEN=()
MIRROR_PROBE_ENABLED=yes
MIRROR_MEASURE_SPEED=no
mirror_probe_url() { return 1; }
mirror_register remi_base 'https://slow.example/remi/' 'https://rpms.remirepo.net/' 'enterprise/%MAJOR%/php84/%ARCH%/repodata/repomd.xml'
got=$(mirror_pick remi_base 'MAJOR=9' 'ARCH=x86_64' 2>/dev/null)
eq "$got" 'https://rpms.remirepo.net/' '无候选回官方'
has "$(cat "$OG_LOG")" '未找到可达的国内镜像候选' '无候选有 warn 不静默'
unset -f mirror_probe_url

echo '== 10) mirror_verify_repos 失败时打印 dnf 错误尾巴 =='
PKG_MGR=dnf
dnf() { printf 'Remi Modular error: Empty mirrorlist and no basepath specified!\n'; return 1; }
: >"$OG_LOG"
rc=0; mirror_verify_repos 0 || rc=$?
eq "$rc" '1' 'verify 失败返回 1'
has "$(cat "$OG_LOG")" 'Empty mirrorlist' 'verify 失败时输出 dnf 错误尾行'
has "$(cat "$OG_LOG")" '镜像源刷新索引失败' '仍有笼统提示'
unset -f dnf

echo '== 11) 镜像表全局加载 + 空镜像前缀不得写坏 repo 文件 =='
grep -qF 'mirror_load_table' "$ROOT/oneghost" \
    && ok '入口在模块加载后初始化镜像 URL 表（upgrade 也走得到）' \
    || bad 'oneghost 未初始化 mirror_load_table'
grep -qF 'upgrade|db-upgrade|db-downgrade)' "$ROOT/oneghost" \
    && ok 'upgrade / db-upgrade 也会 mirror_init 解析档位' \
    || bad 'upgrade 路径未 mirror_init（auto 档位 / --mirror 持久化失效）'
: >"$OG_LOG"
rr=$TMP/remi-empty-mir.repo
printf 'baseurl=https://rpms.remirepo.net/enterprise/10/modular/aarch64/\n' >"$rr"
rc=0; mirror_rewrite_repo_file "$rr" 'https://rpms.remirepo.net/' '' || rc=$?
eq "$rc" '1' '空镜像前缀返回 1'
has "$(cat "$rr")" 'https://rpms.remirepo.net/enterprise/10/modular/aarch64/' '文件保持官方 URL 未被清空'
has "$(cat "$OG_LOG")" '镜像地址为空' '空镜像前缀有明确告警'

echo
printf 'mirror-speed: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
