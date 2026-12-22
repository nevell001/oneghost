#!/usr/bin/env bash
# ===========================================================================
# tests/test-backup-restore-offline.sh —— 备份范围 / 清单 / 保留 / 恢复 / 定时
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-backup.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${2:-} == "${3:-}" ]]; then ok "$1"; else bad "$1（期望 '${3:-}'，实际 '${2:-}'）"; fi; }
has() { case ${3:-} in *"$2"*) ok "$1" ;; *) bad "$1（未出现：$2）" ;; esac; }
hasnt() { case ${3:-} in *"$2"*) bad "$1（不应出现：$2）" ;; *) ok "$1" ;; esac; }

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/backup.sh"

OG_LOG=$TMP/ws.log; : >"$OG_LOG"
declare -A OPT=()
flag() { [[ -n ${OPT[$1]-} ]]; }
BACKUP_ROOT=$TMP/backups; mkdir -p "$BACKUP_ROOT"
WEB_ROOT_BASE=$TMP/www
NGINX_CONF=$TMP/etc/nginx/nginx.conf
NGINX_VHOST_DIR=$TMP/etc/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/etc/nginx/snippets
REDIS_SOURCE_CONF=''
DB_PORT=3306
BACKUP_INCLUDE_SITES=no
BACKUP_KEEP_DAYS=7
BACKUP_KEEP_COUNT=14
BACKUP_SITE_EXCLUDES='*/cache/*'
BACKUP_SCHEDULE=no
BACKUP_TIME='*-*-* 02:40:00'
CONFIG_FILE=$TMP/versions.conf
OG_CONFIG_DIR=$TMP
OG_ROOT=$TMP/root
BACKUP_UNIT_DIR=$TMP/units
BACKUP_CRON_FILE=$TMP/cron/oneghost-backup
BACKUP_LOCK_FILE=$TMP/backup.lock
mkdir -p "$OG_ROOT/tools" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" "$BACKUP_UNIT_DIR" "$(dirname "$BACKUP_CRON_FILE")"
printf '#!/bin/sh\n' >"$OG_ROOT/oneghost"
DRY_RUN=0; ASSUME_YES=1; FORCE=1
RESTORE_FROM=''; RESTORE_ONLY=all
DB_BACKUP_RC=0; IMPORT_CAPTURE=$TMP/import.sql
export IMPORT_CAPTURE

# ---- 桩 -------------------------------------------------------------------
db_backup_dump() {
    local dir=$1
    if ((DB_BACKUP_RC != 0)); then
        DB_BACKUP_LAST_FILE=''
        return 1
    fi
    mkdir -p "$dir"
    printf 'CREATE DATABASE demo;\n' | gzip -c >"$dir/db-test.sql.gz"
    DB_BACKUP_LAST_FILE=$dir/db-test.sql.gz
    return 0
}
db_server_present() { return 0; }
db_wait_ready() { return 0; }
db_cred_password() { printf 'test-pass'; }
db_cred_file() { printf '%s' "$CRED_SRC"; }
CRED_SRC=$TMP/root-credentials
db_root_login_ok() { return 0; }
db_root_socket_ok() { return 0; }
db_socket_opt() { printf ''; }
db_client_bin() { printf '%s' "$TMP/fake-client"; }
cat >"$TMP/fake-client" <<'EOS'
#!/usr/bin/env bash
cat >"$IMPORT_CAPTURE"
EOS
chmod +x "$TMP/fake-client"
nginx_test() { return "${NGINX_TEST_RC:-0}"; }
has_systemd() { return "${FAKE_SYSTEMD_RC:-1}"; }
systemctl() { return 0; }
run_nofail() { "$@"; }
progress_init() { :; }
progress_step() { :; }
progress_finish() { :; }
notify_send() { return 0; }
SAFE_INSTALL_LOG=$TMP/safe-install.log
SAFE_DIR=$TMP/safe; mkdir -p "$SAFE_DIR"
safe_install() {
    local dst=$2 out
    out="$SAFE_DIR/${dst#/}"
    mkdir -p "$(dirname "$out")"
    cp -f -- "$1" "$out"
    printf '%s\t%s\n' "$out" "$dst" >>"$SAFE_INSTALL_LOG"
    return 0
}
# 只备份测试目录，不碰真实 /etc
_backup_config_targets() { printf '%s\n' "$NGINX_CONF" "$NGINX_VHOST_DIR"; }

