#!/usr/bin/env bash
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

nginx_compile() {
    local ver=$1 tarball src jobs etc
    tarball="$SRC_CACHE_DIR/nginx-${ver}.tar.gz"
    src="$SRC_CACHE_DIR/nginx-${ver}"

    if [[ -f $tarball ]]; then
        log_info "使用已缓存的源码包：$tarball"
    else
        # 镜像候选 + 官方兜底；--mirror off 时等价于原来的直连 nginx.org
        mirror_download nginx "$tarball" "Nginx ${ver} 源码包" "FILE=nginx-${ver}.tar.gz" \
            || die "Nginx 源码下载失败（可加 --mirror cn 走国内镜像，或手工把 tarball 放到 $tarball）"
    fi

    # 完整性校验：至少能完整解出目录列表；配置 SHA256 时再做哈希校验
    if ! tar tzf "$tarball" >/dev/null 2>&1; then
        rm -f "$tarball"
        die "源码包损坏，已删除缓存以便下次重新下载：$tarball"
    fi
    if [[ -n ${NGINX_SHA256:-} ]]; then
        printf '%s  %s\n' "$NGINX_SHA256" "$tarball" | sha256sum -c - >>"$WS_LOG" 2>&1 \
            || die "Nginx 源码包 SHA256 校验不通过，请核对 NGINX_SHA256"
    fi

    rm -rf "$src"
    run tar -xzf "$tarball" -C "$SRC_CACHE_DIR"
    [[ -f "$src/configure" ]] || die "解压后找不到 configure：$src"

    nginx_create_user
    mkdir -p "$NGINX_LOG_DIR" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" \
             "$(dirname "$NGINX_CONF")" "$ACME_WEBROOT"

    jobs=${NGINX_MAKE_JOBS:-$(nproc 2>/dev/null || printf 1)}
    log_info "开始编译（make -j${jobs}），日志见 $WS_LOG"
    # --with-pcre-jit / --with-http_v2_module 依赖系统 PCRE2/OpenSSL，已在 ensure_base_deps 安装
    (
        cd "$src" && ./configure \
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
            $NGINX_EXTRA_CONFIGURE_OPTS
    ) >>"$WS_LOG" 2>&1 || die "Nginx ./configure 失败，详见 $WS_LOG 末尾"

    ( cd "$src" && make -j"$jobs" && make install ) >>"$WS_LOG" 2>&1 \
        || die "Nginx 编译/安装失败，详见 $WS_LOG 末尾"

    # 源码自带的 mime.types / fastcgi 参数文件复制进 /etc/nginx（已存在则保留原文件）
    etc=$(dirname "$NGINX_CONF")
    local f
    for f in mime.types fastcgi.conf fastcgi_params scgi_params uwsgi_params koi-utf win-utf; do
        if [[ -f "$src/conf/$f" && ! -e "$etc/$f" ]]; then
            install -m 0644 "$src/conf/$f" "$etc/$f"
            log_debug "安装标准文件：$etc/$f"
        fi
    done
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
            bak=$(backup_path "$NGINX_CONF")
            install -D -m 0644 -- "$tmp" "$NGINX_CONF" || die "写入失败：$NGINX_CONF"
            mark_changed "$NGINX_CONF" "$bak"
            log_info "原文件已备份：$bak"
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
    cat > "$logrotate" <<'EOF'
# Managed by webstack.sh — DO NOT EDIT
/var/log/nginx/*.log {
    daily
    rotate 14
    missingok
    notifempty
    compress
    delaycompress
    sharedscripts
    create 0644 www www
    postrotate
        if [ -f /run/nginx.pid ]; then kill -USR1 "$(cat /run/nginx.pid)"; fi
    endscript
}
EOF
    safe_install "$logrotate" /etc/logrotate.d/webstack-nginx 0644
    rm -f "$logrotate"
}

nginx_install() {
    local ver=$1 cur key
    log_step "组件：Nginx $ver"
    cur=$(nginx_version_installed || true)
    key="nginx-${ver}"

    if [[ $cur == "$ver" ]] && state_has "$key"; then
        log_info "Nginx $ver 已安装且状态标记存在 → 跳过编译（重复执行安全）"
    elif [[ $cur == "$ver" ]]; then
        log_info "Nginx $ver 二进制已存在 → 跳过编译，仅校验配置"
    else
        [[ -n $cur ]] && log_warn "检测到现有 Nginx $cur，将升级为 $ver；/etc/nginx 下的配置不会被覆盖"
        nginx_compile "$ver"
        state_set "$key" "$ver"
    fi

    local mark=${#WS_CHANGED_DST[@]}
    nginx_configure

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[dry-run] 跳过服务启动与开机自启"
    else
        service_ctl enable-now nginx
        if ! nginx_test; then
            log_error "nginx -t 失败，回滚本次 Nginx 配置写入"
            rollback_since "$mark"
            die "Nginx 主配置校验失败，请查看 $WS_LOG"
        fi
        log_info "Nginx 已启动并设为开机自启：$("$NGINX_BIN" -v 2>&1 | head -n1)"
    fi
}
