# Go 源码长卷 · 单命令探针集（`probes/`）

本目录提供 6 条单命令探针，使用本机 `go` 工具链直接观察《Go 源码长卷》中的值头布局、逃逸分析、边界检查消除（BCE）、GC 追踪、数据竞争检测与汇编内联/defer 行为。所有脚本均在 `mktemp -d` 临时目录编译运行并自动清理，不污染仓库。

> 说明：`probes/` 用于机制层面的可复现观察，不是正文示意算例的基准复算脚本；不同 Go 版本与 CPU 架构输出细节可能略有差异。

## 探针清单

| 脚本 | 观察机制 | 所需工具链 | 对应篇目 |
|---|---|---|---|
| `bash probes/01-header-sizes.sh` | `unsafe.Sizeof` 观测 slice / string / interface / map / chan 头部字节数 | `go` | GS-05, GS-06, GS-07 |
| `bash probes/02-escape-analysis.sh` | `go build -gcflags='-m=2'` 观察栈分配 vs 堆逃逸决策原因 | `go` | GS-03 |
| `bash probes/03-bce-ssa.sh` | `go build -gcflags='-d=ssa/check_bce/debug=1'` 观察边界检查消除 | `go` | GS-01, GS-05 |
| `bash probes/04-gctrace.sh` | `GODEBUG=gctrace=1` 对比 `GOGC=100` 与 `GOGC=400` 触发频次与停顿 | `go` | GS-17, GS-18 |
| `bash probes/05-race-detector.sh` | `go run -race` 触发并定位跨 goroutine 非同步数据竞争 | `go`（需 cgo） | GS-14, GS-22 |
| `bash probes/06-objdump-defer.sh` | `go tool objdump` 观察小函数内联与 open-coded `defer` 生成代码 | `go` | GS-02, GS-08 |
