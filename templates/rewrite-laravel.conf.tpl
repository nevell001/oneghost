# Managed by webstack.sh — DO NOT EDIT
# UTF-8 file. If Chinese looks garbled in vim: LANG=C.UTF-8 vim <this file>
# Laravel 伪静态：站点根目录应指向项目的 public/；其余请求交给 index.php
try_files $uri $uri/ /index.php?$query_string;
