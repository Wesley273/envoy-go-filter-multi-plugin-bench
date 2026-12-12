// stream_upstream.go — streaming upstream for Envoy Go filter benchmark.
//
// Responds to GET /stream with chunked transfer encoding:
//   - emits one "token" every --interval (default 30ms)
//   - emits --tokens tokens (default 1000) then ends
//   - flushes after every token so each token arrives independently
// Also serves GET /health for readiness.
package main

import (
	"flag"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"time"
)

func main() {
	port := flag.Int("port", 8080, "listen port")
	interval := flag.Duration("interval", 30*time.Millisecond, "delay between tokens")
	tokens := flag.Int("tokens", 1000, "number of tokens per stream")
	flag.Parse()

	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.Write([]byte("ok"))
	})
	mux.HandleFunc("/stream", func(w http.ResponseWriter, r *http.Request) {
		flusher, ok := w.(http.Flusher)
		if !ok {
			http.Error(w, "streaming unsupported", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("X-Accel-Buffering", "no")
		w.WriteHeader(http.StatusOK)
		flusher.Flush()

		for i := 0; i < *tokens; i++ {
			// token payload: index + padding so each chunk is non-trivial
			fmt.Fprintf(w, "token-%04d %s\n", i, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx")
			flusher.Flush()
			if i < *tokens-1 {
				time.Sleep(*interval)
			}
		}
	})

	// Allow overriding tokens/interval via query for flexibility.
	mux.HandleFunc("/streamcfg", func(w http.ResponseWriter, r *http.Request) {
		flusher, ok := w.(http.Flusher)
		if !ok {
			http.Error(w, "no flusher", 500)
			return
		}
		n := *tokens
		if v := r.URL.Query().Get("tokens"); v != "" {
			if x, err := strconv.Atoi(v); err == nil && x > 0 {
				n = x
			}
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		flusher.Flush()
		for i := 0; i < n; i++ {
			fmt.Fprintf(w, "token-%04d %s\n", i, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx")
			flusher.Flush()
			if i < n-1 {
				time.Sleep(*interval)
			}
		}
	})

	addr := fmt.Sprintf(":%d", *port)
	log.Printf("stream upstream listening on %s, interval=%s, tokens=%d", addr, *interval, *tokens)
	log.Fatal(http.ListenAndServe(addr, mux))
}
