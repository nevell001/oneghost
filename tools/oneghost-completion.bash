#!/usr/bin/env bash
# bash completion for oneghost（OneGhost 一键 Linux Web 栈部署脚本）
# ---------------------------------------------------------------------------
# 用法（二选一）：
#   1) 临时启用：
#        source tools/oneghost-completion.bash
#   2) 系统级启用（下次登录自动生效）：
#        sudo cp tools/oneghost-completion.bash /etc/bash_completion.d/oneghost
#        # 仅 bash：一般需要 /etc/bash_completion 或 bash-completion 包已启用
#
# 支持的补全：
#   oneghost <TAB>                     一级动作
#   oneghost install --with <TAB>     组件（ONEGHOST_COMPONENTS 或默认清单）
#   oneghost --mirror <TAB>           镜像档位 off/cn/auto
#   oneghost config <TAB>             config 子命令
#   oneghost config show <TAB>        config 选项
#   oneghost app <TAB>                app 子命令（add / list / remove）
#   oneghost app add --type <TAB>     jar / node
#   oneghost --config <TAB>           文件路径
#
# 本文件只定义函数并注册 complete，source 时不产生任何其它副作用。
# ---------------------------------------------------------------------------

# 解释器守卫（POSIX 语法，位于所有 bash 特性之前）：被 sh 误加载时明确报错。
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '[FAIL] OneGhost 补全脚本只能在 bash 下 source。' >&2
    return 1 2>/dev/null || exit 1
fi

# 一级动作与常用选项（与 oneghost 的参数解析保持一致）
_ONEGHOST_ACTIONS="install vhost site app https renew uninstall db-passwd db-upgrade db-downgrade status health doctor slow logs top-sites backup restore check mirror preflight config tasks version-check upgrade self-update refresh menu --help --list-versions"
_ONEGHOST_GLOBAL_OPTS="--config --force --dry-run -y --no-progress --debug --trace --set --mirror --no-mirror --mirror-provider --mirror-os-repos --mirror-check --mirror-restore --allow-outside-webroot --by-site --fpm --follow -V --version --list-versions --latest"
_ONEGHOST_INSTALL_OPTS="--with --nginx-version --nginx-method --php-version --db --db-version --php-cache --php-ext --domain --root --allow-outside-webroot --rewrite --no-php --php-pool --email --issue-mode --dns-plugin --wildcard --no-www --hsts --https --all --node-version --jdk-version --maven-version --composer-version --postgresql-version --redis-version --preset --set"
_ONEGHOST_UNINSTALL_OPTS="--with --domain --purge-sites --purge-data --keep-packages --purge-acme --purge-backup --purge-all"
_ONEGHOST_DBPASSWD_OPTS="--force-reset --allow-weak-db-password"
_ONEGHOST_DBUPGRADE_OPTS="--db --db-version"
_ONEGHOST_DBDOWNGRADE_OPTS="--db --db-version"
_ONEGHOST_SELFUPDATE_OPTS="--to --apply --rollback --backup-db"
_ONEGHOST_HEALTH_OPTS="--json"
_ONEGHOST_SLOW_OPTS="--by-site --fpm --site --limit --json"
_ONEGHOST_LOGS_OPTS="--site --type --follow --lines"
_ONEGHOST_TOPSITES_OPTS="--limit --sort --json"
_ONEGHOST_TASKS_SUBS="list add remove run"
_ONEGHOST_TASKS_OPTS="--name --schedule --command"
_ONEGHOST_RESTORE_OPTS="--from --only --latest-backup --list --backup-db --verify --dry-run"
_ONEGHOST_MIRROR_PROFILES="off cn auto"
_ONEGHOST_MIRROR_PROVIDERS="auto aliyun tuna ustc huawei tencent custom"
_ONEGHOST_PRESETS="web node java full"
_ONEGHOST_COMPONENTS_DEFAULT="nginx php mariadb mysql node jdk maven composer redis memcached postgresql fail2ban"
_ONEGHOST_CONFIG_SUBS="show check init get path"
_ONEGHOST_APP_SUBS="add list remove"
_ONEGHOST_APP_ADD_OPTS="--type --name --port --jar --node --dir --java --node-bin --dry-run --force"
_ONEGHOST_APP_REMOVE_OPTS="--name --dry-run"
_ONEGHOST_SITE_SUBS="list show set remove export import"
_ONEGHOST_SITE_SET_OPTS="--domain --php-version --static --rewrite --root --allow-outside-webroot --php-pool --db --dry-run"
_ONEGHOST_SITE_REMOVE_OPTS="--domain --purge-dir --dry-run -y"
_ONEGHOST_SITE_EXPORT_OPTS="--domain --out --with-db --dry-run"
_ONEGHOST_SITE_IMPORT_OPTS="--from --domain --root --with-cert --force --dry-run"
_ONEGHOST_LOG_TYPES="nginx php slow app access"

