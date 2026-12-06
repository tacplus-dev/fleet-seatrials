// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"google.golang.org/grpc"

	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
	tenantecho_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/tenantecho"
	trace_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/trace"
)

// Trace ids from tacplus's cross-test/fixtures/trace_id_vectors.json ("random 1", "random 2").
const (
	testTraceID  = "paJayzqos0_8ZJp_FJp3rg"
	otherTraceID = "Jp7xiQADgGIzqqKs6SJV9g"
)

// testTraceToken is a token-shaped value made here, unsigned: the client reads
// its trace id and verifies nothing (the gateway and eventbus do).
func testTraceToken(t *testing.T, claims map[string]any) string {
	t.Helper()
	part := func(v any) string {
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		return base64.RawURLEncoding.EncodeToString(b)
	}
	return part(map[string]string{"alg": "EdDSA", "kid": "test"}) + "." + part(claims) + "." +
		base64.RawURLEncoding.EncodeToString([]byte("not a signature"))
}

func claimsOf(id string) map[string]any {
	return map[string]any{"aud": "trace", "trace_id": id, "scope": "741kqltx", "requester": "/users/x", "iat": 1, "exp": 2}
}

// --trace-token-file comes before the command, as F or =F; TACPLUS_TRACE_TOKEN_FILE is its default.
func TestGlobalTraceFlag(t *testing.T) {
	t.Setenv(traceTokenFileEnv, "")
	for _, c := range []struct {
		args []string
		file string
		rest string
	}{
		{[]string{"ping", "--as", "a"}, "", "ping --as a"},
		{[]string{"--trace-token-file", "f", "ping", "x"}, "f", "ping x"},
		{[]string{"--trace-token-file=g", "record", "get"}, "g", "record get"},
		{[]string{"ping", "--trace-token-file", "f"}, "", "ping --trace-token-file f"}, // after the command it is the command's
	} {
		file, rest, err := globalTraceFlag(c.args)
		if err != nil || file != c.file || strings.Join(rest, " ") != c.rest {
			t.Errorf("globalTraceFlag(%q) = %q, %q, %v; want %q, %q", c.args, file, rest, err, c.file, c.rest)
		}
	}
	if _, _, err := globalTraceFlag([]string{"--trace-token-file"}); err == nil {
		t.Error("--trace-token-file with no file: no error")
	}
	t.Setenv(traceTokenFileEnv, "from-env")
	if file, _, _ := globalTraceFlag([]string{"ping"}); file != "from-env" {
		t.Errorf("%s: file %q", traceTokenFileEnv, file)
	}
	if file, _, _ := globalTraceFlag([]string{"--trace-token-file", "flag", "ping"}); file != "flag" {
		t.Errorf("the flag over %s: file %q", traceTokenFileEnv, file)
	}
}

// A token's trace id is its payload's trace_id; anything else is refused, and no refusal repeats the token.
func TestTraceIDOf(t *testing.T) {
	tok := testTraceToken(t, claimsOf(testTraceID))
	if id, err := traceIDOf(tok); err != nil || id != testTraceID {
		t.Fatalf("traceIDOf = %q, %v; want %q", id, err, testTraceID)
	}
	notAud := claimsOf(testTraceID)
	notAud["aud"] = "kernel"
	for name, bad := range map[string]string{
		"not a JWS":          "not-a-token",
		"payload not base64": "a.!!!.c",
		"payload not JSON":   "a." + base64.RawURLEncoding.EncodeToString([]byte("[1]")) + ".c",
		"an access token":    testTraceToken(t, notAud),
		"a short id":         testTraceToken(t, claimsOf("abc")),
		"a bad character":    testTraceToken(t, claimsOf("Zk3+_q9TmW0xR7vB2nL8cY")),
	} {
		_, err := traceIDOf(bad)
		if err == nil {
			t.Errorf("%s: no error", name)
			continue
		}
		if strings.Contains(err.Error(), bad) || strings.Contains(err.Error(), testTraceID) {
			t.Errorf("%s: the error repeats the token or its id: %v", name, err)
		}
	}
}

