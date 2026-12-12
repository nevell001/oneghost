# Managed by oneghost — DO NOT EDIT
# 裸域的 443 跳转（裸域 301 → www 的 HTTPS 侧，由脚本在站点已有证书时追加）。
# 证书同时覆盖裸域与 www，所以裸域可以直接在 443 上接握手再跳走；
# 没有 443 块时，https://裸域 会落到 443 default_server 被 ssl_reject_handshake 拒绝。
server {
    listen 443 ssl backlog=65535;
    listen [::]:443 ssl backlog=65535;
    http2 on;
    server_name {{SERVER_NAME}};
    ssl_certificate     {{SSL_FULLCHAIN}};
    ssl_certificate_key {{SSL_KEY}};
    include {{NGINX_SNIPPET_DIR}}/ssl-params.conf;

    include {{NGINX_SNIPPET_DIR}}/acme-challenge.conf;

    location / {
        return 301 https://{{WWW_NAME}}$request_uri;
    }
}
