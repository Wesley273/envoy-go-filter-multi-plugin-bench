// Custom HTNN shared library for benchmark.
//
// IMPORTANT BACKGROUND
// HTNN's filtermanager decides which phases to run via reflection: a phase is
// skipped when NO plugin in the chain actually overrides that method. A plugin
// that merely embeds api.PassThroughFilter (the earlier "noop" setup) overrides
// nothing, so ALL its phases are skipped -- it never spawns a goroutine and
// never does a cross-thread callback. See HTNN's own TestSkipMethodWhenThereAre-
// MultiFilters: canSkipDecodeData == true for a PassThroughFilter embedder.
//
// To measure the real cost of "goroutine + cross-thread callback per phase",
// the plugin must EXPLICITLY override the phase methods. This .so therefore
// registers five families (1..10 each), all in the SAME Go runtime / .so:
//
//   noopN       embeds PassThroughFilter only, overrides NOTHING.
//               -> all phases skipped (the earlier fm-N baseline).
//   bnoopN      explicitly overrides every phase with an empty body, but does
//               NOT declare NonBlockingPhases.
//               -> every phase = goroutine + cross-thread callback. This is
//                  the behaviour commonly assumed for "noop" plugins.
//   nbnoopN     same explicit empty overrides, but declares ALL phases as
//               non-blocking -> phases run synchronously on the Envoy worker.
//   bmatchN     explicitly overrides DecodeHeaders with real work (path +
//               header matching), NO NonBlockingPhases -> async with work.
//   matchN      same real work, declares ALL phases non-blocking -> sync work.
//
// The bnoop/nbnoop and bmatch/match pairs give a clean 2x2 factorial:
// work (none vs real) x execution (async goroutine vs sync worker).
//
// Also registered: "fm" (HTNN filter manager) and "pt" (native Envoy Golang
// pass-through filter, the near-zero-overhead reference).

package main

import (
	"fmt"
	"strings"
	"sync/atomic"

	"github.com/envoyproxy/envoy/contrib/golang/filters/http/source/go/pkg/http"
	"google.golang.org/protobuf/types/known/emptypb"

	"mosn.io/htnn/api/pkg/filtermanager"
	fmapi "mosn.io/htnn/api/pkg/filtermanager/api"
	"mosn.io/htnn/api/pkg/plugins"
)

// --- filters -------------------------------------------------------------

// skipFilter overrides nothing: HTNN skips every phase for it.
type skipFilter struct {
	fmapi.PassThroughFilter
}

// fullFilter explicitly overrides all request/response phases so HTNN can
// neither skip them nor take the sync shortcut unless the plugin declares it.
type fullFilter struct {
	fmapi.PassThroughFilter
	work bool
}

// matchSink keeps the compiler from eliding the matching work.
var matchSink uint64

func doMatch(headers fmapi.RequestHeaderMap) {
	hits := 0
	if p, ok := headers.Get(":path"); ok {
		if strings.HasPrefix(p, "/stream") || strings.HasPrefix(p, "/api") {
			hits++
		}
		if strings.Contains(p, "bench") {
			hits++
		}
	}
	if v, ok := headers.Get("user-agent"); ok {
		if strings.Contains(v, "fortio") || strings.Contains(v, "Go-http-client") {
			hits++
		}
	}
	if v, ok := headers.Get("x-request-id"); ok && v != "" {
		hits++
	}
	if v, ok := headers.Get("authorization"); ok && v != "" {
		hits++
	}
	if hits != 0 {
		atomic.AddUint64(&matchSink, uint64(hits))
	}
}

func (f *fullFilter) DecodeHeaders(headers fmapi.RequestHeaderMap, endStream bool) fmapi.ResultAction {
	if f.work {
		doMatch(headers)
	}
	return fmapi.Continue
}

func (f *fullFilter) DecodeData(data fmapi.BufferInstance, endStream bool) fmapi.ResultAction {
	return fmapi.Continue
}

func (f *fullFilter) DecodeTrailers(trailers fmapi.RequestTrailerMap) fmapi.ResultAction {
	return fmapi.Continue
}

func (f *fullFilter) EncodeHeaders(headers fmapi.ResponseHeaderMap, endStream bool) fmapi.ResultAction {
	return fmapi.Continue
}

func (f *fullFilter) EncodeData(data fmapi.BufferInstance, endStream bool) fmapi.ResultAction {
	return fmapi.Continue
}

func (f *fullFilter) EncodeTrailers(trailers fmapi.ResponseTrailerMap) fmapi.ResultAction {
	return fmapi.Continue
}

func (f *fullFilter) OnLog(reqHeaders fmapi.RequestHeaderMap, reqTrailers fmapi.RequestTrailerMap,
	respHeaders fmapi.ResponseHeaderMap, respTrailers fmapi.ResponseTrailerMap) {
}

// --- factories -----------------------------------------------------------

type filterFactory struct {
	mode int // 0=skip, 1=explicit empty, 2=explicit work
}

func (f *filterFactory) Factory() fmapi.FilterFactory {
	return func(config interface{}, cb fmapi.FilterCallbackHandler) fmapi.Filter {
		switch f.mode {
		case 0:
			return &skipFilter{}
		case 2:
			return &fullFilter{work: true}
		default:
			return &fullFilter{work: false}
		}
	}
}

// --- plugins -------------------------------------------------------------

type benchPlugin struct {
	plugins.PluginMethodDefaultImpl
	phases fmapi.Phase
	mode   int
}

func (p *benchPlugin) Factory() fmapi.FilterFactory {
	return (&filterFactory{mode: p.mode}).Factory()
}

func (p *benchPlugin) Config() fmapi.PluginConfig { return &noopPluginConfig{} }

func (p *benchPlugin) NonBlockingPhases() fmapi.Phase { return p.phases }

type noopPluginConfig struct {
	emptypb.Empty
}

func (c *noopPluginConfig) Validate() error { return nil }

func init() {
	for i := 1; i <= 10; i++ {
		// Old baseline: phases skipped entirely by HTNN.
		plugins.RegisterPlugin(fmt.Sprintf("noop%d", i), &benchPlugin{
			phases: 0, mode: 0,
		})
		// Async explicit-empty: goroutine + cross-thread callback per phase.
		plugins.RegisterPlugin(fmt.Sprintf("bnoop%d", i), &benchPlugin{
			phases: 0, mode: 1,
		})
		// Sync explicit-empty: same overrides, no goroutine.
		plugins.RegisterPlugin(fmt.Sprintf("nbnoop%d", i), &benchPlugin{
			phases: fmapi.AllPhases, mode: 1,
		})
		// Async real work.
		plugins.RegisterPlugin(fmt.Sprintf("bmatch%d", i), &benchPlugin{
			phases: 0, mode: 2,
		})
		// Sync real work.
		plugins.RegisterPlugin(fmt.Sprintf("match%d", i), &benchPlugin{
			phases: fmapi.AllPhases, mode: 2,
		})
	}

	http.RegisterHttpFilterFactoryAndConfigParser(
		"fm",
		filtermanager.FilterManagerFactory,
		&filtermanager.FilterManagerConfigParser{},
	)
	http.RegisterHttpFilterFactoryAndConfigParser(
		"pt",
		http.PassThroughFactory,
		http.NullParser,
	)
}

func main() {}
