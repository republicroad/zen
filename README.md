# feel — FEEL 表达式引擎（Zig · PEG）

用 Zig 以 **Packrat PEG**（TODO.md「候选：Zig PEG」路线 A）实现 FEEL（DMN 1.5）
核心表达式子集的解析与求值。本分支（`dev/zig`）为独立裸分支，不包含上游 Rust 引擎代码；
设计依据见 [docs/feel-in-zig.md](docs/feel-in-zig.md) 与 [docs/expression-engines.md](docs/expression-engines.md)。

> **状态**：里程碑 3（自研 **decimal128** 数值后端）已完成。面向 **Zig 0.16.0**，本机验证：
> `zig build test` **35/35 通过**（decimal 默认后端；`-Duse-f64-numbers=true` f64 对照后端同绿），
> CLI 端到端 20+ 例：
>
> ```bash
> zig build test                          # 35/35（decimal 后端）
> zig build test -Duse-f64-numbers=true   # 35/35（f64 对照后端）
> zig build run -- "0.1 + 0.2"            # => 0.3（不再是 0.30000000000000004）
> zig build run -- "1 / 3"                # => 0.3333333333333333333333333333333333（34 位，half-even）
> zig build run -- "19.99 + 0.01"         # => 20
> ```
>
> decimal128 设计：`i128 系数 × 10^i32 指数`，34 位有效数字，**half-even 舍入**（对齐
> rust_decimal），指数窗为调整后指数 ∈ [-6176, 6144]（溢出 → null，下溢 → 0，有意偏离
> IEEE 的无 subnormal 简化）。`1 / 3 * 3 = 0.999…9`（34 位）是规范内行为。
>
> 后续里程碑（M4 时间 → M5 函数库+unary → M6 一致性 → M7 VM）：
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
