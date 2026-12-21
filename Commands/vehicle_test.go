package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/teslamotors/vehicle-command/pkg/connector"
	"github.com/teslamotors/vehicle-command/pkg/protocol"
	"github.com/teslamotors/vehicle-command/pkg/protocol/protobuf/carserver"
	"github.com/teslamotors/vehicle-command/pkg/protocol/protobuf/signatures"
	universal "github.com/teslamotors/vehicle-command/pkg/protocol/protobuf/universalmessage"
	"github.com/teslamotors/vehicle-command/pkg/protocol/protobuf/vcsec"
	"google.golang.org/protobuf/proto"
)

type vehicleTransport func(*http.Request) (*http.Response, error)

func (f vehicleTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestFleetResponseCodes(t *testing.T) {
	if responseError(200, nil) != nil {
		t.Fatal("successful response")
	}
	for status, want := range map[int]string{400: "rejected", 401: "signIn", 402: "billing", 403: "signIn", 408: "unavailable", 421: "region", 422: "unsupported", 429: "rateLimited", 451: "region", 500: "unavailable"} {
		if got := responseError(status, nil); got == nil || got.code != want {
			t.Errorf("%d: %v", status, got)
		}
	}
	for _, tc := range []struct {
		name, value string
		delay       int
	}{
		{"Retry-After", "15", 15}, {"Retry-After", "Mon, 01 Jan 2024 00:01:30 GMT", 90},
		{"RateLimit-Reset", "50", 50}, {"RateLimit-Reset", "1704067230", 30},
		{"Retry-After", "-1", 60}, {"Retry-After", "invalid", 60}, {"Retry-After", "99999999999999999999", 60},
	} {
		h := http.Header{}
		h.Set("Date", "Mon, 01 Jan 2024 00:00:00 GMT")
		h.Set(tc.name, tc.value)
		if got := responseError(429, h).retryAfter; got != tc.delay {
			t.Errorf("%s: %d", tc.value, got)
		}
	}
}

func TestWakeIsOneBoundedPostAndNeverReturnsVehicleData(t *testing.T) {
	vin := strings.Repeat("A", 17)
	for _, tc := range []struct {
		status int
		body   string
		want   string
	}{
		{200, `{"response":{"state":"asleep","display_name":"private","vin":"private"}}`, ""},
		{200, `{"response":{"state":"online"},"error":null}`, ""},
		{200, `{"response":null}`, "unconfirmed"},
		{200, `{"response":{"state":"online"},"error":"private"}`, "unconfirmed"},
		{200, `{"response":{"state":"asleep"}}` + strings.Repeat(" ", connector.MaxResponseLength), "unconfirmed"},
		{200, "private", "unconfirmed"}, {200, "{}", "unconfirmed"},
		{0, "", "unconfirmed"}, {204, "", "unconfirmed"}, {307, "", "unconfirmed"},
		{401, "", "signIn"}, {402, "", "billing"}, {408, "Vehicle is offline", "unconfirmed"},
		{429, "", "rateLimited"}, {503, "", "unconfirmed"},
	} {
		calls := 0
		transport := vehicleTransport(func(req *http.Request) (*http.Response, error) {
			calls++
			body, err := io.ReadAll(req.Body)
			until, bounded := req.Context().Deadline()
			if err != nil || string(body) != "null" || req.Method != "POST" || req.GetBody != nil ||
				req.URL.String() != "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles/"+vin+"/wake_up" ||
				req.Header.Get("Authorization") != "Bearer synthetic" || req.Header.Get("Content-Type") != "application/json" ||
				!bounded || time.Until(until) > 10*time.Second {
				t.Fatal("unexpected wake request")
			}
			if tc.status == 0 {
				return nil, errors.New("private")
			}
			return &http.Response{StatusCode: tc.status, Header: http.Header{"Retry-After": {"17"}, "Location": {"https://different.example.test"}},
				Body: io.NopCloser(strings.NewReader(tc.body))}, nil
		})
		err := requestWake(context.Background(), transport, vin, "synthetic")
		if calls != 1 || (err == nil) != (tc.want == "") || err != nil && err.Error() != tc.want {
			t.Fatalf("wake status %d: unexpected result or retry", tc.status)
		}
		if tc.status == 429 && err.(*commandError).retryAfter != 17 {
			t.Fatal("wake cooldown ignored")
		}
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		if err := requestWake(ctx, transport, vin, "synthetic"); err == nil || calls != 1 {
			t.Fatal("sent after cancellation")
		}
	}
}

func TestVehicleCommandValidation(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	data, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(t.TempDir(), "synthetic.pem")
	if err := os.WriteFile(file, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: data}), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := newVehicleSender(strings.Repeat("A", 16)+"/", file); err == nil {
		t.Fatal("invalid vehicle")
	}
	vin := strings.Repeat("A", 17)
	if _, err := newVehicleSender(vin, file+".missing"); err == nil || err.Error() != "unavailable" {
		t.Fatal("key error should be redacted")
	}
	send, err := newVehicleSender(vin, file)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	for _, tc := range []struct {
		action string
		value  int
	}{
		{"temperature", 149}, {"temperature", 281}, {"temperature", 211}, {"chargeLimit", 49}, {"chargeLimit", 101}, {"lock", 1}, {"honk", -1},
		{"", 0}, {"wake", 1}, {"wake", -1}, {"wake_up", 0}, {"remote_start_drive", 0}, {"vehicle_data", 0}, {"climateOn/", 0}, {"batteryPreconditioning", 0},
	} {
		if validCommand(tc.action, tc.value) {
			t.Error(tc)
		}
		if err := send(ctx, "fake", tc.action, tc.value); err == nil || err.Error() != "unsupported" {
			t.Errorf("unexpected rejection: %v", err)
		}
	}
	for _, token := range []string{"", "token\r\nInjected:x", "bad token"} {
		if err := send(ctx, token, "lock", 0); err == nil || err.Error() != "signIn" {
			t.Error("invalid token accepted")
		}
	}
	if err := send(ctx, "synthetic", "wake", 0); !validCommand("wake", 0) || err == nil || err.Error() != "unavailable" {
		t.Fatal("wake must accept only a zero value and enforce cancellation")
	}
	for _, n := range []int{150, 280} {
		if !validCommand("temperature", n) {
			t.Error(n)
		}
	}
	for _, n := range []int{50, 100} {
		if !validCommand("chargeLimit", n) {
			t.Error(n)
		}
	}
}

