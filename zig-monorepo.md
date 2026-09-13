# Zig monorepo 别名机制：与 Rust / Node / Go / Nim 对比及布局建议

> 核心结论：**Zig 是唯一把"别名"做进构建图代码里的**（`build.zig` 编程式绑定）——Rust/Node 是声明式配置别名，Go 用路径即身份 + 文件级别名，Nim 基本没有别名层。

## 一、五语言机制对照表

| 维度 | Zig | Rust (Cargo) | Node (npm/pnpm/yarn) | Go | Nim (nimble) |
|---|---|---|---|---|---|
| **内部包身份** | zon 键名（`build.zig.zon` 的 `.dependencies` 键）+ 路径/URL | crate 名（子包自己的 Cargo.toml）+ workspace member | package.json 的 `name`（含 @scope 命名空间） | **模块路径即身份**（go.mod 的 module + 目录） | 模块=文件名，包=.nimble 文件 |
| **引用方式** | 路径依赖 `.path`（monorepo 内）或 URL+**内容哈希** | `{ path = "../pkg" }` + workspace 继承 | workspace 符号链接（pnpm 最严格） | 同模块内直接目录引用，无包级版本 | `--path` 搜索 / `nimble develop` |
| **别名机制** | ★ **构建图级**：`addImport("任意名", dep.module("模块名"))`——消费方 import 名完全自由，与包名/路径解耦；且包名与模块名是两层命名 | ★ 依赖重命名：`别名 = { package = "真名" }`；解决同名不同版本冲突的标准手段 | `"别名": "npm:真包@版本"`（npm alias）、pnpm overrides、yarn resolutions | 仅**文件级** import 别名（`import x "长路径"`）；模块级只有 replace 重定向 | **无别名层**；import 按文件路径解析，重名靠目录前缀硬区分 |
| **版本决议** | **根 zon 独裁**：根声明什么用什么，依赖的依赖按哈希去重，无解析算法 | 统一 resolver（多版本需求时报错或拆分） | hoisting/嵌套解析（各家策略不同） | **MVS 最小版本选择** | 扁平安装，冲突处理弱 |
| **可见性封装** | 模块内非 pub 即私有；`addModule` 只暴露声明的模块 | pub/pub(crate)/pub(in path) 层级 | 无语言级（靠 package.json exports 字段约定） | `internal/` 目录约定（编译器强制） | `export *` 标记（弱） |
| **锁定** | zon 内嵌哈希（URL 依赖） | Cargo.lock | lockfile | go.sum（SRI） | nimble.lock（较弱） |

## 二、关键差异洞察

### 1. 别名所在的层级不同——本质分野

- **Zig**：别名发生在 `build.zig`（图灵完备的构建代码）里，import 名 ↔ 模块的绑定是运行时可构造的（可按 target/option 换实现，如 mock 换真库），源码 import 不动
- **Rust / Node**：别名是清单文件里的静态声明（Cargo.toml / package.json），解析器据此重写
- **Go**：身份即路径，别名只在代码行级（`import alias`），包名全局唯一靠域名前缀约定
- **Nim**：模块名=文件名直接全局可见，monorepo 多包极易命名冲突，无系统化解法——五者中工程化最弱

### 2. 两层命名是 Zig 特有

包名（zon 键）与模块名（`b.addModule("名", ...)`）分离，消费方再用 `addImport` 起第三个名字——三层解耦带来最大自由度；代价是**没有"全仓搜一个 import 名就能定位包"**的直观性（Rust 一个 crate 名贯穿到底）。

### 3. 版本哲学对立

- **Zig**：根独裁 + 内容哈希（bazel 思想，无解析歧义）
- **Cargo**：统一 resolver（多版本单实例原则）
- **Go**：MVS 最小版本选择
- monorepo 内三者都退化为"路径依赖无版本"，但**外部依赖锁定严格度 Zig 最硬**（哈希直接进清单）

## 三、对 Zig 计划的布局建议（呼应 TODO.md Zig 候选章节）

1. **目录布局**：`packages/` 下每核心库一个子包（`packages/decimal`、`packages/expression`、`packages/engine`），根 `build.zig.zon` 用 `.path` 依赖串联——等价于现在 zen 仓库的 `core/*` workspace members 结构

2. **稳定导出名**：对外导出统一经根包 `addModule("zen", ...)` 起稳定名——内部重构模块名不破坏消费者；这一点比 Cargo 依赖重命名更灵活

3. **实现切换**：可选依赖/后端实现（如 decimal：mpdec C 互操作 vs 自研内核）用 build option + 不同 `addImport` 绑定切换，无需 Rust 式 feature 分支：

```zig
// 根 build.zig 示意
const decimal_backend = b.option(
    []const u8, "decimal-backend", "mpdec | builtin"
) orelse "builtin";

const decimal_mod = if (std.mem.eql(u8, decimal_backend, "mpdec"))
    mpdec_dep.module("mpdec")
else
    builtin_dep.module("decimal");

engine_dep.module("engine").addImport("decimal", decimal_mod);
```

