# Managed by webstack.sh — DO NOT EDIT
{{NGINX_LOG_DIR}}/*.log {
    daily
    rotate 14
    missingok
    notifempty
    compress
    delaycompress
    sharedscripts
    create 0644 {{RUN_USER}} {{RUN_GROUP}}
    postrotate
        if [ -f /run/nginx.pid ]; then kill -USR1 "$(cat /run/nginx.pid)"; fi
    endscript
}
