# TODO：ZEN Engine 自定义函数扩展计划

> 基于 gorules/zen v2.0.1 的 customNode 机制，在宿主侧构建自定义函数体系（结构化 fn/args 调用）。
> 原则：引擎与绑定层零改动；零文本解析；表达式字符串/token 流是唯一真相源。
> 状态：[ ] 待实施 ｜ [-] 暂缓 ｜ 当前均未实施，仅存计划。

## 已定稿设计决策

| 决策点 | 结论 |
|---|---|
| 调用形态 | config 结构化字段（fn / instance / args），零自定义解析 |
| 步骤/元素引用 | `$step` / `$item` 结构化标记（恰一键 dict，类型保留，不走模板） |
| 实例寻址 | 显式 `instance` 字段（选择器不进名字） |
| 命名空间 | fn 全名点号身份（`domain.name`，1-3 段），进身份用点号、不进身份用字段 |
| 模式互斥 | 顶层 `fn` / `pipeline` / `foreach` 三选一 |
| 渲染语义 | `fn` 用 getFieldRaw（不渲染）；args 逐键 getField；整串单 `{{ }}` 类型保留；混合插值恒为 string |
| 硬约束 | args 键名禁点号；MAX_STEPS=16；MAX_ITEMS=1000 |

## Phase v1：基础 handler 骨架

- [ ] Python `zen_custom_fn.py`：`_registry` + `@register` 装饰器 + `dispatch(request)` + 同步/async 兼容
- [ ] Node `custom-fn.js`：`Map` registry + `async customHandler(request)`
- [ ] 未知 fn / fn 非字符串 → 报错并列出已注册名
- [ ] 测试 8 用例：静态参数透传 / 模板类型保留（number 非字符串）/ 对象参数 / 混合插值字符串化 / 未知 fn / fn 缺失 / async 函数 / Python traceData 键名实测（camelCase 待验证）

## Phase v2：函数实例

- [ ] `CustomFnRegistry` 类化（不再模块级单例），`handler()` 工厂返回绑定实例的 customHandler
- [ ] `bind(name, instance, defaults)`：预绑定默认参数；**浅合并**（节点 args 覆盖 defaults）
- [ ] defaults 含模板串 → 以当前 input 动态渲染（特性，写进文档）
- [ ] `register_instance`：有状态对象直通（C 维度预留，构造注入依赖）
- [ ] `freeze()`（防御性只读）+ `describe()` 内省（fn → instances 树）
- [ ] 测试 +7：绑定命中 / 节点覆盖 / 动态默认值 / 未知 instance 列出可用项 / 两引擎两 registry 互不可见 / 有状态计数保持 / 并发 evaluate 正确性

## Phase v3：单节点多函数 pipeline

- [ ] `pipeline` 数组顺序 await 执行；错误中止并带步骤下标
- [ ] `$step` 标记引用：仅可引用更早步骤；前向/未知引用报错并列出可用步骤
- [ ] `emit` 三态：缺省/`"last"` → 末步输出；`"<as>"` → 指定步；`"all"` → 映射
- [ ] `as` 必填唯一；重复报错
- [ ] `traceData: { steps }` 全步骤输出（trace 模式可观测）
- [ ] 测试 +9：链式类型保留 / 静态+引用混合 / emit 三态 / 前向引用 / 重复 as / fn+pipeline 并存报错 / 步骤内 instance / async 顺序 / MAX_STEPS

## Phase v3.5：foreach 迭代（同一函数多实例遍历数据）

- [ ] `foreach` 必须求值为数组（整串单表达式）
- [ ] `$item` 点路径标记：循环内从当前元素提取；静态参数**循环外渲染一次**
- [ ] 输出有序数组；空数组 → `[]`；fail-fast 错误带 `foreach[i]`
- [ ] `itemAs` 仅文档性（错误消息/trace），不进模板上下文
- [ ] `parallel: true` 留后续；批量场景规范：大批量下沉为 batch fn，不用配置层循环
- [ ] 测试 +8：基本遍历 / $item 类型保留 / 静态参数渲染一次（spy 计数）/ 空数组 / 失败下标 / 超限 / instance 绑定生效 / 模式互斥

## 命名空间规范（随 v2 落地）

- [ ] `_validate_name`：1-3 段、lowercase snake_case、禁首尾点/空段；保留 `zen` / `internal` / `t_` 前缀
- [ ] 热路径扁平 HashMap（全名精确键，永不 split）+ 冷路径层级索引（describe/编辑器分组用）
- [ ] 版本纪律：默认名字不带版本；破坏性变更 = 新名 + freeze 旧名；弃用名 traceData 打标
- [ ] 测试 +4：命名校验四态 / 跨域同尾名共存 / describe 树 / freeze 后拒绝注册

## 后续候选（未排期）