4. **测试组织**：一致性语料（conformance/）作为独立数据目录被各子包测试引用，Zig `testing.fuzz` 与 Rust oracle 对拍（详见 TODO.md 的 Zig PEG 章节）

## 四、与 TODO.md 的关联

- 本文是 `TODO.md` 中「候选：Zig PEG Parser 高性能表达式引擎」与「候选：Zig 重写 ZEN Engine — 关键注意事项」两章节的配套材料
- 布局建议（第三节）在正式立项 Zig 候选计划时，应作为 Phase 0 的仓库骨架决策依据

## 五、机制优劣裁决

**单看"别名机制"的表达力上限：Zig 最优秀。但综合工程成熟度与日常经济性：Rust/Cargo 仍是当前最优均衡解。**

### 分维度裁决

| 评判维度 | 胜者 | 理由 |
|---|---|---|
| **别名表达力上限** | **Zig** | 唯一能做到"换实现不改一行源码 import"的机制——绑定在 build.zig 里运行时可构造（按 option/target 切 mock/真实现、按条件组模块图）。Rust 的依赖重命名是静态声明，表达力第二但封顶 |
| **日常可维护性/可读性** | **Go** | 路径即身份 = 零间接层：grep import 路径必达包本体。Zig 三层命名（zon 键/模块名/import 别名）是双刃剑——灵活性最强、名字追溯最费劲（要读 build.zig 才知道 `db` 到底是哪个包） |
| **可见性封装** | **Rust** | pub(crate)/pub(in path) 细粒度层级，编译器强制；Go internal/ 次之（目录级强制）；Zig 只有 pub/私有两级，粒度粗；Node/Nim 靠约定 |
| **版本确定性** | **Zig** | 根独裁 + 内容哈希进清单（bazel 思想），无解析歧义；Go MVS 次之（有原则且简单）；Rust resolver 正确但 features 统一是出名的困惑源；Node 各家 hoisting 策略不一致 |
| **生态验证与工具链** | **Rust** | Cargo 在超大规模 workspace 打磨十年，文档/报错/工具链最成熟；Go 次之（Google 级 monorepo 验证）；**Zig 包管理器 0.11 才稳定，仍在漂移——这是它当前最大短板** |
| **别名机制的存在感** | **Rust > Node >> Nim** | Node 的 npm: 协议/overrides/resolutions 是补丁式拼凑且各家不齐；Nim 无别名层，模块名=文件名全局冲突，五者垫底 |
| **JVM 别名谱系补充** | **Gradle > Maven ≈ Ruby** | Maven 无别名（GAV 即身份）；Ruby 无别名（gem 名即身份）；Gradle 的 composite builds + dependency substitution 是 JVM 生态真正的别名机制（可编程替换规则），单独挽回了 Java 的位置 |
| **版本决议谱系补充（JVM/Ruby）** | **确定性：Bazel ≈ Zig** | JVM 谱系横跨最广：nearest-wins（Maven）/ highest-wins（Gradle）/ unified（sbt-Coursier、Ruby Bundler）/ 内容哈希钉死（Bazel bzlmod）——后者与 Zig 根独裁同宗 |

### 一句话裁决

> **Zig 赢了设计理念，Rust 赢了工程现实，Go 赢了笨办法的可维护性。**

- 如果核心诉求是"**实现可替换、构建图可编程**"（如 decimal 后端切换、测试 mock 注入）——Zig 机制真优秀，且正是本文第三节 decimal 后端方案的刚需
- 如果诉求是"**大团队、多包、长期演进、少踩坑**"——今天押注 Cargo 仍是理性选择；Zig 机制至少要等 1.0 前后（包管理器 API 定型）才谈得上成熟
- Go 证明了一个反直觉结论：**别名机制的"能力"与 monorepo 的"好维护"负相关**——间接层越少越好，别名最好永远不需要用

### 对本项目决策的映射

Zig 候选路线里 monorepo 别名机制**不构成反对理由**（Zig 表达力足够且本项目的场景——少量核心包 + 后端切换——恰好是它的甜点区）；真正的风险仍在版本漂移与生态年龄，与别名机制无关。

## 六、JVM 生态补遗与 Ruby（Maven / Gradle / sbt / 其他）

### 6.1 Maven 多模块

- **架构**：根 `pom.xml` 声明 `<modules>`，子模块 `<parent>` 回指；内部身份 = **GAV 三元组**（groupId:artifactId:version），monorepo 内通常统一版本（`${project.version}`）
- **工作区解析**：**Reactor**——从根构建时按模块依赖图拓扑排序、就地取新构建产物（workspace 概念最早成熟实现之一）；但单模块目录内构建退回 `~/.m2`，需先 `mvn install`（经典痛点）
- **别名机制**：**无重命名**（GAV 即身份）；版本集中治理靠父 pom **`<dependencyManagement>` + BOM import**——组织级版本钉死的独有优秀设计
- **版本决议**：**nearest-wins**（依赖树最近者胜）——与 Cargo 统一、Go MVS 均不同，隐式且易惊异
- **锁定**：**无官方 lockfile**（Gradle 才有；Maven 4 改善中）——可复现性最大短板
- **可见性**：模块间无封装（classpath 扁平）；JPMS module-info 可补但极少采用
- **裁决**：赢"BOM 集中治理 + Reactor 成熟度"；输"无锁文件 / 无别名 / nearest-wins 隐式"

