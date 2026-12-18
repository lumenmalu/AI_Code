#!/usr/bin/env bash
#
# backup-ai-logs.sh - 备份 Claude Code / Codex / agy 的本地会话记录(提示词、回复、命令与输出)
#
# 为什么: Claude Code 默认 30 天后静默删除旧会话(cleanupPeriodDays);Codex、agy 的记录也只在本机。
#         备份用 rsync -a 且不加 --delete: 源端被清理的会话在备份里保留,保留期按工具默认不动。
#
# 用法:
#   tools/backup-ai-logs.sh                 立即备份一次
#   tools/backup-ai-logs.sh --dry-run       只显示会复制什么
#   tools/backup-ai-logs.sh --install-timer 安装用户级 systemd 定时器(每天一次,错过的会在开机后补跑)
#   tools/backup-ai-logs.sh --remove-timer  删除定时器
#   tools/backup-ai-logs.sh --status        显示备份目录大小与定时器状态
#
# 目标目录: ${AI_LOGS_DIR:-~/ai-logs}/raw/{claude,codex,agy}/,权限 700(记录里有代码与命令输出)
# 源目录可用环境变量覆盖(测试用): CLAUDE_CONFIG_DIR CODEX_HOME AGY_DIR

set -euo pipefail
umask 077

DEST="${AI_LOGS_DIR:-$HOME/ai-logs}"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
AGY_DIR="${AGY_DIR:-$HOME/.gemini/antigravity-cli}"
UNIT="ai-logs-backup"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
SELF="$(readlink -f "$0")"

die() { echo "[ERROR] $*" >&2; exit 1; }
DRY=""
FAILED=0

# rsync_ok <rsync 退出码> <来源>: 0 和 24(复制过程中源文件消失,如 CLI 正在清理旧会话)算成功;
# 其他错误记下来继续备份其余来源,最后以非 0 退出
rsync_ok() {
    (( $1 == 0 || $1 == 24 )) && return 0
    echo "[WARN] rsync 失败 rc=$1: $2" >&2
    FAILED=1
    return 1
}

# copy_tree <源目录> <目标目录>: 增量复制,不删除目标中已有的文件
copy_tree() {
    local src="$1" dst="$2" out rc=0
    [[ -d "$src" ]] || { echo "  跳过(不存在): $src"; return 0; }
    mkdir -p "$dst"
    out="$(rsync -a --no-devices --no-specials $DRY --itemize-changes --exclude='*.db' --exclude='*.db-wal' --exclude='*.db-shm' -- "$src/" "$dst/")" || rc=$?
    rsync_ok "$rc" "$src" || return 0
    printf '  %-40s 新增/更新 %s 个文件\n' "${src/#"$HOME"/\~}" "$(grep -c '^>f' <<<"$out" || true)"
}

# copy_file <源文件> <目标目录>
copy_file() {
    local rc=0
    [[ -f "$1" ]] || return 0
    mkdir -p "$2"
    rsync -a $DRY -- "$1" "$2/" || rc=$?
    rsync_ok "$rc" "$1" || true
}

# _sqlite_backup_one <源.db> <目标.db>: 一致备份单个 SQLite 库(清理旧 .tmp、URI 转义防 # 截断、回写起始时间防 WAL 漏备)
_sqlite_backup_one() {
    python3 -I - "$1" "$2" <<'PY'
import os, pathlib, sqlite3, sys, time
src_p = pathlib.Path(sys.argv[1]).resolve()
dst_p = pathlib.Path(sys.argv[2])
tmp_p = dst_p.with_name(dst_p.name + ".tmp")
t_start = time.time()
try:
    tmp_p.unlink(missing_ok=True)
    src = sqlite3.connect(f"{src_p.as_uri()}?mode=ro", uri=True, timeout=5.0)
    try:
        dst = sqlite3.connect(str(tmp_p))
        try:
            src.backup(dst)
        finally:
            dst.close()
    finally:
        src.close()
    os.utime(tmp_p, (t_start, t_start))
    os.replace(tmp_p, dst_p)
except Exception:
    tmp_p.unlink(missing_ok=True)
    raise
PY
}

# copy_sqlite_file <源.db> <目标.db>: 用 SQLite backup API 取单库一致快照(WAL 模式安全)
copy_sqlite_file() {
    local src="$1" dst="$2"
    [[ -f "$src" ]] || return 0
    mkdir -p "$(dirname "$dst")"
    if [[ -n "$DRY" ]]; then
        printf '  %-40s 将备份 SQLite 快照\n' "${src/#"$HOME"/\~}"
        return 0
    fi
    [[ -f "$dst" && "$dst" -nt "$src" ]] \
        && [[ ! -f "${src}-wal" || "$dst" -nt "${src}-wal" ]] && return 0
    if ! _sqlite_backup_one "$src" "$dst"; then
        echo "[WARN] SQLite 备份失败: $src" >&2
        FAILED=1
        return 0
    fi
    printf '  %-40s 已更新 SQLite 快照\n' "${src/#"$HOME"/\~}"
}

