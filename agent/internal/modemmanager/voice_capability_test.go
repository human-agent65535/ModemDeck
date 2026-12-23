package modemmanager

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

type staticQDC507VoiceRuntime struct {
	status domain.QDC507VoiceRuntimeStatus
}

func (r staticQDC507VoiceRuntime) Status(domain.Line) domain.QDC507VoiceRuntimeStatus {
	return r.status
}

func TestQDC507ModuleRuntimeReplacesQPCMVWithoutChangingCallControl(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		status      domain.QDC507VoiceRuntimeStatus
		wantMedia   bool
		wantRouting string
	}{
		{
			name: "resident module route is ready",
			status: domain.QDC507VoiceRuntimeStatus{
				Configured:     true,
				Ready:          true,
				RuntimeVersion: "qdc507-test",
			},
			wantMedia:   true,
			wantRouting: voiceVerificationEnabled,
		},
		{
			name: "module route is still initializing",
			status: domain.QDC507VoiceRuntimeStatus{
				Configured:     true,
				RuntimeVersion: "qdc507-test",
				Reason:         "module route pending",
			},
			wantRouting: voiceVerificationInactive,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			objects := emptyLineObjects(true, false)
			properties := objects[testModemPath][modemInterface]
			properties["Manufacturer"] = dbus.MakeVariant("Baiwang")
			properties["Model"] = dbus.MakeVariant("QDC507")
			properties["Revision"] = dbus.MakeVariant("QDC507GLEFM21")

			caller := newFakeCaller(objects)
			caller.owner = true
			caller.atCommandErrors[quectelUSBVoiceQuery] = errors.New("AT command returned ERROR")
			caller.atResponses[quectelCallListQuery] = ""
			provider, err := newProviderWithOptions(
				caller,
				newInstanceIDsForTest("boot-test"),
				Options{QDC507VoiceRuntime: staticQDC507VoiceRuntime{status: test.status}},
			)
			if err != nil {
				t.Fatalf("newProviderWithOptions() error = %v", err)
			}

			snapshot, err := provider.Snapshot(context.Background())
			if err != nil {
				t.Fatalf("Snapshot() error = %v", err)
			}
			line := snapshot.Lines[0]
			if !line.Capabilities.Dial || line.Capabilities.Media != test.wantMedia {
				t.Fatalf("line capabilities = %+v", line.Capabilities)
			}
			if line.VoiceVerification == nil ||
				line.VoiceVerification.MediaRouting != test.wantRouting {
				t.Fatalf("voice verification = %+v", line.VoiceVerification)
			}
			assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 0)
			assertATInvocationCount(t, caller.invocations(), quectelPCMStatusQuery, 0)

			if test.wantMedia {
				lineID := line.ID
				if _, err := provider.StartCall(context.Background(), domain.StartCallRequest{
					ExpectedSIMIdentifier: testSIMIdentifier,
					RequestID:             "qdc507-runtime-call",
					LineID:                lineID,
					Number:                "+818012345678",
				}); err != nil {
					t.Fatalf("StartCall() error = %v", err)
				}
				assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 0)
				assertATInvocationCount(t, caller.invocations(), quectelPCMStatusQuery, 0)
			}
		})
	}
}

