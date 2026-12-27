module drive/commands

go 1.26.0

replace github.com/evencewang/teslamate-ios/Mobile => ../Mobile

require (
	github.com/coreos/go-oidc/v3 v3.22.0
	github.com/evencewang/teslamate-ios/Mobile v0.0.0
	github.com/go-jose/go-jose/v4 v4.1.8
	github.com/teslamotors/vehicle-command v0.4.1
	google.golang.org/protobuf v1.34.2
)

require (
	github.com/cronokirby/saferith v0.33.0 // indirect
	github.com/golang-jwt/jwt/v5 v5.2.2 // indirect
	golang.org/x/oauth2 v0.36.0 // indirect
)
