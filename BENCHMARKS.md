# 时序查询与恢复验收

## v4.1 Hypercore 独立对照矩阵

`tests/hypercore-matrix.sh` 在均匀和偏斜分布下分别运行 Bloom、`minmax` 和列存布局对照。每种优化使用自己未修改的基线。默认每组装载 1 亿行、64 个块，其中 48 个为列存。每条 SQL 在变更前后各采样 200 次。汇总报告包含结果摘要校验、P95 变化、重启后读块与执行时间、回滚写入延迟和关系大小。报告逐项标记查询 P95 是否下降至少 20%。

用原参数和同一个矩阵 ID 重新运行可复用完整用例和中断用例的已提交进度。所需空间包含尚未完成的检查点和已完成用例保留的数据。双架构 CI 用 10 万行执行整个矩阵。

## v4.0 断点恢复

在专用测试实例设置 `PGIS_HYPERCORE_RUN_ID` 后重新运行 `tests/hypercore-large.sh` 可继续同一份数据和测试参数。每个数据块与它的行数记录在同一事务提交，采样只保存完整批次。`PGIS_TEST_MAX_LOAD`、`PGIS_TEST_MIN_MEMORY_MIB` 和 `PGIS_TEST_DISK_FLOOR_BYTES` 分别控制主机一分钟负载、可用内存和磁盘余量。`PGIS_HYPERCORE_RETRY_SECONDS` 可设置资源恢复的自动复查间隔。测试结束后可在停止隔离实例的情况下清理对应的检查点目录。

## v3.41.0–v3.50.0 验收进度

| 验收项目 | 已观察结果 |
| --- | --- |
| PG19 与 TimescaleDB | 2026 年 11 月 29 日探测的最新正式版为 2.32.1。默认构建未包含 PG19，Steward 的 PG19 组合按实验级别处理。 |
| 同一任务跨资源故障恢复 | PG18.7 和 TimescaleDB 2.32.1 的 16 块用例通过。磁盘、根表锁与复制回放保护依次触发。执行后端在提交 4 块索引后终止，隔离旧主并提升备库后，原任务自动清理和重建，根索引有效，覆盖 16/16，原查询结果和已有索引通过检查。 |
| 100、250 和 500 GiB 超表 | 容量检查已通过负向用例。完整数据规模等待可用的独立测试卷。 |
| Hypercore 亿行负载 | 1 亿行已装载并通过行数校验，覆盖 48 个列存块和 16 个行存块。主机负载升高后暂停基准服务，数据保留在隔离实例，完整性能对照待完成。 |
| 72 小时混合故障 | 持续运行中。首轮锁与磁盘、构建中断、回放与切主、组合故障链通过。 |

