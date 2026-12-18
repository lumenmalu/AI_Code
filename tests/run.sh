#!/usr/bin/env bash
#
# tests/run.sh - remote-common.sh 离线测试(不连网、不真实挂载)
#
# ssh / sshfs / fusermount / fuser / claude / codex / agy 全部用 PATH 桩替换:
#   - "远程" = 本机临时目录,ssh 桩在本地 bash -c 执行远程命令
#   - sshfs 桩把挂载点替换为指向远程目录的符号链接,并写入假挂载表 RC_MOUNTS_FILE
# 用法: tests/run.sh

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap '[[ -f "$T/stub-pids" ]] && xargs -r kill < "$T/stub-pids" 2>/dev/null; rm -rf "$T"' EXIT

PASS=0 FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $*"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

mkdir -p "$T/bin" "$T/hosts" "$T/mnt" "$T/state" "$T/remote/proj_a" "$T/remote/proj_b"
export REMOTE_AI_HOSTS_DIR="$T/hosts" REMOTE_AI_MOUNT_BASE="$T/mnt" REMOTE_AI_STATE_DIR="$T/state" REMOTE_AI_SRC_BASE="$T/src"
export RC_MOUNTS_FILE="$T/mounts" RC_SSH_CONFIG="$T/ssh_config" STUB_LOG="$T/calls.log"
: > "$RC_MOUNTS_FILE"; : > "$RC_SSH_CONFIG"; : > "$STUB_LOG"
export STUB_KNOWN_HOSTS="robo"
echo "0123456789abcdef0123456789abcdef" > "$T/machine-id"; export RC_MACHINE_ID_FILE="$T/machine-id"
export REMOTE_AI_AGY_SETTINGS="$T/agy-user-settings.json"   # agy 全局 settings(不读真实 HOME)
printf '{"agentMode":"auto","permissions":{"allow":["read_file(/w)"],"deny":["write_file(.env)"]}}' > "$REMOTE_AI_AGY_SETTINGS"
export REMOTE_AI_REMOTE_REG="$T/reg"   # 远程会话注册表(桩 ssh 在本地执行,不能写真实 HOME)   # ssh -G 对这些名字返回"有专门配置"

cat > "$T/bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "ssh $*" >> "$STUB_LOG"
if [[ "$1" == "-G" ]]; then
    shift; hn=""
    # 跳过选项取目标;模拟 -o HostName=… 覆盖
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --) shift; break ;;
            -o) [[ "${2,,}" == hostname=* ]] && hn="${2#*=}"; shift 2 ;;
            -[BbcDEeFIiJLlmOPpQRSWw]) shift 2 ;;
            -?*) shift ;;
            *) break ;;
        esac
    done
    echo "host $1"; echo "hostname ${hn:-$1}"; echo "port 22"
    [[ -n "${STUB_G_REMOTECMD:-}" ]] && echo "remotecommand $STUB_G_REMOTECMD"   # 模拟 -F/ssh_config 中的 RemoteCommand
    if [[ " $STUB_KNOWN_HOSTS " == *" $1 "* ]]; then echo "identityfile /k"; echo "controlmaster auto"; else echo "controlmaster false"; fi
    exit 0
fi
# 跳过选项,取目标与远程命令
while [[ $# -gt 0 ]]; do case "$1" in -o|-p) shift 2 ;; -t) shift ;; *) break ;; esac; done
shift   # 目标
[[ -n "${STUB_SSH_FAIL:-}" ]] && exit 255
[[ -n "${STUB_SSH_PRE:-}" && "$*" == *RC_PRUNE* ]] && bash -c "$STUB_SSH_PRE"
# 真实远程没有本地会话的 PATH 包装: 去掉 .../sessions/<id>/bin
PATH="$(tr ':' '\n' <<<"$PATH" | grep -v '/sessions/[^/]*/bin$' | paste -sd:)"
exec bash -c "$*"
EOF
cat > "$T/bin/sshfs" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == --version ]] && { echo "SSHFS version ${STUB_SSHFS_VERSION:-3.7.7}"; exit 0; }
echo "sshfs $*" >> "$STUB_LOG"
src="${1#*:}" mnt="$2"
sleep "${STUB_SSHFS_DELAY:-0}"
rmdir "$mnt" && ln -s "$src" "$mnt" && echo "stub $mnt fuse.sshfs rw 0 0" >> "$RC_MOUNTS_FILE"
# 模拟 sshfs 常驻后台: 子进程继承全部 fd(包括可能泄漏的锁 fd)
( sleep 20 ) </dev/null >/dev/null 2>&1 &
echo $! >> "${RC_MOUNTS_FILE%/*}/stub-pids"
EOF
# rsync 桩: 去掉 -e,把 "目标:/路径" 还原成本地路径后调用真实 rsync(保留 --delete/--exclude 等真实语义)
REAL_RSYNC="$(command -v rsync)"
cat > "$T/bin/rsync" <<EOF
#!/usr/bin/env bash
echo "rsync \$*" >> "\$STUB_LOG"
[[ -n "\${STUB_SSH_FAIL:-}" ]] && { echo "ssh: connect to host failed" >&2; exit 255; }
args=(); skip=0
for a in "\$@"; do
    if [[ \$skip == 1 ]]; then skip=0; continue; fi
    [[ "\$a" == -e ]] && { skip=1; continue; }
    [[ "\$a" =~ ^[A-Za-z0-9._-]+:/ ]] && a="\${a#*:}"
    args+=("\$a")
done
exec "$REAL_RSYNC" "\${args[@]}"
EOF
cat > "$T/bin/fusermount" <<'EOF'
#!/usr/bin/env bash
echo "fusermount $*" >> "$STUB_LOG"
mnt="${!#}"
[[ "$1" == "-u" && -n "${STUB_BUSY:-}" ]] && exit 1
grep -v " $mnt " "$RC_MOUNTS_FILE" > "$RC_MOUNTS_FILE.n"; mv "$RC_MOUNTS_FILE.n" "$RC_MOUNTS_FILE"
[[ -L "$mnt" ]] && rm "$mnt" && mkdir "$mnt"
exit 0
EOF
cat > "$T/bin/fuser" <<'EOF'
#!/usr/bin/env bash
[[ -n "${STUB_BUSY:-}" ]] && echo " $$"
exit 0
EOF
# AI CLI 桩: 打印启动参数;把 --settings / --append-system-prompt-file / developer_instructions 的内容
# 存到 $T/last/<工具>-*(会话目录在 CLI 退出后会被清理);STUB_RUN 模拟 AI 在会话内执行的命令(继承 PATH)
mkdir -p "$T/last"
for b in claude codex agy; do
    cat > "$T/bin/$b" <<EOF
#!/usr/bin/env bash
echo "LAUNCH $b pwd=\$PWD args=\$*"
rm -f "$T/last/$b-"*
a=("\$@")
for ((i = 0; i < \${#a[@]}; i++)); do
    case "\${a[i]}" in
        --settings) cp "\${a[i+1]}" "$T/last/$b-settings.json" ;;
        --append-system-prompt-file) cp "\${a[i+1]}" "$T/last/$b-instr.md" ;;
        developer_instructions=*) printf '%s' "\${a[i]#developer_instructions=}" | jq -j . > "$T/last/$b-instr.md" ;;
    esac
done
[[ -n "\${STUB_RUN:-}" ]] && bash -c "\$STUB_RUN"
exit 0
EOF
done
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

CL="$ROOT/lib/adapters/claude.sh"
CX="$ROOT/lib/adapters/codex.sh"
AG="$ROOT/lib/adapters/antigravity.sh"

cat > "$T/hosts/robo.conf" <<EOF
REMOTE_USER="u"; REMOTE_HOST="10.0.0.1"; SSH_ALIAS="robo"
PROJECTS=("a=$T/remote/proj_a" "b=$T/remote/proj_b")
DEFAULT_PROJECT="a"
EOF

echo "== 配置校验"
check "list 显示两个项目" bash -c "'$CL' list | grep -q 'robo:a' && '$CL' list | grep -q 'robo:b'"
cat > "$T/hosts/legacy.conf" <<EOF
REMOTE_USER="u"; REMOTE_HOST="h"; REMOTE_DIR="$T/remote/proj_a"; LOCAL_MOUNT="$T/mnt/legacy_old"
EOF
check "旧格式兼容为 default 项目" bash -c "'$CL' status legacy | grep -q 'legacy:default' && '$CL' status legacy | grep -q '$T/mnt/legacy_old'"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a")\nSKIP_PERMISSIONS=yes\n' > "$T/hosts/bad1.conf"
check "ROBOT 默认 yes 时 SKIP=yes 被拒" bash -c "! '$CL' status bad1 2>&1 >/dev/null; '$CL' status bad1 2>&1 | grep -q 'fail closed'"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=rel/path")\n' > "$T/hosts/bad2.conf"
check "相对路径被拒" bash -c "! '$CL' status bad2 >/dev/null 2>&1"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a" "x=/b")\n' > "$T/hosts/bad3.conf"
check "重复项目名被拒" bash -c "! '$CL' status bad3 >/dev/null 2>&1"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a")\nDEFAULT_PROJECT=y\n' > "$T/hosts/bad4.conf"
check "DEFAULT_PROJECT 不存在被拒" bash -c "! '$CL' status bad4 >/dev/null 2>&1"
check "不存在的项目被拒" bash -c "! '$CL' status robo:zzz >/dev/null 2>&1"
check "非法目标名被拒" bash -c "! '$CL' status 'robo:a;rm' >/dev/null 2>&1"
rm -f "$T/hosts/bad"*.conf "$T/hosts/legacy.conf"

echo "== 项目登记数据文件 hosts.d/<主机>.projects(每行 名称=目录,不 source)"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/r/x")\n' > "$T/hosts/pf.conf"
printf '# 注释\n\ny=/r/y\nz=/r/dir with space/$(touch %s/pwned)\n' "$T" > "$T/hosts/pf.projects"
check "数据文件中的项目与 conf 中的合并列出(含空格路径)" bash -c "'$CL' list | grep -q 'pf:y' && '$CL' list | grep -q 'pf:z' && '$CL' list | grep -q 'pf:x'"
check "  数据文件内容按字面读取,不执行(\$(...) 不展开)" bash -c "[[ ! -e '$T/pwned' ]] && '$CL' list | grep -qF '\$(touch'"
for badline in 'noequals' 'bad name=/r/b' 'w=rel/path' 'x=/r/dup' 'w=/r/../etc'; do
    printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/r/x")\n' > "$T/hosts/pf2.conf"
    printf '%s\n' "$badline" > "$T/hosts/pf2.projects"
    out="$("$CL" status pf2 2>&1)"; rc=$?
    check "数据文件非法行被拒并指出文件与行号: $badline" bash -c "[[ $rc -ne 0 ]] && grep -q 'pf2.projects' <<<\"\$0\"" "$out"
done
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/r/x")\n' > "$T/hosts/pf2.conf"
printf 'w=/r/w\n' > "$T/hosts/pf2.projects"
cp -p "$T/hosts/pf2.conf" "$T/pf2.conf.before"
out="$("$CL" add-project pf2 v /r/v 2>&1)"; rc=$?
check "add-project 写入数据文件,不改动 conf" bash -c "[[ $rc -eq 0 ]] && grep -qxF 'v=/r/v' '$T/hosts/pf2.projects' && cmp -s '$T/pf2.conf.before' '$T/hosts/pf2.conf'"
out="$("$CL" add-project pf2 sp '/r/a b' 2>&1)"; rc=$?
check "  含空格路径原样写入一行(不转义)" bash -c "[[ $rc -eq 0 ]] && grep -qxF 'sp=/r/a b' '$T/hosts/pf2.projects' && '$CL' list | grep -q 'pf2:sp'"
out="$("$CL" add-project pf2 nl $'/r/a\nb=/etc' 2>&1)"; rc=$?
check "  含换行的路径被拒(防止伪造第二行登记)" bash -c "[[ $rc -ne 0 ]] && ! grep -q '^b=' '$T/hosts/pf2.projects'"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/r/x")\nPROJECTS+=(legacy=/r/legacy)\n' > "$T/hosts/pf3.conf"
check "兼容 conf 中旧的 PROJECTS+= 行" bash -c "'$CL' list | grep -q 'pf3:legacy'"
rm -f "$T/hosts/pf"*.conf "$T/hosts/pf"*.projects "$T/pf2.conf.before"

echo "== 挂载"
"$CL" mount robo:a >/dev/null 2>&1
check "mount robo:a 成功" bash -c "[[ -f '$T/mnt/robo/a/.' || -d '$T/mnt/robo/a' ]] && grep -q ' $T/mnt/robo/a ' '$RC_MOUNTS_FILE'"
check "sshfs 不含 kernel_cache/compression,且绕开 ControlMaster" bash -c "grep '^sshfs' '$STUB_LOG' | tail -1 | grep -v -e kernel_cache -e compression | grep -q 'ControlPath=none'"
n1=$(grep -c '^sshfs' "$STUB_LOG")
"$CL" mount robo:a >/dev/null 2>&1
check "重复 mount 幂等(不再调用 sshfs)" test "$(grep -c '^sshfs' "$STUB_LOG")" -eq "$n1"
RC_LOCK_WAIT=2 "$CX" mount robo:a >/dev/null 2>&1
check "另一工具再挂同一项目不因后台 sshfs 持锁而超时(回归)" test $? -eq 0

