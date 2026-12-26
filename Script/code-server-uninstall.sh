#!/usr/bin/env bash
# code-server 卸载与残留清理脚本（适用于 Debian/Ubuntu 系及常见 Linux 发行版）
# 用法: sudo bash code-server-uninstall.sh [--apply] [--no-backup]
#   默认 dry-run：只列出将要执行的操作，不改动任何文件
#   --apply      真正执行卸载与清理
#   --no-backup  不备份 ~/.config/code-server 与 User 设置（默认备份到 /root/code-server-backup-<时间>.tar.gz）

set -uo pipefail

APPLY=0
BACKUP=1
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    --no-backup) BACKUP=0 ;;
    -h|--help)
      sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "未知参数: $arg（可用: --apply --dry-run --no-backup --help）" >&2
      exit 2 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "需要 root 权限运行：sudo bash $0 $*" >&2
  exit 2
fi

SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"

if [ -t 1 ]; then
  C_B=$'\e[1m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_0=$'\e[0m'
else
  C_B=; C_G=; C_Y=; C_R=; C_0=
fi

info() { printf '  %s\n' "$*"; }
warn() { printf '  %s%s%s\n' "$C_Y" "$*" "$C_0"; }
ok()   { printf '  %s%s%s\n' "$C_G" "$*" "$C_0"; }
bad()  { printf '  %s%s%s\n' "$C_R" "$*" "$C_0"; }

if [ "$APPLY" -eq 1 ]; then
  printf '%s== code-server 卸载清理 · 执行模式（--apply）==%s\n' "$C_B" "$C_0"
else
  printf '%s== code-server 卸载清理 · 预演模式（dry-run，不做任何修改）==%s\n' "$C_B" "$C_0"
fi

# ---------------------------------------------------------------- 用户列表
USERS=()
while IFS=: read -r uname _ uuid _ _ uhome _; do
  case "$uuid" in ''|*[!0-9]*) continue ;; esac
  if [ "$uuid" -ne 0 ] && [ "$uuid" -lt 1000 ]; then continue; fi
  [ -d "$uhome" ] || continue
  USERS+=("$uname:$uuid:$uhome")
done < <(getent passwd 2>/dev/null)

# ---------------------------------------------------------------- 收集待删路径
RM_PATHS=()
add_rm() {
  local p="$1" q
  [ -e "$p" ] || [ -L "$p" ] || return 0
  if [ "${#RM_PATHS[@]}" -gt 0 ]; then
    for q in "${RM_PATHS[@]}"; do
      [ "$q" = "$p" ] && return 0
    done
  fi
  RM_PATHS+=("$p")
}

add_globs() {
  local pat
  for pat in "$@"; do
    # shellcheck disable=SC2086
    for f in $pat; do
      add_rm "$f"
    done
  done
}

echo
echo "${C_B}[1/7] 识别安装方式与版本${C_0}"

# 包管理器安装（deb / rpm）
PKG_MGR=""
if command -v dpkg-query >/dev/null 2>&1; then
  if dpkg-query -W -f='${Status}' code-server 2>/dev/null | grep -q 'install ok installed'; then
    PKG_MGR="deb"
  fi
fi
if [ -z "$PKG_MGR" ] && command -v rpm >/dev/null 2>&1; then
  if rpm -q code-server >/dev/null 2>&1; then
    PKG_MGR="rpm"
  fi
fi
case "$PKG_MGR" in
  deb) info "发现 deb 包安装：dpkg 记录 code-server 已安装" ;;
  rpm) info "发现 rpm 包安装：rpm 记录 code-server 已安装" ;;
  *)   info "未发现 deb/rpm 包安装记录" ;;
esac

# 版本
CS_VERSION=""
for f in /usr/lib/code-server/package.json /usr/local/lib/code-server/package.json; do
  if [ -r "$f" ]; then
    CS_VERSION="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -n1)"
    [ -n "$CS_VERSION" ] && break
  fi
done
if [ -n "$CS_VERSION" ]; then
  info "已安装版本：$CS_VERSION"
fi

