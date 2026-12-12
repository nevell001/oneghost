#!/usr/bin/env bash
# ===========================================================================
# jdk_security.sh —— 托管 JDK 的安全基线检查（health 只读使用）
# ---------------------------------------------------------------------------
# 基线数据在 config/security.conf；本模块只读取版本、比较基线，不升级、不改 JVM。
# ===========================================================================

if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] jdk_security.sh 只能在 bash 下加载，请改用 bash 执行主入口。' >&2
    exit 1
fi

jdk_security_arch() {
    printf '%s' "${JDK_SECURITY_ARCH_OVERRIDE:-$(uname -m 2>/dev/null || printf unknown)}"
}

# 0 = 当前硬件可能受影响；1 = 架构/CPU 不受影响；2 = 无法判断。
jdk_security_hardware_state() {
    local arch flags_file flags='' token affected
    arch=$(jdk_security_arch)
    affected=${JDK_SECURITY_AFFECTED_ARCH:-x86_64}
    case "$affected:$arch" in
        x86_64:x86_64|x86_64:amd64) ;;
        *:aarch64|*:arm64) return 1 ;;
        *) return 2 ;;
    esac
    flags_file=${JDK_SECURITY_CPUINFO:-/proc/cpuinfo}
    [[ -r $flags_file ]] || return 2
    while IFS= read -r token; do
        case $token in
            flags*:*)
                flags=${token#*:}
                flags=${flags//$'\t'/ }
                break
                ;;
        esac
    done <"$flags_file"
    [[ -n $flags ]] || return 2
    token=${JDK_SECURITY_CPU_FLAGS:-}
    [[ -n $token ]] || return 0
    for token in ${JDK_SECURITY_CPU_FLAGS}; do
        case " $flags " in
            *" $token "*) ;;
            *) return 1 ;;
        esac
    done
    return 0
}

# 从 <home>/.oneghost-version 或 <home>/bin/java 读取完整版本号。
jdk_security_version_from_home() {
    local home=${1:-} v=''
    [[ -n $home && -d $home ]] || return 1
    if [[ -f $home/.oneghost-version ]]; then
        v=$(head -n 1 "$home/.oneghost-version" 2>/dev/null | tr -d '[:space:]')
    fi
    if [[ ! $v =~ ^[0-9]+(\.[0-9]+)+$ && -x $home/bin/java ]]; then
        v=$("$home/bin/java" -version 2>&1 \
            | awk -F'"' '/version/ {print $2; exit}')
    fi
    v=${v%%+*}
    [[ $v =~ ^[0-9]+(\.[0-9]+)+$ ]] || return 1
    printf '%s' "$v"
}