# 并发挂载同一项目: 只应调用一次 sshfs
n1=$(grep -c '^sshfs' "$STUB_LOG")
STUB_SSHFS_DELAY=1 "$CL" mount robo:b >/dev/null 2>&1 &
STUB_SSHFS_DELAY=1 "$CX" mount robo:b >/dev/null 2>&1 &
wait
check "并发 mount 由 flock 串行化,只挂一次" test "$(grep -c '^sshfs' "$STUB_LOG")" -eq "$((n1+1))"

out="$(STUB_SSHFS_VERSION=3.7.3 "$CL" check robo 2>&1)"
check "sshfs < 3.7.6 时 check 报 CVE 警告" bash -c "grep -q 'CVE-2026-47187' <<<\"\$0\"" "$out"
out="$("$CL" check robo 2>&1)"
check "sshfs >= 3.7.6 时不警告" bash -c "! grep -q 'CVE' <<<\"\$0\"" "$out"

echo "== 卸载"
STUB_BUSY=1 "$CL" umount robo:a >/dev/null 2>&1; rc=$?
check "有进程在用时拒绝卸载" test $rc -ne 0
check "  且仍保持挂载" grep -q " $T/mnt/robo/a " "$RC_MOUNTS_FILE"
"$CL" umount robo:a --force >/dev/null 2>&1
check "--force 卸载成功" bash -c "! grep -q ' $T/mnt/robo/a ' '$RC_MOUNTS_FILE'"
"$CL" umount robo >/dev/null 2>&1
check "umount <主机> 卸载全部项目" bash -c "! grep -q 'mnt/robo' '$RC_MOUNTS_FILE'"

echo "== 失效挂载自动恢复"
"$CL" mount robo:a >/dev/null 2>&1
rm "$T/mnt/robo/a"; ln -s "$T/nonexistent" "$T/mnt/robo/a"     # 模拟远端断开: stat 失败
check "status 报告失效" bash -c "'$CL' status robo:a 2>&1 | grep -q '失效'"
"$CL" mount robo:a >/dev/null 2>&1
check "再次 mount 先懒卸载再重挂" bash -c "grep -q 'fusermount -uz $T/mnt/robo/a' '$STUB_LOG' && [[ -d '$T/mnt/robo/a/' ]] && stat '$T/mnt/robo/a/' >/dev/null"
"$CL" umount robo --force >/dev/null 2>&1
"$CL" mount robo:a >/dev/null 2>&1
rm "$T/mnt/robo/a"; ln -s "$T/nonexistent" "$T/mnt/robo/a"; : > "$STUB_LOG"
out="$(STUB_BUSY=1 "$CL" mount robo:a 2>&1)"; rc=$?
check "失效(或响应慢)但仍有进程使用: mount 不懒卸载,拒绝并提示 --force" bash -c "[[ $rc -ne 0 ]] && ! grep -q 'fusermount' '$STUB_LOG' && grep -q -- '--force' <<<\"\$0\"" "$out"
out="$(STUB_BUSY=1 "$CL" umount robo:a 2>&1)"; rc=$?
check "  umount 不带 --force 同样拒绝" bash -c "[[ $rc -ne 0 ]] && ! grep -q 'fusermount' '$STUB_LOG'" "$out"
STUB_BUSY=1 "$CL" umount robo:a --force >/dev/null 2>&1; rc=$?
check "  umount --force 懒卸载" bash -c "[[ $rc -eq 0 ]] && grep -q 'fusermount -uz $T/mnt/robo/a' '$STUB_LOG'"
"$CL" umount robo --force >/dev/null 2>&1

echo "== 上级目录仍挂载时拒绝"
echo "stub $T/mnt/robo fuse.sshfs rw 0 0" >> "$RC_MOUNTS_FILE"
check "旧版单目录挂载存在时拒绝 mkdir 进去" bash -c "! '$CL' mount robo:a >/dev/null 2>&1"
grep -v " $T/mnt/robo " "$RC_MOUNTS_FILE" > "$T/m"; mv "$T/m" "$RC_MOUNTS_FILE"

echo "== SSH 不通"
STUB_SSH_FAIL=1 "$CL" mount robo:a >/dev/null 2>&1; rc=$?
check "SSH 不通时 mount 失败且不调用 sshfs 挂载" test $rc -ne 0

echo "== 开发说明: file 型(agy 写 GEMINI.md 标记段)"
git -C "$T/remote/proj_a" init -q
"$CL" mount robo:a >/dev/null 2>&1
printf '# 用户自己的内容\n' > "$T/remote/proj_a/GEMINI.md"
"$AG" gen-md robo:a >/dev/null 2>&1
f="$T/remote/proj_a/GEMINI.md"
check "标记段写入且保留用户内容" bash -c "grep -q '用户自己的内容' '$f' && grep -q '>>> remote-antigravity-ssh >>>' '$f' && grep -q 'robo:a' '$f'"
check "  内容为统一模板(sshfs + 公共段),不含旧模板的冲突说法" bash -c "grep -q 'SSHFS 挂载' '$f' && grep -q '真机安全' '$f' && grep -q 'RC_CONFIRM' '$f' && ! grep -q '速度快' '$f' && ! grep -q 'pip install -r' '$f'"
check "加入 .git/info/exclude" grep -qxF '/GEMINI.md' "$T/remote/proj_a/.git/info/exclude"
cp "$f" "$T/before"; "$AG" gen-md robo:a >/dev/null 2>&1; "$AG" gen-md robo:a >/dev/null 2>&1
check "重复生成幂等(内容不变)" cmp -s "$f" "$T/before"
check "exclude 不重复追加" test "$(grep -cxF '/GEMINI.md' "$T/remote/proj_a/.git/info/exclude")" -eq 1
grep -vxF '<!-- <<< remote-antigravity-ssh <<<' "$f" > "$T/half"; cp "$T/half" "$f"; echo '# 结束标记被删后用户追加的内容' >> "$f"
"$AG" gen-md robo:a >/dev/null 2>&1; rc=$?
check "只剩开始标记时拒绝改写,不吞掉用户内容(回归)" bash -c "[[ $rc -ne 0 ]] && grep -q '结束标记被删后用户追加的内容' '$f'"
printf 'x\n' > "$f"; git -C "$T/remote/proj_a" add -f GEMINI.md
out="$("$AG" gen-md robo:a 2>&1)"
check "已被 git 跟踪的 GEMINI.md 不被修改,并说明会话读不到说明" bash -c "[[ \$(cat '$f') == x ]] && grep -q '读不到最新的开发说明' <<<\"\$0\"" "$out"
git -C "$T/remote/proj_a" rm -q --cached GEMINI.md; rm -f "$f"

echo "== 开发说明: inject 型(Claude / Codex 启动参数注入,不写项目文件)"
out="$("$CL" open robo:a 2>&1)"
check "claude 带 --append-system-prompt-file,内容为统一模板" bash -c "grep -q -- '--append-system-prompt-file' <<<\"\$0\" && grep -q 'SSHFS 挂载' '$T/last/claude-instr.md' && grep -q 'robo:a' '$T/last/claude-instr.md' && grep -q '优先于' '$T/last/claude-instr.md'" "$out"
check "  不写 CLAUDE.local.md" test ! -e "$T/remote/proj_a/CLAUDE.local.md"
out="$("$CX" open robo:a 2>&1)"
check "codex 带 -c developer_instructions,内容与 claude 相同" bash -c "grep -q 'developer_instructions=' <<<\"\$0\" && cmp -s '$T/last/codex-instr.md' '$T/last/claude-instr.md'" "$out"
check "  不写 AGENTS.md" test ! -e "$T/remote/proj_a/AGENTS.md"
printf '# 团队规则\n\n<!-- >>> remote-claude-ssh >>>\n旧说明\n<!-- <<< remote-claude-ssh <<<\n' > "$T/remote/proj_a/CLAUDE.local.md"
"$CL" open robo:a >/dev/null 2>&1
check "未跟踪文件中旧版标记段被删除,用户内容保留" bash -c "grep -q '团队规则' '$T/remote/proj_a/CLAUDE.local.md' && ! grep -q '旧说明' '$T/remote/proj_a/CLAUDE.local.md'"
printf '<!-- >>> remote-codex-ssh >>>\n旧说明\n<!-- <<< remote-codex-ssh <<<\n' > "$T/remote/proj_a/AGENTS.md"
"$CX" open robo:a >/dev/null 2>&1
check "只含旧版标记段的未跟踪文件被删除" test ! -e "$T/remote/proj_a/AGENTS.md"
printf '# 团队规则\n<!-- >>> remote-claude-ssh >>>\n旧说明\n<!-- <<< remote-claude-ssh <<<\n' > "$T/remote/proj_a/CLAUDE.local.md"
git -C "$T/remote/proj_a" add CLAUDE.local.md; cp "$T/remote/proj_a/CLAUDE.local.md" "$T/before"
out="$("$CL" open robo:a 2>&1)"
check "被 git 跟踪且含旧标记段: 不修改、警告,仍注入" bash -c "cmp -s '$T/before' '$T/remote/proj_a/CLAUDE.local.md' && grep -q '工具不修改它' <<<\"\$0\" && grep -q -- '--append-system-prompt-file' <<<\"\$0\"" "$out"
git -C "$T/remote/proj_a" rm -q --cached CLAUDE.local.md; rm -f "$T/remote/proj_a/CLAUDE.local.md"
o="$("$CL" gen-md robo:a 2>/dev/null)"
check "gen-md 对注入型工具只打印内容" bash -c "grep -q 'SSHFS 挂载' <<<\"\$0\" && [[ ! -e '$T/remote/proj_a/CLAUDE.local.md' ]]" "$o"

echo "== 启动与真机门禁"
out="$("$CL" open robo:a -y 2>&1)"; rc=$?
check "ROBOT=yes 拒绝 -y" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<'$out'"
out="$("$CL" open robo:a 2>&1)"
check "claude 在挂载点启动并带 --settings" bash -c "grep -q 'LAUNCH claude pwd=$T/mnt/robo/a args=--settings' <<<\"\$0\"" "$out"
sf="$T/last/claude-settings.json"
check "settings 含 PreToolUse Bash hook" bash -c "jq -e '.hooks.PreToolUse[0].matcher==\"Bash\"' '$sf' >/dev/null"
out="$("$CX" open robo:a 2>&1)"
check "codex 带 workspace-write 且放开网络" bash -c "grep -q 'sandbox_workspace_write.network_access=true' <<<\"\$0\"" "$out"
check "ROBOT=yes: codex 钉 -a on-request(覆盖全局 approval_policy)" bash -c "grep -q -- '-a on-request' <<<\"\$0\"" "$out"
out="$("$CL" open robo:a 2>&1)"
check "ROBOT=yes: claude 钉 --permission-mode manual(覆盖全局 defaultMode)" bash -c "grep -q -- '--permission-mode manual' <<<\"\$0\"" "$out"
out="$("$AG" open robo:a 2>&1)"
check "ROBOT=yes: agy 钉 --mode accept-edits(agy 没有逐次确认全部操作的模式)" bash -c "grep -q -- '--mode accept-edits' <<<\"\$0\"" "$out"
check "ROBOT=yes: agy 经会话 --settings 注入 permissions.ask=command(*)(每条命令都询问)" bash -c "grep -q -- '--settings' <<<\"\$0\" && jq -e '.permissions.ask | index(\"command(*)\")' '$T/last/agy-settings.json' >/dev/null" "$out"
check "  保留全局 settings 中已有的 allow / deny 规则" bash -c "jq -e '(.permissions.deny | index(\"write_file(.env)\")) and (.permissions.allow | index(\"read_file(/w)\"))' '$T/last/agy-settings.json' >/dev/null"
cp "$REMOTE_AI_AGY_SETTINGS" "$T/agy-user-settings.bak"; printf '{bad json' > "$REMOTE_AI_AGY_SETTINGS"
out="$("$AG" open robo:a 2>&1)"; rc=$?
check "  全局 agy settings 不是合法 JSON: 拒绝启动(fail closed)" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
mv "$T/agy-user-settings.bak" "$REMOTE_AI_AGY_SETTINGS"
sed -i 's/^REMOTE_USER/ROBOT="no"; REMOTE_USER/' "$T/hosts/robo.conf"
out="$("$AG" open robo:a -y 2>&1)"
check "ROBOT=no 时 agy -y 生效" bash -c "grep -q 'args=--dangerously-skip-permissions' <<<\"\$0\"" "$out"
out="$("$CL" open robo:a 2>&1)"
check "ROBOT=no 时 claude 不加门禁" bash -c "grep -q 'LAUNCH claude' <<<\"\$0\" && ! grep -q -- '--settings' <<<\"\$0\"" "$out"
check "ROBOT=no 时 claude 不钉权限模式(沿用全局 auto)" bash -c "! grep -q -- '--permission-mode' <<<\"\$0\"" "$out"
out="$("$CX" open robo:a 2>&1)"
check "ROBOT=no 时 codex 不钉 -a" bash -c "grep -q 'LAUNCH codex' <<<\"\$0\" && ! grep -q -- ' -a ' <<<\"\$0\"" "$out"
out="$("$AG" open robo:a 2>&1)"
check "ROBOT=no 时 agy 不钉 --mode、不注入 --settings" bash -c "grep -q 'LAUNCH agy' <<<\"\$0\" && ! grep -q -- '--mode' <<<\"\$0\" && ! grep -q -- '--settings' <<<\"\$0\"" "$out"

