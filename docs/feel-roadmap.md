# FEEL-in-Zig 后续开发路线图（里程碑 M2 ~ M7）

> 制定日期：2026-09-13。基线：`dev/zig` 分支里程碑 1（M1）已完成并在 Zig 0.16.0 / Windows x64
> 上验证（`zig build test` 23/23，CLI 端到端 17 例）。主计划见 [feel-in-zig.md](feel-in-zig.md) Phase 0~8，
> 本文把剩余工作重排为可交付的里程碑序列。

## 〇、当前基线（M1 完成度对照主计划）

| 主计划 Phase | 内容 | 状态 |
|---|---|---|
| Phase 0 范围/文法/语料/骨架 | 子集文法、项目骨架、版本钉死 | ✅ 完成（**TCK 语料抽取未做**，移入 M6） |
| Phase 1 Lexer | 零拷贝 + span + 转义/反引号名/@字面量 | ✅ 完成 |
| Phase 2 Parser（PEG 路线 A） | 优先级链、区间、成员列表、多词内建名 | ✅ 完成 |
| Phase 3 值模型 + 解释器 | null 传播、三值逻辑、context/list/区间 | 🟡 **约 70%**（量词、函数字面量未做 → M2） |
| Phase 4 decimal + 时间 | 两座山 | ❌ 未开始（→ M3 / M4） |
| Phase 5 内置函数库 | 11 个最小集 | ❌ 部分（→ M5） |
| Phase 6 unary tests | 决策表条件层 | ❌ 未开始（→ M5） |
| Phase 7 一致性度量 | TCK + 差分测试 | ❌ 未开始（→ M6） |
| Phase 8 字节码 VM | 性能战役 | ❌ 未开始（→ M7，可选） |

**M1 的教训（后续纪律）**：编译期抓出 4 个静态审查漏掉的真 bug（fingerprint、错误值丢弃、
binaryChainRule 无限递归、lexer 漏 `..`）——结论：**每个里程碑必须以「独立审查 + 编译 + 全量
测试」三件套收口**，静态审查不能替代编译；fuzz（M6）补上第三层。

**遗留 P2（并入 M2 清理）**：① `noSuchFn(null)` 因 null 传播先于函数名检查而返回 null；
② NaN 参与排序比较返回 true（`std.math.order` 语义）而非 null；③ 重复 context 键时
求值作用域（后者覆盖）与导航（首个匹配）行为不一致；④ unknown function 诊断不含函数名。

## M2 — 表达式语义收口（对应 Phase 3 收尾，估 1~2 周）✅ 已完成（2026-09-13）

- [x] `for x in ... return ...` 列表推导（保留字已在词法层预留）
- [x] `some ... satisfies` / `every ... satisfies` 量词（三值逻辑：空列表 every 为 true）
- [x] 函数字面量 `function(a, b) a + b` 与 context 内用户函数：
      closure-as-data + context 两阶段求值（declare→eval+patch，递归/前向引用经共享槽位）；
      递归函数经 env 预绑定槽位（letrec）
- [x] 字符串语义升级：`string length` 按码点、`upper/lower case` UTF-8 校验 +
      ASCII 码点映射（**范围调整**：std 无 Unicode 大小写表，完整映射移入 M5 backlog）
- [x] P2 遗留四项修复 + 诊断增强（`unknown function 'foo'`、解析错误打印源行 + 指示符；
      另修复审查发现的内建函数类型/元数错误误报 unknown function、解析器深度上限、
      调用非函数短路顺序、词法错误 caret 偏移）
- [x] 测试扩容：30 个测试 / **136 个表驱动用例**（超 100 目标）
- 退出标准达成：全绿 + 独立审查/编译三件套；递归函数在 context 内定义并通过

## M3 — decimal 数值·第一座山（对应 Phase 4 前半，估 2 周）✅ 已完成（2026-09-13，决策点 D1 = 自研 Decimal128）

- [x] 自研 decimal 后端 `src/dec128.zig`：`i128 系数 × 10^i32 指数`、34 位有效数字、
      half-even 舍入；字面量解析（含 >34 位整数的半偶缩放）、四则、`**`（整数幂精确
      二分幂 / 非整数幂 f64 fallback）、`round/floor/ceiling/min/max/sum` 全部切换
- [x] build option 双后端（默认 decimal；`-Duse-f64-numbers=true` f64 对照），双后端均编译运行
- [x] `formatValue` 规范形式（`0.1 + 0.2 = 0.3`；>64 字符转科学计数法且可解析回读）
- [x] 对拍语料：35+ decimal 专用用例（精度/舍入边界/进位链/大数/窗口）并入全量表
- [x] 独立审查（数值算法专项）修复 6 项：P0 >34 位整数字面量丢位未补偿指数；P1 半偶判奇
      用末位非零替代奇数、mul/div 下溢早退冲掉可表示值、舍入进位真溢出静默归零、指数窗
      施加于 scale 而非调整后指数（统一为调整后指数 ∈ [-6176, 6144]：溢出→null、下溢→0）
- [x] 附带修复：`sum([]) = 0`（DMN 对齐，min/max 空表仍 null）；解析诊断同位置更具体消息覆盖
- 退出标准达成：`0.1 + 0.2 = 0.3`；对拍全绿；双后端 35/35

