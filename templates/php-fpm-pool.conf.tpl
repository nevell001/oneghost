; Managed by oneghost — DO NOT EDIT
; 每个站点独立 pool：进程、日志、open_basedir 相互隔离，避免跨站读取。
[{{POOL_NAME}}]
user = {{RUN_USER}}
group = {{RUN_GROUP}}

listen = {{PHP_SOCKET}}
listen.owner = {{RUN_USER}}
listen.group = {{RUN_GROUP}}
listen.mode = 0660
; 内核 somaxconn 已是 65535；显式写出来，避免发行版默认值把它压回去。
listen.backlog = 65535

pm = dynamic
pm.max_children = {{PM_MAX_CHILDREN}}
pm.start_servers = {{PM_START_SERVERS}}
pm.min_spare_servers = {{PM_MIN_SPARE_SERVERS}}
pm.max_spare_servers = {{PM_MAX_SPARE_SERVERS}}
pm.max_requests = 1000
; pm.process_idle_timeout 只在 pm = ondemand 时生效，dynamic 下写了会被忽略；
; 需要快速回收空闲进程时改用 pm = ondemand 并取消下一行注释。
; pm.process_idle_timeout = 10s

request_terminate_timeout = 60s
; worker 的 stdout/stderr 不再往主 php-fpm.log 里灌（catch_workers_output = no）：
; 本 pool 已把 PHP 错误直接写入下面的独立 error_log，两处都开会让同一个报错
; 分散在主日志与本文件之间，排障时容易漏看（PHP 手册：catch_workers_output
; 是把 worker 输出重定向到「主 error_log」）。
slowlog = /var/log/php-fpm/{{POOL_NAME}}.slow.log
request_slowlog_timeout = {{PHP_SLOW_TIMEOUT}}s

security.limit_extensions = .php
php_admin_value[error_log] = /var/log/php-fpm/{{POOL_NAME}}.error.log
php_admin_flag[log_errors] = on
; open_basedir 按前缀匹配：站点根必须带尾斜杠，否则 /data/wwwroot/foo
; 能读到 /data/wwwroot/foo.com、/data/wwwroot/foo-bak 这类同前缀目录。
php_admin_value[open_basedir] = {{WEB_ROOT}}/:/tmp/:/var/tmp/
; 站点启用 HTTPS 时才注入（见 lib/vhost.sh）；纯 HTTP 站点留空，否则登录态会失效。
{{SESSION_SECURE_LINE}}

; 站点标识：PHP 进程继承到环境里，应用 / 中间件可用它标记自己产生的慢查询，
; 从而把全局慢日志按站点聚合（oneghost slow --by-site）。
; 不是安全边界（同池进程互相可见），只用于可观测性分组。
env[ONEGHOST_SITE] = {{POOL_NAME_SHORT}}
