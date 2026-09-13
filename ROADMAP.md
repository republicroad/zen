# ROADMAP：后续开发路线图

> 制定日期：2026-09-09。依据：本仓库 git 提交历史（v2.0.2 基线）+ 现有 [TODO.md](TODO.md) 已定稿计划。
> **Zig 相关路线（TODO.md「候选：Zig PEG Parser」「候选：Zig 重写 ZEN Engine」及配套 zig-monorepo.md）已明确排除，本路线图不涉及。**
> 本文件为规划文档，不改动 TODO.md 等现有内容；条目完成后在 `- [ ]` 打勾跟踪。

## 0. 制定依据（git 证据摘要）

- 仓库现状：gorules/zen 上游干净克隆，`master` 与 `origin/master` 同步，基线 **v2.0.2**（HEAD `adf7cdf` chore: add uniffi tests，2026-08-24）。
- 上游 2026-06~08 密集交付（提交频率 6 月 22 → 7 月 23 → 8 月 18 个）：
  - **policy engine**（`6c0ca51`，`core/engine/src/policy/` 首次落地）与 **workspace 静态分析**（`602d214` 表达式静态分析 +13k 行、`8d1910c` graph workspace、`63b560c` workspace lints、`c3b560c` search）
  - **自然语言 token 流**（`6858c1b` feat: natural language、`1cb74e6` feat: date natural language，位于 `core/expression` nl 模块）
  - **性能战役**（`fe43b4c` perf: general performance improvements，全仓 60+ 文件）与 **加固战役**（#506/508/509 panic hardening、#502 v1 behaviour hardening、#513 nested scopes）
  - **v2.0.0 发布**（`6bc6a90`，2026-08-20）及发布后修补（#515 windows gnu ffi、#516/#518 README、Java `NativeLibraryExtractor`）
  - **uniffi 测试补齐**（`7259ab2` 升级 uniffi 0.31 + 修复发布管线；HEAD `adf7cdf` 一次性新增 Kotlin/Swift/C#/Java 四语言测试套件）
- 本地已有但未实施的规划：[TODO.md](TODO.md)「ZEN Engine 自定义函数扩展计划」（Phase v1→v3.5，设计已定稿，全部 `- [ ]`）。
- 定位约束：上游 README 明确**不接受代码贡献**（仅收文档/测试）→ 本仓库自有开发定位为「**宿主侧扩展 + 消费端联动**」，与上游解耦，不期待上游合并。

## 1. 上游跟踪策略

- **锁定 v2.0.x 作为开发基线**。理由：policy engine / workspace 为 6-7 月新子系统，8 月仍在行为加固期（单日三连 panic fix + v1 兼容补测），此时跟随 master 有行为漂移风险。
- 本地自有开发一律在独立分支进行；上游同步为**显式动作**（每季度评估一次：对照 `git log origin/master` 的 policy/workspace/expression 变更决定是否 rebase，跟随前先跑全量语料回归）。
- 上游发布（release-please 按组件独立发版）仅作观察，不自动跟进。

## 2. 轨道一（主线）：宿主侧自定义函数体系

来源：[TODO.md](TODO.md) 已定稿的完整设计（原则：引擎与绑定层零改动、零文本解析，`$step`/`$item` 结构化标记，显式 `instance` 寻址，fn 点号全名身份，MAX_STEPS=16 / MAX_ITEMS=1000 硬约束）。交付物约 140 行/语言 + 约 40 测试用例。

### Phase v1：基础 handler 骨架（预估 1~2 周）
- [ ] Python `zen_custom_fn.py` + Node `custom-fn.js`：registry + dispatch，同步/async 兼容，未知 fn 报错
- [ ] 测试 8 用例（类型保留 / 混合插值 / traceData 键名验证等）
- 验收：两语言测试全绿；引擎侧 `cargo test` 无改动即全绿（证明零侵入）

### Phase v2：函数实例 + 命名空间规范（预估 2 周）
- [ ] Registry 类化 + `bind(name, instance, defaults)` 浅合并预绑定；defaults 模板动态渲染
- [ ] `register_instance` 有状态直通；`freeze()` / `describe()` 内省
- [ ] 命名空间规范（随 v2 落地）：`_validate_name`（1-3 段 snake_case，保留 `zen`/`internal`/`t_` 前缀）、热路径扁平 HashMap + 冷路径层级索引、破坏性变更 = 新名 + freeze 旧名
- [ ] 测试 +7（实例）+4（命名空间）
- 验收：`describe()` 输出可用于编辑器侧函数目录展示

### Phase v3：单节点多函数 pipeline（预估 2 周）
- [ ] pipeline 数组顺序 await；`$step` 前向引用校验
- [ ] `emit` 三态（last/as/all）；`as` 必填且唯一；`traceData.steps` 逐步留痕
- [ ] 测试 +9
- 验收：pipeline 任一步失败时 traceData 可定位到具体 step

