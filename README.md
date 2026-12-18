# envoy-go-filter-multi-plugin-bench

本地实测 **Envoy Golang HTTP Filter** 挂载多个插件时的基础性能开销，只对比「裸 Envoy」和「Go 插件」两条线，不做 Lua / Wasm。

- `passthrough`：插件体为空（`http.PassThroughFactory`），测的是框架本身的固定成本——cgo 边界穿越、goroutine 调度、跨线程 callback、header/body 处理等。
- `basic-auth`：读取 `authorization` header、base64 解码、切分用户名密码并比对，每个插件独立执行一次，用来看加上真实逻辑后的变化。

完整分析与原始数据见 [2c4g / 10 插件报告](REPORT-2c4g-10plugins.md)、[多个 .so 场景报告](REPORT-multi-so.md)、[HTNN + 流式场景报告](REPORT-htnn-and-streaming.md)、[HTNN NonBlockingPhases 因子拆分报告](REPORT-htnn-nonblocking-factors.md)、[高并发 TTFB 离散度诊断](REPORT-ttfb-spread.md) 和 [早期基线报告](REPORT.md)。

## 核心结论

以最新的 2c4g 约束实验为准（Envoy 1.26.1、`--concurrency 2`、容器 `--cpus=2 --memory=4g`、Fortio 100 并发打满、上游 Nginx）：

| 插件数 n | Passthrough QPS | 相对裸 Envoy | Basic-auth QPS | 相对裸 Envoy |
|---:|---:|---:|---:|---:|
| 0 | 54867 | 100% | 54867 | 100% |
| 1 | 44020 | 80.2% | 41349 | 75.4% |
| 2 | 38983 | 71.0% | 37038 | 67.5% |
| 3 | 32871 | 59.9% | 32156 | 58.6% |
| 5 | 30710 | 56.0% | 27406 | 49.9% |
| 10 | 23700 | 43.2% | 20322 | 37.0% |

- 单 Go 插件的框架开销约 **20%**（passthrough）到 **25%**（basic-auth）吞吐。
- 插件数线性放大开销：10 个 passthrough 只剩裸 Envoy 的 **43.2%**，10 个 basic-auth 只剩 **37.0%**；basic-auth 比 passthrough 在 10 插件时再多耗约 6 个百分点吞吐、0.7ms 平均延迟。
- 结果符合「每请求耗时线性叠加」模型，而非「每个插件固定扣掉一个百分比」。
- 绝对 QPS 受宿主机 / 虚机环境影响，**不可与 Linux 裸机公开数据直接横比**；同一环境下的相对趋势可信。Docker Desktop 的 CPU 配额有抖动，复测偏差约 3%~13%，结论看趋势即可。

## 实验一：2c4g / 10 插件 / basic-auth（主实验）

对齐常见公开基准的形态，但只关注 Go 插件与裸代理的区别。延迟明细与公开数据对照见 [REPORT-2c4g-10plugins.md](REPORT-2c4g-10plugins.md)。

单插件与公开基准（阿里云 ECS 2c4g + wrk）对照：

| 场景 | 公开数据 | 本次（2c4g 约束 + Fortio） |
|---|---:|---:|
| 裸 Envoy | 23670 / 100% | 54867 / 100% |
| Passthrough Go | 16454 / 70%（Go1.20）；17877 / 76%（Go1.21rc） | 44020 / **80.2%** |
| Basic-auth Go | 15445 / 65%（Go1.20）；16975 / 72%（Go1.21rc） | 41349 / **75.4%** |

## 实验二：早期 4 worker 基线（5 插件，历史数据）

最初一轮用 `--concurrency 4`、不限 CPU 配额，只测 passthrough，详见 [REPORT.md](REPORT.md)。

| 插件数 | QPS | 相对裸 Envoy | 平均 RT | P99 |
|---:|---:|---:|---:|---:|
| 0 | 98989 | 100% | 1.010 ms | 4.253 ms |
| 1 | 81876 | 82.7% | 1.221 ms | 4.996 ms |
| 2 | 74133 | 74.9% | 1.349 ms | 5.517 ms |
| 3 | 67294 | 68.0% | 1.486 ms | 5.908 ms |
| 5 | 59871 | 60.5% | 1.670 ms | 6.035 ms |

这一轮 0/1/5 插件复测偏差约 1%~2%，但因为环境约束与实验一不同，两轮绝对数字不要混用。

## 环境

