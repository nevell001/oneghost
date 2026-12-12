#!/usr/bin/env bash
# ===========================================================================
# tests/test-db-upgrade-offline.sh —— 数据库跨大版本升级计划 / 门禁 / 执行
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-dbup.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
eq()  { if [[ ${1:-} == "${2:-}" ]]; then ok "$3"; else bad "$3（期望 '${2:-}'，实际 '${1:-}'）"; fi; }
has() { case ${1:-} in *"$2"*) ok "$3" ;; *) bad "$3（未出现：$2）" ;; esac; }
not_has() { case ${1:-} in *"$2"*) bad "$3（不应出现：$2）" ;; *) ok "$3" ;; esac; }
before() {
    local a b
    a=$(grep -nF -- "$2" <<<"${1:-}" | head -n1 | cut -d: -f1)
    b=$(grep -nF -- "$3" <<<"${1:-}" | head -n1 | cut -d: -f1)
    if [[ -n $a && -n $b ]] && ((a < b)); then ok "$4"; else bad "$4（$2=$a，$3=$b）"; fi
}

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/db.sh"

STATE_DIR=$TMP/state; mkdir -p "$STATE_DIR/state"
DB_INITD_DIR=$TMP/initd; mkdir -p "$DB_INITD_DIR"
OG_BACKUP_DIR=$TMP/backups/run; mkdir -p "$OG_BACKUP_DIR"
DB_CRED_FILE=$TMP/cred
DB_PORT=3306
LOG_LEVEL=ERROR
SCRIPT_DIR=$ROOT
ASSUME_YES=1
FORCE=0
DRY_RUN=0
ACTIONS=$TMP/actions
LOGINS=$TMP/logins
: >"$ACTIONS"
: >"$LOGINS"
MYSQL_VERSION_CHOICES='8.4 9.7'
MARIADB_VERSION_CHOICES='12.3 11.8 11.4 10.11'
declare -A OPT=()

printf 'DB_ROOT_PASSWORD=Sup3r!pass\nDB_ROOT_PASSWORD_STATUS=ok\n' >"$DB_CRED_FILE"
chmod 600 "$DB_CRED_FILE"

# ---- 桩：实例 / 登录 / 备份 / 服务 / 仓库 / 包 ----
BIN_VERSION=8.4.13
NEW_FULL=9.7.2
LOGIN_RC=0
BACKUP_RC=0
STOP_RC=0
REPO_RC=0
PKG_RC=0
START_RC=0
READY_RC=0
UP_RC=0

db_server_present() { return 0; }
# 测试不依赖宿主机 systemd：避免真实 systemctl 的 active/inactive 改变分支
has_systemd() { return 1; }
systemctl() { return 1; }
ws_systemctl_probe() { return 1; }
ws_systemctl_mutate() { printf 'systemctl:%s\n' "$*" >>"$ACTIONS"; return 0; }
# 命令行升级不经过安装向导；计划阶段必须自己补齐发行版 / EL 主版本。
OS_ID=''; OS_MAJOR=''
detect_os() { printf 'detect-os\n' >>"$ACTIONS"; OS_ID=rocky; OS_MAJOR=10; OS_FAMILY=rhel; PKG_MGR=dnf; }
RPM_PKGS=''; RPM_RM_RC=0
rpm() {
    case ${1:-} in
        -qa) printf '%s\n' "$RPM_PKGS" ;;
        -e) shift; printf 'rpm-remove:%s\n' "$*" >>"$ACTIONS"; return "$RPM_RM_RC" ;;
        *) return 0 ;;
    esac
}
db_installed_type() { printf '%s' "${FAKE_DB_TYPE:-mysql}"; }
db_server_binary_version() { printf '%s' "$BIN_VERSION"; }
db_root_login_ok() { printf 'pass-login\n' >>"$LOGINS"; return "$LOGIN_RC"; }
db_root_socket_ok() { printf 'socket-login\n' >>"$LOGINS"; return "$LOGIN_RC"; }
db_backup_dump() {
    local dir=$1
    if (( BACKUP_RC != 0 )); then
        DB_BACKUP_LAST_FILE=''
        return "$BACKUP_RC"
    fi
    mkdir -p "$dir"
    DB_BACKUP_LAST_FILE=$dir/db-pre.sql.gz
    printf 'CREATE DATABASE demo;\n' | gzip -c >"$DB_BACKUP_LAST_FILE"
    return 0
}
db_stop_running_before_install() { printf 'stop\n' >>"$ACTIONS"; return "$STOP_RC"; }
db_repo_setup() { printf 'repo:%s:%s:force=%s\n' "$1" "$2" "${DB_REPO_FORCE_VERSION:-0}" >>"$ACTIONS"; return "$REPO_RC"; }
db_pick_package() { printf '%s' "${FAKE_PKG:-mysql-community-server}"; }
pkg_install_raw() { printf 'pkg:%s\n' "$*" >>"$ACTIONS"; BIN_VERSION=${NEW_FULL:-9.7.2}; return "$PKG_RC"; }
_ws_run_capture() { "$@"; }
ws_show_cmd_tail() { :; }
apt_update_once() { printf 'apt-update\n' >>"$ACTIONS"; }
service_start_soft() { printf 'start:%s\n' "$1" >>"$ACTIONS"; return "$START_RC"; }
db_wait_ready() { printf 'wait:%s\n' "${1:-}" >>"$ACTIONS"; return "$READY_RC"; }
db_show_start_failure() { :; }
db_detect_unit() { printf '%s' "${FAKE_UNIT:-mysqld}"; }
db_find_bin() {
    if [[ ${1:-} == mariadb-upgrade ]]; then
        printf '%s' "$TMP/bin/mariadb-upgrade"
        return 0
    fi
    return 1
}
mkdir -p "$TMP/bin"
cat >"$TMP/bin/mariadb-upgrade" <<EOS
#!/usr/bin/env bash
printf 'mariadb-upgrade:%s\n' "\$*" >> "$ACTIONS"
exit "\${UP_RC:-0}"
EOS
chmod +x "$TMP/bin/mariadb-upgrade"
export UP_RC

