# Envoy Golang Filter 多插件本地实测报告

## 实验目标

在本地 Envoy 上挂载 0 / 1 / 2 / 3 / 5 个 `envoy.filters.http.golang` filter（每个 filter 执行 passthrough，插件体为空），测量基础开销随插件数量的变化。

## 环境

- Docker Desktop 28.3.2，Linux engine（Windows 宿主机，容器可见 14 CPU）
- Envoy：`envoyproxy/envoy-contrib:v1.26.1`，启动参数 `--concurrency 4`
- Go 插件：Go 1.21 编译的 `c-shared` 动态库，基于 `github.com/envoyproxy/envoy v1.26.1` 的 `http.PassThroughFactory`
- 关键兼容点：Envoy 1.26.1 镜像基于 Ubuntu 20.04 / glibc 2.31。用 `golang:1.21-bookworm` 编译的 `.so` 会因要求 `GLIBC_2.34` 而无法加载；改用 `golang:1.21-bullseye` 后正常。
- 上游：`nginx:alpine`，返回默认页面
- 压测：`fortio/fortio:latest` 1.77.0，`load -c 100 -qps 0 -t 20s`，每轮前 3s 预热
- 网络：Docker bridge 网络 `envoy-bench`，Envoy 与 Fortio 同网络

插件实现：一个 `filter.so` 中注册 `passthrough1` ~ `passthrough5` 五个工厂（共用 `http.PassThroughFactory`）。每个 `envoy.filters.http.golang` 配置项是一个独立 filter 实例，但共享同一个 DSO。

## 结果

单轮 20s 压测：

| Go 插件数 n | QPS | 相对裸 Envoy | avg RT | P50 | P90 | P99 | P99.9 |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 98989 | 100.0% | 1.010 ms | 0.760 ms | 1.867 ms | 4.253 ms | 8.044 ms |
| 1 | 81876 | 82.7% | 1.221 ms | 0.974 ms | 1.996 ms | 4.996 ms | 9.151 ms |
| 2 | 74133 | 74.9% | 1.349 ms | 1.234 ms | 2.298 ms | 5.517 ms | 9.680 ms |
| 3 | 67294 | 68.0%  | 1.486 ms | 1.368 ms | 2.555 ms | 5.908 ms | 9.973 ms |
| 5 | 59871 | 60.5% | 1.670 ms | 1.544 ms | 2.746 ms | 6.035 ms | 10.309 ms |

复测（0/1/5，10s）验证稳定性：QPS 分别为 98084 / 82997 / 60797，与首轮差异在 1%~2% 内。

### 边际开销

| 变化 | 平均延迟增量 | QPS 相对前一步下降 |
|---|---:|---:|
| 0 → 1 | +0.211 ms | -17.3% |
| 1 → 2 | +0.128 ms | -9.5% |
| 2 → 3 | +0.137 ms | -9.2% |
| 3 → 5 | +0.092 ms/插件 | -11.0%（两步合计） |

观察：
- 第一个 Go filter 的代价最大（本环境约 17% 吞吐、+0.21ms 平均延迟）。
- 后续每个 passthrough Go filter 大约再吃掉 9%–11% 的相对吞吐，平均延迟增加约 0.09–0.14ms。
- 这更符合“每请求时间 = 基础代理时间 + n × 单插件成本”的**可加模型**，而不是“每个插件都扣掉初始基线的固定百分比”。
- 从 0 到 5 个插件，QPS 降到 60.5%，平均 RT 从 1.010ms 升到 1.670ms，P99 从 4.253ms 升到 6.035ms。

## 实验环境与方法

