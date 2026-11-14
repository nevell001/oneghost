# UTF-8 file. If Chinese looks garbled in vim: LANG=C.UTF-8 vim <this file>
# webstack.sh 站点自定义伪静态（本文件只生成一次，之后不会被脚本覆盖）
#
# 位置：<片段目录>/rewrite-<域名>-custom.conf，被 vhost 的 server { } 直接 include。
# 执行顺序：server 级 rewrite/return 先于 location 匹配执行，因此这里的规则优先于
#           WordPress / ThinkPHP / Laravel 预设（预设片段在 location / 内生效）。
#
# 写法：只写 rewrite / return / if，或精确 / 前缀 location（location = /path、location ^~ /path/）。
#       不要写 location /（与 vhost 自带的重叠，nginx -t 会报 duplicate location）；
#       不要写 location ~ \.php$（会遮蔽管理的 PHP-FPM handler，导致 PHP 不执行）。
#       不要写 try_files（默认回退已在 location / 内），也不要再写 server { }。
# 注意：不要写 ^/(.*)$ 这类全站重写，也不要把 /.well-known/acme-challenge/
#       重写到别处，否则证书续期会失败。
#
# 改完校验并平滑重载：nginx -t && systemctl reload nginx
# 想完全关掉预设、只用自己的规则：建站或重建时加 --rewrite none。
#
# 示例（去掉行首 # 后生效）：
#rewrite ^/old/(.*)$ /new/$1 permanent;
#rewrite ^/article/([0-9]+)\.html$ /article.php?id=$1 last;
#location = /healthz { return 200 "ok\n"; }
