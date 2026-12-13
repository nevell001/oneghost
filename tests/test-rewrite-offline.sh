#!/usr/bin/env bash
# 离线回归：伪静态预设（wordpress / thinkphp / laravel / none）
#
# 锁死几件容易回退的事：
#   1) 别名归一化：wp / tp / 关闭 / static 都要落到内置四档，未知值必须报错；
#   2) 片段落盘：只有 PHP 站点写 <fd>-rewrite-<preset>.conf（文件名带预设名），none 不写预设文件；
#      所有站点都会生成 rewrite-<fd>-custom.conf 说明文件，重跑不覆盖；
#   3) HTTPS 重建只引用已有片段，不重新生成（该函数在子 shell 里执行）；
#   4) 老站点（没有 vhost-<fd>-rewrite 状态）按 vhost 里已有的 include 复用，
#      再退到通用 try_files，不会被升级脚本改坏；
#   5) CLI / 向导 / 卸载都有对应的接线，避免只做了一半。
#
# 用法：bash tests/test-rewrite-offline.sh

set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-rw.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/vhost.sh"
# shellcheck disable=SC1091
. "$ROOT/lib/https.sh"

OG_TPL_DIR=$ROOT/templates
NGINX_PREFIX=$TMP/nginx
NGINX_BIN=$NGINX_PREFIX/sbin/nginx
NGINX_CONF=$TMP/nginx/conf/nginx.conf
NGINX_VHOST_DIR=$TMP/nginx/conf.d
NGINX_SNIPPET_DIR=$TMP/nginx/snippets
NGINX_LOG_DIR=$TMP/log/nginx
WEB_ROOT_BASE=$TMP/www
ACME_WEBROOT=$TMP/www/_acme
STATE_DIR=$TMP/state
DRY_RUN=0
OG_LOG=/dev/null
RUN_USER=www
RUN_GROUP=www
OS_FAMILY=debian
mkdir -p "$NGINX_SNIPPET_DIR" "$NGINX_VHOST_DIR"

progress_step() { :; }

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${1:-} == "$2" ]]; then ok "$3"; else bad "$3（期望 $2，实际 ${1:-空}）"; fi; }
has() { if grep -qF -- "$2" "$3"; then ok "$1"; else bad "$1（$3 里没有：$2）"; fi; }

echo '== 1) 别名归一化 =='
eq "$(vhost_rewrite_normalize '')"        wordpress '空值 → 默认 wordpress'
eq "$(vhost_rewrite_normalize wp)"        wordpress 'wp → wordpress'
eq "$(vhost_rewrite_normalize WordPress)" wordpress '大小写不敏感'
eq "$(vhost_rewrite_normalize tp)"        thinkphp  'tp → thinkphp'
eq "$(vhost_rewrite_normalize ThinkPHP)"  thinkphp  'ThinkPHP → thinkphp'
eq "$(vhost_rewrite_normalize lara)"      laravel   'lara → laravel'
eq "$(vhost_rewrite_normalize 关闭)"      none      '关闭 → none'
eq "$(vhost_rewrite_normalize static)"    none      'static → none'
vhost_rewrite_normalize bogus >/dev/null 2>&1 \
    && bad '未知预设应当返回非 0' || ok '未知预设返回非 0'
REWRITE_CHOICES='laravel none'; REWRITE_DEFAULT='laravel'
eq "$(vhost_rewrite_choices)" 'laravel none' 'choices 取自 REWRITE_CHOICES'
eq "$(vhost_rewrite_normalize '')" laravel '默认档可取 REWRITE_DEFAULT'
unset REWRITE_CHOICES REWRITE_DEFAULT

echo '== 2) 内置模板内容 =='
has 'WordPress 模板：前端控制器回退' 'try_files $uri $uri/ /index.php?$query_string;' \
    "$OG_TPL_DIR/rewrite-wordpress.conf.tpl"
has 'Laravel 模板：前端控制器回退' 'try_files $uri $uri/ /index.php?$query_string;' \
    "$OG_TPL_DIR/rewrite-laravel.conf.tpl"
has 'ThinkPHP 模板：rewrite 到 index.php?s=' 'rewrite ^(.*)$ /index.php?s=$1 last;' \
    "$OG_TPL_DIR/rewrite-thinkphp.conf.tpl"
for t in wordpress thinkphp laravel; do
    has "$t 模板带托管标记" 'Managed by oneghost' "$OG_TPL_DIR/rewrite-${t}.conf.tpl"
    has "$t 模板带 ASCII 编码提示" 'vim: set fileencoding=utf-8' "$OG_TPL_DIR/rewrite-${t}.conf.tpl"