// A simulated vehicle answers the SDK's handshake using an independent test key.
func vehicleReply(vin string, req *universal.RoutableMessage, unpaired bool) ([]byte, error) {
	reply := &universal.RoutableMessage{RequestUuid: req.Uuid, ToDestination: req.FromDestination, FromDestination: req.ToDestination}
	// Exercise both the session-info and direct fault forms of a missing key.
	if unpaired && req.GetToDestination().GetDomain() == protocol.DomainVCSEC {
		info, err := proto.Marshal(&signatures.SessionInfo{Status: signatures.Session_Info_Status_SESSION_INFO_STATUS_KEY_NOT_ON_WHITELIST})
		if err != nil {
			return nil, err
		}
		reply.Payload = &universal.RoutableMessage_SessionInfo{SessionInfo: info}
		reply.SignedMessageStatus = &universal.MessageStatus{OperationStatus: universal.OperationStatus_E_OPERATIONSTATUS_ERROR}
	} else if unpaired {
		reply.SignedMessageStatus = &universal.MessageStatus{SignedMessageFault: universal.MessageFault_E_MESSAGEFAULT_ERROR_UNKNOWN_KEY_ID}
	} else if hello := req.GetSessionInfoRequest(); hello != nil {
		key := protocol.UnmarshalECDHPrivateKey(bytes.Repeat([]byte{2}, 32))
		session, err := key.Exchange(hello.PublicKey)
		if err != nil {
			return nil, err
		}
		info, err := proto.Marshal(&signatures.SessionInfo{PublicKey: key.PublicBytes(), Epoch: make([]byte, 16), ClockTime: 30})
		if err != nil {
			return nil, err
		}
		tag, err := session.SessionInfoHMAC([]byte(vin), req.Uuid, info)
		if err != nil {
			return nil, err
		}
		reply.Payload = &universal.RoutableMessage_SessionInfo{SessionInfo: info}
		reply.SubSigData = &universal.RoutableMessage_SignatureData{SignatureData: &signatures.SignatureData{
			SigType: &signatures.SignatureData_SessionInfoTag{SessionInfoTag: &signatures.HMAC_Signature_Data{Tag: tag}}}}
	} else if req.GetToDestination().GetDomain() == protocol.DomainInfotainment {
		status, err := proto.Marshal(&carserver.Response{ActionStatus: &carserver.ActionStatus{}})
		if err != nil {
			return nil, err
		}
		reply.Payload = &universal.RoutableMessage_ProtobufMessageAsBytes{ProtobufMessageAsBytes: status}
	}
	wire, err := proto.Marshal(reply)
	if err != nil {
		return nil, err
	}
	return json.Marshal(map[string][]byte{"response": wire})
}

