#!/usr/bin/env bash
# ===========================================================================
# OneGhost 证书续期（由 systemd timer / cron 每日调用，也可手工运行）
#   sudo bash tools/renew-all.sh                      续期全部
#   sudo bash tools/renew-all.sh --domain example.com 只续期一个
#   sudo bash tools/renew-all.sh --force             强制续签（注意 CA 限流）
#   sudo bash tools/renew-all.sh --quiet             静默（定时任务用）
#
# 失败判定有两层，避免"acme.sh 返回 0 但证书其实没换上"的假成功：
#   1) acme.sh --renew 退出码；
#   2) 续期后证书剩余有效期是否仍低于 RENEW_REMIND_DAYS。
# 任一异常都会通过 config/notify.conf 配置的通道推送告警（默认 12h 节流）。
# ===========================================================================
# 解释器守卫（POSIX 语法，必须位于所有 bash 特性之前）
# systemd timer / cron 已显式使用 /bin/bash；这里兜住手工误用 `sh renew-all.sh`。
if [ -z "${BASH_VERSION:-}" ]; then
    if [ -r "$0" ] && command -v bash >/dev/null 2>&1 \
       && [ "${ONEGHOST_REEXEC:-}" != "$0" ]; then
        export ONEGHOST_REEXEC="$0"
        exec bash "$0" "$@"
    fi
    printf '%s\n' '[FAIL] 续期脚本只能用 bash 运行：bash ./tools/renew-all.sh' >&2
    exit 1
fi

set -uo pipefail
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OG_ROOT="$(cd "$TOOLS_DIR/.." && pwd)"
# shellcheck disable=SC1091
. "$OG_ROOT/lib/common.sh"

CONFIG_FILE="$OG_CONFIG_DIR/versions.conf"
DOMAIN_FILTER=""
FORCE=0
QUIET=0
# 需要取值的选项：漏写参数时立刻退出，避免 shift 2 在只剩一个参数时原地打转
_rotakes_value() { case $1 in --config|--domain) return 0 ;; esac; return 1; }
while (($#)); do
    if _rotakes_value "$1" && { (($# < 2)) || [[ -z ${2:-} ]]; }; then
        printf '[FAIL] 选项 %s 缺少参数值\n' "$1" >&2
        exit 2
    fi
    case $1 in
        --config)  CONFIG_FILE=${2:-}; shift 2 ;;
        --domain)  DOMAIN_FILTER=${2:-}; shift 2 ;;
        --force)   FORCE=1; shift ;;
        --quiet)   QUIET=1; shift ;;
        -h|--help) printf '用法: renew-all.sh [--config FILE] [--domain NAME] [--force] [--quiet]\n'; exit 0 ;;
        *) printf '未知参数: %s\n' "$1" >&2; exit 2 ;;
    esac
done

OG_QUIET=$QUIET
ws_init "$CONFIG_FILE"
# shellcheck disable=SC1091
. "$OG_LIB_DIR/notify.sh"
# shellcheck disable=SC1091
. "$OG_LIB_DIR/https.sh"
[[ -d /run/systemd/system ]] && HAS_SYSTEMD=1 || HAS_SYSTEMD=0

acme() { "$ACME_HOME/acme.sh" "$@"; }
meta_get() { grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2-; }

# ---------- 单实例锁（timer 与 cron 同时存在时也不会并发）----------
mkdir -p "$STATE_DIR"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$STATE_DIR/renew.lock"
    flock -n 9 || { log_warn '已有续期任务在运行，本次退出'; exit 0; }