- Docker Desktop 28.3.2，Linux engine（Windows 宿主机）
- Envoy：`envoyproxy/envoy-contrib:v1.26.1`，Go 插件基于 `github.com/envoyproxy/envoy v1.26.1`
- Go：1.21，以 `-buildmode=c-shared` 编译动态库
- 上游：`nginx:alpine`；压测：`fortio/fortio` 1.77.0
- 网络：Docker bridge `envoy-bench`

**glibc 兼容性**：Envoy 1.26.1 基于 Ubuntu 20.04 / glibc 2.31。用 `golang:1.21-bookworm` 编出的 `.so` 会报 `GLIBC_2.34 not found`；必须用 `golang:1.21-bullseye`（或相同/更低 glibc）构建。

## 快速复现

镜像（本机 Docker Hub 被代理阻断时使用 daocloud 加速器；否则可去掉镜像前缀）：

```bash
docker pull docker.m.daocloud.io/envoyproxy/envoy-contrib:v1.26.1
docker pull docker.m.daocloud.io/library/golang:1.21-bullseye
docker pull docker.m.daocloud.io/library/nginx:alpine
docker pull docker.m.daocloud.io/fortio/fortio:latest
```

主实验（2c4g / 10 插件 / basic-auth）：

```bash
./scripts/build-plugin.sh          # 构建 passthrough filter.so（10 个插件名）
./scripts/build-basic-auth.sh      # 构建 basic-auth.so（10 个插件名）
./scripts/bench-2c4g.sh            # 全部：pt 0/1/2/3/5/10 + ba 1/2/3/5/10
./scripts/bench-2c4g.sh pt 0 5 10  # 只跑 passthrough 指定数量
./scripts/bench-2c4g.sh ba 1 10    # 只跑 basic-auth 指定数量
python3 scripts/summarize-2c4g.py  # 汇总 results-2c4g/
```

`bench-2c4g.sh` 会给 Envoy 容器加 `--cpus=2 --memory=4g` 并设 `--concurrency 2`，请求统一带 `Authorization: Basic Zm9vbmFtZTp2YWxpZHBhc3N3b3Jk`。

早期 4 worker 基线：

```bash
./scripts/bench.sh                 # 默认 0 1 2 3 5
./scripts/bench.sh 0 3 5           # 只跑指定插件数
python3 scripts/summarize.py       # 汇总 results/
./scripts/cleanup.sh               # 清理容器和网络
```

镜像与压测参数可用环境变量覆盖：

| 变量 | 用途 |
|---|---|
| `GO_IMAGE` | 构建插件的 Go 镜像 |
| `ENVOY_IMAGE` | Envoy contrib 镜像 |
| `FORTIO_IMAGE` | 压测镜像 |
| `NGINX_IMAGE` | 上游镜像 |
| `DURATION` / `CONNECTIONS` / `WARMUP` | 压测时长 / 并发数 / 预热时长 |

在 Git Bash 下脚本通过 `MSYS_NO_PATHCONV=1` 和 `cygpath` 处理 Docker 挂载路径。

## 实验三：两组插件分在不同 .so（多 library_id）

见 [REPORT-multi-so.md](REPORT-multi-so.md)。用控制变量法对比「两组插件拆到两个 `.so`」和「同样插件合并到一个 `.so`」：

| 场景 | 插件构成 | .so 数量 | QPS | 相对裸 Envoy |
|---|---|---:|---:|---:|
| bare | 无 | 0 | 54227 | 100% |
| merged10 | 5 passthrough + 5 basic-auth | 1 | 21706 | 40.0% |
| split10 | 同上，分两个 .so | 2 | 20627 | 38.0% |
| mergedlarge | 10 + 10 | 1 | 14303 | 26.4% |
| splitlarge | 同上，分两个 .so | 2 | 13627 | 25.1% |

- **拆成两个 `.so` 比合并成一个稳定多耗约 4%~7% 吞吐、0.24~0.35ms 平均延迟**，该成本在 10/20 插件时基本恒定，是「每份 Go runtime」的固定边际开销。
- 内存：单 `.so` 52MiB vs 双 `.so` 62MiB（多一份 Go runtime 约 +10MiB）。
- 正确性坑：同一个 `.so` 里混放有/无 `plugin_config` 的插件会 panic（一个 `.so` 只能有一个 parser）；拆成两个 `.so` 反而天然规避。
- Envoy 1.26.1 能正常加载多个 `library_id`，20 插件高压无崩溃；但属 contrib work-in-progress，生产仍建议单 `.so` 或 HTNN 式单 filter 内部派发。

