# GS-11｜调度同步｜GMP：goroutine 是怎么被安排上的

> **一句话**：Go 调度器用 `G`（协程）、`M`（OS 线程）与 `P`（逻辑处理器）三层解耦，把本地队列与内存缓存绑定在逻辑核而非阻塞线程上，用四轮互素工作窃取与受限自旋平衡吞吐和延迟，并在 Go 1.25 将默认 `GOMAXPROCS` 推进到容器 cgroup 配额感知与每秒动态更新。
>
> 🎯 **这篇文档解决什么问题**：
> - 2 核配额的 Kubernetes Pod 跑在 24 核宿主机上，平均 CPU 不到 50%，P99.9 却从 26 ms 跳到 76 ms、吞吐减少一半；
> - 开启 `automaxprocs` 与 VPA 后，Pod CPU 配额从 2.05 核缩到 1.94 核，吞吐突然掉半、消费积压，VPA 却反而拒绝扩容；
> - 明确设了 `GOMAXPROCS=4`，进程 OS 线程数却在流量抖动时一路冲到 10,000 上限并直接触发 `fatal error: thread exhaustion` 崩溃；
> - 升级到 Go 1.25 后在线调大容器 CPU limit，进程内 `GOMAXPROCS` 却纹丝不动，原生动态更新仿佛失效。
>
> 使用方式：第 1–2 章拆解 GM 到 GMP 的演化、`g`/`m`/`p` 结构、goroutine 状态机与二层运行队列；第 3–4 章展开四轮互素工作窃取、自旋线程、`handoffp` 线程上限与 Go 1.25 容器感知算术；第 5 章复盘 Uber、Grab、Docker 公开案例与高核数算例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

