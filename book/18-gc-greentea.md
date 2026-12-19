# GS-18｜内存与GC｜Green Tea、分代提案与 GC 的未来

> **一句话**：把 STW 压进 0.1 ms 以下之后，Go 垃圾收集器用十年时间定位到真正的性能瓶颈——标记循环里超过 35% 的 CPU 周期都停顿在跨页随机访问内存上；Go 放弃了常驻写屏障代价过高的 ROC 与分代 GC，转而在 Go 1.24 补齐 `weak.Pointer` 与 `runtime.AddCleanup`、在 Go 1.25–1.26 用按 8 KiB Span 扫描并叠加 AVX-512 的 Green Tea GC 重构内存局部性，同时把手动 `arena` 无限期搁置并转向隐式 Memory Regions 与编译器自动释放。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务升级 Go 1.26 后 GC CPU 在部分集群直降 30% 以上，在另一批数据库或索引服务上却几乎持平，甚至在稀疏堆或特定平台出现小幅回归；
> - 团队争论「Go 为什么不像 JVM G1 那样上分代收集器」，却拿不出常驻写屏障盈亏平衡点与值语义逃逸分析的定量依据；
> - 线上把高频短命连接表迁向 Go 1.23/1.24 的 `unique.Handle` 或 `runtime.SetFinalizer` 后，反向触发单协程清理积压或循环引用永久泄漏直至内核 OOM；
> - 容器动态调整 cgroup CPU 配额后，旧版 Go 仍按宿主机物理核数拉起过量后台标记协程并放大 CFS 限流，需要理清 Go 1.25 容器感知 `GOMAXPROCS` 与 Pacer、50% 漏桶的联动。
>
> 使用方式：第 1 章剖析 Green Tea GC 的 8 KiB `spanInlineMarkBits`、三态所有权、FIFO `spanQueue`、AVX-512 向量扫描与 100 万对象局部性算例；第 2 章还原 ROC 与非搬移分代 GC 被搁置的机制与盈亏算术；第 3 章拆解 Go 1.24 `weak.Pointer`、`runtime.AddCleanup` 与 Go 1.25 并发清理；第 4 章覆盖 `GOEXPERIMENT=arenas` 冻结、Memory Regions、`runtime.freegc` 与容器 CPU 限额自适应；第 5 章复盘 DoltHub、Tailscale `derptrackd`、Pyroscope Cloud 公开案例与示意算例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Green Tea 把标记单位从对象改成 8 KiB Span，在 Go 1.26 默认降 10%–40% GC 开销**：旧版按对象三色图泛洪把平均 85% 的 GC 时间花在扫描循环，其中超过 35% 的周期停等堆内存读取 [[1]](https://go.dev/blog/greenteagc)[[2]](https://github.com/golang/go/issues/73581)。Green Tea（Go 1.25 实验 [[3]](https://go.dev/doc/go1.25)、Go 1.26 默认 [[4]](https://go.dev/doc/go1.26)）对 16 B–512 B 小对象改用每页末尾 128 B `spanInlineMarkBits` 与 FIFO `spanQueue` 攒批扫描，实测降低 10%–40% GC 开销；在支持 AVX-512 与 GFNI 的 Intel Ice Lake / AMD Zen 4 及更新 `amd64` 处理器上再额外降低约 10% [[4]](https://go.dev/doc/go1.26)[[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)[[6]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/scan/scan_amd64.go)。
- **ROC 与非搬移分代 GC 败在常驻写屏障税与逃逸分析抵消**：Go 2016 年 ROC 请求导向收集器提案 [[7]](https://docs.google.com/document/d/1gCsFxXamW8RRvOe5hECz98Ftk-tcRRJcDFANj2VwCB0/edit) 因常驻写屏障与跨圈传递发布遍历令 Go 编译器变慢 30%–50%，后续 Sticky Bits 非搬移分代原型也因 ~5% 常驻屏障税在常规基准上整体回归 [[8]](https://go.dev/blog/ismmkeynote)。按 `calc/18.py` 算术，即使年轻代能削去 20% 收集开销，总 GC CPU 占比也需超过 25.0% 才刚好打平 5.0% 常驻写屏障税。
- **Go 1.24 `weak.Pointer` + `runtime.AddCleanup` 终结 `SetFinalizer` 双周期复活与环泄漏**：`SetFinalizer` 会复活对象导致至少 2 轮完整 GC 才释放内存，且含循环引用即永久泄漏 [[12]](https://go.dev/blog/cleanups-and-weak)[[14]](https://github.com/golang/go/issues/67535)。Go 1.24 上线 8 B 间接句柄 `specialWeakHandle` 与无复活清理 [[10]](https://go.dev/doc/go1.24)[[16]](https://github.com/golang/go/blob/master/src/weak/pointer.go)[[18]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)，10 万条 128 B 过期条目首轮即释放主体，单轮滞留由 12.21 MiB 降至 781.2 KiB（-93.8%）；Go 1.25 响应 Tailscale OOM 报告将清理升级为多协程并发执行 [[3]](https://go.dev/doc/go1.25)[[15]](https://github.com/golang/go/issues/71825)[[27]](https://github.com/golang/go/issues/71772)。
- **手动 `arena` 无限期搁置，未来走向隐式 Memory Regions 与编译器自动释放**：Google 内部大服务与 Pyroscope Cloud 实测 `GOEXPERIMENT=arenas` 虽分别拿到最高 15%（CPU 与内存）与约 8.0%（CPU）的节省 [[19]](https://github.com/golang/go/issues/51317)[[28]](https://pyroscope.io/blog/go-1-20-memory-arenas/)，提案 `#51317` 仍因 `*arena.Arena` 签名传染与释放后崩溃风险在 2023 年 1 月无限期搁置 [[19]](https://github.com/golang/go/issues/51317)[[20]](https://github.com/golang/go/blob/master/src/runtime/arena.go)。Go 团队改向零签名侵入的 Memory Regions（`#70257`） [[21]](https://github.com/golang/go/discussions/70257) 与编译器自动释放 `GOEXPERIMENT=runtimefreegc`（`#74299`） [[22]](https://github.com/golang/go/issues/74299)。
- **Go 1.25 容器感知 `GOMAXPROCS` 让 Pacer 与 50% CPU 漏桶随 cgroup 配额实时联动**：Linux 容器下 `defaultGOMAXPROCS` 对 cgroup 配额向上取整且下限为 2，`sysmon` 每秒检测变更触发 `procresize` 与 `gcCPULimiter.resetCapacity` [[3]](https://go.dev/doc/go1.25)[[23]](https://github.com/golang/go/issues/73193)[[24]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)。64 核宿主机跑 2.0 核容器时，后台 Dedicated Worker 不再误启 16 个（超配 8.0×），而是自动校准为 0 个专用配 25.0% Fractional、漏桶容量收束至 2.0 cpu-s。

沿着本书「结构、时序、成本、演进」四个维度，本篇承接 [GS-17](./17-gc-mark-barrier.md) 之后的新一代回收与生命周期演进层：结构维度剖析 8 KiB Span 末尾 `spanInlineMarkBits`、`PtrMask` 与 `specialWeakHandle` 布局；时序维度追踪 FIFO `spanQueue` 攒批、SPMC 窃取、`weak→strong` 屏障与并发清理；成本维度量化 100 万对象局部性、常驻屏障盈亏线、10 万条目滞留与容器限核联动；演进维度把 Go 1.8 到 Go 1.26 的改局部性、去复活、免回收三条路线串成一体（早期 Go 1.14 架构地图可对照《Go 语言设计与实现》 [[30]](https://draven.co/golang/)，持续演进脉络可对照更新至 Go 1.26 的《Go 语言底层原理剖析》 [[31]](https://golang.design/under-the-hood/)，本篇源码字段与数值均回源至 Go 1.26.1 官方实现）。堆分配器见 [GS-16](./16-memory-allocator.md)，三色标记与 Pacer 基础见 [GS-17](./17-gc-mark-barrier.md)，栈伸缩见 [GS-19](./19-stack-management.md)，线上观测见 [GS-20](./20-runtime-metrics-trace.md)。

![Go GC 演进：从降停顿转向改局部性与免回收](assets/18-gc-greentea/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为什么升级 Go 1.26 后有的服务降 35% GC CPU、有的几乎持平 | 8 KiB `spanInlineMarkBits`、三态所有权、FIFO `spanQueue`、AVX-512 `ScanSpanPacked` | `GODEBUG=gctrace=2`、`runtime/mgcmark_greenteagc.go` |
| 第 2 章 | Go 为什么至今不做分代收集器，ROC 提案卡在哪里 | ROC 私有/共享边界、Sticky Bits、常驻写屏障盈亏线与逃逸分析 | `go build -gcflags='-m'`、CPU profile |
| 第 3 章 | 如何安全实现弱引用缓存并避开 `SetFinalizer` 泄漏 | `weak.Pointer` 8 B 句柄、`runtime.AddCleanup` 单周期并发清理 | `GODEBUG=checkfinalizers=1`、`pprof` |
| 第 4 章 | `arena` 还能用吗，未来怎么降 GC，容器限核如何联动 Pacer | `userArena` 8 MiB Chunk、`#70257` Regions、`#74299` `freegc`、容器感知 `GOMAXPROCS` | `/sched/gomaxprocs:threads`、`runtime/metrics` |
| 第 5 章 | 真实团队试用 Green Tea、`unique` 与 `arena` 踩了哪些坑 | DoltHub、Tailscale `derptrackd`、Pyroscope Cloud 公开案例与 1M 算例 | `gctrace=2`、`pprof`、`go tool trace` |
| 第 6 章 | 灰度 Go 1.26 Green Tea 或排查清理积压该怎么查 | 12 项量化核查与处置阈值 | `GOEXPERIMENT`、`GODEBUG`、`runtime/metrics` |

---

## 第 1 章 · Green Tea GC：按 8 KiB Span 扫描如何重构内存局部性

Go 1.8 混合写屏障把 STW 停顿压进 0.1 ms 之后，Go 收集器近八年一直沿用「按单个对象」的并行三色图泛洪（graph flood）算法 [[1]](https://go.dev/blog/greenteagc)[[9]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)。当服务规模进入 64–128 核大内存与 NUMA 时代，Go 团队在 2025 年 5 月发布的追踪单 `golang/go#73581` 与官方博客给出了一组底层剖析数据：Go GC 总耗时约 90% 花在标记（清扫仅占 10%），平均 85% 的 GC 时间集中在核心扫描循环内，而扫描循环里有超过 35% 的 CPU 周期纯粹停顿在等待堆内存读取上 [[1]](https://go.dev/blog/greenteagc)[[2]](https://github.com/golang/go/issues/73581)。

### 1.1 为什么 85% 的时间卡在扫描循环，超 35% 周期耗在内存停顿

传统按对象标记的逻辑很直白：每发现一个指向白色堆对象的指针，就设置该对象的标记位并把对象地址压入每 P 的 LIFO `workbuf`（2 KiB）；随后从栈顶弹出地址，查类型指针位图逐字读取内部指针并继续压栈 [[1]](https://go.dev/blog/greenteagc)。把这套图遍历放到真实 CPU 缓存层级上，立刻撞上三重微架构惩罚：

- **跨页随机跳转摧毁预取与缓存命中**：对象在图中的邻接关系与物理内存布局往往脱节。从 LIFO 队列弹出 64 B 对象后，读取指针字段会跳向另一张毫无空间关系的 8 KiB 页面，硬件预取器失效，TLB 与末级缓存（LLC）持续未命中。
- **元数据与对象本体分离放大缓存行访问**：Go 1.24 路径处理每个新发现指针 `p` 时，既要经 `mheap_.arenas` 查外置 `mspan`，又要读写堆外 `gcmarkBits`，弹出时再读对象本体与掩码，单对象平均触及约 3.00 条彼此分离的随机缓存行 [[2]](https://github.com/golang/go/issues/73581)。
- **多核竞争加剧内存总线拥塞**：随着核心数持续增加、单核可用内存带宽反降，几十个标记协程同时对分散内存页发起随机读和原子写，共享全局 `work.full` 队列与原子位图更新成为多路 NUMA 的扩展天花板 [[2]](https://github.com/golang/go/issues/73581)。

Green Tea（最初由 Austin Clements 在 2018 年提出，2025 年由 Michael Knyszek 与 Austin Clements 落地）把思路反了过来：不再把「对象」放进工作队列，而是把 8 KiB 对齐的「Span 页面」放进工作队列，刻意延迟扫描以在同一 Span 上攒够多个待扫对象，再按物理地址顺序整页批扫 [[2]](https://github.com/golang/go/issues/73581)[[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)。

![按对象随机跳页 vs 按 8 KiB Span 连续扫描](assets/18-gc-greentea/fig-02.svg)

### 1.2 `spanInlineMarkBits`、三态所有权与单对象防回归快路径

要让按 Span 扫描在不查 `mspan` 的前提下高速推进，Green Tea 对单页小对象 Span 做了尾部内联改造。Go 1.26.1 `runtime/mgcmark_greenteagc.go` 中的 `gcUsesSpanInlineMarkBits(size)` 明确限定为 `heapBitsInSpan(size) && size >= 16`，即仅覆盖对象大小在 16 B 到 512 B（`MinSizeForMallocHeader = 512`）之间的单页 8 KiB（`PageSize = 8192 B`）小对象 [[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)。8 B 对象（单页对象数超出 63 B 位图上限 504）与大于 512 B 的中大对象仍走原有 `scanObject` 路径。

每个符合条件的 8 KiB 含指针小对象 Span 末尾紧挨着两块各占 128 B 的元数据（总开销 256 B，占整页 3.1%，剩余可用对象区 7,936 B） [[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)：

```go
// runtime/mgcmark_greenteagc.go (Go 1.26.1)
type spanInlineMarkBits struct {
    scans [63]uint8         // 已扫描位图（最多 504 位，覆盖 16 B 档 496 对象）
    owned spanScanOwnership // 1 字节三态所有权：0=Unowned, 1=OneMark, 2=ManyMark
    marks [63]uint8         // 已发现标记位图（seen / pre-mark bits）
    class spanClass         // 1 字节尺寸分级与 noscan 标志，免查 mspan
}

const (
    spanScanUnowned  spanScanOwnership = 0         // 未被任何队列持有
    spanScanOneMark                    = 1 << iota // 仅 1 个对象触发入队
    spanScanManyMark                               // 在队期间累积 >=2 个标记
)
```

紧贴 `spanInlineMarkBits` 前方的 128 B 是 `gc.PtrMask`（64 位下每 8 B 字占 1 bit，$`8{,}192 / 8 / 8 = 128\text{ B}`$）。这套尾部内联布局带来三项关键收益 [[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)：

1. **零 `mspan` 解引用定位元数据**：遇到指针 `p` 时，先查 `heapArena.pageUseSpanInlineMarkBits` 单比特位图确认该页启用内联位图，再通过页对齐 `base := alignDown(p, 8192)` 加常量偏移 `8192 - 128` 直接定位 `spanInlineMarkBits`，用 `q.class` 里的除数魔数算出 `objIndex`，全程不碰外置 `mspan`。
2. **双位图无损表达三色**：`marks` 表示「已发现（至少为灰）」，`scans` 表示「已扫完（黑）」。Span 出队时 `spanSetScans` 逐 64 位字算 `toGrey := marks &^ scans` 并原子 `Or64` 写回 `scans`，既算出精确未扫差集 `toScan`，又保证并发新写入 `marks` 时每个对象只扫一次。
3. **三态所有权 `owned` 兜底稀疏退化**：若某堆局部性很差、Span 在队里转一圈只有 1 个对象被标灰，全量合并 63 字节双位图反而不如旧算法 [[2]](https://github.com/golang/go/issues/73581)。Green Tea 一方面把 8 KiB 对齐基址低 13 个零位复用起来，入队 `objptr(spanBase | objIndex)` 免费携带首个触发对象的索引；另一方面 `tryAcquire()` 首次把 `owned` 从 `spanScanUnowned (0)` 原子置为 `spanScanOneMark (1)`，仅当同页再次命中时才抬升到 `spanScanManyMark (2)`。出队调用 `imb.release()`（`atomic.Xchg8` 归零并返回旧态）时，若旧态仍为 `spanScanOneMark`，立即走 `scanObjectSmall` 单对象快路径，跳过整页位图差集。

源码 `spanInlineMarkBits.init` 还针对操作系统细节做过一次精巧修补（`go.dev/issue/74375`）：编译器默认隐式 nil 检查会先读内存触发缺页，对刚向内核申请的新虚拟页先读后写会诱发只读零页映射再立刻 COW 刷新页表与 TLB；运行时因此在该处手写显式分支 nil 检查，并用 `memclrNoHeapPointers` 利用 128 B 对齐宽指令清零 [[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)。

![Green Tea 三态所有权把稀疏与稠密扫描分流](assets/18-gc-greentea/fig-03.svg)

### 1.3 FIFO `spanQueue` 攒批、SPMC 工作窃取与 AVX-512 向量化

队列弹出顺序直接决定攒批密度。作者在 `#73581` 中对比了 FIFO、LIFO、最稀疏优先、最稠密优先、随机与地址有序六种策略，只有 FIFO 积累出最高的每页平均扫描密度 [[2]](https://github.com/golang/go/issues/73581)。LIFO 刚入队就弹出，几乎不给同页兄弟对象留出汇聚窗口；FIFO 刻意拉长 Span 在队停留时间，让并发标记波前把同页其余活对象陆续标齐。

实现上，每个 P 的 `gcWork` 内嵌受调度器启发的无锁两级 `spanQueue` [[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)：本地拥有 256 槽非并发环形缓冲 `ring [256]objptr`（零原子指令）；每满 `spillPeriod = 64` 次入队，若共享链为空且本地存量够多，最多溢写 `spillMax = 16` 个 Span 至单生产者多消费者无锁链 `spanSPMC`（本地满时溢写一半即 128 个）。`spanSPMC` 初始容量 1,024 槽，不足时倍增直至上限 1 MiB（64 位下 131,072 槽），空闲 P 凭 `work.spanqMask` 调用 `tryStealSpan()` 单次 CAS 窃取半队，消除了 72–88 核上的全局工作锁竞争 [[2]](https://github.com/golang/go/issues/73581)。

![FIFO Span 队列攒批提升每页扫描密度](assets/18-gc-greentea/fig-04.svg)

按 8 KiB Span 批扫进一步解锁了传统按对象 GC 难以落地的 SIMD 向量加速。Go 1.26 的 `scanSpan` 在算出待扫对象数 `objsMarked` 后检查两道门槛 [[5]](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)[[6]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/scan/scan_amd64.go)：

```go
// runtime/mgcmark_greenteagc.go (Go 1.26.1)
if !scan.HasFastScanSpanPacked() || objsMarked < int(nelems/8) {
    scanObjectsSmall(spanBase, elemsize, nelems, gcw, &toScan) // 标量页内扫描
    return
}
nptrs := scan.ScanSpanPacked(
    unsafe.Pointer(spanBase), &gcw.ptrBuf[0], &toScan,
    uintptr(spanclass.sizeclass()), spanPtrMaskUnsafe(spanBase),
)
```

硬件门槛 `avx512ScanPackedReqsMet` 定义在 `internal/runtime/gc/scan/scan_amd64.go`，要求 CPU 同时具备 `AVX512VL`、`AVX512BW`、`GFNI`、`AVX512BITALG` 与 `AVX512VBMI` 五组扩展，即 Intel Ice Lake 或 AMD Zen 4 及更新的 `amd64` 处理器 [[4]](https://go.dev/doc/go1.26)[[6]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/scan/scan_amd64.go)。整页 128 B 元数据恰好装入两只 512 位 ZMM 寄存器，按尺寸分级生成的扫描内核借助 GFNI 指令 `VGF2P8AFFINEQB` 在数条指令内完成位图展开、每次 64 B 批量过滤 `nil` 并紧缩装填 `gcw.ptrBuf` [[1]](https://go.dev/blog/greenteagc)。只要页内待扫密度达到 `nelems / 8`（约 12.5%），向量内核即可在原本 10%–40% 的降幅上再额外压低约 10% 的 GC 开销 [[4]](https://go.dev/doc/go1.26)；ARM64 与旧款 x86 自动落回同样具备页内局部性的标量 `scanObjectsSmall`。

### 1.4 100 万对象扫描局部性算例与横向对照

按 Go 1.26.1 源码常量用 `calc/18.py` 复算 16 B–512 B 六档小对象的 8 KiB Span 几何（可用空间 7,936 B，元数据 256 B 占比 3.1%）：

| 对象尺寸分级 (`elemsize`) | 单 Span 容纳对象数 (`nelems`) | SIMD 触发下限 (`nelems/8`) | 对应页内占比 | 容纳 100 万对象所需 Span 数 |
|---|---|---|---|---|
| 16 B | 496 | 62 | 12.5% | 2,017 |
| 32 B | 248 | 31 | 12.5% | 4,033 |
| 64 B | 124 | 15 | 12.1% | 8,065 |
| 128 B | 62 | 7 | 11.3% | 16,130 |
| 256 B | 31 | 3 | 9.7% | 32,259 |
| 512 B | 15 | 1 | 6.7% | 66,667 |

考察 1,000,000 个存活 64 B 含指针对象的扫描局部性算例（数值由 `calc/18.py` 复算，变化幅度锚定 `#73581` 与 Go 1.26 发布说明的实测区间 [[2]](https://github.com/golang/go/issues/73581)[[4]](https://go.dev/doc/go1.26)）：100 万个 64 B 对象占 $`\lceil 1{,}000{,}000 / 124 \rceil = 8{,}065`$ 个 8 KiB Span，合计 63.0 MiB（典型 32 MiB L3 缓存的 2.0 倍），随机遍历必然穿透 L3 直达 DRAM：

| 扫描模式 | 单次出队扫描对象数 | 队列弹出次数 | 单对象随机缓存行访问 | 单轮标记 CPU 耗时 | 相对 Go 1.24 变化 |
|---|---|---|---|---|---|
| Go 1.24 按对象随机扫描（基线） | 1 | 1,000,000 | 3.00 | 32.0 ms | +0.0% |
| Go 1.26 Green Tea 稀疏（1 obj/span） | 1 | 1,000,000 | 2.10 | 32.6 ms | +1.9% |
| Go 1.26 Green Tea 稠密标量（64 obj/span） | 64 | 15,625 | 1.06 | 24.0 ms | -25.0% |
| Go 1.26 Green Tea 稠密+AVX-512（64 obj/span） | 64 | 15,625 | 1.06 | 21.6 ms | -32.5% |

当业务堆保住分配局部性时，FIFO 攒批到 64 对象/Span 让队列弹出从 1,000,000 次降为 15,625 次（降 64×），元数据摊销后单对象仅剩 1.06 条随机缓存行，标量降 25.0% 至 24.0 ms，AVX-512 再省 10.0% 至 21.6 ms（总降 32.5%）；若堆被高频旋转彻底打散至 1 对象/Span，`spanScanOneMark` 将退化兜在 +1.9%，无法凭空创造局部性 [[2]](https://github.com/golang/go/issues/73581)。

横向对照 Go 1.24、Go 1.26 Green Tea、Go 历史分代实验与 JVM G1，能直观看出 Go 押注局部性而非搬移分代的架构边界：

![Go 1.24、Green Tea 与分代 GC 四维对照](assets/18-gc-greentea/fig-05.svg)

---

## 第 2 章 · 分代提案为何被搁置：ROC、Sticky Bits 与常驻写屏障税

从 JVM 生态转来的工程师常会追问：既然多数对象朝生夕死，Go 为什么至今不采用分代收集器？真实演进史是 Go 团队曾亲手实现并压测过两条分代路线——2016 年的 ROC 请求导向收集器 [[7]](https://docs.google.com/document/d/1gCsFxXamW8RRvOe5hECz98Ftk-tcRRJcDFANj2VwCB0/edit) 与 2017–2018 年的 Sticky Bits 非搬移分代原型 [[8]](https://go.dev/blog/ismmkeynote)——都在通用基准的硬数据面前主动叫停。

### 2.1 ROC 请求导向收集器的共享边界与编译器 30%–50% 减速

2016 年 6 月，Rick Hudson 与 Austin Clements 发布设计文档 `golang.org/s/gctoc`（初名 TOC，后更名 ROC，Request Oriented Collector） [[7]](https://docs.google.com/document/d/1gCsFxXamW8RRvOe5hECz98Ftk-tcRRJcDFANj2VwCB0/edit)。ROC 立足 Go 服务端「一请求一协程」架构提出「请求假说」：处理单个网络请求期间分配的对象往往随请求结束一起死亡，很少进入长期共享堆。

ROC 把每个 goroutine 新分配的堆对象默认标为「私有（unpublished/local）」，把堆切为私有区与共享区：只要对象未被其他协程看到，协程退出或休眠时无需全局同步即可原地回收复用，延迟全堆 GC 触发 [[7]](https://docs.google.com/document/d/1gCsFxXamW8RRvOe5hECz98Ftk-tcRRJcDFANj2VwCB0/edit)。可一旦业务把私有指针写入共享对象或全局变量（即「发布」），常驻写屏障立刻拦截该写入，不仅把目标标为共享，还要沿着该对象执行递归的传递闭包遍历（transitive walk），把整个可达私有子图统统升级为共享 [[8]](https://go.dev/blog/ismmkeynote)。

![ROC 提案的发布逃逸墙与常驻屏障失速路径](assets/18-gc-greentea/fig-06.svg)

Rick Hudson 在 2018 年 ISMM 主题演讲《Getting to Go》中复盘了 ROC 的折戟 [[8]](https://go.dev/blog/ismmkeynote)：在挂着巨型内存数据库压舱石、低共享的 RPC 基准上，ROC 扩展性亮眼；但切到 Go 编译器及 200–300 个常规性能基准后全面失守，Go 编译器本体变慢了 30%、40% 甚至 50% 以上。高频构树与共享 AST/SSA 节点的程序不断跨过发布墙，触发昂贵的子图遍历与密集缓存未命中；在当时 4–12 核硬件线程的主流机器上，免全局同步的扩展性根本补不回常驻屏障税，ROC 由此搁置 [[8]](https://go.dev/blog/ismmkeynote)。

### 2.2 非搬移分代 GC（Sticky Bits）与 Go 值语义逃逸分析的叠加抵消

放弃 ROC 后，团队又原型验证了更贴合 Go 非搬移约束的方案：基于 Hans Boehm 粘性位（Sticky Bits）的非搬移分代收集器 [[8]](https://go.dev/blog/ismmkeynote)。它在现有分配/标记位图里保留上轮存活对象的 1 位作为老年代，新对象落在 0 槽位作为年轻代；Minor GC 时通过常驻写屏障维护的卡表与根集合追踪，将老年代指向的年轻对象置 1 晋升，其余 0 槽位就地复用，保住了内部指针与零搬移语义。

然而通用性能基准依然给出负面结果，核心撞上四道结构性障碍 [[8]](https://go.dev/blog/ismmkeynote)：

1. **常驻写屏障打破了 Go 非标记期零屏障优势**：现有三色收集器仅在 `_GCmark` 阶段开启混合写屏障，`_GCoff` 期间完全关闭 [[9]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)。分代 GC 要求写屏障常驻开启以记录老指新跨代引用并刷卡表，给 Mutator 带来约 5% 的固定性能税。
2. **全指令安全点封死了初始化写屏障消除**：Go 朝任意指令可抢占演进（最终成为 Go 1.14 异步抢占，见 [GS-12](./12-preemption-sysmon.md)），编译器难以安全消除对象刚分配后的初始化写屏障。
3. **值语义与逃逸分析已提前收割年轻代红利**：不同于纯引用语言把临时对象全扔进堆，Go 允许值嵌入与传值，加上过程内逃逸分析（见 [GS-03](./03-escape-analysis.md)）把大量短命对象直接留在协程栈上随函数返回消亡，堆上留给年轻代「捡漏」的空间大幅缩水。
4. **分代在传统 VM 里的首要动机——压低 STW——Go 已靠混合写屏障解决**：Go 1.8 把全堆并发停顿压进 0.1 ms 以下后，再为纯吞吐背负常驻写屏障税极难划算 [[8]](https://go.dev/blog/ismmkeynote)[[9]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)。

### 2.3 常驻写屏障盈亏平衡算术：为什么只有超大堆才能打平

将上述权衡写成一行盈亏公式（复算见 `calc/18.py`）：设服务稳态 GC CPU 占整机总 CPU 的比例为 $`g`$，年轻代能把 GC CPU 开销削减 $`s = 20\%`$，常驻分代写屏障对业务征收固定 CPU 税 $`b = 5.0\%`$，总 CPU 净变化为：

$$
\Delta \text{CPU}_{\text{total}} = b - g \cdot s
$$

只有当 $`g > \frac{b}{s} = \frac{5.0\%}{0.20} = 25.0\%`$ 时，总 CPU 才开始净赚：

| 服务稳态 GC CPU 占比 ($`g`$) | 年轻代节省总 CPU ($`g \times 20\%`$) | 常驻写屏障固定税 ($`b`$) | 总 CPU 净变化 ($`\Delta\text{CPU}`$) | 结论 |
|---|---|---|---|---|
| 5.0%（典型微服务） | 1.0% | 5.0% | +4.0% | 明显变慢 |
| 10.0%（中高分配服务） | 2.0% | 5.0% | +3.0% | 明显变慢 |
| 15.0%（分配密集网关） | 3.0% | 5.0% | +2.0% | 仍然变慢 |
| 25.0%（盈亏平衡点） | 5.0% | 5.0% | +0.0% | 刚好打平 |
| 40.0%（极端大堆服务） | 8.0% | 5.0% | -3.0% | 开始净赚 |

绝大多数线上 Go 服务 GC 占比落在 3%–15%，背上常驻写屏障反而多耗 2%–4% 整机 CPU。相比之下，Green Tea 保持 `_GCoff` 零写屏障税，对稠密堆直接省去 10%–40% GC 开销——这正是分代提案被搁置、Green Tea 胜出的算术底牌。

---

## 第 3 章 · Weak Pointer 与 AddCleanup：Go 1.24 终结 Finalizer 双周期陷阱

长期以来，在 Go 里写自动淘汰内存缓存或关联外部资源释放，只能硬用问题重重的 `runtime.SetFinalizer`。Go 1.23 引入值规范化包 `unique`（标准库 `net/netip` 用它驻留 `addrDetail`）时，内部回收规范值的需求倒逼运行时补齐弱指针底层机制 [[11]](https://go.dev/blog/unique)；Go 1.24 随即正式开放 `weak` 包（Proposal `#67552`）与 `runtime.AddCleanup`（Proposal `#67535`），取代了 `SetFinalizer` 的历史角色 [[10]](https://go.dev/doc/go1.24)[[12]](https://go.dev/blog/cleanups-and-weak)[[13]](https://github.com/golang/go/issues/67552)[[14]](https://github.com/golang/go/issues/67535)。

### 3.1 `specialWeakHandle` 8 B 间接句柄与 `weak→strong` 屏障语义

`weak.Pointer[T]` 允许安全指向一个堆对象而不阻止 GC 回收它，对象不可达后 `Value()` 自动返回 `nil` [[13]](https://github.com/golang/go/issues/67552)。Go 1.26.1 `src/weak/pointer.go` 与 `src/runtime/mheap.go` 展示了其紧凑结构 [[16]](https://github.com/golang/go/blob/master/src/weak/pointer.go)[[18]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)：

- **8 字节单点间接句柄**：`weak.Pointer[T]` 只存一个 `u unsafe.Pointer`，指向堆上分配的 8 字节 `*atomic.Uintptr` 句柄（由挂在 `mspan.specials` 链表上的堆外结构体 `specialWeakHandle` 持有）。同一目标对象派生任意多弱指针都共享这一个 8 B 句柄。
- **原子清零与回收后稳定可比**：目标对象判死时，GC 只需对该 8 B 句柄执行一次原子写 0，全进程所有弱指针立刻失效。因为 `weak.Pointer[T]` 比较的是句柄地址 `u` 本身，同一指针创建的两个弱指针即使在原对象被回收之后依然相等，从而支持在清理回调里安全调用 `sync.Map.CompareAndDelete`，杜绝并发重建同名键时的 ABA 误删 [[12]](https://go.dev/blog/cleanups-and-weak)[[16]](https://github.com/golang/go/blob/master/src/weak/pointer.go)。
- **`weak→strong` 并发安全护栏**：`Pointer.Value()` 底层 `internal_weak_runtime_makeStrongFromWeak` 守住三条不变式 [[18]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)：第一，若 GC 正处在标记终止判定存活窗口（`work.strongFromWeak.block == true`），协程通过 `gopark` 暂停等待窗口结束，防止捞回已判死对象；第二，读出非零指针后执行 `span.ensureSwept()` 确保所在 Span 已完成清扫，避免读到未清零的旧句柄；第三，若处于 `_GCmark` 阶段（`gcphase != _GCoff`），立即调用 `shade(uintptr(ptr))` 将取回的强指针置灰，维持等价于 Yuasa 写屏障的弱三色不变式。

需要注意两条使用边界 [[16]](https://github.com/golang/go/blob/master/src/weak/pointer.go)：其一，「短弱引用」规则——若对象挂有 `SetFinalizer`，终结器一入队 `Value()` 即返 `nil`，复活前后创建的弱指针不再相等；其二，微小对象合并（tiny allocator）——小于等于 16 B 且无指针的对象可能与邻居共享 16 B 槽位，邻居活着时 `Value()` 可能始终不为 `nil`。

### 3.2 `runtime.AddCleanup` 消除对象复活、解除循环引用泄漏与 Go 1.25 并发化

弱缓存里目标对象自动释放后，map 仍留着死键和 8 B 弱句柄，需要清理钩子把键摘除 [[12]](https://go.dev/blog/cleanups-and-weak)。旧接口 `runtime.SetFinalizer(obj, func(o *T))` 的顽疾都源于对象复活（object resurrection）：终结器强行接收目标指针 `o` 本身，导致 GC 首轮发现不可达时非但不能释放，反而要将 `o` 及其可达子图重新标黑复活、排入单一全局终结器协程顺序执行，至少拖到第二轮完整 GC 才真正回收内存；一旦对象身处任何引用环，GC 无法定序，整个环便永久泄漏且终结器永不运行 [[12]](https://go.dev/blog/cleanups-and-weak)[[14]](https://github.com/golang/go/issues/67535)。

Go 1.24 `runtime.AddCleanup` 用泛型签名彻底切断对象复活 [[10]](https://go.dev/doc/go1.24)[[17]](https://github.com/golang/go/blob/master/src/runtime/mcleanup.go)：

```go
// runtime/mcleanup.go (Go 1.26.1)
func AddCleanup[T, S any](ptr *T, cleanup func(S), arg S) Cleanup
type Cleanup struct { ... }
func (c Cleanup) Stop()
```

清理函数接收独立参数 `arg`（如文件描述符、缓存键或弱指针）而非 `ptr` 本身，运行时无需复活 `ptr`，首轮确认不可达后当轮即释放主体内存，并带来四项关键改进 [[10]](https://go.dev/doc/go1.24)[[17]](https://github.com/golang/go/blob/master/src/runtime/mcleanup.go)：

- **单周期回收与容忍引用环**：成环对象同时不可达时，所有清理函数均可触发且主体首轮释放；
- **多清理、内部指针与可取消**：同一对象或结构体字段可挂载多个独立清理器，并可由 `Cleanup.Stop()` 取消；
- **Go 1.25 并发清理与 `checkfinalizers=1`**：Go 1.24 首发时沿用了单协程顺序跑清理的保守实现，很快在高并发线上暴露积压 OOM（第 5 章 Tailscale 案例）；Go 1.25 落地 Proposal `#71825` 将清理升级为多协程并发执行，并新增 `GODEBUG=checkfinalizers=1` 每轮 GC 汇报终结器与清理队列长度 [[3]](https://go.dev/doc/go1.25)[[15]](https://github.com/golang/go/issues/71825)；
- **Go 1.26 强化注册期防误用 panic**：`runtime/mcleanup.go` 不仅拦截 `arg == ptr`，更进一步检查 `arg` 是否落入 `ptr` 所属分配块内部、以及 `cleanup` 闭包指针图是否捕获了指向该分配块的指针，一旦命中直接 panic，将隐蔽的永不触发泄漏前移为显式报错 [[17]](https://github.com/golang/go/blob/master/src/runtime/mcleanup.go)。

![SetFinalizer 双周期复活 vs Weak 单周期回收](assets/18-gc-greentea/fig-07.svg)

### 3.3 10 万条缓存条目回收周期与内存滞留算例

以每轮 GC 周期自然淘汰 100,000 条记录的弱引用缓存为例（每条载荷 128 B，单次清理从并发 map 删键耗时 1.5 µs），用 `calc/18.py` 复算回收周期、死内存滞留与排水耗时：

| 对比维度 | `runtime.SetFinalizer` | `weak.Pointer` + Go 1.24 单协程 `AddCleanup` | `weak.Pointer` + Go 1.25 并发 `AddCleanup`（4 协程） |
|---|---|---|---|
| 主体内存释放所需 GC 周期 | 至少 2 轮 | 1 轮 | 1 轮 |
| 10 万死条目在清理延迟期滞留内存 | 12.21 MiB（整条 128 B 复活） | 781.2 KiB / 0.76 MiB（仅 8 B 句柄） | 781.2 KiB / 0.76 MiB（仅 8 B 句柄） |
| 滞留内存降幅 | 基线 | -93.8% | -93.8% |
| 10 万条清理排水耗时（@1.5 µs/条） | 150.0 ms（串行排队） | 150.0 ms（单协程瓶颈） | 37.5 ms（4.0× 加速） |
| 对象含引用环时行为 | 永久泄漏、永不执行 | 正常回收并执行 | 正常回收并执行 |

两次升级分工清晰：Go 1.24 斩断对象复活、把 12.21 MiB 死载荷压减 93.8% 到 781.2 KiB 弱句柄并解除环泄漏；Go 1.25 并发化清理协程、将 10 万条排水从 150.0 ms 压到 37.5 ms，堵住了高换手率下的队列积压。

---

## 第 4 章 · Arena 搁置、Memory Regions、`runtime.freegc` 与 Pacer 的 CPU 限额自适应

除了压低单次扫描成本与改造终结器，面对「单请求解析巨型 Protobuf/JSON、瞬间创建并抛弃数万小对象」的高吞吐路径，Go 团队在过去四年探索了多条绕过 GC 的路线；同时也在 Go 1.25 补齐了容器限核下 Pacer 与 CPU 漏桶的动态联动。

### 4.1 `GOEXPERIMENT=arenas` 的 8 MiB Chunk 隔离状态机与无限期搁置原因

2022 年 2 月 Dan Scales 提出 Proposal `#51317` 并在 Go 1.20 落地实验包 `arena`（`GOEXPERIMENT=arenas`），提供 `arena.NewArena()`、`arena.New[T]`、`arena.MakeSlice[T]` 与 `(*Arena).Free()` [[19]](https://github.com/golang/go/issues/51317)。Go 1.26.1 `runtime/arena.go` 用一套 8 MiB Chunk 状态机在手动释放与内存安全之间走钢丝 [[20]](https://github.com/golang/go/blob/master/src/runtime/arena.go)：

- **双向指针碰撞分配**：每个 Chunk 固定占 `userArenaChunkBytes = 8 MiB`（1,024 个 8 KiB 页），单次分配上限 `userArenaChunkMaxAllocBytes = 2 MiB`（Chunk 的 1/4），指针位图占 `128 KiB`（1.6%，均由 `calc/18.py` 复算）。含指针对象由低地址向上增长，无指针对象由高地址向下增长，方便 GC 扫描存活 Chunk 时提前停止。
- **隔离区（Quarantine）防静默篡改**：调用 `Free()` 时，未耗尽 Chunk 放回复用池，已耗尽 Chunk 立即设 OS 页保护为访问即崩溃（fault on access）并归还物理页，转入隔离链表且标为 `noscan`；直到后续一轮 GC 确认全堆不再存在指向该 Chunk 的悬垂指针，清扫器才解除隔离复用虚拟地址——宁可触发显式崩溃，绝不允许静默内存破坏 [[19]](https://github.com/golang/go/issues/51317)[[20]](https://github.com/golang/go/blob/master/src/runtime/arena.go)。

尽管 Google 内部在 Protobuf 等大服务上实测最高省下 15% CPU 与内存，Go 团队仍在 2023 年 1 月 17 日宣布 `#51317` 无限期搁置并明确不推荐生产使用 [[19]](https://github.com/golang/go/issues/51317)。三大硬伤难以调和 [[19]](https://github.com/golang/go/issues/51317)[[21]](https://github.com/golang/go/discussions/70257)：一是 `*arena.Arena` 参数穿透调用链，像 `context.Context` 一样撕裂标准库与第三方生态签名；二是不支持原生 `map`、显式分配绕过了逃逸分析反而失去免费栈分配；三是任何逃逸出 `Free()` 的切片或字符串都会触发不可 `recover` 的线上崩溃。

![Arena、Weak Map 与 Memory Regions 对照](assets/18-gc-greentea/fig-08.svg)

### 4.2 GC 的未来三条路线：Memory Regions（`#70257`）与编译器自动释放（`#74299`）

搁置手动 `arena` 后，Go GC 面向未来演进出三条彼此互补的主线：

- **路线一：Green Tea 持续深化（当前主干）**。在 Go 1.26 默认按 8 KiB Span 扫描与 `amd64` AVX-512 向量化之后，继续打磨稀疏堆、多核窃取与 ARM64 向量扫描路径 [[2]](https://github.com/golang/go/issues/73581)[[4]](https://go.dev/doc/go1.26)。
- **路线二：Memory Regions 隐式内存区域（Discussion `#70257`）**。Michael Knyszek 在 2024 年底提出作为 `arena` 继任者的草案设计：以作用域入口 `region.Do(func() { ... })`（配合 `region.Ignore` 显式豁免）把当前协程及其全部深层被调函数里的分配隐式绑定到局部区域，函数返回即回收，零函数签名侵入 [[21]](https://github.com/golang/go/discussions/70257)。安全模型彻底反转：借局部写屏障动态追踪，任何逃逸出区域的内存自动解绑交还常规 GC，零 use-after-free 崩溃风险，并天然组合 `sync.Pool` 与栈分配；草案同时计划在原型落地后移除实验性 `arena` 包。
- **路线三：编译器别名分析驱动的自动释放（Proposal `#74299`）**。2025 年启动的 `GOEXPERIMENT=runtimefreegc` 在运行时加入内部 `runtime.freegc` / `runtime.freegcTracked`，配合编译器别名分析（例如 `growslice` 扩容后自动释放无别名的旧底层数组）把确定死亡的短命内存原地归还分配器，对开发者完全透明 [[22]](https://github.com/golang/go/issues/74299)。

### 4.3 Go 1.25 容器感知 `GOMAXPROCS` 与 Pacer / 50% CPU 漏桶动态联动

在容器化生产环境里，Go 1.25 还修补了一处困扰 GC 步调多年的经典断层（Proposal `#73193`） [[3]](https://go.dev/doc/go1.25)[[23]](https://github.com/golang/go/issues/73193)。如 [GS-17](./17-gc-mark-barrier.md) 所述，Pacer 的 25% 后台标记预算与防内存颠簸的 50% CPU 漏桶 `gcCPULimiter`（容量 `1.0 * GOMAXPROCS` cpu-s、窗口 `2.0 * GOMAXPROCS` cpu-s）全部直接按 `GOMAXPROCS` 缩放 [[24]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)[[25]](https://go.dev/doc/gc-guide)。Go 1.24 及以前默认取宿主机逻辑核数：64 核宿主机跑 2.0 核容器若未接入第三方 `automaxprocs`，Pacer 会拉起 16 个 Dedicated 后台标记协程（超容器配额 8.0×）打爆 CFS 限流，且漏桶容量错设为 64.0 cpu-s 令 50% 保护失效。

Go 1.25 在 `runtime/cgroup_linux.go` 原生内置容器感知 `GOMAXPROCS` [[3]](https://go.dev/doc/go1.25)[[23]](https://github.com/golang/go/issues/73193)：

1. **向上取整且下限为 2**：`adjustCgroupGOMAXPROCS` 读取容器 cgroup CPU 限额，取 `max(2, ceil(limit))` 与逻辑核数较小值，既避开过度并发，又绕开了旧库向下取整到 1 核触发的 VPA 死锁（事故见 [GS-11](./11-gmp-scheduler.md)）。
2. **每秒热更新并同步重设漏桶与 Pacer**：`sysmon` 在默认 `GODEBUG=updatemaxprocs=1` 下每秒复核 cgroup 配额，检测到变更即在安全点执行 `procresize`，随即调用 `gcCPULimiter.resetCapacity(now, nprocs)` 按新核数重算漏桶容量与限流状态，下一轮 `gcController.startCycle` 同步重排 25% Dedicated/Fractional 标记协程 [[24]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)。

用 `calc/18.py` 对照 64 核宿主机上六档容器配额的自适应结果：

| 容器 CPU Quota | Go 1.25+ 默认 `GOMAXPROCS` | Pacer Dedicated / Fractional | `gcCPULimiter` 容量 / 窗口 | Go 1.24 误启后台标记协程 | Go 1.24 后台标记超配倍率 |
|---|---|---|---|---|---|
| 0.5 核 | 2 | 0 Dedicated / 25.0% Fractional | 2.0 / 4.0 cpu-s | 16 | 32.0× |
| 1.5 核 | 2 | 0 Dedicated / 25.0% Fractional | 2.0 / 4.0 cpu-s | 16 | 10.7× |
| 2.0 核 | 2 | 0 Dedicated / 25.0% Fractional | 2.0 / 4.0 cpu-s | 16 | 8.0× |
| 3.2 核 | 4 | 1 Dedicated / 0.0% Fractional | 4.0 / 8.0 cpu-s | 16 | 5.0× |
| 4.0 核 | 4 | 1 Dedicated / 0.0% Fractional | 4.0 / 8.0 cpu-s | 16 | 4.0× |
| 8.0 核 | 8 | 2 Dedicated / 0.0% Fractional | 8.0 / 16.0 cpu-s | 16 | 2.0× |

显式设置 `GOMAXPROCS` 环境变量或调用 `runtime.GOMAXPROCS(n)` 会关闭自动追踪，升级 Go 1.25+ 时建议排查并移除旧启动脚本里的静态覆写 [[3]](https://go.dev/doc/go1.25)。

---

## 第 5 章 · 典型故障与公开事故：从 DoltHub 无增益到 Tailscale OOM 与 Pyroscope 灰度

新一代 GC 机制在真实生产里表现各异：有堆形态决定收益的冷静证伪，有单协程清理被高并发写垮的真实 OOM，也有省出可观 CPU 却因生态成本被官方冻结的实验案例。

### 【公开事故】DoltHub 测试 Green Tea（2025-09）与 Tile38 / bleve-index 堆形态分化

2025 年 9 月 26 日，版本控制 SQL 数据库 Dolt 团队（Zach Musgrave）公开了 Go 1.25 下 `GOEXPERIMENT=greenteagc` 的实测报告 [[26]](https://www.dolthub.com/blog/2025-09-26-greentea-gc-with-dolt/)。团队用默认 GC 与 Green Tea 分别编译 Dolt 服务端并跑 60 秒 `sysbench oltp_read_write`：默认 GC 为 73.20 tx/s（1,463.99 queries/s，均值 13.66 ms、P50 13.22 ms、最大 41.16 ms），Green Tea 为 73.36 tx/s（均值 13.63 ms、P50 13.22 ms），吞吐与尾延迟几乎重合；剖开底层 GC 指标，STW 停顿相近，每轮标记阶段 CPU 与时长反而有轻微回归。DoltHub 决定 Go 1.25 生产构建暂不开启，也不担忧其未来成为默认 [[26]](https://www.dolthub.com/blog/2025-09-26-greentea-gc-with-dolt/)。

对照上游 `golang/go#73581` 基准与 Go 1.26.0 早期社区反馈，堆形态分化一目了然 [[2]](https://github.com/golang/go/issues/73581)[[29]](https://github.com/golang/go/issues/77824)：

- **高扇出稠密堆（Tile38）**：对象成簇分布、每页快速攒出高密度，Green Tea 录得 35% 的 GC 开销降幅，吞吐、延迟与内存同步改善 [[2]](https://github.com/golang/go/issues/73581)。
- **低扇出高频旋转堆（`bleve-index` 与 Dolt 同类场景）**：100+ MiB 主堆上频繁旋转二叉树把节点物理地址彻底打散，一半的 Span 扫描仅扫到 1 个对象；16 核 `amd64` 录得约 2% 的 GC 开销回归，72 与 88 核下才凭无锁窃取翻正 [[2]](https://github.com/golang/go/issues/73581)。
- **平台早期回归追踪**：2026 年 2 月 Go 1.26.0 刚默认启用后，Chromium 构建工具 `siso` 也在 `golang/go#77824` 报告过 `darwin/arm64` 性能回归（2026 年 6 月因 `siso` 自身架构调整后不再复现而关闭） [[29]](https://github.com/golang/go/issues/77824)。

结论很务实：Green Tea 放大的是应用已有的物理局部性与多核扩展性，升级前先看 `GODEBUG=gctrace=2` 里的单对象占比就能提前定量预判。

### 【公开事故】Tailscale `derptrackd` 试用 `unique.Handle` 遭遇单协程清理堆积与内核 OOM（2025-02）

2025 年 2 月 16 日，Tailscale 工程师 Brad Fitzpatrick 在 `golang/go#71772` 报告了一起双机 HA 边缘连接追踪服务 `derptrackd` 的真实内核 OOM 事故 [[27]](https://github.com/golang/go/issues/71772)。该服务稳态堆约 1 GiB，持有 4 张以 `[32]byte` `NodePublic` 公钥为键的 map；团队在 Go 1.23.6 与 Go 1.24.0 尝试改为 8 B 的 `unique.Handle[NodePublic]`，按 `calc/18.py` 原本期望每条连接节省 $`4 \times (32 - 8) = 96\text{ B}`$。

上线后两台实例内存一路线性上涨直至内核 OOM Kill，回退原生键类型后立即回到 1 GiB 水平线 [[27]](https://github.com/golang/go/issues/71772)。调试日志抓到关键证据：

```text
Feb 16 00:30:46 derptrackd2 derptrackd[771925]: XXX did unique cleanup loop: items= 2829766 ; deleted= 0 ; kept= 2829766 ; took 2.585244s
```

单协程清理循环遍历 2,829,766 条目耗时 2.585 s（后达 2.7 s）却删除 0 条。经 100 协程压测定位根因：多核并发写入新句柄的速率彻底压垮单一后台清理协程，旧版 `unique` 全表扫描跟不上节奏导致条目无界堆积 [[27]](https://github.com/golang/go/issues/71772)。该事故直接催生了 Go 1.25 的两项改动：CL 650256 将 `unique` 改用并发弱集合与 `runtime.AddCleanup` 定点删键，以及 Proposal `#71825`（CL 650697）将 `runtime.AddCleanup` 升级为多协程并发执行 [[3]](https://go.dev/doc/go1.25)[[15]](https://github.com/golang/go/issues/71825)。

### 【公开事故】Pyroscope Cloud 灰度 `GOEXPERIMENT=arenas` 省 8% CPU 与社区冻结决策（2023-02）

2023 年 2 月 2 日，Pyroscope CTO Dmitry Filimonov 公开了将 Go 1.20 实验性 `GOEXPERIMENT=arenas` 灰度上 Pyroscope Cloud 生产的实测复盘 [[28]](https://pyroscope.io/blog/go-1-20-memory-arenas/)。上线前火焰图显示，热路径解析函数 `InsertStackA` 占全服务 65% 的分配，CPU 剖析中 `runtime.mallocgc` 占约 14%、`runtime.gcBgMarkWorker` 占约 5%（理论 CPU 节省上限 19.0%，由 `calc/18.py` 复算）。团队用条件编译 `//go:build goexperiment.arenas` 封装了切片与结构体分配包装器、包裹解析器并以 `defer a.Free()` 释放，灰度生产后 GC 开销接近减半，结合 Grafana 与 AWS 监控录得整机 CPU 利用率下降约 8.0%（吃到理论上限的 42.1%） [[28]](https://pyroscope.io/blog/go-1-20-memory-arenas/)。

即便 Pyroscope 与 Google 内部（大服务最高省 15%）均拿到真实降本，Go 团队依然维持对 `#51317` 的无限期搁置 [[19]](https://github.com/golang/go/issues/51317)：漏调 `Free()` 导致泄漏、产物未 `arena.Clone()` 逃逸即线上崩溃，且不得不靠条件编译和自定义包装层挡住 API 污染 [[28]](https://pyroscope.io/blog/go-1-20-memory-arenas/)。常规生产服务不可依赖随时可能移除的 `GOEXPERIMENT=arenas`，热路径优先以 `sync.Pool`（见 [GS-14](./14-sync-primitives.md)）与预分配切片收割收益，静待 `#70257` 与 `#74299` 落地。

### 【示意】100 万 64 B 对象切换 Green Tea 与缓存从 `SetFinalizer` 迁向 `Weak + AddCleanup`

以下为按机制构造的示意场景，数字为算例（全部计算由 `calc/18.py` 复算）：

某特征索引网关跑在 8 核 Intel Ice Lake 容器内，常驻 1,000,000 个 64 B 含指针索引节点（63.0 MiB，占 8,065 个 8 KiB Span），并挂有一个每轮 GC 淘汰 100,000 条 128 B 会话对象的弱缓存。

- **阶段一：由 Go 1.24 升至 Go 1.26 默认 Green Tea**。节点批量构建使同页平均攒到 64 个待扫对象（超过 64 B 档 15 对象的 SIMD 门槛），队列出队从 1,000,000 次压至 15,625 次，单轮标记 CPU 从 32.0 ms 先经标量页扫降至 24.0 ms（-25.0%），再叠加 Ice Lake AVX-512 `ScanSpanPacked` 降至 21.6 ms（总降幅 32.5%）。若退化为高频旋转的稀疏二叉树（1 对象/Span），则命中 `spanScanOneMark` 兜底，耗时微升至 32.6 ms（+1.9%）。
- **阶段二：10 万条缓存从 `SetFinalizer` 迁往 `weak.Pointer` + Go 1.25/1.26 并发 `AddCleanup`**。旧方案下 100,000 条死亡对象因复活滞留 2 轮 GC，额外占住 12.21 MiB 活堆，且单协程顺序删键耗时 150.0 ms 易挤爆队列；迁移后首轮即释放 128 B 主体，仅余 781.2 KiB（0.76 MiB）弱句柄（-93.8%），4 并发清理协程把删键压到 37.5 ms（4.0× 加速），彻底消除会话与定时器成环引发的永久泄漏。

面对 Go 1.25 与 Go 1.26 升级窗口，按以下决策树完成灰度与回退裁决：

![Go 1.25/1.26 该不该开或回退 Green Tea](assets/18-gc-greentea/fig-09.svg)

---

## 第 6 章 · Runbook：Green Tea 灰度、Weak/Cleanup 排查与容器 CPU 自适应核查清单

升级 Go 1.25/1.26、上线 `weak`/`AddCleanup` 弱缓存或排查容器 GC CPU 异常时，按以下 12 项逐一核查与处置：

- [ ] **用 `GODEBUG=gctrace=2` 读出 Green Tea 单对象与向量扫描占比**：预发或灰度实例设 `GODEBUG=gctrace=2` 采集 30 秒 stderr，核对 `scan: total A+B+C=T objs, X+Y=S spans` 及各 `scan: class <size>B` 分档行（`A` 为 `sparseObjsScanned`，涵盖 16–512 B 的单对象快路径 `scanObjectSmall` 与 8 B / >512 B 的常规 `scanobject`；`B` 为标量页扫 `scanObjectsSmall`；`C` 为 AVX-512 稠密页扫 `ScanSpanPacked`）。若 16–512 B 分档中 `A / T > 50.0%`，说明小对象堆空间局部性偏散，Green Tea 收益接近持平，优先优化数据结构紧凑度。
- [ ] **核查宿主机 CPU 是否命中 Go 1.26 AVX-512 向量扫描**：Linux `amd64` 节点执行 `grep -m1 -oE 'avx512vl|avx512bw|gfni|avx512_bitalg|avx512_vbmi' /proc/cpuinfo | sort -u`。五项全齐（Intel Ice Lake / AMD Zen 4+）且 `gctrace=2` 第三项 `C > 0` 表明已启用 `ScanSpanPacked`；缺项或 ARM64 节点仅按标量 10%–40% 预期评估，不叠额外 ~10% 向量预期。
- [ ] **对 Go 1.26 灰度回归执行 `nogreenteagc` A/B 对照**：升级 Go 1.26 后若相同流量下 P99 延迟或 `/cpu/classes/gc/mark/dedicated:cpu-seconds` 涨幅超过 5.0%，用 `GOEXPERIMENT=nogreenteagc go build` 编对照组在同机型并行压测 15 分钟；确认属 Green Tea 回归后临时回退并附 `gctrace=2` 与 CPU profile 向 `golang/go` 提 Issue（该开关预计 Go 1.27 移除） [[4]](https://go.dev/doc/go1.26)。
- [ ] **启用 `GODEBUG=checkfinalizers=1` 排查清理队列积压**：对使用 `unique.Handle`、`AddCleanup` 或 `SetFinalizer` 的服务，若 RSS 缓慢上涨且 `inuse_objects` 指向弱句柄或 map 桶，以 `GODEBUG=checkfinalizers=1` 单实例观测每轮 GC 打印的队列长度；若连续 5 轮单调增长且超过 10,000，检查是否停留在 Go 1.24 单协程清理或回调内含同步 I/O，立即升级 Go 1.25+ 并将耗时工作异步派发至独立协程 [[3]](https://go.dev/doc/go1.25)。
- [ ] **审计 `unique.Handle` 去重命中率，防范低复用率负收益**：统计 `unique.Make` 每秒新建速率与活跃复用比。若短命连接键几乎不重复（类似 Tailscale `derptrackd` 场景），直接回退为普通值类型键，避免为不存在的去重红利支付弱表与清理开销 [[27]](https://github.com/golang/go/issues/71772)。
- [ ] **排查 `runtime.AddCleanup` 注册期 panic 与微小对象粘连**：升级 Go 1.26 后跑全量 `-race` 测试，重点捕获 `ptr is within arg` 与 `cleanup function closes over ptr` panic；代码评审确认 `arg` 未间接持有 `ptr`，且避免对小于等于 16 B 的无指针类型挂弱指针或清理器（tiny allocator 合并可能导致永不归 `nil`） [[16]](https://github.com/golang/go/blob/master/src/weak/pointer.go)[[17]](https://github.com/golang/go/blob/master/src/runtime/mcleanup.go)。
- [ ] **清点并迁移遗留 `runtime.SetFinalizer` 调用**：在代码仓执行 `grep -rn 'SetFinalizer' .`，凡仅需释放句柄、删缓存键或清理堆外资源的逻辑优先迁至 `runtime.AddCleanup`；凡对象含双向引用环或关联 `time.Timer` 回调闭包，禁止挂 `SetFinalizer` [[12]](https://go.dev/blog/cleanups-and-weak)。
- [ ] **阻断生产构建链残留 `GOEXPERIMENT=arenas`**：扫描 CI 脚本与 Dockerfile 中的 `GOEXPERIMENT` 配置；发现生产仍依赖 `arenas` 时立即规划迁往 `sync.Pool` 或预分配对象池，消除上游移除实验包与释放后崩溃隐患 [[19]](https://github.com/golang/go/issues/51317)。
- [ ] **核验 Go 1.25+ 容器感知 `GOMAXPROCS` 未被旧脚本覆写**：比对 `/sched/gomaxprocs:threads` 与容器 `/sys/fs/cgroup/cpu.max` 计算值 `max(2, ceil(quota/period))` [[23]](https://github.com/golang/go/issues/73193)。若启动脚本静态写死 `GOMAXPROCS` 或挂老版 `automaxprocs` 导致偏差超过 1 核，移除冗余覆写以恢复 `sysmon` 每秒动态刷新与 `gcCPULimiter.resetCapacity` 联动（CFS 限流见 [SRE-System](https://zyaochen.github.io/sre-system/11-cgroups-v2-psi/)）。
- [ ] **监控容器缩核后 50% GC CPU 漏桶触发状态**：在线调低容器 CPU limits 后 60 秒内，对比 `/gc/limiter/last-enabled:gc-cycle` 与 `/gc/cycles/total:gc-cycles`；差值小于 5 表明漏桶随新 `nprocs` 收窄后已触顶，立刻放宽 `GOMEMLIMIT` 裕量或限流入口并发 [[24]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)。
- [ ] **按 GC CPU 占比决定是否重构数据结构减扫描**：用 `go tool pprof -top` 核算 `runtime.gcBgMarkWorker` + `gcAssistAlloc` 占整机 CPU 比例。低于 5.0% 无需专项折腾；高于 15.0% 且 `inuse_objects` 集中在百万级含指针小结构体时，优先做无指针拆表（落入 `noscan` Span）与逃逸优化（`go build -gcflags='-m'`，见 [GS-03](./03-escape-analysis.md)）。
- [ ] **建立跨 Go 1.24 → 1.25 → 1.26 升级五项对账基线**：升级前留存 24 小时同峰谷窗口的 `/cpu/classes/gc/total:cpu-seconds`、`/cpu/classes/gc/mark/assist:cpu-seconds`、`/gc/cycles/total:gc-cycles`、`/memory/classes/heap/objects:bytes` 与业务 P99/P999；任一项劣化超 10.0% 即暂停放量并用 `pprof -diff_base` 定点归因。

---

## 延伸阅读

本书相邻章节：
- 堆分配器、`sizeclass` 与 `noscan` Span 分类：[GS-16｜内存与GC｜分配器：mspan、mcache、mcentral、mheap](./16-memory-allocator.md)
- 三色标记、混合写屏障、Pacer 与 `GOMEMLIMIT` 演化：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md)
- 连续栈增长、并发收缩与栈扫描：[GS-19｜内存与GC｜栈的增长、收缩与复制](./19-stack-management.md)
- `runtime/metrics`、`pprof` 与 `go tool trace` 实操：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)
- 编译器逃逸分析如何替 GC 提前收割短命对象：[GS-03｜编译前夜｜逃逸分析：为什么有的变量不上堆](./03-escape-analysis.md)
- 容器 CPU 配额与 `GOMAXPROCS` 调度器行为：[GS-11｜调度同步｜GMP：goroutine 是怎么被安排上的](./11-gmp-scheduler.md)

兄弟书稿延伸阅读：
- 线上 Go 服务 GC 与调度器的容量建模与 SLO 治理：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- CPU 缓存行、硬件预取、TLB 与内存带宽瓶颈原理：[SRE-System · CPU 缓存与硬件架构](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)
- Linux cgroup v2 CPU 限额、CFS 限流与内存硬上限：[SRE-System · cgroups v2 与 PSI](https://zyaochen.github.io/sre-system/11-cgroups-v2-psi/)
- 生产环境 Go 协程泄漏与锁饥饿排障演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)
- 持续剖析火焰图与线上回归归因体系：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)

---

## 参考文献

[1] Michael Knyszek, Austin Clements (The Go Blog). The Green Tea Garbage Collector (2025) [https://go.dev/blog/greenteagc](https://go.dev/blog/greenteagc)

[2] Michael Knyszek, Austin Clements (Go Issue #73581). runtime: green tea garbage collector (2025) [https://github.com/golang/go/issues/73581](https://github.com/golang/go/issues/73581)

[3] The Go Authors. Go 1.25 Release Notes (2025) [https://go.dev/doc/go1.25](https://go.dev/doc/go1.25)

[4] The Go Authors. Go 1.26 Release Notes (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[5] The Go Authors. Go Runtime Source: src/runtime/mgcmark_greenteagc.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go](https://github.com/golang/go/blob/master/src/runtime/mgcmark_greenteagc.go)

[6] The Go Authors. Go Runtime Source: src/internal/runtime/gc/scan/scan_amd64.go (2026) [https://github.com/golang/go/blob/master/src/internal/runtime/gc/scan/scan_amd64.go](https://github.com/golang/go/blob/master/src/internal/runtime/gc/scan/scan_amd64.go)

[7] Rick Hudson, Austin Clements. Request Oriented Collector (ROC) Algorithm (2016) [https://docs.google.com/document/d/1gCsFxXamW8RRvOe5hECz98Ftk-tcRRJcDFANj2VwCB0/edit](https://docs.google.com/document/d/1gCsFxXamW8RRvOe5hECz98Ftk-tcRRJcDFANj2VwCB0/edit)

[8] Rick Hudson (The Go Blog / ISMM Keynote). Getting to Go: The Journey of Go's Garbage Collector (2018) [https://go.dev/blog/ismmkeynote](https://go.dev/blog/ismmkeynote)

[9] Austin Clements, Rick Hudson. Proposal: Eliminate STW stack re-scanning (#17503) (2016) [https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)

[10] The Go Authors. Go 1.24 Release Notes (2025) [https://go.dev/doc/go1.24](https://go.dev/doc/go1.24)

[11] Michael Knyszek (The Go Blog). New unique package (2024) [https://go.dev/blog/unique](https://go.dev/blog/unique)

[12] Michael Knyszek (The Go Blog). From unique to cleanups and weak: new low-level tools for efficiency (2025) [https://go.dev/blog/cleanups-and-weak](https://go.dev/blog/cleanups-and-weak)

[13] Michael Knyszek (Go Proposal #67552). weak: new package providing weak pointers (2024) [https://github.com/golang/go/issues/67552](https://github.com/golang/go/issues/67552)

[14] Michael Knyszek (Go Proposal #67535). runtime: add AddCleanup (2024) [https://github.com/golang/go/issues/67535](https://github.com/golang/go/issues/67535)

[15] Michael Knyszek (Go Proposal #71825). runtime: allow cleanups to run concurrently (2025) [https://github.com/golang/go/issues/71825](https://github.com/golang/go/issues/71825)

[16] The Go Authors. Go Standard Library Source: src/weak/pointer.go (2026) [https://github.com/golang/go/blob/master/src/weak/pointer.go](https://github.com/golang/go/blob/master/src/weak/pointer.go)

[17] The Go Authors. Go Runtime Source: src/runtime/mcleanup.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mcleanup.go](https://github.com/golang/go/blob/master/src/runtime/mcleanup.go)

[18] The Go Authors. Go Runtime Source: src/runtime/mheap.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mheap.go](https://github.com/golang/go/blob/master/src/runtime/mheap.go)

[19] Dan Scales (Go Proposal #51317). proposal: arena: new package providing memory arenas (2022) [https://github.com/golang/go/issues/51317](https://github.com/golang/go/issues/51317)

[20] The Go Authors. Go Runtime Source: src/runtime/arena.go (2026) [https://github.com/golang/go/blob/master/src/runtime/arena.go](https://github.com/golang/go/blob/master/src/runtime/arena.go)

[21] Michael Knyszek (Go Discussion #70257). Memory regions (2024) [https://github.com/golang/go/discussions/70257](https://github.com/golang/go/discussions/70257)

[22] thepudds et al. (Go Proposal #74299). runtime, cmd/compile: add runtime.freegc and runtime.freegcTracked to reduce GC work (2025) [https://github.com/golang/go/issues/74299](https://github.com/golang/go/issues/74299)

[23] Michael Pratt (Go Proposal #73193). runtime: CPU limit-aware GOMAXPROCS default (2025) [https://github.com/golang/go/issues/73193](https://github.com/golang/go/issues/73193)

[24] The Go Authors. Go Runtime Source: src/runtime/mgclimit.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mgclimit.go](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)

[25] The Go Authors. A Guide to the Go Garbage Collector (2026) [https://go.dev/doc/gc-guide](https://go.dev/doc/gc-guide)

[26] Zach Musgrave (DoltHub Engineering). We tried Go's experimental Green Tea garbage collector and it didn't help performance (2025) [https://www.dolthub.com/blog/2025-09-26-greentea-gc-with-dolt/](https://www.dolthub.com/blog/2025-09-26-greentea-gc-with-dolt/)

[27] Brad Fitzpatrick (Tailscale / Go Issue #71772). unique: Handle memory leaks; cleanup goroutine can't keep up (2025) [https://github.com/golang/go/issues/71772](https://github.com/golang/go/issues/71772)

[28] Dmitry Filimonov (Pyroscope Engineering). Go 1.20 Experiment: Memory Arenas vs Traditional Memory Management (2023) [https://pyroscope.io/blog/go-1-20-memory-arenas/](https://pyroscope.io/blog/go-1-20-memory-arenas/)

[29] Takuto Ikuta (Chromium / Go Issue #77824). runtime: greenteagc makes our program slower than old GC on darwin/arm64 (2026) [https://github.com/golang/go/issues/77824](https://github.com/golang/go/issues/77824)

[30] draveness. Go 语言设计与实现 [books] (2020) [https://draven.co/golang/](https://draven.co/golang/)

[31] Changkun Ou (golang.design). Go 语言底层原理剖析 [books] (2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md) · [目录](./README.md) · 下一篇：[GS-19｜内存与GC｜栈的增长、收缩与复制](./19-stack-management.md)