else
    LOCK_DIR="$STATE_DIR/renew.lock.d"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        # 上次进程被 SIGKILL / 断电杀死时 trap 不会执行，锁目录会永久残留，
        # 之后的续期全部被跳过（证书静默过期）。检查 pid 与 mtime，确认是陈锁就清掉重试。
        old_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || printf '')
        stale=0
        if [[ ${old_pid:-} =~ ^[0-9]+$ ]]; then
            kill -0 "$old_pid" 2>/dev/null || stale=1
        else
            stale=1
        fi
        if [[ ${stale:-0} -eq 0 ]] && command -v find >/dev/null 2>&1; then
            # 没有 pid 记录或记录不可信时，用 2 小时 mtime 兜底
            [[ -n $(find "$LOCK_DIR" -maxdepth 0 -mmin +120 2>/dev/null) ]] && stale=1
        fi
        if (( stale )); then
            # 锁目录里已写有 pid 文件，rmdir 对非空目录必然失败（等于永远清不掉）。
            # 只有判定为陈锁（进程已死 / 超时）才允许 rm -rf，活锁不动。
            rm -rf -- "$LOCK_DIR" 2>/dev/null || true
            mkdir "$LOCK_DIR" 2>/dev/null || { log_warn '已有续期任务在运行，本次退出'; exit 0; }
        else
            log_warn '已有续期任务在运行，本次退出'
            exit 0
        fi
    fi
    printf '%s\n' "$$" >"$LOCK_DIR/pid" 2>/dev/null || true
    trap 'rm -rf "$LOCK_DIR" 2>/dev/null || true' EXIT
fi

[[ -x $ACME_HOME/acme.sh ]] || { log_error "acme.sh 未安装：$ACME_HOME"; exit 1; }
if [[ ! -d $STATE_DIR/certs ]] || ! compgen -G "$STATE_DIR/certs/*" >/dev/null; then
    log_info '暂无证书记录，无需续期'
    exit 0
fi

failures=()
ok_list=()
total=0
reload_needed=0
declare -A reload_cmds=()

