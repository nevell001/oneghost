# Managed by webstack.sh — DO NOT EDIT
# 脚本日志：按天保留 30 份
{{LOG_DIR}}/webstack-*.log {
    daily
    rotate 30
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    create 0640 root root
}

# PHP-FPM 站点 pool 的 slow / error 日志（每站独立文件，不 reload 也能安全轮转）
/var/log/php-fpm/*.log {
    weekly
    rotate 8
    maxsize 50M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    create 0640 {{RUN_USER}} {{RUN_GROUP}}
}

# 数据库慢查询日志
{{DB_SLOW_LOG_FILE}} {
    weekly
    rotate 8
    maxsize 100M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    create 0640 {{DB_RUN_USER}} {{DB_RUN_GROUP}}
}
