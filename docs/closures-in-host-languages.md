# 闭包与函数字面量：Zig / Rust / Go / Java 实现重难点

> 整理日期：2026-09。视角是为表达式语言（DSL 解释器/编译器）实现闭包——与
> [closures-at-runtime.md](closures-at-runtime.md)（主流语言运行时的字节码/汇编机制）构成上下两篇。
> zen-expression 的伪闭包设计依据本仓库源码取证（`core/expression`）。

## 〇、统一框架：两种闭包，四种打法

先区分两个层次：**宿主语言自己有没有闭包**，和**为 DSL 实现闭包时用什么表示**。后者在四种语言里本质上只有四种打法：

1. **原生闭包直捕**——DSL 闭包 = 宿主语言的闭包（Go 路线）；
2. **trait object / 接口包装**——`Rc<dyn Fn>` 或函数式接口（Rust/Java 路线）；
3. **数据化闭包（closure as data）**——闭包只是 `{ast, env}` 数据，调用统一进解释器分派（Zig 推荐路线）；
4. **消函数化（defunctionalize）**——不实现用户闭包，只把内建高阶函数编译成内联循环（zen-expression 路线）。

## 一、Rust：难在所有权与 arena 的"自指结构"困境

语言层面 Rust 有零成本闭包（编译期匿名结构体），但对解释器没用——DSL 的 lambda 体是**运行时**从源码解析出来的，无法走编译期单态化，只能走 trait object：`Rc<dyn Fn(&[Value], &mut Ctx) -> Result<Value, EvalError>>`。重难点：

1. **环境所有权**：捕获的环境要么 `Rc<RefCell<Env>>` 链（引入运行时借用检查，`borrow()` 冲突会 panic——与 zen 的 panic 加固纪律冲突，得改成 try_borrow + 错误化），要么持久化快照（克隆成本）。没有 GC 借你免管。
2. **与 arena 的自引用冲突**（这是 zen 选择假闭包的根本原因）：zen 的 AST 是 `&'a Node<'a>` 借用 bumpalo 的内存，闭包要持有 AST 片段就必须"结构体引用自己 arena 里的数据"——自引用结构在 Rust 里是著名的痛点（Pin/ouroboros 那一路）。所以 zen 干脆消函数化：`compiler.rs:211-220` 用 `closure_aliases` 栈把标识符编译成 `Pointer(depth)`，`all/some/filter/map` 等 8 个高阶函数直接展开成内联循环字节码（`emit_loop`），**用户级函数字面量根本不存在**。对决策表场景这是合法裁剪，但对 FEEL 不行——DMN TCK 有 `0030-user-defined-functions` 用例，CL3 必须有真闭包。
3. **递归 lambda 的 Rc 环**：`function f(x) if x > 0 then f(x-1) else 0` 要求环境包含闭包自身 → `Rc` 引用环 → 弱引用或 arena 兜底。
4. **Send/Sync 标注传染**：单线程引擎（如 zen Isolate）用 `Rc` 即可；一旦要跨线程共享编译产物，全部换成 `Arc<dyn Fn + Send + Sync>`，签名连锁改动。

## 二、Go：最容易，难在"函数值不能出仓"

Go 有一等闭包，DSL 闭包可以直接写 `func(args []Value) (Value, error)` 捕获 env——垃圾回收免管内存，**四者中实现成本最低**。重难点在边界上：

1. **函数值的不可序列化/不可比较**：Go func 值是运行时对象，不能存盘、不能 `==`、**不能跨 cgo 传给 C**。这直接决定了 expr-lang 的架构选择：它把 `filter(xs, # > 1)` 这类谓词**编译进字节码**（env 帧 + 指令），而不是生成 Go 闭包——否则编译产物无法缓存复用、无法保证并发安全共享。做 Go 版表达式引擎时要做同样的取舍：闭包走解释路径还是编译路径，序列化需求在第一天就想清楚。
2. **递归 lambda 的 letrec 语义**：Go 函数字面量体内不能引用自己，需要 `var f func(...)` 先声明后赋值的模式——DSL 环境要预绑定槽位。
3. **捕获语义差异**：Go 闭包按引用捕获变量（Go 1.22 修了循环变量共享坑），FEEL 之类要快照语义就得显式复制环境。
4. 性能上每个闭包堆分配 + GC 压力，但解释器分派开销才是大头，通常不是瓶颈。

## 三、Java：容易但有"类爆炸"陷阱

Java 8+ 的 lambda 走 invokedynamic + LambdaMetafactory，实现上是**每个调用点生成一个隐藏类**。对 DSL 的重难点：

