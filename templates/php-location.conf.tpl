# Managed by oneghost — DO NOT EDIT
# 由 vhost 以 include 引入；每个站点一个片段，socket 可指向独立 FPM pool。
location ~ \.php$ {
    try_files $uri =404;
    fastcgi_pass unix:{{PHP_SOCKET}};
    fastcgi_index index.php;
    # 16×16k = 256k 响应缓冲；博客详情页常超过 128k，"8 16k" 会让
    # Nginx 把剩余部分写 fastcgi_temp 磁盘，高并发时变成磁盘瓶颈。
    fastcgi_buffers 16 16k;
    fastcgi_buffer_size 32k;
    fastcgi_busy_buffers_size 32k;
    fastcgi_temp_file_write_size 64k;
    # 本地 Unix socket 不该等 30s；FPM 队列满时应尽快失败而不是占住 worker。
    fastcgi_connect_timeout 5s;
    fastcgi_send_timeout 60s;
    fastcgi_read_timeout 60s;
    # 复用与 FPM 的连接，减少高并发下的 connect/close 开销。
    fastcgi_keep_conn on;
    include {{NGINX_ETC}}/fastcgi.conf;
}