# copy_sqlite <源目录> <目标目录>: 对每个 .db 用 SQLite backup API 取一致快照(agy 运行中也安全)
copy_sqlite() {
    local src="$1" dst="$2" n=0 total=0 f
    [[ -d "$src" ]] || return 0
    mkdir -p "$dst"
    for f in "$src"/*.db; do
        [[ -f "$f" ]] || continue
        total=$((total + 1))
        if [[ -z "$DRY" ]]; then
            # WAL 模式下新写入先进 <库>-wal,主库 mtime 要等 checkpoint 才变: 两者都比快照旧才跳过
            [[ -f "$dst/${f##*/}" && "$dst/${f##*/}" -nt "$f" ]] \
                && [[ ! -f "${f}-wal" || "$dst/${f##*/}" -nt "${f}-wal" ]] && continue
            if ! _sqlite_backup_one "$f" "$dst/${f##*/}"; then
                echo "[WARN] SQLite 备份失败: $f" >&2
                FAILED=1
                continue
            fi
        fi
        n=$((n + 1))
    done
    printf '  %-40s 对话库共 %s 个,本次更新快照 %s 个\n' "${src/#"$HOME"/\~}" "$total" "$n"
}

backup() {
    command -v rsync >/dev/null || die "缺少 rsync"
    command -v python3 >/dev/null || die "缺少 python3(用于 agy 的 SQLite 快照)"
    mkdir -p "$DEST/raw" && chmod 700 "$DEST"
    exec {lock}>"$DEST/.backup.lock"
    flock -n "$lock" || die "另一个备份正在进行"
    echo "备份到 $DEST/raw $([[ -n $DRY ]] && echo '(dry-run)')"
    copy_tree "$CLAUDE_DIR/projects"          "$DEST/raw/claude/projects"
    copy_tree "$CODEX_DIR/sessions"           "$DEST/raw/codex/sessions"
    copy_tree "$CODEX_DIR/archived_sessions"  "$DEST/raw/codex/archived_sessions"
    copy_file "$CODEX_DIR/history.jsonl"      "$DEST/raw/codex"
    copy_file "$CODEX_DIR/session_index.jsonl" "$DEST/raw/codex"
    copy_sqlite "$AGY_DIR/conversations"      "$DEST/raw/agy/conversations"
    copy_sqlite_file "$AGY_DIR/conversation_summaries.db" "$DEST/raw/agy/conversation_summaries.db"
    copy_tree "$AGY_DIR/brain"                "$DEST/raw/agy/brain"
    copy_file "$AGY_DIR/history.jsonl"        "$DEST/raw/agy"
    (( FAILED )) && die "部分来源备份失败(见上方 WARN),LAST_BACKUP 未更新"
    [[ -n "$DRY" ]] || date '+%F %T' > "$DEST/raw/LAST_BACKUP"
    echo "完成。备份总大小: $(du -sh "$DEST/raw" 2>/dev/null | cut -f1)"
}

install_timer() {
    command -v systemctl >/dev/null || die "没有 systemctl,请改用 cron: 0 3 * * * $SELF"
    mkdir -p "$UNIT_DIR"
    cat > "$UNIT_DIR/$UNIT.service" <<EOF
[Unit]
Description=Backup Claude Code / Codex / agy session logs to $DEST

[Service]
Type=oneshot
Nice=10
IOSchedulingClass=idle
Environment=AI_LOGS_DIR=$DEST
ExecStart=$SELF
EOF
    cat > "$UNIT_DIR/$UNIT.timer" <<EOF
[Unit]
Description=Daily backup of AI session logs

[Timer]
OnCalendar=daily
Persistent=true
RandomizedDelaySec=15min

[Install]
WantedBy=timers.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable --now "$UNIT.timer"
    echo "已安装: $UNIT_DIR/$UNIT.{service,timer}(每天一次;关机错过的会在下次开机后补跑)"
    echo "立即试跑: systemctl --user start $UNIT.service && journalctl --user -u $UNIT -n 20"
}

remove_timer() {
    systemctl --user disable --now "$UNIT.timer" 2>/dev/null || true
    rm -f "$UNIT_DIR/$UNIT.service" "$UNIT_DIR/$UNIT.timer"
    systemctl --user daemon-reload 2>/dev/null || true
    echo "已删除定时器(备份目录 $DEST 保留)"
}

status() {
    echo "备份目录: $DEST/raw($(du -sh "$DEST/raw" 2>/dev/null | cut -f1 || echo 不存在))"
    echo "上次备份: $(cat "$DEST/raw/LAST_BACKUP" 2>/dev/null || echo 无)"
    systemctl --user list-timers "$UNIT.timer" --no-pager 2>/dev/null | head -2 || echo "定时器: 未安装"
}

case "${1:-}" in
    "")              backup ;;
    --dry-run|-n)    DRY=--dry-run; backup ;;
    --install-timer) install_timer ;;
    --remove-timer)  remove_timer ;;
    --status)        status ;;
    -h|--help)       sed -n '3,17p' "$SELF" | sed 's/^# \{0,1\}//' ;;
    *)               die "未知参数: $1(见 --help)" ;;
esac