1. **反模式：每个 DSL 闭包实例都建 Java lambda**。若对运行时解析出的每个函数字面量调用 LambdaMetafactory，会造成隐藏类/metaspace 膨胀。正确做法是**单一 trampoline**：一个 `Closure` 类实现统一的函数式接口（如 `Value apply(List<Value> args)`），内部持有 `{ast, env}` 记录，由解释器分派——闭包又是数据，和 Zig 的推荐解法殊途同归。
2. **单态分派收益**：让所有闭包是同一个类，调用点是单态的，JIT 可去虚化内联；若闭包类型五花八门，调用点变 megamorphic，内联缓存退化。这是 JVM 上解释器性能的第一纪律。
3. 小坑：函数式接口方法声明不了 checked exception（要么 `throws Exception` 要么包装）；原始类型装箱问题在对象值模型下不存在。
4. 递归 lambda：环境是可变 HashMap，按名查找即可，无环问题，GC 兜底。

## 四、Zig：最难，但有一条正道

Zig **完全没有闭包**，函数值是裸函数指针，不携带环境——四个里唯一要从零手搓的。两条路线：

1. **C 风格 context 指针**：`struct { fn_ptr: *const fn(ctx: *anyopaque, args: []const Value) Error!Value, ctx: *anyopaque }`。重难点全套：`@ptrCast` 类型擦除全靠纪律（ctx 类型传错会在离因很远的地方崩）、所有权归属要自己定、**std 没有 Rc**——闭包逃逸 eval 生命周期就必须手写侵入式引用计数 + deinit 纪律 + 环处理。这条路线只在闭包需要**跨 C ABI 出仓给宿主**时才必要（此时它反而是优势：这套 ctx 指针方案就是 C 惯例，Go 经 cgo 消费无摩擦——Rust/Go 的宿主函数值都过不了这条边界）。
2. **数据化闭包（推荐）**：`struct { body: *const Node, env: *Env }`，闭包只是数据，调用统一进解释器的 `apply` 分派。没有函数指针、没有类型擦除、`*anyopaque` 一概不出现。FEEL-in-Zig 应走这条：TCK 要求的用户自定义函数全部活在解释器内部，天然与 per-eval arena 兼容——递归 lambda 的环境环在 arena 里也无害（统一 reset 回收），这一点 Zig 比 Rust **省掉了自引用结构的全部痛苦**，借用检查器不跟你打架，别名纪律由你自己维护。
3. Zig 特有的额外账单：
   - **栈深**：解释器递归（eval 调 eval）没有 Rust stacker 的等价物，要么显式深度预算参数，要么手工堆上续延栈（TODO.md「Zig 重写引擎」风险清单里对齐 Zen `depth: Cell<u8>` 的项）。
   - **comptime 帮不上忙**：comptime 泛型只对编译期已知的函数有效，DSL lambda 体是运行时数据——别在这里浪费时间。
   - **逃逸规则必须先定**：arena 方案下闭包/求值结果出 eval 就得深拷贝出仓；要免拷贝就得手写 Rc。这条不提前定，后期返工最贵。

## 五、对比总表

| 维度 | Rust | Go | Java | Zig |
|---|---|---|---|---|
| 语言级闭包 | 有（编译期匿名结构体） | 有（一等公民） | 有（invokedynamic） | **无** |
| DSL 闭包推荐表示 | `Rc<dyn Fn>` trait object | 原生 func 捕获 env 或编译进字节码 | 单一 Closure 类 + trampoline | **closure as data**（`{ast, env}`） |
| 内存 | Rc/RefCell 纪律，运行时借用风险 | GC | GC | arena 限逃逸或手写 Rc |
| 第一难点 | 所有权 + 自引用结构 + 生命周期 | func 值不可序列化/不可跨 cgo | 避免每闭包一个隐藏类 | 一切从零：所有权、递归、栈深 |
| 递归 lambda | Rc 环要处理 | letrec 预声明 | 环境查名 | arena 下天然无环 |
| 逃逸求值生命周期 | 可（Rc） | 可（GC） | 可（GC） | 不可，需拷贝出仓 |
| 跨 C ABI 出仓 | 难（闭包不可序列化） | **不可** | 难（JNI 包装） | **可**（ctx 指针即 C 惯例） |
| 性能特征 | dyn 分派 + 引用计数 | 闭包堆分配 + GC | JIT 热身后单态分派很快 | 全手工可控，无隐藏成本 |

## 六、现实印证

四个真实项目恰好覆盖了四种打法：

- **zen-expression（Rust）**：因 arena 生命周期选择消函数化（假闭包，仅内建高阶函数，`Pointer(depth)` 寻址，见 `core/expression/src/compiler/compiler.rs:211-220` 与 `src/vm/vm.rs:912-924`）；
- **expr-lang（Go）**：为可序列化 + 并发安全把谓词编译进字节码而非用 Go 闭包；
- **feel-scala（Scala/JVM）**：在 GC 语言里直接用解释器环境对象，闭包零成本；
- **FEEL-in-Zig**：落地建议是 closure as data + per-eval arena，把函数指针版留作未来 C ABI 出仓的专项扩展（见 [feel-in-zig.md](feel-in-zig.md)）。