// The file's token attaches its id; a missing, empty or malformed file is refused, naming the file only.
func TestAttachTraceFrom(t *testing.T) {
	defer func() { attachedTrace = "" }()
	dir := t.TempDir()
	good, empty, bad := filepath.Join(dir, "good"), filepath.Join(dir, "empty"), filepath.Join(dir, "bad")
	os.WriteFile(good, []byte(testTraceToken(t, claimsOf(testTraceID))+"\n"), 0o600)
	os.WriteFile(empty, []byte("\n"), 0o600)
	os.WriteFile(bad, []byte("not-a-token-but-secret\n"), 0o600)
	if err := attachTraceFrom(good); err != nil || attachedTrace != testTraceID {
		t.Fatalf("attachTraceFrom = %v, attached %q", err, attachedTrace)
	}
	for _, f := range []string{filepath.Join(dir, "none"), empty, bad} {
		err := attachTraceFrom(f)
		if err == nil || !strings.Contains(err.Error(), f) || strings.Contains(err.Error(), "secret") {
			t.Errorf("attachTraceFrom(%s) = %v: want an error naming the file and not its content", f, err)
		}
	}
}

// Field 200 carries the id on every request message that has it; a message naming another trace is refused.
func TestWithTrace(t *testing.T) {
	ping := &tenantecho_pb.PingRequest{Message: "m"}
	if err := withTrace(ping, testTraceID); err != nil || ping.GetTraceId() != testTraceID {
		t.Fatalf("withTrace(PingRequest) = %v, trace_id %q", err, ping.GetTraceId())
	}
	if err := withTrace(ping, testTraceID); err != nil {
		t.Errorf("the same trace again: %v", err)
	}
	if err := withTrace(ping, otherTraceID); err == nil || strings.Contains(err.Error(), otherTraceID) {
		t.Errorf("another trace: %v; want a refusal that repeats no id", err)
	}
	req := &kernel_pb.TraceTokenRequest{}
	if err := withTrace(req, ""); err != nil || req.GetTraceId() != "" {
		t.Errorf("no trace: %v, trace_id %q", err, req.GetTraceId())
	}
	if err := withTrace("not a message", testTraceID); err != nil {
		t.Errorf("not a message: %v", err)
	}
	ev := &trace_pb.TraceEvent{} // trace_id is its field 1, not 200: left alone
	if err := withTrace(ev, testTraceID); err != nil || ev.GetTraceId() != "" {
		t.Errorf("TraceEvent: %v, trace_id %q", err, ev.GetTraceId())
	}
}

func TestTraceScope(t *testing.T) {
	for _, c := range []struct{ scope, tenant, want string }{
		{"tenant", "", ""}, {"tenant", "ewqybj38", "ewqybj38"}, {"platform", "", "platform"},
	} {
		if got, err := traceScope(c.scope, c.tenant); err != nil || got != c.want {
			t.Errorf("traceScope(%q, %q) = %q, %v; want %q", c.scope, c.tenant, got, err, c.want)
		}
	}
	for _, c := range [][2]string{{"platform", "741kqltx"}, {"all", ""}, {"", ""}} {
		if _, err := traceScope(c[0], c[1]); err == nil {
			t.Errorf("traceScope(%q, %q): no error", c[0], c[1])
		}
	}
}

