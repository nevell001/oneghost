#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 告警模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# 通知模块：续期失败 / 安装异常时推送。任何通知失败都只告警，绝不中断主流程。
# 依赖 common.sh 提供的 log_*、STATE_DIR、WS_LOG。
# NOTIFY_SENT=1 表示「至少有一个通道真的发送成功」——只有成功才写节流时间戳，
# 否则网络/配置错误会让告警在 12 小时内被永久静音。
NOTIFY_SENT=0

notify_json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

# 同一类告警的节流：返回 0 = 允许发送，1 = 仍在冷却期
notify_throttle() {
    local key=$1
    key=${key//[^A-Za-z0-9_.-]/_}
    local f="$STATE_DIR/notify/$key.last"
    [[ -f $f ]] || return 0
    local last now
    last=$(cat "$f" 2>/dev/null || printf '0')
    now=$(date +%s)
    [[ ${last:-0} =~ ^[0-9]+$ ]] || last=0
    (( now - last >= NOTIFY_THROTTLE_SECONDS )) && return 0
    return 1
}

notify_mark_sent() {
    local key=$1
    key=${key//[^A-Za-z0-9_.-]/_}
    mkdir -p "$STATE_DIR/notify"
    date +%s > "$STATE_DIR/notify/$key.last"
}

notify_webhook() {
    [[ -n ${NOTIFY_WEBHOOK_URL:-} ]] || {
        log_warn "提醒通道 webhook 已启用但未配置 NOTIFY_WEBHOOK_URL，跳过"
        return 0
    }
    command -v curl >/dev/null 2>&1 || { log_warn "缺少 curl，无法发送 webhook"; return 0; }

    local text="$1" payload
    text="[oneghost@$(hostname)] $text"
    case ${NOTIFY_WEBHOOK_TYPE:-generic} in
        wecom)
            payload=$(printf '{"msgtype":"text","text":{"content":"%s"}}' "$(notify_json_escape "$text")") ;;
        dingtalk)
            [[ -n ${NOTIFY_WEBHOOK_KEYWORD:-} ]] && text="$NOTIFY_WEBHOOK_KEYWORD $text"
            # 加签（可选）：机器人启用了「加签」时，必须在 URL 上追加
            # &timestamp=<毫秒>&sign=<签名>，否则钉钉返回 310000 sign not match。
            # 算法：stringToSign = timestamp + "\n" + secret，
            #       HMAC-SHA256(secret, stringToSign) → base64 → urlencode。
            # 之前 NOTIFY_WEBHOOK_SECRET 只在 conf 里定义、代码从未读取，
            # 配了等于没配（钉钉侧照样拒收），属于「配置项存在性谎言」。
            if [[ -n ${NOTIFY_WEBHOOK_SECRET:-} ]]; then
                local _ts _sign
                _ts=$(( $(date +%s) * 1000 ))
                _sign=$(printf '%s\n%s' "$_ts" "$NOTIFY_WEBHOOK_SECRET" \
                    | openssl dgst -sha256 -hmac "$NOTIFY_WEBHOOK_SECRET" -binary 2>/dev/null \
                    | base64 | tr -d '\n')
                if [[ -n $_sign ]]; then
                    # base64 结果需 URL 编码：+ / = 在 query 里有特殊含义
                    _sign=$(printf '%s' "$_sign" | sed -e 's/+/%2B/g' -e 's|/|%2F|g' -e 's/=/%3D/g')
                    case $NOTIFY_WEBHOOK_URL in
                        *\?*) NOTIFY_WEBHOOK_URL="${NOTIFY_WEBHOOK_URL}&timestamp=${_ts}&sign=${_sign}" ;;
                        *)    NOTIFY_WEBHOOK_URL="${NOTIFY_WEBHOOK_URL}?timestamp=${_ts}&sign=${_sign}" ;;
                    esac
                else
                    log_warn '钉钉加签失败（缺 openssl）：本次按未加签发送，机器人若启用加签会被拒收'
                fi
            fi
            payload=$(printf '{"msgtype":"text","text":{"content":"%s"}}' "$(notify_json_escape "$text")") ;;
        feishu)
            payload=$(printf '{"msg_type":"text","content":{"text":"%s"}}' "$(notify_json_escape "$text")") ;;
        slack|generic|*)
            payload=$(printf '{"text":"%s"}' "$(notify_json_escape "$text")") ;;
    esac

    local tmp cfg; tmp=$(mktemp); cfg=$(mktemp)
    # webhook 地址本身就是凭据：写进 600 的临时 curl 配置，避免出现在 ps 命令行里
    chmod 600 "$cfg"
    printf 'url = "%s"\n' "${NOTIFY_WEBHOOK_URL//\"/\\\"}" > "$cfg"
    local code
    code=$(curl -sS -o "$tmp" -w '%{http_code}' --max-time "${NOTIFY_TIMEOUT:-10}" \
        -H 'Content-Type: application/json' -X POST --data "$payload" \
        --config "$cfg" 2>>"$WS_LOG") || code="000"
    rm -f "$cfg"
    if [[ $code == 2* ]]; then
        NOTIFY_SENT=1
        log_info "Webhook 提醒已发送 (HTTP $code)"
    else
        log_warn "Webhook 提醒失败 (HTTP $code): $(head -c 200 "$tmp" 2>/dev/null)"
    fi
    rm -f "$tmp"
}

