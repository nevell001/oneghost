#!/usr/bin/env bash

# 被非 bash 解释器 source 时尽早给出明确报错（主入口另有自动 re-exec 守卫）。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost Nginx 模块只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi
# Nginx 源码编译或 nginx.org 仓库二进制安装 / 主配置 / systemd 开机自启
# 关键安全点：configure 把 conf-path 指向 $NGINX_PREFIX/conf，
# 这样 make install 永远不会碰 /etc/nginx 里可能存在的用户配置。

# 运行时临时目录：绝不能落在 $NGINX_PREFIX 下。源码编译的默认值是
# prefix/{client_body,proxy,fastcgi,uwsgi,scgi}_temp，而托管 systemd 单元带
# ProtectSystem=full（/usr 只读），默认值会让大上传 / 大响应在运行期写入失败
# （500 / EROFS）；安装期 nginx -t 却因为目录已被 root 建好而全绿。
# 统一固定到 /var/lib/nginx（Debian / RHEL 打包惯例）。环境变量仅作离线测试
# 与特殊部署的逃生口，不是 versions.conf 的配置项。
NGINX_TMP_DIR=${NGINX_TMP_DIR:-/var/lib/nginx}
NGINX_TMP_SUBDIRS=(client_body proxy fastcgi uwsgi scgi)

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