### 6.2 Gradle（JVM 世界的别名答案）

| 机制 | 要点 |
|---|---|
| 多项目 | `settings.gradle(.kts)` `include ":core"`；**内部引用 = 项目路径**（`implementation project(":core")`），项目身份与发布坐标（GAV）解耦 |
| **Composite builds** | `includeBuild` + **dependency substitution**（模块坐标 ↔ 项目自动/显式替换，`substitute module("g:a") with project(":p")`）——**JVM 生态真正的别名机制**，类比 Cargo 重命名但更强：替换规则可用代码写 |
| 版本治理 | `gradle/libs.versions.toml` version catalog + platform/BOM——集中钉版本，继承 Maven 的好设计 |
| 版本决议 | **highest-wins**（与 Maven nearest-wins 相反！）+ 可配置冲突策略（failOnVersionConflict 等） |
| 锁定 | **dependency locking 一等公民**（按 configuration 锁状态）——补上 Maven 最大短板 |
| 优 / 劣 | 优：增量构建 + 构建缓存 + 可编程 Kotlin DSL + composite/substitution；劣：编程式脚本的复杂度名声（"Gradle 复杂度"梗）、composite 隐式替换有惊异感 |

### 6.3 sbt（Scala）

- **代码定义构建**：`build.sbt` 中 `lazy val core = project`、`core.dependsOn(db)`——项目即值、依赖即方法调用，**与 Zig build.zig 的编程式哲学同源**
- **解析**：sbt 1.x 默认走 **Coursier**——全并行统一 resolver（Cargo 同派），支持 lock 文件
- **劣**：Scala 专属（纯 Java 项目别扭）、DSL 学习门槛、历史冷启动性能名声
- **定位**：JVM 里的"小 Zig"——表达力路线，但生态局限于 Scala 阵营

### 6.4 其他一览

| 工具 | monorepo 机制 | 与本文谱系的定位 |
|---|---|---|
| **Bazel**（bzlmod） | repo 映射**显式别名**（`repo_name`）+ 完整性哈希钉依赖 + 远程缓存/远程执行 | 哲学上与 Zig 根独裁+哈希**同宗**，别名与确定性双满分，复杂度也最高；Google 级 monorepo 验证 |
| **Mill** | 模块图 + 缓存优先，配置即 Scala 代码 | sbt 的现代简化版，理念接近 Bazel |
| **Clojure tools.deps** | `deps.edn` 中 `:local/root` 路径依赖 + git 坐标 | 极简主义代表：数据即配置，无别名层 |

### 6.5 裁决更新（汇入第五节总表）

- **别名谱系完整版**（按表达力升序）：
  无别名（Maven / Ruby / Nim）→ 静态声明（Cargo / Node npm:）→ 可编程替换（**Gradle dependency substitution**）→ 构建图代码（**Zig addImport**）→ 映射表别名 + 哈希（**Bazel bzlmod**）
- **版本决议谱系完整版**：
  nearest-wins（Maven）／ highest-wins（Gradle）／ unified（Cargo、sbt-Coursier、Ruby Bundler）／ MVS（Go）／ root 独裁 + 内容哈希（**Zig、Bazel**）
- **新增结论**：
  1. JVM 内部 **Gradle composite substitution 完胜 Maven**——同为 JVM，别名与锁定的差距说明短板是工具设计而非语言
  2. 跨生态看，**Bazel 与 Zig 在"确定性"上同宗**（哈希钉死 + 根控制），但都以复杂度为代价——确定性是用间接层的可读性换来的
  3. Ruby 的 Gemfile.lock 是历史功臣（lockfile 概念普及者），但 workspace/别名/封装三者全缺，monorepo 全靠 DIY——说明**锁文件只是 monorepo 基础设施的三分之一**

## 七、Zig 仓库设计动机与公共包仓库现状

### 7.1 为什么选择这种设计（无中央仓库 + URL + 内容哈希）

| 设计决策 | 动机（Andrew Kelley《Zig's Package Manager》及演讲阐述的设计哲学） |
|---|---|
| **无中央仓库，依赖 = 任意 URL + 内容哈希** | 1) 免去运营中央 registry 的治理负担（审核、经费、可用性、left-pad 式事故）；2) 去平台化——GitHub Releases、个人服务器、镜像皆可作分发源，无单点；3) 免去命名空间抢占治理 |
| **内容哈希钉死（multihash 式 mini-hash）** | 可复现优先于"最新兼容版本"——拉取后校验内容与哈希一致（bazel 思想）；版本决议问题被直接消灭（根 zon 独裁，无传递解析算法） |
| **惰性拉取** | 依赖仅在从根构建图可达时才下载——声明未用依赖零成本 |
| **包 = 源码检出** | 一个包就是带 `build.zig.zon` 的源码目录，无构建产物分发、无 registry 元数据协议——心智模型极简："包就是 tarball，哈希即身份" |
| **zon 内嵌 `minimum_zig_version`** | 工具链兼容性随依赖声明走，而非依赖文档 |

