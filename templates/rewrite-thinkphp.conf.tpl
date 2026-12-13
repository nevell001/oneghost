# Managed by oneghost — DO NOT EDIT
# vim: set fileencoding=utf-8 :  （让 vim 按 UTF-8 读取，中文不再乱码）
# ThinkPHP 伪静态：不存在的路径重写到 index.php?s=<原路径>
if (!-e $request_filename) {
    rewrite ^(.*)$ /index.php?s=$1 last;
}