func TestQuectelVoiceModelingProbesCallAudioOnce(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name           string
		revision       string
		usbConfig      string
		usbConfigErr   error
		pcmEnableErr   error
		pcmStatus      string
		wantControl    bool
		wantMedia      bool
		wantUSB        string
		wantRouting    string
		wantMediaProbe bool
	}{
		{
			name:           "documented EG25 call audio is verified",
			revision:       "EG25GGCR07A02M1G",
			usbConfig:      `+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`,
			pcmStatus:      quectelPCMReadyStatus,
			wantControl:    true,
			wantMedia:      true,
			wantUSB:        voiceVerificationEnabled,
			wantRouting:    voiceVerificationEnabled,
			wantMediaProbe: true,
		},
		{
			name:           "unsupported USB config query keeps ModemManager control and probes audio",
			revision:       "EG25GGCR07A02M1G",
			usbConfigErr:   errors.New("AT command returned ERROR"),
			pcmStatus:      quectelPCMReadyStatus,
			wantControl:    true,
			wantMedia:      true,
			wantUSB:        voiceVerificationReadFailed,
			wantRouting:    voiceVerificationEnabled,
			wantMediaProbe: true,
		},
		{
			name:           "firmware can expose call control without call audio",
			revision:       "QDC507GLEFM21",
			usbConfig:      `+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`,
			pcmEnableErr:   errors.New("AT command returned ERROR"),
			wantControl:    true,
			wantUSB:        voiceVerificationEnabled,
			wantRouting:    voiceVerificationRejected,
			wantMediaProbe: true,
		},
		{
			name:        "USB call control disabled skips audio probe",
			revision:    "EG25GGCR07A02M1G",
			usbConfig:   `+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,0`,
			wantUSB:     voiceVerificationDisabled,
			wantRouting: voiceVerificationDisabled,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			objects := emptyLineObjects(true, false)
			properties := objects[testModemPath][modemInterface]
			properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
			properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
			properties["Revision"] = dbus.MakeVariant(test.revision)

			caller := newFakeCaller(objects)
			caller.owner = true
			caller.atResponses[quectelUSBVoiceQuery] = test.usbConfig
			caller.atResponses[quectelPCMStatusQuery] = test.pcmStatus
			if test.usbConfigErr != nil {
				caller.atCommandErrors[quectelUSBVoiceQuery] = test.usbConfigErr
			}
			if test.pcmEnableErr != nil {
				caller.atCommandErrors[quectelPCMEnable] = test.pcmEnableErr
			}
			provider := newTestProvider(caller)

			snapshot, err := provider.Snapshot(context.Background())
			if err != nil {
				t.Fatalf("Snapshot() error = %v", err)
			}
			if len(snapshot.Lines) != 1 {
				t.Fatalf("Snapshot() lines = %+v", snapshot.Lines)
			}
			line := snapshot.Lines[0]
			if !line.Capabilities.VoiceInterface {
				t.Fatalf("raw ModemManager Voice capability was lost: %+v", line.Capabilities)
			}
			if line.Capabilities.Dial != test.wantControl ||
				line.Capabilities.AnswerCall != test.wantControl ||
				line.Capabilities.RejectCall != test.wantControl ||
				line.Capabilities.HangupCall != test.wantControl ||
				line.Capabilities.SendDTMF != test.wantControl {
				t.Fatalf(
					"call capabilities = %+v, want available %v",
					line.Capabilities,
					test.wantControl,
				)
			}
			if line.Capabilities.Media != test.wantMedia {
				t.Fatalf("media capability = %v, want %v", line.Capabilities.Media, test.wantMedia)
			}
			wantAudioPort := ""
			if test.wantMedia {
				wantAudioPort = quectelUACPortPrefix + "/sys/devices/usb1/1-2"
			}
			if line.AudioPort != wantAudioPort {
				t.Fatalf("audio port = %q, want %q", line.AudioPort, wantAudioPort)
			}
			if line.VoiceVerification == nil ||
				line.VoiceVerification.USBConfiguration != test.wantUSB ||
				line.VoiceVerification.MediaRouting != test.wantRouting {
				t.Fatalf(
					"voice verification = %+v, want USB %q and media %q",
					line.VoiceVerification,
					test.wantUSB,
					test.wantRouting,
				)
			}
			wantProbeCount := 0
			if test.wantMediaProbe {
				wantProbeCount = 1
			}
			assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, wantProbeCount)
			assertATInvocationCount(t, caller.invocations(), "AT+QPCMV=0", 0)
		})
	}
}

func TestQuectelCallCommandDoesNotInitializeMissingVoiceModel(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(false, true)
	properties := objects[testModemPath][modemInterface]
	properties["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
	caller := newFakeCaller(objects)
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)
	lineID := ParseManagedObjects(objects, provider.ids).Lines[0].ID

	_, err := provider.StartCall(context.Background(), domain.StartCallRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "start-without-voice-model",
		LineID:                lineID,
		Number:                "+818012345678",
	})
	assertOperationError(t, err, domain.ErrorNotSupported, "start_call")
	assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 0)
	assertATInvocationCount(t, caller.invocations(), "ATD+818012345678;", 0)
}

