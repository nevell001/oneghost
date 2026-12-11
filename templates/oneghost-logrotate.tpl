# Managed by oneghost — DO NOT EDIT
# 脚本日志与托管任务日志（tasks add 的输出）：按天保留。
# auto = 30 天；LOG_KEEP_DAYS 可统一覆盖，rotate 与 maxage 同时生效。
# 这些文件由脚本 / cron 以 >> 追加写，没有 reopen 接口；copytruncate 在截断瞬间可能丢行。
# 能改成「写新文件 / reopen」的日志见下方 PHP-FPM 段。
{{LOG_DIR}}/oneghost-*.log {{LOG_DIR}}/tasks/*.log {
    daily
    rotate {{LOG_ROTATE_SCRIPT}}
    maxage {{LOG_MAXAGE_SCRIPT}}
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    create 0640 root root
}

# PHP-FPM 站点 pool 的 slow / error 日志（每站独立文件）。
# 使用 reopen（SIGUSR1）而不是 copytruncate：php-fpm 收到信号后重新打开日志 fd，
# 不会丢并发写入的行，也不需要 reload 整个服务。
/var/log/php-fpm/*.log {
    weekly
    rotate {{LOG_ROTATE_WEEKLY}}
    maxage {{LOG_MAXAGE_WEEKLY}}
    maxsize 50M
    missingok
    notifempty
    compress
    delaycompress
    sharedscripts
    postrotate
        for pid in /run/php-fpm/*.pid /run/php/php*-fpm.pid /run/php-fpm/php*-fpm.pid; do
            [ -s "$pid" ] || continue
            kill -USR1 "$(cat "$pid" 2>/dev/null)" 2>/dev/null || true
        done
    endscript
    create 0640 {{RUN_USER}} {{RUN_GROUP}}
}

# 数据库慢查询日志：MySQL 需要 FLUSH SLOW LOGS 才会 reopen，脚本不持有管理凭据，
# 因此保留 copytruncate；轮转瞬间可能丢少量慢查询行，调整频率可降低影响。
{{DB_SLOW_LOG_FILE}} {
    weekly
    rotate {{LOG_ROTATE_WEEKLY}}
    maxage {{LOG_MAXAGE_WEEKLY}}
    maxsize 100M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    create 0640 {{DB_RUN_USER}} {{DB_RUN_GROUP}}
}
