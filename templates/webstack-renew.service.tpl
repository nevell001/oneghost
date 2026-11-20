# Managed by webstack.sh — DO NOT EDIT
[Unit]
Description=OneGhost TLS certificate renewal
Documentation=file://{{TOOLS_DIR}}/renew-all.sh
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash {{TOOLS_DIR}}/renew-all.sh --config {{CONFIG_FILE}} --quiet
# 续期脚本内部自行推送告警，这里不额外发邮件
StandardOutput=null
StandardError=journal