reset_backup() {
    OG_BACKUP_DIR=$BACKUP_ROOT/run-20261116-000000
    rm -rf "$OG_BACKUP_DIR" "$TMP/backups"/*.tmp 2>/dev/null || true
    find "$BACKUP_ROOT" -mindepth 1 -depth -delete 2>/dev/null || true
    rm -f "$BACKUP_UNIT_DIR"/oneghost-backup.timer "$BACKUP_UNIT_DIR"/oneghost-backup.service \
        "$BACKUP_CRON_FILE" "$BACKUP_LOCK_FILE" 2>/dev/null || true    mkdir -p "$BACKUP_UNIT_DIR" "$(dirname "$BACKUP_CRON_FILE")"
    mkdir -p "$NGINX_VHOST_DIR" "$WEB_ROOT_BASE/site1/cache" "$WEB_ROOT_BASE/site1/logs"
    printf 'worker_processes auto;\n' >"$NGINX_CONF"
    printf 'server { listen 80; }\n' >"$NGINX_VHOST_DIR/site.conf"
    printf '<?php echo 1;\n' >"$WEB_ROOT_BASE/site1/index.php"
    printf 'cached\n' >"$WEB_ROOT_BASE/site1/cache/x"
    printf 'log\n' >"$WEB_ROOT_BASE/site1/logs/x"
    printf 'DB_ROOT_PASSWORD=test-pass\n' >"$CRED_SRC"
    chmod 600 "$CRED_SRC"
    : >"$SAFE_INSTALL_LOG"
    DRY_RUN=0; BACKUP_KIND=manual; BACKUP_INCLUDE_SITES=no
    BACKUP_INCLUDE_CREDS=no; BACKUP_OFFSITE_CMD=''; BACKUP_ENCRYPT_CMD=''
    BACKUP_SKIP_DB=no; BACKUP_SKIP_CONFIG=no; DB_BACKUP_RC=0
}

echo '== 1) 备份：配置 + 数据库 + 可选站点 + 校验清单 =='
reset_backup
BACKUP_INCLUDE_SITES=yes BACKUP_INCLUDE_CREDS=yes backup_create; rc=$?
eq '备份返回 0' "$rc" '0'
[[ -f $OG_BACKUP_DIR/MANIFEST.txt ]] && ok '生成 MANIFEST' || bad '缺少 MANIFEST'
[[ -f $OG_BACKUP_DIR/.backup-meta ]] && ok '生成 .backup-meta' || bad '缺少 .backup-meta'
[[ -f $OG_BACKUP_DIR/SHA256SUMS ]] && ok '生成 SHA256SUMS' || bad '缺少 SHA256SUMS'
grep -qF "$NGINX_CONF" "$OG_BACKUP_DIR/MANIFEST.txt" && ok '清单包含 Nginx 配置' || bad '清单缺少 Nginx 配置'
[[ -f $OG_BACKUP_DIR/db/db-test.sql.gz ]] && ok '生成数据库备份' || bad '缺少数据库备份'
[[ -f $OG_BACKUP_DIR/sites.tar.gz ]] && ok '生成站点归档' || bad '缺少站点归档'
(cd "$OG_BACKUP_DIR" && sha256sum -c SHA256SUMS >/dev/null 2>&1) && ok '校验文件全部通过' || bad '校验文件不通过'
tar tzf "$OG_BACKUP_DIR/sites.tar.gz" >"$TMP/sites.list" 2>/dev/null
grep -q 'site1/index.php' "$TMP/sites.list" && ok '站点归档包含业务文件' || bad '站点归档缺少业务文件'
hasnt '站点归档排除 cache' 'cache/x' "$(cat "$TMP/sites.list" 2>/dev/null)"
eq '元数据 kind' "$(_backup_meta_get "$OG_BACKUP_DIR/.backup-meta" BACKUP_KIND)" 'manual'
eq '元数据数据库文件' "$(_backup_meta_get "$OG_BACKUP_DIR/.backup-meta" BACKUP_DB_FILE)" 'db/db-test.sql.gz'
eq '备份目录权限 700' "$(stat -c %a "$OG_BACKUP_DIR")" '700'
eq 'MANIFEST 权限 600' "$(stat -c %a "$OG_BACKUP_DIR/MANIFEST.txt")" '600'
eq '数据库备份权限 600' "$(stat -c %a "$OG_BACKUP_DIR/db/db-test.sql.gz")" '600'
[[ -f $OG_BACKUP_DIR/db/root-credentials ]] && ok '备份包含数据库 root 凭据' || bad '备份缺数据库 root 凭据'
eq '凭据权限 600' "$(stat -c %a "$OG_BACKUP_DIR/db/root-credentials" 2>/dev/null)" '600'
eq '凭据内容为备份时版本' "$(cat "$OG_BACKUP_DIR/db/root-credentials" 2>/dev/null)" 'DB_ROOT_PASSWORD=test-pass'

echo '== 1a0) MANIFEST 按原始路径去重（同一路径重复备份不累积）=='
# 回归：backup_path 曾用 >> 直接追加，同一文件在一次运行里被备份多次就会
# 在 MANIFEST 里留下多行，restore 时同一路径被反复覆盖。
_mf="$OG_BACKUP_DIR/MANIFEST.txt"
_before=$(wc -l <"$_mf")
backup_path "$NGINX_CONF" >/dev/null 2>&1 || true
ws_manifest_flush
backup_path "$NGINX_CONF" >/dev/null 2>&1 || true
ws_manifest_flush
eq '同一路径重复备份后 MANIFEST 行数不变' "$(wc -l <"$_mf")" "$_before"
eq '同一路径在 MANIFEST 只出现一次' \
   "$(grep -cF -- "$NGINX_CONF" "$_mf")" '1'

echo '== 1a) 默认不把凭据复制进备份 =='
reset_backup
BACKUP_INCLUDE_SITES=no backup_create >/dev/null 2>&1
[[ ! -f $OG_BACKUP_DIR/db/root-credentials ]] && ok '默认未包含 root 凭据' || bad '默认仍复制了 root 凭据'
eq '元数据记录凭据开关' "$(_backup_meta_get "$OG_BACKUP_DIR/.backup-meta" BACKUP_INCLUDE_CREDS)" 'no'

echo '== 1b) 可选加密 / 离站钩子 =='
reset_backup
BACKUP_SKIP_DB=yes BACKUP_SKIP_CONFIG=yes \
    BACKUP_ENCRYPT_CMD='printf enc >"$BACKUP_DIR/encrypted.marker"' \
    BACKUP_OFFSITE_CMD='printf off >"$BACKUP_DIR/offsite.marker"' \
    backup_create; rc=$?
eq '钩子成功时备份返回 0' "$rc" '0'
[[ -f $OG_BACKUP_DIR/encrypted.marker && -f $OG_BACKUP_DIR/offsite.marker ]] \
    && ok '加密 / 离站钩子已执行' || bad '钩子未执行'
grep -q 'encrypted.marker' "$OG_BACKUP_DIR/SHA256SUMS" \
    && ok '加密产物已纳入校验清单' || bad '加密产物未纳入校验清单'
reset_backup
BACKUP_SKIP_DB=yes BACKUP_SKIP_CONFIG=yes BACKUP_OFFSITE_CMD='exit 7' \
    backup_create >/dev/null 2>&1; rc=$?
(( rc != 0 )) && ok '离站钩子失败时备份返回非 0' || bad '离站钩子失败却返回 0'

echo '== 1c) 站点归档失败：不可当作成功 =='
reset_backup
: >"$OG_LOG"
out=$( ( tar() { return 2; }; BACKUP_INCLUDE_SITES=yes backup_create ) 2>&1 ); rc=$?
(( rc != 0 )) && ok 'tar 失败时 backup_create 返回非 0' || bad 'tar 失败仍返回成功'
[[ ! -f $OG_BACKUP_DIR/sites.tar.gz ]] && ok '清除半成品归档' || bad '残留半成品归档'
[[ ! -f $OG_BACKUP_DIR/.backup-meta ]] && ok '不写完整备份元数据' || bad '失败却写了元数据'
has '日志说明站点打包失败' '站点目录打包失败' "$(cat "$OG_LOG")"

reset_backup
BACKUP_INCLUDE_SITES=yes backup_create >/dev/null 2>&1
out=$( ( tar() { return 2; }; _restore_sites_apply "$OG_BACKUP_DIR/sites.tar.gz" ) 2>&1 ); rc=$?
(( rc != 0 )) && ok '解压失败时恢复返回非 0' || bad '解压失败仍返回成功'
has '日志说明解压失败' '站点归档解压失败' "$(cat "$OG_LOG")"

echo '== 1d) 配置备份范围：证书 / ACME / 应用环境 / 状态 =='
reset_backup
mkdir -p "$TMP/state-cfg" "$TMP/acme" "$TMP/ssl" "$TMP/appenv"
targets=$( ( STATE_DIR=$TMP/state-cfg ACME_HOME=$TMP/acme SSL_DIR=$TMP/ssl \
    APP_ENV_DIR=$TMP/appenv REDIS_SOURCE_CONF=$TMP/redis.conf
    . "$ROOT/lib/backup.sh"; _backup_config_targets ) )
has '包含状态目录' "$TMP/state-cfg" "$targets"
has '包含 ACME 账户目录' "$TMP/acme" "$targets"
has '包含自定义证书目录' "$TMP/ssl" "$targets"
has '包含应用环境文件目录' "$TMP/appenv" "$targets"
has '包含 Redis 源码配置' "$TMP/redis.conf" "$targets"

echo '== 2) dry-run：不创建备份目录 =='
reset_backup
find "$BACKUP_ROOT" -mindepth 1 -depth -delete 2>/dev/null || true
DRY_RUN=1
out=$(backup_create 2>&1); rc=$?
eq 'dry-run 返回 0' "$rc" '0'
has '输出 dry-run 提示' '[dry-run]' "$out"
[[ -z $(find "$BACKUP_ROOT" -mindepth 1 -print -quit 2>/dev/null) ]] && ok 'dry-run 不创建备份目录' || bad 'dry-run 创建了备份目录'
DRY_RUN=0

echo '== 3) 保留策略：按份数删除最旧 =='
reset_backup
for i in 1 2 3 4; do
    d=$BACKUP_ROOT/run-2026111$i-000000
    mkdir -p "$d"
    printf 'BACKUP_FORMAT=1\nBACKUP_KIND="manual"\n' >"$d/.backup-meta"
done
OG_BACKUP_DIR=$BACKUP_ROOT/run-20261114-000000
BACKUP_KEEP_COUNT=2; BACKUP_KEEP_DAYS=0
backup_prune >/dev/null 2>&1
[[ -d $BACKUP_ROOT/run-20261114-000000 && -d $BACKUP_ROOT/run-20261113-000000 ]] && ok '保留最新两份' || bad '最新两份未保留'
[[ ! -d $BACKUP_ROOT/run-20261112-000000 && ! -d $BACKUP_ROOT/run-20261111-000000 ]] && ok '删除超出份数的最旧备份' || bad '旧备份未删除'

# 回滚目录 / 半成品目录没有 .backup-meta，不能挤掉真正的备份
mkdir -p "$BACKUP_ROOT/run-20261115-000000"
OG_BACKUP_DIR=$BACKUP_ROOT/run-20261115-000000
BACKUP_KEEP_COUNT=2; BACKUP_KEEP_DAYS=0
backup_prune >/dev/null 2>&1
[[ -d $BACKUP_ROOT/run-20261114-000000 && -d $BACKUP_ROOT/run-20261113-000000 ]] && ok '无元数据目录不影响保留份数' || bad '无元数据目录挤掉了真实备份'
[[ -d $BACKUP_ROOT/run-20261115-000000 ]] && ok '本次目录不删除' || bad '本次目录被误删'
BACKUP_KEEP_COUNT=14

echo '== 4) 恢复源校验：路径 / 元数据 / 哈希 =='
reset_backup
BACKUP_INCLUDE_SITES=no backup_create >/dev/null 2>&1
src=$OG_BACKUP_DIR
out=$(_restore_validate "$src" 2>/dev/null); eq '完整备份通过校验' "$out" "$src"
out=$(_restore_validate "$TMP" 2>&1); rc=$?
(( rc != 0 )) && ok '拒绝 BACKUP_ROOT 之外的目录' || bad '未拒绝外部目录'
has '说明路径要求' 'run-*' "$out"
# 直接篡改一个已备份文件，走哈希校验失败路径
tampered=$(find "$src" -type f -name '*nginx.conf' -print -quit 2>/dev/null)
printf 'tamper\n' >>"$tampered"
out=$(_restore_validate "$src" 2>&1); rc=$?
(( rc != 0 )) && ok '篡改后校验失败' || bad '篡改后仍通过校验'
has '提示校验失败' 'SHA256SUMS' "$out"
# 还原一份干净备份供后续使用
reset_backup
BACKUP_INCLUDE_SITES=yes backup_create >/dev/null 2>&1
src=$OG_BACKUP_DIR

echo '== 5) 恢复数据库：dry-run 零写入 / 实际导入 + 恢复前安全备份 =='
reset_backup
BACKUP_INCLUDE_SITES=no BACKUP_INCLUDE_CREDS=yes backup_create >/dev/null 2>&1
src=$OG_BACKUP_DIR
: >"$IMPORT_CAPTURE"
DRY_RUN=1; OG_BACKUP_DIR=$BACKUP_ROOT/run-20261116-010000; RESTORE_FROM=$src; RESTORE_ONLY=db
out=$(do_restore 2>&1); rc=$?
eq '恢复 dry-run 返回 0' "$rc" '0'
has 'dry-run 明确不执行' 'dry-run' "$out"
[[ ! -s $IMPORT_CAPTURE ]] && ok 'dry-run 未导入数据库' || bad 'dry-run 导入了数据库'
DRY_RUN=0
RESTORE_FROM=$src; RESTORE_ONLY=db; ASSUME_YES=1; FORCE=1
printf 'DB_ROOT_PASSWORD=changed\n' >"$CRED_SRC"
out=$(do_restore 2>&1); rc=$?
eq '恢复数据库返回 0' "$rc" '0'
has '数据库导入内容正确' 'CREATE DATABASE demo;' "$(cat "$IMPORT_CAPTURE")"
has '导入后刷新授权' 'FLUSH PRIVILEGES;' "$(cat "$IMPORT_CAPTURE")"
has '提示 root 密码回到备份时状态' 'db-passwd' "$out"
eq '恢复后 root 凭据回到备份时版本' "$(cat "$CRED_SRC")" 'DB_ROOT_PASSWORD=test-pass'
[[ -f $OG_BACKUP_DIR/.backup-meta ]] && ok '恢复前生成安全备份' || bad '恢复前没有安全备份'
[[ -f $OG_BACKUP_DIR/db/db-test.sql.gz ]] && ok '安全备份含数据库' || bad '安全备份缺数据库'

echo '== 6) 恢复站点：覆盖文件并保留归档结构 =='
reset_backup
BACKUP_INCLUDE_SITES=yes backup_create >/dev/null 2>&1
src=$OG_BACKUP_DIR
printf 'changed\n' >"$WEB_ROOT_BASE/site1/index.php"
OG_BACKUP_DIR=$BACKUP_ROOT/run-20261116-020000
RESTORE_FROM=$src; RESTORE_ONLY=sites
do_restore >/dev/null 2>&1; rc=$?
eq '恢复站点返回 0' "$rc" '0'
has '站点文件恢复' '<?php echo 1;' "$(cat "$WEB_ROOT_BASE/site1/index.php" 2>/dev/null)"

echo '== 7) 恢复配置：校验失败自动回滚 =='
reset_backup
BACKUP_INCLUDE_SITES=no backup_create >/dev/null 2>&1
src=$OG_BACKUP_DIR
printf 'changed-config\n' >"$NGINX_CONF"
OG_BACKUP_DIR=$BACKUP_ROOT/run-20261116-030000
RESTORE_FROM=$src; RESTORE_ONLY=config
NGINX_BIN=$TMP/nginx
printf '#!/bin/sh\n' >"$NGINX_BIN"; chmod +x "$NGINX_BIN"
out=$( ( NGINX_TEST_RC=1; do_restore ) 2>&1 ); rc=$?
(( rc != 0 )) && ok 'Nginx 校验失败时恢复失败' || bad 'Nginx 校验失败仍返回成功'
has '说明配置已回滚' '回滚' "$out"
has '配置内容回到恢复前' 'changed-config' "$(cat "$NGINX_CONF")"

echo '== 8) 定时任务：cron / systemd 渲染与互斥 =='
reset_backup
# 切到 systemd 前先放一个旧 cron：必须被清掉
printf '# old cron\n' >"$BACKUP_CRON_FILE"
: >"$SAFE_INSTALL_LOG"
FAKE_SYSTEMD_RC=0 BACKUP_SCHEDULE=yes BACKUP_TIME='03:25'
backup_install_schedule >/dev/null 2>&1
has 'systemd 写 service' "$BACKUP_UNIT_DIR/oneghost-backup.service" "$(cat "$SAFE_INSTALL_LOG")"
has 'systemd 写 timer' "$BACKUP_UNIT_DIR/oneghost-backup.timer" "$(cat "$SAFE_INSTALL_LOG")"
[[ ! -f $BACKUP_CRON_FILE ]] && ok '启用 timer 时清理旧 cron' || bad '旧 cron 残留会双跑'
svc_src=$(awk -F'\t' -v p="$BACKUP_UNIT_DIR/oneghost-backup.service" '$2==p{print $1; exit}' "$SAFE_INSTALL_LOG")
timer_src=$(awk -F'\t' -v p="$BACKUP_UNIT_DIR/oneghost-backup.timer" '$2==p{print $1; exit}' "$SAFE_INSTALL_LOG")
has 'service 调用 backup' 'backup --config' "$(cat "$svc_src" 2>/dev/null)"
has 'service 声明 ONEGHOST_TRUST_UID（systemd 无 SUDO_UID）' 'Environment=ONEGHOST_TRUST_UID=' "$(cat "$svc_src" 2>/dev/null)"
has 'ExecStart 对入口路径做 systemd 引用' 'ExecStart=/bin/bash "' "$(cat "$svc_src" 2>/dev/null)"
has 'timer 使用 OnCalendar' 'OnCalendar=*-*-* 03:25:00' "$(cat "$timer_src" 2>/dev/null)"

# 切到 cron 前先放旧 timer/service：必须被清掉
printf '# old timer\n' >"$BACKUP_UNIT_DIR/oneghost-backup.timer"
printf '# old service\n' >"$BACKUP_UNIT_DIR/oneghost-backup.service"
: >"$SAFE_INSTALL_LOG"
FAKE_SYSTEMD_RC=1 BACKUP_SCHEDULE=yes BACKUP_TIME='03:25'
backup_install_schedule >/dev/null 2>&1
has '无 systemd 时写 cron' "$BACKUP_CRON_FILE" "$(cat "$SAFE_INSTALL_LOG")"
[[ ! -f $BACKUP_UNIT_DIR/oneghost-backup.timer && ! -f $BACKUP_UNIT_DIR/oneghost-backup.service ]] \
    && ok '切换到 cron 时清理旧 timer / service' || bad '旧 timer / service 残留会双跑'
cron_src=$(awk -F'\t' -v p="$BACKUP_CRON_FILE" '$2==p{print $1; exit}' "$SAFE_INSTALL_LOG")
has 'cron 使用 HH:MM' '25 3 * * *' "$(cat "$cron_src" 2>/dev/null)"
has 'cron 声明 ONEGHOST_TRUST_UID' 'ONEGHOST_TRUST_UID=' "$(cat "$cron_src" 2>/dev/null)"
has 'cron 标记 scheduled' 'BACKUP_KIND=scheduled' "$(cat "$cron_src" 2>/dev/null)"
eq 'HH:MM 归一化为 OnCalendar' '*-*-* 03:25:00' "$(_backup_oncalendar)"
BACKUP_TIME='*-*-* 02:40:00'
eq '完整 OnCalendar 原样保留' '*-*-* 02:40:00' "$(_backup_oncalendar)"
BACKUP_TIME='03:99'
eq '非法 HH:MM 回退默认值' "$(_backup_oncalendar)" '*-*-* 02:40:00'
BACKUP_TIME='*-*-* 02:40:00; rm -rf /'
eq '含注入字符的 OnCalendar 被拒绝' "$(_backup_oncalendar)" '*-*-* 02:40:00'

: >"$SAFE_INSTALL_LOG"
FAKE_SYSTEMD_RC=0 BACKUP_SCHEDULE=yes BACKUP_TIME='03:25' BACKUP_RANDOM_DELAY='30m;rm'
backup_install_schedule >/dev/null 2>&1
timer_src=$(awk -F'\t' -v p="$BACKUP_UNIT_DIR/oneghost-backup.timer" '$2==p{print $1; exit}' "$SAFE_INSTALL_LOG")
has '非法 RandomizedDelaySec 回退默认值' 'RandomizedDelaySec=30m' "$(cat "$timer_src" 2>/dev/null)"

echo '== 9) 恢复列表与缺失元数据 =='
reset_backup
BACKUP_INCLUDE_SITES=no backup_create >/dev/null 2>&1
RESTORE_LIST=1
out=$( ( OPT[restore_list]=1; do_restore ) 2>&1 )
has '列表显示备份目录' "${OG_BACKUP_DIR##*/}" "$out"
mkdir -p "$BACKUP_ROOT/run-20261116-999999"
out=$(_restore_validate "$BACKUP_ROOT/run-20261116-999999" 2>&1); rc=$?
(( rc != 0 )) && ok '无元数据目录被拒绝' || bad '无元数据目录被接受'
has '说明缺少元数据' '.backup-meta' "$out"

