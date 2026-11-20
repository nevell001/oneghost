# Managed by webstack.sh — DO NOT EDIT
[Unit]
Description=OneGhost Nginx ({{NGINX_METHOD_LABEL}})
Documentation=https://nginx.org/en/docs/
After=network-online.target remote-fs.target nss-lookup.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=/run/nginx.pid
ExecStartPre={{NGINX_BIN}} -c {{NGINX_CONF}} -t
ExecStart={{NGINX_BIN}} -c {{NGINX_CONF}}
ExecReload={{NGINX_BIN}} -c {{NGINX_CONF}} -s reload
ExecStop=/bin/kill -s QUIT $MAINPID
KillMode=process
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535
PrivateTmp=true

[Install]
WantedBy=multi-user.target