一句话：**Zig 把"版本解析"和"信任"两个问题用哈希直接消掉了，代价是把"发现"（discoverability）问题留给了社区。**

### 7.2 公共包仓库现状

**官方：截至当前没有。** 这是明确的设计取舍而非缺失——官方立场是中央 registry 暂无必要，未来若做也倾向"轻发现索引 + 去中心化托管"（索引只存 URL+哈希元数据，包本体仍在任意主机）。

**社区替代（事实上的发现渠道）**：

| 渠道 | 形态 |
|---|---|
| **Zigistry**（zigistry.dev） | 社区维护的包索引/发现站，目前最接近"官方 registry"的存在 |
| **awesome-zig**（GitHub） | 人工策展清单 |
| GitHub topic `zig-package` | 事实上的发布约定：打 tag + README 给出 `zig fetch --save <url>` 命令 |
| 直接 URL | 主流分发方式：`zig fetch --save https://github.com/x/y/archive/refs/tags/v1.2.3.tar.gz` |

**实践含义**：Zig 生态"发布一个包"= 打 git tag，完事。没有发包仪式，也没有抢注/撤包/被删类故事。

### 7.3 对本项目的含义

1. 第一节"根独裁 + 内容哈希"的由来——不是借鉴某家包管理器，而是 Zig 对 registry 治理问题的釜底抽薪式回答
2. **内网/受限环境友好**：依赖就是普通 URL，代理/镜像只需覆盖 HTTP 层（与容器镜像加速同构）；哈希钉死保证镜像内容可验证（不怕镜像篡改/不一致）；极端离线场景直接 vendor tarball 进仓，zon 哈希照常校验——air-gapped 构建零特殊处理（本项目环境已有 Podman 代理/镜像源的同款处置经验，可直接复用到依赖拉取，无需为包管理器单独建代理通道）
3. **Zig PEG 计划的外部依赖面几乎为零**（标准库 + 可选 mpdec 一项），registry 生态不成熟对本项目影响趋近于零——生态短板在此特定项目上不构成风险
4. **反向提醒**：若 Zig 版引擎未来要开放插件生态（第三方 custom 函数包分发），缺中央索引的痛点会显现——届时要么依赖 Zigistry，要么自建"URL 清单文件"级轻索引

## 八、Python monorepo 最佳实践（2025 现状）

### 8.1 工具格局：uv 已是事实标准

| 工具 | monorepo 能力 | 定位 |
|---|---|---|
| **uv**（Astral，2024+） | ★★★ **原生 workspace**：根 `pyproject.toml` 声明 `[tool.uv.workspace]` members，内部依赖 `{ workspace = true }`；根目录单一 `uv.lock` | **当前最佳实践**，取代 pip/poetry/virtualenv 全家桶，Rust 级速度 |
| **PDM** | ★★ 有 monorepo 支持（path 依赖 + central lock） | uv 的替代品，理念相近 |
| **Poetry** | ★ path 依赖可做，无 workspace 概念，慢 | 上一代标准，存量项目多 |
| **setuptools + pip -e** | ☆ legacy editable 安装 | 老式做法，已过时 |
| **Pants / Bazel (rules_python)** | ★★★ 细粒度缓存与依赖图 | **超大规模**（百包级、重测试矩阵）才值得上 |

### 8.2 最佳实践清单（uv 路线）

**1. 仓库结构（src layout + workspace）**

```
repo/
├── pyproject.toml            # 根：[tool.uv.workspace] members = ["packages/*"]
├── uv.lock                   # 全仓唯一锁文件（提交进 git）
├── packages/
│   ├── decimal/  ├── pyproject.toml   # PEP 621 元数据 + hatchling/uv_build 后端
│   │             └── src/decimal/...  # ★ src 布局（防 cwd 副本误导入）
│   ├── expression/
│   └── engine/
```

```toml
# 根 pyproject.toml
[tool.uv.workspace]
members = ["packages/*"]

# packages/engine/pyproject.toml
[project]
name = "zen-engine"
dependencies = ["zen-expression", "zen-decimal"]
[tool.uv.sources]
zen-expression = { workspace = true }   # 内部依赖钉到 workspace 成员
zen-decimal = { workspace = true }
```

**2. 核心纪律**