Go 采用用户态 M:N 协程模型，让数以十万计的轻量级 goroutine 复用少量 OS 线程，以避开传统 1:1 线程栈内存与内核上下文切换成本 [[3]](https://docs.google.com/document/d/1TTj4T2JO42uD5ID9e89oa0sLKhJYD0Y_kqxDv3I3XMw/edit)[[26]](https://golang.design/under-the-hood/)。围绕「goroutine 怎么被放上 CPU」，Go 1.25 调度器呈现五条核心事实：

- **引入 `P` 拆掉了全局锁与线程级缓存的双重瓶颈**：Go 1.0 GM 模型让所有协程创建与唤醒争抢同一把 `Sched.Lock`，8 核机器上 Vtocc 仅吃满 70% CPU 且 14% 耗在 `runtime.futex()`，每 M 挂载最高 2 MiB 的 `mcache` 在 1:100 活跃/总线程比（800 个 M）下占 1,600 MiB；Go 1.1 引入 `P` 将队列与 `mcache` 迁到逻辑核，8 个 P 仅需 16 MiB（降 100.0×），典型程序提速 30%–40% [[3]](https://docs.google.com/document/d/1TTj4T2JO42uD5ID9e89oa0sLKhJYD0Y_kqxDv3I3XMw/edit)[[4]](https://go.dev/doc/go1.1)。
- **二层队列用 256 槽环缓冲加 1 槽 `runnext` 换取无锁局部性**：每 P 独占 256 槽环形队列 `runq` 与 1 槽高优 `runnext`（本地总容量 257 个 G）；溢满 256 槽时经 `runqputslow` 一次摘走头部 128 个加新 G 共 129 个批量挂入全局 `sched.runq`，并在每 61 次调度（1.6%）抽查 1 次全局队列防饥饿 [[10]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/runtime2.go)[[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)。
- **工作窃取按互素步长最多扫 4 轮，自旋线程压在繁忙 P 的半数以内**：`stealWork` 跳过 `idlepMask` 空闲 P，按互素步长枚举其余 `N - 1` 个 P，4 轮最坏跨越 $`4(N - 1)`$ 个远端队列（64 核达 252 次），偷走受害者头部 $`\lceil q/2 \rceil`$ 个 G，仅第 4 轮避让 3 µs 后才碰 `runnext`；`2 * nmspinning < busyP` 将自旋 M 封顶在繁忙 P 的一半 [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)[[18]](https://github.com/golang/go/issues/28808)。
- **`GOMAXPROCS` 只锁活跃 P 数量，不限制阻塞系统调用拉起的 OS 线程 M**：陷入阻塞 I/O 或 cgo 的 M 经 `handoffp` 将 P 交给空闲或新建线程；若无并发上限，线程数可突破 `GOMAXPROCS` 直撞 `sched.maxmcount = 10,000` 触发致命崩溃 [[15]](https://pkg.go.dev/runtime/debug)[[24]](https://github.com/moby/moby/issues/15258)。
- **Go 1.25 原生容器感知采用 `max(2, ceil(L))` 与每秒巡检**：Go 1.5 默认 `NumCPU` 曾在 100 ms CFS 周期内引发 91.7 ms 冻结（Uber 2 核吞吐减半） [[5]](https://go.dev/doc/go1.5)[[21]](https://github.com/uber-go/automaxprocs)，而 `automaxprocs` 下取整又在 1.94 核浪费 48.5% 配额并锁死 VPA（Grab 实测） [[23]](https://engineering.grab.com/performance-bottlenecks-go-apps)；Go 1.25 在 Linux 上读取 cgroup CPU limit（忽略 CPU request）取 $`\min(\text{affinity},\ \max(2,\ \lceil L \rceil))`$ 并每秒巡检更新，但残留 `GOMAXPROCS` 环境变量或 `automaxprocs` 会将其禁用 [[6]](https://go.dev/doc/go1.25)[[12]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/cgroup_linux.go)。

沿着本书「结构、时序、成本、演进」四个维度，本篇落在并发调度的核心编排层：结构维度剖析 `g`/`m`/`p`/`gobuf` 字段与 goroutine 状态机；时序维度追踪 `schedule` → `findRunnable` → `stealWork` → `handoffp`；成本维度量化队列批搬运、四轮窃取次数、自旋上限与 CFS 100 ms 窗口冻结算术；演进维度串起 Go 1.0 GM、Go 1.1 GMP、Go 1.5 默认多核到 Go 1.25 容器感知的因果链。前置闭包见 [GS-10](./10-function-closure.md)；抢占、`sysmon` 与 `netpoller` 见 [GS-12](./12-preemption-sysmon.md)；定时器堆见 [GS-15](./15-timer-context.md)；`mcache` 见 [GS-16](./16-memory-allocator.md)；连续栈见 [GS-19](./19-stack-management.md)；`trace` 与指标见 [GS-20](./20-runtime-metrics-trace.md)。

![Go 调度器四代演进：从全局锁 GM 到容器感知 GMP](assets/11-gmp-scheduler/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为什么 Go 要在 G 和 M 之间多塞一层 P | GM 四大瓶颈、`g`/`m`/`p`/`gobuf`、`atomicstatus` 状态机 | `runtime/runtime2.go`、`pprof/goroutine` |
| 第 2 章 | 本地队列与全局队列怎样配合既快又不饿死 | `runq[256]` + `runnext`、溢满搬 129、61 轮查全局 | `GODEBUG=schedtrace=1000` |
| 第 3 章 | 空核怎么窃取任务，阻塞调用为何冲破 `GOMAXPROCS` | `stealWork` 四轮互素、`nmspinning`、`handoffp` 与 10,000 上限 | `go tool trace`、`pprof/threadcreate` |
| 第 4 章 | Go 1.25 容器感知怎么算，旧配置为何让它失效 | `adjustCgroupGOMAXPROCS`、CFS 100 ms 周期、`SetDefaultGOMAXPROCS` | `runtime/metrics`、`/sys/fs/cgroup/cpu.max` |
| 第 5 章 | 真实大规模服务踩过哪些调度与容器配额坑 | Uber CFS 冻结、Grab 小数丢核、Docker 线程耗尽、高核空窃取 | `cpu.stat`、`schedtrace`、火焰图 |
| 第 6 章 | 值班现场碰到调度尾延迟或线程膨胀该怎么查 | 12 项量化核查与处置阈值 | `GODEBUG`、`runtime/metrics`、`go tool trace` |

---

## 第 1 章 · G、M、P 的解剖与 GM 到 GMP 的演化

Go 1.0 时代没有 `P`，只有代表协程的 `G` 和代表 OS 线程的 `M`。2012 年 5 月 Dmitry Vyukov 在《Scalable Go Scheduler Design Doc》中用生产剖析数据揭示了 GM 模型的扩展上限，奠定了沿用至今的 GMP 架构 [[3]](https://docs.google.com/document/d/1TTj4T2JO42uD5ID9e89oa0sLKhJYD0Y_kqxDv3I3XMw/edit)。

### 1.1 GM 模型的四道瓶颈与引入 P 的内存收益

Vyukov 记录了一组直接促成重写的生产数据：数据库代理 Vtocc 在 8 核机器上最高仅吃到 70% CPU，火焰图显示整整 14% 的时间耗在内核互斥等待 `runtime.futex()` 上 [[3]](https://docs.google.com/document/d/1TTj4T2JO42uD5ID9e89oa0sLKhJYD0Y_kqxDv3I3XMw/edit)。旧 GM 调度器卡在四个结构性缺陷上：

1. **单一全局互斥锁（`Sched.Lock`）**：协程创建、退出、唤醒与取 G 全串行争抢一把锁，核数一多锁竞争盖过业务计算。
2. **高频协程交接（`G.nextg`）**：M 创建或唤醒新 G 后常交给其他线程执行，破坏 CPU L1/L2 缓存局部性。
3. **每 M 绑定内存缓存（`M.mcache`）**：分配器给每个线程配免锁缓存 `mcache`（单个最高 2 MiB，见 [GS-16](./16-memory-allocator.md)）。大量阻塞 syscall 下，活跃 M 与总 M 比例可达 1:100。按 `calc/11.py` 复算，8 核若存 800 个 OS 线程（8 活跃、792 阻塞），GM 仅 `mcache` 就耗 $`800 \times 2 = 1{,}600\text{ MiB}`$；迁到 8 个 P 上仅需 $`8 \times 2 = 16\text{ MiB}`$，内存缩小 100.0×。
4. **激进的线程休眠与唤醒**：密集系统调用下 M 反复进内核 `futex` 睡醒，调度开销压倒短任务本身。

Go 1.1（2013 年 5 月）落地 GMP 模型 [[4]](https://go.dev/doc/go1.1)：在 G 与 M 间插入代表「执行 Go 代码所需本地资源」的逻辑处理器 `P`，全局共 `GOMAXPROCS` 个活跃 P 排成数组 `allp`，把 `mcache`、本地队列 `runq`、G 复用池 `gFree` 与 `defer` 池迁到 P 上。M 只有绑定 P 才能跑用户 Go 代码；一旦陷入慢 syscall 或空闲，P 立刻剥离交给其他 M。Go 1.1 借此连同网络轮询器紧耦合让典型程序提速 30%–40% [[4]](https://go.dev/doc/go1.1)。Go 1.5（2015 年 8 月）随即将 `GOMAXPROCS` 默认值从 1 改为逻辑核数，把多核并行变成默认形态 [[5]](https://go.dev/doc/go1.5)。

![GMP 三角把缓存与队列留在逻辑核，释放阻塞线程](assets/11-gmp-scheduler/fig-02.svg)

### 1.2 `g`、`m`、`p` 与 `gobuf` 的关键字段解剖

对照 Go 1.25 `runtime/runtime2.go` [[10]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/runtime2.go)（以及两本解读书索引 [[25]](https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-goroutine/)[[26]](https://golang.design/under-the-hood/)），三元组职责由以下字段锚定：

```go
// runtime/runtime2.go (Go 1.25 关键字段节选)
type gobuf struct {
    sp   uintptr        // 栈顶指针
    pc   uintptr        // 恢复执行指令地址
    g    guintptr       // 反向指向所属 g
    ctxt unsafe.Pointer // 闭包上下文（GC 扫栈视作根，无需写屏障）
    lr   uintptr        // ARM/RISC-V 链接寄存器
    bp   uintptr        // 帧指针
}

type g struct {
    stack        stack         // 连续栈边界 [lo, hi)，初始 2 KiB 起步
    stackguard0  uintptr       // 栈增长检查与抢占哨兵（stackPreempt）
    m            *m            // 当前绑定的 OS 线程 M
    sched        gobuf         // 切换时保存的寄存器上下文
    syscallsp    uintptr       // _Gsyscall 时的 sp，供 GC 与 traceback 使用
    syscallpc    uintptr       // _Gsyscall 时的 pc
    atomicstatus atomic.Uint32 // 状态机与 _Gscan 栈锁位
    goid         uint64        // 唯一协程 ID（从 P.goidcache 批量领号）
    schedlink    guintptr      // 全局队列或 gFree 链表指针
    preempt      bool          // 抢占标记
}

type m struct {
    g0       *g       // 系统调度栈（固定大栈，跑 schedule/malloc/GC）
    curg     *g       // 当前运行的用户 goroutine
    p        puintptr // 持有的活跃 P（执行 Go 代码时非空）
    nextp    puintptr // 唤醒前预分配的下一个 P
    oldp     puintptr // 进系统调用前持有的 P，返回时优先夺回
    spinning bool     // 自旋找活标记，计入 sched.nmspinning
    lockedg  guintptr // runtime.LockOSThread 绑定的独占 G
    park     note     // OS 级休眠原语（Linux futex）
}

type p struct {
    id          int32
    status      uint32        // Go 1.25: _Pidle/_Prunning/_Psyscall/_Pgcstop/_Pdead
    schedtick   uint32        // 每调度一次递增，模 61 抽查全局队列
    syscalltick uint32        // 每进出系统调用递增，供 sysmon 检测卡死
    m           muintptr      // 反向指向绑定 M（空闲为 nil）
    mcache      *mcache       // 本 P 专属小对象分配缓存
    runqhead    uint32        // 环缓冲头（消费端与窃取端 CAS 推进）
    runqtail    uint32        // 环缓冲尾（仅属主 P 写入）
    runq        [256]guintptr // 256 槽无锁本地可运行队列
    runnext     guintptr      // 1 槽最高优直通位，继承剩余时间片
    gFree       gList         // 退出协程本地复用池
}
```

这套布局包含三处关键取舍：

- **用户栈与 `g0` 栈隔离**：每个 M 自带不可增长的系统栈 `g0`，进入 `schedule()`、堆分配、栈扩容或 GC 时经 `mcall`/`systemstack` 切到 `g0` 执行，避免撑爆 2 KiB 用户栈，也保证用户栈搬迁（`_Gcopystack`）时没有调度器栈帧夹杂其中（见 [GS-19](./19-stack-management.md)）。
- **用户态轻量切换**：协程切换只需在 `gogo` 与 `mcall` 间读写 `gobuf` 的 `sp`/`pc`/`bp`/`lr`/`ctxt`，不进内核、不切页表、不刷 TLB。
- **P 的五态与 Go 1.26 简化**：Go 1.25 中 `p.status` 含 `_Pidle`（队列必空）、`_Prunning`（M 独占）、`_Psyscall`（陷入系统调用、可被 CAS 夺走）、`_Pgcstop`（STW 停顿）与 `_Pdead`（缩容退役复用）。演进注记：Go 1.26 消除了返回 M 与 `sysmon` 对 `_Psyscall` 的 CAS 竞态，将该状态标为 `_Psyscall_unused`，改为直接通过 G 状态判别。

### 1.3 goroutine 状态机与 `_Gscan` 栈所有权锁

`runtime/runtime2.go` 注释明确指出：`g.atomicstatus` 既是生命周期标记，也是一把保护 goroutine 栈所有权的锁 [[10]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/runtime2.go)。Go 1.25 核心状态由低 12 位编码（5 `_Gmoribund_unused` 与 7 `_Genqueue_unused` 为历史保留位），高位 `_Gscan = 0x1000` 按位或组成 GC 扫描复合态：

- **`_Gidle` (0)**：刚由 `malg` 分配，尚未初始化；
- **`_Grunnable` (1)**：在本地或全局队列候场，未占有栈，等待 `execute()` 切入；
- **`_Grunning` (2)**：绑定 M 与 P 执行用户代码，独占栈所有权；
- **`_Gsyscall` (3)**：陷入系统调用，占 M 与栈但不再拥有 P（不得碰 `g.m.p`）；
- **`_Gwaiting` (4)**：因 channel、mutex、timer 或 netpoll 调 `gopark()` 挂起，不在任何运行队列中，待事件调 `goready()` 推回 `_Grunnable`；
- **`_Gdead` (6)**：退出进 `goexit0()` 清场，携复用栈归入 `p.gFree`；
- **`_Gcopystack` (8)** 与 **`_Gpreempted` (9)**：分别用于连续栈搬迁与 `suspendG` 抢占挂起（需由发起方 CAS 转为 `_Gwaiting` 接管唤醒责任）。

所有转换经 `casgstatus()` 原子推进。当 GC 给协程置上 `_Gscan` 位（如 `_Gscanwaiting = 0x1004`），调度器尝试拉起或搬栈都会在 `casgstatus` 中自旋避让，直至扫栈完成清位，无锁消除扫栈与执行间的数据竞争。

![goroutine 状态机以 atomicstatus 锁住栈所有权](assets/11-gmp-scheduler/fig-03.svg)

---

## 第 2 章 · 两层运行队列：`runnext`、256 槽环缓冲与全局队列均衡

Go 1.25 采用「每 P 本地无锁队列 + 全局加锁队列」二层拓扑，既把绝大多数调度留在单核 L1/L2 缓存里，又靠批量溢写和周期抽查防住锁风暴与队列饥饿 [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)。

### 2.1 本地 256 槽环缓冲、`runnext` 与满溢搬迁 129 个 G

每 P 本地由 1 槽 `runnext` 与 256 槽环形数组 `runq`（下标 `0..255`）构成，总容量 $`256 + 1 = 257`$ 个 G。`newproc` 创建协程或 `goready` 唤醒协程时，调用 `runqput(pp, gp, next=true)` [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)：

1. **优先抢占 `runnext`**：用 CAS 将 `gp` 写入 `pp.runnext`；若原槽为空直接返回，若原槽已有 `oldnext` 则将其顶出压入 `pp.runq` 尾部。
2. **时间片继承换局部性**：在「发 channel → 立刻阻塞等回包」的通信模式下，被唤醒协程大概率立刻读取尚在当前核 L1 缓存里的数据。放进 `runnext` 并在 `runqget()` 时置 `inheritTime = true`（继承当前时间片余量），能把乒乓协作的协程组打包连续跑完，免去排到 256 槽队尾的长尾等待 [[10]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/runtime2.go)。
3. **单写多读无锁环缓冲**：仅属主 P 经 `StoreRel` 写 `runqtail`，属主消费 `runqget` 与远端窃取 `runqgrab` 经 `LoadAcq` + `CasRel` 推进 `runqhead`。这套源自 Chase-Lev 无锁双端队列思想的设计让本地入队通常连 CAS 都省掉 [[2]](https://doi.org/10.1145/1073970.1073974)。
4. **满 256 槽溢写 `runqputslow`**：当 `t - h == 256`，慢路径先按 `(h+i)%256` 摘出环缓冲逻辑前半段（从 `runqhead` 起的 128 个 G）并用一次 `CasRel(&pp.runqhead, h, h+128)` 提交消费，拼上新来的 `gp` 经 `schedlink` 串成长度 129 的链表，仅抢一次 `sched.lock` 批量挂入全局队列 `sched.runq`，本地留下逻辑后半段 128 个 G 继续无锁运行。

![本地 256 槽环缓冲与 runnext 溢满时一次搬 129 个 G](assets/11-gmp-scheduler/fig-04.svg)

### 2.2 全局队列批量拉取与 61 轮公平兜底

`runnext` 的 LIFO 偏好存在一个结构隐患：两条协程在 P0 上高频互唤会不断占据 `runnext`，导致溢出到全局队列或慢系统调用返回的协程长期挨饿。`findRunnable()` 用两道算术规则守住公平 [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)：

- **每 61 轮强制抽 1 次全局队列**：检查本地队列前先判断 `pp.schedtick % 61 == 0 && !sched.runq.empty()`，命中则加 `sched.lock` 经 `globrunqget()` 取 1 个 G 执行。选质数 61（占比 1.6%）既摊低锁频率又避开 2 的幂次周期共振；在无 `sysmon` 的特殊平台上，`runqput` 直接禁用 `runnext` 以防无限继承时间片。
- **本地排空后按份额批量领走**：本地 `runqget` 返回 `nil` 且全局非空时，调用 `globrunqgetbatch(128)`（上限为本地队列一半 128），按如下公式抓取：

$$
n = \min\!\left(128,\ Q,\ \left\lfloor \frac{Q}{\text{GOMAXPROCS}} \right\rfloor + 1\right)
$$

抓回的 $`n`$ 个 G 里第 1 个立刻执行，其余 $`n - 1`$ 个填进本 P 本地 `runq`。按 `calc/11.py` 复算五组 `(GOMAXPROCS, Q)`：

| `GOMAXPROCS` ($`P`$) | 全局队列长度 ($`Q`$) | 单次拉取总数 ($`n`$) | 直接执行 + 填本地 `runq` | 全局队列剩余 |
|---|---|---|---|---|
| 4 | 16 | 5 | 1 + 4 | 11 |
| 8 | 129 | 17 | 1 + 16 | 112 |
| 8 | 512 | 65 | 1 + 64 | 447 |
| 4 | 1,000 | 128 | 1 + 127 | 872 |
| 16 | 2,000 | 126 | 1 + 125 | 1,874 |

`P=8` 遇单次溢写 `Q=129` 时每核一次领 17 个，最多 8 次加锁就能摊平；`P=4, Q=1,000` 时上界 128 只填满本地半数（127 槽），给后续新协程留出 129 槽缓冲，避免刚拉回就再次溢出。

### 2.3 用 `GODEBUG=schedtrace` 读出二层队列水位

注入 `GODEBUG=schedtrace=1000` 会让 `sysmon` 每秒打印一行队列与线程摘要（加 `scheddetail=1` 展开各 P/M/G 明细） [[14]](https://pkg.go.dev/runtime)：

```text
SCHED 4012ms: gomaxprocs=8 idleprocs=0 threads=19 spinningthreads=1 needspinning=0 idlethreads=7 runqueue=42 [18 24 0 11 9 31 4 15]
```

其中 `gomaxprocs=8` 与 `idleprocs=0` 显示 8 个 P 全忙；`threads=19` 为总 OS 线程、`idlethreads=7` 休眠；`spinningthreads=1` 为自旋找活线程；`runqueue=42` 是全局队列积压，`[18 24 0 11 9 31 4 15]` 是 P0–P7 各自本地队列深度。若 `idleprocs=0` 且全局与本地双高位，说明算力打满或遭 CFS 限流；若 `threads` 远超 `gomaxprocs` 且单调爬升，则指向下章阻塞 syscall 的 `handoffp` 膨胀。

---

## 第 3 章 · 工作窃取、自旋线程与系统调用 `handoffp`

当某 P 排空了本地、全局与非阻塞 `netpoll`，调度器要在「立即 `futex` 休眠拉长唤醒延迟」与「无限空转打满总线」之间走钢丝。Go 1.25 用四轮互素窃取、受限自旋协议与延迟解绑 `handoffp` 稳住这一平衡 [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)。

### 3.1 Fork-Join 工作窃取、四轮互素扫描与 `ceil(q/2)` 偷半

Blumofe 与 Leiserson 在 1999 年 JACM 证明，对计算量 $`T_1`$、关键路径 $`T_\infty`$ 的完全严格多线程计算，随机化工作窃取在 $`P`$ 核上的期望执行时间为 $`T_1/P + O(T_\infty)`$、空间上界线性受控于 $`S_1 P`$ [[1]](https://doi.org/10.1145/324133.324234)。Go 的 `findRunnable()` 固定按六级顺序找活：GC/安全点/到期定时器/Mark Worker → 每 61 轮查全局 → 本地 `runqget` → 全局 `globrunqgetbatch(128)` → 单线程非阻塞 `netpoll(0)`（详见 [GS-12](./12-preemption-sysmon.md)） → 满足自旋门槛后进入 `stealWork()` [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)。

`stealWork()` 的扫描细节极为克制：

- **互素步长无重复枚举**：`procresize(nprocs)` 时 `stealOrder.reset(nprocs)` 预算全部与 `N = GOMAXPROCS` 互素的步长 `coprimes`（数量为欧拉函数 $`\varphi(N)`$）。每次窃取随机抽起点 `pos` 与步长 `inc` 按 `(pos + inc) % N` 遍历，确保恰好访问全部 $`N`$ 个 P 各一次且多窃取者错峰分散。
- **空闲位图剪枝**：跳过自身并读取原子掩码 `idlepMask.read(pos)`，空闲 P 直接跳过，不碰其缓存行。
- **4 轮扫描与末轮 3 µs 避让**：`stealTries = 4`。前 3 轮（`i = 0, 1, 2`）只偷受害者 `p2.runq`，不碰定时器与 `runnext`；仅第 4 轮（`i = 3`）才检查 `p2.timers` 并在 `p2.runq` 为空时允许 CAS 偷走 `p2.runnext`。若此时 `p2.status == _Prunning`，偷 `runnext` 前先执行 `usleep(3)` 退让 3 µs（相对约 50 ns 的 channel 交接给足 50× 余量；低精度时钟平台退化为 `osyield()`），防止抢走 `p2` 下一瞬就要自跑的协程引起跨核颠簸。
- **头部向上取整偷半**：`runqgrab` 计算 `n = t - h; n = n - n/2`，即 $`\lceil q / 2 \rceil`$；`runqsteal` 返回其中最后一个 G 立刻执行，其余 $`n - 1`$ 个推进窃取者本地 `runq`。

![工作窃取四轮互素扫描，末轮避让 3 µs 才碰 runnext](assets/11-gmp-scheduler/fig-05.svg)

用 `calc/11.py` 复算 `GOMAXPROCS = 1..64` 下单次 `stealWork()` 跨越远端本地队列的规模与自旋上限：

| `GOMAXPROCS` ($`N`$) | 单轮最多跨越远端队列 ($`N-1`$) | 4 轮最坏跨越总次数 ($`4(N-1)`$) | 互素步长数 ($`\varphi(N)`$) | 不同随机遍历序列 ($`N\varphi(N)`$) | 全忙态自旋 M 上限 ($`\lfloor N/2 \rfloor`$) |
|---|---|---|---|---|---|
| 1 | 0 | 0 | 1 | 1 | 0 |
| 2 | 1 | 4 | 1 | 2 | 1 |
| 4 | 3 | 12 | 2 | 8 | 2 |
| 8 | 7 | 28 | 4 | 32 | 4 |
| 12 | 11 | 44 | 4 | 48 | 6 |
| 16 | 15 | 60 | 8 | 128 | 8 |
| 32 | 31 | 124 | 16 | 512 | 16 |
| 56 | 55 | 220 | 24 | 1,344 | 28 |
| 64 | 63 | 252 | 32 | 2,048 | 32 |

再对照受害者队列长度 $`q`$ 不同时的 `runqgrab` 切分结果（`calc/11.py` 输出）：

| 受害者 `runq` 长度 ($`q`$) | 偷走总数 ($`\lceil q/2 \rceil`$) | 窃取者直跑 + 填本地 `runq` | 受害者保留 ($`\lfloor q/2 \rfloor`$) |
|---|---|---|---|
| 1 | 1 | 1 + 0 | 0 |
| 2 | 1 | 1 + 0 | 1 |
| 5 | 3 | 1 + 2 | 2 |
| 16 | 8 | 1 + 7 | 8 |
| 128 | 64 | 1 + 63 | 64 |
| 256 | 128 | 1 + 127 | 128 |

核数升至 56 或 64 时，单个空 M 休眠前最坏要扫 220–252 个远端队列；多空核同时自旋时跨核缓存行探测逼近 $`O(N^2)`$，这正是 `golang/go#28808` 在 56 核 Xeon 上观测到的空窃取退化 [[18]](https://github.com/golang/go/issues/28808)。

### 3.2 自旋线程（`nmspinning`）的「至少一席、至多半数」平衡

`runtime/proc.go` 用四条协同规则控制自旋线程数 `sched.nmspinning` [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)：

- **提交侧（`wakep`）**：`newproc`/`goready` 唤醒空闲 P 前先查 `sched.nmspinning.Load() != 0 || !sched.nmspinning.CompareAndSwap(0, 1)`，只要场上已有至少 1 个自旋 M 就不多唤醒，削平唤醒风暴。
- **自旋侧（`findRunnable`）**：非自旋 M 进入窃取前需先满足 `mp.spinning || 2 * sched.nmspinning.Load() < gomaxprocs - sched.npidle.Load()`，把自旋线程封顶在繁忙 P 的半数以内，避免高核低并行下空烧 CPU。
- **找活接力（`resetspinning`）**：自旋 M 偷到任务准备执行时递减 `nmspinning`；若恰好归零且仍有空闲 P，主动调 `wakep()` 补上一个接班自旋线程，让并行度逐级铺开。
- **扑空双检防丢唤醒**：4 轮无果后线程先归还 P，再严格按「递减 `nmspinning` → `#StoreLoad` 内存屏障 → `checkRunqsNoP` 复查所有队列」收尾，捕回窗口期内刚提交的新任务，杜绝「队列有活、线程全睡」。

### 3.3 系统调用快慢双路径、`handoffp` 与 10,000 线程硬上限

`GOMAXPROCS` 只约束同时执行用户 Go 代码的活跃 P 数量，对陷入阻塞系统调用或 cgo 的 OS 线程 M 不设限 [[7]](https://go.dev/blog/container-aware-gomaxprocs)[[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)。系统调用在 Go 1.25 走快慢双路径：

1. **快路径（`entersyscall`）**：短系统调用只记 `gp.m.oldp = pp`、置 P 为 `_Psyscall` 并清 `m.p`，不立刻转交 P；返回时 `exitsyscallfast(oldp)` 用 CAS 抢回原 P，零线程切换继续热缓存执行。
2. **立即交接与 `sysmon` 剥离**：已知长阻塞调用走 `entersyscallblock` 当场 `handoffp(releasep())`；意外慢调（磁盘卡顿、cgo 阻塞、NFS 挂起）由 `sysmon` 巡检发现 P 有本地活或阻塞超 10 ms 后经 `retake` 剥离并调 `handoffp(pp)`（`sysmon` 详析见 [GS-12](./12-preemption-sysmon.md)）。
3. **`handoffp` → `startm` → `checkmcount(10000)`**：只要 `pp` 本地有活、全局队列非空、GC/Trace 需要工作或无空闲/自旋 P，`handoffp` 就经 `startm` 从 `sched.midle` 取空闲 M 或调 `newm()` 创建新 OS 线程。新线程在 `checkmcount()` 校验默认硬上限 `sched.maxmcount = 10000` [[15]](https://pkg.go.dev/runtime/debug)，超限即打印 `runtime: program exceeds 10000-thread limit` 并以 `fatal error: thread exhaustion` 终止，防止失控阻塞拖垮宿主机线程表 [[17]](https://github.com/golang/go/issues/4056)。
4. **慢返回（`exitsyscall0`）**：失掉 P 的 M1 返回后若抢不到任何空闲 P，便将 `gp` 置 `_Grunnable` 挂入全局队列 `sched.runq`，M1 归入 `sched.midle` 休眠。

![阻塞系统调用靠 handoffp 交接 P，慢调绕开 GOMAXPROCS](assets/11-gmp-scheduler/fig-06.svg)

注意边界：标准库 `net` 的 TCP/UDP 读写由非阻塞 socket 加 `netpoller`（`epoll`/`kqueue`/`IOCP`）接管，等待网络数据时协程转 `_Gwaiting` 释放 M，不额外耗线程（见 [GS-12](./12-preemption-sysmon.md)）；真正触发 `handoffp` 线程膨胀的是本地文件阻塞 I/O、阻塞 cgo（含 cgo DNS 解析器）以及把 socket 副本当阻塞描述符读写的第三方库 [[17]](https://github.com/golang/go/issues/4056)。

---

## 第 4 章 · `GOMAXPROCS` 演进与 Go 1.25 容器感知默认值

Go 1.5 将默认 `GOMAXPROCS` 改为 `runtime.NumCPU()` [[5]](https://go.dev/doc/go1.5)，在容器时代引发了长达十年的配额错位。2025 年 8 月 Go 1.25 落地原生容器感知（`golang/go#73193`，承接 2019 年 `golang/go#33803`），终于把默认值与 Linux cgroup 限额对齐 [[6]](https://go.dev/doc/go1.25)[[19]](https://github.com/golang/go/issues/33803)[[20]](https://github.com/golang/go/issues/73193)。

### 4.1 并行度与吞吐量配额的错位：Linux 100 ms CFS 窗口算术

Go 官方博客精准指出了两套模型的鸿沟：`GOMAXPROCS` 限定并行度（同时运行协程的线程数），而 cgroup CPU limit 限定吞吐量（单周期内累计消耗的 CPU 时间） [[7]](https://go.dev/blog/container-aware-gomaxprocs)。Kubernetes 默认使用 100 ms 的 Linux CFS 周期（cgroup v2 `/sys/fs/cgroup/cpu.max`，v1 `cpu.cfs_period_us = 100000`，详见 [SRE-System · cgroups v2 与 PSI](https://zyaochen.github.io/sre-system/11-cgroups-v2-psi/)）。2.0 核容器每 100 ms 墙钟周期分得 200 ms CPU 预算；若跑在多核宿主机上且 `GOMAXPROCS = P` 满载启动（如请求突发或后台 GC 并发标记，见 [GS-17](./17-gc-mark-barrier.md)），耗尽与冻结时长为：

$$
t_{\text{exhaust}} = \min\!\left(100\text{ ms},\ \frac{L \times 100\text{ ms}}{P}\right), \qquad t_{\text{freeze}} = 100\text{ ms} - t_{\text{exhaust}}
$$

按 `calc/11.py` 对 2.0 核配额（200 ms/100 ms）复算 8 档 `GOMAXPROCS`：

| `GOMAXPROCS` ($`P`$) | 满载耗尽 200 ms 时间 ($`t_{\text{exhaust}}`$) | 周期内容器冻结时长 ($`t_{\text{freeze}}`$) | 调度器行为特征 |
|---|---|---|---|
| 1 | 100.0 ms | 0.0 ms | 零冻结，浪费 50.0% 配额 |
| 2 | 100.0 ms | 0.0 ms | 贴合配额，零冻结、满吞吐 |
| 3 | 66.7 ms | 33.3 ms | 突发时尾部停顿 33.3 ms |
| 4 | 50.0 ms | 50.0 ms | 跑半周期、冻半周期 |
| 8 | 25.0 ms | 75.0 ms | 每 100 ms 被内核强停 75.0 ms |
| 16 | 12.5 ms | 87.5 ms | 跑 12.5 ms 冻结 87.5 ms |
| 24 | 8.3 ms | 91.7 ms | 8.3 ms 烧光配额，冻结 91.7 ms |
| 64 | 3.1 ms | 96.9 ms | 3.1 ms 瞬时烧光，冻结 96.9 ms |

即便 1 分钟平均 CPU 仅 40%，只要个别 100 ms 窗口内 24 个线程齐发，整只容器就在 8.3 ms 后被内核一刀切冻结 91.7 ms，落入冻结期的请求直接叠加近 100 ms 尾延迟；若恰逢 GC STW 汇聚，正常 P 还要苦等被挂起线程响应抢占信号，放大全局停顿 [[7]](https://go.dev/blog/container-aware-gomaxprocs)[[19]](https://github.com/golang/go/issues/33803)。

### 4.2 Go 1.25 容器感知实现：`max(2, ceil(L))`、忽略 CPU request 与每秒动态更新

Go 1.25 在 `runtime/cgroup_linux.go` 与 `internal/runtime/cgroup/cgroup_linux.go` 中实现容器感知，并在 `go.mod` 声明 `go 1.25` 及以上时默认开启 [[6]](https://go.dev/doc/go1.25)[[12]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/cgroup_linux.go)[[13]](https://github.com/golang/go/blob/master/src/internal/runtime/cgroup/cgroup_linux.go)：

```go
// runtime/cgroup_linux.go (Go 1.25)
func adjustCgroupGOMAXPROCS(procs int32, cpu cgroup.CPU) int32 {
    limit, ok, err := cgroup.ReadCPULimit(cpu)
    if err == nil && ok {
        limit = ceil(limit)
        limit = max(limit, 2)
        if int32(limit) < procs {
            procs = int32(limit)
        }
    }
    return procs
}
```

这套实现锚定四项设计选择：

1. **兼容 v1/v2 并缓存 fd**：`defaultGOMAXPROCSInit()` 启动时解析 `/proc/self/cgroup` 与 `/proc/self/mountinfo` 打开 cgroup v1（`cpu.cfs_quota_us`/`cpu.cfs_period_us`）或 v2（`cpu.max`）限额文件并常开缓存，取进程 CPU 亲和数 `getCPUCount()` 与 $`\max(2,\ \lceil L \rceil)`$ 两者之小。
2. **向上取整且保底为 2**：不同于 `automaxprocs` 下取整且最小 1，Go 1.25 对小数配额向上取整（1.94 → 2、2.3 → 3）以用满配额并避免 VPA 死锁；下限取 2（1 核宿主机仍保 1）防止低配额容器退化为纯单线程 [[7]](https://go.dev/blog/container-aware-gomaxprocs)[[20]](https://github.com/golang/go/issues/73193)。
3. **只读 CPU limit，忽略 CPU request**：`cpu.shares`/`cpu.weight` 是争抢权重而非硬天花板；忽略 request 才能让不设 limit 的容器继续借用宿主机空闲算力。
4. **每秒动态巡检在线扩缩**：`sysmon` 每 1 秒（`lastgomaxprocs + 1e9 <= now`）重读缓存 fd；配额变化时唤醒 `updateMaxProcsGoroutine` 经短暂 STW 调 `procresize(newprocs)` 在线伸缩 `allp` 与 `stealOrder`，免重启适配 Kubernetes 原地垂直扩容 [[11]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)。

用 `calc/11.py` 复算九组典型容器×宿主机规格（同时标出 Go ≤1.24 相对配额的超配倍率，如 0.5/8 核为 16×、1.94/16 核为 8.2×、2.0/24 核为 12×、2.3/16 核为 7.0×）：

| 容器配额 / 宿主机规格 | Go ≤1.24 (`NumCPU` / 超配) | 旧版耗尽 / 冻结 | `automaxprocs` (`floor`) | Go 1.25 `max(2, ceil(L))` | Go 1.25 耗尽 / 冻结 |
|---|---|---|---|---|---|
| 0.5 核 / 8 核宿主机 | 8 (16.0×) | 6.2 ms / 93.8 ms | 1 | 2 | 25.0 ms / 75.0 ms |
| 1.0 核 / 8 核宿主机 | 8 (8.0×) | 12.5 ms / 87.5 ms | 1 | 2 | 50.0 ms / 50.0 ms |
| 1.5 核 / 8 核宿主机 | 8 (5.3×) | 18.8 ms / 81.2 ms | 1 | 2 | 75.0 ms / 25.0 ms |
| 1.94 核 / 假设 16 核宿主机 (Grab 配额) | 16 (8.2×) | 12.1 ms / 87.9 ms | 1 | 2 | 97.0 ms / 3.0 ms |
| 2.0 核 / 24 核宿主机 (Uber) | 24 (12.0×) | 8.3 ms / 91.7 ms | 2 | 2 | 100.0 ms / 0.0 ms |
| 2.3 核 / 16 核宿主机 | 16 (7.0×) | 14.4 ms / 85.6 ms | 2 | 3 | 76.7 ms / 23.3 ms |
| 4.0 核 / 32 核宿主机 | 32 (8.0×) | 12.5 ms / 87.5 ms | 4 | 4 | 100.0 ms / 0.0 ms |
| 8.0 核 / 64 核宿主机 | 64 (8.0×) | 12.5 ms / 87.5 ms | 8 | 8 | 100.0 ms / 0.0 ms |
| 0.5 核 / 1 核宿主机 (单核边界) | 1 (2.0×) | 50.0 ms / 50.0 ms | 1 | 1 | 50.0 ms / 50.0 ms |

源码注释同时明确了两项限制 [[12]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/cgroup_linux.go)：仅读取进程所在的叶子 cgroup 限额（不逐级上溯父 cgroup），且 cgroup 路径仅在启动时解析一次，运行期迁移进程至另一条 cgroup 路径不会被察觉。

![容器内三种 GOMAXPROCS 策略在不同配额下的分歧](assets/11-gmp-scheduler/fig-07.svg)

### 4.3 `GODEBUG` 开关、`runtime.SetDefaultGOMAXPROCS` 与迁移决策

升级 Go 1.25 最易踩中的暗坑是「隐式禁用」 [[6]](https://go.dev/doc/go1.25)[[9]](https://go.dev/doc/godebug)：

- **手工覆盖关闭自动特性**：只要设置了 `GOMAXPROCS` 环境变量，或代码（含历史残留的 `_ "go.uber.org/automaxprocs"`）调用过 `runtime.GOMAXPROCS(n)`，`sched.customGOMAXPROCS` 即置真，容器感知与每秒巡检同步停摆。
- **`runtime.SetDefaultGOMAXPROCS()` 恢复默认**：Go 1.25 新增该函数以清除既有覆盖，立即重算容器默认值并重新打开每秒更新 [[14]](https://pkg.go.dev/runtime)。
- **版本门槛与 `GODEBUG` 回退**：需 `go.mod` 升级到 `go 1.25` 才默认启用；可通过 `GODEBUG=containermaxprocs=0` 或 `updatemaxprocs=0` 分别回退，非默认计数暴露在 `/godebug/non-default-behavior/containermaxprocs:events` [[9]](https://go.dev/doc/godebug)[[16]](https://pkg.go.dev/runtime/metrics)。

![Go 1.25 容器环境该不该手动设置 GOMAXPROCS](assets/11-gmp-scheduler/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：从 CFS 冻结到小数丢核与线程耗尽

三起公开案例与一组高核数示意算例，映射出 GMP 调度器在容器配额、小数核取整、阻塞线程上限与多核空窃取四个维度上的真实工程边界。

![四起生产与开源案例映射 GMP 调度器的四类边界](assets/11-gmp-scheduler/fig-09.svg)

### 【公开事故】Uber 内部负载均衡：24 核宿主机跑 2.0 核配额，吞吐减半且 P99.9 翻近三倍

2019 年 12 月，Uber 工程师在 `uber-go/automaxprocs` Issue #12 中公开了内部 Go 负载均衡服务在 24 核宿主机、200% CPU 配额（2.0 核）下的对照压测（后于 2022 年合入仓库 README） [[21]](https://github.com/uber-go/automaxprocs)[[22]](https://github.com/uber-go/automaxprocs/issues/12)：

| `GOMAXPROCS` | 吞吐（RPS） | P50 延迟（ms） | P99.9 延迟（ms） |
|---|---|---|---|
| 1 | 28,893.18 | 1.46 | 19.70 |
| 2（等于配额） | 44,715.07 | 0.84 | 26.38 |
| 3 | 44,212.93 | 0.66 | 30.07 |
| 4 | 41,071.15 | 0.57 | 42.94 |
| 8 | 33,111.69 | 0.43 | 64.32 |
| 默认（24） | 22,191.40 | 0.45 | 76.19 |

核查 `cpu.stat` 锁定了根因：超配期间容器在 `nr_periods = 42,227,334` 个周期中触发 `nr_throttled = 131,923` 次限流（0.31%），累计冻结 `throttled_time = 88,613,212,216,618 ns`（88,613.2 s） [[22]](https://github.com/uber-go/automaxprocs/issues/12)。24 线程满载 8.3 ms 即烧光 200 ms 配额并冻结 91.7 ms；将 `GOMAXPROCS` 压回 2 后限流归零，吞吐从 22,191.40 升至 44,715.07 RPS（2.01×），P99.9 从 76.19 ms 降至 26.38 ms（缩小 2.89×）。该实证直接催生 `golang/go#33803` 并成为 Go 1.25 容器感知的先驱 [[7]](https://go.dev/blog/container-aware-gomaxprocs)[[19]](https://github.com/golang/go/issues/33803)。

### 【公开事故】Grab SinktoS3 实时流管道：VPA 压到 1.94 核后，automaxprocs 下取整触发扩容死锁

2023 年 5 月，Grab 实时数据平台团队（Coban）复盘了 Kubernetes 上 Kafka→S3 流处理管道 `SinktoS3` 的积压故障 [[23]](https://engineering.grab.com/performance-bottlenecks-go-apps)。该管道改造成并行 goroutine 后峰值需约 1.7 核，同时开启 `AUTO-GOMAXPROCS` 与 VPA。VPA 将配额从 2.5 核降到 2.05 核时一切正常，但再降 0.11 核至 1.94 核瞬间，CPU 利用率与吞吐断崖下滑、Kafka 积压扩大。根因在于 `AUTO-GOMAXPROCS` 将 1.94 向下取整为 `GOMAXPROCS=1`，把 2 核并行压成单核串行，0.94 核（占配额 48.5%）彻底闲置；VPA 见利用率远低于 1.94 核上限反而拒绝扩容，陷入死锁。将 VPA 最低下限锁定 2 核后利用率立即回升至约 95%、积压清零 [[23]](https://engineering.grab.com/performance-bottlenecks-go-apps)。这起故障从反面印证了 Go 1.25 选用 `max(2, ceil(L))` 的价值——1.94 核下 Go 1.25 给出 `P = 2`（满载 97.0 ms 触限、仅 3.0 ms 冻结），释放全部配额 [[12]](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/cgroup_linux.go)。

### 【公开事故】Docker Daemon（moby#15258）：单机 2,500 容器触发 10,000 线程上限崩溃

2015 年 8 月，Red Hat 工程师 Jeremy Eder 在 `moby/moby#15258` 报告 Docker Daemon 单机扩展至约 2,500 个容器时直接崩溃，日志打印标准签名与 `checkmcount` 栈回溯 [[24]](https://github.com/moby/moby/issues/15258)：

```text
docker: runtime: program exceeds 10000-thread limit
docker: fatal error: thread exhaustion
runtime.throw(...)
checkmcount()
mcommoninit(...)
```

原 Issue 仅记录约 2,500 个容器即撞上 10,000 线程上限（按 `calc/11.py` 反算，均摊约 4 条 OS 线程/容器；若每容器占 3 条则在 3,333 容器处触顶）。阻塞 syscall 经 `handoffp` → `startm` → `newm` 绕过 `GOMAXPROCS`，最终撞上 Go 1.2 依据 `golang/go#4056`（5,000–10,000 HTTP 协程卡 cgo DNS 引发线程风暴）设立的 `sched.maxmcount = 10000` 熔断线 [[15]](https://pkg.go.dev/runtime/debug)[[17]](https://github.com/golang/go/issues/4056)。治本方式是对阻塞文件 I/O、cgo 与子进程管理建固定并发工作池，不靠抬高 `debug.SetMaxThreads` 掩盖泄漏。

### 【示意】高核数低并行服务与容器盲目超配：64 核空窃取与 CFS 限流的双重放大

以下为按机制构造的示意场景，数字为算例（高核数空窃取机制对照 `golang/go#28808` 在 56 核 Xeon E5-2660 v4 上的观测 [[18]](https://github.com/golang/go/issues/28808)，具体数值由 `calc/11.py` 复算）：

某低延迟 RPC 网关跑在 64 核宿主机的 2.0 核容器内，因 Go 1.24 默认值或部署模板残留 `GOMAXPROCS=64`，常态仅 3–4 条活跃并发流，偶发 20 ms 批量反序列化突刺。

- **低并发期（空窃取放大）**：`GOMAXPROCS=64` 下单空 M 每轮最多扫 63 个远端队列、4 轮最坏跨越 252 个队列，全忙态自旋上限达 32 个 M。低并行下自旋 M 频繁扫空数十队列再休眠，放大 `futex` 切换与跨核缓存行抖动（对照 `#28808` 在 56 核 4 轮扫 220 次趋近 $`O(N^2)`$ 开销）。
- **突刺期（CFS 极速冻结）**：20 ms 突刺叠加后台 GC 标记（16 个 Dedicated Worker，见 [GS-17](./17-gc-mark-barrier.md)）拉起 64 个 P，200 ms 预算仅 $`200 / 64 = 3.1\text{ ms}`$ 即烧光，整容器在剩余 96.9 ms 内冻结，P99 跃升至近 100 ms 整数倍。移除硬编码并切回 Go 1.25 原生默认后，P 收敛至 2，4 轮窃取最坏仅 4 次、CFS 冻结归零（0.0 ms）。

---

## 第 6 章 · Runbook：线上调度延迟、CFS 限流与线程膨胀探查清单

值班面对 Go 服务 P99 呈 100 ms 台阶抖动、平均 CPU 偏低却吞吐受限或 OS 线程数持续爬升告警时，按以下 12 项依次排查：

- [ ] **核对实际 `GOMAXPROCS` 与容器 CPU limit**：在容器内读 `cat /sys/fs/cgroup/cpu.max`（v1 读 `cpu.cfs_quota_us` 与 `cpu.cfs_period_us`），对照 `/sched/gomaxprocs:threads`。若 `GOMAXPROCS` 远超 `ceil(quota/period)`（如 2 核容器跑 16 或 64），先查版本与覆盖项。
- [ ] **排查 Go 1.25 容器感知被静默关闭**：查 `tr '\0' '\n' < /proc/<pid>/environ | grep -E 'GOMAXPROCS|GODEBUG'`、检查是否仍导入 `go.uber.org/automaxprocs` 及 `go.mod` 是否低于 `go 1.25`，并看 `/godebug/non-default-behavior/containermaxprocs:events`。有明确 CPU limit 时删去旧覆盖，或调 `runtime.SetDefaultGOMAXPROCS()` 恢复原生默认 [[6]](https://go.dev/doc/go1.25)。
- [ ] **量化 Linux CFS 限流比例与冻结时长**：查 `cat /sys/fs/cgroup/cpu.stat` 的 `nr_periods`/`nr_throttled`/`throttled_usec`（或 Prometheus 限流周期占比）。占比超 5.0% 且 P99 呈 50–100 ms 台阶时先对齐 `GOMAXPROCS`；若对齐后仍高，说明真实算力不足，需调高 CPU limit 或改用仅设 request（详见 [SRE-Debugging-Labs · PSI 与 CPU 限流](https://zyaochen.github.io/sre-debugging-labs/01-psi-cpu-throttling-ghost/)）。
- [ ] **识别小数核配额与 VPA 下取整死锁**：Go ≤1.24 配 `automaxprocs` + VPA 时，若 Pod limit 落入 `(1.0, 2.0)` 且 `/sched/gomaxprocs:threads` 跌到 1，将 VPA 最小 CPU 锁至 2 核并开整数步进，或升级 Go 1.25 改用 `max(2, ceil(L))` [[23]](https://engineering.grab.com/performance-bottlenecks-go-apps)。
- [ ] **查 `runtime/metrics` 调度排队延迟**：观测 `/sched/latencies:seconds` P99（衡量 G 在 `_Grunnable` 等待上 CPU 耗时） [[16]](https://pkg.go.dev/runtime/metrics)。持续超 5.0 ms 而业务仅微秒级时，说明队列积压或存在长计算循环，转查 `schedtrace` 与 `trace`。
- [ ] **注入 `GODEBUG=schedtrace=1000` 看队列与自旋水位**：采 30 秒 stderr `SCHED` 行。`idleprocs=0` 且 `runqueue > 4 * gomaxprocs`、本地槽 `[...]` 超 50 属算力饱和或 CFS 冻结；`idleprocs > 0` 且 `spinningthreads` 逼近 `gomaxprocs / 2`、`runqueue=0` 属 P 过剩空窃取。
- [ ] **盯紧 OS 线程总数防范 10,000 上限崩溃**：Go 1.26+ 查 `/sched/threads:threads` [[8]](https://go.dev/doc/go1.26)，Go 1.25 及以前查 `/proc/<pid>/status` `Threads:` 或 `pprof/threadcreate`。超过 `max(500, 10 * GOMAXPROCS)` 或突破 5,000（上限的 50.0%）即拉起线程剖析 [[15]](https://pkg.go.dev/runtime/debug)。
- [ ] **抓 `threadcreate` 与 `goroutine` 定位 `handoffp` 源头**：跑 `go tool pprof -top 'http://127.0.0.1:6060/debug/pprof/threadcreate'` 与 `curl -s 'http://127.0.0.1:6060/debug/pprof/goroutine?debug=1' | head -n 80`。若大量协程阻塞于文件 I/O、cgo 或 `getaddrinfo`，用固定并发工作池（如 `errgroup.SetLimit`）封顶，勿盲目调大 `debug.SetMaxThreads` [[24]](https://github.com/moby/moby/issues/15258)。
- [ ] **采 5 秒 Execution Trace 区分排队、抢占与冻结**：跑 `curl -s 'http://127.0.0.1:6060/debug/pprof/trace?seconds=5' -o trace.out && go tool trace trace.out`。单 P 连续占超 10 ms 未让出转查 [GS-12](./12-preemption-sysmon.md)；全进程多 P 同步出现数十毫秒空白断档则属 CFS 冻结或 STW（对照 [GS-17](./17-gc-mark-barrier.md)）。
- [ ] **排查 `runtime.LockOSThread` 绑定泄漏**：检索代码及 C 绑定库中的 `LockOSThread()`；未配对 `UnlockOSThread` 退出会导致 M 被直接销毁重建，高并发下推高线程创建速率并拖慢 `stoplockedm` 交接。
- [ ] **高核数物理机核查 `findRunnable`/`stealWork` CPU 占比**：32 核以上采 30 秒 CPU Profile；若 `findRunnable`、`stealWork` 与 `futex` 合计超 10.0% 且并发远低于核数，经压测适当下调 `GOMAXPROCS` 或绑核隔离 NUMA [[18]](https://github.com/golang/go/issues/28808)。
- [ ] **核查 Go 1.25 动态更新频次与非 GC STW**：原地扩缩容集群同步盯 `/sched/gomaxprocs:threads` 变跳次数与 `/sched/pauses/total/other:seconds`。每次 `procresize` 均触发短暂 STW；若控制面每秒抖动写 `cpu.max` 引发高频 STW，可临时用 `GODEBUG=updatemaxprocs=0` 隔离定位 [[9]](https://go.dev/doc/godebug)。

---

## 延伸阅读

本书相邻章节：
- 前置语言机制——函数值、闭包捕获与方法集：[GS-10｜语言机制｜函数值、闭包与方法集](./10-function-closure.md)
- 下篇核心衔接——异步抢占、`sysmon` 监控与 `netpoller` 网络轮询：[GS-12｜调度同步｜抢占、sysmon 与 netpoller](./12-preemption-sysmon.md)
- 协程通信与唤醒路径——channel 内部结构：[GS-13｜调度同步｜channel：从 hchan 到无锁化](./13-channel.md)
- 每 P 定时器堆演进与 context 取消传播：[GS-15｜调度同步｜timer、context 与取消传播](./15-timer-context.md)
- 每 P `mcache` 内存分配器与对象分级：[GS-16｜内存与GC｜分配器：mspan、mcache、mcentral、mheap](./16-memory-allocator.md)
- 连续栈增长、`_Gcopystack` 复制与 `g0` 系统栈：[GS-19｜内存与GC｜栈的增长、收缩与复制](./19-stack-management.md)
- `runtime/metrics`、`pprof` 与 `go tool trace` 观测实操：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)

兄弟书稿延伸阅读：
- Linux 内核 CFS 调度器、时间片与运行队列机制：[SRE-System · 进程调度器](https://zyaochen.github.io/sre-system/02-process-scheduler/)
- Linux cgroup v2 CPU 带宽限额、CFS 限流与 PSI 观测：[SRE-System · cgroups v2 与 PSI](https://zyaochen.github.io/sre-system/11-cgroups-v2-psi/)
- 线上 Go 服务调度器与 GC 的容量建模与 SLO 治理：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- 容器 CPU 限流幽灵延迟的端到端取证演练：[SRE-Debugging-Labs · PSI 与 CPU 限流幽灵](https://zyaochen.github.io/sre-debugging-labs/01-psi-cpu-throttling-ghost/)
- 生产环境 goroutine 泄漏与锁饥饿排障演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)
- 生产持续剖析与运行时性能观测体系：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)

---

## 参考文献

[1] Robert D. Blumofe, Charles E. Leiserson. Scheduling Multithreaded Computations by Work Stealing, Journal of the ACM 46(5), pp. 720-748 (1999) [https://doi.org/10.1145/324133.324234](https://doi.org/10.1145/324133.324234)

[2] David R. Chase, Yossi Lev. Dynamic Circular Work-Stealing Deque, Proceedings of SPAA '05, pp. 21-28 (2005) [https://doi.org/10.1145/1073970.1073974](https://doi.org/10.1145/1073970.1073974)

[3] Dmitry Vyukov. Scalable Go Scheduler Design Doc (2012) [https://docs.google.com/document/d/1TTj4T2JO42uD5ID9e89oa0sLKhJYD0Y_kqxDv3I3XMw/edit](https://docs.google.com/document/d/1TTj4T2JO42uD5ID9e89oa0sLKhJYD0Y_kqxDv3I3XMw/edit)

[4] The Go Authors. Go 1.1 Release Notes (2013) [https://go.dev/doc/go1.1](https://go.dev/doc/go1.1)

[5] The Go Authors. Go 1.5 Release Notes (2015) [https://go.dev/doc/go1.5](https://go.dev/doc/go1.5)

[6] The Go Authors. Go 1.25 Release Notes (2025) [https://go.dev/doc/go1.25](https://go.dev/doc/go1.25)

[7] Michael Pratt, Carlos Amedee (The Go Blog). Container-aware GOMAXPROCS (2025) [https://go.dev/blog/container-aware-gomaxprocs](https://go.dev/blog/container-aware-gomaxprocs)

[8] The Go Authors. Go 1.26 Release Notes (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[9] The Go Authors. Go, Backwards Compatibility, and GODEBUG (2025) [https://go.dev/doc/godebug](https://go.dev/doc/godebug)

[10] The Go Authors. Go Runtime Source: src/runtime/runtime2.go (Go 1.25) (2025) [https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/runtime2.go](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/runtime2.go)

[11] The Go Authors. Go Runtime Source: src/runtime/proc.go (Go 1.25) (2025) [https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/proc.go)

[12] The Go Authors. Go Runtime Source: src/runtime/cgroup_linux.go (Go 1.25) (2025) [https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/cgroup_linux.go](https://github.com/golang/go/blob/release-branch.go1.25/src/runtime/cgroup_linux.go)

[13] The Go Authors. Go Runtime Source: src/internal/runtime/cgroup/cgroup_linux.go (2025) [https://github.com/golang/go/blob/master/src/internal/runtime/cgroup/cgroup_linux.go](https://github.com/golang/go/blob/master/src/internal/runtime/cgroup/cgroup_linux.go)

[14] The Go Authors. Package runtime Documentation (2025) [https://pkg.go.dev/runtime](https://pkg.go.dev/runtime)

[15] The Go Authors. Package runtime/debug Documentation (2025) [https://pkg.go.dev/runtime/debug](https://pkg.go.dev/runtime/debug)

[16] The Go Authors. Package runtime/metrics Documentation (2026) [https://pkg.go.dev/runtime/metrics](https://pkg.go.dev/runtime/metrics)

[17] Russ Cox et al. (Go Issue #4056). runtime: limit number of operating system threads (2012) [https://github.com/golang/go/issues/4056](https://github.com/golang/go/issues/4056)

[18] Chris Hines et al. (Go Issue #28808). runtime: scheduler work stealing slow for high GOMAXPROCS (2018) [https://github.com/golang/go/issues/28808](https://github.com/golang/go/issues/28808)

[19] Joshua Corbin et al. (Go Issue #33803). runtime: make GOMAXPROCS cfs-aware on GOOS=linux (2019) [https://github.com/golang/go/issues/33803](https://github.com/golang/go/issues/33803)

[20] Michael Pratt et al. (Go Issue #73193). runtime: CPU limit-aware GOMAXPROCS default (2025) [https://github.com/golang/go/issues/73193](https://github.com/golang/go/issues/73193)

[21] Uber Engineering. uber-go/automaxprocs: Automatically set GOMAXPROCS to match Linux container CPU quota (2019) [https://github.com/uber-go/automaxprocs](https://github.com/uber-go/automaxprocs)

[22] Uber Engineering (uber-go/automaxprocs Issue #12). Add benchmarks to README? (2017–2019) [https://github.com/uber-go/automaxprocs/issues/12](https://github.com/uber-go/automaxprocs/issues/12)

[23] Grab Engineering (Coban Team). Performance bottlenecks of Go application on Kubernetes with non-integer (floating) CPU allocation (2023) [https://engineering.grab.com/performance-bottlenecks-go-apps](https://engineering.grab.com/performance-bottlenecks-go-apps)

[24] Jeremy Eder (moby/moby Issue #15258). Docker crashes when MaxThreads is reached (2015) [https://github.com/moby/moby/issues/15258](https://github.com/moby/moby/issues/15258)

[25] Draveness. [books] Go 语言设计与实现 · 6.5 调度器（Go 1.14 口径） (2020) [https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-goroutine/](https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-goroutine/)

[26] Changkun Ou. [books] Go 语言底层原理剖析 · 第 9 章 goroutine 调度器（Go 1.26 口径） (2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-10｜语言机制｜函数值、闭包与方法集](./10-function-closure.md) · [目录](./README.md) · 下一篇：[GS-12｜调度同步｜抢占、sysmon 与 netpoller](./12-preemption-sysmon.md)