for meta in "$STATE_DIR"/certs/*; do
    [[ -f $meta ]] || continue
    domain=$(meta_get "$meta" domain)
    primary=$(meta_get "$meta" primary)
    fullchain=$(meta_get "$meta" fullchain)
    privkey=$(meta_get "$meta" privkey)
    ca=$(meta_get "$meta" ca)
    reloadcmd=$(meta_get "$meta" reloadcmd)
    [[ -n $domain && -n $primary ]] || { log_warn "跳过无效元数据：$meta"; continue; }
    [[ -n $DOMAIN_FILTER && $domain != "$DOMAIN_FILTER" ]] && continue
    total=$((total + 1))
    log_step "续期检查：$domain"

    before_fp=''
    src_cert=''
    src_cert=$(https_acme_cert_path "$primary" 2>/dev/null || printf '')
    [[ -n $src_cert ]] && before_fp=$(https_cert_fingerprint "$src_cert" 2>/dev/null || printf '')

    local_args=(--renew -d "$primary" --server "${ca:-letsencrypt}")
    (( FORCE == 1 )) && local_args+=(--force)
    renew_rc=0
    acme "${local_args[@]}" >>"$OG_LOG" 2>&1 || renew_rc=$?
    if (( renew_rc == 2 )); then
        # acme.sh 的 RENEW_SKIP=2 表示「证书仍在有效期内，跳过签发」——
        # 不是失败。以前这里按失败处理，健康证书每天都会被告警刷一次。
        log_info "$domain 证书仍在有效期内，acme.sh 跳过续期（exit 2）"
        renew_rc=0
    elif (( renew_rc != 0 )); then
        failures+=("$domain：acme.sh --renew 执行失败")
        log_error "$domain 续期命令失败"
        continue
    fi

    # 只有证书真的换了才重新部署：未到期时 acme.sh 返回 0 但文件不变，
    # 以前每天都会 install-cert + reload 一次，白白抖动线上的 worker。
    changed=0
    if (( FORCE == 1 )); then
        changed=1
    elif [[ -n $src_cert ]]; then
        after_fp=$(https_cert_fingerprint "$src_cert" 2>/dev/null || printf '')
        [[ -n $before_fp && $before_fp == "$after_fp" ]] || changed=1
    else
        # 定位不到 acme.sh 的证书副本时保守重新部署（install-cert 幂等）
        changed=1
    fi
    if (( changed == 0 )); then
        log_info "$domain 证书未变化，跳过部署与 reload"
    elif [[ -n $fullchain && -n $privkey ]]; then
        # reloadcmd 用 true：部署与 reload 分离，最后统一 reload 一次
        if ! acme --install-cert -d "$primary" \
                --fullchain-file "$fullchain" --key-file "$privkey" \
                --reloadcmd true >>"$OG_LOG" 2>&1; then
            failures+=("$domain：证书部署到 $fullchain 失败")
            continue
        fi
        reload_cmds["${reloadcmd:-$NGINX_BIN -c $NGINX_CONF -s reload}"]=1
        reload_needed=1
    fi

    # 第二层判定：证书剩余天数
    days='?'
    if [[ -s $fullchain ]]; then
        end=$(openssl x509 -in "$fullchain" -noout -enddate 2>/dev/null | cut -d= -f2-)
        if [[ -n $end ]]; then
            epoch=$(date -d "$end" +%s 2>/dev/null || printf '')
            [[ -n $epoch ]] && days=$(( (epoch - $(date +%s)) / 86400 ))
        fi
        if [[ $days == '?' ]]; then
            failures+=("$domain：无法解析证书到期时间")
            continue
        fi
        if (( days < RENEW_REMIND_DAYS )); then
            failures+=("$domain：续期后仅剩 ${days} 天（阈值 ${RENEW_REMIND_DAYS} 天），证书可能未真正更新")
            log_warn "$domain 证书剩余 ${days} 天，低于阈值"
            continue
        fi
    else
        failures+=("$domain：证书文件缺失 $fullchain")
        continue
    fi

    ok_list+=("$domain（剩余 ${days} 天）")
    log_info "$domain 续期检查通过，剩余 ${days} 天"
done

# 本次有新证书才 reload；多张证书同时续期也只触发一次（按 reloadcmd 去重）
if (( reload_needed )); then
    for cmd in "${!reload_cmds[@]}"; do
        if bash -c "$cmd" >>"$OG_LOG" 2>&1; then
            log_info "已 reload：$cmd"
        else
            failures+=("证书已部署，但 reload 命令失败：$cmd")
            log_error "reload 失败：$cmd"
        fi
    done
fi

if (( total == 0 )); then
    log_info "没有匹配的证书记录（--domain ${DOMAIN_FILTER:-未指定}）"
    exit 0
fi

body=$(printf '主机: %s\n时间: %s\n检查数量: %s\n成功: %s\n失败: %s\n' \
    "$(hostname)" "$(date -Iseconds)" "$total" "${#ok_list[@]}" "${#failures[@]}")
body=$(printf '%s\n\n修复建议:\n  1. 查看日志 %s 中 acme.sh 的原始报错；\n  2. 手工重试：sudo bash %s/renew-all.sh --domain <域名>；\n  3. 检查 80 端口、DNS 解析、ACME 账户邮箱、CA 限流；\n  4. 确认 nginx 已 reload：sudo nginx -t && sudo systemctl reload nginx。\n' \
    "$body" "$OG_LOG" "$TOOLS_DIR")

if ((${#failures[@]} > 0)); then
    {
        printf '%s\n\n失败明细:\n' "$body"
        printf '  - %s\n' "${failures[@]}"
        [[ ${#ok_list[@]} -gt 0 ]] && { printf '\n正常证书:\n'; printf '  - %s\n' "${ok_list[@]}"; }
    } > "$STATE_DIR/last-renew-report.txt"
    notify_send CRITICAL "证书续期失败（${#failures[@]} 个域名）" \
        "$(cat "$STATE_DIR/last-renew-report.txt")" "renew-fail"
    log_error "续期完成，${#failures[@]} 个域名异常；报告：$STATE_DIR/last-renew-report.txt"
    exit 1
fi

notify_send SUCCESS "证书续期正常（${total} 个域名）" "$body" "renew-ok"
log_info "全部 ${total} 个证书状态正常"
exit 0
