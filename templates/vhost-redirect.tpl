# Managed by oneghost — DO NOT EDIT
# 80 → 443 跳转。ACME 验证片段优先级更高，所以续期不会被 301 打断。
server {
    listen 80 backlog=65535;
    listen [::]:80 backlog=65535;
    server_name {{SERVER_NAME}};

    include {{NGINX_SNIPPET_DIR}}/acme-challenge.conf;

    location / {
        return 301 https://$host$request_uri;
    }
}
