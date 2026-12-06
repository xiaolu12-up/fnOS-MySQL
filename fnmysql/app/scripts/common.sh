#!/usr/bin/env bash
# MySQL 应用公共函数库
#
# 功能：为 cmd/ 下的安装、配置、升级、启停脚本提供统一的路径、日志与进程函数。
# 用法：由 cmd/* 脚本 source，不单独执行。uninstall_* 脚本不 source 本文件，
#       因为卸载后期 target 目录可能已被移除。
# 约定：所有路径优先取飞牛 fnOS 注入的 TRIM_* 环境变量，未注入时回退到
#       /var/apps/<appname> 约定路径，便于在没有框架环境下调试。
#
# 说明：本文件被 source 时设置严格模式，调用方同样受约束。

set -euo pipefail

APP_NAME="${TRIM_APPNAME:-asia.xiaoxaio.mysql8}"
APP_BASE="/var/apps/${APP_NAME}"

APPDEST="${TRIM_APPDEST:-${APP_BASE}/target}"
PKGETC="${TRIM_PKGETC:-${APP_BASE}/etc}"
PKGVAR="${TRIM_PKGVAR:-${APP_BASE}/var}"
PKGTMP="${TRIM_PKGTMP:-${APP_BASE}/tmp}"

MYSQL_HOME="${APPDEST}/mysql"
MYSQLD="${MYSQL_HOME}/bin/mysqld"
MYSQL_BIN="${MYSQL_HOME}/bin/mysql"
MYSQLADMIN_BIN="${MYSQL_HOME}/bin/mysqladmin"
MYSQLDUMP_BIN="${MYSQL_HOME}/bin/mysqldump"
# MySQL 官方 tar.xz 随包分发，安装/升级后解压到 ${MYSQL_HOME}
MYSQL_ARCHIVE="${APPDEST}/mysql.tar.xz"

CNF="${PKGETC}/my.cnf"
DATA_DIR="${PKGVAR}/data"
RUN_DIR="${PKGVAR}/run"
LOG_DIR="${PKGVAR}/log"
FILE_DIR="${PKGVAR}/files"
LOG_FILE="${LOG_DIR}/app.log"
ERR_LOG="${LOG_DIR}/mysqld.err"
SOCKET="${RUN_DIR}/mysqld.sock"
PID_FILE="${RUN_DIR}/mysqld.pid"

# 仅当包内自带依赖库（app/lib）时才注入，避免覆盖系统库
if [[ -d "${APPDEST}/lib" ]]; then
    LD_LIBRARY_PATH="${APPDEST}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    export LD_LIBRARY_PATH
fi

umask 027

# 是否以 root 身份执行
is_root() {
    [[ "$(id -u 2>/dev/null)" == "0" ]]
}

# 以应用用户执行命令。
# run-as=package 时脚本通常已以应用用户运行；若以 root 执行（安装准备等），
# 通过 runuser 降权，避免 mysqld 以 root 启动。
run_as_app() {
    if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
        runuser -u "${TRIM_USERNAME}" -- "$@"
    else
        "$@"
    fi
}

# 创建运行所需目录，并在以 root 执行时修正属主
ensure_dirs() {
    mkdir -p "$PKGETC" "$PKGVAR" "$PKGTMP" "$RUN_DIR" "$LOG_DIR" "$FILE_DIR" 2>/dev/null || true
    if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
        chown -R "${TRIM_USERNAME}:${TRIM_GROUPNAME:-${TRIM_USERNAME}}" \
            "$PKGETC" "$PKGVAR" "$PKGTMP" 2>/dev/null || true
    fi
}

# 写应用日志（不写入敏感信息）
log_msg() {
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    printf '%s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE" 2>/dev/null || true
}

# 记录错误并写入用户可见日志，然后退出
fail() {
    log_msg "ERROR: $1"
    printf '%s\n' "$1" > "${TRIM_TEMP_LOGFILE:-/dev/null}" 2>/dev/null || true
    printf '%s\n' "$1" >&2
    exit 1
}

# 是否为非负整数
is_uint() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

