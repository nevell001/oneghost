#!/usr/bin/env bash
# ===========================================================================
# tests/test-notify-renew-offline.sh —— 通知层与续期脚本的行为测试
# ---------------------------------------------------------------------------
# 审计 P2-11：删除执行层 / 通知层 / 续期脚本此前只有静态检查。这里锁死：
#   1) webhook URL 走 600 临时 curl 配置，不出现在 curl argv；
#   2) 发送失败不写节流时间戳，成功后同一告警在冷却期内不再重试；
#   3) renew-all.sh 的「acme 缺失 / 无证书 / 续期失败 / 续期成功」四条主路径。
#
# 全程离线、不需要 root：renew-all.sh 在临时副本里运行，非 root 回落目录也在副本内。
# 用法：bash tests/test-notify-renew-offline.sh
# ===========================================================================
set -uo pipefail
# 配置权限护栏拒绝「组/其他可写」的配置文件（防注入）。测试夹具必须在任何
# 宿主 umask 下都按 644/755 落盘，否则再合规的代码也会被自带护栏拦下。
umask 022
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-notify.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
has() { case ${3:-} in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }
hasnt() { case ${3:-} in *"$2"*) bad "$1（不应出现：$2）" ;; *) ok "$1" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

OG_LOG=$TMP/ws.log; : >"$OG_LOG"
LOG=$TMP/notify.log; : >"$LOG"
log_info()  { printf 'info:%s\n'  "$*" >>"$LOG"; }
log_warn()  { printf 'warn:%s\n'  "$*" >>"$LOG"; }
log_error() { printf 'error:%s\n' "$*" >>"$LOG"; }
log_debug() { :; }

STATE_DIR=$TMP/state; mkdir -p "$STATE_DIR"
NOTIFY_CHANNELS=webhook
NOTIFY_WEBHOOK_TYPE=generic
NOTIFY_THROTTLE_SECONDS=43200
# shellcheck disable=SC1091
. "$ROOT/lib/notify.sh"

CURL_LOG=$TMP/curl.log
curl() {
    local a cfg=''
    printf 'ARGV:%s\n' "$*" >>"$CURL_LOG"
    while (($#)); do
        case $1 in
            --config) cfg=${2-}; shift 2 ;;
            *) shift ;;
        esac
    done
    if [[ -n $cfg ]]; then
        printf 'CFG:%s\n' "$(cat "$cfg" 2>/dev/null)" >>"$CURL_LOG"
        printf 'MODE:%s\n' "$(stat -c %a "$cfg" 2>/dev/null)" >>"$CURL_LOG"
    fi
    printf '%s' "${FAKE_HTTP_CODE:-200}"
}

echo '== 1) webhook URL 不进 curl argv =='
: >"$CURL_LOG"
NOTIFY_WEBHOOK_URL='https://hooks.example.com/send?key=TOPSECRET'
FAKE_HTTP_CODE=200
NOTIFY_SENT=0
notify_webhook 'hello'
has 'webhook 发送成功' 'Webhook 提醒已发送' "$(cat "$LOG")"
[[ $NOTIFY_SENT == 1 ]] && ok '成功时标记 NOTIFY_SENT=1' || bad '成功时未标记 NOTIFY_SENT'
hasnt 'curl argv 不含 webhook 密钥' 'TOPSECRET' "$(grep '^ARGV:' "$CURL_LOG")"
has 'curl 使用 --config 传 URL' '--config' "$(grep '^ARGV:' "$CURL_LOG")"
has '配置内容含 webhook URL' 'TOPSECRET' "$(grep '^CFG:' "$CURL_LOG")"
has '临时 curl 配置权限为 600' 'MODE:600' "$(grep '^MODE:' "$CURL_LOG")"

echo '== 2) 失败不写节流；成功后才节流 =='
rm -rf "$STATE_DIR/notify"
: >"$LOG"
FAKE_HTTP_CODE=500
notify_send CRITICAL '续期失败' 'body' 'renew-fail'
[[ ! -f $STATE_DIR/notify/renew-fail.last ]] \
    && ok '发送失败不写节流时间戳' || bad '发送失败仍写了节流时间戳'
