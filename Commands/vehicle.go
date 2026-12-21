package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/teslamotors/vehicle-command/pkg/connector"
	"github.com/teslamotors/vehicle-command/pkg/protocol"
	universal "github.com/teslamotors/vehicle-command/pkg/protocol/protobuf/universalmessage"
	"github.com/teslamotors/vehicle-command/pkg/vehicle"
	"google.golang.org/protobuf/proto"
)

type commandError struct {
	code       string
	retryAfter int
}

func (e *commandError) Error() string { return e.code }

func responseError(status int, header http.Header) *commandError {
	switch status {
	case 401, 403:
		return &commandError{code: "signIn"}
	case 402:
		return &commandError{code: "billing"}
	case 408:
		return &commandError{code: "unavailable"}
	case 421, 451:
		return &commandError{code: "region"}
	case 422:
		return &commandError{code: "unsupported"}
	case 429:
		return &commandError{code: "rateLimited", retryAfter: retrySeconds(header)}
	}
	if status >= 200 && status < 300 {
		return nil
	}
	if status >= 400 && status < 500 {
		return &commandError{code: "rejected"}
	}
	return &commandError{code: "unavailable"}
}

func retrySeconds(h http.Header) int {
	// Use the server's clock for absolute dates. A missing reset falls back to one rate window.
	date, _ := http.ParseTime(h.Get("Date"))
	for _, name := range []string{"Retry-After", "RateLimit-Reset"} {
		raw := strings.TrimSpace(h.Get(name))
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			at, e := http.ParseTime(raw)
			if e != nil || date.IsZero() {
				continue
			}
			n = at.Unix() - date.Unix()
		} else if name == "RateLimit-Reset" && n >= 1_000_000_000 {
			if date.IsZero() {
				continue
			}
			n -= date.Unix()
		}
		if n > 0 && n <= 31*86400 {
			return int(n)
		}
	}
	return 60
}

type vehicleAction func(*vehicle.Vehicle, context.Context) error

func actionFor(name string, value int) (protocol.Domain, vehicleAction) {
	const info = protocol.DomainInfotainment
	if name == "temperature" && value >= 150 && value <= 280 && value%5 == 0 {
		c := float32(value) / 10
		return info, func(car *vehicle.Vehicle, ctx context.Context) error { return car.ChangeClimateTemp(ctx, c, c) }
	}
	if name == "chargeLimit" && value >= 50 && value <= 100 {
		return info, func(car *vehicle.Vehicle, ctx context.Context) error { return car.ChangeChargeLimit(ctx, int32(value)) }
	}
	if value == 0 {
		switch name {
		case "climateOn":
			return info, (*vehicle.Vehicle).ClimateOn
		case "climateOff":
			return info, (*vehicle.Vehicle).ClimateOff
		case "chargeStart":
			return info, (*vehicle.Vehicle).ChargeStart
		case "chargeStop":
			return info, (*vehicle.Vehicle).ChargeStop
		case "flashLights":
			return info, (*vehicle.Vehicle).FlashLights
		case "honk":
			return info, (*vehicle.Vehicle).HonkHorn
		case "lock":
			return protocol.DomainVCSEC, (*vehicle.Vehicle).Lock
		case "unlock":
			return protocol.DomainVCSEC, (*vehicle.Vehicle).Unlock
		case "trunk":
			return protocol.DomainVCSEC, (*vehicle.Vehicle).ActuateTrunk
		case "frunk":
			return protocol.DomainVCSEC, (*vehicle.Vehicle).OpenFrunk
		case "ventWindows":
			return info, (*vehicle.Vehicle).VentWindows
		case "closeWindows":
			return info, (*vehicle.Vehicle).CloseWindows
		}
	}
	return protocol.DomainNone, nil
}

func validCommand(action string, value int) bool {
	_, apply := actionFor(action, value)
	return apply != nil || (action == "wake" && value == 0)
}

func newVehicleSender(vin, privateKeyPath string) (func(context.Context, string, string, int) error, error) {
	if !regexp.MustCompile(`^[A-HJ-NPR-Z0-9]{17}$`).MatchString(vin) {
		return nil, &commandError{code: "unavailable"}
	}
	key, err := protocol.LoadPrivateKey(privateKeyPath)
	if err != nil {
		return nil, &commandError{code: "unavailable"}
	}
	var busy sync.Mutex
	return func(ctx context.Context, token, action string, value int) error {
		domain, apply := actionFor(action, value)
		wake := action == "wake" && value == 0
		if apply == nil && !wake {
			return &commandError{code: "unsupported"}
		}
		if token == "" || strings.ContainsAny(token, " \r\n\t") {
			return &commandError{code: "signIn"}
		}
		if !busy.TryLock() {
			return &commandError{code: "unavailable"}
		}
		defer busy.Unlock()
		if wake {
			return requestWake(ctx, http.DefaultTransport, vin, token)
		}
		c := &signedConnector{vin: vin, token: token, domain: domain, transport: http.DefaultTransport, replies: make(chan []byte, 1)}
		return c.execute(ctx, key, apply)
	}, nil
}

const vehicleAPI = "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles/"

func postVehicle(ctx context.Context, transport http.RoundTripper, url, token string, payload []byte) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	req.GetBody = nil // A reconnect must never replay a user action.
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "AtriumDrive/1.0 tesla-sdk/0.4.1")
	req.Header.Set("Authorization", "Bearer "+token)
	return transport.RoundTrip(req) // No redirects, including to another Tesla region.
}

