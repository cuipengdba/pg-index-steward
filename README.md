<img src="assets/steward.svg" alt="PG Index Steward" width="96" />

# PG Index Steward

[![版本](https://img.shields.io/github/v/release/cuipengdba/pg-index-steward?include_prereleases&label=release)](https://github.com/cuipengdba/pg-index-steward/releases)
![PG14–19](https://img.shields.io/badge/PostgreSQL-14%E2%80%9319-336791)
![Linux amd64 / arm64](https://img.shields.io/badge/Linux-x86__64%20%2F%20ARM64-168075)

PG Index Steward 根据 `pg_stat_statements` 的自然流量统计生成索引建议，在维护窗口内用独立连接执行 DDL，并记录索引用量和变更后的查询耗时。应用可以继续使用原 SQL。项目包含 PGXS C 扩展和同包安装的 Python 3 执行器，使用本机 PostgreSQL 的 `libpq`，无需安装 Python 第三方库。

## 一键安装到源码构建的 PostgreSQL

从 [GitHub Releases](https://github.com/cuipengdba/pg-index-steward/releases) 下载本机架构的 `.tar.gz`。两个架构包各自包含 PG14、15、16、17、18、19 对应的动态库。Linux 预编译包面向 glibc 环境。自定义 PostgreSQL 二进制 ABI、不同 C 库或系统装载失败时，使用目标实例的 `pg_config` 源码编译。PG14 上游维护已结束。

```bash
version=4.0.0
tar -xzf "pg-index-steward-$version-linux-x86_64.tar.gz"
cd "pg-index-steward-$version-linux-x86_64"
sudo ./install.sh \
  --pg-config /opt/pgsql/bin/pg_config \
  --data-dir /srv/pgsql/data \
  --database clouddb --port 5432 --socket /run/postgresql
```

安装器校验架构、主版本和包内 SHA-256，复制 `.so`、扩展控制文件、SQL 文件和执行器。它通过 `pg_config` 识别路径，备份并更新 `postgresql.conf`，保留原有预加载库和已有 Steward 配置。配置文件在独立目录时传入 `--config-file`。`--files-only` 只复制文件，`--no-service` 跳过 systemd 单元。第一次启用预加载需要按实例原有流程安排重启。请检查 `postgresql.auto.conf` 和启动命令中的 `shared_preload_libraries` 覆盖项。

重启后，用数据库管理员身份在每个目标数据库初始化扩展，再启用安装器打印的 systemd 单元。服务使用本机 Unix socket，由目标实例的 OS 所有者运行。数据库身份还需要读取工作负载和对目标表执行 DDL 的权限，首版安装示例使用实例管理员。PG 安装目录应由受信任的 OS 账号管理。

```sql
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_index_steward;
SELECT * FROM index_steward.settings();
```

升级已有实例时，先停止执行器并备份数据库和原安装包，再用新安装包的 `--files-only` 更新文件。安排重启 PostgreSQL 加载新动态库，在各目标数据库执行 `ALTER EXTENSION pg_index_steward UPDATE TO '4.0.0';`，核对配置与 `SELECT * FROM index_steward.status();` 后恢复执行器。执行器版本通过 `pg-index-steward --version` 查看，须与目标数据库中的扩展版本一致。升级 SQL 从 0.1.0 起逐级保留现有策略和队列。回退整个扩展版本时，使用升级前备份恢复扩展的数据库对象和原安装包。

未使用 systemd 时，可以由已有任务管理器执行以下命令，或去掉 `--once` 作为常驻进程。使用 libpq 原有的本机连接参数或认证文件指定目标。

```bash
PGDATABASE=clouddb PGHOST=/run/postgresql PGPORT=5432 \
  /opt/pgsql/bin/pg-index-steward --libpq /opt/pgsql/lib/libpq.so.5 --once
```

同一实例维护多个数据库时，可在各库初始化扩展后，由单个执行器轮转。每个 libpq service 指向同一主库的本机 Unix socket 和不同数据库。切换前停用原独立执行器。

```bash
/opt/pgsql/bin/pg-index-steward --libpq /opt/pgsql/lib/libpq.so.5 \
  --cluster --service app_a --service app_b --service app_c \
  --cluster-steps 1 --cluster-daily-limit 12
```

每库最多获得一次 DDL 尝试后轮转。全实例每日配额以 UTC 日期记账，各库原有窗口和配额继续生效。执行器在 PGDATA 内保存配额和轮转位置，重启进程后继续记账。切主或以 `pg_basebackup` 还原后，由接管节点建立本地记账；HA 仍需先隔离旧主。数据盘和 WAL 盘缺省各保留 1024 MiB，通过 `--cluster-data-reserve-mib` 和 `--cluster-wal-reserve-mib` 配置。`--cluster-retained-wal-mib` 可限制复制槽保留 WAL。回到单库模式时，停止执行器后归档 PGDATA 内的 `.pg-index-steward-cluster.json`，再启动单库执行器。

源码安装方式需要目标 PostgreSQL 的服务器头文件和 PGXS。

```bash
make PG_CONFIG=/opt/pgsql/bin/pg_config
sudo make PG_CONFIG=/opt/pgsql/bin/pg_config install
sudo install -m 0755 bin/pg-index-steward /opt/pgsql/bin/
sudo ./install.sh --configure-only --pg-config /opt/pgsql/bin/pg_config \
  --data-dir /srv/pgsql/data --database clouddb
```

## 四个 PostgreSQL 配置参数

| 参数 | 代码默认值 | 行为 |
| --- | --- | --- |
| `pg_index_steward.auto_create` | `on` | 在窗口内创建通过筛选的候选索引 |
| `pg_index_steward.maintenance_window` | `23:00-06:00` | 按 PostgreSQL 会话时区，闭开区间，支持跨午夜 |
| `pg_index_steward.auto_drop_existing` | `off` | 现有索引默认只建议，打开后才可进入自动删除 |
| `pg_index_steward.auto_drop_managed` | `on` | 按闲置策略自动清理 Steward 自己创建的索引 |

```conf
pg_index_steward.auto_create = on
pg_index_steward.maintenance_window = '23:00-06:00'
pg_index_steward.auto_drop_existing = off
pg_index_steward.auto_drop_managed = on
```

修改 `postgresql.conf` 后执行 `SELECT pg_reload_conf();`。没有配置项时使用表中的代码默认值。执行器默认每 15 分钟采集一次。使用 `--observe-only` 启动执行器时只记录观察结果和建议。需要紧急停止时关闭服务并用 `pg_stat_activity` 查找 `application_name = 'pg-index-steward'` 的在途 DDL，按实例运维流程处理。

## 创建和验证

执行器比较累计统计的增量，使用 PostgreSQL 原生语法解析器提取带 schema 的单表 `SELECT` 以及可分析的 `UNION` 分支。支持常见的等值、短 `IN` 和单一列范围谓词，根据列统计、缓冲区工作量和已有 B-tree 前缀筛选普通表非唯一索引。候选使用采样期间的累计耗时排序。解析和校验只针对已保存的工作负载文本，执行器只生成自己的 DDL。

任务进入持久化队列并等待维护窗口。执行前重新检查对象、索引重叠、磁盘余量、长事务、复制状态和窗口余额。受阻任务保留 `next_attempt_at`，调度器继续处理下一条符合条件的任务。等待两天的任务优先，锁冲突、超时等可重试错误按退避时间重排。`policy.retry_limit` 是连续尝试告警阈值，达到阈值的临时阻塞任务继续重试，同一任务的同类告警最多每 24 小时写入一次 PostgreSQL 日志。升级前已达到旧上限的任务可在核对后用 `index_steward.retry_job(id)` 重新激活。超过七天没有新证据的普通表建索引候选等待下一次负载采样更新。闲置删除后同一候选有七天重新创建冷却期，回退后有三十天冷却期。

每实例用本机锁串行维护，每轮默认执行一项 DDL。普通表走并发创建和删除，默认候选范围为默认表空间中 1 MiB 至 5 GiB 的永久普通表。连接和排序类候选当前提供建议。原生分区表可用 `SELECT index_steward.queue_partition_index('public.events', ARRAY['device_id']::name[]);` 主动排队。执行器创建父索引定义，并发创建叶子分区索引并逐级挂接。对下表支持的本地未压缩超表，可用 `SELECT index_steward.queue_timescale_index('public.events', ARRAY['device_id','recorded_at']::name[]);` 排队。TimescaleDB 逐块提交，正在建立索引的块可能阻塞写入。

超表索引任务保存每次构建使用的随机名称。中断后执行器核对索引定义及分块覆盖。有效且覆盖完整的索引直接验收。执行器只在维护窗口清理定义和身份仍匹配的自建无效索引，再从头构建。旧版本遗留的无效索引由 DBA 审核。

`policy.timescale_discovery` 默认为 `advice`，从现有查询统计和列统计生成候选。调用 `queue_timescale_index(regclass,name[])` 批准对应候选。三参数版本接受 `btree` 和单列 `brin`。设置 `execute` 后，满足策略的候选可自动执行。`off` 停止发现。范围列与物理顺序高度相关、块足够大且已有 B-tree 不覆盖该列时，执行器才会推荐 BRIN。

`policy.timescale_build_mib_per_second` 用于按数据量估算初始构建时间。`detail.build_estimate` 和 `detail.build_elapsed_seconds` 可用于调整估算。单次 DDL 预算默认 30 分钟，可在维护窗口内配置至 12 小时。超出窗口或预算上限时，任务记录 `timescale_budget_policy` 并保留重试资格。窗口、预算上限或估算速率变更后，执行器提前复查原任务。

清理已核对归属的无效索引时，首次语句预算为 15 秒。超时后保留原任务并逐次增加预算，最高受 `ddl_timeout_seconds` 和当前维护窗口剩余时间约束。清理过程中可能持有与写入冲突的锁，锁等待仍受 PostgreSQL 执行器的 2 秒限制。

本地默认表空间的行存超表支持以下组合。安装 TimescaleDB 后，再启用 Steward 的索引任务。

| PostgreSQL | TimescaleDB | 构建 |
| --- | --- | --- |
| 14 | 2.8.0、2.19.3 | 正式 |
| 15 | 2.19.3 | 正式 |
| 16、17、18 | 2.32.1 | 正式 |
| 19 | 2.32.1 | 上游实验构建 `-DEXPERIMENTAL=ON`，另需开启 `policy.timescale_experimental` |

PG14 与 TimescaleDB 2.8.0 的混合压缩超表可开启 `policy.timescale_legacy_compression` 后显式排队。该组合的索引覆盖行存路径，压缩数据的查询由 TimescaleDB 的压缩执行路径处理。新版按索引定义核对覆盖。中断后若所有等价块索引的归属均能确认，执行器在维护窗口清理无效根索引并安排重建。归属不明确时进入人工审查。

`SELECT * FROM index_steward.timescale_pair_status();` 查看当前 PG 与 TimescaleDB 组合的兼容级别。GitHub 的 [PG19 兼容工作流](https://github.com/cuipengdba/pg-index-steward/actions/workflows/pg19-timescaledb.yml) 自动检查上游正式版。PG19 尚待 TimescaleDB 上游正式支持和双架构验收。`index_steward.timescale_storage(regclass)` 展示行存、压缩和列存块。

### Hypercore 列存优化

PG16–18 与 TimescaleDB 2.32.1 支持以下列存变更。DBA 先设置超表白名单，再显式开启 `policy.hypercore_changes` 并排队。执行仍受维护窗口、锁等待、磁盘、复制和配额保护。

| SQL 接口 | 操作 |
| --- | --- |
| `hypercore_settings(regclass)` | 查看分段、排序和稀疏索引设置 |
| `queue_hypercore_sparse(regclass,name,name)` | 为后续转换设置 Bloom 等值列和 minmax 范围列。已有显式稀疏配置交由 DBA 审核 |
| `queue_hypercore_rebuild(regclass)` | 在稀疏配置任务完成后，逐块原位重建已有列存块的元数据 |
| `queue_hypercore_layout(regclass,name,name)` | 设置单列 `segmentby` 和单列 `orderby`，将已有列存块逐块转换到新布局 |
| `approve_hypercore_rollback(bigint)` | 对进入退化审核的列存任务，排队恢复原配置并逐块处理已受影响的列存块 |

同时启用 `hypercore_changes` 和 `hypercore_auto`，并配置 `policy.allowed_tables` 后，执行器可针对高选择率等值列和范围列，自动排队并逐块构建 Bloom 与 minmax。候选需有可用的列统计。写入超过 `hypercore_max_write_rows_per_second`、存在显式稀疏配置或收益证据不足时，执行器记录筛选原因。

开启 `hypercore_validate_batches` 后，布局任务和自动稀疏索引任务先处理首块，再按自然流量的每次耗时、读块、WAL 和压缩块空间增幅验证。样本不足时继续采集。开启 `hypercore_auto_rollback` 后，持续退化且符合授权时在维护窗口恢复原配置和已变更块。两个自动列存开关均默认关闭。

百万行和千万行混合行列存结果见 [隔离测试报告](BENCHMARKS.md)。业务查询收益可通过自然流量判定。

主备切换后，执行器在 `failover_grace_seconds` 到期后重新核对超表索引。任务记录和索引需要已回放到新主库。隔离测试先停止旧主库，再提升物理备库并验证待恢复索引的全量覆盖。生产的旧主库隔离由高可用系统处理。

自建超表索引使用根和块的扫描计数判断连续闲置，块集合变化会重新计时。`policy.timescale_retirement` 和 `pg_index_steward.auto_drop_managed` 共同控制清理。带副本的实例可显式开启 `policy.timescale_replica_retirement`，仅支持已登记且证据完整的直连物理副本。`protect_index` 可保护定期查询所用的根索引和块索引。清理使用普通 `DROP INDEX`，锁等待上限为 250 毫秒，单条语句上限为 3 秒。

`pg-index-steward --queue --page-size 50` 显示任务状态、阻塞原因、下次重试时间与已覆盖块数。翻页时用 `--after-id` 传入上一页最后一个任务 ID。`policy.ddl_per_cycle` 默认为 1，可配置为 1–10，执行仍受每日配额和维护窗口限制。

`SELECT * FROM index_steward.timeseries_stalls();` 可读取长期受阻任务的空间需求、最大块、窗口容量与索引归属证据。锁、磁盘和回放条件恢复后沿用原任务 ID。索引归属无法确认时保留索引，等待 DBA 核对。

`pg-index-steward --progress JOB_ID` 或 `index_steward.timescale_job_progress(bigint)` 可查看超表建索引阶段、锁等待、已提交块数、维护窗口剩余秒数和下次尝试时间。`coverage_source` 表示块数来自实时目录或最近一次核对。DBA 可单独授予该查询函数的执行权限和 `index_steward` 的 schema 使用权限。

HypoPG 1.4.5 的源码随插件编译进 `pg_index_steward.so`。`index_steward.policy.use_hypopg` 默认开启。对部分普通表候选，在执行器连接内以生成的等值模板比较普通 `EXPLAIN` 计划。`detail.plan_evidence` 包含优化器成本与是否使用候选索引。该结果用于理解候选，真实业务效果以建成后的自然流量衡量。

DBA 可在 `index_steward.plan_samples` 登记有代表性的单条 `SELECT` 和绑定值，分别比较通用计划与定制计划，并查看虚拟索引估算体积。仅登记受信任的查询与参数。`index_steward.index_portfolio` 展示候选覆盖的查询数、表写入量及覆盖索引和部分索引建议。`index_steward.relation_hotspots` 按表和查询形态归组规划、执行、I/O 统计和活动会话等待采样。使用外部延迟监控时，可向 `index_steward.latency_samples` 写入按 query ID 聚合的 P95 与样本量。

将目标表加入 `policy.allowed_tables` 后可启用 `policy.auto_covering_indexes`。登记查询在通用计划和定制计划中都须使用虚拟覆盖索引产生 `Index Only Scan`，且预估成本至少下降 20%。并发实建前复核等价索引和写入速率，默认上限为每秒 100 行。实建后用自然流量验收；原索引满足其自身的清理条件且新索引判定为 `improved` 后，才解除替换保护。

新索引用自然流量复核。`verdicts` 保留建前与建后的调用次数、总耗时和块指标，输出 `observing`、`improved`、`mixed` 或 `regression_review`。这些指标反映均值趋势。DBA 可调用 `index_steward.approve_rollback(job_id)` 将回退排入维护窗口。`policy.auto_rollback` 默认关闭，启用后也要求持续的耗时和读块回退证据，且仍走索引身份、依赖和复制检查。回退完成后暂停该库的自动队列。

## 清理规则

插件和已有索引都需要满足连续观察至少 60 天且扫描计数未增长。`policy.idle_days` 可延长观察期。采样间隔超过 24 小时、计数变化、重启、统计重置或索引定义改变都会重新计时。执行前再次检查索引身份与依赖，保护约束、唯一、主键、外键查找路径、复制身份、表达式、部分索引和非 B-tree 索引。有复制时，只有各承担读流量的直连物理副本均纳入观测并通过证据检查，才进入删除。通过 libpq service 配置连接，服务名与主库 `pg_stat_replication.application_name` 对应，并登记到 `policy.replica_services`。级联、无槽离线备库等无法完整观测的拓扑应关闭自动删除。并发运维使用单独窗口，避免同时改变同一对象。

```sql
SELECT * FROM index_steward.recommendations ORDER BY id DESC LIMIT 30;
SELECT * FROM index_steward.verdicts ORDER BY job_id DESC LIMIT 20;
SELECT id, detail->>'ddl' AS recreate_ddl, message
FROM index_steward.jobs WHERE action = 'drop' ORDER BY id DESC;
```

清理前保存重建语句。恢复时根据保存的定义重建索引。执行器中断后核对目录状态，安全时继续，存在无效或归属不明确的对象时标记待处理。

普通表索引在主库或已验证副本观测到重复使用时，清理至少等到最近使用时间加上历史最长观测间隔的 1.5 倍，最长额外保护 730 天。只有一次使用记录或观测历史不足时，可为已知周期任务调用 `protect_index`。

## 队列和 PostgreSQL 日志

`index_steward.policy` 可设置 `paused`、`allowed_schemas`、`allowed_tables`、`daily_limit`、`min_free_bytes` 与 `ddl_timeout_seconds`。`allowed_tables` 使用带双引号的限定名，例如 `ARRAY['"public"."devices"']`。SQL 指标接口可单独授权 `USAGE ON SCHEMA index_steward` 和 `EXECUTE ON FUNCTION index_steward.status()`，用于跨实例获取只读汇总。

```bash
pg-index-steward --status --service primary_a --service primary_b
pg-index-steward --metrics --service primary_a --service primary_b
pg-index-steward --alerts --service primary_a --service primary_b
pg-index-steward --report --days 30 --service primary_a --service primary_b
```

`maintenance_report(integer)` 汇总任务完成率、阻塞时长和收益验收状态。`timeseries_report(integer)` 额外展示时序任务类型、兼容级别和下次复查时间，并保留超过查询周期的未完成任务。使用 CLI 的 `--report` 时，监控账号需要 `USAGE ON SCHEMA index_steward` 和这两个函数的执行权限。

`index_steward.set_paused(true)` 暂停新的数据库变更。`policy.rollout_percent` 控制纳入执行范围的表比例。可用 `index_steward.protect_index('schema.index_name', '2099-12-31')` 为周期任务保留索引。主备切换沿用业务既有的旧主隔离流程，执行器在发现新 WAL 时间线后按 `policy.failover_grace_seconds` 等待，并重新建立闲置观察基线。

`index_steward.table_health` 展示统计新鲜度、死元组比例和可见性估计，`index_steward.extended_statistics_advice` 显示多列统计建议。开启 `policy.auto_analyze` 后，统计刷新可按现有维护窗口和资源规则执行。`index_steward.partition_index_progress` 和 `index_steward.timescale_chunk_index_details` 分别展示原生分区索引进度与 TimescaleDB 分块约束和索引定义。

在 PostgreSQL 的常规日志中搜索 `PG Index Steward`。日志包含结构化事件、数据库名、任务 ID、动作、阻塞原因和重试时间。日志路由遵循 `log_destination` 与 `log_min_messages`，连接失败时执行器在标准错误记录故障。轮询过程中读取 `pg_stat_statements.track=all` 能看到已记录的嵌套语句。规划耗时取自已有的 `track_planning` 统计，未启用时该字段不可用于判断重规划成本。

## 测试、打包与发布

`tests/integration.sh`、`tests/recovery.sh` 和 `tests/failover.sh` 使用独立临时 PGDATA，覆盖安装、升级、锁冲突恢复、分区任务、主备切换和混合读写。GitHub Actions 在原生 x86_64 与 ARM64 runner 上分别验证 PG14–19。离线升级从已发布的 v4.0.0 签名包开始，使用隔离数据库验证配置、队列、已有索引及升级前的排队任务能否继续执行。测试规模与结果见 [验收记录](BENCHMARKS.md)，版本变更见 [CHANGELOG](CHANGELOG.md) 与 [ROADMAP](ROADMAP.md)。

下载包、`SHA256SUMS` 和 `provenance.jsonl` 后可核对哈希和 GitHub 构建签名。完全离线校验时，在联网环境提前运行 `gh attestation trusted-root > trusted_root.jsonl` 并携带可信根及校验工具。

```bash
sha256sum -c SHA256SUMS --ignore-missing
gh attestation verify pg-index-steward-4.0.0-linux-x86_64.tar.gz \
  --repo cuipengdba/pg-index-steward --bundle provenance.jsonl \
  --custom-trusted-root trusted_root.jsonl
```