# 应用包内的 MySQL 二进制以官方 mysql.tar.xz 形式随包分发。
# 首次安装、升级后（传入 force）或 target 下二进制缺失时，解压到 ${MYSQL_HOME}。
ensure_mysql_tree() {
    local force="${1:-}"
    if [[ "$force" != "force" ]] && [[ -x "$MYSQLD" ]]; then
        return 0
    fi
    [[ -f "$MYSQL_ARCHIVE" ]] || fail "应用包内缺少 MySQL 归档：${MYSQL_ARCHIVE}"
    command -v xz >/dev/null 2>&1 || fail "系统缺少 xz 解压工具（xz-utils），无法释放 MySQL 二进制"

    local tmp="${APPDEST}/.mysql.extract.$$"
    rm -rf "$tmp"
    mkdir -p "${tmp}/mysql" || fail "无法创建临时目录 ${tmp}"
    log_msg "解压 MySQL 归档 ${MYSQL_ARCHIVE}（约 400 MB，可能需要数十秒）"
    if ! tar -xJf "$MYSQL_ARCHIVE" -C "${tmp}/mysql" --strip-components=1; then
        rm -rf "$tmp"
        fail "解压 MySQL 归档失败：${MYSQL_ARCHIVE}"
    fi
    if [[ ! -f "${tmp}/mysql/bin/mysqld" ]]; then
        rm -rf "$tmp"
        fail "MySQL 归档内容不完整：缺少 mysql/bin/mysqld"
    fi
    rm -rf "$MYSQL_HOME"
    if ! mv "${tmp}/mysql" "$MYSQL_HOME"; then
        rm -rf "$tmp"
        fail "无法安装 MySQL 二进制到 ${MYSQL_HOME}"
    fi
    rm -rf "$tmp"
    chmod +x "${MYSQL_HOME}"/bin/* 2>/dev/null || true
    log_msg "MySQL 二进制已解压到 ${MYSQL_HOME}"
}

# 规范化向导布尔值（不同控件可能给出 true/false、1/0、on/off）
normalize_bool() {
    case "$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')" in
        true|1|yes|on) printf 'true' ;;
        *) printf 'false' ;;
    esac
}

# 读取向导数值并做范围校验，非法值回退到默认值。
# 参数：$1 原始值 $2 默认值 $3 最小值 $4 最大值
read_uint() {
    local value="$1" default="$2" min="$3" max="$4"
    if is_uint "$value" && (( value >= min && value <= max )); then
        printf '%s' "$value"
    else
        printf '%s' "$default"
    fi
}

# 读取 mysqld 写入的 pid-file，输出 pid；失败返回 1
mysql_pid() {
    [[ -f "$PID_FILE" ]] || return 1
    local pid
    pid="$(head -n 1 "$PID_FILE" 2>/dev/null | tr -cd '0-9')"
    [[ -n "$pid" ]] || return 1
    printf '%s' "$pid"
}

# 校验 pid 对应的进程确实是 mysqld（防止 pid 复用误判）
proc_is_mysqld() {
    local pid="${1:-}"
    [[ -n "$pid" ]] || return 1
    [[ -r "/proc/${pid}/comm" ]] || return 1
    [[ "$(cat "/proc/${pid}/comm" 2>/dev/null)" == "mysqld" ]]
}

# 应用是否正在运行
is_running() {
    local pid
    pid="$(mysql_pid)" || return 1
    proc_is_mysqld "$pid" || return 1
    kill -0 "$pid" 2>/dev/null
}

# 等待 Unix Socket 出现。参数：$1 socket 路径 $2 超时秒数
wait_for_socket() {
    local sock="$1" timeout="${2:-60}" i=0
    while (( i < timeout )); do
        if [[ -S "$sock" ]]; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# 等待进程退出。参数：$1 pid $2 超时秒数
wait_pid_exit() {
    local pid="$1" timeout="${2:-60}" i=0
    while (( i < timeout )); do
        if ! kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        return 1
    fi
    return 0
}

# 读取 mysqld 版本号（不启动服务，只打印版本）
mysql_version() {
    "$MYSQLD" --version 2>/dev/null | awk '{print $3}' | head -n 1
}

# 记录当前二进制版本，供升级/降级判断与排查使用
record_mysql_version() {
    local version
    version="$(mysql_version || true)"
    if [[ -n "$version" ]]; then
        printf '%s\n' "$version" > "${PKGVAR}/.mysql-version" 2>/dev/null || true
    fi
}

# 把向导里的来源选项映射为 MySQL 账号的 host。
# 只接受固定值，杜绝自由文本带来的歧义与注入风险。
account_host() {
    case "${1:-localhost}" in
        ipv4) printf '0.0.0.0/0' ;;
        ipv6) printf '::/0' ;;
        all)  printf '%s' '%' ;;
        *)    printf 'localhost' ;;
    esac
}

# SQL 字符串字面量转义。
# 与 NO_BACKSLASH_ESCAPES 配合使用：反斜杠按普通字符处理，只需把单引号翻倍。
sql_escape() {
    local value="$1"
    printf '%s' "${value//\'/\'\'}"
}

# 以"跳过权限检查"的临时实例同步账号，不需要知道旧密码。
# 参数：$1 root_password（空=不改密码） $2 db_name $3 db_user $4 db_password
#       $5 root_scope $6 remote_scope $7 create_db
# 返回：0 成功；1 失败（调用方决定是否中断）
#
# 调用前必须保证主实例已停止：同步期间临时实例独占数据目录。
sync_accounts() {
    local root_password="$1" db_name="$2" db_user="$3" db_password="$4"
    local root_scope="$5" remote_scope="$6" create_db="$7"
    local init_sock="${RUN_DIR}/init.sock"
    local init_pid="${RUN_DIR}/init.pid"
    local sql_file="${RUN_DIR}/sync.sql"
    local host root_host esc_root esc_app sql_ok="true"
    local root_auth_sql="" db_sql="" pid

    host="$(account_host "$remote_scope")"
    root_host="$(account_host "$root_scope")"
    esc_root="$(sql_escape "$root_password")"
    esc_app="$(sql_escape "$db_password")"

    rm -f "$init_sock" "$init_pid"
    log_msg "启动临时实例（跳过权限检查）同步账号"
    run_as_app "$MYSQLD" --defaults-file="$CNF" --skip-networking --skip-grant-tables \
        --socket="$init_sock" --pid-file="$init_pid" --log-error="$ERR_LOG" \
        >/dev/null 2>&1 &

    if ! wait_for_socket "$init_sock" 90; then
        log_msg "ERROR: 临时实例启动超时，账号未同步"
        return 1
    fi

    # root@localhost 的处理：给了新密码就改；没给就沿用现有认证信息
    if [[ -n "$root_password" ]]; then
        root_auth_sql="ALTER USER 'root'@'localhost' IDENTIFIED BY '${esc_root}';"
    fi

    if [[ "$root_host" != "localhost" ]]; then
        if [[ -n "$root_password" ]]; then
            root_auth_sql="${root_auth_sql}
CREATE USER IF NOT EXISTS 'root'@'${root_host}' IDENTIFIED BY '${esc_root}';
ALTER USER 'root'@'${root_host}' IDENTIFIED BY '${esc_root}';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'${root_host}' WITH GRANT OPTION;"
        else
            # 复用 root@localhost 的认证插件与哈希，保证远端 root 与本地同密码
            local root_auth
            root_auth="$(run_as_app "$MYSQL_BIN" --no-defaults --socket="$init_sock" -u root -N -B \
                -e "SELECT CONCAT(plugin, '|', authentication_string) FROM mysql.user WHERE user='root' AND host='localhost'" \
                2>/dev/null | head -n 1 || true)"
            local plugin="${root_auth%%|*}"
            local hash="${root_auth#*|}"
            if [[ -n "$root_auth" && "$plugin" != "$root_auth" && -n "$hash" ]]; then
                root_auth_sql="${root_auth_sql}
CREATE USER IF NOT EXISTS 'root'@'${root_host}' IDENTIFIED WITH ${plugin} AS '$(sql_escape "$hash")';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'${root_host}' WITH GRANT OPTION;"
            else
                log_msg "警告: 无法读取 root 认证信息，跳过 root@${root_host} 的创建"
            fi
        fi
    fi

    # 业务库与账号：库名、账号、密码三者齐全才处理
    if [[ "$create_db" == "true" && -n "$db_name" && -n "$db_user" && -n "$db_password" ]]; then
        db_sql="CREATE DATABASE IF NOT EXISTS \`${db_name}\` CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS '${db_user}'@'${host}' IDENTIFIED BY '${esc_app}';
ALTER USER '${db_user}'@'${host}' IDENTIFIED BY '${esc_app}';
GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${db_user}'@'${host}';"
    elif [[ "$create_db" == "true" ]]; then
        log_msg "未提供完整的库名/账号/密码，跳过业务账号同步"
    fi

    if [[ -z "$root_auth_sql" && -z "$db_sql" ]]; then
        log_msg "没有需要同步的账号变更"
        pid="$(head -n 1 "$init_pid" 2>/dev/null | tr -cd '0-9' || true)"
        [[ -n "$pid" ]] && kill -TERM "$pid" 2>/dev/null || true
        rm -f "$init_sock" "$init_pid"
        return 0
    fi

    (
        umask 077
        cat > "$sql_file" <<SQL
SET SESSION sql_mode = CONCAT(@@sql_mode, ',NO_BACKSLASH_ESCAPES');
FLUSH PRIVILEGES;
${root_auth_sql}
${db_sql}
SQL
    )

    if ! run_as_app "$MYSQL_BIN" --no-defaults --socket="$init_sock" -u root < "$sql_file"; then
        sql_ok="false"
    fi
    rm -f "$sql_file"

    pid="$(head -n 1 "$init_pid" 2>/dev/null | tr -cd '0-9' || true)"
    if [[ -n "$pid" ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        if ! wait_pid_exit "$pid" 60; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    rm -f "$init_sock" "$init_pid"

    if [[ "$sql_ok" != "true" ]]; then
        log_msg "ERROR: 同步账号的 SQL 执行失败"
        return 1
    fi

    log_msg "账号已同步：root 来源 ${root_host}，业务账号 ${db_user}@${host}"
    return 0
}

# 生成 my.cnf。该文件由应用完全托管，配置变更时整份重写。
# 参数：$1 端口 $2 bind-address $3 缓冲池 MB $4 最大连接数
write_cnf() {
    local port="$1" bind_addr="$2" pool_mb="$3" max_conn="$4"
    local secure_dir="$FILE_DIR"
    local tmp_cnf

    # 有共享目录时，把它作为 LOAD DATA / SELECT INTO OUTFILE 的允许目录，
    # 便于用户在文件管理器中直接管理导入导出文件。
    if [[ -n "${TRIM_DATA_SHARE_PATHS:-}" ]]; then
        local first_share="${TRIM_DATA_SHARE_PATHS%%:*}"
        if [[ -d "$first_share" ]]; then
            secure_dir="$first_share"
        fi
    fi

    mkdir -p "$PKGETC" "$RUN_DIR" "$LOG_DIR" "$FILE_DIR" 2>/dev/null || true
    tmp_cnf="$(mktemp "${PKGETC}/my.cnf.XXXXXX")" || fail "无法在 ${PKGETC} 创建临时配置文件"

    cat > "$tmp_cnf" <<EOF
# 本文件由飞牛 fnOS 应用 ${APP_NAME} 自动生成，配置变更时会被整份重写。
[mysqld]
basedir                   = ${MYSQL_HOME}
datadir                   = ${DATA_DIR}
socket                    = ${SOCKET}
pid-file                  = ${PID_FILE}
tmpdir                    = ${PKGTMP}
log-error                 = ${ERR_LOG}
secure-file-priv          = ${secure_dir}
port                      = ${port}
bind-address              = ${bind_addr}
character-set-server      = utf8mb4
collation-server          = utf8mb4_0900_ai_ci
skip-name-resolve
max_connections           = ${max_conn}
innodb_buffer_pool_size   = ${pool_mb}M
# 关闭 X Protocol(33060)，避免额外监听端口；loose- 前缀保证选项缺失时不阻塞启动
loose-mysqlx              = OFF

[client]
socket                    = ${SOCKET}
default-character-set     = utf8mb4
EOF

    chmod 600 "$tmp_cnf" 2>/dev/null || true
    mv -f "$tmp_cnf" "$CNF"
    chmod 600 "$CNF" 2>/dev/null || true

    if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
        chown "${TRIM_USERNAME}:${TRIM_GROUPNAME:-${TRIM_USERNAME}}" "$CNF" 2>/dev/null || true
    fi
}

# 由账号来源推导监听地址：
# 任一来源不是 localhost，就需要在所有网卡上监听，否则远程账号根本连不进来。
# 用 "*" 而不是 0.0.0.0 —— 后者只监听 IPv4，IPv6 客户端会连接被拒。
bind_address_for_scopes() {
    local root_scope="${1:-localhost}" remote_scope="${2:-localhost}"
    if [[ "$root_scope" == "localhost" && "$remote_scope" == "localhost" ]]; then
        printf '127.0.0.1'
    else
        printf '*'
    fi
}

# 读取现有 my.cnf 里的 bind-address，没有则输出空
current_bind_address() {
    local value=""
    if [[ -f "$CNF" ]]; then
        value="$(awk -F'=' '/^[[:space:]]*bind-address[[:space:]]*=/{gsub(/[[:space:]]/, "", $2); print $2}' "$CNF" | head -n 1 || true)"
    fi
    printf '%s' "$value"
}

# 从向导值生成配置，非法值回退默认。
# 参数：$1 可选，显式指定 bind-address；不传则沿用现有配置，
#       现有配置也没有时才由账号来源推导（避免只改端口却把监听范围改掉）。
write_cnf_from_wizard() {
    local bind_override="${1:-}"
    local port pool maxconn bind_addr
    port="$(read_uint "${wizard_port:-}" 3306 1024 65535)"
    pool="$(read_uint "${wizard_buffer_pool_mb:-}" 256 32 65536)"
    maxconn="$(read_uint "${wizard_max_connections:-}" 200 10 10000)"

    if [[ -n "$bind_override" ]]; then
        bind_addr="$bind_override"
    else
        bind_addr="$(current_bind_address)"
        if [[ -z "$bind_addr" ]]; then
            bind_addr="$(bind_address_for_scopes "${wizard_root_scope:-localhost}" "${wizard_remote_scope:-localhost}")"
        fi
    fi

    write_cnf "$port" "$bind_addr" "$pool" "$maxconn"
}