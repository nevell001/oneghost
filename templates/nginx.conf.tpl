# Managed by webstack.sh — DO NOT EDIT
# 主配置。自定义请放到 conf.d/ 或去掉本行（去掉后本脚本将不再覆盖该文件）。
user  {{RUN_USER}} {{RUN_GROUP}};
worker_processes  auto;
worker_rlimit_nofile 65535;
pid  /run/nginx.pid;

events {
    use epoll;
    multi_accept on;
    worker_connections 65535;
}

http {
    include       {{NGINX_ETC}}/mime.types;
    default_type  application/octet-stream;

    log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                    '$status $body_bytes_sent "$http_referer" '
                    '"$http_user_agent" "$http_x_forwarded_for" '
                    'rt=$request_time uct=$upstream_connect_time urt=$upstream_response_time';

    access_log  {{NGINX_LOG_DIR}}/access.log main;
    error_log   {{NGINX_LOG_DIR}}/error.log warn;

    server_tokens off;
    sendfile      on;
    tcp_nopush    on;
    tcp_nodelay   on;
    types_hash_max_size 2048;
    keepalive_timeout  65;
    client_max_body_size {{CLIENT_MAX_BODY_SIZE}};
    client_body_buffer_size 128k;

    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_comp_level 5;
    gzip_min_length 1024;
    gzip_types text/plain text/css application/json application/javascript
               application/xml application/xml+rss text/javascript
               image/svg+xml application/x-font-ttf;

    # 每个站点一个 .conf；脚本生成的带托管标记，用户手写的不会被覆盖
    include {{VHOST_DIR}}/*.conf;
}
