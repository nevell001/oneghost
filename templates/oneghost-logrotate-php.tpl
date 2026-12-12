# Managed by oneghost — DO NOT EDIT
# PHP-FPM 站点 pool 的 slow / error 日志（每站独立文件）。
# 仅当发行版没有自带覆盖 /var/log/php-fpm 的轮转规则（RHEL 系 php-fpm 包
# 自带 /etc/logrotate.d/php-fpm，两者同写一份日志会触发 duplicate log entry，
# 导致整个 logrotate 配置报错不执行）时才安装本文件，见 lib/common.sh。
# 使用 reopen（SIGUSR1）而不是 copytruncate：php-fpm 收到信号后重新打开日志 fd，
# 不会丢并发写入的行，也不需要 reload 整个服务。
# 目录属主是 RUN_USER（见 lib/php.sh），必须配 su，否则 logrotate 报
# "parent directory has insecure permissions" 并拒绝轮转。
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
    su {{RUN_USER}} {{RUN_GROUP}}
    postrotate
        for pid in /run/php-fpm/*.pid /run/php/php*-fpm.pid /run/php-fpm/php*-fpm.pid; do
            [ -s "$pid" ] || continue
            kill -USR1 "$(cat "$pid" 2>/dev/null)" 2>/dev/null || true
        done
    endscript
    create 0640 {{RUN_USER}} {{RUN_GROUP}}
}
