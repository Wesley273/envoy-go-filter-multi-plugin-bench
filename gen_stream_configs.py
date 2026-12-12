#!/usr/bin/env python3
"""Generate Envoy configs for the STREAMING benchmark.

Upstream = stream-up:8080 (emits one token / 30ms, 1000 tokens).
All configs route prefix "/" so /stream works.

Groups (Envoy 1.26.1, existing .so files):
  stream-bare.yaml          : no golang filter
  stream-pt-N.yaml          : N independent passthrough filters (filter.so, 1 so)
  stream-ba-N.yaml          : N independent basic-auth filters (basic-auth.so)
  stream-split-N.yaml       : N passthrough + N basic-auth across 2 .so
  stream-merged-N.yaml      : N passthrough + N basic-auth in combo.so (1 so)
"""
from pathlib import Path

BASE = Path(__file__).resolve().parent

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
                address: stream-up
                port_value: 8080
"""

PT = """          - name: envoy.filters.http.golang
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.golang.v3alpha.Config
              library_id: multi
              library_path: /etc/envoy/filter.so
              plugin_name: passthrough{i}
"""
BA = """          - name: envoy.filters.http.golang
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.golang.v3alpha.Config
              library_id: basic
              library_path: /etc/envoy/basic-auth/basic-auth.so
              plugin_name: basic-auth{i}
              plugin_config:
                "@type": type.googleapis.com/xds.type.v3.TypedStruct
                value:
                  username: "fooname"
                  password: "validpassword"
"""
PT_C = """          - name: envoy.filters.http.golang
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.golang.v3alpha.Config
              library_id: combo
              library_path: /etc/envoy/combo/combo.so
              plugin_name: passthrough{i}
              plugin_config:
                "@type": type.googleapis.com/xds.type.v3.TypedStruct
                value:
                  username: "fooname"
                  password: "validpassword"
"""
BA_C = """          - name: envoy.filters.http.golang
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.golang.v3alpha.Config
              library_id: combo
              library_path: /etc/envoy/combo/combo.so
              plugin_name: basic-auth{i}
              plugin_config:
                "@type": type.googleapis.com/xds.type.v3.TypedStruct
                value:
                  username: "fooname"
                  password: "validpassword"
"""


def write(name, body):
    (BASE / name).write_text(HEADER + body + FOOTER, encoding="utf-8")
    print("wrote", name)


write("stream-bare.yaml", "")
for n in [1, 5, 10]:
    write(f"stream-pt-{n}.yaml", "".join(PT.format(i=i) for i in range(1, n + 1)))
for n in [1, 5, 10]:
    write(f"stream-ba-{n}.yaml", "".join(BA.format(i=i) for i in range(1, n + 1)))
for n in [1, 5]:
    # split: n pt (1 so) + n ba (1 so)
    body = "".join(PT.format(i=i) for i in range(1, n + 1))
    body += "".join(BA.format(i=i) for i in range(1, n + 1))
    write(f"stream-split-{n}.yaml", body)
    # merged: n pt + n ba in single combo.so
    body = "".join(PT_C.format(i=i) for i in range(1, n + 1))
    body += "".join(BA_C.format(i=i) for i in range(1, n + 1))
    write(f"stream-merged-{n}.yaml", body)