# 监听端口（读 config.yaml 的 bind-addr，删除前记录用于事后复查）
CS_PORT=""
for u in "${USERS[@]:-}"; do
  [ -n "$u" ] || continue
  IFS=: read -r uname uuid uhome <<< "$u"
  cfg="$uhome/.config/code-server/config.yaml"
  if [ -r "$cfg" ]; then
    addr="$(awk -F'bind-addr:' '/^[[:space:]]*bind-addr:/ {v=$2; gsub(/["\047[:space:]]/, "", v); print v; exit}' "$cfg")"
    CS_PORT="${addr##*:}"
    [ -n "$CS_PORT" ] && break
  fi
done

echo
echo "${C_B}[2/7] 停止并禁用 systemd 服务${C_0}"
SYSTEM_UNITS=()
while IFS= read -r unit; do
  [ -n "$unit" ] || continue
  case "$unit" in *.service|*.socket|*.timer) SYSTEM_UNITS+=("$unit") ;; esac
done < <(systemctl list-units --all --no-legend 'code-server*' 2>/dev/null | awk '{print $1}')

if [ "${#SYSTEM_UNITS[@]}" -gt 0 ]; then
  for unit in "${SYSTEM_UNITS[@]}"; do
    info "系统级单元运行中/已加载：$unit"
  done
else
  info "无运行中的系统级 code-server 单元"
fi

# 用户级 systemd 单元
USER_UNITS=()
for u in "${USERS[@]:-}"; do
  [ -n "$u" ] || continue
  IFS=: read -r uname uuid uhome <<< "$u"
  if [ -d "$uhome/.config/systemd/user" ]; then
    for f in "$uhome"/.config/systemd/user/code-server*.service \
             "$uhome"/.config/systemd/user/code-server*.socket \
             "$uhome"/.config/systemd/user/code-server*.timer; do
      if [ -e "$f" ] || [ -L "$f" ]; then
        USER_UNITS+=("$uname:$uuid:$f")
      fi
    done
  fi
done
if [ "${#USER_UNITS[@]}" -gt 0 ]; then
  for e in "${USER_UNITS[@]}"; do
    info "用户级单元文件：${e#*:*:}"
  done
else
  info "无用户级 code-server 单元文件"
fi

echo
echo "${C_B}[3/7] 检测 code-server 进程${C_0}"
find_cs_pids() {
  local p cmd
  for p in $(pgrep -f 'code-server' 2>/dev/null); do
    [ "$p" = "$$" ] && continue
    cmd="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null || true)"
    [ -n "$cmd" ] || continue
    case "$cmd" in
      *"$SCRIPT_PATH"*|*code-server-uninstall*) continue ;;
      pgrep*|grep*) continue ;;
    esac
    printf '%s\n' "$p"
  done
}
CS_PIDS=()
while IFS= read -r p; do
  [ -n "$p" ] && CS_PIDS+=("$p")
done < <(find_cs_pids)
if [ "${#CS_PIDS[@]}" -gt 0 ]; then
  for p in "${CS_PIDS[@]}"; do
    cmd="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null || true)"
    info "PID $p: ${cmd:0:120}"
  done
else
  info "无 code-server 进程"
fi