- **单一 `uv.lock`** 在根，CI 用 `uv sync --frozen` 保证确定性（对应 Cargo.lock 语义）
- **src layout**：可测试性与打包正确性的前提（不用它 = monorepo 第一大坑）
- **命名空间包（PEP 420）**：跨包统一导入前缀 `company.risk.*`、`company.tools.*`——防冲突且允许拆分发布
- **导入名 ≠ 发行名**自由解耦（`zen-engine` 包 → `import zen`）——Python 版的"两层命名"
- **工具链根集中**：ruff（lint+format 一体）、mypy/pyright、pytest、pre-commit 配置全放根，子包零重复
- **CI 变更检测**：按 paths 过滤 + `uv` 缓存（uv 本身极快，通常不需要 Pants/Bazel 级火力）
- **何时升级到 Pants/Bazel**：包数 100+ / 测试矩阵重 / 需要远程缓存与细粒度失效时。uv workspace 到那个规模才会痛，之前不要提前优化

### 8.3 汇入对比谱系

| 维度 | Python (uv) | 对应前文 |
|---|---|---|
| 内部包身份 | 发行名（PEP 503 规范化，PyPI 扁平命名空间） | 类 Node（扁平名），无 scope |
| 引用方式 | `workspace = true`（路径语义） | 类 Cargo path 依赖 |
| **别名机制** | **无重命名**（pip/uv 均不支持装别名）——但"导入名≠发行名"部分代偿 | 介于 Node 与 Nim 之间 |
| 版本决议 | uv 统一 resolver（**Cargo 同派**：全图单版本、最新匹配） | 同 sbt-Coursier/Ruby |
| 锁定 | `uv.lock`（晚但到位） | 类 Cargo.lock |
| 可见性封装 | **语言级零**（下划线约定 + `__all__`，无编译器强制） | 与 Ruby 同档，全场最弱区 |

**裁决**：uv workspace 使 Python 从"monorepo 二流生"（poetry/requirements 时代）跃升为"优等生"——**锁定与决议已补齐（Cargo 级），短板依旧是无别名与零可见性**；这两点是语言层缺陷，任何工具都补不了。

## 九、前后端混合多语言 monorepo 最佳实践（TS + Go + Java + Rust + Python）

### 9.0 总原则：两条路线先定型

| 路线 | 做法 | 适用 |
|---|---|---|
| **委托模型**（推荐起步） | 各语言保留**原生 workspace 与锁文件**，编排层（Nx/Turborepo/moon + justfile）只管任务图、缓存与 affected 检测 | ≤ 50 包、团队多语言平权、求低迁移成本 |
| **替换模型** | **Bazel / Pants** 统一接管全部构建（rules_go/rules_rust/rules_jvm/rules_python），单一动作模型 + 远程缓存 | 百包级、巨型 CI 成本、需要强 hermetic |

> 结论：**除非已痛，否则选委托模型**。Bazel 是 scale 神器但也是组织复杂度税。

### 9.1 推荐仓库结构

```
repo/
├── api/                      # ★ 跨语言契约的唯一真相源
│   ├── proto/                #    protobuf（buf 管理：lint + breaking 检测）
│   └── openapi/              #    REST 契约
├── apps/                     # 可部署物
│   ├── web/                  #   TS 前端（Next/Vite）
│   ├── gateway-go/
│   ├── service-java/
│   ├── engine-rust/          #   如 zig/PEG 候选落地后的产物
│   └── policy-python/
├── packages/                 # 可共享库（各语言原生 workspace 的 members）
│   ├── ts/  web-ui  api-client-ts        # pnpm workspace
│   ├── go/  pkg-a  pkg-b                 # go.work
│   ├── java/ common-lib                  # Gradle composite
│   ├── rust/ engine  expression          # Cargo workspace
│   └── python/ sdk  codegen-templates    # uv workspace
├── justfile                  # 根任务入口（统一命令体验）
├── mise.toml / .tool-versions # ★ 全语言工具链钉死
├── pnpm-workspace.yaml  go.work  settings.gradle.kts  Cargo.toml  pyproject.toml
└── CODEOWNERS                # 目录级所有权
```

**关键决策**：**每个语言的原生机制留在原地**（pnpm workspace / go.work / Gradle composite / Cargo workspace / uv workspace——即前文各节的最佳实践），编排层只做跨语言调度。不要让任何一门语言的工具越界管理别的语言。

### 9.2 跨语言契约（多语言 monorepo 的最大红利）

契约进仓、codegen 到各端、CI 门禁断 breaking：

| 契约 | 工具链 | 产出 |
|---|---|---|
| REST | OpenAPI + `oapi-codegen`(Go) / `orval`(TS) / openapi-generator(Java/Python) | 类型安全的客户端/服务端骨架 |
| RPC | **protobuf + buf**：`buf lint` + `buf breaking`（对基线分支的破坏性变更门禁） | 各语言 stub 一键生成 |

规则：**手写代码永不引用手写类型跨语言**；codegen 产物进 `.gitignore`（构建时生成），或集中生成到 `packages/*/gen` 并配 CI 校验无漂移。

### 9.3 工具链钉死与本地开发

- **mise**（或 asdf）一个文件钉全部语言版本：node/python/go/java/rust + 各语言项目内文件双保险（`rust-toolchain.toml`、`.python-version`、`go.mod` 的 go 指令、Gradle wrapper）
- **devcontainer / compose**（Podman 兼容）给出零-setup 环境——受限网络下镜像/代理经验直接复用
- **justfile** 做统一入口：`just dev-web` / `just test rust` / `just lint-all`——新人不需要懂五套工具链

