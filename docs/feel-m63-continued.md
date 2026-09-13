# M6.3 续轮：符合度冲刺执行计划

> 日期：2026-09-14。基线：67.2%（2240/3334）。
> 基于 TCK 失败报告的逐条表达式分析，识别出四类可修复根因。

## 一、失败分类（1201 个失败用例）

| 根因 | ~用例数 | 修复方案 |
|---|---|---|
| A: `<expected>` 内嵌 `<component>` 包装 | ~100 | tck2json 识别 component 并序列化为 context |
| B: 空 expr（TCK 输入/中间节点用例） | ~30 | tck2json 跳过 expr 为空的 case |
| C: datetime 构造/比较边界 | ~40 | `date and time(s)` 补 date-only 字符串重载；命名时区→null |
| D: context key 含空格 / FEEL 函数名 key | ~10 | context 字面量 key 支持反引号名 |
| E: 输入数据依赖的复杂结构（列表过滤等） | ~100 | `Employees[expr]` 列表过滤语法 + 复杂输入解析 |
| F: regex | ~56 | D6 维持字面量模式 |
| G: lambda / 跨决策调用 | ~35 | DMN 模型图范围外 |
| H: unicode 大小写 | ~11 | 需 Unicode 表，后移 |
| 其余零散 | ~630 | 量词/排序/for/coercion 等已有但 TCK 期望格式差异 |

## 二、本轮批次（可落地、影响最大）

### 批次 M6.3-A：component-aware expected 提取（~100 用例）

tck2json 改造：`<expected>` 内如有 `<component name="X">` 子元素，
将其序列化为 JSON 对象（`{"X": value, ...}`）而非单一 `want_raw`。
runner 侧比较时也按 context 结构比对。

- 修复 0040/0041（Boxed Context）、0002（多组件布尔）、0004（Lending）等
- 预计修复 ~100 个 0/N 组用例

### 批次 M6.3-B：跳过空表达式用例（~30 用例）

tck2json 在 expr 为空时跳过并计入 `skipped` 计数。

### 批次 M6.3-C：date and time(s) 补 date-only 重载（~20 用例）

`date and time("2018-12-08")` → datetime at midnight（当前仅接受完整 datetime 串）。
同时：命名时区（`@Europe/Paris`）→ null（D2 固定偏移范围外）。

### 批次 M6.3-D：context key 含空格（~10 用例）

`{foo bar: "foo"}` — context 字面量 key 解析器支持裸多词键（FEEL 规范允许）。
当前仅支持单 token key 或反引号名。

### 批次 M6.3-E：列表过滤语法 `list[expr]`（~30 用例）

`Employees[dept=20]` — 方括号内为布尔谓词时对列表做过滤（非索引）。
实现：若索引表达式引用了迭代变量（隐式 `?` 或上下文属性），则过滤；否则索引。

## 三、后续轮次（不在本轮范围）

- Batch E：Range 一等值 + 14 范围谓词
- Regex 引擎（matches/replace 完整版）
- Unicode 大小写表
- DMN 模型图求值
- CI / fuzzing（D4 未决）

## 四、估时

A(2d) + B(0.5d) + C(1d) + D(1d) + E(3d) ≈ **7.5 天**。
优先级：A > B > C > D > E。A+B 即可将符合度从 67.2% 拉到 ~72%。

## 五、与既有文档的关系

- 主计划：[feel-roadmap.md](feel-roadmap.md) M6 章节
- 上一轮：[feel-m63-plan.md](feel-m63-plan.md)（六批次框架，本文为深化执行）
- FEEL 语义参考：[expression-engines.md](expression-engines.md)
