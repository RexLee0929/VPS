# Script/ — 备份脚本

本目录两个独立备份脚本，各管一类对象，互不依赖：

| 脚本 | 备份对象 | 关键特点 | 运行身份 |
| --- | --- | --- | --- |
| [`backup.sh`](#backupsh--docker-compose-项目备份) | Docker Compose 项目目录 / 普通目录 | 停服务 → rsync → 起服务 → 压缩校验；失败自动把 compose 拉起来 | root（或可执行 `docker compose` 的用户） |
| [`mysql-backup.sh`](#mysql-backupsh--mysqlmariadb-备份) | MySQL / MariaDB（本机或 Docker 容器） | `--single-transaction` 一致性快照、校验后原子改名、自动识别本机/容器 | root 或可连 MySQL 的普通用户 |

## 下载

```bash
curl -fsSL -O https://raw.githubusercontent.com/RexLee0929/VPS/main/Script/backup.sh
curl -fsSL -O https://raw.githubusercontent.com/RexLee0929/VPS/main/Script/mysql-backup.sh
chmod +x backup.sh mysql-backup.sh
```

- `backup.sh` 依赖：`bash`、`rsync`、`tar`、`gzip`（可选 `pigz` 加速压缩，`zip`/`unzip` 用于 zip 格式）。
- `mysql-backup.sh` 依赖：本机模式需要 `mysqldump`（以及 `mysql` 或 `mysqladmin` 做连通性预检）；Docker 模式需要 `docker`；压缩需要 `gzip`。

---

## backup.sh — Docker Compose 项目备份

v1.1。把一个目录（通常是 Docker Compose 项目目录）停服务后完整复制、打包、校验，再把服务拉起来。

### 快速开始

```bash
# Compose 项目（自动 docker compose down / up）
bash backup.sh -b /home/Config -f /home/Backup/NetCup

# 纯目录备份（不做 docker 操作）
bash backup.sh -b /data/static -c no

# 保留符号链接结构（不跟随）
bash backup.sh -b /home/Config -L no

# 备份后只保留最近 30 天的旧归档
bash backup.sh -b /home/Config -f /home/Backup/NetCup -k 30
```

### 参数

| 参数 | 说明 | 默认 |
| --- | --- | --- |
| `-b <路径>` | **必填**：被备份目录 | — |
| `-p <路径>` | 临时工作目录 | `/home/Backup/temp` |
| `-f <目录>` | 归档输出目录 | `/home/Backup` |
| `-z <格式>` | `tar.gz` 或 `zip`（zip 不可用/失败自动回退 tar.gz） | `tar.gz` |
| `-d <yes\|no>` | 成功后是否删除临时目录 | `yes` |
| `-l <文件>` | 日志文件 | `/home/log/Backup.log` |
| `-c <yes\|no>` | 是否按 Docker Compose 项目处理（目录内无 compose 文件会自动降级为 `no`） | `yes` |
| `-L <yes\|no>` | 是否跟随符号链接（`yes` 存实体文件，`no` 保留链接） | `yes` |
| `-k <天数>` | 删除多少天前的旧归档（`0` = 不清理） | `0` |

### 执行流程

1. 盘点符号链接：内部链接、外部链接、容器内路径链接、悬空链接分别统计并写日志。
2. `-c yes` 时进入项目目录执行 `docker compose down`；`-c no` 跳过。
3. `rsync -a`（`-L yes` 时加 `-L`）复制到临时目录；rsync 退出码 `23`（跳过部分条目）按"部分成功"继续，其余非 0 视为失败。
4. `-L yes` 时把被跳过的"容器内路径"链接（如 `/data/...`）按原样补回临时副本，恢复后容器内仍有效。
5. `docker compose up -d` 拉起服务。
6. 打包压缩：`tar.gz` 优先用 `pigz`，否则 `tar -czf`；`zip` 用 `zip -r`。
7. 完整性校验：`tar -tzf` 或 `unzip -t` 读一遍归档。
8. `-d yes` 时清理临时目录；`-k > 0` 时按 `-mtime` 删除旧 `.tar.gz` / `.zip`。

无论哪一步失败（包括 `rsync`、压缩、校验失败），脚本退出时都会检查服务是否停过，是则自动 `docker compose up -d` 恢复；恢复失败会在日志中给出需要手动执行的命令。

### 输出与恢复

- 文件名：`<YYYYMMDD> <项目名>.tar.gz`（或 `.zip`），例如 `20261226 Config.tar.gz`。文件名含空格，命令里记得加引号。
- 归档顶层目录就是项目目录名（如 `Config/`）。
- 恢复：

```bash
# 先停掉原项目（如有）
cd /home/Config && docker compose down

# 解压到项目父目录覆盖
cd /home
tar -xzf "/home/Backup/NetCup/20261226 Config.tar.gz"
# 或 zip：unzip "/home/Backup/NetCup/20261226 Config.zip"

cd /home/Config && docker compose up -d
```

### 定时任务

```cron
30 3 * * * /root/Script/backup.sh -b /home/Config -f /home/Backup/NetCup >/dev/null 2>&1
```

脚本自己写日志到 `-l` 指定的文件；cron 行重定向到 `/dev/null` 即可，排查看日志。cron 环境 `PATH` 较短，建议脚本用绝对路径、crontab 用 root 或已加入 docker 组的用户。

### 注意事项

- 备份期间 compose 服务会短暂停止（`down` 到 `up` 之间），请在低峰期执行。
- `-L yes` 会把外部链接（如 `/etc/letsencrypt/live/x`）按实体文件打包，恢复后是真实文件；`-L no` 保留链接，但恢复环境必须存在相同目标，否则链接失效。
- 临时目录需要能容纳整个项目副本，脚本会检查可用空间并在不足 1 GB 时告警。
- 失败时临时目录会保留（`-d` 只影响成功后），排查完可手动清理。
- `-k` 清理会删除输出目录下所有 `*.tar.gz` / `*.zip`（不限脚本生成的文件），若目录里混放其他归档请谨慎设置或保持 `0`。

---

## mysql-backup.sh — MySQL/MariaDB 备份

v1.0。用 `mysqldump` 导出逻辑备份（SQL 文本），支持 MySQL 直接跑在本机或跑在 Docker 容器里，可进 crontab。

### 准备备份账号（建议单独建号，不用 root）

phpMyAdmin 里创建用户后，在"全局权限"只勾选：`SELECT`、`SHOW VIEW`、`TRIGGER`、`EVENT`、`LOCK TABLES`；MySQL 8.0.20+ 再加 `SHOW_ROUTINE`。不要勾任何写权限。等价 SQL：

```sql
-- MySQL 8.0.20+（MariaDB / 5.7 去掉 SHOW_ROUTINE）
CREATE USER 'backup'@'localhost' IDENTIFIED BY '强密码';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, SHOW_ROUTINE ON *.* TO 'backup'@'localhost';
FLUSH PRIVILEGES;
```

密码文件：**第一行就是密码**，不要写 `password=`、不要加引号；脚本只读第一行并去掉行尾 `\r`；密码前后空格会保留。

```bash
printf '%s\n' '你的密码' > /root/.mysql_backup_pwd
chmod 600 /root/.mysql_backup_pwd
```

### 快速开始

```bash
# 本机 MySQL（auto 自动判断），默认备份所有库
bash mysql-backup.sh -u backup -a /root/.mysql_backup_pwd

# 只备份指定库（逗号分隔）
bash mysql-backup.sh -u backup -a /root/.mysql_backup_pwd -b app_db,nextcloud

# Docker 容器里的 MySQL（auto 连不上本机时会自动找 mysql/mariadb 容器）
bash mysql-backup.sh -u backup -a /root/.mysql_backup_pwd -m docker -c mysql

# 不压缩，输出纯文本 .sql
bash mysql-backup.sh -u backup -a /root/.mysql_backup_pwd -z plain

# 查看帮助
bash mysql-backup.sh -H
```

### 参数

| 参数 | 说明 | 默认 |
| --- | --- | --- |
| `-h <主机>` | MySQL 主机 | `127.0.0.1` |
| `-P <端口>` | MySQL 端口 | `3306` |
| `-u <用户>` | MySQL 用户 | `root` |
| `-p <密码>` | 明文密码（会出现在进程列表，不推荐） | 无 |
| `-a <文件>` | 密码文件（第一行即密码） | 无 |
| `-b <库>` | `all` 或逗号分隔的库名 | `all` |
| `-f <目录>` | 输出目录 | `/home/Backup/MySQL` |
| `-z <格式>` | `gz`（`.sql.gz`）或 `plain`（`.sql`） | `gz` |
| `-l <文件>` | 日志文件 | `/home/log/MySQL-Backup.log` |
| `-m <模式>` | `auto` / `local` / `docker` | `auto` |
| `-c <容器名>` | Docker 容器名（`-m docker` 时；不填自动探测） | 自动 |
| `-H` | 显示帮助 | — |

密码优先级：`-p` > `-a` 密码文件 > 环境变量 `MYSQL_BACKUP_PASSWORD`；都没有则尝试无密码连接（如本机 root socket 认证）。

### 运行模式（`-m auto` 的判断逻辑）

| 场景 | 行为 |
| --- | --- |
| `-h` 是本机地址（`127.0.0.1` / `localhost` / `::1`）且本机 `mysql` 客户端能连通 | 本机模式：直接调用 `mysqldump` |
| 本机连不上（未装客户端或连接失败） | 探测运行中的 `mysql`/`mariadb` 容器（排除 exporter/prometheus），用 `docker exec` 在容器内执行 `mysqldump` 或 `mariadb-dump` |
| `-h` 是远程主机 | 强制本机客户端连接远程，不做容器探测 |

`-m local` / `-m docker` 可跳过自动判断，强制指定模式。Docker 模式下未显式指定 `-h` 时使用 `localhost`（走容器内 socket）。

### 导出参数与校验

- `mysqldump --single-transaction --quick --skip-lock-tables --routines --triggers --events --no-tablespaces --default-character-set=utf8mb4`，InnoDB 不锁表。
- 先写入隐藏临时文件 `.<文件名>.part`，通过校验后再 `mv` 为正式文件；失败时保留 `.part` 供排查，正式文件名不会出现半成品。
- 校验：gzip 解压读一遍（同时完成 CRC 校验）+ 检查结尾 `Dump completed` 标记；同时检查 `mysqldump` 与 `gzip` 管道两端的退出码。
- 文件名：`<库名或all>_YYYYMMDDHHMMSS.sql.gz`（`-z plain` 为 `.sql`），例如 `all_20261226213515.sql.gz`、`app_db_20261226213515.sql.gz`。
- **不自动清理旧备份**，由外部同步/归档任务（如 OneDrive）负责。
- `flock` 锁文件 `/tmp/mysql-backup-$(id -u).lock`，防止 cron 重叠触发；检测到已有实例运行时直接退出。
- 退出码：`0` 成功 / `1` 失败 / `2` 参数错误。

### 恢复

```bash
# gz
gunzip -c all_20261226213515.sql.gz | mysql --default-character-set=utf8mb4 -u root -p

# plain
mysql --default-character-set=utf8mb4 -u root -p < all_20261226213515.sql

# 只恢复某一个库（单库备份文件）
gunzip -c app_db_20261226213515.sql.gz | mysql --default-character-set=utf8mb4 -u root -p
```

### 定时任务

```cron
30 3 * * * /usr/local/bin/mysql-backup.sh -u backup -a /root/.mysql_backup_pwd -f /home/Backup/MySQL >/dev/null 2>&1
```

脚本自己写日志（`-l`，默认 `/home/log/MySQL-Backup.log`），cron 行重定向到 `/dev/null` 即可。crontab 中的路径建议写绝对路径，密码用 `-a` 文件而不是 `-p`。

### 注意事项

- `-p` 明文密码会出现在进程列表和 shell 历史里，只建议临时调试用；长期运行一律用 `-a` 密码文件（`chmod 600`）。
- `-b all` 会包含 `mysql` 系统库，恢复时注意不要误覆盖目标实例的用户权限表；只备份业务库时用 `-b db1,db2` 更安全。
- Docker 模式下如果从宿主机 TCP 连容器映射端口（`-m local -h 127.0.0.1`），MySQL 看到的来源是 Docker 网桥网关地址，备份账号的 host 需匹配（如 `'backup'@'172.17.0.1'` 或 `'backup'@'%'`）；用默认 `docker exec` 方式则连接源是容器内 `localhost`，建 `'backup'@'localhost'` 即可。
- `-z gz` 校验会完整解压一遍归档，大库会多花一些时间，换来截断/损坏可被及时发现。
- 本脚本是逻辑备份（SQL 文本），适合中小规模库（几十 GB 以内）；超大库或要求分钟级恢复的物理热备需另用 Percona XtraBackup 等工具。
- 两个脚本的日志、备份目录都不应放进公开仓库；密码文件权限保持 `600`。

---

## 两个脚本怎么选

| 要备份的东西 | 用哪个 |
| --- | --- |
| Docker Compose 项目目录（含配置、数据卷挂载目录） | `backup.sh -b <项目目录>` |
| 普通目录（静态文件、配置等） | `backup.sh -b <目录> -c no` |
| MySQL / MariaDB 数据库 | `mysql-backup.sh -u <用户> -a <密码文件>` |
| 一个 compose 项目里既有配置又有 MySQL | 两个都跑：`backup.sh` 备文件，`mysql-backup.sh` 备库 |

两个脚本可以放进同一台机器的 crontab，错开时间执行即可。
