# GS-02｜编译前夜｜Plan 9 汇编、调用约定与栈帧

> **一句话**：Go 从 Plan 9 继承了半抽象汇编与纯栈式调用约定（`ABI0`），换来多返回值、动态栈复制与精确 GC 扫描的极简实现；从 Go 1.17 到 Go 1.22，它自研不兼容 C 平台的寄存器内部约定（`ABIInternal`），用 9–16 个整数寄存器换回 5%–10%+ 性能与 2% 体积缩减，同时把帧指针、`X15` 零值、`R14` 协程指针与 `cgo` 的 `g0` 系统栈切分成了高危底层边界。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务升级 Go 1.17 以上后，`bpftrace` 或 eBPF uprobe 挂载 Go 函数读取参数不再报错，却持续打印无意义的垃圾数字；
> - `arm64` 生产节点开启执行追踪器或高并发运行期间，进程偶发 `SIGSEGV` 在 `runtime.fpTracebackPCs` 或报 `traceback did not unwind completely`；
> - 为热路径手写几行 Plan 9 汇编后，基准测试反而比纯 Go 慢数倍，或 `reflect.ValueOf(fn).Pointer()` 返回的 PC 不再等于汇编本体；
> - 使用 Delve / IDE 调试（注入 `-gcflags="all=-N -l"`）或开 `-race` 构建时，链接阶段报 `nosplit stack over 792 byte limit` 中断。
>
> 使用方式：第 1 章拆解 Plan 9 半抽象汇编、`FP`/`SP`/`SB`/`PC` 伪寄存器与跨字长 `FP` 偏移算术；第 2 章剖析 `ABI0` 与 `ABIInternal` 分配算法、`kubelet` 92.1% 实证与 `amd64`/`arm64` 栈帧布局；第 3 章以 Go 1.16 vs Go 1.26.1 反汇编对比 `Add`、46 B `ABIWRAPPER` 与三级栈增长序言；第 4 章论证拒绝 System V C ABI 的原因、`cgo` 切 `g0` 栈与汇编边界；第 5 章复盘 Cloudflare、Datadog、Apache Arrow Go、`X15` 泄漏、`NOSPLIT` 溢出与 `bpftrace` 错位案例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Go 汇编操作半抽象指令集与四个伪寄存器**：`cmd/asm` 源自 Rob Pike 的 Plan 9 汇编器，采用源在左、目标在右顺序 [[1]](https://9p.io/sys/doc/asm.html)[[2]](https://go.dev/doc/asm)[[3]](https://pkg.go.dev/cmd/asm)。`FP`（参数/返回值基址）、`SP`（带符号前缀为伪局部栈顶、无前缀为硬件栈顶）、`SB`（全局静态基址）与 `PC`（按指令条数计数的虚拟计数器）在编译期屏蔽架构差异 [[2]](https://go.dev/doc/asm)。
- **Go 1.17–1.22 靠自研 `ABIInternal` 完成寄存器化，覆盖 92.1% 以上函数调用**：借 Proposal #27539 拆出稳定 `ABI0` 与不稳定 `ABIInternal` [[5]](https://github.com/golang/proposal/blob/master/design/27539-internal-abi.md)，Proposal #40724 于 Go 1.17 在 `amd64` 启用 9 整数（`RAX`–`R11`）+ 15 浮点（`X0`–`X14`）传参，性能升约 5%、体积缩约 2% [[6]](https://github.com/golang/proposal/blob/master/design/40724-register-calling.md)[[9]](https://go.dev/doc/go1.17)；Go 1.18 扩至 `arm64`（16 整数 + 16 浮点）与 `ppc64`/`ppc64le` 提速 10%+ [[10]](https://go.dev/doc/go1.18)，Go 1.19 覆及 `riscv64` 提速 10%+ [[11]](https://go.dev/doc/go1.19)，Go 1.22 覆及 `loong64` [[13]](https://go.dev/doc/go1.22)。Kubernetes `v1.18.8` `cmd/kubelet` 统计显示，9 整数寄存器让完全免栈参函数占比从 `ABI0` 的 6.3% 跃升至 92.1%（`arm64` 达 94.9%） [[7]](https://github.com/golang/go/blob/master/src/cmd/compile/abi-internal.md)。
- **短函数直调 `ABIInternal` 仅 4 B 且零访存，跨 `ABI0` 包装器膨胀至 46 B**：Go 1.26.1（`linux/amd64`）实测，`func Add(a, b int) int` 编译为 2 条指令 4 B（`ADDQ BX, AX; RET`），省去 Go 1.16 `ABI0` 全部 3 次栈访存；调同名 Plan 9 `ABI0` 汇编时，编译器自动生成 46 B `ABIWRAPPER`（`CallAsm` 达 81 B，比直调 `Calc` 的 56 B 多 44.6%），先刷参数回栈，返回后还需 `XORPS X15, X15` 与 `MOVQ (TLS), R14` 还原不变量 [[7]](https://github.com/golang/go/blob/master/src/cmd/compile/abi-internal.md)[[9]](https://go.dev/doc/go1.17)。
- **函数序言按 128 B 与 4,096 B 分三级检查栈界并承载协作抢占**：非 `NOSPLIT` 函数入口比对 `SP` 与 `16(R14)`（`g.stackguard0`），≤ 128 B（`StackSmall`）直比，129–4,096 B 用 `LEAQ -(frame-128)(SP), R12`，> 4,096 B（`StackBig`）加 `SUBQ` + `JCS` 防回绕 [[17]](https://github.com/golang/go/blob/master/src/internal/abi/stack.go)[[19]](https://github.com/golang/go/blob/master/src/cmd/internal/obj/x86/obj6.go)。Linux/Darwin 上 2 KiB 初始栈扣除 `StackNosplitBase`（800 B）与 `StackSmall`（128 B）后守卫区 928 B、可用净空 1,120 B；`NOSPLIT` 静态链受 800 B（扣 8 B 返回 PC 报 792 B）封顶 [[18]](https://github.com/golang/go/blob/master/src/runtime/stack.go)[[29]](https://github.com/golang/go/issues/69813)。
- **`ABIInternal` 与 C ABI 四重冲突，帧指针与固定寄存器竞态频发线上崩溃**：System V AMD64 要求 16 B 栈对齐、允许 `-128(RSP)` 红区、仅给 2 整数返回寄存器与 6 个 callee-save 寄存器 [[22]](https://gitlab.com/x86-psABIs/x86-64-ABI/-/raw/master/x86-64-ABI/low-level-sys-info.tex)；`cgo` 经 `entersyscall` 与 `asmcgocall` 切至 `m.g0` 线程栈并保存相对栈深 [[20]](https://github.com/golang/go/blob/master/src/runtime/cgocall.go)[[21]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)。2023–2026 年间，Datadog 遭遇 `arm64` 尾声帧指针 UAF（`#63830`） [[24]](https://nsrip.com/posts/oneinstruction.html)[[25]](https://github.com/golang/go/issues/63830)，Apache Arrow Go 因 NEON 汇编覆写 `-8(RSP)` 致崩溃（PR `#170`） [[26]](https://nsrip.com/posts/clobberfp.html)[[27]](https://github.com/apache/arrow-go/pull/170)，Cloudflare 查出 `arm64` 大帧尾声双 `ADD` 竞态 [[23]](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)，Go 运行时亦在 `#78934` 踩中绕过包装器漏清 `X15` [[28]](https://github.com/golang/go/issues/78934)。

沿着本书「结构、时序、成本、演进」四个维度，本篇承接 [GS-01](./01-compile-frontend.md) 的 SSA 降级末端，落脚到机器指令与调用边界层：结构维度剖析四伪寄存器、`amd64`/`arm64` 寄存器池与帧布局；时序维度追踪序言检查、`morestack`、`ABIWRAPPER` 与 `asmcgocall` 切栈；成本维度量化 `kubelet` 覆盖率、16 B spill 代价、`ABI0` 包装开销与跨字长 `FP` 偏移；演进维度串起 Go 1.0 到 Go 1.26 从 `ABI0`、`ABIInternal` 到 `cgo` 降耗 30% 与 `simd/archsimd`（早期框架可对照两本公开源码解读书——截至 Go 1.14 的《Go 语言设计与实现》 [[31]](https://draven.co/golang/) 与持续更新至 Go 1.26 的《Go 语言底层原理剖析》 [[32]](https://golang.design/under-the-hood/)，本篇常数与反汇编均核实自 Go 1.26.1 官方实现）。逃逸分析见 [GS-03](./03-escape-analysis.md)，`cgo` 规则见 [GS-04](./04-directives-codegen.md)，异步抢占见 [GS-12](./12-preemption-sysmon.md)，连续栈复制与收缩见 [GS-19](./19-stack-management.md)。

![Go 调用约定由栈式 ABI0 切入寄存器化](assets/02-call-convention/fig-01.svg)

| 章节 | 回答的线上与工程问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 读 `compile -S` 为什么常混淆真假 `SP` 与 `FP` 偏移 | Plan 9 半抽象指令集、左到右操作数、`FP`/`SP`/`SB`/`PC`、32/64 位对齐 | `go tool asm -S`、`go vet -asmdecl` |
| 第 2 章 | Go 1.17+ 寄存器传参怎样拆结构体、`arm64` 帧指针为何易被踩 | `ABI0` vs `ABIInternal`、9/16 整数池、spill 槽、`amd64`/`arm64` 帧布局 | `go tool objdump -s`、`abi-internal.md` |
| 第 3 章 | 手写短汇编为何变慢、函数入口怎样检查栈溢出与抢占 | `Add` 1.16 vs 1.26 diff、46 B `ABIWRAPPER`、三级 `stacksplit`、`NOSPLIT` 800 B | `go tool compile -S`、`go build -gcflags=-S` |
| 第 4 章 | 为什么 `ABIInternal` 不能跨 `cgo`、何时值得手写汇编 | System V AMD64 冲突、`asmcgocall` 切 `g0` 栈、16 B 对齐、`simd/archsimd` | `go vet -framepointer`、`avo`、`cgo` |
| 第 5 章 | 真实生产服务在帧指针、汇编与探针上踩过哪些坑 | Cloudflare 双 `ADD`、Datadog `#63830`、Arrow `#170`、`#78934`、`#69813`、`bpftrace#2547` | `GODEBUG=tracefpunwindoff=1`、`objdump`、`bpftrace` |
| 第 6 章 | 值班遇到帧指针崩溃、`NOSPLIT` 爆栈或 uprobe 乱码怎么查 | 12 项量化核查与处置阈值 | `go vet`、`go tool objdump`、`go version -m` |

---

## 第 1 章 · Plan 9 汇编与四个伪寄存器：为什么 `cmd/asm` 并不是直接写硬件指令

阅读 `go tool compile -S` 或 `src/runtime/asm_amd64.s` 时，带 Intel 或 AT&T 汇编背景的工程师常遭遇第一重困惑：操作数方向像 AT&T（源在左、目标在右），寄存器省掉 `%` 且写作 `AX`/`BX` 而非 `RAX`/`RBX`，甚至出现硬件手册不存在的 `a+0(FP)` 与 `x-8(SP)`。根源在于 `cmd/asm` 脱胎于贝尔实验室 Plan 9 的半抽象统一汇编器 [[1]](https://9p.io/sys/doc/asm.html)[[2]](https://go.dev/doc/asm)[[3]](https://pkg.go.dev/cmd/asm)。

### 1.1 半抽象指令集、左到右操作数与 `TEXT`/`DATA`/`GLOBL` 指令

Rob Pike 在《A Manual for the Plan 9 Assembler》确立了多架构共享约定的雏形：不同 CPU 汇编器本质是同一程序的变体，共享从左向右赋值与宏化助记符（如 `MOVE`）以屏蔽加载/存储差异 [[1]](https://9p.io/sys/doc/asm.html)。Go 1.5 自举时将原 C 多架构汇编器（`5a`/`6a`/`8a`）统一合并为 `cmd/asm`（`go tool asm`），并与 `cmd/compile` 共享 `cmd/internal/obj` 后端负责目标码生成、序言插入与栈检查 [[3]](https://pkg.go.dev/cmd/asm)。

因此 Go 汇编属于半抽象指令集：指令选择有一部分发生在代码生成之后 [[2]](https://go.dev/doc/asm)。源码里的 `MOVQ $0, AX` 可能被后端发射成更短的异或清零，或依寻址模式合成多条机器指令；常量按 64 位无符号整数沿用 Go 优先级求值（`3&1<<2` 等于 4 而非 0）。一份 Plan 9 汇编围绕 `TEXT`、`DATA`、`GLOBL` 组织符号 [[16]](https://github.com/golang/go/blob/master/src/runtime/textflag.h)：

```asm
#include "textflag.h"

// TEXT 符号名(SB), 标志位, $局部帧字节数-参数与返回值字节数
TEXT ·AddAsm(SB), NOSPLIT, $0-24
	MOVQ	a+0(FP), AX
	ADDQ	b+8(FP), AX
	MOVQ	AX, ret+16(FP)
	RET
```

- **符号分隔符 `·` 与 `<>`**：Unicode 中点 `·`（U+00B7）在链接期替换为当前包路径，包路径里的 `/` 写作 `∕`（U+2215）；尾缀 `<>` 标识单文件私有符号。
- **`$framesize-argsize` 语法**：`-` 是分隔符而非减号；前者为本函数局部帧字节数（不含硬件压栈的返回 PC），后者为栈上参数与返回值区字节数，供 GC 栈扫描与 `go vet -asmdecl` 核验 [[4]](https://pkg.go.dev/cmd/vet)。
- **标志位（`src/runtime/textflag.h`）**：`NOSPLIT`（4）跳过栈增长检查；`NOFRAME`（512）配 `$0` 帧跳过开栈与帧指针保存；`WRAPPER`（32）使包装函数不阻断 `recover`；`NEEDCTXT`（64）声明用闭包寄存器；`ABIWRAPPER`（4096）标记跨 ABI 适配器；`DATA`/`GLOBL` 配 `RODATA`（8）与 `NOPTR`（16）声明静态数据。

Go 1.17 引入双 ABI 后，构建工具在调用 `cmd/compile` 前先跑 `go tool asm -gensymabis` 生成 `symabis` 元数据，告知编译器包内哪些符号由汇编（默认 `ABI0`）定义。

### 1.2 四个伪寄存器（`FP`、`SP`、`SB`、`PC`）与真假 `SP` 的分界

Go 汇编用四个架构无关伪寄存器统一寻址栈帧、全局符号与跳转偏移 [[2]](https://go.dev/doc/asm)：

- **`FP`（帧指针伪寄存器）**：指向当前函数参数列表起始低地址，专用于引用入参与返回值。语法规定带自定义符号名前缀（如 `a+0(FP)`、`ret+16(FP)`），名字不改机器码偏移，供 `go vet -asmdecl` 核对 Go 签名。在 `compile -S` 输出中 `FP` 会重写为相对硬件 `SP` 的偏移。
- **`SP`（真假双义栈指针）**：`amd64`/`386`/`arm64` 上带符号名前缀（如 `x-8(SP)`）是伪 `SP`，指向局部区高地址顶端、偏移通常为负；不带符号名前缀（如 `0(SP)`、`SUBQ $24, SP`）是硬件 `SP`（物理 `RSP`），指向当前帧最低地址，常用于 `CALL` 前写传出参数（`arm64` 可写 `RSP` 避歧义）。
- **`SB`（静态基址伪寄存器）**：视作程序地址空间 0 基址，全局函数与静态变量均写作相对 `SB` 偏移（如 `CALL ·Add(SB)`）。
- **`PC`（虚拟程序计数器）**：用于短程相对跳转，按指令条数而非字节计数，`JLS 2(PC)` 跳过紧随的 1 条指令落到向后第 2 条。

![四伪寄存器锚定参数 FP 与局部 SP](assets/02-call-convention/fig-02.svg)

速记判别律：`(FP)` 读写调用方参数与返回值；`name-offset(SP)` 读写本帧局部变量；裸 `offset(SP)` 读写硬件栈底传出区或溢写槽。

### 1.3 算例一：`FP` 偏移随机器字长与参数数量的换算

`ABI0`（及 `ABIInternal` 中被迫落栈的参数/返回值）的 `FP` 偏移严格服从 `src/cmd/compile/abi-internal.md` 的序列对齐公式 [[7]](https://github.com/golang/go/blob/master/src/cmd/compile/abi-internal.md)：设字段序列 $`t_1, \dots, t_N`$，对齐函数 $`\text{align}(x, y) = \lceil x / y \rceil \cdot y`$，则：

$$
\text{offset}(S, 1) = 0, \qquad \text{offset}(S, i) = \text{align}\!\left(\text{offset}(S, i-1) + \text{sizeof}(t_{i-1}),\ \text{alignof}(t_i)\right)
$$

参数区末尾、返回值区起点及末尾均插入 0 字节、对齐度等于 `uintptr`（64 位 8 B，32 位 4 B）的指针字对齐边界 [[7]](https://github.com/golang/go/blob/master/src/cmd/compile/abi-internal.md)。

按 `calc/02.py` 复算，最简签名 `func Add(a, b int) int` 在 64 位架构（`amd64`/`arm64`）上为 `a+0(FP)`、`b+8(FP)`、`ret+16(FP)`，总计 24 B（`$0-24`）；在 32 位架构（`386`/`arm`）缩为 `a+0(FP)`、`b+4(FP)`、`ret+8(FP)`，总计 12 B（`$0-12`）。再看含混合类型的 `func Mix(a bool, b int32, c int64, s string) (r0 int, err error)`（32 位下 `int64` 对齐 4 B，`string`/`error` 减半）：

| 字段（按签名顺序） | 64 位尺寸 / 对齐 | 64 位 `FP` 偏移 | 32 位尺寸 / 对齐 | 32 位 `FP` 偏移 | 说明 |
|---|---:|---|---:|---|---|
| `a (bool)` | 1 B / 1 B | `a+0(FP)` | 1 B / 1 B | `a+0(FP)` | 紧跟 3 B 填充对齐 `int32` |
| `b (int32)` | 4 B / 4 B | `b+4(FP)` | 4 B / 4 B | `b+4(FP)` | 与 `a` 共同填满前 8 B |
| `c (int64)` | 8 B / 8 B | `c+8(FP)` | 8 B / 4 B | `c+8(FP)` | 32 位拆成低/高两个 4 B 字 |
| `s.ptr` / `s.len` | 8 B + 8 B / 8 B | `s_base+16(FP)`、`s_len+24(FP)` | 4 B + 4 B / 4 B | `s_base+16(FP)`、`s_len+20(FP)` | 参数总长：64 位 32 B / 32 位 24 B |
| `r0 (int)` | 8 B / 8 B | `r0+32(FP)` | 4 B / 4 B | `r0+24(FP)` | 返回值起点经指针字对齐 |
| `err.tab` / `err.data` | 8 B + 8 B / 8 B | `err_tab+40(FP)`、`err_data+48(FP)` | 4 B + 4 B / 4 B | `err_tab+28(FP)`、`err_data+32(FP)` | 栈参+返回值总长：64 位 56 B / 32 位 36 B |

手写汇编一旦漏算 `bool` 后的 3 B 填充或跨字长复用偏移，汇编器不会报错，运行时却会静默读错内存甚至损坏 GC 指针；接入 `go vet -asmdecl` 可在编译期静态拦截 [[4]](https://pkg.go.dev/cmd/vet)。

---

## 第 2 章 · `ABI0` 到 `ABIInternal`：Go 1.17–1.22 寄存器调用约定与栈帧布局

Go 1.0 到 Go 1.16 全部调用均走纯栈式 `ABI0`：参数与返回值经栈传递、无 callee-save 寄存器 [[5]](https://github.com/golang/proposal/blob/master/design/27539-internal-abi.md)。这套模型简化了 `go`、`defer`、`reflect` 与 GC 栈扫描，但在现代多发射 CPU 上，即便两整数相加也需 3 次栈访存。

### 2.1 Proposal #27539 与 #40724：拆出 `ABIInternal` 的两步棋与分配算法

Go 分两步完成无破坏迁移：

1. **双 ABI 架构（Proposal #27539，2018）**：拆出永久稳定的 `ABI0`（Plan 9 汇编接口）与允许跨版本演化的 `ABIInternal`（`cmd/compile` 编译的 Go 函数），由链接器将 ABI 映射到符号版本并自动生成 `ABIWRAPPER` 实现双向透明互调 [[5]](https://github.com/golang/proposal/blob/master/design/27539-internal-abi.md)。
2. **寄存器化落地（Proposal #40724，2020–2022）**：Go 1.17 先在 `linux/amd64`、`darwin/amd64`、`windows/amd64` 启用寄存器调用（提速约 5%，二进制缩小约 2%） [[6]](https://github.com/golang/proposal/blob/master/design/40724-register-calling.md)[[9]](https://go.dev/doc/go1.17)；Go 1.18 扩及全系统 `amd64` 与 `arm64`/`ppc64`/`ppc64le`（ARM64 与 PowerPC 典型提速 10%+） [[10]](https://go.dev/doc/go1.18)；Go 1.19 扩及 `riscv64`（提速 10%+） [[11]](https://go.dev/doc/go1.19)；Go 1.22 扩及 `loong64` [[13]](https://go.dev/doc/go1.22)。

Go 1.26 `src/cmd/compile/abi-internal.md` 定义的跨架构统一分配算法遵循四条规则 [[7]](https://github.com/golang/go/blob/master/src/cmd/compile/abi-internal.md)：

- **全进寄存器或全落栈**：按「接收者 → 入参 →（重置 `I=0, FP=0`）→ 返回值」顺序分配；若单个参数装不进剩余寄存器，则回滚序号并将该参数整体落栈，避免对其取地址 `&arg` 时按字节拼装内存。
- **复合类型递归拆解，长度 > 1 的数组直接走栈**：`string`/`interface` 拆 2 整数槽，`slice` 拆 3 槽，`struct` 递归拆字段，`complex` 拆 2 浮点槽；0 元素数组不耗槽、1 元素数组按单元素算；含长度 > 1 数组（如 `[2]uintptr`）直接走栈，因索引寻址需内存偏移（Go 1.15 标准库仅 0.7%、`kubelet` 仅 0.2% 签名含数组）。
- **入参返回值共享寄存器、独立占栈，且调用方预留 spill 槽**：寄存器输入参数均在调用方栈顶按内存布局预留未初始化 spill 槽，供序言触发 `morestack` 暂存或函数体取地址 `&a` 归宿（返回值无 spill 槽）。
- **零 callee-save 寄存器**：除帧指针与固定语义寄存器外调用可覆写所有寄存器，保持精确 GC 栈位图简洁。

按 `abi-internal.md` 官方示例与 `calc/02.py` 核验 `func f(a1 uint8, a2 [2]uintptr, a3 uint8) (r1 struct{ x uintptr; y [2]uintptr }, r2 string)` 在 64 位 `amd64` 上的布局：`a1` 进 `RAX`，`a2` 含数组落栈 0..15（16 B），`a3` 进 `RBX`；返回值重置计数后 `r1` 落栈 16..39（24 B），`r2` 拆进 `RAX`/`RBX`；栈尾留 `a1Spill`（40）、`a3Spill`（41）加 6 B 对齐填充，调用栈区总计 48 B。

### 2.2 `amd64` 与 `arm64` 寄存器池与 `kubelet` 92.1% 覆盖实证

主流 64 位架构 `ABIInternal` 寄存器映射对照如下：

| 角色 | `amd64`（Go 1.17+） | `arm64`（Go 1.18+） | `riscv64`（Go 1.19+） | `loong64`（Go 1.22+） |
|---|---|---|---|---|
| 整数参数与返回值 | 9 个：`RAX, RBX, RCX, RDI, RSI, R8, R9, R10, R11` | 16 个：`R0–R15` | 16 个：`X10–X17, X8, X9, X18–X23` | 16 个：`R4–R19` |
| 浮点参数与返回值 | 15 个：`X0–X14` | 16 个：`F0–F15` | 16 个：`F10–F17, F8, F9, F18–F23` | 16 个：`F0–F15` |
| 当前 goroutine（`g`） | `R14`（固定，省 TLS 访问） | `R28`（固定） | `X27`（固定） | `R22`（固定） |
| 闭包上下文指针 | `RDX`（调用入口） | `R26`（调用入口） | `X26`（调用入口） | `R29`（调用入口） |
| 零值 / 帧指针 / 暂存 | `X15=0`（除 Plan 9）、`RBP=FP`、`R12/R13` 暂存 | `ZR=0`、`R29=FP`、`R30=LR`、`R16/R17/R27` 暂存、`R18` 保留 | `X0=0`、`X1=LR`、`X2=SP`、`X31` 暂存 | `R0=0`、`R1=LR`、`R3=SP`、`R30/R31` 暂存 |

`abi-internal.md` 附录对 Kubernetes `v1.18.8` `cmd/kubelet` 的全量静态分析解释了为何 `amd64` 选定 9 个整数寄存器（`calc/02.py` 复核）：

| 整数 / 浮点寄存器数 | 完全进寄存器函数占比 | 较 `ABI0` 增幅 | 栈参数 P50 / P95 / P99 | 溢写槽 P50 | 栈总计 P50（降幅） |
|---|---:|---:|---|---:|---|
| 0 / 0（`ABI0`） | 6.3% | +0.0 pp | 32 / 152 / 256 B | 0 B | 32 B（0.0%） |
| 4 / 8 | 73.0% | +66.7 pp | 0 / 120 / 216 B | 16 B | 24 B（-25.0%） |
| 6 / 8（System V 整数数） | 87.5% | +81.2 pp | 0 / 112 / 208 B | 16 B | 24 B（-25.0%） |
| 9 / 8（`amd64` 选型） | 92.1% | +85.8 pp | 0 / 112 / 192 B | 16 B | 24 B（-25.0%） |
| 16 / 8（`arm64` 选型） | 94.9% | +88.6 pp | 0 / 16 / 152 B | 16 B | 24 B（-25.0%） |
| ∞ / 8（理论上限） | 99.8% | +93.5 pp | 0 / 0 / 0 B | 24 B | 24 B（-25.0%） |

9 个整数寄存器把完全免栈参函数从 6.3% 推到 92.1%（过 90% 拐点），扩到 16 个仅再增 2.8 pp（但 `arm64` 将 P95 栈参从 112 B 压至 16 B）。同时 `amd64` 故意用需额外 REX 字节的 `R14` 存 `g`、用 `X15` 作常零寄存器加速栈清零、用 `R12`/`R13` 作 `stacksplit` 与反射永久暂存，完成 16 通用寄存器的紧凑配平。

![amd64 九整数寄存器覆盖 92.1% 函数传参](assets/02-call-convention/fig-04.svg)

`calc/02.py` 对「$`N`$ 个 `int` 入参 + 1 个 `int` 返回值」（64 位）随 $`N`$ 换算的调用方预留栈空间如下：

| 参数个数 $`N`$ | `ABI0` 栈区总计 | `amd64` 寄存器 / 栈参 / spill / 总计 | `arm64` 寄存器 / 栈参 / spill / 总计 |
|---:|---:|---|---|
| 2 | 24 B | 2 reg / 0 B / 16 B / 16 B | 2 reg / 0 B / 16 B / 16 B |
| 6 | 56 B | 6 reg / 0 B / 48 B / 48 B | 6 reg / 0 B / 48 B / 48 B |
| 9 | 80 B | 9 reg / 0 B / 72 B / 72 B | 9 reg / 0 B / 72 B / 72 B |
| 10 | 88 B | 9 reg / 8 B / 72 B / 80 B | 10 reg / 0 B / 80 B / 80 B |
| 16 | 136 B | 9 reg / 56 B / 72 B / 128 B | 16 reg / 0 B / 128 B / 128 B |
| 20 | 168 B | 9 reg / 88 B / 72 B / 160 B | 16 reg / 32 B / 128 B / 160 B |

每次调用比 `ABI0` 少 8 B 返回槽，但 spill 预留带来每次调用中位 16 B 的栈浪费，也是未来演进中计划转为被调方按需分配的重点。

### 2.3 `amd64` 与 `arm64` 栈帧布局剖面：帧指针、`R30`/`R29` 与一字之差

Go 1.7 在 `x86-64` 默认启用硬件帧指针（`RBP`）服务 Linux `perf` 与 Intel VTune，平均开销约 2% [[8]](https://go.dev/doc/go1.7)；Go 1.21 取消 `amd64` 无帧 `NOSPLIT` 汇编的自动 `NOFRAME`，令栈切换全程维持帧指针链 [[12]](https://go.dev/doc/go1.21)。然而 `amd64` 与 `arm64` 在保存返回地址与帧指针的槽位上存在致命的一字之差：

- **`amd64`（`RSP` 8 B 对齐，无链接寄存器）**：硬件 `CALL` 压入 8 B 返回 PC；非叶函数序言执行 `PUSHQ BP; MOVQ SP, BP; SUBQ $locals, SP`，把旧 `RBP` 紧贴压在返回 PC 下方；无栈空间叶函数可省 `RBP`。
- **`arm64`（`RSP` 16 B 对齐，链接寄存器 `R30`）**：`CALL` 仅写 `R30` 不动栈；非叶函数在序言扣减 `RSP` 后把 `R30` 存 `0(RSP)`、把旧 `R29` 存 `-8(RSP)`。实测 Go 1.26.1 `demo.Calc`：

```asm
// Go 1.26.1, GOOS=linux GOARCH=arm64, demo.Calc ($32-16)
MOVD.W  R30, -32(RSP)   // RSP -= 32，同时将 return PC (R30) 存入 0(RSP)
MOVD    R29, -8(RSP)    // 调用者旧帧指针 R29 存入 -8(RSP)（位于本帧下方一字）
SUB     $8, RSP, R29    // 更新 R29 指向 -8(RSP)
...
MOVD    -8(RSP), R29    // 尾声先恢复 R29（Go 1.22 修复 #63830 后的安全顺序）
MOVD.P  32(RSP), R30    // 再弹栈恢复 R30 与 RSP
RET     (R30)
```

因为 Go 历来把返回 PC 放 `0(RSP)`，为维持 ARM64 `*(fp+8) == saved_LR` 回溯链，调用者旧 `R29` 被迫存在当前 `RSP` 下方 8 B 的 `-8(RSP)` [[26]](https://nsrip.com/posts/clobberfp.html)。因此对被调 `arm64` 函数而言，入口 `RSP` 下方第一个字归调用者所有——第 5 章 Apache Arrow Go 崩溃即源于此 [[27]](https://github.com/apache/arrow-go/pull/170)。

![amd64 与 arm64 栈帧在 FP 位差一字](assets/02-call-convention/fig-03.svg)

---

## 第 3 章 · 跨 ABI 包装器与栈增长检查序言：从 `Add` 反汇编差异到三级 `stacksplit`

对照本地 Go 1.26.1 真实反汇编，可以直接核验 `ABI0` 与 `ABIInternal` 的机器码差异、跨 ABI 适配成本以及三级栈增长序言。

### 3.1 算例二：`Add` 函数 Go 1.16（`ABI0`）vs Go 1.17–1.26（`ABIInternal`）反汇编 diff 与 46 B 包装器

对带 `//go:noinline` 的 `func Add(a, b int) int { return a + b }` 与调用者 `func Calc(x, y int) int { return Add(x, y) * 3 }`，对照 Go 1.16 `ABI0` 与 Go 1.26.1 `linux/amd64` `go tool compile -S` 真实输出（复算见 `calc/02.py`）：

```asm
// Go 1.16 (amd64, 纯栈式 ABI0) — 5 条指令、3 次栈访存、参数区 24 B
TEXT "".Add(SB), NOSPLIT|ABIInternal, $0-24
	MOVQ	"".b+16(SP), AX      // 栈读 b（1 次内存读）
	MOVQ	"".a+8(SP), CX       // 栈读 a（1 次内存读）
	ADDQ	CX, AX               // 寄存器相加
	MOVQ	AX, "".~r2+24(SP)    // 栈写返回值（1 次内存写）
	RET

// Go 1.17–1.26.1 (amd64, 寄存器 ABIInternal) — 2 条指令共 4 B、0 次栈访存、spill 区 16 B
TEXT demo.Add(SB), NOSPLIT|NOFRAME|ABIInternal, $0-16
	ADDQ	BX, AX               // a 在 AX，b 在 BX，结果直接留在 AX
	RET                          // 机器码仅 4 字节：48 01 d8 c3
```

`linux/arm64`（Go 1.26.1）同样压至 2 条有效指令共 8 B（符号按 16 B 对齐）：`ADD R1, R0, R0; RET (R30)`。调用方 `demo.Calc`（56 B）中 `x, y` 入口已在 `AX, BX`，直接 `CALL demo.Add(SB)` 零搬运，返回后一条 `LEAQ (AX)(AX*2), AX` 完成乘 3。

若把 `Add` 换成第 1 章 Plan 9 `ABI0` 汇编 `demo.AddAsm` 并取其函数指针，Go 1.26.1 自动生成 46 B `<autogenerated>` 适配器（`ABIWRAPPER`，帧 `$32-16`）：

```asm
// Go 1.26.1 自动生成的 ABIInternal -> ABI0 包装器（46 B）
TEXT demo.AddAsm(SB), DUPOK|NOSPLIT|ABIWRAPPER|ABIInternal, $32-16
	PUSHQ	BP
	MOVQ	SP, BP
	SUBQ	$24, SP              // 开辟 24 B ABI0 栈参+返回值区
	MOVQ	AX, (SP)             // 刷回 a
	MOVQ	BX, 8(SP)            // 刷回 b
	CALL	demo.AddAsm(SB)      // 调用真实 ABI0 符号
	XORPS	X15, X15             // 还原 1：清零 X15
	MOVQ	(TLS), R14           // 还原 2：从 TLS 重载当前 g 到 R14
	MOVQ	16(SP), AX           // 读回栈上返回值
	ADDQ	$24, SP
	POPQ	BP
	RET
```

即便直调汇编（`demo.CallAsm`，81 B，比 `demo.Calc` 的 56 B 多 25 B / +44.6%），编译器也在调用点内联展开同样一套刷栈与双寄存器恢复序列。Go 1.17 发布说明特别提示：经 `reflect.ValueOf(AddAsm).Pointer()` 或 `unsafe.Pointer` 取汇编函数指针会拿到 46 B 包装器 PC 而非本体 PC，且汇编函数不可被内联 [[9]](https://go.dev/doc/go1.17)。

![跨 ABI0 必刷栈并还原 X15 与 R14](assets/02-call-convention/fig-05.svg)

### 3.2 函数序言三级栈增长检查与实测 `Calc` / `MedFrame` / `HugeFrame`

goroutine 初始仅分 2 KiB（`stackMin = 2048 B`）栈 [[18]](https://github.com/golang/go/blob/master/src/runtime/stack.go)，靠 `cmd/internal/obj/x86/obj6.go` 的 `stacksplit()` 在每个非 `NOSPLIT` 函数入口织入边界检查按需扩容 [[19]](https://github.com/golang/go/blob/master/src/cmd/internal/obj/x86/obj6.go)。Go 1.26.1 在 `src/internal/abi/stack.go` 定义 `StackSmall = 128 B` 与 `StackBig = 4096 B`，分出三级支路 [[17]](https://github.com/golang/go/blob/master/src/internal/abi/stack.go)：

1. **小帧（$`\text{framesize} \le 128\text{ B}`$）**：`g.stackguard0` 下方预留了 `StackSmall` 缓冲，单条 `CMPQ SP, 16(R14)` 直比（`16(R14)` 即 `g.stackguard0`）。实测 `demo.Calc`（`$24-16`）：

```asm
// demo.Calc ($24-16 <= 128 B) — 小帧直比 + 溢写慢路径
0x0000 CMPQ SP, 16(R14)         // SP <= g.stackguard0 则跳慢路径
0x0004 JLS  29
...                             // 快路径开帧执行
0x001d MOVQ AX, 8(SP)           // 慢路径：寄存器参数溢写进调用方预留 spill 槽
0x0022 MOVQ BX, 16(SP)
0x0027 CALL runtime.morestack_noctxt(SB)
0x002c MOVQ 8(SP), AX           // 扩容返回后恢复寄存器参数
0x0031 MOVQ 16(SP), BX
0x0036 JMP  0                   // 重试入口检查
```

2. **中帧（$`128 < \text{framesize} \le 4096\text{ B}`$）**：借永久暂存 `R12` 算 `SP - (framesize - 128)` 后再比。实测含 `[64]int` 的 `demo.MedFrame`（`$528-8`，$`528 - 128 = 400`$）：

```asm
// demo.MedFrame ($528-8, 128 < 528 <= 4096 B)
0x0000 LEAQ -400(SP), R12
0x0008 CMPQ R12, 16(R14)
0x000c JLS  86
```

3. **大帧（$`\text{framesize} > 4096\text{ B}`$）**：低地址 `SP` 减超大帧可能无符号下溢回绕，需 `SUBQ` 接 `JCS` 拦截借位。实测含 `[1024]int` 的 `demo.HugeFrame`（`$8208-8`，$`8208 - 128 = 8080`$）：

```asm
// demo.HugeFrame ($8208-8 > 4096 B)
0x0000 MOVQ SP, R12
0x0003 SUBQ $8080, R12          // R12 = SP - (8208 - 128)
0x000a JCS  71                  // 无符号下溢直接进 morestack
0x000c CMPQ R12, 16(R14)
0x0010 JLS  71
```

三支路在 `CMPQ` 与 `JLS` 间均标 `PCDATA $0, $-2`（异步不可抢占点），防止抢占清零标记后误跳 `morestack` 白白翻倍栈空间 [[19]](https://github.com/golang/go/blob/master/src/cmd/internal/obj/x86/obj6.go)。连续栈扩容复制、指针修正与 GC 缩栈机制见 [GS-19](./19-stack-management.md)。

![函数序言按帧长分三支路触发栈增长检查](assets/02-call-convention/fig-06.svg)

### 3.3 `stackGuard` 几何、协作抢占哨兵与 `NOSPLIT` 792 B 静态链限制

序言检查兼任协作抢占入口：调度器往 `g.stackguard0` 写入哨兵 `stackPreempt = 0xfffffffffffffade`（`uintptrMask & -1314`），令下次函数入口零额外成本触发 `morestack` 让出 CPU [[18]](https://github.com/golang/go/blob/master/src/runtime/stack.go)（详见 [GS-12](./12-preemption-sysmon.md)）。同时 `src/runtime/stack.go` 为 `morestack` 与 `//go:nosplit` 链划定三层底部守卫区 [[17]](https://github.com/golang/go/blob/master/src/internal/abi/stack.go)[[18]](https://github.com/golang/go/blob/master/src/runtime/stack.go)：

$$
\text{stackNosplit} = \text{StackNosplitBase} \times \text{StackGuardMultiplier}, \qquad \text{stackGuard} = \text{stackNosplit} + \text{stackSystem} + \text{StackSmall}
$$

其中 `StackNosplitBase = 800 B`、`StackSmall = 128 B`，`-race` 或 AIX/OpenBSD 使乘数加 1。`calc/02.py` 核算各平台初始栈几何：

| 平台与构建模式 | 初始分配栈 `fixedStack` | `stackSystem` | `stackNosplit`（扣 8 B 返回 PC 上限） | `stackGuard` 总守卫 | 首次 `morestack` 前净空 |
|---|---:|---:|---|---:|---:|
| Linux / Darwin（常规） | 2,048 B | 0 B | 800 B（792 B） | 928 B | 1,120 B |
| Linux / Darwin（`-race`） | 2,048 B | 0 B | 1,600 B（1,592 B） | 1,728 B | 320 B |
| Plan 9（常规） | 4,096 B | 512 B | 800 B（792 B） | 1,440 B | 2,656 B |
| iOS / `arm64`（常规） | 4,096 B | 1,024 B | 800 B（792 B） | 1,952 B | 2,144 B |
| Windows（常规） | 8,192 B | 4,096 B | 800 B（792 B） | 5,024 B | 3,168 B |

链接器静态校验所有 `NOSPLIT` 调用图路径，总帧不得超扣 8 B 返回 PC 后的 792 B 上限 [[29]](https://github.com/golang/go/issues/69813)。一旦 `-gcflags="all=-N -l"` 关掉优化与内联拉胖帧长，即会触发第 5 章的链接报错。

---

## 第 4 章 · 与 C ABI 的边界：为什么 `ABIInternal` 不能跨 `cgo`，以及何时写汇编

Go 1.17 既然已转向寄存器传参，为何不直接采用 System V AMD64 C ABI 以省去 `cgo` 转换成本？Proposal #40724 正面给出了四重硬冲突 [[6]](https://github.com/golang/proposal/blob/master/design/40724-register-calling.md)。

### 4.1 为什么拒绝 System V AMD64 C ABI：四重不可调和的冲突

对照 Go `ABI0`、`ABIInternal` 与 System V AMD64 psABI：

1. **切片 3 字与多返回值 3+ 字装不进 C 返回槽**：System V AMD64 仅给 6 整数传参（`RDI, RSI, RDX, RCX, R8, R9`）与至多 2 整数返回（`RAX, RDX`），> 16 B 聚合体（如 24 B 切片）退栈；Go 常见 `(val, err)` 起步 3 字，套用 C ABI 会把高频错误返回逼回内存栈。
2. **2 KiB 动态栈与 MB 级 OS 栈及红区冲突**：C 代码不插 `stacksplit`，且 System V 允许叶函数写 `-128(RSP)` 红区 [[22]](https://gitlab.com/x86-psABIs/x86-64-ABI/-/raw/master/x86-64-ABI/low-level-sys-info.tex)；Go 禁止红区（信号与栈分裂随时覆写 `RSP` 下方），且 C 无 GC 栈指针位图。
3. **Callee-save 与 GC 扫描冲突**：System V 设 `RBX, RBP, R12–R15` 六个 callee-save 寄存器；Go `ABIInternal` 零 callee-save（除帧指针），免去 GC 跨帧还原寄存器指针。
4. **调度器 `entersyscall` 状态同步无法省去**：C 函数不响应 Go 抢占且可能内核阻塞，跨界前仍需释放当前 `P`。

因此复用 C 寄存器顺序既省不掉切栈也省不掉调度切换，反会拖慢 99% 以上的纯 Go 内部调用。

![ABI0、ABIInternal 与 C ABI 对照](assets/02-call-convention/fig-07.svg)

### 4.2 跨越 `cgo` 边界的真实动作：`entersyscall`、`asmcgocall` 切 `g0` 栈与相对深度

顺着 `src/runtime/cgocall.go` 与 `src/runtime/asm_amd64.s` 追踪 Go 调 C 的真实边界切换 [[20]](https://github.com/golang/go/blob/master/src/runtime/cgocall.go)[[21]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)：

1. **打包 `frame` 与 `entersyscall`**：`cmd/cgo` 生成的 Go 桩将参数与返回值打包进内存结构体 `frame`，调用 `//go:nosplit` 的 `runtime.cgocall(_cgo_Cfunc_f, frame)`，依次执行 `entersyscall()` 解绑 `P` 与关异步抢占，再转交汇编桥 `runtime.asmcgocall`。
2. **切 `m.g0` 栈、16 B 对齐与相对深度保存**：`asm_amd64.s` 中 `TEXT ·asmcgocall(SB),NOSPLIT,$0-20` 切到 `m.g0.sched.sp`（pthread 原生线程栈）后执行 [[21]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)：

```asm
// src/runtime/asm_amd64.s (Go 1.26.1)
SUBQ	$16, SP
ANDQ	$~15, SP               // 16 字节对齐以满足 System V C ABI
MOVQ	DI, 8(SP)              // 保存原 goroutine 指针 g
MOVQ	(g_stack+stack_hi)(DI), DI
SUBQ	DX, DI
MOVQ	DI, 0(SP)              // 保存相对栈深 (stack.hi - SP)，而非绝对 SP
```

之所以保存相对深度 `stack.hi - SP`，是因为 C 若经 `crosscall2` 回调 Go，原 goroutine 栈可能扩容整栈搬迁令绝对 `SP` 失效，唯有距栈顶深度在复制后仍有效 [[20]](https://github.com/golang/go/blob/master/src/runtime/cgocall.go)[[21]](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)。

3. **C 执行与回调恢复**：在 `g0` 栈上把 `frame` 放入 C 首参寄存器（Linux/macOS 为 `DI`，Windows 为 `CX`）调 `_cgo_Cfunc_f`；返回后按 `stack.hi - depth` 切回用户栈并调 `exitsyscall()`。C 回调 Go 则经 `crosscall2` → `cgocallback` → `cgocallbackg`，切回 `ABIInternal` 前清零 `X15` 并恢复 `R14` [[28]](https://github.com/golang/go/issues/78934)。

Go 1.24 新增 `#cgo noescape` / `#cgo nocallback` 注解 [[14]](https://go.dev/doc/go1.24)，Go 1.26 再将 `cgo` 基线开销降约 30% [[15]](https://go.dev/doc/go1.26)。`cgo` 指针规则与开销微基准详见 [GS-04](./04-directives-codegen.md)。

### 4.3 工程决策：纯 Go、`simd/archsimd`、`avo` / Plan 9 汇编与 `cgo`

Go 1.26 下手写汇编收益窗口已显著收窄：`ABIInternal` + 内联已将短函数压至 0–4 B，且 Go 1.26 新增实验性 `simd/archsimd`（`GOEXPERIMENT=simd`）在纯 Go 内提供原生 SIMD 内建并保留内联与类型安全 [[15]](https://go.dev/doc/go1.26)。

![三问界定纯 Go、SIMD、汇编与 cgo 边界](assets/02-call-convention/fig-08.svg)

只有当单次调用运行长循环向量/密码学批处理（远超数纳秒 `ABI0` 包装损耗）、纯 Go 与 `simd/archsimd` 均无法表达且 CI 全量覆盖 `go vet -asmdecl -framepointer` 时，才宜选用 `avo` 生成或规范 Plan 9 `ABI0` 汇编，并避免业务代码直接依赖不稳定的 `<ABIInternal>` 签名 [[2]](https://go.dev/doc/asm)[[26]](https://nsrip.com/posts/clobberfp.html)。

---

## 第 5 章 · 典型故障与公开事故：尾声帧指针竞态、`X15` 零值泄漏、`NOSPLIT` 爆栈与探针错位

叠加 Go 1.14 `SIGURG` 异步抢占（见 [GS-12](./12-preemption-sysmon.md)）与 Go 1.21+ 基于帧指针的快速回溯（`runtime.fpTracebackPCs`）后，单指令顺序缺陷、未清零 `X15` 或超限 `NOSPLIT` 栈帧都会在线上直接触发崩溃。以下四起案例（三组公开事件、一起示意算例）还原了 2023–2026 年最具代表性的底层故障。

![帧指针竞态、X15 泄漏与爆栈倒逼四次加固](assets/02-call-convention/fig-09.svg)

### 【公开事故】Cloudflare Magic Transit / Magic WAN：`arm64` 大帧尾声双 `ADD` 拆指令触发栈展开崩溃（2025-10）

2025 年 10 月 8 日，Cloudflare 工程师 Thea Heinen 复盘了 `arm64` 边缘节点上配置 Magic Transit 与 Magic WAN 内核网络服务的偶发崩溃 [[23]](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)。线上进程抛出致命错误 `traceback did not unwind completely`，起初因日志常现于含 `panic`/`recover` 的 Netlink 路径附近，团队一度怀疑是 `unsafe.Pointer` 踩踏或 `recover` 缺陷。

剖开 coredump 与反汇编后，根因落在 `src/cmd/internal/obj/arm64/obj7.go` 的尾声弹栈指令：编译器原发射单条抽象 `ADD $framesize, RSP, RSP`，寄望汇编器在立即数超 ARM64 12 位编码上限（$`1 \ll 12 = 4096`$ B）时自动拆分。于是大于 4,096 B 的非整倍帧被拆成两条连续 `ADD`（如 `ADD $80, RSP, RSP` 接 `ADD $(16<<12), RSP, RSP`）；一旦 `sysmon` 发出的 `SIGURG` 恰击中两指令之间，`RSP` 处于半更新态指向帧中央，后续 GC 栈扫描或追踪器展开即刻 `SIGSEGV`。Cloudflare 提交纯标准库最小复现（Go 1.23.4 稳定复现）后，上游改为先在临时寄存器构造大偏移再单指令不可分割地加到 `RSP`，修复随 Go 1.23.12、Go 1.24.6 与 Go 1.25.0 发布。

### 【公开事故】Datadog 与 Apache Arrow Go：`arm64` 帧指针尾声竞态（`#63830`）与 NEON 汇编覆写 `-8(RSP)`（PR `#170`）

2023–2024 年，Datadog 持续剖析团队 Nick Ripley 连续查出两起同样 `SIGSEGV` 在 `runtime.fpTracebackPCs`、根因却分属编译器与第三方汇编的 `arm64` 故障 [[24]](https://nsrip.com/posts/oneinstruction.html)[[26]](https://nsrip.com/posts/clobberfp.html)：

- **编译器尾声竞态（2023 年 10 月，`golang/go#63830`）**：Datadog 在 `linux/arm64`（Go 1.21.3）开启执行追踪器期间频发 `fpTracebackPCs` 段错误 [[25]](https://github.com/golang/go/issues/63830)。反汇编 `http2.(*PingFrame).Header` 尾声可见 `add sp, sp, #48` 先释放栈帧，下一条才 `sub x29, sp, #8` 恢复 `X29`；`SIGURG` 落在该单指令窗时，`asyncPreempt` 复用已释放栈空间并溢写浮点寄存器，令未恢复的 `X29` 形成帧指针 UAF。Go 1.22 提交 `c9888bd`（并回移植 Go 1.21）改为先恢复 `R29` 再 `MOVD.P` 弹栈消除窗口。
- **第三方汇编覆写调用者 FP（2024 年 10 月，`apache/arrow-go#170`）**：升级后追踪器再次在 `memory_memset_neon` 路径触发 `fpTracebackPCs` 崩溃 [[27]](https://github.com/apache/arrow-go/pull/170)。该 C 转译汇编以原始机器码 `WORD $0xa9bf7bfd // stp x29, x30, [sp, #-16]!` 压栈，一脚踩碎 Go `arm64` ABI 存在 `-8(RSP)` 的调用者旧 `R29`。PR `#170` 修正了 NEON 汇编帧布局；因 `go vet -framepointer` 对硬编码 `WORD` 存在漏报，线上应急可设 `GODEBUG=tracefpunwindoff=1` 关帧指针快速回溯止血。

### 【公开事故】`cgocallbackg` 跳过 `ABI0` 包装器泄漏 `X15`（`#78934`）、`NOSPLIT` 792 B 溢出（`#69813`）与 `bpftrace` 读参错位（`#2547`）

- **`golang/go#78934`（2026 年 4 月，跳过 `ABI0` 包装器泄漏非零 `X15`）**：`amd64` `ABIInternal` 依赖 `X15` 恒为 0 清零栈帧。此前 `asm_amd64.s` 的 `cgocallback` 经 `ABI0` 包装器调 `cgocallbackg` 自动清零 `X15`；`CL 765581` 改为直调 `ABIInternal` 时漏加 `XORPS X15, X15`，致使 C 留在 `X15` 里的脏值渗入 Go 回调，随后补丁显式补清 [[28]](https://github.com/golang/go/issues/78934)。
- **`golang/go#69813`（2024 年 10 月，`syscall.Syscall15: nosplit stack over 792 byte limit`）**：Go 1.23.2 带 `-gcflags="all=-C -l -B"` 交叉编译 `windows/arm64` 触发 792 B `nosplit` 链接溢出，移去 `-l` 消失，Go 1.24 压缩调用链修复 [[29]](https://github.com/golang/go/issues/69813)。Delve / IDE 注入 `-gcflags="all=-N -l"` 时最易复现同类报错。
- **`bpftrace/bpftrace#2547`（2023 年 3 月，Go 1.17+ uprobe 静默错位）**：Go 1.17 切寄存器后，`bpftrace` 内置按 C System V（`RDI, RSI, ...`）映射的 `arg0`–`arg5` 对 Go（`RAX, RBX, RCX, ...`）静默读出乱码，探针需改读显式 `reg("ax")` [[30]](https://github.com/bpftrace/bpftrace/issues/2547)；此外，Linux 内核 `uretprobe` 篡改栈上返回地址还会与 Go 动态栈复制冲突并引发崩溃（参见 `iovisor/bcc#1320`），工程上通常改为在函数每条 `RET` 指令挂普通 `uprobe`。

### 【示意】热路径 100M 次/秒短函数误用 Plan 9 `ABI0` 汇编的反向减速

以下为按机制构造的示意场景，数字为算例（复算见 `calc/02.py`，反汇编尺寸取自 Go 1.26.1 实测）：

某指标聚合服务热循环每秒执行 100,000,000 次（100M 次/秒）轻量双整数归并。纯 Go 版本远低于 80 节点内联预算（见 [GS-01](./01-compile-frontend.md)），内联后均摊 0.5 ns/次（占单核 50.0 ms/s，5.0%）；即便加 `//go:noinline` 走 Go 1.26.1 `ABIInternal`（4 B 零访存）也仅 1.8 ns/次（180.0 ms/s）。误改写为第 3.1 节 4 行 Plan 9 `ABI0` 汇编后，既失内联又在每次调用承受 2 次刷栈、`XORPS X15, X15`、TLS 重载 `R14` 与 1 次栈回读，单次涨至 5.2 ns/次——较内联慢 10.40×（+4.7 ns/次），较非内联 `ABIInternal` 仍慢 2.89×，CPU 占用涨至 520.0 ms/s（多耗 470.0 ms/s，近半颗 vCPU）。回退纯 Go（或改按整块切片批处理 / 评估 Go 1.26 `simd/archsimd`）后 CPU 回到 50.0 ms/s。

---

## 第 6 章 · Runbook：汇编、ABI 迁移、帧指针崩溃与 `NOSPLIT` 排查清单

面对生产 `arm64` 帧指针崩溃、手写汇编退化、eBPF 探针乱码或调试构建 `nosplit` 爆栈时，按以下 12 项逐一核查：

- [ ] **用 `go tool objdump` 核验热点函数是否误跨 `ABI0` 包装器**：执行 `go tool objdump -s 'pkg\.HotFunc' ./bin`。若周围出现 `ABIWRAPPER`、`XORPS X15, X15` 与 `MOVQ FS:..., R14` 且函数体短于 20 条指令，改回纯 Go 让 `ABIInternal` 与内联接管。
- [ ] **在 CI 对含 `.s` 文件的包运行 `go vet -asmdecl -framepointer`**：执行 `go vet -asmdecl -framepointer ./...`。出现偏移错配或未保存 `BP`/`R29` 告警即阻断合入；对含原始 `WORD`/`BYTE` 的 `arm64` 汇编额外审计是否触碰 `-8(RSP)`。
- [ ] **线上 `arm64` 触发 `runtime.fpTracebackPCs` 崩溃立即止血并定界**：注入 `GODEBUG=tracefpunwindoff=1` 临时关帧指针快速回溯恢复服务；随后核查 Go 版本是否早于修复 `#63830` 的 Go 1.22（或 1.21 回移植），并排查依赖库（如 `arrow-go`）是否含旧版 NEON 汇编。
- [ ] **排查 `arm64` 节点 `traceback did not unwind completely` 致命退出**：运行 `go version -m ./bin` 核查版本；若低于 Go 1.23.12 / 1.24.6 / 1.25.0 且存在帧长超 4,096 B 的函数（`objdump` 见双 `ADD` 弹栈），升级 Go 小版本消除双指令竞态。
- [ ] **审计跨语言/汇编取函数指针的身份比较**：检索对汇编或 `//go:linkname` 函数调用 `reflect.ValueOf(fn).Pointer()` 并比对固定 PC 的代码；若拿到 46 B `ABIWRAPPER` 地址导致失效，改用 `runtime.FuncForPC(pc).Name()`。
- [ ] **核对 `go tool compile -S` 确认栈增长序言分支与帧大小**：执行 `GOOS=linux GOARCH=amd64 go tool compile -S pkg.go | grep -A 8 'TEXT.*TargetFunc'`。热路径出现 `SUBQ` + `JCS`（帧超 4,096 B）时，将大局部数组改为对象池复用以避开高频 `StackBig` 检查与栈扩容。
- [ ] **遇到 `nosplit stack over 792 byte limit` 先查编译标志**：核对是否带 `-gcflags="all=-N -l"`、`-l` 或 `-race`；调试改用单包 `-gcflags="my/pkg=-N -l"` 避开撑爆标准库 `//go:nosplit` 链，自定义 `//go:nosplit` 超限时缩帧或去掉指令。
- [ ] **排查 `perf` 火焰图在手写汇编处断链**：`perf record -g --call-graph fp` 截断处核查 `TEXT` 是否带 `NOFRAME` 或将 `BP`/`R29` 挪作暂存；赋予非零帧大小由汇编器自动保存恢复帧指针。
- [ ] **修正 eBPF / `bpftrace` uprobe 读取 Go 1.17+ 参数全错**：撤除按 C System V 映射的 `arg0`–`arg5`；`amd64` 按 `RAX, RBX, RCX, RDI, RSI, R8, R9, R10, R11` 显式用 `reg("ax")` 读取，留意 `string` 占 2 槽、`slice` 占 3 槽。
- [ ] **撤除挂载在 Go 函数上的内核 `uretprobe`**：若挂载追踪器后目标进程报 `unknown caller pc` 崩溃，立即停用 `uretprobe`，改用 `go tool objdump` 定位所有 `RET` 指令偏移挂普通 `uprobe`。
- [ ] **排查 C 回调 Go 或 `fakecgo` 引发的栈清零脏数据**：在回调进入 Go 处检查 `X15` 是否为 0、`R14` 是否指向当前 `g`；禁止用户汇编直调 `<ABIInternal>` 符号跳过 `ABI0` 包装器。
- [ ] **评估以 Go 1.26 `simd/archsimd` 或 `cgo` 注解替换高维护代码**：对简单向量 `.s` 文件以 `GOEXPERIMENT=simd` 基准对比 `simd/archsimd`；对必走 `cgo` 的短 C 函数核验无逃逸无回调后加 `#cgo noescape` / `#cgo nocallback` 并升级 Go 1.26+ 降耗约 30%。

---

## 延伸阅读

本书相邻章节：
- 编译器前端词法语法、内联预算与 SSA 降级（`ABIInternal` 寄存器分配的上游）：[GS-01｜编译前夜｜从 .go 文件到 SSA：编译器前端怎么读你的代码](./01-compile-frontend.md)
- 逃逸分析图与变量留在栈帧还是上堆的判据：[GS-03｜编译前夜｜逃逸分析：为什么有的变量不上堆](./03-escape-analysis.md)
- `unsafe`、`cgo` 指针传递规则与单次调用开销微基准：[GS-04｜编译前夜｜unsafe、cgo 与 go:generate 背后](./04-directives-codegen.md)
- `stackPreempt` 协作抢占与 Go 1.14 `SIGURG` 信号异步抢占机制：[GS-12｜调度同步｜抢占、sysmon 与 netpoller](./12-preemption-sysmon.md)
- `morestack` 连续栈翻倍复制、指针修正与并发缩栈机制：[GS-19｜内存与GC｜栈的增长、收缩与复制](./19-stack-management.md)

兄弟书稿延伸阅读：
- CPU 寄存器、流水线与 L1 缓存硬件基础：[SRE-System · CPU 与缓存硬件基础](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)
- Linux 系统调用、eBPF uprobe 与内核栈切换底层机制：[SRE-System · 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)
- 线上 Go 服务运行时 GC 与调度器治理：[SRE-Runtime · Go 运行时 GC 与调度器](https://zyaochen.github.io/sre-runtime/02-go-runtime-gc-scheduler/)
- 生产环境持续剖析、帧指针回溯与 eBPF 采样体系：[SRE-Observability · 持续剖析与 eBPF](https://zyaochen.github.io/sre-observability/14-continuous-profiling-ebpf/)
- Go 生产运行时故障与堆栈排障实操演练：[SRE-Debugging-Labs · Go 协程泄漏与互斥锁饥饿](https://zyaochen.github.io/sre-debugging-labs/08-go-goroutine-leak-mutex-starve/)

---

## 参考文献

[1] Rob Pike. A Manual for the Plan 9 Assembler (1995) [https://9p.io/sys/doc/asm.html](https://9p.io/sys/doc/asm.html)

[2] The Go Authors. A Quick Guide to Go's Assembler (2026) [https://go.dev/doc/asm](https://go.dev/doc/asm)

[3] The Go Authors. Command Documentation: cmd/asm (2026) [https://pkg.go.dev/cmd/asm](https://pkg.go.dev/cmd/asm)

[4] The Go Authors. Command Documentation: cmd/vet (2026) [https://pkg.go.dev/cmd/vet](https://pkg.go.dev/cmd/vet)

[5] Austin Clements. Proposal: Create an undefined internal calling convention (#27539) (2018–2019) [https://github.com/golang/proposal/blob/master/design/27539-internal-abi.md](https://github.com/golang/proposal/blob/master/design/27539-internal-abi.md)

[6] Austin Clements et al. Proposal: Register-based Go calling convention (#40724) (2020) [https://github.com/golang/proposal/blob/master/design/40724-register-calling.md](https://github.com/golang/proposal/blob/master/design/40724-register-calling.md)

[7] The Go Authors. Go Internal ABI Specification: src/cmd/compile/abi-internal.md (2026) [https://github.com/golang/go/blob/master/src/cmd/compile/abi-internal.md](https://github.com/golang/go/blob/master/src/cmd/compile/abi-internal.md)

[8] The Go Authors. Go 1.7 Release Notes (2016) [https://go.dev/doc/go1.7](https://go.dev/doc/go1.7)

[9] The Go Authors. Go 1.17 Release Notes (2021) [https://go.dev/doc/go1.17](https://go.dev/doc/go1.17)

[10] The Go Authors. Go 1.18 Release Notes (2022) [https://go.dev/doc/go1.18](https://go.dev/doc/go1.18)

[11] The Go Authors. Go 1.19 Release Notes (2022) [https://go.dev/doc/go1.19](https://go.dev/doc/go1.19)

[12] The Go Authors. Go 1.21 Release Notes (2023) [https://go.dev/doc/go1.21](https://go.dev/doc/go1.21)

[13] The Go Authors. Go 1.22 Release Notes (2024) [https://go.dev/doc/go1.22](https://go.dev/doc/go1.22)

[14] The Go Authors. Go 1.24 Release Notes (2025) [https://go.dev/doc/go1.24](https://go.dev/doc/go1.24)

[15] The Go Authors. Go 1.26 Release Notes (2026) [https://go.dev/doc/go1.26](https://go.dev/doc/go1.26)

[16] The Go Authors. Go Runtime Source: src/runtime/textflag.h (2026) [https://github.com/golang/go/blob/master/src/runtime/textflag.h](https://github.com/golang/go/blob/master/src/runtime/textflag.h)

[17] The Go Authors. Go Runtime Source: src/internal/abi/stack.go (2026) [https://github.com/golang/go/blob/master/src/internal/abi/stack.go](https://github.com/golang/go/blob/master/src/internal/abi/stack.go)

[18] The Go Authors. Go Runtime Source: src/runtime/stack.go (2026) [https://github.com/golang/go/blob/master/src/runtime/stack.go](https://github.com/golang/go/blob/master/src/runtime/stack.go)

[19] The Go Authors. Go Compiler Source: src/cmd/internal/obj/x86/obj6.go (2026) [https://github.com/golang/go/blob/master/src/cmd/internal/obj/x86/obj6.go](https://github.com/golang/go/blob/master/src/cmd/internal/obj/x86/obj6.go)

[20] The Go Authors. Go Runtime Source: src/runtime/cgocall.go (2026) [https://github.com/golang/go/blob/master/src/runtime/cgocall.go](https://github.com/golang/go/blob/master/src/runtime/cgocall.go)

[21] The Go Authors. Go Runtime Source: src/runtime/asm_amd64.s (2026) [https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s](https://github.com/golang/go/blob/master/src/runtime/asm_amd64.s)

[22] H. J. Lu, Michael Matz, Milind Girkar, Jan Hubička, Andreas Jaeger, Mark Mitchell. System V Application Binary Interface: AMD64 Architecture Processor Supplement (2026) [https://gitlab.com/x86-psABIs/x86-64-ABI/-/raw/master/x86-64-ABI/low-level-sys-info.tex](https://gitlab.com/x86-psABIs/x86-64-ABI/-/raw/master/x86-64-ABI/low-level-sys-info.tex)

[23] Thea Heinen (Cloudflare Engineering). How we found a bug in Go's arm64 compiler (2025) [https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/](https://blog.cloudflare.com/how-we-found-a-bug-in-gos-arm64-compiler/)

[24] Nick Ripley. Debugging a Go runtime crash: the one-instruction window (2024) [https://nsrip.com/posts/oneinstruction.html](https://nsrip.com/posts/oneinstruction.html)

[25] Nick Ripley (Go Issue #63830). runtime/trace: frame pointer unwinding crash on arm64 during async preemption (2023) [https://github.com/golang/go/issues/63830](https://github.com/golang/go/issues/63830)

[26] Nick Ripley. Don't clobber the frame pointer (2024) [https://nsrip.com/posts/clobberfp.html](https://nsrip.com/posts/clobberfp.html)

[27] Nick Ripley (Apache Arrow Go PR #170). fix: don't clobber saved frame pointer in arm64 assembly functions (2024) [https://github.com/apache/arrow-go/pull/170](https://github.com/apache/arrow-go/pull/170)

[28] Go Issue #78934. runtime: use ABIInternal convention in cgocallbackg (2026) [https://github.com/golang/go/issues/78934](https://github.com/golang/go/issues/78934)

[29] Go Issue #69813. cmd/compile: syscall.Syscall15: nosplit stack over 792 byte limit (2024) [https://github.com/golang/go/issues/69813](https://github.com/golang/go/issues/69813)

[30] bpftrace Issue #2547. Support golang1.17+ arguments (2023) [https://github.com/bpftrace/bpftrace/issues/2547](https://github.com/bpftrace/bpftrace/issues/2547)

[31] draveness. Go 语言设计与实现 [books] (2020) [https://draven.co/golang/](https://draven.co/golang/)

[32] Changkun Ou / golang.design. Go 语言底层原理剖析 [books] (2026) [https://golang.design/under-the-hood/](https://golang.design/under-the-hood/)

---

上一篇：[GS-01｜编译前夜｜从 .go 文件到 SSA：编译器前端怎么读你的代码](./01-compile-frontend.md) · [目录](./README.md) · 下一篇：[GS-03｜编译前夜｜逃逸分析：为什么有的变量不上堆](./03-escape-analysis.md)
