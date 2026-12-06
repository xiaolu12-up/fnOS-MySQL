# fnmysql — 飞牛 fnOS 原生 MySQL 8 LTS 应用

在飞牛 fnOS 上以**原生进程**（非 Docker）方式运行 MySQL 8.4 LTS 的完整应用包工程。

- 应用包名：`asia.xiaoxaio.mysql8`
- 应用版本：`8.4.13-1`（fnOS 要求 `x.y.z[-r]` 格式，对应 MySQL 的 `8.4.13`）
- 数据库引擎：MySQL `8.4.13`（8.4 LTS 系列；Oracle 新版本已改用日历版本号，由 `scripts/fetch-mysql.ps1 -Version` 决定）
- 目标系统：fnOS `1.2.1200` 及以上（本工程按 `1.2.1202` 验证口径编写）
- 运行方式：Native（`cmd/` 生命周期脚本 + `target/` 内二进制）

---

## 1. 先看结论

飞牛 fnOS 官方**没有**提供 MySQL 运行时，也没有 MySQL 中间件：

- 「运行时环境」只提供 Python / Node.js / Java；
- 「中间件服务」只有 Redis / MinIO / RabbitMQ。

因此本应用采用官方 `examples/native` 的模式：**把 MySQL 官方 Linux 通用二进制打包进应用的 `app/` 目录**，由 `cmd/main` 以包用户身份直接启动 `mysqld`，数据目录放在应用数据卷 `var/` 中。

应用**不是** Docker 容器，不依赖 `docker-project` 资源，也不需要 `install_dep_apps`。

---

## 2. 依据的官方文档条款