### 9.4 CI 策略

1. **affected 检测**：Nx `affected`（委托模型最佳）/ `dorny/paths-filter`（起步够用）
2. **每语言独立缓存**：pnpm store、Cargo（含 target/ 与 CARGO_HOME）、go mod、Gradle、uv 缓存分别 key——**不要做全仓统一缓存**
3. **契约门禁**：`buf breaking` + OpenAPI diff 必须在任何消费方 CI 之前跑
4. **case sensitivity**：CI 跑 Linux，强制 `core.ignorecase=false` + `.gitattributes` 行尾规范

### 9.5 发布与版本

- **独立发布**（推荐）：changesets（TS）、release-please（Go/Rust/Python，gorules/zen 同款）、goreleaser、Gradle publish；根目录标签规范 `web/v1.2.0`、`engine/v0.3.0`
- **统一发布**（train model）仅当各端必须协同发版时才用
- codegen 契约包（如 `api-client-ts`）由 proto/openapi 目录变更自动触发版本——**契约包唯一的合法变更源**

### 9.6 常见坑清单

1. **一棵语言树污染另一棵**（node_modules 里的构建脚本干扰 Go 判定目录等）——目录彻底分离，不交叉嵌套
2. **codegen 产物被手改**——CI 漂移校验（重新生成后 `git diff --exit-code`）
3. 五套锁文件更新漂移——Dependabot/Renovate 统一调度 + 根 justfile `just upgrade-all`
4. 全仓 formatter 大战——各语言 formatter 只管本语言文件，Markdown/YAML 归 prettier
5. 大文件进 LFS，构建产物永不入库

### 9.7 演进路径（三步走）

1. **起步**：原生五套 workspace + justfile + paths-filter CI + buf 门禁（约一周搭建量）
2. **中级**：接入 **Nx**（TS 优先但 polyglot 插件齐全：@nxlv/python、go/rust 社区插件）或 **moon**——拿到 affected 任务图与远程缓存
3. **规模期**：CI 时间/成本成为组织级痛点时，迁 **Bazel 或 Pants**（Pants 对 Python+Go+Java+Shell 开箱即用，Bazel 生态最全但税最重）——届时 9.1 的目录结构与契约布局**原样保留**，只是任务调度器换血

## 十、Bun 1.4 的 monorepo 设计与 pnpm 对比

> 依据：Bun 官网 1.4 特性区、官方 isolated installs / catalogs 文档、GitHub issues（检索核实于 2026-09）。

### 10.1 Bun 1.4 monorepo 设计要点

| 机制 | 设计 |
|---|---|
| **工作区声明** | 标准 `package.json` 的 `workspaces` 字段（npm/yarn 协议兼容，零迁移语法成本） |
| **双 linker 策略** | `hoisted`（npm/yarn 式扁平提升，旧默认）vs **`isolated`**（pnpm 式严格隔离）——**新 workspace 项目默认 isolated**（lockfile `configVersion=1` 决定）；老项目保持 hoisted；从 pnpm 迁移自动归 isolated |
| **存储布局** | 每项目内容寻址仓 `node_modules/.bun/<pkg>@<ver>+hash/` + 各包内符号链接；peer deps 编码进 store 路径（同 pnpm 手法）；`install.hoist=false` 可全严格 |
| **全局虚拟 store（1.4 旗舰）** | `install.globalStore` 开启后，store 条目物化到 `<cache>/links/` 全局仓，`node_modules/.bun` 变为符号链接——重装 node_modules 时每包只建一个链接，**热装提速 7×**（对标 pnpm 全局 store + 硬链接模型，默认关闭） |
| **Catalogs** | 已内置（从 pnpm 借鉴），官网对比表明确列 "Monorepo support: Workspaces, --filter, catalogs" vs Node.js 的 "Workspaces only" |
| **任务运行** | `bun run --filter` 跨包过滤脚本 + 1.4 新增 `--parallel`（bun run/test 并行执行） |
| **锁文件** | `bun.lock` 文本格式（JSONC、可合并，1.2 引入取代二进制 bun.lockb） |
| **内部依赖/发布** | `workspace:*` 协议 + `bun publish` workspace 感知 |

### 10.2 与 pnpm 逐维对比

