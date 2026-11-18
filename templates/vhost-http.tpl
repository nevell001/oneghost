# Managed by webstack.sh — DO NOT EDIT
# HTTP 虚拟主机。手工定制后请删掉首行托管标记，脚本便不会再覆盖它。
server {
    listen 80;
    listen [::]:80;
    server_name {{SERVER_NAME}};
    root {{WEB_ROOT}};
    {{INDEX_LINE}}
    charset utf-8;

    access_log {{NGINX_LOG_DIR}}/{{FILE_DOMAIN}}.access.log main;
    error_log  {{NGINX_LOG_DIR}}/{{FILE_DOMAIN}}.error.log warn;

    # ACME HTTP-01 验证（^~ 优先于下面的业务 rewrite，必须保留）
    include {{NGINX_SNIPPET_DIR}}/acme-challenge.conf;

    {{PHP_INCLUDE}}

    # 自定义伪静态：只生成一次、之后不覆盖；server 级规则先于 location 执行。
    # 放在 PHP location 之后，避免自定义正则 location 遮蔽管理的 FPM handler。
    include {{NGINX_SNIPPET_DIR}}/rewrite-{{FILE_DOMAIN}}-custom.conf;

    location / {
        {{TRY_FILES_LINE}}
    }

    location ~* \.(?:css|js|jpg|jpeg|png|gif|ico|webp|svg|woff2?|ttf|eot|map)$ {
        expires 30d;
        access_log off;
        # 不要在 location 里 add_header：会屏蔽 server 级安全头的继承。
        # expires 已生成 Cache-Control；文件名无哈希，不标 immutable。
    }

    location ~ /\.(?!well-known) { deny all; }
}