# 该选项后面是否跟一个参数（用于扫描命令行时跳过选项值）。
_oneghost_takes_arg() {
    case $1 in
        --config | --mirror | --mirror-provider | --mirror-os-repos | \
            --with | --components | --nginx-version | --nginx-method | --php-version | \
            --db | --db-version | --db-root-password | --php-cache | --php-ext | \
            --domain | --root | --rewrite | --php-pool | --email | --issue-mode | --dns-plugin | \
            --preset | --set | --node-version | --jdk-version | --maven-version | \
            --composer-version | --redis-version | --postgresql-version | --to | --type | --name | --port | --jar | --node | \
            --dir | --java | --node-bin | --from | --only | --out | --schedule | --command | --lines | --limit | --backup-dir)
            return 0
            ;;
    esac
    return 1
}

# 补全 --with 的组件清单；支持 `nginx,<TAB>` 这种逗号列表。
_oneghost_complete_with() {
    local list prefix='' c chosen=' '
    list=${ONEGHOST_COMPONENTS:-$_ONEGHOST_COMPONENTS_DEFAULT}
    list=${list//,/ }
    if [[ $cur == *,* ]]; then
        prefix=${cur%,*},
        cur=${cur##*,}
    fi
    COMPREPLY=()
    for c in $list all; do
        [[ -n $c ]] || continue
        case $chosen in
            *" $c "*) continue ;;
        esac
        chosen+="$c "
        case $prefix$c in
            "$prefix$cur"*) COMPREPLY+=("$prefix$c") ;;
        esac
    done
}

