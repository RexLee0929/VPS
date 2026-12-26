#!/bin/bash
# ===========================================================
# MySQL / MariaDB 数据库备份脚本 (v1.0)
#
# 参考 Docker Compose 通用备份脚本 (v1.1) 的结构：
#   1. 同时支持 MySQL 跑在本机、或跑在 Docker 容器里（-m auto 自动判断）
#   2. mysqldump --single-transaction 做一致性快照，不锁表
#   3. 先写 .part 临时文件，校验通过后再原子改名，避免半成品被当成有效备份
#   4. 校验：gzip 完整性（CRC）+ 结尾 'Dump completed' 标记
#   5. 支持 crontab 定时运行：非交互、日志带时间戳、flock 防重入
#   6. 不自动清理旧备份（旧文件由外部同步/归档负责，避免与 OneDrive 同步冲突）
#
# 用法：
#   bash mysql-backup.sh -u backup -a /root/.mysql_backup_pwd
#   bash mysql-backup.sh -u backup -a /root/.mysql_backup_pwd -b app_db
#   bash mysql-backup.sh -u backup -p 'secret' -m docker -c mysql
#
# 参数：
#   -h <主机>        选填：MySQL 主机，默认 127.0.0.1（docker 模式未显式指定时用 localhost）
#   -P <端口>        选填：MySQL 端口，默认 3306
#   -u <用户>        选填：MySQL 用户，默认 root
#   -p <密码>        选填：MySQL 密码（会出现在进程列表，建议改用 -a）
#   -a <密码文件>    选填：密码文件，读取第一行（建议 chmod 600）
#   -b <数据库>      选填：all 或 逗号分隔的库名，默认 all
#   -f <输出目录>    选填：默认 /home/Backup/MySQL
#   -z <格式>        选填：gz | plain，默认 gz（gz 输出 .sql.gz）
#   -l <日志文件>    选填：默认 /home/log/MySQL-Backup.log
#   -m <模式>        选填：auto | local | docker，默认 auto
#   -c <容器名>      选填：docker 模式指定容器，默认自动探测 mysql/mariadb 容器
#   -H               显示帮助
#
# 输出文件名：<库名或all>_YYYYMMDDHHMMSS.sql.gz（-z plain 时为 .sql）
#
# 退出码：0 成功 / 1 失败 / 2 参数错误
#
# 备份账号建议权限（非 root 时）：
#   SELECT, LOCK TABLES, SHOW VIEW, EVENT, TRIGGER, PROCESS, RELOAD
#   MySQL 8.0 另需 SHOW_ROUTINE（或授予 SELECT ON mysql.proc）
#
# crontab 示例（每天 03:30 备份）：
#   30 3 * * * /usr/local/bin/mysql-backup.sh -u backup -a /root/.mysql_backup_pwd -f /home/Backup/MySQL >/dev/null 2>&1
# 说明：脚本自己写日志文件；cron 行重定向到 /dev/null 即可，出错时看日志文件。
# 旧备份不自动删除，由外部同步任务（如 OneDrive）按需归档/清理。
# ===========================================================

set -uo pipefail

# cron 环境 PATH 很短，补上常见路径
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# --- 默认参数 ---
HOST="127.0.0.1"
HOST_SET=0
PORT="3306"
DB_USER="root"
DB_PASS=""
PASS_FILE=""
PASS_FROM_CLI=0
DATABASES="all"
BACKUP_DIR="/home/Backup/MySQL"
ZIP_TYPE="gz"
LOG_FILE="/home/log/MySQL-Backup.log"
MODE="auto"
CONTAINER=""

usage() {
  cat <<'EOF'
用法：bash mysql-backup.sh -u <用户> [-a <密码文件> | -p <密码>] [选项]
  -h 主机(默认 127.0.0.1)    -P 端口(3306)    -u 用户(root)
  -p 密码                    -a 密码文件
  -b 库(all | db1,db2)       -f 输出目录(/home/Backup/MySQL)
  -z 格式(gz|plain)          -l 日志(/home/log/MySQL-Backup.log)
  -m 模式(auto|local|docker) -c 容器名
  -H 显示本帮助
EOF
}

