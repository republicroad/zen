# 表达式引擎核心设计对比：FEEL / zen-expression / expr-lang

> 整理日期：2026-09。zen-expression 部分基于本仓库（v2.0.2，HEAD `adf7cdf`）源码逐文件取证；
> FEEL 与 expr-lang 部分以官方文档/规范/发布记录为准（来源见文末）。
> 关联文档：[feel-in-zig.md](feel-in-zig.md)、[closures-in-host-languages.md](closures-in-host-languages.md)、根目录 [ROADMAP.md](../ROADMAP.md)。

## 一、一句话定位

三者的出身决定了全部设计分歧：

| 引擎 | 出身 | 核心目标 |
|---|---|---|
| **FEEL**（Friendly Enough Expression Language） | OMG DMN 规范的一部分（当前正式版 1.5，formal/24-01-01） | 跨厂商可移植、业务人员可读；性能不是规范关注点 |
| **zen-expression** | JDM 决策引擎的内置语言（本仓库 `core/expression`） | 为"微秒级决策"做极致工程化：arena 内存 + 字节码 VM |
| **expr-lang**（expr-lang/expr，原 antonmedv/expr） | Go 生态嵌入式表达式库 | 零成本绑定 Go 原生类型，配置化动态规则 |

## 二、核心设计对比

| 维度 | FEEL (DMN 1.5) | zen-expression (Rust) | expr-lang (Go) |
|---|---|---|---|
| 执行架构 | AST 解释器（feel-scala 等主流实现） | lexer→parser→编译 33 条 opcode→栈式 VM | 优化编译器→字节码 VM（v1.2.0 起弃用解释模式） |
| 数字语义 | 单一 number 类型 = decimal（Camunda 用 BigDecimal 任意精度；KIE 按 IEEE 754-2008 Decimal128、34 位精度） | rust_decimal 128 位 Decimal，可选 arbitrary_precision | Go 原生 int/float 分离，**无 decimal** |
| 日期/区间 | **一等类型**（date/time/duration/range 可直接运算，区间可取 `.start/.end`） | 非 base 变体，经 `Dynamic` 承载（`d()` 构造 VmDate、`[a..b]` 产 VmInterval）；静态类型层有对应 Date/Interval | 无，靠 `time.Time` 方法调用 |
| null/错误 | **全语言 null 传播**：任何失败返 null，无错误机制，三值逻辑 | enum 错误逐层嵌套，失败即报错；`forbid(unsafe_code)` + maths-nopanic | 运算符级 null 安全：`?.`（v1.9）/ `??`（v1.12）+ Go error |
| 类型检查 | 语言动态；类型来自 DMN 层的输入数据定义 | crate 内置推断（intellisense 逐节点算 TypeInfo）+ engine 层 policy lint | **三者最强**：`expr.Env()` 编译期静态检查，`AsBool` 等约束返回类型 |
| 函数扩展 | 规范内置（100+），扩展走 DMN 引擎层 | **固定枚举编译期绑定**，写错函数名直接编译失败，不可动态注册 | 开放注册：`expr.Function()` 带签名免反射、`ConstExpr` 编译期折叠、运算符重载 |
| 闭包 | function 字面量，真闭包 | 伪闭包：内联循环字节码 + `Pointer(depth)`，只能捕获迭代项 | 真 lambda，`#` 谓词 + `let` 捕获 |
| 并发模型 | 实现各自处理 | **单线程假设**（Isolate 复用 arena，非线程安全） | 编译产物不可变、**官方保证并发安全** |
| 生态锚点 | Camunda/Drools + DMN TCK 一致性套件 | gorules zen 全家桶（Node/Python/UniFFI/WASM 绑定） | Google、Uber、ByteDance、Argo、OTel Collector |

### zen-expression 设计要点速查（本仓库取证）

- **架构管线**：`core/expression/src/isolate.rs`（L118-135）串起 lexer→parser→compiler→VM；编译产物 `Arc<[Opcode]>`（33 个变体，`src/compiler/opcode.rs` L17-70）；栈式 VM（`src/vm/vm.rs`）。
- **内存策略**：bumpalo arena 零拷贝（`Node<'a>` 借用源码切片，`src/parser/ast.rs`），`Isolate` 每次运行前 `bump.reset()` 整体回收；递归防溢出用 stacker（`recursive` crate），非数值深度上限。
- **双文法**：`parser/standard.rs`（全表达式）+ `parser/unary.rs`（决策表条件，隐式 `$` 主语）。
- **值模型**：`core/types/src/variable/mod.rs` L37-45，`Variable { Null, Bool, Number(Decimal), String, Array, Object, Dynamic }`；日期/区间经 `Dynamic` 承载（`VmDate`/`VmInterval`）。
- **函数体系**：固定枚举（InternalFunction 35 个 + Deprecated 14 + Closure 8 + DateMethod 29）+ thread_local 运行时分发；编译期名字解析，未知名即 `UnknownBuiltIn` 编译错误。
- **闭包**：`compiler.rs` L211-220 `closure_aliases` 栈 + `Pointer(depth)` 词法寻址；高阶函数（all/some/filter/map 等 8 个）编译为内联循环字节码。
- **类型层**：`intellisense/type_provider.rs` 对 AST 自底向上算 TypeInfo；engine 的 policy lint（`core/engine/src/policy/linter/`）是其消费方。

## 三、关键差异展开

### 1. zen 的 unary 文法就是 FEEL unary tests 的直系移植