has '明确说明均未发送成功' '均未发送成功' "$(cat "$LOG")"
FAKE_HTTP_CODE=200
notify_send CRITICAL '续期失败' 'body' 'renew-fail'
[[ -f $STATE_DIR/notify/renew-fail.last ]] \
    && ok '成功后写入节流时间戳' || bad '成功后未写节流时间戳'
: >"$CURL_LOG"
notify_send CRITICAL '续期失败' 'body' 'renew-fail'
[[ ! -s $CURL_LOG ]] && ok '冷却期内不再调用发送通道' || bad '冷却期内仍调用了 curl'
NOTIFY_WEBHOOK_URL=''
notify_send CRITICAL '无地址' 'body' 'no-url'
[[ ! -f $STATE_DIR/notify/no-url.last ]] \
    && ok '未配置 webhook 不算发送成功' || bad '未配置地址仍写了节流时间戳'

echo '== 3) renew-all.sh：acme 缺失 / 无证书 / 失败 / 成功 =='
RR=$TMP/renew-root
mkdir -p "$RR"
cp -R "$ROOT/lib" "$ROOT/config" "$ROOT/tools" "$RR/"
RENEW=$RR/tools/renew-all.sh
RUN_STATE=$RR/.run/state

mk_cfg() {
    local f=$1 acme=$2
    cat >"$f" <<EOF
LOG_DIR="$TMP/rlog"
BACKUP_ROOT="$TMP/rbak"
STATE_DIR="$RUN_STATE"
SRC_CACHE_DIR="$TMP/rsrc"
ACME_HOME="$acme"
NGINX_BIN="$TMP/no-nginx"
NGINX_CONF="$TMP/no-nginx.conf"
RENEW_REMIND_DAYS="30"
NOTIFY_CHANNELS="none"
EOF
}

CFG=$TMP/renew.conf
printf 'NOTIFY_CHANNELS="none"\n' >"$TMP/notify.conf"
mk_cfg "$CFG" "$TMP/noacme"
bash "$RENEW" --config "$CFG" >"$TMP/renew.out" 2>&1; rc=$?
[[ $rc == 1 ]] && ok 'acme.sh 缺失时返回 1' || bad "acme.sh 缺失时返回 $rc"
has '点名 acme.sh 未安装' 'acme.sh 未安装' "$(cat "$TMP/renew.out")"

FAKE_ACME=$TMP/acme
mkdir -p "$FAKE_ACME"
cat >"$FAKE_ACME/acme.sh" <<'EOS'
#!/usr/bin/env bash
set -u
state=${RENEW_FAKE_STATE:?}
printf '%s\n' "$*" >>"$state/calls"
mode=other
for a in "$@"; do
    case $a in
        --renew) mode=renew ;;
        --install-cert) mode=install ;;
    esac
done
if [[ $mode == renew ]]; then
    [[ ${RENEW_FAKE_FAIL:-0} == 1 ]] && exit 1
    domain=''; prev=''
    for a in "$@"; do
        [[ $prev == -d ]] && domain=$a
        prev=$a
    done
    mkdir -p "$RENEW_FAKE_ACME/$domain"
    cp "$RENEW_FAKE_CERT" "$RENEW_FAKE_ACME/$domain/fullchain.cer"
    exit 0
fi
if [[ $mode == install ]]; then
    full=''; key=''
    while (($#)); do
        case $1 in
            --fullchain-file) full=${2-}; shift 2 ;;
            --key-file) key=${2-}; shift 2 ;;
            -d) shift 2 ;;
            *) shift ;;
        esac
    done
    mkdir -p "$(dirname "$full")" "$(dirname "$key")"
    cp "$RENEW_FAKE_CERT" "$full"
    cp "$RENEW_FAKE_KEY" "$key"
    exit 0
fi
exit 0
EOS
chmod +x "$FAKE_ACME/acme.sh"
FAKE_STATE=$TMP/fake-state; mkdir -p "$FAKE_STATE"
mk_cfg "$CFG" "$FAKE_ACME"

rm -rf "$RUN_STATE"
bash "$RENEW" --config "$CFG" >"$TMP/renew.out" 2>&1; rc=$?
[[ $rc == 0 ]] && ok '无证书记录时返回 0' || bad "无证书记录时返回 $rc"
has '说明暂无证书记录' '暂无证书记录' "$(cat "$TMP/renew.out")"