PLAN_RC=0
run_plan() {
    db_upgrade_plan "${1:-}" >"$TMP/plan.out" 2>&1
    PLAN_RC=$?
}

reset_case() {
    : >"$ACTIONS"
    : >"$LOGINS"
    rm -f "$STATE_DIR/state"/db-*
    mkdir -p "$STATE_DIR/state"
    printf '8.4\n' >"$STATE_DIR/state/db-mysql-8.4"
    printf 'mysql-community-server\n' >"$STATE_DIR/state/db-mysql-8.4-pkg"
    printf 'mysqld\n' >"$STATE_DIR/state/db-mysql-unit"
    RPM_PKGS=$'MariaDB-server\nMariaDB-client'; RPM_RM_RC=0
    BIN_VERSION=8.4.13
    NEW_FULL=9.7.2
    LOGIN_RC=0; BACKUP_RC=0; STOP_RC=0; REPO_RC=0; PKG_RC=0; START_RC=0; READY_RC=0
    FORCE=0; DRY_RUN=0; ASSUME_YES=1
    OPT=()
    unset OPT[db] OPT[db_version]
    FAKE_DB_TYPE=mysql; FAKE_PKG=mysql-community-server; FAKE_UNIT=mysqld
}

echo '== 1) 计划：MySQL 8.4 → 9.7 通过并显示关键信息 =='
reset_case
run_plan 9.7; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '0' '8.4 → 9.7 计划通过'
eq "$DBU_TYPE" 'mysql' '记录实例类型'
eq "$DBU_CUR_BRANCH" '8.4' '记录当前分支'
eq "$DBU_TARGET" '9.7' '记录目标分支'
has "$out" '8.4.13' '计划显示真实补丁版本'
has "$out" '脚本托管' '计划标注托管归属'
has "$out" '数据字典升级不可逆' '计划给出不可逆警告'
has "$out" 'db-pre-upgrade' '计划显示备份目录'
has "$(cat "$ACTIONS")" 'detect-os' '缺少 OS_* 时先做系统识别'

echo '== 2) 同分支 / 非法版本 / 降级均被拒绝 =='
run_plan 8.4; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '1' '同分支返回失败'
has "$out" '同分支' '提示改用 upgrade'
run_plan 11.8; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '1' '不在清单内的版本失败'
has "$out" '不在允许清单内' '提示允许清单'
run_plan 8.3; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '1' '低版本失败'
has "$out" '不在允许清单内' '低版本先被清单拦截'

echo '== 3) --db 类型不一致拒绝 =='
reset_case
OPT[db]=mariadb
run_plan 9.7; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '1' '类型不一致失败'
has "$out" 'MySQL ↔ MariaDB 切换' '说明切换需备份重装'

