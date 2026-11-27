# Managed by oneghost — DO NOT EDIT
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
# KillMode=mixed：停止时先向主进程发 SIGTERM，超时后再 SIGKILL 整个 cgroup，
# 避免只杀 master 留下 worker 占着端口。ExecReload 是独立命令，不受此设置影响。
KillMode=mixed
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535
PrivateTmp=true
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateDevices=true
ProtectKernelTunables=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
