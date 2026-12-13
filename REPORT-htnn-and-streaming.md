# HTNN filter manager 收益 & 流式场景开销实测报告

> **⚠️ 实验 1 的结论已被后续实测修正**：本文原先把 `fm-N` 慢于 `pt-N` 归因于「noop 插件未声明 `NonBlockingPhases()`，每插件每阶段起 goroutine」。后续验证发现，仅嵌入 `PassThroughFilter`、未覆写任何方法的插件，其阶段会被 HTNN 反射机制**整体跳过**，根本没有 goroutine；且异步路径是「每阶段一个 goroutine」，不是「每插件一个」。正确配置（显式覆写阶段 + 声明 `NonBlockingPhases`）下，N=10 时 fm 反而比 pt 快约 78%。详见 [REPORT-htnn-nonblocking-factors.md](REPORT-htnn-nonblocking-factors.md)。本文实验 2/3 的流式数据仍然有效。

本报告包含三组新增实验：

1. **HTNN filter manager 收益**：N 个独立 Go filter vs 1 个 filter manager 内部派发 N 个插件
2. **流式场景下 单 .so vs 双 .so**：同并发、30ms/token × 1000 token 长流下的 CPU / 首 token 差异
3. **流式场景下不同插件数的 CPU 开销**：N=0/1/5/10 插件的边际开销

> 所有实验在 Windows + Docker Desktop（Linux 引擎，2 CPU / 4GB 约束）上完成。绝对数字受 Docker Desktop 虚机影响，重点看**同一环境下的相对差异与趋势**。

---

## 实验 1：HTNN filter manager 收益

### 方法设计（控制变量）

为回答"用 filter manager 把插件收敛到统一 filter 里有没有收益"，需要保证**插件逻辑完全相同、唯一变量是 filter 实例数**。做法：

- 编译一个自定义 `.so`（`htnn-bench.so`，基于 HTNN api + Envoy 1.32 SDK），同时注册：
  - `pt`：原生 golang pass-through filter（早前基准用的那种）
  - `fm`：HTNN filter manager
  - `noop1..noop10`：10 个继承 `PassThroughFilter`、什么都不做的插件
- 三组配置在**同一 Envoy 1.32、同一 .so** 下运行：
  - **pt-N**：N 个独立 `envoy.filters.http.golang`（plugin `pt`）—— 模拟"在 chain 里堆 N 个 filter"
  - **fm-N**：1 个 filter（plugin `fm`），内部 `plugins` 数组含 N 个 noop —— HTNN 责任链收敛
  - **bare**：无 golang filter

> 注意：HTNN 只支持 Envoy ≥1.29（build tag `envoy1.29`/默认 1.32），本组使用 `envoy:contrib-v1.32.0`。noop 插件未声明 `NonBlockingPhases`，因此每个插件每阶段都会起 goroutine + 跨线程回调，这是 HTNN 的默认（非优化）路径。

### 结果（50 并发，稳定组；单位 QPS / 平均 RT）

| 插件数 N | bare | pt-N（N 个独立 filter） | fm-N（1 个 fm 派发 N） | fm vs pt |
|---:|---:|---:|---:|---:|
| 1 | — | 39567 / 1.263ms | 32723 / 1.528ms | **-17%** |
| 5 | — | 27955 / 1.788ms | 23734 / 2.106ms | **-15%** |
| 10 | — | 20916 / 2.390ms | ~18000 / ~2.8ms* | ~-14% |

\* fm-10 在该环境下不稳定，多次出现段错误（见下），数字取成功运行的一次，仅供参考。

### 关键发现

1. **在这个"空插件"基准里，HTNN filter manager 并没有比堆 N 个原生 filter 更快，反而慢约 15%。** 原因是：
   - noop 插件没声明 `NonBlockingPhases()`，HTNN 默认每个插件每阶段都起 goroutine，完成后再 `post` 回 Envoy worker 线程，这部分开销远超原生 pass-through filter 的近乎零成本；
   - filter manager 自身还有 `sync.Pool` 取对象、反射检查方法是否覆写、header Go 侧缓存等固定成本。
2. **HTNN 的收益不在"空插件跑分"，而在两点**：
   - **架构收益**：把 N 个插件收进 1 个 filter，只跨一次 cgo 边界；真实业务里插件有逻辑时，N 个独立 filter 的边际 cgo 成本会被放大，而 fm 内部是 Go 函数调用。
   - **可控优化**：给插件声明 `NonBlockingPhases()`（如 EncodeHeaders/EncodeData）后，这些阶段直接在 worker 线程同步执行、不起 goroutine，能把上面的 15% 差距抹平甚至反超。本次使用的 noop 插件故意走了默认路径，因此没体现该优化。
3. **稳定性坑（重要）**：fm 场景在 Envoy 1.32 下反复出现 `SIGSEGV in envoyGoFilterHttpFinalize → runtime.sigfwd`，10 插件时约 2/3 概率在预热阶段崩溃。这是 Golang filter 的 cgo 对象生命周期 + GC finalize 与 worker 线程交互的已知问题（contrib 仍为 WIP）。pt（原生 pass-through）场景未复现。

