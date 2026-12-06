// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protoreflect"

	eventbus_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/eventbus"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
	trace_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/trace"
)

// The event trace (#132, tacplus-dev/tacplus#265): a trace token is a
// kernel-signed capability for one trace (kernel#113). Holding it attaches a
// request to the trace; watching the trace needs it and a trace role (kernel's
// trace_roles), which eventbus asks kernel for (eventbus#63). A token is never
// logged or put in an error: `trace start` prints it on stdout only, or writes
// it to a 0600 file, and every other command reads it from a file.
//
//	seatrials trace start [--as NAME] [--tenant TID] [--scope tenant|platform] [--token-file F]
//	seatrials trace watch --token-file F [--as NAME] [--until KIND|N] [--timeout D]
//	seatrials --trace-token-file F COMMAND ...   # COMMAND's calls on the trace (or TACPLUS_TRACE_TOKEN_FILE)

// traceTokenFileEnv names the trace token file every command attaches its
// calls to, as --trace-token-file does.
const traceTokenFileEnv = "TACPLUS_TRACE_TOKEN_FILE"

// traceFieldNumber is field 200, trace_id, which tacplus puts in every
// request message (tacplus#265): each hop carries the trace id there.
const traceFieldNumber = 200

// attachedTrace is the trace id the calls of this run carry in field 200
// (--trace-token-file), "" for none. dial() attaches it.
var attachedTrace string

// globalTraceFlag takes --trace-token-file F (or =F) off the front of args,
// before the command. Unset, TACPLUS_TRACE_TOKEN_FILE names the file.
func globalTraceFlag(args []string) (file string, rest []string, err error) {
	file = os.Getenv(traceTokenFileEnv)
	for len(args) > 0 {
		switch a := args[0]; {
		case a == "--trace-token-file" || a == "-trace-token-file":
			if len(args) < 2 || args[1] == "" {
				return "", nil, errors.New("--trace-token-file needs a file")
			}
			file, args = args[1], args[2:]
		case strings.HasPrefix(a, "--trace-token-file="):
			file, args = strings.TrimPrefix(a, "--trace-token-file="), args[1:]
		default:
			return file, args, nil
		}
	}
	return file, args, nil
}

// readTraceToken is the trace token in file, trimmed. Errors name the file,
// never what it holds.
func readTraceToken(file string) (string, error) {
	b, err := os.ReadFile(file)
	if err != nil {
		return "", fmt.Errorf("trace token file %s: %w", file, err)
	}
	tok := strings.TrimSpace(string(b))
	if tok == "" {
		return "", fmt.Errorf("trace token file %s is empty", file)
	}
	return tok, nil
}

// traceIDOf is the trace id a trace token names: its payload's trace_id
// claim. The client does not verify the token (it holds no reason to trust
// it more than the hops do): the gateway and eventbus verify it against
// kernel's JWKS (tacplus#265's generated verifier), and every hop's generated
// validation refuses a malformed id. Errors never repeat the token.
func traceIDOf(tok string) (string, error) {
	parts := strings.Split(tok, ".")
	if len(parts) != 3 {
		return "", errors.New("not a trace token (a compact JWS: three parts)")
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return "", errors.New("not a trace token (its payload is not base64url)")
	}
	var claims struct {
		Aud     string `json:"aud"`
		TraceID string `json:"trace_id"`
	}
	if err := json.Unmarshal(payload, &claims); err != nil {
		return "", errors.New("not a trace token (its payload is not a JSON object)")
	}
	if claims.Aud != "trace" {
		return "", errors.New("not a trace token (its aud is not \"trace\")")
	}
	if !traceIDShaped(claims.TraceID) {
		return "", errors.New("not a trace token (its trace_id is not 22 base64url characters)")
	}
	return claims.TraceID, nil
}