| 维度 | Bun 1.4 | pnpm 10.x | 胜者 |
|---|---|---|---|
| 隔离布局 | isolated 已成新项目默认，行为对齐 pnpm | 打磨多年的默认 | pnpm（成熟度）|
| 磁盘/热装效率 | 全局虚拟 store（默认关）+ hardlink/clone | 全局 store + 硬链接（默认开）| 平手（Bun 追平理念）|
| 安装速度 | 单 Zig 二进制，冷/热装普遍最快 | 快（JS 实现）| **Bun** |
| Catalogs | 有（后发借鉴）| 有（**首创**，`catalog:` 协议）| pnpm（协议更细）|
| 任务编排 | `--filter` + `--parallel`，**无依赖拓扑排序任务图** | `-r` 递归按拓扑序执行构建脚本 | **pnpm**（复杂图仍需 turbo/nx）|
| 锁文件 | 文本可合并，体验最好；**无分包锁文件**（#5450 仍 open） | `shared-workspace-lockfile=false` 可分包 | 各胜一半 |
| 生命周期脚本安全 | `trustedDependencies` 白名单 | 默认禁脚本 + 白名单 | pnpm（默认更严）|
| 成熟度/边界 bug | 较新：isolated 模式出过 Linux CI 空 node_modules（#27110 closed as not_planned）| 多年大规模验证 | **pnpm** |
| 一体化 | 运行时+测试+打包+格式化一把梭，monorepo 少装 3-4 个工具 | 仅包管理 | **Bun** |

**裁决**：Bun 1.4 设计上已基本追平 pnpm（isolated/catalogs/全局 store 三大件全齐）；pnpm 剩余差异化 = 拓扑任务图、分包锁文件、默认脚本管控。**生产大仓今天仍选 pnpm（成熟度）；中小仓追求快与简选 Bun**（工具箱合并的价值大于边界 bug 风险）。

## 十一、catalog 机制与版本冲突治理

### 11.1 catalog 是什么

**Workspace 级"依赖版本单一真相源"——版本只在根上定义一次，所有子包用 `catalog:` 协议引用，升级改一处全仓生效。**

解决：同一依赖散落各包各版本（漂移）、升级要改 N 个 package.json、锁文件 diff 噪音——把"版本钉在哪"从每个包上收到根。

**pnpm 语法（首创）**：

```yaml
# pnpm-workspace.yaml
catalog:
  zod: 3.23.8
catalogs:
  react19:
    react: ^19.0.0
```
```json
// 子包 package.json
"dependencies": { "zod": "catalog:", "react": "catalog:react19" }
```

**Bun 1.4 对等实现**（配置入口在根 package.json 的 `workspaces` 对象内，官方文档核实）：

```json
{
  "workspaces": {
    "packages": ["packages/*"],
    "catalog":  { "react": "^19.0.0" },
    "catalogs": { "testing": { "jest": "30.0.0" } }
  }
}
```

可用位置：dependencies/devDependencies/optionalDependencies/**peerDependencies**/overrides 值；`bun add --catalog` 直登记根 catalog；lockfile 内嵌定义；**publish 时自动替换为真实版本**。

**与 overrides/resolutions 的区别**：catalog 是**声明式引用**（子包主动引用规范版本），overrides 是**强制改写**（根无视子包声明统一覆盖，用于抢救）。

**跨语言同构**（术语出处是 Gradle 的 `libs.versions.toml` version catalog）：Cargo `[workspace.dependencies]` + `workspace = true`（**本仓库 zen 正在用**，编译期版 catalog）、Gradle TOML catalog、pnpm/Bun catalog 协议、Go/uv 无显式物（靠根收敛）。本质都是**把版本参考点从子包上收到工作区根**——Zig"根 zon 独裁"是同一哲学的激进版。

### 11.2 monorepo 内各包能用各自的版本么？

**可以——JS 生态的默认行为**（不像 Rust/Go 会因版本分歧报错或静默统一）：

| 布局 | `^3.22` + `3.20.1` + `^3.23` 并存时 |
|---|---|
| **pnpm / Bun isolated** | 天然多版本共存：store 各装一份，各包符号链接拿到**自己声明的版本**——零冲突 |
| **npm / yarn / bun hoisted** | 顶层放一个版本（通常最高满足者），冲突版本**嵌套**进 `packages/B/node_modules/zod`——能用但位置看提升顺序，且有幽灵依赖风险 |
| 后端 Node 服务 | 独立部署独立 node_modules——各用各的，完全无此问题 |

**代价不在"能不能"，在"该不该"**：单例型依赖（react/vue、带 instanceof/类身份/全局注册表的库）禁止共存；前端打包体积（三份 zod 全进 bundle）；peer 传染（见下）。

### 11.3 冲突怎么解决

**A. 真冲突（报错）——peerDependencies 不满足**：包声明 `peerDependencies: zod@^3.22` 而宿主只有 `3.20.1` → pnpm/Bun isolated 报解析错误；npm 7+ 自动装 peer（`--legacy-peer-deps` 是逃生舱）。解法：调宿主版本或 `peerDependencyRules.allowedVersions` 豁免。

**B. 版本散乱（不报错，治理问题）——三层工具箱**：