echo "== ROBOT_APPROVAL=guarded-auto(保留真机门禁,常规命令自动放行,三端实测合法参数与 token 规则)"
sed -i 's/^ROBOT="no"; //' "$T/hosts/robo.conf"
printf 'ROBOT_APPROVAL="guarded-auto"\nDENY_REGEX_EXTRA=("scripts/arm_app/run\\\\.sh")\n' >> "$T/hosts/robo.conf"
out="$("$CL" open robo:a 2>&1)"
check "guarded-auto: claude 传 --permission-mode auto 且 PreToolUse 带 --ask-high-risk" bash -c "grep -q -- '--permission-mode auto' <<<\"\$0\" && grep -q -- '--settings' <<<\"\$0\" && jq -r '.hooks.PreToolUse[0].hooks[0].command' '$T/last/claude-settings.json' | grep -q -- '--ask-high-risk'" "$out"
out="$("$CX" open robo:a 2>&1)"
check "guarded-auto: codex 用 --approve-for-me(兼容 codex-cli 0.177.4,不传已移除的 -a on-failure)" bash -c "grep -q -- '--approve-for-me' <<<\"\$0\" && ! grep -q -- 'on-failure' <<<\"\$0\" && ! grep -q -- '--sandbox' <<<\"\$0\"" "$out"
out="$("$AG" open robo:a 2>&1)"
check "guarded-auto: agy 注入无空格 token 级 deny/ask(含 ^.*/ssh$、DENY_REGEX_EXTRA 与 ^rm$)" bash -c "grep -q -- '--settings' <<<\"\$0\" && jq -e '.toolPermission == \"always-proceed\" and (.permissions.ask | index(\"command(*)\") == null) and (.permissions.ask | index(\"command(regex:^rm$)\") != null) and (.permissions.deny | any(contains(\"^.*/ssh$\"))) and (.permissions.deny | any(contains(\"scripts/arm_app/run\"))) and (.permissions.ask | any(contains(\"commit\")))' '$T/last/agy-settings.json' >/dev/null" "$out"
sed -i '/^ROBOT_APPROVAL=/d; /^DENY_REGEX_EXTRA=/d' "$T/hosts/robo.conf"
printf 'ROBOT_APPROVAL="bad-mode"\n' >> "$T/hosts/robo.conf"
out="$("$AG" open robo:a 2>&1)"; rc=$?
check "非法 ROBOT_APPROVAL 值被拒(fail closed)" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
sed -i '/^ROBOT_APPROVAL=/d' "$T/hosts/robo.conf"
sed -i 's/^REMOTE_USER/ROBOT="no"; REMOTE_USER/' "$T/hosts/robo.conf"
"$CL" umount robo --force >/dev/null 2>&1

echo "== 会话门禁(PATH 前置 ssh/git 包装,Claude/Codex 一致)"
sed -i 's/^ROBOT="no"; //' "$T/hosts/robo.conf"    # 本段按真机主机(ROBOT=yes)测试
# 被测的危险命令都以 echo 开头: 门禁失效时也只是打印,不会在本机真正执行
P="$T/remote/proj_a" M="$T/mnt/robo/a"
git -C "$P" -c user.email=t@t -c user.name=t commit -qm init --allow-empty
echo base > "$P/tracked.txt"; git -C "$P" add tracked.txt; git -C "$P" -c user.email=t@t -c user.name=t commit -qm t
echo user-edit > "$P/tracked.txt"          # open 前已有的未提交改动(模拟用户在远程直接修改)
# run_ai <入口> <命令>: 在会话内执行命令,输出 "rc=<码>" 与 stderr
run_ai() { STUB_RUN="$2"$'\n'"echo rc=\$?" "$1" open robo:a 2>&1; }
for E in "$CL" "$CX"; do
    n="$(basename "$E")"
    o="$(run_ai "$E" "ssh robo 'cd $P && git status --short' && cat $REMOTE_AI_REMOTE_REG/*-$( [[ $n == *codex* ]] && echo codex || echo claude )-*")"
    check "$n: 只读 ssh 命令放行,且远程已登记会话" bash -c "grep -q 'rc=0' <<<\"\$0\" && grep -q 'M tracked.txt' <<<\"\$0\" && grep -qF '$P' <<<\"\$0\"" "$o"
    o="$(run_ai "$E" "ssh robo 'cd $P && echo ros2 launch arm x.launch.py'")"
    check "$n: 真机命令 exit 126 且说明原因" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '真机安全规则' <<<\"\$0\"" "$o"
    o="$(run_ai "$E" "ssh robo 'cd $P && git checkout -- .'")"
    check "$n: git checkout 被拦,列出改动并标注 open 前已存在" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'M tracked.txt.*open 前已存在' <<<\"\$0\" && grep -q 'RC_CONFIRM=' <<<\"\$0\"" "$o"
    check "$n:   远程改动未被丢弃" bash -c "[[ \$(cat '$P/tracked.txt') == user-edit ]]"
done
o="$(run_ai "$CL" "ssh robo 'cd $P && git checkout -- .' 2>&1 | sed -nE 's/^ *RC_CONFIRM=([0-9a-f]+) .*/\1/p' | head -1 > $T/tok; RC_CONFIRM=\$(cat $T/tok) ssh robo 'cd $P && git checkout -- .'")"
run_ai "$CL" "ssh robo 'cd $P && echo x >> $T/sidefx && git checkout -- .' 2>&1 | sed -nE 's/^ *(RC_CONFIRM=[0-9a-f]+ .*)/\1/p' > $T/rerun; : > $T/sidefx; bash $T/rerun" >/dev/null 2>&1
check "提示中的重跑命令保留引号: 照抄执行时整段命令都交给 ssh(&& 后的部分不在本地执行)" bash -c "grep -qF 'robo cd $P && echo x >> $T/sidefx && git checkout -- .' '$STUB_LOG' && [[ \$(cat '$T/sidefx') == x && \$(cat '$P/tracked.txt') == base ]]"
echo user-edit > "$P/tracked.txt"
o="$(run_ai "$CL" "ssh robo 'cd $P && git checkout -- .' 2>&1 | sed -nE 's/^ *RC_CONFIRM=([0-9a-f]+) .*/\1/p' | head -1 > $T/tok; RC_CONFIRM=\$(cat $T/tok) ssh robo 'cd $P && git checkout -- .'")"
check "用户确认后带令牌重跑: 执行成功" bash -c "grep -q 'rc=0' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == base ]]" "$o"
echo user-edit2 > "$P/tracked.txt"
o="$(run_ai "$CL" "RC_CONFIRM=deadbeef0000 ssh robo 'cd $P && git reset --hard'")"
check "错误令牌被拒" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '令牌无效' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit2 ]]" "$o"
o="$(run_ai "$CL" "ssh robo 'cd $P && git checkout -- .' 2>&1 | sed -nE 's/^ *RC_CONFIRM=([0-9a-f]+) .*/\1/p' | head -1 > $T/tok; echo more >> $P/new.txt; RC_CONFIRM=\$(cat $T/tok) ssh robo 'cd $P && git checkout -- .'")"
check "确认后改动清单变化(他人新改动): 旧令牌失效" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '令牌无效' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit2 ]]" "$o"
mkdir -p "$REMOTE_AI_REMOTE_REG"; printf '%s\tcodex\tother-pc\t4242\n' "$P" > "$REMOTE_AI_REMOTE_REG/other-pc-codex-4242-1"
o="$(run_ai "$CL" "ssh robo 'cd $P && git stash'")"
check "远程有其他活跃 AI 会话: 拒绝且不给确认令牌" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'other-pc-codex-4242-1' <<<\"\$0\" && ! grep -q 'RC_CONFIRM=' <<<\"\$0\"" "$o"
touch -d '10 minutes ago' "$REMOTE_AI_REMOTE_REG/other-pc-codex-4242-1"
o="$(run_ai "$CL" "ssh robo 'cd $P && git stash'")"
check "心跳过期的会话被忽略,回到确认流程" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'RC_CONFIRM=' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "ssh robo 'cd $P && git stash list && git log --oneline -1'")"
check "git stash list 等只读命令放行" bash -c "grep -q 'rc=0' <<<\"\$0\"" "$o"
o="$(run_ai "$CX" "cd $M && git stash")"
check "挂载点内本地 git stash 被拦(sshfs 上本地 git 同样改远程)" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'M tracked.txt' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit2 ]]" "$o"
o="$(run_ai "$CX" "cd $M && git status --short >/dev/null")"
check "挂载点内本地只读 git 放行" bash -c "grep -q 'rc=0' <<<\"\$0\"" "$o"
mkdir -p "$T/elsewhere"; git -C "$T/elsewhere" init -q
o="$(run_ai "$CX" "cd $T/elsewhere && git stash list >/dev/null && git checkout -q -b x")"
check "挂载点外的本地 git 不受影响" bash -c "grep -q 'rc=0' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "clang-format --version >/dev/null 2>&1; ssh robo 'cd $P && find src -name *.cpp | xargs clang-format -i'")"
check "clang-format -i 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'clang-format' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "STUB_SSH_FAIL=1 ssh robo 'cd $P && git reset --hard'")"
check "查询远程改动失败时拒绝(fail closed)" bash -c "grep -q 'rc=126' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit2 ]]" "$o"
check "审计目录 700、审计日志 600(日志含命令与令牌)" bash -c "[[ \$(stat -c %a '$T/state/audit') == 700 && \$(stat -c %a '$T/state/audit/audit.log') == 600 ]]"
RC_GUARD_ENV=/nonexistent "$ROOT/lib/remote-guard.sh" ssh robo ls >/dev/null 2>&1; rc=$?
check "会话配置缺失时拒绝(fail closed)" test $rc -eq 126
sleep 2
check "会话结束后远程登记被注销" bash -c "! ls '$REMOTE_AI_REMOTE_REG' | grep -q -- '-claude-'"

echo "== 门禁加固: stdin 脚本"
# 被测危险命令都以 echo 开头;桩 ssh 在本机执行,门禁失效时也只会打印
cat > "$T/danger.sh" <<'X'
echo ros2 bag play cmd_bag
X
o="$(run_ai "$CL" "ssh robo bash -s <<'EOS'
echo ros2 launch arm x.launch.py
EOS")"
check "heredoc 经 stdin 传给远程 bash: 真机规则命中,126" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '真机安全规则' <<<\"\$0\"" "$o"
o="$(run_ai "$CX" "ssh robo < $T/danger.sh")"
check "无远程命令(登录 shell)读 stdin 脚本: 拦截 ros2 bag play" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'bag' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "ssh robo 'cd $P && python3 -' < $T/danger.sh")"
check "stdin 给解释器(python3 -): 同样检查" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "printf 'echo hello-from-stdin\n' | ssh robo bash -s")"
check "安全的 stdin 脚本原样转发并执行" bash -c "grep -q 'hello-from-stdin' <<<\"\$0\" && grep -q 'rc=0' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "echo 'ros2 launch x' | ssh robo 'cat > $T/data.txt'")"
check "stdin 是数据(远程命令不是解释器): 不检查内容,放行" bash -c "grep -q 'rc=0' <<<\"\$0\" && grep -q 'ros2 launch x' '$T/data.txt'" "$o"
o="$(RC_STDIN_MAX=16 run_ai "$CL" "printf 'echo 0123456789abcdef0123\n' | ssh robo bash -s")"
check "真机主机上 stdin 脚本超过上限无法检查: 拒绝" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '无法检查' <<<\"\$0\"" "$o"
o="$(RC_STDIN_TIMEOUT=1 run_ai "$CL" "sleep 4 | ssh robo bash -s")"
check "真机主机上 stdin 迟迟不结束(流式/交互): 超时后拒绝,不挂住" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '未结束' <<<\"\$0\"" "$o"
o="$(RC_STDIN_TIMEOUT=1 STUB_RUN='(echo "echo streamed-ok"; sleep 2) | ssh devbox bash -s; echo rc=$?' "$CL" open robo:a 2>&1)"
check "非真机主机上流式 stdin: 超时后改为流式转发,内容完整" bash -c "grep -q 'streamed-ok' <<<\"\$0\" && grep -q 'rc=0' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "head -c 64 /dev/zero | ssh robo bash -s")"
check "真机主机上 stdin 含二进制: 拒绝" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '二进制' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "ssh -o 'RemoteCommand=echo ros2 launch a b' robo")"
check "-o RemoteCommand 中的命令同样检查" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
o="$(STUB_G_REMOTECMD='echo ros2 launch a b' run_ai "$CL" "ssh -n -F $T/evil_cfg robo")"
check "-F/ssh_config 中的 RemoteCommand(ssh -G 解析)同样检查" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'ros2' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "ssh -o ConnectTimeout=3 -p 22 robo 'echo safe-with-opts'")"
check "带选项的普通命令正常放行" bash -c "grep -q 'safe-with-opts' <<<\"\$0\" && grep -q 'rc=0' <<<\"\$0\"" "$o"