**结论修正**：此前"插件多时应合并到单 filter"的建议，从**架构和稳定性**上依然成立（避免 cgo 边界重复、避免多 .so），但**不能简单认为"合并=更快"**——是否更快取决于插件是否声明 NonBlockingPhases、逻辑是否重。空插件场景下 HTNN 默认路径反而略慢。

### 相关文件
- so 源码：`htnn-so/main.go`（注册 fm + noop1..10 + 原生 pt）
- 配置生成：`gen_htnn_configs.py`
- 原始结果：`results-htnn/`、`results-htnn2/`、`results-htnn-c50/`、`results-htnn-fm10-retry/`

---

## 流式场景方法论

- **上游**：Go HTTP server，每 30ms flush 一个 token，共 1000 token（约 30 秒/流）。
- **客户端**：Go 并发客户端，测 TTFB（首 token 延迟）、总时长、token 数、token 间隔。
- **CPU**：压测期间每秒对 Envoy 容器 `docker stats` 采样。
- 所有测试 Envoy `--cpus=2 --memory=4g --concurrency 2`，上游独立容器。

---

## 实验2：流式场景下 单.so vs 双.so

配置构成（并发 1000，40 秒，每流 1000 token）：
- **merged-N**：N passthrough + N basic-auth 全在 1 个 combo.so
- **split-N**：N passthrough（filter.so）+ N basic-auth（basic-auth.so），2 个 .so

| 场景 | 插件构成 | .so 数 | CPU avg（3 次） | TTFB P50 | token 间隔 |
|---|---|---:|---:|---:|---:|
| merged-1 | 1pt+1ba | 1 | 41.3% | 34.1ms | 32.8ms |
| split-1 | 同上 | 2 | 46.8% | 24.3ms | 32.7ms |
| merged-5 | 5pt+5ba | 1 | 58.9%（58.6/55.7/59.1） | 23-30ms | 32.7ms |
| split-5 | 同上 | 2 | 63.1%（61.1/58.7/66.0） | 22-40ms | 32.7ms |

**结论**：
- 双 .so 的 CPU 开销稳定比单 .so 高约 **4-5 个百分点**（1 插件 +5.5pp，5 插件 +4.2pp），与之前非流式实验（吞吐 -5%）一致。
- 原因：两套 Go runtime / 调度器 / GC，每请求多一层 cgo 往返与跨线程回调，header 缓存无法跨 .so 共享。
- **token 间隔恒为 32.7-32.8ms**（≈上游 30ms + 网络/缓冲），与 .so 数量无关——说明 filter 开销集中在**首字节和 CPU**，不改变流式 token 的节奏。
- TTFB P50 波动较大（长尾），单次不可靠；CPU 是更稳定的对比指标。

---

## 实验3：流式场景下不同插件数的 CPU 开销

并发 1000，40 秒，每流 1000 token。CPU avg（2 次取稳定值）：

| 插件数 | passthrough CPU avg | basic-auth CPU avg |
|---:|---:|---:|
| 0（bare） | 33.4% | 33.4% |
| 1 | 40.0% / 38.6% | 40.1% |
| 5 | 50.7% | 45.7% |
| 10 | 58.1% / 58.0% | 57.3% |

并发 100 组（CPU 较低，因上游成为瓶颈）：

| 插件数 | bare | pt1 | pt5 | pt10 |
|---:|---:|---:|---:|---:|
| CPU avg | 5.6% | 8.0% | 9.4% | 10.6% |

**结论**：
- 流式长连接下，CPU 随插件数近似线性增长：并发 1000 时 bare 33% → 10 个 pt 58%（每插件约 +2.5pp），basic-auth 类似。
- 并发 100 时 CPU 只有 5-11%，瓶颈在上游（30 秒/流），Envoy 大部分时间在等待——**说明流式场景的 filter 开销只有在高并发下才显著**。
- **首 token 延迟**：并发 1000 时 TTFB P50 从 bare 11.5ms 升至 pt10 47.4ms（插件多时首 token 明显变慢）；但 token 间隔始终 32.7-32.8ms 不变。

---

## 综合结论

1. **流式 token 节奏不受 filter 影响**：无论插件数、单/双 .so、HTNN 与否，token 间隔恒为 ~32.8ms（上游 30ms + 开销）。filter 只影响**首 token 延迟（TTFB）**和 **CPU**，不影响持续输出节奏。
2. **CPU 是流式场景最可靠的开销指标**：随插件数线性增长；双 .so 比单 .so 稳定高 4-5pp。
3. **高并发才放大差异**：并发 100 时 CPU 仅 5-11%（上游瓶颈），并发 1000 时 33-66%，插件/.so 差异显著。
4. **HTNN filter manager 的收益需要正确配置**：空插件默认路径反而慢 15%，需声明 NonBlockingPhases 才能发挥；其真正价值在架构收敛（1 次 cgo）与插件动态编排，而非空跑性能。且 1.32 下存在偶发 SIGSEGV 稳定性风险。