# 功能分支（= 基线键里的 17 / 21 / 25 / 27）。OpenJDK 9 之后只有第一个数字段
# 有意义，后面全是更新号：21.0.13.1、21.0.13+9、21.0.13 都属于分支 21。
# 不能用 ${v%%.*} 取「第一段」——Adoptium 的构建号是 21.0.13+9，取出来会变成
# "21.0.13+9"，JDK_SECURITY_MIN_21.0.13+9 不存在，最新版 JDK 反而会被整段跳过。
jdk_security_branch() {
    local v=${1:-}
    if [[ $v =~ ^([0-9]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

# 去掉构建号（+9 / +LTS+9）：21.0.13+9 → 21.0.13；17.0.21.1 → 17.0.21.1。
jdk_security_norm_version() {
    local v=${1:-}
    v=${v%%+*}
    [[ $v =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
    printf '%s' "$v"
}

# 补到四段用于 sort -V 比较：21.0.13 → 21.0.13.0.0。
# sort -V 按「点分段逐个比」：21.0.13 在 21.0.13.1 之前，直接比会把
# Adoptium 的 21.0.13+9 判成低于公告里的 21.0.13.1，装了安全版的机器被永久告警。
_jdk_pad4() {
    local v=${1:-} dots
    dots=${v//[^.]/}
    # 注意：比较的是「点数」（0~3）。只补三个点不够：sort -V 里 21.0.13.0 仍排在
    # 公告的 21.0.13.1 之前，得补到第四段才能让「更新号 .1」与「构建号 +9」等价。
    while (( ${#dots} < 3 )); do v+=".0"; dots=${v//[^.]/}; done
    printf '%s' "$v"
}

# 输出 branch<TAB>version<TAB>path；包含历史残留目录和 current。
jdk_security_managed_versions() {
    local base=${RUNTIME_PREFIX:-/usr/local}/jdk d name v real
    local seen=' ' found=0
    [[ -d $base ]] || return 1
    for d in "$base"/*; do
        [[ -d $d ]] || continue
        name=${d##*/}
        [[ $name == current ]] && continue
        if v=$(jdk_security_version_from_home "$d"); then
            printf '%s\t%s\t%s\n' "$(jdk_security_branch "$v")" "$v" "$d"
            seen+="$d "
            found=1
        fi
    done
    if [[ -d $base/current ]]; then
        real=$(readlink -f "$base/current" 2>/dev/null || printf '%s' "$base/current")
        case $seen in
            *" $real "*) ;;
            *)
                if v=$(jdk_security_version_from_home "$base/current"); then
                    printf '%s\t%s\t%s\n' "$(jdk_security_branch "$v")" "$v" "$base/current"
                    found=1
                fi
                ;;
        esac
    fi
    (( found ))
}

jdk_security_min() {
    local key="JDK_SECURITY_MIN_${1//[^0-9A-Za-z_]/_}"
    printf '%s' "${!key-}"
}

jdk_security_advisory() {
    local key="JDK_SECURITY_ADVISORY_${1//[^0-9A-Za-z_]/_}"
    printf '%s' "${!key-}"
}

# 0 = a >= b。
# 两侧先去构建号（+9 / +LTS）再补到四段，然后 sort -V 比较：
#   sort -V 不理解 + 号（21.0.13+9 会排到 21.0.13.1 后面），且段数不同时
#   21.0.13 会排到 21.0.13.1 前面；规整后 21.0.13+9 → 21.0.13.0.0。
# 语义保持严格：公告写 21.0.13.1，就要求真的到 .1（21.0.13+9 是另一个构建，
# 不视为等效）。基线只给主版本（如 "21"）时，该分支任何版本都满足。
jdk_security_version_ge() {
    local a=${1:-} b=${2:-} na nb
    [[ -n $a && -n $b ]] || return 1
    na=$(_jdk_pad4 "$(jdk_security_norm_version "$a" 2>/dev/null)") || return 1
    nb=$(_jdk_pad4 "$(jdk_security_norm_version "$b" 2>/dev/null)") || return 1
    [[ -n $na && -n $nb ]] || return 1
    [[ $(printf '%s\n%s\n' "$na" "$nb" | sort -V | tail -n 1) == "$na" ]]
}

health_check_jdk_security() {
    declare -F health_add >/dev/null 2>&1 || return 0
    local check=${JDK_SECURITY_CHECK:-yes}
    case $check in
        no|NO|false|0)
            if declare -F health_add >/dev/null 2>&1; then
                health_add security-jdk skip 'JDK 安全基线' '已关闭（JDK_SECURITY_CHECK=no）'
            fi
            return 0
            ;;
    esac

    local branch ver dir min adv hw strict=0 status detail prefix
    local -a br=() low=() all_versions=() mins=() advs=()
    local i idx found=0 emitted=0
    [[ ${JDK_SECURITY_ALERT_LEVEL:-warn} == crit ]] && strict=1
    jdk_security_hardware_state
    hw=$?

    while IFS=$'\t' read -r branch ver dir; do
        [[ -n $branch ]] || continue
        found=1
        min=$(jdk_security_min "$branch")
        [[ -n $min ]] || continue
        adv=$(jdk_security_advisory "$branch")
        idx=-1
        for i in ${!br[@]+"${!br[@]}"}; do
            if [[ ${br[$i]} == "$branch" ]]; then
                idx=$i
                break
            fi
        done
        if (( idx < 0 )); then
            idx=${#br[@]}
            br[$idx]=$branch
            low[$idx]=$ver
            mins[$idx]=$min
            advs[$idx]=$adv
            all_versions[$idx]="$ver（$dir）"
        else
            if ! jdk_security_version_ge "$ver" "${low[$idx]}"; then
                low[$idx]=$ver
            fi
            all_versions[$idx]+=", $ver（$dir）"
        fi
    done < <(jdk_security_managed_versions 2>/dev/null || true)

    if (( found == 0 )); then
        if declare -F health_add >/dev/null 2>&1; then
            health_add security-jdk skip 'JDK 安全基线' '未安装脚本托管的 JDK'
        fi
        return 0
    fi

    for i in "${!br[@]}"; do
        branch=${br[$i]}
        min=${mins[$i]}
        adv=${advs[$i]:-安全基线}
        prefix="最低 ${low[$i]}，基线 ${min}（${adv}）；托管版本：${all_versions[$i]}"
        if jdk_security_version_ge "${low[$i]}" "$min"; then
            status=ok
            detail=$prefix
            emitted=1
        else
            case $hw in
                0)
                    if (( strict )); then status=crit; else status=warn; fi
                    detail="$prefix"
                    ;;
                1)
                    status=ok
                    detail="$prefix；当前架构 / CPU 不受该 CVE 影响，仍建议升级"
                    ;;
                *)
                    if (( strict )); then status=crit; else status=warn; fi
                    detail="$prefix；无法确认 AVX-512 指令集，按受影响处理"
                    ;;
            esac
            emitted=1
        fi
        health_add "security-jdk-$branch" "$status" "JDK $branch 安全基线" "$detail"
    done

    if (( emitted == 0 )); then
        health_add security-jdk skip 'JDK 安全基线' '已安装 JDK，但没有对应分支的基线数据（检查 config/security.conf）'
    fi
    return 0
}