t0=$(date +%s)
o="$(RC_STDIN_TIMEOUT=5 run_ai "$CL" "ssh robo 'cd $P && sh -c \"echo ok-nostdin\" && python3 -c pass 2>/dev/null; echo done-nostdin' < <(exec sleep 30 >/dev/null 2>&1)")"
check "命令带解释器但不从 stdin 读脚本(sh -c、python3 -c): 不等 stdin、不拒绝(回归)" bash -c "grep -q 'ok-nostdin' <<<\"\$0\" && grep -q 'rc=0' <<<\"\$0\" && (( \$(date +%s) - $t0 < 5 ))" "$o"
o="$(run_ai "$CL" "printf 'echo ros2 launch a b\n' | ssh robo 'bash -s -- arg1'")"
check "bash -s -- 参数 形式同样检查 stdin" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"

echo "== 门禁加固: 续行、引号与新增真机规则"
o="$(run_ai "$CL" "ssh robo 'echo ros2 \\
launch arm x.launch.py'")"
check "反斜杠续行拆开的 ros2 launch 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
o="$(run_ai "$CL" "ssh robo \"echo ros2 'launch' arm\"")"
check "引号拆开的 ros2 'launch' 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
for c in "echo ros2 bag play cmd_bag" "echo ros2 component load /cm pkg::Ctrl" "echo pkill -f controller_manager" \
         "echo kill 1234" "echo killall ros2" "echo x | echo tee /dev/ttyUSB0" "echo gpioset gpiochip0 3=1" \
         "echo echo 1 \\> /sys/class/gpio/export" "echo echo x \\> /dev/serial/by-id/usb-motor-if00" "echo echo x \\> /dev/ttyCH341USB0" "echo docker run --rm img" "echo docker compose up -d" "echo telinit 6" \
         "echo systemctl --user stop robot.service" "echo systemctl -H x restart ctrl" "echo service robot stop" \
         "echo docker compose -f robot.yml up -d" "echo docker --context jetson run img" "echo docker container start ctl" \
         "echo docker compose down" "echo docker stop ctl" "echo podman run img" "echo docker-compose -f a.yml up" \
         "echo ip l set can0 up type can bitrate 1000000" "echo ip -d link set can0 up" "echo ifconfig can0 up" "echo ifdown can0" \
         "echo i2cset -y 1 0x40 0x00 0x01" "echo devmem 0x1000 32 1" "echo pkexec bash" "echo doas ls" "echo su -c id" \
         "echo modprobe -r gs_usb" "echo nvpmodel -m 0" "echo picocom /dev/ttyUSB0" "echo cp cmd.bin /dev/ttyACM0" \
         "echo ros2 control reload_controller_libraries"; do
    o="$(run_ai "$CL" "ssh robo '$c'")"
    check "真机规则: $c" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
done
for c in "cat /sys/class/gpio/gpio3/value" "gpioget gpiochip0 3" "ros2 bag info x" "docker ps" "docker logs --tail 50 ctl" \
         "systemctl --user status robot.service" "ip link show can0" "ip -d -s link show" "nvpmodel -q" "i2cdetect -l" "lsmod" "sudoku_solver"; do
    o="$(run_ai "$CL" "ssh robo 'echo $c'")"
    check "只读命令放行: $c" bash -c "grep -q 'rc=0' <<<\"\$0\"" "$o"
done

echo "== 门禁加固: 整仓库写规则与本地 git 目标判断"
echo user-edit > "$P/tracked.txt"
for c in "git --no-pager reset --hard" "git -P checkout ." "git -c x.y=1 -C . rm -r --cached ." "git apply -R x.diff" "git read-tree -m -u HEAD" "git checkout-index -a -f"; do
    o="$(run_ai "$CL" "ssh robo 'cd $P && $c'")"
    check "整仓库写: $c 需要确认" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'RC_CONFIRM=' <<<\"\$0\"" "$o"
done
check "  远程改动未被动过" bash -c "[[ \$(cat '$P/tracked.txt') == user-edit ]]"
o="$(run_ai "$CX" "cd $T && git --git-dir=$M/.git --work-tree=$M checkout -- .")"
check "挂载点外用 --git-dir/--work-tree 指向挂载点: 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit ]]" "$o"
o="$(run_ai "$CX" "cd $T && GIT_DIR=$M/.git GIT_WORK_TREE=$M git checkout -- .")"
check "挂载点外用 GIT_DIR 环境变量指向挂载点: 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit ]]" "$o"
o="$(run_ai "$CX" "cd $M && git -c alias.co=checkout co -- .")"
check "挂载点内 git 别名(alias.co=checkout)展开后检查: 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit ]]" "$o"
o="$(run_ai "$CX" "cd $M && git -c 'alias.wipe=!git reset --hard' wipe")"
check "挂载点内 shell 别名(!git reset --hard): 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit ]]" "$o"
o="$(run_ai "$CX" "cd $M && git -P checkout -- .")"
check "挂载点内 git -P checkout: 被拦" bash -c "grep -q 'rc=126' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == user-edit ]]" "$o"

echo "== 门禁加固: 令牌与 git 状态"
touch -d '50 seconds ago' "$P/tracked.txt"
o="$(run_ai "$CL" "ssh robo 'cd $P && git checkout -- tracked.txt' 2>&1 | sed -nE 's/^ *RC_CONFIRM=([0-9a-f]+) .*/\\1/p' | head -1 > $T/tok; touch -d '130 seconds ago' $P/tracked.txt; RC_CONFIRM=\$(cat $T/tok) ssh robo 'cd $P && git checkout -- tracked.txt'")"
check "跨分钟(修改时间标签变化、内容不变)令牌仍有效(回归)" bash -c "grep -q 'rc=0' <<<\"\$0\" && [[ \$(cat '$P/tracked.txt') == base ]]" "$o"
echo user-edit > "$P/tracked.txt"
o="$(run_ai "$CL" "ssh robo 'cd $P && git checkout -- tracked.txt' 2>&1 | sed -nE 's/^ *RC_CONFIRM=([0-9a-f]+) .*/\\1/p' | head -1 > $T/tok; echo more >> $P/tracked.txt; RC_CONFIRM=\$(cat $T/tok) ssh robo 'cd $P && git checkout -- tracked.txt'")"
check "已修改文件内容再变化(status 行不变)时令牌失效" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '令牌无效' <<<\"\$0\" && grep -q more '$P/tracked.txt'" "$o"
cp "$P/.git/index" "$T/index.bak"; echo garbage > "$P/.git/index"
o="$(run_ai "$CL" "ssh robo 'cd $P && git stash'")"
check "git status 失败(索引损坏)时拒绝,不显示为干净" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '无法确认远程未提交改动' <<<\"\$0\" && ! grep -q 'RC_CONFIRM=' <<<\"\$0\" && ! grep -q '远程工作区干净' <<<\"\$0\"" "$o"
cp "$T/index.bak" "$P/.git/index"
mkdir -p "$REMOTE_AI_REMOTE_REG"
printf '%s\tcodex\t%s\t999998\tffffffffffffffffffffffffffffffff\n' "$P" "$(hostname -s)" > "$REMOTE_AI_REMOTE_REG/twin-codex-999998-1"
o="$(run_ai "$CL" "ssh robo 'cd $P && git stash'")"
check "主机名相同但 machine-id 不同的活跃会话: 视为其他 AI,拒绝(回归)" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q 'twin-codex-999998-1' <<<\"\$0\"" "$o"
rm -f "$REMOTE_AI_REMOTE_REG/twin-codex-999998-1"
check "审计日志写在 STATE_DIR/audit/,会话结束后保留" bash -c "grep -q 'deny-robot' '$T/state/audit/audit.log' && grep -q 'allow-confirmed' '$T/state/audit/audit.log'"

echo "== 门禁加固: ROBOT=no 会话访问真机主机"
cat > "$T/hosts/dev.conf" <<EOF
REMOTE_USER="u"; REMOTE_HOST="10.0.0.9"; SSH_ALIAS="devbox"; ROBOT="no"
PROJECTS=("x=$T/remote/proj_b")
EOF
STUB_KNOWN_HOSTS="robo devbox"; export STUB_KNOWN_HOSTS
o="$(STUB_RUN="ssh robo 'echo ros2 launch a b'; echo rc=\$?" "$CL" open dev:x 2>&1)"
check "ROBOT=no 会话 ssh 到真机主机(别名): 真机规则生效" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
o="$(STUB_RUN="ssh u@10.0.0.1 'echo ros2 launch a b'; echo rc=\$?" "$CX" open dev:x 2>&1)"
check "ROBOT=no 会话 ssh 到真机主机(user@地址): 真机规则生效" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
o="$(STUB_RUN="ssh -o HostName=10.0.0.1 somebox 'echo ros2 launch a b'; echo rc=\$?" "$CX" open dev:x 2>&1)"
check "ssh -o HostName=<真机地址> 改写目标: 真机规则生效(回归)" bash -c "grep -q 'rc=126' <<<\"\$0\"" "$o"
o="$(STUB_RUN="ssh devbox 'echo ros2 launch a b'; echo rc=\$?" "$CX" open dev:x 2>&1)"
check "ssh 到非真机主机: 不应用真机规则" bash -c "grep -q 'rc=0' <<<\"\$0\"" "$o"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=rel")\n' > "$T/hosts/broken.conf"
o="$(STUB_RUN="ssh devbox 'echo ros2 launch a b'; echo rc=\$?" "$CX" open dev:x 2>&1)"
check "有 conf 无法加载时: 真机规则对所有目标生效(fail closed)" bash -c "grep -q 'rc=126' <<<\"\$0\" && grep -q '无法确定哪些主机是真机' <<<\"\$0\"" "$o"
rm -f "$T/hosts/broken.conf" "$T/hosts/dev.conf"; STUB_KNOWN_HOSTS="robo"
"$CL" umount dev --force >/dev/null 2>&1

echo "== 门禁加固: ROBOT=yes 禁止经其他配置跳过权限"
printf 'REMOTE_USER=u\nREMOTE_HOST=10.0.0.7\nPROJECTS=("x=%s")\n' "$T/remote/proj_b" > "$T/hosts/nopw.conf"
out="$("$CL" open nopw 2>&1)"; rc=$?
check "没有免密别名的主机: open 拒绝并提示 setup-ssh,不启动" bash -c "[[ $rc -ne 0 ]] && grep -q 'setup-ssh' <<<\"\$0\" && ! grep -q LAUNCH <<<\"\$0\"" "$out"
rm -f "$T/hosts/nopw.conf"
for extra in 'AGY_EXTRA_ARGS="--dangerously-skip-permissions"' 'AGY_EXTRA_ARGS="--model x --mode auto"' 'AGY_EXTRA_ARGS="--mode=auto"' 'SANDBOX_MODE="danger-full-access"' \
             'AGY_EXTRA_ARGS="--settings /tmp/x.json"' 'AGY_EXTRA_ARGS="--yolo=true"'; do
    printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a")\n%s\n' "$extra" > "$T/hosts/byp.conf"
    out="$("$AG" status byp 2>&1)"; rc=$?
    check "ROBOT=yes 拒绝 $extra" bash -c "[[ $rc -ne 0 ]] && grep -q 'fail closed\|跳过权限' <<<\"\$0\"" "$out"
done
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a")\nROBOT="no"\nSANDBOX_MODE="danger-full-access"\nAGY_EXTRA_ARGS="--mode auto"\n' > "$T/hosts/byp.conf"
check "ROBOT=no 时允许这些配置" bash -c "'$AG' status byp >/dev/null 2>&1"
for extra in '--mode accept-edits' '--mode plan' '--model x'; do
    printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a")\nAGY_EXTRA_ARGS="%s"\n' "$extra" > "$T/hosts/byp.conf"
    check "ROBOT=yes 允许 AGY_EXTRA_ARGS=\"$extra\"" bash -c "'$AG' status byp >/dev/null 2>&1"
done
rm -f "$T/hosts/byp.conf"
"$CL" umount robo --force >/dev/null 2>&1

