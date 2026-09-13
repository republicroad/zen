# 用 Zig 实现 FEEL：注意事项与实施步骤

> 整理日期：2026-09。基于本会话对 FEEL 规范语义（DMN 1.5）与 Zig 工程生态的分析，
> 与 [TODO.md](../TODO.md)「候选：Zig PEG Parser」章节同源但目标语言不同：本章对标 **FEEL 规范**而非 zen 文法。
> 关联文档：[expression-engines.md](expression-engines.md)、[closures-in-host-languages.md](closures-in-host-languages.md)。

## 〇、与 TODO.md Zig 候选的本质区别

TODO.md 的 Zig PEG 候选对标的是 zen-expression 文法（自己定的文法）；FEEL 有**外部规范和一致性套件**——这既是约束也是红利：DMN TCK 免费提供一套可执行测试语料。

## 一、先决决策：范围比实现更早定型

开工前必须定三件事：

1. **FEEL 版本与符合级别**：建议锚定 DMN 1.5（formal/24-01-01，当前正式版）。表达式引擎独立使用时目标应是「FEEL CL3 级表达式语义」，但函数库可以分期（见步骤）。
2. **要不要 unary tests 层**：如果目标是喂决策表（对标 zen `unary.rs` 场景），unary tests 必做，且它有独有怪癖——`-` 表示恒真、`not(2,3)` 否定、逗号析取、`?` 引用输入值；如果只做通用表达式，可裁掉。
3. **与 zen 生态的关系**：独立语言项目（只对拍 TCK），还是未来替换 zen-expression 的路线（还要对拍 zen 语料）。这决定 Phase 0 的语料构成。

## 二、FEEL 语义 → Zig 机制的映射（注意事项）

### 1. null 传播与三值逻辑 —— FEEL 对 Zig 最友好的一点

FEEL「没有任何错误机制，一切失败返 null」：跨类型比较、访问不存在的 context key、数组越界、算术含 null，全部返 null。这比 Rust 端逐层错误 enum 简单得多——求值函数签名就是 `!Value`（error union 只留给真正致命的：栈溢出、内存耗尽、迭代上限），null 传播是**值层短路**：每个运算先检查操作数是否 null，是则直接返 null。三值逻辑（true/false/null，SQL 风味）随之自然：`if` 条件为 null 走 else。

唯一要小心的是工具链：intellisense/诊断需要**带 span 的错误载荷**，Zig error 无载荷 → 诊断走旁路结构体（TODO.md「Zig 重写引擎」风险 #5 的手法）。但 FEEL 场景诊断比 zen 少一层（不用保真 NodeError JSON 信封）。

### 2. 值模型与内存策略 —— Phase 1 第一周定型

FEEL 值域：null、number（decimal）、string、boolean、date/time/duration（两种）、range、list、context、function。Zig 实现是 tagged union，真正的决策是**内存策略**（TODO.md 风险 #6 同款）：

- **per-eval arena + 值不可逃逸**：FEEL 规范上无副作用、值语义不可变，求值树天然活在一次求值的生命周期内——arena 的甜点区，与 zen 的 bumpalo + `Isolate` reset 复用同构，而 Zig 的 `std.heap.ArenaAllocator` 是一等公民。代价：求值结果返回给宿主前要深拷贝出 arena（或只允许 JSON 兼容值逃逸）。
- **侵入式引用计数**：值可逃逸、可共享，但 FEEL context 嵌套深，计数开销和泄漏纪律成本高。
- 建议：**arena 优先**——FEEL 的纯度语义让你比 Rust 版 zen 更少需要共享值。

### 3. decimal —— 最大的单点依赖决策

FEEL number 是 decimal（KIE 按 IEEE 754-2008 Decimal128、34 位精度；Camunda 用任意精度 BigDecimal）。Zig 没有现成 decimal 库，TODO.md 风险 #1 的判断原样适用：**f64 替代 = 对拍全炸**。三个选项：

| 选项 | 说明 |
|---|---|
| C 互操作 decNumber | IBM 参考实现，语义最正 |
| mpdec | 快，注意 LGPL 授权 |
| 自研固定 128 位 | TODO.md 估算 +2 周，Decimal128 语义足够 FEEL |

