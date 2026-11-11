# {{MANAGED_MARKER}} — DO NOT EDIT
# {{LABEL}} 登录环境变量（由 webstack.sh 生成，重新安装/升级时会整文件覆盖）。
# 卸载会删除本文件；需要自定义请另建 /etc/profile.d/*.local.sh，不要改这里。
if [ -d "{{HOME}}" ]; then
    export {{ENV_VAR}}="{{HOME}}"
    # PATH 去重前置：重复登录 / 重复 source 不会让 PATH 越拼越长
    case ":${PATH}:" in
        *":{{BIN_DIR}}:"*) ;;
        *) PATH="{{BIN_DIR}}:${PATH}"; export PATH ;;
    esac
fi
