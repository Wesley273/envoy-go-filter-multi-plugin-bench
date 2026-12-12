# 多个 Go .so 场景压测报告

## 目标

回答一个问题：**两组插件分别放在不同的 `.so`（不同 `library_id`）里，和放在同一个 `.so` 里相比，会怎样？**

之前所有实验都是「同一类型插件 + 单个 `.so`」。本次用控制变量法，把「`.so` 数量」作为唯一变量，其余（插件数量、插件类型、逻辑、压测参数）保持一致。

## 关键机制背景

Envoy Golang HTTP filter 中：

- 每个 `library_id` 对应一个独立的 Go 动态库（`.so`）。同一 `library_id` 的多个 filter 条目**共享同一个 DSO 和同一个 Go runtime**，只在首次 `dlopen` 时付出加载/符号解析成本。
- **一个 `.so` 只能注册一个 `ConfigParser`**（`RegisterHttpFilterConfigParser`），这个 parser 对该 `.so` 里所有插件生效。
- 每个 `.so` 内含一份独立的 Go runtime（调度器、GC、堆），进程内加载两个 Go `.so` = 两个 Go runtime 并存。Go 官方并不保证这种场景完全安全（不支持 `dlclose`，多 runtime 信号/线程交互无正式承诺）。

## 一个重要发现（正确性坑）

**同一个 `.so` 内混放「有 plugin_config 的插件」和「无 plugin_config 的插件」会直接 panic。**

最初的 merged 对照配置里，passthrough 插件不带 `plugin_config`，basic-auth 带。Envoy 启动后第一个请求即崩溃：

```
[error] failed to parse golang plugin config: proto: mismatched message type: got "xds.type.v3.TypedStruct", want ""
panic: get config failed, plugin: passthrough1
```

原因正是「一个 `.so` 一个 parser」：basic-auth 注册的 parser 被强制用于解析 passthrough 的空配置，类型不匹配。解决办法是让该 `.so` 内所有插件的 `plugin_config` 类型一致（给 passthrough 也带上同样的 `TypedStruct`）。修复后正常。

**对比：拆成两个 `.so` 时天然没有这个问题**——每个 `.so` 有各自的 parser，passthrough 所在 `.so` 用无配置工厂，basic-auth 所在 `.so` 用自己的 parser，互不干扰。这算是多 `.so` 的一个隐性好处。

## 环境

- Docker Desktop 28.3.2，Linux engine（Windows 宿主机）
- Envoy：`envoyproxy/envoy-contrib:v1.26.1`，`--concurrency 2`，容器 `--cpus=2 --memory=4g`
- Go 插件：Go 1.21（bullseye / glibc 2.31 构建），Envoy SDK v1.26.1
- 上游：`nginx:alpine`；压测：`fortio/fortio` 1.77.0，`-c 100 -qps 0 -t 20s`，预热 3s
- 所有请求带 `Authorization: Basic Zm9vbmFtZTp2YWxpZHBhc3N3b3Jk`（保证 basic-auth 校验通过，测的是鉴权开销而非 401 短路）

## 三个 .so

| 文件 | library_id | 注册内容 |
|---|---|---|
| `filter.so` | `multi` | passthrough1~10（无配置工厂） |
| `basic-auth/basic-auth.so` | `basic` | basic-auth1~10（带 parser） |
| `combo/combo.so` | `combo` | passthrough1~10 + basic-auth1~10，共用一个 parser（对照组） |

## 场景矩阵

| 场景 | 插件构成 | .so 数量 | 总插件数 |
|---|---|---:|---:|
| `bare` | 无 | 0 | 0 |
| `splitmin` | 1 passthrough + 1 basic-auth | 2 | 2 |
| `merged10` | 5 + 5 全在 `combo.so` | 1 | 10 |
| `split10` | 5 在 `filter.so` + 5 在 `basic-auth.so` | 2 | 10 |
| `mergedlarge` | 10 + 10 全在 `combo.so` | 1 | 20 |
| `splitlarge` | 10 + 10 分两个 `.so` | 2 | 20 |

## 结果