# 从仓库 config/*.conf 里提取键名，供 `config get <TAB>` 使用。
_oneghost_config_keys() {
    local root dir f line node chosen=' '
    root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd) || root=''
    dir=''
    if [[ -n ${ONEGHOST_CONFIG_DIR:-} && -d ${ONEGHOST_CONFIG_DIR:-} ]]; then
        dir=$ONEGHOST_CONFIG_DIR
    elif [[ -n $root && -d $root/config ]]; then
        dir=$root/config
    elif [[ -d config ]]; then
        dir=config
    fi
    [[ -n $dir ]] || return 0
    for f in "$dir"/*.conf; do
        [[ -f $f ]] || continue
        while IFS= read -r line; do
            case $line in
                '#'* | '') continue ;;
            esac
            case $line in
                export[[:space:]]*) line=${line#export} ;;
            esac
            line=${line#"${line%%[![:space:]]*}"}
            case $line in
                [A-Za-z_]*=*)
                    local node=${line%%=*}
                    case $chosen in
                        *" $node "*) ;;
                        *)
                            chosen+="$node "
                            COMPREPLY+=("$node")
                            ;;
                    esac
                    ;;
            esac
        done < "$f"
    done
}

# 主补全函数。
_oneghost_complete() {
    local cur prev action='' config_sub='' app_sub='' site_sub='' tasks_sub='' seen_action=0 i w
    COMPREPLY=()
    cur=${COMP_WORDS[COMP_CWORD]-}
    prev=''
    if ((COMP_CWORD > 0)); then
        prev=${COMP_WORDS[COMP_CWORD - 1]-}
    fi

    # 向前扫描：跳过选项及其参数，第一个普通词是动作，config 之后第一个普通词是子命令。
    for ((i = 1; i < COMP_CWORD; i++)); do
        w=${COMP_WORDS[i]-}
        case $w in
            '') continue ;;
            -*)
                if _oneghost_takes_arg "$w"; then
                    i=$((i + 1))
                fi
                ;;
            *)
                if ((seen_action == 0)); then
                    action=$w
                    seen_action=1
                elif [[ $action == config && -z $config_sub ]]; then
                    config_sub=$w
                elif [[ $action == app && -z $app_sub ]]; then
                    app_sub=$w
                elif [[ $action == site && -z $site_sub ]]; then
                    site_sub=$w
                elif [[ $action == tasks && -z $tasks_sub ]]; then
                    tasks_sub=$w
                fi
                ;;
        esac
    done

    # 1) 选项值补全：先看上一个词是不是带参数的选项。
    if [[ $action == app ]]; then
        case $prev in
            --type)
                COMPREPLY=($(compgen -W 'jar node' -- "$cur"))
                return 0 ;;
            --jar | --node | --java | --node-bin)
                COMPREPLY=($(compgen -f -- "$cur"))
                return 0 ;;
            --dir)
                COMPREPLY=($(compgen -d -- "$cur"))
                return 0 ;;
            --name | --port)
                COMPREPLY=()
                return 0 ;;
        esac
    fi
    case $prev in
        --config)
            COMPREPLY=($(compgen -f -- "$cur"))
            return 0
            ;;
        --mirror)
            COMPREPLY=($(compgen -W "$_ONEGHOST_MIRROR_PROFILES" -- "$cur"))
            return 0
            ;;
        --mirror-provider)
            COMPREPLY=($(compgen -W "$_ONEGHOST_MIRROR_PROVIDERS" -- "$cur"))
            return 0
            ;;
        --mirror-os-repos)
            COMPREPLY=($(compgen -W 'yes no' -- "$cur"))
            return 0
            ;;
        --with | --components)
            _oneghost_complete_with
            return 0
            ;;
        --preset)
            COMPREPLY=($(compgen -W "$_ONEGHOST_PRESETS" -- "$cur"))
            return 0
            ;;
        --set)
            # KEY=VALUE：先按配置键补全 KEY，再自动补等号
            if [[ $cur != *=* ]]; then
                COMPREPLY=()
                _oneghost_config_keys
                local set_out=() set_item
                if ((${#COMPREPLY[@]})); then
                    for set_item in "${COMPREPLY[@]}"; do
                        case $set_item in
                            "$cur"*) set_out+=("$set_item=") ;;
                        esac
                    done
                fi
                COMPREPLY=()
                if ((${#set_out[@]})); then
                    COMPREPLY=("${set_out[@]}")
                fi
            fi
            return 0
            ;;
        --postgresql-version)
            COMPREPLY=($(compgen -W "${POSTGRESQL_VERSION_CHOICES:-auto 18 17 16}" -- "$cur"))
            return 0
            ;;
        --db)
            COMPREPLY=($(compgen -W 'mariadb mysql none' -- "$cur"))
            return 0
            ;;
        --issue-mode)
            COMPREPLY=($(compgen -W 'webroot standalone dns' -- "$cur"))
            return 0
            ;;
        --nginx-version)
            COMPREPLY=($(compgen -W "${NGINX_VERSION_CHOICES:-}" -- "$cur"))
            return 0
            ;;
        --nginx-method)
            COMPREPLY=($(compgen -W 'source repo' -- "$cur"))
            return 0
            ;;
        --php-version)
            COMPREPLY=($(compgen -W "${PHP_VERSION_CHOICES:-}" -- "$cur"))
            return 0
            ;;
        --db-version)
            COMPREPLY=($(compgen -W "${MARIADB_VERSION_CHOICES:-} ${MYSQL_VERSION_CHOICES:-}" -- "$cur"))
            return 0
            ;;
        --rewrite)
            COMPREPLY=($(compgen -W 'wordpress thinkphp laravel none' -- "$cur"))
            return 0
            ;;
        --php-pool)
            COMPREPLY=($(compgen -W 'yes no' -- "$cur"))
            return 0
            ;;
        --root)
            COMPREPLY=($(compgen -d -- "$cur"))
            return 0
            ;;
        --domain)
            COMPREPLY=()
            return 0
            ;;
        --type)
            COMPREPLY=($(compgen -W "$_ONEGHOST_LOG_TYPES" -- "$cur"))
            return 0
            ;;
        --sort)
            COMPREPLY=($(compgen -W 'cpu mem workers' -- "$cur"))
            return 0
            ;;
        --limit | --lines)
            COMPREPLY=()
            return 0
            ;;
        --only)
            COMPREPLY=($(compgen -W 'all db config sites' -- "$cur"))
            return 0
            ;;
    esac

    # 2) 当前词以 - 开头：补全选项。
    if [[ $cur == -* ]]; then
        local opts="$_ONEGHOST_GLOBAL_OPTS"
        case $action in
            install | vhost | https) opts="$_ONEGHOST_INSTALL_OPTS $opts" ;;
            uninstall) opts="$_ONEGHOST_UNINSTALL_OPTS $opts" ;;
            db-passwd) opts="$_ONEGHOST_DBPASSWD_OPTS $opts" ;;
            db-upgrade | db-downgrade) opts="$_ONEGHOST_DBUPGRADE_OPTS $opts" ;;
            self-update) opts="$_ONEGHOST_SELFUPDATE_OPTS $opts" ;;
            health) opts="$_ONEGHOST_HEALTH_OPTS $opts" ;;
            slow) opts="$_ONEGHOST_SLOW_OPTS $opts" ;;
            logs) opts="$_ONEGHOST_LOGS_OPTS $opts" ;;
            top-sites) opts="$_ONEGHOST_TOPSITES_OPTS $opts" ;;
            restore) opts="$_ONEGHOST_RESTORE_OPTS $opts" ;;
            tasks)
                if [[ -z $tasks_sub ]]; then
                    COMPREPLY=($(compgen -W "$_ONEGHOST_TASKS_SUBS" -- "$cur"))
                    return 0
                fi
                case $tasks_sub in
                    add) opts="$_ONEGHOST_TASKS_OPTS $opts" ;;
                    remove | run) opts="--name $opts" ;;
                    *) opts="" ;;
                esac ;;
            app)
                case $app_sub in
                    add) opts="$_ONEGHOST_APP_ADD_OPTS $opts" ;;
                    remove) opts="$_ONEGHOST_APP_REMOVE_OPTS $opts" ;;
                    *) opts="--dry-run --force $opts" ;;
                esac ;;
            site)
                case $site_sub in
                    set) opts="$_ONEGHOST_SITE_SET_OPTS $opts" ;;
                    remove) opts="$_ONEGHOST_SITE_REMOVE_OPTS $opts" ;;
                    export) opts="$_ONEGHOST_SITE_EXPORT_OPTS $opts" ;;
                    import) opts="$_ONEGHOST_SITE_IMPORT_OPTS $opts" ;;
                    *) opts="--domain $opts" ;;
                esac ;;
            config) opts="--json --shell --sources --config --force $opts" ;;
        esac
        COMPREPLY=($(compgen -W "$opts" -- "$cur"))
        return 0
    fi

    # 3) 还没有动作：补全一级动作。
    if ((seen_action == 0)); then
        COMPREPLY=($(compgen -W "$_ONEGHOST_ACTIONS" -- "$cur"))
        return 0
    fi

    # 4a) config 子命令与参数。
    if [[ $action == config ]]; then
        if [[ -z $config_sub ]]; then
            COMPREPLY=($(compgen -W "$_ONEGHOST_CONFIG_SUBS" -- "$cur"))
            return 0
        fi
        case $config_sub in
            check)
                COMPREPLY=($(compgen -f -- "$cur"))
                ;;
            init)
                COMPREPLY=($(compgen -d -- "$cur"))
                ;;
            get)
                _oneghost_config_keys
                local out=() item
                if ((${#COMPREPLY[@]})); then
                    for item in "${COMPREPLY[@]}"; do
                        case $item in
                            "$cur"*) out+=("$item") ;;
                        esac
                    done
                fi
                COMPREPLY=()
                if ((${#out[@]})); then
                    COMPREPLY=("${out[@]}")
                fi
                ;;
        esac
        return 0
    fi

    # 4b) app 子命令与参数。
    if [[ $action == app ]]; then
        if [[ -z $app_sub ]]; then
            COMPREPLY=($(compgen -W "$_ONEGHOST_APP_SUBS" -- "$cur"))
            return 0
        fi
        case $app_sub in
            add) COMPREPLY=($(compgen -f -- "$cur")) ;;
            *) COMPREPLY=() ;;
        esac
        return 0
    fi

    # 4c) site 子命令：list / show / set / remove / export / import。
    if [[ $action == site ]]; then
        if [[ -z $site_sub ]]; then
            COMPREPLY=($(compgen -W "$_ONEGHOST_SITE_SUBS" -- "$cur"))
        else
            COMPREPLY=()
        fi
        return 0
    fi

    # 4d) tasks 子命令：list / add / remove / run。
    if [[ $action == tasks ]]; then
        if [[ -z $tasks_sub ]]; then
            COMPREPLY=($(compgen -W "$_ONEGHOST_TASKS_SUBS" -- "$cur"))
        else
            COMPREPLY=()
        fi
        return 0
    fi

    # 5) 其它动作的普通参数：交给默认的文件补全（-o default）。
    return 0
}

# 注册常见触发方式。`bash oneghost` 这个“命令名”在部分环境不会触发，
# 但注册本身无副作用；直接执行 ./oneghost 与 oneghost 均可用。
complete -F _oneghost_complete -o bashdefault -o default oneghost 2>/dev/null
complete -F _oneghost_complete -o bashdefault -o default ./oneghost 2>/dev/null
complete -F _oneghost_complete -o bashdefault -o default 'bash oneghost' 2>/dev/null
# 兼容入口：旧命令 webstack.sh 仍可补全，方便尚未改脚本的用户
complete -F _oneghost_complete -o bashdefault -o default webstack.sh 2>/dev/null
complete -F _oneghost_complete -o bashdefault -o default ./webstack.sh 2>/dev/null
complete -F _oneghost_complete -o bashdefault -o default 'bash webstack.sh' 2>/dev/null

# 本文件被 source 时只定义函数 / 变量并注册补全，不输出任何内容（避免污染终端）。