func TestQuectelPCMIsConfirmedAgainBeforeOutgoingCallStarts(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")
	callPath := testCallPath(71)

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.createdCallPath = callPath
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMEnable] = ""
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)
	modeled, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("modeling Snapshot() error = %v", err)
	}
	lineID := modeled.Lines[0].ID

	receipt, err := provider.StartCall(context.Background(), domain.StartCallRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "start-media-71",
		LineID:                lineID,
		Number:                "+818012345678",
	})
	if err != nil {
		t.Fatalf("StartCall() error = %v", err)
	}
	if receipt.ResourceID == "" {
		t.Fatalf("StartCall() receipt = %+v", receipt)
	}
	invocations := caller.invocations()
	lastEnable := -1
	startCall := -1
	for index, invocation := range invocations {
		if invocation.Method == modemInterface+".Command" &&
			len(invocation.Args) > 0 &&
			invocation.Args[0] == quectelPCMEnable {
			lastEnable = index
		}
		if invocation.Method == callInterface+".Start" {
			startCall = index
		}
	}
	if lastEnable < 0 || startCall < 0 || lastEnable > startCall {
		t.Fatalf("PCM enable index = %d, call start index = %d", lastEnable, startCall)
	}
	assertATInvocationCount(t, invocations, quectelPCMEnable, 1)
	assertATInvocationCount(t, invocations, quectelPCMStatusQuery, 2)
	assertATInvocationCount(t, invocations, "AT+QPCMV=0", 0)

	addCall(objects, callPath, 4)
	active, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("active Snapshot() error = %v", err)
	}
	if len(active.Calls) != 1 ||
		!active.Calls[0].MediaAvailable ||
		active.Calls[0].AudioPort != quectelUACPortPrefix+"/sys/devices/usb1/1-2" ||
		active.Calls[0].AudioFormat == nil ||
		active.Calls[0].AudioFormat.Rate != 8000 {
		t.Fatalf("active call = %+v", active.Calls)
	}
	activation, err := provider.ActivateCallMedia(
		context.Background(),
		domain.CallCommandRequest{RequestID: "inspect-media-71", CallID: receipt.ResourceID},
	)
	if err != nil {
		t.Fatalf("ActivateCallMedia() error = %v", err)
	}
	if !activation.MediaAvailable || activation.MediaRouting != voiceVerificationEnabled {
		t.Fatalf("activation = %+v", activation)
	}
	assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 1)
}

func TestQuectelPCMIsRestoredBeforeOutgoingCallWhenRuntimeStateChanged(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")
	callPath := testCallPath(72)

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.createdCallPath = callPath
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)
	modeled, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("modeling Snapshot() error = %v", err)
	}

	caller.atResponses[quectelPCMStatusQuery] = "+QPCMV: 0,0"
	if _, err := provider.StartCall(context.Background(), domain.StartCallRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "restore-media-72",
		LineID:                modeled.Lines[0].ID,
		Number:                "+818012345678",
	}); err != nil {
		t.Fatalf("StartCall() error = %v", err)
	}

	invocations := caller.invocations()
	lastEnable := -1
	startCall := -1
	for index, invocation := range invocations {
		if invocation.Method == modemInterface+".Command" &&
			len(invocation.Args) > 0 &&
			invocation.Args[0] == quectelPCMEnable {
			lastEnable = index
		}
		if invocation.Method == callInterface+".Start" {
			startCall = index
		}
	}
	if lastEnable < 0 || startCall < 0 || lastEnable > startCall {
		t.Fatalf("PCM enable index = %d, call start index = %d", lastEnable, startCall)
	}
	assertATInvocationCount(t, invocations, quectelPCMEnable, 2)
	assertATInvocationCount(t, invocations, quectelPCMStatusQuery, 2)
}

func TestQuectelPCMActivationKeepsAuthoritativeModemManagerAudio(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")
	callPath := testCallPath(73)
	addCall(objects, callPath, 4)
	objects[callPath][callInterface]["AudioPort"] = dbus.MakeVariant("hw:mm,0")
	objects[callPath][callInterface]["AudioFormat"] = dbus.MakeVariant(map[string]dbus.Variant{
		"encoding":   dbus.MakeVariant("pcm"),
		"resolution": dbus.MakeVariant("s16le"),
		"rate":       dbus.MakeVariant(uint32(16000)),
	})

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMEnable] = ""
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Calls) != 1 ||
		snapshot.Calls[0].AudioPort != "hw:mm,0" ||
		snapshot.Calls[0].AudioFormat == nil ||
		snapshot.Calls[0].AudioFormat.Rate != 16000 ||
		!snapshot.Calls[0].MediaAvailable {
		t.Fatalf("call media = %+v", snapshot.Calls)
	}
}

func TestQuectelPCMActivationReplacesIncompleteModemManagerAudio(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")
	callPath := testCallPath(74)
	addCall(objects, callPath, 4)
	objects[callPath][callInterface]["AudioPort"] = dbus.MakeVariant("reported-but-incomplete")
	objects[callPath][callInterface]["AudioFormat"] = dbus.MakeVariant(
		map[string]dbus.Variant{},
	)

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMEnable] = ""
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Calls) != 1 ||
		snapshot.Calls[0].AudioPort != quectelUACPortPrefix+"/sys/devices/usb1/1-2" ||
		snapshot.Calls[0].AudioFormat == nil ||
		snapshot.Calls[0].AudioFormat.Encoding != "pcm" ||
		snapshot.Calls[0].AudioFormat.Resolution != "s16le" ||
		snapshot.Calls[0].AudioFormat.Rate != 8000 ||
		!snapshot.Calls[0].MediaAvailable {
		t.Fatalf("incomplete media was not replaced: %+v", snapshot.Calls)
	}
}