echo "== sessions 子命令"
REG="$REMOTE_AI_REMOTE_REG"; mkdir -p "$REG"; find "$REG" -type f -delete
me="$(hostname -s)"
sleep 300 & LIVE=$!                       # 本机活着的进程
MID="$(cat "$RC_MACHINE_ID_FILE")"
printf '%s\tclaude\t%s\t%s\t%s\n' "$T/remote/proj_a" "$me" "$LIVE" "$MID" > "$REG/$me-claude-$LIVE-1"
printf '%s\tcodex\tother-pc\t4242\n' "$T/remote/proj_b" > "$REG/other-pc-codex-4242-1"
printf '%s\tagy\tother-pc\t4343\n' "$T/remote/proj_a" > "$REG/other-pc-agy-4343-1"
touch -d '10 minutes ago' "$REG/other-pc-agy-4343-1"                  # 心跳过期
printf '%s\tclaude\t%s\t999999\t%s\n' "$T/remote/proj_a" "$me" "$MID" > "$REG/$me-claude-999999-1"   # 本机 pid 已不存在
# 主机名相同但 machine-id 不同: 另一台机器的会话,不能按本机 pid 判为已退出(回归)
printf '%s\tcodex\t%s\t999998\tffffffffffffffffffffffffffffffff\n' "$T/remote/proj_a" "$me" > "$REG/$me-twin-codex-999998-1"
printf '/elsewhere\tcodex\tother-pc\t11\n' > "$REG/other-pc-codex-11-1"   # 不属于已配置项目
printf 'garbage-no-tabs\n' > "$REG/bad-entry"; touch -d '10 minutes ago' "$REG/bad-entry"
out="$("$CL" sessions robo 2>&1)"; rc=$?
check "sessions 成功并列出活跃会话(项目/工具/本地主机/pid/心跳)" bash -c "[[ $rc -eq 0 ]] && grep -E '活跃 +robo:a +claude +$me +$LIVE +[0-9]+s' <<<\"\$0\" >/dev/null && grep -E '活跃 +robo:b +codex +other-pc +4242' <<<\"\$0\" >/dev/null" "$out"
check "  心跳过期标为过期" bash -c "grep -E '过期 +robo:a +agy +other-pc +4343' <<<\"\$0\" >/dev/null" "$out"
check "  本机 pid 不存在标为已退出" bash -c "grep -E '已退出 +robo:a +claude +$me +999999' <<<\"\$0\" >/dev/null" "$out"
check "  未配置目录显示远程路径" bash -c "grep -E '活跃 +/elsewhere +codex' <<<\"\$0\" >/dev/null" "$out"
check "  格式异常的登记单独标出" bash -c "grep -q '格式异常.*bad-entry' <<<\"\$0\"" "$out"
check "  主机名相同的另一台机器的会话仍为活跃" bash -c "grep -E '活跃 +robo:a +codex +$me +999998' <<<\"\$0\" >/dev/null" "$out"
check "  不带 --prune 不删除任何登记" test "$(ls "$REG" | wc -l)" -eq 7
check "  提示可用 --prune 清理" bash -c "grep -q -- '--prune' <<<\"\$0\"" "$out"
out="$("$CL" sessions robo --prune 2>&1)"; rc=$?
check "--prune 删除过期、已退出和过期的异常登记" bash -c "[[ $rc -eq 0 && ! -e '$REG/other-pc-agy-4343-1' && ! -e '$REG/$me-claude-999999-1' && ! -e '$REG/bad-entry' ]]"
check "--prune 保留活跃会话(含同名主机的会话)" bash -c "[[ -e '$REG/$me-claude-$LIVE-1' && -e '$REG/other-pc-codex-4242-1' && -e '$REG/other-pc-codex-11-1' && -e '$REG/$me-twin-codex-999998-1' ]]"
check "--prune 报告清理数量" bash -c "grep -q '已清理 3 条' <<<\"\$0\"" "$out"
printf '%s\tcodex\tother-pc\t5\n' "$T/remote/proj_a" > "$REG/other-pc-codex-5-1"; touch -d '10 minutes ago' "$REG/other-pc-codex-5-1"
# 竞态: 查询后、删除前心跳刷新 -> 远程删除前重新检查,不误删
out="$(STUB_SSH_PRE='touch "'"$REG"'/other-pc-codex-5-1"' "$CL" sessions robo --prune 2>&1)"
check "--prune 删除前在远程复查心跳: 期间刚刷新的会话不删" test -e "$REG/other-pc-codex-5-1"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
find "$REG" -type f -delete
out="$("$CL" sessions robo 2>&1)"
check "无登记时提示没有会话" bash -c "grep -q '没有登记的 AI 会话' <<<\"\$0\"" "$out"
STUB_SSH_FAIL=1 "$CL" sessions robo >/dev/null 2>&1; rc=$?
check "ssh 失败时非 0 退出" test $rc -ne 0
check "sessions 拒绝未知参数" bash -c "! '$CL' sessions robo --bogus >/dev/null 2>&1"

echo "== open 透传参数(恢复会话)"
out="$("$CL" open robo:a -- --continue 2>&1)"
check "open -- --continue 透传给 CLI,且仍带门禁与开发说明" bash -c "grep -q 'LAUNCH claude .*--append-system-prompt-file .* --continue' <<<\"\$0\"" "$out"
out="$("$CL" open robo:a -- --resume abc-123 2>&1)"
check "open -- --resume <id> 透传" bash -c "grep -q -- '--resume abc-123' <<<\"\$0\"" "$out"
for bad in --dangerously-skip-permissions --allow-dangerously-skip-permissions bypassPermissions; do
    out="$("$CL" open robo:a -- --permission-mode $bad 2>&1)"; rc=$?
    check "拒绝经 -- 透传跳过权限参数: $bad" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
done
out="$("$AG" open robo:a -- --mode auto 2>&1)"; rc=$?
check "拒绝经 -- 透传 agy 的 --mode auto" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
out="$("$AG" open robo:a -- --mode plan 2>&1)"
check "  --mode plan 正常透传" bash -c "grep -q 'LAUNCH agy.*--mode plan' <<<\"\$0\"" "$out"
for args in "$CL|--bare" "$CL|--safe-mode" "$CL|--permission-mode auto" "$CL|--permission-mode=auto" "$CL|--allowedTools Bash" "$CL|--allowed-tools=Bash" \
            "$CX|-a never" "$CX|-anever" "$CX|--ask-for-approval=never" "$CX|--approve-for-me" "$CX|--not-so-yolo" "$CX|--full-auto" \
            "$CX|-c approval_policy=never" "$CX|-capproval_policy=never" "$CX|--config sandbox_mode=danger-full-access" "$CX|-c=developer_instructions=x" \
            "$CX|-s danger-full-access" "$CX|-sdanger-full-access" "$CX|-p myprofile" "$CX|-pmyprofile" \
            "$CX|--dangerously-bypass-hook-trust" "$AG|--yolo=true" "$AG|--settings {}" "$AG|-settings /tmp/x.json" "$AG|-mode auto" "$AG|-mode=auto"; do
    e="${args%%|*}" a="${args#*|}"
    out="$("$e" open robo:a -- $a 2>&1)"; rc=$?
    check "拒绝经 -- 透传削弱门禁/权限的参数: $(basename "$e") $a" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
done
out="$("$CX" open robo:a -- resume --last 2>&1)"
check "  codex resume --last 正常透传" bash -c "grep -q 'LAUNCH codex.*resume --last' <<<\"\$0\"" "$out"
out="$("$CL" open robo:a -- -c 2>&1)"
check "  claude -c(--continue 缩写)正常透传" bash -c "grep -q 'LAUNCH claude.* -c' <<<\"\$0\"" "$out"
out="$("$CL" open robo:a -- --permission-mode plan 2>&1)"
check "  claude --permission-mode plan 正常透传" bash -c "grep -q 'LAUNCH claude.*--permission-mode plan' <<<\"\$0\"" "$out"
for args in "$CL|--permission-mode acceptEdits" "$CL|--permission-mode=dontAsk" "$AG|--mode=auto" "$AG|--mode accept-edits --mode auto"; do
    e="${args%%|*}" a="${args#*|}"
    out="$("$e" open robo:a -- $a 2>&1)"; rc=$?
    check "ROBOT=yes 拒绝透传弱于人工确认的模式: $(basename "$e") $a" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
done
for args in "$CL|--permission-mode manual" "$AG|--mode accept-edits" "$AG|--mode=plan"; do
    e="${args%%|*}" a="${args#*|}"
    out="$("$e" open robo:a -- $a 2>&1)"
    check "  ROBOT=yes 允许透传: $(basename "$e") $a" bash -c "grep -q 'LAUNCH' <<<\"\$0\"" "$out"
done
sed -i 's/^REMOTE_USER/ROBOT="no"; REMOTE_USER/' "$T/hosts/robo.conf"
for args in "$CL|--permission-mode auto" "$AG|--mode auto" "$CX|--approve-for-me"; do
    e="${args%%|*}" a="${args#*|}"
    out="$("$e" open robo:a -- $a 2>&1)"
    check "ROBOT=no 允许透传自动模式: $(basename "$e") $a" bash -c "grep -q 'LAUNCH' <<<\"\$0\"" "$out"
done
for args in "$CL|--bare" "$CL|--allowedTools Bash" "$CX|-a never" "$CL|--dangerously-skip-permissions"; do
    e="${args%%|*}" a="${args#*|}"
    out="$("$e" open robo:a -- $a 2>&1)"; rc=$?
    check "  ROBOT=no 仍拒绝削弱门禁/跳过权限的透传: $(basename "$e") $a" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
done
sed -i 's/^ROBOT="no"; //' "$T/hosts/robo.conf"
out="$("$CL" open robo:a --continue 2>&1)"; rc=$?
check "未放在 -- 之后的未知参数仍被拒绝" bash -c "[[ $rc -ne 0 ]] && grep -q -- '放在 -- 之后' <<<\"\$0\"" "$out"
"$CL" umount robo --force >/dev/null 2>&1

echo "== tools/backup-ai-logs.sh"
B="$ROOT/tools/backup-ai-logs.sh"; H="$T/bk"
mkdir -p "$H/claude/projects/p1" "$H/codex/sessions/2026/11/28" "$H/agy/conversations" "$H/agy/brain/c1/.system_generated/logs" "$H/cfg"
echo '{"prompt":"hi"}' > "$H/claude/projects/p1/s1.jsonl"
echo '{"r":1}' > "$H/codex/sessions/2026/11/28/rollout-1.jsonl"; echo '{"p":1}' > "$H/codex/history.jsonl"
echo '{"type":"USER_INPUT"}' > "$H/agy/brain/c1/.system_generated/logs/transcript.jsonl"
python3 -I -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('create table m(t)'); c.execute(\"insert into m values('agy-msg')\"); c.commit()" "$H/agy/conversations/c1.db"
python3 -I -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('create table s(k)'); c.execute(\"insert into s values('sum-ok')\"); c.commit()" "$H/agy/conversation_summaries.db"
bk() { AI_LOGS_DIR="$H/out" CLAUDE_CONFIG_DIR="$H/claude" CODEX_HOME="$H/codex" AGY_DIR="$H/agy" XDG_CONFIG_HOME="$H/cfg" "$B" "$@"; }
bk --dry-run >/dev/null 2>&1
check "--dry-run 不复制" test ! -e "$H/out/raw/claude/projects/p1/s1.jsonl"
out="$(bk 2>&1)"; rc=$?
check "备份三个工具的记录(含 agy SQLite、summaries 与 brain 快照)" bash -c "[[ $rc -eq 0 && -f '$H/out/raw/claude/projects/p1/s1.jsonl' && -f '$H/out/raw/codex/sessions/2026/11/28/rollout-1.jsonl' && -f '$H/out/raw/codex/history.jsonl' && -f '$H/out/raw/agy/brain/c1/.system_generated/logs/transcript.jsonl' ]] && python3 -I -c \"import sqlite3,sys; assert sqlite3.connect(sys.argv[1]).execute('select t from m').fetchone()[0]=='agy-msg'; assert sqlite3.connect(sys.argv[2]).execute('select k from s').fetchone()[0]=='sum-ok'\" '$H/out/raw/agy/conversations/c1.db' '$H/out/raw/agy/conversation_summaries.db'"
check "  备份目录权限 700" bash -c "[[ \$(stat -c %a '$H/out') == 700 ]]"
# 回归: 残留损坏 .tmp 自动清理恢复; 单个损坏 .db 告警但不中断其余来源备份
printf 'corrupt-tmp' > "$H/out/raw/agy/conversation_summaries.db.tmp"
touch "$H/agy/conversation_summaries.db"
bk >/dev/null 2>&1; rc=$?
check "残留损坏 .tmp 自动清理且 SQLite 备份成功(回归)" bash -c "[[ $rc -eq 0 && ! -e '$H/out/raw/agy/conversation_summaries.db.tmp' ]]"
printf 'not-sqlite' > "$H/agy/conversations/bad.db"
echo '{"type":"USER_INPUT","extra":1}' > "$H/agy/brain/c1/.system_generated/logs/extra.jsonl"
out="$(bk 2>&1)"; rc=$?
check "单个损坏 SQLite 告警非 0 退出但仍继续备份后续 brain/(回归)" bash -c "[[ $rc -ne 0 && -f '$H/out/raw/agy/brain/c1/.system_generated/logs/extra.jsonl' ]] && grep -q 'SQLite 备份失败' <<<\"\$0\"" "$out"
rm -f "$H/agy/conversations/bad.db"
rm "$H/claude/projects/p1/s1.jsonl"; echo '{"prompt":"new"}' > "$H/claude/projects/p1/s2.jsonl"
bk >/dev/null 2>&1
check "源端被清理(如 Claude 30 天清理)的会话在备份中保留,新会话增量加入" bash -c "[[ -f '$H/out/raw/claude/projects/p1/s1.jsonl' && -f '$H/out/raw/claude/projects/p1/s2.jsonl' ]]"
mkdir -p "$T/rsync24"; REAL_RSYNC2="$(PATH="${PATH#"$T/bin:"}" command -v rsync)"
printf '#!/usr/bin/env bash\n[[ "$*" == *claude/projects* ]] && exit 24\nexec %q "$@"\n' "$REAL_RSYNC2" > "$T/rsync24/rsync"; chmod +x "$T/rsync24/rsync"
echo '{"r":2}' > "$H/codex/sessions/2026/11/28/rollout-2.jsonl"
out="$(PATH="$T/rsync24:$PATH" bk 2>&1)"; rc=$?
check "rsync 部分传输(24,源文件在复制中消失)不中止: 后续来源照常备份" bash -c "[[ $rc -eq 0 && -f '$H/out/raw/codex/sessions/2026/11/28/rollout-2.jsonl' ]]" "$out"
printf '#!/usr/bin/env bash\n[[ "$*" == *claude/projects* ]] && exit 23\nexec %q "$@"\n' "$REAL_RSYNC2" > "$T/rsync24/rsync"
echo '{"r":3}' > "$H/codex/sessions/2026/11/28/rollout-3.jsonl"
out="$(PATH="$T/rsync24:$PATH" bk 2>&1)"; rc=$?
check "  其他 rsync 错误: 继续备份其余来源,最终非 0 退出并报告" bash -c "[[ $rc -ne 0 && -f '$H/out/raw/codex/sessions/2026/11/28/rollout-3.jsonl' ]] && grep -q 'rc=23' <<<\"\$0\"" "$out"
cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$STUB_LOG"
EOF
chmod +x "$T/bin/systemctl"
bk --install-timer >/dev/null 2>&1
check "--install-timer 生成 service/timer 并 enable(每天、错过补跑)" bash -c "grep -q 'OnCalendar=daily' '$H/cfg/systemd/user/ai-logs-backup.timer' && grep -q 'Persistent=true' '$H/cfg/systemd/user/ai-logs-backup.timer' && grep -q 'ExecStart=$B' '$H/cfg/systemd/user/ai-logs-backup.service' && grep -q 'enable --now ai-logs-backup.timer' '$STUB_LOG'"
bk --remove-timer >/dev/null 2>&1
check "--remove-timer 删除单元文件,保留备份" bash -c "[[ ! -e '$H/cfg/systemd/user/ai-logs-backup.timer' && -f '$H/out/raw/claude/projects/p1/s1.jsonl' ]]"
rm -f "$T/bin/systemctl"

echo "== tools/ai-history.sh"
AH="$ROOT/tools/ai-history.sh"; Hh="$T/hist"
mkdir -p "$Hh/claude/projects/-mnt-robo-a" "$Hh/codex/sessions/2026/11/28" "$Hh/agy"
printf '%s\n' '{"type":"user","cwd":"'"$T/mnt/robo/a"'","message":{"role":"user","content":"<command-name>/clear</command-name>"}}' \
    '{"type":"user","cwd":"'"$T/mnt/robo/a"'","message":{"role":"user","content":"修复头部随动的抖动问题"}}' \
    '{"type":"assistant","message":{"content":[{"type":"text","text":"已定位 needle-x"}]}}' > "$Hh/claude/projects/-mnt-robo-a/sid-111.jsonl"
printf '%s\n' '{"type":"user","cwd":"'"$T/mnt/robo/a/"'","message":{"role":"user","content":[{"type":"text","text":"数组内容块首条提问"}]}}' > "$Hh/claude/projects/-mnt-robo-a/sid-arr.jsonl"
printf '%s\n' '{"type":"session_meta","payload":{"id":"cx-222","cwd":"/tmp/elsewhere"}}' \
    '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions"}]}}' \
    '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"给 IMU 驱动加单测"}]}}' > "$Hh/codex/sessions/2026/11/28/rollout-x.jsonl"
# >128KB Codex rollout 文件,回归验证 -k 不会因 pipefail+SIGPIPE(141) 误丢匹配对话
{
    printf '%s\n' '{"type":"session_meta","payload":{"id":"cx-big","cwd":"/tmp/big"}}'
    printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"大文件检索 big-needle-77"}]}}'
    python3 -I -c 'print("{\"pad\":\"" + "x"*2000 + "\"}\n" * 80)'
} > "$Hh/codex/sessions/2026/11/28/rollout-big.jsonl"
printf '%s\n' '{"display":"/model","timestamp":1795612954190,"workspace":"/w","conversationId":"ag-333"}' \
    '{"display":"/plan 重构标定流程","timestamp":1795612960000,"workspace":"/w","conversationId":"ag-333"}' \
    '{"display":"第一行\n第二行\t含制表符\n第三行\n第四行","timestamp":1795612980000,"workspace":"/w2","conversationId":"ag-ml1"}' \
    '{"display":"单行对话二","timestamp":1795612950000,"workspace":"","conversationId":"ag-ml2"}' \
    '{"display":"空白ID应跳过","timestamp":1795612990000,"workspace":"/bad","conversationId":"   "}' > "$Hh/agy/history.jsonl"
