# Managed by oneghost — DO NOT EDIT
# vim: set fileencoding=utf-8 :  （让 vim 按 UTF-8 读取，中文不再乱码）
# Laravel 伪静态：站点根目录应指向项目的 public/；其余请求交给 index.php
try_files $uri $uri/ /index.php?$query_string;