复现：

```bash
./scripts/build-combo.sh          # 构建对照组 combo.so
./scripts/bench-multi-so.sh       # 跑全部场景
python3 scripts/summarize-multi-so.py
```

## 实验四：HTNN filter manager 收益（Envoy 1.32）

见 [REPORT-htnn-and-streaming.md](REPORT-htnn-and-streaming.md) 实验 1。编译一个自定义 so（注册 `fm` + 10 个 noop 插件 + 原生 `pt`），在同一 Envoy 1.32、同一 so 下对比「N 个独立 filter」和「1 个 fm 内部派发 N 插件」：

| 插件数 | pt-N（N 个独立 filter） | fm-N（1 个 fm 派发 N） | fm vs pt |
|---:|---:|---:|---:|
| 1 | 39567 QPS | 32723 QPS | -17% |
| 5 | 27955 QPS | 23734 QPS | -15% |
| 10 | 20916 QPS | ~18000 QPS* | ~-14% |

- **该结论已被修正，勿直接引用**：上表是早期「noop 只嵌入 `PassThroughFilter`、未覆写任何方法」的配置，HTNN 会把它的所有阶段整体跳过，根本没有 goroutine；该配置下 fm 还偶发 `SIGSEGV in envoyGoFilterHttpFinalize`。正确配置下的结果见下面「实验六」。
- 稳定性：Envoy 1.32 + Golang filter 的 cgo finalize 属 WIP 风险，部分配置下仍可能崩溃，生产需评估。

```bash
./scripts/build-htnn-so.sh            # 需先 clone HTNN 到工作区 ../htnn
python3 gen_htnn_configs.py
# 用 envoy:contrib-v1.32.0 + htnn-bench.so 跑 htnn-{pt,fm}-{1,5,10}.yaml
```

## 实验六：HTNN `NonBlockingPhases` 与真实插件操作的因子拆分（Envoy 1.32）

见 [REPORT-htnn-nonblocking-factors.md](REPORT-htnn-nonblocking-factors.md)。**修正实验四的归因**：

1. HTNN 用反射判断阶段是否要跑：仅嵌入 `PassThroughFilter`、未显式覆写方法的插件，其阶段会被整体跳过（`canSkip*`），不产生 goroutine。异步路径是**每阶段一个 goroutine**，N 个插件在同一 goroutine 内顺序执行——不是「每插件每阶段一个」。
2. 用「显式覆写全部阶段 + 空逻辑」与「显式覆写 + path/header 匹配」两组插件，各测异步（不声明）/同步（声明 `NonBlockingPhases()`）两条路径。

短连接 QPS（c=50，同一 `.so` / Envoy 1.32）：

| N | pt-N | fmasync-N（异步空） | fmnb-N（同步空） | fmmatchasync-N（异步+匹配） | fmmatch-N（同步+匹配） |
|---:|---:|---:|---:|---:|---:|
| 1 | 40054 | 26225 | **38952** | 24890 | 37031 |
| 5 | 28782 | 26154 | **38447** | 24554 | 35655 |
| 10 | 21495 | 25929 | **38219** | 24197 | 35306 |

流式 CPU（并发 1000，1000 token×30ms，40s，CPU avg）：

| 场景 | bare | pt-5 | pt-10 | fmasync-1/5/10 | fmnb-1/5/10 | fmmatch-5 |
|---|---:|---:|---:|---:|---:|---:|
| CPU | 34.0% | 47.5% | 57.0% | 56.9% / 57.2% / 57.4% | 41.1% / 40.8% / 41.7% | 40.6% |

- **声明 `NonBlockingPhases()` 的收益是决定性的**：短连接 QPS 约 +49%，流式 CPU 约 −16pp（插件代码完全相同，唯一变量是 phase 声明）。
- **开销不随插件数增长**；责任链收敛的收益恰在同步路径显现：N=10 时 `fmnb` 比 `pt` 快约 **78%**（38219 vs 21495），流式省约 15pp CPU。此前「fm 比 pt 慢 15%」是阶段跳过 + 偶发崩溃的特殊配置，不能推广。
- 轻量 path/header 匹配成本很小（同步下比空插件低 4%~8%）；token 间隔恒为 ~32.8ms，filter 只影响 CPU 与首 token。

