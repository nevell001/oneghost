# Managed by oneghost — DO NOT EDIT
# 追加式调优片段：不修改发行版自带 my.cnf，去掉本行后脚本不再覆盖。
[mysqld]
character-set-server = utf8mb4
# 排序规则固定用 utf8mb4_unicode_ci，**不要改成 utf8mb4_0900_ai_ci**：
#   - utf8mb4_0900_ai_ci 是 MySQL 8.0 新增的，MariaDB 完全没有这个 collation，
#     写进去会让 MariaDB 启动直接失败（Unknown collation）；
#   - utf8mb4_unicode_ci 在 MySQL 5.7 / 8.x 与 MariaDB 全系都支持，
#     是本脚本「同一份配置在两种数据库上都能跑」的前提。
# 如果你的应用在建表语句里硬编码了 utf8mb4_0900_ai_ci，换到 MariaDB 后会报错，
# 需要改成 utf8mb4_unicode_ci（排序结果略有差异：0900 基于 UCA 9.0，unicode_ci 基于 4.0）。
collation-server = utf8mb4_unicode_ci
bind-address = {{DB_BIND_ADDRESS}}
# X Protocol（MySQL 8.4 的 33060 端口）不受 bind-address 控制，必须单独指定，
# 否则即使 bind-address=127.0.0.1，33060 仍监听所有网卡（实测 Rocky 10 上
# `ss -tlnp` 显示 *:33060）。MariaDB 没有 X Protocol，也不认 mysqlx_bind_address /
# mysqlx 参数，因此该行仅对 MySQL 输出，MariaDB 留空。
{{DB_MYSQLX_LINE}}
innodb_buffer_pool_size = {{DB_INNODB_BUFFER_POOL}}
{{DB_INNODB_LOG_SETTING}}
innodb_flush_log_at_trx_commit = 1
max_connections = {{DB_MAX_CONNECTIONS}}
table_open_cache = {{DB_TABLE_OPEN_CACHE}}
tmp_table_size = {{DB_TMP_TABLE_SIZE}}
max_heap_table_size = {{DB_TMP_TABLE_SIZE}}
skip_name_resolve = ON

# 慢查询（MySQL 与 MariaDB 都支持这些通用项）
slow_query_log = {{DB_SLOW_QUERY}}
slow_query_log_file = {{DB_SLOW_LOG_FILE}}
long_query_time = {{DB_SLOW_TIME}}

[client]
default-character-set = utf8mb4
