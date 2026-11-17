# Managed by webstack.sh — DO NOT EDIT
# webstack-app-type={{APP_TYPE}}
[Unit]
Description=webstack app {{APP_NAME}} ({{APP_TYPE}})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory={{APP_DIR}}
EnvironmentFile={{APP_ENV}}
ExecStart={{APP_BIN}} {{APP_ARGS}}
Restart=always
RestartSec=3s
TimeoutStopSec=30s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=webstack-{{APP_NAME}}

[Install]
WantedBy=multi-user.target