- [ ] 编辑器路径 B：`nlTokenizeBatch` token 流自建芯片视图（React 骨架 + span 回写工具 + 枚举标签注入）
- [ ] 跨引擎基准：ZEN vs expr-lang vs Aviator（复用 benchmark/manifest.json 语料 + criterion；冷编译/热求值/分配/P99；float 与 decimal 双语义档）
- [ ] zen-expression Level 2 fork：CEL 式动态函数注册（`FunctionKind::Custom` + thread-local 注册表 + parser 回退查找 + 签名声明）
- [ ] Excel LAMBDA 式 sub-decision 函数库团队规范（`fn.` 前缀 loader key = 命名函数；inputNode schema = 形参表）
- [ ] Rust 宿主同构骨架（`CustomNodeAdapter` registry，async 签名 BoxFuture）

## 候选：Zig PEG Parser 高性能表达式引擎

> 目标：以 PEG 路线在 Zig 中实现对标 zen-expression 的高性能表达式引擎（lexer/parser/编译器/VM）。
> 状态：候选，未排期；三个决策点未定（见末尾）。

### 对标事实（已取证）

- 语法规模：Token 8 类（含模板串 `${}` 状态）；AST 18 种节点；优先级表数据化（or=10 … ??=80，一元=200，^ 右结合）
- ZEN 自身为「PEG 语义的无回溯递归下降 + Pratt」+ bumpalo arena AST + 零拷贝 Token——性能标杆形态
- 双文法：standard（parser.rs 48KB）+ unary 决策表条件（unary.rs 20KB）

### 路线：A → C 渐进

| 阶段 | 形态 | 定位 |
|---|---|---|
| A | 朴素 Packrat PEG（记忆化，O(n)） | 起步：文法直译 + 语料对拍跑通 |
| B | comptime PEG 组合子（可选中态） | Zig 特色，消闭包开销 |
| C | 无回溯 RD + Pratt 优先级爬升 | 最终形态（ZEN 同款），表达式热点 LL(1) 化 |

### 实施步骤（估 6-8 周）

- [ ] **Phase 0 语法规格与语料冻结**：从 parser.rs/unary.rs 提取 PEG/EBNF 文法（18 节点；一期可裁 TemplateString/Assignments/Interval/Slice）；core/expression/tests + snapshots 固化为 conformance/ JSON，Rust 侧导出器
- [ ] **Phase 1 Lexer**：手写单遍，`Token{ span:[2]u32, kind, text 切片 }` 零拷贝，ArenaAllocator per-parse；退出标准 = ZEN lexer 语料逐 token 对拍一致
- [ ] **Phase 2 Parser**：先 Packrat（记忆表 + 文法直译），错误对齐 AstNodeError 8 类（span + 期望集，错误节点占位支持恢复）；表达式热点换 Pratt（优先级表编译期常量数组）；退出标准 = 语料 AST 对拍全绿
- [ ] **Phase 3 值模型 + 编译器 + VM**：Variable tagged union（arena vs 引用计数早定型）；AST→字节码单遍、enum(u8) opcode、常量池、栈式 VM，Isolate 等价 = arena reset 复用；退出标准 = 求值对拍全绿 + 简单表达式 <1µs
- [ ] **Phase 4 安全加固**：全错误 union 零 panic；深度限制（对齐 ZEN `depth: Cell<u8>`）；Zig 内置 fuzzing 打 lexer/parser，崩溃样本回灌语料
- [ ] **Phase 5 基准对标**：移植 criterion 三件套语义 + benchmark/manifest.json 场景；验收 = 解析/求值达 ZEN 基线 ±30%，峰值内存更低

### 高性能技术清单

零拷贝 Token/AST（源串切片 + u32 span）；Arena 全程（parse/eval 各一，reset 复用）；Pratt 优先级表编译期常量（无运行时 HashMap）；opcode 紧凑 dispatch + 常量池内联；可选二期：SIMD 扫描（@Vector）、寄存器式 VM、AST→字节码直出

### 待定决策点

1. 语法兼容度：完全对齐 ZEN 文法（含 unary 子文法）vs 裁剪子集
2. 数值语义：decimal（C 互操作 decNumber / 自研，+2 周）vs 先 float64 后补
3. 路线确认：接受 A→C 渐进 vs 直接手写 Pratt

### 对标锚点（源码）

- Token 定义：`core/expression/src/lexer/token.rs`；优先级表：`core/expression/src/parser/constants.rs`
- AST 18 节点 + 错误 8 类：`core/expression/src/parser/ast.rs`
- 递归下降实现：`core/expression/src/parser/parser.rs`（standard）/ `unary.rs`（决策表条件）
- 限深参照：`parser.rs` `depth: Cell<u8>` + `recursive::recursive`

## 候选：Zig 重写 ZEN Engine — 关键注意事项

> 面向全引擎（非仅表达式层）的 Zig 实现风险清单，按风险等级分三类。与 PEG 章节配套阅读。

### 一、正确性陷阱（做错 = 与 Rust 版行为分叉）