```bash
./scripts/build-htnn-so.sh
python3 gen_htnn_nb_configs.py
./scripts/bench-htnn-nb-qps.sh fmnb10 htnn-nb-fmnb-10.yaml 15s 50
./scripts/bench-htnn-nb-stream.sh fmnb10 stream-htnn-fmnb-10.yaml 1000 40
```

## 实验五：流式场景（30ms/token × 1000 token）

见 [REPORT-htnn-and-streaming.md](REPORT-htnn-and-streaming.md) 实验 2/3。上游每 30ms flush 一个 token、共 1000 个（约 30 秒/流），Go 客户端测 TTFB / token 间隔 / CPU，Envoy 2c4g。

**核心发现：filter 只影响首 token 延迟和 CPU，不改变流式 token 节奏**——所有场景 token 间隔恒为 ~32.8ms（上游 30ms + 网络/缓冲）。

实验 2 · 单 .so vs 双 .so（并发 1000，CPU avg）：

| 场景 | .so 数 | CPU avg | TTFB P50 |
|---|---:|---:|---:|
| merged-5（5pt+5ba） | 1 | 58.9% | 20-30ms |
| split-5（同上拆两个 so） | 2 | 63.1% | 22-40ms |

双 .so 稳定多耗 **4-5 个百分点 CPU**，与实验三（非流式）一致。

实验 3 · 不同插件数 CPU（并发 1000）：

| 插件数 | bare | 1 | 5 | 10 |
|---:|---:|---:|---:|---:|
| passthrough CPU | 33.4% | ~39% | 50.7% | 58.1% |
| basic-auth CPU | 33.4% | 40.1% | 45.7% | 57.3% |

CPU 随插件数近似线性增长；并发 100 时只有 5-11%（上游成为瓶颈），**高并发才放大 filter 开销**。TTFB P50 从 bare 11.5ms 升至 10 插件 47.4ms。

```bash
./scripts/build-stream-tools.sh       # 编译流式上游/客户端二进制
./scripts/start-stream-up.sh          # 启动流式上游
python3 gen_stream_configs.py
./scripts/bench-stream.sh pt10 stream-pt-10.yaml 1000 40
./scripts/bench-stream.sh split5 stream-split-5.yaml 1000 40 "fooname:validpassword"
```

## 目录结构

```text
.
├── README.md
├── REPORT-2c4g-10plugins.md   # 2c4g / 10 插件 / basic-auth 报告
├── REPORT-multi-so.md          # 多个 .so 场景报告
├── REPORT-htnn-and-streaming.md  # HTNN filter manager + 流式场景报告
├── REPORT-htnn-nonblocking-factors.md  # HTNN NonBlockingPhases 因子拆分报告
├── REPORT-ttfb-spread.md               # 高并发 TTFB 离散度诊断（锁 vs Envoy 瓶颈）
├── REPORT.md                  # 早期基线报告
├── config.go / go.mod / go.sum           # passthrough 插件源码（注册 passthrough1~10）
├── basic-auth/                           # basic-auth 插件源码（注册 basic-auth1~10）
├── combo/                                # 合并两组插件的对照组 .so
├── htnn-so/main.go                       # 自定义 HTNN so 源码（fm + pt + noop/bnoop/nbnoop/bmatch/match 各 1~10）
├── htnn-bench.so                         # 编译产物（.gitignore 排除）
├── stream/                               # 流式上游/客户端源码与二进制
│   ├── stream_upstream.go / stream_client.go
│   └── ttfb_trace_client.go                 # TTFB 分阶段诊断客户端（httptrace）
│   └── stream_upstream / stream_client / ttfb_trace_client  # Linux 二进制（.gitignore 排除）
├── envoy-{0,1,2,3,5,10}.yaml             # passthrough 各插件数的 Envoy 配置
├── basic-auth-{1,2,3,5,10}.yaml          # basic-auth 各插件数的 Envoy 配置
├── multi-so-{merged,split,split-min,merged-large,split-large}.yaml  # 多 .so 配置
├── htnn-{bare,pt-*,fm-*}.yaml            # HTNN 实验配置（Envoy 1.32）
├── stream-*.yaml                         # 流式场景配置
├── gen_htnn_configs.py / gen_stream_configs.py / gen_htnn_nb_configs.py  # 配置生成脚本
├── results-2c4g/, results-2c4g-repeat/   # 主实验原始 JSON
├── results-multi-so/, results-multi-so-repeat/  # 多 .so 实验原始 JSON
├── results-htnn*/, results-htnn-nb/      # HTNN 实验原始 JSON
├── results-stream/, results-stream-nb/   # 流式实验 JSON + CPU 采样
├── results/, results-repeat/             # 早期基线原始 JSON
└── scripts/
    ├── build-plugin.sh / build-basic-auth.sh / build-combo.sh  # 构建三个 .so
    ├── build-htnn-so.sh                       # 构建 HTNN so
    ├── bench-htnn-nb-qps.sh / bench-htnn-nb-stream.sh  # NonBlockingPhases 实验
    ├── build-stream-tools.sh / start-stream-up.sh / bench-stream.sh  # 流式实验
    ├── bench-2c4g.sh / summarize-2c4g.py      # 主实验压测与汇总
    ├── bench-multi-so.sh / summarize-multi-so.py  # 多 .so 实验
    ├── bench.sh / summarize.py                # 早期基线压测与汇总
    └── cleanup.sh                             # 清理容器和网络
```

