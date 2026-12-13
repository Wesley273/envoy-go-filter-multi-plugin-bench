#!/usr/bin/env python3
"""Generate Envoy 1.32 configs for the HTNN NonBlockingPhases / real-work experiment.

Every config uses the SAME htnn-bench.so, which registers:
  fm        : HTNN filter manager
  pt        : native Envoy Golang pass-through filter
  noopN     : embeds PassThroughFilter, overrides NOTHING -> all phases skipped
  bnoopN    : explicitly overrides every phase, NO NonBlockingPhases -> async
  nbnoopN   : same explicit overrides, all phases non-blocking -> sync
  bmatchN   : real path+header matching, NO NonBlockingPhases -> async
  matchN    : same real work, all phases non-blocking -> sync

Two config families are produced:
  htnn-nb-*.yaml       short-connection QPS  -> upstream:80 (nginx)
  stream-htnn-*.yaml   streaming             -> stream-up:8080 (token server)

Groups (N in 1,5,10):
  bare          no golang filter
  pt-N          N independent native golang filters (near-zero-overhead reference)
  fm-N          1 fm dispatching N skipped-phase noop plugins (old baseline)
  fmasync-N     1 fm dispatching N explicit-empty ASYNC plugins (goroutine/phase)
  fmnb-N        1 fm dispatching N explicit-empty SYNC plugins
  fmmatchasync-N 1 fm dispatching N real-work ASYNC plugins
  fmmatch-N     1 fm dispatching N real-work SYNC plugins
"""
from pathlib import Path

BASE = Path(__file__).resolve().parent
SO = "/etc/envoy/htnn-bench.so"

HEADER = """static_resources:
  listeners:
  - name: listener_0
    address:
      socket_address:
        address: 0.0.0.0
        port_value: 10000
    filter_chains:
    - filters:
      - name: envoy.filters.network.http_connection_manager
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
          stat_prefix: ingress_http
          http_filters:
"""

PT_FILTER = """          - name: envoy.filters.http.golang
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.golang.v3alpha.Config
              library_id: bench
              library_path: {so}
              plugin_name: pt
"""

FM_FILTER_HEAD = """          - name: envoy.filters.http.golang
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.golang.v3alpha.Config
              library_id: bench
              library_path: {so}
              plugin_name: fm
              plugin_config:
                "@type": type.googleapis.com/xds.type.v3.TypedStruct
                value:
                  plugins:
"""

FOOTER = """          - name: envoy.filters.http.router
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
          route_config:
            name: local_route
            virtual_hosts:
            - name: local_service
              domains: ["*"]
              routes:
              - match:
                  prefix: "/"
                route:
                  cluster: upstream
  clusters:
  - name: upstream
    connect_timeout: 1s
    type: STRICT_DNS
    load_assignment:
      cluster_name: upstream
      endpoints:
      - lb_endpoints:
        - endpoint:
            address:
              socket_address:
                address: {upstream_host}
                port_value: {upstream_port}
"""


def write(name, body, upstream_host, upstream_port):
    (BASE / name).write_text(
        HEADER + body + FOOTER.format(
            upstream_host=upstream_host, upstream_port=upstream_port
        ),
        encoding="utf-8",
    )
    print("wrote", name)


def pt_block(n):
    return "".join(PT_FILTER.format(so=SO) for _ in range(n))


def fm_block(prefix, n):
    s = FM_FILTER_HEAD.format(so=SO)
    for i in range(1, n + 1):
        s += f"                  - name: {prefix}{i}\n"
    return s


for prefix, host, port in [
    ("htnn-nb", "upstream", 80),
    ("stream-htnn", "stream-up", 8080),
]:
    write(f"{prefix}-bare.yaml", "", host, port)
    for n in [1, 5, 10]:
        write(f"{prefix}-pt-{n}.yaml", pt_block(n), host, port)
        write(f"{prefix}-fm-{n}.yaml", fm_block("noop", n), host, port)
        write(f"{prefix}-fmasync-{n}.yaml", fm_block("bnoop", n), host, port)
        write(f"{prefix}-fmnb-{n}.yaml", fm_block("nbnoop", n), host, port)
        write(f"{prefix}-fmmatchasync-{n}.yaml", fm_block("bmatch", n), host, port)
        write(f"{prefix}-fmmatch-{n}.yaml", fm_block("match", n), host, port)
