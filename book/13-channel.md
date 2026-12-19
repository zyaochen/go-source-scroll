# GS-13｜调度同步｜channel：从 hchan 到无锁化

> **一句话**：Go 把 CSP 通信原语落在了一个由单把运行时互斥锁保护的 112 B 环形队列结构体 `hchan` 上；十六年里它没有把 `hchan` 改写成全无锁结构，而是用 Go 1.6 的直接传递守住 FIFO 公平、用 Go 1.8 的跨栈写屏障守住并发 GC 正确性、用 Go 1.24 的 `spinbitmutex` 消除多核锁竞争悬崖，再用 Go 1.26 实验引入的 `goroutineleak` 剖析器补上通道泄漏的最后一块观测拼图。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务用单个带缓冲 `chan struct{}` 做并发限流信号量，平时单次任务仅耗时 100 µs，洪峰一来 48 核全部 P 却卡在 `runtime.lock2` 与 `futex` 里长达数毫秒；
> - 在长连接热循环的 `select` 里挂进一个永不关闭的全局 `shutdown` channel，明明该分支从未就绪，多核吞吐却比私有通道慢数十倍；
> - 下游超时提前返回，忘记消费无缓冲结果 channel，进程运行 24 小时悄悄滞留数十万条阻塞协程，内存与 GC 栈扫描开销持续抬升却不触发死锁报错；
> - 热点路径上纠结该选有缓冲 channel、无缓冲 channel、`sync.Mutex` 还是 `sync/atomic`，也说不清 Go 为何至今未合入无锁 channel 提案。
>
> 使用方式：第 1 章剖析 Go 1.26 `hchan` 112 B 布局、`makechan` 三分支分配与 `waitq`/`sudog`；第 2 章拆解收发四分支、非阻塞无锁快路径、直接传递跨栈写屏障与 `closechan`；第 3 章分析 `selectgo` 锁序、Go 1.26.1 吞吐实测与 N 发 1 收 FIFO 实验；第 4 章还原 `#8899` 无锁提案搁浅与 Go 1.24 `spinbitmutex` 破局，并给出并发原语选型树；第 5 章复盘 Kubernetes、48 核信号量、Uber/etcd 泄漏与超时泄漏算例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Go 1.26 的 `hchan` 占 112 B 跨两条缓存行，且受单把 `runtime.mutex` 保护**：Go 1.23 之前 64 位 `hchan` 为 96 B，随着 Go 1.23 同步 `timer` 通道 [[20]](https://go.dev/doc/go1.23) 与 Go 1.25 `testing/synctest` 泡泡 [[22]](https://go.dev/doc/go1.25) 各加 1 个 8 B 指针，`runtime/chan.go` 中的 `hchan` 增至 112 B（跨 2 条 64 B 缓存行，`lock` 位于偏移 104 B） [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。`makechan` 分三条路径分配：无指针元素（如 `make(chan int, 64)`）把 `hchan` 与 512 B 缓冲合并为单次 624 B 连续分配并跳过 GC 扫描；含指针元素拆成 2 次分配 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。
- **有缓冲比无缓冲快近 4 倍，但 channel 仍比 `sync.Mutex` 慢 4 倍以上**：在 Go 1.26.1（Apple M4 Pro，14 P）1 对 1 实测中，无缓冲耗时 89.08 ns/op（11.23 M ops/s），64 槽缓冲降至 22.67 ns/op（44.11 M ops/s，快 3.93×），1,024 槽为 23.35 ns/op（42.83 M ops/s）；单协程基线下，缓冲 channel 收发耗时 14.44 ns/op，是 `sync.Mutex`（3.29 ns/op）的 4.39 倍、是 `atomic.Int64`（0.34 ns/op）的 42.5 倍（复算见 `calc/13.py`）。
- **Go 1.6 的直接传递锁死严格 FIFO，也间接阻断了全无锁提案**：Go 1.6（`#11506`）改为由唤醒者代劳复制数据，将 N 发 1 收排队逆序数压为 0、最大等待封顶在 N 轮 [[10]](https://github.com/golang/go/issues/11506)[[11]](https://go.dev/doc/go1.6)；而在旧式唤醒重试模型下（65% 过路插队概率），P99 等待升至 63 轮、最大等待达 147 轮 [[10]](https://github.com/golang/go/issues/11506)。这一 FIFO 语义叠加 `select` 多路原子等待的复杂度，使 Dmitry Vyukov 2014 年提速 23% 的无锁方案（`#8899`）长期停在 `Unplanned` [[8]](https://docs.google.com/document/d/1yIAYmbvL3JxOKOjuCyon7JhW4cSv1wy5hC0ApeGMV9s/pub)[[9]](https://github.com/golang/go/issues/8899)，却在 Rust `crossbeam-channel` 中落地 [[25]](https://github.com/crossbeam-rs/crossbeam/blob/master/crossbeam-channel/src/flavors/array.rs)。
- **Go 1.24 改走重构底层锁路线，用 `spinbitmutex` 拉平多核竞争悬崖**：Go 1.23 之前，14 ns 临界区撞上约 6,000 ns 自旋（428.6× 错配）及 `unlock2` 无条件唤醒，使 `BenchmarkChanContended` 在 20 核上退化 14.0×（3.167 µs → 44.36 µs），20 条线程在 1.78 s 墙钟内把 27.74 s CPU（88.6%）耗在 `runtime.lock2` 里 [[19]](https://github.com/golang/go/issues/68578)。Go 1.24 落地 `spinbitmutex`（bit 8 仅授权 1 条线程自旋）后 [[7]](https://github.com/golang/go/blob/go1.26.1/src/runtime/lock_spinbit.go)[[21]](https://go.dev/doc/go1.24)，Go 1.26.1 实测 14 核相对单核仅慢 1.41×（1,544 ns → 2,180 ns）并横盘走平。
- **消息传递是 Go 并发阻塞缺陷的首要来源，Go 1.26 补上 GC 级泄漏剖析**：ASPLOS 2019 对 6 个主流 Go 项目 171 个并发 bug 的审计表明，约 58% 的阻塞缺陷源于消息传递 [[16]](https://doi.org/10.1145/3297858.3304069)；Uber 在 7,500 万行代码、2,500+ 微服务中借 Goleak 与 LeakProf 检出 857 个测试泄漏与 24 个生产泄漏（部分服务提速最高 34%、内存缩减 9.2×） [[17]](https://arxiv.org/abs/2312.12002)，最终推动 Go 1.26 以 `GOEXPERIMENT=goroutineleakprofile` 引入 GC 可达性泄漏剖析器（Go 1.27 正式发布） [[23]](https://go.dev/doc/go1.26)[[24]](https://go.dev/blog/goroutine-leak-profiles)。

沿着本书「结构、时序、成本、演进」四个维度，本篇落在并发同步的通信与编排层：结构维度剖析 `hchan` 112 B 布局、`makechan` 三分支分配与 `waitq`/`sudog`；时序维度追踪 `chansend`/`chanrecv` 快慢路径、`sendDirect` 跨栈写屏障、`closechan` 与 `selectgo` 锁序；成本维度量化缓冲吞吐、`chan`/`Mutex`/`atomic` 基线与 FIFO 公平性算术；演进维度串起 Go 1.0 到 Go 1.26 的十六年取舍（早期结构地图可对照截至 Go 1.14 的《Go 语言设计与实现》 [[26]](https://draven.co/golang/) 与持续更新的《Go 语言原本》 [[27]](https://golang.design/under-the-hood/)，本篇实现与数据均核实至 Go 1.26.1 官方源码）。`select` 脱糖见 [GS-09](./09-for-range-select.md)，GMP 调度见 [GS-11](./11-gmp-scheduler.md)，互斥锁与原子操作见 [GS-14](./14-sync-primitives.md)，定时器与 `context` 见 [GS-15](./15-timer-context.md)。

![channel 十六年演进：从互斥锁到 spinbit 与泄漏剖析](assets/13-channel/fig-01.svg)

| 章节 | 回答的线上与工程问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `make(chan T, n)` 分配了几块内存、GC 扫描吗 | `hchan` 112 B 布局、`makechan` 三分支、`waitq` 与 `sudogcache` | `runtime/chan.go`、`unsafe.Sizeof` |
| 第 2 章 | 无缓冲如何跨栈拷贝、`close` 会唤醒阻塞写吗 | 非阻塞快路径、`sendDirect` 写屏障、`chanparkcommit`、`closechan` | `go test -race`、`runtime/chan.go` |
| 第 3 章 | 有缓冲快多少、`select` 共享通道为何拖慢全核 | `selectgo` 堆排序锁序、Go 1.26.1 吞吐实测、FIFO 实验 | `go test -bench`、`calc/13.py` |
| 第 4 章 | Go 为何不做全无锁 channel，并发原语怎么选 | `#8899` lap-count CAS、`#68578` `spinbitmutex`、选型决策树 | `runtime/lock_spinbit.go`、`pprof` |
| 第 5 章 | 大规模 Go 服务踩过哪些 channel 锁争与泄漏坑 | Kubernetes Go 1.8 回归、48 核信号量、Uber/etcd 与算例 | `pprof/goroutine`、`goroutineleak` |
| 第 6 章 | 值班遇到协程增长、锁竞争或死锁告警怎么查 | 12 项量化核查与处置阈值 | `pprof`、`go tool trace`、`goleak` |

---

## 第 1 章 · `hchan` 结构与内存布局：环形缓冲、等待队列与三分支分配

Go 并发设计源自 C. A. R. Hoare 1978 年《Communicating Sequential Processes》（CSP） [[1]](https://doi.org/10.1145/359576.359585)，并在 2010 年官方博客凝练为「不要通过共享内存来通信，而要通过通信来共享内存」 [[4]](https://go.dev/blog/codelab-share)。落到运行时底层，`channel` 的本体依然是堆上一块共享内存——运行时将环形数组、读写游标、阻塞协程队列与一把互斥锁封装进了 `hchan` [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)[[13]](https://github.com/gophercon/2017-talks/tree/master/KavyaJoshi-UnderstandingChannels)。

### 1.1 `hchan` 结构体剖面：从 96 B 到 Go 1.26 的 112 B

打开 Go 1.26.1 的 `src/runtime/chan.go`，`hchan` 在 64 位架构（未启用锁序检查时 `mutex` 仅含 8 B `key uintptr`）下总计 112 B（含 2 B 对齐填充） [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)：

```go
// src/runtime/chan.go (Go 1.26.1)
type hchan struct {
	qcount   uint            // offset 0,   8 B: 当前队列中元素数量
	dataqsiz uint            // offset 8,   8 B: 环形缓冲容量（创建后只读）
	buf      unsafe.Pointer  // offset 16,  8 B: 指向 dataqsiz 个元素的底层数组
	elemsize uint16          // offset 24,  2 B: 单元素字节数（26..27 为 2 B 填充）
	closed   uint32          // offset 28,  4 B: 0=开放，1=已关闭（不可逆）
	timer    *timer          // offset 32,  8 B: Go 1.23 新增，关联的 runtime timer
	elemtype *_type          // offset 40,  8 B: 元素运行时类型描述符
	sendx    uint            // offset 48,  8 B: 下一次写入缓冲区的槽位下标
	recvx    uint            // offset 56,  8 B: 下一次读取缓冲区的槽位下标
	recvq    waitq           // offset 64, 16 B: 阻塞在接收上的 sudog 双向链表
	sendq    waitq           // offset 80, 16 B: 阻塞在发送上的 sudog 双向链表
	bubble   *synctestBubble // offset 96,  8 B: Go 1.24/1.25 新增，synctest 隔离泡泡
	lock     mutex           // offset 104, 8 B: 保护 hchan 及阻塞 sudog 字段
}
```

对照 Go 1.14 经典的 96 B 布局，Go 1.26 净增 16 B（复算见 `calc/13.py`），记录了两次新能力延伸：Go 1.23 在偏移 32 B 加入 `timer *timer`，使 `time.Timer`/`Ticker` 通道对外呈 `len == 0`、`cap == 0` 语义，消除 `Reset`/`Stop` 后读出陈旧值（见 [GS-15](./15-timer-context.md)） [[20]](https://go.dev/doc/go1.23)；Go 1.25 在偏移 96 B 加入 `bubble *synctestBubble`，支撑 `testing/synctest` 隔离并发测试 [[22]](https://go.dev/doc/go1.25)。

在硬件层面，112 B 横跨 2 条 64 B 缓存行：第 1 条（0–63 B）存 `qcount`、`buf`、`closed` 与 `sendx`/`recvx`；第 2 条（64–111 B）存 `recvq`/`sendq` 与偏移 104 B 的 `lock`。多核高频争抢同一 channel 时，两条缓存行都在核间触发 MESI 失效乒乓，构成第 4 章多核扩展受限的物理上限。

![Go 1.26 hchan 占 112 B 跨两条缓存行](assets/13-channel/fig-02.svg)

`runtime/chan.go` 顶部锁定了三条不变量 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)：第一，`sendq` 与 `recvq` 至少一侧为空（唯一例外是单协程在 `select` 中同时监听同一无缓冲通道的收与发）；第二，有缓冲通道只要 `qcount > 0`，`recvq` 必为空；第三，有缓冲通道只要 `qcount < dataqsiz`，`sendq` 必为空。这三条不变量让收发路径可以按互斥条件线性推进。

### 1.2 `makechan` 三分支分配策略与 GC 扫描成本

`make(chan T, size)` 返回堆上 `*hchan` 指针。`makechan` 先校验 `elem.Size_ < 65536`（`elemsize` 为 `uint16`）且 `elem.Size_ * size` 不溢出，再按缓冲区大小 `mem` 与元素是否含指针走三条分支 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)：

- **分支 1（`mem == 0`，无缓冲或 `chan struct{}`）**：单次 `mallocgc(hchanSize, nil, true)` 分配 112 B，`c.buf` 指向 `&c.buf`（`c.raceaddr()` 供 `-race` 同步），零缓冲内存。
- **分支 2（`!elem.Pointers()`，无指针有缓冲通道）**：单次 `mallocgc(hchanSize+mem, nil, true)` 将 `hchan` 与 `buf` 连续分配并落入 `noscan` span（见 [GS-16](./16-memory-allocator.md)），并发 GC 直接跳过扫描——因为 `buf` 同块、`elemtype` 持久静态、`sudog` 由阻塞线程与调度根引用，均无需经 `hchan` 追踪 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。
- **分支 3（元素含指针的有缓冲通道）**：先 `new(hchan)` 分配 112 B，再独立 `mallocgc(mem, elem, true)` 分配带类型指针位图的 `buf`，保证 GC 追踪缓冲区内的活跃指针。

用 `calc/13.py` 核对 5 种常见声明在 Go 1.26.1 下的分配结果：

| 声明写法 | 缓冲区 `mem` | 堆分配次数 | 总字节数 | 分配路径与 GC 扫描属性 |
|---|---:|---:|---:|---|
| `make(chan struct{}, 64)` | 0 B | 1 次 | 112 B | `mem == 0`，`noscan`（零缓冲信号量） |
| `make(chan int, 0)` | 0 B | 1 次 | 112 B | `mem == 0`，`noscan`（无缓冲握手） |
| `make(chan int, 64)` | 512 B | 1 次 | 624 B | 连续分配，`noscan`（GC 跳过内部扫描） |
| `make(chan int, 1024)` | 8,192 B | 1 次 | 8,304 B | 连续分配，`noscan`（8.11 KiB 单块） |
| `make(chan *int, 64)` | 512 B | 2 次 | 624 B | 分离分配，`buf` 带类型位图需 GC 扫描 |

元素结构体里只要多混进一个 `string` 或 `[]byte` 字段，就会从分支 2 跌进分支 3：不仅多 1 次分配，每次取出元素后运行时还要调用 `typedmemclr(c.elemtype, qp)` 清空槽位旧指针，避免已消费对象滞留堆上 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。

### 1.3 `waitq` 双向链表、`sudog` 包装与每 P `sudogcache` 池化

因 `select` 允许单协程同时阻塞在多条通道上、单通道也可挂多条协程（多对多关系），运行时用 `sudog`（`runtime/runtime2.go`）充当等待代理：保存目标 `g *g`、双向链指针 `next`/`prev`（支持 `waitq` 队尾 `enqueue`、队头 `dequeue` 及 `select` 退队 `dequeueSudoG` 均为 $`O(1)`$）、数据地址 `elem`、`isSelect` 与 `success` 标记（区分数据交付与 `close` 唤醒），以及串起 `g.waiting` 列表供栈复制扫描的 `waitlink`（见 [GS-19](./19-stack-management.md)）。

为免频繁阻塞制造短命堆分配，`runtime/proc.go` 的 `acquireSudog()`/`releaseSudog()` 为每个 P 维护本地复用切片 `pp.sudogcache`，本地空时才锁 `sched.sudoglock` 从全局 `sched.sudogcache` 批量拉半池，归还满时回吐半池；申请期间以 `acquirem()`/`releasem()` 临时禁止抢占与 GC 重入。

![sendq 与 recvq 双向队列配每 P sudog 缓存](assets/13-channel/fig-03.svg)

---

## 第 2 章 · 收发握手与直接传递：有缓冲、无缓冲、跨栈写屏障与关闭语义

Go 语言规范定义了 channel 的收发与关闭语义 [[2]](https://go.dev/ref/spec)，Go 内存模型给出三条 happens-before 规则 [[3]](https://go.dev/ref/mem)：发送同步早于对应接收完成；关闭同步早于因关闭返回零值的接收；无缓冲通道的接收同步早于对应发送完成（推广至容量 $`C`$ 的缓冲通道，第 $`k`$ 次接收同步早于第 $`k+C`$ 次发送完成）。底层由 `chansend`、`chanrecv`、`send`/`recv` 与 `closechan` 共同兑现 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。

### 2.1 `chansend` 与 `chanrecv` 的四条分支与非阻塞无锁快路径

编译器将 `c <- x` 脱糖为 `chansend1`，将 `<-c` 与 `v, ok := <-c` 脱糖为 `chanrecv1`/`chanrecv2`，带 `default` 的单路非阻塞 `select` 则走 `selectnbsend`/`selectnbrecv` 传入 `block = false` [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。进入 `lock(&c.lock)` 之前先过三道无锁闸门：

1. **`nil` 检查**：非阻塞直接返回 `false`；阻塞直接 `gopark(nil, nil, waitReasonChanSendNilChan / waitReasonChanReceiveNilChan, ...)` 永久休眠。
2. **`synctest` 泡泡校验与 `timer` 驱动**：跨泡泡访问直接 `fatal`；对 `c.timer != nil` 的通道，接收前先调 `c.timer.maybeRunChan(c)` 同步触发到期时间 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。
3. **非阻塞无锁失败快路径**：这是 Go 真正落地的无锁优化——当 `!block` 且操作注定失败时彻底跳过 `lock(&c.lock)`，避免高频轮询空闲 `stop` 通道打爆互斥锁 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。

发送与接收两侧的无锁双检在内存序上并不对称 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)：
- **非阻塞发送快路径**：`if !block && c.closed == 0 && full(c) { return false }`。因已关闭通道不会退回「未关闭」，即便读取 `c.closed` 与 `full(c)`（单字读 `recvq.first == nil` 或 `qcount == dataqsiz`）乱序，仍存在某个瞬间同时满足未关闭且满，无需昂贵原子栅栏。
- **非阻塞接收快路径**：`if !block && empty(c)` 后，需先以 `atomic.Load(&c.closed) == 0` 确认未关闭；若已关闭还要再调一次 `empty(c)`（内部 `atomic.Loadp`/`atomic.Loaduint`）二次确认排空才返 `(true, false)`。这是为了阻断与 `close` 并发的乱序读：若开放非空通道先被关闭再被读空，乱序读取可能误判成「开放且空」而错误返回未就绪 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。

加锁 `lock(&c.lock)` 后，以 `chansend` 为例依次走四条分支：

1. **已关闭检查**：`c.closed != 0` 解锁并 `panic("send on closed channel")`。
2. **有阻塞接收者（直接传递）**：`sg := c.recvq.dequeue()` 非空，说明缓冲为空（不变量 2），直接调 `send(c, sg, ep, ...)` 绕过 `buf` 写给对端并唤醒。
3. **缓冲有空位**：`c.qcount < c.dataqsiz` 时 `typedmemmove` 写入 `chanbuf(c, c.sendx)`，递增 `sendx`（满容量回 0）与 `qcount`，解锁返回。
4. **进入阻塞**：非阻塞解锁返回 `false`；阻塞模式获取 `sudog` 挂入 `sendq`，设 `gp.parkingOnChan.Store(true)`，调用 `gopark(chanparkcommit, unsafe.Pointer(&c.lock), ...)`。

解锁之所以推迟到 `gopark` 回调 `chanparkcommit` 执行，并引入 `parkingOnChan` 与 `activeStackChans` 两个标志，是为了避免两类竞态：若在切至 `_Gwaiting` 前提前解锁，对端可能抢先唤醒尚未睡着的 G；若在切至 `_Gwaiting` 后、解锁前发生 GC 并发栈收缩并试图再拿 `hchan.lock`，则会自死锁。运行时因此先设 `parkingOnChan` 拦住栈收缩，进入 `chanparkcommit` 后才置 `activeStackChans = true`、清 `parkingOnChan` 并解锁 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。`gopark` 之后的 `KeepAlive(ep)` 则保证在接收方拷贝前发送栈对象不被过早回收。

### 2.2 `sendDirect` / `recvDirect` 直接传递优化与 Go 1.8 跨栈写屏障

当发送方发现 `recvq` 非空，`send()` 不走「写 `buf` → 唤醒 → 对端再抢锁读 `buf`」的弯路，而是调用 `sendDirect(c.elemtype, sg, ep)` 直接把源数据拷进接收方 `sg.elem`；无缓冲接收方遇 `sendq` 非空时对称调用 `recvDirect` [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。

这是 Go 运行时唯一允许一条运行中协程向另一条休眠协程栈写入的路径 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。Go 1.8 启用混合写屏障并取消 STW2 栈重扫（见 [GS-17](./17-gc-mark-barrier.md)）后 [[12]](https://go.dev/doc/go1.8)，常规 `typedmemmove` 的写屏障只作用于堆目标；若 `dst` 位于对端协程栈上，裸 `memmove` 会导致并发 GC 漏标活对象。因此 `sendDirect` 与 `recvDirect` 显式调用 `typeBitsBulkBarrier` 补全写屏障再拷贝 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)：

```go
// src/runtime/chan.go (Go 1.26.1)
func sendDirect(t *_type, sg *sudog, src unsafe.Pointer) {
	// 读出 dst 至 memmove 结束前不可被抢占，防止目标栈收缩迁移
	dst := sg.elem.get()
	typeBitsBulkBarrier(t, uintptr(dst), uintptr(src), t.Size_)
	memmove(dst, src, t.Size_)
}
```

拷贝完成后，`send()` 先调用 `unlockf()` 释放 `hchan.lock`，再置 `sg.success = true` 并 `goready(gp, skip+1)` 唤醒对端 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。若持锁调用 `goready`，会与栈收缩流程互等同一把 `hchan.lock` 和 G 状态造成死锁。数据拷贝早于解锁与唤醒，也自然闭合了 Go 内存模型的 happens-before 链 [[3]](https://go.dev/ref/mem)。

![直接传递绕过缓冲，由对端加写屏障跨栈写入](assets/13-channel/fig-04.svg)

### 2.3 有缓冲环形流转与 `closechan` 批量唤醒语义

对满载的有缓冲通道（`qcount == dataqsiz` 且 `sendq` 非空），Go 1.6 起（`#11506`）的 `recv()` 执行「队头出、阻塞者入同槽」替换 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)[[10]](https://github.com/golang/go/issues/11506)：满态下 `recvx == sendx`，该槽 `qp := chanbuf(c, c.recvx)` 既是队头又是新队尾。接收方先把 `qp` 拷给自己以保 FIFO 顺序，再当场把 `sendq` 队首 `sg.elem` 覆写进同一槽 `qp`，随后同步推进 `recvx` 与 `sendx`（`qcount` 不变），解锁并唤醒发送方。被唤醒的发送方醒来后直接释放 `sudog` 返回成功，不再二次抢锁，堵死了过路协程插队引发的饥饿 [[10]](https://github.com/golang/go/issues/11506)。

![有缓冲环形队列在满态由接收者代劳替换槽位](assets/13-channel/fig-05.svg)

生命周期终点的 `closechan(c)` 同样采用两段式协议 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)：`c == nil` 触发 `panic("close of nil channel")`；加锁后若 `c.closed != 0` 解锁并 `panic("close of closed channel")`。确认未关闭后置 `c.closed = 1`，排空 `recvq`（逐个 `typedmemclr` 清零接收槽、`sg.success = false`）与 `sendq`（清 `sg.elem`、`sg.success = false`）并将对应 `gp` 压入局部 `glist`；释放 `hchan.lock` 后再遍历 `glist` 批量 `goready`。醒来的接收者返回 `(true, false)`（零值 + `ok=false`），醒来的发送者见 `!mysg.success` 后各自触发 `panic("send on closed channel")`。若关闭时缓冲区仍有残留数据（`qcount > 0`），`chanrecv` 会继续按 FIFO 读尽余量并返回 `ok == true`，直至排空才返回零值 [[2]](https://go.dev/ref/spec)[[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。

![channel 从开放进入关闭后不可写但可排空](assets/13-channel/fig-06.svg)

---

## 第 3 章 · 多路复用与吞吐算术：`selectgo` 锁序、吞吐实测与 FIFO vs 非公平实验

单个 channel 收发仅涉一把锁，而 `select` 允许单协程同时监听至多 65,536 个分支（`runtime/select.go` 限制 `ncases <= 65536` 控制栈数组体积） [[6]](https://github.com/golang/go/blob/go1.26.1/src/runtime/select.go)。编译器对 `select` 的脱糖见 [GS-09](./09-for-range-select.md)，本章剖析 `selectgo` 在多把 `hchan.lock` 上的协调协议，并用两组算例量化缓冲吞吐与 FIFO 权衡。

### 3.1 `selectgo` 在 `hchan` 上的三趟执行与共享通道锁串行化

`selectgo` 将发送分支排在 `[0, nsends)`、接收分支排在 `[nsends, ncases)`，执行「两序 + 三趟」 [[6]](https://github.com/golang/go/blob/go1.26.1/src/runtime/select.go)：

1. **剔除 `nil` 并生成双序**：跳过 `cas.c == nil` 分支（把通道置 `nil` 动态禁用分支因此零锁开销）。对其余通道，用 Fisher-Yates 洗牌配合 `cheaprandn` 生成随机轮询序 `pollorder`（消除分支位置偏置），同时按 `hchan` 地址 `c.sortkey()` 原地堆排序生成加锁序 `lockorder`（保证 $`O(n \log n)`$ 时间与常数栈深） [[6]](https://github.com/golang/go/blob/go1.26.1/src/runtime/select.go)。
2. **全局一致加锁 `sellock`**：沿 `lockorder` 升序逐一加锁并去重，杜绝 AB-BA 死锁。
3. **Pass 1（随机轮询就绪）**：按 `pollorder` 查是否有就绪分支，命中即完成操作并逆序 `selunlock` 返回；全未就绪且 `!block`（含 `default`）则解锁返回 `-1`。
4. **Pass 2（全分支入队与休眠）**：沿 `lockorder` 为每个有效分支申请 `sudog`（`isSelect = true`），串入 `gp.waiting` 并挂入各通道等待队列，置 `parkingOnChan` 后调用 `gopark(selparkcommit, ...)`，由 `selparkcommit` 沿 `gp.waiting` 逐一解开全部通道锁。
5. **Pass 3（唤醒裁决与退队清理）**：任何对端从 `waitq.dequeue()` 弹出 `isSelect` 节点时，通过 `sgp.g.selectDone.CompareAndSwap(0, 1)` 竞态裁决——仅唯一胜出者领走协程，落败者继续向后摘取 [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。被唤醒的 `selectgo` 重调 `sellock`，沿 `lockorder` 将未中标分支的 `sudog` 逐个 `dequeueSudoG` 并归还，解锁后返回中标下标 [[6]](https://github.com/golang/go/blob/go1.26.1/src/runtime/select.go)。

这套「先锁全部分支、再查是否就绪」的协议暗含一条性能陷阱：只要热循环的 `select` 里混入一个全局共享但永不关闭的空闲通道（如 `<-srv.shutdownCh`），即便其他私有通道每次 Pass 1 都命中，每轮循环仍会把那把共享空闲通道的 `hchan.lock` 加解锁一次，把多核私有并行强行串行化在单条缓存行上 [[15]](https://github.com/golang/go/issues/20351)。

### 3.2 算例一：有缓冲 vs 无缓冲吞吐与 `chan`/`Mutex`/`atomic` 基线对照

在本地 Go 1.26.1（`darwin/arm64`，Apple M4 Pro，14 核 `GOMAXPROCS=14`）实测微基准（`-benchtime=500ms -count=3` 取中位数，比率由 `calc/13.py` 复算）：

| 基准场景（Go 1.26.1，14 P） | 中位延迟（ns/op） | 吞吐（M ops/s） | 相对倍率对照 | 关键开销来源 |
|---|---:|---:|---|---|
| 1 对 1 无缓冲 `make(chan int)` | 89.08 | 11.23 | 基线 1.00× | 频繁 `gopark`/`goready` 握手 + `sendDirect` 跨栈写入 |
| 1 对 1 有缓冲 `make(chan int, 64)` | 22.67 | 44.11 | 快 3.93× | 批量读写环形槽，跳过绝大多数休眠唤醒 |
| 1 对 1 有缓冲 `make(chan int, 1024)` | 23.35 | 42.83 | 快 3.81× | 64 槽已摊平调度，瓶颈转为单把 `hchan.lock` |
| 单协程缓冲 `chan int(1)` 收+发 | 14.44 | 69.25 | 相对 `Mutex` 慢 4.39× | 两次锁操作 + 下标维护 + 内存拷贝 |
| 单协程 `sync.Mutex` 两轮锁+读写 | 3.29 | 303.95 | 相对 `atomic` 慢 9.68× | 无竞争快路径仅单条原子 CAS（见 [GS-14](./14-sync-primitives.md)） |
| 单协程 `atomic.Int64` 写+读 | 0.34 | 2,941.18 | 比 `chan` 快 42.5× | 单条硬件内存序指令，无锁无调度 |
| 14 P `SelectPrivate`（全私有通道） | 3.37 | 296.74 | 14 核近线性扩展 | 每核操作私有 `hchan`，零跨核争用 |
| 14 P `SelectShared`（含 1 共享空闲） | 54.65 | 18.30 | 慢 16.2× | `sellock` 迫使 14 核串行争抢共享空闲通道锁 |

两条实测结论清晰可见：缓冲从 0 增至 64 提速 3.93×（11.23 → 44.11 M/s），再增至 1,024 不再受益；无竞争状态保护下，channel 比 `sync.Mutex` 慢 4.39×、比 `atomic.Int64` 慢 42.5×。

![有缓冲、无缓冲、nil 与 select 四类行为与成本](assets/13-channel/fig-07.svg)

### 3.3 算例二：N 个 sender 1 个 receiver 的 FIFO vs 非公平（drive-by）实验

第一步，在 Go 1.26.1 实测严格排队序：填满 `make(chan int, 1)` 后依次阻塞 0..15 共 16 个发送协程于 `sendq`，单接收者排空记录顺序：

```text
FIFO verify (N=16, cap=1): order=[0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15] inversions=0
```

16 个阻塞发送者零逆序交付（`inversions = 0`）。8 发送者对 1 接收者持续压入 200,000 条消息时，有缓冲（`cap=16`）吞吐 5.93 M/s（发送者份额最大/最小比 1.47×），无缓冲（`cap=0`）吞吐 2.82 M/s 但份额比收窄至 1.13×。

第二步，用 `calc/13.py` 的确定性离散事件模型（种子 42，N=8 发送者、1 接收者、20,000 轮）对照 Go 1.6+ FIFO 直接交接与 Go 1.6 前（`#11506`）过路插队模型（热发送者以 65% 概率抢在刚被唤醒的队头前拿锁占槽）：

| 排队策略（N=8 发 1 收，20,000 轮） | P50 等待（轮） | P99 等待（轮） | 最大等待（轮） | 唤醒遭插队退回率 | 发送者份额比 |
|---|---:|---:|---:|---:|---:|
| Go 1.6+ FIFO 直接交接（`#11506`） | 8 | 8 | 8 | 0.0% | 1.00× |
| Go 1.6 前过路插队（`barge_prob=0.65`） | 1 | 63 | 147 | 64.7% | 1.06× |

非公平插队虽让热发送者 P50 压到 1 轮，但 64.7% 的唤醒遭插队退回队尾，P99 等待跳至 63 轮（7.9×）、最大等待达 147 轮（18.4×）。这正是 Russ Cox 在 `#11506` 指出连接池或限流通道里单个协程会被无限期饿死的根因 [[10]](https://github.com/golang/go/issues/11506)。

---

## 第 4 章 · 从 `hchan.lock` 到无锁化提案：为什么 Go 1.26 没选 lock-free，而是重构了底层锁

Go 团队并非没有尝试过无锁化，而是造出原型、跑出 23% 提速后，因 FIFO 公平性与 `select` 复杂度止步，最终在 Go 1.24 改走「保留 `hchan.lock`、重造 `runtime.mutex`」的务实路线。

### 4.1 Dmitry Vyukov 的「Go channels on steroids」（`#8899`）与为何止步 `Unplanned`

2014 年 1 月，Dmitry Vyukov 发表设计文档《Go channels on steroids》 [[8]](https://docs.google.com/document/d/1yIAYmbvL3JxOKOjuCyon7JhW4cSv1wy5hC0ApeGMV9s/pub)，同年 10 月提 `golang/go#8899` 与原型 `CL 12544043` [[9]](https://github.com/golang/go/issues/8899)。文档首先把「彻底无锁」列为 Non-goals（彻底无锁反而拖慢常见路径），主张将通道内部分成三类——仍用互斥锁直传的同步通道、基于有界 MPMC 队列的异步缓冲通道、以及占 $`O(1)`$ 内存的零大小 `chan struct{}` 信号量——其中缓冲通道为每个槽位附带轮次计数（lap count，偶数可写、奇数可读），收发双方通过 CAS 推进全局游标绕开互斥锁 [[8]](https://docs.google.com/document/d/1yIAYmbvL3JxOKOjuCyon7JhW4cSv1wy5hC0ApeGMV9s/pub)。Vyukov 在曾因性能弃用 channel 的真实应用上测出 23% 端到端提速 [[9]](https://github.com/golang/go/issues/8899)。

2015 年 4 月 Russ Cox 将 `#8899` 归入 `Unplanned`，截至 Go 1.26 仍未合入，原因有三：

1. **与 Go 1.6 FIFO 直接交接冲突**：Vyukov 异步队列唤醒消费者后任其平等竞争、抢输重睡 [[8]](https://docs.google.com/document/d/1yIAYmbvL3JxOKOjuCyon7JhW4cSv1wy5hC0ApeGMV9s/pub)；Go 1.6 落地 `#11506`（Keith Randall `CL 16740`）强制 FIFO 后，Vyukov 明确回复该算法已不匹配新公平语义 [[9]](https://github.com/golang/go/issues/8899)[[10]](https://github.com/golang/go/issues/11506)。
2. **`select` 多路原子等待难以验证**：多通道异构监听、至多一分支成交、其余退队且不与 `close`/栈收缩竞态的无锁状态机极易隐藏活锁，Shenghou Ma（`minux`）在 `#8899` 评论中直指若引入更多无锁运行时代码应先建立并同步维护 SPIN 形式化模型 [[9]](https://github.com/golang/go/issues/8899)。
3. **Go 1.18–1.26 仅吸收低风险快路径**：运行时仅保留了非阻塞失败无锁快路径（`full`/`empty` + `atomic.Load`） [[5]](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)。

墙内未开的方案却在 Rust 生态落地：Rust 的 `crossbeam-channel`（`flavors/array.rs`）与标准库有界 MPMC 通道直接在文件头注明实现源自 Dmitry Vyukov 的有界 MPMC 队列与《Go channels on steroids》 [[25]](https://github.com/crossbeam-rs/crossbeam/blob/master/crossbeam-channel/src/flavors/array.rs)。

### 4.2 Go 1.24 `spinbitmutex`（`#68578`）：把 14.0× 多核悬崖拉平至 1.41×

2024 年 7 月，Rhys Hiltner 在 `golang/go#68578` 用 `runtime` 的 `BenchmarkChanContended`（100 发 + 100 收共 200 对 `lock2`/`unlock2`，无通道阻塞）剖析了 Go 1.23 的多核悬崖（Linux `amd64` Intel i7-13700H，复算见 `calc/13.py`） [[19]](https://github.com/golang/go/issues/68578)：1 核 3.167 µs/op，4 核 6.527 µs/op（吞吐减半），8 核 13.96 µs/op（再减半），12 核 29.16 µs/op，20 核恶化至 44.36 µs/op（退化 14.0×）；在 1.78 s 墙钟里，20 条线程消耗 31.32 s CPU，其中 27.74 s（88.6%）全耗在 `runtime.lock2`（仅 `procyield` 空转占 19.50 s） [[19]](https://github.com/golang/go/issues/68578)。

元凶是临界区与自旋的 428.6× 错配：Rhys Hiltner 在 M1 `darwin/arm64` 上初测一次无竞争通道临界区约 14 ns，旧版 `lock2` 睡前自旋耗时却约 6,000 ns；且旧版 `unlock2` 不检查是否已有线程在自旋就无条件唤醒休眠者 [[19]](https://github.com/golang/go/issues/68578)。20 核下平均每 221.8 ns 触发一次 `unlock2`，不断把休眠线程拉进 6,000 ns 空转风暴，持续冲击 `hchan.lock` 同一条缓存行。

Go 1.24 落地的 `spinbitmutex`（`src/runtime/lock_spinbit.go`，Go 1.24 曾提供 `GOEXPERIMENT=nospinbitmutex` 回退，Go 1.26 已成唯一实现）把四组状态塞进同一个 8 B `uintptr` [[7]](https://github.com/golang/go/blob/go1.26.1/src/runtime/lock_spinbit.go)[[21]](https://go.dev/doc/go1.24)：

- **bit 0 (`mutexLocked = 0x001`) 与 bit 1 (`mutexSleeping = 0x002`)**：快路径直接对低字节执行 8 位原子 swap；
- **bit 8 (`mutexSpinning = 0x100`)**：自旋许可 try-lock，至多授权 1 条等待 M 自旋，其余直接入睡，将缓存行争用从 $`O(P)`$ 压至 $`O(1)`$；`unlock2` 见 bit 8 已置位即跳过冗余唤醒 [[7]](https://github.com/golang/go/blob/go1.26.1/src/runtime/lock_spinbit.go)；
- **bit 9 (`mutexStackLocked = 0x200`) 与高位 M 指针**：保护休眠单链表栈，并按 `mutexTailWakePeriod = 16` 周期唤醒队尾防饥饿（仅 `&sched.lock` 例外仍全自旋） [[7]](https://github.com/golang/go/blob/go1.26.1/src/runtime/lock_spinbit.go)。

本地 Go 1.26.1（Apple M4 Pro，14 核）重跑 `BenchmarkChanContended`：1 核 1,544 ns/op，2 核 1,890 ns/op，4 核 2,111 ns/op，8 核 2,205 ns/op，14 核 2,180 ns/op（仅慢 1.41×，4 核起彻底走平）。Go 1.24 发布说明记录包含 Swiss Table、小对象分配与新版运行时互斥锁在内的优化平均压低 2%–3% CPU 开销 [[21]](https://go.dev/doc/go1.24)。

![无锁提案因 FIFO 搁浅，Go 1.24 改重造底层锁](assets/13-channel/fig-08.svg)

### 4.3 并发原语选型：何时用 `channel`、`sync.Mutex` 或 `sync/atomic`

选型落到三条可检验边界：
- **并发编排（所有权移交、`select` 多路取消、超时与有界背压管道）**：选 `channel`，超时结果通道留容量 1 或配 `select <-ctx.Done()` 防泄漏。
- **保护共享复合状态（缓存、map、连接表）**：选 `sync.Mutex` / 分片锁（单协程比 channel 快 4.39×，细节见 [GS-14](./14-sync-primitives.md)）。
- **单字标量状态（计数、开关、配置指针热切）**：选 `sync/atomic`（0.34 ns/op，比 channel 快 42.5×）。
- **避开两类高并发反模式**：用单个全局 `chan struct{}` 当跨数十核细粒度信号量，以及把全局低频空闲通道塞进高频连接循环的 `select`。

![并发原语选型：何时用 channel、Mutex 或 atomic](assets/13-channel/fig-09.svg)

---

## 第 5 章 · 典型故障与公开事故：共享 `select` 锁竞争、48 核信号量阻塞与百万级协程泄漏

### 【公开事故】Kubernetes 升级 Go 1.8 性能回归（`k8s#45216` / `go#20351`）：共享空闲通道让 64 核 `select` 慢 46.9×

2017 年 5 月 2 日，`kubernetes/kubernetes#45216` 报告升级 Go 1.8.1 后 `kubemark-scale` 大规模压测全线超时，创建服务阶段耗时拉长约 2 倍 [[14]](https://github.com/kubernetes/kubernetes/issues/45216)。Brad Fitzpatrick 与 Tom Bergan 在 `golang/go#20351` 查明：Go 1.8 为 `net/http.Server.Shutdown` 新增了全局共享关闭 channel，所有活跃 HTTP/2 连接主循环都在高频 `select` 中监听该通道 [[15]](https://github.com/golang/go/issues/20351)。哪怕全程未停机、`idleShared` 从未就绪，`selectgo` 每次仍将其 `hchan.lock` 纳入 `sellock` 加解锁，导致多核剧烈串行化（比率见 `calc/13.py`） [[15]](https://github.com/golang/go/issues/20351)：

| `GOMAXPROCS` | `BenchmarkSelectPrivate`（ns/op） | `BenchmarkSelectShared`（ns/op） | 共享相对私有减速 |
|---:|---:|---:|---:|
| 1 | 192.0 | 194.0 | 1.0× |
| 4 | 49.3 | 395.0 | 8.0× |
| 8 | 25.5 | 449.0 | 17.6× |
| 16 | 13.8 | 354.0 | 25.7× |
| 32 | 7.07 | 320.0 | 45.3× |
| 64 | 6.31 | 296.0 | 46.9× |

64 核上私有通道并行提速 30.4× 至 6.31 ns/op，共享通道反停在 296 ns/op（慢 46.9×）；即便在带 `spinbitmutex` 的 Go 1.26.1（14 核）重测，共享通道依然慢 16.2×（54.65 ns vs 3.37 ns）。`http2` 侧最终规避了热 `select` 共享单通道写法，高频循环改用原子标志或独立连接关闭通道。

### 【公开事故】48 核 HTTP 服务单 channel 信号量拖垮全部 P（`go#57070` / `go#68578`）

2022 年 12 月，Rhys Hiltner 在 `golang/go#57070` 披露了一起生产 HTTP 服务的尾延迟故障（Go 1.19.3，Linux `amd64`，48 硬件线程、`GOMAXPROCS=48`） [[18]](https://github.com/golang/go/issues/57070)。为限制单个大请求瞬间扇出数百条协程耗尽下游资源，代码为每个请求创建一个带缓冲 `chan struct{}` 作信号量。大请求突刺期，原本 100 µs 的任务在 Execution Trace 中连续霸占 P 超 1 ms，CPU 采样堆积在 `runtime.lock2` 与 `runtime.futex`，连独立无竞争的小请求也被饿死 [[18]](https://github.com/golang/go/issues/57070)。

原因在于 700+ 协程经工作窃取迅速铺满全部 48 个 P，所有 P 同时撞向同一把 `chan struct{}` 锁；由于 P 在把 G 塞进 `sendq` 前无法脱身去跑小请求，而入队前又需先抢到 `hchan.lock`，全机 48 个 P 集体陷入 `lock2` 自旋泥潭 [[18]](https://github.com/golang/go/issues/57070)[[19]](https://github.com/golang/go/issues/68578)。该案推动了 Go 1.24 `spinbitmutex` 落地；应用侧治本方法是「先取令牌再建协程」或使用固定 worker 池，而非无界建协程再争抢同一把通道锁。

### 【公开事故】Uber 7,500 万行 Go 仓库与 etcd 的 channel 协程泄漏（ASPLOS 2019 / CGO 2024 / Go 1.26–1.27）

ASPLOS 2019 论文（Tu、Liu、Song、Zhang）审计 Docker、Kubernetes、etcd、CockroachDB、gRPC、BoltDB 的 171 个真实并发 bug，发现约 58% 的阻塞类缺陷源于消息传递而非共享内存锁 [[16]](https://doi.org/10.1145/3297858.3304069)。Uber 团队（Georgian-Vlad Saioc、Milind Chabbi 等）在 CGO 2024 论文中披露了 7,500 万行 Go 仓库、2,500+ 微服务的治理数据：单元测试接入 `uber-go/goleak` 清出 857 个历史局部死锁（partial deadlock）并在一年内拦截约 260 个新泄漏；生产轻量工具 LeakProf 又检出 24 个线上泄漏并修复 21 个，使部分服务获得最高 34% 提速与 9.2× 内存缩减 [[17]](https://arxiv.org/abs/2312.12002)。

2026 年 9 月 Go 官方博客介绍 `goroutineleak` 剖析器（Go 1.26 以 `GOEXPERIMENT=goroutineleakprofile` 实验提供，Go 1.27 正式发布）时，同步复盘了 Uber 生产服务与 etcd 的代表性通道泄漏 [[23]](https://go.dev/doc/go1.26)[[24]](https://go.dev/blog/goroutine-leak-profiles)：Uber 案例中主协程遇首个错误提前返回，导致向无缓冲结果通道发送的其余 worker 永久阻塞；etcd 案例中 `Status()` 向无缓冲 `n.status` 发送应答通道时，恰好遭遇 `Stop()` 与 `run()` 握手关闭 `done` 退出，令 `Status()` 永久挂死 [[24]](https://go.dev/blog/goroutine-leak-profiles)。`goroutineleak` 借 GC 可达性标记判定「阻塞目标从所有可运行协程与全局根均不可达」，以极低误报精准定位泄漏栈 [[23]](https://go.dev/doc/go1.26)[[24]](https://go.dev/blog/goroutine-leak-profiles)。

### 【示意】无缓冲超时发送泄漏：0.2% 超时率在 24 小时堆出 345,600 条僵尸协程

以下为按机制构造的示意场景，数字为算例（复算见 `calc/13.py`）：

某 API 聚合服务以 2,000 req/s 运行，每请求启 1 条协程查下游并向无缓冲 `resCh := make(chan *Resp)` 写入约 1.5 KiB 响应，主协程经 `select` 配 `<-ctx.Done()` 做超时早退。即使超时率仅 0.2%，每秒仍稳态泄漏 $`2{,}000 \times 0.2\% = 4.0`$ 条阻塞协程。单条协程钉住 2 KiB 栈 + 384 B 元数据（`g`/`sudog`/112 B `hchan`）+ 1.5 KiB 响应共 3,968 B；连续运行 24 小时（86,400 s）累积 345,600 条不可回收协程，吞掉 1.28 GiB 活堆；按每栈 1.5 µs 示意扫描耗时算，每轮并发 GC 额外多扫 518.4 ms CPU 栈根，持续推高 Mark Assist 延迟（见 [GS-17](./17-gc-mark-barrier.md)）。把 `resCh` 改为容量 1 的 `make(chan *Resp, 1)` 或在发送端也 `select <-ctx.Done()`，泄漏即归零。

---

## 第 6 章 · Runbook：线上 channel 泄漏、锁竞争与死锁排查清单

值班面对 goroutine 数单调爬升、CPU 堆积在 `runtime.lock2`/`futex` 或通道阻塞尾延迟告警时，按以下 12 项逐一核查：

- [ ] **抓 `goroutine` 聚合剖面定位阻塞栈**：执行 `curl -s 'http://127.0.0.1:6060/debug/pprof/goroutine?debug=1' | head -n 80`。若单个 `[chan send]`/`[chan receive]`/`[select]` 栈聚集超 1,000 条且 10 分钟内持续单调增长，优先审计该处超时与早退分支。
- [ ] **在 Go 1.26+ 启用 `goroutineleak` 剖析器精准抓漏**：测试或灰度环境用 `GOEXPERIMENT=goroutineleakprofile go build`（Go 1.27+ 默认可用），采集 `curl -s 'http://127.0.0.1:6060/debug/pprof/goroutineleak' -o leak.prof && go tool pprof -top leak.prof` [[23]](https://go.dev/doc/go1.26)[[24]](https://go.dev/blog/goroutine-leak-profiles)。凡入榜阻塞点均属不可达泄漏，补缓冲 1 或 `<-ctx.Done()` 退出路径。
- [ ] **监控 `runtime/metrics` 协程水位斜率**：观察 `/sched/goroutines:goroutines` 相对 QPS 的比值；无流量增长时连续 3 小时净增超 10.0% 或超基线 3×，抓两份间隔 15 分钟的 `debug=2` 快照做 diff。
- [ ] **开启 Block Profile 量化通道等待时长**：排障实例临时设 `runtime.SetBlockProfileRate(1000)`（采完恢复 0），运行 `go tool pprof -top 'http://127.0.0.1:6060/debug/pprof/block'`。若 `chanrecv`/`chansend`/`selectgo` 居前 3 且单次等待占 P99 预算超 20.0%，核查消费速率与缓冲容量。
- [ ] **查 CPU Profile 定位 `hchan.lock` / `lock2` 竞争**：执行 `go tool pprof -top 'http://127.0.0.1:6060/debug/pprof/profile?seconds=30'` 并 `pprof -peek runtime.lock2`。若 `lock2`/`procyield`/`futex` 合计超 10.0% 且调用链源自 `chansend`/`chanrecv`/`selectgo`，定位并拆分热点通道 [[18]](https://github.com/golang/go/issues/57070)[[19]](https://github.com/golang/go/issues/68578)。
- [ ] **扫描热循环 `select` 中的共享空闲 channel**：检查每秒执行超 100,000 次的连接/worker 循环，若 `select` 混入全局共享 `shutdown`/`stop` 通道，改用 `atomic.Bool` 快检或每连接独立通道，并用 `go test -bench -cpu=1,4,16` 复验多核扩展 [[15]](https://github.com/golang/go/issues/20351)。
- [ ] **审计 `chan struct{}` 信号量的协程扇出顺序**：排查是否存在先 `for` 循环创建数百条协程再共同向单通道发令牌的写法；改为建协程前先取令牌，或换用固定 worker 池与 `errgroup.SetLimit` [[18]](https://github.com/golang/go/issues/57070)。
- [ ] **升级 Go 1.24+ 获取 `spinbitmutex` 锁优化**：对仍跑 Go ≤1.23 且在 ≥16 核上出现通道锁退化的服务，升级至 Go 1.24+ 并核验未残留 `GOEXPERIMENT=nospinbitmutex` [[19]](https://github.com/golang/go/issues/68578)[[21]](https://go.dev/doc/go1.24)。
- [ ] **用 `go tool trace` 核对通道入口 P 占用异常**：抓 5 秒 trace `curl -s 'http://127.0.0.1:6060/debug/pprof/trace?seconds=5' -o trace.out && go tool trace trace.out`。若常态 100 µs 协程在通道收发处连续占 P 超 1.0 ms，优先排查单通道跨核锁争用。
- [ ] **排查大容量通道滞留含指针对象**：对容量超 1,000 且元素含指针的通道，用 `pprof -sample_index=inuse_space` 核对常驻堆占用；能传整型 ID 或值类型时尽量走 `noscan` 连续分配以减轻 GC 扫描。
- [ ] **在单测接入 `uber-go/goleak` 与 `testing/synctest`**：并发包 `TestMain` 引入 `goleak.VerifyTestMain(m)` 阻断回归泄漏 [[17]](https://arxiv.org/abs/2312.12002)；Go 1.25+ 用 `testing/synctest.Test` 在虚拟时钟泡泡内确定性验证超时取消路径 [[22]](https://go.dev/doc/go1.25)。
- [ ] **用 `-race` 复核 `close(ch)` 唯一关闭者约束**：运行 `go test -race ./...`，确认仅由唯一发送方（或关闭协调者）调用 `close(ch)`，多发送方退场改由接收方关闭独立 `done` 通道，消除 `send on closed channel` 与重复关闭 panic [[2]](https://go.dev/ref/spec)。

---

## 延伸阅读

本书相邻章节：
- `select` 编译器脱糖（0/1 分支优化）与 `for-range` 通道迭代：[GS-09｜语言机制｜for-range、select 与 make/new](./09-for-range-select.md)
- `gopark`/`goready` 与本地/全局运行队列、工作窃取调度：[GS-11｜调度同步｜GMP：goroutine 是怎么被安排上的](./11-gmp-scheduler.md)
- 异步抢占、`sysmon` 与网络轮询器唤醒路径：[GS-12｜调度同步｜抢占、sysmon 与 netpoller](./12-preemption-sysmon.md)
- `sync.Mutex` 饥饿模式、`WaitGroup`、`atomic` 与 `sync.Pool`：[GS-14｜调度同步｜Mutex、WaitGroup、atomic、Pool](./14-sync-primitives.md)
- Go 1.23 同步 `timer` 通道重构与 `context` 取消树：[GS-15｜调度同步｜timer、context 与取消传播](./15-timer-context.md)
- 混合写屏障原理（`sendDirect` 跨栈写入为何依赖 `typeBitsBulkBarrier`）：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md)
- `pprof`（`goroutine`/`block`/`mutex`）与 `go tool trace` 实操：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)

兄弟书稿延伸阅读：
- Go 生产协程泄漏与互斥锁饥饿排查演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)
- CPU 缓存行 MESI 一致性与伪共享硬件基础：[SRE-System · CPU 与缓存硬件基础](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)
- 线上 Go 服务运行时 GC、调度与容量治理：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- 生产持续剖析与运行时可观测体系：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)

---

## 参考文献

[1] C. A. R. Hoare. Communicating sequential processes, Communications of the ACM 21(8), pp. 666-677 (1978) [https://doi.org/10.1145/359576.359585](https://doi.org/10.1145/359576.359585)

[2] The Go Authors. The Go Programming Language Specification: Channel types, Send statements, Receive operator, Close (2026) [https://go.dev/ref/spec](https://go.dev/ref/spec)

[3] The Go Authors. The Go Memory Model: Channel communication (2022) [https://go.dev/ref/mem](https://go.dev/ref/mem)

[4] Andrew Gerrand (The Go Blog). Share Memory By Communicating (2010) [https://go.dev/blog/codelab-share](https://go.dev/blog/codelab-share)

[5] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/chan.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/chan.go)

[6] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/select.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/select.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/select.go)

[7] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/lock_spinbit.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/lock_spinbit.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/lock_spinbit.go)

[8] Dmitry Vyukov. Go channels on steroids (Design Document) (2014) [https://docs.google.com/document/d/1yIAYmbvL3JxOKOjuCyon7JhW4cSv1wy5hC0ApeGMV9s/pub](https://docs.google.com/document/d/1yIAYmbvL3JxOKOjuCyon7JhW4cSv1wy5hC0ApeGMV9s/pub)

[9] Dmitry Vyukov. golang/go#8899: runtime: lock-free channels (2014) [https://github.com/golang/go/issues/8899](https://github.com/golang/go/issues/8899)

[10] Russ Cox, Keith Randall. golang/go#11506: runtime: make sure blocked channels run operations in FIFO order (2015) [https://github.com/golang/go/issues/11506](https://github.com/golang/go/issues/11506)

[11] The Go Authors. Go 1.6 Release Notes (2016) [https://go.dev/doc/go1.6](https://go.dev/doc/go1.6)

[12] The Go Authors. Go 1.8 Release Notes (2017) [https://go.dev/doc/go1.8](https://go.dev/doc/go1.8)

[13] Kavya Joshi. GopherCon 2017: Understanding Channels (Slides) (2017) [https://github.com/gophercon/2017-talks/tree/master/KavyaJoshi-UnderstandingChannels](https://github.com/gophercon/2017-talks/tree/master/KavyaJoshi-UnderstandingChannels)

[14] Kubernetes Contributors. kubernetes/kubernetes#45216: Upgrade to Go 1.8 resulted in significant performance regression (2017) [https://github.com/kubernetes/kubernetes/issues/45216](https://github.com/kubernetes/kubernetes/issues/45216)

[15] Brad Fitzpatrick, Dmitry Vyukov. golang/go#20351: runtime: select on a shared channel is slow with many Ps (2017) [https://github.com/golang/go/issues/20351](https://github.com/golang/go/issues/20351)

[16] Tengfei Tu, Xiaoyu Liu, Linhai Song, Yiying Zhang. Understanding Real-World Concurrency Bugs in Go, ASPLOS '19, pp. 865-878 (2019) [https://doi.org/10.1145/3297858.3304069](https://doi.org/10.1145/3297858.3304069)

[17] Georgian-Vlad Saioc, Milind Chabbi, et al. Unveiling and Vanquishing Goroutine Leaks in Enterprise Microservices, CGO 2024 / arXiv:2312.12002 (2023) [https://arxiv.org/abs/2312.12002](https://arxiv.org/abs/2312.12002)

[18] Rhys Hiltner. golang/go#57070: runtime: contention on a single channel can consume all Ps (2022) [https://github.com/golang/go/issues/57070](https://github.com/golang/go/issues/57070)

[19] Rhys Hiltner, Michael Knyszek. golang/go#68578: runtime: improve scaling of lock2 (2024) [https://github.com/golang/go/issues/68578](https://github.com/golang/go/issues/68578)

[20] The Go Authors. Go 1.23 Release Notes: Timer changes (2024) [https://go.dev/doc/go1.23](https://go.dev/doc/go1.23)

[21] The Go Authors. Go 1.24 Release Notes: Runtime spinbitmutex (2025) [https://go.dev/doc/go1.24](https://go.dev/doc/go1.24)

[22] The Go Authors. Go 1.25 Release Notes: New testing/synctest package (2025) [https://go.dev/doc/go1.25](https://go.dev/doc/go1.25)

[23] The Go Authors. Go 1.26 Release Notes: Experimental goroutine leak profile (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[24] Vlad Saioc (The Go Blog). Goroutine Leak Profiles (2026) [https://go.dev/blog/goroutine-leak-profiles](https://go.dev/blog/goroutine-leak-profiles)

[25] Crossbeam Contributors. crossbeam-channel/src/flavors/array.rs (Bounded MPMC channel citing Dmitry Vyukov's Go channels on steroids) (2024) [https://github.com/crossbeam-rs/crossbeam/blob/master/crossbeam-channel/src/flavors/array.rs](https://github.com/crossbeam-rs/crossbeam/blob/master/crossbeam-channel/src/flavors/array.rs)

[26] draveness. Go 语言设计与实现（截至 Go 1.14，[books] 源码地图） (2020) [https://draven.co/golang/](https://draven.co/golang/)

[27] Changkun Ou (golang.design). Go 语言原本（持续更新至 Go 1.26，[books] 源码地图） (2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-12｜调度同步｜抢占、sysmon 与 netpoller](./12-preemption-sysmon.md) · [目录](./README.md) · 下一篇：[GS-14｜调度同步｜Mutex、WaitGroup、atomic、Pool](./14-sync-primitives.md)
