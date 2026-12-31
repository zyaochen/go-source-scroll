# GS-00｜索引｜Go 源码长卷：地图、篇目与阅读路径

> **一句话**：Go 在 1.0 只承诺「简单的并发 + 快的编译」，十六年里真正变化的是它如何把 goroutine、channel、map、GC 这些抽象一步步改写成好用的运行时——本卷从两本公开源码解读书出发，按「机制 → 源码 → 演进」三步把 Go 从 1.0 到 1.26 的关键转折点串成长卷。
>
> 🎯 **这套文档解决什么问题**：读一个语法特性就知道它在 runtime 里对应哪段代码、是哪个版本改的、为什么改；遇到「为什么这个 map 这么慢」「为什么这次升级 GC 停顿反而变长」「该不该开 Green Tea」能查到对应公式、对应 issue、对应复盘。
>
> 使用方式：值班排障先看 Runbook 章节；升级版本前翻对应演进章节；学机制按五阶段顺序读。文中公开资料核对于 2026 年 12 月，Go 源码基线 1.26.1。

![Go 长卷五阶段：从编译前夜到工具链与演进](assets/00-index/fig-01.svg)

## 一、读者画像与你怎么读

读者是写过半年以上 Go、排过生产性能或内存问题的后端工程师。Go 内部的「黑盒」——为什么 context 那么好写却还要学 errgroup、为什么我们 map 这么慢、为什么 GC 停顿和 GOMAXPROCS 相关、为什么 race detector 慢 4–8 倍——本卷不假装它们不存在，而是把每一条都拆到 `runtime/` 里的具体字段、具体行号、具体 issue 编号。

| 你想做的事 | 看哪几篇 |
|---|---|
| 排一个生产性能事故 | GS-20（拿到 metrics/pprof/trace）+ 对应机制篇内的【公开事故】与 Runbook 小节 |
| 升级 Go 版本前的回归评估 | 对应演进篇（GC → GS-17/18；调度 → GS-11/12；模块 → GS-21；testing → GS-22） |
| 看懂 map 的工作原理 | GS-06 → GS-14（sync.Map 并发）→ GS-09（for-range 随机） |
| 写一篇内部技术分享 | GS-17（GC 演化主线）+ GS-18（Green Tea 未来）→ 拿演进链图直接当 slide |
| 写一本自己的源码读笔 | 所有篇都在 Runbook 给了 `go build -gcflags='-m'` / `go tool trace` / `dlv` 的复现路径 |

## 二、五阶段篇目

### 编译前夜：从 `.go` 文件到运行时调用约定

| 篇 | 主要问题 |
|---|---|
| [GS-01 · 从 .go 文件到 SSA](./01-compile-frontend.md) | 编译器前端怎么读我的代码？SSA 是怎么引进去的？ |
| [GS-02 · Plan 9 汇编、调用约定与栈帧](./02-call-convention.md) | 为什么 Go 的 asm 看起来像外星文字？ABI0 / ABIInternal 区别？ |
| [GS-03 · 逃逸分析](./03-escape-analysis.md) | 为什么有的变量不上堆？`-gcflags='-m'` 怎么读？ |
| [GS-04 · unsafe、cgo 与 go:generate 背后](./04-directives-codegen.md) | 什么时候用 unsafe 是合法的？cgo 单次调用真实开销是多少？ |

### 语言机制：语法糖背后的运行时长相

| 篇 | 主要问题 |
|---|---|
| [GS-05 · 数组、切片与字符串的内存长相](./05-array-slice-string.md) | slice 是值还是引用？append 到底发生什么？ |
| [GS-06 · Map：从拉链桶到 Swiss Table](./06-map-swisstable.md) | 为什么 Go 1.24 map 突然变快？Swiss Table 的 SIMD 探测怎么工作？ |
| [GS-07 · interface 与 reflect 的代价](./07-interface-reflect.md) | 反射为什么慢？itab 缓存怎么命中？ |
| [GS-08 · defer、panic、recover](./08-defer-panic-recover.md) | defer 在 1.13 之前为什么慢？Go 1.24 `runtime.AddCleanup` 怎么用？ |
| [GS-09 · for-range、select 与 make/new](./09-for-range-select.md) | for-range 1.22 改了什么？select 是怎么挑 case 的？ |
| [GS-10 · 函数值、闭包与方法集](./10-function-closure.md) | 闭包为什么慢？方法值 vs 方法表达式的边界？ |

### 调度与同步：goroutine、channel、锁的真实物理