done
has '自定义模板带 ASCII 编码提示' 'vim: set fileencoding=utf-8' "$OG_TPL_DIR/rewrite-custom.conf.tpl"
has '自定义模板禁止 location /' '不要写 location /' "$OG_TPL_DIR/rewrite-custom.conf.tpl"
has '自定义模板禁止遮蔽 PHP location' '不要写 location ~ \.php$' "$OG_TPL_DIR/rewrite-custom.conf.tpl"

echo '== 2b) 非 UTF-8 locale 提示 =='
out=$(LC_ALL=C LANG=C warn_non_utf8_locale 2>&1)
# 运行时提示仍用命令行方式（此时还没有文件可加 modeline），断言真实文案。
[[ $out == *'LANG=C.UTF-8'* ]] && ok 'C locale 会提示 vim 打开方式' || bad "未提示：$out"
out=$(LC_ALL=C.UTF-8 LANG=C.UTF-8 warn_non_utf8_locale 2>&1)
[[ -z $out ]] && ok 'UTF-8 locale 不提示' || bad "不应提示：$out"
out=$(LC_ALL= LANG=C.UTF-8 warn_non_utf8_locale 2>&1)
[[ -z $out ]] && ok 'LC_ALL 为空时回退到 UTF-8 LANG' || bad "不应提示：$out"
grep -q 'warn_non_utf8_locale' "$ROOT/oneghost" \
    && ok '安装流程调用 locale 提示' || bad '安装流程未调用 locale 提示'

echo '== 3) 片段生成 =='
out=$(vhost_rewrite_setup example.com thinkphp)
target="$NGINX_SNIPPET_DIR/example.com-rewrite-thinkphp.conf"
eq "$out" "include $target;" '返回可直接写入 location / 的 include'
[[ -f $target ]] && ok '片段已落盘' || bad "片段未生成：$target"
grep -qF 'rewrite ^(.*)$ /index.php?s=$1 last;' "$target" \
    && ok '片段内容为 ThinkPHP 规则' || bad '片段内容不是 ThinkPHP 规则'
has '生成的预设片段带 ASCII 编码提示' 'vim: set fileencoding=utf-8' "$target"
out=$(vhost_rewrite_setup other.com none)
eq "$out" 'try_files $uri $uri/ =404;' 'none 返回只认真实文件的 try_files'
[[ -e $NGINX_SNIPPET_DIR/rewrite-other.com.conf ]] \
    && bad 'none 不应写片段文件' || ok 'none 不写片段文件'
out=$(vhost_rewrite_setup third.com '')
eq "$out" "include $NGINX_SNIPPET_DIR/third.com-rewrite-wordpress.conf;" '空值按默认档生成'
grep -qF 'try_files $uri $uri/ /index.php?$query_string;' \
    "$NGINX_SNIPPET_DIR/third.com-rewrite-wordpress.conf" \
    && ok '默认档内容为通用 PHP 回退' || bad '默认档内容不对'

echo '== 3b) 用户自定义伪静态说明文件 =='
custom="$NGINX_SNIPPET_DIR/rewrite-example.com-custom.conf"
eq "$(vhost_rewrite_custom_path example.com)" "$custom" '路径为 rewrite-<fd>-custom.conf'
vhost_rewrite_custom_setup example.com >/dev/null 2>&1
[[ -f $custom ]] && ok '首次生成说明文件' || bad "未生成：$custom"
ACTIVE=$(grep -vE '^[[:space:]]*(#|$)' "$custom" 2>/dev/null | head -n1)
[[ -z $ACTIVE ]] && ok '文件里只有说明与注释' || bad "存在生效规则：$ACTIVE"
has '说明 server 级执行顺序' '先于 location 匹配执行' "$custom"
has '提醒不要重写 ACME 验证路径' 'acme-challenge' "$custom"
has '生成的自定义文件带 ASCII 编码提示' 'vim: set fileencoding=utf-8' "$custom"
printf 'rewrite ^/old/(.*)$ /new/$1 permanent;\n' >>"$custom"
vhost_rewrite_custom_setup example.com >/dev/null 2>&1
grep -qxF 'rewrite ^/old/(.*)$ /new/$1 permanent;' "$custom" \
    && ok '重跑保留用户规则' || bad '用户规则被覆盖/删除'
