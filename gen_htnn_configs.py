#!/usr/bin/env python3
"""Generate Envoy 1.32 configs for the HTNN filter-manager benchmark.

Groups:
  htnn-bare.yaml        : no golang filter at all (baseline)
  htnn-pt-N.yaml        : N independent native golang filters (plugin_name 'pt')
  htnn-fm-N.yaml        : ONE golang filter 'fm' dispatching N noop plugins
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
                address: upstream
                port_value: 80
"""


def write(name, body):
    (BASE / name).write_text(HEADER + body + FOOTER, encoding="utf-8")
    print("wrote", name)


def pt_block(n):
    return "".join(PT_FILTER.format(so=SO) for _ in range(n))


def fm_block(n):
    s = FM_FILTER_HEAD.format(so=SO)
    for i in range(1, n + 1):
        s += f"                  - name: noop{i}\n"
    return s


write("htnn-bare.yaml", "")
for n in [1, 5, 10]:
    write(f"htnn-pt-{n}.yaml", pt_block(n))
    write(f"htnn-fm-{n}.yaml", fm_block(n))
