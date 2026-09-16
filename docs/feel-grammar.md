# FEEL 文法导出（PEG 记法）—— 与 `dev/zig` 实现逐条对应

> 日期：2026-09-16。本文是从 `src/parser.zig` / `src/lexer.zig` / `src/token.zig`
> **反向导出的描述性文法**（descriptive grammar）——我们的实现是手写递归下降 +
> packrat 记忆化（`peg.zig` 提供按 `(规则, 位置)` 的记忆化），不使用文法生成器，
> 因此本文是**移植规范**（porting spec）：任何语言按此文法实现即可获得与
> `dev/zig` 引擎一致（TCK CL3 95.9%）的解析行为。
>
> 记号：PEG 风格（`←` 序列、`/` 有序选择、`*` 重复、`?` 可选、`e{n}` 恰 n 次）。
> **实现特有扩展** 与 **与 DMN 规范的差异** 在 §6 单独标注。

## 0. 两个入口与解析模式

```
Parse(source, mode)   mode ∈ { Standard, UnaryTests }
```

- `Standard`（`feel.evaluate`）：完整表达式。
- `UnaryTests`（`feel.evalUnaryTests`）：决策表单元格——同一文法叠加
  **unary 模式**：① 表达式头部允许运算符先行形式（隐式 `?`，§4.1）；
  ② `not(...)` 为一元测试否定（§4.3）；③ 顶层逗号 = 析取（§4.4）。

解析器参数：`max_depth = 256`（嵌套守卫）、`known_names`（可选的
DMN 变量名提示，供多词/连字符名合并，§6.3）、`paren_list_open`
（`in (...)` 场景内的裸区间标志）。

## 1. 词法文法

标记间跳过空白：`WS ← (' ' / '\t' / '\r' / '\n')*`（字符串内部除外）。

```
Number      ← Digit+ ('.' Digit+)? ([eE] Sign? Digit+)?
              # 指数部分无数字则回退（`2e` 词法为 2 + 名字 e）
Digit       ← [0-9]
Sign        ← '+' / '-'

String      ← Quote (Escape / !QuoteChar Char)* Quote
Quote       ← '"' / "'"
QuoteChar   ← 与 Quote 同字符；字符串内出现裸行结束符 → 词法错误
Escape      ← '\\' ( 'n' → LF | 'r' → CR | 't' → TAB | '\\' | '"' | "'"
                   | 'u' Hex Hex Hex Hex            # \uXXXX
                   | 'U' Hex Hex Hex Hex Hex Hex    # \UXXXXXX
                   | HighSurrogate '\\' 'u' LowSurrogate   # 代理对合并
                   | Other → 原样保留 '\' Other )   # 未知转义透传（regex 模式串）
Hex         ← [0-9a-fA-F]

TemporalLiteral ← '@' String        # `@"…"`，内文交由时间解析器分类
QuotedName      ← '`' (!'`' Char)* '`'

Name            ← NameStart NameContinue*
NameStart       ← ASCII letter / '_' / ≥0x80 字节（Unicode 名字）
NameContinue    ← NameStart / Digit

Keyword         ← 'if' 'then' 'else' 'and' 'or' 'not' 'in' 'between'
                /  'true' 'false' 'null' 'function'
                /  'for' 'return' 'some' 'every' 'satisfies'
                # 大小写敏感；Name 匹配后查表；未命中 → 标识符
```

双字符运算符（先于单字符匹配）：`..` `<=` `>=` `!=` `**`。
单字符运算符/标点：`+ - * / = < > ( ) [ ] { } , : . ?`。

## 2. 标准表达式文法

```
Expression   ← IfExpr / ForExpr / QuantifiedExpr / OrExpr

IfExpr       ← 'if' Expression 'then' Expression 'else' Expression
               # else 必需（无 else 是解析错误）

ForExpr      ← 'for' Name 'in' Expression
               (',' Name 'in' Expression)*          # 多绑定 = 笛卡尔积
               'return' Expression

QuantifiedExpr ← ('some' / 'every') Name 'in' Expression
                 'satisfies' Expression

OrExpr       ← AndExpr ( 'or' AndExpr )*             # 左结合
AndExpr      ← Comparison ( 'and' Comparison )*      # 左结合

