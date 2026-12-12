# UTF-8 file. If Chinese looks garbled in vim: LANG=C.UTF-8 vim <this file>
# ===========================================================================
# 自定义伪静态（Other）—— 由 oneghost 生成一次，之后不会被覆盖
# ===========================================================================
# 本文件被站点的 location / 直接 include，写在这里的规则就是全站回退规则。
# 改完务必校验再重载：
#     nginx -t && systemctl reload nginx
#
# ---------------------------------------------------------------------------
# 一、这个文件能写什么
# ---------------------------------------------------------------------------
#   ✔ rewrite 重写      ✔ return 跳转      ✔ if 条件
#   ✔ 精确前缀 location（location = /path、location ^~ /path/）
#
#   ✘ 不要写 location /        —— 与 vhost 自带的重复，nginx -t 会报 duplicate location
#   ✘ 不要写 location ~ \.php$  —— 会遮蔽本脚本托管的 PHP-FPM，导致 PHP 不执行
#   ✘ 不要写 server { }         —— 这里是 location 内部，不是主配置
#   ✘ 不要写 try_files          —— 默认回退已由上面的 try_files 提供
#
#   特别注意：不要把 /.well-known/acme-challenge/ 重写到别处，
#             否则 HTTPS 证书续期会失败。
#
# ---------------------------------------------------------------------------
# 二、常用写法速查
# ---------------------------------------------------------------------------
#   永久跳转：    rewrite ^/old$ /new permanent;          （301，浏览器永久缓存）
#   临时跳转：    rewrite ^/old$ /new redirect;           （302）
#   内部重写：    rewrite ^/a/(.*)$ /b.php?x=$1 last;     （URL 不变，服务端改路由）
#   条件判断：    if ($request_uri ~* "^/admin") { return 403; }
#   单点健康检查：location = /healthz { return 200 "ok\n"; }
#   屏蔽目录：    location ^~ /.git/ { deny all; }
#
#   正则里 $1 $2 是捕获组；last 表示内部重写后重新走一遍 location 匹配。
#
# ---------------------------------------------------------------------------
# 三、示例（按需去掉行首 # 即可生效）
# ---------------------------------------------------------------------------
# --- 1. 传统「/?p=123」形式（无 .htaccess 的主机）---
#rewrite ^/([0-9]+)/?$ /index.php?p=$1 last;
#rewrite ^/category/([a-z0-9-]+)/?$ /index.php?cat=$1 last;

# --- 2. 去掉 index.php 的 CodeIgniter / Yii2 风格 ---
#rewrite ^/(?!index\.php|assets/|uploads/)(.*)$ /index.php?/$1 last;

# --- 3. 只让 PHP 处理指定后缀，其余 404 ---
#location ~ ^/api/(.*)$ { try_files $uri /api.php?$query_string; }

# --- 4. 强制某路径走 HTTPS（站点已整体开 HTTPS 时无需此条）---
#if ($scheme = http) { return 301 https://$host$request_uri; }

# --- 5. 屏蔽敏感文件 ---
#location ^~ /.git/        { deny all; }
#location ^~ /.env         { deny all; }
#location ~*  \.(sql|bak)$ { deny all; }

# --- 6. 单点缓存微调（不要在这里写静态资源正则 location 或 add_header）---
# vhost 模板已带静态资源 expires=30d 的正则 location；这里再写同名正则
# 永远抢不过它，且 location 内 add_header 会屏蔽 server 级安全头（HSTS 等）。
# 只对单个文件微调时用精确匹配：
#location = /favicon.ico { expires 30d; log_not_found off; access_log off; }
#location = /robots.txt  { log_not_found off; }

# --- 7. 把 /docs/ 反代到内部服务 ---
#location ^~ /docs/ {
#    proxy_pass http://127.0.0.1:8080/;
#    proxy_set_header Host $host;
#    proxy_set_header X-Real-IP $remote_addr;
#}

# --- 8. 精确匹配的维护页 ---
#location = /maintenance { return 503; }

# ===========================================================================
# 你的规则写在下面（这行以下的 # 开头内容都会被当成注释）
# ===========================================================================