- 插件：Envoy Go SDK 的 `http.PassThroughFactory`，在一个 `.so` 里注册了 `passthrough1` ~ `passthrough5` 五个插件名。
- 每个 `envoy.filters.http.golang` 条目是一个独立 filter 实例，但共享同一个 DSO（`library_id: multi`）。
- Envoy 配置：`envoy-0.yaml` / `envoy-1.yaml` / `envoy-2.yaml` / `envoy-3.yaml` / `envoy-5.yaml`。
- Envoy 启动参数：`envoy --concurrency 4 -c /etc/envoy/envoy-$n.yaml`，并设置 `GODEBUG=cgocheck=0`。
- 压测：Fortio `load -c 100 -qps 0 -t 20s`，每轮前 3s 预热；上游为 Nginx alpine，返回默认页面。
- 宿主机是 Windows + Docker Desktop Linux 引擎（容器内可见 14 CPU），**绝对 QPS 不能与 Linux 裸机公开数据直接比较**，但相对趋势可信。0/1/5 插件复测偏差约 1%~2%。

## 复现命令

镜像（本机 Docker Hub 被代理阻断，用 daocloud 加速器）：

```bash
docker pull docker.m.daocloud.io/envoyproxy/envoy-contrib:v1.26.1
docker pull docker.m.daocloud.io/library/golang:1.21-bullseye
docker pull docker.m.daocloud.io/library/nginx:alpine
docker pull docker.m.daocloud.io/fortio/fortio:latest
```

构建插件（必须用 glibc <= 2.31 的 bullseye 镜像；bookworm 构建的 .so 在 Envoy 1.26.1 上报 `GLIBC_2.34 not found`）：

```bash
docker run --rm -v "$PWD:/src" -w /src \
  -e GOPROXY=https://goproxy.cn,direct -e CGO_ENABLED=1 -e GOFLAGS=-mod=mod \
  docker.m.daocloud.io/library/golang:1.21-bullseye \
  go build -buildmode=c-shared -o filter.so .
```

启动网络与上游：

```bash
docker network create envoy-bench
docker run -d --name upstream --network envoy-bench docker.m.daocloud.io/library/nginx:alpine
```

对某个 n 启动 Envoy 并压测：

```bash
docker run -d --name envoy-bench --network envoy-bench -v "$PWD:/etc/envoy" \
  -e GODEBUG=cgocheck=0 docker.m.daocloud.io/envoyproxy/envoy-contrib:v1.26.1 \
  envoy --concurrency 4 -c /etc/envoy/envoy-$n.yaml

docker run --rm --network envoy-bench -v "$PWD/results:/data" \
  docker.m.daocloud.io/fortio/fortio:latest \
  load -a -data-dir /data -c 100 -qps 0 -t 20s -labels n$n http://envoy-bench:10000/
```

## 结论

- 第一个 Go passthrough filter：QPS 从 98989 降到 81876，**-17.3%**，平均延迟 +0.211ms。
- 之后每增加一个 passthrough Go filter：QPS 相对上一档再降约 **9%~11%**，平均延迟再加 **0.09~0.14ms**。
- 挂 5 个时：QPS 59871（裸 Envoy 的 **60.5%**），平均延迟 1.670ms，P99 从 4.253ms 升到 6.035ms。
- 实测结果与“每请求耗时线性叠加”的模型接近：第一个插件最贵，后续插件的边际百分比略降，但绝对延迟基本线性增加。

## 一键复现脚本

`scripts/` 目录里是本次实际使用的封装脚本：

```bash
./scripts/build-plugin.sh          # 构建 filter.so（glibc 2.31 兼容）
./scripts/bench.sh                 # 压测 0/1/2/3/5 个插件
./scripts/bench.sh 0 3 5           # 只压测指定插件数
python3 scripts/summarize.py       # 汇总 results/*.json 成表格
./scripts/cleanup.sh               # 清理容器与网络
```

`bench.sh` 会自动创建 `envoy-bench` Docker 网络并启动 `upstream` Nginx 容器（已存在则复用）。镜像地址可通过环境变量覆盖：`GO_IMAGE`、`ENVOY_IMAGE`、`FORTIO_IMAGE`、`NGINX_IMAGE`；压测参数可用 `DURATION`、`CONNECTIONS`、`WARMUP` 调整。脚本在 Git Bash 下用 `MSYS_NO_PATHCONV=1` + `cygpath` 处理 Docker 挂载路径。
