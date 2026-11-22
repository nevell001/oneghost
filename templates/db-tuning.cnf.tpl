# Managed by webstack.sh — DO NOT EDIT
# 追加式调优片段：不修改发行版自带 my.cnf，去掉本行后脚本不再覆盖。
[mysqld]
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci
bind-address = {{DB_BIND_ADDRESS}}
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
