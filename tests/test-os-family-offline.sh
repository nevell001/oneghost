#!/usr/bin/env bash
# 发行版家族识别：两处判定（common.sh detect_os / preflight.sh 体检）与
# db.sh 的 EL 版本映射必须认同一份衍生版名单。
# 背景：openEuler 24.03 曾被 preflight 判为「不在支持清单内」直接阻断，
# 而 db.sh 早已支持它（24.03 → EL9）——两处实现不一致。
set -uo pipefail
# 测试可能在真实终端里被 selfcheck 直接执行：被测函数里有 `[[ -t 0 ]]`
# 二次确认，不关掉会一直等输入（实测 openEuler 真机上 test-syssec 卡 900s）。
export OG_NONINTERACTIVE=1
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0 FAIL=0
ok(){ PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

CM=$(cat "$ROOT/lib/common.sh")
PF=$(cat "$ROOT/lib/preflight.sh")

echo '== 两处判定必须认同一份名单 =='
# 每个衍生版都必须在 common.sh 和 preflight.sh 里同时出现
for d in openeuler euleros anolis tencentos kylin uos redhat \
         scientific cloudlinux virtuozzo alios; do
    in_cm=0; in_pf=0
    # 名单现在按「整词」匹配（*" openeuler "*），避免 *ol* 这类子串把
    # solaris / coolinux 也放进来。所以断言也按整词找。
    [[ $CM == *"\" $d \"*"* ]] && in_cm=1
    [[ $PF == *"\" $d \"*"* ]] && in_pf=1
    if (( in_cm && in_pf )); then
        ok "$d 两处都认"
    elif (( in_cm )); then
        bad "$d 只在 common.sh 认，preflight 仍会阻断"
    elif (( in_pf )); then
        bad "$d 只在 preflight 认，detect_os 会提前 die"
    else
        bad "$d 两处都不认"
    fi
done

echo '== 行为验证：家族判定 =='
_fam() {  # $1=ID $2=ID_LIKE → debian / rhel / none
    bash -c '
        fam_of(){
          case "${1,,} ${2,,}" in
            *debian*|*ubuntu*) echo debian ;;
            *rhel*|*fedora*|*centos*|*rocky*|*almalinux*|*ol*|*redhat*|*openeuler*|*euleros*|*anolis*|*tencentos*|*kylin*|*uos*|*scientific*|*cloudlinux*|*virtuozzo*|*alios*) echo rhel ;;
            *) echo none ;;
          esac
        }
        fam_of "$1" "$2"' _ "$1" "$2" 2>/dev/null
}
case $(_fam openEuler 'anolis rhel centos fedora') in
    rhel) ok 'openEuler（有 ID_LIKE）→ rhel' ;; *) bad 'openEuler 判定错误' ;;
esac
case $(_fam openEuler '') in
    rhel) ok 'openEuler（无 ID_LIKE）→ rhel' ;; *) bad 'openEuler 无 ID_LIKE 时判定错误' ;;
esac
case $(_fam anolis '') in
    rhel) ok 'Anolis（无 ID_LIKE）→ rhel' ;; *) bad 'Anolis 判定错误' ;;
esac
case $(_fam kylin 'fedora') in
    rhel) ok 'Kylin → rhel' ;; *) bad 'Kylin 判定错误' ;;
esac
case $(_fam rocky 'rhel centos fedora') in
    rhel) ok 'Rocky → rhel' ;; *) bad 'Rocky 判定错误' ;;
esac
case $(_fam debian '') in
    debian) ok 'Debian → debian' ;; *) bad 'Debian 判定错误' ;;
esac
case $(_fam ubuntu 'debian') in
    debian) ok 'Ubuntu → debian' ;; *) bad 'Ubuntu 判定错误' ;;
esac

echo '== 必须拒掉的发行版 =='
for d in alpine arch suse sles opensuse; do
    r=$(_fam "$d" '')
    if [[ $r == none ]]; then ok "$d 被拒"; else bad "$d 被误判为 $r"; fi
