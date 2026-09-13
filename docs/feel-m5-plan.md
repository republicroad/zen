# M5 详细执行计划：内置函数库全量 + Unary Tests

> 制定日期：2026-09-13。依据：DMN 1.5 规范 §10.3.2 内置函数表（经 KIE DMN FEEL Handbook
> 与 Camunda 文档核对，全量约 87 个）+ [feel-roadmap.md](feel-roadmap.md) M5 章节。
> 本文是 M5 的任务分解与**验收清单**：每个函数一行，实施时逐个打勾。
>
> **执行状态（2026-09-13）**：T5.0 + 批次 A/B/C/D + unary tests ✅ 已完成并验证
> （双后端 45/45）。**批次 E（Range 一等值 + 14 个范围函数）按计划后移**至 M6 之后
> （roadmap 已注明"87 − 14 = 73 核心交付不变"）。

## 〇、基线与目标

- 基线：M4 完成（39/39，234 表用例；已实现 15 个内建 + 5 个构造函数）
- 目标 1：DMN 1.5 内置函数全量（约 87 个，分五批）
- 目标 2：unary tests 决策表条件层 + 与 jdm-editor/zen unary 语料交叉对拍
- 交付口径：函数面覆盖清单（87 中实现 N 个）成文，双后端全绿

## 一、T5.0 工程前置：注册表表驱动重构（估 3 天）

- [ ] `callBuiltin` 的散写 if 链重构为 comptime 注册表：
      `{ normalized_name, min_arity, max_arity, kind }` 元数据表 + 编译期生成查表
- [ ] 现有 15 函数迁入表；`isBuiltinName`/arity 预检统一走表
- [ ] 多词名合并（`string length`）与 `date and time` 特例保持行为不变
- 退出标准：现有 39/39 全绿，新增函数只需加表项 + 实现体

## 二、批次 A：字符串（9 新增）+ 数值（10 新增）（估 4 天）

- [ ] `substring(s, start[, len])`（FEEL 1-based，负 start 语义对齐规范）
- [ ] `substring before(s, match)` / `substring after(s, match)`
- [ ] `contains(s, match)` / `starts with` / `ends with`
- [ ] `string join(list[, delim])`
- [ ] `split(s, delim)` / `replace(s, pattern, repl[, flags])` / `matches(s, pattern[, flags])`
      —— **决策点 D6**：regex 方案。选项：(a) 自研正则子集；(b) PCRE2 C 互操作；
      (c) 一期仅字面量模式（无元字符时正确，含元字符返回 null 并文档标注）。**建议 (c)**，
      与 TODO.md"regex 山"结论一致，完整方案随 unary tests 对拍结果再定
- [ ] `decimal(n, scale)`（half-even 到 scale 位，复用 M3 roundSig）
- [ ] `floor/ceiling(n, scale)` 重载（现有整值版扩展 scale 参数）
- [ ] `round up/down/half up/half down(n, scale)`（四种显式模式）
- [ ] `modulo(dividend, divisor)` / `sqrt/log/exp`（f64 fallback，同 pow 先例）
- [ ] `odd(n)` / `even(n)`
- 新增测试 ≥ 40（每个函数正/反例 + null 传播 + 类型不符）
- 退出标准：批次 A 函数清单全勾

## 三、批次 B：列表（20 新增）+ 排序（1）（估 4 天）

- [ ] `count` / `min` / `max` / `sum` / `mean` / `product` / `median` / `stddev` / `mode`
      （单列表或变参双形态；min/max/mean 对非数值/日期混合 → null）
- [ ] `all(list)` / `any(list)`（三值逻辑：all 空表 true、any 空表 false，含 null 传播）
- [ ] `list contains(list, element)`（deep equal）
- [ ] `append(list, item...)` / `concatenate(list...)` / `sublist(list, start[, len])`
- [ ] `insert before(list, pos, item)` / `remove(list, pos)` / `reverse(list)`
- [ ] `index of(list, match)`（位置列表，deep equal）
- [ ] `union(list1, list2)`（distinct 合并）/ `distinct values(list)` / `flatten(list)`
- [ ] `list replace(list, pos, item)` / `list replace(list, match, item)`（match 为 lambda）
- [ ] `sort(list, precedes)`（precedes 为 function value，调 M2 的 invoke 链）
- 退出标准：list 语义边界（空表/null 元素/嵌套 deep equal）全绿；测试 ≥ 45

## 四、批次 C：Context（6 新增）（估 2 天）