// traceIDShaped: 22 characters of the base64url alphabet (tacplus#265). The
// entropy rule is the hops' generated validation's.
func traceIDShaped(id string) bool {
	if len(id) != 22 {
		return false
	}
	for _, c := range id {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

// attachTraceFrom reads file's token and attaches its trace id to every call
// this run makes (attachedTrace).
func attachTraceFrom(file string) error {
	tok, err := readTraceToken(file)
	if err != nil {
		return err
	}
	id, err := traceIDOf(tok)
	if err != nil {
		return fmt.Errorf("trace token file %s: %w", file, err)
	}
	attachedTrace = id
	return nil
}

// withTrace sets field 200 (trace_id) of msg to id, the way the gateway takes
// a gRPC leg's trace: the bare id in the request message (gateway
// ARCHITECTURE.md, Trace Pipeline). A message with no such field is left as
// it is; one that names another trace already is refused, as the gateway
// refuses a mismatch.
func withTrace(msg any, id string) error {
	m, ok := msg.(proto.Message)
	if !ok || id == "" {
		return nil
	}
	r := m.ProtoReflect()
	fd := r.Descriptor().Fields().ByNumber(traceFieldNumber)
	if fd == nil || fd.Name() != "trace_id" || fd.Kind() != protoreflect.StringKind || fd.IsList() {
		return nil
	}
	if cur := r.Get(fd).String(); cur != "" && cur != id {
		return fmt.Errorf("%s names another trace than --trace-token-file's", r.Descriptor().FullName())
	}
	r.Set(fd, protoreflect.ValueOfString(id))
	return nil
}

// traceInterceptors put attachedTrace into field 200 of every request message
// the connection sends: the command's own calls and the identity manager's
// token exchanges at kernel, which the command causes.
func traceInterceptors() []grpc.DialOption {
	return []grpc.DialOption{grpc.WithChainUnaryInterceptor(traceUnary), grpc.WithChainStreamInterceptor(traceStream)}
}

func traceUnary(ctx context.Context, method string, req, reply any, cc *grpc.ClientConn, invoker grpc.UnaryInvoker, opts ...grpc.CallOption) error {
	if err := withTrace(req, attachedTrace); err != nil {
		return err
	}
	return invoker(ctx, method, req, reply, cc, opts...)
}

func traceStream(ctx context.Context, desc *grpc.StreamDesc, cc *grpc.ClientConn, method string, streamer grpc.Streamer, opts ...grpc.CallOption) (grpc.ClientStream, error) {
	s, err := streamer(ctx, desc, cc, method, opts...)
	if err != nil {
		return nil, err
	}
	return tracedStream{s}, nil
}

type tracedStream struct{ grpc.ClientStream }

func (s tracedStream) SendMsg(m any) error {
	if err := withTrace(m, attachedTrace); err != nil {
		return err
	}
	return s.ClientStream.SendMsg(m)
}

// ---------------------------------------------------------------- trace start

// traceScope is MintTraceToken's scope for --scope and --tenant: empty (the
// caller's own tenant, its token's tid claim) or a tid for tenant, "platform"
// for platform (kernel grants another tenant's, or the platform's, to the
// platform trace role only).
func traceScope(scope, tenant string) (string, error) {
	switch scope {
	case "tenant":
		return tenant, nil
	case "platform":
		if tenant != "" {
			return "", errors.New("--tenant names a tenant: --scope platform traces every tenant")
		}
		return "platform", nil
	}
	return "", fmt.Errorf("scope %q is not tenant or platform", scope)
}

// traceStart asks kernel for a trace token (UserMint.MintTraceToken) and
// prints {trace_id, token, scope, exp}; with --token-file the token goes to
// that file (0600) instead, and the answer names the file.
func traceStart(args []string) error {
	fs := flag.NewFlagSet("trace start", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	tenant := fs.String("tenant", "", "the tenant traced, its tid (unset: the credential's own tenant; another needs the platform trace role)")
	scope := fs.String("scope", "tenant", "tenant (one tenant's hops) or platform (every tenant's: the platform trace role)")
	tokenFile := fs.String("token-file", "", "write the token to this file (0600) instead of printing it")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return errors.New("usage: seatrials trace start [--as NAME] [--tenant TID] [--scope tenant|platform] [--token-file F]")
	}
	sc, err := traceScope(*scope, *tenant)
	if err != nil {
		return err
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().UserMintClient().MintTraceToken(ctx, &kernel_pb.TraceTokenRequest{Scope: sc})
	if err != nil {
		return err
	}
	return printTraceStart(resp, *tokenFile)
}

func printTraceStart(resp *kernel_pb.TraceTokenResponse, tokenFile string) error {
	out := map[string]any{"trace_id": resp.GetTraceId(), "scope": resp.GetScope(), "exp": resp.GetExp()}
	if tokenFile == "" {
		out["token"] = resp.GetTraceToken()
		printJSON(out)
		return nil
	}
	if err := writeSecretFile(tokenFile, resp.GetTraceToken()+"\n"); err != nil {
		return err
	}
	out["token_file"] = tokenFile
	printJSON(out)
	return nil
}

// writeSecretFile writes data to path, mode 0600 whatever umask or an earlier
// file's mode was.
func writeSecretFile(path, data string) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if err := f.Chmod(0o600); err != nil {
		f.Close()
		return err
	}
	if _, err := f.WriteString(data); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// ---------------------------------------------------------------- trace watch

// traceKinds are the trace event kinds by their short names.
var traceKinds = map[string]trace_pb.TraceEventKind{
	"EXTERNAL_REQUEST":  trace_pb.TraceEventKind_TRACE_EVENT_KIND_EXTERNAL_REQUEST,
	"EXTERNAL_RESPONSE": trace_pb.TraceEventKind_TRACE_EVENT_KIND_EXTERNAL_RESPONSE,
	"INTERNAL_REQUEST":  trace_pb.TraceEventKind_TRACE_EVENT_KIND_INTERNAL_REQUEST,
	"INTERNAL_RESPONSE": trace_pb.TraceEventKind_TRACE_EVENT_KIND_INTERNAL_RESPONSE,
	"CROSSED_CONTEXT":   trace_pb.TraceEventKind_TRACE_EVENT_KIND_CROSSED_CONTEXT,
}

// watchUntil is when `trace watch` is done: after count events (the first,
// the trace id alone, counted), or at the first event of kind; neither set,
// the stream runs until --timeout or the server ends it.
type watchUntil struct {
	count int
	kind  trace_pb.TraceEventKind
}

func parseWatchUntil(s string) (watchUntil, error) {
	if s == "" {
		return watchUntil{}, nil
	}
	if n, err := strconv.Atoi(s); err == nil {
		if n < 1 {
			return watchUntil{}, fmt.Errorf("--until %d: a count is 1 or more", n)
		}
		return watchUntil{count: n}, nil
	}
	k, ok := traceKinds[strings.TrimPrefix(strings.ToUpper(s), "TRACE_EVENT_KIND_")]
	if !ok {
		return watchUntil{}, fmt.Errorf("--until %q is neither a count nor a trace event kind (EXTERNAL_REQUEST, EXTERNAL_RESPONSE, INTERNAL_REQUEST, INTERNAL_RESPONSE, CROSSED_CONTEXT)", s)
	}
	return watchUntil{kind: k}, nil
}

func (u watchUntil) set() bool { return u.count > 0 || u.kind != 0 }

func (u watchUntil) done(n int, ev *trace_pb.TraceEvent) bool {
	return (u.count > 0 && n >= u.count) || (u.kind != 0 && ev.GetKind() == u.kind)
}

// traceWatchEnd is `trace watch`'s last line: how the stream ended.
type traceWatchEnd struct {
	Ended   string  `json:"ended"` // until, timeout, stopped (a signal) or server
	Code    string  `json:"code,omitempty"`
	Message string  `json:"message,omitempty"`
	Events  int     `json:"events"`
	Seconds float64 `json:"seconds"`
	Error   string  `json:"error,omitempty"`
}

// traceWatch watches the trace a token names (eventbus TraceSession.
// SubscribeTrace): each event a JSON line as it comes (the first, the trace id
// alone; a hop in another tenant than a tenant-scoped watch's only as a
// CROSSED_CONTEXT marker), then a line saying how it ended. It exits 0 once
// --until is met, or, with no --until, when --timeout, a signal or the server
// (OK) ends it; 1 otherwise (a refusal, the server ending it first).
func traceWatch(args []string) error {
	fs := flag.NewFlagSet("trace watch", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name (the watcher: it needs a trace role covering the token's scope)")
	tokenFile := fs.String("token-file", "", "the file holding the trace token")
	untilFlag := fs.String("until", "", "stop after N events (the first, the trace id alone, counted), or at the first event of KIND")
	timeout := fs.Duration("timeout", time.Minute, "stop once the stream has been open this long")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 || *tokenFile == "" {
		return errors.New("usage: seatrials trace watch --token-file F [--as NAME] [--until KIND|N] [--timeout D]")
	}
	until, err := parseWatchUntil(*untilFlag)
	if err != nil {
		return err
	}
	tok, err := readTraceToken(*tokenFile)
	if err != nil {
		return err
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(sigs)
	stopped := make(chan struct{})
	go func() {
		select {
		case <-sigs:
			close(stopped)
			cancel()
		case <-ctx.Done():
		}
	}()
	opened := time.Now()
	stream, err := m.Grpc().Clients().Services().TraceSessionClient().SubscribeTrace(ctx, &eventbus_pb.WatchTraceRequest{TraceToken: tok})
	if err != nil {
		return err
	}
	end := traceWatchEnd{}
	for {
		ev, err := stream.Recv()
		if err != nil {
			end.Seconds = time.Since(opened).Seconds()
			st := status.Convert(err)
			select {
			case <-stopped:
				end.Ended = "stopped"
			default:
				switch {
				case errors.Is(err, io.EOF):
					end.Ended, end.Code = "server", "OK"
				case ctx.Err() != nil:
					end.Ended, end.Code = "timeout", st.Code().String()
				default:
					end.Ended, end.Code, end.Message = "server", st.Code().String(), st.Message()
					end.Error = err.Error()
				}
			}
			if until.set() && end.Error == "" {
				end.Error = fmt.Sprintf("the stream ended (%s) before --until %s was met", end.Ended, *untilFlag)
			}
			printLine(end)
			if end.Error != "" {
				return errPrinted
			}
			return nil
		}
		end.Events++
		b, err := protojson.MarshalOptions{UseProtoNames: true}.Marshal(ev)
		if err != nil {
			return err
		}
		fmt.Println(string(b))
		if until.done(end.Events, ev) {
			end.Ended, end.Seconds = "until", time.Since(opened).Seconds()
			printLine(end)
			return nil
		}
	}
}

// printLine prints v as one line of JSON (a stream's lines, one value each).
func printLine(v any) {
	b, _ := json.Marshal(v)
	fmt.Println(string(b))
}

func trace(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: seatrials trace start|watch ...")
	}
	switch args[0] {
	case "start":
		return traceStart(args[1:])
	case "watch":
		return traceWatch(args[1:])
	}
	return fmt.Errorf("unknown trace command %q", args[0])
}