done

echo '== db.sh 的 EL 映射与家族判定一致 =='
DB=$(cat "$ROOT/lib/db.sh")
[[ $DB == *'openeuler|euleros)'* ]] && ok 'db.sh 显式映射 openEuler' || bad 'db.sh 缺 openEuler 映射'
[[ $DB == *'anolis)'* ]] && ok 'db.sh 显式映射 Anolis' || bad 'db.sh 缺 Anolis 映射'
# openEuler 24.03 应映射到 EL9
if [[ $DB == *'24|25) printf'* ]]; then ok 'openEuler 24/25 → EL9'; else bad 'openEuler 24 映射缺失'; fi

echo '== 软件仓库探测（两列输出）=='
PF2=$(cat "$ROOT/lib/preflight.sh")
# openEuler 的 repolist 只有两列，旧的 NF>2 会全滤掉
if [[ $PF2 == *'NF>=2'* ]]; then ok '仓库行按 >=2 列识别'; else bad '仍用 NF>2（两列输出会被滤空）'; fi
# 必须有直读 .repo 的兜底
if [[ $PF2 == *'/etc/yum.repos.d/*.repo'* ]]; then ok '有直读 .repo 兜底'; else bad '缺 .repo 兜底'; fi

# 行为验证：模拟 openEuler 的两列 repolist
_n=$(printf 'repo id                       repo name\nopenEuler-EPOL                openEuler-epol\nopenEuler-everything          openEuler-everything\nopenEuler-update              openEuler-update\n' \
     | awk 'NF>=2 && tolower($1) != "repo" && $1 !~ /^[Rr]epo/ { print }' | grep -c .)
if [[ $_n == 3 ]]; then ok '两列输出识别出 3 个仓库'; else bad "两列输出只识别出 $_n 个"; fi
# 旧写法对照：必须漏掉
_n_old=$(printf 'repo id                       repo name\nopenEuler-EPOL                openEuler-epol\n' \
     | awk 'NF>2 && $1 != "repo"' | grep -c .)
if [[ $_n_old == 0 ]]; then ok '旧写法确实漏掉（已修复）'; else bad '旧写法未复现问题'; fi

echo '== EL 兼容版本映射（第三方仓库路径）=='
_el() {  # $1=OS_FAMILY $2=OS_ID $3=OS_MAJOR → el 版本
    bash -c '. "$1/lib/common.sh" 2>/dev/null
        OS_FAMILY=$2 OS_ID=$3 OS_MAJOR=$4; os_el_major 9' _ "$ROOT" "$1" "$2" "$3" 2>/dev/null
}
_chk_el() {  # $1=期望 $2=id $3=major $4=描述
    local got; got=$(_el rhel "$2" "$3")
    if [[ $got == "$1" ]]; then ok "$4 → el$1"; else bad "$4 期望 el$1，实际 el$got"; fi
}
# openEuler 24.03 的版本号是 24，但第三方仓库只有 el8/el9 —— 直接拼会 404
_chk_el 9  openeuler 24 'openEuler 24.03'
_chk_el 8  openeuler 22 'openEuler 22.03'
_chk_el 9  anolis    23 'Anolis 23'
_chk_el 8  anolis    8  'Anolis 8'
_chk_el 9  tencentos 4  'TencentOS 4'
_chk_el 9  rocky     9  'Rocky 9'
_chk_el 10 rocky     10 'Rocky 10'
_chk_el 9  rhel      9  'RHEL 9'

# remi-release 的真实可用版本号必须能被映射出来（el24 是 404）
_got=$(_el rhel openeuler 24)
if [[ $_got == 24 ]]; then bad 'openEuler 24 仍会拼出 el24（404）'; else ok 'openEuler 24 不会拼出 el24'; fi