func TestQuectelPCMCapabilityProbeFailureKeepsCallControl(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		enableErr   error
		statusErr   error
		status      string
		wantRouting string
	}{
		{
			name:        "firmware rejects routing command",
			enableErr:   errors.New("AT command returned ERROR"),
			wantRouting: voiceVerificationRejected,
		},
		{
			name:        "routing state cannot be read",
			statusErr:   errors.New("AT port temporarily busy"),
			wantRouting: voiceVerificationReadFailed,
		},
		{
			name:        "routing remains inactive",
			status:      "+QPCMV: 0,0",
			wantRouting: voiceVerificationInactive,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			objects := emptyLineObjects(true, false)
			properties := objects[testModemPath][modemInterface]
			properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
			properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
			properties["Revision"] = dbus.MakeVariant("QDC507GLEFM21")

			caller := newFakeCaller(objects)
			caller.owner = true
			caller.atResponses[quectelUSBVoiceQuery] =
				`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
			caller.atResponses[quectelPCMEnable] = ""
			caller.atResponses[quectelPCMStatusQuery] = test.status
			if test.enableErr != nil {
				caller.atCommandErrors[quectelPCMEnable] = test.enableErr
			}
			if test.statusErr != nil {
				caller.atCommandErrors[quectelPCMStatusQuery] = test.statusErr
			}
			provider := newTestProvider(caller)

			snapshot, err := provider.Snapshot(context.Background())
			if err != nil {
				t.Fatalf("Snapshot() error = %v", err)
			}
			if snapshot.Lines[0].VoiceVerification == nil ||
				snapshot.Lines[0].VoiceVerification.MediaRouting != test.wantRouting ||
				!snapshot.Lines[0].Capabilities.Dial ||
				snapshot.Lines[0].Capabilities.Media {
				t.Fatalf("line = %+v, want routing %q", snapshot.Lines[0], test.wantRouting)
			}
			assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 1)
			if test.enableErr == nil {
				assertATInvocationCount(t, caller.invocations(), quectelPCMStatusQuery, 1)
			}
		})
	}
}

func TestParseQuectelUSBCallControlRejectsMalformedResponses(t *testing.T) {
	t.Parallel()

	tests := []string{
		"",
		"OK",
		`+QCFG: "usbcfg"`,
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,2`,
		"+QCFG: \"usbcfg\",1\n+QCFG: \"usbcfg\",1",
	}
	for _, response := range tests {
		if _, err := parseQuectelUSBCallControl(response); err == nil {
			t.Fatalf("parseQuectelUSBCallControl(%q) accepted malformed response", response)
		}
	}
}

func TestQuectelVoiceModelIsCachedUntilManualReprobe(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)

	first, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("first Snapshot() error = %v", err)
	}
	if !first.Lines[0].Capabilities.Dial || !first.Lines[0].Capabilities.Media {
		t.Fatalf("first capabilities = %+v", first.Lines[0].Capabilities)
	}
	assertATInvocationCount(t, caller.invocations(), quectelUSBVoiceQuery, 1)
	assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 1)

	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,0`

	cached, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("cached Snapshot() error = %v", err)
	}
	if !cached.Lines[0].Capabilities.Dial {
		t.Fatalf("cached capabilities = %+v", cached.Lines[0].Capabilities)
	}
	assertATInvocationCount(t, caller.invocations(), quectelUSBVoiceQuery, 1)

	if err := provider.ReprobeVoiceCapabilities(
		context.Background(),
		first.Lines[0].ID,
	); err != nil {
		t.Fatalf("ReprobeVoiceCapabilities() error = %v", err)
	}
	reprobed, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("reprobed Snapshot() error = %v", err)
	}
	if reprobed.Lines[0].Capabilities.Dial ||
		reprobed.Lines[0].VoiceVerification == nil ||
		reprobed.Lines[0].VoiceVerification.USBConfiguration != voiceVerificationDisabled {
		t.Fatalf("reprobed line = %+v", reprobed.Lines[0])
	}
	assertATInvocationCount(t, caller.invocations(), quectelUSBVoiceQuery, 2)
	assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 1)
}

func TestBusyLineGetsItsAudioCheckAfterTheCall(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		objects := quectelVoiceObjects(true)
		callPath := testCallPath(76)
		addCall(objects, callPath, 4)
		caller := newFakeCaller(objects)
		caller.owner = true
		caller.atResponses[quectelUSBVoiceQuery] =
			`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
		caller.atResponses[quectelCallListQuery] =
			`+CLCC: 1,0,0,0,0,"+818012345678",145`
		caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
		provider := newTestProvider(caller)

		busy, err := provider.Snapshot(t.Context())
		if err != nil {
			t.Fatalf("busy Snapshot() error = %v", err)
		}
		if busy.Lines[0].VoiceVerification == nil ||
			busy.Lines[0].VoiceVerification.MediaRouting != voiceVerificationProbePending {
			t.Fatalf("busy voice verification = %+v", busy.Lines[0].VoiceVerification)
		}
		err = provider.ReprobeVoiceCapabilities(t.Context(), busy.Lines[0].ID)
		assertOperationError(t, err, domain.ErrorConflict, "reprobe_voice_capabilities")
		time.Sleep(2 * voiceProbeRetryInterval)
		provider.observeATCalls(t.Context())
		assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 0)

		delete(objects, callPath)
		objects[testModemPath][voiceInterface]["Calls"] =
			dbus.MakeVariant([]dbus.ObjectPath{})
		caller.atResponses[quectelCallListQuery] = ""
		changes, err := provider.SubscribeChanges(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		time.Sleep(voiceProbeRetryInterval)
		provider.observeATCalls(t.Context())
		if len(changes) != 1 {
			t.Error("the audio check after the call was not announced")
		}
		idle, err := provider.Snapshot(t.Context())
		if err != nil || !canCall(idle.Lines[0]) {
			t.Fatalf("line after the call = %+v, error = %v, want calls with audio", idle.Lines, err)
		}
		assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 1)
	})
}