notify_mail() {
    [[ -n ${NOTIFY_MAIL_TO:-} ]] || {
        log_warn "提醒通道 mail 已启用但未配置 NOTIFY_MAIL_TO，跳过"
        return 0
    }
    local subject="$1" body="$2" bin=${NOTIFY_MAIL_BIN:-auto}
    # 发件地址留空时在发送期计算，避免把 $(hostname) 写进 config/*.conf
    # （配置文件只允许变量赋值；带命令替换的配置会被 config check 判失败）
    local from_addr=${NOTIFY_MAIL_FROM:-}
    [[ -n $from_addr ]] || from_addr="oneghost@$(hostname -f 2>/dev/null || hostname 2>/dev/null || printf localhost)"
    if [[ $bin == auto ]]; then
        for c in mail sendmail msmtp; do
            if command -v "$c" >/dev/null 2>&1; then bin=$c; break; fi
        done
    fi
    if [[ $bin == auto ]] || ! command -v "$bin" >/dev/null 2>&1; then
        log_warn "未找到可用的邮件发送程序（mail/sendmail/msmtp），跳过邮件提醒"
        return 0
    fi
    case $bin in
        mail)
            # 注意：Debian 的 bsd-mailx 里 -r 是「read」而非 From，传 From 会被当成收件人。
            # 这里只用标准 -s；From 由 MTA 或 sendmail/msmtp 分支的头控制。
            printf '%s\n' "$body" | mail -s "$subject" "$NOTIFY_MAIL_TO" 2>>"$WS_LOG" \
                && { NOTIFY_SENT=1; log_info "邮件提醒已发送至 $NOTIFY_MAIL_TO"; } \
                || log_warn "邮件提醒发送失败（检查本机 MTA）" ;;
        sendmail)
            { printf 'To: %s\nFrom: %s\nSubject: %s\n\n' \
                "$NOTIFY_MAIL_TO" "$from_addr" "$subject"
              printf '%s\n' "$body"; } | sendmail -t 2>>"$WS_LOG" \
                && { NOTIFY_SENT=1; log_info "邮件提醒已发送"; } || log_warn "邮件提醒发送失败" ;;
        msmtp)
            { printf 'To: %s\nFrom: %s\nSubject: %s\n\n' \
                "$NOTIFY_MAIL_TO" "$from_addr" "$subject"
              printf '%s\n' "$body"; } | msmtp -t 2>>"$WS_LOG" \
                && { NOTIFY_SENT=1; log_info "邮件提醒已发送"; } || log_warn "邮件提醒发送失败" ;;
    esac
}

# notify_send <级别> <主题> <正文> [节流key]
# 失败类告警自动节流；级别 SUCCESS 且 NOTIFY_ON_FAILURE_ONLY=yes 时不发送。
notify_send() {
    local level=$1 subject=$2 body=$3 key=${4:-}
    log_info "通知事件 [$level] $subject"

    if [[ $level == SUCCESS && ${NOTIFY_ON_FAILURE_ONLY:-yes} == yes ]]; then
        return 0
    fi
    if [[ -n $key ]] && ! notify_throttle "$key"; then
        log_info "同类告警仍在冷却期，跳过推送（$key）"
        return 0
    fi

    NOTIFY_SENT=0
    local ch
    local IFS=','
    for ch in ${NOTIFY_CHANNELS:-none}; do
        ch=$(printf '%s' "$ch" | tr -d '[:space:]')
        case $ch in
            webhook) notify_webhook "$(printf '%s\n%s' "$subject" "$body")" ;;
            mail)    notify_mail "[OneGhost][$level] $subject" "$body" ;;
            none|'') : ;;
            *)       log_warn "未知通知通道: $ch" ;;
        esac
    done
    if [[ -n $key && $NOTIFY_SENT == 1 ]]; then
        notify_mark_sent "$key"
    elif [[ -n $key ]]; then
        log_warn "提醒通道均未发送成功：本次不写节流时间戳，下次失败仍会继续尝试"
    fi
    return 0
}