v3.46.0 至 v3.50.0 的候选代码已通过发布前 CI。矩阵包含原生 PG14–19、已登记的 TimescaleDB 版本对、内置 HypoPG、x86_64 和 ARM64 签名打包与断网安装。v3.50.0 在两种架构上均验证了从已发布的 v3.40.0 签名包升级。当前已发布版本与安装包见 [GitHub Releases](https://github.com/cuipengdba/pg-index-steward/releases)。

大规模模式在初始化数据库前检查独立挂载卷。100、250、500 GiB 模式分别需要至少 450、1,100、2,200 GiB 空闲空间，容纳主备两份数据、WAL 和执行器的建索引余量。以下示例使用专用测试卷，磁盘故障阶段会临时占用大部分空闲空间。

```bash
PGIS_LARGE_DATA_VOLUME=/mnt/steward-test \
PGIS_SCALE_REPORT=/tmp/steward-recovery-500.json \
bash tests/failover.sh /path/to/isolated/pg_config scale resource500
```

持续测试可使用 `PGIS_SOAK_SECONDS=259200 PGIS_SOAK_RESOURCE_CHAIN=1` 运行 `tests/timescale-soak.sh`。脚本输出逐轮验收日志和组合故障的 JSON，达到指定时长后生成 `completed`。

### 独立列存优化对照

PG18.7 与 TimescaleDB 2.32.1 的百万行隔离样本包含 10 个列存块和 2 个行存块。下表每行独立建基线，两个客户端执行同一条 SQL，变更前后各采样 200 次并校验结果一致。

| 数据分布与优化 | 原 SQL | 变更前 P95 | 变更后 P95 | P95 降幅 |
| --- | --- | ---: | ---: | ---: |
| 偏斜分布，Bloom | `SELECT device FROM public.scale_events WHERE payload=md5('20123')` | 307.190 ms | 195.489 ms | 36.4% |
| 偏斜分布，minmax | `SELECT sum(reading) FROM public.scale_events WHERE reading BETWEEN 20010 AND 20025` | 174.821 ms | 168.250 ms | 3.8% |
| 偏斜分布，设备分段 | `SELECT device,count(*) FROM public.scale_events WHERE device<4 GROUP BY device ORDER BY device` | 299.737 ms | 285.196 ms | 4.9% |
| 均匀分布，Bloom | `SELECT device FROM public.scale_events WHERE payload=md5('20123')` | 311.048 ms | 314.974 ms | −1.3% |

偏斜样本的 `minmax` 范围查询使用了新元数据，P95 降幅低于 20% 验收目标。均匀样本的 Bloom 等值查询出现小幅延迟上升。用 `PGIS_HYPERCORE_QUERY=equality`、`range` 或 `grouped` 单独采样相应查询，结合 `PGIS_HYPERCORE_OPTIMIZATION` 选择每轮改动。

## Hypercore

隔离测试使用 PostgreSQL 18.7 和 TimescaleDB 2.32.1。1,000 万条确定性样本跨 16 个块，12 个列存块和 4 个行存块。并发测试对每种 SQL 运行 80 次，四个客户端并行。对比改动前后的原 SQL、结果摘要与 `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)`。重启实例后另取首轮执行计划观察 PostgreSQL 共享缓冲区冷启动，操作系统页缓存保留。

| 原 SQL 负载 | 变更前 P95（ms） | 变更后 P95（ms） | 降幅 |
| --- | ---: | ---: | ---: |
| 高选择率等值 | 2,499.575 | 829.040 | 66.8% |
| 高选择率范围 | 2,169.433 | 1,170.497 | 46.0% |
| 分组计数 | 2,613.133 | 2,391.815 | 8.5% |
| 最近一条记录 | 4.833 | 2.131 | 55.9% |
| 含迟到数据的 200 行插入，事务回滚 | 4.876 | 3.269 | 33.0% |

四种查询结果一致。总表空间由 579,911,680 字节增至 590,053,376 字节，增幅约 1.75%。分组计数和最近值同时受缓存状态、数据分布与其他并发查询影响。插入用例测量语句耗时，事务随后回滚。

PG16.16 的百万行均匀分布样本中，热缓存等值 P95 从 162.285 ms 降至 121.532 ms，范围 P95 从 110.976 ms 增至 147.704 ms。分组和最近值查询也分别增加约 4% 和 25%。十次重启采样中，等值和范围执行 P95 分别从 275.722 ms 降至 215.519 ms、从 501.063 ms 降至 108.492 ms。不同查询、数据分布和缓存状态的收益幅度各异。

PG18.7 和 TimescaleDB 2.32.1 的 16 万行样本中，Bloom 等值查询的执行 P95 从 9.787 ms 降至 1.413 ms，`minmax` 范围查询从 0.917 ms 降至 0.165 ms。两条查询各在改动前后采样 100 次。按设备组重新分段后，包含 `first`、`last` 和 `count` 的原查询结果一致，单次计划共享块从 759 降至 19，执行耗时从 16.671 ms 降至 13.716 ms。批次元数据聚合是否生效取决于具体查询和执行计划。

运行 `PGIS_HYPERCORE_ROWS=10000000 PGIS_HYPERCORE_REPORT=/tmp/hypercore.json bash tests/hypercore.sh /path/to/isolated/pg_config` 可复测。将行数设为 `1000000` 可复测百万行样本。`PGIS_HYPERCORE_DISTRIBUTION=uniform` 切换成均匀分布，`PGIS_HYPERCORE_COLD_RESTARTS=10` 重复测量重启后执行时间并计算 P95。报告含四种原 SQL 的结果摘要、冷启动与并发计划、读块、延迟原始数据和空间变化。双架构 GitHub CI 保存百万行 JSON。

## 大超表

| 场景 | 隔离验收 |
| --- | --- |
| 短窗口 | 12.2 GiB、128 块。大任务等待足够的窗口，旁路小任务先完成。窗口扩展后原任务建成并覆盖 128 块 |
| 块锁、磁盘不足、复制回放受阻 | 释放真实块锁、清理专用测试卷或恢复备库回放后，原任务继续并完成覆盖 |
| 执行器中断 | 12.2 GiB 超表分别在 0、63、126 个块索引已提交时终止执行器。中段用例另外重启 PostgreSQL。三次沿用原任务 ID，根索引有效并覆盖全部 128 块，原查询结果一致 |
| 清理超时 | 真实大表用例的清理预算从 15 秒增加到 60 秒后完成，随后重建索引。CI 用受控 PostgreSQL 事件触发器复现首次清理超时；下一次以 30 秒预算恢复 |
| 物理切主 | 暂停回放、写入 WAL、恢复回放、隔离原主并提升备库。迟到写入与新增块保留，已移除的块退出覆盖范围，最终 128 个现存块全部有索引 |
| 长时间混合故障 | `tests/timescale-soak.sh` 连续运行 48 小时，保存每轮用例状态与实测耗时。正常结束后生成 `completed` 记录 |

所有用例使用私有 Unix socket 和独立 PGDATA。中断验收为隔离实例设置每日 40 次 DDL 尝试的配额，以便在同一窗口完成三轮演练。矩阵将 PG14–19 原生构建、TimescaleDB 正式组合与 PG19 实验组合分别验收。