echo '== 4) MariaDB 必须逐个大版本：10.11 → 12.3 默认拒绝，--force 放行 =='
reset_case
FAKE_DB_TYPE=mariadb; FAKE_PKG=MariaDB-server; FAKE_UNIT=mariadb
rm -f "$STATE_DIR/state"/db-*
printf '10.11\n' >"$STATE_DIR/state/db-mariadb-10.11"
printf 'MariaDB-server\n' >"$STATE_DIR/state/db-mariadb-10.11-pkg"
printf 'mariadb\n' >"$STATE_DIR/state/db-mariadb-unit"
BIN_VERSION=10.11.14
run_plan 12.3; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '1' '跳过 11.4 被拒绝'
has "$out" '下一站是 11.4' '指出下一站'
FORCE=1
run_plan 12.3; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '0' '--force 允许跨过中间版本'
has "$out" '逐个大版本升级' '--force 仍给出提示'

echo '== 5) 非脚本托管实例默认拒绝，--force 可接管 =='
reset_case
rm -f "$STATE_DIR/state"/db-*
run_plan 9.7; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '1' '非托管默认拒绝'
has "$out" '不是本脚本安装' '说明托管归属'
FORCE=1
run_plan 9.7; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '0' '--force 允许接管'

echo '== 6) 凭据密码登录失败：备份必失败，升级在动系统前中止 =='
reset_case
LOGIN_RC=1
run_plan 9.7; rc=$PLAN_RC; out=$(cat "$TMP/plan.out")
eq "$rc" '1' '登录失败时计划失败'
has "$out" 'db-passwd' '给出修复密码入口'
LOGIN_RC=0

echo '== 7) dry-run：只打印计划，零动作 =='
reset_case
DRY_RUN=1
out=$(do_db_upgrade 9.7 2>&1); rc=$?
eq "$rc" '0' 'dry-run 返回 0'
has "$out" 'dry-run' '明确 dry-run 未执行'
[[ ! -s $ACTIONS ]] && ok 'dry-run 未调用任何执行函数' || bad "dry-run 仍有动作：$(cat "$ACTIONS")"

echo '== 8) MySQL 执行顺序：备份 → 停服 → 强制切源 → 换包 → 启动 → 状态 =='
reset_case
FORCE=1
out=$(do_db_upgrade 9.7 2>&1); rc=$?
eq "$rc" '0' 'MySQL 升级返回 0'
ACTS=$(cat "$ACTIONS")
has "$ACTS" 'stop' '先停服'
has "$ACTS" 'repo:mysql:9.7:force=1' '切仓库时强制按目标版本重写'
has "$ACTS" 'pkg:mysql-community-server' '升级服务端包'
has "$ACTS" 'start:mysqld' '启动服务'
has "$(cat "$LOGINS")" 'pass-login' '回读验证 root 登录'
not_has "$ACTS" 'mariadb-upgrade' 'MySQL 不跑 mariadb-upgrade'
not_has "$ACTS" 'rpm-remove' 'MySQL 不先卸旧包'
eq "$(cat "$STATE_DIR/state/db-mysql-9.7" 2>/dev/null)" '9.7' '写入新版本状态'
eq "$(cat "$STATE_DIR/state/db-mysql-9.7-pkg" 2>/dev/null)" 'mysql-community-server' '写入新包名状态'
[[ ! -e $STATE_DIR/state/db-mysql-8.4 ]] && ok '清理旧版本状态' || bad '旧版本状态残留'
gzip -t "$OG_BACKUP_DIR/db-pre-upgrade/db-pre.sql.gz" 2>/dev/null && ok '升级前备份可解压' || bad '升级前备份损坏'
has "$out" '数据库已升级' '输出升级完成'