func commandMatches(name string, msg *universal.RoutableMessage) bool {
	if len(msg.GetSignatureData().GetHMAC_PersonalizedData().GetTag()) == 0 {
		return false
	}
	raw := msg.GetProtobufMessageAsBytes()
	if msg.GetToDestination().GetDomain() == protocol.DomainVCSEC {
		var m vcsec.UnsignedMessage
		if proto.Unmarshal(raw, &m) != nil {
			return false
		}
		switch name {
		case "lock":
			return m.GetRKEAction() == vcsec.RKEAction_E_RKE_ACTION_LOCK
		case "unlock":
			_, ok := m.GetSubMessage().(*vcsec.UnsignedMessage_RKEAction)
			return ok && m.GetRKEAction() == vcsec.RKEAction_E_RKE_ACTION_UNLOCK
		case "frunk":
			return m.GetClosureMoveRequest().GetFrontTrunk() == vcsec.ClosureMoveType_E_CLOSURE_MOVE_TYPE_MOVE
		case "trunk":
			return m.GetClosureMoveRequest().GetRearTrunk() == vcsec.ClosureMoveType_E_CLOSURE_MOVE_TYPE_MOVE
		}
		return false
	}
	var m carserver.Action
	if proto.Unmarshal(raw, &m) != nil {
		return false
	}
	a := m.GetVehicleAction()
	switch name {
	case "climateOn", "climateOff":
		return a.GetHvacAutoAction() != nil && a.GetHvacAutoAction().GetPowerOn() == (name == "climateOn")
	case "chargeStart":
		return a.GetChargingStartStopAction().GetStart() != nil
	case "chargeStop":
		return a.GetChargingStartStopAction().GetStop() != nil
	case "chargeLimit":
		return a.GetChargingSetLimitAction().GetPercent() == 82
	case "temperature":
		return a.GetHvacTemperatureAdjustmentAction().GetDriverTempCelsius() == 21.5 && a.GetHvacTemperatureAdjustmentAction().GetPassengerTempCelsius() == 21.5
	case "honk":
		return a.GetVehicleControlHonkHornAction() != nil
	case "flashLights":
		return a.GetVehicleControlFlashLightsAction() != nil
	case "ventWindows":
		return a.GetVehicleControlWindowAction().GetVent() != nil
	case "closeWindows":
		return a.GetVehicleControlWindowAction().GetClose() != nil
	}
	return false
}

func TestSignedCommandsOnly(t *testing.T) {
	for name, value := range map[string]int{"climateOn": 0, "climateOff": 0, "temperature": 215, "chargeStart": 0, "chargeStop": 0, "chargeLimit": 82, "lock": 0, "unlock": 0, "trunk": 0, "frunk": 0, "flashLights": 0, "honk": 0, "ventWindows": 0, "closeWindows": 0} {
		t.Run(name, func(t *testing.T) { testAction(t, name, value, 0, 0, "") })
	}
	for _, tc := range []struct {
		step, status int
		code         string
	}{
		{1, 402, "billing"}, {1, 429, "rateLimited"}, {1, 408, "unavailable"}, {1, 503, "unavailable"}, {1, 422, "unsupported"},
		{1, 408, "asleep"}, {2, 408, "unconfirmed"}, {2, 503, "asleep"},
		{1, 200, "unpaired"}, {2, 200, "unpaired"}, {2, 402, "billing"}, {2, 429, "rateLimited"},
		{2, 307, "unconfirmed"}, {2, 503, "unconfirmed"}, {2, 504, "unconfirmed"}, {2, 0, "unconfirmed"},
	} {
		testAction(t, "honk", 0, tc.step, tc.status, tc.code)
	}
}