## M4 — 时间类型·第二座山（对应 Phase 4 后半，估 2~3 周）✅ 已完成（2026-09-13，D2 = 固定时区偏移）

- [x] 五类型：`date` / `time` / `date-time` / `years-months-duration` / `days-time-duration`
      （`src/temporal.zig`：Hinnant 民用历 days-since-epoch + 秒/纳秒分解），`@"..."` 字面量
      真实解析（ISO duration P 语法含负时长/分数秒；拆除 temporal_unsupported 桩）
- [x] 一期固定时区偏移（±14:00 上限，`Z` 归一化为 `+00:00`）；同型比较按 instant
      （跨偏移正确）、duration 按总量、跨类型比较 → null、混算 → null
- [x] 运算：date/time/datetime ± 两种 duration（月末钳制：02-29 + P1Y → 02-28）、
      duration + duration（同型）、date − date / time − time / datetime − datetime → PT 差值
- [x] 分量导航：`.year .month .day .hour .minute .second .years .months .days .hours
      .minutes .seconds`；构造函数 `date()/time()/date and time()/duration()`
      （`date and time` 多词函数名含大小写不敏感合并）
- [x] 独立审查（实机探针）修复：P0×2（超长秒/年分量 i128/i64 溢出 panic）、
      P1×5（时长加减溢出、date/datetime 加法溢出、Y/M 与 D/H/M/S 混用静默丢弃、
      **datetime ± 年月时长缺失**）、P2（裸尾随 T、重复分量、偏移 >14h、大小写、
      date−date 拓宽、超大数字静默截断）
- 退出标准达成：时间字面量/运算/比较全绿（39/39）；跨类型混算返回 null

## M5 — 函数库全量 + unary tests（对应 Phase 5/6，估 3.5~4 周）📋 详细执行计划见 [feel-m5-plan.md](feel-m5-plan.md)

> 五个批次（A 字符串+数值 / B 列表+排序 / C context / D 转换+时间抽取 / E Range 一等值+范围
> 函数）+ unary tests 层，逐函数验收清单在详细计划中。决策点 D6（regex 方案，建议一期字面量
> 模式）、D7（unary 主语 `?`+`$` 双支持）。范围函数批次 E 可后移（87 → 73 核心交付不变）。

- [ ] T5.0 注册表表驱动重构 → 批次 A/B/C/D/E → unary tests 层 → 交叉对拍 → 收口
- 退出标准：函数面覆盖清单逐项打勾（DMN 1.5 表全量）；两套外部 unary 语料全绿或差异成文；
  全量表用例 ≥ 350；双后端全绿

## M6 — 一致性与工程化（对应 Phase 0 尾巴 + Phase 7）🟡 核心已完成 + M6.2 提升轮（2026-09-14）

- [x] **TCK 语料抽取**：`tools/tck2json.zig`（自研轻量 XML 扫描，无需 std.xml）——从
      DMN TCK 官方仓库提取 CL3 全部 3165 个用例 → `conformance/tck-cl3.json`（702KB，已入库）
- [x] **符合度报告**：`zig build tck-report` → **基线 65.6%**（2122/3237，报告见
      `conformance/report.txt`；未实现特性如实计入失败）
- [x] **M6.2 符合度提升（2026-09-14）**：duration 算术（`10 * P1D = P10D`）、
      `in` 比较形式（`in <= 10` 等）、输入绑定修复 → **67.2%**（2240/3334）
- [x] **本地门禁**：`zig build test`（双后端）+ tck-report 手动运行；差分测试与 fuzzing 见下方遗留
- [ ] fuzzing（std.testing.fuzz 打 lexer/parser）与 CI 载体（决策点 D4：推 fork 需单独确认）——遗留项
- [ ] M6.2 遗留：`<component>` 包装的 expected 值提取（0002 等组仍 0/N）；Range 一等值（批次 E）
- 退出标准（修订）：符合度基线已建立并入库；每轮改动对比 report 防回归

## M7（可选）— 字节码 VM（对应 Phase 8）

AST 解释 → opcode VM（arena reset 复用、常量池），仅当 M6 后仍有性能诉求或要反哺
zen-expression 基准时启动；验收 = 对标 zen-expression 基准 ±30%。

## 待定决策点

| # | 决策 | 选项与建议 |
|---|---|---|
| D1 | decimal 后端 | **自研 Decimal128**（纯 Zig 零依赖，语义可控，推荐）vs decNumber C 互操作（语义最正，引入 C 构建面） |
| D2 | 时间一期时区 | 固定偏移（推荐，字面量自足）vs tzdata 解析 |
| D3 | TCK 语料形态 | 一次性脚本转 JSON 入 `conformance/`（推荐）vs 常驻转换工具 |
| D4 | CI 载体 | 本地脚本门禁 vs 推送个人 fork 跑 GitHub Actions（外发动作，需单独确认） |
| D5 | 非确定性函数 | `now()`/随机类不进核心（推荐，保纯度与可测性）vs 宿主注入 |

## 立刻可做（下一工作会话）

1. M2 量词文法 + 解释器循环（`for/some/every` 保留字已就位）
2. P2 遗留四项（半天量）
3. 测试计数纳入 README 状态行（当前 23 → 目标 100+）