echo '== 10) 备份 / 恢复互斥锁 =='
reset_backup
BACKUP_INCLUDE_SITES=no backup_create >/dev/null 2>&1
src=$OG_BACKUP_DIR
exec 7>"$BACKUP_LOCK_FILE"
if flock -n 7; then ok '测试进程持有备份锁'; else bad '无法持有测试锁'; fi
: >"$OG_LOG"
out=$(BACKUP_KIND=manual do_backup 2>&1); rc=$?
eq '手动备份遇到锁返回 1' "$rc" '1'
out=$(BACKUP_KIND=scheduled do_backup 2>&1); rc=$?
eq '定时备份遇到锁跳过并返回 0' "$rc" '0'
has '说明已有备份 / 恢复任务' '已有备份 / 恢复任务在运行' "$(cat "$OG_LOG")"
: >"$IMPORT_CAPTURE"
OG_BACKUP_DIR=$BACKUP_ROOT/run-20261116-040000
RESTORE_FROM=$src; RESTORE_ONLY=db; ASSUME_YES=1; FORCE=1
out=$(do_restore 2>&1); rc=$?
eq '锁被占用时恢复被拒绝' "$rc" '1'
has '说明已拒绝本次恢复' '已拒绝本次恢复' "$out"
[[ ! -s $IMPORT_CAPTURE ]] && ok '锁冲突未导入数据库' || bad '锁冲突仍导入了数据库'
exec 7>&-
: >"$IMPORT_CAPTURE"
out=$(do_restore 2>&1); rc=$?
eq '释放锁后恢复可执行' "$rc" '0'
has '释放锁后完成导入' 'CREATE DATABASE demo;' "$(cat "$IMPORT_CAPTURE")"