# --- 解析参数 ---
while getopts ":h:P:u:p:a:b:f:z:l:m:c:H" opt; do
  case "$opt" in
    h) HOST="$OPTARG"; HOST_SET=1 ;;
    P) PORT="$OPTARG" ;;
    u) DB_USER="$OPTARG" ;;
    p) DB_PASS="$OPTARG"; PASS_FROM_CLI=1 ;;
    a) PASS_FILE="$OPTARG" ;;
    b) DATABASES="$OPTARG" ;;
    f) BACKUP_DIR="$OPTARG" ;;
    z) ZIP_TYPE="$OPTARG" ;;
    l) LOG_FILE="$OPTARG" ;;
    m) MODE="$OPTARG" ;;
    c) CONTAINER="$OPTARG" ;;
    H) usage; exit 0 ;;
    :) echo "[错误] 参数 -$OPTARG 缺少值" >&2; exit 2 ;;
    *) echo "[错误] 无效参数: -$OPTARG" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

# --- 路径归一化：cron 的当前目录是家目录，相对路径必须先转绝对 ---
ORIG_PWD="$(pwd)"
to_abs() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$ORIG_PWD" "$1" ;;
  esac
}
BACKUP_DIR="$(to_abs "$BACKUP_DIR")"
LOG_FILE="$(to_abs "$LOG_FILE")"
if [ -n "$PASS_FILE" ]; then
  PASS_FILE="$(to_abs "$PASS_FILE")"
fi

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

# --- 日志函数 ---
log() {
  local msg
  msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
  echo "$msg"
  echo "$msg" >> "$LOG_FILE"
}

fail() {
  log "[失败] $1"
  exit 1
}

to_lower() {
  echo "$1" | tr 'A-Z' 'a-z'
}

# --- 基本校验 ---
MODE="$(to_lower "$MODE")"
ZIP_TYPE="$(to_lower "$ZIP_TYPE")"

case "$MODE" in
  auto|local|docker) ;;
  *) echo "[错误] -m 仅允许 auto / local / docker（当前：${MODE}）" >&2; exit 2 ;;
esac
case "$ZIP_TYPE" in
  gz|plain) ;;
  *) echo "[错误] -z 仅允许 gz / plain（当前：${ZIP_TYPE}）" >&2; exit 2 ;;
esac
case "$PORT" in
  ''|*[!0-9]*) echo "[错误] -P 必须是端口号（当前：${PORT}）" >&2; exit 2 ;;
esac
if [ -z "$DATABASES" ]; then
  echo "[错误] -b 不能为空" >&2
  exit 2
fi

# --- 密码来源：-p > -a 密码文件 > 环境变量 MYSQL_BACKUP_PASSWORD ---
if [ -z "$DB_PASS" ] && [ -n "$PASS_FILE" ]; then
  if [ ! -r "$PASS_FILE" ]; then
    fail "密码文件不可读：${PASS_FILE}"
  fi
  DB_PASS="$(head -n 1 "$PASS_FILE")"
  DB_PASS="${DB_PASS%$'\r'}"
fi
if [ -z "$DB_PASS" ] && [ -n "${MYSQL_BACKUP_PASSWORD:-}" ]; then
  DB_PASS="${MYSQL_BACKUP_PASSWORD}"
fi

# --- 防重入锁（crontab 可能重叠触发）---
LOCK_FILE="/tmp/mysql-backup-$(id -u).lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "[跳过] 已有另一个备份实例在运行（锁文件：${LOCK_FILE}）"
    exit 1
  fi
fi

# --- 日期与文件名 ---
DATE_STR="$(date '+%Y%m%d')"
TIME_STR="$(date '+%H%M%S')"
if [ "$DATABASES" = "all" ]; then
  DB_TAG="all"
else
  DB_TAG="$(printf '%s' "$DATABASES" | tr ',' '_' | tr -c 'A-Za-z0-9_.-' '_')"
  DB_TAG="${DB_TAG:0:40}"
fi
if [ "$ZIP_TYPE" = "gz" ]; then
  FINAL_EXT="sql.gz"
else
  FINAL_EXT="sql"
fi
# 文件名：<库名或all>_YYYYMMDDHHMMSS.<ext>
ARCHIVE_BASE="${DB_TAG}_${DATE_STR}${TIME_STR}"
FINAL_PATH="${BACKUP_DIR%/}/${ARCHIVE_BASE}.${FINAL_EXT}"
TMP_FILE="${BACKUP_DIR%/}/.${ARCHIVE_BASE}.${FINAL_EXT}.part"

