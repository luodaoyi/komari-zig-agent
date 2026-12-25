# Issue #83 磁盘总量覆盖评估

**DEFERRED（暂缓合入生产实现）。** 手工指定 20 GiB 只能声明分母，不能证明已用量属于哪个租户。共享池缺少租户计数时，继续报告原始整对数据。本文只评估策略，不增加配置入口、命令行参数或采集分支。

## 复现方法

在仓库根目录用 Zig 0.16.0 执行 `zig build test`。新增测试入口为
`test/disk_total_eval_test.zig`，测试名均含 `83 step`。实验不需要真实 Btrfs、管理员权限或租户目录。

1. 复用 `test/disk_filter_test.zig` 的 DiskFixture.multiSubvol，写入临时 mountinfo 和 qgroup 属性。两租户同属 fs-a、设备 8:1，按路径分别采样。
2. 通过 DiskEnv.statfs_ctx 注入同一个池，用 linux_disk.diskInfoWithEnv 逐轮读取，绕过聚合缓存。只改 B 的 referenced 和池 used，A 的文件只初始化一次。
3. 用 btrfs_quota.parseSysfsUint64 读取 A 的原始 referenced，另行检查采集器整对输出。将 sysfs 根指向不存在的路径复测。全程不递归扫描租户文件。
4. 第二步独立运行解析、优先级和覆盖决策。以真实挂载列表验证去重，以新鲜配额样本验证收缩，逐模式检查 BasicInfo 和 Snapshot 的投影。

本次宿主机 Windows 环境运行 `zig build test --summary all` 结果为 **114/114 steps succeeded; 614/653 tests passed (39 skipped)**，其中 `test/disk_total_eval_test.zig`（含其导入的 `disk_filter_test.zig` 与 `zfs_test.zig`）**34 pass, 3 skip (37 total)** 全部通过。

## 第一步：已用量归属

| 来源 | total / used 的归属 | 能否作为单租户覆盖依据 |
|---|---|---|
| 独占 ext4 卷 | statfs 反映整个文件系统 | 仅在独占关系已证实且只选一个卷时可用，类型本身不证明独占 |
| 共享 Btrfs / OverlayFS | 池或上层可写层的后端文件系统，可能包含其他租户 | 否，单独选中根挂载也无法证明隔离 |
| Btrfs qgroup 可读（#75） | 同一 FSID、subvolid 的 max_referenced 与 referenced | 有效限制优先用完整配额对。无上限时原始计数仅作候选证据 |
| Btrfs qgroup 不可读或缺失 | 退回池级 statfs | 否，不能沿用上轮租户值 |
| ZFS pool（#77，反例） | 池容量与已分配量覆盖多个 dataset | 否，池去重不能证明 dataset 归属 |

### 两租户对照

以下数值均为 GiB，括号内依次为 total、used。B 的测试上限固定为 500，避免其增长触发其他回退。

| 观测对象 | 初始 | 仅 B 增长后 |
|---|---:|---:|
| B，/data，subvolid=257 | (500, 5) | (500, 300) |
| 池 statfs | (2048, 800) | (2048, 1095) |
| A，/，subvolid=256，两个 flags 分支的原始 referenced | 5 | 5 |
| A，limit_flags=1，max_referenced=20 | (20, 5) | (20, 5) |
| A，limit_flags=0，现有采集器输出 | (2048, 800) | (2048, 1095) |
| A，qgroup 路径不存在 | (2048, 800) | (2048, 1095) |

B 增加 300 − 5 = 295，池增加 1095 − 800 = 295，A 的 referenced 增量为 0。
夹具证明在给定计数下读取 A 不受 B 的独立写入影响。无上限时，原始计数仍可读，但 #75 没有完整配额对可采用。
池 used 跟随 B 变化，失去作为 A 分子的资格。该实验没有验证真实内核下共享区块、快照或配额重扫期间的计费语义。

### 上游 Go 1.7.0 对照