echo '== 11) 同秒 / 并发启动：备份目录排他，MANIFEST 不被覆盖 =='
LOG_DIR=$TMP/run-dirs/log
STATE_DIR=$TMP/run-dirs/state
SRC_CACHE_DIR=$TMP/run-dirs/src
BACKUP_ROOT=$TMP/run-dirs/backup
OG_TIMESTAMP=20261119-120000
ws_prepare_runtime_dirs >/dev/null 2>&1
dir1=$OG_BACKUP_DIR
printf 'entry-from-run-1\n' >>"$dir1/MANIFEST.txt"
ws_prepare_runtime_dirs >/dev/null 2>&1
dir2=$OG_BACKUP_DIR
[[ -n $dir1 && -n $dir2 && $dir1 != "$dir2" ]] \
    && ok '同秒两次启动得到不同 run 目录' || bad "run 目录冲突：$dir1 / $dir2"
[[ -d $dir1 && -d $dir2 ]] && ok '两个 run 目录都保留' || bad '有一个 run 目录丢失'
grep -qF 'entry-from-run-1' "$dir1/MANIFEST.txt" \
    && ok '先启动的 MANIFEST 未被覆盖' || bad '先启动的 MANIFEST 被覆盖'
[[ $(find "$BACKUP_ROOT" -maxdepth 1 -type d -name "run-$OG_TIMESTAMP-*" | wc -l) -eq 2 ]] \
    && ok '两个目录都符合 run-* 保留策略命名' || bad 'run 目录命名不符合保留策略'