echo '== 9) MariaDB：启动后执行 mariadb-upgrade，仍写新状态 =='
reset_case
FAKE_DB_TYPE=mariadb; FAKE_PKG=MariaDB-server; FAKE_UNIT=mariadb
rm -f "$STATE_DIR/state"/db-*
printf '11.4\n' >"$STATE_DIR/state/db-mariadb-11.4"
printf 'MariaDB-server\n' >"$STATE_DIR/state/db-mariadb-11.4-pkg"
printf 'mariadb\n' >"$STATE_DIR/state/db-mariadb-unit"
BIN_VERSION=11.4.5
NEW_FULL=11.8.2
FORCE=1
out=$(do_db_upgrade 11.8 2>&1); rc=$?
eq "$rc" '0' 'MariaDB 11.4 → 11.8 成功'
ACTS=$(cat "$ACTIONS")
has "$ACTS" 'repo:mariadb:11.8:force=1' 'MariaDB 强制切源'
has "$ACTS" 'rpm-remove:' 'RPM 大版本先移除旧包'
has "$ACTS" 'MariaDB-client' '旧 MariaDB 客户端包一并移除'
before "$ACTS" 'rpm-remove:' 'pkg:MariaDB-server' '先移除旧包再安装新包'
has "$ACTS" 'start:mariadb' '启动 MariaDB'
has "$ACTS" 'mariadb-upgrade:' '执行系统表升级'
has "$ACTS" '--protocol=tcp' '系统表升级复用凭据 TCP 登录'
eq "$(cat "$STATE_DIR/state/db-mariadb-11.8" 2>/dev/null)" '11.8' 'MariaDB 新状态'

echo '== 9b) 旧 RPM 包移除失败：不装新包，尝试恢复原服务并给出备份提示 =='
reset_case
FAKE_DB_TYPE=mariadb; FAKE_PKG=MariaDB-server; FAKE_UNIT=mariadb
rm -f "$STATE_DIR/state"/db-*
printf '11.4\n' >"$STATE_DIR/state/db-mariadb-11.4"
printf 'MariaDB-server\n' >"$STATE_DIR/state/db-mariadb-11.4-pkg"
printf 'mariadb\n' >"$STATE_DIR/state/db-mariadb-unit"
BIN_VERSION=11.4.5
NEW_FULL=11.8.2
FORCE=1
RPM_RM_RC=1
out=$(do_db_upgrade 11.8 2>&1); rc=$?
eq "$rc" '1' '旧包移除失败返回 1'
ACTS=$(cat "$ACTIONS")
not_has "$ACTS" 'pkg:' '旧包移除失败不装新包'
has "$ACTS" 'start:mariadb' '尝试恢复原服务'
has "$out" '旧包未完全移除' '明确旧包移除失败'
has "$out" '升级前备份' '给出备份恢复提示'

echo '== 10) 备份失败：不得停服 / 切源 / 装包 =='
reset_case
FORCE=1
BACKUP_RC=1
out=$(do_db_upgrade 9.7 2>&1); rc=$?
eq "$rc" '1' '备份失败返回失败'
ACTS=$(cat "$ACTIONS")
not_has "$ACTS" 'stop' '备份失败不停服'
not_has "$ACTS" 'repo:' '备份失败不切源'
not_has "$ACTS" 'pkg:' '备份失败不装包'
has "$out" '备份失败' '明确备份失败'

echo '== 11) 装包后版本未变：不启动新版本，恢复原服务并失败 =='
reset_case
FORCE=1
NEW_FULL=8.4.15
out=$(do_db_upgrade 9.7 2>&1); rc=$?
eq "$rc" '1' '版本未达目标时失败'
has "$out" '不是目标 9.7' '指出实际版本未变'
ACTS=$(cat "$ACTIONS")
has "$ACTS" 'start:mysqld' '尝试恢复原服务'
[[ ! -e $STATE_DIR/state/db-mysql-9.7 ]] && ok '失败不写新版本状态' || bad '失败仍写了新状态'

echo '== 11b) 仓库切换失败：恢复原服务、不装包、不写新状态 =='
reset_case
FORCE=1
REPO_RC=1
out=$(do_db_upgrade 9.7 2>&1); rc=$?
eq "$rc" '1' '仓库切换失败返回 1'
ACTS=$(cat "$ACTIONS")
has "$ACTS" 'start:mysqld' '仓库失败后尝试恢复原服务'
not_has "$ACTS" 'pkg:' '仓库失败不装包'
has "$out" '仓库切换失败' '明确仓库失败'
[[ ! -e $STATE_DIR/state/db-mysql-9.7 ]] && ok '仓库失败不写新状态' || bad '仓库失败仍写了新状态'

echo '== 12) db_server_pkg 首选包名 =='
PKG_MGR=dnf
eq "$(db_server_pkg mysql)" 'mysql-community-server' 'MySQL yum 包名'
eq "$(db_server_pkg mariadb)" 'MariaDB-server' 'MariaDB yum 包名'
PKG_MGR=apt
eq "$(db_server_pkg mariadb)" 'mariadb-server' 'MariaDB apt 包名'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
