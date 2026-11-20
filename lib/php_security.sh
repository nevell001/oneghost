#!/usr/bin/env bash
# ===========================================================================
# php_security.sh —— 已安装 PHP 分支的安全基线检查（health 只读使用）
# ---------------------------------------------------------------------------
# 基线数据在 config/security.conf；只比较版本，不升级、不改 php.ini。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] php_security.sh 只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

_php_sec_parse() {
    sed -nE 's/^PHP ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1
}

_php_sec_version_for_branch() {
    local branch=${1:-} bin out
    [[ -n $branch ]] || return 1
    for bin in "php${branch}" "php-fpm${branch}" php; do
        command -v "$bin" >/dev/null 2>&1 || continue
        out=$("$bin" -v 2>&1 || true)
        out=$(printf '%s\n' "$out" | _php_sec_parse)
        [[ -n $out ]] || continue
        if [[ $bin != php || ${out%.*} == "$branch" ]]; then
            printf '%s' "$out"
            return 0
        fi
    done
    return 1
}

# 输出 branch<TAB>version<TAB>来源；Debian 优先 /etc/php/<ver>/fpm，RHEL 用 php 命令。
php_security_installed_versions() {
    local d b v seen=' ' found=0
    for d in /etc/php/*/fpm; do
        [[ -d $d ]] || continue
        b=$(basename "$(dirname "$d")")
        [[ $b =~ ^[0-9]+\.[0-9]+$ ]] || continue
        v=$(_php_sec_version_for_branch "$b" 2>/dev/null || printf '')
        printf '%s\t%s\t%s\n' "$b" "${v:-?}" "$d"
        seen+="$b "
        found=1
    done
    if command -v php >/dev/null 2>&1; then
        v=$(php -v 2>&1 | _php_sec_parse)
        if [[ -n $v ]]; then
            b=${v%.*}
            case $seen in
                *" $b "*) ;;
                *)
                    printf '%s\t%s\tphp\n' "$b" "$v"
                    found=1
                    ;;
            esac
        fi
    fi
    (( found ))
}

php_security_min() {
    local key="PHP_SECURITY_MIN_${1//[^0-9]/}"
    printf '%s' "${!key-}"
}

php_security_version_ge() {
    local a=${1:-} b=${2:-}
    [[ -n $a && -n $b ]] || return 1
    [[ $(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n 1) == "$a" ]]
}

health_check_php_security() {
    declare -F health_add >/dev/null 2>&1 || return 0
    case ${PHP_SECURITY_CHECK:-yes} in
        no|NO|false|0)
            health_add security-php skip 'PHP 安全基线' '已关闭（PHP_SECURITY_CHECK=no）'
            return 0
            ;;
    esac

    local branch ver src min advisory status detail found=0 emitted=0
    local strict=0
    [[ ${PHP_SECURITY_ALERT_LEVEL:-warn} == crit ]] && strict=1
    advisory=${PHP_SECURITY_ADVISORY:-安全基线}

    while IFS=$'\t' read -r branch ver src; do
        [[ -n $branch ]] || continue
        found=1
        min=$(php_security_min "$branch")
        [[ -n $min ]] || continue
        emitted=1
        if [[ -z $ver || $ver == '?' ]]; then
            status=warn
            detail="无法识别 PHP ${branch} 的已安装补丁版本（来源：${src}）；基线 ${min}（${advisory}）"
        elif php_security_version_ge "$ver" "$min"; then
            status=ok
            detail="当前 ${ver}，基线 ${min}（${advisory}）"
        else
            if (( strict )); then status=crit; else status=warn; fi
            detail="当前 ${ver:-未知}，基线 ${min}（${advisory}）；升级：webstack.sh upgrade --with php，并重启 PHP-FPM"
        fi
        health_add "security-php-$branch" "$status" "PHP $branch 安全基线" "$detail"
    done < <(php_security_installed_versions 2>/dev/null || true)

    if (( found == 0 )); then
        health_add security-php skip 'PHP 安全基线' '未检测到 PHP-FPM / PHP CLI'
    elif (( emitted == 0 )); then
        health_add security-php skip 'PHP 安全基线' '已安装 PHP，但没有对应分支的基线数据（检查 config/security.conf）'
    fi
    return 0
}