### Phase v3.5：foreach 迭代（预估 1~2 周）
- [ ] foreach 求值为数组；`$item` 点路径标记
- [ ] 静态参数循环外渲染一次；fail-fast 错误带 `foreach[i]` 定位；`parallel: true` 留作后续
- [ ] 测试 +8
- 验收：1000 条 `$item` 上限边界测试通过

## 3. 轨道二：zen 引擎 ⇄ jdm-editor 联动

背景：jdm-editor（本组织 fork）业务视图把单元格表达式渲染为「字段+操作符+类型化值」自然语言控件，其文档明确要求对本引擎 `core/expression` 的 unary 文法做往返验证；其 WASM 侧锁死 `@gorules/zen-engine-wasm` **0.23.1**，而本仓已至 **v2.0**。上游 2026-07 的 nl token 流提交（`6858c1b`、`1cb74e6`）与编辑器业务视图属同一功能域。

- [ ] **unary 往返 conformance harness**：以 jdm-editor `wasm-roundtrip` 测试语料 + 本仓 `test-data/`（89 个业务决策图）为对拍基线，验证编辑器业务视图产出的规范形态表达式（`[a..b]` 区间、`d($).weekday() in [...]` 等，对照 jdm-editor `docs/nl-expression-builder.zh-CN.md` 第五节）在本引擎 v2 全部可解析、可求值
- [ ] **nl token 流契约对齐**：对比本仓 `core/expression` nl 模块输出与 jdm-editor `ExpressionBuilder` 消费格式，产出 token 流契约文档（为 TODO.md「编辑器路径 B：nlTokenizeBatch 芯片视图」冻结契约；实施在 jdm-editor 仓，此处只定义契约）
- [ ] **WASM 对齐检查**：盘点 0.23.1 → v2.0 的语法/行为漂移（重点：unary 文法、nl 模块是否已进 WASM 产物），决定 jdm-editor 是否升级 wasm 依赖及其时机
- 验收：conformance harness 进 CI（本地分支即可），漂移清单成文

## 4. 轨道三：基准与性能

- [ ] **跨引擎基准**：ZEN vs expr-lang vs Aviator，复用现成 `benchmark/` 框架（`manifest.json` 10 场景 graph+policy、`gen.mjs` fixtures、rust/node/python 三 runner、`compare.mjs`），float/decimal 双档
- [ ] **基准结果落盘**：当前基准即跑即弃、无存档——建立 `benchmark/results/` 结果归档规范（版本 + 机器 + 日期），性能回归有据可查
- 验收：三引擎对比表成文，ZEN 弱项场景清单输出（供上游参考或本地优化立项）

## 5. 轨道四：绑定与稳定性

- [ ] **uniffi 四语言测试 CI 观察**：测试套件为 HEAD 最新提交，确认 Kotlin/Swift/C#/Java CI 全绿；任何红项优先修复
- [ ] **消费端冒烟**：上游每次 publish（nodejs/python/uniffi/go）后跑消费端回归（node jest、pytest、绑定测试），防上游补丁版引入回归
- [ ] **上游未合并方向评估**：远程陈旧分支透露的候选——`feat/add-batch-evaluation-for-python`（Python 批量求值）、`feat/customizable-fn-timeout`、`feat/schema-validation`、`feat/interval-iterator`、`feat/rc-variable`、`feat/passthrough-nodes`——逐项判断「上游会做 / 需自行实现 / 放弃」，需自行实现的进候选池排期

## 6. 候选池（未排期，含风险标注）

| 候选 | 说明 | 风险标注 |
|---|---|---|
| zen-expression Level 2 fork | CEL 式动态函数注册（`FunctionKind::Custom` + thread-local 注册表），唯一**动引擎内部**的候选项 | 高：fork 后上游同步成本陡增，需轨道一证实宿主侧方案不够用才立项 |
| Excel LAMBDA 式 sub-decision 函数库 | 团队规范层面 | 低：纯规范文档 |
| Rust 宿主同构骨架 | `CustomNodeAdapter` registry | 低：与轨道一同构，可复用其设计 |
| 自定义函数 `parallel: true` | foreach 并行迭代 | 中：依赖 v3.5 落地后的并发模型 |

## 7. 排期总览（周粒度）

| 周 | 主线（轨道一） | 并行轨 |
|---|---|---|
| W1 | **Phase 0 基线巩固**：本 ROADMAP 与 `.gitattributes` 入库、锁定策略执行、conformance harness 骨架（轨道二启动） | 轨道四 uniffi CI 观察 |
| W2~3 | Phase v1 基础 handler 骨架 | 轨道二 conformance 语料对拍 |
| W4~5 | Phase v2 函数实例 + 命名空间 | 轨道二 nl 契约文档；轨道三基准搭架 |
| W6~7 | Phase v3 pipeline | 轨道三跨引擎基准跑分落盘 |
| W8~9 | Phase v3.5 foreach | 轨道二 WASM 对齐决策；轨道四上游分支评估 |
| W10 | 主线收口：全量回归 + 文档补全 | 候选池评审，确定下一周期 |

> 主线关键路径约 9~10 周；轨道二/三/四均为可穿插的独立轨，人力不足时轨道三可顺延至主线收口后。
