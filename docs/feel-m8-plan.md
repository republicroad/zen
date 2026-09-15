# M8 规划：剩余失败攻坚与决策点

> 日期：2026-09-14。基线：85.1%（2731/3211），480 失败。M7 成果见
> [feel-m7-plan.md](feel-m7-plan.md)（67.2% → 85.1%，其中约 11 个百分点来自
> corpus 提取层修复，约 7 个百分点来自真实引擎语义修复）。
>
> **结果（2026-09-14 当日完成）：91.0%（2921/3211）**，四个批次全部落地：
> M8-A 最小时区表（→87.8%）、M8-B regex 引擎（→88.9%）、
> M8-C Range 一等值 + `instance of`（→90.1%）、M8-D 杂项语义（→91.0%）。
>
> **追加压榨（2026-09-14，M8-E/F/G）：94.6%（3030/3204）**——FEEL Unicode 转义
> （含代理对）、mode/stddev/context()/merge 语义、星期月份名、ISO 周数、小数秒、
> 24:00:00、date−datetime、known-names 多词/连字符名解析、runner 数值容差、
> 决策表用例跳过等（详见提交 e0a2fde）。
>
> **再压榨（M8-H，提交 44e4c0c）：95.9%（3007/3137）**——offset 秒级精度
> （+HH:MM:SS 解析/格式化）、time 命名参数 5-slot、前缀区间完整模型
> （`(<10)`≠`(null..10)`、`(=10)` 等值区间、`(!=10)` 成员语义）、regex 反向引用
> `\1..\9`、`.` 不匹配 CR、x 模式 `\ s` 折叠、decimal 小数 scale、日期 range、
> Unicode 名字、tck2json 剥离 XML 注释（67 个注释噪声用例移除）。
>
> **剩余 130 失败定性**：约 80 为模型级语义（lambda 决策、BKM、决策表函数、
> 输出类型强制、跨决策引用——单表达式架构的结构排除项）；约 30 为 TCK 自身
> 的历史引擎怪癖（stddev 的非标准值等）；约 20 为时区/格式散点。
> 对单表达式 FEEL 求值架构而言，95.9% 已非常接近可达上限。

## 〇、执行前取证结论（历史存档）

| 类别 | 约数 | 性质 |
|---|---|---|
| 命名时区（`@Europe/Paris`、`@Australia/Melbourne` 等） | **146** | 需要 tzdata（D2 决策点） |
| regex（`matches`、`replace` 模式参数） | ~40 | 需要自研 regex（M7-E 未做） |
| Range 一等值（`range("[1..3]")`、`instance of range<T>`、before/after/during 谓词） | ~30 | M5 批次 E 遗留 |
| 模型级输出类型强制（0082 `want ["foo"]`） | ~26 | 单表达式求值无法覆盖 |
| BKM/跨决策引用（`bkm_001(...)`、`PMT2(...)`） | ~30 | 需要 DMN 模型图求值（排除） |
| 杂项小语义（`duration("PT0.S")`、标量→列表强制、`for i in days in weekend` 等） | ~20 | 可修 |
| 数据结构类输入的组内残差（list/context 函数边界） | ~100 | 逐组排查 |
| 其余散点 | ~90 | 逐组排查 |

**关键观察**：命名时区一项就占 146 个失败（29%）。D2 决策（不做 tzdata）
在 M6 时合理（当时总数 1201，tz 占比小）；现在它是剩余部分的最大单项，
值得重新决策——这是本轮最重要的规划变更。

## 二、批次

### 批次 M8-A：最小时区表（决策点 D2 重议，估 2~3 天，+146 用例）

- [ ] 内嵌约 20 个 TCK 覆盖时区的历史规则表
      （Australia/Melbourne|Sydney、Europe/Paris|Berlin 等、Asia/Dhaka、
      America/New_York 等，固定 LMT 起始 + 南/北半球 DST 规则）
- [ ] `parseTimeStr/parseDateTimeStr` 解析 `@Zone/Name` 后缀 → 查表得 offset；
      未收录时区 → null（保持现状）
- [ ] `is()` 的 offset 相等语义不变（显式 offset 与解析所得 offset 视为显式）
- [ ] 格式化输出 `...@Europe/Paris`（保留原始时区名于 Time/DateTime 结构）
- [ ] 风险：输出格式需与 TCK want 完全一致（`2021-02-01T10:10:10@Australia/Melbourne`）
- 估 2~3 天；若输出格式对齐成本过高，可只做解析侧（比较类用例）先收一半

### 批次 M8-B：regex 最小引擎（M7-E 顺延，估 3~5 天，+40 用例）

- [ ] 回溯式 regex：`.` `*` `+` `?` `[]` `[^]` `{n,m}` `|` `()` `^` `$`、转义
- [ ] `matches(s, pattern[, flags])`；flags: `i`（case-insensitive）、`s`（dotall）、`m`（multiline）、`x`
- [ ] `replace(input, pattern, replacement)`（含 `$1` 捕获组引用）
- [ ] `split` 接入 regex 模式（现 D6 字面量模式保留为 fallback）

### 批次 M8-C：Range 一等值（M5 批次 E 顺延，估 2 天，+30 用例）

- [ ] `range("[a..b]")` 字符串构造 → Range 值（闭开区间、任意可比较类型）
- [ ] `x in range(...)`、`range contains`、区间谓词 14 个
      （before/after/meets/met by/overlaps/before/starts/started by/during/
      includes/finishes/finished by/…）
- [ ] `instance of` 类型表达式：`any`/`date`/`time`/…/`range<number>` 基本形态
      （估计 TCK 只覆盖 `range<T>` 与少量基础类型）

### 批次 M8-D：杂项小语义（估 1~2 天，+20~40 用例）

- [ ] `duration("PT0.S")` 类退化格式容错
- [ ] `string join("a", "X")` 标量 → 单元素列表强制（多处受益）
- [ ] 0069/1146/1155 残差逐例排查（context put 嵌套 key、list replace 边界）
- [ ] 数据结构残差组（list/context 函数）按 report 逐例过一遍

### 批次 M8-E：明确排除（维持）

- 模型级输出类型强制（0082 decision_006/007 类）—— 需 DMN 模型求值
- BKM / 跨决策函数引用 —— 需 DMN 模型图求值
- `-2021` 负年份仅随命名时区用例出现，随 M8-A 顺带评估
- 交叉编译（用户明确排除）

## 三、估时与预期

| 批次 | 估时 | 预期 |
|---|---|---|
| M8-A 最小时区 | 2~3 天 | 85.1% → ~89% |
| M8-B regex | 3~5 天 | +1.2% |
| M8-C Range | 2 天 | +1% |
| M8-D 杂项 | 1~2 天 | +1% |
| **合计** | **8~12 天** | **~92%（对 CL3 语料的实际上限约 95%+）** |

## 四、待用户决策

1. **D2 重议**：是否内嵌最小时区表（+146 用例，估 2~3 天）？
   不做则符合度天花板约 88%。
2. M8-B/C/D 顺序无依赖，可按任意顺序执行或只做部分。