eq "$(grep -cxF 'rewrite ^/old/(.*)$ /new/$1 permanent;' "$custom")" 1 '用户规则未重复追加'
vhost_rewrite_custom_setup static-only.com >/dev/null 2>&1
[[ -f $NGINX_SNIPPET_DIR/rewrite-static-only.com-custom.conf ]] \
    && ok '纯静态站点同样生成说明文件' || bad '纯静态站点未生成说明文件'
has 'HTTP vhost 引用自定义伪静态' 'rewrite-{{FILE_DOMAIN}}-custom.conf' "$OG_TPL_DIR/vhost-http.tpl"
has 'HTTPS vhost 引用自定义伪静态' 'rewrite-{{FILE_DOMAIN}}-custom.conf' "$OG_TPL_DIR/vhost-https.tpl"
for tpl in vhost-http.tpl vhost-https.tpl; do
    php_line=$(grep -n '{{PHP_INCLUDE}}' "$OG_TPL_DIR/$tpl" | cut -d: -f1)
    custom_line=$(grep -n 'rewrite-{{FILE_DOMAIN}}-custom.conf' "$OG_TPL_DIR/$tpl" | cut -d: -f1)
    if [[ -n $php_line && -n $custom_line ]] && (( custom_line > php_line )); then
        ok "$tpl：自定义伪静态在 PHP location 之后"
    else
        bad "$tpl：自定义伪静态应在 managed PHP location 之后（php=$php_line custom=$custom_line）"
    fi
done

echo '== 4) HTTPS 重建复用已有片段（只读） =='
mkdir -p "$NGINX_SNIPPET_DIR" "$TMP/phpfrag"
frag=$TMP/phpfrag/php-ex.com.conf
printf 'fastcgi_pass unix:/run/php/php8.4-fpm-ex.sock;\n' > "$frag"
state_set 'vhost-ex.com-php' "$frag"
state_set 'vhost-ex.com-rewrite' 'thinkphp'
vhost_rewrite_setup ex.com thinkphp >/dev/null
snippet="$NGINX_SNIPPET_DIR/ex.com-rewrite-thinkphp.conf"
before=$(cksum "$snippet")
out=$(https_detect_php_lines ex.com "$TMP/nginx/conf.d/ex.com.conf")
eq "$(sed -n '1p' <<<"$out")" "include $frag;" '第 1 行仍是 PHP include'
eq "$(sed -n '2p' <<<"$out")" 'index index.php index.html index.htm;' '第 2 行是 index'
eq "$(sed -n '3p' <<<"$out")" "include $snippet;" '第 3 行引用已生成的伪静态片段'
eq "$(cksum "$snippet")" "$before" '探测函数不改写片段（可能在子 shell 中执行）'

state_set 'vhost-lost.com-php' "$frag"
state_set 'vhost-lost.com-rewrite' 'thinkphp'
out=$(https_detect_php_lines lost.com "$TMP/nginx/conf.d/lost.com.conf" 2>/dev/null)
eq "$(sed -n '3p' <<<"$out")" 'try_files $uri $uri/ /index.php?$query_string;' \
    '片段被删时退回通用回退，不引用不存在的 include'

state_set 'vhost-none.com-php' "$frag"
state_set 'vhost-none.com-rewrite' 'none'
out=$(https_detect_php_lines none.com "$TMP/nginx/conf.d/none.com.conf")
eq "$(sed -n '3p' <<<"$out")" 'try_files $uri $uri/ =404;' 'none 站点 HTTPS 重建仍只认真实文件'

echo '== 5) 老站点（无状态）兼容 =='
oldconf=$TMP/nginx/conf.d/old.com.conf
cat > "$oldconf" <<EOF
server {
    location / {
        include $NGINX_SNIPPET_DIR/rewrite-old.com.conf;
    }
}
EOF
state_set 'vhost-old.com-php' "$frag"
out=$(https_detect_php_lines old.com "$oldconf")
eq "$(sed -n '3p' <<<"$out")" "include $NGINX_SNIPPET_DIR/rewrite-old.com.conf;" \
    '沿用 vhost 里已有的伪静态 include'
printf 'server { location / { try_files $uri $uri/ /index.php?$query_string; } }\n' > "$oldconf"
out=$(https_detect_php_lines old.com "$oldconf")
eq "$(sed -n '3p' <<<"$out")" 'try_files $uri $uri/ /index.php?$query_string;' \
    '老站点没有 include 时退回通用回退规则'

