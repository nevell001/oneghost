#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] webstack Nginx 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# Nginx 源码编译安装 / 主配置 / systemd 开机自启
# 关键安全点：configure 把 conf-path 指向 $NGINX_PREFIX/conf，
# 这样 make install 永远不会碰 /etc/nginx 里可能存在的用户配置。

nginx_version_installed() {
    [[ -x $NGINX_BIN ]] || return 1
    "$NGINX_BIN" -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true
}

nginx_create_user() {
    if ! getent group "$RUN_GROUP" >/dev/null 2>&1; then
        run groupadd --system "$RUN_GROUP"
    fi
    if ! getent passwd "$RUN_USER" >/dev/null 2>&1; then
        run useradd --system -g "$RUN_GROUP" -M -s /sbin/nologin "$RUN_USER"
    fi
}

# 标准文件（mime.types / fastcgi_params ...）必须先落到「主配置所在目录」：
# 主配置模板里写的是 include {{NGINX_ETC}}/mime.types，缺这个文件 nginx -t 必失败。
# 最容易漏的场景：Nginx 是上一轮已经编好的（本轮跳过编译），用户又把 NGINX_CONF
# 改到了一个新目录 —— make install 不会再跑，这些文件就没人复制，于是装到最后一步
# 才以「Job for nginx.service failed」收场。
nginx_stage_support_files() {
    local etc=$1 from=$2 f
    [[ -n $etc ]] || return 0
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    mkdir -p "$etc" 2>/dev/null || return 0
    for f in mime.types fastcgi.conf fastcgi_params scgi_params uwsgi_params koi-utf win-utf; do
        [[ -e "$etc/$f" ]] && continue
        [[ -f "$from/$f" ]] || continue
        install -m 0644 "$from/$f" "$etc/$f" 2>/dev/null \
            && log_debug "安装标准文件：$etc/$f" \
            || log_warn "复制标准文件失败：$from/$f → $etc/$f"
    done
    return 0
}

nginx_run_configure() {
    local src=$1; shift
    local cc=${CC:-}
    # configure 默认调用 cc；有的系统只装了 gcc 没有 cc 别名，显式回落避免白跑一轮。
    [[ -n $cc ]] || cc=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || printf 'cc')
    # 用 sh 显式执行：部分镜像/重打包 tarball 会丢可执行位，直接 ./configure
    # 会以「Permission denied」瞬间失败；configure 本身兼容 POSIX sh。
    ( cd "$src" && CC=$cc sh ./configure "$@" )
}

nginx_run_make() {
    local src=$1 jobs=$2
    ( cd "$src" && make -j"$jobs" )
}

# make install 只做复制/落盘，和编译是两种节奏：单独一段心跳才能明确「现在在复制」
nginx_run_install() {
    local src=$1
    ( cd "$src" && make install )
}

# 之前 configure/make 失败只打印「详见日志」，终端上看不到任何可操作信息。
# 这里把日志末尾的真实报错回显出来，并给出三类最常见原因。
nginx_compile_failure_hint() {
    log_error '常见原因与处理：'
    log_error '  1) C 编译器不可用 / 无法运行：检查 cc -v、gcc -v；Debian/Ubuntu 可装 build-essential'
    log_error '  2) 缺少开发库：sudo apt-get install -y zlib1g-dev libssl-dev libpcre2-dev'
    log_error '     RHEL 系：sudo dnf install -y zlib-devel openssl-devel pcre2-devel'
    log_error '  3) 报错含「requires the PCRE library」：头文件在但链接不到 -lpcre2-8，多为 dev 包'
    log_error '     不完整或装错架构：sudo apt-get install --reinstall -y libpcre2-dev'
    log_error '  4) 源码缓存目录不可执行（noexec）：configure 的测试程序跑不起来；把 SRC_CACHE_DIR 换到可执行目录'
}

# configure 失败时终端只有「not found」，真正的答案在 objs/autoconf.err：
# nginx 把每个探测程序的源码、编译命令和编译器/链接器报错都写在那里。
nginx_show_autoconf_err() {
    local f=$1/objs/autoconf.err
    [[ -s $f ]] || return 0
    log_error "configure 探测程序的真实报错（${f} 末尾）："
    while IFS= read -r line; do
        log_error "  $line"
    done < <(tail -n 40 "$f")
}

# 按版本取源码包哈希：优先 NGINX_SHA256_<ver>，其次 NGINX_SHA256 兜底。
nginx_sha256_for() {
    local ver=${1:-} var val=''
    [[ -n $ver ]] || return 1
    var="NGINX_SHA256_${ver//./_}"
    [[ -n ${!var:-} ]] && val=${!var}
    [[ -n $val ]] || val=${NGINX_SHA256:-}
    [[ -n $val ]] || return 1
    printf '%s' "$val"
}