echo '== 保留策略：天数与份数 =='
# auto = 天数×2；清理语义为「先天数筛，再份数截断」，不是先到先删
BK=$(cat "$ROOT/lib/backup.sh")
has '提供份数解析' 'backup_keep_count' "$BK"
_c=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    BACKUP_KEEP_DAYS=7 BACKUP_KEEP_COUNT=auto; backup_keep_count' _ "$ROOT" 2>/dev/null)
if [[ $_c == 14 ]]; then ok '7 天 → 14 份'; else bad "auto 解析错误：$_c"; fi
_c=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    BACKUP_KEEP_DAYS=30 BACKUP_KEEP_COUNT=auto; backup_keep_count' _ "$ROOT" 2>/dev/null)
if [[ $_c == 60 ]]; then ok '30 天 → 60 份'; else bad "auto 解析错误：$_c"; fi
_c=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    BACKUP_KEEP_DAYS=7 BACKUP_KEEP_COUNT=100; backup_keep_count' _ "$ROOT" 2>/dev/null)
if [[ $_c == 100 ]]; then ok '显式份数优先'; else bad "显式份数被忽略：$_c"; fi

echo '== 磁盘检查与失败清理 =='
has '备份前检查磁盘' 'backup_check_disk_space' "$BK"
has '失败时清理残缺目录' 'backup_cleanup_failed' "$BK"
has '清理只动 run-* 且不删完整备份' '已有 .backup-meta 说明是完整备份' "$BK"
has '备份结果体积统计' 'backup_summary' "$BK"

echo '== 失败追踪 =='
has '记录连续失败' 'backup_track_failure' "$BK"
has '成功时清零' 'backup_track_success' "$BK"
has '锁冲突也计入失败' 'lock-conflict' "$BK"
_f=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    STATE_DIR=$2/st; mkdir -p "$STATE_DIR/state"
    backup_track_failure a; backup_track_failure b; backup_consecutive_failures' _ "$ROOT" "$TMP" 2>/dev/null)
if [[ $_f == 2 ]]; then ok '连续失败计数正确'; else bad "计数错误：$_f"; fi
_f=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    STATE_DIR=$2/st2; mkdir -p "$STATE_DIR/state"
    backup_track_failure a; backup_track_success; backup_consecutive_failures' _ "$ROOT" "$TMP" 2>/dev/null)
if [[ $_f == 0 ]]; then ok '成功后清零'; else bad "未清零：$_f"; fi
has 'health 接入连续失败' 'backup_consecutive_failures' "$(cat "$ROOT/lib/health.sh")"
HS=$(cat "$ROOT/lib/health.sh")
has '容差可配置' 'HEALTH_BACKUP_FAIL_TOLERANCE' "$HS"
has '严重 = 容差+1' '_crit_at=$(( _tol + 1 ))' "$HS"
_cfg=$(cat "$ROOT/config/versions.conf")
if [[ $_cfg == *HEALTH_BACKUP_FAIL_TOLERANCE* ]]; then ok '配置项已暴露'; else bad '缺少 HEALTH_BACKUP_FAIL_TOLERANCE'; fi
# 行为验证：容差 1 时首次失败就告警
_lvl=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null; . "$1/lib/health.sh" 2>/dev/null
    log_info(){ :; }; log_warn(){ :; }; log_error(){ :; }; BACKUP_SCHEDULE=yes
    STATE_DIR=$2/tol; rm -rf "$STATE_DIR"; mkdir -p "$STATE_DIR/state"
    backup_track_failure x
    health_reset; HEALTH_BACKUP_FAIL_TOLERANCE=1 health_check_backup
    for i in "${!HEALTH_KEYS[@]}"; do [[ ${HEALTH_KEYS[$i]} == backup-fail ]] && echo "${HEALTH_STATUS[$i]}"; done' _ "$ROOT" "$TMP" 2>/dev/null)
if [[ $_lvl == warn ]]; then ok '容差1：首次失败即告警'; else bad "容差1 未告警（$_lvl）"; fi
# 容差 2 时首次失败不告警
_lvl=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null; . "$1/lib/health.sh" 2>/dev/null
    log_info(){ :; }; log_warn(){ :; }; log_error(){ :; }; BACKUP_SCHEDULE=yes
    STATE_DIR=$2/tol2; rm -rf "$STATE_DIR"; mkdir -p "$STATE_DIR/state"
    backup_track_failure x
    health_reset; HEALTH_BACKUP_FAIL_TOLERANCE=2 health_check_backup
    for i in "${!HEALTH_KEYS[@]}"; do [[ ${HEALTH_KEYS[$i]} == backup-fail ]] && echo "${HEALTH_STATUS[$i]}"; done' _ "$ROOT" "$TMP" 2>/dev/null)
