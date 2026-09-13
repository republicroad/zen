# 闭包在 C / C++ / TypeScript 中的实现

> 整理日期：2026-09。闭包系列第三篇：[closures-in-host-languages.md](closures-in-host-languages.md) 讨论宿主语言里
> 为 DSL 实现闭包的表示层，[closures-at-runtime.md](closures-at-runtime.md) 下沉到主流运行时的字节码/汇编机制，
> 本篇补上 C（无闭包语言的手搓路线）、C++（编译期扁平化的纯静态代表）、TS（语义委托 JS 运行时 + 编译器降级变换）三块拼图。

## 一、C：语言没有闭包，三条手搓路线

C 没有 lambda、没有嵌套作用域捕获，函数就是裸代码指针。实践中的闭包分三条路：

### 1. 约定：context 参数（最普遍）

回调接口都带一个 `void *ctx` 透传指针——`pthread_create` 的 `arg`、事件循环的 `user_data` 都是这个模式。它存在的反证更有名：`qsort` 的比较器没有 context 参数，导致想共享环境只能用全局变量，于是 POSIX 补了 `qsort_r`、C11 Annex K 补了 `qsort_s`——**给 C 加闭包 = 给 API 加 ctx 参数**，这就是全部秘密。这也是 Zig「C 风格 context 指针」路线的同款，C ABI 层面两者等价（见 [closures-in-host-languages.md](closures-in-host-languages.md) 第四节）。

### 2. Apple Blocks 扩展：真正的运行时闭包

clang 的 `^{...}` block 是一个带运行时库（libclosure）的完整闭包实现。闭包对象布局：

```
struct Block_literal {
    void *isa;              // _NSConcreteStackBlock / GlobalBlock / MallocBlock
    int flags; int reserved;
    void (*invoke)(void *, ...);   // 函数指针，block 自身作为第一个隐藏参数
    struct Block_descriptor *descriptor;  // {size, copy_helper, dispose_helper}
    // 捕获变量依次内联在后 —— flat closure 形状
};
```

调用即 `call [block + 16]`（invoke 偏移）。关键机制有两个：

- block 默认在**栈上**，逃逸时（被返回/存入堆）经 `_Block_copy` 拷到堆，isa 换成 MallocBlock，copy/dispose 辅助函数负责对捕获的 ObjC 对象做 retain/release；
- `__block` 修饰的变量被提升为 `Block_byref` 结构，其 **forwarding 指针**初始指向栈上自己，拷贝时被改接到堆副本——栈版和堆版从此读写同一份存储，实现共享可变。

可以说 Blocks = "flat closure + 逃逸时堆提升 + byref 共享"三件套，是 C 里最接近 Lua/V8 混合思路的东西。

### 3. GCC 嵌套函数：栈上蹦床（trampoline）

GCC 扩展允许嵌套函数捕获外层局部变量，且可以**取函数指针传出去**：

```c
double integrate(double y) {
    double square(double x) { return x * y; }   // 捕获 y
    return apply(square, 0, 1);
}
```

被捕获变量住在 `integrate` 的栈帧里，而函数指针要离开帧存活——GCC 的解法是在**栈上现场写一小段机器码**：加载静态链（外层帧地址，x86-64 上走 r10 寄存器）后跳转到真函数。代价是要求可执行栈，SELinux/PaX 环境直接崩——这是"闭包逃逸栈帧"问题最生猛的解法，也解释了为什么没有第二个编译器敢跟进。

（另有 libffi 的 `ffi_closure_alloc`：运行时生成桩代码把 ctx 指针绑到统一签名的回调上，是 FFI 场景的动态闭包，原理同蹦床但堆分配。）

## 二、C++：编译期扁平化，零成本但有悬垂陷阱

C++11 lambda 的本质是**语法糖 → 编译器生成的匿名闭包类型**（closure type）：

```cpp
int factor = 3;
auto mul = [factor](int x) { return x * factor; };
// 等价于编译器生成：
struct __Lambda_xxx {
    int factor;                       // 按值捕获 = 成员拷贝（flat closure）
    int operator()(int x) const { return x * factor; }
};
```

要点全部在编译期落地：