# 编译并发：显式 NGINX_MAKE_JOBS 优先；否则按可用内存封顶（每进程约 512MB），
# 小内存机器上 nproc 全开会让 cc1 被 OOM killer 杀掉。
nginx_make_jobs() {
    local jobs mem_mb cap
    if [[ -n ${NGINX_MAKE_JOBS:-} ]]; then
        printf '%s' "$NGINX_MAKE_JOBS"; return 0
    fi
    jobs=$(nproc 2>/dev/null || printf 1)
    [[ $jobs =~ ^[0-9]+$ ]] && (( jobs > 0 )) || jobs=1
    mem_mb=$(awk '/MemAvailable/{print int($2/1024)}' "${WS_MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || printf 0)
    if [[ $mem_mb =~ ^[0-9]+$ ]] && (( mem_mb > 0 )); then
        cap=$(( mem_mb / 512 ))
        (( cap < 1 )) && cap=1
        if (( jobs > cap )); then
            log_info "内存感知：可用 ${mem_mb}MB，make 并发 ${jobs} → ${cap}"
            jobs=$cap
        fi
    fi
    printf '%s' "$jobs"
}

nginx_compile() {
    local ver=$1 tarball src jobs etc sha rc
    tarball="$SRC_CACHE_DIR/nginx-${ver}.tar.gz"
    src="$SRC_CACHE_DIR/nginx-${ver}"

    if [[ -f $tarball ]]; then
        log_info "使用已缓存的源码包：$tarball"
    else
        # 镜像候选 + 官方兜底；--mirror off 时等价于原来的直连 nginx.org
        mirror_download nginx "$tarball" "Nginx ${ver} 源码包" "FILE=nginx-${ver}.tar.gz" \
            || die "Nginx 源码下载失败（可加 --mirror cn 走国内镜像，或手工把 tarball 放到 $tarball）"
    fi

    # 完整性校验：先确认归档可读且成员路径安全，再按配置做 SHA256 校验
    ws_tar_validate "$tarball"; rc=$?
    if (( rc != 0 )); then
        rm -f "$tarball"
        if (( rc == 1 )); then
            die "源码包包含绝对路径或 .. 成员，拒绝解包（已删除缓存）：$tarball"
        fi
        die "源码包损坏，已删除缓存以便下次重新下载：$tarball"
    fi
    sha=$(nginx_sha256_for "$ver" 2>/dev/null || printf '')
    if [[ -n $sha ]]; then
        printf '%s  %s\n' "$sha" "$tarball" | sha256sum -c - >>"$WS_LOG" 2>&1 \
            || die "Nginx ${ver} 源码包 SHA256 校验不通过（期望 ${sha:0:12}…）：请核对 NGINX_SHA256_${ver//./_}"
        log_info "Nginx ${ver} 源码包 SHA256 校验通过"
    elif is_true "${NGINX_DOWNLOAD_CHECKSUM_REQUIRED:-no}"; then
        die "缺少 Nginx ${ver} 的官方 SHA256：请在 config/versions.conf 填 NGINX_SHA256_${ver//./_} 后重跑（拒绝编译来源不可验证的源码包）"
    else
        log_warn "未配置 Nginx ${ver} 的 SHA256：$tarball 仅做 tar 完整性校验。生产建议在 config/versions.conf 填入官方 sha256"
    fi

    rm -rf "$src"
    run tar -xzf "$tarball" -C "$SRC_CACHE_DIR" --no-same-owner --no-same-permissions
    [[ -f "$src/configure" ]] || die "解压后找不到 configure：$src"

    nginx_create_user
    mkdir -p "$NGINX_LOG_DIR" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" \
             "$(dirname "$NGINX_CONF")" "$ACME_WEBROOT"

    jobs=$(nginx_make_jobs)
    log_info "开始编译（configure → make -j${jobs} → make install），日志见 $WS_LOG"
    local rc=0
    # --with-pcre-jit / --with-http_v2_module 依赖系统 PCRE2/OpenSSL，已在 ensure_base_deps 安装
    WS_CMD_LABEL="Nginx ./configure" WS_CMD_TAIL_LINES=20 WS_LIVE_KIND=tail \
    WS_LIVE_LABEL='正在配置 Nginx（./configure）' \
        _ws_run_capture nginx_run_configure "$src" \
            --prefix="$NGINX_PREFIX" \
            --sbin-path="$NGINX_BIN" \
            --conf-path="$NGINX_PREFIX/conf/nginx.conf" \
            --error-log-path="$NGINX_LOG_DIR/error.log" \
            --http-log-path="$NGINX_LOG_DIR/access.log" \
            --pid-path=/run/nginx.pid \
            --lock-path=/run/lock/nginx.lock \
            --user="$RUN_USER" --group="$RUN_GROUP" \
            --with-http_ssl_module \
            --with-http_v2_module \
            --with-http_realip_module \
            --with-http_gzip_static_module \
            --with-http_stub_status_module \
            --with-http_sub_module \
            --with-http_slice_module \
            --with-http_secure_link_module \
            --with-stream \
            --with-stream_ssl_module \
            --with-stream_realip_module \
            --with-threads --with-file-aio --with-pcre-jit --with-compat \
            $NGINX_EXTRA_CONFIGURE_OPTS || rc=$?
    if (( rc != 0 )); then
        log_error "Nginx ./configure 失败（退出码 $rc）"
        ws_show_cmd_tail
        nginx_show_autoconf_err "$src"
        nginx_compile_failure_hint
        die "Nginx ./configure 失败：按上面的真实报错处理后重跑（完成后可直接复跑同一命令）"
    fi

    rc=0
    # 编译进度按真实文件数推进：src 下的 .c 是总量，objs 下已生成的 .o 是完成量
    WS_CMD_LABEL="Nginx make -j${jobs}" WS_CMD_TAIL_LINES=20 WS_LIVE_LABEL='Nginx' \
    WS_LIVE_KIND=make WS_LIVE_MAKE_SRC="$src/src" WS_LIVE_MAKE_OBJ="$src/objs" \
        _ws_run_capture nginx_run_make "$src" "$jobs" || rc=$?
    if (( rc != 0 )); then
        log_error "Nginx 编译失败（退出码 $rc）"
        ws_show_cmd_tail
        nginx_compile_failure_hint
        die "Nginx 编译失败：按上面的真实报错处理后重跑（已下载的源码包会复用）"
    fi

    rc=0
    # make install 是复制/写入阶段：没有可比对的文件数，用日志末行说明在复制什么
    WS_CMD_LABEL="Nginx make install" WS_CMD_TAIL_LINES=20 \
    WS_LIVE_KIND=tail WS_LIVE_SUB=96 WS_LIVE_LABEL='正在安装 Nginx（复制文件）' \
        _ws_run_capture nginx_run_install "$src" || rc=$?
    if (( rc != 0 )); then
        log_error "Nginx 安装失败（make install，退出码 $rc）"
        ws_show_cmd_tail
        nginx_compile_failure_hint
        die "Nginx 安装失败：按上面的真实报错处理后重跑（编译产物会复用）"
    fi

    # 源码自带的 mime.types / fastcgi 参数文件复制进主配置目录（已存在则保留原文件）
    etc=$(dirname "$NGINX_CONF")
    nginx_stage_support_files "$etc" "$src/conf"
    log_info "Nginx $ver 编译完成：$NGINX_BIN"
}

# 「刚编译安装出来的 nginx.conf」算不算用户自定义？
# nginx make install 会把 conf/nginx.conf 和 conf/nginx.conf.default 写成同样内容，
# 这个文件没有托管标记，但它是出厂配置而不是用户改过的。若按「用户配置不覆盖」处理，
# 主配置里就不会有 include conf.d/*.conf，站点全部静默不生效——比覆盖更危险。
nginx_conf_is_stock() {
    local conf=$1 dflt
    [[ -f $conf ]] || return 1
    grep -qF "$MANAGED_MARKER" "$conf" 2>/dev/null && return 1
    for dflt in "${conf}.default" "${NGINX_PREFIX}/conf/nginx.conf.default"; do
        [[ -f $dflt ]] && cmp -s "$conf" "$dflt" && return 0
    done
    return 1
}

nginx_configure() {
    log_step "生成 Nginx 主配置 / systemd 单元 / 日志轮转"
    local etc tmp unit logrotate bak
    etc=$(dirname "$NGINX_CONF")
    mkdir -p "$etc" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" "$NGINX_LOG_DIR" "$ACME_WEBROOT"
    chown -R "$RUN_USER:$RUN_GROUP" "$ACME_WEBROOT" 2>/dev/null || true

    # 主配置要 include $etc/mime.types：先确保它到位，再写配置。
    # 这一步同时兜住「NGINX_CONF 被指到别的目录」的情况。
    nginx_stage_support_files "$etc" "$NGINX_PREFIX/conf"
    if [[ ! -f "$etc/mime.types" && ${DRY_RUN:-0} -eq 0 ]]; then
        log_error "主配置需要 include $etc/mime.types，但该文件不存在（$NGINX_PREFIX/conf 下也没有）"
        log_error "最常见的两个原因："
        log_error "  1) 阶段 1「Nginx 主配置文件」填成了目录或其他非 .conf 路径（正确示例：$NGINX_PREFIX/conf/nginx.conf）"
        log_error '  2) Nginx 尚未完成编译安装（先只装 nginx，再执行站点 / 证书动作）'
        die "缺少 $etc/mime.types，写入主配置会得到一个起不来的 Nginx，已中止"
    fi

    tmp=$(mktemp)
    render_tpl "$WS_TPL_DIR/nginx.conf.tpl" "$tmp" \
        "RUN_USER=$RUN_USER" \
        "RUN_GROUP=$RUN_GROUP" \
        "NGINX_ETC=$etc" \
        "VHOST_DIR=$NGINX_VHOST_DIR" \
        "NGINX_LOG_DIR=$NGINX_LOG_DIR" \
        "CLIENT_MAX_BODY_SIZE=${CLIENT_MAX_BODY_SIZE:-64m}"
    if nginx_conf_is_stock "$NGINX_CONF"; then
        # 出厂配置：备份后直接替换成带托管标记的模板，后续即可按托管文件增量维护
        log_info "检测到 Nginx 出厂配置（与 nginx.conf.default 一致），按脚本模板替换（原文件会先备份）"
        if [[ $DRY_RUN -eq 1 ]]; then
            log_info "[dry-run] 将写入配置：$NGINX_CONF"
        else
            bak=$(backup_path "$NGINX_CONF")     # backup_path 自己会打印备份路径，这里不再重复记
            install -D -m 0644 -- "$tmp" "$NGINX_CONF" || die "写入失败：$NGINX_CONF"
            mark_changed "$NGINX_CONF" "$bak"
        fi
    else
        safe_install "$tmp" "$NGINX_CONF" 0644
    fi
    rm -f "$tmp"

    # HTTP-01 验证片段：所有站点共用，先于业务 rewrite 生效
    tmp=$(mktemp)
    render_tpl "$WS_TPL_DIR/acme-challenge.conf" "$tmp" \
        "ACME_WEBROOT=$ACME_WEBROOT"
    safe_install "$tmp" "$NGINX_SNIPPET_DIR/acme-challenge.conf" 0644
    rm -f "$tmp"

    # systemd 单元；非 systemd 环境退化为 @reboot cron
    if has_systemd; then
        tmp=$(mktemp)
        render_tpl "$WS_TPL_DIR/nginx.service.tpl" "$tmp" \
            "NGINX_BIN=$NGINX_BIN" \
            "NGINX_CONF=$NGINX_CONF"
        safe_install "$tmp" /etc/systemd/system/nginx.service 0644
        rm -f "$tmp"
        run systemctl daemon-reload
    else
        log_warn "非 systemd 环境：使用 @reboot cron 实现开机自启"
        unit=$(mktemp)
        printf '@reboot root %s -c %s\n' "$NGINX_BIN" "$NGINX_CONF" > "$unit"
        safe_install "$unit" /etc/cron.d/webstack-nginx 0644
        rm -f "$unit"
    fi

    logrotate=$(mktemp)
    # 日志目录 / 运行身份是可配置的，轮转规则不能写死 /var/log/nginx 与 www：
    # 写死会让轮转脚本每天报「no such file」，日志无限增长。
    render_tpl "$WS_TPL_DIR/nginx-logrotate.tpl" "$logrotate" \
        "NGINX_LOG_DIR=$NGINX_LOG_DIR" \
        "RUN_USER=$RUN_USER" \
        "RUN_GROUP=$RUN_GROUP"
    safe_install "$logrotate" /etc/logrotate.d/webstack-nginx 0644
    rm -f "$logrotate"
}

# 80/443 被别的进程占着时，nginx 一定起不来。这时重启服务只会得到
# 「Address already in use」埋在 journal 里，不如提前点名是谁占的。
nginx_port_blockers() {
    local p owner pid exe comm rc=0
    for p in 80 443; do
        owner=$(ws_port_owner "$p" 2>/dev/null) || continue
        pid=${owner%%|*}; owner=${owner#*|}
        exe=${owner%%|*}; comm=${owner#*|}
        [[ $exe == "$NGINX_BIN" ]] && continue      # 是本脚本的 nginx 在监听，正常
        log_error "端口 $p 被其他进程占用：PID $pid（进程 $comm，$exe）"
        rc=1
    done
    if (( rc == 1 )); then
        log_error '处理方式：停掉占用进程后重跑（systemctl stop <服务> 或 kill <PID>），或让 Nginx 换端口'
        log_error '注意：HTTP-01（webroot / standalone）证书验证必须使用 80 端口'
    fi
    return $rc
}

# 启动失败时把能查的东西一次查完打出来：nginx -t 的真实报错、端口占用、
# systemd 状态与 journal 尾部、error.log 尾部。缺了这些，用户只能看到退出码。
nginx_diagnose_start_failure() {
    local line
    log_error "Nginx 启动失败，采集诊断信息（完整日志：${WS_LOG:-未初始化}）"
    if [[ -x $NGINX_BIN ]]; then
        while IFS= read -r line; do
            [[ -n $line ]] && log_error "  nginx -t: $line"
        done < <("$NGINX_BIN" -c "$NGINX_CONF" -t 2>&1 | tail -n 10)
    fi
    nginx_port_blockers || true
    if has_systemd; then
        while IFS= read -r line; do
            [[ -n $line ]] && log_error "  journal: $line"
        done < <(journalctl -u nginx -n 15 --no-pager 2>/dev/null | tail -n 15)
        while IFS= read -r line; do
            [[ -n $line ]] && log_error "  status: $line"
        done < <(systemctl status nginx --no-pager -l 2>/dev/null | head -n 8)
    fi
    if [[ -f ${NGINX_LOG_DIR:-}/error.log ]]; then
        while IFS= read -r line; do
            [[ -n $line ]] && log_error "  error.log: $line"
        done < <(tail -n 10 "$NGINX_LOG_DIR/error.log")
    fi
    return 0
}

nginx_install() {
    local ver=$1 cur key mark
    progress_step "组件：Nginx $ver（源码编译）"
    # dry-run 只描述动作：源码包并不存在，继续往下会触发「源码包损坏」的误报，
    # nginx_configure 还会预先建目录（预演不该产生任何副作用）。
    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[dry-run] 将编译安装 Nginx $ver（前缀 $NGINX_PREFIX）"
        log_info "[dry-run] 将生成主配置 / systemd 单元 / 日志轮转，并跳过 nginx -t 与服务启动"
        return 0
    fi
    cur=$(nginx_version_installed || true)
    key="nginx-${ver}"

    if [[ $cur == "$ver" ]] && state_has "$key"; then
        log_info "Nginx $ver 已安装且状态标记存在 → 跳过编译（重复执行安全）"
    elif [[ $cur == "$ver" ]]; then
        log_info "Nginx $ver 二进制已存在 → 跳过编译，仅校验配置"
    else
        [[ -n $cur ]] && log_warn "检测到现有 Nginx $cur，将升级为 $ver；已有配置文件不会被覆盖"
        nginx_compile "$ver"
        state_set "$key" "$ver"
    fi

    mark=${#WS_CHANGED_DST[@]}
    nginx_configure

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info '[dry-run] 跳过 nginx -t、服务启动与开机自启'
        return 0
    fi

    # 顺序很关键：先 nginx -t，再起服务。
    # 反过来（先 restart）会让配置错误退化成 systemd 的
    # 「Job for nginx.service failed because the control process exited with error code」，
    # 真正的原因（哪一行 include 不到文件）被 systemd 吞掉，用户无从下手。
    if ! nginx_test; then
        log_error "nginx -t 校验未通过：$NGINX_CONF"
        nginx_test_report
        log_warn '回滚本次写入的 Nginx 配置（还原备份 / 删除本次新建）'
        rollback_since "$mark"
        die 'Nginx 主配置校验失败，本次未启动也未重启服务；修正「Nginx 主配置文件」路径或对应 include 后重跑'
    fi
    log_info 'nginx -t 校验通过'

    if ! nginx_port_blockers; then
        log_warn '回滚本次写入的 Nginx 配置，服务保持原状'
        rollback_since "$mark"
        die 'Nginx 需要的 80/443 端口被其他进程占用，未启动服务；释放端口后重跑即可'
    fi

    if ! service_start_soft nginx; then
        nginx_diagnose_start_failure
        log_warn '回滚本次写入的 Nginx 配置，服务保持原状'
        rollback_since "$mark"
        die 'Nginx 启动失败（本次配置已回滚），请按上面的诊断信息处理'
    fi
    log_info "Nginx 已启动并设为开机自启：$("$NGINX_BIN" -v 2>&1 | head -n1)"
}