// Wake is one cloud request. The SDK's Wakeup loop can send multiple paid requests.
func requestWake(ctx context.Context, transport http.RoundTripper, vin, token string) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if ctx.Err() != nil {
		return &commandError{code: "unavailable"}
	}
	res, err := postVehicle(ctx, transport, vehicleAPI+vin+"/wake_up", token, []byte("null"))
	if err != nil {
		return &commandError{code: "unconfirmed"}
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		if e := responseError(res.StatusCode, res.Header); e != nil && e.code != "unavailable" {
			return e
		}
		return &commandError{code: "unconfirmed"}
	}
	// Check the acknowledgement only. All displayed state still comes from TeslaMate.
	body, err := io.ReadAll(io.LimitReader(res.Body, connector.MaxResponseLength+1))
	var reply struct {
		Response *struct{ State string }
		Error    string
	}
	if err != nil || len(body) > connector.MaxResponseLength || json.Unmarshal(body, &reply) != nil ||
		reply.Error != "" || reply.Response == nil || reply.Response.State == "" {
		return &commandError{code: "unconfirmed"}
	}
	return nil
}

// A fresh connector permits only one domain handshake and one signed action per user request.
type signedConnector struct {
	vin, token      string
	domain          protocol.Domain
	transport       http.RoundTripper
	replies         chan []byte
	mu              sync.Mutex
	handshake, sent bool
}

func (c *signedConnector) VIN() string                               { return c.vin }
func (c *signedConnector) Receive() <-chan []byte                    { return c.replies }
func (c *signedConnector) PreferredAuthMethod() connector.AuthMethod { return connector.AuthMethodHMAC }
func (c *signedConnector) AllowedLatency() time.Duration             { return 10 * time.Second }
func (c *signedConnector) RetryInterval() time.Duration              { return time.Minute }
func (c *signedConnector) Close()                                    {}

func (c *signedConnector) execute(ctx context.Context, key protocol.ECDHPrivateKey, apply vehicleAction) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if ctx.Err() != nil {
		return &commandError{code: "unavailable"}
	}
	car, err := vehicle.NewVehicle(c, key, nil)
	// In this SDK Connect only starts the local dispatcher. Let it finish so
	// cancellation cannot leave a listener running without a matching Stop.
	if err != nil || car.Connect(context.Background()) != nil {
		return &commandError{code: "unavailable"}
	}
	defer car.Disconnect()
	if ctx.Err() != nil {
		return &commandError{code: "unavailable"}
	}
	err = car.StartSession(ctx, []protocol.Domain{c.domain})
	if err == nil {
		err = apply(car, ctx)
	}
	if err == nil {
		return nil
	}
	var safe *commandError
	var fault *protocol.RoutableMessageError
	switch {
	case errors.As(err, &safe):
		return safe
	case errors.Is(err, protocol.ErrKeyNotPaired), errors.As(err, &fault) && fault.Code == universal.MessageFault_E_MESSAGEFAULT_ERROR_INACTIVE_KEY:
		return &commandError{code: "unpaired"}
	case protocol.IsNominalError(err), fault != nil && !fault.MayHaveSucceeded():
		return &commandError{code: "rejected"}
	case c.sent:
		return &commandError{code: "unconfirmed"}
	default:
		return &commandError{code: "unavailable"}
	}
}

func (c *signedConnector) Send(ctx context.Context, buffer []byte) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	var msg universal.RoutableMessage
	if ctx.Err() != nil || proto.Unmarshal(buffer, &msg) != nil || msg.GetToDestination().GetDomain() != c.domain {
		return &commandError{code: "unavailable"}
	}
	failure := &commandError{code: "unavailable"}
	switch {
	case !c.handshake && msg.GetSessionInfoRequest() != nil:
		c.handshake = true
	case c.handshake && !c.sent && len(msg.GetProtobufMessageAsBytes()) > 0 && len(msg.GetSignatureData().GetHMAC_PersonalizedData().GetTag()) > 0:
		c.sent = true
		failure.code = "unconfirmed"
	default:
		return failure
	}
	payload, err := json.Marshal(map[string][]byte{"routable_message": buffer})
	if err != nil {
		return failure
	}
	res, err := postVehicle(ctx, c.transport, vehicleAPI+c.vin+"/signed_command", c.token, payload)
	if err != nil {
		return failure
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		if res.StatusCode == http.StatusRequestTimeout || res.StatusCode == http.StatusServiceUnavailable {
			body, err := io.ReadAll(io.LimitReader(res.Body, connector.MaxResponseLength))
			if err == nil && bytes.Contains(bytes.ToLower(body), []byte("vehicle is offline")) {
				return &commandError{code: "asleep"}
			}
		}
		if e := responseError(res.StatusCode, res.Header); e != nil && e.code != "unavailable" {
			return e
		}
		return failure
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, connector.MaxResponseLength+1))
	var reply struct {
		Response []byte `json:"response"`
		Error    string `json:"error"`
	}
	var envelope universal.RoutableMessage
	if err != nil || len(body) > connector.MaxResponseLength || json.Unmarshal(body, &reply) != nil ||
		reply.Error != "" || len(reply.Response) == 0 || proto.Unmarshal(reply.Response, &envelope) != nil {
		return failure
	}
	// v0.4.1 can return success for ERROR without a fault. Preserve the SDK's
	// handling of specific faults, including an unpaired key.
	if envelope.GetSignedMessageStatus().GetOperationStatus() == universal.OperationStatus_E_OPERATIONSTATUS_ERROR &&
		protocol.GetError(&envelope) == nil {
		return failure
	}
	select {
	case c.replies <- reply.Response:
		return nil
	default:
		return failure
	}
}