FEEL 把决策表条件定义为三层文法之一（unary tests / simple / full expressions）——隐式主语、`< 10`、区间、逗号析取。zen-expression 用两个 parser 实现了同一思想：`unary.rs` 里根节点是常量 `Node::Identifier("$")`，`> 5` 自动补全为 `$ > 5`，区间/数组编译为 `in`，裸字面量即 `$ == x`，逗号当 `or`（`core/expression/src/parser/unary.rs:14`）。这正是 jdm-editor 业务视图能把单元格投影成「字段+操作符+值」控件的根基；而 expr-lang 完全没有这层概念。

### 2. 执行架构：zen 和 expr 同属"编译字节码"派，FEEL 主流实现是解释派

expr 的演进路径有官方记录：v1.0 纯 AST 解释 → **v1.2.0 引入字节码 VM + 优化编译器** → v1.10.0 重构为类型化 opcode（提速 50-100%）→ v1.17.0 加编译期节点预算与内存限制。zen 同样编译到 opcode（33 条，含 `FetchFast` 成员链折叠、`OpcodeCache` 跨求值缓存），但多了独有的 **bumpalo arena 零拷贝设计**——token 和 AST 全部借用源码切片，`Isolate` 每次运行前 `bump.reset()` 整体回收，这是它单线程假设换来的极致吞吐。性能上 expr 官方基准约 70ns/op（比 CEL 快约 23%，map 谓词快 5 倍，见 antonmedv/golang-expression-evaluation-comparison），zen 宣称"每秒百万级求值"，两者一个数量级、路线同源。

### 3. 数字语义是商业模式上的分水岭

FEEL 和 zen 都选了 decimal（FEEL 基于 Decimal128 语义/BigDecimal；zen 用 rust_decimal，且开启 `maths-nopanic` 保证溢出不 panic）——对钱相关的规则这是正确选择。expr 跟随 Go 原生类型，int/float 分离且无 decimal，需要 decimal 只能自定义函数。跨引擎对比基准时必须注意：**float 场景和 decimal 场景的结果不可直接对比**（TODO.md「跨引擎基准」候选的"float 与 decimal 双语义档"正是为此）。

### 4. 错误语义三极分化

- **FEEL**：没有错误——一切失败静默返 null（`a.b > 10` → null），业务友好但难调试；显式处理用 null-check 或 `get or else()`，强制报错用 `assert()`。
- **expr**：Go 风格——nil 值 + 显式 error + `?.`/`??` 局部兜底。
- **zen**：工程化路线——每层独立错误 enum 带 span、`IsolateError` 序列化为 camelCase 错误码给绑定层（jdm-editor 按 JSON 形态解析的正是这个信封）。

### 5. 类型系统层次不同

expr 把 checker 编排进编译管线（parser → checker → optimizer → compiler → vm），`expr.Env()` 让未知字段在编译期报错，是三者中唯一"类型检查即编译门槛"的。zen 的类型推断内置在语言 crate 里（`intellisense::type_provider` 对 AST 自底向上算类型），但默认只用于 IDE 补全/诊断和 engine 层的 policy lint，不拦截求值。FEEL 语言本身动态，类型保证完全外包给 DMN 的输入数据定义。

### 6. 安全模型侧重不同

- **FEEL**：靠规范纯度（无副作用、无语句、else 强制、Always Terminating 是推论）。
- **expr**：靠限制面（`DisableAllBuiltins`、`MaxNodes`、v1.17.0 编译期 node budget、Always Terminating 承诺）。
- **zen**：靠编译器纪律（`forbid(unsafe_code)`、stacker 按需扩栈替代数值深度限制、VM 层 checked 运算防越界、rust_decimal maths-nopanic）。

## 四、对路线图工作的启示

1. **轨道二（编辑器联动）**：zen 选择 unary 文法与 FEEL 对齐、区间/日期三层齐备（语法节点 + Dynamic 值 + 静态类型），意味着与 jdm-editor 业务视图的对拍基准可以直接借用 **DMN TCK** 的 FEEL unary-test 用例作为第三方语料（TCK 仓库含 `0050-feel-abs-function`、`0057-feel-context`、`0016-some-every`、`0032-conditionals`、`0033-for-loops`、`0030-user-defined-functions` 等 FEEL 专项目录）——这是 FEEL 生态留下的免费一致性资产。
2. **轨道三（跨引擎基准）**：除 decimal/float 分档外，还要注意并发模型差异——expr 的 `vm.Program` 可多 goroutine 共享（官方保证并发安全），zen 的 `Isolate` 需 per-thread 实例（单线程假设 + arena 复用），基准 harness 的并发场景要分开设计。

## 五、来源

**FEEL：**
- Camunda FEEL 文档：https://docs.camunda.io/docs/components/modeler/feel/what-is-feel/
  - 数据类型：https://docs.camunda.io/docs/components/modeler/feel/language-guide/feel-data-types/
  - 错误处理（"if something goes wrong, return null"）：https://docs.camunda.io/docs/components/modeler/feel/language-guide/feel-error-handling/
  - unary tests：https://docs.camunda.io/docs/components/modeler/feel/language-guide/feel-unary-tests/
- KIE FEEL 手册：https://kiegroup.github.io/dmn-feel-handbook/
- OMG DMN 1.5（formal/24-01-01）：https://www.omg.org/spec/DMN/1.5/About-DMN/
- DMN TCK：https://github.com/dmn-tck/tck
- feel-scala（AST 解释器自述）：https://github.com/camunda/feel-scala

**expr-lang：**
- 仓库与 README：https://github.com/expr-lang/expr
- 语言定义：https://expr-lang.org/docs/language-definition
- 发布记录：v1.2.0（字节码 VM + 优化编译器）、v1.10.0（类型化 opcode）、v1.17.0（node budget）——https://github.com/expr-lang/expr/releases
- Go 表达式基准对比：https://github.com/antonmedv/golang-expression-evaluation-comparison

**zen-expression：** 本仓库源码（v2.0.2），锚点见第二节。