# --- 运行模式解析 ---
try_local() {
  command -v mysqldump >/dev/null 2>&1 || return 1
  if command -v mysql >/dev/null 2>&1; then
    if [ -n "$DB_PASS" ]; then
      if ! MYSQL_PWD="$DB_PASS" mysql -h "$HOST" -P "$PORT" -u "$DB_USER" -e 'SELECT 1' >/dev/null 2>&1; then
        return 1
      fi
    else
      if ! mysql -h "$HOST" -P "$PORT" -u "$DB_USER" -e 'SELECT 1' >/dev/null 2>&1; then
        return 1
      fi
    fi
  elif command -v mysqladmin >/dev/null 2>&1; then
    if [ -n "$DB_PASS" ]; then
      if ! MYSQL_PWD="$DB_PASS" mysqladmin -h "$HOST" -P "$PORT" -u "$DB_USER" ping >/dev/null 2>&1; then
        return 1
      fi
    else
      if ! mysqladmin -h "$HOST" -P "$PORT" -u "$DB_USER" ping >/dev/null 2>&1; then
        return 1
      fi
    fi
  fi
  return 0
}

find_container() {
  command -v docker >/dev/null 2>&1 || return 1
  local name image
  while IFS='|' read -r name image; do
    case "$(to_lower "$image")" in
      *exporter*|*prometheus*) continue ;;
      *mysql*|*mariadb*)
        printf '%s' "$name"
        return 0
        ;;
    esac
  done < <(docker ps --format '{{.Names}}|{{.Image}}' 2>/dev/null)
  return 1
}

resolve_mode() {
  case "$MODE" in
    local)
      command -v mysqldump >/dev/null 2>&1 || fail "本机模式需要 mysqldump 命令，但未找到"
      ;;
    docker)
      command -v docker >/dev/null 2>&1 || fail "Docker 模式需要 docker 命令，但未找到"
      if [ -z "$CONTAINER" ]; then
        if ! CONTAINER="$(find_container)"; then
          fail "未找到运行中的 MySQL/MariaDB 容器，请用 -c 指定容器名"
        fi
      fi
      if [ "$HOST_SET" = "0" ]; then
        HOST="localhost"
      fi
      ;;
    auto)
      case "$HOST" in
        127.0.0.1|localhost|::1)
          if try_local; then
            MODE="local"
          else
            if [ -z "$CONTAINER" ]; then
              if ! CONTAINER="$(find_container)"; then
                fail "本机无法连接 MySQL（缺少客户端或连接失败），也未找到运行中的 MySQL/MariaDB 容器；请检查 -u/-a 或改用 -m local / -m docker"
              fi
            fi
            MODE="docker"
            if [ "$HOST_SET" = "0" ]; then
              HOST="localhost"
            fi
          fi
          ;;
        *)
          command -v mysqldump >/dev/null 2>&1 || fail "连接远程主机需要本机 mysqldump 命令"
          MODE="local"
          ;;
      esac
      ;;
  esac
}

resolve_mode

CONTAINER_DUMP_BIN=""
if [ "$MODE" = "docker" ]; then
  CONTAINER_DUMP_BIN="$(docker exec "$CONTAINER" sh -c 'command -v mysqldump || command -v mariadb-dump' 2>/dev/null)" || CONTAINER_DUMP_BIN=""
  if [ -z "$CONTAINER_DUMP_BIN" ]; then
    fail "容器 ${CONTAINER} 内未找到 mysqldump / mariadb-dump（容器是否在运行？）"
  fi
fi

if [ "$ZIP_TYPE" = "gz" ] && ! command -v gzip >/dev/null 2>&1; then
  fail "压缩格式 gz 需要 gzip 命令，但未找到（可改用 -z plain）"
fi

mkdir -p "$BACKUP_DIR" || fail "创建备份输出目录失败：${BACKUP_DIR}"

# --- 输出概要 ---
log "====================================="
log "🗄 MySQL 备份开始"
log "🧭 运行模式：${MODE}"
if [ "$MODE" = "docker" ]; then
  log "🐳 容器：${CONTAINER}（dump 命令：${CONTAINER_DUMP_BIN}）"
fi
log "🖥 连接：${DB_USER}@${HOST}:${PORT}"
log "📚 数据库：${DATABASES}"
log "📆 日期：${DATE_STR} ${TIME_STR}"
log "📂 输出目录：${BACKUP_DIR}"
log "📦 压缩格式：${ZIP_TYPE}"
log "🪵 日志文件：${LOG_FILE}"
if [ "$PASS_FROM_CLI" = "1" ]; then
  log "[警告] 密码通过 -p 传入，可能出现在进程列表中；建议改用 -a 密码文件"
fi
log "====================================="

# --- 组装命令 ---
CONN_ARGS=(-h "$HOST" -P "$PORT" -u "$DB_USER")
BASE_ARGS=(--single-transaction --quick --skip-lock-tables --routines --triggers --events --no-tablespaces --default-character-set=utf8mb4)
DB_ARGS=()
if [ "$DATABASES" = "all" ]; then
  DB_ARGS=(--all-databases)
