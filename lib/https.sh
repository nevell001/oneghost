#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost HTTPS 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# HTTPS：acme.sh 申请 / 部署证书 / SSL 虚拟主机 / 自动续期 / 续期失败提醒
# 续期统一由 tools/renew-all.sh 托管（systemd timer 或 cron），
# 不启用 acme.sh 自带 cron，避免两条定时任务重复续期。

ACME_TARBALL_URL=${ACME_TARBALL_URL:-https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/tags/v3.1.8}
acme() { "$ACME_HOME/acme.sh" "$@"; }

# 固定哈希校验：预期值来自 config/mirrors.conf（tools/sync-acme.sh 同步）。
# 任何来源下载后都必须过这一关，避免把未知内容以 root 执行。
_https_verify_sha256() {
    local file=$1 expected=${2:-} label=$3 actual
    expected=${expected,,}
    if [[ -z $expected ]]; then
        die "${label} 未配置 SHA256：拒绝使用无法校验的内容（请在 config/mirrors.conf 固定哈希，或用 tools/sync-acme.sh 同步）"
    fi
    if [[ ! $expected =~ ^[0-9a-f]{64}$ ]]; then
        die "${label} SHA256 配置格式非法（需 64 位十六进制）：$expected"
    fi
    actual=$(sha256sum -- "$file" 2>/dev/null | awk '{print $1}')
    if [[ $actual == "$expected" ]]; then
        log_info "${label} SHA256 校验通过"
        return 0
    fi
    # 缓存按预期哈希命名，下载前又优先复用；不删掉坏包会让每次重跑都读到同一份内容。
    if [[ -n $actual ]]; then
        if rm -f -- "$file" 2>/dev/null; then
            die "${label} SHA256 校验不通过（期望 $expected，实际 $actual）：$file 可能来自旧版本或已被篡改，已删除缓存；重跑会重新下载，或运行 tools/sync-acme.sh 更新固定版本"
        fi
        die "${label} SHA256 校验不通过（期望 $expected，实际 $actual）：$file 可能来自旧版本或已被篡改；删除缓存失败，请手工删除该文件后重跑"
    fi
    die "${label} 无法计算 SHA256（sha256sum 不可用或文件不可读）：$file"
}

# 备用下载源：官方候选全失败后，再逐个试 mirrors.conf 里的备用地址。
# 典型场景：国际线路访问 github.com 超时，但 gitee 镜像可达 —— 以前只在 --mirror cn
# 时才会尝试 Gitee，用户选「国际」就直接卡死在证书这一步。
# 用法：_https_try_urls <目标文件> <描述> <是否 tarball(1/0)> <url...>
_https_try_urls() {
    local dest=$1 desc=$2 is_tar=$3; shift 3
    local u rc
    for u in "$@"; do
        [[ -n $u ]] || continue
        log_warn "主下载源不可用，尝试备用源：$u"
        if curl -fsSL --retry 2 --retry-delay 1 --connect-timeout 10 \
                --max-time "${MIRROR_DOWNLOAD_TIMEOUT:-300}" -o "${dest}.part" "$u" 2>>"${OG_LOG:-/dev/null}"; then
            if [[ $is_tar == 1 ]]; then
                ws_tar_validate "${dest}.part"; rc=$?
                if (( rc != 0 )); then
                    if (( rc == 1 )); then
                        log_warn "备用源 tarball 含绝对路径或 .. 成员，跳过：$u"
                    else
                        log_warn "备用源返回的不是有效 tarball，跳过：$u"
                    fi
                    rm -f "${dest}.part"
                    continue
                fi
            fi
            mv -f "${dest}.part" "$dest" || continue
            MIRROR_USED_URL=$u
            log_info "备用下载成功：$desc（来源 $u）"
            return 0
        fi
        rm -f "${dest}.part"
    done
    return 1
}

# 读取已安装 acme.sh 的版本（优先 --version，其次脚本里的 VER=）。
_https_acme_version() {
    local f="$ACME_HOME/acme.sh" out=''
    [[ -f $f ]] || return 0
    out=$("$f" --version 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | tail -n1 || true)
    [[ -n $out ]] || out=$(sed -n 's/^VER=//p' "$f" 2>/dev/null | head -n1 || true)
    printf '%s' "${out#v}"
}

# 0 = a 比 b 旧（sort -V 语义）。
_https_version_lt() {
    local a=${1:-} b=${2:-}
    [[ -n $a && -n $b && $a != "$b" ]] || return 1
    [[ $(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n1) == "$b" ]]
}

_https_acme_provenance_file() {
    printf '%s/.oneghost-provenance' "$ACME_HOME"
}

# 记录复用 / 新装 acme.sh 的版本与哈希，方便事后审计来源。
_https_record_acme_provenance() {
    local source=${1:-unknown} f ver hash
    [[ -x $ACME_HOME/acme.sh ]] || return 0
    f=$(_https_acme_provenance_file)
    ver=$(_https_acme_version)
    hash=$(sha256sum -- "$ACME_HOME/acme.sh" 2>/dev/null | awk '{print $1}' || true)
    {
        printf 'ACME_SOURCE=%s\n' "$source"
        printf 'ACME_VERSION=%s\n' "${ver:-unknown}"
        printf 'ACME_SHA256=%s\n' "${hash:-unknown}"
        printf 'RECORDED_AT="%s"\n' "$(date -Iseconds)"
    } >"$f" 2>/dev/null || return 0
    chmod 600 -- "$f" 2>/dev/null || true
    log_info "acme.sh 来源记录：版本 ${ver:-未知}，SHA256 ${hash:0:16}…（$f）"
    return 0
}

# 复用已有 acme.sh 前的来源校验：记录版本 / 哈希；版本过旧或哈希偏离固定版本时告警，
# 但不擅自删除用户安装（需要重装必须显式 --force-reinstall-acme）。
_https_check_existing_acme() {
    local ver min hash expected
    ver=$(_https_acme_version)
    hash=$(sha256sum -- "$ACME_HOME/acme.sh" 2>/dev/null | awk '{print $1}' || true)
    _https_record_acme_provenance existing || true
    min=${ACME_MIN_VERSION:-3.0.0}
    if [[ -z $ver ]]; then
        log_warn "无法读取已存在 acme.sh 的版本（$ACME_HOME/acme.sh）；请确认来源，必要时加 --force-reinstall-acme"
    elif _https_version_lt "$ver" "$min"; then
        log_warn "已存在 acme.sh 版本过旧（${ver} < ACME_MIN_VERSION ${min}）；建议加 --force-reinstall-acme 重装固定版本"
    fi
    expected=${ACME_SINGLE_SHA256:-}
    if [[ -n $expected && -n $hash && ${hash,,} != "${expected,,}" ]]; then
        log_warn "已存在 acme.sh 的 SHA256 与当前固定版本不一致（${hash:0:16}…）；如非自行升级请加 --force-reinstall-acme"
    fi
}

