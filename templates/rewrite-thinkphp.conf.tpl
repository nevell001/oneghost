# Managed by webstack.sh — DO NOT EDIT
# UTF-8 file. If Chinese looks garbled in vim: LANG=C.UTF-8 vim <this file>
# ThinkPHP 伪静态：不存在的路径重写到 index.php?s=<原路径>
if (!-e $request_filename) {
    rewrite ^(.*)$ /index.php?s=$1 last;
}
