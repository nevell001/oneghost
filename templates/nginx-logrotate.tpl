# Managed by oneghost — DO NOT EDIT
# 访问日志量随流量线性增长：NGINX_LOG_KEEP_DAYS 可单独调小/调大。
# auto = 14 天；rotate（份数）与 maxage（按天硬删）同时写，避免轮转没按天跑时失准。
{{NGINX_LOG_DIR}}/*.log {
    daily
    rotate {{NGINX_ROTATE}}
    maxage {{NGINX_MAXAGE}}
    missingok
    notifempty
    compress
    delaycompress
    sharedscripts
    create 0640 {{RUN_USER}} {{RUN_GROUP}}
    postrotate
        # 用 -s 而不是 -f：nginx 停服后可能留下空 PID 文件，空值会让 kill 报 usage
        if [ -s /run/nginx.pid ]; then kill -USR1 "$(cat /run/nginx.pid)"; fi
    endscript
}