https_install_acme() {
    local email=${1:-} tarball src="" d fallback_dir single rc
    local tarball_expect=${ACME_TARBALL_SHA256:-} single_expect=${ACME_SINGLE_SHA256:-}
    local force_reinstall=0
    if declare -p OPT >/dev/null 2>&1 && [[ ${OPT[force_reinstall_acme]:-0} == 1 ]]; then
        force_reinstall=1
    fi
    if [[ -x $ACME_HOME/acme.sh ]]; then
        if (( force_reinstall )); then
            local backup="$ACME_HOME/acme.sh.oneghost-bak.$(date +%s)"
            cp -p -- "$ACME_HOME/acme.sh" "$backup" 2>/dev/null \
                || log_warn "备份旧 acme.sh 失败，将继续覆盖：$ACME_HOME/acme.sh"
            log_warn "--force-reinstall-acme：将重新安装固定版本 acme.sh（账户 / 证书目录保留，旧脚本备份：$backup）"
        else
            _https_check_existing_acme
            log_info "acme.sh 已安装：$ACME_HOME（跳过；需要重装请加 --force-reinstall-acme）"
            return 0
        fi
    fi
    log_step '安装 acme.sh（下载到本地后执行，不使用 curl|sh 管道）'
    # acme.sh 安装脚本以 root 执行：哈希缺失/格式错误时在联网前就拒绝。
    tarball_expect=${tarball_expect,,}
    if [[ ! $tarball_expect =~ ^[0-9a-f]{64}$ ]]; then
        die 'ACME_TARBALL_SHA256 未配置或格式非法：拒绝安装无法校验的 acme.sh（请在 config/mirrors.conf 固定哈希，或运行 tools/sync-acme.sh）'
    fi
    # 缓存按预期哈希命名：版本升级后不会误用旧包，也不会出现「旧缓存 + 新哈希」死循环
    tarball="$SRC_CACHE_DIR/acme.sh-${tarball_expect:0:12}.tar.gz"
    if [[ ! -f $tarball ]]; then
        # 最终兜底的候选路径：仓库内 vendor/ 固定 tarball（与哈希清单同一份）。
        # git clone 本仓库的机器手里就有同一份文件，Gitee 对匿名 raw 下载加锁后
        # 这是唯一的离线来源；放在所有网络候选之后，不改变既有下载次序。
        local _vtag=${ACME_TARBALL_URL##*/} _vendor=''
        [[ -n $_vtag && -n ${OG_ROOT:-} ]] && _vendor="$OG_ROOT/vendor/acme.sh-${_vtag}.tar.gz"
        # 先走镜像/官方候选；仍失败则无条件尝试固定副本（与 --mirror 档位无关）
        if ! mirror_download acme "$tarball" 'acme.sh 源码包'; then
            # 再试 Gitee 固定 tarball（项目仓库 vendor/ 下）
            if ! _https_try_urls "$tarball" 'acme.sh 源码包' 1 ${MIRROR_ACME_URLS:-}; then
                # 单文件兜底（webroot / standalone 可用；DNS-01 需要完整 tarball 的 dnsapi）
                log_warn 'tarball 全部不可用，尝试单文件版（不含 dnsapi 插件；DNS-01 泛域名需完整 tarball）'
                single_expect=${single_expect,,}
                if [[ ! $single_expect =~ ^[0-9a-f]{64}$ ]]; then
                    die 'ACME_SINGLE_SHA256 未配置或格式非法：拒绝安装无法校验的 acme.sh 单文件（请在 config/mirrors.conf 固定哈希，或运行 tools/sync-acme.sh）'
                fi
                fallback_dir="$SRC_CACHE_DIR/acme.sh-single-${single_expect:0:12}"
                mkdir -p "$fallback_dir/dnsapi" "$fallback_dir/deploy" "$fallback_dir/notify" 2>/dev/null
                single="$fallback_dir/acme.sh"
                # 固定副本优先，官方同 tag 单文件兜底
                if _https_try_urls "$single" 'acme.sh 单文件' 0 \
                        ${MIRROR_ACME_SINGLE_URLS:-} ${MIRROR_ACME_SINGLE_OFFICIAL:-}; then
                    _https_verify_sha256 "$single" "$single_expect" 'acme.sh 单文件'
                    chmod +x "$single"
                    src=$fallback_dir
                fi
                # 最终兜底：仓库内 vendor/ 固定 tarball（与哈希清单同一份文件）。
                # 拷入缓存路径后交给外层统一的 SHA256 校验 + 解包流程。
                if [[ -z $src && -n $_vendor && -s $_vendor ]] \
                   && cp -f -- "$_vendor" "${tarball}.part" 2>>"${OG_LOG:-/dev/null}" \
                   && mv -f "${tarball}.part" "$tarball" 2>/dev/null; then
                    log_info "在线候选全部失败，使用仓库内固定副本：$_vendor"
                fi
                [[ -n $src || -s $tarball ]] || die "acme.sh 下载失败：未联网 / GitHub 与 Gitee 均不可达。可设置 ACME_TARBALL_URL 指向内网镜像，或手工把源码包放到 $tarball 后重跑"
            fi
        fi
    fi

    if [[ -z $src ]]; then
        # 只清理解压出来的目录，不动缓存的 tarball（便于重复执行与离线部署）
        for d in "$SRC_CACHE_DIR"/acme.sh*; do
            [[ -d $d ]] && rm -rf -- "$d"
        done
        _https_verify_sha256 "$tarball" "$tarball_expect" 'acme.sh 源码包'
        ws_tar_validate "$tarball"; rc=$?
        if (( rc != 0 )); then
            rm -f "$tarball"
            if (( rc == 1 )); then
                die 'acme.sh 源码包包含绝对路径或 .. 成员，拒绝解包（已删除缓存；请运行 tools/sync-acme.sh 重新固定可信版本）'
            fi
            die 'acme.sh 源码包损坏，已删除缓存以便下次重新下载'
        fi
        run tar -xzf "$tarball" -C "$SRC_CACHE_DIR" --no-same-owner --no-same-permissions
        # 归档顶层目录名随来源变化（acme.sh-3.1.8 / acme.sh-master 等），按「内含 acme.sh 文件」判定
        for d in "$SRC_CACHE_DIR"/acme.sh*; do
            [[ -d $d && -f "$d/acme.sh" ]] || continue
            src=$d
            break
        done
        [[ -n $src ]] || die 'acme.sh 解压后目录结构异常（找不到含 acme.sh 的目录）'
    fi

    ( cd "$src" && ./acme.sh --install --home "$ACME_HOME" \
        --accountemail "${email:-}" --nocron ) >>"$OG_LOG" 2>&1 \
        || die "acme.sh 安装失败，详见 $OG_LOG"
    [[ -x $ACME_HOME/acme.sh ]] || die 'acme.sh 安装后未找到可执行文件'
    _https_record_acme_provenance install || true
    log_info "acme.sh 安装完成：$ACME_HOME（已用 --nocron 禁用其自带定时任务）"
}

https_precheck() {
    local domain=$1 mode=$2 dns_plugin=$3
    [[ -x $NGINX_BIN ]] || die '启用 HTTPS 前需要先安装 Nginx'
    local fd; fd=$(vhost_file_domain "$domain")
    # 没有 server 块就没有 HTTP-01 验证入口，必须要求站点先存在
    if [[ ! -f $(vhost_conf_path "$fd") ]] && \
       ! grep -rql "server_name.*${domain#\*.}" "$NGINX_VHOST_DIR" 2>/dev/null; then
        die "找不到 $domain 的虚拟主机配置，请先执行：sudo bash oneghost vhost --domain ${domain#\*.}"
    fi

    # DNS 检查只提示，不阻断（内网/泛域名/多 IP 场景很常见）
    if command -v getent >/dev/null 2>&1 && ! getent ahostsv4 "${domain#\*.}" >/dev/null 2>&1; then
        log_warn "域名 ${domain#\*.} 当前无法解析，请确认 A/AAAA 记录指向本机，否则证书签发会失败"
    else
        log_info "域名解析检查通过（或已跳过）：${domain#\*.}"
    fi

    case $mode in
        webroot)
            # 只对 acme-challenge 子目录设属主；ACME_WEBROOT 不在站点目录白名单
            # 时中止：webroot 模式要用它来放验证文件，值不合法签不出证书。
            ws_guard_acme_webroot "$ACME_WEBROOT" \
                || die "ACME_WEBROOT 不合法：$ACME_WEBROOT（见上面的 [ERROR]）。请改成 /data/wwwroot、/var/www、/www/wwwroot、/srv/www、/usr/share/nginx/html 及其子目录"
            mkdir -p "$ACME_WEBROOT/.well-known/acme-challenge"
            chown -R "$RUN_USER:$RUN_GROUP" "$ACME_WEBROOT/.well-known/acme-challenge" 2>/dev/null || true
            [[ -f "$NGINX_SNIPPET_DIR/acme-challenge.conf" ]] \
                || die '缺少 ACME 验证片段，请先执行 install --with nginx'
            ;;
        standalone)
            log_warn 'standalone 模式需要临时停止 nginx 占用 80 端口；脚本会确保随后恢复服务'
            ;;
        dns)
            [[ -n $dns_plugin ]] || die 'DNS-01 模式必须提供 --dns-plugin（如 dns_ali / dns_dp / dns_cf）'
            log_warn 'DNS-01 需要事先 export 对应 API 凭据环境变量（如 Ali_Key/Ali_Secret、CF_Token 等）'
            ;;
        *) die "未知的证书验证方式：$mode（可用 webroot / standalone / dns）" ;;
    esac
}