Comparison   ← Additive
             ( 'instance' 'of' TypeName              # 类型判定
             / '..' Additive                         # 范围表达式 lo..hi → 整数/日期列表
             / ('=' / '!=' / '<' / '<=' / '>' / '>=') Additive
             / 'between' Additive 'and' Additive
             / 'in' ( CmpPrefix Additive            # `in <= 10` 开放成员
                    / InRhs )                        # §4.2 成员选项集
             )?

TypeName     ← (Name / 'and' / '<' / '>')+          # 归一化：小写、去空白
               # 例：`date and time` → "dateandtime"；`range<number>` → "range<number>"

Additive     ← Multiplicative ( ('+' / '-') Multiplicative )*   # 左结合
Multiplicative ← Unary ( ('*' / '/') Unary )*                  # 左结合
Unary        ← ( '-' / '+' ) Unary                  # 前缀，可叠用
             / Power
Power        ← Postfix ( '**' Unary )?              # 右结合（指数经 Unary 回溯）

Postfix      ← Primary PostfixItem*
PostfixItem  ← '.' Name MergeProp?                  # 属性导航；相邻双名合并
             / '[' Expression ']'                   # 索引/过滤（数值=索引，
                                                    #  非数值=过滤，隐式 item）
             / '(' Args ')'                         # 调用

Args         ← ( NamedArg / Expression ) ( ',' ( NamedArg / Expression ) )*
NamedArg     ← NameSeq ':' Expression               # NameSeq 可含空格
               # （`start position: 2` 的参数名多词合并）

Primary      ← Number / String / TemporalLiteral
             / 'true' / 'false' / 'null'
             / '?'                                  # unary tests 的输入引用
             / FunctionLit / NameOrCall
             / '(' Expression ')'                   # 分组；内容为范围节点时
                                                    # 升级为区间字面量（§6.1）
             / List / Context
             / ']' RangeAlt                         # `]a..b]` / `]a..b[` 欧洲记法
             / 'not' '(' … ')'                      # 依模式分派（§4.3 / §5）
```

## 3. 名字与调用

```
NameOrCall   ← 'date' 'and' 'time' '(' Args ')'          # 多词内置（合并为 dateandtime）
             / 'years' 'and' 'months' 'duration' '(' Args ')'   # 同上
             / Name '(' Args ')'                         # 单词调用
             / KnownName?                                # known_names 合并（§6.3）
             / Name                                      # 普通引用

FunctionLit  ← 'function' '(' ParamList? ')' Expression  # 闭包；体内可递归
ParamList    ← Name (',' Name)*
```

## 4. Unary tests 文法（UnaryTests 模式）

### 4.1 运算符先行形式（隐式 `?`）

```
OpFirstUnary ← 'instance' 'of' TypeName
              / 'in' ( CmpPrefix Additive / InRhs )
              / 'between' Additive 'and' Additive
              / ('=' / '!=' / '<' / '<=' / '>' / '>=') Additive
              # 被测值绑定到 input_ref（`?`）
```

### 4.2 成员选项集 InRhs（`x in ⟨…⟩` 的右侧）

```
InRhs        ← Interval                                  # `in [1..5]` / `in (1..5)`
             / '[' OptionItem (',' OptionItem)* ']'      # `in [[2..4],[1..3]]`
             / '(' OptionItem (',' OptionItem)* ')'      # `in (1, < 5, >=10)`
             / Expression                                # 列表值成员 / 单值相等

OptionItem   ← Interval / CmpPrefix / BareInterval / Expression
CmpPrefix    ← ('=' / '!=' / '<' / '<=' / '>' / '>=') Additive   # → cmp_test 节点
BareInterval ← Additive '..' Additive                    # 仅在 '(' 包裹内有效
                                                        # 边界继承为开区间