| # | 注意点 | 细节 |
|---|---|---|
| 1 | decimal 数值语义 | rust_decimal（maths-nopanic）是默认语义贯穿全函数族；Zig 无现成库，f64 替代 = 对拍全炸。自研或 C 互操作 decNumber，舍入/溢出规则逐一对齐 |
| 2 | serde 派生行为手工复刻 | JDM 模型遍布 untagged（FunctionNodeContent v1/v2 分派）/flatten/default/rename_all=camelCase；std.json 无等价物逐个手写；**输出 JSON 字段名（camelCase）逐一对齐**，否则绑定层/编辑器静默崩坏 |
| 3 | 整数运算 UB | ReleaseFast 下溢出为 UB；对齐 Rust 端 panic hardening（#509）：saturating/wrapping 显式运算、@intCast 前置范围检查、保留安全模式跑 fuzz |
| 4 | 图求值行为细节 | 手写图调度逐行为对齐：walker 延迟拓扑（未就绪回推）、switch 递归删边剪枝、ITER_MAX=1000、max_depth 计数、$nodes 上下文开关、VariableCleaner 清洗时机 |
| 5 | 错误信封保真 | Zig error 无载荷；NodeError{node_id, trace, source} / EvaluationError 的 JSON 形态（绑定层/编辑器按此解析）→ diagnostics 结构体旁路 + 手写序列化 |

### 二、架构决策（早期定型，返工代价最大）

| # | 决策 | 要点 |
|---|---|---|
| 6 | 共享值模型 | Arc<Value> 支撑多下游共享/$nodes/trace；Zig 三选一：per-eval arena+克隆 / 侵入式引用计数 / arena+索引句柄——影响全库 API，Phase 1 第一周定 |
| 7 | async 删除连锁 | 求值 trait 全变同步；customNode/HTTP 异步语义上移宿主：C ABI 回调 + 完成通知协议，绑定层各自管理线程/事件循环 |
| 8 | 并发纪律失守 | Rust Send+Sync 编译期保障归零：ArcSwap 编译缓存、跨线程 engine 共享、Zig thread_local 与绑定层调用线程不固定的组合陷阱——显式文档 + 专项测试 |
| 9 | 范围裁剪 | policy 编译器 + workspace 静态分析（intellisense/rename/references/exhaustiveness/nl）占引擎近半价值；只做求值核心 = 编辑器生态断裂，Phase 0 必须明确范围 |
| 10 | QuickJS 嵌入隐藏项 | C 互操作易，但需对齐：interrupt handler（500ms）、内存预算、zen.evaluate/http/console 模块注入、嵌入 JS 资源（dayjs/big.js/zod）、WASM 下 __executeHttp 回调后端 |

### 三、工程生态（工作量与维护性）

| # | 注意点 |
|---|---|
| 11 | 绑定层占 40%+ 工时：UniFFI 无 Zig 后端（手写 JNI/Swift），napi/pyo3 全手写；Go 最顺（C ABI + cgo） |
| 12 | 测试即生命线：insta 快照 + test-data 20+ 图 + criterion 基准是唯一安全网；语料冻结（Phase 0）必须最先做 |
| 13 | Zig pre-1.0 版本漂移：std API（std.json/fuzzing）版本级 breaking；锁定版本进 CI，升级独立任务 |
| 14 | regex/时区两座小山：无 std regex（PCRE2 互操作或自研子集）、tzdata 解析自带——均为正确性敏感（matches/日期函数族对拍依赖） |

### 一句话结论

最大的坑不是性能，而是 **decimal 语义保真、serde 派生行为复刻、共享值模型定型** 三件事；最大的代价是 **绑定生态重建 + workspace 工具链范围决策**。

## 交付物清单

| 阶段 | 文件 | 规模 |
|---|---|---|
| v1 | zen_custom_fn.py / custom-fn.js + 两测试文件 | ~60/40 行 + 8 用例 |
| v3.5 完成后 | 同上两模块演进 | 各 ~140 行，累计 ~40 用例 |
| 引擎侧 | 无 | 零改动 |

## 关键源码依据（参考锚点）

- customNode 透传（kind 引擎零解释）：`core/engine/src/nodes/custom/mod.rs:25-30`
- getField/getFieldRaw（点路径 + 模板渲染语义）：`core/engine/src/nodes/custom/adapter.rs:39-54`
- 引擎单 adapter 槽位：`core/engine/src/engine.rs:22,117`
- Node 请求/响应结构：`bindings/nodejs/src/types.rs:60-139`
- Python 请求/响应结构：`bindings/python/src/types.rs:33-90`；async 检测 `bindings/python/src/custom_node.rs:51`
- nl API（编辑器路径 B 入口）：`bindings/nodejs/index.d.ts` `nlTokenizeBatch`
- jdm-editor 业务视图实况：结构化 WASM（`parseUnary/fromJson/serialize`），非 nl token 流