zig-monorepo.md 第三节的「build option + `addImport` 切换后端」设计正是为这个场景写的——用 `mpdec | builtin` 编译期开关，源码零改动换实现。这是 Zig 相对 Rust 真正占优的点。

### 4. 时间类型 —— 正确性最大的坑

FEEL 的 date、time（带时区偏移）、date-time、years-months-duration、days-time-duration 是**一等类型**且函数库重度依赖（这是 FEEL 和 zen-expression 最大的语义差：zen 用 `d()` 函数家族模拟，FEEL 是类型系统的一部分）。

- TODO.md 风险 #14 把 tzdata 列为「两座小山」之一：建议一期只支持**固定时区偏移**（规范字面量 `@"2024-01-15T10:00+08:00"` 不需要 tz 数据库），二期再上 tzdata 解析。
- duration 的两种（年月 vs 日时）不能混算，规范有明确规则，实现时要分开类型。

### 5. 闭包与函数字面量 —— Zig 的真实短板

FEEL 有匿名函数字面量 `function(a, b) a + b`，可捕获外层 context。Zig 没有闭包——需要**显式环境链**（每个函数值携带 `*const Env` 指针，求值时沿链查名）。好消息是 FEEL 函数体是单表达式、无语句，环境链很短；坏消息是宿主回调场景（若未来开放自定义函数）比 Rust 的 trait object 更绕。详见 [closures-in-host-languages.md](closures-in-host-languages.md)。

### 6. 函数库 —— 面积最大但机械

FEEL 规范内置函数 100+（数值、字符串、布尔、列表、context、时间、转换七类）。Zig 的对应机制：**comptime 生成注册表**——函数名/签名/实现写成 comptime 数据表，编译期生成 enum + 完美哈希或 nohash 查表，运行时零构建成本（等价于 zen 的 `InternalFunction` 枚举 + thread_local 表，但更纯粹）。注意 FEEL 函数名**带空格**（`string length(x)`）与驼峰双写法并存，查表要归一化。

### 7. 词法层 FEEL 特有的细节

反引号名字可含空格（`` `first name` ``）、`@...` 临时字面量、点导航 `.start`/`.end`（range 是一等值，可访问属性）、unary tests 的 `-` 恒真。这些在 zen 文法里都没有或形态不同，**照规范实现而非照 zen 移植**。

### 8. 工程项（TODO.md 风险清单直接复用）

- **版本钉死**：Zig pre-1.0，`minimum_zig_version` 写进 `build.zig.zon`，CI 锁版本，升级独立任务（风险 #13）。外部依赖面 = decimal 一项，URL+哈希锁定，离线可 vendor（zig-monorepo.md 7.3：生态不成熟对本项目风险趋近于零）。
- **ReleaseFast 整数 UB**（风险 #3）：FEEL decimal 大部分避开整数溢出，但列表索引、`for` 循环边界、span 计算要用 saturating/wrapping + 前置范围检查。
- **fuzzing 从第一天开**：Zig 内置 `std.testing.fuzz` 打 lexer/parser，崩溃样本回灌语料。
- **绑定红利**：如果这个 FEEL 引擎要被 Go/Java/Swift 宿主消费，Zig 的 C ABI 导出是零摩擦的（`export fn`），比 Rust uniffi/napi 手工链短得多——TODO.md 风险 #11 说 Rust 绑定占 40% 工时，Zig 这块天然便宜，Go + cgo 最顺。

## 三、实施步骤

复用 TODO.md 的 A→C 渐进路线骨架，按 FEEL 语义重排优先级（解释器先行——feel-scala 验证过的路线，expr-lang 的 v1.0→v1.2.0 演进也证明字节码 VM 应后置）：

