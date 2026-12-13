# Managed by oneghost — DO NOT EDIT
# vim: set fileencoding=utf-8 :  （让 vim 按 UTF-8 读取，中文不再乱码）
# WordPress 伪静态：真实文件 / 目录直接返回，其余交给 index.php（保留查询串）
try_files $uri $uri/ /index.php?$query_string;