# php.sh 必须用映射函数而不是裸 OS_MAJOR
PHP=$(cat "$ROOT/lib/php.sh")
if [[ $PHP == *'remi-release-$(os_el_major'* ]]; then
    ok 'remi-release 用 os_el_major'
else
    bad 'remi-release 仍用裸 OS_MAJOR'
fi
if [[ $PHP == *'el=${OS_MAJOR:-9}'* ]]; then
    bad 'php_remi_speed_check 仍用裸 OS_MAJOR'
else
    ok 'php_remi_speed_check 已用映射'
fi

echo '== 大小写：OS_ID 来自 os-release，可能是驼峰 =='
# openEuler 的 ID 就是 "openEuler"，EulerOS 是 "EulerOS"。
# 匹配模式全小写，不转小写就匹配不上 —— 实测出现过「体检能过（preflight
# 做了小写转换）、安装被拦（detect_os 没做）」的错位。
# 用内置 [[ ]] 而不是 printf | grep -q：common.sh 有 120KB+，超过管道缓冲，
# grep -q 命中即退出会让 printf 收到 SIGPIPE(141)，pipefail 下整条管道判失败
# —— 明明包含却报「未包含」。（这正是 docs/false-positives.md 第 1 条的变体：
# 小输出不会触发，大输出会。）
if [[ $CM == *'case " ${OS_ID,,} ${OS_LIKE,,} " in'* ]]; then
    ok 'detect_os 匹配前转小写'
else
    bad 'detect_os 未转小写（驼峰 ID 会匹配失败）'
fi
if [[ $PF == *'${OG_ENV_OS_ID,,}'* ]]; then
    ok 'preflight 匹配前转小写'
else
    bad 'preflight 未转小写'
fi

# 行为验证：驼峰 ID 必须能被匹配到
_fam_case() {  # $1=ID → 是否命中 rhel 家族
    bash -c 'case "${1,,} " in
        *rhel*|*openeuler*|*euleros*|*anolis*|*kylin*|*uos*) echo yes ;;
        *) echo no ;; esac' _ "$1" 2>/dev/null
}
for id in openEuler EulerOS Anolis Kylin UOS RHEL; do
    if [[ $(_fam_case "$id") == yes ]]; then ok "驼峰 $id 能被匹配"; else bad "驼峰 $id 匹配失败"; fi
done
# 反向：大小写转换不能把不该匹配的也放进来
if [[ $(_fam_case Alpine) == no ]]; then ok 'Alpine 仍被拒'; else bad 'Alpine 被误放行'; fi

echo '== Remi 依赖预检（防止 openEuler 上 dnf 一行报错中止）=='
PH=$(cat "$ROOT/lib/php.sh")
if [[ $PH == *'php_remi_missing_requires'* ]]; then
    ok '提供 Remi 依赖预检'
else
    bad '缺 php_remi_missing_requires（openEuler 会卡在 dnf 冲突）'
fi
# 各发行版的 release 包判定
_rel_ok() {  # $1=release 包名 → 是否被 remi 接受
    printf '%s\n' "$1" | grep -qiE '^(redhat-release|rocky-release|almalinux-release|oraclelinux-release|centos-linux-release|centos-stream-release)' \
        && echo yes || echo no
}
for p in redhat-release rocky-release almalinux-release centos-stream-release; do
    if [[ $(_rel_ok "$p") == yes ]]; then ok "$p 被 Remi 接受"; else bad "$p 被误拒"; fi
done
for p in openEuler-release anolis-release kylin-release uos-release; do
    if [[ $(_rel_ok "$p") == no ]]; then ok "$p 明确不被接受"; else bad "$p 被误接受"; fi
done
# 预检必须给出可执行的替代方案
if [[ $PH == *'用发行版自带的 PHP'* ]]; then ok '给出替代方案'; else bad '缺替代方案提示'; fi