| 设计点 | 依据 |
| --- | --- |
| 应用目录、生命周期脚本、退出码 0/1/3 | [应用框架](https://developer.fnnas.com/docs/core-concepts/framework) |
| `manifest` 字段、`platform`、`service_port`、`ctl_stop` | [Manifest](https://developer.fnnas.com/docs/core-concepts/manifest) |
| `TRIM_APPDEST` / `TRIM_PKGETC` / `TRIM_PKGVAR` / `TRIM_TEMP_LOGFILE` | [环境变量](https://developer.fnnas.com/docs/core-concepts/environment-variables) |
| 包用户运行、禁止长期 root | [应用权限](https://developer.fnnas.com/docs/core-concepts/privilege)、[FAQ](https://developer.fnnas.com/docs/faq) |
| `data-share`、`usr-local-linker` | [应用资源](https://developer.fnnas.com/docs/core-concepts/resource) |
| 安装/配置/卸载向导收集参数 | [用户向导](https://developer.fnnas.com/docs/core-concepts/wizard) |
| 64/256 包图标规格 | [图标](https://developer.fnnas.com/docs/core-concepts/icon) |
| `fnpack create/build --nosign`、打包检查表 | [fnpack](https://developer.fnnas.com/docs/cli/fnpack) |
| `appcenter-cli install-fpk` | [appcenter-cli](https://developer.fnnas.com/docs/cli/appcentercli) |
| Native 应用完整示例 | [Native 应用案例](https://developer.fnnas.com/docs/examples/native) |

---

## 3. 运行架构

安装后由 fnOS 生成的标准目录（见「应用框架」）：

```
/var/apps/asia.xiaoxaio.mysql8
├── cmd/                     # 生命周期脚本（本工程 fnmysql/cmd）
├── config/privilege         # run-as=package
├── config/resource          # data-share + usr-local-linker
├── manifest
├── target -> /vol{n}/@appcenter/fnmysql     # 本工程 app/ 的内容
│   ├── mysql/               # 安装时从 mysql.tar.xz 解压的官方二进制（bin/lib/share/LICENSE）
│   ├── mysql.tar.xz         # 官方 minimal 包（约 76MB），安装/升级时解压
│   ├── bin/                 # fnmysql / fnmysqldump / fnmysqladmin 包装脚本
│   └── scripts/common.sh    # 脚本公共库
├── etc   -> /vol{n}/@appconf/fnmysql        # my.cnf（600，整份由应用生成）
├── var   -> /vol{n}/@appdata/fnmysql        # data/ run/ log/ files/
├── tmp   -> /vol{n}/@apptemp/fnmysql        # mysqld tmpdir
├── home  -> /vol{n}/@apphome/fnmysql
└── shares/                                  # 声明的共享目录 fnmysql/backup
```

关键约定：

- **数据目录**：`$TRIM_PKGVAR/data`，`chmod 700`，卸载时默认保留。
- **socket / pid**：`$TRIM_PKGVAR/run/mysqld.sock`、`mysqld.pid`。
- **日志**：`$TRIM_PKGVAR/log/mysqld.err`（MySQL 自身错误日志）、`app.log`（生命周期脚本日志）。
- **允许导入导出的目录**：`secure_file_priv` 指向共享目录 `fnmysql/backup`，用户可在文件管理器中直接管理 `LOAD DATA` / `SELECT INTO OUTFILE` 文件。

---

## 4. 权限与安全模型

`config/privilege`：

```json
{ "defaults": { "run-as": "package" }, "username": "fnmysql", "groupname": "fnmysql" }
```

- `mysqld` 以专用包用户运行，**不以 root 运行**——这既是官方建议，也是上架硬性要求（FAQ：长期以 root 运行的服务不能上架）。
- 若框架以 root 执行生命周期脚本，`common.sh` 的 `run_as_app` 会自动 `runuser -u "$TRIM_USERNAME"` 降权；同时仅在这种情况才 `chown` 数据目录，包用户执行时不会误报权限错误。
- MySQL 自身账号体系独立于 NAS 账号：root 密码在安装向导中设置，**不落盘**（启停通过 pid 文件 + SIGTERM，不需要数据库凭据）。
- `bind-address` 不再单独配置，而是**由账号来源推导**：root 与业务账号都是 `localhost` 时监听 `127.0.0.1`，
  任一来源不是 `localhost` 时监听 `*`（同时覆盖 IPv4 与 IPv6）。这样不会出现"开放了端口但没人能登录"的矛盾配置。
  注意 `0.0.0.0` 只覆盖 IPv4，需要 IPv6 时不能写它。
- 关闭 X Protocol（`loose-mysqlx = OFF`），避免额外监听 33060 端口。
- 应用不使用用户文件授权，因此 `disable_authorization_path=true`。

> 注意：MySQL 端口一旦开放到局域网，其安全性完全由数据库账号密码决定。请勿使用弱密码，也不要在路由器上把 3306 直接映射到公网。

### 访问账号的来源范围

安装向导里有「允许连接的来源」三个固定选项，避免自由填写带来的歧义：

| 选项 | 生成的 MySQL 账号 host | 含义 |
| --- | --- | --- |
| `localhost` | `'app'@'localhost'` | 仅本机 socket |
| `ipv4` | `'app'@'0.0.0.0/0'` | 任意 IPv4 地址 |
| `ipv6` | `'app'@'::/0'` | 任意 IPv6 地址（通常是公网可路由） |
| `all` | `'app'@'%'` | 任意 IPv4 与 IPv6（等价于对全网开放） |

账号只授予向导中指定的那个库（`GRANT ALL ON <库名>.*`），不会拿到全局权限。

### 应用设置里能改什么

安装后可在「应用设置」中调整：服务端口、InnoDB 缓冲池、最大连接数、
root 新密码（留空不改）、root 来源、是否创建/同步业务库与账号、库名/账号/密码（留空不改）、业务账号来源。

保存后 `config_callback` 会：停库 → 重写 `my.cnf` → 按需用 `--skip-grant-tables` 临时实例同步账号 → 启动。
账号类改动**不需要旧密码**；库名/账号/密码三者齐全才会动业务账号，全留空则完全不碰。

业务库相关的 5 个字段还带了 `showWhen` 条件显示（`wizard_create_db` 为 true 时显示），
这样关掉开关时第二步只剩一行开关。注意：**`showWhen` 不在公开文档的字段清单里**，
fnpack 会原样接受不报错，但系统界面是否按它隐藏字段尚未验证——若不生效，字段照常显示，功能不受影响。

root 的来源由独立选项「root 允许连接的来源」控制，默认 `localhost`。选择 `ipv4` / `ipv6` 时会额外创建 `'root'@'0.0.0.0/0'` 或 `'root'@'::/0'`，并授予 `ALL PRIVILEGES ON *.* WITH GRANT OPTION`——这等于把整台数据库交给该网段任意主机，请自行评估风险。

向导里的「现在创建数据库与业务账号」开关可以关闭：关闭时只初始化 root，业务库与账号稍后手工创建。首次安装时创建账号。卸载保留数据后重装，会按本次向导的来源**重新同步账号**，并把 root 密码重置为本次填写的值（数据不受影响）。

---

## 5. 生命周期脚本职责

| 脚本 | 本工程做的事 |
| --- | --- |
| `install_init` | 校验端口范围（1024–65535）、root 密码长度与两次一致、端口未被其他程序占用 |
| `install_callback` | 解压 `mysql.tar.xz` → 生成 `my.cnf` → `ldd` 检查动态库 → `--initialize-insecure` 初始化 → 临时实例（仅 socket）设置 root 密码、建库、建访问账号并授权 → 冒烟启动 |
| `main start` | 确保二进制已解压、校验 `my.cnf`，以包用户后台启动 `mysqld`，等待 socket 出现（最多 120s） |
| `main stop` | 读 pid 文件，SIGTERM 优雅关库，120s 未退出再 SIGKILL |
| `main status` | pid 存活且 `/proc/<pid>/comm == mysqld` 才返回 0，否则 3 |
| `config_init` | 校验端口、缓冲池、最大连接数 |
| `config_callback` | 重写 `my.cnf`；若正在运行则重启生效 |
| `upgrade_init` | 停止服务，备份 `my.cnf` 到 `my.cnf.pre-upgrade` |
| `upgrade_callback` | 强制重新解压 `mysql.tar.xz`、确保配置存在、重启服务 |
| `uninstall_init` | 停止 `mysqld`（校验 comm，避免 pid 复用误杀） |
| `uninstall_callback` | 仅当用户在卸载向导勾选「同时删除数据库数据」时删除 `var/data`，且做路径边界校验 |

所有脚本遵循官方要求：失败时把**可读的错误信息**写入 `TRIM_TEMP_LOGFILE` 后再以非零码退出。

---

## 6. 构建

### 6.1 前置

- Windows 开发机（PowerShell 5.1+）、`curl.exe`、`tar.exe`（Windows 10+ 自带）
- `fnpack` Windows 版：本工程已下载到 `_vendor/fnpack.exe`

### 6.2 三步构建

```powershell
# 1) 下载 MySQL 8.4.13 官方 minimal tarball，放入 app/mysql.tar.xz（约 76MB，安装时解压）
powershell -ExecutionPolicy Bypass -File scripts/fetch-mysql.ps1 -Version 8.4.13 -Arch x86

# 2) 生成 64/256 包图标（首次或改图标时）
powershell -ExecutionPolicy Bypass -File scripts/make-icons.ps1

# 3) 规范化行尾并打包（默认 --nosign 调试包，结束后自动修正包内权限位）
powershell -ExecutionPolicy Bypass -File scripts/build.ps1
```

产物：`fnmysql/asia.xiaoxaio.mysql8.fpk`（约 76MB）。

> **安装时解包**：`app/mysql.tar.xz` 就是 MySQL 官方 minimal 包的原始 tar.xz，完整保留
> 官方二进制、插件、词典与符号链接。安装或升级时由 `install_callback` / `upgrade_callback`
> 解压到 `target/mysql`（解压后约 404MB，首次安装会多花数十秒）。这样不必在 Windows 上
> 解包和重新压缩，包内文件与官方发行包完全一致，体积也最小（xz 比 gzip 小约 40%）。

> **权限位说明**：Windows 不保存 Unix 权限位，`fnpack` 在 Windows 上打出的包里 `cmd/*` 全是 0666，
> 装到 fnOS 后脚本无法执行。`scripts/build.ps1` 会在打包后调用 `scripts/fix-fpk-modes.py`
> 把 `cmd/*`、`app/bin/*` 改成 0755，并重算 manifest 的 `checksum`
> （该字段是 `app.tgz` 的 MD5，重写压缩包后必须同步，否则安装校验会失败）。
> 另一个必须保持的约束：**`.fpk` 本身是 gzip 压缩的 tar**，重写后仍要按 gzip 输出，
> 否则 fnOS 会提示「不是有效的 fpk 文件」。
> **签名包不能重新打包**（会破坏签名）。签名包改用 `scripts/patch-signed-modes.py`：
> 它只改 tar 头部的 mode 字段并重算头部校验和，文件内容一个字节不动，
> 因此 `META-INF/checksums.json` 里的 SHA256 全部成立、`signature.json` 依旧有效。
> `app.tgz` 内的 `mysql.tar.xz` 保持官方原始压缩包，安装时由 `install_callback` 解压并保留其中的权限位。

> `fetch-mysql.ps1 -Arch arm` 会同步把 `manifest.platform` 改为 `arm`。**一个应用包只能包含一种架构**——官方 FAQ 明确：填 `all` 不会让原生应用自动兼容两种架构，应分别打包。

### 6.3 安装测试

```bash
# 真机上
appcenter-cli install-fpk fnmysql.fpk
# 或带向导参数的非交互安装
appcenter-cli install-fpk fnmysql.fpk --env config.env
```

`config.env` 示例（含密码，不要提交到仓库）：

```ini
wizard_port=3306
wizard_lan_access=true
wizard_root_password=ChangeMe_2026
wizard_root_password_confirm=ChangeMe_2026
wizard_buffer_pool_mb=512
wizard_max_connections=200
wizard_db_name=appdb
wizard_db_user=app
wizard_db_password=ChangeMeToo_2026
wizard_db_password_confirm=ChangeMeToo_2026
wizard_remote_scope=ipv6
wizard_root_scope=localhost
wizard_create_db=true
```

---

## 7. 安装后自检清单

- [ ] 应用中心能安装、显示「运行中」，`main status` 返回 0
- [ ] `ss -ltnp | grep 3306` 看到 `mysqld` 且属主是 `fnmysql`
- [ ] `ps -o user,comm -p $(cat /var/apps/asia.xiaoxaio.mysql8/var/run/mysqld.pid)` 显示 `fnmysql mysqld`
- [ ] `fnmysql -u root -p` 能登录，`SELECT VERSION();` 返回 8.4.13
- [ ] 建库建表后重启应用，数据仍在
- [ ] 在应用设置里改端口并保存，服务自动重启并监听新端口
- [ ] `fnmysqldump -u root -p --all-databases > /var/apps/asia.xiaoxaio.mysql8/share/backup/all.sql` 成功
- [ ] 卸载时不勾选删除数据 → 数据目录仍在；勾选 → 数据目录被删除

---

## 8. 日常运维

```bash
# 本机登录（已内置 my.cnf，无需指定 socket）
fnmysql -u root -p

# 允许某台机器远程连接
fnmysql -u root -p -e "CREATE USER 'app'@'192.168.%' IDENTIFIED BY '强密码'; GRANT ALL ON appdb.* TO 'app'@'192.168.%';"

# 全量备份（写入共享目录，文件管理器里可见）
fnmysqldump -u root -p --single-transaction --all-databases > /var/apps/asia.xiaoxaio.mysql8/share/backup/full-$(date +%F).sql

# 查看状态
fnmysqladmin -u root -p status
```

---

### 安装位置、卸载保留与版本升降

**安装位置**：`manifest` 的 `install_type` 留空，fnOS 会在安装时让你选择存储空间（文档口径：空值=安装时由用户选择）。数据目录 `var` 与配置 `etc` 都跟随安装卷（`/vol{n}/@appdata|@appconf/fnmysql`），所以"装到哪块盘"要在安装这一步决定。

**卸载保留**：卸载时默认保留 `var/data`（数据库文件）和 `var/my.cnf.preserved`（`uninstall_init` 自动备份的配置副本）；只有勾选「同时删除数据库数据」才会真正删除。重装时若数据目录已存在，会沿用原 `my.cnf`（缺失则从备份恢复），并按本次向导同步账号、重置 root 密码。

**升级**：数据与配置原样保留，`mysqld` 首次以新版本启动时会自动升级数据字典。

**降级**：MySQL 本身不支持。数据字典被新版本升级后，旧版本无法启动；要回退只能在升级前做物理备份，再删库恢复。每次成功启动会把实际版本写入 `var/.mysql-version`，`upgrade_callback` 会比对并在检测到降级时写警告日志。

## 9. 需要向官方/真机确认的事项

以下是文档未写明、而本实现必须依赖的点。工程已做防御性兼容，但**上架前必须逐条验证**：

1. **生命周期脚本的执行身份**
   文档只说明 `TRIM_RUN_USERNAME`「在特权操作中可能不同」，未明确 `run-as=package` 时 `cmd/*` 是以 root 还是应用用户执行。
   本工程两种都兼容（`is_root` 分支 + `runuser` + 条件 `chown`），但请在真机上用 `id -u` 打印确认。

2. **fnOS 1.2.1202 的基础发行版与 glibc 版本**
   MySQL 8.4 通用包要求 `glibc ≥ 2.28`。若设备为较老的 Debian 基座，需要改用更低 glibc 的构建。`install_callback` 会 `ldd` 自检，但**上架前请在目标设备实际跑一次**。

3. **动态库依赖（libaio 等）**
   官方 tarball 在部分发行版上需要 `libaio`。若 `ldd` 报 `not found`，把这些 `.so` 放进 `fnmysql/app/lib/`（`common.sh` 与 `bin/` 包装脚本会自动加入 `LD_LIBRARY_PATH`）后重新打包。

4. **Windows 打包的可执行位**
   已确认：`fnpack` 在 Windows 上把包内所有文件打成 0666。本工程用 `scripts/fix-fpk-modes.py` 在打包后修正为 0755。
   但**签名包无法后处理**，正式发布必须在 Linux 上打包。请在真机确认 `cmd/main` 能被执行。

5. **FPK 体积限制**
   MySQL 8.4.13 minimal 包约 76MB，打出的 `.fpk` 也约 76MB（安装时解压为约 404MB）。开发者中心对上传包大小是否有限制，文档未说明，需在开发者中心确认。

6. **`service_port` 与配置向导的联动**
   `service_port=${wizard_port}` 依赖 fnOS ≥ 1.2.1200（本机 1.2.1202 满足）。但**在应用设置里改了端口后，manifest 的 `service_port` 是否会按新值重新解析**，文档未说明——若不会，端口占用检查会滞后一次配置。

7. **向导 `switch` 字段的提交值格式**
   文档只说「布尔风格选项」，未给出提交值。脚本对 `true/1/yes/on` 均做了兼容。

8. **上架审核策略**
   本应用无 Web UI，只提供 TCP 数据库端口。应用中心是否接受此类纯服务型应用，需要与审核方确认（文档没有禁止，但也没有正面案例）。

---

## 10. 已知限制

- **无 Web 管理界面**：工程刻意不引入 Python/Node 运行时依赖，保持"纯原生"。需要图形化管理请自行部署 phpMyAdmin 或使用桌面客户端。
- **重装会重置 root 密码**：保留数据重装时，安装向导里填写的 root 密码**会**被应用（通过 `--skip-grant-tables` 临时实例同步），业务账号同样按向导重建。这也是一种找回密码的途径。
- **root 密码不在应用设置中修改**：避免把密码明文落盘。修改方式：`fnmysql -u root -p` 后执行 `ALTER USER 'root'@'localhost' IDENTIFIED BY '新密码';`。
- **单实例、单数据目录**：不支持多实例或把数据目录指向其他存储卷。
- **升级可保数据、降级不可行**：同系列小版本自动升级；跨系列升级建议先物理备份 `var/data`；降级受 MySQL 数据字典限制，只能靠升级前的备份恢复。
- **许可证**：MySQL 社区版为 GPLv2。分发本应用包时必须随包提供许可证文本（`fetch-mysql.ps1` 把官方 tarball 原样放入 `app/mysql.tar.xz`，其中包含 `LICENSE`），并在应用描述中说明内置的是 MySQL 社区版。

---

## 11. 工程结构

```
.
├── fnmysql/                     # 应用包目录（fnpack build 的 --directory）
│   ├── manifest
│   ├── ICON.PNG / ICON_256.PNG
│   ├── LICENSE
│   ├── config/{privilege,resource}
│   ├── wizard/{install,config,uninstall}
│   ├── cmd/{install_init,install_callback,main,config_init,config_callback,
│   │        upgrade_init,upgrade_callback,uninstall_init,uninstall_callback}
│   └── app/
│       ├── mysql.tar.xz         # fetch-mysql.ps1 放入的官方包，安装时解压为 mysql/
│       ├── scripts/common.sh
│       └── bin/{fnmysql,fnmysqldump,fnmysqladmin}
├── assets/mysql-logo.png    # 图标源图（MySQL 标识，商标归 Oracle 所有）
├── scripts/
│   ├── fetch-mysql.ps1      # 下载 MySQL 官方 tarball 并放入 app/mysql.tar.xz
│   ├── make-icons.ps1       # 从 assets 源图生成 64/256 图标
│   ├── build.ps1            # 规范化行尾 + fnpack 打包 + 修正权限位
│   └── fix-fpk-modes.py     # 修正 fpk 内文件权限位
└── _docs/llms-full.txt          # 官方文档快照（参考用）
```

---

## 12. 仓库与同步

- **主仓库（SHA-1）**：Gitea `http://xiaoxaio.asia:3000/fnOS/MySQL.git`，`git push gitea main`。
- **GitHub**：`xiaolu12-up/fnOS-MySQL` 是 SHA-256 对象格式，SHA-1 仓库无法直接推送，因此在 `_gh/` 维护镜像：

  ```bash
  git archive HEAD | tar -x -C _gh
  cd _gh && git add -A && git commit -m "sync: 同步主仓库" && git push origin main
  ```

  首次创建镜像：`git init --object-format=sha256 -b main`，再 `git remote add origin https://github.com/xiaolu12-up/fnOS-MySQL.git`。
- **私钥**：`developer.key` 被 `.gitignore` 排除；`full-backup` 分支保存了副本，**不要推送到任何远端**。
