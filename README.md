# envoy-go-filter-multi-plugin-bench

本地实测 **Envoy Golang HTTP Filter** 挂载多个插件时的基础性能开销。

插件体为空（`http.PassThroughFactory`），因此测到的是插件框架本身的成本：cgo 边界穿越、goroutine 调度、跨线程 callback、header/body 处理等，不包含业务逻辑耗时。

完整分析与原始讨论见 [REPORT.md](REPORT.md)。

## 核心结论

| Go 插件数 | QPS | 相对裸 Envoy | 平均 RT | P99 |
|---:|---:|---:|---:|---:|
| 0 | 98989 | 100% | 1.010 ms | 4.253 ms |
| 1 | 81876 | 82.7% | 1.221 ms | 4.996 ms |
| 2 | 74133 | 74.9% | 1.349 ms | 5.517 ms |
| 3 | 67294 | 68.0% | 1.486 ms | 5.908 ms |
| 5 | 59871 | 60.5% | 1.670 ms | 6.035 ms |

- 第一个 Go filter 代价最大：吞吐 **-17.3%**，平均延迟 **+0.211ms**。
- 之后每增加一个 passthrough Go filter：吞吐相对上一档再降约 **9%~11%**，平均延迟增加 **0.09~0.14ms**。
- 整体符合“每请求耗时线性叠加”模型，而不是“每个插件扣掉初始基线固定百分比”。

> 注意：测试环境是 Windows + Docker Desktop Linux 引擎，绝对 QPS 不能与 Linux 裸机公开数据直接比较；同一环境下的相对趋势可信。0/1/5 插件复测偏差约 1%~2%。

## 环境

- Envoy：`envoyproxy/envoy-contrib:v1.26.1`，`--concurrency 4`
- Go 插件：Go 1.21 编译的 `c-shared` 动态库，依赖 `github.com/envoyproxy/envoy v1.26.1`
- 上游：`nginx:alpine`
- 压测：`fortio/fortio` 1.77.0，`-c 100 -qps 0 -t 20s`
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

构建插件：

```bash
./scripts/build-plugin.sh
```

跑完整压测：

```bash
./scripts/bench.sh
```

只跑指定插件数：

```bash
./scripts/bench.sh 0 3 5
```

汇总结果：

```bash
python3 scripts/summarize.py
```

清理：

```bash
./scripts/cleanup.sh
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

## 目录结构

```text
.
├── REPORT.md                 # 完整实测报告
├── config.go                 # 插件源码：一个 .so 注册 passthrough1~5
├── go.mod / go.sum           # Go 依赖
├── envoy-{0,1,2,3,5}.yaml    # 各插件数的 Envoy 配置
├── results/                  # 首轮 Fortio 原始 JSON
├── results-repeat/           # 复测原始 JSON
└── scripts/
    ├── build-plugin.sh       # 构建 filter.so
    ├── bench.sh              # 一键压测
    ├── summarize.py          # 汇总结果表格
    └── cleanup.sh            # 清理容器和网络
```

每个 `envoy.filters.http.golang` 条目是一个独立 filter 实例，但共享同一个 DSO（`library_id: multi`）。Envoy 启动时设置 `GODEBUG=cgocheck=0`。

## 2c4g / 10 插件 / basic-auth 扩展实验

见 [REPORT-2c4g-10plugins.md](REPORT-2c4g-10plugins.md)。在 2 CPU / 4GB 内存约束下，把插件数扩到 10，并增加了带真实逻辑的 basic-auth 插件：

- passthrough 10 个插件：QPS 降到裸 Envoy 的 **43.2%**
- basic-auth 10 个插件：QPS 降到裸 Envoy 的 **37.0%**
- 单插件的开销与公开基准中 Go1.21 的量级接近（passthrough 80.2%，basic-auth 75.4%）

复现命令：

```bash
./scripts/build-basic-auth.sh          # 构建 basic-auth.so（10 个插件名）
./scripts/bench-2c4g.sh                # 全部：pt 0/1/2/3/5/10 + ba 1/2/3/5/10
./scripts/bench-2c4g.sh pt 0 5 10      # 只跑 passthrough 指定数量
./scripts/bench-2c4g.sh ba 1 10        # 只跑 basic-auth 指定数量
python3 scripts/summarize-2c4g.py      # 汇总 results-2c4g/
```

`bench-2c4g.sh` 会给 Envoy 容器加 `--cpus=2 --memory=4g` 并设 `--concurrency 2`，请求统一带 `Authorization: Basic Zm9vbmFtZTp2YWxpZHBhc3N3b3Jk`。

## 结论适用场景

这些数字是**空插件框架开销**。真实业务逻辑的 CPU 消耗需要另算；不过当插件逻辑本身较重时，这部分基础开销会被摊薄。若插件数量很多，建议把多个插件合并到一个 Go filter 内部派发（如 HTNN 的 filter manager），而不是在 filter chain 里堆叠多个 `envoy.filters.http.golang`。