| 篇 | 主要问题 |
|---|---|
| [GS-11 · GMP：goroutine 是怎么被安排上的](./11-gmp-scheduler.md) | GOMAXPROCS 到底是什么？容器里 GOMAXPROCS 该设多少？ |
| [GS-12 · 抢占、sysmon 与 netpoller](./12-preemption-sysmon.md) | 为什么我的 goroutine 不让出 CPU？epoll 是怎么和 scheduler 联动的？ |
| [GS-13 · channel：从 hchan 到无锁化](./13-channel.md) | 有缓冲 vs 无缓冲差多少？为什么 select on shared channel 慢？ |
| [GS-14 · Mutex、WaitGroup、atomic、Pool](./14-sync-primitives.md) | sync.Pool 为什么会被 GC 清空？Mutex 饥饿模式在 1.14 怎么修的？ |
| [GS-15 · timer、context 与取消传播](./15-timer-context.md) | context.WithCancel 不 cancel 会漏多少 goroutine？Go 1.23 timer 重构影响？ |

### 内存与 GC：分配器、写屏障、栈与未来的 GC

| 篇 | 主要问题 |
|---|---|
| [GS-16 · 分配器：mspan、mcache、mcentral、mheap](./16-memory-allocator.md) | TCMalloc 怎么搬过来的？为什么小对象分配便宜？ |
| [GS-17 · 标记、写屏障与 STW 的演化](./17-gc-mark-barrier.md) | Go 1.5 GC 是怎么并发的？混合写屏障在 1.8 干嘛了？ |
| [GS-18 · Green Tea、分代提案与 GC 的未来](./18-gc-greentea.md) | Green Tea GC 是什么？要不要打开？Go 1.26 默认了？ |
| [GS-19 · 栈的增长、收缩与复制](./19-stack-management.md) | 分段栈 vs 连续栈？goroutine 初始 8KB 从哪儿来？ |

### 工具链与演进：观测、模块、测试的现代化路径

| 篇 | 主要问题 |
|---|---|
| [GS-20 · runtime/metrics、pprof、go tool trace](./20-runtime-metrics-trace.md) | 怎么定位一个新出现的 P99 毛刺？STW 还是 sched latency？ |
| [GS-21 · go modules、MVS 与供应链演进](./21-go-modules-mvs.md) | 模块镜像被劫持过吗？GOPROXY 是怎么防的？MVS 怎么选版本？ |
| [GS-22 · race detector、perf 与 testing 的内部](./22-race-perf-testing.md) | race detector 凭什么报？TSan 在 Go 怎么落地？synctest 是什么？ |

## 三、本卷的两本公开底书

本卷并非原创研究，而是站在两本公开源码解读书的肩膀上做版本对齐 + 二次校验：

- draveness《Go 语言设计与实现》<https://draven.co/golang/>（2020 年停更，对应 Go 1.14 前后）：33 章，偏「语言机制的源码实现」
- golang.design 系列《Go 语言底层原理剖析》<https://golang.design/under-the-hood/>（持续更新到 Go 1.26）：150 篇，21 章，偏「运行时深层 + 演进史 + 工具链 + 前沿」

本卷的贡献是用 Go 1.26.1 的源码与 release note 重新核对每一篇里的每一个版本号与默认值，把两本书里被时间反超的部分（Swiss Table、Green Tea、泛型副作用、模块攻防、Go 1.20+ 的 PGO 与逃逸改造）按一手来源往下续写，并以 [sketch-figure](https://github.com/zyaochen/skills) 的手绘风格取代原先两本书的规整配图。

## 四、公开事故全库

本卷收录了 78 起工程界真实发生的 Go 事故，覆盖 Cloudflare、Datadog、Kubernetes、Twitch、Let's Encrypt、Allegro、gRPC、CockroachDB、Cilium、Tailscale、Prometheus、Discord 等一线团队复盘，全部在对应章节内呈现并附原文复盘链接。

## 五、工具与环境

- 本卷在仓库 `probes/` 提供 6 条单命令机制探针，可直接用本机 `go` 观察逃逸分析、边界检查消除、GC 追踪与数据竞争；正文示意算例参数与算式已在对应章节给出。
- 微基准实测环境统一标注在每篇第 4/6 章（多为 Go 1.26.1，`darwin/arm64`，Apple M4 Pro）。
- 手绘图由 [sketch-figure](https://github.com/zyaochen/skills) 引擎确定性生成，spec 在 `figures/<slug>/` 目录。
- 排版 / 门禁命令：`python3 tools/check_book.py --all`、`python3 tools/build_figures.py --check`。

## 六、鸣谢与版权

- 内容主体基于两本公开书的叙事框架重构，但正文的每一个版本号、每一个数字、每一个 issue 链接都按 go.dev / golang/go / 当事公司官方博客一手来源核对。
- 代码与文档采用 MIT License 发布。
- 如果你发现任何事实性错误（版本号、数字、issue 归属），请开 Issue 或 PR 到 [zyaochen/go-source-scroll](https://github.com/zyaochen/go-source-scroll)。

---

下一篇：[GS-01｜编译前夜｜从 .go 文件到 SSA：编译器前端怎么读你的代码](./01-compile-frontend.md)
