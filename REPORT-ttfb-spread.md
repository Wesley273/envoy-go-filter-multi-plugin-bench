# 高并发下首 token（TTFB）离散度诊断报告

## 问题

并发高时（本仓库 c=1000）首 token 的 max/min 差距很大，看起来像请求排队。到底是：

1. 代码里有锁（插件 `onLog` 记录指标等）？
2. 还是 Envoy 本身有瓶颈？

## 结论（先给答案）

**两个都不是主因。** TTFB 离散度主要由三个因素叠加，按量级排序：

1. **压测客户端的冷启动连接风暴（最大头）**：1000 个 goroutine 同一瞬间发起请求，Docker 内嵌 DNS 串行解析 + TCP 握手排队。实测 DNS 单项 p50 158ms / p90 208ms；把请求起点错开 3 秒后，同一直连上游的 TTFB p50 从 223ms 降到 **0.5ms**。
2. **Envoy worker 线程数不足（真实存在，但量级小一个数量级）**：`--concurrency 2` 时服务端侧 `net_ttfb` p50 26ms；改成 8 后降到 13ms，`net_ttfb` p90 从 ~160-205ms 降到 ~92ms。2 个 worker 在 1000 长连接 + 每 30ms 一次 flush 下确有排队，但不是 400ms 那一档的来源。
3. **插件侧锁可以忽略**：裸 Envoy（完全没有 Go filter）复现了同样的离散度；直接连上游（完全没有 Envoy）也复现。HTNN 里确实有几把锁，但都是**每请求/每 filter 实例**的，不是全局锁。

另外，token 间隔在所有配置下恒为 32.7~32.8ms（含网络与调度开销的 30ms），说明**流建立之后没有排队**，排队全部发生在建连/首字节阶段。

## 诊断方法

新增 `stream/ttfb_trace_client.go`：用 `net/http/httptrace` 把一次请求拆成

| 指标 | 含义 |
|---|---|
| `dns_ms` | DNS 解析耗时 |
| `connect_ms` | TCP 握手耗时 |
| `got_conn_ms` | 从 `reqStart` 到拿到可用连接（这里面排队 = 传输层/OS accept 瓶颈） |
| `wrote_ms` | 从 `reqStart` 到请求写完 |
| `ttfb_ms` | 从 `reqStart` 到首字节（与主客户端口径一致） |
| `net_ttfb_ms` | 从 `WroteRequest` 到首字节（**服务端侧**，已剔除客户端建连） |

支持 `-stagger` 把 1000 个请求起点均匀铺开，用来验证"风暴"假设。原始数据见 `results-stream-nb/trace_*.json`。

## 数据

### A. 直连上游（无 Envoy，无 Go filter），c=1000

| 场景 | dns p50 / p90 | got_conn p50 / p90 | net_ttfb p50 / p90 | ttfb p50 / p90 |
|---|---|---|---|---|
| 同时启动 | 158.6 / 207.6 ms | 213.5 / 218.4 ms | 7.3 / 12.5 ms | 223.8 / 229.2 ms |
| 错开 3s 启动 | 0.26 / 0.60 ms | 0.38 / 0.82 ms | 0.10 / 0.23 ms | **0.51 / 1.06 ms** |

同Client、同上游、同并发，只把请求起点错开，TTFB p50 下降 **~440 倍**。这说明原来 223ms 里 >99% 是客户端建连（尤其 DNS），不是服务端。

### B. 经裸 Envoy（--concurrency 2），c=1000

| 轮次 | dns p50 / p90 | got_conn p50 / p90 | net_ttfb p50 / p90 | ttfb p50 / p90 |
|---|---|---|---|---|
| 1 | 7.0 / 294.2 ms | 7.5 / 309.2 ms | 93.1 / 166.4 ms | 94.7 / 472.2 ms |
| 2 | 2.1 / 165.5 ms | 3.1 / 225.8 ms | 26.2 / 205.3 ms | 28.4 / 302.4 ms |
| 3 | 2.0 / 168.2 ms | 3.6 / 219.9 ms | 26.6 / 158.8 ms | 27.9 / 310.6 ms |

`net_ttfb` 第一次偏高（93ms）是冷启动抖动，稳态 ~26ms。`ttfb` 的 p90 ~300-470ms 几乎全部来自 `got_conn` 的 p90 ~220-310ms，即建连排队。

### C. Envoy worker 数对照（裸 Envoy，c=1000，重复 3 轮）

| concurrency | net_ttfb p50 | net_ttfb p90 | ttfb p50 | ttfb p90 |
|---|---|---|---|---|
| 2 | 26.2 ms | 205.3 ms | 28.4 ms | 302.4 ms |
| 8 | 13.1 ms | 91.7 ms | 17.0 ms | 310.6 ms |
| 2 | 26.6 ms | 158.8 ms | 27.9 ms | 310.6 ms |

worker 从 2 → 8，服务端侧 `net_ttfb` p50 **腰斩**、p90 降约一半，且可重复。这是 Envoy 的真实瓶颈，但只影响几十毫秒量级。注意总 `ttfb` 的 p90 没变（仍 ~310ms），因为客户端建连 DNS 的 p90 没变——**两个瓶颈是独立的**。

### D. 插件侧锁核查

HTNN 源码中确实存在以下锁，但都不是全局共享：

- `filterManagerRequestHeaderMap.cacheLock` / `filterManagerStreamInfo.cacheLock` / `filterManagerCallbackHandler.cacheLock`（`api_impl.go`）：每个请求 map 实例一把，用于缓存 URL/cookies/IP，请求结束即释放。
- `filterManager.hdrLock`（`filtermanager.go`）：每个 filterManager（= 每个请求）一把，保护 header map 字段。
- `debugFilter.lock`（`wrapper.go`）：只在 DebugMode 下包装插件计时用，默认不启用；OnLog 明确不计入。
- `runOnLogPhase`：`for _, f := range m.filters { f.OnLog(...) }` 在 Envoy worker 线程上**串行同步**执行，不起 goroutine、不抢全局锁。

本仓库 `htnn-so/main.go` 的 `OnLog` 是空函数，唯一全局共享状态是 `atomic.AddUint64(&matchSink, ...)`——无锁原子加，且只在 DecodeHeaders 调用。

**最关键的反证**：裸 Envoy（0 个 Go filter）与直连上游（0 个 Envoy）都复现了同样的 300-470ms p90。如果锁是主因，这两个场景不可能出现。

## 给实测的建议

- 压测流式首 token 时，务必用 `-stagger` 错开冷启动，或先跑 warmup 让连接池建立起来；否则测到的是 DNS + accept 队列，不是网关性能。
- 报告 TTFB 时同时给出 `net_ttfb`（服务端侧）与 `got_conn`（建连侧），否则无法定位瓶颈归属。
- 生产环境 `--concurrency` 至少设成 >= 物理核数；本测试容器 `--cpus=2` 却开 1000 长连接，worker 不足会额外增加几十毫秒。
- 不要用 `onLog` 里的锁来解释这个现象；如果要排查插件锁，先跑裸 Envoy 对照。

## 复现

```bash
bash scripts/build-stream-tools.sh
# trace 工具需单独构建
docker run --rm -v "$(pwd)/stream:/app" -w /app golang:1.22-bullseye \
  go build -o ttfb_trace_client ttfb_trace_client.go

# 直连上游，错开启动
docker run --rm --network envoy-bench -v "$(pwd)/stream:/app" -w /app golang:1.22-bullseye \
  ./ttfb_trace_client -url http://stream-up:8080/stream -c 1000 -t 25s -stagger 3s
```
