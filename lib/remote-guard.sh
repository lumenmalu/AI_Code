#!/usr/bin/env bash
#
# remote-guard.sh - 不依赖 AI 工具的命令门禁: open 把会话的 bin/ 放到 PATH 最前,
# 其中的 ssh / git 包装脚本调用本脚本。Claude、Codex、agy 行为一致。
#
# 用法(由包装脚本调用): RC_GUARD_ENV=<会话 env 文件> remote-guard.sh ssh|git <原参数...>
#
# ssh:
#   1. 解析 ssh 选项,得到目标主机与远程命令(含 -o RemoteCommand)。-s(subsystem,sftp/sshfs)、
#      -N、-W、-O、-G、-V 不执行远程命令,原样放行。
#   2. 远程命令是 shell / 解释器(或为空)且 stdin 不是终端时,读入 stdin 一并检查,再原样转发。
#   3. 目标是 hosts.d 中任一 ROBOT=yes 主机(按别名、地址或 ssh -G 解析出的 hostname 判断)时,
#      对 远程命令 + stdin 应用真机规则,命中即拒绝,没有确认通道;
#      stdin 过大或含二进制而无法检查时也拒绝。无法解析目标时按真机主机处理(fail closed)。
#   4. 命中整仓库写规则(lib/repo-write.regex)时进入确认流程(见下)。
# git(仅 sshfs 模式):
#   命中整仓库写规则时,用 git rev-parse 判断目标仓库是否在会话挂载点内;在挂载点内才进入确认流程。
# 确认流程:
#   - 远程同一目录有其他活跃 AI 会话(心跳未过期;本机会话按 machine-id + pid 判断) -> 拒绝
#   - 远程 git status / git diff 失败(index.lock、索引损坏) -> 拒绝
#   - 否则列出未提交改动,要求用户确认;用户同意后以 RC_CONFIRM=<令牌> 前缀重跑。
#     令牌 = 会话密钥 + 命令 + 改动摘要(status、git diff HEAD、未跟踪文件内容) + 10 分钟时间窗(接受当前和上一个窗,实际有效 10–20 分钟);
#     不含展示用标签,所以用户考虑期间不会因“N 分钟内修改过”变化而失效。
# 拒绝时 exit 126,说明写到 stderr。任何内部错误一律拒绝(fail closed)。
# 这是防误操作的门禁,不是安全边界: 能在本地执行任意命令的 AI 可以绕开 PATH,令牌也对 AI 可见。

set -u
RC_DENY_RC=126
cmdline=""
audit() {
    [[ -n "${G_AUDIT:-}" ]] || return 0
    printf '%s\t%s\t%s\t%s\n' "$(date '+%F %T')" "${G_SID:-?}" "$1" "$cmdline" >> "$G_AUDIT" 2>/dev/null || true
}
deny() { echo "remote-ai guard: $*" >&2; exit "$RC_DENY_RC"; }

kind="${1:-}"; shift || true
[[ "$kind" == ssh || "$kind" == git ]] || deny "内部错误: 未知包装类型 '${kind}',已阻止"
[[ -n "${RC_GUARD_ENV:-}" && -r "$RC_GUARD_ENV" ]] || deny "会话配置不可读(${RC_GUARD_ENV:-未设置}),已阻止"
# shellcheck source=/dev/null
source "$RC_GUARD_ENV" || deny "会话配置加载失败,已阻止"
for v in G_REAL_SSH G_REAL_GIT G_DEST G_RDIR G_LMOUNT G_MODE G_RULES G_REPO_RULES G_ROBOT_HOSTS G_ROBOT_ALL \
         G_SID G_MID G_SECRET G_SDIR G_REG_DIR G_STALE G_LIB; do
    [[ -n "${!v:-}" ]] || deny "会话配置缺少 ${v},已阻止"
done
# shellcheck source=rules-match.sh
source "${G_LIB}/rules-match.sh" || deny "缺少 ${G_LIB}/rules-match.sh,已阻止"
RC_STDIN_MAX="${RC_STDIN_MAX:-8388608}"
# stdin 在这么多秒内没有结束(交互式或流式输入)时视为无法检查
RC_STDIN_TIMEOUT="${RC_STDIN_TIMEOUT:-10}"

# 展示与重跑用的命令: 逐参数 %q 转义,照抄执行与原命令等价
shown="$(printf '%q ' "$kind" "$@")"; shown="${shown% }"
cmdline="$kind $*"