| 场景 | QPS | 相对裸 Envoy | 平均 RT | P50 | P99 |
|---|---:|---:|---:|---:|---:|
| bare | 54227 | 100.0% | 1.844 ms | 1.759 ms | 3.802 ms |
| splitmin | 35558 | 65.6% | 2.812 ms | 2.666 ms | 6.607 ms |
| merged10 | 21706 | 40.0% | 4.606 ms | 4.425 ms | 11.258 ms |
| split10 | 20627 | 38.0% | 4.847 ms | 4.638 ms | 11.353 ms |
| mergedlarge | 14303 | 26.4% | 6.991 ms | 6.652 ms | 16.788 ms |
| splitlarge | 13627 | 25.1% | 7.337 ms | 7.115 ms | 16.835 ms |

### 核心对照：split vs merged（唯一变量是 .so 数量）

| 插件总数 | merged QPS | split QPS | split 吞吐差 | split 平均 RT 增量 |
|---:|---:|---:|---:|---:|
| 10 | 21706 | 20627 | **-5.0%** | +0.241 ms |
| 20 | 14303 | 13627 | **-4.7%** | +0.347 ms |

复测（15s）确认非噪声：

| 插件总数 | merged QPS | split QPS | split 吞吐差 |
|---:|---:|---:|---:|
| 10 | 21849 | 20319 | **-7.0%** |
| 20 | 14028 | 13512 | **-3.7%** |

**结论：拆成两个 `.so` 相比合并成一个，稳定多消耗约 4%~7% 吞吐，平均延迟增加 0.24~0.35ms。** 且这个比例在 10 插件和 20 插件时基本一致，说明它是「每个 `.so` 一份 Go runtime」带来的**固定边际成本**，不随插件数放大。

### 内存

| 场景 | Envoy 进程 RSS |
|---|---:|
| merged10（1 个 .so） | 52.21 MiB |
| split10（2 个 .so） | 62.44 MiB |

多一份 Go runtime 约多占 **10 MiB**（+20% 左右）。

## 为什么会慢这 5%

1. **两份 Go runtime 并存**：两个调度器、两套 GC、两套线程（M），CPU 竞争和 GC STW 叠加。每个请求跨 2 次 CGO 边界（虽然比"每个插件一个 filter"已好很多），但每多一个 `.so` 就多一层 Go↔C++ 往返和一次跨线程 callback 回投。
2. **header 缓存无法跨 `.so` 共享**：每个 `.so` 的 filter 各自维护 Go 侧 header 缓存和请求状态，同一请求的两组插件要做两份状态维护。
3. **GC 独立且不可协调**：两个 runtime 的 GC 各自触发，无法统一调度，抖动叠加。

## 功能与稳定性结论

- **可行性**：Envoy 1.26.1 可以在同一 filter chain 挂载多个不同 `library_id` 的 golang filter，5 个场景全部启动成功、无 panic。
- **正确性**：split 场景下两组插件都正常生效——正确凭据 200，错误凭据 401（basic-auth 拦截）。
- **稳定性**：20 插件 / 2 个 `.so` 的高压场景跑满 20s 无崩溃。但要注意这是 contrib 扩展，官方文档标注 work-in-progress，Go 官方也不承诺多 Go `.so` 同进程长期安全，**生产环境仍不建议依赖多 `.so`**。

## 建议

1. **优先单 `.so`**：能把多组插件编译进一个 `.so` 就别拆，省 5% 吞吐和 10MiB 内存，还避免多 runtime 风险。
2. **更优是 HTNN 那种单 filter 内部派发**：连「多个 filter 实例」都省了，只有一次 CGO 边界，开销最低（见 README 的 HTNN 段）。
3. **必须拆分时**：确保每个 `.so` 内插件的 `plugin_config` 类型一致，否则会 panic；不同 `.so` 用不同 `library_id`；避免频繁动态加载/卸载 `.so`（Go 不支持 `dlclose`）。
4. **绝对数字不可横比 Linux 裸机**：Windows + Docker Desktop 环境，看相对趋势即可。复测有 3%~5% 抖动。

## 复现

```bash
./scripts/build-plugin.sh        # filter.so (multi)
./scripts/build-basic-auth.sh    # basic-auth.so (basic)
./scripts/build-combo.sh         # combo.so (combo, 对照组)
./scripts/bench-multi-so.sh      # 跑全部 6 个场景
python3 scripts/summarize-multi-so.py
```

原始数据：`results-multi-so/` 与 `results-multi-so-repeat/`。
