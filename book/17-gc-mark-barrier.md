# GS-17｜内存与GC｜标记、写屏障与 STW 的演化

> **一句话**：Go 垃圾收集器用十年时间把 STW（Stop-The-World，全局停顿）从 Go 1.4 的数百毫秒压到 Go 1.8 以后的 0.1 ms 以下，靠的是用混合写屏障消除栈重扫、用异步抢占消除安全点等待，再把真正决定线上尾延迟的战场转移到 Pacer 步调控制、Mark Assist（协助标记）与 GOMEMLIMIT 软内存上限。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务已经升级到 Go 1.21 以上，`gctrace` 里的 STW 停顿只有 0.1 ms，业务 P99 延迟却仍在周期性跳升到 50–70 ms；
> - 4.0 GiB 稳态活堆跑在 6.0 GiB 内存上限的容器里，机器还有 2.0 GiB 空闲却反复被 Linux OOM Killer 终止；
> - 业务几乎没有新内存分配，监控依然每隔 2 分钟出现一次规律性的 CPU 与延迟毛刺；
> - 调低 `GOGC` 或盲目压低 `GOMEMLIMIT` 后，内存曲线平稳了，服务吞吐却突然跌去一半。
>
> 使用方式：第 1–2 章拆解三色标记不变式、混合写屏障与每 P 写屏障缓冲；第 3–4 章展开 STW 演化、Pacer 步调算法、Mark Assist 征税模型与 `GOMEMLIMIT` 软上限算术；第 5 章复盘 Twitch、Discord、CockroachDB 与容器 OOM 案例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **混合写屏障终结了 STW 与协程数量的线性耦合**：Go 1.5–1.7 的 Dijkstra 插入写屏障仍需在 STW2 重扫所有活跃 goroutine 栈，高活跃协程服务中停顿可达数十至数百毫秒 [[7]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)。Go 1.8 改用结合 Yuasa 删除语义与 Dijkstra 插入语义的混合写屏障并配合分配即标黑，每个栈只需在并发期单独停顿扫描一次即永久保持黑色，STW 降至通常低于 0.1 ms（100 µs），常见低至 0.01 ms（10 µs） [[8]](https://go.dev/doc/go1.8)。
- **写屏障快路径靠每 P 512 槽位缓冲摊平成本**：`runtime/mwbbuf.go` 为每个 P 维护 512 个指针（64 位下 4,096 B）的 `wbBuf` [[23]](https://github.com/golang/go/blob/master/src/runtime/mwbbuf.go)。汇编快路径 `gcWriteBarrier` 不破坏通用寄存器、不持锁，每次混合写追加被覆盖旧指针与新指针 2 个槽位，攒满 256 次写入才切系统栈批量刷入工作队列。
- **现代 Go 服务的 GC 尾延迟主角已经变成 Mark Assist**：Pacer 为后台标记预留 25% 的 `GOMAXPROCS` CPU 预算 [[4]](https://docs.google.com/document/d/1wmjrocXIWTr1JxU-3EQBI6BK6KgtiFArkG47XK73xIQ/edit)[[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)。当分配速率把剩余堆跑道压缩到 20.0 MiB 或 5.0 MiB 时，单次 2.0 MiB 分配即可触发 60.0 ms 乃至 160.0 ms 的同步阻塞；CockroachDB 在 30k QPS 下曾因此出现 P50 为 2.0 ms、P99 达 70.0 ms 的长尾尖刺 [[29]](https://github.com/golang/go/issues/56966)。
- **GOGC 控制相对倍率，GOMEMLIMIT 才提供容器级软上限**：Go 1.18 起目标堆公式计入栈与全局根集合，即 $`\text{Target} = L + (L + R) \times \frac{\text{GOGC}}{100}`$ [[16]](https://go.dev/doc/go1.18)[[19]](https://go.dev/doc/gc-guide)。对 4.0 GiB 活堆跑在 6.0 GiB 容器内的服务，`GOGC=100` 会把目标推到 8.0 GiB 触发 OOM；Go 1.19 的 `GOMEMLIMIT` 扣除 3% 裕量将堆目标压回 4.947 GiB，并用 50% CPU 漏桶把误配下的最坏减速限制在 2× 以内 [[15]](https://github.com/golang/proposal/blob/master/design/48409-soft-memory-limit.md)[[17]](https://go.dev/doc/go1.19)[[25]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)。
- **Go 1.21 到 Go 1.26 的重心转向消除步调噪声与提升扫描局部性**：Go 1.21 取最近 4 周期 `consMark` 最大值提前触发标记，把应用尾延迟最高降低 40% [[18]](https://go.dev/doc/go1.21)；Go 1.26 默认启用按 span 扫描的 Green Tea GC（预期再降 10–40% GC 开销，详见 GS-18） [[20]](https://go.dev/doc/go1.26)。

沿着本书「结构、时序、成本、演进」四个维度，本篇落在内存管理的回收与步调层：结构维度剖析 `gcphase` 三态机、混合写屏障与 per-P `wbBuf`；时序维度追踪 STW1、并发标记、`gcMarkDone` 与 STW2；成本维度量化 `GOGC`、`GOMEMLIMIT`、Mark Assist 与 50% 漏桶的算术权衡；演进维度把 Go 1.4 到 Go 1.26 的四代替换串成连续因果链。内存分配路径见 [GS-16](./16-memory-allocator.md)，Green Tea 与分代提案见 [GS-18](./18-gc-greentea.md)，栈收缩见 [GS-19](./19-stack-management.md)，观测工具见 [GS-20](./20-runtime-metrics-trace.md)。

![Go GC 四代替换把 STW 从百毫秒压进微秒](assets/17-gc-mark-barrier/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为什么并发标记不加屏障会误杀活对象 | 三色标记、强弱三色不变式、`gcphase` 三态机 | `runtime/mgc.go`、`GODEBUG=gctrace=1` |
| 第 2 章 | Go 1.8 凭什么把 STW 压进 0.1 ms 以下 | Dijkstra/Yuasa/混合写屏障、per-P `wbBuf` 缓冲 | `runtime/mbarrier.go`、`runtime/mwbbuf.go` |
| 第 3 章 | STW 已经很短，为什么请求 P99 仍周期性卡顿 | 25% 后台三类 Worker、PI Pacer、Mark Assist 征税 | `GODEBUG=gcpacertrace=1`、`go tool trace` |
| 第 4 章 | 容器内如何配 `GOGC` 与 `GOMEMLIMIT` 不 OOM 也不抖动 | 目标堆公式、`memoryLimitHeapGoal`、50% 漏桶 | `runtime/metrics`、`debug.SetMemoryLimit` |
| 第 5 章 | 真实大规模 Go 服务踩过哪些 GC 延迟与内存坑 | Twitch/Discord/CockroachDB 公开案例与容器算例 | `gctrace`、`pprof`、cgroup 监控 |
| 第 6 章 | 值班现场收到 GC 抖动或 OOM 告警该怎么查 | 12 项量化核查与处置阈值 | `GODEBUG`、`go tool trace`、`runtime/metrics` |

---

## 第 1 章 · 三色标记与不变式：为什么并发收集会漏标活对象

Go 运行时采用精确、并发、非分代、非压缩的追踪式标记-清扫（mark-sweep）收集器 [[21]](https://github.com/golang/go/blob/master/src/runtime/mgc.go)。「精确（type accurate）」意味着编译器为每个堆类型、栈帧与全局变量生成指针位图，扫描器不会把整数误认成指针；「非压缩（non-compacting）」意味着堆对象一经分配便永不搬迁地址（`runtime/mgc.go` 中的 `heapObjectsCanMove` 恒返回 `false`）。正如 Rick Hudson 在 2018 年 ISMM 主题演讲中所阐释的，Go 允许值嵌入结构体并广泛使用内部指针（interior pointers），同时 AOT 编译模型优先保障低停顿与简洁实现，因此 Go 放弃了复制压缩与分代搬运，改以尺寸分级分配器控制碎片、以并发追踪标记压缩停顿 [[11]](https://go.dev/blog/ismmkeynote)。

Go 1.5 之前采用并行 STW 收集器，标记期间全部业务协程冻结，堆对象图静止不变 [[4]](https://docs.google.com/document/d/1wmjrocXIWTr1JxU-3EQBI6BK6KgtiFArkG47XK73xIQ/edit)。当 Go 1.5 为了把停顿压到 10.0 ms 以内而让标记与业务协程（Mutator）并发运行时，核心矛盾立刻浮现：收集器一边顺着指针图给活对象做记号，业务协程一边改写对象里的指针字段，缺少同步约束就会导致存活对象在标记中丢失。

### 1.1 三色抽象、位图布局与 `gcphase` 状态机

1978 年 Edsger W. Dijkstra 等人在《On-the-Fly Garbage Collection: An Exercise in Cooperation》中提出三色抽象，按标记进度把堆对象划分为三种逻辑颜色 [[1]](https://doi.org/10.1145/359642.359655)[[3]](https://go.dev/blog/go15gc)：

- **白色（White）**：尚未被访问的潜在垃圾。标记开始前所有已有堆对象均为白色；标记终止时仍为白色的对象会在清扫阶段被回收。
- **灰色（Grey）**：对象本身已确认存活，但内部指针字段尚未扫完。灰色对象构成当前标记波前，是后续扫描工作的唯一来源。
- **黑色（Black）**：对象本身已确认存活，且内部所有直接子指针都已置灰或标黑，本轮不会再次扫描。

在 Go 1.26 的 `runtime` 实现里，对象头没有独立颜色字段，三色由 `mspan` 的 `gcmarkBits` 标记位图与 `gcWork` 工作队列联合表达：位图位为 0 是白色；位图位为 1 且指针仍在 `gcWork` 队列中是灰色；位图位为 1 且已从队列弹出扫描完毕是黑色。每个 `workbuf` 缓冲区固定占 `_WorkbufSize = 2048 B`（2 KiB），在各 P 本地双槽 `wbuf1` / `wbuf2` 满时整块挂入全局链表 `work.full`。不含指针的对象（分配器归入 `noscan` span，见 [GS-16](./16-memory-allocator.md)）置位即直接变黑，不入队列也不耗时扫描。为了防止超大含指针数组长时间霸占单个 worker，超过 `maxObletBytes = 128 KiB` 的对象会被切分成 128 KiB 的 oblet 片段重新入队，供多核并行窃取扫描 [[21]](https://github.com/golang/go/blob/master/src/runtime/mgc.go)。

驱动三色推进的全局状态机定义在 `runtime/mgc.go` 中 [[21]](https://github.com/golang/go/blob/master/src/runtime/mgc.go)：

```go
// runtime/mgc.go (Go 1.26)
const (
    _GCoff             = iota // 未在标记；后台并发清扫，写屏障关闭，新对象为白色
    _GCmark                   // 并发标记根与工作队列；写屏障开启，新对象直接标黑
    _GCmarktermination        // 标记终止 STW；写屏障保持开启，刷新 mcache 并收尾
)

func setGCPhase(x uint32) {
    atomic.Store(&gcphase, x)
    writeBarrier.enabled = gcphase == _GCmark || gcphase == _GCmarktermination
}
```

这两段状态切换守住两条工程底线：第一，从 `_GCoff` 切入 `_GCmark` 只能在 STW1 中完成，确保全部 P 穿过安全点并看到 `writeBarrier.enabled == true`，在此之前不得扫描第一个对象；第二，只要处于 `_GCmark` 或 `_GCmarktermination`，`mallocgc` 创建的新堆对象直接将 `gcmarkBits` 置 1——即分配即标黑（allocate black），保证并发期间新分配的对象绝不会被当轮清扫误杀 [[7]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)[[21]](https://github.com/golang/go/blob/master/src/runtime/mgc.go)。

![gcphase 三态切换锁定写屏障与并发标记边界](assets/17-gc-mark-barrier/fig-02.svg)

### 1.2 漏标的充要条件与强弱三色不变式

不加写屏障时，活对象怎样在并发标记里丢失？看一个三对象最小反例：对象 A 已扫黑，对象 B 为灰色且持有白对象 C 的唯一引用。在收集器弹出 B 之前，业务协程并发执行：

```go
A.f = C   // 把白对象 C 的指针写入黑对象 A
B.f = nil // 断开灰对象 B 对白对象 C 的唯一引用
```

随后 B 被弹出扫描时已看不到 C，A 本轮不会重扫，队列排空后明明仍被 A 引用的 C 依然为白色，在清扫阶段被错误释放，下次解引用 `A.f` 即发生数据损坏或崩溃。

![无写屏障时黑对象指向白对象会让活对象被误回收](assets/17-gc-mark-barrier/fig-03.svg)

由此直接得到并发标记发生漏标的充要条件——两条同时成立才会丢对象：

- **条件 1（黑指白）**：至少有一个白色对象被黑色对象直接引用；
- **条件 2（断灰路）**：所有原本从灰色对象出发、通往该白色对象的引用路径均被删除。

破坏其中任意一条，就能保证不漏标任何活对象，分别对应两条三色不变式 [[7]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)：

- **强三色不变式（Strong Tri-color Invariant）**：禁止黑色对象直接指向白色对象（破坏条件 1）。
- **弱三色不变式（Weak Tri-color Invariant）**：允许黑色对象指向白色对象，但该白色对象处于灰色保护之下——存在从某个灰色对象出发全由白色对象构成的引用链可以到达它（破坏条件 2）。

并发收集允许产生一定比例的浮动垃圾（标记开始后才断开引用的对象多留一轮回收），但不允许漏标一个活对象。如何在百万 goroutine 栈并发改写指针的现实下，以最低写开销与最短 STW 守住不变式，正是写屏障演化的核心命题。

### 1.3 用 `gctrace` 读出三色周期的五组指标

生产环境查看三色周期的入口是 `GODEBUG=gctrace=1`，每轮 GC 输出一行摘要：

```text
gc 42 @18.412s 3%: 0.032+2.8+0.024 ms clock, 0.25+0.42/5.6/0.0+0.19 ms cpu, 198->205->100 MB, 210 MB goal, 8 P
```

其中 `clock` 三段依次为 STW1 清扫终止（0.032 ms）、并发标记（2.8 ms）与 STW2 标记终止（0.024 ms）；`cpu` 中间的斜杠三元组依次为 Mark Assist 协助标记（0.42 ms）、后台 Dedicated+Fractional 标记（5.6 ms）与 Idle 空闲标记（0.0 ms）；`198->205->100 MB` 为标记起止堆大小与确认活堆体积，`210 MB goal, 8 P` 为本轮堆目标与 `GOMAXPROCS`。只要看到 `clock` 两端极短而 `cpu` 斜杠第一项显著不为零，延迟来源就指向了第 3 章的 Mark Assist。

---

## 第 2 章 · 写屏障的演化：从 Dijkstra 插入到 Go 1.8 混合写屏障与 wbBuf

写屏障（Write Barrier）是编译器在指针赋值前插入的一段运行时检查，仅当 `writeBarrier.enabled` 为真时生效，`_GCoff` 阶段只是一次极易被分支预测命中的布尔判断 [[22]](https://github.com/golang/go/blob/master/src/runtime/mbarrier.go)。Go 在 Go 1.5 到 Go 1.8 之间完成了从插入写屏障到混合写屏障的替换，直接动因是百万 goroutine 栈制造的 STW 栈重扫瓶颈。

### 2.1 插入屏障与删除屏障在 Go 栈模型下的两难

两种经典写屏障各自解决一个漏标条件，却都在 Go 的海量协程栈模型上碰壁：

- **Dijkstra 插入写屏障（Go 1.5–1.7）**：执行 `*slot = ptr` 时把新指针 `ptr` 置灰（`shade(ptr)`），维持堆内强三色不变式 [[1]](https://doi.org/10.1145/359642.359655)。但栈上局部变量读写极高频，加屏障代价过高，Go 1.5–1.7 只给堆写加屏障、不给栈写加屏障。这就带来一个漏洞：并发期栈可能从堆里读出白对象指针再清空堆指针，因此栈在标记期保持永久灰色（permagrey），堆队列排空后还要进入 STW2 重扫全部运行过的活跃栈。Proposal #17503 指出，在活跃协程众多的服务里，STW2 栈重扫耗费数十至数百毫秒屡见不鲜，是 Go 1.7 唯一没有上界的 STW 来源；为此引入的「栈屏障」与重扫列表也大幅增加了运行时复杂度，并干扰 GDB 与内核栈回溯 [[7]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)。
- **Yuasa 删除写屏障（SATB，1990）**：覆盖 `*slot = ptr` 前把被覆盖旧指针 `*slot` 置灰（`shade(*slot)`），保住标记起点快照时的全部存活路径，维持弱三色不变式 [[2]](https://doi.org/10.1016/0164-1212%2890%2990084-Y)。它免除了标记末尾的栈重扫，但前提是标记开始前在 STW1 内一次性扫描或快照全部栈——在 Go 拥有数十万乃至百万协程栈的规模下，这只是把 100 ms 停顿从 STW2 搬到了 STW1。

### 2.2 Go 1.8 混合写屏障的证明逻辑与四个边界情形

2016 年 10 月 Austin Clements 与 Rick Hudson 在 Proposal #17503 提出混合写屏障（Hybrid Write Barrier），并于 2017 年 2 月在 Go 1.8 默认启用 [[7]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)[[8]](https://go.dev/doc/go1.8)。`runtime/mbarrier.go` 顶部注释给出了四行核心伪代码 [[22]](https://github.com/golang/go/blob/master/src/runtime/mbarrier.go)：

```text
writePointer(slot, ptr):
    shade(*slot)            // Yuasa 删除语义：将被覆盖的旧堆指针置灰
    if current stack is grey:
        shade(ptr)          // Dijkstra 插入语义：若当前协程栈尚未扫黑，将新指针置灰
    *slot = ptr             // 真正写入内存（位于屏障之后）
```

再叠加两条配套规则——并发期逐个短暂停顿单个 goroutine 扫完栈后即永久标黑、标记期间新分配对象直接标黑——按指针移动的四个方向检验，弱三色不变式全部闭合：

1. **堆 → 堆**：把白对象 C 从堆对象 B 移入黑堆对象 A 并清空 `B.f` 时，`B.f = nil` 触发 `shade(*slot)` 将 C 置灰。
2. **堆 → 黑栈**：已扫黑的栈从堆里读出白对象 C 并清空堆引用时，同样由清空堆引用处的 `shade(*slot)` 兜底置灰。
3. **灰栈 → 黑堆**：尚未扫黑的灰栈把自己独有的白对象指针写入黑堆对象 A 时，因当前栈为灰色，`shade(ptr)` 触发将其置灰；一旦该栈扫完变黑，栈上已不含未受保护的白指针，不再需要 `shade(ptr)`。
4. **跨栈直接拷贝（channel 发送与 `go` 启动协程）**：运行时在这两处唯一允许跨栈拷贝指针的路径上显式补齐写屏障——channel 发送只要源栈或目标栈任一为灰就执行 `shade(ptr)`，`go` 语句新建栈天生为黑，只要源栈为灰即执行 `shade(ptr)`。

Go 1.8 借此取消默认栈重扫，STW 停顿从 Go 1.7 的毫秒级压缩到通常低于 0.1 ms（100 µs）、常见低至 0.01 ms（10 µs） [[8]](https://go.dev/doc/go1.8)，Go 1.9 随后彻底删除栈重扫、重扫列表与栈屏障代码。

![混合写屏障结合插入与删除语义彻底消除栈重扫](assets/17-gc-mark-barrier/fig-04.svg)

`runtime/mbarrier.go` 还处理了三项贴近硬件的工程约束 [[22]](https://github.com/golang/go/blob/master/src/runtime/mbarrier.go)：一是放弃按宿主对象颜色过滤——在 x86/amd64 与 ARM64 上，若业务先写 `[slot]` 再读 `[slotmark]`、GC 先写 `[slotmark]` 再读 `[slot]`，不加昂贵的 `MFENCE` 就会发生双向读到 0 的 Dekker 竞态，Go 选择无条件入队换取零内存屏障开销；二是写屏障严格在 `*slot = ptr` 发布之前执行（pre-publication），且覆盖包级全局变量写入，使 STW2 同样免于重扫全局变量；三是整块内存拷贝由 `typedmemmove` 调用 `bulkBarrierPreWrite` 按类型指针位图批量完成写屏障后再 `memmove`，且标注 `//go:nosplit` 防止中间切入安全点。

### 2.3 每 P 512 槽位写屏障缓冲（`wbBuf`）的汇编快路径

若每次堆指针赋值都查标记位图并锁队列入队，写密集型业务吞吐会大幅滑坡。`runtime/mwbbuf.go` 为每个 P 内嵌一个 512 槽位写屏障缓冲 `wbBuf`（64 位下占 $`512 \times 8 = 4{,}096\text{ B}`$，恰好装进单核 L1d 缓存） [[23]](https://github.com/golang/go/blob/master/src/runtime/mwbbuf.go)：

```go
// runtime/mwbbuf.go (Go 1.26)
const (
    wbBufEntries        = 512 // 每 P 缓冲槽位数（4096 B）
    wbMaxEntriesPerCall = 8   // 单次合并写入最多申请槽位（gcWriteBarrier1..8）
)

type wbBuf struct {
    next uintptr               // 下一个空闲槽位地址（非指针类型，避免自触发屏障）
    end  uintptr               // 末尾哨兵地址
    buf  [wbBufEntries]uintptr // 待置灰指针数组
}
```

汇编快路径 `gcWriteBarrier` 省去了「检查当前栈是灰还是黑」的分支，直接把被覆盖旧指针 `old` 与新指针 `new` 成对写入当前 P 的 `wbBuf`（`get2()` 语义，Go 1.21+ 还将连续指针写合并为 `gcWriteBarrier1..8` 批量预留）。由于汇编遵守不破坏通用寄存器的特殊调用约定、且 `wbBuf` 属当前 P 私有并标注 `//go:nosplit` / `//go:nowritebarrierrec`，快路径无需寄存器溢写、无原子指令、无锁竞争 [[23]](https://github.com/golang/go/blob/master/src/runtime/mwbbuf.go)。

按 `calc/17.py` 复算，512 槽位可连续吸收 $`512 / 2 = 256`$ 次双指针混合写而无需离开用户态。只有当 `next + 2*PtrSize > end` 满溢或 GC 阶段切换时，才进慢路径 `wbBufFlush`：保存全部寄存器，经 `systemstack` 切到 g0 系统栈执行 `wbBufFlush1`，批量过滤 `nil`、非堆指针与已标记对象，将剩余指针整批塞进该 P 的 `gcWork`，并把 `next` 复位至 `&buf[0]` [[23]](https://github.com/golang/go/blob/master/src/runtime/mwbbuf.go)。

![每 P 512 槽位写屏障缓冲把指针写摊平为批量刷盘](assets/17-gc-mark-barrier/fig-05.svg)

---

## 第 3 章 · STW 压缩与并发 Pacer：25% 预算、三类 Worker 与 Mark Assist 征税

当混合写屏障把 STW 压进微秒级之后，现代 Go 服务里决定线上延迟表现的核心变成了三件事：完整周期里两段 STW 与 `gcMarkDone` 的交错、Pacer 对 25% 后台标记算力的排班，以及业务分配超速时 Mark Assist 征收的同步扫描税。

### 3.1 完整周期时序、`gcMarkDone` 与 STW 四代下降曲线

一次现代 Go 1.26 GC 周期（`runtime/mgc.go`）依次经过四个阶段，只有第 1、3 步短暂冻结全局 P [[21]](https://github.com/golang/go/blob/master/src/runtime/mgc.go)：

1. **清扫终止与标记启动（STW1）**：`stopTheWorldWithSema` 让所有 P 抵达安全点，补扫残余未清扫 span（稳态下几乎为空），将 `gcphase` 设为 `_GCmark`、开启 `writeBarrier.enabled` 与 Mark Assist、入队根任务，随即恢复业务。
2. **并发标记（无全局 STW）**：后台 worker 与协助协程扫描所有 goroutine 栈（单栈扫描仅暂停该单个协程）、全局变量、堆外 runtime 指针及 `gcWork` 队列。队列看似排空时，通过 `gcMarkDone` 执行无锁分布式终止检测：先用 `forEachP` 依次刷新全部 P 的 `wbBuf` 与本地 `gcWork` 并计数 `gcMarkDoneFlushed`；只要任一 P 吐出新灰对象就退回继续并发标记，直到整轮刷新无任何新增工作才切入 STW2。
3. **标记终止（STW2）**：切入 `_GCmarktermination`，关闭 worker 与协助标记，刷新各 P 的 `mcache` 回 `mcentral`，由 `gcController.endCycle` 更新 `consMark` 与下轮目标，随后切回 `_GCoff`、关闭写屏障。
4. **并发清扫（无全局 STW）**：恢复业务后新分配对象恢复白色，由后台 `bgsweep` 与分配器按需清扫（lazy sweep）并发回收未标记 span。

![并发标记周期只在起止阶段各停一次微秒级 STW](assets/17-gc-mark-barrier/fig-06.svg)

回顾 2014–2020 年 STW 的四代下降曲线（数据由 `calc/17.py` 对照 Rick Hudson ISMM 2018 主题演讲 [[11]](https://go.dev/blog/ismmkeynote) 与 Twitch 2016 报告 [[26]](https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/) 复算）：

- **Go 1.4 → Go 1.5（10.0× 缩短）**：Google 生产大盘停顿从 300–400 ms（中值 350.0 ms）降至 30–40 ms（中值 35.0 ms），官方发布说明指出绝大多数程序已低于 10.0 ms [[5]](https://go.dev/doc/go1.5)[[11]](https://go.dev/blog/ismmkeynote)。
- **Go 1.5 → Go 1.6 / Go 1.7（再降 1–2 个数量级）**：Go 1.6 将 finalizer 扫描迁入并发期并修复 1.6.3 缺陷后，大盘停顿降至 4–5 ms（中值 4.5 ms，较 Go 1.4 缩短 77.8×） [[11]](https://go.dev/blog/ismmkeynote)。Go 1.7 进一步实现并发栈收缩与独立活跃栈重扫列表，大幅缩短多空闲协程与大全局变量服务的停顿 [[6]](https://go.dev/doc/go1.7)——Twitch 150 万协程聊天服务由此从 Go 1.4 的 2,000.0 ms 降至 Go 1.7 开箱即用的 1.0 ms（缩短 2,000.0×） [[26]](https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/)。
- **Go 1.7 → Go 1.8 / Go 1.9（进入亚毫秒）**：Go 1.8 混合写屏障取消栈重扫，STW 压至通常低于 0.1 ms（100 µs，较 350.0 ms 缩短 3,500.0×），常见低至 0.01 ms（10 µs，缩短 35,000.0×） [[8]](https://go.dev/doc/go1.8)。Go 1.9 同步把 `runtime.GC`、`debug.SetGCPercent` 与 `debug.FreeOSMemory` 改为并发触发，并把 `runtime.ReadMemStats` 停顿压进 0.1 ms 以内 [[9]](https://go.dev/doc/go1.9)。
- **Go 1.14 堵住安全点等待死角**：Go 1.13 及以前依赖函数序言协作式抢占，不含函数调用的紧密循环（tight loop）会拖住全进程进入 STW 安全点。Go 1.14 落地 Proposal #24543 的 OS 信号异步抢占，消除无函数调用死循环对 GC 的拖延 [[12]](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)[[13]](https://go.dev/doc/go1.14)（调度细节见 [GS-12](./12-preemption-sysmon.md)）。

### 3.2 Pacer 的工作分类：25% 预算与三类后台 Worker

并发标记期间，`runtime/mgcpacer.go` 的 `gcController`（Pacer）同时决定何时触发 GC（`trigger`）以及分配多少后台 CPU，目标是让标记刚好在堆长到 `heapGoal` 时收尾 [[4]](https://docs.google.com/document/d/1wmjrocXIWTr1JxU-3EQBI6BK6KgtiFArkG47XK73xIQ/edit)[[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)。Pacer 为后台标记保留固定比例 `gcBackgroundUtilization = 0.25`（25% 的 `GOMAXPROCS`），由三类后台 worker 协同执行（pprof 中对应 `gcDrainMarkWorkerDedicated`、`gcDrainMarkWorkerFractional` 与 `gcDrainMarkWorkerIdle`） [[19]](https://go.dev/doc/gc-guide)[[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)：

- **Dedicated Worker**：整核投入扫描，数量先按 `int(procs * 0.25 + 0.5)` 四舍五入估算。
- **Fractional Worker**：若四舍五入的相对误差 $`\frac{\text{dedicated}}{\text{procs}\times 0.25} - 1`$ 绝对值超过 `maxUtilError = 0.3`（30%），当专用数偏大时减 1，并在每个 P 上按精确比例 $`\frac{\text{procs}\times 0.25 - \text{dedicated}}{\text{procs}}`$ 间歇运行补齐误差。
- **Idle Worker**：业务未打满 CPU 时，最多启 `GOMAXPROCS - dedicated` 个空闲 worker 借闲加速排水，业务一就绪立刻让出，不计入 25% 抢占预算。

用 `calc/17.py` 复算不同 `GOMAXPROCS` 下的实际排班：

| `GOMAXPROCS` | 25% 目标核数 | 四舍五入误差 | Dedicated Worker 数 | Fractional 占比（每 P） | 最大 Idle Worker 数 |
|---|---|---|---|---|---|
| 1 | 0.25 核 | -100.0% | 0 | 25.0% | 1 |
| 2 | 0.50 核 | +100.0% | 0 | 25.0% | 2 |
| 3 | 0.75 核 | +33.3% | 0 | 25.0% | 3 |
| 4 | 1.00 核 | 0.0% | 1 | 0.0% | 3 |
| 6 | 1.50 核 | +33.3% | 1 | 8.3% | 5 |
| 8 | 2.00 核 | 0.0% | 2 | 0.0% | 6 |
| 16 | 4.00 核 | 0.0% | 4 | 0.0% | 12 |

恰好在 1–3 核与 6 核规格下，整数核误差超过 30%（6 核启 2 核将达 33.3% 算力、误差 +33.3%），Pacer 启用 1 个 Dedicated 配 8.3% Fractional 精确贴合 1.5 核（25%）；在 4、8、16 核上 Dedicated 直接精确命中 25%。

![25% 后台标记配三类工作协程，超速分配交协助补齐](assets/17-gc-mark-barrier/fig-07.svg)

### 3.3 Mark Assist 征税算术与 Pacer 三代演化

若标记期间业务分配速率超过后台 25% 核的扫描速度，运行时通过嵌入 `mallocgc` 的 Mark Assist 向分配协程同步征税：谁分配最快就暂停谁去扫描灰对象，放慢分配并加速标记收尾 [[9]](https://go.dev/doc/go1.9)[[11]](https://go.dev/blog/ismmkeynote)。征税汇率由 `gcController.revise()` 动态刷新 [[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)：

$$
r_{\text{assist}} = \texttt{assistWorkPerByte} = \frac{\text{scanWorkRemaining}}{\text{heapRemaining}} = \frac{\text{scanWorkExpected} - \text{work}}{\text{heapGoal} - \text{heapLive}}
$$

每个 goroutine 的 `gp.gcAssistBytes` 记录协助余额，分配 $`B`$ 字节即扣减 $`B`$；跌破 0 后进入 `gcAssistAlloc`：先算欠债扫描量 $`r_{\text{assist}} \times (-\text{gcAssistBytes})`$（低于 `gcOverAssistWork = 64 KiB` 则拉高至 64 KiB 以均摊小对象分配并预存正余额）；再尝试从后台 worker 批量汇报（`gcCreditSlack = 2000 B`）积累的 `bgScanCredit` 池偷信用；池空则原地调用 `gcDrainN` 同步扫描；连灰对象也抢不到时，被挂入 `work.assistQueue` 休眠等后台释放信用 [[29]](https://github.com/golang/go/issues/56966)。

用 `calc/17.py` 对 200.0 MiB 可扫描活堆、`GOGC=100`（目标 400.0 MiB）、扫描速度 $`200.0\text{ MiB/cpu-s}`$（5.0 ns/B）的 alloc-heavy 突刺做三档跑道测算（后台信用枯竭下，单次请求分配 2.0 MiB）：

| 标记期状态 | 剩余扫描量 | 剩余堆跑道 (`heapRemaining`) | 协助比例 ($`r_{\text{assist}}`$) | 单次 2.0 MiB 分配需扫 | 同步 Assist 阻塞时长 |
|---|---|---|---|---|---|
| 正常起跑 | 200.0 MiB | 100.0 MiB | 2.0 B/B | 4.0 MiB | 20.0 ms |
| 突刺压缩跑道 | 120.0 MiB | 20.0 MiB | 6.0 B/B | 12.0 MiB | 60.0 ms |
| 紧贴上限 | 80.0 MiB | 5.0 MiB | 16.0 B/B | 32.0 MiB | 160.0 ms |

即便单次只分配 4 KiB，触发 `gcOverAssistWork = 64 KiB` 下限也会带来 0.31 ms 即时停顿；而跑道从 100.0 MiB 被挤到 5.0 MiB 时，协助汇率翻了 8 倍，单次 2.0 MiB 分配同步阻塞高达 160.0 ms。

为驯服 Mark Assist 方差，Pacer 历经三代升级：

1. **Go 1.5–1.10**：初代比例控制器以 30%（25% 后台 + 5% 协助）为目标，天然容忍稳态协助；Proposal #14951（2017）率先拆分软/硬堆目标减少误协助 [[10]](https://github.com/golang/proposal/blob/master/design/14951-soft-heap-limit.md)[[14]](https://github.com/golang/proposal/blob/master/design/44167-gc-pacer-redesign.md)。
2. **Go 1.18（Proposal #44167）**：改用 PI 搜索控制器消除稳态偏移、将稳态协助压向 0%，同时首次把 goroutine 栈与全局变量等非堆根扫描纳入步调计算，并在活堆突增时外推堆目标直至 `hardGoal = (1 + GOGC/100) * heapGoal` 保持协助比例平缓 [[14]](https://github.com/golang/proposal/blob/master/design/44167-gc-pacer-redesign.md)[[16]](https://go.dev/doc/go1.18)。
3. **Go 1.21（4 周期 `consMark` 最大值包络）**：每轮 `endCycle` 计算本轮实际分配/扫描速率比 `consMark` [[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)：

$$
\text{consMark} = \frac{(\text{heapLive} - \text{triggered}) \cdot (u + u_{\text{idle}})}{\text{scanWork} \cdot (1 - u)}
$$

Go 1.21 将最终 `consMark` 改为取当前周期与前 4 个周期测量值（`lastConsMark [4]float64`）的最大值，宁可略微提前触发标记、拉长安全跑道，也尽量避免分配波动撞进 Assist，实测为应用带来最高 40% 的尾延迟降幅 [[18]](https://go.dev/doc/go1.21)。

---

## 第 4 章 · 从 GOGC 到 GOMEMLIMIT：内存上限、CPU 漏桶与算术权衡

Go 1.5 时代「只留一个 `GOGC` 旋钮」的简洁哲学 [[3]](https://go.dev/blog/go15gc) 在容器 cgroup 硬配额下暴露出致命盲区：只有相对活堆倍率、没有绝对内存天花板。2022 年 Go 1.19 落地的软内存上限 `GOMEMLIMIT`（Proposal #48409）补上了容器化时代缺失的第二只旋钮 [[15]](https://github.com/golang/proposal/blob/master/design/48409-soft-memory-limit.md)[[17]](https://go.dev/doc/go1.19)。

### 4.1 GOGC 成本模型与多档位算术对照

按 Go GC Guide 模型，Go 1.18 计入栈与全局变量根集合 $`R`$ 后，由 `GOGC` 决定的目标堆内存为 [[16]](https://go.dev/doc/go1.18)[[19]](https://go.dev/doc/gc-guide)：

$$
H_{\text{target}} = L + (L + R) \times \frac{\text{GOGC}}{100}
$$

单周期新堆预算 $`\Delta H = (L + R) \times \frac{\text{GOGC}}{100}`$，在分配速率 $`A`$、扫描速度 $`v_{\text{scan}}`$ 与固定周期开销 $`c_0`$ 下，稳态 GC CPU 占用近似为：

$$
\text{CPU}_{\text{GC}} = \frac{(L + R)/v_{\text{scan}} + c_0}{\Delta H / A} \approx \frac{A}{v_{\text{scan}} \cdot (\text{GOGC} / 100)}
$$

`GOGC` 翻倍使 GC 频率与 CPU 占用近似减半，代价是新堆缓冲翻倍。用 `calc/17.py` 对 8 vCPU 服务（活堆 $`L = 100.0\text{ MiB}`$、根集合 $`R = 10.0\text{ MiB}`$、分配速率 $`A = 50.0\text{ MiB/s}`$、扫描速度 $`200.0\text{ MiB/cpu-s}`$、固定开销 $`2.0\text{ ms}`$，单轮 CPU 恒为 0.552 cpu-s）复算五档配置（最后一档设非堆运行时开销 40.0 MiB、扣除 3% 裕量）：

| 配置方案 | 堆目标 ($`H_{\text{target}}`$) | 新堆预算 ($`\Delta H`$) | 周期时长 | GC 频率 | 稳态 GC CPU（核） | 占 8 核整机比例 |
|---|---|---|---|---|---|---|
| `GOGC=50` | 155.0 MiB | 55.0 MiB | 1.10 s | 54.5 次/分 | 0.502 核 | 6.3% |
| `GOGC=100`（默认） | 210.0 MiB | 110.0 MiB | 2.20 s | 27.3 次/分 | 0.251 核 | 3.1% |
| `GOGC=200` | 320.0 MiB | 220.0 MiB | 4.40 s | 13.6 次/分 | 0.125 核 | 1.6% |
| `GOGC=400` | 540.0 MiB | 440.0 MiB | 8.80 s | 6.8 次/分 | 0.063 核 | 0.8% |
| `GOGC=off` + `GOMEMLIMIT=512MiB` | 457.8 MiB | 357.8 MiB | 7.16 s | 8.4 次/分 | 0.077 核 | 1.0% |

可见 `GOGC=50` 比默认多耗一倍 GC CPU（6.3% vs 3.1%）却只省 55.0 MiB；而 `GOGC=off + GOMEMLIMIT=512MiB` 既拿到 1.0% 的极低 GC CPU，又在活堆波动时牢牢把总运行时内存锁在 512 MiB 内，避免了静态 `GOGC=400` 随活堆增长而无限膨胀。

### 4.2 GOMEMLIMIT 口径、`memoryLimitHeapGoal` 与 50% CPU 漏桶

Go 1.19 的 `GOMEMLIMIT` / `debug.SetMemoryLimit` 约束的是 Go 运行时管理的全部内存总和（活跃堆、元数据、碎片、栈与尚未归还 OS 的空闲页 `mappedReady`），不含二进制映射、cgo/C 内存与内核页缓存 [[15]](https://github.com/golang/proposal/blob/master/design/48409-soft-memory-limit.md)[[17]](https://go.dev/doc/go1.19)。在 `runtime/mgcpacer.go` 的 `heapGoalInternal()` 中，最终堆目标取两者较小值 $`\min(\text{gcPercentHeapGoal},\ \text{memoryLimitHeapGoal})`$，内存受限态按如下公式折算堆目标 [[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)：

$$
\text{nonHeap} = (\text{mappedReady} - \text{heapFree} - \text{heapAlloc}) + \max(\text{mappedReady} - \text{memoryLimit},\ 0)
$$

$$
\text{memoryLimitHeapGoal} = (\text{memoryLimit} - \text{nonHeap}) \times (1 - 0.03)
$$

其中刻意排除了可复用的空闲页 `heapFree`（避免大流量回落后把堆目标扣成负数），强制扣除 3% 裕量（下限 `1 MiB`），同时在内存受限态跳过 `sweepDistMinTrigger`（1 MiB）与 `minRunway`（64 KiB）的上推逻辑，并催促后台 `bgscavenge` 加速向内核归还物理页 [[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)。另外，Go 1.21 发布说明与 GC Guide 提示，Linux 透明大页（THP）下若 `max_ptes_none` 配置不当，小堆服务可能多出高达 50% 的额外物理内存，排障 RSS 与 `GOMEMLIMIT` 偏差时需一并核查 [[18]](https://go.dev/doc/go1.21)[[19]](https://go.dev/doc/gc-guide)。

为什么它只是「软」上限？一旦活堆因内存泄漏或配置过紧逼近 `GOMEMLIMIT`，如果运行时不计代价地连续触发 GC，CPU 会被 100% 吞噬形成死亡螺旋（thrashing） [[15]](https://github.com/golang/proposal/blob/master/design/48409-soft-memory-limit.md)[[17]](https://go.dev/doc/go1.19)。`runtime/mgclimit.go` 为此内置了漏桶限流器 `gcCPULimiter` [[25]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)：

- 每 10 ms（`gcCPULimiterUpdatePeriod`）刷新一次，将非空闲 GC CPU 时间（25% 后台、Assist 与 STW 全核时间，剔除 Idle Worker）等权充水、业务 CPU 时间等权排水，水位下限为 0；
- 桶容量固定为 $`1.0 \times \text{GOMAXPROCS}`$ cpu-s（有效观测窗口 $`2.0 \times \text{GOMAXPROCS}`$ cpu-s），等效将 GC CPU 占比封顶在 50% [[19]](https://go.dev/doc/gc-guide)[[25]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)；
- 按 `calc/17.py` 算例，4 / 8 / 16 核机器的桶容量分别为 4.0 / 8.0 / 16.0 cpu-s（窗口 8.0 / 16.0 / 32.0 cpu-s），持续 75% GC 占用均在 2.0 s 满桶、100% 占用在 1.0 s 满桶；
- 桶满后 `gcCPULimiter.limiting()` 置真，`gcAssistAlloc` 入口立刻跳过协助返回，宁可临时突破软上限交由外层容器 OOM 重启，也保证正常业务最慢只降速至原先一半（最多 2× 变慢） [[19]](https://go.dev/doc/gc-guide)[[25]](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)。

![先定 GOMEMLIMIT 防 OOM，再调 GOGC](assets/17-gc-mark-barrier/fig-08.svg)

线上选型遵循「先定边界、再调倍率」：共享宿主机保持 `GOMEMLIMIT=off` 仅调 `GOGC`；独占 cgroup 配额的容器先把 `GOMEMLIMIT` 设为硬上限扣除外部内存后的 80%–90%，再按活堆占比决定保持 `GOGC=100` 还是适度调高至 200–400（或压测验证后设为 `off`）。Go 1.21 起两者均可通过 `/gc/gogc:percent` 与 `/gc/gomemlimit:bytes` 实时观测 [[18]](https://go.dev/doc/go1.21)。

---

## 第 5 章 · 典型故障与公开事故：从百毫秒停顿到 Assist 尾延迟与软上限防爆

横向对照 Go 1.5、Go 1.7、Go 1.8 与 Go 1.19–1.21 四个里程碑，真实生产事故清晰地沿着运行时短板的转移依次演进。

![Go 1.5 到 1.21：先砍 STW 再驯服协助尾延迟](assets/17-gc-mark-barrier/fig-09.svg)

### 【公开事故】Twitch IRC 聊天服务：150 万协程下 STW 从 2000.0 ms 压到 1.0 ms

Twitch 在 2013 年底用 Go 重写 IRC 实时聊天服务，单物理机承载超 500,000 并发用户、每连接 3 个协程，单进程常驻约 1,500,000 个 goroutine [[26]](https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/)。Rhys Hiltner 在 2016 年 7 月复盘《Go's march to low-latency GC》中记录了完整的 STW 演化：Go 1.2 预发布版停顿达数十秒，Go 1.2–1.4 正式版在高负载测试实例上仍为 2,000.0 ms（2 秒）；升级 Go 1.5 后立刻缩短 10× 至 200.0 ms，但 `gctrace` 显示剩余停顿全卡在 STW2 [[26]](https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/)。

逐层剖开 STW2 后定位出三个规模放大器：大量 TCP 连接的 finalizer 扫描在 Go 1.6 移入并发期后停顿减半至 100.0 ms；手工禁用 STW2 内的 `runtime.shrinkstack` 栈收缩后降至 30–70 ms；将进程绑定至单个 NUMA 节点消除遍历 150 万协程列表触发的跨节点内存迁移后，停顿降至 10–15 ms [[26]](https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/)。上游 Go 1.7 吸收这些剖析结果落地并发栈收缩与独立活跃重扫短列表后，同套服务零调优即降到约 1.0 ms（较 Go 1.5 缩短 200×，较 Go 1.4 缩短 2,000×） [[6]](https://go.dev/doc/go1.7)[[26]](https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/)；随后的 Go 1.8 混合写屏障则把剩余栈重扫一并消除 [[8]](https://go.dev/doc/go1.8)。

### 【公开事故】Twitch API 网关与 CockroachDB：STW 消失后，Mark Assist 制造 70.0 ms 尾延迟

STW 降到亚毫秒后，两起公开案例揭示了 Mark Assist 如何接棒成为尾延迟主因。

第一起是 Twitch API 前端网关（Ross Engers，2019 年 4 月） [[27]](https://blog.twitch.tv/en/2019/04/10/go-memory-ballast-how-i-learnt-to-stop-worrying-and-love-the-heap/)。刷新风暴带来平时 20× 的请求洪峰，STW 仅个位数毫秒，API P99 却高出数百毫秒，trace 指向高频 GC 期间的 Mark Assist。当时尚未有 `GOMEMLIMIT`，团队启动时分配 10 GiB 未写入的零值 `make([]byte, 10<<30)` 虚拟内存压舱石（不占物理页 RSS、无指针不增扫描成本），将下次 GC 触发线垫高到 20 GiB，上线后前端 CPU 下降约 30%、峰值 P99 延迟下降约 45% [[27]](https://blog.twitch.tv/en/2019/04/10/go-memory-ballast-how-i-learnt-to-stop-worrying-and-love-the-heap/)。Go 1.19 起 `GOMEMLIMIT` 已用原生机制取代了压舱石。

第二起是 CockroachDB 团队在 `golang/go#56966`（2022 年 11 月）提交的可复现压测报告 [[29]](https://github.com/golang/go/issues/56966)：客户端建立 $`O(10\text{k})`$ 条 SQL 连接（每连接 2 协程）并以 30k QPS 执行 $`O(1\text{ KiB})`$ 读写时，P50 仅 2.0 ms，P99 却跳升至 70.0 ms（`kv95` 在 Go 1.19.1 测得 73.4 ms ± 43%，Go 1.17.11 测得 54.5 ms ± 46%）。手工屏蔽 Mark Assist 后，两版 P99 立即回落至 3.9 ms 与 2.5 ms。根因在于稳态 Pacer 紧贴零 Assist 边缘排程，而大量连接协程栈体积波动引入的噪声使 Assist CPU 虽仅徘徊在 2%–7%，却在并发标记期把高延迟集中打到前景分配协程（此外，双方在后续讨论中也怀疑每协程局部 `g.gcAssistBytes` 信用碎片化可能加剧尖刺，但尚未实证确认） [[29]](https://github.com/golang/go/issues/56966)。团队实测调高 `GOGC` 或配合 `GOMEMLIMIT` 虽能减少 GC 次数，但单次 GC 期间的尾延迟冲击基本不变；该报告直接促成了 Go 1.21 用 4 周期最大 `consMark` 提前触发标记的改造（CockroachDB 复测 2 万连接、50k QPS 场景 P99 从 Go 1.20 的 67.1 ms 降至 Go 1.21 的 25.2 ms） [[18]](https://go.dev/doc/go1.21)[[24]](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)[[29]](https://github.com/golang/go/issues/56966)。

### 【公开事故】Discord Read States：低分配大缓存仍每 2 分钟抖动

2020 年 2 月 Discord 团队在《Why Discord is switching from Go to Rust》中复盘了核心热路径服务 Read States 的反直觉毛刺 [[28]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)：服务经深度调优几乎不分配临时对象，监控却精准每隔 2 分钟出现一次 CPU 与延迟尖刺。翻查运行时源码后锁定 `forcegcperiod`（固定 2 分钟）——哪怕堆毫无增长，只要距上次收集满 2 分钟，`sysmon` 仍强制拉起完整 GC [[28]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)。由于该服务持有包含数百万含指针对象的巨型 LRU 缓存，而标记成本取决于存活指针图体积 $`(L + R)`$ 而非垃圾产生量 [[19]](https://go.dev/doc/gc-guide)，每 2 分钟全图遍历一次便引发显著抖动。调小 `GOGC` 无效、缩容缓存又抬高数据库回源延迟，Discord 最终将该服务迁往 Rust 并把缓存扩到单机 800 万条 [[28]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)。若在 Go 内保留同类百万级常驻缓存，需改为无指针 `[]byte` 紧凑池（`noscan` span 跳过内部扫描）或堆外 `mmap`。

### 【示意】4.0 GiB 活堆跑在 6.0 GiB 容器里：GOGC=100 爆仓与 GOMEMLIMIT 过紧触发 50% CPU 限流

以下为按机制构造的示意场景，数字为算例（结构原型对照 Weaviate 2022 年 8 月公开的 4 GiB 活堆跑 6 GiB 机器与 3 GiB 容器实测 [[30]](https://weaviate.io/blog/gomemlimit-a-game-changer-for-high-memory-applications)，数值由 `calc/17.py` 按 Go 1.26 公式复算）：

某内存索引服务跑在 8 vCPU、6.0 GiB 硬上限容器内，稳态活堆 4.0 GiB，运行时非堆开销 0.3 GiB。

- **仅配 `GOGC=100`**：目标堆为 $`4.0 + 4.0 \times 1.0 = 8.0\text{ GiB}`$，新分配刚累计 1.7 GiB 容器即触及 6.0 GiB 被 OOM Killer 强杀（Exit Code 137）。Weaviate 在 3 GiB 容器基准中复现了同一现象：未开 `GOMEMLIMIT` 时导入仅完成约 60%（活堆略超 1,500 MiB）便 OOM 崩溃 [[30]](https://weaviate.io/blog/gomemlimit-a-game-changer-for-high-memory-applications)。
- **配 `GOMEMLIMIT=5.4GiB` + `GOGC=100`**：按硬上限 90% 设软上限后，扣除 0.3 GiB 非堆开销与 3% 裕量，堆目标自动收束至 $`(5.4 - 0.3) \times 0.97 = 4.947\text{ GiB}`$（新堆预算 0.947 GiB，等效满载 `GOGC=23.7%`），低峰活堆回落时仍按 `GOGC=100` 宽松回收。Weaviate 在 3 GiB 容器设 `GOMEMLIMIT=2.75GiB` 后，完整导入全程未突破软上限顺利完成 [[30]](https://weaviate.io/blog/gomemlimit-a-game-changer-for-high-memory-applications)。
- **反模式：误配 `GOMEMLIMIT=4.2GiB`**：折算堆目标跌至 3.783 GiB（低于 4.0 GiB 活堆），持续高频标记叠加 Assist 将总 GC CPU 推上 75% 以上；8 核上容量 8.0 cpu-s（窗口 16.0 cpu-s）的 `gcCPULimiter` 漏桶在 2.0 s 内灌满，`/gc/limiter/last-enabled:gc-cycle` 跳变，运行时暂停 Assist 把 GC CPU 压在 50%（业务最慢 2× 变慢），随后堆越过软上限最终仍触及容器 OOM。

---

## 第 6 章 · Runbook：线上 GC 停顿、Assist 延迟与 OOM 探查清单

值班面对 Go 服务延迟毛刺、CPU 抬升或容器 Exit Code 137 OOM 时，按以下 12 项依次排查：

- [ ] **抓 `gctrace` 拆分 STW 与并发标记耗时**：临时注入 `GODEBUG=gctrace=1` 采 30–60 秒 stderr，核对 `clock` 三段（`STW1+并发标记+STW2`）。若 STW1 或 STW2 超 1.0 ms，先查 Go 版本是否早于 Go 1.14、是否遭容器 CPU CFS 限流（见 [SRE-System](https://zyaochen.github.io/sre-system/11-cgroups-v2-psi/)）或存在阻塞安全点的 cgo；若两段 STW 均低于 0.2 ms 而延迟超 20 ms，转向 Mark Assist。
- [ ] **查 `runtime/metrics` 的 Mark Assist CPU 占比**：计算 `/cpu/classes/gc/mark/assist:cpu-seconds` 与 `/cpu/classes/user:cpu-seconds` 的增量比值。持续超过 5.0% 说明跑道不足或分配突刺过猛，优先削减热路径分配或放宽堆目标。
- [ ] **采 5 秒 Execution Trace 量化单请求 Assist 阻塞**：执行 `curl -s 'http://127.0.0.1:6060/debug/pprof/trace?seconds=5' -o trace.out && go tool trace trace.out`，检索 `GC (mark assist)` 与 `assistQueue` 等待条。单次阻塞占业务 P99 预算超 20% 时，评估升至 Go 1.21+ 或降低高并发连接下的临时分配。
- [ ] **压测环境开 `gcpacertrace=1` 检查 `assist ratio` 跳升**：运行 `GODEBUG=gcpacertrace=1` 观察 `pacer: assist ratio=...` 行。若周期中后段 `assistWorkPerByte` 超过 4.0 且 `heapLive` 反复超冲 `heapGoal`，通过 `sync.Pool`（见 [GS-14](./14-sync-primitives.md)）复用缓冲区或调高 `GOGC`。
- [ ] **核查 50% GC CPU 漏桶是否被触发**：比对 `/gc/limiter/last-enabled:gc-cycle` 与 `/gc/cycles/total:gc-cycles`。差值小于 5 表明服务正撞上 50% GC CPU 限流并处于内存颠簸，立刻对比 `/memory/classes/heap/objects:bytes` 与 `/gc/gomemlimit:bytes`，停止压低 `GOMEMLIMIT` 并转查内存泄漏或扩容。
- [ ] **对账容器 cgroup 硬上限与 `GOMEMLIMIT` 裕量**：读取容器 `memory.max`（或 `memory.limit_in_bytes`）与 `/gc/gomemlimit:bytes`。未设 `GOMEMLIMIT` 且发生 OOM 的纯 Go 服务，将其设为硬上限的 80%–90%（含 cgo 先扣峰值）；若软上限与活堆差值低于活堆的 20%，优先扩容容器内存。
- [ ] **排查精确 2 分钟周期性毛刺（`forcegcperiod`）**：若每隔 120 秒出现 CPU 与延迟尖刺且几乎无分配，核对 `/gc/cycles/automatic:gc-cycles` 是否每 2 分钟加 1，并用 `go tool pprof -top -sample_index=inuse_objects` 查常驻含指针对象数。若单缓存持有百万含指针结构体，改为无指针 `[]byte`（`noscan`）紧凑存储。
- [ ] **核验 `GOMAXPROCS` 与容器 CPU quota 一致**：查 `/sched/gomaxprocs:threads` 对照 Pod CPU limits。Go 1.25 之前版本若误读宿主机物理核数，25% 后台标记会拉起过多 Dedicated Worker 引发严重 CFS 限流并拖长 STW 安全点汇聚（见 [GS-11](./11-gmp-scheduler.md)）。
- [ ] **用 `pprof` 定位热路径分配速率**：运行 `go tool pprof -top -sample_index=alloc_space` 与 `-sample_index=alloc_objects`（端口 `6060/debug/pprof/heap`）。热路径每秒分配量超活堆 50%/s 时，先用 `go build -gcflags='-m'` 优化逃逸（见 [GS-03](./03-escape-analysis.md)）与预分配容量，再调 GC 旋钮。
- [ ] **区分 GC STW 与非 GC STW 来源**：Go 1.21+ 读取 `/sched/pauses/total/gc:seconds` 与 `/sched/pauses/total/other:seconds`。后者更高时停止盲调 `GOGC`，转查高频全量 goroutine dump（`/debug/pprof/goroutine?debug=2`）或 `runtime.Stack` 调用。
- [ ] **上线 `GOGC=off` + `GOMEMLIMIT` 前执行突刺压测**：预发环境压测至少 15 分钟 2×–3× 流量突刺，盯紧 `/cpu/classes/gc/mark/assist:cpu-seconds` 与 P999。若临近软上限首次触发 GC 时 Assist 尖刺突破 SLO，退回 `GOGC=200` 或 `300` 叠加 `GOMEMLIMIT`。
- [ ] **建立 Go 大版本升级的 GC 四项基线**：升级至 Go 1.18+（计入根集合）、Go 1.21+（4 周期 `consMark`）或 Go 1.26（默认开启 Green Tea GC）前留存旧版 GC 频率、RSS P99、Assist CPU 占比与业务 P99；若 Go 1.26 遇特定负载回归，可临时用 `GOEXPERIMENT=nogreenteagc` 做 A/B 对比（官方预计 Go 1.27 移除该开关） [[20]](https://go.dev/doc/go1.26)。

---

## 延伸阅读

本书相邻章节：
- 堆对象分配路径与 `noscan` span 分类：[GS-16｜内存与GC｜分配器：mspan、mcache、mcentral、mheap](./16-memory-allocator.md)
- Go 1.25/1.26 Green Tea 按 span 标记、分代提案与弱指针：[GS-18｜内存与GC｜Green Tea、分代提案与 GC 的未来](./18-gc-greentea.md)
- 连续栈增长、并发收缩与栈扫描：[GS-19｜内存与GC｜栈的增长、收缩与复制](./19-stack-management.md)
- `runtime/metrics`、`pprof` 与 `go tool trace` 实操：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)
- 协作式安全点到 Go 1.14 信号异步抢占：[GS-12｜调度同步｜抢占、sysmon 与 netpoller](./12-preemption-sysmon.md)

兄弟书稿延伸阅读：
- 线上 Go 服务 GC 与调度器的容量建模与 SLO 治理：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- 生产环境 goroutine 泄漏与锁饥饿排障演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)
- Linux cgroup v2 内存硬上限、CFS 限流与 PSI 指标：[SRE-System · cgroups v2 与 PSI](https://zyaochen.github.io/sre-system/11-cgroups-v2-psi/)
- 生产持续剖析与运行时性能观测体系：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)

---

## 参考文献

[1] Edsger W. Dijkstra, Leslie Lamport, A. J. Martin, C. S. Scholten, E. F. M. Steffens. On-the-Fly Garbage Collection: An Exercise in Cooperation, Communications of the ACM 21(11), pp. 966-975 (1978) [https://doi.org/10.1145/359642.359655](https://doi.org/10.1145/359642.359655)

[2] Taiichi Yuasa. Real-time garbage collection on general-purpose machines, Journal of Systems and Software 11(3), pp. 181-198 (1990) [https://doi.org/10.1016/0164-1212%2890%2990084-Y](https://doi.org/10.1016/0164-1212%2890%2990084-Y)

[3] Richard Hudson (The Go Blog). Go GC: Prioritizing low latency and simplicity (2015) [https://go.dev/blog/go15gc](https://go.dev/blog/go15gc)

[4] Austin Clements. Go 1.5 concurrent garbage collector pacing (2015) [https://docs.google.com/document/d/1wmjrocXIWTr1JxU-3EQBI6BK6KgtiFArkG47XK73xIQ/edit](https://docs.google.com/document/d/1wmjrocXIWTr1JxU-3EQBI6BK6KgtiFArkG47XK73xIQ/edit)

[5] The Go Authors. Go 1.5 Release Notes (2015) [https://go.dev/doc/go1.5](https://go.dev/doc/go1.5)

[6] The Go Authors. Go 1.7 Release Notes (2016) [https://go.dev/doc/go1.7](https://go.dev/doc/go1.7)

[7] Austin Clements, Rick Hudson. Proposal: Eliminate STW stack re-scanning (#17503) (2016) [https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)

[8] The Go Authors. Go 1.8 Release Notes (2017) [https://go.dev/doc/go1.8](https://go.dev/doc/go1.8)

[9] The Go Authors. Go 1.9 Release Notes (2017) [https://go.dev/doc/go1.9](https://go.dev/doc/go1.9)

[10] Austin Clements. Proposal: Separate soft and hard heap size goal (#14951) (2017) [https://github.com/golang/proposal/blob/master/design/14951-soft-heap-limit.md](https://github.com/golang/proposal/blob/master/design/14951-soft-heap-limit.md)

[11] Rick Hudson (The Go Blog / ISMM Keynote). Getting to Go: The Journey of Go's Garbage Collector (2018) [https://go.dev/blog/ismmkeynote](https://go.dev/blog/ismmkeynote)

[12] Austin Clements. Proposal: Non-cooperative goroutine preemption (#24543) (2019) [https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)

[13] The Go Authors. Go 1.14 Release Notes (2020) [https://go.dev/doc/go1.14](https://go.dev/doc/go1.14)

[14] Michael Knyszek. Proposal: GC Pacer Redesign (#44167) (2021) [https://github.com/golang/proposal/blob/master/design/44167-gc-pacer-redesign.md](https://github.com/golang/proposal/blob/master/design/44167-gc-pacer-redesign.md)

[15] Michael Knyszek. Proposal: Soft memory limit (#48409) (2021) [https://github.com/golang/proposal/blob/master/design/48409-soft-memory-limit.md](https://github.com/golang/proposal/blob/master/design/48409-soft-memory-limit.md)

[16] The Go Authors. Go 1.18 Release Notes (2022) [https://go.dev/doc/go1.18](https://go.dev/doc/go1.18)

[17] The Go Authors. Go 1.19 Release Notes (2022) [https://go.dev/doc/go1.19](https://go.dev/doc/go1.19)

[18] The Go Authors. Go 1.21 Release Notes (2023) [https://go.dev/doc/go1.21](https://go.dev/doc/go1.21)

[19] The Go Authors. A Guide to the Go Garbage Collector (2026) [https://go.dev/doc/gc-guide](https://go.dev/doc/gc-guide)

[20] The Go Authors. Go 1.26 Release Notes (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[21] The Go Authors. Go Runtime Source: src/runtime/mgc.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mgc.go](https://github.com/golang/go/blob/master/src/runtime/mgc.go)

[22] The Go Authors. Go Runtime Source: src/runtime/mbarrier.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mbarrier.go](https://github.com/golang/go/blob/master/src/runtime/mbarrier.go)

[23] The Go Authors. Go Runtime Source: src/runtime/mwbbuf.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mwbbuf.go](https://github.com/golang/go/blob/master/src/runtime/mwbbuf.go)

[24] The Go Authors. Go Runtime Source: src/runtime/mgcpacer.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go](https://github.com/golang/go/blob/master/src/runtime/mgcpacer.go)

[25] The Go Authors. Go Runtime Source: src/runtime/mgclimit.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mgclimit.go](https://github.com/golang/go/blob/master/src/runtime/mgclimit.go)

[26] Rhys Hiltner (Twitch Engineering). Go's march to low-latency GC (2016) [https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/](https://blog.twitch.tv/en/2016/07/05/gos-march-to-low-latency-gc-a6fa96f06eb7/)

[27] Ross Engers (Twitch Engineering). Go memory ballast: How I learnt to stop worrying and love the heap (2019) [https://blog.twitch.tv/en/2019/04/10/go-memory-ballast-how-i-learnt-to-stop-worrying-and-love-the-heap/](https://blog.twitch.tv/en/2019/04/10/go-memory-ballast-how-i-learnt-to-stop-worrying-and-love-the-heap/)

[28] Jesse Howarth (Discord Engineering). Why Discord is switching from Go to Rust (2020) [https://discord.com/blog/why-discord-is-switching-from-go-to-rust](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)

[29] Nathan VanBenschoten et al. (CockroachDB / Go Issue #56966). runtime: aggressive gc assist with many goroutines (2022) [https://github.com/golang/go/issues/56966](https://github.com/golang/go/issues/56966)

[30] Etienne Dilocker (Weaviate). GOMEMLIMIT is a game changer for high-memory applications (2022) [https://weaviate.io/blog/gomemlimit-a-game-changer-for-high-memory-applications](https://weaviate.io/blog/gomemlimit-a-game-changer-for-high-memory-applications)

---

上一篇：[GS-16｜内存与GC｜分配器：mspan、mcache、mcentral、mheap](./16-memory-allocator.md) · [目录](./README.md) · 下一篇：[GS-18｜内存与GC｜Green Tea、分代提案与 GC 的未来](./18-gc-greentea.md)
