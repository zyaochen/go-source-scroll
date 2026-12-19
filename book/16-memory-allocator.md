# GS-16｜内存与GC｜分配器：mspan、mcache、mcentral、mheap

> **一句话**：Go 内存分配器以 TCMalloc 的分级无锁思想为起点，用 8 KiB 页切出 67 档小对象 size class（136 个 `spanClass`），靠每 P 私有 `mcache`、无锁双槽 `mcentral.spanSet`、每 P 512 KiB `pageCache` 与 5 层基数树 `mheap.pages` 把 90% 以上的小对象分配挡在全局堆锁之外，再用按需清扫与 `MADV_DONTNEED` 平衡复用吞吐与容器 RSS 真实性。
>
> 🎯 **这篇文档解决什么问题**：
> - `pprof` 显示活堆只有几十 MiB，进程 `HeapInuse` 和容器 RSS 却居高不下、释放对象后内存几乎不回落；
> - 结构体仅仅多加了 1 个字节字段（如从 32 B 变 33 B，或含指针对象从 512 B 变 513 B），整个服务的堆占用却跳涨 12%–31%；
> - 业务升级 Go 大版本或跑在高核数（32–64 核）容器里时，吞吐卡死在运行时锁竞争，或运行时内部指标毫无变化而 OS 报告的 RSS 突然多出 20%；
> - `runtime.MemStats` 里 `HeapAlloc`、`HeapInuse`、`HeapIdle`、`HeapReleased`、`HeapSys` 五组数字彼此打架，值班时分不清到底是内存泄漏、内部碎片还是物理页未归还 OS。
>
> 使用方式：第 1 章拆解 TCMalloc 起源、三级缓存拓扑、`mspan` 切片剖面与 67 档 size class；第 2 章详解 `tiny`、`small`（含 Go 1.22 内联 `MallocHeader`）与 `large` 三条分配路径；第 3 章追踪 `mcache` → `mcentral`（Go 1.15 无锁 `spanSet`）→ `pageCache` → `mheap`（Go 1.14 五层基数树）的流转时序与 `sweepgen` 状态机；第 4 章用 Go 1.26.1 实测与 `calc/16.py` 算例对照 size class 浪费和 `runtime.MemStats`；第 5 章复盘 Kubernetes、Linux `MADV_FREE` 与 Datadog 公开事故及 span 钉死算例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **三级分层把热路径锁竞争压近于零**：TCMalloc 证明用线程本地缓存可将小对象 `malloc/free` 耗时从 `ptmalloc2` 的约 300 ns 压至约 50 ns [[1]](https://gperftools.github.io/gperftools/tcmalloc.html)。Go 将这一结构绑定到 GMP 的 P 上：每 P 私有 `mcache` 缓存 136 个 `spanClass`（68 类 × `scan`/`noscan`），用 64 位位图反码 `allocCache` 配合 `TrailingZeros64` 实现完全无锁的快路径 [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)[[14]](https://github.com/golang/go/blob/master/src/runtime/mcache.go)。
- **Go 1.14 与 Go 1.15 连续拆除了全局堆锁与中心锁瓶颈**：Kubernetes Kubemark-5000 压测暴露 Go 1.12 下 92% 的 span 分配落在前 50 档且单次持有 `mheap.lock` 均值达 4.0 µs [[12]](https://github.com/golang/proposal/blob/master/design/35112-scaling-the-page-allocator.md)[[23]](https://github.com/kubernetes/kubernetes/issues/75833)。Go 1.14 以 5 层基数树与每 P 64 页（512 KiB）`pageCache` 替代旧 treap，15 页以内的小对象 span 分配全部免 `mheap.lock` [[6]](https://go.dev/doc/go1.14)[[17]](https://github.com/golang/go/blob/master/src/runtime/mpagealloc.go)；Go 1.15 随即将 `mcentral` 互斥链表改造成按 `sweepgen` 轮转的双槽无锁 `partial`/`full` `spanSet` [[7]](https://go.dev/doc/go1.15)[[25]](https://github.com/golang/go/issues/37487)。
- **67 档 size class 与两条隐藏边界决定内部碎片**：67 个小对象档位把 128 B 以上对象的最坏内部加尾浪费封顶在 16.65%（class 45，4,864 B），但极小档仍有悬崖——33 B 对象进 48 B 槽浪费 31.5% [[21]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go)。Go 1.22 起超过 512 B 的含指针小对象在槽首内联 8 B `MallocHeader`（整体提速 1%–3%、降内存约 1%），使 513 B 含指针对象浪费跳至 12.3%、569 B 含指针对象跨入 640 B 档浪费达 16.7%；而 32,769 B 越过 32 KiB 门槛按 5 页（40,960 B）分配，直接浪费 20.0% [[9]](https://go.dev/doc/go1.22)[[22]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/malloc.go)。
- **全空才还页与 OS 归还策略主导 RSS 与活堆的背离**：Go 堆非压缩且对象不搬迁，一个 8 KiB `mspan` 只要还剩 1 个存活对象就留在 `mSpanInUse`；100 万个 33 B 对象随机淘汰 95% 后，99.98% 的 span 仍被钉死，`HeapInuse` 相对 `HeapAlloc` 放大 20.1 倍。OS 归还侧，Go 1.12 改用 `MADV_FREE` 引发容器 RSS 虚高，Go 1.16（`#42330`）结合异步清道夫将 Linux 默认值切回即时释放的 `MADV_DONTNEED` [[4]](https://go.dev/doc/go1.12)[[8]](https://go.dev/doc/go1.16)[[26]](https://github.com/golang/go/issues/42330)。
- **Go 1.24 到 Go 1.26 的演进聚焦零页提交细节与安全防护**：Datadog 在 Go 1.24 灰度中捕获到 `mallocgc` 重构丢失大对象零页跳过清零优化、致数百 Pod RSS 涨约 20% 的回归（Go 1.24.6 / 1.25 修复） [[27]](https://www.datadoghq.com/blog/engineering/go-memory-regression/)[[28]](https://github.com/golang/go/issues/72991)；Go 1.26 则在 64 位平台默认启用堆基址随机化，并将按大小特化的 `SizeSpecializedMalloc` 保留为可选项 `GOEXPERIMENT=sizespecializedmalloc` [[10]](https://go.dev/doc/go1.26)。

沿着本书「结构、时序、成本、演进」四个维度，本篇落在内存管理的供给与布局层：结构维度剖析 `mspan`、`mcache`、`mcentral`、`mheap`、`pageAlloc` 与 `spanSet` 的字段设计；时序维度追踪一次 `mallocgc` 穿透三层缓存与 `sweepgen` 生命周期流转；成本维度量化 67 档 size class 浪费、tiny 打包收益、span 钉死倍率与 `runtime.MemStats` 对账关系；演进维度把 Go 1.0 到 Go 1.26 的五代重构串成因果链（早期结构地图可对照两本公开源码解读书——截至 Go 1.14 的《Go 语言设计与实现》 [[29]](https://draven.co/golang/) 与持续更新至 Go 1.26 的《Go 语言底层原理剖析》 [[30]](https://golang.design/under-the-hood/)，本篇所有字段、常量与实验数据均回源至 Go 1.26.1 官方实现）。逃逸分析见 [GS-03](./03-escape-analysis.md)，并发标记与写屏障见 [GS-17](./17-gc-mark-barrier.md)，栈空间管理见 [GS-19](./19-stack-management.md)，`runtime/metrics` 与 `pprof` 指标体系见 [GS-20](./20-runtime-metrics-trace.md)。

![Go 分配器五代演进：从全局锁到无锁分层](assets/16-memory-allocator/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为什么 Go 不直接调 `malloc`、三层缓存和 `mspan` 长什么样 | TCMalloc 蓝本、136 `spanClass`、64 MiB `heapArena`、`mspan` 双位图 | `runtime/mheap.go`、`sizeclasses.go` |
| 第 2 章 | 小于 16 B、512 B、32 KiB 对象的分配快慢路径差在哪里 | `mallocgcTiny`、无 header/含 8 B header `small`、`mallocgcLarge` | `runtime/malloc.go`、`internal/runtime/gc/malloc.go` |
| 第 3 章 | 高核数并发分配如何避开全局锁、`mspan` 何时回收归还 | 无锁双槽 `spanSet`、per-P 512 KiB `pageCache`、5 层基数树、`sweepgen` | `runtime/mcentral.go`、`mpagealloc.go`、`mspanset.go` |
| 第 4 章 | 结构体多 1 B 浪费多少、`MemStats` 五个堆指标怎么对账 | 67 档浪费算术、Go 1.26.1 `ReadMemStats` 实测、`Sys - HeapReleased` | `calc/16.py`、`runtime.ReadMemStats` |
| 第 5 章 | 生产环境踩过哪些分配器锁竞争、RSS 虚高与碎片钉死坑 | Kubernetes `#75833`、`MADV_FREE` `#42330`、Datadog `#72991`、span 钉死算例 | `/proc/[pid]/smaps`、`pprof`、`GODEBUG` |
| 第 6 章 | 值班现场收到无泄漏 RSS 偏高或分配锁热点告警该怎么查 | 12 项量化核查与处置阈值 | `pprof`、`runtime/metrics`、`smaps` |

---

## 第 1 章 · 从 TCMalloc 到 Go 分级分配器：拓扑、`heapArena` 与 `mspan`

Go 运行时从诞生起就拒绝把堆分配交给操作系统的 `libc malloc`，而是自己向内核批量申请虚拟地址空间并自主切分。`runtime/malloc.go` 顶部注释直接给出了渊源：Go 分配器最初以 Google 的 TCMalloc（Thread-Caching Malloc）为蓝本，但经过十余年配合精确 GC 与 GMP 调度器的改造，两者早已在页管理、锁粒度与元数据布局上分道扬镳 [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)。

### 1.1 为什么借鉴 TCMalloc：打破单锁与多核迁移失衡

2005 年前后 Sanjay Ghemawat 与 Paul Menage 撰写 TCMalloc 设计文档时，直指 glibc 2.3 默认分配器 `ptmalloc2` 的两个痛点 [[1]](https://gperftools.github.io/gperftools/tcmalloc.html)：第一，小对象分配路径偏重，在 2.8 GHz Pentium 4 上 `ptmalloc2` 完成一对小对象 `malloc/free` 约需 300 ns，且为每个对象加 4 B 头部并按 8 B 向上取整（分配 $`N`$ 个 8 B 对象耗费 $`16N`$ 字节）；第二，`ptmalloc2` 靠 per-thread arena 缓解锁竞争，但内存归属于固定 arena 无法跨线程回流，生产者-消费者模式下会出现严重内存积压。

TCMalloc 给出的解法奠定了现代多线程分配器的通用范式 [[1]](https://gperftools.github.io/gperftools/tcmalloc.html)：

- **线程本地无锁快路径**：每个线程持有一份按 size class 组织的本地空闲链表，小对象分配无需加锁，同一硬件上 `malloc/free` 压至约 50 ns（快 6 倍）；
- **页内等长切片消除对象头**：整页只放同一 size class 的对象，省去逐对象头部，空间元数据开销降至约 1%（$`N`$ 个 8 B 对象约占 $`8N \times 1.01`$ 字节）；
- **三级回流体系**：线程本地缓存（Front-end）溢出时批量归还至中心空闲表（Middle-end），全空 span 再退回页堆（Back-end）供任意线程复用。现代 Google 独立开源版 TCMalloc 在 Linux 4.18+ 上进一步用 RSEQ（Restartable Sequences）将缓存从 per-thread 进化为默认 per-CPU [[2]](https://google.github.io/tcmalloc/overview.html)。

Go 拥有用户态 M:N 调度器 GMP（见 [GS-11](./11-gmp-scheduler.md)），天然比 C++ 更容易实现「每核缓存」：同一时刻每个逻辑处理器 P 最多只绑定一个正在运行 Go 代码的 OS 线程 M，因此 Go 直接把本地缓存 `mcache` 挂在 P 上而非 M 上 [[14]](https://github.com/golang/go/blob/master/src/runtime/mcache.go)。即便进程创建数十万 goroutine 或因阻塞 syscall 派生出上千个 M，活跃的 `mcache` 份数也严格等于 `GOMAXPROCS`，且在禁用抢占（`acquirem`）后访问当前 P 的 `mcache` 不需要任何锁或原子指令。

Go 1.26 的内存供给由此形成清晰的三层四级拓扑：

1. **`mcache`（每 P 私有，全无锁）**：保存 `tiny` 16 B 微小对象块指针以及长度为 `numSpanClasses = 136` 的 `alloc [136]*mspan` 数组，覆盖全部 67 档小对象（每档分 `scan` 与 `noscan`） [[14]](https://github.com/golang/go/blob/master/src/runtime/mcache.go)。
2. **`mcentral`（全局按 `spanClass` 分片，共 136 份，无锁 `spanSet`）**：收纳同一 `spanClass` 下所有未挂在 `mcache` 里、但仍含有存活对象的 `mspan`，再细分为 `partial [2]spanSet`（有空槽）与 `full [2]spanSet`（无空槽） [[15]](https://github.com/golang/go/blob/master/src/runtime/mcentral.go)。
3. **每 P `pageCache`（每 P 私有，64 页 = 512 KiB，无锁）**：Go 1.14 新增在 `mcentral` 与 `mheap` 之间的页级缓冲层，15 页以内的 span 申请直接从本地 64 位位图切页，彻底绕开全局堆锁 [[18]](https://github.com/golang/go/blob/master/src/runtime/mpagecache.go)。
4. **`mheap`（全局唯一，`mheap.lock` 保护）**：内嵌 `pageAlloc` 五层基数树管理全部空闲页与已归还 OS 页，不足时经 `sysAlloc` 按 64 MiB `heapArena` 向内核 `mmap` 申请虚拟地址空间 [[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)。

![三层缓存把绝大多数小对象挡在全局堆锁之外](assets/16-memory-allocator/fig-02.svg)

### 1.2 稀疏虚拟地址布局与 64 MiB `heapArena`

Go 1.10 及以前，运行时启动时需要向操作系统预留一整块连续虚拟地址空间来安放堆与全局指针位图，在 64 位平台上硬上限被锁死在 512 GiB，且容易与 cgo 共享库或 `-race` 检测器的地址布局冲突；Go 1.11 彻底推翻连续堆假设，改为按 `heapArena` 组织的稀疏堆布局（Sparse Heap Layout），一举解除 512 GiB 堆上限 [[3]](https://go.dev/doc/go1.11)。

在 Go 1.26 的 `runtime/malloc.go` 与 `runtime/mheap.go` 中，64 位 Linux 与 macOS 的虚拟内存几何如下（数值经 `calc/16.py` 复算） [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)：

- **堆地址空间**：`heapAddrBits = 48`，覆盖 $`2^{48} = 256\text{ TiB}`$ 虚拟地址空间（amd64 经 `arenaBaseOffset = 1<<47` 将规范符号扩展地址平移至无符号区间）。
- **单块 Arena 尺寸**：`heapArenaBytes = 64 MiB`（Windows 64 位及全部 32 位平台为 4 MiB，因为 Windows 会将保留映射计入进程提交额度；WebAssembly 为 512 KiB）。每个 64 MiB arena 恰好包含 $`64\text{ MiB} / 8\text{ KiB} = 8{,}192`$ 个运行时页。
- **两级索引表 `mheap_.arenas`**：类型为 `[1 << arenaL1Bits]*[1 << arenaL2Bits]*heapArena`。在 64 位 Linux/macOS 上 `L1 = 1`、`L2 = 4,194,304`（4M 个指针，占 32 MiB 虚拟空间，按需触页提交）；给定任意堆指针 `p`，运行时通过 `arenaIndex(p)` 一次整数除法加数组索引即可在 $`O(1)`$ 时间找到对应的 `*heapArena`，再查 `spans [pagesPerArena]*mspan` 定位所属 `mspan`。
- **Go 1.26 堆基址随机化**：Go 1.26 在 64 位平台启动时对堆基址高位与 `curArena.base` 执行随机化（`randomizeHeapBase`），提升内存安全防护而不改变 `arenaIndex` 的 $`O(1)`$ 查表路径 [[10]](https://go.dev/doc/go1.26)。

另外，分配器自身的元数据结构体（`mspan`、`mcache`、`arenaHint` 与各类 `special` 记录）绝不存放在被 GC 扫描的堆里，而是标有 `_ sys.NotInHeap`，由 `mheap` 内置的堆外定长自由链表分配器 `fixalloc`（按 `_FixAllocChunk = 16 KiB` 切块）单独管理 [[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)。

### 1.3 `mspan` 剖面、67 档 size class 与 `allocCache` 位图加速

`mspan` 是 Go 内存管理与垃圾回收共同的最小管理单元，代表一段地址连续的 8 KiB 运行时页（`pageSize = 8,192 B`，`PageShift = 13`，与操作系统 4 KiB 或 ARM64 16 KiB 物理页解耦） [[21]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go)。其核心字段定义在 `runtime/mheap.go` 中 [[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)：

```go
// runtime/mheap.go (Go 1.26.1 关键字段摘录)
type mspan struct {
    _                sys.NotInHeap
    startAddr        uintptr       // 首页起始地址，即 s.base()
    npages           uintptr       // 连续 8 KiB 页数（小对象 1..10 页）
    freeindex        uint16        // 下次扫描空槽的起始下标 [0, nelems]
    nelems           uint16        // 本 span 切出的总对象槽位数
    freeIndexForScan uint16        // 保守扫描可见的已初始化边界
    allocCache       uint64        // 从 freeindex 起的 64 位 allocBits 反码缓存
    allocBits        *gcBits       // 分配位图：1=已分配，0=空闲
    gcmarkBits       *gcBits       // 标记位图：清扫时直接接替成为下轮 allocBits
    sweepgen         uint32        // 清扫代次，驱动状态流转
    allocCount       uint16        // 已分配对象槽位计数
    spanclass        spanClass     // 高 7 位 sizeclass (0..67)，低 1 位 noscan
    state            mSpanStateBox // mSpanDead / mSpanInUse / mSpanManual
    needzero         uint8         // 1 表示空闲槽需在分配前清零
    elemsize         uintptr       // 单个对象槽位字节数
    largeType        *_type        // 大对象（class 0）的 GC 类型指针
}
```

Go 1.26 将 1 B 到 32,768 B（32 KiB）的小对象划分为 67 个档位（`NumSizeClasses = 68`，class 0 保留给大对象），再加上 `scan`/`noscan` 最低位编码 `makeSpanClass(sizeclass, noscan)`，形成 136 个 `spanClass` [[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)[[21]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go)。`noscan` span 仅存放不含任何指针的对象（如 `[]byte`、`int` 数组、纯数值结构体），GC 标记阶段遇到指向 `noscan` span 的指针时只需置位标记位，直接跳过内部扫描（详见 [GS-17](./17-gc-mark-barrier.md)）。

为何 `mspan` 抛弃了 TCMalloc 的对象内嵌空闲链表（freelist），改用位图 `allocBits` 与 64 位反码缓存 `allocCache`？原因有二：其一，向空闲对象首字节写链表指针会弄脏尚未写入的缓存行、破坏按需清零（`needzero`）；其二，位图天然与 GC 标记位图 `gcmarkBits` 同构——清扫时无需逐个把死亡对象穿回链表，只需令 `s.allocBits = s.gcmarkBits` 并换一块清零的新 `gcmarkBits`，就把整页回收变成一次指针交换 [[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)。

分配时查找下一个空槽的快路径 `nextFreeFast`（`runtime/malloc.go`）只有十余行 [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)：

```go
// runtime/malloc.go (Go 1.26.1)
func nextFreeFast(s *mspan) gclinkptr {
    theBit := sys.TrailingZeros64(s.allocCache) // 统计最低位连续 0，直接命中空槽
    if theBit < 64 {
        result := s.freeindex + uint16(theBit)
        if result < s.nelems {
            freeidx := result + 1
            if freeidx%64 == 0 && freeidx != s.nelems {
                return 0 // 耗尽当前 64 位窗口，转慢路径刷新 allocCache
            }
            s.allocCache >>= uint(theBit + 1)
            s.freeindex = freeidx
            s.allocCount++
            return gclinkptr(uintptr(result)*s.elemsize + s.base())
        }
    }
    return 0
}
```

因为 `allocCache` 存的是 `allocBits` 的按位反码（1 代表空闲、0 代表已占用），硬件单指令 `TZCNT` / `BSF`（`sys.TrailingZeros64`）一拍就能定位最近的空闲槽位下标，完全省去循环扫描。以 class 5（48 B 槽、1 页 8,192 B）为例，单页切出 170 个 48 B 槽位，末尾剩余 $`8{,}192 - 170 \times 48 = 32\text{ B}`$ 尾浪费；一个 33 B 对象落入该槽时，槽内浪费 15 B，再均摊 $`32 / 170 = 0.19\text{ B}`$ 尾浪费，等效占用 48.2 B，综合浪费率达 31.5%（`calc/16.py` 复算） [[21]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go)。

![单页 mspan 按 size class 切片并配双位图管理](assets/16-memory-allocator/fig-03.svg)

---

## 第 2 章 · tiny、small 与 large 三条分配路径与 Go 1.22+ 内联元数据

业务代码里的 `new(T)`、`&T{}`、`make([]T, n)` 一旦经逃逸分析判定逃逸到堆（见 [GS-03](./03-escape-analysis.md)），最终都会收敛到 `runtime.mallocgc(size, typ, needzero)` [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)。在 Go 1.26.1 中，零字节对象（`struct{}`、`[0]int`）在入口第一行直接返回全局变量 `&zerobase`（零分配）；其余请求按大小与是否含指针切入四条独立函数路径：`mallocgcTiny`、`mallocgcSmallNoscan`、`mallocgcSmallScanNoHeader` / `mallocgcSmallScanHeader` 与 `mallocgcLarge`。

### 2.1 Tiny 分配器：把小于 16 B 的无指针对象挤进同一块

短字符串、逃逸的 `int32`/`bool`/小字面量若每个都独占一个 8 B 或 16 B 槽位，不仅堆浪费高，还会成倍推高 `mallocgc` 与位图查询频次。当请求满足 `0 < size < 16`（`maxTinySize = 16`）、对象无指针（`typ == nil || !typ.Pointers()`）且未处于 `runtime/secret` 模式时，`mallocgc` 进入 `mallocgcTiny` [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)。

每个 P 的 `mcache` 持有三个专用字段：`tiny`（当前 16 B 合并块首地址，出自 `tinySpanClass = 2<<1 | 1 = 5`，即 class 2 的 16 B noscan span）、`tinyoffset`（块内已用偏移）与 `tinyAllocs`（合并次数统计） [[14]](https://github.com/golang/go/blob/master/src/runtime/mcache.go)。每次申请先按对象大小做保守对齐：

- 大小是 8 的倍数：向上对齐到 8 B 边界；
- 大小是 4 的倍数：向上对齐到 4 B 边界（32 位平台 12 B 对象保守对齐到 8 B，规避 64 位原子访问故障）；
- 大小是 2 的倍数：向上对齐到 2 B 边界；
- 奇数大小（1、3、5 等）：1 B 对齐，紧贴上一个对象尾端写入。

只要 `off + size <= 16` 且当前块有效，直接返回 `c.tiny + off` 并推进 `tinyoffset`，全程既不查 `allocCache` 也不递增 `s.allocCount`。若装不下，则从 `tinySpanClass` 申请一块新的 16 B 槽并固定写零（`(*[2]uint64)(x)[0] = 0; [1] = 0`），仅当新对象比旧块已用偏移更小（即新块剩余空间更多）时才替换 `c.tiny`。

用 `calc/16.py` 模拟四种典型微小对象分配序列：

| 分配序列 | 净请求字节 | Tiny 块数与占用 | 不走 Tiny 常规占用 | Tiny 节省比例 | 块内落点（块号, 偏移, 字节） |
|---|---|---|---|---|---|
| 4 × `int32` (4 B) | 16 B | 1 块（16 B） | 32 B（4 × 8 B） | 50.0% | `(1,0,4), (1,4,4), (1,8,4), (1,12,4)` |
| 16 × `bool` (1 B) | 16 B | 1 块（16 B） | 128 B（16 × 8 B） | 87.5% | 连续填满偏移 0..15 |
| 降序 `(8, 4, 2, 1, 1 B)` | 16 B | 1 块（16 B） | 40 B（5 × 8 B） | 60.0% | `(1,0,8), (1,8,4), (1,12,2), (1,14,1), (1,15,1)` |
| 乱序 `(1, 8, 4, 2 B)` | 15 B | 2 块（32 B） | 32 B（4 × 8 B） | 0.0% | `(1,0,1), (1,8,8), (2,0,4), (2,4,2)` |

源码注释记录了两项实证权衡 [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)：第一，在 JSON 基准测试上，tiny 分配器可减少约 12% 的分配次数并缩小约 20% 的堆体积；第二，之所以把 `maxTinySize` 定为 16 B 而非 32 B，是因为同块内子对象共享同一个 GC 标记位，只要其中哪怕 1 个字节仍存活，整块 16 B 都无法回收——16 B 块的最坏留存浪费上限是 2 倍（若改 32 B 虽合并机会更多，但最坏留存浪费会放大到 4 倍）。同样出于边界检测需要，开启 `-race` 时会禁用多对象合并并把 tiny 对象右对齐贴至块尾，便于 `checkptr` 捕获越界指针运算。

![tiny 分配器把小于 16 B 的无指针对象挤进同一槽](assets/16-memory-allocator/fig-04.svg)

### 2.2 Small 路径与 Go 1.22 内联 `MallocHeader` 分水岭

对 `size <= 32,760 B`（`maxSmallSize - gc.MallocHeaderSize`）的对象，运行时按两张静态查表数组在 $`O(1)`$ 时间把字节数映射为 1..67 的 `sizeclass` [[21]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go)：

- 当计算后尺寸 `<= 1,016 B`（`SmallSizeMax - 8`）：查 `SizeToSizeClass8[divRoundUp(size, 8)]`（步长 8 B，129 项）；
- 当计算后尺寸 `> 1,016 B`：查 `SizeToSizeClass128[divRoundUp(size - 1024, 128)]`（步长 128 B，249 项）。

随后路径按是否含指针与 512 B 边界拆成三条：

1. **无指针小对象（`mallocgcSmallNoscan`）**：`makeSpanClass(sizeclass, true)`，直取 `c.alloc[spc]` 跑 `nextFreeFast`，仅在 `needzero && span.needzero != 0` 时调用 `memclrNoHeapPointers` 清零，不写任何 GC 指针位图。
2. **含指针且 `<= 512 B`（`mallocgcSmallScanNoHeader`）**：512 B 是 `internal/runtime/gc/malloc.go` 中 `MinSizeForMallocHeader = PtrSize * PtrBits = 8 × 64 = 512` 的精确阈值（不含 512 B 本身） [[22]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/malloc.go)。这类对象的 GC 指针位图直接存放在所属 8 KiB `mspan` 末尾（64 位下每页固定占 128 B），不向对象本身追加头部；其中 64 位 class 1（8 B）全字即指针，连 `heapSetTypeNoHeader` 写位图都可省去。
3. **含指针且 `512 B < size <= 32,760 B`（`mallocgcSmallScanHeader`，Go 1.22 引入）**：Go 1.22 之前，全堆所有对象的指针位图都存在 `heapArena` 独立的位图区，每次扫描大跨度对象都要跨页访问远程位图、造成严重的 CPU cache miss。Go 1.22 改为把 `MallocHeaderSize = 8 B`（存放 `*_type` 指针）直接塞进对象槽位前 8 字节，返回给调用方的指针向后偏移 8 B（`x = add(x, 8)`） [[9]](https://go.dev/doc/go1.22)[[22]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/malloc.go)。为何分界线卡在 512 B？源码注释给出了精确平衡点：64 位下 span 末尾位图固定占 128 B，而在 512 B 档位上，$`(8{,}192 / 512) \times 8\text{ B} = 128\text{ B}`$，超过 512 B 后每对象 8 B 头部的总开销便严格低于 span 末尾位图。

Go 1.22 发布说明实测这项改造为程序带来 1%–3% 的 CPU 性能提升并降低约 1% 内存开销，但也带来两个常被忽略的副作用：部分大于 512 B 的含指针对象因加上 8 B 头部而跃升一档 size class（如 569 B 含指针对象从 576 B 档跳至 640 B 档），且原先 16 B 对齐的槽位地址加 8 B 后变为 8 B 对齐 [[9]](https://go.dev/doc/go1.22)。

另外，Go 1.26 源码里已落地按 size class 查表派发特化函数的框架 `sizeSpecializedMallocEnabled`（`mallocNoScanTable` / `mallocScanTable`），但 Go 1.26 正式版默认关闭该实验开关（需显式 `GOEXPERIMENT=sizespecializedmalloc` 启用），以继续打磨二进制体积与指令缓存权衡 [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)。

### 2.3 Large 路径：直达 `mheap`、可抢占分块清零与并发安全

超过 `32,760 B`（`maxSmallSize - gc.MallocHeaderSize`）的分配全部进入 `mallocgcLarge`，绕过 `mcache.alloc` 与 `mcentral`，由 `c.allocLarge` 向上按 8 KiB 页数取整直接向 `mheap.alloc(npages, makeSpanClass(0, noscan))` 申请专属 `mspan`（`nelems = 1`）；大对象的类型元数据不占用对象前 8 字节，而是挂在 `mspan.largeType` 字段上 [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)[[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)。

由于大对象可能高达数十乃至数百 MiB，在 `mp.mallocing = 1`（不可抢占状态）下直接清零整块内存会长时间卡住 STW 安全点汇聚。因此 `mallocgcLarge` 采用两段式发布协议：

1. 先将 `span.largeType = nil` 并执行 `publicationBarrier()`（弱序架构如 ARM64 上的写内存屏障），确保 GC 扫描器暂不解析内部指针，随后释放 `mp` 允许抢占；
2. 仅当 `needzero && span.needzero != 0` 时调用 `memclrNoHeapPointersChunked` 分块清零（中间可响应异步抢占），若是 OS 刚映射的新零页则 `span.needzero == 0` 直接跳过清零避免提前触发缺页；
3. 清零完毕后再短暂 `acquirem()` 写入 `largeType` 并再次执行 `publicationBarrier()` 发布。第 5 章的 Datadog Go 1.24 事故正是源于重构时意外破坏了第 2 步对 `needzero` 的跳过逻辑 [[27]](https://www.datadoghq.com/blog/engineering/go-memory-regression/)。

另外，在全部三条路径中，若处于并发标记期（`writeBarrier.enabled == true`），新对象都会在返回前执行 `gcmarknewobject` 直接标黑（allocate black），并在分配前后扣除/补齐 Mark Assist 信用差额 `elemsize - size`（含内部碎片字节，详见 [GS-17](./17-gc-mark-barrier.md)）。

![tiny、small 与 large 三条分配路径在锁与元数据上分化](assets/16-memory-allocator/fig-05.svg)

---

## 第 3 章 · 穿透三层缓存：无锁 `spanSet`、五层基数树与 `sweepgen` 状态机

当 `mcache` 里当前 `spanClass` 的 `mspan` 最后一个空槽被用完（`nextFreeFast` 返回 0 且 `freeIndex == nelems`），分配器才离开快路径，经 `mcache.refill` 向下穿透 `mcentral`、`pageCache` 乃至 `mheap` [[14]](https://github.com/golang/go/blob/master/src/runtime/mcache.go)。Go 1.14 与 Go 1.15 对这三层的连续改造，是 Go 能在 64 核以上服务器稳定扩展的关键转折。

### 3.1 穿透时序：`mcache.refill` → `mcentral.cacheSpan` → `pageCache` → `mheap`

一次冷路径补槽按以下四步逐级下探，只要任意一层命中即立刻返回：

1. **换出旧 span 并结算统计（`mcache.refill`）**：把已填满的旧 `mspan` 交给 `mcentral.uncacheSpan`（塞进 `fullSwept`），用 `s.allocCount - s.allocCountBeforeCache` 一次性批量刷入分片统计 `memstats.heapStats` 与 `gcController.totalAlloc`，避免每次小对象分配都去抢全局原子计数器 [[14]](https://github.com/golang/go/blob/master/src/runtime/mcache.go)。
2. **向 `mcentral` 索取新 span（`mcentral.cacheSpan`）**：先按比例清扫债务调用 `deductSweepCredit`，随后按三个优先级在无锁 `spanSet` 中查找 [[15]](https://github.com/golang/go/blob/master/src/runtime/mcentral.go)：
   - 首先直接 `pop` `partialSwept(sg)`——若命中则立刻返回，零清扫、零堆锁；
   - 否则持 `sweepLocker` 最多消费 `spanBudget = 100` 个未清扫 span：先弹 `partialUnswept(sg)` 原地清扫（立即可用），再弹 `fullUnswept(sg)` 清扫看是否腾出空槽（仍满则转入 `fullSwept`）。之所以把预算卡在 100，是因为源码注释测算该上限将单次分配的最坏清扫延迟封顶，并把因此多申请新 span 的空间开销控制在 1% 以内。
3. **无现成 span 时调用 `mcentral.grow` → `mheap.allocSpan`**：若 `npages < 16`（`pageCachePages / 4`，128 KiB），先查当前 P 的 64 页（512 KiB）`pageCache` 位图；若位图足够连续空闲页，免 `mheap.lock` 直接分配并尝试从本地缓存取 `*mspan` 壳；只有 `pageCache` 为空时才短暂加 `mheap.lock` 一次性切走一整块对齐的 64 页补满 `pageCache` [[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)[[18]](https://github.com/golang/go/blob/master/src/runtime/mpagecache.go)。全 67 档小对象中最大 span 也只需 `MaxSizeClassNPages = 10` 页（class 65，80 KiB），全部落在 15 页快路径内。
4. **缺页时锁 `mheap.lock` 查 5 层基数树并按需 `mheap.grow`**：`h.pages.alloc(npages)` 按地址有序首适应（address-ordered first-fit）检索空闲页；若空闲页不足，调用 `mheap.grow` 按 4 MiB chunk（`pallocChunkPages = 512` 页）对齐向当前 64 MiB `curArena` 切分，耗尽后再由 `sysAlloc` 向内核 `mmap` 申请至少 64 MiB 新 arena [[17]](https://github.com/golang/go/blob/master/src/runtime/mpagealloc.go)。

![一次分配穿透三层缓存，缺页扩容才碰全局锁](assets/16-memory-allocator/fig-06.svg)

### 3.2 Go 1.15 无锁 `spanSet` 与 `sweepgen` 驱动的 `mspan` 状态机

Go 1.14 之前，每个 `mcentral` 由一把独立互斥锁保护两条双向链表（`nonempty` 与 `empty`），在高核数并发申请同一热门 size class 时锁竞争显著；加之清扫线程与分配线程竞争同一把锁，最坏分配延迟波动剧烈 [[7]](https://go.dev/doc/go1.15)。Go 1.15（`#37487` / CL 221182）彻底废除 `mcentral` 互斥锁与双向链表，改为四套无锁环形集合 `partial [2]spanSet` 与 `full [2]spanSet` [[15]](https://github.com/golang/go/blob/master/src/runtime/mcentral.go)[[25]](https://github.com/golang/go/issues/37487)。

`spanSet` 是一个两级堆外结构（`runtime/mspanset.go`） [[19]](https://github.com/golang/go/blob/master/src/runtime/mspanset.go)：

- 顶层是可翻倍扩容的指针数组 `spine`（初始容量 `spanSetInitSpineCap = 256`），每个槽位指向一块定长 `spanSetBlock`（含 `spanSetBlockEntries = 512` 个原子 `*mspan` 指针，占 4 KiB）；
- 初始脊柱可索引 $`256 \times 512 = 131{,}072`$ 个 span（按最小 8 KiB 计覆盖 1.0 GiB 堆），常规 `push` / `pop` 仅原子递增合并在单个 64 位整数里的 32 位 `head`/`tail` 游标（`atomicHeadTailIndex`，最高支持 $`2^{32}`$ 次 push，按最小 8 KiB span 计覆盖 32.0 TiB 堆），仅在扩容新增 block 时短暂获取 `spineLock`。

双槽 `[2]` 与 `mspan.sweepgen` 配合构成一套严密的状态机 [[15]](https://github.com/golang/go/blob/master/src/runtime/mcentral.go)[[16]](https://github.com/golang/go/blob/master/src/runtime/mheap.go)：每开始一轮新 GC，运行时在 STW 中将全局 `sg = mheap_.sweepgen` 加 2（恒为偶数），于是：

- 已清扫集合位于索引 `sg/2 % 2`，未清扫集合位于索引 `1 - sg/2 % 2`——两套列表在新一轮 GC 启动瞬间 $`O(1)`$ 互换身份，无需搬迁任何指针；
- 单个 `mspan` 的 `sweepgen` 取值精准刻画 5 种状态：
  - `sg - 2`：待清扫（Unswept）；
  - `sg - 1`：正被某个 worker 或分配线程通过原子 CAS 占坑清扫中（防止并发重复清扫）；
  - `sg`：已清扫完毕，静置在 `partialSwept` 或 `fullSwept` 中；
  - `sg + 1`：在上一轮 GC 清扫前已被缓存在某 P 的 `mcache` 中，换出时需先补扫；
  - `sg + 3`：本轮已清扫并正被当前 P 的 `mcache` 独占分配。

清扫逻辑（`runtime/mgcsweep.go`）在交换 `allocBits = gcmarkBits` 后统计存活槽位数 `nalloc = s.countAlloc()`：只要 `nalloc > 0`，该 span 仍留在该 `sizeclass` 对应的 `partialSwept`（或 `fullSwept`）里，页无法还给 `mheap`；只有当 `nalloc == 0`（整页彻底清空）时，`mspan` 才转为 `mSpanDead` 并经 `mheap_.freeSpan` 将页退回 `pageAlloc` 空闲位图。这条「全空才还页」不变量，正是高碎片场景下 `HeapInuse` 居高不下的根源。

![mspan 经 sweepgen 驱动在缓存、半满与空闲间流转](assets/16-memory-allocator/fig-07.svg)

### 3.3 Go 1.14 五层基数树 `pageAlloc` 与异步清道夫（Scavenger）

在 Go 1.13 及以前，`mheap` 用树堆（treap）按空闲段大小组织空闲 span，每次分配或释放都要在 `mheap.lock` 内做树旋转与相邻段合并 [[24]](https://github.com/golang/go/issues/28479)。Go 1.14 落地 Proposal #35112，将页分配器彻底重构为位图加五层隐式 8 叉基数树（`runtime/mpagealloc.go`、`mpagealloc_64bit.go`） [[6]](https://go.dev/doc/go1.14)[[12]](https://github.com/golang/proposal/blob/master/design/35112-scaling-the-page-allocator.md)[[17]](https://github.com/golang/go/blob/master/src/runtime/mpagealloc.go)：

- **底层叶子分片（Chunk）**：按每块 `pallocChunkPages = 512` 页（4 MiB）把 48 位堆地址空间切片，每块含两张 512-bit 位图——`pallocBits`（1=在用，0=空闲）与 `scavenged`（1=已归还 OS）；
- **五层 64 位摘要树（Summary Radix Tree）**：每条 64 位 `pallocSum` 紧缩打包三个 21 位无符号数——区间起始连续空页数 `start`、区间最大连续空页数 `max`、区间末尾连续空页数 `end`（共 63 位）。64 位平台上 5 层覆盖粒度逐级乘 8（经 `calc/16.py` 复算）：
  - L4（叶层）：每项管 4 MiB（512 页）；
  - L3：每项管 32 MiB；
  - L2：每项管 256 MiB；
  - L1：每项管 2 GiB；
  - L0（根层）：每项管 16 GiB，共 16,384 项（仅 128 KiB）即可索引整个 256 TiB 虚拟地址空间。
- **单行缓存对齐**：每层下探只扫 $`2^3 = 8`$ 个子摘要，$`8 \times 8\text{ B} = 64\text{ B}`$ 恰好塞满单条 CPU L1 cache line，配合 `searchAddr` 游标与地址有序首适应策略，查找与释放都降为常数级位运算。

向操作系统归还物理页的清道夫（Scavenger）同样历经三代演进：

1. **Go 1.11 及以前（定时粗放清扫）**：`sysmon` 每 2.5 分钟遍历堆，仅归还连续空闲超过 5 分钟的 span，流量洪峰退去后容器内存长时间居高不下 [[11]](https://github.com/golang/proposal/blob/master/design/30333-smarter-scavenging.md)。
2. **Go 1.12–1.14（`MADV_FREE` 与异步清道夫）**：Go 1.12 在 Linux 上默认切为 `MADV_FREE`（懒归还） [[4]](https://go.dev/doc/go1.12)；Go 1.13/1.14 落地 Proposal #30333，改为后台按分配速率异步归还、优先从最高虚拟地址向下归还（配合低地址首适应分配，形成「低地址常驻、高地址收缩」的冷热分离） [[5]](https://go.dev/doc/go1.13)[[11]](https://github.com/golang/proposal/blob/master/design/30333-smarter-scavenging.md)。
3. **Go 1.16 至今（回归 `MADV_DONTNEED`）**：由于异步清道夫已把归还开销摊平，而 `MADV_FREE` 导致 `top`/容器监控看到虚高 RSS 并干扰编排驱逐，Go 1.16（`#42330`）将 Linux 默认策略切回即时扣减 RSS 的 `MADV_DONTNEED`，仅在显式配置 `GODEBUG=madvdontneed=0` 时回退旧行为 [[8]](https://go.dev/doc/go1.16)[[26]](https://github.com/golang/go/issues/42330)。叠加 Go 1.19 的 `GOMEMLIMIT` 后，`allocSpan` 在逼近软上限时还会触发同步 scavenge assist 立刻归还物理页。

---

## 第 4 章 · 成本算术：Size Class 浪费、Go 1.26 实测与 `MemStats` 对账

理解分配器的落地价值，体现在能用算术预判一次结构体改动会吃掉多少额外内存，以及能把 `runtime.MemStats`（或 `runtime/metrics`）里的多组指标与操作系统 RSS 严丝合缝地对上。

![对象尺寸与指针属性决定落入哪条分配与锁路径](assets/16-memory-allocator/fig-08.svg)

### 4.1 67 档 Size Class 浪费模型与三条尺寸悬崖

对任意分配请求 $`r`$，在 Go 1.26 中它的真实堆占用包含三部分：向上取整到档位槽宽 $`S_c`$ 的槽内浪费、含指针且 $`r > 512\text{ B}`$ 时追加的 8 B `MallocHeader`、以及单页/多页 `mspan` 末尾除不尽的尾浪费 $`T_c = P_c \cdot 8{,}192 - N_c \cdot S_c`$。等效单对象占用与综合浪费率公式为（见 `calc/16.py`）：

$$
E(r) = \frac{P_c \cdot 8{,}192}{N_c}, \qquad \text{Waste}(r) = \frac{E(r) - r}{E(r)} \times 100\%
$$

遍历 `internal/runtime/gc/sizeclasses.go` 全部 67 个小对象档位（`calc/16.py` 复算） [[21]](https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go)：

- 128 B 及以上所有档位的最坏浪费被严格压在 16.65% 以下（极值在 class 45：4,864 B 槽、3 页 5 槽、尾浪费 256 B）；64 B 及以上档位最坏浪费为 23.44%（class 6，64 B）；
- 极小档位步长相对较粗：class 1（8 B）装 1 B 对象时最坏浪费 87.50%（由 `tiny` 打包化解无指针场景），class 5（48 B）装 33 B 对象时最坏浪费 31.52%；
- 最大小对象档 class 67（32,768 B，4 页 1 槽）最坏浪费为 12.50%。

下表用 `calc/16.py` 列出 14 个最具代表性的对象尺寸，清晰暴露三条线上高频踩坑的尺寸悬崖：

| 请求大小与类型 | 分配路径 | 档位 | 槽位大小 | Span 页数 | 每 Span 槽数 | 尾浪费 | 等效占字节 | 综合浪费率 |
|---|---|---|---|---|---|---|---|---|
| 9 B（`noscan`） | `tiny`（单放时 class 2） | 2 | 16 B | 1 | 512 | 0 B | 16.0 B | 43.8% |
| 17 B（`noscan`） | `small-noscan` | 3 | 24 B | 1 | 341 | 8 B | 24.0 B | 29.2% |
| 33 B（`noscan`） | `small-noscan` | 5 | 48 B | 1 | 170 | 32 B | 48.2 B | 31.5% |
| 65 B（`noscan`） | `small-noscan` | 7 | 80 B | 1 | 102 | 32 B | 80.3 B | 19.1% |
| 257 B（`noscan`） | `small-noscan` | 19 | 288 B | 1 | 28 | 128 B | 292.6 B | 12.2% |
| 512 B（`scan`，无 header，含页尾元数据） | `small-scan-noheader` | 26 | 512 B | 1 | 15 | 256 B（另有 256 B 元数据） | 546.1 B | 6.3% |
| 513 B（`scan`，+8 B header） | `small-scan-header` | 27 | 576 B | 1 | 14 | 128 B | 585.1 B | 12.3% |
| 520 B（`noscan`） | `small-noscan` | 27 | 576 B | 1 | 14 | 128 B | 585.1 B | 11.1% |
| 569 B（`scan`，+8 B 跨档） | `small-scan-header` | 28 | 640 B | 1 | 12 | 512 B | 682.7 B | 16.7% |
| 1,025 B（`noscan`） | `small-noscan` | 33 | 1,152 B | 1 | 7 | 128 B | 1,170.3 B | 12.4% |
| 8,193 B（`noscan`） | `small-noscan` | 52 | 9,472 B | 7 | 6 | 512 B | 9,557.3 B | 14.3% |
| 32,760 B（`noscan`，小对象上限） | `small-noscan` | 67 | 32,768 B | 4 | 1 | 0 B | 32,768.0 B | 0.0% |
| 32,761 B（大对象门槛，4 页） | `large` | 0 | 32,768 B | 4 | 1 | 0 B | 32,768.0 B | 0.0% |
| 32,769 B（大对象跨页悬崖，5 页） | `large` | 0 | 40,960 B | 5 | 1 | 0 B | 40,960.0 B | 20.0% |

三条悬崖一目了然：第一，32 B → 33 B 直接越过 class 4（32 B）跳进 class 5（48 B），单对象多花 15 B、浪费升至 31.5%；第二，Go 1.22+ 对含指针对象以 512 B 为界追加 8 B 头部，令 512 B（计入页尾元数据 15 槽，浪费 6.3%）→ 513 B 浪费跳到 12.3%，而 569 B 含指针对象经 $`569 + 8 = 577 > 576`$ 被迫跨进 640 B 档（尾浪费 512 B），等效占 682.7 B（浪费 16.7%）；第三，32,768 B → 32,769 B 跨出 4 页边界，大对象按 8 KiB 整页取整到 5 页（40,960 B），白白丢掉 8,191 B（20.0%）。高基数缓存结构体调整字段顺序去掉对齐空洞、把体积压回 32 B / 64 B / 512 B / 32 KiB 整数边界，往往零改动逻辑就能省下 15%–30% 堆内存。

### 4.2 Go 1.26.1 实测：`runtime.MemStats` 对照与 Span 钉死验证

为直观验证 `runtime.MemStats` 各字段的真实口径，在 Go 1.26.1（64 位 `darwin/arm64`）上运行三阶段探针程序：先记录基线 `m0`；随后在堆上分配 10,000 个 33 B 对象（class 5 = 48 B）、10,000 个 520 B 对象（class 27 = 576 B）与 200 个 33,000 B 大对象（5 页 = 40,960 B）并做一次 `runtime.GC()` 读 `m1`；最后释放全部 200 个大对象、并隔位释放一半（5,000 个）33 B 对象，再 `runtime.GC()` 读 `m2`。真实输出如下：

```text
Go=go1.26.1 PtrSize=8
m0: HeapAlloc=265040 HeapInuse=532480 HeapIdle=3268608 HeapReleased=3178496 HeapSys=3801088 MSpanInuse=34400 MCacheInuse=32144
m1: HeapAlloc=14866424 HeapInuse=15228928 HeapIdle=1122304 HeapReleased=1056768 HeapSys=16351232 MSpanInuse=198240 MCacheInuse=32144
m1-m0: dHeapAlloc=14601384 dHeapInuse=14696448 gap(m1)=362504
BySize[48]: Mallocs=10031 Frees=1 Live=10030
BySize[576]: Mallocs=10000 Frees=0 Live=10000
m2: HeapAlloc=6436960 HeapInuse=7045120 HeapIdle=9306112 HeapReleased=1007616 HeapSys=16351232 gap(m2)=608160
m1->m2: dHeapAlloc=-8429464 dHeapInuse=-8183808 dHeapIdle=8183808
```

用 `calc/16.py` 与这段实测逐项对账，五个核心不变量立刻现形 [[20]](https://github.com/golang/go/blob/master/src/runtime/mstats.go)：

1. **`HeapAlloc` 记的是「档位槽字节」而非净载荷**：三类对象净载荷仅 12,130,000 B（11.57 MiB），但按档位取整后占 $`480{,}000 + 5{,}760{,}000 + 8{,}192{,}000 = 14{,}432{,}000\text{ B}`$（加三个切片头数组约 161.6 KiB ≈ 14,593,600 B），与实测 `dHeapAlloc = 14,601,384 B` 精确吻合。因此 `HeapAlloc` 本身已经把槽内取整浪费算了进去。
2. **`HeapSys == HeapInuse + HeapIdle` 恒成立**：`m1` 处 $`15{,}228{,}928 + 1{,}122{,}304 = 16{,}351{,}232\text{ B}`$，`m2` 处 $`7{,}045{,}120 + 9{,}306{,}112 = 16{,}351{,}232\text{ B}`$，字节级零误差。
3. **大对象释放立还 `mheap`，小对象隔位删除钉死整页**：`m1 -> m2` 理论释放字节为大对象 8,192,000 B 加 5,000 个 48 B 槽 240,000 B = 8,432,000 B，实测 `dHeapAlloc = -8,429,464 B`；但 `dHeapInuse` 仅下降 8,183,808 B（同步转入 `dHeapIdle = +8,183,808 B`），恰好只有 200 个大对象 span 退回 `mheap`，而隔位删掉一半的 59 个 48 B span 因每页仍残存 85 个活对象，一页也未能归还，`HeapInuse - HeapAlloc` 瞬间从 362,504 B 跳升至 608,160 B（净增 245,656 B，直接暴露了那 240,000 B 无法跨档复用的空洞） [[20]](https://github.com/golang/go/blob/master/src/runtime/mstats.go)。
4. **`BySize` 只覆盖前 60 档**：`MemStats.BySize` 固定为 61 项（索引 0..60，对应到 18,432 B），因此 `BySize[48]`（Live=10,030）与 `BySize[576]`（Live=10,000）精确命中实验对象，而大对象与 61..67 档不在此数组中统计 [[20]](https://github.com/golang/go/blob/master/src/runtime/mstats.go)。
5. **从 `MemStats` 到容器物理 RSS 的换算公式**：Go 运行时实际持有、尚未通过 `madvise` 归还给内核的物理内存估算为：

$$
\text{GoPhysical} \approx \text{Sys} - \text{HeapReleased}
$$

若操作系统报告的进程 RSS 显著大于 `Sys - HeapReleased`，常见差值来源包括 cgo / `mmap` 堆外内存、Linux 尚未回收的 `MADV_FREE` 懒归还页、内核透明大页（THP）合并导致的粗粒度回收滞后，或 Go 1.24 回归案例中「被误触页提前提交的虚拟保留区」（详见 [GS-20](./20-runtime-metrics-trace.md) 与 [SRE-System · 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)）。另需注意，`runtime.ReadMemStats` 会短暂触发 STW（Go 1.9 后通常低于 0.1 ms），线上高频采集首选无 STW 的 `runtime/metrics`（Go 1.16 引入） [[8]](https://go.dev/doc/go1.16)。

---

## 第 5 章 · 典型故障与公开事故：锁竞争坍塌、RSS 虚高与零页误提交

分配器缺陷很少表现为直接 panic，线上往往伪装成「没有死锁却掉吞吐」或「没有内存泄漏却触及容器 OOM」。以下三起公开事故与一起机制算例，分别对应 `mheap.lock`、`MADV_FREE`、大对象 `needzero` 与 `mspan` 钉死四个核心失效面。

![三起公开事故暴露锁竞争、懒归还与零页提交盲区](assets/16-memory-allocator/fig-09.svg)

### 【公开事故】Kubernetes Kubemark-5000：升级 Go 1.12 后 `mheap.lock` 锁竞争拖慢 API 延迟

2019 年 3 月，Kubernetes SIG Scalability 在 `kubernetes/kubernetes#75833` 报告：集群压测工具升级至 Go 1.12 后，Kubemark-5000 规模下非 watch API 请求延迟显著回归 [[23]](https://github.com/kubernetes/kubernetes/issues/75833)。同一时期 Go 运行时团队也在 `golang/go#28479` 中观测到，随着 `GOMAXPROCS` 拉高，空闲 span 释放与分配在 `mheap.lock` 上出现剧烈锁争用 [[24]](https://github.com/golang/go/issues/28479)。

Michael Knyszek 与 Austin Clements 在 Proposal #35112 中公开了来自 Kubernetes 12 小时压测（Go 1.12.4，`linux/amd64`）的解剖数据 [[12]](https://github.com/golang/proposal/blob/master/design/35112-scaling-the-page-allocator.md)：99.89% 的 span 分配是小对象 span，其中 92% 落在前 50 档 size class（8 KiB 及以下对象，最常见约 1 KiB）；在 Go 1.12 移除页堆旧快路径并全部走 treap 后，这批高频分配每次在 `mheap.lock` 临界区内平均耗费 4.0 µs，高并发下锁队列迅速堆积并拖长 API 尾延迟。

上游在 Go 1.14 彻底落地 Proposal #35112（用五层基数树取代 treap，并为每个 P 增加 64 页 / 512 KiB 的无锁 `pageCache`），从根源消除了高 `GOMAXPROCS` 下的页分配锁竞争 [[6]](https://go.dev/doc/go1.14)。紧接着暴露出来的第二层热点 `mcentral` 互斥锁，则由 Go 1.15 的无锁 `spanSet` 彻底补齐 [[7]](https://go.dev/doc/go1.15)[[25]](https://github.com/golang/go/issues/37487)。

### 【公开事故】Linux `MADV_FREE` 懒归还导致 Go 1.12–1.15 容器监控 RSS 居高不下

2019 年 2 月发布的 Go 1.12 在 Linux 上将释放空闲内存的系统调用默认从 `MADV_DONTNEED` 改为 `MADV_FREE` [[4]](https://go.dev/doc/go1.12)。按照 Linux 内核语义，`MADV_FREE` 只给页表打上「内存紧张时可丢弃」的懒标记，在宿主机尚未出现物理内存压力之前，既不立刻解除物理页映射、也不扣减进程的 RSS 统计——只有等到内核缺页回收时才真正收回 [[26]](https://github.com/golang/go/issues/42330)。

在裸金属单机上，这省去了重新分配时的缺页中断和清零开销；但在 Kubernetes 与容器化生产环境中却引发大面积误报与监控混乱：`top`、cAdvisor 与各类按 RSS 触发弹性扩容或驱逐的控制器持续看到 Go 服务停留在历史峰值内存水位，即便 `HeapAlloc` 已大幅回落且运行时早已调用 `madvise` 释放，运维侧也只得普遍手动注入 `GODEBUG=madvdontneed=1` 绕过。2020 年 11 月，Austin Clements 在 `golang/go#42330` 提出并在 Go 1.16 落地回退方案：鉴于 Go 1.13/1.14 的异步清道夫已将 `MADV_DONTNEED` 的吞吐差距压到极小，Linux 默认行为正式切回 `MADV_DONTNEED`，让进程 RSS 重新如实反映物理内存占用 [[8]](https://go.dev/doc/go1.16)。

### 【公开事故】Datadog 数据处理服务：Go 1.24 `mallocgc` 重构引发跨数百 Pod 的 20% RSS 上涨

2025 年 7 月，Datadog 工程团队（Nayef Ghattas）复盘了一起升级 Go 1.24 引发的隐蔽分配器回归（上游对应 `golang/go#72991`） [[27]](https://www.datadoghq.com/blog/engineering/go-memory-regression/)[[28]](https://github.com/golang/go/issues/72991)。团队将一套数据处理服务灰度升级到 Go 1.24 后，跨多个环境数百个 Pod 的容器 RSS 一致上涨约 20%，然而 Go 运行时内部指标（`HeapAlloc`、`HeapInuse`）与 `pprof` 活堆快照却纹丝不动。

排查先通过 `GOEXPERIMENT=noswissmap` 排除了 Go 1.24 新默认 Swiss Table Map（另见 [GS-06](./06-map-swisstable.md)），随后转查 Linux `/proc/[pid]/smaps`：在 Go 1.23 下，一段 1.33 GiB（1,429,504 kB）的 Go 堆虚拟映射实际只提交了 1.04 GiB（1,117,232 kB）物理页（留有约 300 MiB 未触碰的纯虚拟零页）；升级 Go 1.24 后，唯独 Go 堆区域的未提交虚拟页被提前提交成了物理 RSS。

借助基准工具 `heapbench` 隔离变量后，问题精准收缩到「大于 32 KiB 且包含指针的大对象」（如大缓冲含指针结构体 channel），`git bisect` 最终锁定 Go 1.24 将 `mallocgc` 拆分为多条独立代码路径的重构提交（CL 614257）。根因在 `golang/go#72991` 获 Go 运行时维护者确认：重构不慎丢掉了大对象对「OS 刚映射、已由内核保证全零」内存跳过清零的优化，强制逐页写零使操作系统在分配瞬间即分配物理页帧，拉高 RSS 却丝毫不改变 Go 内部的 `HeapAlloc` 记数 [[28]](https://github.com/golang/go/issues/72991)。该缺陷随后在 Go 1.25 与回溯版 Go 1.24.6 中修复 [[27]](https://www.datadoghq.com/blog/engineering/go-memory-regression/)。

### 【示意】100 万个 33 B 对象随机淘汰 95% 后，span 钉死制造 20.1 倍碎片放大

以下为按机制构造的示意场景，数字为算例（计算公式与结果全部由 `calc/16.py` 复算）：

某高并发元数据缓存服务启动时批量加载 1,000,000 个 33 B 无指针小对象（净载荷 31.47 MiB）。由于 33 B 落入 class 5（48 B 槽、每 8 KiB span 装 170 槽），分配器实际划出 5,883 个 `mspan`，此时 `HeapAlloc = 45.78 MiB`、`HeapInuse = 45.96 MiB`。

随后业务进入淘汰周期，缓存按非时间顺序随机驱逐了 95% 的条目（仅 50,000 个对象存活，存活率 $`p = 0.05`$）。在完全均匀的随机淘汰下，每个 span 期望仍残留 $`170 \times 0.05 = 8.5`$ 个存活对象；单个 span 恰好全空、得以归还 `mheap` 的概率为：

$$
P(\text{empty}) = (1 - 0.05)^{170} \approx 0.000163 \quad (0.0163\%)
$$

全堆 5,883 个 span 中期望只有不到 1 个（0.96 个）能变空归还，其余 99.98% 全部被零星存活对象钉死在 `mSpanInUse`。此时 GC 完成后，`HeapAlloc` 顺利跌至 2.29 MiB，`HeapInuse` 却仍死锁在 45.95 MiB——相对活堆放大了 20.1 倍。由于这些 span 已绑定到 class 5（48 B `noscan`），若业务下一阶段转而分配 256 B 或含指针对象，这 43.66 MiB 闲置空洞完全无法跨档复用，只能继续向 `mheap` 申请新页推高容器 RSS。工程解法是按生命周期分批存储（例如把同 TTL 窗口的条目连续打包进无指针 `[]byte` 整块切片或 arena 风格字节池），让整批条目同时过期、整块 span 一起变空归还。

---

## 第 6 章 · Runbook：分配器碎片、锁竞争与 RSS 背离探查清单

值班面对 Go 服务无泄漏 RSS 偏高、结构体升级后堆占用跃升或高核数分配慢时，按以下 12 项依次排查：

- [ ] **交叉对账容器 RSS 与 `Sys - HeapReleased`**：读取 `/memory/classes/total:bytes` 与 `/memory/classes/heap/released:bytes`（或 `MemStats.Sys - MemStats.HeapReleased`），与容器 cgroup `memory.current` / 进程 RSS 比对。若两者差值持续超进程 RSS 的 20%，说明增量不在 Go 堆或存在未归还的物理页提交，立即抓 `/proc/[pid]/smaps` 定位是 cgo/`mmap` 还是匿名堆映射异常。
- [ ] **计算 `HeapInuse - HeapAlloc` 判定 span 钉死碎片**：读取 `/memory/classes/heap/objects:bytes`（`HeapAlloc`）与 `/memory/classes/heap/unused:bytes`（即 `HeapInuse - HeapAlloc`）。若差值长期超过活堆的 50% 且 `pprof` 无增长趋势，说明大量小对象 span 被残存对象钉死，排查缓存随机淘汰或长短生命周期对象混放。
- [ ] **用 `HeapIdle - HeapReleased` 检查清道夫归还滞后**：比对 `/memory/classes/heap/free:bytes`（未归还空闲页）与 `/memory/classes/heap/released:bytes`（已归还 OS 页）。若峰值退去 5 分钟后未归还空闲页仍占容器上限 30% 以上，核查是否误配 `GODEBUG=madvdontneed=0`、运行于 Go 1.12–1.15 旧版，或服务未设 `GOMEMLIMIT` 导致清道夫目标过宽。
- [ ] **核查 Go 1.24 大对象零页误提交回归**：若升级 Go 1.24.0–1.24.5 后 `HeapAlloc`/`HeapInuse` 不变而 RSS 突增 15% 以上，执行 `awk '/^c0/{p=1} p&&/Size:|Rss:/{print} p&&/^VmFlags/{p=0}' /proc/<pid>/smaps` 检查 Go 堆 `Rss` 是否逼近 `Size`。确认命中 `#72991` 时立刻升级至 Go 1.24.6+ 或 Go 1.25+ [[27]](https://www.datadoghq.com/blog/engineering/go-memory-regression/)[[28]](https://github.com/golang/go/issues/72991)。
- [ ] **用 `pprof` 定位高频小对象分配热点**：执行 `go tool pprof -top -sample_index=alloc_objects http://127.0.0.1:6060/debug/pprof/heap` 与 `-sample_index=alloc_space`。若单函数贡献超 30% 的 `alloc_objects` 且对象为短期缓冲，先用 `go build -gcflags='-m'` 检查意外堆逃逸（见 [GS-03](./03-escape-analysis.md)），再对定长缓冲引入 `sync.Pool`（见 [GS-14](./14-sync-primitives.md)）。
- [ ] **扫描高基数结构体是否踩中 size class 悬崖**：对常驻百万级以上的结构体，用 `unsafe.Sizeof` 与 `fieldalignment` 检查字段填充。若结构体体积恰好落在 33–40 B（进 48 B 档）、513–520 B（含指针加 8 B header）、569–576 B（含指针跨入 640 B 档）或 32,769–33,792 B（跨 5 页 40,960 B），重排字段或缩减 1–8 B 将其压回前档边界。
- [ ] **排查 `noscan` 与 `scan` 混放放大扫描与 header 开销**：检查高频大数组或缓存值结构体是否夹带了多余 `string`/`time.Time` 指针字段（`time.Time` 含 `*time.Location`）。把百万级常驻缓存改为纯值字节布局（如 Unix 纳秒整数 + 紧凑 `[]byte` 偏移）可转入 `noscan` span，免除 8 B `MallocHeader` 与 GC 指针遍历。
- [ ] **定位高核数下 `mheap.lock` 或 `allocSpan` 锁争用**：采集 30 秒 CPU profile（`go tool pprof http://127.0.0.1:6060/debug/pprof/profile?seconds=30`）并查 `runtime.lock2` / `runtime.(*mheap).allocSpan` / `runtime.(*mheap).freeSpan` 占比。若超过 5% CPU，核查 Go 版本是否低于 Go 1.15、是否存在高频 >128 KiB（16 页）绕过 `pageCache` 的大对象创建销毁，改用对象池复用大缓冲。
- [ ] **核对 `MemStats.BySize` 识别热点 size class 分布**：在压测或诊断接口输出 `BySize` 前 10 大 `Size * (Mallocs - Frees)` 档位。若单一档位占活堆 60% 以上且伴随高 `HeapInuse - HeapAlloc`，优先对该类对象实施分代/分时间片批量打包以消除随机淘汰钉死。
- [ ] **排查 Linux 透明大页（THP）放大物理 RSS**：执行 `cat /sys/kernel/mm/transparent_hugepage/enabled` 与 `cat /sys/kernel/mm/transparent_hugepage/khugepaged/max_ptes_none`。若容器内小堆服务 RSS 莫名高出 `Sys - HeapReleased` 30%–50%，检查内核 THP 是否把稀疏空闲页合并成 2 MiB 大页导致 `MADV_DONTNEED` 回收粒度变粗（见 [SRE-System · 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)）。
- [ ] **评估是否开启 `GOEXPERIMENT=sizespecializedmalloc`（Go 1.26）**：对小对象分配占 CPU profile 超 10% 的极致吞吐服务，可在预发环境用 `GOEXPERIMENT=sizespecializedmalloc go build` 做 A/B 压测，同步监控二进制体积增幅与指令缓存（iCache）未命中率再决定是否上线 [[13]](https://github.com/golang/go/blob/master/src/runtime/malloc.go)。
- [ ] **升级 Go 大版本前留存分配器五项基线**：升级至 Go 1.22+（8 B `MallocHeader` 改对齐与档位）或 Go 1.26（堆基址随机化）前，记录 `HeapAlloc`、`HeapInuse`、`HeapReleased`、进程 RSS 与 `alloc_objects/s` 五项稳态基线；若依赖汇编超过 8 B 堆对齐的遗留代码在 Go 1.22+ 出现异常，优先修复汇编对齐假设而非长期依赖旧版回退开关 [[9]](https://go.dev/doc/go1.22)[[10]](https://go.dev/doc/go1.26)。

---

## 延伸阅读

本书相邻章节：
- 为什么变量会上堆以及 `-gcflags='-m'` 逃逸判据：[GS-03｜编译前夜｜逃逸分析：为什么有的变量不上堆](./03-escape-analysis.md)
- per-P 对象复用池 `sync.Pool` 与 victim 机制：[GS-14｜调度同步｜Mutex、WaitGroup、atomic、Pool](./14-sync-primitives.md)
- 三色标记、混合写屏障、Mark Assist 与 `GOMEMLIMIT`：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md)
- Go 1.26 默认启用的 Green Tea 按 span 扫描与弱指针：[GS-18｜内存与GC｜Green Tea、分代提案与 GC 的未来](./18-gc-greentea.md)
- 连续栈的 `stackcache` 分配、增长与收缩：[GS-19｜内存与GC｜栈的增长、收缩与复制](./19-stack-management.md)
- `runtime/metrics`、`pprof` 与 `go tool trace` 实操：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)

兄弟书稿延伸阅读：
- TCMalloc、jemalloc、mimalloc 与堆外内存的横向工程权衡：[SRE-Runtime · 原生分配器与堆外内存](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/)
- Go 运行时内存与调度的生产容量建模：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- Linux 虚拟内存、缺页、`madvise`、THP 与 OOM Killer 机制：[SRE-System · 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)
- 容器 cgroup v2 内存硬上限与 PSI 压力指标：[SRE-System · cgroups v2 与 PSI](https://zyaochen.github.io/sre-system/11-cgroups-v2-psi/)
- Go 生产环境锁竞争与资源泄漏排障演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)

---

## 参考文献

[1] Sanjay Ghemawat, Paul Menage (gperftools). TCMalloc: Thread-Caching Malloc (2005) [https://gperftools.github.io/gperftools/tcmalloc.html](https://gperftools.github.io/gperftools/tcmalloc.html)

[2] Google TCMalloc Team. TCMalloc Overview (2024) [https://google.github.io/tcmalloc/overview.html](https://google.github.io/tcmalloc/overview.html)

[3] The Go Authors. Go 1.11 Release Notes (2018) [https://go.dev/doc/go1.11](https://go.dev/doc/go1.11)

[4] The Go Authors. Go 1.12 Release Notes (2019) [https://go.dev/doc/go1.12](https://go.dev/doc/go1.12)

[5] The Go Authors. Go 1.13 Release Notes (2019) [https://go.dev/doc/go1.13](https://go.dev/doc/go1.13)

[6] The Go Authors. Go 1.14 Release Notes (2020) [https://go.dev/doc/go1.14](https://go.dev/doc/go1.14)

[7] The Go Authors. Go 1.15 Release Notes (2020) [https://go.dev/doc/go1.15](https://go.dev/doc/go1.15)

[8] The Go Authors. Go 1.16 Release Notes (2021) [https://go.dev/doc/go1.16](https://go.dev/doc/go1.16)

[9] The Go Authors. Go 1.22 Release Notes (2024) [https://go.dev/doc/go1.22](https://go.dev/doc/go1.22)

[10] The Go Authors. Go 1.26 Release Notes (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[11] Michael Knyszek. Proposal: Smarter Scavenging (#30333) (2019) [https://github.com/golang/proposal/blob/master/design/30333-smarter-scavenging.md](https://github.com/golang/proposal/blob/master/design/30333-smarter-scavenging.md)

[12] Michael Knyszek, Austin Clements. Proposal: Scaling the Go page allocator (#35112) (2019) [https://github.com/golang/proposal/blob/master/design/35112-scaling-the-page-allocator.md](https://github.com/golang/proposal/blob/master/design/35112-scaling-the-page-allocator.md)

[13] The Go Authors. Go Runtime Source: src/runtime/malloc.go (2026) [https://github.com/golang/go/blob/master/src/runtime/malloc.go](https://github.com/golang/go/blob/master/src/runtime/malloc.go)

[14] The Go Authors. Go Runtime Source: src/runtime/mcache.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mcache.go](https://github.com/golang/go/blob/master/src/runtime/mcache.go)

[15] The Go Authors. Go Runtime Source: src/runtime/mcentral.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mcentral.go](https://github.com/golang/go/blob/master/src/runtime/mcentral.go)

[16] The Go Authors. Go Runtime Source: src/runtime/mheap.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mheap.go](https://github.com/golang/go/blob/master/src/runtime/mheap.go)

[17] The Go Authors. Go Runtime Source: src/runtime/mpagealloc.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mpagealloc.go](https://github.com/golang/go/blob/master/src/runtime/mpagealloc.go)

[18] The Go Authors. Go Runtime Source: src/runtime/mpagecache.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mpagecache.go](https://github.com/golang/go/blob/master/src/runtime/mpagecache.go)

[19] The Go Authors. Go Runtime Source: src/runtime/mspanset.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mspanset.go](https://github.com/golang/go/blob/master/src/runtime/mspanset.go)

[20] The Go Authors. Go Runtime Source: src/runtime/mstats.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mstats.go](https://github.com/golang/go/blob/master/src/runtime/mstats.go)

[21] The Go Authors. Go Runtime Source: src/internal/runtime/gc/sizeclasses.go (2026) [https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go](https://github.com/golang/go/blob/master/src/internal/runtime/gc/sizeclasses.go)

[22] The Go Authors. Go Runtime Source: src/internal/runtime/gc/malloc.go (2026) [https://github.com/golang/go/blob/master/src/internal/runtime/gc/malloc.go](https://github.com/golang/go/blob/master/src/internal/runtime/gc/malloc.go)

[23] Kubernetes SIG Scalability. API call latencies regressed due to upgrade to golang 1.12 (#75833) (2019) [https://github.com/kubernetes/kubernetes/issues/75833](https://github.com/kubernetes/kubernetes/issues/75833)

[24] lni (Go Issue #28479). runtime: make([]byte, n) becomes much slower compared with go 1.11.1 (2018) [https://github.com/golang/go/issues/28479](https://github.com/golang/go/issues/28479)

[25] Michael Knyszek (Go Issue #37487). runtime: improve mcentral scalability (2020) [https://github.com/golang/go/issues/37487](https://github.com/golang/go/issues/37487)

[26] Austin Clements (Go Issue #42330). runtime: default to MADV_DONTNEED on Linux (2020) [https://github.com/golang/go/issues/42330](https://github.com/golang/go/issues/42330)

[27] Nayef Ghattas (Datadog Engineering). How we tracked down a Go 1.24 memory regression across hundreds of pods (2025) [https://www.datadoghq.com/blog/engineering/go-memory-regression/](https://www.datadoghq.com/blog/engineering/go-memory-regression/)

[28] Go Issue #72991. runtime: RSS seems to have increased in Go 1.24 while the runtime accounting has not (2025) [https://github.com/golang/go/issues/72991](https://github.com/golang/go/issues/72991)

[29] draveness. Go 语言设计与实现（截至 Go 1.14）(2020) [https://draven.co/golang/](https://draven.co/golang/)

[30] Changkun Ou (golang.design). Go 语言底层原理剖析（持续更新至 Go 1.26）(2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-15｜调度同步｜timer、context 与取消传播](./15-timer-context.md) · [目录](./README.md) · 下一篇：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md)
