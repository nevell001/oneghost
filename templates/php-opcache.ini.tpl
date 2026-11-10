; Managed by webstack.sh — DO NOT EDIT
; OPcache 调优。仅在选择 opcache 缓存组件时安装。
opcache.enable = 1
opcache.enable_cli = 0
opcache.memory_consumption = {{PHP_OPCACHE_MEMORY}}
opcache.interned_strings_buffer = 16
opcache.max_accelerated_files = 10000
opcache.max_wasted_percentage = 10
opcache.validate_timestamps = 1
opcache.revalidate_freq = 2
opcache.save_comments = 1
opcache.enable_file_override = 0
; 生产环境可在压测后改为 tracing / 1255；默认关闭避免兼容性问题
opcache.jit = off
opcache.jit_buffer_size = 0
