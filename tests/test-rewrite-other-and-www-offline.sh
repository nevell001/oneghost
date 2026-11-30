#!/usr/bin/env bash
# ===========================================================================
# tests/test-rewrite-other-and-www-offline.sh
# ---------------------------------------------------------------------------
# 两个新功能的离线回归：
#   A) 伪静态 Other 选项：生成带示例的模板，用户自写规则
#   B) 裸域 → www 的 301 跳转
#
# A 的关键约定：
#   - other 生成的片段**不预设 try_files 回退**（用户既然自己写，就别塞兜底）
#   - 已存在的文件永不覆盖（用户改动是资产）
#   - 模板必须包含常见示例，且明确写出「不要写什么」
#
# B 的关键约定：
#   - 只对裸域生效：www.* / *.example.com / 三级域名都不处理
#   - 业务 server 块改用 www.域名
#   - 跳转块必须放行 ACME 验证，否则证书续期被打断
#   - 跳转协议跟随站点：已开 HTTPS 就跳 https
#
# 用法：bash tests/test-rewrite-other-and-www-offline.sh
# ===========================================================================
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ws-rw.XXXXXX")
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
eq()  { if [[ ${2:-} == "$3" ]]; then ok "$1"; else bad "$1（期望 '$3'，实际 '${2:-}'）"; fi; }

chk() { local content=$1 pat=$2 name=$3; if grep -qF -- "$pat" <<<"$content"; then ok "$name"; else bad "$name（未找到：$pat）"; fi; }
nchk() { local content=$1 pat=$2 name=$3; if grep -qF -- "$pat" <<<"$content"; then bad "$name（不应出现：$pat）"; else ok "$name"; fi; }

echo '== A) 伪静态 other 预设 =='
VH=$(cat "$ROOT/lib/vhost.sh")
TPL=$ROOT/templates/rewrite-other.conf.tpl

chk "$VH" 'other|custom|self|自定义|其他' 'other 可被归一化识别'
chk "$VH" 'rewrite-other.conf.tpl' '引用 other 模板'
chk "$(cat "$ROOT/config/versions.conf")" 'wordpress thinkphp laravel other none' '配置里列了 other'
chk "$(cat "$ROOT/oneghost")" 'other（生成模板供自写）' 'CLI 帮助提到 other'

[[ -f $TPL ]] && ok '模板文件存在' || bad '模板文件缺失'
T=$(cat "$TPL")
# 模板必须告诉用户「不要写什么」——否则最常见的错误（写 location /）
# 会让 nginx -t 报 duplicate location，用户很难自己定位
chk "$T" '不要写 location /' '模板警告不要写 location /'
chk "$T" '不要写 location ~ \.php$' '模板警告不要写 PHP location'
chk "$T" 'acme-challenge' '模板提醒 ACME 续期路径'
chk "$T" 'rewrite ^/old$ /new permanent;' '示例：重定向'
chk "$T" 'last;' '示例：内部重写'
chk "$T" 'return 403;' '示例：条件拦截'
chk "$T" 'proxy_pass' '示例：反向代理'
chk "$T" 'expires 30d' '示例：静态缓存'
chk "$T" 'nginx -t' '模板给出校验命令'

echo '== A) other 不预设兜底回退 =='
# 关键行为：选 other 时只 include 用户文件，不额外写 try_files 规则，
# 否则用户的规则可能被一条意料之外的兜底覆盖
_body=$(sed -n '/if \[\[ \$preset == other \]\]; then/,/^    fi$/p' "$ROOT/lib/vhost.sh")
chk "$_body" 'include %s;' 'other 只 include 用户文件'
nchk "$_body" 'try_files' 'other 不写 try_files 兜底'
chk "$_body" '保留已有自定义伪静态' '已存在时不覆盖'

echo '== B) 裸域 → www 跳转 =='
chk "$VH" 'vhost_www_redirect_enabled' '提供启用判断'
chk "$VH" 'vhost_www_redirect_setup' '提供生成函数'
chk "$VH" 'www.${domain}' '业务块 server_name 改为 www'
chk "$(cat "$ROOT/templates/vhost-www-redirect.tpl")" 'include {{NGINX_SNIPPET_DIR}}/acme-challenge.conf;' '跳转块放行 ACME 验证'
chk "$(cat "$ROOT/templates/vhost-www-redirect.tpl")" 'return 301' '使用 301'
chk "$(cat "$ROOT/templates/vhost-www-redirect.tpl")" '$request_uri' '保留路径与查询串'
chk "$(cat "$ROOT/oneghost")" '--www-redirect' 'CLI 提供 --www-redirect'
chk "$(cat "$ROOT/oneghost")" '--no-www-redirect' 'CLI 提供关闭开关'

