# Managed by oneghost — DO NOT EDIT
# 主配置。自定义请放到 conf.d/ 或去掉本行（去掉后本脚本将不再覆盖该文件）。
user  {{RUN_USER}} {{RUN_GROUP}};
worker_processes  auto;
# 由脚本按 CPU / 内存推导（默认 65535 上限）；实际还受 systemd LimitNOFILE
# 与内核 fs.file-max 约束，要更高需同步放宽。
worker_rlimit_nofile {{WORKER_RLIMIT_NOFILE}};
pid  /run/nginx.pid;

events {
    use epoll;
    multi_accept on;
    # 每 worker 的连接上限；auto 推导结果上限 65535。
    worker_connections {{WORKER_CONNECTIONS}};
}

http {
    include       {{NGINX_ETC}}/mime.types;
    default_type  application/octet-stream;

    log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                    '$status $body_bytes_sent "$http_referer" '
                    '"$http_user_agent" "$http_x_forwarded_for" '
                    'rt=$request_time uct=$upstream_connect_time urt=$upstream_response_time';

    # 日志缓冲：高 RPS 下避免每个请求一次小写入；轮转用 USR1，缓冲区会正常刷盘。
    access_log  {{NGINX_LOG_DIR}}/access.log main buffer=64k flush=5s;
    error_log   {{NGINX_LOG_DIR}}/error.log warn;

    server_tokens off;
    sendfile      on;
    tcp_nopush    on;
    tcp_nodelay   on;
    reset_timedout_connection on;
    types_hash_max_size 2048;
    # 静态文件元数据缓存：博客的图片/CSS/JS 命中后不再每次 stat。
    open_file_cache max=10000 inactive=30s;
    open_file_cache_valid 60s;
    open_file_cache_min_uses 2;
    open_file_cache_errors on;
    keepalive_timeout  65;
    keepalive_requests 1000;
    client_max_body_size {{CLIENT_MAX_BODY_SIZE}};
    client_body_buffer_size 128k;
    client_header_buffer_size 4k;
    large_client_header_buffers 4 16k;
    client_header_timeout 15s;
    client_body_timeout   30s;
    send_timeout          30s;

    # 临时文件目录固定到 /var，不跟随安装前缀：托管 systemd 单元启用
    # ProtectSystem=full（/usr 连同默认前缀 /usr/local/nginx 只读），沿用
    # 编译默认的 $NGINX_PREFIX/*_temp 会让大上传 / 大响应在运行期以 EROFS
    # 500 收场，而安装期 nginx -t 因为目录已被 root 建好，一路全绿。
    client_body_temp_path {{NGINX_TMP_DIR}}/client_body;
    proxy_temp_path       {{NGINX_TMP_DIR}}/proxy;
    fastcgi_temp_path     {{NGINX_TMP_DIR}}/fastcgi;
    uwsgi_temp_path       {{NGINX_TMP_DIR}}/uwsgi;
    scgi_temp_path        {{NGINX_TMP_DIR}}/scgi;

    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_comp_level 5;
    gzip_min_length 1024;
    gzip_types text/plain text/css application/json application/javascript
               application/xml application/xml+rss text/javascript
               image/svg+xml application/x-font-ttf application/manifest+json
               application/wasm text/xml application/rss+xml;
    # 已存在 .gz 预压缩文件时直接发送（构建产物常见），省一次压缩开销。
    gzip_static on;
    # 小于 1k 的响应压缩收益为负，仍按 gzip_min_length 跳过；
    # text/html 默认就在 gzip_types 里，不需要重复列举。

    # 可选限流区：默认注释。设 NGINX_LIMIT_ENABLE=yes 后由脚本启用；
    # 启用后还需在具体 server/location 里引用才会真正限流，例如：
    #   limit_req zone=oneghost_req burst=40 nodelay;
    #   limit_conn oneghost_conn {{NGINX_LIMIT_CONN}};
    # fail2ban 的 nginx-limit-req jail 也只在 NGINX_LIMIT_ENABLE=yes 时才会启用。
    {{LIMIT_REQ_ZONE_LINE}}
    {{LIMIT_CONN_ZONE_LINE}}

    # 兜底站点：Host / SNI 未匹配任何站点时直接断开（444），不暴露默认页或证书。
    # 生成的站点配置都不带 default_server；手工配置也请保持该标记唯一。
    server {
        listen 80 default_server backlog=65535;
        listen [::]:80 default_server backlog=65535;
        server_name _;
        return 444;
    }

    # 443 兜底：未匹配的 SNI 直接拒绝握手，不回落到字母序第一个 HTTPS 站点
    # （否则直连 IP 访问 443 会拿到首个站点的证书与页面）。
    # ssl_reject_handshake 需要 nginx >= 1.19.4；本脚本可选版本均满足。
    server {
        listen 443 ssl default_server backlog=65535;
        listen [::]:443 ssl default_server backlog=65535;
        server_name _;
        ssl_reject_handshake on;
    }

    # 每个站点一个 .conf；脚本生成的带托管标记，用户手写的不会被覆盖
    include {{VHOST_DIR}}/*.conf;
}