```

选项求值语义：**任一选项命中即 true**；区间选项走区间判定、cmp 前缀走
比较、其余按相等；`x in xs`（单表达式选项求值为列表）为元素成员测试。

### 4.3 not

- UnaryTests 模式：`not(a, b, …)` —— 输入与所有实参都不相等时为 true；
- Standard 模式：`not(bool_expr)` —— 布尔取反。

### 4.4 顶层析取

UnaryTests 模式下表达式**之间**的逗号（决策表单元格多条件）= OR。
由 runner/调用方按逗号拆分后逐条求值析取实现。

## 5. 字面量复合形态

```
List      ← '[' ']'                                   # 空列表
          / '[' FirstItem (',' Item)* ']'             # 列表
          / '[' RangeNode (']' / '[' / ')') ']'       # 范围字面量升级为区间
          #   ']'  → 闭闭；'[' 或 ')' → 开放尾
Context   ← '{' ( (Name / String) ':' Expression )* '}'
          # 键为名字或字符串；值域允许前向引用（declare-then-patch 两阶段求值）
Interval  ← ('(' / '[') Additive '..' Additive (')' / ']' / '[')   # in 上下文
RangeAlt  ← ']' Expression '..' Expression (']' / '[' / ')')       # 裸欧洲记法
前缀范围   ← '(' ('<' / '<=' / '>' / '>=' / '=' / '!=') Additive ')'
          # (<10)=上界开、(<=10)=上界含、(>10)=下界开、(>=10)=下界含、
          # (=10)=点区间、(!=10)=排除点——携带 prefix 种类参与相等判定
```

## 6. 实现特有行为与扩展（相对 DMN 规范）

### 6.1 范围即值（扩展）
`..` 在比较层解析为范围表达式（整数列表/日期列表）；所有括号形态
（含混合闭合 `[a..b)`、`(a..b]`、欧洲记法）与比较前缀形式升级为一等
range 值，相等判定携带开闭与 prefix 种类。

### 6.2 多词内置与属性
`date and time(...)`、`years and months duration(...)` 为词法序列合并的
调用；postfix 中相邻名字对（间隙 1–4 字节）合并为多词属性（`.time offset`）。

### 6.3 known_names 合并（协议扩展）
解析器可携带 DMN 变量名提示：名字后随（空格分隔的名字/数字 或 `-` 连接的
名字）且拼接文本命中提示集时，合并为单一引用——解决 `decision A 2.1`、
`Pre-bureauRiskCategory` 类 DMN 名字的解析。未提供提示时此路径不激活。

### 6.4 命名实参
调用实参可为 `name: expr`（名字可多词）；映射到内置函数参数名表或用户
函数形参；未声明参数名的内置函数按位置填充尾部空位。

### 6.5 PEG 行为备注
- 有序选择 + 记忆化（`peg.zig`：按规则×位置缓存，含失败缓存）；
- `paren_list_open` 使裸区间仅存在于 `in (…)` 内——上下文敏感点已显式标注；
- `known_names`/`unary_mode` 为解析器级标志，不进入记忆化键（同一解析内恒定）;
- 嵌套深度 256 上限，超限报"expression nesting too deep"。

## 7. 优先级与结合性（低 → 高）

| 级 | 构造 | 结合性 |
|---|---|---|
| 1 | `if / for / some / every`（Expression 层） | — |
| 2 | `or` | 左 |
| 3 | `and` | 左 |
| 4 | 比较 `= != < <= > >=`、`between`、`in`、`instance of`、`..` 范围 | — |
| 5 | `+ -` | 左 |
| 6 | `* /` | 左 |
| 7 | 一元 `- +` | 前缀叠用 |
| 8 | `**` | 右（指数经 Unary 回溯） |
| 9 | 后缀 `.` `[ ]` `( )` | 左 |
| 10 | primary 字面量/名字/分组 | — |

## 8. 移植要点

1. 两个入口共享同一文法，仅 `unary_mode` 分支不同——移植时先实现
   Standard，UnaryTests 增量补齐；
2. 词法的未知转义透传与 Unicode 转义（含代理对）是字符串语义的一部分，
   缺失会导致 TCK regex/unicode 组失败；
3. `..`/`instance of`/命名实参/多词内置的插入位置均在本文件的层级表中
   精确标注，勿上移到更高优先级；
4. 一致性验收：`dev/zig` 的 58 个测试块 + TCK CL3 语料（95.9%）为
   解析行为回归基线。
