# GS-19｜内存与GC｜栈的增长、收缩与复制

> **一句话**：Go 用初始 2 KiB、遇溢翻倍拷贝、GC 扫描期低于 25% 利用率才折半的连续栈模型，既撑起了十万级并发的低内存起步，又终结了 Go 1.3 之前分段栈的热分裂悬崖；看懂 `stackguard0` 警戒区、`morestack` 切 `g0` 重定位指针、`shrinkstack` 滞回防抖与 Go 1.19 自适应初始栈的双峰盲区，就能解释线上为何出现 `copystack` 吞掉近 10% CPU、峰值后栈内存半小时不回落，以及 64 位下 512 MiB 即触发 1 GB 栈溢出崩溃。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务总栈内存不到 16 MiB，CPU 火焰图里 `runtime.newstack` 与 `runtime.copystack` 却持续吃掉近 10% 的集群算力；
> - 一段正常执行的递归在 64 位机器上远未用满 1 GB 内存，刚越过 512 MiB 就直接报 `fatal error: stack overflow` 崩溃且 `recover()` 拦不住；
> - 突刺流量把大量 goroutine 栈撑到 8 MiB 后业务完全空闲，但 `/memory/classes/heap/stacks:bytes` 在低分配服务里拖了二十多分钟才慢慢回落；
> - 服务升级到 Go 1.21 或在 ARM64 机器运行大栈帧函数时，莫名触发 `fatal: morestack on g0` 或 `runtime.(*unwinder).next` 段错误。
>
> 使用方式：第 1 章拆解分段栈到连续栈的替换史与 928 B 栈底警戒区；第 2 章跟踪 `morestack`、`newstack` 与 `copystack` 的指针重定位流水线并复算递归扩栈成本；第 3 章剖析两级栈缓存、GC 并发缩栈与 Go 1.19 自适应初始栈的双峰陷阱；第 4 章对照 `g0`、`gsignal` 与 cgo 线程栈的硬边界；第 5 章复盘 CockroachDB、超大规模 Go 车队双峰扩栈与 Fluent Bit `g0` 栈界漂移公开事故。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **连续栈以翻倍拷贝换掉热分裂，将十万并发起步内存压至 195.3 MiB**：Go 1.0–1.2 的分段栈在循环跨越段边界时会反复执行 `morestack` 与 `lessstack`，Keith Randall 在 2013 年的基准中测得热分裂令执行时间从 1.259 s 升至 5.372 s（慢 4.27 倍） [[1]](https://docs.google.com/document/d/1wAaf1rYoM4S4gtnPh0zOlGzWtrZFQ5suE8qr2sD8uWQ/edit)。Go 1.3 引入连续栈、Go 1.4 去除 C 运行时帧并把默认初始栈从 8,192 B 降至 2,048 B（2 KiB） [[3]](https://go.dev/doc/go1.3)[[4]](https://go.dev/doc/go1.4)；十万 goroutine 初始栈总计仅 195.3 MiB，而十万 Linux 线程仅默认 8 MiB 虚拟栈区就占去 781.3 GiB。
- **单次扩栈的真正大头在指针重定位，64 位有效栈顶是 512 MiB 而非 1 GB**：`runtime/stack.go` 按 2 倍系数扩张栈并维持常数级均摊拷贝比（深度 100,000、每帧 64 B 时累计拷贝 8,375,040 B，为最终 6,400,000 B 活栈的 1.31 倍） [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)。但单次 `copystack` 需要逐帧查栈图并改写全部栈内指针（`16 → 32 KiB` 约 6.92 µs 中指针调整占 83.6%，`memmove` 仅占 11.2%），且 64 位 `maxstacksize = 1,000,000,000 B` 下最大可分配的 2 的幂栈仅为 512 MiB（536,870,912 B），再翻倍即触发不可恢复的 `stack overflow` [[20]](https://github.com/golang/go/blob/master/src/runtime/proc.go)。
- **缩栈绑定并发 GC 扫描与 1/4 滞回门槛，防止扩缩抖动但也拉长回落周期**：Go 1.7 把 `shrinkstack` 迁出 STW 放入并发 `scanstack`，Go 1.8 再用混合写屏障取消 STW2 栈重扫使每个栈每轮 GC 只扫描一次（STW 压至通常低于 0.1 ms） [[6]](https://go.dev/doc/go1.7)[[7]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)[[8]](https://go.dev/doc/go1.8)。缩栈仅当 `(hi - sp) + stackNosplit (800 B) < oldsize / 4` 且大于 2 KiB 时才将栈折半，使缩后利用率不超过 50% [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)[[19]](https://github.com/golang/go/blob/master/src/runtime/mgcmark.go)。对 4 KiB 栈，活栈降至 223 B 以下才会缩回 2 KiB；峰值 8 MiB 的空闲协程每次 GC 至多折半一次，需连续 12 轮 GC 才能完全回落。
- **Go 1.19 自适应起始栈解决均匀负载，却在双峰微服务里集体失灵**：Go 1.19 每轮 GC 汇总各 P 扫描栈深均值加上 928 B 警戒区并向上取 2 的幂更新 `startingStackSize` [[11]](https://docs.google.com/document/d/1YDlGIdVTPnmUiTAavlZxBI1d9pwGQgZT7IKFKlIXohQ/edit)[[13]](https://go.dev/doc/go1.19)。但在大量闲置长驻协程与少量重请求协程共存的微服务里，均值被拉低至 2–4 KiB；2026 年 3 月 `golang/go#77893` 披露约 600 个服务的核加权 `newstack` 成本高达 3.9% CPU（超过 GC 7.3% 的一半），其中 334 个服务超过 3%，单个 15,000 核服务更是达到近 10% CPU [[26]](https://github.com/golang/go/issues/61052)[[27]](https://github.com/golang/go/issues/77893)。
- **运行时四类栈里只有用户 G 栈允许搬迁，越界误触 `g0` 或 `gsignal` 直接致命退出**：非 cgo Linux 上每个 M 的调度系统栈 `m.g0` 固定 16 KiB（`-race` 翻倍至 32 KiB），独立信号栈 `m.gsignal` 固定 32 KiB 并注册 `sigaltstack`，cgo 则借 `asmcgocall` 切回 OS 线程栈 [[18]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)[[20]](https://github.com/golang/go/blob/master/src/runtime/proc.go)[[21]](https://github.com/golang/go/blob/master/src/runtime/signal_unix.go)[[22]](https://github.com/golang/go/blob/master/src/runtime/cgocall.go)。三者均禁止 `morestack`，一旦栈界损坏或 cgo 回调异常即触发 `badmorestackg0`、`badmorestackgsignal` 或 `SIGSEGV` [[30]](https://github.com/golang/go/issues/62440)。

沿着本书「结构、时序、成本、演进」四个维度，本篇落在内存管理的执行栈层：结构维度剖析 `stack` 边界、928 B 警戒区、4 阶每 P 栈缓存与四类特殊栈；时序维度追踪 `morestack` 切 `g0`、`copystack` 同步通道槽位与并发 `scanstack` 推迟缩栈；成本维度量化递归深度 100 与 100,000 下的拷贝次数、指针调整占比、1/4 滞回衰减及双峰初始栈退化；演进维度贯通 Go 1.0 分段栈到 Go 1.26 自适应连续栈与栈上切片优化。写作地图参考 draveness《Go 语言设计与实现》（2020 年停更，对应 Go 1.14 前后） [[31]](https://draven.co/golang/docs/part3-runtime/ch07-memory/golang-stack-management/) 与 golang.design《Go 语言底层原理剖析》（持续更新至 Go 1.26） [[32]](https://golang.design/under-the-hood/)，全部机制与算例均经 Go 1.26 源码与复算脚本核验。调用约定与单帧布局见 [GS-02](./02-call-convention.md)，逃逸分析判据见 [GS-03](./03-escape-analysis.md)，cgo 跨界代价见 [GS-04](./04-directives-codegen.md)，堆分配器与 `mheap` 见 [GS-16](./16-memory-allocator.md)，GC 写屏障与 Pacer 见 [GS-17](./17-gc-mark-barrier.md)。

![Go 栈四代演进：连续栈终结热分裂并自适应起步](assets/19-stack-management/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为什么 Go 放弃分段栈，序言如何用一条指令查溢栈 | 热分裂、逃逸不变式、`stackguard0` 与 928 B 警戒区 | `runtime/stack.go`、`go tool objdump` |
| 第 2 章 | 扩栈时怎样安全搬迁全栈指针，单次复制到底多贵 | `morestack` 切 `g0`、`copystack`、`adjustframe`、`syncadjustsudogs` | `pprof`、`go test -bench=BenchmarkStackCopy` |
| 第 3 章 | 栈内存从哪分配、何时收缩，为何 Go 1.19 仍会高频扩栈 | `stackcache` 4 阶缓存、1/4 滞回 `shrinkstack`、`startingStackSize` | `/memory/classes/heap/stacks:bytes`、`GODEBUG` |
| 第 4 章 | `g0`、`gsignal` 与 cgo 线程栈为何触底就致命崩溃 | `systemstack`、`sigaltstack`、`asmcgocall`、`stackguard1` | `GOTRACEBACK=system`、`runtime/signal_unix.go` |
| 第 5 章 | 真实大厂踩过哪些扩栈热点与 cgo 栈界漂移坑 | CockroachDB、超大规模车队双峰扩栈、Fluent Bit `g0` | `pprof`、`go tool objdump`、`goroutineleak` |
| 第 6 章 | 值班遇 `stack overflow`、`copystack` 热点或栈滞留怎么查 | 12 项量化核查与处置阈值 | `runtime/metrics`、`pprof`、`debug.SetMaxStack` |

---

## 第 1 章 · 从分段栈到连续栈：热分裂的终结与 928 B 栈底警戒区

操作系统为每个 POSIX 线程预留的栈空间（Linux 常见 `ulimit -s` 默认 8 MiB）在十万级并发面前首先撞上虚拟地址墙：十万条线程仅虚拟栈区间就要占去 781.3 GiB，即便按需缺页也难以在 32 位地址空间与严控超卖的容器里支撑十万级并发 [[5]](https://blog.cloudflare.com/how-stacks-are-handled-in-go/)。Go 从诞生起就把 goroutine 栈收归用户态运行时管理，并在 Go 1.0 到 Go 1.4 间完成了从分段栈到连续栈的彻底替换。

### 1.1 分段栈与热分裂：为什么临时翻倍到 8 KiB 救不了场

Go 1.0 至 Go 1.2 采用分段栈（Segmented Stack）：每个新建 goroutine 最初只分配 4 KiB 栈段，函数入口序言空间不足时调 `runtime.morestack` 分配新段并链到旧段末尾，返回时经 `runtime.lessstack` 立即释放新段 [[5]](https://blog.cloudflare.com/how-stacks-are-handled-in-go/)[[31]](https://draven.co/golang/docs/part3-runtime/ch07-memory/golang-stack-management/)。

这套链式设计带来被称为热分裂（Hot Split）的性能悬崖：当热循环停在当前栈段快满的边缘，每次调用子函数都越界触发 `morestack` 分配新段、刚返回又 `lessstack` 释放，业务每迭代一次就反复分配销毁一整块栈段 [[1]](https://docs.google.com/document/d/1wAaf1rYoM4S4gtnPh0zOlGzWtrZFQ5suE8qr2sD8uWQ/edit)。更麻烦的是，微调局部变量或编译器内联一旦把栈顶推到段边界，程序就会突然遭遇难以预测的退化。

Go 1.2 在 2013 年 12 月将最小栈从 4 KiB 临时翻倍至 8 KiB，并在 `runtime/debug` 包引入 `SetMaxStack` 设定单栈上限（64 位 1 GB、32 位 250 MB） [[2]](https://go.dev/doc/go1.2)。这一改动把十万协程起步内存从 390.6 MiB 推高至 781.3 MiB，却未根治边界抖动——标准库 `encoding/json` 的 `BenchmarkEncode`（曾因 `convT2I` 触发热分裂退化 30%，见 `golang/go#3787`）与 `html/template` 的 `BenchmarkEscapedExecute` 仍反复撞边界。Keith Randall 在 2013 年《Contiguous stacks》中实测（复算比率见 `calc/19.py`）：分段栈无分裂耗时 1.259 s，触发热分裂则跃升至 5.372 s（慢 4.27 倍）；换用连续栈后同样跨边界仅一次性扩容，耗时回落至 1.263 s（提速 4.25 倍，与无分裂的 1.262 s 持平） [[1]](https://docs.google.com/document/d/1wAaf1rYoM4S4gtnPh0zOlGzWtrZFQ5suE8qr2sD8uWQ/edit)。

### 1.2 Go 1.3–1.4 连续栈的成立前提：逃逸不变式与精确栈图

连续栈（Contiguous Stack）只为每个 goroutine 保留一块连续内存，耗尽时分配两倍大的新栈，整段复制旧栈、改写指向旧栈的指针，再释放旧栈 [[3]](https://go.dev/doc/go1.3)。C/C++ 难以照搬、而 Go 能安全搬迁栈帧，依赖两项编译器硬前提：

1. **逃逸分析保证单向栈指针不变式**：编译器逃逸分析（见 [GS-03](./03-escape-analysis.md)）把返回给调用方、写入全局变量或堆对象、跨协程传递的变量一律推上堆 [[1]](https://docs.google.com/document/d/1wAaf1rYoM4S4gtnPh0zOlGzWtrZFQ5suE8qr2sD8uWQ/edit)。指向某协程栈内的指针因此只存在于该协程自身栈帧及少量运行时结构（`g.sched`、`_defer`、`_panic`、通道 `sudog`）中，无需扫全堆即可找齐改写。
2. **精确栈指针位图与运行时去 C 化**：若扫描器分不清栈上 8 字节字是整数还是指针，就不能改动其值。Go 1.3 在 2014 年 6 月引入精确栈扫描并上线连续栈，但含 C 运行时帧的栈因缺指针图仍需回退分段栈 [[3]](https://go.dev/doc/go1.3)；Go 1.4 将绝大部分运行时由 C 重写为 Go，彻底删除分段栈与 `lessstack`，把栈分配从 `mallocgc` 剥离，并将默认初始栈从 8,192 B 降回 2,048 B（2 KiB） [[4]](https://go.dev/doc/go1.4)。

![连续栈兼顾 2 KiB 起步与零热分裂](assets/19-stack-management/fig-03.svg)

三路对照划清了取舍：Linux 线程栈原生兼容 C ABI 且零搬迁开销，却以 8 MiB 虚拟区与永不缩容堵死十万并发；Go 分段栈避开大块预留却遭热分裂反噬；Go 1.4–1.26 连续栈兼顾 2 KiB 起步、翻倍均摊拷贝与延迟滞回缩容 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)。

### 1.3 `stack`、`stackguard0` 与 928 B 栈底警戒区

Go 1.26 的 `runtime/runtime2.go` 将 `g` 开头的三个栈字段偏移量固定下来供汇编与 `runtime/cgo` 直接寻址 [[17]](https://github.com/golang/go/blob/master/src/runtime/runtime2.go)：

```go
// runtime/runtime2.go (Go 1.26)
type stack struct {
    lo uintptr // 栈内存低地址边界（栈底）
    hi uintptr // 栈内存高地址边界（栈顶起点），区间为 [lo, hi)
}

type g struct {
    stack       stack   // 真实栈内存区间 [stack.lo, stack.hi)
    stackguard0 uintptr // 普通 Go 函数序言比较的警戒线；正常为 stack.lo + stackGuard
    stackguard1 uintptr // //go:systemstack 函数序言比较的警戒线；用户 G 上为 ~0
}
```

x86-64 与 ARM64 栈均由 `stack.hi` 向 `stack.lo` 生长。`internal/abi/stack.go` 与 `runtime/stack.go` 定义了四组决定序言形态的常量 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)[[16]](https://github.com/golang/go/blob/master/src/internal/abi/stack.go)：

```go
// internal/abi/stack.go & runtime/stack.go (Go 1.26)
const (
    StackNosplitBase = 800  // NOSPLIT 调用链基础上限
    StackSmall       = 128  // 小帧可探出 stackguard 下方的缓冲字节
    StackBig         = 4096 // 中帧与超大帧分界（防无符号下溢）

    stackMin     = 2048 // 最小栈尺寸（Linux/Darwin 为 2 KiB）
    stackNosplit = abi.StackNosplitBase * sys.StackGuardMultiplier // 非 -race 800 B；-race 1600 B
    stackGuard   = stackNosplit + stackSystem + abi.StackSmall     // 非 -race Linux/Darwin 928 B
)
```

- **`fixedStack`（2 KiB vs Windows 8 KiB）**：Linux/Darwin 有独立信号栈，`stackSystem = 0`，`fixedStack = 2048 B`。Windows 无独立信号栈，`stackSystem = 4096 B`，向上取 2 的幂得 `fixedStack = 8192 B`（8 KiB）；Plan 9 与 iOS ARM64 的 `stackSystem` 分别为 512 B 与 1,024 B，加上 2,048 B 后向上取 2 的幂均得 `fixedStack = 4096 B`（4 KiB）。
- **`stackNosplit = 800 B`（`-race` 下 1,600 B）**：标记为 `//go:nosplit` 的不扩栈调用链（如 `deferproc`、`morestack`）需要在栈底保底区内安全走完。链接器在编译期静态遍历全部 `NOSPLIT` 调用图，任一路径超过上限即拒绝链接。
- **`StackSmall = 128 B` 与 `stackGuard = 928 B`**：正常 Linux/Darwin 上 `stackguard0 = stack.lo + 928`（`-race` 下为 `stack.lo + 1728`）。栈帧不超过 128 B 的函数无需先做减法，直接比较 `SP` 与 `stackguard0`；扣完小帧仍稳停在 800 B `NOSPLIT` 禁区之上。
- **三档序言汇编（AMD64 下 `R14` 持当前 `g`，`16(R14)` 即 `g.stackguard0`）**：小帧（`<= 128 B`）仅 `CMPQ SP, 16(R14)` + `JLS morestack` 两条指令；中帧（`129–4096 B`）先 `LEAQ -(framesize - 128)(SP), R12` 再与 `16(R14)` 比较；超大帧（`> 4096 B`）先查 `stackguard0 == stackPreempt` 再用无下溢减法比较 `SP - stackguard0` 与 `framesize - 128`。

![栈底 928 B 警戒区将序言压成单条比较指令](assets/19-stack-management/fig-02.svg)

`stackguard0` 同时充当协作抢占的零成本信号槽：当 `sysmon` 或 GC 需要暂停协程时，只需原子写入远大于合法栈指针的毒化值——`stackPreempt`（`0xfffffade`）、`stackFork`（`0xfffffb2e`）或调试用 `stackForceMove`（`0xfffffeed`） [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)[[17]](https://github.com/golang/go/blob/master/src/runtime/runtime2.go)。下一次函数调用的同一条 `CMPQ` 自动失配落入 `morestack`（调度抢占细节见 [GS-12](./12-preemption-sysmon.md)）。

---

## 第 2 章 · 栈增长与复制全链路：`morestack`、`newstack` 与 `copystack` 的算术

函数序言比较失败后，执行流跳入汇编入口 `runtime.morestack` 并在系统栈上跑完分配、搬迁与指针重定位，涉及状态机互斥、通道槽位加锁与逐帧位图改写三层配合。

### 2.1 `morestack` 切 `g0`、`newstack` 决策与 512 MiB 有效上限

`runtime/asm_amd64.s` 中的 `runtime.morestack` 标有 `NOSPLIT|NOFRAME`，直接在栈底 `stackNosplit` 保底区内执行 [[18]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)：

```text
// runtime/asm_amd64.s (Go 1.26, 精简核心路径)
TEXT runtime·morestack(SB),NOSPLIT|NOFRAME,$0-0
    // 1. 将被中断函数 f 的 PC、SP、BP 与闭包上下文 DX 保存至 g.sched
    // 2. 拦截非法扩栈：g == m.g0 调 badmorestackg0；g == m.gsignal 调 badmorestackgsignal
    // 3. 将 f 调用方的 PC/SP 与当前 g 写入 m.morebuf，供 traceback 与溢栈诊断
    // 4. 将 TLS 与 R14 切换至 m.g0，SP 指向 m.g0.sched.sp，清零 BP
    // 5. CALL runtime·newstack(SB)（永不返回，由 newstack 末尾 gogo 直接恢复）
```

切至 `m.g0` 栈进入 `runtime/stack.go:newstack()` 后，运行时按四步裁决 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)：

1. **异常与抢占分流**：`stackguard0 == stackFork` 或 `curg.throwsplit` 直接 `throw`；原子读出 `stackguard0 == stackPreempt` 时先检 `canPreemptM(m)`（持锁或分配中仅恢复 `stackguard0` 并 `gogo` 放行），允许抢占则先处理挂起的 `gp.preemptShrink` 补缩，再走 `preemptPark` 或 `gopreempt_m`。
2. **翻倍尺寸计算与大帧跳足**：确认栈不足后以 `newsize = oldsize * 2` 起步，并按 `funcMaxSPDelta(f)` 在循环 `for newsize - used < max + stackGuard { newsize *= 2 }` 中一次跳足大帧需求；`stackForceMove` 调试模式则保持 `newsize = oldsize` 原尺寸搬迁以暴露悬垂指针。
3. **1 GB 上限与 512 MiB 有效天花板**：`runtime/proc.go` 启动时将 `maxstacksize` 设为十进制 1,000,000,000 B（64 位 1 GB；32 位 250,000,000 B） [[20]](https://github.com/golang/go/blob/master/src/runtime/proc.go)。因栈分配器只接受 2 的幂，64 位最大合法栈为 512 MiB（536,870,912 B；32 位为 128 MiB）；撑满后再翻倍到 1 GiB（1,073,741,824 B）即越过 1,000,000,000 B，打印 `runtime: goroutine stack exceeds 1000000000-byte limit` 并以 `throw("stack overflow")` 终止进程（复算见 `calc/19.py`）。
4. **原子切态互斥 GC**：经 `casgstatus(gp, _Grunning, _Gcopystack)` 锁定状态，执行 `copystack(gp, newsize)` 后切回 `_Grunning`，最后 `gogo(&gp.sched)` 重新落回原函数入口穿过序言。

![morestack 切 g0 拷贝并重定位全栈指针](assets/19-stack-management/fig-04.svg)

### 2.2 `copystack` 四步流水线、通道 `sudog` 同步与状态机隔离

`copystack(gp, newsize)` 在旧栈 `[old.lo, old.hi)` 与新栈 `[new.lo, new.hi)` 间保持高地址对齐，全部活栈偏移增量统一为 $`\Delta = \text{new.hi} - \text{old.hi}`$ [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)：

1. **计入 GC 步调并分配新栈**：调用 `gcController.addScannableStack` 把尺寸差值汇报给 Go 1.18+ GC Pacer（纳入根扫描计费 [[12]](https://go.dev/doc/go1.18)），再由 `stackalloc(uint32(newsize))` 取得连续新块。
2. **同步通道栈内指针（`syncadjustsudogs`）**：goroutine 阻塞在 channel 上时，`sudog.elem` 可能指向当前栈上局部变量，且对端收发协程可能并发读写该槽位（见 [GS-13](./13-channel.md)）。若 `gp.activeStackChans` 为真，`findsghi` 定位栈内最高通道槽地址 `sghi`，`syncadjustsudogs` 持 `lockRankHchanLeaf` 级 `hchan.lock` 在锁内改写 `sudog.elem` 并提前 `memmove` 复制 `[oldBot, sghi)` 敏感区间，再无锁 `memmove` 搬走其余高地址帧。
3. **改写运行时指针与逐帧指针重定位**：先调 `adjustctxt`（含 ARM64 保存在 `SP - 8` 的帧指针特例）、`adjustdefers` 与 `adjustpanics`，切换 `gp.stack`、`gp.stackguard0`、`gp.sched.sp` 与 `gp.stktopsp`；再经 `unwinder` 逐帧调用 `adjustframe`：修正调用方帧指针 BP/FP（Go 1.7 起 x86-64 默认维护 [[6]](https://go.dev/doc/go1.7)），取局部变量/参数位图及 `stackObjectRecord`，在 `adjustpointers` 中仅对位图为 1 且落在 `[old.lo, old.hi)` 的指针加 `delta`（低于 `sghi` 的帧改用 `atomic.Casp1` 避开通道并发竞争）。
4. **释放旧栈与机密擦除**：Go 1.26 在 `GOEXPERIMENT=runtimesecret` 且 `gp.secret > 0` 时先 `memclrNoHeapPointers` 清零旧栈并擦除寄存器，随后 `stackfree(old)` 释放旧栈。

![Gcopystack 与 Gscan 隔离复制与扫描](assets/19-stack-management/fig-05.svg)

整个搬迁靠 `g.atomicstatus` 与并发 GC 互斥：扩栈期处于 `_Gcopystack`，GC 的 `casGToScan` 会自旋等待；反之 GC 持 `_Gscan` 扫描期间协程已暂停，不会并发扩栈，确保任意时刻仅单一执行体操作栈内存 [[19]](https://github.com/golang/go/blob/master/src/runtime/mgcmark.go)。

### 2.3 算例：递归深度 100 vs 100,000 的栈增长与单次复制成本

按 Go 1.26 的 `newstack` 精确触发条件（`size - used < frame_bytes + 928`，起始 2 KiB）用 `calc/19.py` 模拟单帧 `F = 64 B`（常见含返回地址、保存 BP 与若干局部变量的 64 位函数）与 `F = 128 B` 的递归调用：

| 递归深度 $`D`$ | 单帧大小 $`F`$ | 最终活栈字节 | 最终分配栈尺寸 | 触发拷贝次数 | 累计拷贝字节 | 均摊拷贝比（累计/活栈） | 终态栈利用率 |
|---|---|---|---|---|---|---|---|
| 100 | 64 B | 6,400 B（6.25 KiB） | 8 KiB（8,192 B） | 2 次 | 4,224 B | 0.66× | 78.1% |
| 1,000 | 64 B | 64,000 B（62.50 KiB） | 64 KiB（65,536 B） | 5 次 | 58,688 B | 0.92× | 97.7% |
| 10,000 | 64 B | 640,000 B（625.00 KiB） | 1 MiB（1,048,576 B） | 9 次 | 1,037,888 B | 1.62× | 61.0% |
| 100,000 | 64 B | 6,400,000 B（6,250.00 KiB） | 8 MiB（8,388,608 B） | 12 次 | 8,375,040 B | 1.31× | 76.3% |
| 100 | 128 B | 12,800 B（12.50 KiB） | 16 KiB（16,384 B） | 3 次 | 11,264 B | 0.88× | 78.1% |
| 100,000 | 128 B | 12,800,000 B（12,500.00 KiB） | 16 MiB（16,777,216 B） | 13 次 | 16,761,856 B | 1.31× | 76.3% |

从上表可以直接读出乘法扩容的几何特性：深度从 100 放大 1,000 倍到 100,000，拷贝次数仅从 2 次增至 12 次，均摊拷贝比始终被几何级数 $`\sum_{k=0}^{n-1} 2^k < 2^n`$ 锁在 2.0× 以内（100,000 层时恰好 1.31×）。

然而「均摊拷贝字节低」并不等于「单次复制便宜」。以单帧 64 B、每帧含 3 个活跃指针的典型 Go 调用栈为例，按 `copystack` 四项成本（每 P 缓存 25 ns / 大栈锁池 300–1,500 ns、`memmove` 按 L1/L2 0.05 ns/B、L3 0.08 ns/B、DRAM 0.12 ns/B、逐帧 `unwinder + getStackMap` 约 18 ns/帧叠加每指针 2 ns、固定切态 60 ns）经 `calc/19.py` 拆解单次 `copystack` 耗时（以下为解析算例模型，用于量化各阶段占比）：

| 扩容跃迁 | 搬迁活栈字节 | 活栈帧数 | 分配与释放 | `memmove` 耗时（占比） | 逐帧指针调整（占比） | 单次总耗时 |
|---|---|---|---|---|---|---|
| `2 KiB → 4 KiB` | 1,120 B | 17 帧 | 25 ns | 56 ns（10.2%） | 408 ns（74.3%） | 0.55 µs |
| `4 KiB → 8 KiB` | 3,168 B | 49 帧 | 25 ns | 158 ns（11.2%） | 1,176 ns（82.9%） | 1.42 µs |
| `8 KiB → 16 KiB` | 7,264 B | 113 帧 | 25 ns | 363 ns（11.5%） | 2,712 ns（85.8%） | 3.16 µs |
| `16 KiB → 32 KiB` | 15,456 B | 241 帧 | 300 ns | 773 ns（11.2%） | 5,784 ns（83.6%） | 6.92 µs |
| `128 KiB → 256 KiB` | 130,144 B | 2,033 帧 | 300 ns | 10,412 ns（17.5%） | 48,792 ns（81.9%） | 59.56 µs |
| `4 MiB → 8 MiB` | 4,193,376 B | 65,521 帧 | 1,500 ns | 503,205 ns（24.2%） | 1,572,504 ns（75.7%） | 2,077.27 µs |

表中揭示了线上高频扩栈最反直觉的根因：在 `2 KiB → 32 KiB` 区间，连续 4 步扩栈累计耗费约 12.05 µs，其中真正搬动字节的 `memmove` 只占 10.2%–11.5%，高达 74.3%–85.8% 的 CPU 耗在了 `unwinder` 栈回溯、查 `pclntab` 栈图与 `adjustpointers` 位图扫描上；即便到了 `4 MiB → 8 MiB` 的巨栈搬迁，2.08 ms（2,077.27 µs）的单次停顿里指针调整仍占去 75.7%。这与 CockroachDB 在 `golang/go#18138` 中的实测结论完全吻合：如果一条每秒执行十万次的短命请求协程每次都从 2 KiB 爬升到 32 KiB，指针重定位会迅速爬上火焰图榜首 [[25]](https://github.com/golang/go/issues/18138)。

---

## 第 3 章 · 栈分配池、并发收缩与自适应初始栈

连续栈的另一半机制围绕三个问题展开：如何低锁分配与回收栈内存、何时安全缩容，以及新建协程该从多大起步。

### 3.1 小栈四阶缓存、大栈自由表与 GC 延期归还

Go 1.4 起将栈分配从 `mallocgc` 剥离，在 `runtime/stack.go` 与 `runtime/malloc.go` 构建了按 32 KiB 分界的两级栈分配器 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)：

- **小栈快路径（`< 32 KiB`）**：64 位 Linux/Darwin 上 `_NumStackOrders = 4`、`_StackCacheSize = 32 KiB`，对应 4 个固定阶数（order 0..3 = 2 / 4 / 8 / 16 KiB）。每个 P 在本地 `mcache.stackcache[4]` 维护无锁单链表；缺页时 `stackcacherefill` 加锁向全局 `stackpool[order]` 拉取一半（16 KiB），满 32 KiB 时 `stackcacherelease` 吐回一半防跨 P 抖动；全局池空则调 `mheap_.allocManual` 申请 32 KiB（4 页）手工 span（`mSpanManual`）切分挂链。
- **大栈路径（`>= 32 KiB`）**：绕过每 P 缓存，按 `stacklog2(npage)` 先查全局自由表 `stackLarge.free`，未命中再向 `mheap_.allocManual` 申请连续页。

![小栈走每 P 缓存，大栈落 mheap 并交 GC 缩容](assets/19-stack-management/fig-07.svg)

`stackfree` 还埋了一道 GC 竞态防线：只要释放发生在并发标记期（`gcphase != _GCoff`），即便 `stackpool` 的某块 span 已全空或刚释放一块 4 MiB 大栈，也绝不立刻归还 `mheap`，而是暂留自由表 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)。原因在于并发标记可能刚读过某个通道 `sudog` 尚未标黑 `sudog.elem`，若旧栈立刻被复用为堆 span，标记器会把旧栈指针当成无效堆地址崩溃；待切回 `_GCoff` 后再由 `freeStackSpans()` 批量归还 `mheap`（见 [GS-16](./16-memory-allocator.md)）。

### 3.2 GC 扫描期缩栈、`isShrinkStackSafe` 与 1/4 滞回防抖

连续栈只在 GC 并发扫描入口 `runtime/mgcmark.go:scanstack()` 尝试收缩：Go 1.7 把 `shrinkstack` 从 STW2 迁入并发期（Twitch 150 万协程聊天服务的数十毫秒 STW2 停顿由此大幅缩短，完整复盘见 [GS-17](./17-gc-mark-barrier.md)） [[6]](https://go.dev/doc/go1.7)；Go 1.8 又借混合写屏障取消 STW2 栈重扫，使每条栈每轮 GC 仅扫描一次（STW 压至通常低于 0.1 ms） [[7]](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)[[8]](https://go.dev/doc/go1.8)。

并非所有暂停协程都允许当场缩栈。`isShrinkStackSafe(gp)` 排除四类状态——处于系统调用（`gp.syscallsp != 0`）、停在 Go 1.14 信号异步安全点（`gp.asyncSafePoint`，缺精确指针图 [[9]](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)[[10]](https://go.dev/doc/go1.14)）、正处于通道停泊窗口（`gp.parkingOnChan`）以及响应 `suspendG` 挂起——任一命中就置 `gp.preemptShrink = true`，推迟至下个同步安全点进 `newstack` 补缩 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)[[19]](https://github.com/golang/go/blob/master/src/runtime/mgcmark.go)。异步安全点与栈回溯的耦合也曾暴露过真实编译器缺陷：Cloudflare Magic Transit 与 Datadog 在 Go 1.23.6 / 1.24.1 `linux/arm64` 上遇到大栈帧序尾 `ADD` 拆指令被异步抢占击中导致 `(*unwinder).next` 段错误（`golang/go#73259`，修复于 Go 1.23.12 / 1.24.6 / 1.25.0，完整复盘见 [GS-02](./02-call-convention.md) 与 [GS-08](./08-defer-panic-recover.md)） [[28]](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)[[29]](https://github.com/golang/go/issues/73259)。

通过安全检查且未设 `GODEBUG=gcshrinkstackoff=1` 时，`shrinkstack(gp)` 执行两条算术判定：

```go
// runtime/stack.go (Go 1.26, 精简核心判定)
oldsize := gp.stack.hi - gp.stack.lo
newsize := oldsize / 2
if newsize < fixedStack { // 不低于 2 KiB（Windows 为 8 KiB）
    return
}
if used := gp.stack.hi - gp.sched.sp + stackNosplit; used >= oldsize/4 {
    return // 总占用（含 800 B NOSPLIT 预留）达到或超过 1/4 则保持原尺寸
}
copystack(gp, newsize)
```

$$
\text{newsize} = \frac{\text{oldsize}}{2} \ge \text{fixedStack}\ (2{,}048\text{ B}), \qquad (\text{hi} - \text{sp}) + \text{stackNosplit}\ (800\text{ B}) < \frac{\text{oldsize}}{4}
$$

![低于 25% 利用率才减半，防抖不破 2 KiB](assets/19-stack-management/fig-06.svg)

这条 1/4 门槛提供滞回防抖：缩后利用率严格低于 50%，至少留出一半空间防震荡。由 `calc/19.py` 算得各档缩容门槛与衰减节拍：

| 当前栈尺寸 | 1/4 阈值（含 800 B 保底） | 触发缩栈的活栈上限（`hi - sp`） | 缩后最大利用率 | 连续缩回 2 KiB 所需 GC 轮数 |
|---|---|---|---|---|
| 4 KiB（4,096 B） | 1,024 B | 223 B | 50.0% | 1 轮 |
| 8 KiB（8,192 B） | 2,048 B | 1,247 B | 50.0% | 2 轮 |
| 16 KiB（16,384 B） | 4,096 B | 3,295 B | 50.0% | 3 轮 |
| 32 KiB（32,768 B） | 8,192 B | 7,391 B | 50.0% | 4 轮 |
| 64 KiB（65,536 B） | 16,384 B | 15,583 B | 50.0% | 5 轮 |
| 1 MiB（1,048,576 B） | 262,144 B | 261,343 B | 50.0% | 9 轮 |
| 8 MiB（8,388,608 B） | 2,097,152 B | 2,096,351 B | 50.0% | 12 轮 |

上表解开两个常见现象：4 KiB 栈扣掉 800 B 后仅剩 223 B 活栈门槛（约 3–4 个函数帧），多数 `select` 或网络等待协程会长期停在 4 KiB；每轮 GC 至多折半一次，峰值 8 MiB 的空闲协程需连续 12 轮 GC（若只靠 2 分钟 `forcegcperiod` 触发，最长约 24 分钟）才完全缩回 2 KiB。

### 3.3 Go 1.19 自适应初始栈与双峰分布陷阱

为避免栈深 16–32 KiB 的 RPC 服务每条新协程连扩 4 步，Keith Randall 于 2021 年设计并在 Go 1.19 默认落地自适应初始栈（`GODEBUG=adaptivestackstart=0` 可关） [[11]](https://docs.google.com/document/d/1YDlGIdVTPnmUiTAavlZxBI1d9pwGQgZT7IKFKlIXohQ/edit)[[13]](https://go.dev/doc/go1.19)：每轮 `scanstack` 累加各 P 的真实活栈字节 `p.scannedStackSize` 与数量 `p.scannedStacks` [[19]](https://github.com/golang/go/blob/master/src/runtime/mgcmark.go)，标记结束由 `gcComputeStartingStackSize()` 算出全局均值加 928 B 警戒区并向上取 2 的幂写入 `startingStackSize`；协程空闲链表 `gfput`/`gfget` 仅复用匹配当前 `startingStackSize` 的栈 [[20]](https://github.com/golang/go/blob/master/src/runtime/proc.go)。

全局单一均值在均匀负载下至多带来 2× 空间冗余，但在双峰分布下会明显退化（`calc/19.py` 复算）：

| 负载类型 | 协程活栈构成 | 扫描均值 | 均值 + 928 B 警戒区 | Go 1.19+ `startingStackSize` | 重请求协程仍需扩栈次数 |
|---|---|---|---|---|---|
| 均匀小协程 | 100% @ 1.0 KiB | 1,024.0 B | 1,952 B | 2 KiB | 0 次 |
| 均匀中协程 | 100% @ 10.0 KiB | 10,240.0 B | 11,168 B | 16 KiB | 0 次 |
| 双峰微服务 A | 90% 闲置 1.0 KiB + 10% 请求 20.0 KiB | 2,969.6 B | 3,897 B | 4 KiB | 3 次（`4→8→16→32 KiB`） |
| 双峰微服务 B | 95% 闲置 0.8 KiB + 5% 请求 24.0 KiB | 2,006.9 B | 2,934 B | 4 KiB | 3 次（`4→8→16→32 KiB`） |

大量长驻心跳、监控、连接保活协程把均值压在 2–4 KiB，令短命重请求协程仍反复执行 3 次 `copystack`。Go 1.26 进一步放宽切片底层数组栈上分配 [[14]](https://go.dev/doc/go1.26)，在降低堆 GC 压力的同时也可能略微拉长单帧，双峰微服务升级后宜复测 `copystack` 占比。

---

## 第 4 章 · 四类特殊栈的边界：`g0`、`gsignal`、cgo 线程栈与栈保护

用户 goroutine 的栈可自由搬迁与扩缩，但运行时内部还有三类固定不动的特殊栈；绝大多数无法 `recover()` 的栈崩溃都发生在越过这几条硬边界的瞬间。

### 4.1 调度系统栈 `m.g0`：`systemstack` 切换与 `badmorestackg0`

每条 OS 线程（`m`）绑定专用系统协程 `m.g0`，负责调度 `schedule`、`stackalloc`、`newstack`、`scanstack` 与清扫等运行时代码 [[20]](https://github.com/golang/go/blob/master/src/runtime/proc.go)。不直接在用户栈跑这些函数是为了打破递归死锁（`stackalloc` 断言 `getg() == getg().m.g0`）并免去 GC 扫描。在 `allocm()` 中：纯 Go Linux 调用 `malg(16384 * sys.StackGuardMultiplier)` 分配固定 16 KiB（`-race` 下 32 KiB）；启用 cgo、Darwin、Solaris 或 Windows 时调用 `malg(-1)` 直接复用 `pthread_create` 或内核创建的 OS 线程栈（Linux 默认 8 MiB，macOS 副线程 512 KiB）。

用户协程经 `runtime.systemstack(fn)` 切到 `m.g0` 执行并在返回时切回 [[18]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)。为防止普通用户协程误入 `//go:systemstack` 函数，运行时将所有用户 G 的 `g.stackguard1` 置为全 1（`~0`），仅在 `g0` 与 `gsignal` 上置为 `stack.lo + stackGuard` [[17]](https://github.com/golang/go/blob/master/src/runtime/runtime2.go)；误调时序言失配落入 `morestackc` 直接报错退出。若 `m.g0` 自身耗尽或栈界错乱触及 `morestack`，汇编入口立转 `badmorestackg0` 打印 `fatal: morestack on g0` 并 `abort`。

### 4.2 独立信号栈 `m.gsignal` 与 `sigaltstack`

Unix 异步信号（`SIGURG` 异步抢占、`SIGPROF` 采样、`SIGSEGV`）若直接压入仅剩几百字节余量的 2 KiB 用户栈会瞬间压穿。Linux 运行时在 `os_linux.go` 为每条 M 调用 `malg(32 * 1024)` 分配固定 32 KiB 信号协程 `m.gsignal`，经 `sigaltstack` 注册为备选信号栈 [[21]](https://github.com/golang/go/blob/master/src/runtime/signal_unix.go)。`m.gsignal` 禁止扩栈（落入 `morestack` 报 `fatal: morestack on gsignal`）与堆分配；若 cgo 链接的 C/C++ 库篡改或禁用了 `sigaltstack`，信号抵达时 `adjustSignalStack` 检测失败即抛出 `fatal error: non-Go code disabled sigaltstack`。

### 4.3 cgo 的 OS 线程栈切换与四类栈对照

C 编译器不生成 Go 序言也不提供精确指针图，因此每次 Go 调 C 均经 `runtime/cgocall.go:cgocall()`：先 `entersyscall()` 释放 P 并通知异步抢占，再由汇编 `asmcgocall` 将栈切换到当前线程的 `m.g0` / OS pthread 栈按平台 C ABI 执行，返回后切回用户栈并 `exitsyscall()` [[22]](https://github.com/golang/go/blob/master/src/runtime/cgocall.go)。

![四类栈分工明确：仅用户栈可搬迁扩容](assets/19-stack-management/fig-08.svg)

| 栈类别 | Linux 64 位典型尺寸 | 分配来源 | 可扩缩 / 可 GC 扫描 | `stackguard1` | 越界后果 |
|---|---|---|---|---|---|
| 用户 G 栈 | 2 KiB 起（上限 512 MiB） | `mcache` / `stackpool` / `mheap` | 是 / 是 | `~0`（禁系统栈代码） | `fatal error: stack overflow` |
| 调度栈 `m.g0` | 非 cgo 16 KiB（`-race` 32 KiB）；cgo 复用 OS 栈 | `malg` 或 `pthread_create` | 否 / 否 | `stack.lo + stackGuard` | `fatal: morestack on g0` |
| 信号栈 `m.gsignal` | 32 KiB | `malg(32 * 1024)` + `sigaltstack` | 否 / 否 | `stack.lo + stackGuard` | `fatal: morestack on gsignal` |
| cgo C 线程栈 | 典型 8 MiB（随 `ulimit -s`） | OS 内核 / `pthread` | 硬件缺页提交 / 否 | 不适用 | 触及护页直接 `SIGSEGV` |

由此风险一分为二（cgo 完整边界见 [GS-04](./04-directives-codegen.md)）：C 侧深递归或大栈数组会撞穿线程护页直发 `SIGSEGV`；若 C 侧使用 `ucontext.h` 或 `boost.context` Fiber 自切栈后再回调 Go，会令 `g0.stack` 边界与真实 `SP` 失配并触发 `fatal: morestack on g0`。

---

## 第 5 章 · 典型故障与公开事故：双峰扩栈、`g0` 栈界漂移与深递归溢栈

把连续栈的扩容算术、自适应起始值与特殊栈边界放进生产现场，公开披露的典型故障集中在三条主线上：双峰负载下的 `copystack` CPU 黑洞、cgo 回调触发 `badmorestackg0`，以及深递归溢栈与峰值后的栈内存滞留。

![按帧深与 copystack 占比定位溢栈和退化](assets/19-stack-management/fig-09.svg)

### 【公开事故】CockroachDB 与超大规模 Go 车队：2 KiB 起步与双峰分布下的 `copystack` CPU 黑洞

连续栈消灭了热分裂，却把代价转移到了「新建短命协程反复翻倍拷贝」上，并跨越十年演化出两段紧密衔接的公开案例。

第一起是 2016 年 12 月 CockroachDB 联合创始人 Peter Mattis 提交的 `golang/go#18138` [[25]](https://github.com/golang/go/issues/18138)：CockroachDB 将 gRPC 入口 `Server.Batch` 的同步调用包进新建 goroutine 后，基准测试随即回退。火焰图指向 `runtime.morestack` 与栈指针重定位——因下游大量按值传递结构体，单次请求需要 16–32 KiB 栈空间，每条新协程被迫按 `2 → 4 → 8 → 16 → 32 KiB` 连扩 4 步。团队在入口处加了一个 16 KiB 局部变量 `var buf [16 << 10]byte` 强迫新协程一步扩到 32 KiB，基准延迟立即全面回落：`KVScan1_SQL-8` 从 216 µs 降至 179 µs（降 17.12%），`KVDelete1_SQL-8` 从 479 µs 降至 429 µs（降 10.43%），`KVUpdate1_SQL-8` 从 535 µs 降至 487 µs（降 9.02%），`KVInsert1_SQL-8` 从 339 µs 降至 312 µs（降 7.89%） [[25]](https://github.com/golang/go/issues/18138)。这一报告直接推动了 Go 1.19 自适应起始栈的落地 [[11]](https://docs.google.com/document/d/1YDlGIdVTPnmUiTAavlZxBI1d9pwGQgZT7IKFKlIXohQ/edit)[[13]](https://go.dev/doc/go1.19)。

第二起揭示了 Go 1.19 全局均值策略在大型微服务车队里的失效。2023 年 6 月 `golang/go#61052` 披露了一个 15,000 核 Go 线上服务的剖析 [[26]](https://github.com/golang/go/issues/61052)：总栈内存从未超过 16 MiB，栈增长却吃掉接近 10% 集群 CPU（折合约 1,500 核）；补采起始栈指标后发现，99% 的时间里 `startingStackSize` 仍被空闲协程压在 2 KiB。团队通过内部链接禁用 `adaptivestackstart` 与 `shrinkstack` 并将初始栈调至 16 KiB 后，`copystack` CPU 下降 7%，全进程栈内存仅从 16 MiB 升至 50 MiB [[26]](https://github.com/golang/go/issues/61052)。

2026 年 3 月 `golang/go#77893` 进一步公布了覆盖约 600 个生产 Go 服务的全车队测量 [[27]](https://github.com/golang/go/issues/77893)：核加权 `runtime.newstack` 成本高达全车队 CPU 的 3.9%（对比 GC 为 7.3%），509/600 个服务超过 1%、334/600 个服务超过 3%，前 10 大服务（占 33% 车队算力）全部超过 2% 且平均达 4.3%。明细表中 Service 11 在 CPU profile 统计到的实际触发扩栈协程中，栈均值达 24.9 KB、P50 为 26.6 KB、P99 达 31.4 KB（100% ≥ 4 KB、80.7% ≥ 24 KB），而包含大量闲置小协程的全局 `startingStackSize` 依然卡在 4 KB；按服务覆写至 16 KiB 或 32 KiB 后 CPU 大幅回落，单机栈内存增量普遍低于 200 MB。截至 Go 1.26，运行时尚未提供公开的初始栈配置接口，社区仍在 `#77893` 讨论按 P75 分位数或排除长驻空闲协程改进采样 [[27]](https://github.com/golang/go/issues/77893)。

### 【公开事故】Fluent Bit 升级 Go 1.21 触发 `fatal: morestack on g0`：cgo 回调的栈界漂移

2023 年 9 月 `golang/go#62440` 记录了一起特殊栈边界回归 [[30]](https://github.com/golang/go/issues/62440)：嵌入 Go 插件的 Fluent Bit 流水线在 Go 1.20 下稳定运行，升级至 Go 1.21 后在 `linux/amd64` 启动不久即以 `fatal: morestack on g0` 崩溃。根因在于 Fluent Bit 的 C 协程库（`flb_libco`）在同一 C 线程上以 `malloc` 动态分配并切换协程栈，叠加 Go 1.21 在 `cgocallback` 缓存额外 `M` 后，新分配的协程栈 `SP` 偶发落入旧缓存栈边界内命中快路径而跳过刷新 `m.g0.stack` 上下边界，导致真实 `SP` 与 `g0.stackguard0` 错位并触发 `badmorestackg0` [[18]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)。上游在主干经 CL 584597 修复（在 `cgocallback` 中始终刷新栈边界，合入 Go 1.23），并于 2024 年 5 月分别经 CL 585337 与 CL 585935 回溯至 Go 1.21 与 Go 1.22，Fluent Bit 连续运行 3 天以上验证消除 [[30]](https://github.com/golang/go/issues/62440)。

### 【示意】深递归溢栈预警与峰值后 8 MiB 栈内存滞留算例

以下为按机制构造的示意场景，数字为算例（全部数值由 `calc/19.py` 按 Go 1.26 常量复算）：

某图遍历与规则引擎服务运行在 64 位 Linux 容器内，默认 `maxstacksize = 1,000,000,000 B`（有效最大 2 的幂栈为 512 MiB = 536,870,912 B，扣除 928 B 警戒区后可用 536,869,984 B）：

- **场景 A（递归帧大小决定溢栈悬崖）**：当规则求值函数仅占 32 B/帧时，理论上能承受 16,777,187 层递归；64 B/帧时上限减半至 8,388,593 层（70% 预警线 5,872,015 层）；128 B/帧时为 4,194,296 层；一旦开发者在递归函数内加入 1 KiB 局部结构体（1,024 B/帧），上限收窄至 524,287 层（70% 预警线 367,000 层），若是 4 KiB 局部数组（4,096 B/帧），仅 131,071 层递归就会把单协程推过 512 MiB 并直接触发不可恢复的 `fatal error: stack overflow`。
- **场景 B（十万协程起步 vs 峰值滞留）**：同一台机器维持 100,000 条空闲连接协程，2 KiB 初始栈仅占 195.3 MiB（若全部升至 8 KiB 则占 781.3 MiB，若覆写起始栈至 32 KiB 则跃升至 3,125.0 MiB ≈ 3.05 GiB）。假设其中 1,000 条长驻工作池协程在一次异常深递归（深度 100,000、64 B/帧）中各自经历 12 次拷贝涨到 8 MiB，瞬间多占 8.0 GiB 栈内存。异常请求结束后这 1,000 条协程回归空闲待命，如果服务此刻几乎没有堆分配、仅靠 2 分钟一次的 `forcegcperiod` 触发 GC，每轮 GC 只能把 8 MiB 栈折半一次，需要连续 12 轮 GC（约 24 分钟）才完全缩回 2 KiB；其间 `/memory/classes/heap/stacks:bytes` 会持续高挂，极易误导值班人员以为发生了堆内存泄漏。

---

## 第 6 章 · Runbook：线上栈溢出、扩栈热点与栈内存滞留探查清单

值班遇到 `fatal error: stack overflow`、`runtime.copystack` CPU 偏高、栈内存不回落或 `morestack on g0` 崩溃时，按以下 12 项依次排查：

- [ ] **核对 CPU profile 中扩栈函数占比**：采集 30 秒 CPU profile（`go tool pprof -top -cum 'http://127.0.0.1:6060/debug/pprof/profile?seconds=30'`），检查 `runtime.newstack` 与 `runtime.copystack` 累计占比。持续超过 2.0% 说明存在高频扩栈热点，超过 5.0% 优先推进中间件帧瘦身或协程池复用 [[26]](https://github.com/golang/go/issues/61052)[[27]](https://github.com/golang/go/issues/77893)。
- [ ] **对比 `/memory/classes/heap/stacks:bytes` 与活协程数推算单栈均值**：同时读取 `runtime/metrics` 的 `/memory/classes/heap/stacks:bytes` 与 `/sched/goroutines:goroutines`（见 [GS-20](./20-runtime-metrics-trace.md)）。若单协程平均栈容量低于 4 KiB 但 `copystack` CPU 超 2.0%，高度疑似双峰负载压低了 Go 1.19 `startingStackSize` [[24]](https://github.com/golang/go/blob/master/src/runtime/metrics/description.go)[[27]](https://github.com/golang/go/issues/77893)。
- [ ] **反汇编定位单帧超大函数（`> 1 KiB`）**：对热点调用链执行 `go tool objdump -s 'MyHandler' ./bin | head -n 40`，检查函数入口 `SUBQ $N, SP`（AMD64）或 `SUB $N, RSP`（ARM64）。中间件或热路径单帧超过 2,048 B 时，每条 2 KiB 新协程一进门就会触发扩栈，优先把大值结构体参数改为指针传参或拆分冷分支 [[25]](https://github.com/golang/go/issues/18138)。
- [ ] **核查是否误开 `GODEBUG=adaptivestackstart=0` 或 `gcshrinkstackoff=1`**：检查进程启动环境变量与 `go.mod` `godebug` 指令。非特殊压测验证后，保留两者默认值（`adaptivestackstart=1`、`gcshrinkstackoff=0`），防止禁用缩栈导致峰值后栈内存永久不释放 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)。
- [ ] **排查峰值后栈内存长时不降是缩栈节拍还是协程泄漏**：读取 `/gc/cycles/total:gc-cycles` 与 `/sched/goroutines:goroutines`。若协程数回落但栈内存未降，对比 GC 触发次数（8 MiB 回 2 KiB 需 12 轮 GC）；若协程数只增不减，拉取 `/debug/pprof/goroutine?debug=1` 或在 Go 1.26 下启用实验性 `goroutineleak` 剖析定位阻塞协程 [[14]](https://go.dev/doc/go1.26)。
- [ ] **复现并封顶深递归溢栈（`stack overflow`）**：日志出现 `runtime: goroutine stack exceeds 1000000000-byte limit` 时，避免盲目调高 `debug.SetMaxStack`（默认 1 GB 已对应 512 MiB 有效栈，强行调大只会加速整机 OOM） [[23]](https://github.com/golang/go/blob/master/src/runtime/debug/garbage.go)。先检查循环 `String()` / `MarshalJSON()` 自引用，再对外部驱动的递归解析器加硬深度上限或改为显式切片栈迭代。
- [ ] **按单帧大小设定递归深度 70% 预警线**：对解析 JSON、AST 或图遍历的递归接口，通过 `go tool objdump` 读出单帧字节 $`F`$，按 $`\lfloor 536{,}869{,}984 / F \times 0.7 \rfloor`$ 设定业务最大深度配置（例如 64 B 帧不超过 5,872,015 层，1 KiB 帧不超过 367,000 层，生产解析器通常更宜收紧至 1,000–10,000 层）。
- [ ] **排查 ARM64 偶发 `(*unwinder).next` 段错误或 `traceback did not unwind completely`**：立即执行 `go version` 核对构建版本。若处于 Go 1.23.0–1.23.11 或 Go 1.24.0–1.24.5 且运行在 `linux/arm64`，直接升级至 Go 1.23.12+、Go 1.24.6+ 或 Go 1.25+/Go 1.26 修复大帧序尾 `RSP` 拆指令缺陷 [[28]](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)[[29]](https://github.com/golang/go/issues/73259)。
- [ ] **定位 `fatal: morestack on g0` 或 `morestack on gsignal`**：以 `GOTRACEBACK=system` 抓取完整运行时栈帧，先查是否涉及 cgo 回调（Go 1.21–1.22 旧补丁版本直接升级至修复 `#62440` 后的版本 [[30]](https://github.com/golang/go/issues/62440)），再查链接的 C/C++ 库是否使用了 `ucontext`/`Fiber` 用户态切栈或深层递归耗尽 `g0` 16 KiB 系统栈。
- [ ] **排查 cgo 下的 `non-Go code disabled sigaltstack` 或原生 `SIGSEGV`**：检查第三方 C 库是否在初始化时调用了 `sigaltstack` 覆盖 Go 注册的 32 KiB `gsignal` 栈，或用 `ulimit -s` 与 `pthread_attr_setstacksize` 核对 C 线程栈是否足以容纳 C 侧大数组；相关指标见 `/memory/classes/os-stacks:bytes` [[21]](https://github.com/golang/go/blob/master/src/runtime/signal_unix.go)[[24]](https://github.com/golang/go/blob/master/src/runtime/metrics/description.go)。
- [ ] **审视 Go 1.26 升级后的栈增长变化**：Go 1.26 扩展了切片底层数组栈上分配以减少堆 GC，若升级后在特定高频创建协程的路径上观测到 `copystack` 占比上升，可用 `go build -gcflags='-m'` 对照逃逸变化或按发布说明用 `bisect` 工具定位具体触发函数 [[14]](https://go.dev/doc/go1.26)。
- [ ] **用官方基准校验本机 `copystack` 绝对耗时基线**：在测试环境运行 `go test -run=^$ -bench=BenchmarkStackCopy runtime`，对比纯标量栈（`BenchmarkStackCopy`）与含指针栈（`BenchmarkStackCopyPtr`）耗时差距，验证目标硬件与 Go 版本下指针重定位开销是否出现异常回归 [[15]](https://github.com/golang/go/blob/master/src/runtime/stack.go)。

---

## 延伸阅读

本书相邻章节：
- 函数调用约定、寄存器传参与单帧布局：[GS-02｜编译前夜｜Plan 9 汇编、调用约定与栈帧](./02-call-convention.md)
- 为什么变量留在栈上而不逃逸到堆：[GS-03｜编译前夜｜逃逸分析：为什么有的变量不上堆](./03-escape-analysis.md)
- cgo 栈切换成本、指针规则与 `unsafe` 边界：[GS-04｜编译前夜｜unsafe、cgo 与 go:generate 背后](./04-directives-codegen.md)
- 协作式 `stackPreempt` 与 Go 1.14 信号异步抢占：[GS-12｜调度同步｜抢占、sysmon 与 netpoller](./12-preemption-sysmon.md)
- 堆页分配器 `mheap`、`mspan` 与 `mcache`：[GS-16｜内存与GC｜分配器：mspan、mcache、mcentral、mheap](./16-memory-allocator.md)
- 混合写屏障取消栈重扫与 Twitch STW 演化：[GS-17｜内存与GC｜标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md)
- Green Tea GC 与分代回收取舍：[GS-18｜内存与GC｜Green Tea、分代提案与 GC 的未来](./18-gc-greentea.md)
- `runtime/metrics`、`pprof` 与 `go tool trace` 实操：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)

兄弟书稿延伸阅读：
- 线上 Go 服务运行时 GC 与调度容量建模：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- 线上内存与协程泄漏排障方法论：[SRE-Runtime · 线上泄漏与死锁剖析](https://zyaochen.github.io/sre-runtime/19-online-leak-deadlock-profiling/)
- 生产环境 Go 协程泄漏与锁饥饿演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)
- Linux 虚拟内存、缺页按需分配与 OOM 机制：[SRE-System · 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)
- 生产持续剖析与 CPU 火焰图观测：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)

---

## 参考文献

[1] Keith Randall. Contiguous stacks (2013) [https://docs.google.com/document/d/1wAaf1rYoM4S4gtnPh0zOlGzWtrZFQ5suE8qr2sD8uWQ/edit](https://docs.google.com/document/d/1wAaf1rYoM4S4gtnPh0zOlGzWtrZFQ5suE8qr2sD8uWQ/edit)

[2] The Go Authors. Go 1.2 Release Notes (2013) [https://go.dev/doc/go1.2](https://go.dev/doc/go1.2)

[3] The Go Authors. Go 1.3 Release Notes (2014) [https://go.dev/doc/go1.3](https://go.dev/doc/go1.3)

[4] The Go Authors. Go 1.4 Release Notes (2014) [https://go.dev/doc/go1.4](https://go.dev/doc/go1.4)

[5] Daniel Morsing (Cloudflare). How Stacks are Handled in Go (2014) [https://blog.cloudflare.com/how-stacks-are-handled-in-go/](https://blog.cloudflare.com/how-stacks-are-handled-in-go/)

[6] The Go Authors. Go 1.7 Release Notes (2016) [https://go.dev/doc/go1.7](https://go.dev/doc/go1.7)

[7] Austin Clements, Rick Hudson. Proposal: Eliminate STW stack re-scanning (#17503) (2016) [https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md](https://github.com/golang/proposal/blob/master/design/17503-eliminate-rescan.md)

[8] The Go Authors. Go 1.8 Release Notes (2017) [https://go.dev/doc/go1.8](https://go.dev/doc/go1.8)

[9] Austin Clements. Proposal: Non-cooperative goroutine preemption (#24543) (2019) [https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md](https://github.com/golang/proposal/blob/master/design/24543-non-cooperative-preemption.md)

[10] The Go Authors. Go 1.14 Release Notes (2020) [https://go.dev/doc/go1.14](https://go.dev/doc/go1.14)

[11] Keith Randall. Determining a good starting stack size (2021) [https://docs.google.com/document/d/1YDlGIdVTPnmUiTAavlZxBI1d9pwGQgZT7IKFKlIXohQ/edit](https://docs.google.com/document/d/1YDlGIdVTPnmUiTAavlZxBI1d9pwGQgZT7IKFKlIXohQ/edit)

[12] The Go Authors. Go 1.18 Release Notes (2022) [https://go.dev/doc/go1.18](https://go.dev/doc/go1.18)

[13] The Go Authors. Go 1.19 Release Notes (2022) [https://go.dev/doc/go1.19](https://go.dev/doc/go1.19)

[14] The Go Authors. Go 1.26 Release Notes (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[15] The Go Authors. Go Runtime Source: src/runtime/stack.go (2026) [https://github.com/golang/go/blob/master/src/runtime/stack.go](https://github.com/golang/go/blob/master/src/runtime/stack.go)

[16] The Go Authors. Go Runtime Source: src/internal/abi/stack.go (2026) [https://github.com/golang/go/blob/master/src/internal/abi/stack.go](https://github.com/golang/go/blob/master/src/internal/abi/stack.go)

[17] The Go Authors. Go Runtime Source: src/runtime/runtime2.go (2026) [https://github.com/golang/go/blob/master/src/runtime/runtime2.go](https://github.com/golang/go/blob/master/src/runtime/runtime2.go)

[18] The Go Authors. Go Runtime Source: src/runtime/asm_amd64.s (2026) [https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)

[19] The Go Authors. Go Runtime Source: src/runtime/mgcmark.go (2026) [https://github.com/golang/go/blob/master/src/runtime/mgcmark.go](https://github.com/golang/go/blob/master/src/runtime/mgcmark.go)

[20] The Go Authors. Go Runtime Source: src/runtime/proc.go (2026) [https://github.com/golang/go/blob/master/src/runtime/proc.go](https://github.com/golang/go/blob/master/src/runtime/proc.go)

[21] The Go Authors. Go Runtime Source: src/runtime/signal_unix.go (2026) [https://github.com/golang/go/blob/master/src/runtime/signal_unix.go](https://github.com/golang/go/blob/master/src/runtime/signal_unix.go)

[22] The Go Authors. Go Runtime Source: src/runtime/cgocall.go (2026) [https://github.com/golang/go/blob/master/src/runtime/cgocall.go](https://github.com/golang/go/blob/master/src/runtime/cgocall.go)

[23] The Go Authors. Go Runtime Source: src/runtime/debug/garbage.go (2026) [https://github.com/golang/go/blob/master/src/runtime/debug/garbage.go](https://github.com/golang/go/blob/master/src/runtime/debug/garbage.go)

[24] The Go Authors. Go Runtime Source: src/runtime/metrics/description.go (2026) [https://github.com/golang/go/blob/master/src/runtime/metrics/description.go](https://github.com/golang/go/blob/master/src/runtime/metrics/description.go)

[25] Peter Mattis et al. (CockroachDB / Go Issue #18138). runtime: new goroutines can spend excessive time in morestack (2016) [https://github.com/golang/go/issues/18138](https://github.com/golang/go/issues/18138)

[26] Cristian Velazquez et al. (Go Issue #61052). runtime: average stack size is not a fit for every application (2023) [https://github.com/golang/go/issues/61052](https://github.com/golang/go/issues/61052)

[27] Swaroop et al. (Go Issue #77893). runtime: better adaptive stack sizing (2026) [https://github.com/golang/go/issues/77893](https://github.com/golang/go/issues/77893)

[28] Thea Heinen (Cloudflare). How we found a bug in Go's arm64 compiler (2025) [https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)

[29] Datadog (Go Issue #73259). runtime: segfaults in runtime.(*unwinder).next (2025) [https://github.com/golang/go/issues/73259](https://github.com/golang/go/issues/73259)

[30] Go Issue #62440. runtime: "fatal: morestack on g0" on amd64 after upgrade to Go 1.21 (2023) [https://github.com/golang/go/issues/62440](https://github.com/golang/go/issues/62440)

[31] Draveness. 《Go 语言设计与实现》7.3 栈空间管理 (2020) [https://draven.co/golang/docs/part3-runtime/ch07-memory/golang-stack-management/](https://draven.co/golang/docs/part3-runtime/ch07-memory/golang-stack-management/)

[32] Changkun Ou (golang.design). 《Go 语言底层原理剖析》Go: Under the Hood (2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-18｜内存与GC｜Green Tea、分代提案与 GC 的未来](./18-gc-greentea.md) · [目录](./README.md) · 下一篇：[GS-20｜工具链与演进｜runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md)