else
  RAW_DBS=()
  IFS=',' read -r -a RAW_DBS <<< "$DATABASES"
  DB_LIST=()
  n_db=0
  for d in "${RAW_DBS[@]}"; do
    if [ -n "$d" ]; then
      DB_LIST+=("$d")
      n_db=$((n_db + 1))
    fi
  done
  if [ "$n_db" -eq 0 ]; then
    fail "数据库列表为空：${DATABASES}"
  fi
  DB_ARGS=(--databases "${DB_LIST[@]}")
fi

DUMP_CMD=()
if [ "$MODE" = "docker" ]; then
  DUMP_CMD=(docker exec)
  if [ -n "$DB_PASS" ]; then
    DUMP_CMD+=(-e "MYSQL_PWD=${DB_PASS}")
  fi
  DUMP_CMD+=("$CONTAINER" "$CONTAINER_DUMP_BIN")
else
  if [ -n "$DB_PASS" ]; then
    DUMP_CMD=(env "MYSQL_PWD=${DB_PASS}" mysqldump)
  else
    DUMP_CMD=(mysqldump)
  fi
fi

# --- 执行备份 ---
log "[1/2] 执行 mysqldump（--single-transaction，不锁表）..."
DUMP_RC=0
GZIP_RC=0
if [ "$ZIP_TYPE" = "gz" ]; then
  "${DUMP_CMD[@]}" "${BASE_ARGS[@]}" "${CONN_ARGS[@]}" "${DB_ARGS[@]}" 2>>"$LOG_FILE" | gzip -c > "$TMP_FILE" 2>>"$LOG_FILE"
  PIPE_RCS=("${PIPESTATUS[@]}")
  DUMP_RC="${PIPE_RCS[0]:-1}"
  GZIP_RC="${PIPE_RCS[1]:-1}"
else
  "${DUMP_CMD[@]}" "${BASE_ARGS[@]}" "${CONN_ARGS[@]}" "${DB_ARGS[@]}" > "$TMP_FILE" 2>>"$LOG_FILE"
  DUMP_RC=$?
fi

if [ "$DUMP_RC" -ne 0 ]; then
  log "[错误] mysqldump 执行失败（退出码 ${DUMP_RC}），详见日志：${LOG_FILE}"
  log "[提示] 临时文件保留供排查：${TMP_FILE}"
  exit 1
fi
if [ "$GZIP_RC" -ne 0 ]; then
  log "[错误] gzip 压缩失败（退出码 ${GZIP_RC}）"
  log "[提示] 临时文件保留供排查：${TMP_FILE}"
  exit 1
fi
if [ ! -s "$TMP_FILE" ]; then
  log "[错误] 归档文件为空：${TMP_FILE}"
  exit 1
fi

# --- 完整性校验 ---
log "[2/2] 校验归档完整性（会读一遍整个压缩包）..."
VERIFY_OK=0
TAIL_OUT=""
if [ "$ZIP_TYPE" = "gz" ]; then
  # gzip -dc 读到结尾会做 CRC 校验，失败则管道退出码非零（pipefail）
  if TAIL_OUT="$(gzip -dc "$TMP_FILE" 2>>"$LOG_FILE" | tail -n 20)"; then
    case "$TAIL_OUT" in
      *"Dump completed"*) VERIFY_OK=1 ;;
    esac
  fi
else
  TAIL_OUT="$(tail -n 20 "$TMP_FILE" 2>>"$LOG_FILE")"
  case "$TAIL_OUT" in
    *"Dump completed"*) VERIFY_OK=1 ;;
  esac
fi

if [ "$VERIFY_OK" -ne 1 ]; then
  log "[错误] 归档校验失败（gzip 损坏或被截断，或缺少 'Dump completed' 结束标记）"
  log "[提示] 临时文件保留供排查：${TMP_FILE}"
  exit 1
fi

if ! mv -f "$TMP_FILE" "$FINAL_PATH"; then
  log "[错误] 无法将临时文件移动到最终路径：${FINAL_PATH}"
  log "[提示] 临时文件保留供排查：${TMP_FILE}"
  exit 1
fi

SIZE="$(du -h "$FINAL_PATH" 2>/dev/null | awk '{print $1}')" || SIZE=""
log "-------------------------------------"
log "✅ 备份完成：${FINAL_PATH}"
log "📚 压缩格式：${ZIP_TYPE}"
log "📏 归档大小：${SIZE:-未知}"
log "====================================="