# 预创建临时目录：worker 以 $RUN_USER 身份写，父目录 0755 保证可穿越、
# 子目录 0700 且属主给运行身份。显式创建而不是等 nginx 启动时自建，是为了
# 在启动前就失败（/var 只读这类故障能一次讲清），并固定属主与 SELinux 上下文。
nginx_prepare_tmp_dirs() {
    local d parent=$NGINX_TMP_DIR rc=0
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    # 显式拒绝 /usr、/boot：托管 unit 的 ProtectSystem=full 把它们挂成只读，
    # 写进去只会在运行期变成 500，不如在写配置前就说清楚。
    case $parent in
        /usr/*|/boot/*)
            log_error "Nginx 临时目录不能放在只读系统目录下：$parent"
            log_error '  托管 unit 启用 ProtectSystem=full（/usr、/boot 只读），请改用 /var 或独立数据盘'
            return 1
            ;;
    esac
    if ! install -d -m 0755 "$parent" 2>>"${OG_LOG:-/dev/null}"; then
        log_error "无法创建 Nginx 临时目录根：$parent"
        return 1
    fi
    for d in "${NGINX_TMP_SUBDIRS[@]}"; do
        install -d -m 0700 "$parent/$d" 2>>"${OG_LOG:-/dev/null}" || {
            log_error "无法创建 Nginx 临时目录：$parent/$d"
            rc=1
        }
    done
    (( rc == 0 )) || return 1
    (( EUID == 0 )) || return 0
    if getent passwd "$RUN_USER" >/dev/null 2>&1; then
        for d in "${NGINX_TMP_SUBDIRS[@]}"; do
            chown "$RUN_USER:$RUN_GROUP" "$parent/$d" 2>>"${OG_LOG:-/dev/null}" \
                || log_warn "临时目录属主设置失败：$parent/$d（应为 ${RUN_USER}:${RUN_GROUP}）"
        done
    fi
    # RHEL 系启用 SELinux 时，新建目录的上下文未必可写；nginx -t 不查 MAC，
    # 第一条真实请求才会以 AVC 拒绝。有 restorecon 就顺手把上下文归位。
    if [[ -d /sys/fs/selinux ]] && command -v restorecon >/dev/null 2>&1; then
        restorecon -R "$parent" >>"${OG_LOG:-/dev/null}" 2>&1 \
            || log_warn "restorecon 失败：$parent（请手工核对 SELinux 上下文）"
    fi
    return 0
}

# 兼容旧版临时目录布局：历史版本的 nginx 编译默认值把 *_temp 放在 $NGINX_PREFIX
# 下，用户可能因此给 unit 加过 ReadWritePaths=/usr/local/nginx/client_body_temp。
# systemd 的 ReadWritePaths 要求路径存在（没有 - 前缀不会忽略缺失）；新配置把
# 临时目录挪到 /var/lib/nginx 后，nginx 不再创建这些旧目录，而 systemd 在启动
# 阶段会以「Failed to set up mount namespacing ... No such file or directory」
# 失败（2026-12-11 线上实测）。这里保留创建它们：nginx 已不使用，但能兼容旧
# drop-in。失败只记 debug，不阻断安装。
nginx_prepare_legacy_tmp_dirs() {
    local d parent=$NGINX_PREFIX rc=0
    [[ ${DRY_RUN:-0} -eq 1 ]] && return 0
    [[ -n $parent && $parent != / && -d $parent ]] || return 0
    for d in "${NGINX_TMP_SUBDIRS[@]}"; do
        install -d -m 0700 "$parent/${d}_temp" 2>/dev/null || rc=1
    done
    if (( rc != 0 )); then
        log_debug "旧布局临时目录创建失败（不影响 /var 下的新配置）：$parent"
        return 0
    fi
    if (( EUID == 0 )) && getent passwd "$RUN_USER" >/dev/null 2>&1; then
        for d in "${NGINX_TMP_SUBDIRS[@]}"; do
            chown "$RUN_USER:$RUN_GROUP" "$parent/${d}_temp" 2>/dev/null || true
        done
    fi
    return 0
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
    mem_mb=$(awk '/MemAvailable/{print int($2/1024)}' "${OG_MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || printf 0)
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

# worker_connections：显式 NGINX_WORKER_CONNECTIONS 优先；auto 按 MemTotal 与
# CPU 数推导。每连接按 8KB（内核 socket + nginx 缓冲区）保守估算，再按 worker
# 数均摊；下限 1024，auto 上限 60000。留 4096 个描述符给 listen socket、
# 日志和临时文件，避免 worker_rlimit_nofile == worker_connections 时先 EMFILE。
# 显式值仍允许到 65535，由用户自行保证 LimitNOFILE 有足够余量。
nginx_worker_connections() {
    local v=${NGINX_WORKER_CONNECTIONS:-auto} jobs mem_mb conns
    if [[ $v != auto ]]; then
        if [[ $v =~ ^[0-9]+$ ]] && (( 10#$v >= 1 )); then
            (( 10#$v > 65535 )) && v=65535
            printf '%s' "$((10#$v))"; return 0
        fi
        log_warn "NGINX_WORKER_CONNECTIONS 非法（${v}），按 auto 推导"
    fi
    jobs=$(nproc 2>/dev/null || printf 1)
    [[ $jobs =~ ^[0-9]+$ ]] && (( jobs > 0 )) || jobs=1
    mem_mb=$(awk '/MemTotal/{print int($2/1024)}' "${OG_MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || printf 0)
    [[ $mem_mb =~ ^[0-9]+$ ]] && (( mem_mb > 0 )) || { printf '60000'; return 0; }
    conns=$(( mem_mb * 128 / jobs ))
    (( conns < 1024 )) && conns=1024
    (( conns > 60000 )) && conns=60000
    printf '%s' "$conns"
}

# worker_rlimit_nofile：显式值优先；auto = worker_connections + 4096 个日志 /
# 临时文件句柄，仍以 65535 封顶。若要更高，需同时放宽 systemd LimitNOFILE
# 与内核 fs.file-max，否则进程启动后仍会被 EMFILE 卡住。
nginx_worker_rlimit_nofile() {
    local v=${NGINX_WORKER_RLIMIT_NOFILE:-auto} conns
    if [[ $v != auto ]]; then
        if [[ $v =~ ^[0-9]+$ ]] && (( 10#$v >= 1 )); then
            (( 10#$v > 65535 )) && v=65535
            printf '%s' "$((10#$v))"; return 0
        fi
        log_warn "NGINX_WORKER_RLIMIT_NOFILE 非法（${v}），按 auto 推导"
    fi
    conns=$(nginx_worker_connections)
    (( conns >= 65535 )) && { printf '65535'; return 0; }
    conns=$(( conns + 4096 ))
    (( conns > 65535 )) && conns=65535
    printf '%s' "$conns"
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
        printf '%s  %s\n' "$sha" "$tarball" | sha256sum -c - >>"$OG_LOG" 2>&1 \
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
    log_info "开始编译（configure → make -j${jobs} → make install），日志见 $OG_LOG"
    local rc=0
    # --with-pcre-jit / --with-http_v2_module 依赖系统 PCRE2/OpenSSL，已在 ensure_base_deps 安装
    OG_CMD_LABEL="Nginx ./configure" OG_CMD_TAIL_LINES=20 OG_LIVE_KIND=tail \
    OG_LIVE_LABEL='正在配置 Nginx（./configure）' \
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
    OG_CMD_LABEL="Nginx make -j${jobs}" OG_CMD_TAIL_LINES=20 OG_LIVE_LABEL='Nginx' \
    OG_LIVE_KIND=make OG_LIVE_MAKE_SRC="$src/src" OG_LIVE_MAKE_OBJ="$src/objs" \
        _ws_run_capture nginx_run_make "$src" "$jobs" || rc=$?
    if (( rc != 0 )); then
        log_error "Nginx 编译失败（退出码 $rc）"
        ws_show_cmd_tail
        nginx_compile_failure_hint
        die "Nginx 编译失败：按上面的真实报错处理后重跑（已下载的源码包会复用）"
    fi

    rc=0
    # make install 是复制/写入阶段：没有可比对的文件数，用日志末行说明在复制什么
    OG_CMD_LABEL="Nginx make install" OG_CMD_TAIL_LINES=20 \
    OG_LIVE_KIND=tail OG_LIVE_SUB=96 OG_LIVE_LABEL='正在安装 Nginx（复制文件）' \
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
    local conf=$1 dflt orig
    [[ -f $conf ]] || return 1
    grep -qF "$MANAGED_MARKER" "$conf" 2>/dev/null && return 1
    if [[ ${NGINX_METHOD:-source} == repo ]]; then
        orig="${NGINX_CONF}.oneghost-pkg-orig"
        [[ -f $orig ]] && cmp -s "$conf" "$orig" && return 0
    fi
    for dflt in "${conf}.default" "${NGINX_PREFIX}/conf/nginx.conf.default"; do
        [[ -f $dflt ]] && cmp -s "$conf" "$dflt" && return 0
    done
    return 1
}

nginx_configure() {
    log_step "生成 Nginx 主配置 / systemd 单元 / 日志轮转"
    local etc tmp unit logrotate bak
    local worker_conns worker_rlimit limit_req_line limit_conn_line
    local limit_rate=${NGINX_LIMIT_REQ_RATE:-20r/s} limit_conn=${NGINX_LIMIT_CONN:-20}
    etc=$(dirname "$NGINX_CONF")
    mkdir -p "$etc" "$NGINX_VHOST_DIR" "$NGINX_SNIPPET_DIR" "$NGINX_LOG_DIR"
    # 临时目录必须写进配置并预先建好：默认值在 $NGINX_PREFIX 下，而 unit 的
    # ProtectSystem=full 让 /usr 只读，只有 /var 下的显式路径才在生产可用。
    nginx_prepare_tmp_dirs \
        || die "Nginx 临时目录准备失败：$NGINX_TMP_DIR（/var 只读或权限不足；确需换盘请设 NGINX_TMP_DIR 后重跑）"
    # 见函数注释：兼容旧 drop-in 里指向安装前缀的 ReadWritePaths，避免启动时
    # 因路径不存在报 226/NAMESPACE。非致命。
    nginx_prepare_legacy_tmp_dirs
    # ACME_WEBROOT 会写进 acme-challenge.conf 的 `root` 指令，同时要交给 Web
    # 用户读取，所以必须在白名单内——否则 ACME_WEBROOT=/etc 会让
    # /.well-known/acme-challenge/ 变成 /etc 的只读镜像。校验失败直接中止，
    # 不能只告警后照常渲染（这里比「跳过 chown」更严格：值本身就是错的）。
    ws_guard_acme_webroot "$ACME_WEBROOT" \
        || die "ACME_WEBROOT 不合法：$ACME_WEBROOT（见上面的 [ERROR]）。请改成 /data/wwwroot、/var/www、/www/wwwroot、/srv/www、/usr/share/nginx/html 及其子目录"
    mkdir -p "$ACME_WEBROOT/.well-known/acme-challenge"
    chown -R "$RUN_USER:$RUN_GROUP" "$ACME_WEBROOT/.well-known/acme-challenge" 2>/dev/null || true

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

    [[ $limit_rate =~ ^[0-9]+[rR]/[sm]$ ]] || {
        log_warn "NGINX_LIMIT_REQ_RATE 非法（${limit_rate}），回退 20r/s"
        limit_rate='20r/s'
    }
    [[ $limit_conn =~ ^[0-9]+$ ]] && (( 10#$limit_conn > 0 )) || {
        log_warn "NGINX_LIMIT_CONN 非法（${limit_conn}），回退 20"
        limit_conn=20
    }
    worker_conns=$(nginx_worker_connections)
    worker_rlimit=$(nginx_worker_rlimit_nofile)
    if is_true "${NGINX_LIMIT_ENABLE:-no}"; then
        limit_req_line="limit_req_zone \$binary_remote_addr zone=oneghost_req:10m rate=${limit_rate};"
        limit_conn_line="limit_conn_zone \$binary_remote_addr zone=oneghost_conn:10m;"
    else
        limit_req_line="# limit_req_zone \$binary_remote_addr zone=oneghost_req:10m rate=${limit_rate};"
        limit_conn_line="# limit_conn_zone \$binary_remote_addr zone=oneghost_conn:10m;"
    fi

    tmp=$(mktemp)
    render_tpl "$OG_TPL_DIR/nginx.conf.tpl" "$tmp" \
        "RUN_USER=$RUN_USER" \
        "RUN_GROUP=$RUN_GROUP" \
        "NGINX_ETC=$etc" \
        "VHOST_DIR=$NGINX_VHOST_DIR" \
        "NGINX_LOG_DIR=$NGINX_LOG_DIR" \
        "NGINX_TMP_DIR=$NGINX_TMP_DIR" \
        "CLIENT_MAX_BODY_SIZE=${CLIENT_MAX_BODY_SIZE:-64m}" \
        "WORKER_CONNECTIONS=$worker_conns" \
        "WORKER_RLIMIT_NOFILE=$worker_rlimit" \
        "LIMIT_REQ_ZONE_LINE=$limit_req_line" \
        "LIMIT_CONN_ZONE_LINE=$limit_conn_line" \
        "NGINX_LIMIT_CONN=$limit_conn"
    if nginx_conf_is_stock "$NGINX_CONF"; then
        # 出厂配置：备份后直接替换成带托管标记的模板，后续即可按托管文件增量维护
        log_info "检测到 Nginx 出厂配置（与 nginx.conf.default 一致），按脚本模板替换（原文件会先备份）"
        if [[ $DRY_RUN -eq 1 ]]; then
            log_info "[dry-run] 将写入配置：$NGINX_CONF"
        else
            bak=$(backup_path "$NGINX_CONF") || die "备份失败，拒绝覆盖：$NGINX_CONF"
            install -D -m 0644 -- "$tmp" "$NGINX_CONF" || die "写入失败：$NGINX_CONF"
            mark_changed "$NGINX_CONF" "$bak"
        fi
    else
        safe_install "$tmp" "$NGINX_CONF" 0644
    fi
    rm -f "$tmp"

    # HTTP-01 验证片段：所有站点共用，先于业务 rewrite 生效
    tmp=$(mktemp)
    render_tpl "$OG_TPL_DIR/acme-challenge.conf" "$tmp" \
        "ACME_WEBROOT=$ACME_WEBROOT"
    safe_install "$tmp" "$NGINX_SNIPPET_DIR/acme-challenge.conf" 0644
    rm -f "$tmp"

    # systemd 单元；非 systemd 环境退化为 @reboot cron
    if has_systemd; then
        # ProtectHome=true 会把 /home、/root 对 nginx 完全隐藏：站点根目录
        # 基址落在这两个位置时必须放宽，否则站点全部 403/404。
        local protect_home=true
        case ${WEB_ROOT_BASE:-} in
            /home|/home/*|/root|/root/*) protect_home=false ;;
        esac
        tmp=$(mktemp)
        render_tpl "$OG_TPL_DIR/nginx.service.tpl" "$tmp" \
            "NGINX_BIN=$NGINX_BIN" \
            "NGINX_CONF=$NGINX_CONF" \
            "NGINX_PROTECT_HOME=$protect_home" \
            "NGINX_METHOD_LABEL=$([[ $(nginx_method 2>/dev/null) == repo ]] && printf 'package' || printf 'source build')"
        safe_install "$tmp" /etc/systemd/system/nginx.service 0644
        rm -f "$tmp"
        run systemctl daemon-reload
    else
        log_warn "非 systemd 环境：使用 @reboot cron 实现开机自启"
        unit=$(mktemp)
        printf '# %s\n@reboot root %s -c %s\n' "$MANAGED_MARKER" "$NGINX_BIN" "$NGINX_CONF" > "$unit"
        safe_install "$unit" /etc/cron.d/oneghost-nginx 0644
        rm -f "$unit"
    fi

    # 仓库模式：nginx.org 官方包自带 /etc/logrotate.d/nginx（同样覆盖
    # /var/log/nginx/*.log），再写一份会 duplicate log entry，logrotate
    # 整体报错不执行。源码编译没有发行版规则，才需要我们补。
    if [[ $(nginx_method 2>/dev/null) == repo ]]; then
        log_info '仓库模式：沿用发行版自带 nginx 轮转规则，不写 oneghost-nginx'
    else
        logrotate=$(mktemp)
        # 日志目录 / 运行身份 / 保留天数都可配置，轮转规则不能写死：
        # 写死目录会让轮转脚本每天报「no such file」，写死天数则无法满足更长保留期。
        local nginx_keep_days
        nginx_keep_days=$(_log_keep_days 14 "${NGINX_LOG_KEEP_DAYS:-auto}" NGINX_LOG_KEEP_DAYS)
        render_tpl "$OG_TPL_DIR/nginx-logrotate.tpl" "$logrotate" \
            "NGINX_LOG_DIR=$NGINX_LOG_DIR" \
            "RUN_USER=$RUN_USER" \
            "RUN_GROUP=$RUN_GROUP" \
            "NGINX_ROTATE=$nginx_keep_days" \
            "NGINX_MAXAGE=$nginx_keep_days"
        safe_install "$logrotate" /etc/logrotate.d/oneghost-nginx 0644
        rm -f "$logrotate"
    fi
}

# 80/443 被别的进程占着时，nginx 一定起不来。这时重启服务只会得到
# 「Address already in use」埋在 journal 里，不如提前点名是谁占的。
nginx_port_blockers() {
    local p owner pid exe comm rc=0
    for p in 80 443; do
        owner=$(ws_port_owner "$p" 2>/dev/null) || continue
        pid=${owner%%|*}; owner=${owner#*|}
        exe=${owner%%|*}; comm=${owner#*|}
        # 源码升级时 nginx 的 make install 会把旧二进制改名为 <nginx>.old，
        # 正在运行的旧进程仍指向它（常见于刚编译完、服务尚未重启的窗口）。
        # 它仍是本脚本的 Nginx，不是「其他进程」。同理支持旧路径前缀。
        if [[ $exe == "$NGINX_BIN" || $exe == "${NGINX_BIN}.old" ]] \
           || [[ -n ${NGINX_PREFIX:-} && $exe == "${NGINX_PREFIX%/}/sbin/nginx" ]] \
           || [[ -n ${NGINX_PREFIX:-} && $exe == "${NGINX_PREFIX%/}/sbin/nginx.old" ]]; then
            continue
        fi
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
    local line jdiag
    log_error "Nginx 启动失败，采集诊断信息（完整日志：${OG_LOG:-未初始化}）"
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
        # systemd 的 ReadWritePaths 要求路径存在：旧 drop-in 若还指向安装前缀下
        # 的 *_temp，而新版临时目录已挪到 /var/lib/nginx，启动会以 NAMESPACE
        # 226 失败。这里点名原因和修法，避免只看到一句 mount namespacing。
        jdiag=$(journalctl -u nginx -n 50 --no-pager 2>/dev/null || true)
        case $jdiag in
            *'Failed to set up mount namespacing'*)
                log_error '  原因：systemd drop-in 的 ReadWritePaths 指向了不存在的目录'
                log_error '  常见于旧的 /usr/local/nginx/*_temp（新版临时目录已改到 /var/lib/nginx）'
                log_error '  处理：systemctl cat nginx 找到该 ReadWritePaths 行删除，或 mkdir -p 缺失目录；再 daemon-reload 后重试'
                ;;
        esac
    fi
    if [[ -f ${NGINX_LOG_DIR:-}/error.log ]]; then
        while IFS= read -r line; do
            [[ -n $line ]] && log_error "  error.log: $line"
        done < <(tail -n 10 "$NGINX_LOG_DIR/error.log")
    fi
    return 0
}

nginx_method() {
    local m=${NGINX_METHOD:-source}
    if declare -F opt >/dev/null 2>&1; then
        m=$(opt nginx_method "$m")
    fi
    case $m in
        source|repo) printf '%s' "$m" ;;
        *) return 1 ;;
    esac
}

nginx_pkg() {
    case ${OS_FAMILY:-debian} in
        rhel) printf '%s' "${NGINX_PKG_RHEL:-nginx}" ;;
        *)    printf '%s' "${NGINX_PKG_DEBIAN:-nginx}" ;;
    esac
}

nginx_repo_base() {
    local ver=${1:-} key base
    local suffix
    case ${OS_FAMILY:-debian} in
        rhel) suffix=RHEL ;;
        *)    suffix=DEBIAN ;;
    esac
    case ${ver%.*} in
        "${NGINX_MAINLINE%.*}") key="NGINX_REPO_MAINLINE_$suffix" ;;
        *)                      key="NGINX_REPO_STABLE_$suffix" ;;
    esac
    base=${!key-}
    # nginx.org 的 Ubuntu 仓库目录是 /packages/ubuntu；配置里写的是 debian
    # 前缀，直接沿用会在 apt update 时 404（ubuntu/noble 不存在于 /debian）。
    if [[ ${OS_ID,,} == ubuntu && $base == */debian* ]]; then
        base=${base/debian/ubuntu}
    fi
    printf '%s' "$base"
}