[monitoring/unit/disk_quota.go](https://github.com/komari-monitor/komari-agent/blob/1.7.0/monitoring/unit/disk_quota.go)
通过 scanUsedCached 在后台调用递归 scanUsed，单次预算 2 分钟，缓存 TTL 为 5 分钟。
扫描结果不可用时取 stat.Used，随后将超过指定总量的 used 截到 total。
因此共享池的 800 GiB 和 1095 GiB 都会被显示成 20 / 20 = 100%，掩盖 A 实际的 5 / 20 = 25%。
即使专用卷真实使用 25 GiB，截到 20 GiB 也会抹去 5 GiB 的冲突证据。本评估不引入扫描、扫描缓存或截断。

## 第二步：纯函数与冲突决策

### 单位和层级

parseDiskSizeBytes 去除首尾 ASCII 空白，后缀忽略大小写。整数直接按十进制解析为 u64，乘加检查溢出。
小数部分从右向左逐位乘倍率，只接受可精确表示为整数字节的结果，不经 f64。

| 输入 | 计算 | 字节或结果 |
|---|---|---:|
| 无后缀或 B | × 1，例 7b | 7 |
| K / KB / KiB | × 1024¹ | 1,024（1K） |
| M / MB / MiB | 512M = 512 × 1024² | 536870912 |
| G / GB / GiB | 1.5GiB = 3 × 1024³ ÷ 2 | 1610612736 |
| 10G | 10 × 1073741824 | 10737418240 |
| 20G | 20 × 1073741824 | 21474836480 |
| T / TB / TiB | 1T = 1024⁴ | 1099511627776 |
| P / PB / PiB | 1P = 1024⁵ | 1125899906842624 |
| 18446744073709551615 | 2⁶⁴ − 1 | 精确接受 |
| 18446744073709551616、16384PiB | ≥ 2⁶⁴ | 拒绝 |
| 空、0、负数、NaN、Inf、错误后缀、0.5B | 非正、非法或不足整字节 | 拒绝 |

resolveDiskTotalLayer 先选择最高优先级的已提供值，再解析。无效高层值显式报错。

| CLI | Env | JSON | 结果 |
|---|---|---|---|
| — | — | — | 无覆盖 |
| 10G | — | — | 10 GiB |
| 10G | 15G | — | 15 GiB |
| 10G | — 或 15G | 20G | 20 GiB，JSON > Env > CLI |
| 10G | — | bad | InvalidSize |

### 整对切换

evaluateDiskTotalOverride 只接收当前样本，返回模式、完整数据对和原始证据。以下覆盖值均为 20 GiB。

| 原始对或选择 | 当轮证据 | 决策和输出（GiB） |
|---|---|---|
| (50, 5) | 已证实单租户 used=5 | (20, 5)，25% |
| (2048, 800) | 只有池 used 或租户 used 缺失 | 保留 (2048, 800)，不拼接、不补零 |
| / 与 /srv/sub1-bind | 同 FSID、同 subvolid=256，有效 qgroup 去重为 1 | 可使用 (20, 5) |
| / 与 /data，或 / 与 /backup | 不同子卷或不同卷，均为 2 | 拒绝，保留各自原始聚合对 |
| (50, 25) | 25 > 20 | 标记 over_limit，保留 (50, 25) 和原始 25 |
| (2048, 800) | 自动配额由 (15, 5) 收缩至 (12, 5) | 逐轮采用 (15, 5)、(12, 5) |
| (2048, 800) | 配额读取转为 EACCES 或 ENOENT | 恢复 (2048, 800)，丢弃旧配额对 |

EACCES 由纯函数注入，ENOENT 另通过删除临时 referenced 文件验证采集器回退。
测试用同一决策构造真实类型，逐项断言 `BasicInfo.disk_total == Snapshot.disk.total`。
这验证了投影契约，未验证两个生产采集时点跨缓存的一致性。

## 重新考虑合入的门槛

仅考虑一个可唯一识别、可证明独占的卷，或一个能稳定映射到租户的 Btrfs 子卷。重新评审前需同时满足以下条件。

- 在真实 Linux 双租户环境复现隔离，明确无上限、共享区块、快照和重扫时 referenced 的归属与有效性。
- 仅依赖有界元数据读取。权限撤销、挂载变化和配额收缩后，在下一次有效采样中整对更新，不能跨身份复用旧值。
- 生产集成测试证明基础信息与快照共享同一决策，拒绝原因可诊断，原始证据可追溯。

共享池裸统计、OverlayFS 后端、ZFS 池和多卷聚合均排除在首期范围外。门槛满足前维持 **DEFERRED（暂缓合入生产实现）**。