echo '== B) 只对裸域生效 =='
# www.* / *.example.com / 三级域名都不该触发（用 case 分支判断）
_setup=$(sed -n '/^vhost_www_redirect_setup()/,/^}/p' "$ROOT/lib/vhost.sh")
chk "$_setup" 'www.*|\*.*) return 0' '跳过 www. 与泛域名'
chk "$_setup" '*.*.*)       return 0' '跳过三级及以上域名'
chk "$_setup" 'scheme=https' '已开 HTTPS 时跳 https'
chk "$_setup" '[ -e $target ]' '关闭时删除跳转块'

echo '== B) 交互向导会询问 =='
WZ=$(cat "$ROOT/lib/wizard.sh")
chk "$WZ" 'wizard_ask_www_redirect' '提供询问函数'
chk "$WZ" '301 跳转到' '提示说明是 301'
# 默认值：推荐开启（裸域与 www 并存会被搜索引擎当成重复内容）
chk "$WZ" "（推荐）\" yes 'yes y 1 no n 2'" '默认值改为 yes'
chk "$WZ" 'no|n|2)' '显式拒绝时走 no 分支'
chk "$WZ" '裸域跳转已启用（默认值）' '非交互模式记录日志'
chk "$WZ" 'www.*|\*.*) return 0' '裸域判断一致'
# 快速部署与自定义安装都要调用
_n=$(grep -c 'wizard_ask_www_redirect "' <<<"$WZ")
if (( _n >= 2 )); then ok "两条建站路径都询问（$_n 处）"; else bad "只有 ${_n} 处调用，应 >= 2"; fi

echo '== set -u 安全：关联数组未定义键 =='
# 实测 ${OPT[k]:-} 对不存在的键仍报 unbound，会让所有建站直接失败
chk "$VH" '[[ -v OPT[www_redirect] ]]' 'vhost 用 -v 判断键存在'
chk "$WZ" '[[ -v OPT[www_redirect] ]]' 'wizard 用 -v 判断键存在'
_out=$(bash -c 'set -u; OPT=([a]=1); local_v=${OPT[www_redirect]:-}' 2>&1 || true)
if [[ $_out == *unbound* ]]; then
    ok '确认 ${OPT[k]:-} 在 set -u 下不安全（已避开）'
else
    ok '当前 bash 未触发该问题（仍保留 -v 写法更稳）'
fi

echo '== B) 证书必须覆盖跳转目标（www）=='
# 启用裸域跳转后，用户访问的是 https://www.example.com ——
# 证书里没有 www 就是主站证书不匹配。所以 www 从「可选」变成「必须」。
HT=$(cat "$ROOT/lib/https.sh")
chk "$HT" 'mandatory_www' '区分强制包含 www 的场景'
chk "$HT" '裸域已配置 301 到 www，www 必须覆盖' '日志说明为何必须签 www'
chk "$HT" '证书不匹配' 'www 解析不到时明确说明后果'
chk "$HT" '--no-www 与裸域跳转互斥' '--no-www 与跳转冲突时拒绝'
chk "$HT" 'vhost-${_fd_key}-www-redirect' '读取跳转状态用的是 fd 键'

echo '== B) 证书强制逻辑的行为 =='
# 模拟：状态里记录了跳转 → 若 www 解析不到必须 die，而不是「只签主域名」
_body=$(sed -n '/local fd_www=/,/^    fi$/p' "$ROOT/lib/https.sh")
chk "$_body" 'die "裸域跳转需要 www.${domain} 可解析' '解析失败直接中止'
chk "$_body" 'mandatory_www=1' '启用跳转时置 mandatory 标记'
# 「只签主域名」的分支要保留（非跳转场景仍适用），但必须被 elif 挡住
chk "$_body" 'elif (( mandatory_www ))' '强制场景优先于只签主域名'

echo '== B) 建站阶段就提示 www 解析状态 =='
# 证书那步才拦太晚；建站时 www 的可达性直接决定跳转是否可用，
# 以及后续 HTTPS 能否成功。
CM=$(cat "$ROOT/lib/common.sh")
chk "$CM" 'ws_domain_resolves()' 'DNS 探测放在 common.sh（建站时 https 未必已加载）'
chk "$HT" 'ws_domain_resolves "$1"' 'https 复用同一实现（无重复逻辑）'
chk "$WZ" 'ws_domain_resolves "$target"' '向导里检查 www 解析'
chk "$WZ" 'HTTPS 要求证书覆盖它' '开了 HTTPS 时说明是硬性前置条件'
chk "$WZ" '解析正常，裸域跳转可直接生效' '解析正常时给正面反馈'
chk "$VH" '裸域跳转已生成，但目标主机打不开' 'vhost 单独执行时也提示'