_nginx_download_key() {
    local dest=$1
    command -v curl >/dev/null 2>&1 || { log_error '缺少 curl，无法下载 Nginx 仓库公钥'; return 1; }
    if ! _ws_run_capture curl -fsSL --retry 2 --retry-delay 1 \
            --connect-timeout 10 --max-time 120 -o "$dest" "$NGINX_REPO_KEY_URL"; then
        log_error "Nginx 仓库公钥下载失败：$NGINX_REPO_KEY_URL"
        return 1
    fi
    if ! command -v gpg >/dev/null 2>&1; then
        if declare -F pkg_install_one >/dev/null 2>&1; then
            pkg_install_one gnupg || pkg_install_one gnupg2 || true
        fi
    fi
    command -v gpg >/dev/null 2>&1 \
        || { log_error '缺少 gnupg，无法校验 / 导入 Nginx 仓库公钥'; return 1; }
    verify_key_fingerprint "$dest" "${NGINX_REPO_KEY_FINGERPRINT:-}" 'Nginx 仓库公钥' \
        || { log_error 'Nginx 仓库公钥指纹校验失败，已中止导入'; return 1; }
}

# 配置 nginx.org 官方仓库（stable / mainline 按目标版本选择）。
nginx_repo_setup() {
    local ver=${1:-} base keytmp tmp src rc arch
    base=$(nginx_repo_base "$ver")
    [[ -n $base ]] || { log_error "无法解析 Nginx $ver 对应的仓库地址"; return 1; }
    log_step "配置 Nginx 官方仓库（${OS_FAMILY}，$base）"

    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将导入 nginx.org 公钥并写入仓库：$base"
        return 0
    fi

    case ${OS_FAMILY:-debian} in
        debian)
            [[ -n ${OS_CODENAME:-} ]] || { log_error '无法识别 Debian/Ubuntu 版本代号（VERSION_CODENAME）'; return 1; }
            if [[ ! -s ${NGINX_APT_KEYRING:-} ]]; then
                keytmp=$(mktemp) || return 1
                _nginx_download_key "$keytmp" || { rm -f "$keytmp"; return 1; }
                gpg --dearmor --yes -o "$NGINX_APT_KEYRING" "$keytmp" >>"${OG_LOG:-/dev/null}" 2>&1 \
                    || { rm -f "$keytmp"; log_error 'Nginx 仓库公钥 dearmor 失败'; return 1; }
                rm -f "$keytmp"
                state_set nginx-repo-keyring "$NGINX_APT_KEYRING"
            else
                log_info "沿用已有 Nginx 仓库公钥：$NGINX_APT_KEYRING"
                verify_key_fingerprint "$NGINX_APT_KEYRING" "${NGINX_REPO_KEY_FINGERPRINT:-}" 'Nginx 仓库公钥' \
                    || { log_error "已有 keyring 指纹不符：$NGINX_APT_KEYRING"; return 1; }
            fi
            src=${NGINX_APT_LIST:-/etc/apt/sources.list.d/oneghost-nginx.list}
            if [[ -f $src ]] && ! grep -qF "$MANAGED_MARKER" "$src" 2>/dev/null; then
                log_warn "沿用已有 Nginx apt 源：$src（非脚本托管，不覆盖）"
            else
                # 托管源也要随目标版本（stable ↔ mainline）更新：以前只在文件
                # 不存在时写入，从 1.30 切 1.31 时源里还是旧目录，装不到新版本。
                tmp=$(mktemp) || return 1
                printf '# %s\ndeb [signed-by=%s] %s %s nginx\n' \
                    "$MANAGED_MARKER" "$NGINX_APT_KEYRING" "$base" "$OS_CODENAME" >"$tmp"
                if [[ -f $src ]] && cmp -s "$tmp" "$src"; then
                    log_info "Nginx apt 源无变化：$src"
                else
                    safe_install "$tmp" "$src" 0644 || { rm -f "$tmp"; return 1; }
                    state_set nginx-repo-list "$src"
                fi
                rm -f "$tmp"
            fi
            apt_update_once force || return 1
            ;;
        rhel)
            arch=$(uname -m 2>/dev/null || printf x86_64)
            if [[ ! -s ${NGINX_RPM_KEY_FILE:-} ]]; then
                keytmp=$(mktemp) || return 1
                _nginx_download_key "$keytmp" || { rm -f "$keytmp"; return 1; }
                install -D -m 0644 "$keytmp" "$NGINX_RPM_KEY_FILE" || { rm -f "$keytmp"; return 1; }
                rm -f "$keytmp"
                rpm --import "$NGINX_RPM_KEY_FILE" >>"${OG_LOG:-/dev/null}" 2>&1 \
                    || { log_error "导入 Nginx RPM 公钥失败：$NGINX_RPM_KEY_FILE"; return 1; }
                state_set nginx-repo-rpm-key "$NGINX_RPM_KEY_FILE"
            else
                log_info "沿用已有 Nginx RPM 公钥：$NGINX_RPM_KEY_FILE"
                verify_key_fingerprint "$NGINX_RPM_KEY_FILE" "${NGINX_REPO_KEY_FINGERPRINT:-}" 'Nginx RPM 公钥' \
                    || { log_error "已有 RPM 公钥指纹不符：$NGINX_RPM_KEY_FILE"; return 1; }
            fi
            src=${NGINX_YUM_REPO:-/etc/yum.repos.d/oneghost-nginx.repo}
            # 用 os_el_major 而不是裸 $OS_MAJOR：第三方仓库目录只有 el8/9/10，
            # openEuler 24.03 裸拼会得到 rhel-24 这种必然 404 的路径。
            local el
            el=$(os_el_major "${OS_MAJOR:-9}" 2>/dev/null) || el=${OS_MAJOR:-9}
            if [[ -f $src ]] && ! grep -qF "$MANAGED_MARKER" "$src" 2>/dev/null; then
                log_warn "沿用已有 Nginx yum 源：$src（非脚本托管，不覆盖）"
            else
                # 同 apt：托管源随目标版本（stable ↔ mainline）更新
                tmp=$(mktemp) || return 1
                printf '# %s\n[nginx-oneghost]\nname=OneGhost nginx\nbaseurl=%s/%s/%s/\nenabled=1\ngpgcheck=1\ngpgkey=file://%s\nmodule_hotfixes=true\n' \
                    "$MANAGED_MARKER" "$base" "$el" "$arch" "$NGINX_RPM_KEY_FILE" >"$tmp"
                if [[ -f $src ]] && cmp -s "$tmp" "$src"; then
                    log_info "Nginx yum 源无变化：$src"
                else
                    safe_install "$tmp" "$src" 0644 || { rm -f "$tmp"; return 1; }
                    state_set nginx-repo-yum "$src"
                fi
                rm -f "$tmp"
            fi
            pkg_makecache_raw || log_warn 'Nginx 仓库索引刷新失败，安装时可能找不到包'
            ;;
        *)
            log_error "不支持的发行版家族：${OS_FAMILY:-未知}"
            return 1
            ;;
    esac
    return 0
}