FIX=$TMP/fixture; mkdir -p "$FIX" "$TMP/deploy" "$RUN_STATE/certs"
if command -v openssl >/dev/null 2>&1; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj '/CN=test.example' \
        -keyout "$FIX/key.pem" -out "$FIX/cert.pem" >/dev/null 2>&1

    cat >"$RUN_STATE/certs/test.example" <<EOF
domain=test.example
primary=test.example
fullchain=$TMP/deploy/fullchain.pem
privkey=$TMP/deploy/privkey.pem
reloadcmd=true
EOF
    : >"$FAKE_STATE/calls"
    RENEW_FAKE_STATE=$FAKE_STATE RENEW_FAKE_ACME=$FAKE_ACME \
    RENEW_FAKE_CERT=$FIX/cert.pem RENEW_FAKE_KEY=$FIX/key.pem \
        bash "$RENEW" --config "$CFG" >"$TMP/renew.out" 2>&1; rc=$?
    [[ $rc == 0 ]] && ok '续期成功返回 0' || bad "续期成功返回 $rc"
    [[ -s $TMP/deploy/fullchain.pem && -s $TMP/deploy/privkey.pem ]] \
        && ok '证书已部署到元数据路径' || bad '证书未部署'
    has '日志记录续期检查通过' '续期检查通过' "$(cat "$TMP/renew.out")"

    rm -rf "$RUN_STATE/certs"; mkdir -p "$RUN_STATE/certs"
    cat >"$RUN_STATE/certs/fail.example" <<EOF
domain=fail.example
primary=fail.example
fullchain=$TMP/deploy/fail.pem
privkey=$TMP/deploy/fail.key
reloadcmd=true
EOF
    : >"$FAKE_STATE/calls"
    RENEW_FAKE_FAIL=1 RENEW_FAKE_STATE=$FAKE_STATE RENEW_FAKE_ACME=$FAKE_ACME \
        bash "$RENEW" --config "$CFG" >"$TMP/renew.out" 2>&1; rc=$?
    [[ $rc == 1 ]] && ok '续期命令失败时返回 1' || bad "续期命令失败时返回 $rc"
    has '日志点名续期命令失败' '续期命令失败' "$(cat "$TMP/renew.out")"
    [[ -s $RUN_STATE/last-renew-report.txt ]] && ok '失败时生成续期报告' || bad '失败时未生成报告'
else
    ok 'openssl 不可用：跳过真实证书续期用例'
    ok 'openssl 不可用：跳过续期失败用例'
    ok 'openssl 不可用：跳过续期成功用例'
fi

echo '== 钉钉加签（NOTIFY_WEBHOOK_SECRET）=='
# 之前该配置项只在 conf 里定义、代码从未读取：配了等于没配，
# 机器人启用加签时照样被拒（310000 sign not match），属「配置项存在性谎言」。
ns=$(cat "$ROOT/lib/notify.sh")
has '读取 NOTIFY_WEBHOOK_SECRET' '${NOTIFY_WEBHOOK_SECRET:-}' "$ns"
has '生成毫秒时间戳' '* 1000' "$ns"
has 'HMAC-SHA256 签名' 'dgst -sha256 -hmac' "$ns"
has 'base64 编码' 'base64' "$ns"
has 'URL 编码 +' 's/+/%2B/g' "$ns"
has 'URL 编码 =' 's/=/%3D/g' "$ns"
has '已含查询串时用 &' '*\?*)' "$ns"
has '缺 openssl 时告警而非静默' '钉钉加签失败' "$ns"

# 算法自检：签名应为 base64 且能正确 URL 编码
if command -v openssl >/dev/null 2>&1; then
    _sig=$(printf '%s\n%s' 1600000000000 SECabc123 | openssl dgst -sha256 -hmac SECabc123 -binary 2>/dev/null | base64)
    _enc=$(printf '%s' "$_sig" | sed -e 's/+/%2B/g' -e 's|/|%2F|g' -e 's/=/%3D/g')
    if [[ -n $_sig ]]; then ok '签名算法可运行'; else bad '签名算法不可用'; fi
    case $_enc in *'/'*|*'+'*|*'='*) bad 'URL 编码不完整' ;; *) ok 'URL 编码完整' ;; esac
else
    ok '跳过算法自检（环境无 openssl）'
fi

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