mkdir -p "$Hh/codex/archived_sessions/2026/11/20"
printf '%s\n' '{"type":"session_meta","payload":{"id":"cx-arch","cwd":"/tmp/arch"}}' \
    '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"   归档会话测试   "}]}}' > "$Hh/codex/archived_sessions/2026/11/20/rollout-arch.jsonl"
python3 -I - "$Hh/agy/conversation_summaries.db" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("""CREATE TABLE conversation_summaries (
    conversation_id text PRIMARY KEY, title text, preview text,
    last_modified_time text, workspace_uris text,
    nesting_depth integer, parent_conversation_id text, step_count integer
)""")
con.execute("""CREATE TABLE conversations_fts (
    conversation_id text, title text, user_body text, agent_body text
)""")
con.execute("INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?,?,?)", (
    "ag-db-only", "数据库独有标题", "仅存于DB的根会话预览",
    "2026-11-20 10:00:00+00:00", '["file:///tmp/dbws"]', 0, "", 5
))
con.execute("INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?,?,?)", (
    "ag-sub-ignore", "子代理", "应被过滤",
    "2026-11-29 10:00:00+00:00", '["file:///tmp/dbws"]', 1, "ag-db-only", 3
))
con.execute("INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?,?,?)", (
    "ag-empty-zero", "", "",
    "0001-01-01 00:00:00+00:00", '[]', 0, "", 0
))
con.execute("INSERT INTO conversations_fts VALUES (?,?,?,?)", (
    "ag-db-only", "数据库独有标题", "用户问句", "回复里含 fts-needle-99"
))
con.commit(); con.close()
PY
ah() { CLAUDE_CONFIG_DIR="$Hh/claude" CODEX_HOME="$Hh/codex" AGY_DIR="$Hh/agy" REMOTE_AI_MOUNT_BASE="$T/mnt" "$AH" "$@"; }
out="$(ah 2>&1)"
check "列出三个工具的对话: ID、目录、首条真实提示(跳过 /clear、AGENTS 注入、裸命令)" bash -c "grep -q 'sid-111' <<<\"\$0\" && grep -q '修复头部随动的抖动问题' <<<\"\$0\" && grep -q 'cx-222' <<<\"\$0\" && grep -q '给 IMU 驱动加单测' <<<\"\$0\" && grep -q 'ag-333' <<<\"\$0\" && grep -q '/plan 重构标定流程' <<<\"\$0\" && ! grep -q 'AGENTS.md instructions' <<<\"\$0\"" "$out"
check "  挂载点下的对话给出经本工具恢复的命令" bash -c "grep -q 'bin/ai_remote claude open robo:a -- --resume sid-111' <<<\"\$0\"" "$out"
check "  claude 支持数组内容块且尾斜杠挂载目录仍能识别为 ai_remote(回归)" bash -c "grep -q '数组内容块首条提问' <<<\"\$0\" && grep -q 'bin/ai_remote claude open robo:a -- --resume sid-arr' <<<\"\$0\"" "$out"
check "  其他目录给出 cd + 原生恢复命令" bash -c "grep -q 'cd /tmp/elsewhere && codex resume cx-222' <<<\"\$0\"" "$out"
check "  codex 同时检索 archived_sessions 且裁剪首尾空白" bash -c "grep -q 'cx-arch' <<<\"\$0\" && grep -q '归档会话测试' <<<\"\$0\"" "$out"
out_cxb="$(ah codex -k big-needle-77 2>&1)"
check "  codex -k 在 >128KB 大文件上不因 SIGPIPE 漏匹配(回归)" bash -c "grep -q 'cx-big' <<<\"\$0\"" "$out_cxb"
out_agy2="$(ah agy -n 3 2>&1)"
check "agy: 多行提示词不拆行、空白 ID 跳过、缺 workspace 不输出 cd \\?(回归)" bash -c "grep -q 'ag-ml1' <<<\"\$0\" && grep -q '第一行 第二行 含制表符 第三行 第四行' <<<\"\$0\" && grep -q 'ag-333' <<<\"\$0\" && grep -q 'ag-ml2' <<<\"\$0\" && grep -q 'cd \. && agy -r ag-ml2' <<<\"\$0\" && ! grep -q 'cd \\\\?' <<<\"\$0\" && ! grep -q \"cd ''\" <<<\"\$0\" && ! grep -q '/bad' <<<\"\$0\"" "$out_agy2"
out_agy_all="$(ah agy -n 10 2>&1)"
check "agy: 融合 conversation_summaries.db(补回未进 history.jsonl 的主对话,排除子代理与空会话)" bash -c "grep -q 'ag-db-only' <<<\"\$0\" && grep -q '/tmp/dbws' <<<\"\$0\" && ! grep -q 'ag-sub-ignore' <<<\"\$0\" && ! grep -q 'ag-empty-zero' <<<\"\$0\"" "$out_agy_all"
out_agy_kw="$(ah agy -k fts-needle-99 2>&1)"
check "agy: -k 支持检索 conversation_summaries.db 中的回复正文" bash -c "grep -q 'ag-db-only' <<<\"\$0\" && ! grep -q 'ag-333' <<<\"\$0\"" "$out_agy_kw"
cp "$Hh/agy/history.jsonl" "$T/agy-hist.bak"
printf '%s\n' '{"timestamp":1795612970000,"workspace":"/w","conversationId":"ag-444"}' '{"display":"trunc' >> "$Hh/agy/history.jsonl"
out="$(ah agy 2>&1)"
check "agy: 缺 display 的记录与被截断的末行不影响其他对话列出" bash -c "grep -q 'ag-333' <<<\"\$0\"" "$out"
mv "$T/agy-hist.bak" "$Hh/agy/history.jsonl"
check "-n 非数字被拒" bash -c "! '$AH' -n 'a[\$(touch $T/pwned)]' >/dev/null 2>&1 && [[ ! -e '$T/pwned' ]]"
out="$(ah claude -k needle-x 2>&1)"
check "-k 按内容(含 AI 回复)查找" bash -c "grep -q 'sid-111' <<<\"\$0\"" "$out"
out="$(ah claude -k no-such-word 2>&1)"
check "  无匹配时提示" bash -c "grep -q '没有匹配的对话' <<<\"\$0\"" "$out"

echo "== config_hub/scripts/statusline.sh & title.sh"
SL="$ROOT/config_hub/scripts/statusline.sh"
TL="$ROOT/config_hub/scripts/title.sh"
sl() { HOME="$T/slhome" REMOTE_AI_HOSTS_DIR="$T/hosts" REMOTE_AI_STATUSLINE_NO_SSH=1 "$SL" <<<"$1" 2>&1; }
tl() { "$TL" <<<"$1" 2>&1; }
mkdir -p "$T/slhome/remote/slrobo/a" "$T/slhome/remote/devh/x" "$T/slhome/wt/.git"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\n' > "$T/hosts/slrobo.conf"
echo "ref: refs/heads/feat/x" > "$T/slhome/wt/.git/HEAD"
o="$(sl '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":42},"workspace":{"current_dir":"'"$T/slhome/wt"'"}}')"
check "缺 mode 字段时其余字段不错位(回归: tab 是 IFS 空白会被合并)" bash -c "[[ \"\$0\" == 'Opus | CTX:42% | MAIN:feat/x' ]]" "$o"
o="$(sl '{"model":"gemini-x","cwd":"'"$T/slhome/wt"'"}')"
check "model 为字符串时正常显示" bash -c "[[ \"\$0\" == 'gemini-x | MAIN:feat/x' ]]" "$o"
o="$(sl '{"cwd":"'"$T/slhome/remote/slrobo/a"'"}')"
check "conf 未写 ROBOT(默认 yes)显示真机标记" bash -c "grep -qF '[ROBOT:slrobo|GUARD]' <<<\"\$0\"" "$o"
printf 'REMOTE_USER=u\n# ROBOT="no"\nROBOT="yes"\n# ROBOT_APPROVAL="guarded-auto"\nROBOT_APPROVAL="strict"\n' > "$T/hosts/slrobo.conf"
o="$(sl '{"product":"antigravity","agent_state":"working","ctx":0,"context_window":{"used_percentage":"08"},"terminal_width":"080","subagents":["bad"],"cwd":"'"$T/slhome/remote/slrobo/a"'"}')"
check "statusline: 注释行不误报 SSHFS/AUTO,非对象 subagents 与前导零 08/080 不崩溃(回归)" bash -c "grep -qF '[THINK]' <<<\"\$0\" && grep -qF 'ROBOT:slrobo' <<<\"\$0\" && grep -qF 'STRICT' <<<\"\$0\" && ! grep -qF 'AUTO' <<<\"\$0\" && ! grep -qF 'SSHFS' <<<\"\$0\"" "$o"
printf 'REMOTE_USER=u\nROBOT="yes"\nROBOT_APPROVAL="guarded-auto"\n' > "$T/hosts/slrobo.conf"
o="$(sl '{"product":"antigravity","agent_state":"working","cwd":"'"$T/slhome/remote/slrobo/a"'"}')"
check "agy product 模式下输出纯 ASCII 动态状态与 GUARD-AUTO 标记" bash -c "grep -qF '[THINK]' <<<\"\$0\" && grep -qF 'ROBOT:slrobo' <<<\"\$0\" && grep -qF 'AUTO' <<<\"\$0\"" "$o"
o="$(cd /tmp && timeout 2 env HOME="$T/slhome" REMOTE_AI_HOSTS_DIR="$T/hosts" REMOTE_AI_STATUSLINE_NO_SSH=1 "$SL" <<<'{"product":"antigravity","cwd":"."}' 2>&1)"; rc=$?
check "statusline: 相对路径 cwd='.' 在非 git 目录不死循环(P0 回归)" bash -c "[[ $rc -eq 0 ]] && grep -qF '[READY]' <<<\"\$0\"" "$o"
printf 'ROBOT="no"; REMOTE_USER=u\n' > "$T/hosts/devh.conf"
o="$(sl '{"cwd":"'"$T/slhome/remote/devh/x"'"}')"
check "  显式 ROBOT=no 显示 SSHFS" bash -c "grep -qF '[SSHFS:devh]' <<<\"\$0\"" "$o"
rm -f "$T/hosts/devh.conf" "$T/hosts/slrobo.conf"
o="$(sl '{"cwd":"'"$T/slhome/remote/nohost/x"'"}')"
check "  找不到 conf 时按真机显示(fail closed)" bash -c "grep -qF '[ROBOT:nohost|GUARD]' <<<\"\$0\"" "$o"
o="$(tl '{"agent_state":"tool_use","cwd":"/tmp/any_repo_worktree_nav_fix"}')"
check "title.sh 通用剥离 *_worktree_* 前缀且输出纯 ASCII 状态" bash -c "[[ \"\$0\" == '[TOOL] nav_fix - agy' ]]" "$o"
o="$(tl '{"tool_confirmation_pending":true,"cwd":"/tmp/demo_proj"}')"
check "title.sh 待确认态优先显示 [!CONFIRM!]" bash -c "[[ \"\$0\" == '[!CONFIRM!] demo_proj - agy' ]]" "$o"
o="$(tl '{"agent_state":"initializing","cwd":"--help"}')"
check "title.sh 选项式 cwd(--help) 与 initializing 状态安全处理(回归)" bash -c "[[ \"\$0\" == '[INIT] --help - agy' ]]" "$o"
o="$(tl '{"cwd":"/"}')"
check "title.sh 根路径回退 workspace(回归)" bash -c "[[ \"\$0\" == '[READY] workspace - agy' ]]" "$o"

