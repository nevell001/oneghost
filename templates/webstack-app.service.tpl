# Managed by webstack.sh — DO NOT EDIT
# webstack-app-type={{APP_TYPE}}
[Unit]
Description=webstack app {{APP_NAME}} ({{APP_TYPE}})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User={{APP_USER}}
Group={{APP_GROUP}}
WorkingDirectory={{APP_DIR}}
EnvironmentFile={{APP_ENV}}
ExecStart={{APP_BIN}} {{APP_ARGS}}
Restart=always
RestartSec=3s
TimeoutStopSec=30s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=webstack-{{APP_NAME}}

# 最小权限：应用只应读写自己的工作目录与 /var，不得提权或触碰内核 / 家目录
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome={{APP_PROTECT_HOME}}
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
