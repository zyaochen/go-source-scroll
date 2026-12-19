# GS-14｜调度同步｜Mutex、WaitGroup、atomic、Pool

> **一句话**：Go 的 `sync` 与 `sync/atomic` 包把用户态同步收口在四类核心原语上——用单字双模式状态机让 `Mutex` 在吞吐与公平间以 1.0 ms 切换，用负偏移与打包计数把 `RWMutex`、`WaitGroup`、`Once` 的无竞争快路径压成单条原子指令，用顺序一致内存模型界定 `atomic` 的可见性边界，再用每 P 私有槽加 `victim` 过渡池让 `sync.Pool` 扛过 GC 清空而不引发分配尖刺。
>
> 🎯 **这篇文档解决什么问题**：
> - 96 核服务仅占 1% 的短互斥临界区，在 Go 1.9 并发升到 46 个协程时吞吐从 38× 掉到 5×，且并发回落前无法自愈；
> - DNS 或网络代理服务通过全部单测与并发压测，灰度几分钟后却在后台定时重载触发瞬间全量卡死；
> - 用 `sync.Pool` 复用 `*bytes.Buffer` 降分配，几轮突发大请求过后，即使后续全是 1 KiB 小请求，2.5 GiB 堆内存仍被钉死 35 轮 GC；
> - 用 `atomic.CompareAndSwap` 自写「单次初始化」或把多字段拆成多次 `atomic.Store`，偶发读到半初始化对象。
>
> 使用方式：第 1 章解剖 `sync.Mutex` 32 位位段、饥饿模式、`runtime/sema.go` 与 N=1/4/64 扩展算术；第 2 章拆解 `RWMutex`、`WaitGroup` 与 `Once`；第 3 章厘清 `sync/atomic` 内存模型与强类型 API；第 4 章追踪 `sync.Pool` 每 P 拓扑、`victim` 算术与选型决策；第 5 章复盘 Go `#33747`、Cloudflare RRDNS、Cilium `#29078` 与 `#23199`/`#17953`。值班排障直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Mutex 把锁、唤醒、饥饿与等待计数压进单 32 位字，以 1.0 ms 切分吞吐与公平**：Go 1.26 `internal/sync/mutex.go` 用单个 `int32` 编码 `mutexLocked`（bit 0）、`mutexWoken`（bit 1）、`mutexStarving`（bit 2）与 29 位 `waiters`（有符号上限 268,435,455），无竞争快路径仅需内联 `CAS(0 -> 1)` [[15]](https://github.com/golang/go/blob/master/src/internal/sync/mutex.go)。Go 1.9 为治理 `#13086` 中等待协程超 100 秒抢不到锁的不公平引入 1.0 ms 饥饿模式 [[6]](https://go.dev/doc/go1.9)[[23]](https://github.com/golang/go/issues/13086)；Go 1.14 在 `runtime/sema.go` 加入 `goyield()` 直交 P，消除了 `#33747` 里 96 核 60–70 µs 交接引发的 38× 到 5× 吞吐坍塌 [[8]](https://go.dev/doc/go1.14)[[21]](https://github.com/golang/go/blob/master/src/runtime/sema.go)[[26]](https://github.com/golang/go/issues/33747)。
- **RWMutex 写者优先以负偏移阻断新读者，WaitGroup 64 位状态兼顾 synctest 泡泡**：`sync.RWMutex` 借 `readerCount.Add(-1<<30)`（`rwmutexMaxReaders = 1,073,741,824`）阻断新 `RLock()` 防写者饿死，也令递归 `RLock` 或漏 `RUnlock` 在写锁抵达时必然死锁 [[16]](https://github.com/golang/go/blob/master/src/sync/rwmutex.go)[[27]](https://blog.cloudflare.com/creative-foot-shooting-with-go-rwmutex/)[[28]](https://github.com/cilium/cilium/issues/29078)。`sync.WaitGroup` 将 32 位 `counter`、1 位 `waitGroupBubbleFlag`（`0x8000_0000`）与 31 位 `waiters` 打包进单个 `atomic.Uint64`，Go 1.25 新增 `WaitGroup.Go(f)` 从 API 消除 `Add`/`Done` 错配 [[14]](https://go.dev/doc/go1.25)[[17]](https://github.com/golang/go/blob/master/src/sync/waitgroup.go)。
- **`sync/atomic` 全局顺序一致，`Once` 靠 `Mutex` 守住完成语义**：Go 1.19 修订内存模型后规定，所有 `sync/atomic` 操作按顺序一致（SeqCst）序列生效，A 被 B 观测即 A `synchronizes before` B，并推出 `atomic.Int64` 与泛型 `atomic.Pointer[T]` 自动保障 64 位对齐 [[3]](https://go.dev/ref/mem)[[10]](https://go.dev/doc/go1.19)[[22]](https://github.com/golang/go/blob/master/src/sync/atomic/doc.go)。`sync.Once` 将 `done atomic.Bool` 置结构体首位实现零偏移内联快路径，慢路径借 `Mutex` 把 `done.Store(true)` 延至 `f()` 返回后，确保并发调用者在初始化结束前绝不提前返回 [[18]](https://github.com/golang/go/blob/master/src/sync/once.go)。
- **`sync.Pool` 用 128 B 填充每 P 池加 `victim` 平滑跨 GC，但大缓冲不设上限会钉死堆**：Go 1.13 引入 `poolChain` 无锁双端队列（初始 8 槽倍增至 $`2^{30}`$）与 `victim` 过渡池，将闲置寿命延至两轮 GC、稳态活跃集降至 0 alloc/op [[7]](https://go.dev/doc/go1.13)[[19]](https://github.com/golang/go/blob/master/src/sync/pool.go)[[20]](https://github.com/golang/go/blob/master/src/sync/poolqueue.go)。但 `#23199` 显示 10 个 256 MiB 缓冲不设上限会在 1 KiB 请求下钉死 2.5 GiB 约 35 轮 GC，标准库 `fmt` 通过 64 KiB 容量熔断将残留池顶压低 4,096× [[25]](https://github.com/golang/go/issues/23199)。
- **线上锁排障以 Go 1.22 按等待数缩放的 Mutex Profile 为首选入口**：Go 1.22 在 `semrelease1` 用梯形近似 $`\Delta t = \Delta t_0 + \frac{\Delta t_{\text{tail}} + \Delta t_0}{2} \cdot W`$ 放大等待队列延迟（100 协程等 10 ms 记为 1 s），并首次覆盖运行时内部锁（Go 1.24 换为 `spinbitmutex`） [[12]](https://go.dev/doc/go1.22)[[13]](https://go.dev/doc/go1.24)。

沿着本书「结构、时序、成本、演进」四维，本篇落在并发协调与临时对象复用层：结构维度剖析 `Mutex`/`RWMutex`/`WaitGroup`/`Once`/`Pool` 与 `semTable` Treap；时序维度追踪正常抢锁与 `goyield` 饥饿交接、读写锁阻塞及 `poolCleanup` 轮转；成本维度量化 N=1/4/64 扩展曲线、`#33747` 65 µs 坍塌与 `Pool` 跨 GC 分配率；演进维度串起 Go 1.3 至 Go 1.25 的四代改造（参考地图 draveness《Go 语言设计与实现》截止 Go 1.14 [[29]](https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-sync-primitives/) 与 golang.design《Go 语言原本》更新至 Go 1.26 [[30]](https://golang.design/under-the-hood/)，细节均以 Go 1.26 源码核实）。边界上，`sync.Map` 归 [GS-06](./06-map-swisstable.md)，`-race` 内存模型检测与 `synctest` 归 [GS-22](./22-race-perf-testing.md)，GMP 归 [GS-11](./11-gmp-scheduler.md)，`channel` 归 [GS-13](./13-channel.md)，`timer`/`context` 归 [GS-15](./15-timer-context.md)。

![Go 同步原语四代演进：先治饥饿再补平滑复用](assets/14-sync-primitives/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 锁竞争为何在低核流畅、高核突然断崖下跌 | `Mutex` 32 位 `state`、1.0 ms 饥饿模式、`sema` Treap 与 `goyield` | `pprof/mutex`、`go tool trace` |
| 第 2 章 | 为什么 `RWMutex` 过单测却在线上死锁，`WaitGroup` 何时 panic | `readerCount` 负偏移、64 位打包状态、`WaitGroup.Go`、`Once` 快慢路径 | `pprof/goroutine`、`go vet` |
| 第 3 章 | `atomic` 能否替代锁，为何 Go 不暴露 C++ relaxed 序 | Go 1.19 顺序一致内存模型、`atomic.Pointer[T]`、`atomic.Value` 自旋协议 | `go test -race`、`go tool objdump` |
| 第 4 章 | `sync.Pool` 怎样跨 GC 省分配，为何反而把容器打爆 OOM | per-P `poolLocal`（128 B）、`poolChain`、`victim` 与 64 KiB 容量熔断 | `pprof/heap`、`GODEBUG=gctrace=1` |
| 第 5 章 | 真实大规模 Go 服务踩过哪些锁、死锁与对象池事故 | `#33747`、Cloudflare RRDNS、Cilium `#29078`、`#23199` 与 `#17953` | `go tool trace`、goroutine dump |
| 第 6 章 | 值班碰到锁延迟、goroutine 积压或 Pool 膨胀怎么排查 | 12 项量化核查与处置阈值 | `pprof/mutex`、`pprof/block`、`runtime/metrics` |

---

## 第 1 章 · `sync.Mutex` 与 `runtime/sema.go`：单字位功解、饥饿模式与高并发扩展曲线

互斥锁面临吞吐与公平的结构性张力：允许在核新协程插队抢锁（barging）可充分利用热 L1 缓存拉高吞吐，但可能把被唤醒协程饿死上百秒；严格 FIFO 移交能压住尾延迟，却强迫每次解锁承担调度切换成本。Go 1.26 的 `sync.Mutex` 用 8 字节和 1.0 ms 双模式状态机折中两者 [[15]](https://github.com/golang/go/blob/master/src/internal/sync/mutex.go)。

### 1.1 32 位 `state` 位功解、快慢路径拆离与受限自旋

Go 1.24 起 `Mutex` 核心下沉到 `internal/sync/mutex.go`，`sync.Mutex` 外壳保留 `noCopy`（供 `go vet copylocks` 检查）并内嵌该实现。底层仅占 8 B，零值即未锁：

```go
// internal/sync/mutex.go (Go 1.26)
type Mutex struct {
    state int32  // bit0 Locked | bit1 Woken | bit2 Starving | bits[3:31] Waiters
    sema  uint32 // runtime/sema.go 休眠唤醒地址键
}

const (
    mutexLocked           = 1 << iota // 0x1: 持锁位
    mutexWoken                        // 0x2: 已有醒着/自旋协程，Unlock 跳过唤醒
    mutexStarving                     // 0x4: 饥饿模式，新来者禁自旋直排队尾
    mutexWaiterShift      = iota      // 3: 高 29 位 waiters，有符号上限 268,435,455
    starvationThresholdNs = 1e6       // 1.0 ms 饥饿阈值
)
```

![Mutex 单字 state 压入三标志与 29 位计数](assets/14-sync-primitives/fig-02.svg)

`Lock()` 与 `Unlock()` 将慢路径外提为 `lockSlow()` 与 `unlockSlow()`，让无竞争热路径直接内联到调用点：`Lock()` 执行单条 `atomic.CompareAndSwapInt32(&m.state, 0, mutexLocked)` 成功即返；`Unlock()` 执行 `atomic.AddInt32(&m.state, -mutexLocked)`，结果为 0 直接返回，若原 `mutexLocked` 本就为 0 则触发不可恢复的 `fatal("sync: unlock of unlocked mutex")`。

进入 `lockSlow()` 且处于正常模式（`old&(mutexLocked|mutexStarving) == mutexLocked`）时，协程不会立刻挂起，而是先经 `runtime/proc.go` 的 `internal_sync_runtime_canSpin(iter)` 校验四项条件：（1）`iter < active_spin`（`active_spin = 4`）；（2）物理核数 `numCPUStartup > 1`；（3）`gomaxprocs > sched.npidle + sched.nmspinning + 1`（场上确有其他繁忙 P）；（4）当前 P 本地 `runq` 为空。通过则调用 `procyield(active_spin_cnt)` 执行 30 次 `PAUSE`/`YIELD` 退让指令，4 轮最多 $`4 \times 30 = 120`$ 次（按 15 ns/次估算约 1.8 µs，见 `calc/14.py`）。自旋期间顺手置 `mutexWoken = 1`，通知持锁者解锁时不必再调 `semrelease`，避免惊群。

### 1.2 正常模式与饥饿模式：1.0 ms 阈值、守卫不变式与 `TryLock`

2015 年 10 月 Russ Cox 在 `golang/go#13086` 中用 `rsc.io/tmp/lockskew` 展示了 Go 1.8 前纯正常模式的极端不公平：协程 1 循环持锁 100 µs 并短暂释放，协程 2 每 100 µs 试锁一次，在 Linux 上协程 2 常常等超 100 秒才抢到一次锁——因为协程 1 解锁唤醒协程 2 后未让出 CPU，原地重入循环抢回热锁 [[23]](https://github.com/golang/go/issues/13086)。

Go 1.9 落地 Dmitry Vyukov 的正常/饥饿双模式状态机 [[6]](https://go.dev/doc/go1.9)[[15]](https://github.com/golang/go/blob/master/src/internal/sync/mutex.go)：

- **正常模式**：等待者 FIFO 排队，但唤醒的队首与已在核的新来者平等 CAS 竞争；若队首抢败，因 `waitStartTime != 0` 以 `queueLifo = true` 插回等待队列头部，不再排到队尾。
- **切入饥饿模式**：从 `runtime_SemacquireMutex` 醒来后，若累计等待 `runtime_nanotime() - waitStartTime > 1.0 ms`，置 `starving = true`。下轮 CAS 且 `old & mutexLocked != 0` 时置位 `mutexStarving`——要求锁仍被持有才切换，守住「饥饿锁必有持锁与等待者」不变式。
- **饥饿直接移交**：`mutexStarving == 1` 时，新协程不自旋也不尝试抢 `mutexLocked`，直接加 `waiters` 排队尾；`unlockSlow` 见 `mutexStarving != 0` 直接调用 `runtime_Semrelease(&m.sema, true, 2)` 移交所有权。交接瞬间 `mutexLocked` 为 0 而 `mutexStarving` 为 1（新来者仍视其为已锁）；队首醒来后用单条 `atomic.AddInt32(&m.state, delta)` 补置 `mutexLocked` 并减 1 个 waiter。
- **退出饥饿模式**：队首拿到锁时，只要自身等待不足 1.0 ms（`!starving`）或是队列最后一名等待者（`old >> mutexWaiterShift == 1`），便在同一次 `AddInt32` 中减去 `mutexStarving` 切回正常模式，防止两协程陷入永久锁步低效交替。

![Mutex 双模式状态机以 1.0 ms 切分吞吐与公平](assets/14-sync-primitives/fig-03.svg)

Go 1.18 新增非阻塞试锁 `Mutex.TryLock()`、`RWMutex.TryLock()` 与 `RWMutex.TryRLock()` [[9]](https://go.dev/doc/go1.18)。`Mutex.TryLock()` 若见 `old&(mutexLocked|mutexStarving) != 0` 立即返回 `false`（不破坏饥饿公平），否则单次 CAS 获锁；内存模型明确规定失败的 `TryLock()` 不建立任何同步关系 [[3]](https://go.dev/ref/mem)。

### 1.3 底层 `runtime/sema.go`：251 质数分片、Treap 等待树与 Go 1.14 `goyield` 直交

`Mutex`、`RWMutex`、`WaitGroup` 慢路径均落在 `runtime/sema.go`，其按地址索引的休眠-唤醒语义源自 Mullender 与 Cox 的《Semaphores in Plan 9》 [[1]](https://swtch.com/semaphore.pdf)[[21]](https://github.com/golang/go/blob/master/src/runtime/sema.go)：

```go
// runtime/sema.go (Go 1.26)
const semTabSize = 251 // 质数分片，规避 2 的幂次地址对齐共振

type semaRoot struct {
    lock  mutex         // 运行时内部锁（Go 1.24 起默认 spinbitmutex）
    treap *sudog        // 按 addr 排序的随机平衡树（Treap）
    nwait atomic.Uint32 // 无锁快查等待数，空时 semrelease 直接返回
}

type semTable [semTabSize]struct {
    root semaRoot
    pad  [cpu.CacheLinePadSize - unsafe.Sizeof(semaRoot{})]byte
}
```

这套结构围绕高并发做了三项关键演化（数值见 `calc/14.py`）：

- **251 质数分片与缓存行填充**：`rootFor(addr)` 按 `(uintptr(addr) >> 3) % 251` 散列（独立锁碰撞概率 0.40%），每桶按 `cpu.CacheLinePadSize` 填充（amd64 64 B 共 16,064 B / 15.7 KiB；arm64 128 B 共 32,128 B / 31.4 KiB），消除桶间伪共享。
- **Treap 平衡树 + O(1) 同址链表**：2016 年 11 月 `golang/go#17953` 暴露单层链表在两把高竞争锁相隔 251 槽碰撞时，数秒程序退化到超 4 分钟 [[24]](https://github.com/golang/go/issues/17953)。运行时随后改用 Aragon 与 Seidel（FOCS 1989）的 Treap 按不同 `addr` 做到 `O(log n)` 查找 [[2]](https://doi.org/10.1109/SFCS.1989.63531)，同址等待者则借 `waitlink`/`waittail` 串成内层链表，尾部 FIFO、头部 LIFO 与出队均为 `O(1)`。
- **Go 1.14 `handoff` 直让 P**：Go 1.9–1.13 饥饿模式唤醒队首后解锁者继续占着 P，造成 `#33747` 中 60–70 µs 交接延迟 [[26]](https://github.com/golang/go/issues/33747)。Go 1.14（CL 200577）在 `semrelease1` 中对 `handoff && cansemacquire(addr)` 置 `s.ticket = 1` 并立即调用 `goyield()`——将当前协程放回本地 `runq`（而非全局队列）并立刻切跑 `runnext` 里的队首协程 [[8]](https://go.dev/doc/go1.14)。Go 1.24 则将保护 `semaRoot` 的运行时内部锁换为 `spinbitmutex`（仅 Go 1.24 提供 `GOEXPERIMENT=nospinbitmutex` 对照，Go 1.25 起已固化移除） [[13]](https://go.dev/doc/go1.24)。

![新来协程抢锁逼出饥饿，1.0 ms 后切 goyield 交接](assets/14-sync-primitives/fig-04.svg)

### 1.4 算例：Mutex 在 N=1/4/64 下的 ns/op 扩展曲线与 `#33747` 坍塌复算

`calc/14.py` 对短临界区（无竞争快路径 $`t_{\text{fast}} = 12.0\text{ ns}`$、临界区 $`t_{\text{cs}} = 20.0\text{ ns}`$、MESI 跨核弹跳 $`t_{\text{mesi}} = 45.0\text{ ns}`$、正常唤醒 $`t_{\text{sem}} = 350.0\text{ ns}`$、Go 1.14+ `goyield` 直交 $`800.0\text{ ns}`$、Go 1.9–1.13 饥饿交接 $`65{,}000.0\text{ ns}`$ 取自 `#33747` 60–70 µs 中值）复算 $`N = 1..64`$ 协程扩展曲线（解析模型算例）：

| 并发协程数 ($`N`$) | 正常模式（ns/op） | 相对 `N=1` | Go 1.14+ 饥饿（ns/op） | 相对 `N=1` | Go 1.9–1.13 饥饿（ns/op） | 主导区段 |
|---|---|---|---|---|---|---|
| 1 | 32.0 | 1.0× | 32.0 | 1.0× | 32.0 | 无竞争快路径（单核 L1 CAS） |
| 2 | 94.5 | 3.0× | 94.5 | 3.0× | 94.5 | 轻度竞争（4 轮自旋 + MESI 弹跳） |
| 4 | 219.5 | 6.9× | 219.5 | 6.9× | 219.5 | 轻度竞争（4 轮自旋 + MESI 弹跳） |
| 8 | 653.2 | 20.4× | 832.5 | 26.0× | 65,020.0 | 高竞争（超 1.0 ms 切饥饿模式） |
| 16 | 720.1 | 22.5× | 845.0 | 26.4× | 65,020.0 | 高竞争（超 1.0 ms 切饥饿模式） |
| 32 | 731.1 | 22.8× | 870.0 | 27.2× | 65,020.0 | 高竞争（超 1.0 ms 切饥饿模式） |
| 64 | 736.5 | 23.0× | 920.0 | 28.8× | 65,020.0 | 高竞争（超 1.0 ms 切饥饿模式） |

从 `N=1` 到 `N=4`，即便不休眠，跨核 MESI 排他行弹跳已把耗时推高 6.9×（底层硬件见 [SRE-System · CPU 缓存与硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)）；到 `N=64`，Go 1.14+ 饥饿模式仅比正常模式多约 25%（920.0 vs 736.5 ns/op），而 Go 1.9–1.13 会飙到 65,020.0 ns/op。把 `#33747` 基准参数（总任务 350.0 µs、临界区 3.5 µs、理想上限 100.0×）代入一阶公式，65.0 µs 交接税把串行段放大 19.6× 至 68.5 µs，全局吞吐天花板收束到：

$$
S_{\max} = \frac{T_{\text{task}}}{T_{\text{cs}} + T_{\text{handoff}}} = \frac{350.0}{3.5 + 65.0} = 5.1\times
$$

精确吻合 `#33747` 从 38.0× 跌至 5.0×（降 7.6×、失 86.8%）的实测 [[26]](https://github.com/golang/go/issues/33747)；换上 Go 1.14 约 0.8 µs `goyield` 直交后，上限恢复至 81.4×。此外，Go 1.22 在 `semrelease1` 用 `s.waiters` 与队尾 `tailtime` 以 $`\text{O}(1)`$ 梯形平均 $`\Delta t = \Delta t_0 + \frac{\Delta t_{\text{tail}} + \Delta t_0}{2} \cdot W`$ 缩放 mutex profile，让 100 协程共等 10 ms 准确记为 1 s 竞争 [[12]](https://go.dev/doc/go1.22)。

---

## 第 2 章 · `sync.RWMutex`、`sync.WaitGroup` 与 `sync.Once`：写者优先、双计数打包与热路径内联

面对「多读单写」「扇出汇聚」与「单次懒初始化」，Go 标准库复用 `atomic` 与 `runtime/sema.go`，用紧凑的位编码和快慢路径拆离构造出三件高频原语。

### 2.1 `sync.RWMutex`：写者优先的负偏移编码与递归读锁死锁根因

`sync.RWMutex`（24 B）在 `sync/rwmutex.go` 中由写锁 `w Mutex`、双信号量 `writerSem`/`readerSem` 与双原子计数 `readerCount`/`readerWait` 构成 [[16]](https://github.com/golang/go/blob/master/src/sync/rwmutex.go)：

```go
// sync/rwmutex.go (Go 1.26)
type RWMutex struct {
    w           Mutex        // 串行化并发写者
    writerSem   uint32       // 写者等存量读者撤离
    readerSem   uint32       // 新读者等写者完成
    readerCount atomic.Int32 // >=0 活跃读者数；<0 表示写者挂起，实数为 readerCount + 2^30
    readerWait  atomic.Int32 // 写者入场时需等待的存量读者数
}

const rwmutexMaxReaders = 1 << 30 // 1,073,741,824
```

写者优先靠一次原子减法把「写锁排队」和「活跃读者数」合进 `readerCount`：

1. **`RLock()`**：执行 `rw.readerCount.Add(1)`，结果 `>= 0` 即获读锁；若 `< 0` 说明已有写者减去 `rwmutexMaxReaders`（1,073,741,824），新读者立刻在 `readerSem` 上阻塞。
2. **`Lock()`**：先拿 `rw.w.Lock()` 排除其他写者，再执行 `r := rw.readerCount.Add(-rwmutexMaxReaders) + rwmutexMaxReaders` 阻断后续新读者并快照存量读者数 `r`；若 `r != 0 && rw.readerWait.Add(r) != 0`，写者在 `writerSem` 休眠。
3. **`RUnlock()`**：执行 `r := rw.readerCount.Add(-1)`，`>= 0` 直接返回；`< 0` 进 `rUnlockSlow(r)`，先判未锁误解（触发 `fatal`），再 `rw.readerWait.Add(-1)`，末位撤离的存量读者将其减至 0 并释放 `writerSem` 唤醒写者。
4. **`Unlock()`**：执行 `r := rw.readerCount.Add(rwmutexMaxReaders)` 恢复正数，此时 `r` 即为被挡在门外的等待读者数；循环 `r` 次释放 `readerSem` 放行存量等待读者，最后调 `rw.w.Unlock()` 放行下一写者，防止读者饿死。

由此带来两项线上硬约束：第一，递归 `RLock()` 与读升写均会形成环路死锁——协程 A 持 `RLock()` 期间若写者 B 调用 `Lock()` 将 `readerCount` 推成负数，A 的二次 `RLock()` 便卡死在 `readerSem` 上等待 B、而 B 等 A 释放，且仅在写者穿插时爆发，极易漏过单测 [[28]](https://github.com/cilium/cilium/issues/29078)；漏调 `RUnlock()` 同样会潜伏到首次 `Lock()` 才全量冻结 [[27]](https://blog.cloudflare.com/creative-foot-shooting-with-go-rwmutex/)。第二，高核短临界区下 `RWMutex` 未必快过 `Mutex`：每次 `RLock`/`RUnlock` 都要原子改写同一 `readerCount` 缓存行触发 MESI 弹跳，高频读小 map 时键集稳定场景改用 `sync.Map`（见 [GS-06](./06-map-swisstable.md)）或 `atomic.Pointer[T]` 快照扩展性更好。

### 2.2 `sync.WaitGroup`：64 位打包状态、误用恐慌与 Go 1.25 `WaitGroup.Go`

`sync.WaitGroup`（16 B）自 Go 1.20 起采用 `atomic.Uint64` 自动满足 64 位对齐，Go 1.25/1.26 为支持 `testing/synctest`（见 [GS-22](./22-race-perf-testing.md)）将低 32 位的 bit 31 划作泡泡标记 [[17]](https://github.com/golang/go/blob/master/src/sync/waitgroup.go)：

```go
// sync/waitgroup.go (Go 1.26)
type WaitGroup struct {
    noCopy noCopy
    // bits[63:32] int32 counter (上限 2,147,483,647)
    // bit [31]    waitGroupBubbleFlag = 0x8000_0000
    // bits[30:0]  uint32 waiters (掩码 0x7fffffff，上限 2,147,483,647)
    state atomic.Uint64
    sema  uint32
}
```

单字打包让 `Add()` 与 `Wait()` 原子共见彼此：`Done()` 即 `Add(-1)`，`Add` 执行 `wg.state.Add(uint64(delta) << 32)` 后解包 `v` 与 `w`。若 `v < 0` 触发 `panic("sync: negative WaitGroup counter")`；若 `w != 0 && delta > 0 && v == int32(delta)` 触发 `Add called concurrently with Wait` 恐慌；当末次 `Done` 把 `v` 归零且 `w > 0`，再次校验 `state` 未被并发篡改后置 0 并循环 `w` 次释放 `sema`。`Wait()` 见 `v == 0` 直接返回，否则 CAS 递增低 31 位 `waiters` 后阻塞，醒来若见 `wg.state.Load() != 0` 即捕获抢先复用恐慌。

![WaitGroup 64 位状态锁死计数器与等待者并发边界](assets/14-sync-primitives/fig-05.svg)

为根治把 `wg.Add(1)` 误放进 `go func()` 内部的经典缺陷，Go 1.25 同时引入 `go vet` `waitgroup` 分析器与官方方法 `WaitGroup.Go(f func())` [[14]](https://go.dev/doc/go1.25)。源码里还藏着一处保护崩溃栈的细节：`WaitGroup.Go` 在 `go func()` 外先调 `wg.Add(1)`，子协程 `defer` 里先 `recover()`，若 `f()` 发生未捕获 panic 则刻意不调 `wg.Done()` 而直接重抛，防止主协程被提前唤醒并执行 `os.Exit(0)` 截断致命 panic 堆栈 [[17]](https://github.com/golang/go/blob/master/src/sync/waitgroup.go)。

### 2.3 `sync.Once` 的快慢路径、为何不能用单次 CAS，以及 Go 1.21 `OnceValue`

`sync.Once`（12 B）承诺 `f()` 的返回 `synchronizes before` 任意 `once.Do(f)` 的返回 [[3]](https://go.dev/ref/mem)[[18]](https://github.com/golang/go/blob/master/src/sync/once.go)：

```go
// sync/once.go (Go 1.26)
type Once struct {
    _    noCopy
    done atomic.Bool // 置结构体首位：零偏移寻址，热路径内联
    m    Mutex
}

func (o *Once) Do(f func()) {
    if !o.done.Load() { o.doSlow(f) } // 外提慢路径以保持快路径内联
}

func (o *Once) doSlow(f func()) {
    o.m.Lock()
    defer o.m.Unlock()
    if !o.done.Load() {
        defer o.done.Store(true) // 延至 f() 返回后才发布
        f()
    }
}
```

慢路径不能简化成 `if o.done.CompareAndSwap(false, true) { f() }`：若协程 A、B 同时调用，A 赢下 CAS 开始耗时初始化，B 的 CAS 失败会直接返回并读到未初始化完的共享对象。加锁并把 `done.Store(true)` 延至 `defer` 才守住「返回即就绪」语义。相应地，在 `f()` 内重入同一个 `o.Do` 会自锁；若 `f()` panic，`defer` 仍将 `done` 置 `true`，原生 `Once` 后续调用静默返回。Go 1.21 为此新增 `sync.OnceFunc`、`sync.OnceValue[T]` 与 `sync.OnceValues[T1, T2]` [[11]](https://go.dev/doc/go1.21)：将闭包、锁、结果与捕获的 panic 打进单结构体，执行后清 `d.f = nil` 释放引用，且首次 panic 会在后续每次调用原样复抛。

---

## 第 3 章 · `sync/atomic` 与 Go 内存模型：顺序一致、`happens-before` 与原语横向选型

`sync/atomic` 在多核弱序 CPU（尤其是 ARM64）和编译器重排面前的核心价值，是为原子指令两侧的普通内存读写建立跨协程可见性边界。

### 3.1 Go 1.19 内存模型修订：顺序一致、`happens-before` 与 `happens-around`

2022 年 6 月 Russ Cox 修订 Go 内存模型（Go 1.19 生效），首次将 `sync/atomic` 写入语言规范并与 C++、Java、Rust 对齐 [[3]](https://go.dev/ref/mem)[[4]](https://research.swtch.com/gomm)[[10]](https://go.dev/doc/go1.19)。模型分两层：若原子写 A 的效果被原子读 B 观测到，则 A `synchronizes before` B，且全程序原子操作服从单一全局顺序一致（SeqCst，等价于 C++ `memory_order_seq_cst` 与 Java `volatile`） [[22]](https://github.com/golang/go/blob/master/src/sync/atomic/doc.go)；再将单协程程序次序与跨协程 `synchronizes before` 取传递闭包，即得 `happens-before`。

因此 `atomic` 既构建原子操作间的 `happens-before`，也把其两侧（`happens-around`）的普通读写锁死在发布-订阅边界内：

```go
var cfgPtr atomic.Pointer[Config]

// G1 发布：先普通写字段，再原子发布指针
c := &Config{TimeoutMs: 500, MaxConn: 128}
cfgPtr.Store(c)

// G2 订阅：原子读指针非空后，普通读字段保证看到完整初始化结果
if c := cfgPtr.Load(); c != nil {
    use(c.TimeoutMs, c.MaxConn)
}
```

编译器不得把字段初始化挪到 `Store` 之后，ARM64 硬件也以 `STLR`/`LDAR` 禁止把 `use()` 提前到 `Load` 之前。Go 刻意不向用户暴露 `relaxed` 或独立 `acquire/release` 序（仅运行时与 `sync/pool.go` 内部使用 `LoadAcq`/`StoreRel`），以换取 ARM64 下的低心智负担与可验证性 [[4]](https://research.swtch.com/gomm)。数据竞争的 TSan 向量时钟检测详见 [GS-22](./22-race-perf-testing.md)。

### 3.2 Go 1.19 强类型原子 API、`atomic.Value` 首写协议与五大原语对照

Go 1.19 在 `sync/atomic` 新增 `Bool`、`Int32`、`Int64`、`Uint32`、`Uint64`、`Uintptr` 与泛型 `Pointer[T]` [[10]](https://go.dev/doc/go1.19)，一次消除了旧函数 API 的三类事故：（1）未导出内部字段 `v`，杜绝一半走原子、一半裸读写的混用竞态；（2）`Int64`/`Uint64` 内嵌 `_ align64`，根治 32 位平台结构体字段非 8 字节对齐引发的 panic；（3）泛型 `Pointer[T]` 免除 `unsafe.Pointer` 强转，内嵌 `_ [0]*T` 禁止跨类型转换且方法全可内联。

存储接口值或非指针快照的 `atomic.Value` 则把 `any` 拆为双字 `efaceWords{typ, data}`：首次 `Store` 先调 `runtime_procPin()` 禁抢占，CAS 将 `typ` 置哨兵 `&firstStoreInProgress`，写完 `data` 再原子发布真实 `typ` 并 `unpin`（并发写者见哨兵短自旋，并发读者见哨兵返回 `nil`）；此后只做单次 `StorePointer(&vp.data, ...)`。Go 1.19+ 中，面向具名结构体快照的 `atomic.Pointer[T]` 零装箱且编译期定型，已基本取代 `atomic.Value`。

![五大同步原语在内存模型、快路径与竞争成本上各司其职](assets/14-sync-primitives/fig-06.svg)

---

## 第 4 章 · `sync.Pool`：每 P 无锁局部池、`victim` 跨 GC 缓冲与大对象陷阱

热路径上短命临时对象高频堆分配会直接推高 GC 频次与 Mark Assist 延迟（见 [GS-17](./17-gc-mark-barrier.md)）。Go 1.3 引入 `sync.Pool` [[5]](https://go.dev/doc/go1.3)，Go 1.13 用无锁双端队列与 `victim` 过渡池彻底重塑其并发与跨 GC 表现 [[7]](https://go.dev/doc/go1.13)。

### 4.1 每 P 局部拓扑：`runtime_procPin`、128 B 填充与 `poolChain` 无锁双端队列

`sync/pool.go` 把 `Pool`（40 B）拆成当轮主池 `local` 与上轮降级池 `victim` 两张 `[GOMAXPROCS]poolLocal` 数组，每槽由 `private` 与 `shared poolChain` 组成并补齐至 128 B 防伪共享（8 P 仅 1,024 B，64 P 仅 8,192 B，见 `calc/14.py`） [[19]](https://github.com/golang/go/blob/master/src/sync/pool.go)：

```go
// sync/pool.go (Go 1.26)
type poolLocalInternal struct {
    private any       // 仅本 P 独占，无锁无原子写
    shared  poolChain // 本 P 头部 pushHead/popHead，他 P 尾部 popTail 窃取
}
type poolLocal struct {
    poolLocalInternal
    pad [128 - unsafe.Sizeof(poolLocalInternal{})%128]byte // 兼顾 64 B / 128 B 缓存行
}
```

访问前 `p.pin()` 调 `runtime_procPin()` 递增 `m.locks` 禁止抢占迁移与并发 STW `poolCleanup`。Go 1.13 用 `sync/poolqueue.go` 的 `poolChain` 取代了旧版每 P 加锁切片 [[20]](https://github.com/golang/go/blob/master/src/sync/poolqueue.go)：内层 `poolDequeue` 把 32 位 `head`/`tail` 打包进单个 `atomic.Uint64`，取走后显式清零槽位防引用滞留（`popTail` 先清 `val` 再原子清 `typ` 交还所有权）；外层双向链从 `initSize = 8` 槽（128 B）起步，满即倍增直至上限 `dequeueLimit = (1 << 32) / 4 = 1,073,741,824`，掏空的尾节点 CAS 摘除并清 `prev` 交 GC 回收。

`Pool.Get()` 据此按五级顺序降级：（1）本 P `private`（普通读写无原子）；（2）本 P `shared.popHead()`（LIFO 热复用）；（3）`getSlow` 轮询他 P 主池 `shared.popTail()` 窃取；（4）查 `victim` 池（先本 P `private` 再轮询 `shared.popTail()`，排在窃取之后以便冷对象自然老化；全空则写 `victimSize = 0` 短路）；（5）`unpin` 后调 `p.New()` 堆分配。

![Pool 每 P 私有槽与无锁链把复用留在本地核](assets/14-sync-primitives/fig-07.svg)

### 4.2 「不保证留存」、GC `poolCleanup` 与 `victim` 的两轮生命周期

`sync.Pool` 通过 `init()` 向运行时注册 STW1 回调 `poolCleanup()`：丢弃 `oldPools` 的 `victim`，把 `allPools` 的 `local` 整体搬为新 `victim` 并清空 `local`，全程零分配，彻底解决 Go 1.13 前大 `Pool` 拉长 STW 的缺陷 [[7]](https://go.dev/doc/go1.13)[[19]](https://github.com/golang/go/blob/master/src/sync/pool.go)：

```go
// sync/pool.go (Go 1.26)
func poolCleanup() {
    for _, p := range oldPools { p.victim, p.victimSize = nil, 0 }
    for _, p := range allPools {
        p.victim, p.victimSize = p.local, p.localSize
        p.local, p.localSize = nil, 0
    }
    oldPools, allPools = allPools, nil
}
```

两条生命周期边界最易踩坑：第一，闲置对象最多活两轮 GC 便静默丢弃（`-race` 下 `Put` 还会按 `randn(4)==0` 随机丢弃 25% 暴露误用），因此不能存放 TCP/DB 连接等带外部资源的句柄。第二，只要活跃对象从 `victim` 被救回并重新 `Put` 进 `local`，就永不老化——`golang/go#23199` 证明，若往池里放变长 `*bytes.Buffer` 且不设上限，10 个 256 MiB 大缓冲会被后续 1 KiB 小请求反复借还（`Reset()` 保留 `cap`），钉死 2.5 GiB 堆内存约 35 轮 GC [[25]](https://github.com/golang/go/issues/23199)。标准库 `fmt/print.go` 因此在归还前硬加 `if cap(p.buf) > 64*1024 { p.buf = nil }` 容量熔断，同时清空指针字段防跨请求泄漏。注：Go 1.18 仅将 `Get`/`Put` 签名替换为 `any` 别名，并未新增泛型标准 `Pool`，工程上仍建议存入指针 `*T` 避免值装箱逃逸。

![Pool 借 victim 扛过单轮 GC，无上限大缓冲钉死堆](assets/14-sync-primitives/fig-08.svg)

### 4.3 算例：`Pool` 的 `alloc/op` 与 GC 频率关系及大缓冲钉死算术

`calc/14.py` 复算 8 核（`P = 8`）10,000 req/s 服务，每请求需 1 块 4 KiB 缓冲、活跃工作集 32 个，对照稳态 GC（2.0 s/轮、20,000 req）与高频 GC（0.2 s/轮、2,000 req）：

| GC 周期与方案 | 每轮堆分配次数 | 每轮分配字节 | 均摊 `alloc/op` | 冷未命中率 | GC 后表现 |
|---|---|---|---|---|---|
| 稳态 GC（2.0 s/轮）：无 Pool | 20,000 | 78.1 MiB | 1.0000 | 100.00% | 39.1 MiB/s 持续分配推高 Assist |
| 稳态 GC（2.0 s/轮）：Go 1.12 全清 Pool | 32 | 128.0 KiB | 0.0016 | 0.16% | STW1 后首批 32 请求同时冷分配 |
| 稳态 GC（2.0 s/轮）：Go 1.13+ `victim`（稳态 / +25% 突刺） | 0 / 8 | 0 B / 32.0 KiB | 0.0000 / 0.0004 | 0.00% / 0.04% | 32 缓冲从 `victim` 零分配救回 |
| 高频 GC（0.2 s/轮）：无 Pool | 2,000 | 7.8 MiB | 1.0000 | 100.00% | 仍保持 39.1 MiB/s 满速分配 |
| 高频 GC（0.2 s/轮）：Go 1.12 全清 Pool | 32 | 128.0 KiB | 0.0160 | 1.60% | 未命中率放大 10.0×，越频越抖 |
| 高频 GC（0.2 s/轮）：Go 1.13+ `victim`（稳态 / +25% 突刺） | 0 / 8 | 0 B / 32.0 KiB | 0.0000 / 0.0040 | 0.00% / 0.40% | 稳态 0 alloc/op，仅增量分配 |

大缓冲钉死侧：`10 × 256 MiB = 2,560 MiB`（2.5 GiB）相对 1 KiB 请求放大 262,144×；施加 64 KiB 熔断上限后，池顶收束在 `10 × 64 KiB = 640 KiB`，内存占用缩小 4,096×。

### 4.4 并发同步原语选型决策树

按「对象复用 vs 状态同步 → 单次/单字 vs 多字段不变量 → 读写比与临界区长度」三层分叉即可落地选型：

![同步原语选型：先分共享状态、初始化还是对象复用](assets/14-sync-primitives/fig-09.svg)

---

## 第 5 章 · 典型故障与公开事故：饥饿坍塌、读写锁死锁与对象池堆钉死

同步原语在低并发与单测里温顺透明，真正的失效模式往往只在高核竞争、写锁穿插或长尾大包下骤然现身。

### 【公开事故】Go Issue #33747：96 核服务触碰 Mutex 饥饿模式，吞吐从 38× 跌至 5×

2019 年 8 月，Twitch 工程师 Rhys Hiltner 在 `golang/go#33747` 报告：20–40 逻辑核生产 HTTP 服务升至 Go 1.9 后，偶发短时并发抖动就会触发某把共享 `sync.Mutex` 严重争用，并发积压且无法自愈 [[26]](https://github.com/golang/go/issues/33747)。作者在 96 逻辑核（48 物理核、`GOMAXPROCS=96`）Linux 4.14 机器上用「总耗时 350 µs、持锁 3.5 µs（1%）」基准对比各版本：Go 1.8 线性扩至 41 协程（35× 基线）后维持 28×–37×；Go 1.9 线性升至 45 协程（38× 基线），第 46 协程加入立刻跌至 12×，51 协程跌至 6×，之后锁死在约 5×（降 7.6×、损 86.8%）；Go 1.12/1.13 beta 则从 28 协程（24×）滑落至 44 协程的 5× [[26]](https://github.com/golang/go/issues/33747)。

Trace 查明根因：一旦单协程等待跨过 1.0 ms 进入饥饿模式，`semrelease1` 未主动让出 P，导致一次解锁到下一协程获锁耗时 60–70 µs，把 3.5 µs 临界区放大 19.6× 至 68.5 µs、吞吐锁死在 5.1×，外部到达率不变使并发无法回落。Go 1.14（CL 200577）在 `runtime/sema.go` 饥饿交接处加入 `goyield()` 立刻让出 P 给 `runnext` 队首，彻底修复了该性能悬崖 [[8]](https://go.dev/doc/go1.14)[[21]](https://github.com/golang/go/blob/master/src/runtime/sema.go)。

### 【公开事故】Cloudflare RRDNS 与 Cilium #29078：RWMutex 写者优先制造的两类延迟死锁

两起公开案例分别演示了 `RWMutex` 漏解锁与递归读锁如何骗过测试并在线上卡死。

2015 年 10 月，Cloudflare 工程师 Filippo Valsorda 复盘了 Go 权威 DNS 服务 RRDNS 的灰度机故障（未影响线上客户） [[27]](https://blog.cloudflare.com/creative-foot-shooting-with-go-rwmutex/)：`V2Filter` 用 `sync.RWMutex` 保护 `IPTable`，查询路径 `getCFAddr` 调 `RLock()` 却漏写 `RUnlock()`，后台每 5 分钟调 `Lock()` 重载整表。单测与并发压测均未触发 5 分钟重载，读锁静默堆叠全绿通过；灰度几分钟后后台首次 `Lock()` 减去 `rwmutexMaxReaders` 挂起，随即阻断所有新 `RLock()`，DNS 应答瞬间冻结 [[27]](https://blog.cloudflare.com/creative-foot-shooting-with-go-rwmutex/)。

2023 年 11 月，`cilium/cilium#29078`（由 `#27697` 引入、12 月经 `#29082` 修复）记录了递归读锁自锁 [[28]](https://github.com/cilium/cilium/issues/29078)：`EndpointManager` 持 `RWMutex.RLock()` 派发 `EndpointDeleted` 回调，`AuthMap` GC 订阅者反调 `GetEndpoints()` 再次请求同一 `RLock()`。一旦并发写者调用 `Lock()` 穿插其间，写者等外层读锁、内层读锁又被写者挡在 `sync.runtime_SemacquireRWMutexR`，协程栈卡死长达 4 分钟 [[28]](https://github.com/cilium/cilium/issues/29078)。两案共同警示：持 `RWMutex` 紧跟 `defer RUnlock()`，且持锁期间绝不触发外部回调。

### 【公开事故】Go Issue #23199 与 #17953：sync.Pool 2.5 GiB 大缓冲钉死与 semTable 1/251 哈希碰撞

2017 年 12 月，Joe Tsai 在 `golang/go#23199` 复现了变长 `*bytes.Buffer` 放入 `sync.Pool` 的内存钉死 [[25]](https://github.com/golang/go/issues/23199)：10 个协程先各做 256 MiB 写入（总 2.5 GiB）并归还，随后 10 个协程持续做 1 KiB 小写入（500 ms 处理 + 1 ms 间隔）且每秒强跑 `runtime.GC()`。大缓冲几乎时刻处于借出或刚回填 `local` 状态，硬扛约 35 轮完整 GC 才释放，促使 `fmt` 等标准库加上 64 KiB 容量熔断 [[25]](https://github.com/golang/go/issues/23199)。

2016 年 11 月，Ian Lance Taylor 在 `golang/go#17953` 披露了一起 Google 内部程序撞上 `runtime/sema.go` 251 分片碰撞的退化 [[24]](https://github.com/golang/go/issues/17953)：两把高竞争锁相隔 251 槽位（`1/251` 概率）落进同一 `semaRoot`；旧版单层链表在 10,000 协程阻塞 `locks[0]`、100 协程争抢 `locks[251]` 时反复线性扫描，把几秒任务拖长到超 4 分钟，直接推动运行时重构为 Treap 外树加 O(1) 同址链表 [[2]](https://doi.org/10.1109/SFCS.1989.63531)[[24]](https://github.com/golang/go/issues/17953)。

### 【示意】64 协程热点单锁与未设上限的 JSON 缓冲池叠加抖动

以下为按机制构造的示意场景，数字为算例（全部由 `calc/14.py` 复算）：

某 8 核（`GOMAXPROCS=8`）、10,000 req/s 网关服务有两处隐患：单一 `sync.Mutex` 保护 64 协程争抢的 20.0 ns 短临界区，以及未设上限的 JSON `sync.Pool`（稳态 32 个 4 KiB 缓冲）。稳态下无竞争单锁 32.0 ns/op，Go 1.13+ `victim` 池在 2.0 s/轮 GC 下维持 0.0000 alloc/op（省 20,000 次 / 78.1 MiB）。高峰期 10 个导出请求将缓冲撑至 256 MiB 并 `Reset()` 归还，2.5 GiB 堆被小请求钉死、GC 周期压缩至 0.2 s；高频 GC 与 Mark Assist 叠加持锁协程把等待推过 1.0 ms 切入饥饿模式，64 协程锁开销放大 28.8× 至 920.0 ns/op（Go 1.13 及以前达 65,020.0 ns/op）。治理上：（1）`Put()` 前加 64 KiB 熔断，池顶从 2.5 GiB 压回 640 KiB（缩小 4,096×）；（2）单锁拆成 16 分片（单锁并发降至 `N=4`，开销回落至 219.5 ns/op）或改用分片 `atomic.Int64`，尾延迟恢复平稳。

---

## 第 6 章 · Runbook：线上锁竞争、死锁与对象池异常探查清单

值班遇 Go 服务 CPU 未满却 P99 抬升、goroutine 积压或堆居高不下，按以下 12 项排查：

- [ ] **采集 Mutex Profile 定位热点持锁栈**：设 `runtime.SetMutexProfileFraction(10)`（排障短窗可设 `1`），跑 `go tool pprof -top -sample_index=delay 'http://127.0.0.1:6060/debug/pprof/mutex'`。Go 1.22+ 已按等待数缩放；单把业务锁 `delay` 占总 CPU 超 10% 时优先缩临界区或按 key 分片。
- [ ] **对照 Block Profile 区分持锁者与等待者**：设 `runtime.SetBlockProfileRate(10000)`（10 µs 精度）采 `/debug/pprof/block`。`mutex` 归因到 `Unlock()` 栈，`block` 归因到 `Lock()`/`Wait()` 栈；若 `block` 高而 `mutex` 低，转查 channel 或 `WaitGroup`。
- [ ] **核查 Go 1.22+ 运行时内部锁竞争占比**：在 `pprof/mutex` 中检查运行时内部锁占比——Go 1.22 汇总记在 `runtime._LostContendedRuntimeLock` [[12]](https://go.dev/doc/go1.22)，Go 1.25+ 则直接归因到真实解锁临界区栈（如 `runtime.unlock` / `runtime.semrelease1`） [[14]](https://go.dev/doc/go1.25)。占比超 15% 时排查高频分配或 `semaRoot` 竞争；仅 Go 1.24 可用 `GOEXPERIMENT=nospinbitmutex` 对照（Go 1.25 起已固化移除） [[13]](https://go.dev/doc/go1.24)。
- [ ] **采 5 秒 Execution Trace 识别 Mutex 饥饿交接**：执行 `curl -s 'http://127.0.0.1:6060/debug/pprof/trace?seconds=5' -o trace.out && go tool trace trace.out` 查 Synchronization blocking profile。单次 `Mutex.Lock` 等待超 1.0 ms 且呈连续串联条带即已进饥饿模式；仍跑在 Go 1.13 及以前（60–70 µs 交接）立即规划升至 Go 1.14+。
- [ ] **排查 `RWMutex` 延迟死锁与递归 `RLock`**：请求卡死且协程数爬升时抓 `/debug/pprof/goroutine?debug=2`，搜 `sync.runtime_SemacquireRWMutexR` 与 `sync.runtime_SemacquireRWMutex`。若 1 条长期停在 `Lock` 的写者压住成片 `RLock` 读者，核查漏写 `defer RUnlock()` 或持读锁调用回调。
- [ ] **清除持锁期间的 I/O 与阻塞调用**：沿 `pprof/mutex` 热点 `Unlock` 上游栈逐行核对，凡持锁做 RPC、DB、磁盘 I/O 或 `time.Sleep`，均改为「持锁拷贝最小快照 → 解锁做 I/O → 必要时再锁回写」。
- [ ] **CI 跑 `go vet` 拦锁拷贝与 `WaitGroup` 错位**：执行 `go vet ./...` 启用 `copylocks` 与 Go 1.25+ `waitgroup` 分析器 [[14]](https://go.dev/doc/go1.25)；新代码优先用 `wg.Go(func() { ... })` 替代手写 `Add`/`Done`。
- [ ] **审查 `sync.Once` 初始化失败后的半成品风险**：启动期偶发依赖失败后长期报空指针时，查是否用 `Once.Do` 承载可失败或可 panic 初始化；允许重试改 `Mutex` + 状态位，需复抛 panic 升级 Go 1.21+ `OnceValue` [[11]](https://go.dev/doc/go1.21)。
- [ ] **审计所有 `sync.Pool.Put` 的指针装箱、清理与容量熔断**：用 `grep -rn '\.Put('` 逐点确认三项：存指针 `*T` 防装箱；归还前 `Reset()` 并清零指针字段；变长缓冲设容量上限（参考 `fmt` 64 KiB），超限直接丢弃。
- [ ] **用 `pprof/heap` 与 `gctrace` 验算 `Pool` 真实收益**：对比 `alloc_objects` 与 `inuse_space`，若 `*bytes.Buffer`/`[]byte` 跨多轮 GC 超过稳态工作集 3× 即命中 `#23199` 钉死；高频 GC 后仍冷分配抖动则核对 Go 版本是否低于 Go 1.13。
- [ ] **对无锁 `atomic` 与 `Pool` 路径跑 `-race` 压测**：执行 `go test -race -count=5 ./...`（`-race` 下 `Pool.Put` 随机丢弃 25% 顺带检出隐式留存依赖）；把裸 `atomic.LoadInt64`/`unsafe.Pointer` 迁往 Go 1.19+ `atomic.Int64` 与 `atomic.Pointer[T]`。
- [ ] **盯紧 `runtime/metrics` 锁等待非线性拐点**：持续采集 `/sync/mutex/wait/total:seconds` 与 `/sched/goroutines:goroutines`（见 [GS-20](./20-runtime-metrics-trace.md)）。锁等待增速超过 QPS 增速 3× 时，提前启动分片改造而非等 P99 击穿 SLO。

---

## 延伸阅读

本书相邻章节：
- `sync.Map` 双表结构与 Swiss Table：[GS-06｜语言机制｜Map：从拉链桶到 Swiss Table](./06-map-swisstable.md)
- GMP 调度与 `runnext` 时间片继承：[GS-11｜调度同步｜GMP：goroutine 是怎么被安排上的](./11-gmp-scheduler.md)
- `channel` 内部锁队列与通信同步：[GS-13｜调度同步｜channel：从 hchan 到无锁化](./13-channel.md)
- 定时器与 `context` 取消传播：[GS-15｜调度同步｜timer、context 与取消传播](./15-timer-context.md)
- GC 标记、Mark Assist 与 `poolCleanup` STW 时机：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md)
- `runtime/metrics`、`pprof` 与 `go tool trace`：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)
- `-race` 向量时钟与 `testing/synctest`：[GS-22｜工具链与演进｜race detector、perf 与 testing 的内部](./22-race-perf-testing.md)

兄弟书稿延伸阅读：
- 生产锁竞争、伪共享与分片治理：[SRE-Runtime · 锁竞争与伪共享](https://zyaochen.github.io/sre-runtime/07-lock-contention-false-sharing/)
- Go 协程泄漏与互斥锁饥饿演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)
- 多核 CPU 缓存一致性（MESI）与原子指令代价：[SRE-System · CPU 缓存与硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)
- Linux futex、系统调用与锁观测：[SRE-System · 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)
- 生产持续剖析与锁火焰图体系：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)

---

## 参考文献

[1] Sape Mullender, Russ Cox. Semaphores in Plan 9 (2008) [https://swtch.com/semaphore.pdf](https://swtch.com/semaphore.pdf)

[2] Cecilia R. Aragon, Raimund Seidel. Randomized Search Trees, 30th Annual Symposium on Foundations of Computer Science (FOCS 1989), pp. 540-545 (1989) [https://doi.org/10.1109/SFCS.1989.63531](https://doi.org/10.1109/SFCS.1989.63531)

[3] The Go Authors. The Go Memory Model (2022) [https://go.dev/ref/mem](https://go.dev/ref/mem)

[4] Russ Cox. Updating the Go Memory Model (2021) [https://research.swtch.com/gomm](https://research.swtch.com/gomm)

[5] The Go Authors. Go 1.3 Release Notes (2014) [https://go.dev/doc/go1.3](https://go.dev/doc/go1.3)

[6] The Go Authors. Go 1.9 Release Notes (2017) [https://go.dev/doc/go1.9](https://go.dev/doc/go1.9)

[7] The Go Authors. Go 1.13 Release Notes (2019) [https://go.dev/doc/go1.13](https://go.dev/doc/go1.13)

[8] The Go Authors. Go 1.14 Release Notes (2020) [https://go.dev/doc/go1.14](https://go.dev/doc/go1.14)

[9] The Go Authors. Go 1.18 Release Notes (2022) [https://go.dev/doc/go1.18](https://go.dev/doc/go1.18)

[10] The Go Authors. Go 1.19 Release Notes (2022) [https://go.dev/doc/go1.19](https://go.dev/doc/go1.19)

[11] The Go Authors. Go 1.21 Release Notes (2023) [https://go.dev/doc/go1.21](https://go.dev/doc/go1.21)

[12] The Go Authors. Go 1.22 Release Notes (2024) [https://go.dev/doc/go1.22](https://go.dev/doc/go1.22)

[13] The Go Authors. Go 1.24 Release Notes (2025) [https://go.dev/doc/go1.24](https://go.dev/doc/go1.24)

[14] The Go Authors. Go 1.25 Release Notes (2025) [https://go.dev/doc/go1.25](https://go.dev/doc/go1.25)

[15] The Go Authors. Go Standard Library Source: src/internal/sync/mutex.go (2026) [https://github.com/golang/go/blob/master/src/internal/sync/mutex.go](https://github.com/golang/go/blob/master/src/internal/sync/mutex.go)

[16] The Go Authors. Go Standard Library Source: src/sync/rwmutex.go (2026) [https://github.com/golang/go/blob/master/src/sync/rwmutex.go](https://github.com/golang/go/blob/master/src/sync/rwmutex.go)

[17] The Go Authors. Go Standard Library Source: src/sync/waitgroup.go (2026) [https://github.com/golang/go/blob/master/src/sync/waitgroup.go](https://github.com/golang/go/blob/master/src/sync/waitgroup.go)

[18] The Go Authors. Go Standard Library Source: src/sync/once.go (2026) [https://github.com/golang/go/blob/master/src/sync/once.go](https://github.com/golang/go/blob/master/src/sync/once.go)

[19] The Go Authors. Go Standard Library Source: src/sync/pool.go (2026) [https://github.com/golang/go/blob/master/src/sync/pool.go](https://github.com/golang/go/blob/master/src/sync/pool.go)

[20] The Go Authors. Go Standard Library Source: src/sync/poolqueue.go (2026) [https://github.com/golang/go/blob/master/src/sync/poolqueue.go](https://github.com/golang/go/blob/master/src/sync/poolqueue.go)

[21] The Go Authors. Go Runtime Source: src/runtime/sema.go (2026) [https://github.com/golang/go/blob/master/src/runtime/sema.go](https://github.com/golang/go/blob/master/src/runtime/sema.go)

[22] The Go Authors. Go Standard Library Source: src/sync/atomic/doc.go (2026) [https://github.com/golang/go/blob/master/src/sync/atomic/doc.go](https://github.com/golang/go/blob/master/src/sync/atomic/doc.go)

[23] Russ Cox (Go Issue #13086). runtime: fall back to fair locks after repeated sleep-acquire failures (2015) [https://github.com/golang/go/issues/13086](https://github.com/golang/go/issues/13086)

[24] Ian Lance Taylor (Go Issue #17953). sync: bad placement of multiple contested locks can cause drastic slowdown (2016) [https://github.com/golang/go/issues/17953](https://github.com/golang/go/issues/17953)

[25] Joe Tsai (Go Issue #23199). sync: Pool example suggests incorrect usage (2017) [https://github.com/golang/go/issues/23199](https://github.com/golang/go/issues/23199)

[26] Rhys Hiltner (Go Issue #33747). sync: Mutex performance collapses with high concurrency (2019) [https://github.com/golang/go/issues/33747](https://github.com/golang/go/issues/33747)

[27] Filippo Valsorda (Cloudflare Engineering). Creative foot-shooting with Go RWMutex (2015) [https://blog.cloudflare.com/creative-foot-shooting-with-go-rwmutex/](https://blog.cloudflare.com/creative-foot-shooting-with-go-rwmutex/)

[28] Cilium Authors (Cilium Issue #29078). EndpointManager self-deadlocks via AuthMap GC (2023) [https://github.com/cilium/cilium/issues/29078](https://github.com/cilium/cilium/issues/29078)

[29] Draveness. Go 语言设计与实现：同步原语与锁 [books] (2020) [https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-sync-primitives/](https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-sync-primitives/)

[30] Changkun Ou et al. (golang.design). Go 语言原本 [books] (2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-13｜调度同步｜channel：从 hchan 到无锁化](./13-channel.md) · [目录](./README.md) · 下一篇：[GS-15｜调度同步｜timer、context 与取消传播](./15-timer-context.md)