# 没有 getent 时不能拦正常流程（宁可漏报）
_body=$(sed -n '/^ws_domain_resolves()/,/^}/p' "$ROOT/lib/common.sh")
chk "$_body" 'command -v getent' '检查 getent 是否存在'
chk "$_body" '|| return 0' '缺工具时放行而不是拦截'

echo '== 站点列表展示跳转状态 =='
chk "$VH" 'vhost-${fd}-www-redirect' 'vhost_list 读取跳转状态'
chk "$VH" '裸域301→www' '列表里标出跳转'
chk "$VH" '裸域301→www·未解析' '跳转目标未解析时单独标记'
# 只对启用跳转的站点展示，不能给所有站点都加标记
_blist=$(sed -n '/^vhost_list()/,/^}/p' "$ROOT/lib/vhost.sh")
chk "$_blist" 'if [[ $www == yes ]]' '仅启用的站点才展示标记'

echo '== 主域名解析检查（建站阶段）=='
chk "$VH" '当前无法解析到任何地址' '主域名未解析时提示'
chk "$VH" '站点仍会正常生成' '明确说明不阻断'
chk "$VH" '改 hosts' '给出本地测试的变通办法'
# 位置：必须在 server_name 计算之前用 $domain，而不是事后补
_ln_check=$(grep -n '主域名解析检查' "$ROOT/lib/vhost.sh" | cut -d: -f1)
_ln_sn=$(grep -n 'local server_name=$domain' "$ROOT/lib/vhost.sh" | cut -d: -f1)
if [[ -n $_ln_check && -n $_ln_sn ]] && (( _ln_check < _ln_sn )); then
    ok '检查发生在 server_name 计算之前（用 $domain）'
else
    bad "位置异常（check=${_ln_check:-?} server_name=${_ln_sn:-?}）"
fi

echo '== 站点目录属主修正（--fix-owner）=='
# 起因：建站时目录 chown 成 www:www(正确)，但用 sudo 上传文件后新文件
# 属主是 root:root，PHP 写不进去；而重跑 vhost 对已存在目录故意不碰属主，
# 所以需要一个显式入口。
chk "$VH" 'vhost_fix_owner()' '提供属主修正函数'
chk "$VH" 'chown -R "$RUN_USER:$RUN_GROUP" "$root"' '递归改回运行用户'
chk "$VH" '拒绝修正该路径' '拒绝修正系统目录'
chk "$VH" '站点目录不存在' '目录不存在时给出建站提示'
chk "$VH" '顶层目录权限已设为 755' '只调顶层权限'
chk "$VH" '文件权限未动' '明确说明不递归改文件权限'
chk "$(cat "$ROOT/oneghost")" '--fix-owner' 'CLI 提供 --fix-owner'
chk "$VH" '[dry-run] 需要修正的条目约' 'dry-run 报告影响条目数'

# 关键：不能碰系统目录（与 vhost_add 同一条红线）
_fo=$(sed -n '/^vhost_fix_owner()/,/^}/p' "$ROOT/lib/vhost.sh")
chk "$_fo" '|/etc|/usr|/var|/root' '硬编码系统目录黑名单'

echo '== 记忆化与会话一致性 =='
# 阶段 3 按 e 回阶段 2 改域名后，旧的 www_redirect 决定不能沿用
chk "$WZ" 'WIZARD_WWW_ASKED_FOR' '记录上次询问的域名'
chk "$WZ" '域名变了：丢弃旧决定' '域名变更时重新询问'
# el10 的 MySQL 拦截要同时出现在「菜单显示」与「用户强行输入」两处
# 曾据单次失败在向导里锁死 el10 的 MySQL，实测是误判（Rocky 10.3 可正常安装），
# 已移除锁定；改为在安装阶段预检 MariaDB 残留 + 禁用弱依赖。
if grep -qF 'MySQL 当前装不上' <<<"$WZ"; then
    bad '向导仍保留 el10「装不上」的错误锁定'
else
    ok '已移除 el10 的错误锁定'
fi
chk "$(cat "$ROOT/lib/db.sh")" 'db_install_type_switch_guard' '改为安装阶段预检'

echo '== 配置校验不硬编码版本列表 =='
# PHP_SECURITY_MIN_* 的分支列表曾硬编码 82..85，加 8.6 后静默漏校验
CC=$(cat "$ROOT/lib/config_cmd.sh")
nchk "$CC" 'for php_branch in 82 83 84 85; do' '不再硬编码 82-85 列表'
chk "$CC" 'PHP_SECURITY_MIN_([0-9]+)' '按已配置的键动态推导分支'

echo '== 主菜单包含降级入口 =='
ENTRY2=$(cat "$ROOT/oneghost")
chk "$(cat "$ROOT/lib/wizard.sh")" '数据库跨大版本降级' '主菜单列出降级'
chk "$(cat "$ROOT/lib/wizard.sh")" 'ACTION=db-downgrade' '选 6 走 db-downgrade'

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1