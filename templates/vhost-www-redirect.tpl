# Managed by oneghost — DO NOT EDIT
# 裸域 → www 的 301 跳转（可选，80 端口侧）。
#
# 为什么单独一个 server 块：同一个 server_name 里做跳转会让本域名的业务
# location 也被牵连。分成两个 server 后，规则互不影响：
#   - 这个块只负责 {{SERVER_NAME}} → {{WWW_NAME}}
#   - 业务 server 块只写 www.{{SERVER_NAME}}
#
# 站点已开 HTTPS 时，脚本会按 vhost-www-redirect-https.tpl 在同一文件里
# 追加裸域的 443 跳转块（证书同时覆盖裸域与 www）。
#
# ACME 验证必须在跳转之前放行，否则续期会被 301 打断（HTTP-01 要求
# 原样返回验证文件，跟随跳转到另一个主机名会失败）。
server {
    listen 80 backlog=65535;
    listen [::]:80 backlog=65535;
    server_name {{SERVER_NAME}};

    include {{NGINX_SNIPPET_DIR}}/acme-challenge.conf;

    # 保留路径与查询串：/a/b?x=1 → https://www.example.com/a/b?x=1
    location / {
        return 301 {{WWW_SCHEME}}://{{WWW_NAME}}$request_uri;
    }
}