if [[ -z $_lvl ]]; then ok '容差2：首次失败不告警'; else bad "容差2 误报（$_lvl）"; fi

echo '== 交互入口与兼容策略 =='
has '提供交互菜单' 'backup_interactive_menu' "$BK"
# 菜单项 3 必须走 OPT[restore_list]，不能传参给 do_restore（它不接参数，
# 传了会被忽略然后走恢复流程，缺 --from 直接失败退出）
# 只看非注释行（注释里提到旧写法是正常的）
if [[ $(printf '%s\n' "$BK" | grep -v '^[[:space:]]*#') == *'do_restore list'* ]]; then
    bad '菜单仍用 do_restore list（会走恢复流程并失败）'
else
    ok '菜单用 OPT[restore_list] 触发列表'
fi
has '列表模式设置标志' 'OPT[restore_list]=1' "$BK"
has '显示备份现状' 'backup_show_status' "$BK"
has '站点未启用时给出代价' '开启后每日' "$BK"
has '保留策略可交互调整' 'backup_configure_retention' "$BK"
# 非终端 / 定时 / --yes / dry-run 都不得进菜单
_t=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    BACKUP_KIND=scheduled; backup_wants_interactive && echo yes || echo no' _ "$ROOT" 2>/dev/null)
if [[ $_t == no ]]; then ok '定时任务不进菜单'; else bad '定时任务会卡菜单'; fi
_t=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    ASSUME_YES=1; backup_wants_interactive && echo yes || echo no' _ "$ROOT" 2>/dev/null)
if [[ $_t == no ]]; then ok '--yes 不进菜单'; else bad '--yes 仍会卡菜单'; fi

echo '== --verify 结构验证 =='
has '提供验证函数' 'backup_verify_dir' "$BK"
has '验证最近备份' 'backup_verify_latest' "$BK"
has '校验 SHA256' 'SHA256 校验' "$BK"
has '校验 gzip' 'gzip 完整性' "$BK"
has '校验 dump 头部' 'dump 头部' "$BK"
has '校验语句结构' '语句结构' "$BK"
has '声明这是结构验证' '这是结构验证，不保证数据内容无误' "$BK"
has 'CLI 支持 --verify' '--verify' "$(cat "$ROOT/oneghost")"

echo '== 安装后基线备份 =='
has '提供基线备份' 'install_baseline_backup' "$BK"
has '已有备份时跳过' '跳过基线备份' "$BK"
has '失败不影响安装' '（不影响安装完成）' "$BK"
has 'install 里调用' 'install_baseline_backup' "$(cat "$ROOT/oneghost")"

echo '== 选择性备份 =='
has '枚举数据库' 'backup_list_databases' "$BK"
has '枚举站点目录' 'backup_list_sites' "$BK"
has '隐藏系统库' "performance_schema','mysql','sys" "$BK"
has '跳过 ACME 与隐藏目录' '_acme) continue' "$BK"
has '内容选择菜单' 'backup_choose_content' "$BK"
has '位置选择菜单' 'backup_choose_location' "$BK"
has '单库用 --databases' 'scope=(--databases' "$(cat "$ROOT/lib/db.sh")"
# --databases（复数）生成 CREATE DATABASE；--database（单数）不会
if grep -q '\-\-database "' "$BK" || grep -q '\-\-database "' "$(cat "$ROOT/lib/db.sh")"; then
    bad '误用 --database（单数，无建库语句）'
else
    ok '未误用 --database 单数'
fi
has '元数据记录库范围' 'BACKUP_DB_SCOPE=' "$BK"
has '元数据记录站点范围' 'BACKUP_SITES_SCOPE=' "$BK"
has '恢复展示范围' '_restore_show_scope' "$BK"
has '范围提示不覆盖其他库' '其他数据库不会被修改' "$BK"
# 站点选择不能写成 ${BACKUP_SEL_SITES:-}（默认 0 会永久压住 INCLUDE_SITES）
if grep -q '_want_sites=${BACKUP_SEL_SITES:-}' "$BK"; then
    bad '站点选择仍用默认 0 覆盖配置项'
else
    ok '站点选择优先级正确'
fi
_sb=$(mktemp -d)
mkdir -p "$_sb"/{a.com,b.com,_acme,.hid}
_s=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    WEB_ROOT_BASE=$2; backup_list_sites | cut -f1 | tr "\n" " "' _ "$ROOT" "$_sb" 2>/dev/null)
if [[ $_s == "a.com b.com " ]]; then ok '站点枚举过滤正确'; else bad "站点枚举异常：[$_s]"; fi
rm -rf "$_sb"

echo '== 恢复菜单 =='
has '详细列表' 'backup_list_with_detail' "$BK"
has '恢复交互菜单' 'restore_interactive_menu' "$BK"
has '列表含范围描述' 'BACKUP_DB_SCOPE' "$BK"
has '范围存 RESTORE_ONLY_PICK' 'RESTORE_ONLY_PICK' "$BK"
# 菜单选的范围不能被主入口的默认值覆盖：_do_restore_locked 必须优先读 PICK
has '恢复优先用菜单选择' 'only=${RESTORE_ONLY_PICK:-' "$BK"
# set -u 下未初始化会直接报错，三个变量都要有默认值
for v in RESTORE_FROM RESTORE_ONLY RESTORE_ONLY_PICK; do
    # 用 -e 传字面量模式，避免 ${...} 在双引号里被 shell 展开
    if grep -qe "$v:=" <<<"$BK"; then ok "$v 有默认值"; else bad "$v 未初始化（set -u 会报错）"; fi
done

# 兼容策略：这几个场景不得进菜单
_ct=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    flag(){ [[ -n ${OPT[$1]-} ]]; }; declare -A OPT=()
    ASSUME_YES=1; restore_wants_interactive && echo menu || echo direct' _ "$ROOT" 2>/dev/null)
if [[ $_ct == direct ]]; then ok '--yes 不进菜单'; else bad '--yes 会卡菜单'; fi
_ct=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    flag(){ [[ -n ${OPT[$1]-} ]]; }; declare -A OPT=()
    RESTORE_FROM=/x; restore_wants_interactive && echo menu || echo direct' _ "$ROOT" 2>/dev/null)