echo
echo "${C_B}[4/7] 检测 Docker 安装${C_0}"
DOCKER_C=(); DOCKER_I=(); DOCKER_V=()
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  while IFS= read -r cid; do
    [ -n "$cid" ] && DOCKER_C+=("$cid")
  done < <( { docker ps -aq --filter 'ancestor=codercom/code-server' 2>/dev/null
              docker ps -a --format '{{.ID}} {{.Names}} {{.Image}}' 2>/dev/null | awk 'tolower($0) ~ /code-server/ {print $1}'; } | sort -u )
  while IFS= read -r iid; do
    [ -n "$iid" ] && DOCKER_I+=("$iid")
  done < <( docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' 2>/dev/null | awk 'tolower($1) ~ /code-server/ {print $2}' | sort -u )
  while IFS= read -r vid; do
    [ -n "$vid" ] && DOCKER_V+=("$vid")
  done < <( docker volume ls -q 2>/dev/null | awk 'tolower($0) ~ /code-server/' | sort -u )
  if [ "${#DOCKER_C[@]}" -eq 0 ] && [ "${#DOCKER_I[@]}" -eq 0 ] && [ "${#DOCKER_V[@]}" -eq 0 ]; then
    info "Docker 运行中，但未发现 code-server 容器/镜像/卷"
  else
    for c in "${DOCKER_C[@]:-}"; do [ -n "$c" ] && info "容器：$c（将 docker rm -f）"; done
    for i in "${DOCKER_I[@]:-}"; do [ -n "$i" ] && info "镜像：$i（将 docker rmi）"; done
    for v in "${DOCKER_V[@]:-}"; do [ -n "$v" ] && warn "数据卷：$v（将 docker volume rm，卷内可能含工作区数据）"; done
  fi
else
  info "未检测到可用的 Docker"
fi

echo
echo "${C_B}[5/7] 收集残留文件${C_0}"

# 5.1 系统级安装目录与二进制
add_rm /usr/lib/code-server
add_rm /usr/local/lib/code-server
add_rm /opt/code-server
add_rm /usr/share/code-server
add_rm /usr/bin/code-server
add_rm /usr/local/bin/code-server
add_rm /bin/code-server
add_rm /etc/code-server
add_rm /var/lib/code-server
add_rm /var/log/code-server
add_rm /usr/share/bash-completion/completions/code-server
add_rm /etc/bash_completion.d/code-server
add_rm /usr/share/zsh/vendor-completions/_code-server
add_rm /usr/share/fish/vendor_completions.d/code-server.fish

# 5.2 systemd 单元文件与 enable 产生的软链接
for d in /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system /run/systemd/system /etc/systemd/user /usr/lib/systemd/user; do
  [ -d "$d" ] || continue
  for f in "$d"/code-server*.service "$d"/code-server*.socket "$d"/code-server*.timer "$d"/code-server*.service.d; do
    add_rm "$f"
  done
  for f in "$d"/*.wants/code-server*; do
    add_rm "$f"
  done
done

# 5.3 全局 npm 安装
add_globs "/usr/lib/node_modules/code-server" "/usr/lib/node_modules/code-server-*" \
          "/usr/local/lib/node_modules/code-server" "/usr/local/lib/node_modules/code-server-*"

# 5.4 各用户：数据、配置、缓存、独立版安装目录、npm 安装、用户级 systemd
for u in "${USERS[@]:-}"; do
  [ -n "$u" ] || continue
  IFS=: read -r uname uuid uhome <<< "$u"
  add_rm "$uhome/.local/share/code-server"
  add_rm "$uhome/.config/code-server"
  add_rm "$uhome/.cache/code-server"
  add_rm "$uhome/.local/bin/code-server"
  add_globs "$uhome/.local/lib/code-server-*" \
            "$uhome/.nvm/versions/node/*/lib/node_modules/code-server" \
            "$uhome/.nvm/versions/node/*/bin/code-server" \
            "$uhome/.npm-global/lib/node_modules/code-server" \
            "$uhome/.npm-global/bin/code-server" \
            "$uhome/.local/lib/node_modules/code-server" \
            "$uhome"/.config/systemd/user/code-server*.service \
            "$uhome"/.config/systemd/user/code-server*.socket \
            "$uhome"/.config/systemd/user/code-server*.timer \
            "$uhome"/.config/systemd/user/code-server*.service.d \
            "$uhome"/.config/systemd/user/*.wants/code-server*
done

if [ "${#RM_PATHS[@]}" -gt 0 ]; then
  for p in "${RM_PATHS[@]}"; do
    if [ -L "$p" ]; then
      info "软链接  $p"
    elif [ -d "$p" ]; then
      info "目录    $p"
    else
      info "文件    $p"
    fi
  done
else
  info "未发现残留文件"
fi

echo
echo "${C_B}[6/7] 执行${C_0}"

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_DEST="/root/code-server-backup-$TS.tar.gz"

if [ "$APPLY" -ne 1 ]; then
  info "预演：不会创建备份、不会停服务、不会删除任何文件"
  [ "$BACKUP" -eq 1 ] && info "（执行时将把 ~/.config/code-server 与 User 设置备份到 $BACKUP_DEST）"
else
  # 6.1 备份
  if [ "$BACKUP" -eq 1 ]; then
    BK_ITEMS=()
    for u in "${USERS[@]:-}"; do
      [ -n "$u" ] || continue
      IFS=: read -r uname uuid uhome <<< "$u"
      [ -d "$uhome/.config/code-server" ] && BK_ITEMS+=("$uhome/.config/code-server")
      [ -d "$uhome/.local/share/code-server/User" ] && BK_ITEMS+=("$uhome/.local/share/code-server/User")
    done
    if [ "${#BK_ITEMS[@]}" -gt 0 ]; then
      if tar czf "$BACKUP_DEST" \
           --exclude='*/workspaceStorage' --exclude='*/History' --exclude='*/globalStorage' \
           --exclude='*/logs' --exclude='*/CachedData' \
           "${BK_ITEMS[@]}" 2>/dev/null; then
        ok "已备份配置：$BACKUP_DEST"
      else
        warn "备份失败（不影响卸载），继续"
      fi
    else
      info "无配置可备份（~/.config/code-server 与 User 设置均不存在）"
    fi
  fi

  # 6.2 停止并禁用系统级服务
  for unit in "${SYSTEM_UNITS[@]:-}"; do
    [ -n "$unit" ] || continue
    systemctl disable --now "$unit" >/dev/null 2>&1 || systemctl stop "$unit" >/dev/null 2>&1 || true
    info "已停止/禁用：$unit"
  done

  # 6.3 停止用户级服务
  for u in "${USERS[@]:-}"; do
    [ -n "$u" ] || continue
    IFS=: read -r uname uuid uhome <<< "$u"
    if [ -d "/run/user/$uuid" ]; then
      runuser -u "$uname" -- env XDG_RUNTIME_DIR="/run/user/$uuid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uuid/bus" \
        systemctl --user disable --now code-server.service code-server.socket >/dev/null 2>&1 || true
    fi
  done

  # 6.4 结束残留进程
  if [ "${#CS_PIDS[@]}" -gt 0 ]; then
    for p in "${CS_PIDS[@]}"; do kill -TERM "$p" 2>/dev/null || true; done
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      alive=0
      for p in "${CS_PIDS[@]}"; do
        kill -0 "$p" 2>/dev/null && alive=1
      done
      [ "$alive" -eq 0 ] && break
      sleep 0.2
    done
    for p in "${CS_PIDS[@]}"; do
      kill -0 "$p" 2>/dev/null && kill -KILL "$p" 2>/dev/null || true
    done
    info "已结束 ${#CS_PIDS[@]} 个 code-server 进程"
  fi

  # 6.5 包管理器卸载
  case "$PKG_MGR" in
    deb)
      if DEBIAN_FRONTEND=noninteractive apt-get purge -y code-server >/dev/null 2>&1; then
        ok "apt-get purge code-server 完成"
      elif dpkg --purge code-server >/dev/null 2>&1; then
        ok "dpkg --purge code-server 完成"
      else
        warn "apt/dpkg 卸载 code-server 返回失败，后续按文件清理继续"
      fi
      ;;
    rpm)
      if command -v dnf >/dev/null 2>&1 && dnf remove -y code-server >/dev/null 2>&1; then
        ok "dnf remove code-server 完成"
      elif command -v yum >/dev/null 2>&1 && yum remove -y code-server >/dev/null 2>&1; then
        ok "yum remove code-server 完成"
      elif rpm -e code-server >/dev/null 2>&1; then
        ok "rpm -e code-server 完成"
      else
        warn "rpm 卸载 code-server 返回失败，后续按文件清理继续"
      fi
      ;;
  esac

  # 6.6 Docker 清理
  for c in "${DOCKER_C[@]:-}"; do
    [ -n "$c" ] || continue
    docker rm -f "$c" >/dev/null 2>&1 && info "已删除容器：$c"
  done
  for i in "${DOCKER_I[@]:-}"; do
    [ -n "$i" ] || continue
    docker rmi "$i" >/dev/null 2>&1 && info "已删除镜像：$i"
  done
  for v in "${DOCKER_V[@]:-}"; do
    [ -n "$v" ] || continue
    docker volume rm "$v" >/dev/null 2>&1 && info "已删除数据卷：$v"
  done

  # 6.7 删除残留文件
  if [ "${#RM_PATHS[@]}" -gt 0 ]; then
    for p in "${RM_PATHS[@]}"; do
      if [ -e "$p" ] || [ -L "$p" ]; then
        rm -rf -- "$p" && info "已删除：$p"
      fi
    done
  fi

  # 6.8 刷新 systemd
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl reset-failed >/dev/null 2>&1 || true
  for u in "${USERS[@]:-}"; do
    [ -n "$u" ] || continue
    IFS=: read -r uname uuid uhome <<< "$u"
    if [ -d "/run/user/$uuid" ]; then
      runuser -u "$uname" -- env XDG_RUNTIME_DIR="/run/user/$uuid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uuid/bus" \
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
  done