- [ ] `get value(m, key)`（等价现有 nav 语义，缺失 → null）
- [ ] `get entries(m)`（→ `[{key, value}]` 列表）
- [ ] `context({a:1,...})`（字面量构造）
- [ ] `context put(c, k, v)` / `context put(c, keys-list, v)`（嵌套路径，不可变拷贝）
- [ ] `context merge(c1, c2, ...)`（后者覆盖，last-wins 与现有语义一致）
- 新增测试 ≥ 15
- 退出标准：context 嵌套操作全绿

## 五、批次 D：转换补全 + 时间抽取 + is（约 10 新增）（估 3 天）

- [ ] `number(s[, grouping, decimal])`（分组/小数符号可配置的字符串转数）
- [ ] `string(any)`（全类型 → FEEL 字面量字符串，复用 formatValue）
- [ ] `date(date-time)` / `time(date-time)` 重载补全（从复合值抽取部分）
- [ ] `years and months duration(from, to)`（date - date 的 YM 版：月份差 + 月末语义）
- [ ] `day of year(d)` / `day of week(d)`（1=周一）/ `month of year(d)` / `week of year(d)`（ISO 8601 周数）
- [ ] `is(v1, v2)`（同类型且相等）
- 新增测试 ≥ 20
- 退出标准：转换类与时间抽取全绿

## 六、批次 E：Range 一等值 + 范围函数（14 新增）（估 5 天）⏩ 已后移至 M6 之后

- [ ] `Value` 新增 `range` 变体（start/end/open-close，元素类型限 number/date/time/datetime）
- [ ] 语法：区间字面量 `[a..b]`/`(a..b]` 提升为主表达式（现仅限 in 测试上下文）
- [ ] 范围谓词 14 个：`before / after / meets / met by / overlaps / overlaps before /
      overlaps after / finishes / finished by / includes / during / starts / started by / coincides`
      （操作数：值与值、值与 range、range 与 range；类型不匹配 → null）
- [ ] `.start` / `.end` / `.start included` / `.end included` 分量导航
- [ ] `in` 与 between 保持现有语义（回归确认）
- 新增测试 ≥ 30（区间关系真值表 + 混合类型）
- 退出标准：范围函数真值表全绿；`[a..b]` 可作为一等值参与比较/赋值/导航

## 七、Unary Tests 层（估 4 天）

- [ ] 独立文法入口 `parseUnaryTests`：隐式主语 + `?` 输入引用（**决策点 D7**：
      FEEL 标准 `?` 为主，是否兼容 zen 风格 `$`——建议双支持，成本一行）
- [ ] 形态：裸字面量（= 相等）、比较前缀（`> 5`）、区间、`in`/`not in`、
      `between`、逗号析取（OR）、`not(...)`、`-` 恒真、函数调用/谓词直接作布尔
- [ ] 公共 API：`evalUnaryTests(alloc, source, input_value, env) → Result`（bool + 诊断）
- [ ] **交叉对拍**：jdm-editor `wasm-roundtrip` 语料 + zen `unary.rs` 语料
      （ROADMAP 轨道二联动点；zen 的 `$` 主语语料直接验证 D7 兼容层）
- [ ] 复杂表达式自动落入 custom 模式的判定标准成文（对齐 jdm-editor 文档"规范形态"表）
- 新增测试 ≥ 25 + 语料对拍报告
- 退出标准：两套外部语料全绿或差异清单成文

## 八、收口（估 2 天）

- [ ] 函数面覆盖清单（本文第二~六节）逐项复核打勾，统计"87 中实现 N"
- [ ] 全量表驱动用例 ≥ 350；双后端 39 → 目标全绿
- [ ] 独立审查一轮（数值/边界/溢出专项，沿用 M3/M4 纪律）
- [ ] README/roadmap 更新，M5 勾选

## 决策点汇总

| # | 决策 | 建议 |
|---|---|---|
| D6 | regex 方案（replace/matches） | 一期字面量模式 + 文档标注，完整方案后置 |
| D7 | unary tests 主语符号 | `?`（FEEL 标准）+ `$`（zen 兼容）双支持 |

## 估时汇总

T5.0 (3d) → A (4d) → B (4d) → C (2d) → D (3d) → E (5d) → Unary (4d) → 收口 (2d) ≈ **3.5~4 周**；
批次 A/B/C 可并行推进时压缩到 ~3 周。范围函数（批次 E）若决策放宽可整体后移至 M6 之后，
M5 核心交付不变（87 - 14 = 73 函数 + unary tests）。
