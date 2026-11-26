; Managed by oneghost — DO NOT EDIT
; 站点级通用调优。放在 conf.d 末尾，不修改发行版自带 php.ini。
memory_limit = {{PHP_MEMORY_LIMIT}}
upload_max_filesize = {{PHP_UPLOAD_MAX_FILESIZE}}
post_max_size = {{PHP_POST_MAX_SIZE}}
max_execution_time = 60
max_input_vars = 3000
{{PHP_DATE_TIMEZONE_LINE}}
expose_php = Off
cgi.fix_pathinfo = 0
display_errors = Off
log_errors = On
session.cookie_httponly = 1
session.cookie_samesite = Lax
session.use_strict_mode = 1
; 兼容优先：默认保留 On（很多框架/插件依赖远程 URL 读取）。
; 生产建议：不需要 allow_url_fopen 时改为 Off；allow_url_include 默认已 Off，不要开启。
allow_url_fopen = On

; 生产建议的 disable_functions 清单（默认不启用，按应用兼容性逐项取消注释）：
; 这些函数常被 webshell / 供应链攻击用来执行命令或读取源码；启用前先确认应用不依赖。
; disable_functions = exec,passthru,shell_exec,system,proc_open,popen,pcntl_exec,parse_ini_file,show_source
