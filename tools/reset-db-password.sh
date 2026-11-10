#!/usr/bin/env bash
# ===========================================================================
# 重置已安装 MySQL / MariaDB 的 root 密码（等价于 webstack.sh db-passwd）
#   sudo bash tools/reset-db-password.sh                    交互输入新密码
#   sudo bash tools/reset-db-password.sh -y                 自动生成 24 位随机密码
#   sudo bash tools/reset-db-password.sh --db-root-password 'Str0ng!Pass'
#   sudo bash tools/reset-db-password.sh --force-reset      忘记密码时允许免密重启重置
#
# 常规方式按「现有凭据 → socket 免密 → 首次临时密码」依次尝试，成功后验证登录
# 并更新 /root/.webstack_db_credentials（600）。--force-reset 会临时以
# skip-grant-tables 重启数据库，期间不接受网络连接，请避开业务高峰。
# ===========================================================================
# 解释器守卫（POSIX 语法，必须位于所有 bash 特性之前）
if [ -z "${BASH_VERSION:-}" ]; then
    if [ -r "$0" ] && command -v bash >/dev/null 2>&1 \
       && [ "${WEBSTACK_REEXEC:-}" != "$0" ]; then
        export WEBSTACK_REEXEC="$0"
        exec bash "$0" "$@"
    fi
    printf '%s\n' '[FAIL] 本脚本只能用 bash 运行：bash ./tools/reset-db-password.sh' >&2
    exit 1
fi

set -uo pipefail
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS_ROOT="$(cd "$TOOLS_DIR/.." && pwd)"
# 统一走主入口，密码策略、日志、凭据文件与 --dry-run 行为保持一处实现
exec bash "$WS_ROOT/webstack.sh" db-passwd "$@"
