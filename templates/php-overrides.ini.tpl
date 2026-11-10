; Managed by webstack.sh — DO NOT EDIT
; 站点级通用调优。放在 conf.d 末尾，不修改发行版自带 php.ini。
memory_limit = {{PHP_MEMORY_LIMIT}}
upload_max_filesize = {{PHP_UPLOAD_MAX_FILESIZE}}
post_max_size = {{PHP_POST_MAX_SIZE}}
max_execution_time = 60
max_input_vars = 3000
date.timezone = Asia/Shanghai
expose_php = Off
cgi.fix_pathinfo = 0
display_errors = Off
log_errors = On
session.cookie_httponly = 1
session.cookie_samesite = Lax
session.use_strict_mode = 1
allow_url_fopen = On
