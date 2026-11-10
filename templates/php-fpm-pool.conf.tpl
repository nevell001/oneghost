; Managed by webstack.sh — DO NOT EDIT
; 每个站点独立 pool：进程、日志、open_basedir 相互隔离，避免跨站读取。
[{{POOL_NAME}}]
user = {{RUN_USER}}
group = {{RUN_GROUP}}

listen = {{PHP_SOCKET}}
listen.owner = {{RUN_USER}}
listen.group = {{RUN_GROUP}}
listen.mode = 0660

pm = dynamic
pm.max_children = {{PM_MAX_CHILDREN}}
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 4
pm.max_requests = 1000
pm.process_idle_timeout = 10s

request_terminate_timeout = 60s
catch_workers_output = yes
decorate_workers_output = no
slowlog = /var/log/php-fpm/{{POOL_NAME}}.slow.log
request_slowlog_timeout = 5s

security.limit_extensions = .php
php_admin_value[error_log] = /var/log/php-fpm/{{POOL_NAME}}.error.log
php_admin_flag[log_errors] = on
php_admin_value[open_basedir] = {{WEB_ROOT}}:/tmp/:/var/tmp/