# 域名是否可解析（getent 不可用时按「可解析」处理，不阻断签发）
# 兼容别名：实际实现在 common.sh（建站阶段也要用，那时本模块未必已加载）
https_resolves() { ws_domain_resolves "$1"; }

# standalone 模式会临时停掉 nginx 占用 80 端口。无论签发成功、失败还是被
# Ctrl-C 打断，都必须把 nginx 拉起来；用独立函数 + EXIT trap 兜住所有出口，
# 并检查 systemctl start 的返回值，恢复失败时给出显著告警。
_https_standalone_restore() {
    [[ ${HTTPS_STANDALONE_STOPPED:-0} == 1 ]] || return 0
    [[ ${HTTPS_STANDALONE_RESTORED:-0} == 1 ]] && return 0
    HTTPS_STANDALONE_RESTORED=1
    if systemctl start nginx >>"${OG_LOG:-/dev/null}" 2>&1; then
        log_info 'nginx 已恢复运行'
        return 0
    fi
    log_error '严重：standalone 签发结束后 systemctl start nginx 失败，80/443 站点可能不可用'
    log_error '请立刻手工执行：systemctl start nginx && systemctl status nginx --no-pager'
    return 1
}

# 结果通过全局变量返回，不用 `$(https_issue ...)`。
# 命令替换会开子 shell，die 里的 exit 只退出那个子 shell，调用方拿到空字符串继续往下跑 ——
# 线上正是这样生成了 `ssl_certificate ;` 的坏配置（先看到「签发失败」，紧接着「部署失败」，
# 然后照常生成 443 站点，直到 nginx -t 才炸）。
HTTPS_PRIMARY=''
https_issue() {
    local domain=$1 email=$2 mode=$3 dns_plugin=$4
    local -a args=()
    local primary=$domain
    HTTPS_PRIMARY=''
    log_step "申请证书：$domain（CA=${ACME_CA:-letsencrypt}，模式=$mode）"

    args+=(--issue --server "${ACME_CA:-letsencrypt}" --keylength 2048)
    # --force 提前拼进 args：standalone 分支在 case 内部就执行签发，
    # 放在 case 之后会让 standalone 忽略 --force（webroot / dns 不受影响）。
    if [[ -n ${OPT[force_renew]-} || ${ACME_FORCE_RENEW:-no} == yes ]]; then
        args+=(--force)
    fi
    if [[ ${ACME_WILDCARD:-no} == yes || ${OPT[wildcard]-} == 1 ]]; then
        [[ $mode == dns ]] || die '泛域名证书必须使用 --issue-mode dns（DNS-01）'
        [[ $domain == \*.* ]] || domain="*.${domain}"
        primary=$domain
        args+=(-d "$domain" -d "${domain#\*.}")
        log_info "泛域名：同时签发 ${domain#\*.} 与 $domain"
    else
        args+=(-d "$domain")
        # 裸域 301 到 www 时，**www 才是主站**：证书里缺了它，用户访问的
        # https://www.example.com 就会证书不匹配。所以这种情况 www 不是可选项，
        # 解析不到必须拦住（而不是像平常那样「只签主域名、以后再补」）。
        # 状态键用的是 vhost 里的 fd（域名里 * → wildcard）。裸域时两者相同，
        # 但统一按 fd 计算，避免将来支持泛域名时读到错的键。
        local fd_www='' _fd_key=${fd:-${domain//\*/wildcard}}
        fd_www=$(state_get "vhost-${_fd_key}-www-redirect" 2>/dev/null || printf '')
        local want_www=0 mandatory_www=0
        if [[ ${ACME_INCLUDE_WWW:-yes} == yes && -z ${OPT[no_www]-} && $domain != www.* && $domain != \*.* ]]; then
            want_www=1
        fi
        if [[ $fd_www == yes ]]; then
            want_www=1
            mandatory_www=1
            # --no-www 与「裸域跳转」是矛盾的：跳转的目标主机名正是 www，
            # 没有它的证书等于主站不可用。这里不静默忽略，而是明确告诉用户
            # 两个开关冲突，让他先决定要哪一个。
            if [[ -n ${OPT[no_www]-} ]]; then
                log_error '站点已配置裸域 301 到 www，与 --no-www 冲突：www 是跳转目标，证书必须包含它'
                log_error "  二选一：去掉 --no-www 重签，或先关掉跳转："
                log_error "    sudo bash oneghost vhost --domain ${domain} --no-www-redirect"
                die '--no-www 与裸域跳转互斥'
            fi
        fi
        if (( want_www )); then
            # www 没解析是签发失败的头号原因：CA 对每个 -d 单独做一次 HTTP-01，
            # www 解析不到就会让整个订单失败（连带主域名）。先探一次。
            if https_resolves "www.${domain}"; then
                args+=(-d "www.${domain}")
                if (( mandatory_www )); then
                    log_info "同时签发 www.${domain}（裸域已配置 301 到 www，www 必须覆盖）"
                else
                    log_info "同时签发 www.${domain}"
                fi
            elif (( mandatory_www )); then
                log_error "站点已配置「${domain} → www.${domain}」的 301 跳转，但 www.${domain} 无法解析"
                log_error '  缺少 www 的证书会让主站（https://www.'"${domain}"'）证书不匹配。'
                log_error "  请先添加 www.${domain} 的 A/AAAA 记录指向本机，再重跑；"
                log_error "  或先关掉跳转：sudo bash oneghost vhost --domain ${domain} --no-www-redirect"
                die "裸域跳转需要 www.${domain} 可解析，本次签发已中止"
            else
                log_warn "www.${domain} 当前无法解析，本次只签发 ${domain}"
                log_warn "补好 www 的 A 记录后重跑本命令可一并签发；确定不需要 www 时加 --no-www 可跳过此步询问"
            fi
        fi
    fi

    case $mode in
        webroot)    args+=(--webroot "$ACME_WEBROOT") ;;
        standalone)
            # 显式 stop / start，保证任何分支都恢复 nginx
            local rc=0 restore_rc=0
            HTTPS_STANDALONE_STOPPED=0
            HTTPS_STANDALONE_RESTORED=0
            if has_systemd && ws_systemctl_probe is-active --quiet nginx 2>/dev/null; then
                if systemctl stop nginx >>"$OG_LOG" 2>&1; then
                    HTTPS_STANDALONE_STOPPED=1
                else
                    log_warn 'systemctl stop nginx 失败：80 端口可能仍被占用，standalone 签发可能失败'
                fi
            fi
            # EXIT trap 兜住 Ctrl-C / TERM / 未预期退出；保存并链回主入口原有的
            # EXIT 出口（_ws_on_exit），不能直接 trap - EXIT 把它丢掉。
            HTTPS_PREV_EXIT_TRAP=$(trap -p EXIT)
            trap '_https_standalone_restore || true; eval "${HTTPS_PREV_EXIT_TRAP:-}"' EXIT
            OG_CMD_LABEL="acme.sh 签发 $primary（standalone）"
            OG_LIVE_KIND=tail
            _ws_run_capture acme "${args[@]}" --standalone || rc=$?
            _https_standalone_restore || restore_rc=$?
            if [[ -n ${HTTPS_PREV_EXIT_TRAP:-} ]]; then
                eval "$HTTPS_PREV_EXIT_TRAP"
            else
                trap - EXIT
            fi
            unset HTTPS_PREV_EXIT_TRAP
            HTTPS_STANDALONE_STOPPED=0
            if (( restore_rc != 0 )); then
                ws_show_cmd_tail 2>/dev/null || true
                if (( rc != 0 )); then
                    die "standalone 签发失败（退出码 $rc），且 nginx 恢复失败：请立即执行 systemctl start nginx；详见 $OG_LOG"
                fi
                die "standalone 签发完成，但 nginx 恢复失败：请立即执行 systemctl start nginx，否则站点不可用"
            fi
            if (( rc != 0 )); then
                # 与 webroot / dns 同一把尺：exit 2 = 证书仍在有效期内，
                # 本地有证书副本就继续部署，不当成失败。
                if https_issue_skip_ok "$rc" "$primary"; then
                    log_info "证书仍在有效期内：acme.sh 跳过重新签发（exit 2），继续部署现有证书"
                else
                    ws_show_cmd_tail
                    die "standalone 签发失败（退出码 $rc），nginx 已恢复；详见 $OG_LOG"
                fi
            fi
            log_info 'standalone 签发完成，nginx 已恢复'
            HTTPS_PRIMARY=$primary
            return 0 ;;
        dns)        args+=(--dns "$dns_plugin") ;;
    esac

    OG_CMD_LABEL="acme.sh 签发 $primary"
    OG_LIVE_KIND=tail
    local rc=0
    _ws_run_capture acme "${args[@]}" || rc=$?
    if (( rc != 0 )); then
        # acme.sh 在「证书仍在有效期内」时返回 2，并打印 Domains not changed /
        # Skipping；这不是失败，部署现有证书即可（2026-12-11 线上实测）。
        if https_issue_skip_ok "$rc" "$primary"; then
            log_info "证书仍在有效期内：acme.sh 跳过重新签发（exit 2），继续部署现有证书"
        else
            ws_show_cmd_tail
            log_error "证书签发失败。常见原因：DNS 未指向本机、80 端口被占（HTTP-01 必须能访问）、www 子域未解析、CA 限流"
            log_error "站点本身不受影响：HTTP 访问仍然正常，证书这一步可以单独重试"
            die "acme.sh --issue 失败，详见 $OG_LOG 末尾（可加 --no-www，或改 --issue-mode dns）"
        fi
    fi
    HTTPS_PRIMARY=$primary
}