func TestCallKeepsItsAudioWhenAnotherModuleChanges(t *testing.T) {
	t.Parallel()
	for _, revision := range []string{"EG25GGCR07A02M1G", "QDC507GLEFM21"} {
		t.Run(revision, func(t *testing.T) {
			t.Parallel()
			testCallKeepsItsAudio(t, revision)
		})
	}
}

func testCallKeepsItsAudio(t *testing.T, revision string) {
	objects := quectelVoiceObjects(true)
	objects[testModemPath][modemInterface]["Revision"] = dbus.MakeVariant(revision)
	objects[secondVoiceModemPath] = Interfaces{
		modemInterface: {
			"Model":               dbus.MakeVariant("QDC507"),
			"Revision":            dbus.MakeVariant("QDC507GLEFM21"),
			"EquipmentIdentifier": dbus.MakeVariant("867530900000002"),
			"DeviceIdentifier":    dbus.MakeVariant("device-1"),
			"Physdev":             dbus.MakeVariant("/sys/devices/usb1/1-3"),
			"State":               dbus.MakeVariant(int32(8)),
		},
		voiceInterface: {"Calls": dbus.MakeVariant([]dbus.ObjectPath{})},
	}
	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider, err := newProviderWithOptions(caller, newInstanceIDsForTest("boot-two-modules"), Options{
		QDC507VoiceRuntime:   staticQDC507VoiceRuntime{status: domain.QDC507VoiceRuntimeStatus{Configured: true, Ready: true}},
		QDC507USBProvisioner: &recordingQDC507USBProvisioner{changed: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := provider.Snapshot(t.Context()); err != nil {
		t.Fatal(err)
	}
	addCall(objects, testCallPath(76), 4)

	lines, err := provider.QDC507VoiceLines(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if changed, err := provider.EnsureQDC507VoiceUSB(t.Context(), lines); !changed {
		t.Fatalf("EnsureQDC507VoiceUSB() = %t, %v", changed, err)
	}
	provider.QDC507VoiceRuntimeChanged()
	caller.atResponses[quectelCallListQuery] =
		`+CLCC: 1,0,0,0,0,"+818012345678",145`
	if _, err := provider.SendDTMF(t.Context(), domain.DTMFRequest{
		RequestID: "digit-after-the-other-module-changed",
		CallID:    provider.ids.callID(testCallPath(76)),
		Digits:    "1",
	}); err != nil {
		t.Errorf("SendDTMF() error = %v", err)
	}
	during, err := provider.Snapshot(t.Context())
	if err != nil || len(during.Calls) != 1 {
		t.Fatalf("Snapshot() = %+v, %v", during.Calls, err)
	}
	if !during.Calls[0].MediaAvailable || during.Calls[0].AudioPort == "" {
		t.Fatalf("call lost its audio: %+v", during.Calls[0])
	}
}

const secondVoiceModemPath = dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/1")

func quectelVoiceObjects(voiceInterface bool) ManagedObjects {
	objects := emptyLineObjects(voiceInterface, false)
	objects[testModemPath][modemInterface]["Revision"] =
		dbus.MakeVariant("EG25GGCR07A02M1G")
	return objects
}

// newSilencingProvider answers voice queries like a healthy modem, except for
// commands that silent selects: those end in ModemManager's response timeout.
func newSilencingProvider(
	objects ManagedObjects,
	silent func(path dbus.ObjectPath, command string) bool,
) (*Provider, *fakeCaller) {
	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	return newTestProvider(cleanupTestBus{caller, func(
		ctx context.Context,
		_ string,
		path dbus.ObjectPath,
		method string,
		args []any,
	) error {
		if method != modemInterface+".Command" || !silent(path, args[0].(string)) {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(modemCommandTimeoutSeconds) * time.Second):
			return dbus.NewError(serialErrorPrefix+"ResponseTimeout", nil)
		}
	}}), caller
}

// timedSnapshot reads a snapshot the way the API does: it gives up after five
// seconds.
func timedSnapshot(t *testing.T, provider *Provider) (domain.Snapshot, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	snapshot, err := provider.Snapshot(ctx)
	if err == nil {
		err = ctx.Err()
	}
	return snapshot, err
}

func canCall(line domain.Line) bool {
	return line.Capabilities.Dial && line.Capabilities.AnswerCall && line.Capabilities.Media
}

func TestLineCanCallOnceItsModemAnswers(t *testing.T) {
	t.Parallel()

	for name, voiceInterface := range map[string]bool{
		"calls listed by ModemManager": true,
		"calls read over AT":           false,
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var silent atomic.Bool
				silent.Store(true)
				provider, _ := newSilencingProvider(
					quectelVoiceObjects(voiceInterface),
					func(dbus.ObjectPath, string) bool { return silent.Load() },
				)
				go provider.RunModemRecovery(t.Context())
				if snapshot, err := timedSnapshot(t, provider); err != nil || canCall(snapshot.Lines[0]) {
					t.Fatalf("snapshot from a silent modem = %+v, %v, want a line without calls", snapshot, err)
				}

				silent.Store(false)
				changes, err := provider.SubscribeChanges(t.Context())
				if err != nil {
					t.Fatal(err)
				}
				time.Sleep(2 * modemRecoveryInterval)
				if len(changes) != 1 {
					t.Error("the line that can call again was not announced")
				}
				snapshot, err := timedSnapshot(t, provider)
				if err != nil {
					t.Fatalf("Snapshot() error = %v", err)
				}
				if !canCall(snapshot.Lines[0]) {
					t.Fatalf(
						"line after its modem answers = %+v, verification = %+v, want calls with audio",
						snapshot.Lines[0].Capabilities,
						snapshot.Lines[0].VoiceVerification,
					)
				}
			})
		})
	}
}

