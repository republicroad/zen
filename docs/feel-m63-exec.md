# M6.3 执行计划：符合度冲刺（67.2% → 78%）

> 日期：2026-09-14。基于 TCK 1201 个失败用例的**精确子类归因**（非粗略估计）。
> 基线：67.2%（2240/3334），双后端 45/45。

## 一、失败精确归因（按修复优先级）

### 1. 0100-arithmetic — context 类型传播缺失（125 用例）

TCL 大量测试 `{a: 10} * 1`、`context + string` 等 context 操作数与
不兼容类型运算的场景。当前 evalBinary 的数值/字符串分支只检查
`lv == .number`，但 **context 类型没有被显式拦截**——它落入
else 路径返回 null ✓。**但是**：`{a: 10} * "s"` 应 null 却可能走
到 string+string 或其他分支。

**修复**：evalBinary 的 mul/div/sub/add 在操作数为 context/list 时
显式返回 null（不是靠 else 兜底）。

### 2. 0100-arithmetic — duration 算术（44 用例）

`10 * @"P1D"` 在 CLI 可运行（返回 P10D），但 TCK runner 中仍失败。
可能原因：TCK 期望值格式与我们 formatDT 输出不一致（如期望 `P10D`
但我们输出 `P10D` ✓ 或 `P1W3D` 等其他规范化形式），或 duration 字面量
`@"-P1D"` 解析失败。

**修复**：排查 formatDT 输出与 TCK want_raw 的逐字符差异。

### 3. 0100-arithmetic — 指数精度（15 用例）

`3 ** 4 ** 5` 溢出 → null ✓；`-5 ** 2` → -25 ✓；`5 ** 2.55` →
f64 路径 ✓。但 `**` 结合性/优先级需确认（右结合 ✓ 已实现）。

### 4. 0072-feel-in — 比较形式已修 ✓ / 嵌套区间列表 + eq/neq 待修（81→~28 用例）

M6.2 已修 `in <= 10` 等比较形式。剩余：
- `in [[2..4], [1..3]]` → 区间列表（需外层列表每个元素是区间→析取）
- `in =10` / `in !=10` → 相等/不等测试
- `in (1, < 5, >=10)` → 混合（值 + 比较前缀）
- `in ("c", < "c", >="d")` → 同上混合

### 5. 0068-feel-equality — 索引/属性 null 传播（47 用例）

`true[1] = true` → `true[1]` 索引非列表 → null → `null = true` → false。
当前已实现 ✓。但 TCK 仍挂——需要排查是 want 格式还是实际语义差异。

### 6. for-loops（17 用例）

`for i in [1,2,3] return i + 1` → [2,3,4] CLI ✓。
TCK 仍挂可能因为 want 格式（`[2,3,4]` vs `[2, 3, 4]` 空格差异）。

## 二、执行批次

| 批次 | 内容 | 影响用例 | 估时 |
|---|---|---|---|
| **B1** | context/list/string 类型错误传播显式化 | ~125 | 0.5 天 |
| **B2** | duration 算术 TCK 格式对齐 | ~44 | 0.5 天 |
| **B3** | `in` eq/neq + 混合形式 + 区间列表 | ~40 | 1 天 |
| **B4** | equality / for-loops / want 格式排查 | ~64 | 1 天 |
| **合计** | | **~274** | **3 天** |

## 三、目标

67.2% → 修复 274 → **(2240+274)/3334 = 75.4%**

## 四、与既有文档的关系

- 主计划：[feel-roadmap.md](feel-roadmap.md) M6 章节
- 前置：[feel-m63-plan.md](feel-m63-plan.md)（M6.3 框架计划）、[feel-m63-continued.md](feel-m63-continued.md)（component 提取等续轮计划）
- FEEL 语义参考：[expression-engines.md](expression-engines.md)
