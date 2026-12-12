package main

import (
	"fmt"

	"github.com/envoyproxy/envoy/contrib/golang/filters/http/source/go/pkg/http"
)

func init() {
	for i := 1; i <= 10; i++ {
		http.RegisterHttpFilterConfigFactory(fmt.Sprintf("passthrough%d", i), http.PassThroughFactory)
	}
}

func main() {}