func TestSilentModemDoesNotKeepOtherLinesFromCalling(t *testing.T) {
	t.Parallel()

	for _, silentPath := range []dbus.ObjectPath{testModemPath, secondVoiceModemPath} {
		t.Run(string(silentPath), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				objects := quectelVoiceObjects(true)
				objects[secondVoiceModemPath] = Interfaces{
					modemInterface: {
						"Revision":            dbus.MakeVariant("EG25GGCR07A02M1G"),
						"EquipmentIdentifier": dbus.MakeVariant("867530900000002"),
						"DeviceIdentifier":    dbus.MakeVariant("device-1"),
						"Physdev":             dbus.MakeVariant("/sys/devices/usb1/1-3"),
						"State":               dbus.MakeVariant(int32(8)),
					},
					voiceInterface: {"Calls": dbus.MakeVariant([]dbus.ObjectPath{})},
				}
				provider, _ := newSilencingProvider(
					objects,
					func(path dbus.ObjectPath, _ string) bool { return path == silentPath },
				)
				_, _ = timedSnapshot(t, provider)

				for range 20 {
					time.Sleep(10 * time.Second)
					snapshot, err := timedSnapshot(t, provider)
					if err != nil {
						t.Fatalf("a silent modem kept every line from updating: %v", err)
					}
					for _, line := range snapshot.Lines {
						silent := line.EquipmentIdentifier == "867530900000001"
						if silentPath == secondVoiceModemPath {
							silent = !silent
						}
						if canCall(line) == silent {
							t.Fatalf("silent = %t, capabilities = %+v", silent, line.Capabilities)
						}
					}
				}
			})
		})
	}
}