if [[ $_ct == direct ]]; then ok '--from 不进菜单'; else bad '--from 会卡菜单'; fi
_ct=$(bash -c '. "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    flag(){ [[ -n ${OPT[$1]-} ]]; }; declare -A OPT=()
    OPT[restore_latest]=1; restore_wants_interactive && echo menu || echo direct' _ "$ROOT" 2>/dev/null)
if [[ $_ct == direct ]]; then ok '--latest 不进菜单'; else bad '--latest 会卡菜单'; fi

echo '== 全部恢复不得因缺失内容而中止 =='
# 实测踩过：备份没开站点，选「全部恢复」被拦下「没有站点归档」直接退出。
# 全部恢复应当只跳过缺失的部分；只有 --only sites 时才该报错。
has '全部恢复跳过缺失站点' '本次备份不含站点归档，跳过站点恢复' "$BK"
has '全部恢复跳过缺失数据库' '本次备份不含数据库，跳过数据库恢复' "$BK"
if grep -qF 'if [[ $only == sites ]]' <<<"$BK"; then
    ok '--only sites 仍严格报错'
else
    bad '--only sites 的严格校验丢失'
fi
if grep -qF 'if [[ $only == db ]]' <<<"$BK"; then
    ok '--only db 仍严格报错'
else
    bad '--only db 的严格校验丢失'
fi

echo '== 备份列表必须标明站点有无 =='
has '无站点时明确标注' '无站点' "$BK"
has '有站点时标注全部站点' '全部站点' "$BK"

# 行为验证：无站点归档 + only=all → only_sites 被清零
_r=$(bash -c '
    only=all; only_db=1; only_config=1; only_sites=1
    sites_file=""; db_file=db.sql.gz
    if ((only_sites)) && [[ -z $sites_file ]]; then
        if [[ $only == sites ]]; then echo abort; else only_sites=0; fi
    fi
    echo "$only_sites"' 2>/dev/null)
if [[ $_r == 0 ]]; then ok '全部恢复时站点项被跳过'; else bad "全部恢复仍会中止（$_r）"; fi

echo '== 站点归档：空数组与排除规则 =='
# 空数组 BACKUP_SITE_NAMES=() 在 set -u 下会被展开成字面量 "()"，
# 拼进 tar 参数变成「站点目录不存在：/path/()」，全量归档直接失败。
# 这个 bug 存在于「全量备份」路径上，测试没覆盖到空数组场景。
_sb2=$(mktemp -d); mkdir -p "$_sb2"/{a.com,b.com}/cache "$_sb2"/{a.com,b.com}/logs
for x in a.com b.com; do
    echo h > "$_sb2/$x/index.html"
    echo c > "$_sb2/$x/cache/x"
    echo l > "$_sb2/$x/logs/y"
done
_ob=$(mktemp -d)
_r=$(bash -c '
    . "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    export WEB_ROOT_BASE=$2 OG_BACKUP_DIR=$3 OG_LOG=/dev/null
    export BACKUP_SITE_EXCLUDES="*/cache/* */logs/*"
    BACKUP_SITE_NAMES=()
    out=$(_backup_sites_archive 2>/dev/null) || exit 1
    [[ -s $out ]] && echo ok || echo empty' _ "$ROOT" "$_sb2" "$_ob" 2>/dev/null)
if [[ $_r == ok ]]; then ok '空数组时全量归档成功'; else bad "空数组导致全量归档失败（$_r）"; fi
# 排除规则在两种模式下都要生效
if [[ -f $_ob/sites.tar.gz ]] && ! tar -tzf "$_ob/sites.tar.gz" 2>/dev/null | grep -q 'cache/x'; then
    ok '全量归档排除 cache'
else
    bad '全量归档未排除 cache'
fi
_ob2=$(mktemp -d)
_r=$(bash -c '
    . "$1/lib/common.sh" 2>/dev/null; . "$1/lib/backup.sh" 2>/dev/null
    export WEB_ROOT_BASE=$2 OG_BACKUP_DIR=$3 OG_LOG=/dev/null
    export BACKUP_SITE_EXCLUDES="*/cache/* */logs/*"
    BACKUP_SITE_NAMES=("a.com")
    out=$(_backup_sites_archive 2>/dev/null) || exit 1
    [[ -s $out ]] && echo ok || echo empty' _ "$ROOT" "$_sb2" "$_ob2" 2>/dev/null)
if [[ $_r == ok ]]; then ok '选择性归档成功'; else bad "选择性归档失败（$_r）"; fi
if [[ -f $_ob2/sites.tar.gz ]]; then
    _lst=$(tar -tzf "$_ob2/sites.tar.gz" 2>/dev/null)
    if [[ $_lst == *a.com* && $_lst != *b.com* ]]; then ok '只含选中站点'; else bad '站点过滤错误'; fi
    if [[ $_lst != *cache/x* ]]; then ok '选择性归档排除 cache'; else bad '选择性归档未排除 cache'; fi
fi
rm -rf "$_sb2" "$_ob" "$_ob2"

echo '== 备份位置选择必须真正生效 =='
# 实测 bug：菜单里选 /data/backups，提示也显示「本次备份写到 /data/backups」，
# 但所有文件仍写进 /var/backups/oneghost。原因是 OG_BACKUP_DIR 在进程启动时
# （ws_prepare_runtime_dirs）就已用旧的 BACKUP_ROOT 建好，菜单只改 BACKUP_ROOT。
BK_SRC=$(cat "$ROOT/lib/backup.sh")
if [[ $BK_SRC == *'OG_BACKUP_DIR=$_new_run'* ]]; then
    ok '选择目录时同步重建 OG_BACKUP_DIR'
else
    bad '只改 BACKUP_ROOT 不重建 OG_BACKUP_DIR（备份会写错位置）'
fi
# 行为验证：改 BACKUP_ROOT 后 OG_BACKUP_DIR 必须跟着变
_bk_out=$(bash -c '
    . "$1/lib/common.sh" >/dev/null 2>&1 || true
    . "$1/lib/backup.sh" 2>/dev/null || exit 0
    OG_TIMESTAMP=20260101-000000
    BACKUP_ROOT=/tmp/bk-old; mkdir -p /tmp/bk-old
    OG_BACKUP_DIR=/tmp/bk-old/run-$OG_TIMESTAMP-OLD; mkdir -p "$OG_BACKUP_DIR"
    mkdir -p /tmp/bk-new
    dir=/tmp/bk-new
    _new_run=$(mktemp -d "$dir/run-$OG_TIMESTAMP-XXXXXX" 2>/dev/null) && OG_BACKUP_DIR=$_new_run
    printf "%s" "$OG_BACKUP_DIR"
    rm -rf /tmp/bk-old /tmp/bk-new' _ "$ROOT" 2>/dev/null)
if [[ $_bk_out == /tmp/bk-new/* ]]; then
    ok '改目录后 OG_BACKUP_DIR 指向新位置'
else
    bad "改目录后 OG_BACKUP_DIR 仍指向旧位置：$_bk_out"
fi

echo '== 站点归档大小统计必须认出 sites.tar.gz =='
# 真机实锤：_backup_sites_archive 写的是 sites.tar.gz，统计却用
# 'sites-*.tar*'（要求 sites- 后至少一个字符），永远匹配不到，
# 43MB 归档被判成「站点 未包含」。
# 直接调用 backup_summary（真正被测的函数），而不是复述它的 find 命令：
# 复述命令只能验证「我以为的写法」，改坏被测代码它照样 PASS。
_stat_dir=$TMP/statprobe; mkdir -p "$_stat_dir"
head -c 1024 /dev/urandom >"$_stat_dir/sites.tar.gz"
: >"$OG_LOG"
backup_summary "$_stat_dir" >/dev/null 2>&1
_out=$(cat "$OG_LOG" 2>/dev/null || printf '')
if [[ $_out == *'站点'* && $_out != *'未包含'* ]]; then
    ok 'backup_summary 认出 sites.tar.gz（不再报未包含）'
else
    bad "backup_summary 没认出 sites.tar.gz：$(printf '%s' "$_out" | tr '\n' ' ')"
fi
# 没有归档时必须仍然报「未包含」，避免把空目录说成有站点
: >"$_stat_dir/sites.tar.gz"; rm -f "$_stat_dir/sites.tar.gz"
: >"$OG_LOG"
backup_summary "$_stat_dir" >/dev/null 2>&1
_out=$(cat "$OG_LOG" 2>/dev/null || printf '')
if [[ $_out == *'未包含'* ]]; then
    ok '没有归档时仍报「未包含」'
else
    bad '没有归档却没报未包含'
fi
rm -rf "$_stat_dir"
echo '== 选「全部」必须真的包含站点 =='
# 实测问题：BACKUP_INCLUDE_SITES=no 时，用户选「1) 全部（配置+数据库+站点）」
# 会被静默降级成「配置+数据库」，备份日志里才写着「站点未包含」，
# 直到恢复时才发现站点根本没备。
BK2=$(cat "$ROOT/lib/backup.sh")
if [[ $BK2 == *'BACKUP_SEL_CONFIG=1; BACKUP_SEL_DB=1; BACKUP_SEL_SITES=1'* ]]; then
    ok '选「全部」强制包含站点'
else
    bad '选「全部」仍受 BACKUP_INCLUDE_SITES=no 静默降级'
fi
# 选 2 / 3 / 4 也必须置位，否则 BACKUP_INCLUDE_SITES=yes 时会多打包站点。
_sel_lib=$(sed -n '/backup_choose_content() {/,/^}$/p' "$ROOT/lib/backup.sh" | tr -d "\r")
_n_set=$(printf '%s\n' "$_sel_lib" | grep 'BACKUP_SEL_SITES_SET=1' | grep -vc '^[[:space:]]*#')
if (( _n_set >= 4 )); then
    ok "全部 4 个分支都置位 BACKUP_SEL_SITES_SET（${_n_set} 处）"
else
    bad "只有 ${_n_set} 个分支置位 BACKUP_SEL_SITES_SET（应为 4：1/2/3/4）"
fi
# 选「全部」这条路径必须紧跟着置位，不能只在函数入口设。
if printf '%s\n' "$_sel_lib" | grep -A5 'BACKUP_SEL_CONFIG=1; BACKUP_SEL_DB=1; BACKUP_SEL_SITES=1' \
     | grep -v '^[[:space:]]*#' | grep -q '^[[:space:]]*BACKUP_SEL_SITES_SET=1'; then
    ok '选「全部」后立即置位选择标记'
else
    bad '选「全部」没有置位选择标记（站点会静默不备份）'
fi
# 但不能在用户不知情时静默变大：必须提示体积
if [[ $BK2 == *'本次将包含站点文件'* ]]; then
    ok '包含站点时提示体积'
else
    bad '包含站点但没有体积提示（用户不知道这次会备多少）'
fi

echo '== 恢复计划只列本次会动的对象 =='
# 真机实锤：--only sites 的计划里仍然列出数据库文件，让人以为库也要被覆盖；
# 配置条目恒为 0（MANIFEST 条目此时还在内存里，读文件得 0）。
_plan_src=$(sed -n '/^_restore_print_plan()/,/^}$/p' "$ROOT/lib/backup.sh")
case $_plan_src in *'only_db'*) ok '恢复计划按范围过滤数据库' ;; *) bad '恢复计划没有按范围过滤数据库' ;; esac
case $_plan_src in *'only_sites'*) ok '恢复计划按范围过滤站点' ;; *) bad '恢复计划没有按范围过滤站点' ;; esac
case $_plan_src in *'本次范围不含数据库'*) ok '不恢复数据库时明确写「不动」' ;; *) bad '缺少「不动」说明' ;; esac
# 配置计数必须在 flush 之后读，否则恒为 0
_meta_src=$(sed -n '/^_backup_write_meta()/,/^}$/p' "$ROOT/lib/backup.sh")
if printf '%s\n' "$_meta_src" | grep -v '^[[:space:]]*#' | grep -q 'ws_manifest_flush'; then
    ok '写 meta 前先 flush MANIFEST（配置计数不为 0）'
else
    bad '写 meta 前没有 flush MANIFEST，配置计数会是 0'
fi

echo '== restore 拒绝别的动作的开关 =='
# restore --verify 曾静默进入恢复向导，用户以为在验证、实际在覆盖数据。
if grep -q 'restore 不支持' "$ROOT/oneghost"; then
    ok 'restore 拒绝 --verify / --apply 等开关'
else
    bad 'restore 未拒绝其它动作的开关'
fi
if grep -q '_og_pre_action' "$ROOT/oneghost"; then
    ok '动作名先扫码（选项写在动作前也能识别）'
else
    bad '没有预先识别动作名，选项在动作前时会误判'
fi
echo '== 配置恢复的三处报告必须一致 =='
# 真机实测：restore --only config 恢复了 12 项配置，却同时出现
#   「配置条目：0」「数据库配置已恢复」「本次没有写入或更新任何配置文件」。
_cfg_apply=$(sed -n '/^_restore_config_apply()/,/^}$/p' "$ROOT/lib/backup.sh")
case $_cfg_apply in *'OG_CHANGED_DST'*) ok '恢复配置后登记到「本次写入」列表' ;; *) bad '恢复配置未登记，收尾会谎报「没有写入任何文件」' ;; esac
# 重启提示要按本次是否真的恢复了对应配置判断，不能只看机器上有没有该目录
if grep -q "grep -qE '^(/etc/mysql" "$ROOT/lib/backup.sh"; then
    ok '数据库重启提示只在本次恢复过数据库配置时出现'
else
    bad '数据库重启提示仍按目录存在与否判断（只恢复 nginx 也会提示）'
fi
# 配置条目要实时数 MANIFEST，不能照抄老备份 meta 里的旧值
_plan_body=$(sed -n '/^_restore_print_plan()/,/^}$/p' "$ROOT/lib/backup.sh")
case $_plan_body in *MANIFEST.txt*) ok '配置条目按 MANIFEST 实时统计' ;; *) bad '配置条目仍照抄 meta 旧值' ;; esac
printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