每个 `envoy.filters.http.golang` 条目是一个独立 filter 实例；同 `library_id` 的条目共享同一个 DSO。Envoy 启动时设置 `GODEBUG=cgocheck=0`。

## 关于 HTNN

[HTNN（Hyper Trust-Native Network）](https://github.com/mosn/htnn) 是蚂蚁集团开源、MOSN 社区的云原生网关，基于 Envoy 和 Istio，支持用 Go 扩展，官方定位是「以原生方式给 Istio / Envoy 提供无缝可扩展能力的云原生网关」（Apache-2.0）。

在本仓库的语境下，它值得关注的是**扩展机制**：HTNN 没有让开发者直接堆Envoy 的 `envoy.filters.http.golang`，而是在 Envoy Golang filter 之上做了一层类似 Kong / APISIX 的 **filter manager**——多个插件被收进一个 Go filter 内部按配置调度，只穿越一次 cgo 边界。它还提供插件注册机制、protobuf 配置校验、CRD（`FilterPolicy`）以及单测/集成测试框架，目的是降低 Go 插件的开发门槛。可以只用它的 data plane 来扩展 Envoy，不必整套部署。

这正是本仓库结论里「插件多时合并到一个 Go filter 内部派发」的现成参考实现。相关阅读：[HTNN 为什么选择 Go 扩展与 filter manager](https://segmentfault.com/a/1190000044973100)、[HTNN 插件扩展机制](https://developer.aliyun.com/article/1655664)。

## 适用场景建议

- 这些数字是**空插件框架开销**和轻逻辑开销；真实业务的 CPU 消耗要另算，逻辑较重时基础开销占比会被摊薄。
- 插件数量多时，优先合并到**一个 Go filter + 内部插件框架**（如 HTNN 的 filter manager 或自研 manager），而不是在 filter chain 里堆叠多个 `envoy.filters.http.golang`。同步路径下 10 插件比 10 个独立 filter 快约 78%。
- **插件必须显式覆写阶段方法**，否则 HTNN 会整段跳过（这既是性能优化，也意味着插件逻辑不会执行）。
- 对纯 CPU 的轻量阶段（读 header、path 匹配等）声明 `NonBlockingPhases` / `NonBlockingPhases()`：短连接 QPS +49%、流式 CPU −16pp；含 I/O / sleep / channel 等待的阶段保持异步。
- 只对特定路由生效的插件，用 per-route / per-virtualhost 配置，避免全局挂载。
- 避免在插件里逐条写 access log 或按请求 `DefineMetric`；同时关注 Envoy Golang filter 的 cgo finalize WIP 稳定性风险。

## 高并发首 token 离散度

c=1000 时 TTFB p50 ~45ms 但 p90 ~450ms，主因**不是插件锁**：裸 Envoy 和直连上游都复现。根因是压测客户端 1000 并发同时冷启动造成的 DNS/TCP 建连风暴（DNS 单项 p50 158ms），错开 3 秒启动后 TTFB p50 从 223ms 降到 0.5ms。Envoy worker 数不足是次要但真实的因素：`--concurrency` 从 2 升到 8，服务端侧首字节 p50 从 26ms 降到 13ms。`--concurrency` 建议 >= 物理核数；报告 TTFB 时同时给出建连侧和服务端侧指标。详见 [REPORT-ttfb-spread.md](REPORT-ttfb-spread.md)。