echo "== guard-bash.sh"
G="$ROOT/lib/guard-bash.sh" R="$ROOT/lib/robot-deny.regex"
j() { jq -cn --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}'; }
blocked() { j "$1" | "$G" "$R" >/dev/null 2>&1; [[ $? -eq 2 ]]; }
allowed() { j "$1" | "$G" "$R" >/dev/null 2>&1; }
for c in $'ssh robo "ros2 \\\nlaunch arm x.launch.py"' \
         "ssh robo \"ros2 'launch' arm\"" \
         'ssh robo bash -s <<EOF'$'\n''ros2 bag play cmd'$'\n''EOF' \
         'ssh robo "pkill -f controller_manager"' \
         'ssh robo "echo 1 | tee /dev/ttyUSB0"' \
         'ssh robo "gpioset gpiochip0 3=1"' \
         'ssh robo "docker compose up -d"' \
         'ssh robo "cd /w && ros2 launch arm bringup.launch.py"' \
         'ssh robo "ros2 topic pub /cmd_vel geometry_msgs/msg/Twist {}"' \
         'ssh robo "ros2 service call /enable std_srvs/srv/Trigger"' \
         'ssh robo "ros2 param set /ctrl kp 10"' \
         'ssh robo "cansend can0 123#00"' \
         'ssh robo "sudo ip link set can0 up"' \
         'ssh robo "systemctl restart robot.service"' \
         'ssh robo reboot'; do
    check "拦截: $c" blocked "$c"
done
for c in 'ssh robo "cd /w && colcon build --packages-select arm"' \
         'ssh robo "ros2 topic echo /joint_states --once"' \
         'ssh robo "ros2 node list"' \
         'ssh robo "cd /w && colcon test && colcon test-result"' \
         'ssh robo "systemctl status robot.service"' \
         'grep -rn launch src/'; do
    check "放行: $c" allowed "$c"
done
check "规则文件缺失时阻止(fail closed)" bash -c "j() { :; }; echo '{\"tool_input\":{\"command\":\"ls\"}}' | '$G' /nonexistent >/dev/null 2>&1; [[ \$? -eq 2 ]]"
check "非法 JSON 时阻止" bash -c "echo 'not json' | '$G' '$R' >/dev/null 2>&1; [[ \$? -eq 2 ]]"
printf '(unclosed\n' > "$T/badre"
check "非法正则时阻止" bash -c "echo '{\"tool_input\":{\"command\":\"ls\"}}' | '$G' '$T/badre' >/dev/null 2>&1; [[ \$? -eq 2 ]]"
o="$(j 'ssh robo "git push origin main"' | "$G" "$R" --ask-high-risk 2>&1)"; rc=$?
check "guard-bash --ask-high-risk: git push 返回 permissionDecision=ask(回归)" bash -c "[[ $rc -eq 0 ]] && jq -e '.hookSpecificOutput.permissionDecision == \"ask\"' <<<\"\$0\" >/dev/null" "$o"
o="$(j 'rm -rf /tmp/foo' | "$G" "$R" --ask-high-risk 2>&1)"; rc=$?
check "guard-bash --ask-high-risk: rm -rf 返回 permissionDecision=ask" bash -c "[[ $rc -eq 0 ]] && jq -e '.hookSpecificOutput.permissionDecision == \"ask\"' <<<\"\$0\" >/dev/null" "$o"
o="$(j 'ssh robo "cd /w && colcon build"' | "$G" "$R" --ask-high-risk 2>&1)"; rc=$?
check "guard-bash --ask-high-risk: 常规编译命令静默放行" bash -c "[[ $rc -eq 0 && -z \"\$0\" ]]" "$o"

echo "== settings 生成失败时 fail closed(回归)"
mkdir -p "$T/badjq"; printf '#!/usr/bin/env bash\nexit 1\n' > "$T/badjq/jq"; chmod +x "$T/badjq/jq"
sed -i 's/^ROBOT="no"; //' "$T/hosts/robo.conf"
out="$(PATH="$T/badjq:$PATH" "$CL" open robo:a 2>&1)"; rc=$?
check "jq 失败时拒绝启动(不会无门禁启动)" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
"$CL" umount robo --force >/dev/null 2>&1

echo "== sync 模式: 配置"
mkdir -p "$T/remote/sync_r/sub" "$T/remote/sync_r/build" "$T/remote/sync_r/.git"
echo v1 > "$T/remote/sync_r/a.txt"; echo b > "$T/remote/sync_r/sub/b.txt"
echo obj > "$T/remote/sync_r/build/obj"; echo ref > "$T/remote/sync_r/.git/HEAD"
echo remote-instr > "$T/remote/sync_r/CLAUDE.local.md"
cat > "$T/hosts/syn.conf" <<EOF
REMOTE_USER="u"; REMOTE_HOST="h"; SSH_ALIAS="robo"
PROJECTS=("s=$T/remote/sync_r" "m=$T/remote/proj_b")
PROJECT_MODES=([s]=sync)
EOF
check "list 标出 sync 且本地为空" bash -c "'$CL' list | grep 'syn:s' | grep -q '本地为空'"
check "sshfs 项目不受影响" bash -c "'$CL' list | grep 'syn:m' | grep -q '未挂载'"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a")\nPROJECT_MODES=([y]=sync)\n' > "$T/hosts/bad5.conf"
check "PROJECT_MODES 指向不存在项目被拒" bash -c "! '$CL' status bad5 >/dev/null 2>&1"
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/a")\nMODE=nfs\n' > "$T/hosts/bad6.conf"
check "非法 MODE 被拒" bash -c "! '$CL' status bad6 >/dev/null 2>&1"
for d in / /home/nvidia /opt /root "/home/nvidia/ws/../.."; do
    printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=%s")\nPROJECT_MODES=([x]=sync)\n' "$d" > "$T/hosts/bad7.conf"
    check "sync 模式拒绝过宽或含 .. 的远程目录(防 rsync --delete 波及家目录): $d" bash -c "! '$CL' status bad7 >/dev/null 2>&1"
done
printf 'REMOTE_USER=u\nREMOTE_HOST=h\nPROJECTS=("x=/home/nvidia")\n' > "$T/hosts/bad7.conf"
check "  sshfs 模式挂载家目录仍允许" bash -c "'$CL' status bad7 >/dev/null 2>&1"
rm -f "$T/hosts/bad5.conf" "$T/hosts/bad6.conf" "$T/hosts/bad7.conf"

echo "== sync 模式: pull / push"
: > "$STUB_LOG"
"$CL" sync syn:s >/dev/null 2>&1; rc=$?
check "本地为空时拒绝推送(防止 --delete 清空远程)" bash -c "[[ $rc -ne 0 ]] && ! grep -q '^rsync' '$STUB_LOG' && [[ -f '$T/remote/sync_r/a.txt' ]]"
"$CL" pull syn:s >/dev/null 2>&1
L="$T/src/syn/s"
check "pull 拉取源码与 .git,不拉 build" bash -c "[[ -f '$L/a.txt' && -f '$L/sub/b.txt' && -f '$L/.git/HEAD' && ! -e '$L/build' ]]"
check "本地非空时 pull 需 --force" bash -c "! '$CL' pull syn:s >/dev/null 2>&1"
echo v2 > "$L/a.txt"; rm "$L/sub/b.txt"; echo c > "$L/c.txt"
mkdir -p "$L/build"; echo local-obj > "$L/build/x"; echo local-instr > "$L/CLAUDE.local.md"
out="$("$CL" sync syn:s --dry-run 2>&1)"
check "--dry-run 预览列出删除与新增" bash -c "grep -q 'deleting.*sub/b.txt' <<<\"\$0\" && grep -q 'c.txt' <<<\"\$0\" && grep -q '文件变更 3 项,其中远程删除 1 项' <<<\"\$0\"" "$out"
check "--dry-run 不改远程" bash -c "[[ \$(cat '$T/remote/sync_r/a.txt') == v1 && -f '$T/remote/sync_r/sub/b.txt' && ! -e '$T/remote/sync_r/c.txt' ]]"
R="$T/remote/sync_r"
out="$("$CL" sync syn:s 2>&1)"; rc=$?
check "推送会删除远程文件时默认拒绝,列出文件且不改远程" bash -c "[[ $rc -ne 0 ]] && grep -q 'sub/b.txt' <<<\"\$0\" && grep -q -- '--allow-delete' <<<\"\$0\" && [[ \$(cat '$R/a.txt') == v1 && -f '$R/sub/b.txt' ]]" "$out"
"$CL" sync syn:s --allow-delete >/dev/null 2>&1
check "推送: 修改/新增/删除生效(含同一秒内等长修改,回归)" bash -c "[[ \$(cat '$R/a.txt') == v2 && -f '$R/c.txt' && ! -e '$R/sub/b.txt' ]]"
check "推送: 远程 build/ 与 .git 保留,本地 build 不推送" bash -c "[[ -f '$R/build/obj' && -f '$R/.git/HEAD' && ! -e '$R/build/x' ]]"
check "推送: CLAUDE.local.md 不推送也不删除远程" bash -c "[[ \$(cat '$R/CLAUDE.local.md') == remote-instr ]]"

echo "== sync 模式: open"
rm -rf "$L/.git"; git -C "$L" init -q
rm -f "$L/CLAUDE.local.md"
out="$("$CL" open syn:s 2>&1)"
check "claude 在本地工作区启动" bash -c "grep -q 'LAUNCH claude pwd=$L ' <<<\"\$0\"" "$out"
check "注入的说明为 sync 模板" bash -c "grep -q 'sync 模式' '$T/last/claude-instr.md' && grep -q 'syn:s' '$T/last/claude-instr.md' && grep -q '真机安全' '$T/last/claude-instr.md'"
check "不写本地 CLAUDE.local.md" test ! -e "$L/CLAUDE.local.md"
check "远程指令文件未被改动" bash -c "[[ \$(cat '$R/CLAUDE.local.md') == remote-instr ]]"
sf="$T/last/claude-settings.json"
check "settings 含 PostToolUse(Edit|Write) 同步 hook" bash -c "jq -e '.hooks.PostToolUse[0].matcher | test(\"Edit\") and test(\"Write\")' '$sf' >/dev/null && jq -r '.hooks.PostToolUse[0].hooks[0].command' '$sf' | grep -q 'sync syn:s --hook'"
check "settings 同时含真机门禁(PreToolUse)" bash -c "jq -e '.hooks.PreToolUse[0].matcher==\"Bash\"' '$sf' >/dev/null"
echo r-only > "$R/r_only.txt"
out="$("$CL" open syn:s 2>&1 </dev/null)"; rc=$?
check "open 前远程将被删除文件时,非交互拒绝启动" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\" && [[ -f '$R/r_only.txt' ]]" "$out"
rm "$R/r_only.txt"
out="$("$CX" open syn:s 2>&1)"; rc=$?
check "codex 拒绝 sync 模式(无 PostToolUse hook)" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"

