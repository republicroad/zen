# 闭包在字节码与汇编层的实现机制：JavaScript 及其他语言

> 整理日期：2026-09。上篇 [closures-in-host-languages.md](closures-in-host-languages.md) 讨论宿主语言里
> 为 DSL 实现闭包的表示层；本篇下沉一层，看主流语言运行时在字节码与机器码层面如何落地闭包。

## 〇、统一框架：闭包落地 = 三个子问题

任何带闭包的运行时，本质都在回答同一组问题：

1. **被捕获的变量放哪**——留在栈帧里？还是提升为堆上的"盒子"（cell/context/display class）？
2. **函数值长什么样**——代码指针 + 环境的什么组合？
3. **捕获语义**——共享可变（JS/Python/C#/Lua）还是按值拷贝（Java/Rust 默认）？

实现上分两大流派加一个特例：

- **盒子化**：把被捕获变量装箱成堆对象，函数值只装盒子引用——JS/Python/C# 的路；
- **扁平化（flat closure）**：把捕获值直接复制进闭包负载——Rust/C++/Swift/OCaml 的路；
- **Lua 的 open/closed upvalue**：教科书级的混合特例。

## 一、JavaScript（V8）：编译期作用域分析决定"谁进盒子"

V8 在**解析期**就静态决定：被内层函数捕获的变量从栈寄存器改为分配进 **Context 对象**（堆），这一步叫 context allocation——注意它是编译期决定，不是运行时探测。

Ignition 字节码层面，`counter` 例子：

```js
function counter() {
  let n = 0;
  return function inc() { return ++n; };
}
```

对应字节码（示意）：

```
CreateFunctionContext [3]      // 为 counter 建 context，3 个槽位
LdaZero
StaCurrentContextSlot [2]      // n 不再进栈寄存器，写进 context 槽
CreateClosure [0], [2], #0     // 生成 inc，把当前 context 装进去
Return

// inc 的字节码：
LdaContextSlot [2], [0], ...   // 读 n：槽 2、链深 0（深度>0 时先走链）
Inc
StaContextSlot [2], [0], ...   // 写回
```

关键指令族：`CreateClosure` / `LdaContextSlot`（带 depth 参数，编译期算好走几层外层链）/ `StaContextSlot`，以及 `let/const` 块作用域的 `CreateBlockContext`。对**不再变的捕获**有专门优化指令（`LdaImmutableContextSlot`），免掉写屏障和依赖跟踪。

JIT 后的汇编形态：x64 上 V8 用 `rsi` 寄存器保存当前 context，context 槽读取就是一次固定偏移加载 `mov rax, [rsi + 0x1f]`；depth>0 就是先 `mov rsi, [rsi - kPrev]` 走链。到了 TurboFan 层还有第二重优化：**逃逸分析**——如果闭包本身没逃出函数，context 分配被整体消除，`n` 标量替换为寄存器（此时闭包"零成本"）。

其他 JS 引擎：JSC 走类似路线（`get_from_scope` 字节码 + DFG 的静态作用域推断把 scope 读折叠成直接加载）；SpiderMonkey 用 `GetAliasedVar`/`SetAliasedVar`。

## 二、Lua：open/closed upvalue——栈捕获的极致优化

Lua 是唯一在主流实现里做到"**先不堆分配，逃逸才物化**"的：

- 每个函数原型（Proto）带一张 upvalue 描述表；`CLOSURE` 指令按表创建闭包实例。upvalue 初始是 **open** 状态——直接指向外层帧的栈槽；
- 当外层帧返回（或 unwind），运行时把 open upvalue **关闭**：值拷进 upvalue 对象自身（closed），此后生命周期独立于栈。

字节码就是 `CLOSURE` / `GETUPVAL` / `SETUPVAL` 三件套。汇编层面：open upvalue 是一次间接寻址 `mov rax, [slot_ptr]`，closed 之后值内联在 UpVal 对象里。LuaJIT 内部维护按栈地址排序的 openupval 链表，返回时批量关闭。

这套设计是 JS"一律堆分配"策略的对照面：**不逃逸的捕获零堆分配**。代价是运行时要追踪和关闭 upvalue。它对自研解释器极有参考价值——DSL 的环境槽可以先指向调用帧局部，帧退出时物化。

## 三、Python（CPython）：单变量盒子 cell

编译器做同样的静态分析，产物是两组元数据：`co_cellvars`（本函数的、被内层捕获的局部变量）和 `co_freevars`（从外层捕获的）。被捕获变量装箱成 **cell 对象**。3.11+ 字节码（示意）：

```
MAKE_CELL 0                 // 进入作用域时物化 cell
LOAD_CONST 0
STORE_FAST 0                // cellvar 写穿到 cell
LOAD_CLOSURE 0              // 取 cell 引用
MAKE_FUNCTION 8             // 带闭包元组创建内层函数
...
// 内层函数体：
LOAD_DEREF 1 / STORE_DEREF 1   // 对自由变量的读写走 cell 解引用
```

