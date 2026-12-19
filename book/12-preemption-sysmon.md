# GS-12｜调度同步｜抢占、sysmon 与 netpoller

> **一句话**：GMP 队列决定了协程的静态排布，真正让这套用户态调度器在长计算、慢系统调用与海量网络 I/O 之间不死锁、不饿死的，是协作加异步两套抢占机制、独立无 P 的 `sysmon` 监控线程，以及把非阻塞 socket 接回调度循环的 `netpoller`。
>
> 🎯 **这篇文档解决什么问题**：
> - 一段不调用任何函数的纯计算 `for` 循环，在 Go 1.13 或开启 `GODEBUG=asyncpreemptoff=1` 的运行时里会直接锁死整轮 GC STW 与同核协程，默认异步抢占却能在 0.3 ms 内切出；
> - 192 核裸金属宿主机跑高扇出 Go 服务，CPU Profile 竟把近 65% 的算力耗在 `runtime.netpoll` 与 `syscall.EpollWait`；
> - 升级 Go 1.14 后，原本平稳的 `os.Write`、cgo 慢系统调用或容器守护进程突然冒出 `EINTR` 报错，甚至因收到 `urgent I/O condition`（退出码 151）意外退出；
> - 长期运行的 32 位 Linux 边缘 Go 服务在 Go 1.23/1.24 上偶发 `runtime: netpoll: eventfd ready for something unexpected` 致命崩溃。
>
> 使用方式：第 1 章拆解协作式序言抢占、Go 1.14 `SIGURG` 异步抢占、`isAsyncSafePoint` 与紧循环实测；第 2 章解剖 `sysmon` 自适应退避与 Go 1.26 `retake` 改造；第 3 章剖析跨平台 `netpoller`、`pollDesc` 与 128 槽 `epoll_wait` 唤醒算术；第 4 章串联三守护拓扑与 `runnext`/61 轮公平闭环；第 5 章复盘 Bluesky、Go 1.14 `SIGURG` 连锁回归、32 位 `eventfd` 别名崩溃与 10–20 ms 台阶算例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

