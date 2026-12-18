// ttfb_trace_client.go — diagnostic client that decomposes TTFB into phases.
//
// Same workload as stream_client.go, but uses net/http/httptrace to record:
//   dns_ms     : DNS lookup time
//   connect_ms : TCP handshake time
//   got_conn_ms: from reqStart until a connection is available (queueing here
//                means the transport/OS accept path is the bottleneck)
//   wrote_ms   : until request bytes were written
//   ttfb_ms    : from reqStart to first response byte (as the main client)
//   net_ttfb_ms: from WroteRequest to first response byte (server-side time,
//                excluding all client-side connection setup)
//
// Also supports -stagger to spread request starts over a window, testing the
// "connection storm" hypothesis directly.
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"net/http/httptrace"
	"os"
	"sort"
	"sync"
	"time"
)

type rec struct {
	DNS, Connect, GotConn, Wrote, TTFB, NetTTFB float64
	Tokens                                       int
}

type stats struct {
	Avg, P50, P90, P99 float64
}

func summarize(v []float64) stats {
	if len(v) == 0 {
		return stats{}
	}
	sort.Float64s(v)
	var s float64
	for _, x := range v {
		s += x
	}
	pick := func(p float64) float64 { return v[int(float64(len(v)-1)*p)] }
	return stats{Avg: s / float64(len(v)), P50: pick(0.50), P90: pick(0.90), P99: pick(0.99)}
}

func main() {
	url := flag.String("url", "http://127.0.0.1:10000/stream", "stream URL")
	conc := flag.Int("c", 1000, "concurrency")
	dur := flag.Duration("t", 20*time.Second, "test duration")
	stagger := flag.Duration("stagger", 0, "spread initial request starts over this window")
	out := flag.String("out", "", "output JSON")
	flag.Parse()

	client := &http.Client{Transport: &http.Transport{
		MaxIdleConnsPerHost: *conc + 10,
		MaxConnsPerHost:     0,
	}}

	stop := time.Now().Add(*dur)
	var wg sync.WaitGroup
	var mu sync.Mutex
	recs := make([]rec, 0, *conc*3)

	for w := 0; w < *conc; w++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			if *stagger > 0 {
				time.Sleep(time.Duration(float64(*stagger) * float64(idx) / float64(*conc)))
			}
			for time.Now().Before(stop) {
				reqStart := time.Now()
				var t0, dnsStart, connectStart time.Time
				var dns, connect, gotConn, wrote, firstByte time.Time
				trace := &httptrace.ClientTrace{
					DNSStart:      func(httptrace.DNSStartInfo) { dnsStart = time.Now() },
					DNSDone:       func(httptrace.DNSDoneInfo) { dns = time.Now() },
					ConnectStart:  func(_, _ string) { connectStart = time.Now() },
					ConnectDone:   func(_, _ string, _ error) { connect = time.Now() },
					GotConn:       func(httptrace.GotConnInfo) { gotConn = time.Now() },
					WroteRequest:  func(httptrace.WroteRequestInfo) { wrote = time.Now() },
					GotFirstResponseByte: func() { firstByte = time.Now() },
				}
				req, _ := http.NewRequest("GET", *url, nil)
				req = req.WithContext(httptrace.WithClientTrace(req.Context(), trace))
				t0 = reqStart
				resp, err := client.Do(req)
				if err != nil {
					time.Sleep(100 * time.Millisecond)
					continue
				}
				tokens := 0
				reader := bufio.NewReader(resp.Body)
				for {
					line, e := reader.ReadString('\n')
					if len(line) >= 5 && line[:5] == "token" {
						tokens++
					}
					if e != nil {
						break
					}
				}
				resp.Body.Close()
				ms := func(a, b time.Time) float64 {
					if a.IsZero() || b.IsZero() || b.Before(a) {
						return 0
					}
					return float64(b.Sub(a).Microseconds()) / 1000.0
				}
				mu.Lock()
				recs = append(recs, rec{
					DNS:     ms(dnsStart, dns),
					Connect: ms(connectStart, connect),
					GotConn: ms(t0, gotConn),
					Wrote:   ms(t0, wrote),
					TTFB:    ms(t0, firstByte),
					NetTTFB: ms(wrote, firstByte),
					Tokens:  tokens,
				})
				mu.Unlock()
			}
		}(w)
	}
	wg.Wait()

	dns := []float64{}
	conn := []float64{}
	got := []float64{}
	wrote := []float64{}
	ttfb := []float64{}
	netttfb := []float64{}
	for _, r := range recs {
		dns = append(dns, r.DNS)
		conn = append(conn, r.Connect)
		got = append(got, r.GotConn)
		wrote = append(wrote, r.Wrote)
		ttfb = append(ttfb, r.TTFB)
		netttfb = append(netttfb, r.NetTTFB)
	}
	S := func(s stats) map[string]float64 {
		return map[string]float64{"avg": s.Avg, "p50": s.P50, "p90": s.P90, "p99": s.P99}
	}
	result := map[string]interface{}{
		"url": *url, "concurrency": *conc, "stagger_ms": float64(stagger.Microseconds()) / 1000.0,
		"n": len(recs),
		"dns_ms": S(summarize(dns)), "connect_ms": S(summarize(conn)),
		"got_conn_ms": S(summarize(got)), "wrote_ms": S(summarize(wrote)),
		"ttfb_ms": S(summarize(ttfb)), "net_ttfb_ms": S(summarize(netttfb)),
	}
	data, _ := json.MarshalIndent(result, "", "  ")
	if *out != "" {
		os.WriteFile(*out, data, 0644)
	}
	fmt.Println(string(data))
}