func TestLineCanCallAgainAfterAnUnansweredAudioCheck(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		silent := false
		provider, caller := newSilencingProvider(
			quectelVoiceObjects(true),
			func(dbus.ObjectPath, string) bool { return silent },
		)
		snapshot, err := timedSnapshot(t, provider)
		if err != nil || !canCall(snapshot.Lines[0]) {
			t.Fatalf("healthy snapshot = %+v, error = %v", snapshot, err)
		}

		silent = true
		if _, err := provider.StartCall(t.Context(), domain.StartCallRequest{
			RequestID:             "unanswered-audio-check",
			LineID:                snapshot.Lines[0].ID,
			Number:                "+818012345678",
			ExpectedSIMIdentifier: testSIMIdentifier,
		}); err != nil {
			t.Fatalf("StartCall() error = %v", err)
		}
		silent = false

		// The conversation is still going on when the modem is asked again.
		caller.atResponses[quectelCallListQuery] =
			`+CLCC: 1,0,0,0,0,"+818012345678",145`
		for range 4 {
			time.Sleep(30 * time.Second)
			if _, err := timedSnapshot(t, provider); err != nil {
				t.Fatalf("Snapshot() during the call error = %v", err)
			}
		}
		caller.atResponses[quectelCallListQuery] = ""

		time.Sleep(2 * time.Minute)
		snapshot, err = timedSnapshot(t, provider)
		if err != nil {
			t.Fatalf("Snapshot() error = %v", err)
		}
		if !canCall(snapshot.Lines[0]) {
			t.Fatalf(
				"line after the call = %+v, verification = %+v, want calls with audio",
				snapshot.Lines[0].Capabilities,
				snapshot.Lines[0].VoiceVerification,
			)
		}
	})
}

func TestAnsweredCallKeepsAudioAfterAnUnansweredProbe(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		silent := true
		objects := quectelVoiceObjects(true)
		provider, caller := newSilencingProvider(
			objects,
			func(dbus.ObjectPath, string) bool { return silent },
		)
		_, _ = timedSnapshot(t, provider)
		silent = false

		callPath := testCallPath(76)
		addCall(objects, callPath, 3)
		ringing, err := timedSnapshot(t, provider)
		if err != nil || len(ringing.Calls) != 1 {
			t.Fatalf("ringing snapshot calls = %+v, error = %v", ringing.Calls, err)
		}
		if _, err := provider.AnswerCall(t.Context(), domain.CallCommandRequest{
			RequestID: "answer",
			CallID:    ringing.Calls[0].ID,
		}); err != nil {
			t.Fatalf("AnswerCall() error = %v", err)
		}
		objects[callPath][callInterface]["State"] = dbus.MakeVariant(int32(4))
		caller.atResponses[quectelCallListQuery] =
			`+CLCC: 1,1,0,0,0,"+818012345678",145`

		time.Sleep(2 * time.Minute)
		active, err := timedSnapshot(t, provider)
		if err != nil || len(active.Calls) != 1 {
			t.Fatalf("active snapshot calls = %+v, error = %v", active.Calls, err)
		}
		if !active.Calls[0].MediaAvailable {
			t.Fatalf("answered call lost its audio: %+v", active.Calls[0])
		}
	})
}

func TestActiveCallCanStillBeHungUpAfterAnUnansweredRetry(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		silent := &atomic.Value{}
		silent.Store(func(command string) bool { return command == quectelPCMEnable })
		provider, caller := newSilencingProvider(
			quectelVoiceObjects(false),
			func(_ dbus.ObjectPath, command string) bool { return silent.Load().(func(string) bool)(command) },
		)
		go provider.RunModemRecovery(t.Context())
		_, _ = timedSnapshot(t, provider)
		caller.mu.Lock()
		caller.atResponses[quectelCallListQuery] =
			`+CLCC: 1,1,0,0,0,"+818012345678",145`
		caller.mu.Unlock()

		time.Sleep(2 * time.Minute)
		silent.Store(func(string) bool { return true })
		_, _ = timedSnapshot(t, provider)

		silent.Store(func(string) bool { return false })
		time.Sleep(30 * time.Second)
		snapshot, err := timedSnapshot(t, provider)
		if err != nil || len(snapshot.Calls) != 1 {
			t.Fatalf("active snapshot calls = %+v, error = %v", snapshot.Calls, err)
		}
		if !snapshot.Lines[0].Capabilities.HangupCall {
			t.Fatalf("active call cannot be hung up: %+v", snapshot.Lines[0].Capabilities)
		}
	})
}

func TestFirstSnapshotProjectsATCallObservedByVoiceProbe(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(false, true)
	properties := objects[testModemPath][modemInterface]
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelCallListQuery] =
		`+CLCC: 1,0,0,0,0,"+818012345678",145`
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Calls) != 1 {
		t.Fatalf("first snapshot calls = %+v, want observed AT call", snapshot.Calls)
	}
	if snapshot.Calls[0].LineID != snapshot.Lines[0].ID ||
		snapshot.Calls[0].StateCode != 4 {
		t.Fatalf("first snapshot AT call = %+v", snapshot.Calls[0])
	}
}

