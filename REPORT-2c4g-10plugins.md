# 2c4g 约束下 10 插件与 basic-auth 压测报告

## 目标

对齐豆浆大叔公开基准的形态（Envoy 1.26.1、2c4g、CPU 打满、上游 Nginx），但只关注两条线：

1. **裸 Envoy vs Golang passthrough 插件**（插件数扩展到 10）
2. **裸 Envoy vs Golang basic-auth 插件**（带真实逻辑，插件数 1/2/3/5/10）

不做 Lua / Wasm 对比。

## 本次环境

- Docker Desktop 28.3.2，Linux engine（Windows 宿主机）
- Envoy：`envoyproxy/envoy-contrib:v1.26.1`，`--concurrency 2`，容器限制 `--cpus=2 --memory=4g`
- Go 插件：Go 1.21（bullseye 构建，`github.com/envoyproxy/envoy v1.26.1`）
- 上游：`nginx:alpine`
- 压测：Fortio 1.77.0，`load -c 100 -qps 0 -t 20s`，预热 3s；所有请求带 `Authorization: Basic Zm9vbmFtZTp2YWxpZHBhc3N3b3Jk`
- 网络：Docker bridge `envoy-bench`

与公开基准的差异：公开基准用阿里云 ECS 2c4g + wrk，物理机/虚机形态、压测工具、CPU 调度都不同，因此**绝对 QPS 不可直接比较**；这里关注相对比例和随插件数的变化趋势。

## 结果：裸 Envoy vs passthrough

| 插件数 n | QPS | 相对裸 Envoy | 平均 RT | P50 | P99 |
|---:|---:|---:|---:|---:|---:|
| 0 | 54867 | 100.0% | 1.822 ms | 1.682 ms | 3.687 ms |
| 1 | 44020 | 80.2% | 2.271 ms | 2.249 ms | 4.681 ms |
| 2 | 38983 | 71.0% | 2.565 ms | 2.496 ms | 5.606 ms |
| 3 | 32871 | 59.9% | 3.042 ms | 2.779 ms | 7.754 ms |
| 5 | 30710 | 56.0% | 3.256 ms | 3.087 ms | 6.831 ms |
| 10 | 23700 | 43.2% | 4.219 ms | 4.047 ms | 8.580 ms |

## 结果：裸 Envoy vs basic-auth

Basic-auth 逻辑来自豆浆大叔基准：读取 `authorization` header、base64 解码、切分用户名密码并比对。每个插件独立执行一次。

| 插件数 n | QPS | 相对裸 Envoy | 平均 RT | P50 | P99 |
|---:|---:|---:|---:|---:|---:|
| 0 | 54867 | 100.0% | 1.822 ms | 1.682 ms | 3.687 ms |
| 1 | 41349 | 75.4% | 2.418 ms | 2.390 ms | 4.961 ms |
| 2 | 37038 | 67.5% | 2.700 ms | 2.597 ms | 5.511 ms |
| 3 | 32156 | 58.6% | 3.109 ms | 2.938 ms | 6.649 ms |
| 5 | 27406 | 49.9% | 3.648 ms | 3.509 ms | 8.587 ms |
| 10 | 20322 | 37.0% | 4.920 ms | 4.697 ms | 12.730 ms |

n=0 与 passthrough 组共用同一裸 Envoy 基线（`envoy-0.yaml`，无 golang filter）。basic-auth 组另做了一次独立复测 `ba_n0`，得到 54742 QPS（相对上表基线 99.8%，差异属噪声），原始数据见 `results-2c4g/`，确认两组基线一致。

## 与公开基准对照（单插件）

| 场景 | 公开数据（2c4g + wrk） | 本次（2c4g 约束 + Fortio） |
|---|---:|---:|
| 裸 Envoy | 23670 QPS / 100% | 54867 QPS / 100% |
| Passthrough Go | 16454 / 70%（Go1.20）；17877 / 76%（Go1.21rc） | 44020 / **80.2%** |
| Basic-auth Go | 15445 / 65%（Go1.20）；16975 / 72%（Go1.21rc） | 41349 / **75.4%** |

本次单插件相对开销比公开的 Go1.20 数字小，略优于 Go1.21rc。可能原因：Go 1.21 正式版的 cgo 优化、Docker Desktop 的 2 vCPU 与 ECS 2 核调度差异、Fortio 与 wrk 的连接模型差异。绝对吞吐差约 2 倍，主要来自宿主机/虚机环境差异。

## 边际开销与趋势

- Passthrough：第一个插件 -19.8% QPS / +0.449ms；之后每增加一个插件平均再降约 10%~20% QPS，平均 RT 增加约 0.1~0.5ms。
- Basic-auth：第一个插件 -24.6% QPS（相对裸 Envoy）/ +0.596ms；之后每增加一个插件平均再降约 10%~26% QPS。
- 到 10 个插件时，passthrough 只剩裸 Envoy 的 **43.2%**，basic-auth 只剩 **37.0%**；basic-auth 比 passthrough 多消耗约 6 个百分点吞吐和 0.7ms 平均延迟。
- 趋势仍是“每请求耗时线性叠加”：QPS 占比不是固定倍数下降，而是因为基础代理耗时占比变化而呈现边际百分比波动。

## 噪声说明

对 pt-n3、pt-n5、ba-n5、ba-n10 做了 10s 复测，QPS 分别为 37246 / 32755 / 28088 / 18741，与上表偏差约 3%~13%。Docker Desktop 的 CPU 配额和宿主机调度会带来一定抖动，结论应看趋势而非单次绝对值。原始数据见 `results-2c4g/` 与 `results-2c4g-repeat/`。

## 结论

1. 单 Go 插件的框架开销在本环境约 **20%**（passthrough）到 **25%**（basic-auth）吞吐，和公开基准中 Go1.21 的 76%/72% 处于同一量级。
2. 插件数线性放大开销：10 个 passthrough 插件把吞吐压到 43%，10 个 basic-auth 插件压到 37%。
3. 业务逻辑越重，绝对延迟越高；但基础 cgo/调度开销仍然存在，且随插件数线性累加。
4. 插件多时应优先合并到一个 Go filter 内部派发（如 HTNN filter manager），而不是在 Envoy filter chain 里堆叠多个 `envoy.filters.http.golang`。
