# M6.3 执行计划：符合度冲刺（67.2% → 目标 80%+）

> 制定日期：2026-09-14。基于 TCK 符合度报告 1201 个失败用例的逐组归因，
> 按根因分六批，每批标注预估修复数。当前基线：67.2%（2240/3334）。

## 失败根因归类

| 根因 | 影响用例数 | 涉及组 |
|---|---|---|
| R1: duration×number 未生效 | ~100 | 0100-arithmetic |
| R2: 输入绑定后仍缺函数/语义 | ~169+80 | 0001-0008, 0069, 0074, 0082 等 |
| R3: `in` 嵌套区间列表 / 比较形式未覆盖 | ~81 | 0072-feel-in |
| R4: datetime±duration / date 函数补全 | ~69 | 1117, 1116, 1121 |
| R5: context put/merge/function 补全 | ~52 | 1146, 1145, 1147, 0080, 0057 |
| R6: lambda 递归 / 跨决策调用 | ~35 | 0092, 0084 |
| R7: regex | ~40 | 1109, 1111 |
| R8: 类型错误传播 / equality | ~47 | 0068, 0103 |
| R9: unicode / at-literal / 其他 | ~40 | 0083, 0093, 0098 等 |

## 批次规划

### 批次 1：duration 算术调试 + 修复（R1，~100 用例，估 1 天）
- [ ] 排查 `10 * @"P1D"` 为何返回 null——scaleDuration 已实现但测试仍挂
- [ ] `@"P1D" * 10` 反向也修
- [ ] duration / number 除法路径
- [ ] 测试：0100-arithmetic duration 子集全绿

### 批次 2：类型错误传播（R8 + R1 的 context 子集，~80 用例，估 1 天）
- [ ] context ± number/string/list → null（DMN：类型不符 → null，非报错）
- [ ] `"10" * {a: 10}` → null；`true * {a: 10}` → null
- [ ] `[10] * {a: 10}` → null；`{a: 10} * "s"` → null
- [ ] `true[1] = true[1]` → null = null → true（索引非列表 → null 已有）
- [ ] NaN 比较 → null
- 新增测试 ≥ 15

### 批次 3：`in` 嵌套区间列表（R3，~60 用例，估 2 天）
- [ ] `in [[2..4], [1..3]]` → 外层列表的每个元素是区间 → 析取
- [ ] `in <= 10` / `in >= d` / `in < expr` / `in > expr` → 开放区间（M6.2 已有，需回归确认）
- [ ] `in time("10:30:10")` 等单值成员
- [ ] datetime / duration 区间端点比较
- 新增测试 ≥ 20

### 批次 4：date/time 函数补全（R4，~69 用例，估 2 天）
- [ ] `date and time(s)` 已有 ✓
- [ ] `date and time(date, time)` 已有 ✓
- [ ] `time(date-time)` 抽取 ✓ 已有
- [ ] `date(date-time)` 抽取 ✓ 已有
- [ ] **新增**：`date and time(date, time, offset)` 三参重载
- [ ] **新增**：datetime ± years-months-duration（日历月钳制）
- [ ] **新增**：date/time 属性 `.timezone offset`
- [ ] **排查**：1117-feel-date-and-time-function 的 32 个失败的具体模式
- 新增测试 ≥ 20

### 批次 5：context 函数补全（R5，~52 用例，估 2 天）
- [ ] `context put(c, key, value)` 已有 ✓——排查 TCK 用例为何仍挂
- [ ] `context merge` 已有 ✓——排查
- [ ] `get entries` 已有 ✓——排查（可能 want 渲染格式不匹配）
- [ ] `context(entries-list)` 已有 ✓——排查
- [ ] 1145-feel-context-function：FEEL context function 定义/调用
- 新增测试 ≥ 15

### 批次 6：lambda / for-loops 调试（R6，~35 用例，估 2 天）
- [ ] 排查 `for i in [1,2,3] return i + 1` 在 TCK runner 中失败的原因
- [ ] `for i in 2..4 return i`（range 迭代）
- [ ] `for i in xs, j in ys return ...` 多变量
- [ ] lambda 直接调用 `(function(x) x+1)(5)` 已有 ✓——排查 TCK 为何仍挂
- [ ] 跨决策 lambda 引用（需要 DMN 模型图——可能超出范围，标注）
- 新增测试 ≥ 15

### 批次 7：regex 最小引擎（R7，估 3~5 天，可后移）
- [ ] 自研回溯 regex：`.` `*` `+` `?` `[]` `[^]` `{n,m}` `|` `()` `^` `$`
- [ ] `matches(s, pattern)` / `replace(s, pattern, repl)` 切换到真 regex
- [ ] 替换引用 `$1` 等 capture group
- 替代方案：一期字面量模式已有 ✓——仅影响 TCK regex 专项用例

### 收口
- [ ] 重跑 `zig build tck-report`，对比 67.2% 基线
- [ ] 函数面覆盖清单更新
- [ ] 双后端全绿 + 独立审查

## 不做（明确排除）

- 0076-feel-external-java（Java 集成，超出范围）
- DMN 模型图求值（跨决策 lambda 引用需要模型图，表达式引擎边界）
- Batch E Range 一等值（后移至 M6.4/M7）
- 完整 Unicode 大小写映射（需 Unicode 表，后移）

## 估时

批次 1+2（1~2 天）→ 批次 3（2 天）→ 批次 4（2 天）→ 批次 5（2 天）→ 批次 6（2 天）→ 收口（1 天）
≈ **10~12 天**。批次 7 regex 可并行或后移。

## 目标符合度

67.2% → 批次 1+2 修复约 100~150 → **~72%**；批次 3~6 再修复约 150~200 → **~78~80%**。

## 与既有文档的关系

- 主计划：[feel-roadmap.md](feel-roadmap.md) M6 章节
- 上一轮：[feel-m5-plan.md](feel-m5-plan.md)（M5 批次 A-E，A-D 已完成、E 后移）
- FEEL 语义参考：[expression-engines.md](expression-engines.md) FEEL 列

## 执行顺序建议

批次 1+2 先行（修复最大根因 duration 算术 + 类型传播，~250 用例），
批次 3~6 可按人力并行，regex（批次 7）最后。每批次完成后跑
`zig build tck-report` 对比符合度变化。