# 仓库包首次接管时备份发行版主配置；后续 nginx_conf_is_stock 用这份备份识别。
_nginx_repo_prepare_conf() {
    local orig
    [[ -f ${NGINX_CONF:-} ]] || return 0
    grep -qF "$MANAGED_MARKER" "$NGINX_CONF" 2>/dev/null && return 0
    orig="${NGINX_CONF}.oneghost-pkg-orig"
    if [[ ! -f $orig ]]; then
        cp -p -- "$NGINX_CONF" "$orig" || { log_error "备份 Nginx 主配置失败：$NGINX_CONF"; return 1; }
        state_set nginx-pkg-conf-orig "$orig"
        log_warn "仓库模式将接管 $NGINX_CONF（原文件已备份到 $orig）"
    fi
    return 0
}

_nginx_validate_and_start() {
    local mark=$1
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

    if ws_service_active nginx; then
        # 二进制被替换（源码 make install 会把旧文件改成 nginx.old；仓库包升级同理）时，
        # reload 只会让旧进程重读配置，不会加载新二进制——必须 restart 才能真的运行新版本。
        if [[ ${NGINX_BINARY_CHANGED:-0} == 1 ]]; then
            if service_ctl restart nginx; then
                log_info 'Nginx 已重启以运行新版本'
                return 0
            fi
            log_warn 'Nginx 重启失败：回滚本次写入并尝试用旧配置恢复服务'
            rollback_since "$mark"
            if ! service_start_soft nginx; then
                nginx_diagnose_start_failure
                die 'Nginx 重启失败且旧配置也启动失败，请按上面的诊断信息处理'
            fi
            die 'Nginx 重启失败：已回滚本次配置并用旧配置恢复服务'
        fi
        # 已有进程时只 reload，避免重启打断所有站点；失败先把配置回滚，
        # 再用旧配置启动，保证「校验通过但 reload 失败」不会把线上服务留在停止状态。
        if service_ctl enable-reload nginx; then
            log_info 'Nginx 配置校验通过并已 reload（未重启现有进程）'
            return 0
        fi
        log_warn 'Nginx reload 失败：回滚本次写入并尝试用旧配置恢复服务'
        rollback_since "$mark"
        if ! service_start_soft nginx; then
            nginx_diagnose_start_failure
            die 'Nginx reload 失败且旧配置也启动失败，请按上面的诊断信息处理'
        fi
        die 'Nginx reload 失败：已回滚本次配置并用旧配置恢复服务'
    fi
    if ! service_start_soft nginx; then
        nginx_diagnose_start_failure
        log_warn '回滚本次写入的 Nginx 配置，服务保持原状'
        rollback_since "$mark"
        die 'Nginx 启动失败（本次配置已回滚），请按上面的诊断信息处理'
    fi
    log_info "Nginx 已启动并设为开机自启：$("$NGINX_BIN" -v 2>&1 | head -n1)"
}

