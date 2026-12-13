# Managed by oneghost — DO NOT EDIT
# HTTPS 虚拟主机（443）。与 80 跳转块拼接后写入同一 .conf。
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name {{SERVER_NAME}};
    root {{WEB_ROOT}};
    {{INDEX_LINE}}
    charset utf-8;

    access_log {{NGINX_LOG_DIR}}/{{FILE_DOMAIN}}.access.log main buffer=64k flush=5s;
    error_log  {{NGINX_LOG_DIR}}/{{FILE_DOMAIN}}.error.log warn;

    ssl_certificate     {{SSL_FULLCHAIN}};
    ssl_certificate_key {{SSL_KEY}};
    # OCSP stapling 需要完整的中间证书链
    ssl_trusted_certificate {{SSL_FULLCHAIN}};
    include {{NGINX_SNIPPET_DIR}}/ssl-params.conf;

    include {{NGINX_SNIPPET_DIR}}/acme-challenge.conf;

    # 隐藏文件拦截必须先于下面的正则 location 书写：
    # 正则 location 按出现顺序匹配，放最后会被 location ~ \.php$ 与静态资源
    # location 抢先 —— /.env.php 会被交给 PHP 执行，/.git/config.js 会被返回。
    # （^~ 的 ACME 片段优先级更高，不受此处顺序影响。）
    location ~ /\.(?!well-known) { deny all; }

    {{PHP_INCLUDE}}

    # 自定义伪静态：只生成一次、之后不覆盖；server 级规则先于 location 执行。
    # 放在 PHP location 之后，避免自定义正则 location 遮蔽管理的 FPM handler。
    include {{NGINX_SNIPPET_DIR}}/rewrite-{{FILE_DOMAIN}}-custom.conf;

    location / {
        {{TRY_FILES_LINE}}
    }

    # 静态资源：1 年缓存 + immutable。只有文件名带内容哈希（?v= / 构建产物）时
    # 才能安全这么做；WordPress 等插件生成的 /wp-content/uploads/xxx.jpg 名字不变，
    # 标 1 年会让用户看不到新图，所以按路径分流。
    location ~* ^/(?:assets|static|build|dist|_next/static|wp-content/themes/[^/]+/assets)/.+\.(?:css|js|jpg|jpeg|png|gif|ico|webp|avif|svg|woff2?|ttf|eot|map)$ {
        expires 1y;
        add_header Cache-Control "public, immutable";
        access_log off;
        try_files $uri =404;
    }

    location ~* \.(?:css|js|jpg|jpeg|png|gif|ico|webp|avif|svg|woff2?|ttf|eot|map)$ {
        expires 30d;
        access_log off;
        # 不要在 location 里 add_header：那会让 ssl-params.conf 的
        # nosniff / X-Frame-Options / Referrer-Policy / HSTS 全部失效。
        # expires 已生成 Cache-Control；文件名无哈希，不标 immutable。
    }
}
