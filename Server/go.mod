module drive

go 1.26.0

replace github.com/evencewang/teslamate-ios/Mobile => ../Mobile

require (
	github.com/coreos/go-oidc/v3 v3.22.0
	github.com/evencewang/teslamate-ios/Mobile v0.0.0
	github.com/go-jose/go-jose/v4 v4.1.8
	github.com/lib/pq v1.12.3
)

require golang.org/x/oauth2 v0.36.0 // indirect