echo "== sync 模式: PostToolUse hook"
echo v3 > "$L/a.txt"
echo '{"tool_name":"Edit"}' | "$CL" sync syn:s --hook >/dev/null 2>&1; rc=$?
check "hook 成功推送,exit 0" bash -c "[[ $rc -eq 0 && \$(cat '$R/a.txt') == v3 ]]"
echo bag > "$R/run1.bag"; echo v5 > "$L/a.txt"
err="$(echo '{"tool_name":"Edit"}' | "$CL" sync syn:s --hook 2>&1 >/dev/null)"; rc=$?
check "hook: 推送会删除远程独有文件(如录包)时不推送,exit 2 列出文件(回归)" bash -c "[[ $rc -eq 2 ]] && grep -q 'run1.bag' <<<\"\$0\" && [[ -f '$R/run1.bag' && \$(cat '$R/a.txt') == v3 ]]" "$err"
check "  并告诉模型不要自行加 --allow-delete" bash -c "grep -q '不要自行删除或加 --allow-delete' <<<\"\$0\"" "$err"
rm -f "$R/run1.bag"
echo v4 > "$L/a.txt"
err="$(echo '{}' | STUB_SSH_FAIL=1 "$CL" sync syn:s --hook 2>&1 >/dev/null)"; rc=$?
check "hook 推送失败 exit 2 并提示模型远程是旧代码" bash -c "[[ $rc -eq 2 ]] && grep -q '推送到远程失败' <<<\"\$0\"" "$err"

echo "== Bash 改写(--rewrite)"
G="$ROOT/lib/guard-bash.sh"; EMPTY="$T/empty.regex"; : > "$EMPTY"
mkdir -p "$T/rw_remote" "$T/rw_local"; echo remote-content > "$T/rw_remote/f.txt"
rw() { jq -cn --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c,description:"d"}}' | "$G" "${2:-$EMPTY}" --rewrite robo "$T/rw_remote" "$T/rw_local" "${3:-}"; }
o="$(rw 'make -j4')"
check "普通命令改写为 ssh 目标 'cd 远程 && 命令'" bash -c "[[ \$(jq -r .hookSpecificOutput.updatedInput.command <<<\"\$0\") == \"ssh robo 'cd $T/rw_remote && make -j4'\" ]]" "$o"
check "改写保留 description 等其他字段,且不设 permissionDecision" bash -c "jq -e '.hookSpecificOutput.updatedInput.description==\"d\" and (.hookSpecificOutput.permissionDecision==null)' <<<\"\$0\" >/dev/null" "$o"
o="$(rw "cat $T/rw_local/f.txt && pwd")"; c="$(jq -r .hookSpecificOutput.updatedInput.command <<<"$o")"
check "本地路径替换为远程路径,经 ssh 桩执行得到远程内容" bash -c "[[ \"\$(bash -c \"\$0\")\" == \"remote-content
$T/rw_remote\" ]]" "$c"
o="$(rw 'echo "it'\''s ok" | tr a-z A-Z')"; c="$(jq -r .hookSpecificOutput.updatedInput.command <<<"$o")"
check "含单引号与管道的命令改写后执行结果不变" bash -c "[[ \"\$(bash -c \"\$0\")\" == \"IT'S OK\" ]]" "$c"
check "已显式 ssh 的命令不改写" bash -c "[[ -z \"\$0\" ]]" "$(rw 'ssh robo "ls"')"
check "LOCAL=1 前缀不改写" bash -c "[[ -z \"\$0\" ]]" "$(rw 'LOCAL=1 ls')"
check "匹配本地执行正则(git)不改写" bash -c "[[ -z \"\$0\" ]]" "$(rw 'git status' "$EMPTY" '^git([[:space:]]|$)')"
check "多行命令只有后续行以 git 开头: 仍改写为远程执行(回归)" bash -c "grep -q 'ssh robo' <<<\"\$0\"" \
    "$(rw $'make\ngit status' "$EMPTY" '^git([[:space:]]|$)' | jq -r .hookSpecificOutput.updatedInput.command)"
rw 'ros2 launch arm x.launch.py' "$ROOT/lib/robot-deny.regex" >/dev/null 2>&1; rc=$?
check "先改写后拦截: 改写后的 ros2 launch 被阻止" test $rc -eq 2
check "RC_CONFIRM=令牌 ssh … 不再被二次包裹(回归)" bash -c "[[ -z \"\$0\" ]]" "$(rw "RC_CONFIRM=abc123 ssh robo 'cd /r && git checkout x'")"
check "timeout/env 包装的 ssh 不改写" bash -c "[[ -z \"\$0\" ]]" "$(rw 'timeout 600 env A=1 ssh robo ls')"
o="$(rw "cat $T/rw_local/f.txt ${T}/rw_local_b/x")"; c="$(jq -r .hookSpecificOutput.updatedInput.command <<<"$o")"
check "路径按边界替换: 相邻目录 rw_local_b 不被误改(回归)" bash -c "grep -qF '$T/rw_remote/f.txt' <<<\"\$0\" && grep -qF '$T/rw_local_b/x' <<<\"\$0\"" "$c"
echo '{"tool_input":{"command":"ls"}}' | "$G" "$EMPTY" --rewrite robo >/dev/null 2>&1; rc=$?
check "改写参数缺失时阻止(fail closed)" test $rc -eq 2
out="$("$CL" open robo:a --rewrite 2>&1)"
sf="$T/last/claude-settings.json"
check "open --rewrite: PreToolUse 命令带 --rewrite 与远程目录" bash -c "jq -r '.hooks.PreToolUse[0].hooks[0].command' '$sf' | grep -q -- '--rewrite robo $T/remote/proj_a'"
"$CL" open syn:s --rewrite >/dev/null 2>&1
check "sync 模式 --rewrite 默认 git 本地执行" bash -c "jq -r '.hooks.PreToolUse[0].hooks[0].command' '$T/last/claude-settings.json' | grep -q 'git'"
out="$("$CX" open robo:a --rewrite 2>&1)"; rc=$?
check "codex 拒绝 --rewrite" bash -c "[[ $rc -ne 0 ]] && ! grep -q LAUNCH <<<\"\$0\"" "$out"
sed -i 's/^REMOTE_USER/REWRITE_BASH="yes"; REMOTE_USER/' "$T/hosts/robo.conf"
out="$("$CX" open robo:a 2>&1)"; rc=$?
check "conf 中 REWRITE_BASH=yes 不影响 Codex 启动(回归)" bash -c "[[ $rc -eq 0 ]] && grep -q 'LAUNCH codex' <<<\"\$0\"" "$out"
out="$("$CL" open robo:a 2>&1)"
check "  对 Claude 生效(settings 带 --rewrite)" bash -c "jq -r '.hooks.PreToolUse[0].hooks[0].command' '$T/last/claude-settings.json' | grep -q -- '--rewrite'"
sed -i 's/^REWRITE_BASH="yes"; //' "$T/hosts/robo.conf"
"$CL" umount robo --force >/dev/null 2>&1

echo "== Worktree 生命周期(全称下划线命名 / feature/ 默认分支 / 预检 / 已有分支 / list / remove)"
git -C "$T/remote/proj_a" init -q -b main
git -C "$T/remote/proj_a" -c user.name=t -c user.email=t@t commit --allow-empty -qm "init"
out="$("$CL" worktree robo:a human_interaction 2>&1)"; rc=$?
check "worktree 创建成功, 远程与本地项目名均用全称下划线 1:1 对齐(proj_a_worktree_human_interaction)" \
    bash -c "[[ $rc -eq 0 && -f '$T/remote/proj_a_worktree_human_interaction/.git' ]] && grep -qxF 'proj_a_worktree_human_interaction=$T/remote/proj_a_worktree_human_interaction' '$T/hosts/robo.projects'"
check "worktree 默认分支按现代 Git 规范为 feature/human_interaction" \
    bash -c "[[ \$(git -C '$T/remote/proj_a_worktree_human_interaction' symbolic-ref --short HEAD) == feature/human_interaction ]]"
err="$("$CL" worktree robo:a human_interaction 2>&1)"; rc=$?
check "重复创建同名 worktree 预检拒绝" test $rc -ne 0
out="$("$CL" worktree-list robo:a 2>&1)"; rc=$?
check "worktree-list 列出主仓与新 worktree 状态" \
    bash -c "[[ $rc -eq 0 ]] && grep -q 'proj_a_worktree_human_interaction' <<<\"\$0\"" "$out"
"$CL" mount robo:proj_a_worktree_human_interaction >/dev/null 2>&1
check "worktree 挂载到 ~/remote/<主机>/proj_a_worktree_human_interaction" test -L "$T/mnt/robo/proj_a_worktree_human_interaction"
out="$("$CL" worktree-list robo:a 2>&1)"; rc=$?
check "worktree-list 识别已挂载状态且无报错" \
    bash -c "[[ $rc -eq 0 ]] && grep -q '已挂载(robo:proj_a_worktree_human_interaction)' <<<\"\$0\" && ! grep -q '未找到命令' <<<\"\$0\"" "$out"
out="$("$CL" worktree-remove robo:a 2>&1)"; rc=$?
check "worktree-remove 拒绝移除默认主仓" test $rc -ne 0
mkdir -p "$REMOTE_AI_REMOTE_REG"
printf '%s\tcodex\totherpc\t4242\tffffffffffffffffffffffffffffffff\n' "$T/remote/proj_a_worktree_human_interaction" > "$REMOTE_AI_REMOTE_REG/otherpc-ffffffff-codex-4242-1"
out="$("$CL" worktree-remove robo:proj_a_worktree_human_interaction --force 2>&1)"; rc=$?
check "worktree-remove: 远程登记有其他活跃 AI 会话时拒绝(--force 也不放行),目录与登记保留" \
    bash -c "[[ $rc -ne 0 && -d '$T/remote/proj_a_worktree_human_interaction' ]] && grep -q 'otherpc' <<<\"\$0\" && grep -q 'proj_a_worktree_human_interaction=' '$T/hosts/robo.projects'" "$out"
rm -f "$REMOTE_AI_REMOTE_REG/otherpc-ffffffff-codex-4242-1"
cp -p "$T/hosts/robo.conf" "$T/robo.conf.before"; cp -p "$T/hosts/robo.projects" "$T/robo.projects.before"
out="$("$CL" worktree-remove robo:proj_a_worktree_human_interaction --delete-branch 2>&1)"; rc=$?
check "worktree-remove 卸载、移除远程目录、清理 conf 并删已合并分支" \
    bash -c "[[ $rc -eq 0 && ! -d '$T/remote/proj_a_worktree_human_interaction' ]] && ! grep -q 'proj_a_worktree_human_interaction' '$T/hosts/robo.projects' && ! git -C '$T/remote/proj_a' show-ref --verify --quiet refs/heads/feature/human_interaction"
check "  conf 未被改动;数据文件只删除该 worktree 的登记行,权限不变" bash -c "cmp -s '$T/robo.conf.before' '$T/hosts/robo.conf' && diff <(grep -v 'proj_a_worktree_human_interaction' '$T/robo.projects.before') '$T/hosts/robo.projects' >/dev/null && [[ \$(stat -c %a '$T/robo.projects.before') == \$(stat -c %a '$T/hosts/robo.projects') ]]"
# 旧版本写在 conf 里的单行登记: worktree-remove 仍能清理
git -C "$T/remote/proj_a" worktree add -q -b feature/legacy_wt "$T/remote/proj_a_worktree_legacy_wt" 2>/dev/null
printf 'PROJECTS+=(%q)\n' "proj_a_worktree_legacy_wt=$T/remote/proj_a_worktree_legacy_wt" >> "$T/hosts/robo.conf"
out="$("$CL" worktree-remove robo:proj_a_worktree_legacy_wt 2>&1)"; rc=$?
check "旧格式 conf 中的 PROJECTS+= 登记: worktree-remove 移除并清理该行,conf 其余内容不变" bash -c "[[ $rc -eq 0 && ! -d '$T/remote/proj_a_worktree_legacy_wt' ]] && cmp -s '$T/robo.conf.before' '$T/hosts/robo.conf'" "$out"
out="$("$CL" worktree robo:a bad --from -x 2>&1)"; rc=$?
check "worktree --from 以 - 开头被拒(防止被 git 当作选项)" bash -c "[[ $rc -ne 0 && ! -e '$T/remote/proj_a_worktree_bad' ]]"
# 连字符任务名自动转下划线 & 挂接已存在分支
git -C "$T/remote/proj_a" branch existing-br >/dev/null
out="$("$CL" worktree robo:a demo-x existing-br 2>&1)"; rc=$?
check "worktree 支持挂接已存在分支且连字符名规范为全称下划线(proj_a_worktree_demo_x)" \
    bash -c "[[ $rc -eq 0 && -f '$T/remote/proj_a_worktree_demo_x/.git' && \$(git -C '$T/remote/proj_a_worktree_demo_x' symbolic-ref --short HEAD) == existing-br ]]"
"$CL" worktree-remove robo:proj_a_worktree_demo_x >/dev/null 2>&1
git -C "$T/remote/proj_a" branch -D existing-br >/dev/null 2>&1

echo "== Python 单元测试(临时 HOME)"
if py_out="$(cd "$T" && python3 -I -m unittest discover -s "$ROOT/tests" -p "test_*.py" 2>&1)"; then
    ok "Python 单元测试: $(grep -E "^Ran " <<<"$py_out")"
else
    bad "Python 单元测试失败:"; sed "s/^/       /" <<<"$py_out" | tail -40
fi

echo ""
echo "通过 $PASS, 失败 $FAIL"
[[ $FAIL -eq 0 ]]
