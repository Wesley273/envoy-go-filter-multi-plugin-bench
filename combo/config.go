package main

import (
	"fmt"

	"github.com/envoyproxy/envoy/contrib/golang/filters/http/source/go/pkg/api"
	"github.com/envoyproxy/envoy/contrib/golang/filters/http/source/go/pkg/http"
	"google.golang.org/protobuf/types/known/anypb"

	xds "github.com/cncf/xds/go/xds/type/v3"
)

// A single .so that registers BOTH plugin groups, used as the control group:
// same plugin count and logic as the split (.so-per-group) setup, but one library_id.
func init() {
	for i := 1; i <= 10; i++ {
		http.RegisterHttpFilterConfigFactory(fmt.Sprintf("passthrough%d", i), http.PassThroughFactory)
		http.RegisterHttpFilterConfigFactory(fmt.Sprintf("basic-auth%d", i), authConfigFactory)
	}
	http.RegisterHttpFilterConfigParser(&parser{})
}

type config struct {
	username string
	password string
}

type parser struct{}

func (p *parser) Parse(any *anypb.Any) (interface{}, error) {
	configStruct := &xds.TypedStruct{}
	if err := any.UnmarshalTo(configStruct); err != nil {
		return nil, err
	}
	v := configStruct.Value
	conf := &config{}
	if username, ok := v.AsMap()["username"].(string); ok {
		conf.username = username
	}
	if password, ok := v.AsMap()["password"].(string); ok {
		conf.password = password
	}
	return conf, nil
}

func (p *parser) Merge(parent interface{}, child interface{}) interface{} {
	panic("TODO")
}

func authConfigFactory(c interface{}) api.StreamFilterFactory {
	conf, ok := c.(*config)
	if !ok {
		panic("unexpected config type")
	}
	return func(callbacks api.FilterCallbackHandler) api.StreamFilter {
		return &authFilter{callbacks: callbacks, config: conf}
	}
}

func main() {}