# check_rules <规则文件> <文本>: 0 命中 1 未命中;错误直接拒绝
check_rules() {
    local rc=0
    rules_match "$1" "$2" || rc=$?
    [[ $rc -le 1 ]] || deny "${RULE_ERR},已阻止"
    return $rc
}

# ---------------------------------------------------------------------------
# ssh 参数解析 -> SSH_DESTARG SSH_REMOTE REMOTE_OPT_CMD NO_EXEC(1=不执行远程命令) STDIN_NULL
# OpenSSH 允许选项出现在目标之后、远程命令之前(sshfs 就这样传 -s sftp)。
# ---------------------------------------------------------------------------
parse_ssh_args() {
    local -a a=("$@") words=()
    local n=$# i=0 j c rest x opts_with_arg="BbcDEeFIiJLlmOoPpQRSWw"
    SSH_DESTARG="" SSH_REMOTE="" NO_EXEC=0 STDIN_NULL=0 REMOTE_OPT_CMD=""
    while (( i < n )); do
        x="${a[i]}"
        if (( ${#words[@]} > 0 )); then words+=("$x"); i=$((i + 1)); continue; fi
        if [[ "$x" == -- ]]; then
            i=$((i + 1))
            if [[ -z "$SSH_DESTARG" && $i -lt $n ]]; then SSH_DESTARG="${a[i]}"; i=$((i + 1)); fi
            while (( i < n )); do words+=("${a[i]}"); i=$((i + 1)); done
            break
        fi
        if [[ "$x" == -?* ]]; then
            for ((j = 1; j < ${#x}; j++)); do
                c="${x:j:1}"
                if [[ "$opts_with_arg" == *"$c"* ]]; then
                    rest="${x:j+1}"
                    if [[ -z "$rest" ]]; then i=$((i + 1)); rest="${a[i]:-}"; fi
                    case "$c" in
                        O|W) NO_EXEC=1 ;;
                        o) shopt -s nocasematch
                           [[ "$rest" == remotecommand=* || "$rest" == "remotecommand "* ]] && REMOTE_OPT_CMD="${rest#*[= ]}"
                           shopt -u nocasematch ;;
                    esac
                    break
                fi
                case "$c" in
                    s|N|G|V) NO_EXEC=1 ;;
                    n) STDIN_NULL=1 ;;
                esac
            done
            i=$((i + 1)); continue
        fi
        if [[ -z "$SSH_DESTARG" ]]; then SSH_DESTARG="$x"; else words+=("$x"); fi
        i=$((i + 1))
    done
    SSH_REMOTE="${words[*]:-}"
    [[ -n "$SSH_DESTARG" ]] || NO_EXEC=1
    return 0
}

# 用本条命令的全部参数求出生效配置(ssh -G): -o HostName=…、-F <配置> 等选项会改变真实连接目标与远程命令。
# 只执行一次(须在主 shell 中先调用 ssh_g_load,命令替换里的子 shell 只读缓存)。失败时 SSH_G 为空。
SSH_ARGV=() SSH_G="" SSH_G_LOADED=0
ssh_g_load() {
    (( SSH_G_LOADED )) && return 0
    SSH_G="$("$G_REAL_SSH" -G "${SSH_ARGV[@]}" 2>/dev/null </dev/null)" || SSH_G=""
    SSH_G_LOADED=1
}
ssh_g_field() { awk -v k="$1" '$1==k{sub(/^[^ ]+ /, ""); print; exit}' <<<"$SSH_G"; }
resolve_hostname() { ssh_g_load; ssh_g_field hostname; }

# 名字解析出的 IP(/etc/hosts、DNS);解析失败输出空
resolve_ips() { getent ahosts -- "$1" 2>/dev/null | awk '{print $1}' | sort -u; }

# 目标是否是真机主机: 0 是(含无法判断) 1 否
is_robot_dest() {
    [[ "$G_ROBOT_ALL" == 1 ]] && return 0
    local d="$SSH_DESTARG" h r ip
    d="${d#ssh://}"; h="${d##*@}"; h="${h%%/*}"
    if [[ "$h" == \[*\]* ]]; then h="${h#[}"; h="${h%%]*}"
    elif [[ "$h" != *:*:* ]]; then h="${h%%:*}"; fi
    [[ -r "$G_ROBOT_HOSTS" ]] || return 0
    grep -qxiF -- "$h" "$G_ROBOT_HOSTS" && return 0
    r="$(resolve_hostname)"
    [[ -n "$r" ]] || return 0
    grep -qxiF -- "$r" "$G_ROBOT_HOSTS" && return 0
    # 主机名经 /etc/hosts 或 DNS 指向真机地址
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && grep -qxiF -- "$ip" "$G_ROBOT_HOSTS" && return 0
    done < <(resolve_ips "$r")
    return 1
}

# 目标是否是本会话主机(别名相同,或解析后的 hostname 相同)
is_session_dest() {
    [[ "$SSH_DESTARG" == "$G_DEST" ]] && return 0
    local r; r="$(resolve_hostname)"
    [[ -n "$r" && -n "${G_DEST_HOSTNAME:-}" && "$r" == "$G_DEST_HOSTNAME" ]]
}

# 远程命令是否会从 stdin 读取脚本执行。只认显式形式,避免 `python3 x.py` 这类命令白等 stdin:
#   没有远程命令(登录 shell);解释器后只跟选项(`bash`、`bash -l`、`python3 -u`);
#   shell 带 -s(`bash -s -- a b`);解释器以 `-` 作为脚本(`python3 - arg`)
reads_script_from_stdin() {
    local r="${SSH_REMOTE}${REMOTE_OPT_CMD:+ $REMOTE_OPT_CMD}" t
    [[ -z "${r//[[:space:]]/}" ]] && return 0
    t="$(rules_normalize "$r")"
    local pre='(^|[;&|(!{[:space:]])' interp='(bash|sh|dash|zsh|ksh|ash|fish|python[0-9.]*|perl|ruby|node|lua|php|tclsh)'
    grep -qE "${pre}${interp}([[:space:]]+-[[:alnum:]-]*)*[[:space:]]*(\$|[;&|)])" <<<"$t" && return 0
    grep -qE "${pre}(bash|sh|dash|zsh|ksh|ash)([[:space:]]+-[[:alnum:]]+)*[[:space:]]+-[[:alnum:]]*s[[:alnum:]]*([[:space:]]|\$)" <<<"$t" && return 0
    grep -qE "${pre}${interp}([[:space:]]+-[[:alnum:]-]+)*[[:space:]]+-([[:space:]]|\$)" <<<"$t"
}

# ---------------------------------------------------------------------------
# 确认流程(整仓库写)
# ---------------------------------------------------------------------------
# 远程查询: 改动列表(带距今秒数)、改动摘要、会话登记。分段标记: ##NOGIT ##GITERR ##DIGEST ##SESSIONS
remote_snapshot() {
    local q; q="$(printf '%q' "$G_RDIR")"
    "$G_REAL_SSH" -o BatchMode=yes -o ConnectTimeout=8 "$G_DEST" "
        now=\$(date +%s)
        cd $q || exit 3
        if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            if st=\$(git -c core.quotePath=false status --porcelain=v1 -uall 2>&1); then
                printf '%s\n' \"\$st\" | while IFS= read -r l; do
                    [ -n \"\$l\" ] || continue
                    p=\${l#???}; p=\${p##* -> }
                    t=\$(stat -c %Y -- \"\$p\" 2>/dev/null || echo \$now)
                    printf '%s\t%s\n' \$((now - t)) \"\$l\"
                done
                if git rev-parse -q --verify HEAD >/dev/null 2>&1; then
                    git diff --quiet HEAD -- >/dev/null 2>&1; r=\$?
                    [ \$r -gt 1 ] && echo '##GITERR git diff HEAD 失败'
                    dh=\$(git diff HEAD --binary 2>/dev/null | sha256sum)
                else
                    dh=\$(git diff --binary 2>/dev/null | sha256sum)
                fi
                uh=\$(git ls-files -o --exclude-standard -z | xargs -0 -r sh -c '
                    for f; do
                        if [ \"\$(stat -c %s -- \"\$f\")\" -le 16777216 ]; then sha256sum -- \"\$f\"
                        else stat -c \"%s %Y %n\" -- \"\$f\"; fi
                    done' _ | sha256sum)
                sh_=\$(printf '%s' \"\$st\" | sha256sum)
                echo \"##DIGEST \$(printf '%s|%s|%s' \"\$sh_\" \"\$dh\" \"\$uh\" | sha256sum | cut -c1-64)\"
            else
                echo \"##GITERR \$(printf '%s' \"\$st\" | head -2 | tr '\n' ' ')\"
                echo '##DIGEST giterr'
            fi
        else
            echo '##NOGIT'
            echo '##DIGEST nogit'
        fi
        echo '##SESSIONS'
        # 登记可能在遍历中被其他会话注销: 读不到就跳过,不能让整个查询失败
        for f in $G_REG_DIR/*; do
            m=\$(stat -c %Y \"\$f\" 2>/dev/null) || continue
            l=\$(head -1 \"\$f\" 2>/dev/null) || continue
            printf '%s\t%s\t%s\n' \$((now - m)) \"\${f##*/}\" \"\$l\"
        done
        true
    " </dev/null 2>/dev/null
}

baseline_has() { [[ -r "${G_SDIR}/baseline" ]] && grep -qxF -- "$1" "${G_SDIR}/baseline"; }

make_token() {   # make_token <时间窗序号>
    printf '%s\n%s\n%s\n%s\n' "$G_SECRET" "$1" "$cmdline" "$digest" | sha256sum | cut -c1-12
}

# confirm_flow <命中的规则> <是否本会话目标 0/1>: 放行 return 0,否则 deny 退出
confirm_flow() {
    local hit="$1" targets_session="$2" changes="" snap status_part sess_part others=""
    digest="other-host"
    if [[ $targets_session -eq 0 ]]; then
        changes="    (目标不是本会话主机 ${G_DEST},无法列出改动)"$'\n'
    else
        snap="$(remote_snapshot)" || deny "无法查询远程 ${G_DEST}:${G_RDIR} 的改动与会话(ssh 失败),已阻止"
        [[ "$snap" == *"##SESSIONS"* && "$snap" == *"##DIGEST "* ]] || deny "远程查询结果不完整,已阻止"
        status_part="${snap%%##SESSIONS*}"
        sess_part="${snap#*##SESSIONS}"
        if [[ "$status_part" == *"##GITERR"* ]]; then
            local e; e="$(grep -m1 '^##GITERR' <<<"$status_part")"
            audit "deny-giterr"
            deny "命令命中整仓库写规则 /${hit}/,但无法确认远程未提交改动(${e#\#\#GITERR }),已阻止。
  可能有其他进程正在使用 git(.git/index.lock)或索引损坏;请用户检查后再试。"
        fi
        digest="$(sed -n 's/^##DIGEST //p' <<<"$status_part" | head -1)"
        [[ -n "$digest" ]] || deny "远程改动摘要缺失,已阻止"

        local age sid rdir tool host pid mid
        while IFS=$'\t' read -r age sid rdir tool host pid mid; do
            [[ -n "$sid" && "$sid" != "$G_SID" && "$rdir" == "$G_RDIR" ]] || continue
            [[ "$age" =~ ^[0-9]+$ && $age -lt $G_STALE ]] || continue
            # 本机会话(machine-id 相同)直接看 pid;其他机器(含主机名相同的)只能依据心跳
            [[ -n "$mid" && "$mid" == "$G_MID" && "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null && continue
            others+="    ${tool} 会话 ${sid}(本地主机 ${host},pid ${pid},心跳 ${age}s 前)"$'\n'
        done <<<"$sess_part"
        if [[ -n "$others" ]]; then
            audit "deny-busy"
            deny "命令命中整仓库写规则 /${hit}/。
  远程 ${G_DEST}:${G_RDIR} 上还有其他 AI 会话在开发:
${others}  有其他 AI 正在修改时不允许执行,也不能确认放行。请等这些会话退出(或由用户关闭)后再试,
  或改用只针对单个文件的操作。"
        fi

        local line st tag nogit=0
        while IFS= read -r line; do
            [[ -z "$line" || "$line" == "##DIGEST "* ]] && continue
            [[ "$line" == "##NOGIT" ]] && { nogit=1; continue; }
            age="${line%%$'\t'*}" st="${line#*$'\t'}"
            if baseline_has "$st"; then tag="open 前已存在,不是本会话的改动"
            else tag="本会话期间出现(可能是本会话、用户或其他 AI)"; fi
            [[ "$age" =~ ^[0-9]+$ && $age -lt 600 ]] && tag+=",$((age / 60)) 分钟内修改过"
            changes+="    ${st}    [${tag}]"$'\n'
        done <<<"$status_part"
        [[ $nogit -eq 1 ]] && changes="    (远程目录不是 git 仓库,无法列出改动;执行后无法用 git 恢复)"$'\n'
        [[ -z "$changes" ]] && changes="    (远程工作区干净)"$'\n'
    fi

    local bucket=$(( $(date +%s) / 600 )) b token
    if [[ -n "${RC_CONFIRM:-}" ]]; then
        for b in "$bucket" "$((bucket - 1))"; do
            if [[ "$RC_CONFIRM" == "$(make_token "$b")" ]]; then
                audit "allow-confirmed"
                return 0
            fi
        done
        audit "deny-bad-token"
        deny "确认令牌无效或已过期(远程改动内容已变化、换了会话,或超过 10–20 分钟)。请重新运行原命令(不带 RC_CONFIRM)获取新清单,再询问用户。"
    fi
    token="$(make_token "$bucket")"
    audit "ask"
    deny "命令命中整仓库写规则 /${hit}/,需要用户确认。
  命令: ${shown}
  远程 ${G_DEST}:${G_RDIR} 没有其他活跃 AI 会话。当前未提交改动:
${changes}  执行后上述改动可能被丢弃或覆盖。
  请把这份清单原样给用户看并询问是否继续;不要自行决定。
  用户同意后,在原命令前加 RC_CONFIRM=${token} 重跑(令牌 10–20 分钟内、改动内容不变时有效):
    RC_CONFIRM=${token} ${shown}"
}

# ---------------------------------------------------------------------------
if [[ "$kind" == git ]]; then
    [[ "$G_MODE" == sshfs ]] || exec "$G_REAL_GIT" "$@"
    # 子命令之前的全局选项交给 git rev-parse,解析出真正的目标仓库(-C、--git-dir、--work-tree、GIT_DIR 等)
    gopts=(); i=0; args=("$@")
    while (( i < ${#args[@]} )); do
        x="${args[i]}"
        case "$x" in
            -C|-c|--git-dir|--work-tree|--namespace|--config-env) gopts+=("$x" "${args[i+1]:-}"); i=$((i + 2)) ;;
            -*) gopts+=("$x"); i=$((i + 1)) ;;
            *) break ;;
        esac
    done
    # 别名(alias.co=checkout、alias.wipe=!git reset --hard)按展开后的文本一并检查;git 不允许别名覆盖内置命令,
    # 所以只有非内置子命令才可能是别名。查询失败视为无别名(与 git 自身行为一致)。
    text="$cmdline"
    sub="${args[i]:-}"
    case "$sub" in
        ""|*[!A-Za-z0-9_.-]*) ;;
        # 高频内置命令不会是别名,省一次 git config(sshfs 上要读远程 .git/config)
        status|diff|log|show|add|commit|branch|fetch|push|grep|ls-files|rev-parse|blame|describe|tag|remote|config|\
        shortlog|cat-file|ls-tree|for-each-ref|show-ref|symbolic-ref|merge-base|rev-list|worktree|stash|checkout|switch|\
        restore|reset|clean|rebase|merge|pull|am|cherry-pick|revert|rm|mv|apply|read-tree|checkout-index|init|clone) ;;
        *)
            alias_val="$("$G_REAL_GIT" "${gopts[@]}" config --get "alias.${sub}" 2>/dev/null)" || alias_val=""
            if [[ "$alias_val" == '!'* ]]; then text+=$'\n'"${alias_val#!} ${args[*]:i+1}"
            elif [[ -n "$alias_val" ]]; then text+=$'\n'"git ${alias_val} ${args[*]:i+1}"; fi ;;
    esac
    # 先做廉价的文本匹配;只有命中整仓库写规则才去解析目标仓库
    check_rules "$G_REPO_RULES" "$text" || exec "$G_REAL_GIT" "$@"
    hit="$RULE_HIT"
    top="$("$G_REAL_GIT" "${gopts[@]}" rev-parse --show-toplevel 2>/dev/null)" || top=""
    gd="$("$G_REAL_GIT" "${gopts[@]}" rev-parse --absolute-git-dir 2>/dev/null)" || gd=""
    lm_real="$(readlink -f "$G_LMOUNT" 2>/dev/null || echo "$G_LMOUNT")"
    in_mount=0
    for d in "$top" "$gd"; do
        [[ -n "$d" ]] || continue
        [[ "$d" == "$G_LMOUNT" || "$d" == "$G_LMOUNT"/* || "$d" == "$lm_real" || "$d" == "$lm_real"/* ]] && in_mount=1
    done
    [[ $in_mount -eq 1 ]] || exec "$G_REAL_GIT" "$@"
    confirm_flow "$hit" 1
    exec "$G_REAL_GIT" "$@"
fi

# ---- ssh ----
parse_ssh_args "$@"
[[ $NO_EXEC -eq 1 ]] && exec "$G_REAL_SSH" "$@"
SSH_ARGV=("$@")
ssh_g_load
# RemoteCommand 也可能来自 -F <配置> 或 ~/.ssh/config: 以 ssh -G 的生效值为准(与 -o 给出的合并检查)
cfg_rc="$(ssh_g_field remotecommand)"
[[ -n "$cfg_rc" && "$cfg_rc" != none && "$cfg_rc" != "$REMOTE_OPT_CMD" ]] && REMOTE_OPT_CMD+="${REMOTE_OPT_CMD:+$'\n'}${cfg_rc}"

robot=0; is_robot_dest && robot=1
text="$cmdline"
[[ -n "$REMOTE_OPT_CMD" ]] && text+=$'\n'"$REMOTE_OPT_CMD"

# stdin 中的脚本: 读入临时文件检查,再从文件原样转发
buf="" over=0
catpid=""
cleanup_buf() { [[ -z "$catpid" ]] || kill "$catpid" 2>/dev/null; [[ -z "$buf" ]] || rm -f "$buf"; }
if [[ $STDIN_NULL -eq 0 && ! -t 0 ]] && reads_script_from_stdin; then
    buf="$(mktemp "${TMPDIR:-/tmp}/rc-stdin.XXXXXX")" || deny "无法创建临时文件检查 stdin,已阻止"
    # 后台 cat 逐块写文件(不缓冲),这里只等待不杀进程,避免丢数据;
    # 超时或超过上限仍未结束 = 只拿到一部分(over=1),cat 继续在后台接收
    cat <&0 > "$buf" & catpid=$!
    waited=0
    while kill -0 "$catpid" 2>/dev/null; do
        (( waited >= RC_STDIN_TIMEOUT * 10 )) && { over=1; break; }
        (( $(stat -c %s "$buf" 2>/dev/null || echo 0) > RC_STDIN_MAX )) && { over=1; break; }
        sleep 0.1; waited=$((waited + 1))
    done
    if [[ $over -eq 0 ]]; then
        wait "$catpid" || { catpid=""; cleanup_buf; deny "读取 stdin 失败,已阻止"; }
        catpid=""
    fi
    size=$(stat -c %s "$buf")
    binary=0
    [[ "$(tr -d '\000' < "$buf" | wc -c)" -ne "$size" ]] && binary=1
    if [[ $robot -eq 1 && ( $over -eq 1 || $binary -eq 1 ) ]]; then
        [[ $over -eq 1 ]] && kill "$catpid" 2>/dev/null
        cleanup_buf
        audit "deny-stdin-uncheckable"
        deny "目标是真机主机,经 stdin 传入的脚本$([[ $over -eq 1 ]] && echo "超过 ${RC_STDIN_MAX} 字节或 ${RC_STDIN_TIMEOUT}s 内未结束" || echo "含二进制内容"),无法检查,已阻止。如需交互式登录,请用户在自己的终端执行。"
    fi
    text+=$'\n'"$(tr -d '\000' < "$buf")"
fi

if [[ $robot -eq 1 ]]; then
    rc=0; rules_match "$G_RULES" "$text" || rc=$?
    if [[ $rc -ne 1 ]]; then
        cleanup_buf
        [[ $rc -eq 0 ]] || deny "${RULE_ERR},已阻止"
        audit "deny-robot"
        deny "命令命中真机安全规则 /${RULE_HIT}/,已阻止。如确需执行,请用户在自己的终端手动运行。"
    fi
fi

rc=0; rules_match "$G_REPO_RULES" "$text" || rc=$?
[[ $rc -le 1 ]] || { cleanup_buf; deny "${RULE_ERR},已阻止"; }
if [[ $rc -eq 0 ]]; then
    hit="$RULE_HIT"
    ts=0; is_session_dest && ts=1
    ( confirm_flow "$hit" "$ts" ) || { rc=$?; cleanup_buf; exit "$rc"; }
fi

if [[ -n "$buf" ]]; then
    if [[ $over -eq 1 ]]; then
        # 仅非真机主机会走到这里(超限或流式输入): 从文件头开始跟随转发,直到后台 cat 结束
        tail -c +1 -f --pid="$catpid" "$buf" | "$G_REAL_SSH" "$@"
        rc=${PIPESTATUS[1]}
        kill "$catpid" 2>/dev/null; cleanup_buf
        exit "$rc"
    fi
    exec 3<"$buf"; rm -f "$buf"
    exec "$G_REAL_SSH" "$@" <&3 3<&-
fi
exec "$G_REAL_SSH" "$@"