HTTPS_CERT=''
# 证书指纹用于判断续期是否真的换了文件（续期脚本据此跳过无变化时的部署与 reload）
https_cert_fingerprint() {
    local f=${1:-}
    [[ -s $f ]] || return 1
    openssl x509 -in "$f" -noout -fingerprint -sha256 2>/dev/null | sed -n 's/^.*=//p'
}

# acme.sh 自己维护的证书副本：--renew 只更新这里，站点路径要 install-cert 才同步。
# 判断「有没有续到新证书」必须比对这份文件，站点文件在 install-cert 之前不会变。
https_acme_cert_path() {
    local primary=${1:-} c
    [[ -n $primary && -n ${ACME_HOME:-} ]] || return 1
    for c in "$ACME_HOME/$primary/fullchain.cer" "$ACME_HOME/${primary}_ecc/fullchain.cer"; do
        [[ -s $c ]] && { printf '%s' "$c"; return 0; }
    done
    return 1
}

# acme.sh 的退出码 2 表示「证书仍在有效期内，跳过签发」；只要本地副本还在，
# 就不该当成失败——否则已经有有效证书的站点永远开不了 HTTPS。
https_issue_skip_ok() {
    local rc=${1:-} primary=${2:-}
    (( rc == 2 )) || return 1
    https_acme_cert_path "$primary" >/dev/null 2>&1
}