_nginx_verify_package_modules() {
    local v missing_critical='' missing_optional='' flag
    [[ -x $NGINX_BIN ]] || { log_error "找不到 nginx 可执行文件：$NGINX_BIN"; return 1; }
    v=$("$NGINX_BIN" -V 2>&1 || true)
    for flag in --with-http_ssl_module --with-http_v2_module --with-http_realip_module; do
        case $v in *"$flag"*) ;; *) missing_critical+=" $flag" ;; esac
    done
    for flag in --with-http_gzip_static_module --with-http_stub_status_module \
                --with-http_sub_module --with-http_slice_module --with-http_secure_link_module \
                --with-stream; do
        case $v in *"$flag"*) ;; *) missing_optional+=" $flag" ;; esac
    done
    if [[ -n $missing_critical ]]; then
        log_error "Nginx 仓库包缺少必要模块：$missing_critical"
        log_error "请改用 NGINX_METHOD=source，或在目标发行版选择包含这些模块的包"
        return 1
    fi
    [[ -n $missing_optional ]] && log_warn "Nginx 仓库包未包含可选模块：$missing_optional（相关配置可能不可用）"
    return 0
}

nginx_install_repo() {
    local ver=${1:-} pkg full cur mark
    pkg=$(nginx_pkg)
    progress_step "组件：Nginx $ver（官方仓库二进制）"
    if ! pin_is_full_version "$ver"; then
        die "仓库模式需要完整补丁版本号（如 1.30.9），当前：${ver:-空}"
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        log_info "[dry-run] 将从 nginx.org 仓库安装 $pkg=$ver（${OS_FAMILY:-debian}）"
        log_info '[dry-run] 将写入托管主配置 / systemd 单元 / 日志轮转，并跳过 nginx -t 与服务启动'
        return 0
    fi
    cur=$(pin_installed_pkg_version "$pkg" 2>/dev/null || true)
    NGINX_BINARY_CHANGED=0
    full=''
    if [[ $(state_get nginx-method 2>/dev/null || printf '') == repo && -n $cur ]] \
       && [[ $(pin_pkg_upstream "$cur") == "$ver" ]]; then
        full=$cur
        log_info "$pkg 已安装 $cur → 跳过仓库配置与包安装"
    else
        nginx_repo_setup "$ver" || return 1
        full=$(pin_resolve_pkg "$pkg" "$ver" 2>/dev/null || true)
    fi
    if [[ -z $full ]]; then
        if is_true "${NGINX_SOURCE_FALLBACK:-no}"; then
            log_warn "仓库没有 $pkg $ver，按 NGINX_SOURCE_FALLBACK=yes 回落源码编译"
            nginx_install_source "$ver"
            return $?
        fi
        die "Nginx 官方仓库没有 $pkg $ver 的二进制包；可用版本：$(pin_available_text "$pkg")。可改 --nginx-version、改用 NGINX_METHOD=source，或显式设 NGINX_SOURCE_FALLBACK=yes"
    fi

    if [[ $cur == "$full" ]]; then
        log_info "$pkg 已安装精确版本 $full → 跳过包安装"
    else
        log_info "安装 $pkg：${cur:-未安装} → $full"
        pin_install_pkg "$pkg" "$full" || die "Nginx 软件包精确版本安装失败：$pkg=$full"
        [[ -n $cur ]] && NGINX_BINARY_CHANGED=1
    fi
    if [[ $(pin_policy nginx) == pin ]]; then
        pin_apply_pkg nginx "$pkg" "$full" || die 'Nginx 版本锁定失败（未写入 apt preferences / dnf versionlock）'
    fi

    state_set nginx-method repo
    state_set nginx-pkg "$pkg"
    state_set nginx-pkg-version "$full"
    state_set "nginx-${ver}" "$ver"
    _nginx_verify_package_modules || die 'Nginx 仓库包的模块不满足本脚本配置要求'
    nginx_create_user
    _nginx_repo_prepare_conf || return 1
    mark=${#OG_CHANGED_DST[@]}
    nginx_configure
    _nginx_validate_and_start "$mark"
}

nginx_install() {
    local ver=${1:-} method
    method=$(nginx_method 2>/dev/null || printf invalid)
    NGINX_METHOD=$method
    case $method in
        repo)   nginx_install_repo "$ver" ;;
        source) nginx_install_source "$ver" ;;
        *)      die "NGINX_METHOD 只支持 source / repo，当前：${method}" ;;
    esac
}