- **按值捕获** `[=]`/`[x]` → 成员拷贝；**按引用捕获** `[&]`/`[&x]` → 引用成员（实现为指针）；`mutable` 只是让 `operator()` 非 const；C++14 的 init-capture `[y = std::move(x)]` 支持移动捕获；C++20 支持 pack 捕获。
- **无捕获 lambda 可隐式转换为函数指针**——因为闭包对象为空，就是裸函数。
- ABI 层（Itanium，GCC/Clang）：闭包类型是唯一命名的匿名类，调用点**单态化直调**，捕获成员就是 `this` 的固定偏移加载（`mov eax, [rcx + 8]`），通常被整体内联——和 Rust 的模型一模一样，零运行时开销。
- **悬垂陷阱**：没有 GC 和 cell 兜底，`[&]` 捕获局部变量后逃逸返回 = UB。C++ 的"错误语义"选择是把生命周期纪律全交给程序员——这与 JS/V8 的 context 提升、Lua 的 upvalue 关闭形成光谱的另一个极端。
- **`std::function` 是另一个东西**：类型擦除容器（manager + invoker 两个函数指针 + 16~32 字节小缓冲优化），调用是经 invoker 的间接跳转——只有需要把不同闭包类型装进同一变量时才付这个钱。"don't pay for what you don't use" 的分层设计。

一句话：**C++ 闭包 = flat closure 的教科书实现**，编译期做完一切，运行时形状就是"结构体 + 方法"，唯一的运行时故事是 `std::function` 的类型擦除和 `[&]` 的生命周期风险。

## 三、TS：运行时完全委托 JS，编译器只做"降级闭包变换"

TS 不引入任何运行时——`target` 为 ES2015+ 时，TS 闭包**就是** JS 闭包（V8 context/cell 那一套，见 [closures-at-runtime.md](closures-at-runtime.md) 第一节，不再重复）。有趣的是 `target: ES5` 时 tsc 做的**前端闭包变换**，它和 C# display class 是同一门手艺的轻量版：

### 1. 箭头函数的 `this` → `_this` 变量捕获

只对 `this` 一个变量做 display，其余捕获本来就是 ES5 函数闭包自带的：

```ts
// TS：箭头函数捕获 this
start() { setInterval(() => { this.seconds++; }, 1000); }

// tsc 输出（ES5）：
start: function () {
    var _this = this;                                    // 把 this 装进变量
    setInterval(function () { _this.seconds++; }, 1000); // 普通函数闭包捕获 _this
}
```

### 2. `for(let i)` 的每迭代新绑定 → 闭包变换辅助函数

ES6 规定每次迭代产生新 `i` 绑定，ES5 没有——tsc 把循环体抽成接受当前值的辅助函数，每次迭代调用一次，闭包捕获的是**各自的拷贝**：

```js
// tsc 输出（示意）：
var _loop_1 = function (i) {
    setTimeout(function () { console.log(i); });   // 各迭代闭住各自的 i
};
for (var i = 0; i < 3; i++) { _loop_1(i); }        // 输出 0,1,2
```

这正是 flat closure 的"复制捕获"思想用在降级编译里。`for...of`/解构/生成器的降级同理由 tslib 的 `__values`/`__generator` 承担。

### 3. async/生成器降级 → 状态机

ES5 目标下 `async` 函数被改写为 tslib `__awaiter` + `__generator` 驱动的状态机，原来"闭包住"的局部变量全部显式化为跨 await 存活的 **state 对象**字段——相当于把运行时的 context 提升**提前到编译期手工做掉**。

## 四、三者对照

| 维度 | C | C++ | TS |
|---|---|---|---|
| 语言级闭包 | 无（ctx 参数约定） | 有（lambda = 匿名类语法糖） | 有（= JS 闭包语义） |
| 实现层 | 手搓：ctx 指针 / Blocks 运行时 / GCC 栈蹦床 | **编译期全做完**：flat closure + 单态直调 | 现代 target：纯 JS 运行时；ES5 target：编译器闭包变换（`_this`/`_loop` 辅助/状态机） |
| 共享可变捕获 | Blocks `__block` byref + forwarding | `[&]` 引用成员（悬垂自负） | 原生共享（cell/context） |
| 逃逸处理 | `_Block_copy` 堆提升 | 无兜底（UB） | V8 逃逸分析/context 提升 |
| 汇编形状 | `call [block+16]` / trampoline `jmp` | `mov eax,[rcx+off]` + 直调（或 std::function 间接跳） | 同 V8（`mov rax,[rsi+off]` 走 context） |
| 对自研引擎的启示 | ctx 指针 = C ABI 闭包的通用底座（Zig 同款） | flat closure + 单态化的零成本范本 | 降级变换 = 手写"编译期闭包转换"的最小完整案例 |

放到闭包系列文档的谱系里：C 的 ctx 指针、C++ 的 flat closure、TS 降级的 `_this`/`_loop_1` 变换，分别是 [closures-in-host-languages.md](closures-in-host-languages.md) 里"C 风格 context 路线""closure as data/扁平化路线""编译器前端闭包变换"三样东西在真实世界里的最纯样本。