https_deploy_cert() {
    local primary=$1 fd=$2 cert key
    HTTPS_CERT=''
    [[ -n $primary ]] || die '内部错误：证书主域名为空（签发步骤未返回结果）'
    cert="$SSL_DIR/$fd/fullchain.pem"
    key="$SSL_DIR/$fd/privkey.pem"
    mkdir -p "$SSL_DIR/$fd"
    chmod 700 "$SSL_DIR/$fd"
    # --install-cert 只负责把证书同步到站点路径。reloadcmd 固定为 true：
    # 续期时的 reload 由 renew-all.sh 汇总执行一次，避免每张证书各 reload 一遍。
    OG_CMD_LABEL="acme.sh 部署证书 $primary"
    OG_LIVE_KIND=tail
    if ! _ws_run_capture acme --install-cert -d "$primary" \
        --fullchain-file "$cert" \
        --key-file "$key" \
        --reloadcmd true; then
        ws_show_cmd_tail
        die "证书部署失败：acme.sh --install-cert -d $primary（详见 $OG_LOG）"
    fi
    [[ -s $cert && -s $key ]] || die "证书文件未生成：$cert / $key"
    chmod 600 "$key"; chmod 644 "$cert"
    HTTPS_CERT=$cert
}

https_detect_php_lines() {
    local fd=$1 conf=$2 frag rewrite rules
    frag=$(state_get "vhost-${fd}-php")
    if [[ -z $frag && -f $conf ]]; then
        # 片段目录可被用户改掉，不能按 snippets 这个目录名硬匹配，认文件名即可
        frag=$(grep -oE 'include[[:space:]]+[^;]*/php-[^;]+\.conf;' "$conf" 2>/dev/null \
               | head -n1 | sed -E 's/^include[[:space:]]+//; s/;$//')
    fi
    if [[ -n $frag && -f $frag ]]; then
        printf 'include %s;\n' "$frag"
        printf 'index index.php index.html index.htm;\n'
        rewrite=$(state_get "vhost-${fd}-rewrite")
        if [[ -n $rewrite ]]; then
            # 只引用已生成的片段，不在探测函数里写文件（此处可能在子 shell 中执行）
            rewrite=$(vhost_rewrite_normalize "$rewrite") || rewrite=$(vhost_rewrite_default)
            if [[ $rewrite == none ]]; then
                rules='try_files $uri $uri/ =404;'
            elif _rwf=$(vhost_rewrite_snippet_path "$fd" "$rewrite" 2>/dev/null) && [[ -f $_rwf ]]; then
                rules="include $_rwf;"
            else
                # 片段被手工删掉时退回通用回退，否则 include 不存在的文件会让 nginx -t 失败
                log_warn "伪静态片段不存在：$(vhost_rewrite_snippet_path "$fd" "$rewrite" 2>/dev/null || printf '%s/%s-rewrite-%s.conf' "$NGINX_SNIPPET_DIR" "$fd" "$rewrite")，本次按通用 PHP 回退生成"
                rules='try_files $uri $uri/ /index.php?$query_string;'
            fi
        else
            # 老版本站点没有预设记录：原 vhost 里已有片段就沿用，否则保持通用回退。
            # 新模板同时 include 了自定义伪静态，按完整路径排除，避免误当成预设。
            rules=$(grep -oE 'include[[:space:]]+[^;]*/rewrite-[^;]+\.conf;' "$conf" 2>/dev/null \
                    | grep -vxF -- "include $(vhost_rewrite_custom_path "$fd");" | head -n1)
            [[ -n $rules ]] || rules='try_files $uri $uri/ /index.php?$query_string;'
        fi
        printf '%s\n' "$rules"
    else
        printf '# 站点未启用 PHP（或未找到 fastcgi 片段）\n'
        printf 'index index.html index.htm;\n'
        printf 'try_files $uri $uri/ =404;\n'
    fi
}

