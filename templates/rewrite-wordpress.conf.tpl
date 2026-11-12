# Managed by webstack.sh — DO NOT EDIT
# WordPress 伪静态：真实文件 / 目录直接返回，其余交给 index.php（保留查询串）
try_files $uri $uri/ /index.php?$query_string;