汇编层面 CPython 是 C 解释器，`LOAD_DEREF` = 一次指针追逐 `cell->ob_ref`。著名的 **late-binding 坑**（循环里建闭包全拿到最后的值）在这里看得一清二楚：所有迭代共享**同一个 cell**——机制根源而非玄学。

## 四、C#/.NET：闭包完全是编译器前端的戏法

CLR 字节码层面**没有任何闭包支持**——Roslyn 在编译期做闭包变换（closure conversion）：被捕获变量提升进编译器生成的 **display class**（形如 `<>c__DisplayClass0_0`），lambda 变成该类的实例方法，外层作用域和 lambda **共享同一个类实例**：

```
newobj '<>c__DisplayClass0_0'::.ctor()
ldc.i4.0
stfld int32 '<>c__DisplayClass0_0'::n     // n 成为字段 → 共享可变
ldloc.0
ldftn instance int32 '<>c__DisplayClass0_0'::'<M>b__0'()
newobj System.Func`1<int32>::.ctor(object, native int)   // 委托 = this + 函数指针
```

所以 C# 的捕获是"经字段共享引用"（`counter` 例子能正常工作），委托在汇编层就是 `call [delegate + fnptr_offset]`，`this` = display class 实例，字段固定偏移加载。C# 5 改 foreach 捕获语义，机制上就是"每迭代 new 一个 display class 实例"。这是**纯前端闭包变换的范本**——在 Zig/Rust 里手写闭包，做的正是这类变换的运行时版。

## 五、Java：invokedynamic + 按值拷贝，无闭包对象

javac 把 lambda 体编译成**合成私有方法**（`lambda$counter$0`），调用点发射一条 `invokedynamic`：

```
invokedynamic #x, 0  // apply:()Ljava/util/function/Supplier;
  // BSM = LambdaMetafactory.metafactory
  // 参数 = SAM 签名 + 指向 lambda$counter$0 的 MethodHandle + 实例化签名
```

首次执行时 LambdaMetafactory 动态生成一个**隐藏类**实现函数式接口，捕获值作为隐藏类实例的字段**拷贝**进去——这就是 `effectively final` 强制的机制根源：捕获是值的快照，不可共享可变（想要可变只能装 AtomicInteger/数组，和 Python 的 cell 是反向设计）。JIT 热身后 MethodHandle 链被内联，lambda 调用接近直接调用。对比 pre-Java 8 匿名内部类（`this$0` 外层引用链），lambda 方案少分配、无外层捕获。

## 六、极端形态：GHC——一切皆闭包

Haskell（GHC/STG 机器）把闭包做成**调用约定本身**：每个函数值都是堆对象 `{info 指针, 自由变量负载..., arity}`；调用 = 把自由变量从负载装入寄存器 + 跳转 info 指针指向的代码。OCaml 同构：闭包块 = code ptr + env 字段序列。这两者证明了"扁平化 + 统一闭包调用约定"可以撑起整门语言——也是"函数值表示"能做到的理论上限。

## 七、汇编层五种典型形状（总表）

| 形状 | 代表 | 汇编特征 | 捕获语义 |
|---|---|---|---|
| context/cell 固定偏移加载 | V8、CPython | `mov rax, [rsi + off]`（+ 走链 depth 次） | 共享可变 |
| display class + 委托 | C# | `call [delegate+off]`，this = 显示类 | 共享可变 |
| flat closure 负载 | Rust/C++/OCaml/GHC | 捕获值内联在闭包对象，直接偏移读；dyn 调用为 vtable 双指针 | 按值（Rust 可选 move/borrow） |
| upvalue 间接 | Lua | open：`mov rax,[slot_ptr]`；closed：值内联 | 共享可变 |
| context 寄存器传闭包 | Go（`funcval`，x64 用 RDX 存上下文） | `mov rdx, funcval; call (DX)` | 按引用（变量逃逸到堆） |

**优化层各国殊途同归**：

- **逃逸分析**：TurboFan 消 context 分配、HotSpot 对不逃逸对象标量替换；
- **静态深度解析**：链深 depth 编进指令，免去运行时走链；
- **不可变捕获特化**：`LdaImmutableContextSlot`；
- **内联去闭包**：JVM JIT、Kotlin `inline` 直接把 lambda 体字节码抄进调用点，闭包对象都不建。

## 八、映射回表达式引擎实现

这层知识直接指导解释器/编译器设计（对应本仓库 zen-expression 与 expr-lang 的做法）：

- 解释器里的 **Env 环境链** ≙ V8 context / Python cell 的手写版；
- **closure as data**（`{ast, env}`）≙ flat closure；
- 想要"不逃逸零分配"，**Lua 的 open/closed upvalue** 就是模板：环境槽先指向当前调用帧的局部，帧退出时物化——比"一律堆分配 Env"省一截；
- zen/expr 选择字节码 + 帧（而非宿主闭包），本质是选择了 upvalue/frame 路线并把捕获语义**编译期静态化**——zen 的 `Pointer(depth)`（`core/expression/src/compiler/compiler.rs:211-220`、`src/vm/vm.rs:912-924`）就是 Lua 的 upvalue 索引、V8 的 depth 参数。三家在完全不同的层级收敛到了同一个形状。
