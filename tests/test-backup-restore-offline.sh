#!/usr/bin/env bash
# ===========================================================================
# tests/test-backup-restore-offline.sh —— 备份范围 / 清单 / 保留 / 恢复 / 定时
# ===========================================================================
set -uo pipefail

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

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