func TestExplicitErrorWithoutFaultCannotConfirmACommand(t *testing.T) {
	t.Run("unpairedSession", func(t *testing.T) { testAction(t, "lock", 0, 2, 200, "unpaired") })
	for _, action := range []string{"lock", "trunk", "honk"} {
		t.Run(action, func(t *testing.T) { testAction(t, action, 0, 2, 200, "unconfirmed") })
	}
}

func testAction(t *testing.T, name string, value, failAt, status int, want string) {
	t.Helper()
	domain, apply := actionFor(name, value)
	if apply == nil {
		t.Fatal("missing action")
	}
	vin := strings.Repeat("A", 17)
	calls := 0
	var last []byte
	transport := vehicleTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.Method != "POST" || r.URL.String() != "https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/vehicles/"+vin+"/signed_command" || r.GetBody != nil || r.Header.Get("Authorization") != "Bearer synthetic" {
			return nil, errors.New("unexpected request")
		}
		var envelope map[string][]byte
		if err := json.NewDecoder(r.Body).Decode(&envelope); err != nil || len(envelope) != 1 {
			return nil, errors.New("envelope")
		}
		last = envelope["routable_message"]
		var msg universal.RoutableMessage
		if proto.Unmarshal(last, &msg) != nil || msg.GetToDestination().GetDomain() != domain {
			return nil, errors.New("invalid message")
		}
		if calls == 1 && msg.GetSessionInfoRequest() == nil || calls == 2 && !commandMatches(name, &msg) || calls > 2 {
			t.Error("unexpected vehicle action")
			return nil, errors.New("unexpected frame")
		}
		code := 200
		body := []byte("private diagnostic")
		if calls == failAt && status != http.StatusOK {
			if status == 0 {
				return nil, errors.New("private network error")
			}
			code = status
			if want == "asleep" {
				body = []byte("Vehicle is offline")
			}
		} else if calls == failAt && want == "unconfirmed" {
			// Even an otherwise valid acknowledgement cannot override an explicit error.
			wire, err := proto.Marshal(&universal.RoutableMessage{
				RequestUuid: msg.Uuid, ToDestination: msg.FromDestination, FromDestination: msg.ToDestination,
				SignedMessageStatus: &universal.MessageStatus{OperationStatus: universal.OperationStatus_E_OPERATIONSTATUS_ERROR},
			})
			if err != nil {
				t.Fatal(err)
			}
			body, err = json.Marshal(map[string][]byte{"response": wire})
			if err != nil {
				t.Fatal(err)
			}
		} else {
			var err error
			body, err = vehicleReply(vin, &msg, calls == failAt)
			if err != nil {
				return nil, err
			}
		}
		return &http.Response{StatusCode: code, Header: http.Header{"Retry-After": {"12"}}, Body: io.NopCloser(bytes.NewReader(body))}, nil
	})
	c := &signedConnector{vin: vin, token: "synthetic", domain: domain, transport: transport, replies: make(chan []byte, 1)}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	err := c.execute(ctx, protocol.UnmarshalECDHPrivateKey(bytes.Repeat([]byte{1}, 32)), apply)
	if want == "" && err != nil {
		t.Fatal(err)
	}
	if want != "" {
		var got *commandError
		if !errors.As(err, &got) || got.code != want || got.Error() != want || want == "rateLimited" && got.retryAfter != 12 {
			t.Fatalf("wanted %s, got %v", want, err)
		}
	}
	expected := 2
	if failAt == 1 {
		expected = 1
	}
	if c.Send(ctx, last) == nil || calls != expected {
		t.Errorf("expected %d calls, got %d", expected, calls)
	}
}

var _ connector.Connector = (*signedConnector)(nil)