# 全站共用 TLS 参数；HSTS 默认关闭（开了不好回退）
https_render_ssl_params() {
    local params stapling=on
    local resolver=${NGINX_OCSP_RESOLVER:-'1.1.1.1 8.8.8.8'}
    is_true "${NGINX_OCSP_STAPLING:-yes}" || stapling=off
    # 只接受地址列表，防止把 ; { } 等 Nginx 语法注入 resolver 行。
    case $resolver in
        ''|*';'*|*'{'*|*'}'*|*$'\n'*|*$'\r'*)
            log_warn "NGINX_OCSP_RESOLVER 含非法字符或为空（${resolver}），回退 1.1.1.1 8.8.8.8"
            resolver='1.1.1.1 8.8.8.8' ;;
    esac
    params=$(mktemp)
    if is_true "${OPT[hsts]-${NGINX_HSTS:-no}}"; then
        render_tpl "$OG_TPL_DIR/ssl-params.conf" "$params" \
            'HSTS_LINE=add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;' \
            "SSL_STAPLING=$stapling" \
            "SSL_OCSP_RESOLVER=$resolver"
        log_warn '已启用 HSTS：浏览器会在 max-age 内强制 HTTPS，请确认全站可正常访问'
    else
        render_tpl "$OG_TPL_DIR/ssl-params.conf" "$params" \
            'HSTS_LINE=# HSTS 默认关闭；确认全站 HTTPS 稳定后用 --hsts 开启' \
            "SSL_STAPLING=$stapling" \
            "SSL_OCSP_RESOLVER=$resolver"
    fi
    [[ $stapling == off ]] && log_info 'OCSP stapling 已关闭（NGINX_OCSP_STAPLING=no）'
    safe_install "$params" "$NGINX_SNIPPET_DIR/ssl-params.conf" 0644
    rm -f "$params"
}

# 读取站点证书元数据；成功时设置 HTTPS_SITE_CERT / HTTPS_SITE_KEY。
HTTPS_SITE_CERT=''
HTTPS_SITE_KEY=''
https_site_cert_paths() {
    local fd=$1 meta cert key
    HTTPS_SITE_CERT=''
    HTTPS_SITE_KEY=''
    [[ -n ${STATE_DIR:-} ]] || return 1
    meta="$STATE_DIR/certs/$fd"
    [[ -f $meta ]] || return 1
    cert=$(sed -n 's/^fullchain=//p' "$meta" 2>/dev/null | sed -n '1p') || cert=''
    key=$(sed -n 's/^privkey=//p' "$meta" 2>/dev/null | sed -n '1p') || key=''
    [[ -n $cert && -n $key && -s $cert && -s $key ]] || return 1
    HTTPS_SITE_CERT=$cert
    HTTPS_SITE_KEY=$key
    return 0
}

# 按调用方算好的 PHP / 静态参数写入托管的 80→443 vhost。
# 调用方负责先执行 https_render_ssl_params。
https_render_conf_files() {
    local domain=$1 fd=$2 conf=$3 cert=$4 key=$5 root=$6 \
          php_include=$7 index_line=$8 try_line=$9
    local etc tmp_r tmp_s merged
    etc=$(dirname "$NGINX_CONF")
    local common_kv=(
        "SERVER_NAME=$domain"
        "FILE_DOMAIN=$fd"
        "WEB_ROOT=$root"
        "NGINX_ETC=$etc"
        "NGINX_SNIPPET_DIR=$NGINX_SNIPPET_DIR"
        "NGINX_LOG_DIR=$NGINX_LOG_DIR"
        "PHP_INCLUDE=$php_include"
        "INDEX_LINE=$index_line"
        "TRY_FILES_LINE=$try_line"
        "SSL_FULLCHAIN=$cert"
        "SSL_KEY=$key"
    )
    tmp_r=$(mktemp); tmp_s=$(mktemp); merged=$(mktemp)
    render_tpl "$OG_TPL_DIR/vhost-redirect.tpl" "$tmp_r" "${common_kv[@]}"
    render_tpl "$OG_TPL_DIR/vhost-https.tpl" "$tmp_s" "${common_kv[@]}"
    cat "$tmp_r" "$tmp_s" > "$merged"
    local rc=0
    safe_install "$merged" "$conf" 0644 || rc=$?
    rm -f "$tmp_r" "$tmp_s" "$merged"
    if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
        if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            log_error "HTTPS 站点配置被用户自定义文件挡住：$conf"
            log_error "  该文件非脚本托管（缺管理标记），脚本不覆盖；但 443 配置写不进去站点就无法启用 HTTPS。"
            log_error "  处理：删掉该文件重跑，或手工把 443/证书配置合并进去后重跑。参考模板：$conf.oneghost.dist"
        else
            log_error "HTTPS 站点配置写入失败：$conf（rc=$rc）"
        fi
        return 1
    fi
    log_info "已生成 80 跳转 + 443 站点：$conf"
    return 0
}