| 层 | 工具 | 说明 |
|---|---|---|
| **预防（规范）** | catalog + **pnpm 10 `catalogMode: strict`** | strict 模式下已进 catalog 的依赖必须用 `catalog:` 引用，散写版本直接报错——治理自动化 |
| **强制（对齐）** | 根 `overrides`（npm/Bun）/ `resolutions`（yarn）/ `pnpm.overrides` | `"overrides": { "zod": "3.23.8" }` 全仓钉死；npm 支持嵌套条件 `"bar@2.0.0>zod"` |
| **事后收敛** | `pnpm dedupe` / `bun dedupe` | semver 范围内重复版本折叠 |
| **诊断** | `pnpm why zod` / `npm ls zod` | 谁引用的、哪条链进来的 |
| **运行时单例** | vite `resolve.dedupe` / webpack `resolve.alias` | 即使锁树多份，打包时强制合并——前端单例问题最后防线 |
| **内部依赖** | `workspace:^` 协议 | 内部互引永远走本地 + 发布回写正确范围 |

**决策规则**：先分类依赖（单例型 → catalog/overrides 钉死 + strict 防漂移；可共存型 → 允许散写）；漂移后 `why` 定位 → `dedupe` 收敛 → 治理不住上 overrides。

### 11.4 跨生态冲突哲学（汇入谱系）

冲突的**哲学**各生态根本不同——**JS 是唯一默认"多版本共存"的**：

| 生态 | 版本分歧时 |
|---|---|
| **JS (npm/pnpm/Bun)** | **共存**（多版本各装各的）；对齐是可选治理 |
| Rust/Cargo | 统一 resolver，无法统一即**编译错误**（features 再叠加统一） |
| Go | MVS 静默选满足所有声明的**最小版本**——冲突不可见 |
| Java/Maven、Gradle | 类路径只能一版：nearest-wins / **highest-wins 静默仲裁**（最危险） |
| Python uv | 统一 resolver，单版本 |
| Zig | 根 zon 独裁，冲突在声明阶段就不存在 |

结论：**JS 把版本分歧留给开发者治理（灵活、易漂移）；其余生态要么报错要么静默仲裁（省心、可能错）**——catalog + strict mode 是 JS 世界向"编译期纪律"靠拢的补丁。

### 11.5 catalog 与 workspace 的异同

**一句话定位：workspace 回答"monorepo 内谁引用谁"（依赖图的节点连接），catalog 回答"引用的第三方用什么版本"（节点的版本参数）——两者正交互补，通常同时使用。**

#### 本质区别

| 维度 | workspace | catalog |
|---|---|---|
| **管辖对象** | 仓库**内部包**（本仓成员） | **外部依赖**（第三方 registry 包） |
| **解决的问题** | 内部互相引用不用发版/不用走 registry，本地直接联通 | 外部依赖版本在 N 个包间统一，防漂移 |
| **决议结果** | 解析到**本地目录**（符号链接/path），registry 声明被忽略 | **仍走 registry**，只是版本范围来自根声明 |
| **引用语法** | `"@x/ui": "workspace:*"`（pnpm/Bun）、`workspace = true`（Cargo/uv） | `"zod": "catalog:"` / `"catalog:testing"`（pnpm/Bun） |
| **发布语义** | publish 时 `workspace:*` 回写为真实 semver 范围 | publish 时 `catalog:` 回写为真实版本范围 |
| **依赖图角色** | 图的**边与节点**（结构） | 节点的**版本配置**（参数） |

```json
// 典型协同：一个包的 dependencies 同时用两个机制
"dependencies": {
  "@x/ui": "workspace:*",     // workspace 管"引用哪个内部包"
  "zod": "catalog:"           // catalog 管"第三方什么版本"
}
```

#### 相同点

1. **同一哲学**：把治理点从子包**上收到根**（monorepo 根收编的两个面向）
2. **专属协议**：都有保留语法（`workspace:` / `catalog:`），防误装 registry 同名包
3. **发布回写**：导出产物中协议都被替换为真实值，不泄漏内部语法
4. **消除重复声明**：N 个包 → 1 处定义
5. **都需要 lockfile 配合**才能保证全仓解析一致

#### 关键洞察：Cargo 把两者合一

Cargo 不区分这两个概念——`[workspace.dependencies]` 一张表**同时承担两个职责**：

```toml
[workspace.dependencies]
zen-expression = { path = "../expression" }   # workspace 职责（内部成员，本仓库正在用）
serde_json = "1"                              # catalog 职责（外部版本钉板）
# 子包里统一写 foo = { workspace = true }
```

pnpm/Bun 把它拆成两个机制（`workspaces` 字段 + `catalog` 协议），语义更清晰但多一个心智概念；**Gradle 同样合一**（version catalog + settings include 同属构建根配置）；**Go/uv 都没有独立 catalog**（Go 靠 MVS + 根模块收敛，uv 靠单一 lock 隐式统一）。

#### 边界行为（易踩点）

- workspace 成员互相引用时，**catalog 管不着**——内部版本声明直接被本地链接覆盖
- catalog **管不到传递依赖**——第三方包自己的 zod 依赖不受根上 catalog 约束（那要 overrides 出场，与 11.3 的分工一致）
- Bun 里 `catalog:` 可出现在 peerDependencies 中（内部包声明"宿主请提供 catalog 里那个版本的 zod"）——两机制协作的典型场景