func TestDisabledVoiceControlRetainsEnumeratedModemManagerCall(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")
	callPath := testCallPath(91)
	addCall(objects, callPath, 4)

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,0`
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Calls) != 1 || len(snapshot.Lines[0].CallIDs) != 1 {
		t.Fatalf("disabled control discarded call truth: %+v", snapshot)
	}
	if snapshot.Lines[0].Capabilities.HangupCall {
		t.Fatalf("disabled control remained actionable: %+v", snapshot.Lines[0])
	}
}

func TestQuectelVoiceModelRebuildsWhenFirmwareChanges(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")
	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)

	first, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("first Snapshot() error = %v", err)
	}
	if !first.Lines[0].Capabilities.Dial {
		t.Fatalf("first line = %+v", first.Lines[0])
	}

	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A03M1G")
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,0`
	updated, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("updated Snapshot() error = %v", err)
	}
	if updated.Lines[0].Capabilities.Dial {
		t.Fatalf("updated line = %+v", updated.Lines[0])
	}
	assertATInvocationCount(t, caller.invocations(), quectelUSBVoiceQuery, 2)
	assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 1)
}

func TestQuectelVoiceModelReinitializesAfterModemReenumeration(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
	caller.atResponses[quectelPCMStatusQuery] = quectelPCMReadyStatus
	provider := newTestProvider(caller)

	first, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("first Snapshot() error = %v", err)
	}
	assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 1)

	reenumeratedPath := dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/42")
	objects[reenumeratedPath] = objects[testModemPath]
	delete(objects, testModemPath)

	second, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("second Snapshot() error = %v", err)
	}
	if first.Lines[0].ID != second.Lines[0].ID {
		t.Fatalf(
			"stable line identity changed after re-enumeration: %q != %q",
			first.Lines[0].ID,
			second.Lines[0].ID,
		)
	}
	if !second.Lines[0].Capabilities.Media {
		t.Fatalf("re-enumerated line = %+v", second.Lines[0])
	}
	assertATInvocationCount(t, caller.invocations(), quectelPCMEnable, 2)
	assertATInvocationCount(t, caller.invocations(), "AT+QPCMV=0", 0)
}

func assertATInvocationCount(
	t *testing.T,
	invocations []dbusInvocation,
	command string,
	want int,
) {
	t.Helper()
	count := 0
	for _, invocation := range invocations {
		if invocation.Method != modemInterface+".Command" || len(invocation.Args) == 0 {
			continue
		}
		if observed, ok := invocation.Args[0].(string); ok && observed == command {
			count++
		}
	}
	if count != want {
		t.Fatalf("AT command %q count = %d, want %d", command, count, want)
	}
}

func TestStartCallRejectsUnverifiedQuectelVoice(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("QDC507GLEFM21")

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,0`
	provider := newTestProvider(caller)
	lineID := ParseManagedObjects(objects, provider.ids).Lines[0].ID

	_, err := provider.StartCall(context.Background(), domain.StartCallRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-qdc-voice",
		LineID:                lineID,
		Number:                "+818012345678",
	})
	assertOperationError(t, err, domain.ErrorNotSupported, "start_call")
	for _, invocation := range caller.invocations() {
		if invocation.Method == voiceInterface+".CreateCall" {
			t.Fatal("unverified QDC line reached ModemManager CreateCall")
		}
	}
}

func TestIncomingCallCommandsRejectUnverifiedQuectelVoice(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	properties := objects[testModemPath][modemInterface]
	properties["Manufacturer"] = dbus.MakeVariant("QUALCOMM INCORPORATED")
	properties["Model"] = dbus.MakeVariant("QUECTEL Mobile Broadband Module")
	properties["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
	callPath := testCallPath(42)
	addCall(objects, callPath, 3)

	caller := newFakeCaller(objects)
	caller.owner = true
	caller.atResponses[quectelUSBVoiceQuery] =
		`+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,0`
	provider := newTestProvider(caller)
	callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

	_, err := provider.AnswerCall(context.Background(), domain.CallCommandRequest{
		RequestID: "request-qdc-answer",
		CallID:    callID,
	})
	assertOperationError(t, err, domain.ErrorNotSupported, "answer_call")
	for _, invocation := range caller.invocations() {
		if invocation.Method == callInterface+".Accept" {
			t.Fatal("unverified QDC call reached ModemManager Accept")
		}
	}
}
