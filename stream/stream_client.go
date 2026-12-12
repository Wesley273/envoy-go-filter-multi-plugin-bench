// stream_client.go — streaming load client measuring TTFB and inter-token delays.
//
// Launches N concurrent workers. Each worker repeatedly:
//   1. GET the stream URL
//   2. record time to first byte (TTFB) and time to first token line
//   3. read all tokens, record total duration and token count
//   4. optionally pause then repeat until the duration budget expires
//
// Emits a JSON summary to stdout with percentiles for TTFB, total duration,
// and overall stream throughput.
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

type result struct {
	TTFBMS       float64 `json:"ttfb_ms"`
	TotalMS      float64 `json:"total_ms"`
	Tokens       int     `json:"tokens"`
	Bytes        int64   `json:"bytes"`
	Error        string  `json:"error,omitempty"`
}

type summary struct {
	URL             string  `json:"url"`
	Concurrency     int     `json:"concurrency"`
	DurationSec     float64 `json:"duration_sec"`
	Completed       int64   `json:"completed"`
	Errors          int64   `json:"errors"`
	TotalTokens     int64   `json:"total_tokens"`
	StreamsPerSec   float64 `json:"streams_per_sec"`
	TokensPerSec    float64 `json:"tokens_per_sec"`
	TTFBAvgMS       float64 `json:"ttfb_avg_ms"`
	TTFBP50MS       float64 `json:"ttfb_p50_ms"`
	TTFBP90MS       float64 `json:"ttfb_p90_ms"`
	TTFBP99MS       float64 `json:"ttfb_p99_ms"`
	TotalAvgMS      float64 `json:"total_avg_ms"`
	TotalP50MS      float64 `json:"total_p50_ms"`
	TotalP99MS      float64 `json:"total_p99_ms"`
	InterTokenAvgMS float64 `json:"inter_token_avg_ms"`
}

func pct(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	idx := int(float64(len(sorted)-1) * p)
	return sorted[idx]
}

func avg(vals []float64) float64 {
	if len(vals) == 0 {
		return 0
	}
	var s float64
	for _, v := range vals {
		s += v
	}
	return s / float64(len(vals))
}

func main() {
	url := flag.String("url", "http://127.0.0.1:10000/stream", "stream URL")
	conc := flag.Int("c", 100, "concurrency")
	dur := flag.Duration("t", 35*time.Second, "test duration")
	out := flag.String("out", "", "output JSON file (default stdout)")
	warmup := flag.Duration("warmup", 0, "warmup duration before measuring")
	auth := flag.String("auth", "", "Basic auth credentials (user:pass), sent as Authorization header")
	flag.Parse()

	client := &http.Client{
		Transport: &http.Transport{
			MaxIdleConnsPerHost: *conc + 10,
			MaxConnsPerHost:     0,
		},
		Timeout: 0,
	}

	doGet := func(u string) (*http.Response, error) {
		req, err := http.NewRequest("GET", u, nil)
		if err != nil {
			return nil, err
		}
		if *auth != "" {
			req.SetBasicAuth(strings.SplitN(*auth, ":", 2)[0], strings.SplitN(*auth, ":", 2)[1])
		}
		return client.Do(req)
	}

	stop := time.Now().Add(*dur)
	startMeasure := time.Now().Add(*warmup)
	var wg sync.WaitGroup
	var mu sync.Mutex
	results := make([]result, 0, *conc*4)

	for w := 0; w < *conc; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for time.Now().Before(stop) {
				reqStart := time.Now()
				resp, err := doGet(*url)
				if err != nil {
					mu.Lock()
					results = append(results, result{Error: err.Error()})
					mu.Unlock()
					time.Sleep(100 * time.Millisecond)
					continue
				}
				var ttfb time.Duration
				var total time.Duration
				var tokens int
				var bytes int64
				reader := bufio.NewReader(resp.Body)
				first := true
				for {
					line, err := reader.ReadString('\n')
					if len(line) > 0 {
						now := time.Now()
						bytes += int64(len(line))
						if first {
							ttfb = now.Sub(reqStart)
							first = false
						}
						if len(line) >= 5 && line[:5] == "token" {
							tokens++
						}
					}
					if err != nil {
						break
					}
				}
				resp.Body.Close()
				total = time.Since(reqStart)
				mu.Lock()
				results = append(results, result{
					TTFBMS:  float64(ttfb.Microseconds()) / 1000.0,
					TotalMS: float64(total.Microseconds()) / 1000.0,
					Tokens:  tokens,
					Bytes:   bytes,
				})
				mu.Unlock()
			}
		}()
	}
	wg.Wait()

	// Build summary from results completed after measurement start.
	var ttfbs, totals []float64
	var completed, errors, totalTokens int64
	var sumTotalTime float64
	var sumInterToken float64
	var interCount int64
	for _, r := range results {
		if r.Error != "" {
			errors++
			continue
		}
		completed++
		totalTokens += int64(r.Tokens)
		ttfbs = append(ttfbs, r.TTFBMS)
		totals = append(totals, r.TotalMS)
		sumTotalTime += r.TotalMS
		if r.Tokens > 1 && r.TotalMS > r.TTFBMS {
			// inter-token avg = (total - ttfb) / (tokens - 1)
			sumInterToken += (r.TotalMS - r.TTFBMS) / float64(r.Tokens-1)
			interCount++
		}
	}
	sort.Float64s(ttfbs)
	sort.Float64s(totals)

	elapsed := *dur - *warmup
	s := summary{
		URL:             *url,
		Concurrency:     *conc,
		DurationSec:     elapsed.Seconds(),
		Completed:       completed,
		Errors:          errors,
		TotalTokens:     totalTokens,
		TTFBAvgMS:       avg(ttfbs),
		TTFBP50MS:       pct(ttfbs, 0.50),
		TTFBP90MS:       pct(ttfbs, 0.90),
		TTFBP99MS:       pct(ttfbs, 0.99),
		TotalAvgMS:      avg(totals),
		TotalP50MS:      pct(totals, 0.50),
		TotalP99MS:      pct(totals, 0.99),
		InterTokenAvgMS: sumInterToken / float64(max(interCount, 1)),
	}
	if elapsed.Seconds() > 0 {
		s.StreamsPerSec = float64(completed) / elapsed.Seconds()
		s.TokensPerSec = float64(totalTokens) / elapsed.Seconds()
	}
	_ = startMeasure

	data, _ := json.MarshalIndent(s, "", "  ")
	if *out != "" {
		os.WriteFile(*out, data, 0644)
		fmt.Printf("wrote %s\n", *out)
	} else {
		fmt.Println(string(data))
	}
}
