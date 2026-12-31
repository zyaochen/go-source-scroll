# Go 源码长卷

一本按「机制 → 源码 → 演进」三步讲清 Go 从 1.0 到 1.26 的手绘读本。

正文在 [`book/`](book/README.md)，从总览 GS-00 读起。在线阅读：<https://zyaochen.github.io/go-source-scroll/>；本地预览：`pip install -r docs-site/requirements.txt && mkdocs serve`。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

## 这本书在做什么

Go 在 1.0 只承诺「简单的并发 + 快的编译」，十六年里真正在变化的是它如何把 goroutine、channel、map、GC 这些抽象一步步改写成好用的运行时。

这本书的目标很朴素：让你读完一个语法特性，就知道它在 `runtime/` 里对应哪段代码、是哪个版本改的、为什么改。

- **22 篇正文 + 1 篇总览**，五阶段：编译前夜 → 语言机制 → 调度同步 → 内存与 GC → 工具链与演进
- **199 张手绘 SVG**（每篇 9 张 + 总览 1 张，统一由 [sketch-figure](https://github.com/zyaochen/skills) 引擎在 spec 上确定性生成，禁止 `<foreignObject>` 与外链字体）
- **78 起公开事故**与 **6 条单命令探针**（[`probes/`](probes/README.md)：用本机 `go` 直接观察值头布局、逃逸分析、BCE、GC 追踪、数据竞争与 `objdump`）
- **约 700 条一手引用**，全部来自 go.dev、github.com/golang/go、官方 proposal、官方博客与一线工程团队复盘

它不谈「Go 怎么用」——市面上这类书很多。它只关心：当你写 `for _, v := range items` 时、写 `go func()` 时、写 `map[string]*T` 时，背后的运行时在做什么、过去十六年经历过哪些关键替换、下一次替换会改成什么样。

## 它建立在两本公开底书之上

- [draveness · Go 语言设计与实现](https://draven.co/golang/)（2020 年停更，对应 Go 1.14 前后）
- [golang.design · Go 语言底层原理剖析](https://golang.design/under-the-hood/)（持续更新到 Go 1.26）

本书重写了其中主线，逐条对齐到 Go 1.26.1 源码与官方 release note；两本原书没覆盖的（Swiss Table、Green Tea GC、泛型逃逸副作用、模块攻防、PGO、TSan v2→v3）按一手 issue / proposal / 官方博客续写。

## 目录结构

| 路径 | 内容 |
|---|---|
| `book/README.md` | GS-00 总览与阅读路径 |
| `book/NN-slug.md` | 第 NN 篇正文，文件名编号与标题里的 `GS-NN` 一致 |
| `book/assets/NN-slug/fig-KK.svg` | 配图 SVG（已生成可直接用） |
| `figures/NN-slug/KK.json` | 配图 spec：一句判断句标题、要素、数字与来源 |
| `probes/` | 单命令编译器/运行时探针，说明见 [`probes/README.md`](probes/README.md) |
| `book.json` | 篇号前缀、阶段名与门禁阈值 |
| `tools/check_book.py` | 全书门禁：标题格式、引用一一对应、配图标题对账、Runbook 清单、篇幅与禁用词 |
| `tools/build_figures.py` | 从 spec 生成 SVG；`--check` 校验已提交的 SVG 是否与 spec 一致 |
| `mkdocs.yml`、`docs-site/` | 在线阅读站配置、构建钩子与锁定依赖 |

## 怎么本地构建

```bash
python3 -m unittest discover -s tools     # check_book 单测
python3 -m unittest discover -s docs-site # MkDocs 构建钩子单测
python3 tools/check_book.py --all         # 全部 Markdown 门禁检查
python3 tools/build_figures.py --check    # 配图 spec ↔ SVG 一致性
```

## 限制

- 所有事实都用公开来源。「公开事故」标【公开事故】、给复盘链接；「按机制构造的算例」标【示意】，参数与算式在正文给出；`probes/` 仅作机制层面的可复现观察，不替代真实负载压测。
- 微基准实测环境统一标在每篇第 4/6 章（多为 Go 1.26.1，darwin/arm64 + Apple M4 Pro），不替代真实负载压测。
- 版本号是本书最敏感的一类事实。如果你发现过期或写错的版本号，开 Issue 就行。

## 许可

[MIT](LICENSE)。文中引用的标准文档、官方 proposal、论文与公开技术博客，版权归原作者所有。
