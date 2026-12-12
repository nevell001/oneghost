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

# PHP-FPM 站点 pool 的 slow / error 日志拆到独立文件
# /etc/logrotate.d/oneghost-php-fpm（见 templates/oneghost-logrotate-php.tpl）：
# RHEL 系 php-fpm 包自带覆盖 /var/log/php-fpm 的规则，写在同一份里会
# duplicate log entry，logrotate 整体报错不执行。

# 数据库慢查询日志：MySQL 需要 FLUSH SLOW LOGS 才会 reopen，脚本不持有管理凭据，
# 因此保留 copytruncate；轮转瞬间可能丢少量慢查询行，调整频率可降低影响。
# 注意：copytruncate 下 create 不生效（logrotate 手册明确说明），文件权限由
# 创建时的 chmod 600（lib/db.sh）固定，不要指望这里的 create 收紧权限。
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
}