nginx_install_source() {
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
    # 版本变化意味着二进制被替换；运行中的旧进程不会因 reload 切到新二进制。
    [[ -n $cur && $cur != "$ver" ]] && NGINX_BINARY_CHANGED=1 || NGINX_BINARY_CHANGED=0

    if [[ $cur == "$ver" ]] && state_has "$key"; then
        log_info "Nginx $ver 已安装且状态标记存在 → 跳过编译（重复执行安全）"
    elif [[ $cur == "$ver" ]]; then
        log_info "Nginx $ver 二进制已存在 → 跳过编译，仅校验配置"
    else
        [[ -n $cur ]] && log_warn "检测到现有 Nginx $cur，将升级为 $ver；已有配置文件不会被覆盖"
        nginx_compile "$ver"
        state_set "$key" "$ver"
        # 记录安装方式：卸载时据此判断该删软件包还是删源码产物。
        # 原来只有仓库安装写 nginx-method（nginx.sh:687），源码安装不写，
        # 于是卸载时 method='' 走 else 分支，全靠「文件不被任何包拥有」兜底
        # 才没误删；判定路径反了，遇到 dpkg -S/rpm -qf 判不准就会出错。
        state_set nginx-method source
    fi

    mark=${#OG_CHANGED_DST[@]}
    nginx_configure

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info '[dry-run] 跳过 nginx -t、服务启动与开机自启'
        return 0
    fi

    _nginx_validate_and_start "$mark"
}