如果 [GS-11](./11-gmp-scheduler.md) 回答了「goroutine 怎么被放上 CPU」，本篇回答的则是它的另一半命题：「占着 CPU、卡在内核或等在网卡上的 goroutine，怎么把核交出来、又怎么被叫醒」。对照 Go 1.26.1 官方源码与十六年演进史（Go 1.23 把 timer/通道同步压入运行时主干 [[5]](https://go.dev/doc/go1.23)、Go 1.26 把 `runtime.AddCleanup` 与 `_Psyscall` 清理推回主线 [[7]](https://go.dev/doc/go1.26)），核心事实有五条：

- **协作式抢占零开销但对紧循环失效，Go 1.14 用 `SIGURG` 信号注入破局**：Go 1.2 复用函数序言栈检查哨兵 `stackPreempt`（`0xfffffade`）实现协作式抢占 [[2]](https://go.dev/doc/go1.2)[[15]](https://github.com/golang/go/blob/go1.26.1/src/runtime/stack.go)，却无法打断无函数调用的纯计算紧循环（`#10958`） [[9]](https://github.com/golang/go/issues/10958)。循环回边检查原型因 7.8% 几何平均减速被放弃；Go 1.14 落地 `SIGURG` 异步抢占（Windows 走 `SuspendThread`），正常路径零运行时开销，并以保守内帧扫描回退了早期寄存器位图方案约 5% 的二进制体积增长 [[3]](https://go.dev/doc/go1.14)[[11]](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)。本地 Go 1.26.1 实测显示，`GOMAXPROCS=2` 下面对纯计算紧循环，开启异步抢占时 `runtime.GC()` 仅用中位 261 µs（0.3 ms），关闭异步抢占（`GODEBUG=asyncpreemptoff=1`）则 STW 挂死（>2,000 ms 超时） [[8]](https://pkg.go.dev/runtime)。
- **`sysmon` 是不绑 P 的后台总管，以 20 µs→10 ms 退避驱动五类巡检**：`sysmon` 占一条独立系统线程，不计入 `GOMAXPROCS` [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。活跃期以 20 µs（50,000 Hz）轮询；连续 50 轮无事（51 轮累计 1.02 ms）后每轮翻倍，第 60 轮（21.22 ms）触顶 10 ms（100 Hz）；全 P 空闲进入深睡最长 60 s（`forcegcperiod = 120 s` 之半），统一负责 10 ms 时间片抢占（`forcePreemptNS`）、慢 syscall 夺 P、超 10 ms 网络轮询兜底、Go 1.25 每秒 cgroup `GOMAXPROCS` 巡检与 2 分钟强制 GC [[6]](https://go.dev/doc/go1.25)[[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。
- **Go 1.26 消除了系统调用夺 P 时的 `_Psyscall` 竞态**：Go 1.26 将 `_Psyscall` 标为废弃，改由 `setBlockOnExitSyscall` 直接向处于 `_Gsyscall` 的 G 置上 `_Gscan` 栈锁位，冻结其退出路径后再 `takeP()` 并经 `handoffp` 移交新线程 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。
- **`netpoller` 把网络阻塞折叠为 `_Gwaiting`，但 128 槽上限与并发轮询会在高核下反噬 CPU**：Go 1.1 将 `netpoller` 与调度器紧耦合提速 30%–40% [[1]](https://go.dev/doc/go1.1)。Linux 后端用边缘触发 `EPOLLET`、单次 128 槽 `events` 数组与非堆 `pollDesc`（`sys.NotInHeap`，`fdseq` 防 ABA） [[16]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll.go)[[17]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go)，Go 1.23 用单描述符 `eventfd` 替代双描述符 `pipe` [[17]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go)[[26]](https://github.com/golang/go/issues/65443)。Bluesky 192 核裸金属服务因 >1,000 并发就绪 socket 与多 P 并发 `netpoll(0)` 耗掉近 65% CPU [[24]](https://jazco.dev/2024/01/10/golang-and-epoll/)[[25]](https://github.com/golang/go/issues/65064)，直接促成 Go 1.25 在 `findRunnable` 加入 `sched.pollingNet.Swap(1) == 0` 单 P 轮询 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)[[25]](https://github.com/golang/go/issues/65064)。
- **`runnext` 时间片继承、10 ms 红线与 61 轮抽查构成公平三角**：`runnext` 继承时间片且不递增 `pp.schedtick`，两条 50 µs 乒乓协程最多连续跑 200 次交接即撞上 10 ms 强制切出；普通本地 FIFO 则按 `schedtick % 61 == 0`（1.6%）抽查全局队列，回收被抢占退回的 G [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。

沿着本书「结构、时序、成本、演进」四个维度，本篇落在并发调度的活性保障与 I/O 驱动层（早期结构地图可对照截至 Go 1.14 的《Go 语言设计与实现》 [[30]](https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-netpoller/) 与持续更新至 Go 1.26 的《Go 语言原本》 [[31]](https://golang.design/under-the-hood/)，下文实现与实测均核实至 Go 1.26.1）。GMP 队列见 [GS-11](./11-gmp-scheduler.md)，信号与 cgo 交互见 [GS-04](./04-directives-codegen.md)，定时器与 `context` 取消见 [GS-15](./15-timer-context.md)，连续栈复制见 [GS-19](./19-stack-management.md)。

![抢占机制四代演进：从协作盲区到异步信号](assets/12-preemption-sysmon/fig-01.svg)

| 章节 | 回答的线上与工程问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 纯计算紧循环为何在 Go 1.13 锁死 STW，1.14 如何无痛切出 | `stackPreempt`、Go 1.14 `SIGURG`、`isAsyncSafePoint`、紧循环实测 | `GODEBUG=asyncpreemptoff=1`、`runtime/preempt.go` |
| 第 2 章 | `sysmon` 多久巡检一次，慢系统调用何时被夺 P | 20 µs→10 ms 退避、`forcePreemptNS`、Go 1.26 `setBlockOnExitSyscall` | `GODEBUG=schedtrace=1000`、`go tool trace` |
| 第 3 章 | `netpoller` 如何承接万级连接，192 核为何卡在 `EpollWait` | `pollDesc` 信号量、`events[128]`、`eventfd`、Go 1.25 `pollingNet` | `pprof` CPU、`strace`/`perf` |
| 第 4 章 | 三大守护如何协同，`runnext` 与全局队列如何平衡公平 | `sysmon`/`netpoller`/`forcegc` 闭环、`inheritTime`、`schedtick % 61` | `runtime/metrics`、`go tool trace` |
| 第 5 章 | 异步抢占与 `netpoller` 在生产环境踩过哪些真实坑 | Bluesky 192 核、Go 1.14 `SIGURG` 回归、32 位 `eventfd` 别名与算例 | `pprof`、崩溃日志、`strace` |
| 第 6 章 | 值班碰到 STW 卡顿、10 ms 台阶或 `EpollWait` 偏高怎么查 | 12 项量化核查与处置阈值 | `pprof`、`go tool trace`、`runtime/metrics` |

---

## 第 1 章 · 从协作式到异步抢占：函数序言哨兵、`SIGURG` 注入与紧循环实测

Go 1.0 与 1.1 没有抢占机制，协程只在通道、锁、系统调用或 `runtime.Gosched()` 时让出线程；在当年默认 `GOMAXPROCS=1` 下，一个死循环足以饿死同进程全部协程 [[2]](https://go.dev/doc/go1.2)。此后 Go 运行时围绕「零热路径成本，又能打断长循环」走出协作与异步两代设计。

### 1.1 协作式抢占（Go 1.2–1.13）：复用函数序言栈检查哨兵

Go 1.2（2013 年 12 月）引入协作式抢占 [[2]](https://go.dev/doc/go1.2)。编译器原本就在非 `nosplit` 函数序言插入栈边界检查，比较当前 `SP` 与 `g.stackguard0` 以决定是否跳进 `runtime.morestack_noctxt` 扩容栈（汇编序言见 [GS-02](./02-call-convention.md) 与 [GS-19](./19-stack-management.md)）。运行时直接复用这道指令零成本实现抢占 [[12]](https://github.com/golang/go/blob/go1.26.1/src/runtime/preempt.go)[[15]](https://github.com/golang/go/blob/go1.26.1/src/runtime/stack.go)：

1. **毒化哨兵**：需要抢占时，置 `gp.preempt = true` 并将 `gp.stackguard0` 写为 `stackPreempt = uintptrMask & -1314`（64 位 `0xfffffffffffffade`）。该无符号极大值让下一次函数序言的 `SP <= stackguard0` 必然成立，进而跳入 `morestack` → `newstack()`。
2. **`newstack()` 分流**：读取 `preempt := stackguard0 == stackPreempt` [[15]](https://github.com/golang/go/blob/go1.26.1/src/runtime/stack.go)。先验 `canPreemptM(thisg.m)`（`locks == 0`、`mallocing == 0`、`preemptoff == ""`、P 处于 `_Prunning` 且不在 `_Gsyscall`）；若不可抢占则恢复 `stackguard0 = stack.lo + stackGuard` 并保留 `gp.preempt = true` 续跑。满足条件后先做挂起的栈收缩（`gp.preemptShrink`），置 `gp.syncSafePoint = true`：由 `suspendG` 发起（`preemptStop == true`）则进 `preemptPark(gp)` 转 `_Gpreempted`，时间片抢占则走 `gopreempt_m(gp)` 让出 P。

协作式调用点拥有精确栈指针位图、零额外指令开销，死穴在于凡是不含非内联函数调用与堆分配的纯计算紧循环永远不会触发序言检查。`golang/go#10958`（2015 年 5 月）记录了大量由此导致的 GC STW 长停顿乃至调度死锁 [[9]](https://github.com/golang/go/issues/10958)。Go 团队随后实验在循环回边插桩协作检查（`GOEXPERIMENT=preemptibleloops`），但在提案 `#24543` 中实测基准集几何平均慢 7.8%、热点循环更甚，最终放弃回边插桩路线 [[11]](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)。

### 1.2 异步抢占（Go 1.14+）：`SIGURG` 信号注入与 `isAsyncSafePoint` 五道门槛

Austin Clements 在 `#24543` 中提出非协作式异步抢占并在 Go 1.14（2020 年 2 月）落地 [[3]](https://go.dev/doc/go1.14)[[10]](https://github.com/golang/go/issues/24543)。该方案不对循环插桩，正常路径运行时开销为 0.0%，并通过保守内帧扫描回退了早期寄存器位图约 5% 的二进制体积增长 [[11]](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)。

`runtime/signal_unix.go` 按四条启发式选定 `const sigPreempt = _SIGURG`：调试器默认放行、不被 libc 内部占用、偶发伪投递无业务副作用、且不依赖 macOS 缺失的 POSIX 实时信号 [[14]](https://github.com/golang/go/blob/go1.26.1/src/runtime/signal_unix.go)。Windows 无信号，改由 `preemptM` 持全局 `suspendLock` 调 `SuspendThread` + `GetThreadContext` 改写线程上下文；`wasm` 等无线程平台暂不支持异步抢占 [[3]](https://go.dev/doc/go1.14)。

```go
// src/runtime/signal_unix.go (Go 1.26.1 节选)
func preemptM(mp *m) {
	if mp.signalPending.CompareAndSwap(0, 1) {
		signalM(mp, sigPreempt) // Linux: tgkill; Darwin/BSD: pthread_kill
	}
}

func doSigPreempt(gp *g, ctxt *sigctxt) {
	if wantAsyncPreempt(gp) {
		if ok, newpc := isAsyncSafePoint(gp, ctxt.sigpc(), ctxt.sigsp(), ctxt.siglr()); ok {
			ctxt.pushCall(abi.FuncPCABI0(asyncPreempt), newpc)
		}
	}
	gp.m.preemptGen.Add(1)
	gp.m.signalPending.Store(0)
}
```

Unix 上一次异步抢占经由六步闭环 [[12]](https://github.com/golang/go/blob/go1.26.1/src/runtime/preempt.go)[[14]](https://github.com/golang/go/blob/go1.26.1/src/runtime/signal_unix.go)：

1. **去重发信号**：`preemptone(pp)` 写完 `stackPreempt` 后置 `pp.preempt = true` 并调 `preemptM(mp)`；`signalPending.CompareAndSwap(0, 1)` 保证同一线程在途至多 1 个 `SIGURG`，杜绝多核并发信号活锁（修复 `#37741`） [[20]](https://github.com/golang/go/issues/37741)。
2. **五道异步安全点核查**：目标线程切入 `doSigPreempt`，先验 `wantAsyncPreempt(gp)`，再经 `isAsyncSafePoint` 检查：(a) 处于用户态 `mp.curg == gp` 且满足 `canPreemptM(mp)`；(b) 栈余量 `sp - gp.stack.lo >= asyncPreemptStack`（避免信号帧导致栈溢出）；(c) Go 1.26 `RuntimeSecret` 模式下 `gp.secret == 0`；(d) 编译器 `PCDATA_UnsafePoint` 非 `UnsafePointUnsafe`（避开写屏障、`unsafe.Pointer` 转 `uintptr`、`nosplit`）、非无指针表汇编，且内联展开后最内层不属于 `runtime.`/`internal/runtime/`/`reflect.`；(e) 若命中 `UnsafePointRestart1`/`Restart2`/`RestartAtEntry`，将恢复地址 `newpc` 回退至段首或函数入口 [[12]](https://github.com/golang/go/blob/go1.26.1/src/runtime/preempt.go)。
3. **伪造调用返回用户态**：调度器路径会分配内存、起线程，且在信号栈挂起会永久钉住 M [[12]](https://github.com/golang/go/blob/go1.26.1/src/runtime/preempt.go)。因此 `doSigPreempt` 仅借 `ctxt.pushCall(asyncPreempt, newpc)` 把 `newpc` 压入用户栈并改写 `PC`，随即退出信号处理器。
4. **汇编保存寄存器与保守内帧扫栈**：回到用户态立即执行汇编 `asyncPreempt`，将全部通用寄存器压栈、将向量等扩展寄存器移入 P 的 `xRegState`，再进 `asyncPreempt2`。因任意中断点缺少精确位图，提案 `#24543` 采纳保守内帧扫描（GC 扫到 `asyncPreempt` 帧时保守扫描其与父帧），Go 1.15 移除了最初的逐指令寄存器表 [[11]](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)。
5. **切 `g0` 让出并保存扩展态**：`asyncPreempt2`（`//go:nosplit`、`//go:nowritebarrierrec`）经 `mcall` 切到 `g0` 系统栈，置 `gp.asyncSafePoint = true`、`xRegSave(gp)`，再按 `preemptStop` 分别走 `preemptPark(gp)`（转 `_Gpreempted` 等 `suspendG` 接管）或 `gopreempt_m(gp)`（入全局队列，仅 STW 抢占留本地 `runnext`）。
6. **无损恢复或重试**：恢复运行时弹出全部寄存器跳回 `newpc`；若第 2 步命中非安全点，则仅递增 `preemptGen` 后继续跑，等下一轮重试。

硬件指令级安全点边界注记：异步信号可能在两条相邻机器指令之间任意落点——2025 年 Datadog（`#73259`）与 Cloudflare 在 `linux/arm64` 上遇到大栈帧函数尾声被汇编器拆成两条 `ADD RSP` 指令，恰被 `SIGURG` 击中其间导致 GC 栈展开段错误（Go 1.23.12 / 1.24.6 / 1.25.0 改为单指令更新 `RSP`，完整汇编复盘见 [GS-02](./02-call-convention.md)） [[27]](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)[[28]](https://github.com/golang/go/issues/73259)。

![异步抢占如何借信号注入切出用户协程](assets/12-preemption-sysmon/fig-02.svg)

协作式、异步信号与 `sysmon` 巡检协同覆盖三类场景：常规调用走精确零成本协作通路，纯计算紧循环交由 `SIGURG` 异步通路，时间片与慢 syscall 则由 `sysmon` 统一仲裁。

![协作式、异步信号与 sysmon 抢占三路对照](assets/12-preemption-sysmon/fig-03.svg)

### 1.3 算例一：纯计算 `for{...}` 紧循环在 Go 1.13 语义 vs Go 1.14+ 下的实测差异

构造无函数调用、无分配的纯计算紧循环（`atomic.Bool.Load()` 在 Go 1.26.1 中内联为单条原子加载，不触发序言 `morestack`），在本地 Go 1.26.1（`darwin/arm64`）上对照默认异步抢占与 `GODEBUG=asyncpreemptoff=1`（退回 Go 1.13 协作式语义） [[8]](https://pkg.go.dev/runtime)：

- **实验 A（`GOMAXPROCS=1`）**：子协程跑 `for !done.Load() { iters++ }`，主协程 `Gosched()` 后 `time.Sleep(30 * time.Millisecond)` 再置位退出；
- **实验 B（`GOMAXPROCS=2`）**：子协程占 `P1` 跑 `for !stop.Load() { sink++ }`，主协程在 `P0` 等 5 ms 后调 `runtime.GC()` 测 STW 耗时。

```text
# 实验 A (GOMAXPROCS=1, tight loop + 30 ms Sleep)
$ ./tight
elapsed=49.7ms iters=64783155
$ GODEBUG=asyncpreemptoff=1 ./tight
TIMED OUT after 2.0s (deadlocked / starved main goroutine on GOMAXPROCS=1)

# 实验 B (GOMAXPROCS=2, tight loop + runtime.GC() STW)
$ ./gc_tight   # 3 次实测: 295µs, 261µs, 243µs (median 261µs)
$ GODEBUG=asyncpreemptoff=1 ./gc_tight
TIMED OUT after 2.0s (runtime.GC() STW hung forever waiting for tight-loop G)
```

汇总实测与 `#24543` 开销对照（复算见 `calc/12.py`）：

| 对比维度 | Go 1.13 协作式（或 `asyncpreemptoff=1`） | Go 1.14+ 异步信号（Go 1.26.1 实测） | 机制解释 |
|---|---|---|---|
| `GOMAXPROCS=1` 紧循环让出 | >2,000 ms 超时（永久饿死） | 49.7 ms 完成（64,783,155 次迭代） | `sysmon` 在 10 ms 阈值发 `SIGURG` 切出 |
| `GOMAXPROCS=2` `runtime.GC()` STW | >2,000 ms 超时（STW 永久卡死） | 中位 261 µs（0.3 ms，243–295 µs） | `preemptall` 主动发 `SIGURG`，不等 10 ms |
| 常规代码运行时减速（`#24543`） | 循环回边检查慢 7.8% | 0.0%（零循环插桩） | 热循环无分支，仅抢占瞬间走信号 |
| 二进制体积增量（`#24543`） | 0.0% | 回退早期寄存器位图约 5% 增量 | 保守内帧扫描省去逐指令寄存器位图 |

实验 B 表明即便 `GOMAXPROCS >= 2`，只要单核陷入不可抢占紧循环，全局 GC STW 仍会被永久冻结；开启异步抢占后，STW 经 `preemptall()` 主动投递 `SIGURG`，0.3 ms 内即可完成整轮回收 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。

---

## 第 2 章 · `sysmon` 后台监控线程：20 µs→10 ms 自适应退避与系统调用 `retake`

程序启动时，`runtime.main` 在非 `wasm` 平台拉起全局唯一的 `sysmon` 线程（`newm(sysmon, nil, -1)`） [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。它不绑定 P（带 `//go:nowritebarrierrec`），经 `sched.nmsys++` 排除在死锁检测之外，负责全局时间片、慢系统调用回收与周期兜底。

### 2.1 自适应退避算术与五项巡检任务

`sysmon` 用三段式睡眠平衡灵敏度与空闲 CPU 消耗 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)：只要上一轮 `retake(now)` 抢回至少 1 个 P，就重置 `idle = 0`、`delay = 20 µs`（50,000 Hz）；连续 50 轮无事（51 次共 1.02 ms）后每轮 `delay *= 2`，至第 60 轮（21.22 ms）触顶 10 ms（100 Hz）；未开 `schedtrace` 且处于 GC STW 或全 P 空闲时，以 `sleep = min(next_timer - now, forcegcperiod / 2)` 进入 OS 深睡（因 `forcegcperiod = 120 s`，最长深睡 60 s）。从系统调用返回唤醒 `sysmonnote` 时重置 `idle = 0, delay = 20 µs`，仅由定时器唤醒则不重置。按 `calc/12.py` 复算退避轨迹：

| 连续空轮 `idle` | 巡检轮次 | 本轮睡眠 `delay` | 累计经过时间 | 阶段特征 |
|---:|---:|---:|---:|---|
| 0 | 第 1 轮 | 20 µs | 0.02 ms | 刚抢回 P 或系统调用唤醒（50,000 Hz） |
| 50 | 第 51 轮 | 20 µs | 1.02 ms | 高速期尾声，下轮起翻倍 |
| 51 | 第 52 轮 | 40 µs | 1.06 ms | 首次指数退避 |
| 54 | 第 55 轮 | 320 µs | 1.62 ms | 中段退避 |
| 57 | 第 58 轮 | 2,560 µs | 6.10 ms | 逼近毫秒级步进 |
| 58 | 第 59 轮 | 5,120 µs | 11.22 ms | 末次半顶步进 |
| 59 | 第 60 轮 | 10,000 µs | 21.22 ms | 触顶 10 ms 上限（稳态 100 Hz） |

这也划定了抢占检测的延迟边界：高速 20 µs 期最坏 10.02 ms 察觉超 `forcePreemptNS = 10 ms` 的 G；退避至 10 ms 步进后突现长计算循环，第 1 轮登记新 `schedtick`、第 2 轮满 10 ms 触发，最坏约 20.0 ms。

![sysmon 从 20 µs 退避到 10 ms 的巡检时序](assets/12-preemption-sysmon/fig-04.svg)

每次醒来持 `sched.sysmonlock`，`sysmon` 依次执行五项任务 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)：(1) 距上次 `lastpoll` 超 10 ms 则调非阻塞 `netpoll(0)` 兜底；(2) Go 1.25+ 每 1 s 调 `sysmonUpdateGOMAXPROCS()` 响应容器 cgroup 配额变化（见 [GS-11](./11-gmp-scheduler.md)） [[6]](https://go.dev/doc/go1.25)；(3) 按需唤醒 `scavenger` 归还空闲页；(4) 执行 `retake(now)`；(5) 距上次 GC 满 `forcegcperiod = 120 s` 时将 `forcegc.g` 注入调度队列（Discord 受 `forcegcperiod` 影响的完整案例见 [GS-17](./17-gc-mark-barrier.md)）。

### 2.2 `retake(now)` 与 Go 1.26 取消 `_Psyscall` 竞态的改造

`retake(now)` 遍历所有 `_Prunning` 的 P 先做 **时间片仲裁**：比较 `pp.schedtick` 与上次采样 `pd.schedtick`，停滞满 `forcePreemptNS = 10 ms` 即调 `preemptone(pp)` 并置 `sysretake = true` [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。

接着是 **慢系统调用夺 P**。Go 1.25 及以前，返回线程与 `sysmon` 围绕 `pp.status == _Psyscall` 竞争 CAS；Go 1.26 废弃 `_Psyscall`（标为 `_Psyscall_unused`），短系统调用期间 P 保持 `_Prunning`，`retake` 改为调用 `setBlockOnExitSyscall(pp)` 直接检查绑定 G 是否处于 `_Gsyscall`（或 `_Gdeadextra`），并用 `castogscanstatus` 置上 `_Gscan` 位锁住该 G 阻止其退出系统调用 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)：

```go
// src/runtime/proc.go (Go 1.26.1 节选)
func setBlockOnExitSyscall(pp *p) (syscallingThread, bool) {
	if pp.status != _Prunning { return syscallingThread{}, false }
	mp := pp.m.ptr(); if mp == nil || mp.curg == nil { return syscallingThread{}, false }
	gp := mp.curg
	status := readgstatus(gp) &^ _Gscan
	if status != _Gsyscall && status != _Gdeadextra { return syscallingThread{}, false }
	if !castogscanstatus(gp, status, status|_Gscan) { return syscallingThread{}, false }
	if gp.m != mp || gp.m.p.ptr() != pp {
		casfrom_Gscanstatus(gp, status|_Gscan, status)
		return syscallingThread{}, false
	}
	return syscallingThread{gp, mp, pp, status}, true
}
```

持 `_Gscan` 后，`retake` 仍守两道门槛：首见新 `syscalltick` 且未满 `sysretake` 时只记下 `syscallwhen` 即 `resume()` 放行，保护微秒级短调（至少过 1 个 20 µs 周期）；此后满足 `!runqempty(pp)`（本地有活）、`nmspinning + npidle == 0`（全场无空闲/自旋 P）或阻塞满 10 ms 任一条件，即执行 `thread.takeP()`（解绑 P、置 `_Pidle`）→ `thread.resume()` → `handoffp(pp)` 交给空闲或新建 M2。原 M1 慢返回抢不到空闲 P 时走 `exitsyscall0`，将 G 入全局队列后休眠 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。

![陷入系统调用的协程如何被 retake 夺回 P](assets/12-preemption-sysmon/fig-05.svg)

---

## 第 3 章 · `netpoller`：跨平台多路复用、`pollDesc` 与 `epoll_wait` 唤醒算术

若万条网络长连接全走阻塞 `read(2)`，经 `retake` + `handoffp` 会立刻撞穿 10,000 线程上限（见 [GS-11](./11-gmp-scheduler.md)）。Go 1.1 将 I/O 多路复用紧耦合进调度器形成 `netpoller`，自动把同步网络读写映射成非阻塞 socket 加 `_Gwaiting` 协程挂起，连同 GMP 为典型程序提速 30%–40% [[1]](https://go.dev/doc/go1.1)[[30]](https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-netpoller/)。

### 3.1 跨平台契约与非堆 `pollDesc` 原子信号量

`runtime/netpoll.go` 抽象了 `netpollinit`/`netpollopen`/`netpollclose`/`netpollarm`/`netpoll(delay)`/`netpollBreak` 六个接口，下接 Linux `epoll`、Darwin/BSD `kqueue` 与 Windows IOCP [[16]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll.go)[[17]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go)[[18]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_kqueue.go)[[19]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_windows.go)。每个被监控 fd 对应一个 `pollDesc`，具备三项并发设计：

- **非堆类型稳定池（`sys.NotInHeap`）**：`pollcache` 按 `pollBlockSize = 4 KiB` 从持久内存批发并终身链表复用，永不归还 GC 堆，防止 fd 关闭复用后内核送达延迟事件时解引用野指针 [[16]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll.go)。
- **20 位 `fdseq` 与 `taggedPointer` 防 ABA**：Linux `netpollopen` 注册边缘触发 `EPOLLIN|EPOLLOUT|EPOLLRDHUP|EPOLLET`，将 `pd` 与 `pd.fdseq` 打包进 `ev.Data`；唤醒后核对 `pd.fdseq.Load() == tag`，不符即丢弃陈旧事件；`atomicInfo` 同步汇总关闭、错误、超时与低 20 位序列号，支持无锁 `netpollcheckerr` [[16]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll.go)[[17]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go)。
- **读写二元原子信号量（`rg`/`wg`）**：仅取 `pdNil (0)`、`pdReady (1)`、`pdWait (2)` 或阻塞协程指针 `*g`。协程遇 `EAGAIN` 进入 `netpollblock` 时，先尝试 `CAS(pdReady, pdNil)` 消费抢先就绪通知（免 `gopark`）；否则 `CAS(pdNil, pdWait)`、复检错误后调 `gopark(netpollblockcommit, ...)` 在回调中 `CAS(pdWait, *gp)` 挂起并递增 `netpollWaiters`。事件就绪时 `netpollready` → `netpollunblock` 原子换成 `pdReady` 并抽出 `*g` 压入 `toRun` [[16]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll.go)。

![netpoller 的 pollDesc 与 128 槽 epoll 批帧](assets/12-preemption-sysmon/fig-06.svg)

### 3.2 三大调用入口、Linux `eventfd` 与 Go 1.25 单 P `pollingNet`

`netpoller` 不占固定线程，而是经三条调度入口按 `sched.lastpoll` 与 `sched.pollingNet` 互斥调用 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)：

1. **忙态非阻塞轮询（`findRunnable` 顶部，`delay = 0`）**：本地与全局队列皆空、窃取前检查 `sched.pollingNet.Swap(1) == 0`。这是 Go 1.25 为解决 `#65064` 引入的单 P 闸门，确保任意时刻至多 1 个 P 进内核执行 `netpoll(0)`，消除多核空 P 并发撞击同一内核 `epoll` 锁的风暴 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)[[25]](https://github.com/golang/go/issues/65064)。
2. **闲态阻塞轮询（`findRunnable` 底部，`delay < 0` 或 `pollUntil - now`）**：窃取 4 轮无果、归还 P 后，经 `sched.lastpoll.Swap(0) != 0` 抢下唯一阻塞轮询位。遇更早定时器时调 `netpollBreak()` 打断阻塞：Go 1.23 起（`#65443`）Linux 后端用单个 `eventfd`（配 `netpollWakeSig` CAS 去重）替换原有双描述符 `pipe` [[17]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go)[[26]](https://github.com/golang/go/issues/65443)。
3. **`sysmon` 10 ms 兜底非阻塞轮询**：全核忙于计算、超 10 ms 未轮询时由 `sysmon` 代调 `netpoll(0)` 捞活。

就绪列表 `toRun` 统一经 **handoff 交接**：持 P 调用者先 `list.pop()` 拿走第 1 个 G 立刻转 `_Grunnable` 续跑，余下全交 `injectglist(&list)` [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。`injectglist` 并不全堆在本 P 本地队列，而是先按空闲核数 `npidle` 弹出最多 `npidle` 个 G 入全局队列并调用 `startIdle`（`pidlegetSpinning` + `startm`）唤醒沉睡核心立刻分摊，其余再放本地 `runq`（无 P 时全入全局并唤醒空闲 P）。

![epoll_wait 就绪后经 injectglist 交接的时序](assets/12-preemption-sysmon/fig-07.svg)

### 3.3 算例二：`epoll_wait` 128 槽批上限、唤醒频率与三平台对照

Linux 后端在栈上声明 `var events [128]linux.EpollEvent`，单次最多捞回 $`B = 128`$ 个事件 [[17]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go)。瞬时就绪 $`R`$ 条连接至少需 $`\lceil R / 128 \rceil`$ 次调用；稳态事件率 $`E`$（events/s）、均批 $`b \le 128`$ 叠加 `sysmon` 10 ms 兜底（100 Hz），唤醒频率为：

$$
f_{\text{epoll}} = \frac{E}{\min(128,\ b)} + f_{\text{sysmon}}\quad (f_{\text{sysmon}} \le 100\text{ Hz})
$$

按 `calc/12.py` 复算单波排空次数、六类负载唤醒频率与三大平台批上限：

| 瞬时并发就绪 socket（$`R`$） | 最少 `epoll_wait` 次数 | 平均每次拉回 | 场景对照 |
|---:|---:|---:|---|
| 16 / 64 / 128 | 1 / 1 / 1 | 16.0 / 64.0 / 128.0 | 常规到单批上限 |
| 256 / 512 | 2 / 4 | 128.0 / 128.0 | 网关波峰多次进内核 |
| 1,000 / 1,500 / 2,500 | 8 / 12 / 20 | 125.0 / 125.0 / 125.0 | Bluesky 192 核高扇出波峰（`#65064`） |

| 线上事件吞吐场景 | 事件速率（events/s） | 均批（$`b`$） | I/O 驱动频率 | 叠加 100 Hz 兜底 |
|---|---:|---:|---:|---:|
| 低频长连接（空闲兜底） | 0 | 1 | 0.0 Hz | 100.0 Hz |
| 常规微服务 | 10,000 | 4 | 2,500.0 Hz | 2,600.0 Hz |
| 高并发网关 | 200,000 | 16 | 12,500.0 Hz | 12,600.0 Hz |
| 高扇出集群（1.3M / 2.8M） | 1,300,000 / 2,800,000 | 128 | 10,156.2 / 21,875.0 Hz | 10,256.2 / 21,975.0 Hz |
| 多 P 争抢放大型（Go ≤1.24） | 200,000 | 2 | 100,000.0 Hz | 100,100.0 Hz |

| 平台与后端（Go 1.26.1） | 单次事件缓冲上限 | 排空 1,024 就绪连接最少次数 | 源码约束 |
|---|---:|---:|---|
| Linux `epoll`（`EPOLLET` + `eventfd`） | 128 | 8 | 固定 `events [128]` [[17]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go) |
| Darwin / BSD `kqueue`（`EV_CLEAR`） | 64 | 16 | 固定 `events [64]` [[18]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_kqueue.go) |
| Windows IOCP（`GOMAXPROCS=1/4/16`） | 64 / 16 / 8 | 16 / 64 / 128 | `max(8, 64 / GOMAXPROCS)` 动态折算 [[19]](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_windows.go) |

---

## 第 4 章 · 三守护协同与队列公平闭环：`runnext`、61 轮抽查与 10 ms 红线

把抢占、监控与轮询放回全局视图，Go 运行时依靠 `sysmon`、`netpoller` 与 `forcegc`（联动 `scavenger`）三股常驻力量托住 `sched` 与 `allp` 的活性，并以三道算术约束兼顾 L1 热缓存与全局公平 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。

### 4.1 `sysmon`、`netpoller` 与 `forcegc` 三守护分工

- **`sysmon`（无 P 独立线程）**：不争抢 `GOMAXPROCS`，靠全局单调时钟巡检所有运行 P，包办 10 ms 抢占、慢系统调用夺 P、超 10 ms 网络兜底与每秒容器配额巡检 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。
- **`netpoller`（事件阻塞与单 P 轮询）**：由空闲 M 轮流承接阻塞 `epoll_wait`，忙态单 P 承接非阻塞 `netpoll(0)`，就绪后经 `injectglist` 优先铺开到空闲核。
- **`forcegc` 与 `scavenger`（受 `sysmon` 唤醒的普通 G）**：连续 `forcegcperiod = 120 s` 无 GC 时 `sysmon` 推起 `forcegc.g` 强制清扫，再按需唤醒 `scavenger` 归还闲置物理页（内存分配与回收详见 [GS-16](./16-memory-allocator.md) 与 [GS-17](./17-gc-mark-barrier.md)）。

![sysmon、netpoller 与 forcegc 三支撑守护拓扑](assets/12-preemption-sysmon/fig-08.svg)

### 4.2 `runnext` 时间片继承、全局退回与 61 轮公平闭环

[GS-11](./11-gmp-scheduler.md) 介绍了每 P 的 1 槽 LIFO `runnext` 与 256 槽 FIFO `runq`。站在公平视角，三者与 `sysmon` 之间靠三条规则咬合 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)：

1. **`runnext` 继承时间片换局部性，靠 10 ms 红线封顶**：`runqget()` 取走 `runnext` 时返回 `inheritTime = true`，`execute()` 故意不递增 `pp.schedtick`，让互唤的收发协程在 L1 热缓存连续跑完。但正因为 `schedtick` 停滞，`retake(now)` 把这串 `runnext` 接力视作同一时间片；按 `calc/12.py` 复算，每 50 µs 互唤一次的乒乓对最多连续交接 $`10{,}000 / 50 = 200`$ 次即撞上 10 ms 强制抢占。在无 `sysmon` 的 `wasm` 上，`runqput` 直接禁用 `runnext` 以防无限垄断。
2. **时间片抢占降级入全局队列，STW 抢占保本地热缓存**：`gopreempt_m(gp)` 对非 STW 抢占将 G 投入全局 `sched.runq` 队尾，防其立刻重占同核；仅当因 GC STW 被切出（`sched.gcwaiting` 为真）时放回本地 `runnext`，让受害 G 在 STW 结束后无缝续跑 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)。
3. **每 61 轮强制抽查全局队列防饥饿**：普通本地 FIFO 每次递增 `pp.schedtick`，满足 `schedtick % 61 == 0`（占比 1.6%）即抽查 `sched.runq`。在均耗时 0.1 ms 的微服务上，被退回全局队列的队首协程最多等 $`61 \times 0.1 = 6.1\text{ ms}`$ 即可重获 CPU。

---

## 第 5 章 · 典型故障与公开事故：192 核 `epoll_wait` 风暴、Go 1.14 信号回归与 32 位 `eventfd` 崩溃

三组公开事故（均未在本书其他篇目重复复盘）与一组综合算例，划定了 `netpoller` 高核并发、异步 `SIGURG` 生态兼容与 `eventfd` 指针编码的真实工程边界。

![协程卡死或尾延迟抬头时的抢占与轮询排障树](assets/12-preemption-sysmon/fig-09.svg)

### 【公开事故】Bluesky 192 核数据面服务（2024 年 1 月 / `go#65064`）：`epoll_wait` 吞掉近 65% CPU，催生 Go 1.25 `pollingNet`

2024 年 1 月 10 日，Bluesky 工程师 Jaz 发表《Scaling Go to 192 Cores with Heavy I/O》，次日衍生为 `golang/go#65064` [[24]](https://jazco.dev/2024/01/10/golang-and-epoll/)[[25]](https://github.com/golang/go/issues/65064)。其 AppView V2 Dataplane 跑在 2×96 核 AMD Genoa-X（192 核、512 GiB 内存）裸金属机上，每上游请求扇出约 15.2 次 ScyllaDB 亚毫秒查询，后端连同入站共维护超 2,500 条 TCP 连接（单 ScyllaDB 超 1,500 条），波峰时单轮有 >1,000 条 socket 同时就绪。由于 Linux `netpoll` 单次仅捞 128 槽（单波至少 8 次系统调用），且当时 Go ≤1.24 允许所有空闲 P 并发进入 `findRunnable` 争抢唯一 `epfd` 内核锁，CPU Profile 显示近 65% 算力耗在 `runtime.netpoll` / `syscall.EpollWait` [[24]](https://jazco.dev/2024/01/10/golang-and-epoll/)[[25]](https://github.com/golang/go/issues/65064)。

Bluesky 将单机拆分为 8 个独立端口 Go 容器（3 机共 24 容器，绕开 Docker NAT）。按 `calc/12.py` 算术，1,000 条并发就绪连接摊至 8 进程后每进程仅约 125.0 条，刚好落回 128 槽单次排空范围（8 次→1 次）。实测 ScyllaDB 吞吐从约 1.3M 升至 2.8M queries/s（2.15×）、前端从约 90k 升至 185k RPS（2.06×）、P50 与 P99 延迟降超 50%，宿主机 CPU 利用率反从 80% 降至 40% 以下 [[24]](https://jazco.dev/2024/01/10/golang-and-epoll/)。Go 团队随即将单 P 闸门 `sched.pollingNet.Swap(1) == 0` 经 `CL 669235` 合入 Go 1.25 [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)[[25]](https://github.com/golang/go/issues/65064)。

### 【公开事故】Go 1.14 `SIGURG` 上线连锁冲击：Darwin 活锁（`#37741`）、标准库 `EINTR`（`#38033`）与 Singularity 退出码 151（`#5231`）

Go 1.14 把静默运行时变成高频 OS 信号源后，两个月内接连触发三类跨层故障：

1. **Darwin `init()` 100% CPU 活锁（`#37741`，2020 年 3 月 7 日）**：`darwin/amd64` 进程在初始化阶段偶发卡死并吃满 100% CPU，根因是多线程并发向同一 M 轰炸 `SIGURG` 致其无法推进业务指令；上游 10 天后以 `CL 223737` 加入 `mp.signalPending` CAS 去重并回移 Go 1.14 [[14]](https://github.com/golang/go/blob/go1.26.1/src/runtime/signal_unix.go)[[20]](https://github.com/golang/go/issues/37741)。
2. **标准库 `os.Write` 抛出 `EINTR`（`#38033`，2020 年 3 月 23 日）**：Go 1.14 发布说明原仅提示底层 `syscall` 与 `x/sys/unix` 调用方循环重试 `EINTR` [[3]](https://go.dev/doc/go1.14)，线上却发现高层 `os.Write` 与 `ioutil.WriteFile` 同样被 `SIGURG` 打断报错 [[22]](https://github.com/golang/go/issues/38033)；Go 1.15 因此让 `os` 与 `net` 全面自动重试 `EINTR` [[4]](https://go.dev/doc/go1.15)。
3. **Singularity 容器启动中止（`apptainer/singularity#5231`，2020 年 4 月 21 日，关联 `go#37942`）**：用 Go 1.14.2 构建的 Singularity 3.5.2 启动实例时打印 `Received signal urgent I/O condition` 并以退出码 151 中止 [[21]](https://github.com/golang/go/issues/37942)[[23]](https://github.com/apptainer/singularity/issues/5231)。因为运行时 `SIGURG` 会穿透未过滤的 `os/signal.Notify` 被进程监管器当作终止信号，项目组两天后发布补丁（PR `#5233`）显式忽略 `syscall.SIGURG` 才恢复。

### 【公开事故】32 位 Linux `netpoll` `eventfd` 指针别名崩溃（2025 年 3 月–2026 年 8 月 / `go#72900`）

2025 年 3 月 17 日起，多位在 32 位 `linux/arm`（如 Raspberry Pi / `armv7l` 嵌入式网关）与 `linux/386` 上跑 Go 1.23/1.24 长生命周期网络服务的团队在 `golang/go#72900` 报告进程随机致命崩溃，签名打印 `runtime: netpoll: eventfd ready for 5`（即 `EPOLLIN|EPOLLOUT`）或 `4`（`EPOLLOUT`），随即 `throw("runtime: netpoll: eventfd ready for something unexpected")` [[29]](https://github.com/golang/go/issues/72900)。由于 Go 1.23 刚把 `netpollBreak` 从 `pipe` 迁到 `eventfd`（`#65443`），初期排查一度怀疑是 ARM 内核 `epoll` 异常 [[26]](https://github.com/golang/go/issues/65443)。

2026 年 8 月 21 日，Richard Weinberger 在 `#72900` 精准定位了底层编码缺陷：内核返回的 `ev.Data` 恒为 64 位，但 `netpoll_epoll.go` 判断事件是否属于 `eventfd` 时执行了 `*(**uintptr)(unsafe.Pointer(&ev.Data)) == &netpollEventFd`——在 32 位小端架构上仅比较了低 32 位。普通 socket 在 `ev.Data` 存入的是 64 位 `taggedPointer(pd, fdseq)`，长期运行连接反复开关后，一旦某 socket 的低 32 位恰好撞上全局变量 `&netpollEventFd` 的地址，`netpoll` 便把普通 socket 的 `EPOLLOUT` 误当成 `eventfd` 非法事件并直接自杀。上游于 2026 年 8 月 25 日合入 `PR #81037` 修复 64 位全字比对并标记回移 [[29]](https://github.com/golang/go/issues/72900)。

### 【示意】计算型紧循环叠加 `runnext` 乒乓与 10 ms 退避：混合服务 P99 出现 10–20 ms 台阶

以下为按机制构造的示意场景，数字为算例（复算见 `calc/12.py`）：

某 4 核（`GOMAXPROCS=4`）在线风控网关同进程运行 0.2 ms 短 RPC、35 ms 无 I/O 规则压缩计算循环与一对 50 µs 无缓冲 channel 监控乒乓协程。默认开启异步抢占时，压缩循环跑满 10 ms 被 `sysmon` 发 `SIGURG` 切进全局队列，乒乓对连续 200 次 `runnext` 交接（10.0 ms）后同样被切出；但若此前空闲使 `sysmon` 完成 60 轮退避进入 10 ms 步进，突发密集计算踩在采样窗尾端时，短 RPC 排队等待可达约 20.0 ms（P99 呈 10 ms 与 20 ms 两档台阶）。若因规避某 cgo 库未重试 `EINTR` 而误设 `GODEBUG=asyncpreemptoff=1`，规则压缩紧循环在 35 ms 内彻底不可抢占，一旦恰逢 GC STW，其余 3 核短 RPC 全员被迫空等完整 35 ms 甚至挂死。治本解法是修齐 cgo 侧 `EINTR` 重试、保留异步抢占，并将重计算隔离到限流工作池。

---

## 第 6 章 · Runbook：线上抢占延迟、`sysmon` 异常、`epoll_wait` 与 `SIGURG` 探查清单

值班遇到 GC STW 加长、P99 出现 10–20 ms 台阶、CPU 堆在 `EpollWait` 或日志冒出 `EINTR`/`SIGURG` 异常时，依次核查以下 12 项：

- [ ] **确认未误关异步抢占**：运行 `tr '\0' '\n' < /proc/<pid>/environ | grep GODEBUG`，确认不含 `asyncpreemptoff=1` [[8]](https://pkg.go.dev/runtime)；若因旧 cgo 规避残留，补齐 C 侧 `EINTR` 重试后立刻移除。
- [ ] **采 5 秒 Trace 识别 10 ms 抢占台阶**：跑 `curl -s 'http://127.0.0.1:6060/debug/pprof/trace?seconds=5' -o trace.out && go tool trace trace.out`。若单 G 连续占 P 超 10.0 ms 或 `/sched/latencies:seconds` P99 呈 10–20 ms 台阶，排查重计算协程与高频 `runnext` 互唤循环。
- [ ] **对照 GC STW 与异步非安全点**：盯 `/gc/pauses:seconds`（或 `GODEBUG=gctrace=1`）；若 `STW` 超 5.0 ms 而堆体量不大，结合 Trace 排查纯汇编、cgo 或长 `nosplit` 路径阻塞 `SIGURG` 安全点 [[12]](https://github.com/golang/go/blob/go1.26.1/src/runtime/preempt.go)。
- [ ] **查 CPU Profile 中 `runtime.netpoll` / `EpollWait` 占比**：执行 `go tool pprof -top 'http://127.0.0.1:6060/debug/pprof/profile?seconds=30'`。若 `netpoll`/`EpollWait` 合计超 20.0%（Bluesky 峰值近 65%），核对 Go 版本与活跃 socket 规模 [[24]](https://jazco.dev/2024/01/10/golang-and-epoll/)[[25]](https://github.com/golang/go/issues/65064)。
- [ ] **高核高扇出升级 Go 1.25+ 并按 128 槽评估拆进程**：Go ≤1.24 在 ≥32 核且活跃连接超 1,000 时，升级 Go 1.25+ 启用单 P `pollingNet` [[13]](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)[[25]](https://github.com/golang/go/issues/65064)；单进程单波并发就绪连接持续超 512（4 次以上 128 槽 `epoll_wait`）时按每实例 16–32 核拆多进程。
- [ ] **采样 `epoll_wait` 真实唤醒频次与均批**：灰度机短跑 3 秒 `strace -f -e epoll_pwait,epoll_wait -c -p <pid>`（生产改用 eBPF，见 [SRE-System · 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)）。调用超 50,000 次/秒且均批不足 4 个事件时，排查多核碎片化或高频短定时器触发 `netpollBreak`（见 [GS-15](./15-timer-context.md)）。
- [ ] **用 `GODEBUG=schedtrace=1000` 检查 `sysmon` 是否遭 OS 饥饿**：采 30 秒 `SCHED` 行；若打印间隔偏离 1,000 ms（如拉长至 >1,200 ms），说明宿主机过载或容器 CFS 限流拖慢了无 P 的 `sysmon`，转查 `cpu.stat` 与 [GS-11](./11-gmp-scheduler.md)。
- [ ] **排查 `retake` 导致的 OS 线程膨胀**：若 `threads` 超 `max(500, 10 * gomaxprocs)` 且 `pprof/goroutine?debug=1` 聚堆 `[syscall]`，排查是否误对 `net.Conn` 调 `File()` 退回阻塞 fd 脱离 `netpoller`，并给文件 I/O 与 cgo 加并发上限。
- [ ] **审计 `os/signal.Notify` 避免误捕 `SIGURG`**：检索全部 `signal.Notify(` 调用，确认无参捕获全信号时不会把 `syscall.SIGURG` 当致命退出信号处置 [[21]](https://github.com/golang/go/issues/37942)[[23]](https://github.com/apptainer/singularity/issues/5231)。
- [ ] **补齐 `syscall`/`x/sys/unix` 与 cgo 的 `EINTR` 重试**：线上若出现 `interrupted system call`，确认已升至 Go 1.15+（自动覆盖 `os`/`net` [[4]](https://go.dev/doc/go1.15)），并在裸调 `x/sys/unix` 或 cgo 慢调外层加 `EINTR` 重试循环。
- [ ] **核查 `linux/arm64` Go 版本避开大帧抢占崩溃**：跑 `go version -m <binary>`，若 `arm64` 落在 Go 1.23.0–1.23.11 或 1.24.0–1.24.5 区间，升级至 Go 1.23.12+ / 1.24.6+ / 1.25.0+（详见 [GS-02](./02-call-convention.md)） [[27]](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)[[28]](https://github.com/golang/go/issues/73259)。
- [ ] **核查 32 位 Linux（`arm`/`386`）`eventfd` 别名崩溃**：若 Go 1.23/1.24 边缘服务日志出现 `runtime: netpoll: eventfd ready for something unexpected`，对照 `#72900` 升级至含 `PR #81037` 修复的版本 [[29]](https://github.com/golang/go/issues/72900)。

---

## 延伸阅读

本书相邻章节：
- ARM64 大帧尾声双 `ADD` 与异步抢占竞态汇编细节：[GS-02｜编译前夜｜Plan 9 汇编、调用约定与栈帧](./02-call-convention.md)
- cgo 栈切换、信号边界与 `unsafe.Pointer` 规则：[GS-04｜编译前夜｜unsafe、cgo 与 go:generate 背后](./04-directives-codegen.md)
- GMP 队列、四轮工作窃取、`handoffp` 与 Go 1.25 容器感知：[GS-11｜调度同步｜GMP：goroutine 是怎么被安排上的](./11-gmp-scheduler.md)
- channel 直接传递唤醒、`hchan` 与 `spinbitmutex`：[GS-13｜调度同步｜channel：从 hchan 到无锁化](./13-channel.md)
- 每 P 定时器堆、`netpollBreak` 联动与 `context` 取消传播：[GS-15｜调度同步｜timer、context 与取消传播](./15-timer-context.md)
- GC 写屏障、STW 演化与 `forcegcperiod` 案例：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md)
- 连续栈 `stackguard0` 扩容、收缩与 `g0` 切换：[GS-19｜内存与GC｜栈的增长、收缩与复制](./19-stack-management.md)
- `runtime/metrics`、`pprof` 与 `go tool trace` 实操：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)

兄弟书稿延伸阅读：
- Linux 内核进程调度器与信号投递：[SRE-System · 进程调度器](https://zyaochen.github.io/sre-system/02-process-scheduler/)
- Linux 系统调用、`epoll` 内核锁与 eBPF 追踪：[SRE-System · 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)
- 线上 Go 服务调度与 GC 治理：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- 事件循环、非阻塞 I/O 与协程运行时横评：[SRE-Runtime · 事件循环、异步与 GIL](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/)
- 容器 CPU 限流与尾延迟取证演练：[SRE-Debugging-Labs · PSI 与 CPU 限流幽灵](https://zyaochen.github.io/sre-debugging-labs/01-psi-cpu-throttling-ghost/)
- 持续剖析与内核级 eBPF 观测体系：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)

---

## 参考文献

[1] The Go Authors. Go 1.1 Release Notes (2013) [https://go.dev/doc/go1.1](https://go.dev/doc/go1.1)

[2] The Go Authors. Go 1.2 Release Notes: Pre-emption in the scheduler (2013) [https://go.dev/doc/go1.2](https://go.dev/doc/go1.2)

[3] The Go Authors. Go 1.14 Release Notes: Asynchronous preemption and EINTR (2020) [https://go.dev/doc/go1.14](https://go.dev/doc/go1.14)

[4] The Go Authors. Go 1.15 Release Notes: os and net EINTR retries (2020) [https://go.dev/doc/go1.15](https://go.dev/doc/go1.15)

[5] The Go Authors. Go 1.23 Release Notes (2024) [https://go.dev/doc/go1.23](https://go.dev/doc/go1.23)

[6] The Go Authors. Go 1.25 Release Notes (2025) [https://go.dev/doc/go1.25](https://go.dev/doc/go1.25)

[7] The Go Authors. Go 1.26 Release Notes (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[8] The Go Authors. Package runtime Documentation: GODEBUG asyncpreemptoff and schedtrace (2026) [https://pkg.go.dev/runtime](https://pkg.go.dev/runtime)

[9] Austin Clements et al. golang/go#10958: runtime: tight loops should be preemptible (2015) [https://github.com/golang/go/issues/10958](https://github.com/golang/go/issues/10958)

[10] Austin Clements et al. golang/go#24543: runtime: non-cooperative goroutine preemption (2018) [https://github.com/golang/go/issues/24543](https://github.com/golang/go/issues/24543)

[11] Austin Clements. Proposal: Non-cooperative goroutine preemption (Design Doc 24543) (2019) [https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)

[12] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/preempt.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/preempt.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/preempt.go)

[13] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/proc.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/proc.go)

[14] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/signal_unix.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/signal_unix.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/signal_unix.go)

[15] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/stack.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/stack.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/stack.go)

[16] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/netpoll.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll.go)

[17] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/netpoll_epoll.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_epoll.go)

[18] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/netpoll_kqueue.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_kqueue.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_kqueue.go)

[19] The Go Authors. Go 1.26.1 Runtime Source: src/runtime/netpoll_windows.go (2026) [https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_windows.go](https://github.com/golang/go/blob/go1.26.1/src/runtime/netpoll_windows.go)

[20] Go Contributors. golang/go#37741: runtime: sometimes 100% CPU spin during init phase in Go 1.14 with preemptive scheduler (2020) [https://github.com/golang/go/issues/37741](https://github.com/golang/go/issues/37741)

[21] Go Contributors. golang/go#37942: os/signal: notify should filter out runtime-generated SIGURG (2020) [https://github.com/golang/go/issues/37942](https://github.com/golang/go/issues/37942)

[22] Go Contributors. golang/go#38033: os: write should handle EINTR (2020) [https://github.com/golang/go/issues/38033](https://github.com/golang/go/issues/38033)

[23] Singularity Contributors. apptainer/singularity#5231: SIGURG Handling with Go >= 1.14 (2020) [https://github.com/apptainer/singularity/issues/5231](https://github.com/apptainer/singularity/issues/5231)

[24] Jaz (Bluesky Engineering). Scaling Go to 192 Cores with Heavy I/O (2024) [https://jazco.dev/2024/01/10/golang-and-epoll/](https://jazco.dev/2024/01/10/golang-and-epoll/)

[25] Michael Pratt, Ian Lance Taylor et al. golang/go#65064: runtime: epoll scalability problem with 192 core machine and 1k+ ready sockets (2024) [https://github.com/golang/go/issues/65064](https://github.com/golang/go/issues/65064)

[26] Andy Pan et al. golang/go#65443: runtime: use eventfd as the event wait/notify mechanism for epoll (2024) [https://github.com/golang/go/issues/65443](https://github.com/golang/go/issues/65443)

[27] Thea Heinen (Cloudflare Blog). How we found a bug in Go's arm64 compiler (2025) [https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)

[28] Datadog / Go Contributors. golang/go#73259: runtime: segfaults in runtime.(*unwinder).next (2025) [https://github.com/golang/go/issues/73259](https://github.com/golang/go/issues/73259)

[29] Go Contributors. golang/go#72900: runtime: netpoll: eventfd ready for something unexpected (2025) [https://github.com/golang/go/issues/72900](https://github.com/golang/go/issues/72900)

[30] Draveness. [books] Go 语言设计与实现 · 6.6 网络轮询器（截至 Go 1.14 口径） (2020) [https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-netpoller/](https://draven.co/golang/docs/part3-runtime/ch06-concurrency/golang-netpoller/)

[31] Changkun Ou (golang.design). [books] Go 语言原本 · 第 9 章 goroutine 调度器（Go 1.26 口径） (2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-11｜调度同步｜GMP：goroutine 是怎么被安排上的](./11-gmp-scheduler.md) · [目录](./README.md) · 下一篇：[GS-13｜调度同步｜channel：从 hchan 到无锁化](./13-channel.md)
