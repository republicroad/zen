# feel — FEEL 表达式引擎（Zig · PEG）

用 Zig 以 **Packrat PEG**（TODO.md「候选：Zig PEG」路线 A）实现 FEEL（DMN 1.5）
核心表达式子集的解析与求值。本分支（`dev/zig`）为独立裸分支，不包含上游 Rust 引擎代码；
设计依据见 [docs/feel-in-zig.md](docs/feel-in-zig.md) 与 [docs/expression-engines.md](docs/expression-engines.md)。

> **状态**：里程碑 2（语义收口：量词、函数字面量与递归、Unicode 码点长度、深度防护、
> 源码级诊断）已完成。面向 **Zig 0.16.0**（std.Io 新 API），本机验证：
> `zig build test` **30/30 通过**（136 个表驱动用例 + 单元测试），CLI 端到端 20+ 例：
>
> ```bash
> zig build test          # 一致性测试套件
> zig build run -- "1 + 2 * 3"                 # => 7
> zig build run -- "{f: function(n) if n <= 1 then 1 else n * f(n - 1), r: f(5)}.r"   # => 120
> zig build run -- "for x in [1, 2, 3] return x * 2"                                  # => [2, 4, 6]
> ```
>
> 后续里程碑（M3 decimal → M4 时间 → M5 函数库+unary → M6 一致性 → M7 VM）：
> 见 [docs/feel-roadmap.md](docs/feel-roadmap.md)。

## 里程碑 1 支持范围

- 字面量：数字（f64 占位）、字符串（双引号为主，兼容单引号；`\n \r \t \\ \"` 转义）、
  `true` / `false` / `null`、反引号含空格名称 `` `first name` ``
- 运算符：`+ - * / **`、一元 `-`/`+`、比较 `= != < <= > >=`、`and` / `or`（三值逻辑）、
  `between`、`in`（列表 / 区间）、区间字面量 `[a..b]` `(a..b]` 等
- `if/then/else`（else 强制，条件为 null 走 else）
- context `{a: 1, b: a + 1}`、list `[1, 2, 3]`（**1-based 索引**）、导航 `a.b.c`、索引 `a[1]`
- 内置函数（名称含空格，按 `string length(x)` 形式调用）：
  `abs` `min` `max` `floor` `ceiling` `round` `sum` `not` `string length` `upper case` `lower case`
- FEEL 空值语义：算术/比较/导航遇 null 传播为 null；`null = null` 为 `true`；
  除零为 null；未知变量为 null

## 明确未实现（后续里程碑）

函数字面量/闭包、`for...return` / `some` / `every`、decimal 数值（当前 f64 占位，
与 FEEL 的 decimal 语义存在精度偏差）、时间类型与 `@"..."` 字面量（已识别、报不支持）、
unary tests、DMN TCK 语料接入。

## 布局

```
src/
├── feel.zig      库根（re-export + evaluate 高层 API + 测试聚合）
├── main.zig      CLI
├── token.zig     Token 种类
├── lexer.zig     手写单遍词法器（零拷贝切片 + span）
├── peg.zig       Packrat 引擎基础（规则枚举 / 记忆化表 / GrowList）
├── parser.zig    FEEL 文法（PEG 规则直译 + (rule, pos) 记忆化）
├── ast.zig       Arena 分配的 tagged-union AST
├── value.zig     运行时值 + 打印
├── env.zig       变量环境
├── interp.zig    树遍历解释器（null 传播 / 三值逻辑 / 内置函数）
└── tests.zig     表驱动一致性用例
```