fi

echo
echo "${C_B}[7/7] 残留复查${C_0}"

if command -v code-server >/dev/null 2>&1; then
  bad "PATH 中仍存在 code-server：$(command -v code-server)"
else
  ok "PATH 中已无 code-server"
fi

UNIT_LEFT="$(systemctl list-unit-files --no-legend 'code-server*' 2>/dev/null || true)"
if [ -n "$UNIT_LEFT" ]; then
  warn "systemd 中仍有单元记录："
  printf '%s\n' "$UNIT_LEFT" | sed 's/^/    /'
else
  ok "systemd 中已无 code-server 单元"
fi

if [ -n "$CS_PORT" ] && command -v ss >/dev/null 2>&1; then
  LISTEN="$(ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E "[:.]${CS_PORT}$" || true)"
  if [ -n "$LISTEN" ]; then
    warn "端口 $CS_PORT 仍在监听（非 code-server 进程占用属正常）："
    printf '%s\n' "$LISTEN" | sed 's/^/    /'
  else
    ok "端口 $CS_PORT 已无监听"
  fi
fi

if [ "$APPLY" -eq 1 ]; then
  echo
  echo "文件系统扫描（根文件系统及独立挂载的 /home /root /usr /var /opt /srv）："
  FOUND=0
  scan_one() {
    local root="$1" line
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$line" in
        *"/code-server-backup-"*.tar.gz|*"/code-server-uninstall.sh") continue ;;
      esac
      printf '  %s\n' "$line"
      FOUND=$((FOUND + 1))
    done < <(find "$root" -xdev \( -path /proc -o -path /sys -o -path /run -o -path /dev -o -path /tmp -o -path /var/lib/docker \) -prune -o -iname '*code-server*' -print 2>/dev/null)
  }
  scan_one /
  for m in /home /root /usr /var /opt /srv; do
    if [ -d "$m" ] && mountpoint -q "$m" 2>/dev/null; then
      scan_one "$m"
    fi
  done
  if [ "$FOUND" -eq 0 ]; then
    ok "未发现 code-server 残留文件"
  else
    warn "发现 $FOUND 项含 code-server 字样的路径（如上，请人工确认是否为残留）"
  fi
fi

echo
if [ "$APPLY" -eq 1 ]; then
  echo "${C_G}${C_B}完成。${C_0}"
  [ -f "$BACKUP_DEST" ] && echo "配置备份：$BACKUP_DEST（确认无用后可删除：rm -f $BACKUP_DEST）"
  echo "提示：journald 中仍留有历史日志（code-server 相关），会按系统日志策略自然轮转；如需立即清空可执行 journalctl --vacuum-time=1s（会清掉全部服务日志，谨慎）。"
else
  echo "${C_Y}以上为预演结果，未做任何改动。确认无误后执行：${C_0}"
  echo "  sudo bash $SCRIPT_PATH --apply"
fi