| 阶段 | 内容 | 退出标准 |
|---|---|---|
| **Phase 0**（1 周） | 范围决策（版本/符合级别/unary 取舍）；从 DMN 1.5 规范提取 EBNF 文法；把 DMN TCK 的 FEEL 用例转成 JSON conformance 语料；`build.zig.zon` 骨架 + 版本钉死 | 语料冻结、文法定稿 |
| **Phase 1**（1 周） | 手写单遍 lexer：零拷贝切片 + `u32` span、反引号名字、`@` 临时字面量；`ArenaAllocator` per-parse | TCK 词法相关用例 + zen lexer 语料（若做对拍）逐 token 一致；fuzz 无崩溃 |
| **Phase 2**（1~2 周） | Parser：递归下降 + Pratt 优先级爬升（路线 C 直上，FEEL 运算符优先级表比 zen 短）；AST 全 arena；错误带 span 支持恢复解析（容错 AST 服务于诊断） | TCK 语法用例 AST 对拍全绿 |
| **Phase 3**（1~2 周） | 值模型 + **AST 解释器**（先不编译字节码）：tagged union、null 传播短路、三值逻辑、context/list 语义、`for...return`、`some/every satisfies`、context 字面量、if-then-else（else 强制） | TCK 核心语义用例全绿 |
| **Phase 4**（2~3 周） | **decimal + 时间两座山**：decimal 后端（decNumber 互操作或自研 Decimal128）；五种时间类型 + 两种 duration 分型；一期固定时区偏移 | TCK 数值/时间用例全绿；与 rust_decimal 对拍舍入一致 |
| **Phase 5**（2 周） | 内置函数库分期落地：数值→字符串→列表→context→转换→时间；comptime 注册表 | 按函数对照 TCK（如 `0050-feel-abs-function`）逐函数验收 |
| **Phase 6**（1 周，可选） | unary tests 层：隐式主语、`-` 恒真、`not(...)`、逗号析取、`?` 输入引用；若服务决策表则用 zen `unary.rs` 行为作第二基准 | 决策表条件语料全绿 |
| **Phase 7**（1 周） | 一致性度量：全量跑 DMN TCK，出具符合度报告；差分测试 vs feel-scala（或 vs zen）钉住行为漂移 | 达到声明的符合级别 |
| **Phase 8**（按需） | 性能战役：AST 解释 → 字节码 VM（抄 zen/expr 作业：opcode 紧凑 dispatch、常量池、arena reset 复用）；对标 zen 基准 ±30% | benchmark/manifest.json 场景达标 |

**关键路径约 9~11 周**（unary 裁掉、时间类型只做固定偏移可压到 7~8 周）。TODO.md 那份 6-8 周估的是「zen 文法子集」，FEEL 多出来的是时间类型系统和百级函数库，多 2~3 周是合理溢价。

## 四、与现有资产的衔接

- **语料交叉**：zen 的 unary 语料 ↔ FEEL unary tests 同源（zen unary 文法是 FEEL 直系），TCK 用例可反向喂给 zen 的 conformance（呼应 [ROADMAP.md](../ROADMAP.md) 轨道二的对拍 harness）。
- **复用决策模板**：TODO.md Zig PEG 章节的「待定决策点」三条（语法兼容度/数值语义/路线确认）原样适用于本项目，只是答案偏向「完全对齐 FEEL 规范 + decimal 必选 + 接受渐进」。
- **不建议先做的**：动态函数注册（FEEL 规范函数集固定，zen Level 2 fork 的诉求在 FEEL 场景不存在）、SIMD/寄存器 VM（Phase 8 之前都是过早优化）。

## 五、一句话总结

FEEL 的「无错误机制 + 值不可变 + 无语句」三条规定恰好命中 Zig 的舒适区，比把 zen-engine 全量搬 Zig（TODO.md 风险清单的情景）风险小得多；真正的硬仗只有两处——**decimal 后端选型**和**时间类型语义**，其余都是工程量问题。

## 六、来源

- FEEL 语义与值模型：Camunda FEEL 文档（https://docs.camunda.io/docs/components/modeler/feel/）、KIE FEEL 手册（https://kiegroup.github.io/dmn-feel-handbook/）、OMG DMN 1.5（https://www.omg.org/spec/DMN/1.5/About-DMN/）
- DMN TCK 语料：https://github.com/dmn-tck/tck
- Zig 工程风险：本仓库 [TODO.md](../TODO.md)「候选：Zig 重写 ZEN Engine — 关键注意事项」、[zig-monorepo.md](../zig-monorepo.md)（decimal 后端切换设计、包管理与版本钉死）
- zen-expression 对照实现：本仓库 `core/expression`（unary 文法、arena、opcode VM）
