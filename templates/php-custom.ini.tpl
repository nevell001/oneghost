; UTF-8 file. If Chinese looks garbled in vim: LANG=C.UTF-8 vim <this file>
; webstack.sh 用户自定义 PHP 配置（本文件只生成一次，之后不会被脚本覆盖）
;
; 位置与优先级：PHP 只加载本目录（conf.d）下的 *.ini，按文件名排序、后加载覆盖先加载。
; 本文件名以 zz- 开头，排在 10-webstack-opcache.ini、99-webstack.ini 之后，
; 因此这里写的同名指令会覆盖脚本默认值。不要改 99-webstack.ini（重跑会被覆盖）。
;
; 修改后先校验再平滑重载：
;   Debian / Ubuntu：sudo /usr/sbin/php-fpm<版本> -t && sudo systemctl reload php<版本>-fpm
;   RHEL / remi：    sudo php-fpm -t && sudo systemctl reload php-fpm
;
; 站点级限制（open_basedir、error_log、慢日志等）不要写在这里，改对应的 FPM pool：
;   Debian / Ubuntu：/etc/php/<版本>/fpm/pool.d/
;   RHEL / remi：    /etc/php-fpm.d/
;
; 下面只是示例，去掉行首的「;」即可启用：
;memory_limit = 512M
;upload_max_filesize = 128M
;post_max_size = 128M
;max_execution_time = 120
;date.timezone = Asia/Shanghai
