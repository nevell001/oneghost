# Managed by webstack.sh — DO NOT EDIT
# 由 vhost 以 include 引入；每个站点一个片段，socket 可指向独立 FPM pool。
location ~ \.php$ {
    try_files $uri =404;
    fastcgi_pass unix:{{PHP_SOCKET}};
    fastcgi_index index.php;
    fastcgi_buffers 8 16k;
    fastcgi_buffer_size 32k;
    fastcgi_connect_timeout 30s;
    fastcgi_read_timeout 60s;
    include {{NGINX_ETC}}/fastcgi.conf;
}
