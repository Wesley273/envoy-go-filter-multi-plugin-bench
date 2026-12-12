// Custom HTNN shared library for benchmark.
//
// Registers:
//   - "fm":   HTNN filter manager (the responsibility-chain dispatcher)
//   - "noop1".."noop10": ten pass-through plugins that do nothing.
//
// This lets us compare, under the SAME Envoy 1.32 and the SAME .so:
//   A) N independent golang filters, each running one noop plugin
//      (configured as N `fm` filters each with 1 plugin in its plugin list)
//   B) ONE `fm` filter dispatching N noop plugins internally
// The plugin logic is identical (pass-through); the only variable is the
// number of Go filter instances / cgo boundary crossings.

package main

import (
	"fmt"

	"github.com/envoyproxy/envoy/contrib/golang/filters/http/source/go/pkg/http"
	"google.golang.org/protobuf/types/known/emptypb"

	"mosn.io/htnn/api/pkg/filtermanager"
	fmapi "mosn.io/htnn/api/pkg/filtermanager/api"
	"mosn.io/htnn/api/pkg/plugins"
)

// noopFilter does nothing in every phase — pure framework overhead.
type noopFilter struct {
	fmapi.PassThroughFilter
}

type noopFactory struct{}

func (f *noopFactory) Factory() fmapi.FilterFactory {
	return func(config interface{}, cb fmapi.FilterCallbackHandler) fmapi.Filter {
		return &noopFilter{}
	}
}

// noopPlugin implements plugins.Plugin. Config uses the demo protobuf config
// type so it satisfies PluginConfig (ProtoReflect + Validate) with an empty config.
type noopPlugin struct {
	plugins.PluginMethodDefaultImpl
}

func (p *noopPlugin) Factory() fmapi.FilterFactory {
	return (&noopFactory{}).Factory()
}

func (p *noopPlugin) Config() fmapi.PluginConfig {
	return &noopPluginConfig{}
}

// noopPluginConfig satisfies PluginConfig: emptypb.Empty provides ProtoReflect,
// and we add a no-op Validate.
type noopPluginConfig struct {
	emptypb.Empty
}

func (c *noopPluginConfig) Validate() error { return nil }

func init() {
	// Register ten noop plugins.
	for i := 1; i <= 10; i++ {
		name := fmt.Sprintf("noop%d", i)
		plugins.RegisterPlugin(name, &noopPlugin{})
	}

	// Register the HTNN filter manager under plugin name "fm".
	http.RegisterHttpFilterFactoryAndConfigParser(
		"fm",
		filtermanager.FilterManagerFactory,
		&filtermanager.FilterManagerConfigParser{},
	)

	// Register a native pass-through golang filter under plugin name "pt".
	// This is the SAME kind of filter used in the earlier multi-filter benchmark,
	// so we can compare "N native filters" vs "1 fm dispatching N plugins"
	// inside the SAME .so and SAME Envoy process.
	http.RegisterHttpFilterFactoryAndConfigParser(
		"pt",
		http.PassThroughFactory,
		http.NullParser,
	)
}

func main() {}