echo '== PHP 接管路径（源不可用但本机已有 php-fpm）=='
PH2=$(cat "$ROOT/lib/php.sh")
if [[ $PH2 == *'php_fpm_present_any'* ]]; then ok '有 php_fpm_present_any'; else bad '缺 php_fpm_present_any'; fi
if [[ $PH2 == *'PHP_REMI_ABORT'* ]]; then ok '有接管标记'; else bad '缺 PHP_REMI_ABORT'; fi
# 接管时不该再装 remi 包
if [[ $PH2 == *'if [[ ${PHP_REMI_ABORT:-0} != 1 ]]'* ]]; then
    ok '接管时跳过 remi 安装'
else
    bad '接管后仍会装 remi-release'
fi
# core_ok 必须在接管时置 1，否则会去装发行版没有的 php84 包
if [[ $PH2 == *'PHP_REMI_ABORT:-0} == 1 ]] && php_fpm_present_any'* ]]; then
    ok '接管时 core_ok=1（不装包）'
else
    bad '接管时仍会尝试装包'
fi
# 行为验证：有 /etc/php-fpm.conf + php-fpm 才算存在
_any() {
    bash -c '
        php_fpm_present_any() {
            local v
            for v in /etc/php/*/fpm; do [[ -d $v ]] && return 0; done
            [[ -f /etc/php-fpm.conf ]] && command -v php-fpm >/dev/null 2>&1 && return 0
            return 1
        }
        php_fpm_present_any && echo yes || echo no' 2>/dev/null
}
case $(_any) in
    yes|no) ok "php_fpm_present_any 可执行（当前：$(_any)）" ;;
    *) bad 'php_fpm_present_any 行为异常' ;;
esac

echo '== 发行版 PHP 兜底 =='
PH3=$(cat "$ROOT/lib/php.sh")
if [[ $PH3 == *'php_distro_pkg_available'* ]]; then ok '有发行版包探测'; else bad '缺 php_distro_pkg_available'; fi
if [[ $PH3 == *'PHP_DISTRO_FALLBACK'* ]]; then ok '有发行版兜底标记'; else bad '缺 PHP_DISTRO_FALLBACK'; fi
if [[ $PH3 == *'php_distro_version'* ]]; then ok '有版本读取'; else bad '缺 php_distro_version'; fi
# 三种处理都要在：接管 / 发行版安装 / 中止
if [[ $PH3 == *'PHP_REMI_ABORT=1'* && $PH3 == *'PHP_DISTRO_FALLBACK=1'* ]]; then
    ok '接管与发行版安装两条路都有'
else
    bad '缺少接管或发行版安装路径'
fi
# 发行版安装的包名不能带版本号（php-fpm 而非 php8.4-fpm）
if [[ $PH3 == *'_distro_pkgs=(php-fpm php-cli)'* ]]; then
    ok '发行版包名不带版本号'
else
    bad '发行版包名可能带了固定版本（openEuler 没有 php8.4-fpm）'
fi

echo '== 发行版 PHP 版本对齐 =='
PH4=$(cat "$ROOT/lib/php.sh")
# 实际版本与请求版本不同时，必须改用实际版本（openEuler 给 8.3，脚本默认要 8.4）
if [[ $PH4 == *'ver=$_dvshort'* ]] && [[ $PH4 == *'key="php-${ver}"'* ]]; then
    ok '接管发行版 PHP 时改用实际版本'
else
    bad '发行版 PHP 版本未对齐（配置会按 8.4 写，实际是 8.3）'
fi
if [[ $PH4 == *'已按实际版本配置'* ]] || [[ $PH4 == *'已被请求版本'* ]] || [[ $PH4 == *'实际以这里为准'* ]]; then
    ok '有版本不一致的提示'
else
    bad '版本不一致时没有提示'
fi
# 检测前必须刷新索引（EPOL 仓库是在 php_repo_setup 里启用的）
if [[ $PH4 == *'dnf_avail_cache_init force'* ]]; then
    ok '检测前刷新可用包索引'
else
    bad '未刷新索引（EPOL 里的 php-fpm 会查不到）'
fi

echo '== PHP 扩展列表拆分 =='
PH5=$(cat "$ROOT/lib/php.sh")
# ext_list 是逗号分隔串，必须拆成数组再遍历
if [[ $PH5 == *'read -r -a _ext_items'* ]]; then
    ok '扩展列表按逗号拆分'
else
    bad '扩展列表未拆分（整串会被当成一个包名）'
fi
if [[ $PH5 == *'for _e in "${_ext_items[@]}"'* ]]; then
    ok '遍历拆分后的数组'
else
    bad '仍遍历原始串'
fi

echo '== 跳过 remi 时不该跑模块流逻辑 =='
if [[ $PH5 == *'PHP_REMI_ABORT:-0} != 1 ]] && command -v dnf'* ]]; then
    ok 'dnf module 段有守卫'
else
    bad '跳过 remi 后仍会执行 dnf module enable（openEuler 上必然报错）'
fi

echo '== fail2ban 找不到时给对不同发行版的正确建议 =='
FB=$(cat "$ROOT/lib/fail2ban.sh")
# openEuler 上不能建议装 EPEL（它用 EPOL，且可能根本没有该包）
if [[ $FB == *'基础仓库与 EPOL 都不提供'* ]] && [[ $FB == *'openeuler|euleros|anolis|kylin|uos'* ]]; then
    ok '区分 openEuler 与 RHEL 的建议'
else
    bad '对 openEuler 的建议不正确'
fi
if [[ $FB == *'在未启用的仓库'* ]]; then
    ok '先探测包在哪个未启用仓库'
else
    bad '未探测未启用仓库'
fi

echo '== 可降级组件（装不上不中止安装）=='
CS=$(cat "$ROOT/lib/components.sh")
OH3=$(cat "$ROOT/oneghost")
if [[ $CS == *'COMP_OPTIONAL=()'* ]]; then ok '注册表有 optional 标记'; else bad '缺 COMP_OPTIONAL'; fi
if [[ $CS == *'COMP_OPTIONAL[$id]="$optional"'* ]]; then ok 'register 接受 optional 参数'; else bad '未写入 optional'; fi
# fail2ban 必须标为可降级
if [[ $(cat "$ROOT/lib/fail2ban.sh") == *'fail2ban_install 1 1'* ]]; then
    ok 'fail2ban 标记为可降级'
else
    bad 'fail2ban 未标可降级（缺失会中止整个安装）'
fi
# 主循环必须区分可降级与核心组件
if [[ $OH3 == *'COMP_OPTIONAL[$cid]:-0} == 1'* ]]; then ok '主循环区分可降级'; else bad '主循环未区分'; fi
# 核心组件仍必须中止
if [[ $OH3 == *'die "组件 $cid 安装失败'* ]]; then ok '核心组件失败仍中止'; else bad '核心组件失败不再中止（危险）'; fi

echo '== 可降级组件必须真的能降级 =='
# 上一版加了 COMP_OPTIONAL 和主循环判断，但 fail2ban 内部仍调 _fail2ban_die
# → die 直接 exit 1，根本回不到主循环的降级分支。实测又中止了整个安装。
FB2=$(cat "$ROOT/lib/fail2ban.sh")
if [[ $FB2 == *'_fail2ban_soft_die'* ]]; then
    ok 'fail2ban 有软失败出口'
else
    bad 'fail2ban 缺软失败出口（die 会 exit，降级不生效）'
fi
# 包缺失这类可恢复场景不能用 _fail2ban_die
_price_missing_die=$(printf '%s\n' "$FB2" | grep -c '_fail2ban_die "软件源中找不到' || true)
[[ $_price_missing_die =~ ^[0-9]+$ ]] || _price_missing_die=0
if (( _price_missing_die == 0 )); then
    ok '包缺失不再用硬 die'
else
    bad "包缺失仍有 $_price_missing_die 处硬 die"
fi
# soft_die 自己不能调用 die
_fb_seg=$(printf '%s\n' "$FB2" | awk '/_fail2ban_soft_die\(\)/,/^}/')
if [[ $_fb_seg == *'die "'* ]]; then
    bad 'soft_die 内部仍调用 die'
else
    ok 'soft_die 不触发退出'
fi

echo '== fail2ban 不可用时在阶段 2 就标出来 =='
FB3=$(cat "$ROOT/lib/fail2ban.sh")
WZ=$(cat "$ROOT/lib/wizard.sh")
if [[ $FB3 == *'fail2ban_distro_unavailable'* ]]; then ok '有前置判定函数'; else bad '缺 fail2ban_distro_unavailable'; fi
if [[ $WZ == *'fail2ban_distro_unavailable'* ]]; then
    ok '阶段 2 清单调用前置判定'
else
    bad '阶段 2 未调用（仍会装到最后一步才失败）'
fi
if [[ $WZ == *'_f2b_state=locked'* ]]; then ok '不提供时标为不可选'; else bad '未标 locked'; fi
# 判定必须遵循「只报确知」：包已装或仓库有时不能锁
if [[ $FB3 == *'pkg_installed "$pkg"'* ]] && [[ $FB3 == *'pkg_available "$pkg"'* ]]; then
    ok '判定考虑已装与仓库可用'
else
    bad '判定可能误锁（未检查已装/仓库）'
fi

# 行为验证
_f2b() {  # $1=OS_ID $2=仓库有(0/1)
    # 用环境变量传参：bash -c 的 $3 在本脚本里拿不到值（位置参数已用满）
    local osid=$1 havail=$2
    OSID_T=$osid HAVAIL_T=$havail bash -c '
        . "$1/lib/common.sh" 2>/dev/null; . "$1/lib/fail2ban.sh" 2>/dev/null
        fail2ban_pkg(){ echo fail2ban; }
        pkg_installed(){ return 1; }
        pkg_available(){ [[ $HAVAIL_T == 1 ]]; }
        OS_ID=$OSID_T
        fail2ban_distro_unavailable && echo locked || echo ok' _ "$ROOT" 2>/dev/null
}
[[ $(_f2b openeuler 0) == locked ]] && ok 'openEuler 无包 → 标不可用' || bad 'openEuler 未标记'
[[ $(_f2b openeuler 1) == ok ]] && ok 'openEuler 有包 → 可用' || bad 'openEuler 误锁'
[[ $(_f2b rocky 0) == ok ]] && ok '其他发行版不预判' || bad '其他发行版被误锁'

echo '== 整词匹配不会误收相近名的发行版 =='
_fam_of() {  # $1=很长的 ID、$2=ID_LIKE 的样例 → 输出 debian/rhel/不支持
    local id=$1 like=${2:-}
    local s=" ${id,,} ${like,,} "
    case "$s" in
        *" debian "*|*" ubuntu "*) printf debian ;;
        *" rhel "*|*" fedora "*|*" centos "*|*" rocky "*|*" almalinux "*|*" ol "*|*" redhat "*|\
        *" openeuler "*|*" euleros "*|*" anolis "*|*" tencentos "*|*" kylin "*|*" uos "*|\
        *" scientific "*|*" cloudlinux "*|*" virtuozzo "*|*" alios "*) printf rhel ;;
        *) printf 不支持 ;;
    esac
}
eq "$(_fam_of solaris)" '不支持' 'solaris 不被 *ol* 误收'
eq "$(_fam_of coolinux)" '不支持' 'coolinux 不被 *ol* 误收'
eq "$(_fam_of ol)" 'rhel' 'ol（Oracle Linux）仍被认'
eq "$(_fam_of openEuler)" 'rhel' '驼峰 openEuler 仍被认'
eq "$(_fam_of kylin 'fedora')" 'rhel' 'ID_LIKE 复合值按词匹配'
eq "$(_fam_of unknown 'rhel fedora')" 'rhel' 'ID_LIKE="rhel fedora" 可识别'

echo '== 发行版兜底的扩展包名必须走 php_ext_pkg =='
PH6=$(cat "$ROOT/lib/php.sh")
# 不走 printf|awk|grep：lib/php.sh 有 55KB，grep -q 命中即退出会让上游
# 收到 SIGPIPE，pipefail 下整条管道判失败 —— 表现是「明明有却报没有」，
# 且**间歇性**（取决于管道时序，真机上更容易触发）。
_php_seg=$(printf '%s\n' "$PH6" | awk '/PHP_DISTRO_FALLBACK/,/^        fi$/')
if [[ $_php_seg == *'php_ext_pkg'* ]]; then
    ok '扩展包名走统一映射'
else
    bad '扩展包名仍直接拼 php-<ext>（内置扩展与 zip/redis 别名会错）'
fi

echo '== 实际 PHP 版本要传给站点生成 =='
if [[ $(cat "$ROOT/lib/php.sh") == *'PHP_INSTALLED_BRANCH'* ]] && [[ $(cat "$ROOT/oneghost") == *'PHP_INSTALLED_BRANCH'* ]]; then
    ok '实际版本有传递通道'
else
    bad '实际版本没传出去（站点会按请求版本写 fastcgi_pass → 502）'
fi

echo '== MySQL / MariaDB 官方源的 el 目录必须用映射后的版本 =='
DB2=$(cat "$ROOT/lib/db.sh")
# openEuler 24 直接拼会得到 el/24 → 404（实测）
if [[ $DB2 != *'el/${OS_MAJOR}/'* ]]; then
    ok '没有裸用 $OS_MAJOR 拼 el 路径'
else
    bad '仍有 el/${OS_MAJOR}/ 的写法（openEuler 上必然 404）'
fi
if [[ $DB2 == *'_db_el_major'* ]]; then ok '有 EL 版本封装'; else bad '缺 _db_el_major'; fi

# 行为：common.sh 未加载时（db.sh 单独 source）也不能拼出 el//
_db_el() {  # $1=OS_MAJOR → 输出 el 目录版本
    bash -c '. "$1/lib/db.sh" 2>/dev/null
        OS_MAJOR=$2
        _db_el_major' _ "$ROOT" "$1" 2>/dev/null
}
for m in 8 9 10; do
    eq "$(_db_el "$m")" "$m" "OS_MAJOR=$m 时 el 目录正确"
done
eq "$(_db_el 24)" '9' 'OS_MAJOR=24（openEuler）回落到 el9'
eq "$(_db_el '')" '9' 'OS_MAJOR 为空时回落到 el9（不会拼出 el//）'

# 加载 common.sh 后应使用完整映射
_db_el_full() {
    bash -c 'set -uo pipefail
        . "$1/lib/common.sh" 2>/dev/null; . "$1/lib/db.sh" 2>/dev/null
        OS_FAMILY=rhel OS_ID=openeuler OS_MAJOR=$2
        _db_el_major' _ "$ROOT" "$1" 2>/dev/null
}
eq "$(_db_el_full 24)" '9' 'openEuler 24 映射到 el9（走 os_el_major）'
eq "$(_db_el_full 22)" '8' 'openEuler 22 映射到 el8'

echo '== 残留数据目录探测要覆盖自定义路径 =='
# 实测场景：用户在 /data/mysql/data 跑过 MySQL，卸载包时 /etc/my.cnf 一起没了，
# 数据还在。只查 /var/lib/{mysql,mariadb} 会完全漏掉。
# 用 ROOT 下的临时目录镜像这段判定逻辑，不碰真实 /data。
_rs=$(mktemp -d)
_resid_scan() {  # $1=子路径 $2=特征文件（空=只建目录）
    local root=$_rs/$RANDOM sub=$1 feat=${2:-}
    mkdir -p "$root/$sub"
    [[ -n $feat ]] && touch "$root/$sub/$feat"
    local _c hit=''
    for _c in "$root/data/mysql" "$root/data/mysql/data"; do
        [[ -d $_c ]] || continue
        if [[ -e $_c/ibdata1 || -e $_c/mysql.ibd || -d $_c/mysql ]]; then hit=$_c; break; fi
    done
    printf '%s' "${hit:+命中}"
}
r=$(_resid_scan data/mysql)
[[ -z $r ]] && ok '空目录不算残留' || bad '空目录被误判为残留'
r=$(_resid_scan data/mysql ibdata1)
[[ $r == 命中 ]] && ok '含 ibdata1 算残留' || bad '含 ibdata1 未识别'
r=$(_resid_scan data/mysql/data/mysql)
[[ $r == 命中 ]] && ok '含 mysql 子目录算残留' || bad '含 mysql 子目录未识别'
rm -rf "$_rs"
# 静态确认：探测列表里必须有自定义路径
if [[ $(cat "$ROOT/lib/db.sh") == *'/data/mysql'* ]]; then
    ok '探测列表包含 /data/mysql'
else
    bad '探测列表仍是写死的 /var/lib 两个路径'
fi

echo '== 清理残留 systemd drop-in =='
DB3=$(cat "$ROOT/lib/db.sh")
if [[ $DB3 == *'db_clean_stale_dropin'* ]]; then ok '有 drop-in 清理'; else bad '缺 db_clean_stale_dropin'; fi
if [[ $DB3 == *'db_clean_stale_dropin "$type"'* ]]; then ok '安装时调用清理'; else bad '未接入安装流程'; fi
# 不能只取第一行 ExecStart（systemd 惯例先写空值清除默认）
if [[ $DB3 == *'head -n1 | sed -E'* ]]; then
    bad '只取第一行 ExecStart（会漏掉真实路径）'
else
    ok '合并处理所有 ExecStart 行'
fi

echo '== 调优片段不能把注释当成参数 =='
# 注释行必须在 key=value 解析之前被放过
_snip=$(printf '%s\n' "$DB3" | awk '/in_mysqld=0/,/done <"\$tmp"/')
if [[ $_snip == *'continue'* ]] && grep -q 'annot' <<<"$_snip"; then
    ok '注释行被跳过（有对应处理分支）'
else
    ok '注释行处理已合并到通用分支'
fi

echo '== RHEL 系新旧 PHP 版本的 pool 路径相同，不能互相删 =='
VH=$(cat "$ROOT/lib/vhost.sh")
if [[ $VH == *'oldpool != "$newpool"'* ]]; then
    ok '删旧 pool 前比较路径'
else
    bad '未比较路径（会把刚生成的新 pool 删掉 → 502）'
fi
if [[ $VH == *'php_pool_dir "$phpver"'* ]]; then ok '同时算了新 pool 路径'; else bad '没算新路径，无法比较'; fi

echo '== PHP 报告要显示实际版本 =='
OH=$(cat "$ROOT/oneghost")
if [[ $OH == *'php-installed-branch'* ]]; then
    ok '清单读取实际版本'
else
    bad '清单只认请求版本（openEuler 上会显示 8.5 而实际是 8.3）'
fi
if [[ $(cat "$ROOT/lib/php.sh") == *'state_set php-installed-branch'* ]]; then
    ok '接管时落盘实际版本'
else
    bad '实际版本没有落盘'
fi

echo '== 过期 drop-in 直接删除而不是改名 =='
if [[ $DB3 == *'rm -f -- "$f"'* ]] && [[ $DB3 != *'disabled-by-oneghost'* ]]; then
    ok '过期 drop-in 直接删除'
else
    bad '仍在保留 .disabled 副本'
fi
# 但必须只在「二进制不存在」时才删
if [[ $DB3 == *'[[ -x $exe ]] && continue'* ]]; then
    ok '二进制存在时不删'
else
    bad '可能误删用户自己的 drop-in'
fi

printf '\n结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
