# docs：表达式与闭包实现知识库

> 整理日期：2026-09。本目录收录围绕本仓库（zen / zen-expression）展开的表达式语言与闭包实现专题分析，
> 内容源自 2026-09 的源码取证（v2.0.2）与外部官方文档调研。Zig 相关路线的整体定位见根目录
> [TODO.md](../TODO.md)（候选章节）与 [ROADMAP.md](../ROADMAP.md)（正式路线图，Zig 路线已排除出排期）。

| 文档 | 内容 |
|---|---|
| [expression-engines.md](expression-engines.md) | FEEL / zen-expression / expr-lang 三方核心设计对比：出身定位、九维对比表、六个关键差异展开（unary 文法血缘、执行架构、decimal、错误语义、类型系统、安全模型）、对 ROADMAP 轨道二/三的启示 |
| [feel-in-zig.md](feel-in-zig.md) | 用 Zig 实现 FEEL 的先决决策、语义→Zig 机制映射八点（null 传播、值模型、decimal、时间类型、闭包等）、Phase 0~8 实施步骤与退出标准（关键路径约 9~11 周） |
| [feel-roadmap.md](feel-roadmap.md) | FEEL-in-Zig 里程碑路线图 M2~M7：M1 完成度对照主计划、语义收口/decimal/时间/函数库+unary tests/一致性/字节码 VM 各里程碑的范围与退出标准、待定决策点 |
| [feel-m5-plan.md](feel-m5-plan.md) | M5 详细执行计划：注册表重构、五批次函数清单（DMN 1.5 约 87 个逐项打勾）、unary tests 层与交叉对拍、决策点 D6/D7、估时 3.5~4 周 |
| [feel-m63-plan.md](feel-m63-plan.md) | M6.3 符合度冲刺计划：1201 个 TCK 失败用例的九类根因归类、六批次修复方案（duration 算术、类型传播、in 区间列表、date/time 补全、context 补全、lambda 调试）+ regex 可后移，目标 67.2% → 80% |
| [feel-m63-continued.md](feel-m63-continued.md) | M6.3 续轮：component-aware expected 提取修复（~100 用例）、空 expr 跳过、date and time date-only 重载、context 多词 key、列表过滤语法，估时 7.5 天 |
| [feel-m63-exec.md](feel-m63-exec.md) | M6.3 精确执行计划：基于 1201 个失败用例的子类归因（context 传播 125、duration 44、in 比较形式 28、equality 47、for-loops 17），四批次修复目标 75.4% |
| [feel-m7-plan.md](feel-m7-plan.md) | M7 执行计划（已完成）：corpus 提取失配取证（`<list>/<component>` 值不支持导致错位配对，67.2% 为低估值）、tck2json 重写、datetime/in/迭代补全，实测 67.2% → 85.1% |
| [feel-m8-plan.md](feel-m8-plan.md) | M8 执行计划（已完成）：最小时区表（EU/AU DST + 历史覆盖项）、自研 XPath regex 引擎、Range 一等值与 `instance of`、杂项语义，实测 85.1% → 91.0%；剩余 290 失败构成与天花板分析 |
| [closures-in-host-languages.md](closures-in-host-languages.md) | 为 DSL 实现闭包时 Zig / Rust / Go / Java 各自的重难点：四种打法（原生直捕 / trait object / closure as data / 消函数化）、对比总表、现实印证（zen 假闭包与 expr 字节码谓词的原因） |
| [closures-at-runtime.md](closures-at-runtime.md) | 主流语言运行时闭包的字节码与汇编机制：V8 context、Lua open/closed upvalue、CPython cell、C# display class、Java invokedynamic、GHC 极端形态、汇编层五种形状总表、映射回表达式引擎 |
| [closures-in-c-cpp-ts.md](closures-in-c-cpp-ts.md) | C / C++ / TS 闭包实现：C 的三条手搓路线（ctx 参数约定、Apple Blocks、GCC 栈蹦床）、C++ 编译期 flat closure 与 `std::function` 类型擦除、TS 的降级闭包变换（`_this` 捕获、`_loop` 辅助函数、async 状态机） |

## 阅读顺序建议

- 关心**引擎选型/基准对比**：expression-engines.md → ROADMAP.md 轨道三
- 关心**Zig 候选落地**：feel-in-zig.md → TODO.md Zig 候选章节 → zig-monorepo.md
- 关心**表达式 DSL 的闭包设计**：closures-in-host-languages.md → closures-at-runtime.md → closures-in-c-cpp-ts.md（闭包三篇）