func TestParseWatchUntil(t *testing.T) {
	marker := &trace_pb.TraceEvent{Kind: trace_pb.TraceEventKind_TRACE_EVENT_KIND_CROSSED_CONTEXT}
	for s, want := range map[string]watchUntil{
		"":                                   {},
		"3":                                  {count: 3},
		"crossed_context":                    {kind: marker.GetKind()},
		"TRACE_EVENT_KIND_INTERNAL_RESPONSE": {kind: trace_pb.TraceEventKind_TRACE_EVENT_KIND_INTERNAL_RESPONSE},
	} {
		if got, err := parseWatchUntil(s); err != nil || got != want {
			t.Errorf("parseWatchUntil(%q) = %+v, %v; want %+v", s, got, err, want)
		}
	}
	for _, s := range []string{"0", "-1", "UNSPECIFIED", "later"} {
		if _, err := parseWatchUntil(s); err == nil {
			t.Errorf("parseWatchUntil(%q): no error", s)
		}
	}
	u, _ := parseWatchUntil("CROSSED_CONTEXT")
	if u.done(1, &trace_pb.TraceEvent{}) || !u.done(2, marker) {
		t.Error("--until CROSSED_CONTEXT: done at the wrong event")
	}
	if n, _ := parseWatchUntil("2"); n.done(1, marker) || !n.done(2, &trace_pb.TraceEvent{}) {
		t.Error("--until 2: done at the wrong count")
	}
}

// stdout of f.
func captured(t *testing.T, f func() error) (string, error) {
	t.Helper()
	r, w, _ := os.Pipe()
	old := os.Stdout
	os.Stdout = w
	err := f()
	w.Close()
	os.Stdout = old
	var b bytes.Buffer
	io.Copy(&b, r)
	return b.String(), err
}

// trace start prints the token on stdout, or with --token-file writes it to a 0600 file and prints only its name.
func TestPrintTraceStart(t *testing.T) {
	tok := testTraceToken(t, claimsOf(testTraceID))
	resp := &kernel_pb.TraceTokenResponse{TraceToken: tok, TraceId: testTraceID, Scope: "741kqltx", Exp: 2}
	out, err := captured(t, func() error { return printTraceStart(resp, "") })
	var got map[string]any
	if err != nil || json.Unmarshal([]byte(out), &got) != nil || got["token"] != tok || got["trace_id"] != testTraceID {
		t.Fatalf("printTraceStart: %v, %s", err, out)
	}
	file := filepath.Join(t.TempDir(), "trace.token")
	os.WriteFile(file, []byte("an earlier one"), 0o644)
	out, err = captured(t, func() error { return printTraceStart(resp, file) })
	if err != nil || strings.Contains(out, tok) || !strings.Contains(out, file) {
		t.Fatalf("printTraceStart --token-file: %v, %s", err, out)
	}
	b, _ := os.ReadFile(file)
	st, _ := os.Stat(file)
	if strings.TrimSpace(string(b)) != tok || st.Mode().Perm() != 0o600 {
		t.Errorf("the token file: mode %v, holds the token: %v", st.Mode().Perm(), strings.TrimSpace(string(b)) == tok)
	}
}

// With a trace attached, the interceptor sends each request with field 200 set; a mismatch is refused before it leaves.
func TestTraceUnary(t *testing.T) {
	defer func() { attachedTrace = "" }()
	attachedTrace = testTraceID
	var sent *tenantecho_pb.PingRequest
	invoker := func(_ context.Context, _ string, req, _ any, _ *grpc.ClientConn, _ ...grpc.CallOption) error {
		sent = req.(*tenantecho_pb.PingRequest)
		return nil
	}
	if err := traceUnary(context.Background(), "/tenantecho.TenantEcho/Ping", &tenantecho_pb.PingRequest{}, nil, nil, invoker); err != nil {
		t.Fatal(err)
	}
	if sent.GetTraceId() != testTraceID {
		t.Errorf("sent trace_id %q, want %q", sent.GetTraceId(), testTraceID)
	}
	sent = nil
	if err := traceUnary(context.Background(), "/tenantecho.TenantEcho/Ping", &tenantecho_pb.PingRequest{TraceId: otherTraceID}, nil, nil, invoker); err == nil || sent != nil {
		t.Errorf("a request naming another trace: %v, sent %v", err, sent != nil)
	}
}
