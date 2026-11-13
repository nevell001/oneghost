# Managed by webstack.sh — DO NOT EDIT
# UTF-8 file. If Chinese looks garbled in vim: LANG=C.UTF-8 vim <this file>
# WordPress 伪静态：真实文件 / 目录直接返回，其余交给 index.php（保留查询串）
try_files $uri $uri/ /index.php?$query_string;