# 新模板在 server 级引用了 rewrite-<fd>-custom.conf；老站点没有状态时不能把它误认成预设片段
oldconf2=$TMP/nginx/conf.d/old2.com.conf
cat > "$oldconf2" <<EOF
server {
    include $NGINX_SNIPPET_DIR/rewrite-old2.com-custom.conf;
    location / { try_files \$uri \$uri/ /index.php?\$query_string; }
}
EOF
state_set 'vhost-old2.com-php' "$frag"
out=$(https_detect_php_lines old2.com "$oldconf2")
eq "$(sed -n '3p' <<<"$out")" 'try_files $uri $uri/ /index.php?$query_string;' \
    '只含自定义片段时不会被误当成预设规则'

echo '== 6) 静态站点不受伪静态影响 =='
out=$(https_detect_php_lines static.com "$TMP/nginx/conf.d/static.com.conf")
eq "$(sed -n '3p' <<<"$out")" 'try_files $uri $uri/ =404;' '静态站点固定 =404'
eq "$(sed -n '1p' <<<"$out")" '# 站点未启用 PHP（或未找到 fastcgi 片段）' '静态站点无 PHP include'

echo '== 7) vhost_add dry-run 预告伪静态 =='
DRY_RUN=1
out=$(vhost_add demo.com "$WEB_ROOT_BASE/demo.com" 8.4 0 yes thinkphp 2>&1)
grep -qF '伪静态=thinkphp' <<<"$out" && ok 'PHP 站点预告伪静态档位' || bad "预告缺少伪静态：$out"
[[ -e $WEB_ROOT_BASE/demo.com ]] && bad 'dry-run 不应建站点目录' || ok 'dry-run 未建站点目录'
out=$(vhost_add static-demo.com "$WEB_ROOT_BASE/static-demo.com" 8.4 1 yes wordpress 2>&1)
grep -qF '伪静态' <<<"$out" && bad '纯静态站点不应预告伪静态' || ok '纯静态站点不预告伪静态'
DRY_RUN=0

echo '== 8) 接线检查 =='
has 'CLI 解析 --rewrite' 'OPT[rewrite]=${2:-}' "$ROOT/oneghost"
has 'CLI 校验伪静态取值' 'vhost_rewrite_choices' "$ROOT/oneghost"
has 'CLI 建站传入伪静态' '"$(opt rewrite)"' "$ROOT/oneghost"
has '向导询问伪静态' 'OPT[rewrite]=$rw' "$ROOT/lib/wizard.sh"
has '向导清理旧选择' "'OPT[rewrite]'" "$ROOT/lib/wizard.sh"
# 伪静态片段现在带预设名，卸载按通配符清理（<fd>-rewrite-*.conf + 旧命名）
has '卸载清理伪静态片段' '-rewrite-*.conf' "$ROOT/lib/uninstall.sh"
has '卸载区分自定义伪静态是否填写' 'vhost_rewrite_custom_path' "$ROOT/lib/uninstall.sh"
has '建站生成自定义伪静态' 'vhost_rewrite_custom_setup' "$ROOT/lib/vhost.sh"
has 'HTTPS 重建补生成自定义伪静态' 'vhost_rewrite_custom_setup' "$ROOT/lib/https.sh"
has '配置含伪静态默认档' 'REWRITE_DEFAULT=' "$ROOT/config/versions.conf"
has '状态记录伪静态档位' 'vhost-${fd}-rewrite' "$ROOT/lib/vhost.sh"

echo '== 文件名带预设（改名后可读性）=='
eq "$(vhost_rewrite_snippet_path ex.com wordpress)" "$NGINX_SNIPPET_DIR/ex.com-rewrite-wordpress.conf" 'wordpress → <fd>-rewrite-wordpress.conf'
eq "$(vhost_rewrite_snippet_path ex.com laravel)" "$NGINX_SNIPPET_DIR/ex.com-rewrite-laravel.conf" 'laravel → <fd>-rewrite-laravel.conf'
eq "$(vhost_rewrite_snippet_path ex.com none 2>/dev/null || printf 无)" '无' 'none 不产生文件路径'
eq "$(vhost_rewrite_snippet_path_legacy ex.com)" "$NGINX_SNIPPET_DIR/rewrite-ex.com.conf" '旧命名仍可算出来（供迁移）'
# 换预设时必须清掉旧预设的文件，否则两套规则并存
state_set 'vhost-ex.com-rewrite' wordpress
vhost_rewrite_setup ex.com laravel >/dev/null 2>&1
[[ -f $NGINX_SNIPPET_DIR/ex.com-rewrite-laravel.conf ]] && ok '新预设文件已生成' || bad '新预设文件缺失'
[[ ! -f $NGINX_SNIPPET_DIR/ex.com-rewrite-wordpress.conf ]] && ok '旧预设文件已清理' || bad '旧预设文件残留（两套规则并存）'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
