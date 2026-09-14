# M7 执行计划：corpus 修复 + 符合度冲刺

> 日期：2026-09-14。基线：67.2%（2240/3334），1094 失败。
> **结果（2026-09-14 完成）：85.1%（2731/3211）**。corpus 重写带来 67.2% → 78.0%
> 的上浮，随后 datetime/`is`/时间属性/索引语义/`in` 形式/duration 算术/命名参数/
> range 表达式/列表过滤/`partial`/multi-for 等语义修复到 85.1%。
> 下一轮见 [feel-m8-plan.md](feel-m8-plan.md)。

## 〇、关键取证结论（本轮规划新发现）

对 `conformance/report.txt` 的空 expr 失败逐例与 TCK 原始 XML（`/tmp/dmn-tck/TestCases`）
对拍后确认：**相当比例的"失败"不是引擎 bug，而是 `tools/tck2json.zig` 提取失配**。

证据链：

1. `0001-filter#filter01`：`expr=Employees[dept=20].name`，原始 XML expected 是
   `<list>` `["Adams","Ford"]`；corpus 却记录 `want_raw=7792 / kind=decimal`，
   且输入 `Employees` 被记成标量 `7792`。→ **`<list>/<component>` 结构化值完全不
   支持，取值逻辑向下个出现的标量值漂移（错位配对）**。
2. `0004-lending#Adjudication`：`expr="ACCEPT"`，want 却是 `6000`（另一个决策的
   输出）→ **中间决策节点（无 expected）未跳过，expected 被顺延错配**。
3. 173 个空 expr 失败（169 个无组名 + 4 个 0090-feel-paths）：输入/中间节点被
   误提取为用例。
4. `0003-iteration`、`0005-literal-invocation`（PMT/fee）等组同样受错位影响。

含义：当前 67.2% 是**低估值**；修复提取层后真实引擎符合度会自然上浮。
因此 corpus 修复列为第一批次（原先排在后面是错的）。

## 一、批次

### 批次 M7-A：tck2json 提取层重写（头号，估 2~3 天）

- [ ] 递归值解析器：`<value xsi:type=...>` 标量、`<list><item>`、
      `<component name>`、`<nil>`，输出嵌套 JSON（kind: list/context）
- [ ] 输入节点同样支持结构化值（`Employees` 是列表输入）
- [ ] 用例对齐：每个 `<testCase>` 只取**有 expected 的最后一个 resultNode**
      作为被测决策；无 expected 的中间节点不生成用例
- [ ] 跳过空 expr 用例（连同 173 个空 expr 噪声）
- [ ] 重新生成 corpus + 报告，记录符合度上浮幅度
- 验收：空 expr 失败归零；0001/0003/0004/0005 组大量转绿

### 批次 M7-B：datetime 构造与函数补全（~60+ 用例，估 2 天）

- [ ] `date and time(datetime, time)`：用 time 替换 datetime 的时刻部分
      （`date(date and time(date and time("2017-08-14T14:25:00"),time("10:50:00")))`）
- [ ] `time(datetime)` / `date(datetime)`：抽取部分
- [ ] `time(h, m, s, offset-duration)` 四参重载；`date and time(date, time, offset)` 三参
- [ ] `is(@"23:00:50", @"23:00:50Z")`：offset 等价性比较（不含命名时区，
      命名时区 `@Australia/Melbourne` 仍属 D2 排除项，允许其继续失败）
- [ ] 新增 tests.zig 用例 ≥ 15

### 批次 M7-C：`in` 比较形式补遗 + 列表过滤（~40 用例，估 1~1.5 天）

- [ ] `in =expr` / `in !=expr`（M6.2 已做 `< <= > >=`，补齐等/不等）
- [ ] `in [[2..4],[1..3]]`：区间列表析取（M6.3 已做 ✓ 验证）
- [ ] `Employees[dept=20].name` 列表过滤语法（corpus 修复后此语法成为真实
      被测项）：`list[boolExpr]` → 过滤，`.path` 逐元素投影
- [ ] 新增 tests.zig 用例 ≥ 10

### 批次 M7-D：context / 迭代补全（~30 用例，估 1~2 天）

- [ ] 0003-iteration `for i in Loans return PMT2(i)`：函数经 context 引用
      调用（corpus 修复后复测）
- [ ] `get entries` 输出结构与 TCK 对齐
- [ ] `context put/merge` 1146 组失败模式排查（28 个）
- [ ] 新增 tests.zig 用例 ≥ 10

### 批次 M7-E：regex 最小引擎（~40 用例，估 3~5 天，可后移）

- [ ] 自研回溯引擎：`.` `*` `+` `?` `[]` `[^]` `{n,m}` `|` `()` `^` `$`
- [ ] `matches(s, pattern[, flags])` / `replace(s, pattern, repl)` 接入
- 替代：工程量过大则维持 D6 字面量模式并记录为已知限制

### 批次 M7-F：工程加固（估 2 天）

- [ ] lexer/parser 属性测试（随机输入不崩溃、深度限制）
- [ ] 溢出边界用例补全
- [ ] `conformance/regress.sh` 门禁脚本（符合度 < 基线即失败）

## 二、估时与预期

| 批次 | 估时 | 预期 |
|---|---|---|
| M7-A corpus 重写 | 2~3 天 | 符合度上浮（预估 67.2% → 75%±） |
| M7-B datetime 补全 | 2 天 | +40~60 |
| M7-C in 补遗 + 过滤 | 1~1.5 天 | +30~40 |
| M7-D context/迭代 | 1~2 天 | +20~30 |
| M7-E regex（可后移） | 3~5 天 | +40 |
| M7-F 工程加固 | 2 天 | 质量门禁 |
| **合计** | **~8~12 天** | **≥ 80%** |

## 三、不做（明确排除）

- 命名时区（tzdata，`@Australia/Melbourne` 等，D2）
- 0076-feel-external-java（Java 集成）
- now() / today()（非确定性，D5）
- DMN 模型图求值（跨决策依赖图）
- 交叉编译（用户明确排除）

## 四、与既有文档的关系

- 主计划：[feel-roadmap.md](feel-roadmap.md)
- 上轮：[feel-m63-plan.md](feel-m63-plan.md)、[feel-m63-exec.md](feel-m63-exec.md)、
  [feel-m63-continued.md](feel-m63-continued.md)
- FEEL 语义对比：[expression-engines.md](expression-engines.md)