https_render_vhost() {
    local domain=$1 fd=$2 cert=$3 key=$4 conf=$5
    local mark tmp_s merged
    mark=${#OG_CHANGED_DST[@]}
    # 老站点升级后首次开 / 重建 HTTPS：模板已引用自定义伪静态，先补生成说明文件，
    # 否则 include 指向不存在的文件会让 nginx -t 失败。
    vhost_rewrite_custom_setup "$fd"

    # 兜底：证书为空时绝不生成 443 站点。空值渲染出来就是 `ssl_certificate ;`，
    # nginx -t 只会报 invalid number of arguments，真正的原因（签发失败）被彻底淹掉；
    # 而且 80 跳转 443 会被一起写进去，等于把还活着的 HTTP 站点也一起打挂。
    [[ -n $cert && -n $key ]] \
        || die "拒绝生成 SSL 配置：证书/私钥路径为空（签发或部署步骤没有成功）"
    [[ -s $cert ]] || die "拒绝生成 SSL 配置：证书文件不存在或为空 —— $cert"
    [[ -s $key ]]  || die "拒绝生成 SSL 配置：私钥文件不存在或为空 —— $key"

    https_render_ssl_params

    local root php_include index_line try_line
    root=$(state_get "vhost-${fd}-root")
    [[ -n $root ]] || root="${WEB_ROOT_BASE}/${fd}"
    # 从原 vhost 复用 PHP/静态设置，避免开 HTTPS 后把 PHP 站点变成静态
    local -a lines=()
    mapfile -t lines < <(https_detect_php_lines "$fd" "$conf")
    php_include=${lines[0]:-'# 未启用 PHP'}
    index_line=${lines[1]:-'index index.html index.htm;'}
    try_line=${lines[2]:-'try_files $uri $uri/ =404;'}

    if [[ -f $conf ]] && ! grep -qF "$MANAGED_MARKER" "$conf"; then
        # 用户手写 vhost：绝不改写，只追加一个独立的 443 server 文件
        if grep -qE 'listen[[:space:]]+443' "$conf"; then
            die "$conf 已包含 443 监听且是用户自定义配置，请手工合并 SSL 配置（脚本不会覆盖）"
        fi
        local common_kv=(
            "SERVER_NAME=$domain"
            "FILE_DOMAIN=$fd"
            "WEB_ROOT=$root"
            "NGINX_ETC=$(dirname "$NGINX_CONF")"
            "NGINX_SNIPPET_DIR=$NGINX_SNIPPET_DIR"
            "NGINX_LOG_DIR=$NGINX_LOG_DIR"
            "PHP_INCLUDE=$php_include"
            "INDEX_LINE=$index_line"
            "TRY_FILES_LINE=$try_line"
            "SSL_FULLCHAIN=$cert"
            "SSL_KEY=$key"
        )
        tmp_s=$(mktemp); merged=$(mktemp)
        render_tpl "$OG_TPL_DIR/vhost-https.tpl" "$tmp_s" "${common_kv[@]}"
        cat "$tmp_s" > "$merged"
        local target="$NGINX_VHOST_DIR/${fd}-ssl.conf"
        local rc=0
        safe_install "$merged" "$target" 0644 || rc=$?
        rm -f "$tmp_s" "$merged"
        if (( rc != 0 )) || [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
            if [[ ${SAFE_INSTALL_RESULT:-} == skipped ]]; then
                log_error "独立 443 配置被用户自定义文件挡住：$target"
                log_error "  处理：删掉该文件重跑，或手工合并 443 配置；参考模板：$target.oneghost.dist"
            else
                log_error "独立 443 配置写入失败：$target（rc=$rc）"
            fi
            return 1
        fi
        log_warn "原 vhost 为用户自定义，未做任何修改：$conf"
        log_warn "已单独生成 443 配置：$target；如需 80→443 跳转，请在原配置里手动加 return 301"
    else
        if ! https_render_conf_files "$domain" "$fd" "$conf" "$cert" "$key" \
                "$root" "$php_include" "$index_line" "$try_line"; then
            rollback_since "$mark"
            die "$domain 的 HTTPS 配置未能写入，本次写入已回滚（原配置保持不变）"
        fi
    fi

    if ! nginx_test_and_reload; then
        rollback_since "$mark"
        die "$domain 的 SSL 配置校验失败，本次写入已回滚（站点 HTTP 访问不受影响）"
    fi

    # HTTPS 已生效：独立 pool 需要补 session.cookie_secure，否则会话 cookie 仍会
    # 跟着明文 HTTP 请求一起发出去。失败不影响证书本身，只告警。
    if declare -F vhost_refresh_site_pool >/dev/null 2>&1; then
        vhost_refresh_site_pool "$domain" || \
            log_warn "站点 $domain 的 PHP-FPM pool 未能刷新，session.cookie_secure 暂未生效"
    fi
}

https_record_cert() {
    local domain=$1 primary=$2 fd=$3 cert=$4 key=$5 mode=$6
    mkdir -p "$STATE_DIR/certs"
    local meta="$STATE_DIR/certs/$fd"
    if [[ -f $meta ]]; then backup_path "$meta" >/dev/null; fi
    # reloadcmd 必须在 heredoc 之外算好：heredoc 体只做展开、不执行命令，
    # 缩进的 `reloadcmd=$(...)` 会被当成文本；而 `${reloadcmd% }` 在 set -u 下
    # 直接报未定义变量，展开中断会把整份元数据写成 0 字节（且函数仍返回 0）。
    local reloadcmd
    reloadcmd=$(printf '%q ' "$NGINX_BIN" -c "$NGINX_CONF" -s reload)
    reloadcmd=${reloadcmd% }
    cat > "$meta" <<EOF
# OneGhost 证书元数据（renew-all.sh 读取）
domain=$domain
primary=$primary
file_domain=$fd
fullchain=$cert
privkey=$key
ca=${ACME_CA:-letsencrypt}
issue_mode=$mode
dns_plugin=${ACME_DNS_PLUGIN:-}
webroot=$ACME_WEBROOT
reloadcmd=$reloadcmd
updated=$(date -Iseconds)
EOF
    chmod 600 "$meta"
    state_set "cert-${fd}" "$primary"
    log_info "证书元数据：$meta"
}

https_install_renew_schedule() {
    log_step '配置证书自动续期与失败提醒'
    local cfg=${CONFIG_FILE:-$OG_CONFIG_DIR/versions.conf} svc tmp
    if has_systemd; then
        local oncal=${RENEW_CHECK_TIME:-*-*-* 03:17:00}
        local rdelay=${RENEW_RANDOM_DELAY:-6h}
        if [[ $oncal =~ ^[0-9]{1,2}:[0-9]{2}$ ]]; then
            if [[ $oncal =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; then
                oncal="*-*-* ${BASH_REMATCH[1]}:${BASH_REMATCH[2]}:00"
            else
                oncal=''
            fi
        fi
        if ! ws_valid_oncalendar "$oncal"; then
            log_warn "RENEW_CHECK_TIME 不是合法的 OnCalendar / HH:MM：${RENEW_CHECK_TIME:-}，回退为 03:17"
            oncal='*-*-* 03:17:00'
        fi
        if ! ws_valid_timespan "$rdelay"; then
            log_warn "RENEW_RANDOM_DELAY 不是合法时间跨度：${RENEW_RANDOM_DELAY:-}，回退为 6h"
            rdelay=6h
        fi
        tmp=$(mktemp)
        render_tpl "$OG_TPL_DIR/oneghost-renew.service.tpl" "$tmp" \
            "TOOLS_DIR=$OG_TOOLS_DIR" \
            "TOOLS_EXEC_Q=$(ws_systemd_quote "$OG_TOOLS_DIR/renew-all.sh")" \
            "CONFIG_Q=$(ws_systemd_quote "$cfg")"
        safe_install "$tmp" /etc/systemd/system/oneghost-renew.service 0644
        rm -f "$tmp"

        tmp=$(mktemp)
        cat > "$tmp" <<EOF
# Managed by oneghost — DO NOT EDIT
[Unit]
Description=Daily OneGhost certificate renewal

[Timer]
OnCalendar=$oncal
RandomizedDelaySec=$rdelay
Persistent=true
Unit=oneghost-renew.service

[Install]
WantedBy=timers.target
EOF
        safe_install "$tmp" /etc/systemd/system/oneghost-renew.timer 0644
        rm -f "$tmp"
        run systemctl daemon-reload
        run systemctl enable --now oneghost-renew.timer
        log_info "已启用 systemd timer：$(systemctl list-timers oneghost-renew.timer --no-pager 2>/dev/null | tail -n1)"
    else
        # cron 不支持 systemd 的 OnCalendar 表达式：从 RENEW_CHECK_TIME 里取 HH:MM，
        # 解析不到才回落 03:17（以前写死 03:17，用户改了配置也不生效）。
        local rh=3 rmin=17
        if [[ ${RENEW_CHECK_TIME:-} =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; then
            rh=$((10#${BASH_REMATCH[1]})); rmin=$((10#${BASH_REMATCH[2]}))
        elif [[ -n ${RENEW_CHECK_TIME:-} ]]; then
            # OnCalendar 表达式在 cron 下无法直接使用；这里只取 HH:MM，取不到就回退。
            log_debug "RENEW_CHECK_TIME 不是 HH:MM（${RENEW_CHECK_TIME}），cron 回退为 03:17"
        fi
        tmp=$(mktemp)
        printf '# Managed by oneghost — DO NOT EDIT\n%d %d * * * root /bin/bash %s/renew-all.sh --config %s --quiet\n' \
            "$rmin" "$rh" "$(ws_cron_quote "$OG_TOOLS_DIR")" "$(ws_cron_quote "$cfg")" > "$tmp"
        safe_install "$tmp" /etc/cron.d/oneghost-renew 0644
        rm -f "$tmp"
        log_info "非 systemd 环境：已写入 /etc/cron.d/oneghost-renew（每日 ${rh}:$(printf '%02d' "$rmin")，来自 RENEW_CHECK_TIME）"
    fi

    # 没配提醒通道就明确提示，避免"续期失败但没人知道"
    if [[ -z ${NOTIFY_WEBHOOK_URL:-} && -z ${NOTIFY_MAIL_TO:-} ]]; then
        log_warn '尚未配置任何提醒通道：续期失败只会写日志。请在 config/notify.conf 填写 NOTIFY_WEBHOOK_URL 或 NOTIFY_MAIL_TO'
    else
        log_info '续期失败提醒已启用（通道：'"${NOTIFY_CHANNELS:-none}"'）'
    fi
    svc=$OG_TOOLS_DIR/renew-all.sh
    chmod +x "$svc" 2>/dev/null || true
}

https_enable() {
    local domain=$1 email=$2 mode=$3 dns_plugin=$4
    progress_step "启用 HTTPS：$domain"
    vhost_validate_domain "$domain"
    local fd conf primary cert key
    fd=$(vhost_file_domain "$domain")
    conf=$(vhost_conf_path "$fd")

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[dry-run] 将申请并部署证书：$domain（模式=$mode），并生成 80→443 跳转；本次不访问 CA、不写配置"
        return 0
    fi

    https_precheck "$domain" "$mode" "$dns_plugin"
    declare -F syssec_firewall_open_web >/dev/null 2>&1 && syssec_firewall_open_web || true
    https_install_acme "$email"
    [[ -n $email ]] && run_nofail acme --register-account -m "$email" || true

    https_issue "$domain" "$email" "$mode" "$dns_plugin"     # die 会直接终止，不再被命令替换吞掉
    primary=$HTTPS_PRIMARY
    https_deploy_cert "$primary" "$fd"
    cert=$HTTPS_CERT
    key="$SSL_DIR/$fd/privkey.pem"

    # 裸域跳 www 时业务 443 块的 server_name 必须是 www（与 vhost_add 一致）；
    # 裸域本体由 www-redirect 的 443 跳转块负责。否则 www.域名 会落到
    # 443 default_server 被 ssl_reject_handshake 拒绝，主站直接打不开。
    local server_name=$domain
    if vhost_www_redirect_enabled "$fd" ''; then
        case $domain in
            www.*|\*.*) ;;
            *.*.*) ;;
            *.*) server_name="www.${domain}" ;;
        esac
    fi
    https_render_vhost "$server_name" "$fd" "$cert" "$key" "$conf"
    https_record_cert "$domain" "$primary" "$fd" "$cert" "$key" "$mode"
    # 证书元数据落盘后再重建跳转块：裸域 443 跳转需要从 state 读证书路径。
    # 用空 enable 参数：只在站点确实开启了跳转时才生成，不会替用户开启。
    vhost_www_redirect_setup "$domain" "$fd" '' "$conf" \
        || log_warn "裸域跳转配置未能生成：$domain（证书与 vhost 不受影响，重跑 vhost 可修复）"
    https_install_renew_schedule

    local enddate
    enddate=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null || printf 'unknown')
    log_info "HTTPS 已生效：https://${domain}  （${enddate}）"
    log_info "证书：$cert  私钥：$key（600）"
    log_info "手动续期：sudo bash $OG_TOOLS_DIR/renew-all.sh --domain ${domain}"
}

https_list() {
    local f found=0 domain cert end epoch days
    for f in "$STATE_DIR"/certs/*; do
        [[ -f $f ]] || continue
        domain=$(grep -m1 '^domain=' "$f" | cut -d= -f2-)
        cert=$(grep -m1 '^fullchain=' "$f" | cut -d= -f2-)
        end=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-)
        days='?'
        if [[ -n $end ]]; then
            epoch=$(date -d "$end" +%s 2>/dev/null || printf '')
            [[ -n $epoch ]] && days=$(( (epoch - $(date +%s)) / 86400 ))
        fi
        printf '  %-28s 剩余 %-5s 天  到期 %s\n' "$domain" "$days" "${end:-unknown}"
        found=1
    done
    (( found == 1 )) || return 1
}
