// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"strconv"
	"strings"
	"time"

	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"

	sm "github.com/tacplus-dev/fleet-seatrials/client/tacplus/c2sm"
	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/chassis/client_im"
	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/chassis/token"
	tenantecho_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/tenantecho"
)

// The record plane and PingPeer, through tenantecho's test surface
// (tacplus-dev/tenantecho#19): the functional suite's record, member, stream,
// redo and cross-tenant-service items (deploy/e2e-rpc.sh). Each record call is
// one call of stratum's record plane on the routed tenant's store, at a level
// that picks tenantecho's record type (memory, local or remote), and a refusal
// is the plane's own code and message.

// errPrinted is an error a command has already printed, as JSON with more
// than the error in it: main exits 1 and prints nothing more.
var errPrinted = errors.New("printed")

// levels are the record levels by their flag names.
var levels = map[string]tenantecho_pb.RecordLevel{
	"memory": tenantecho_pb.RecordLevel_RECORD_LEVEL_MEMORY,
	"local":  tenantecho_pb.RecordLevel_RECORD_LEVEL_LOCAL,
	"remote": tenantecho_pb.RecordLevel_RECORD_LEVEL_REMOTE,
}

func parseLevel(s string) (tenantecho_pb.RecordLevel, error) {
	l, ok := levels[s]
	if !ok {
		return 0, fmt.Errorf("level %q is not memory, local or remote", s)
	}
	return l, nil
}

// applyVerbs are Apply's verbs by the names the record subcommands have.
var applyVerbs = map[string]tenantecho_pb.RecordApplyVerb{
	"put":                  tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_PUT,
	"insert-if-absent":     tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_INSERT_IF_ABSENT,
	"replace-if-unchanged": tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_REPLACE_IF_UNCHANGED,
}

// parseApplyOp reads one op of `record apply`: VERB:LEVEL:KEY=VALUE, and for
// replace-if-unchanged VERB:LEVEL:KEY=VALUE@REVISION, the revision read.
func parseApplyOp(s string) (*tenantecho_pb.RecordApplyOp, error) {
	parts := strings.SplitN(s, ":", 3)
	if len(parts) != 3 {
		return nil, fmt.Errorf("op %q is not VERB:LEVEL:KEY=VALUE", s)
	}
	verb, ok := applyVerbs[parts[0]]
	if !ok {
		return nil, fmt.Errorf("op %q: verb %q is not put, insert-if-absent or replace-if-unchanged", s, parts[0])
	}
	level, err := parseLevel(parts[1])
	if err != nil {
		return nil, fmt.Errorf("op %q: %w", s, err)
	}
	key, value, ok := strings.Cut(parts[2], "=")
	if !ok || key == "" {
		return nil, fmt.Errorf("op %q is not VERB:LEVEL:KEY=VALUE", s)
	}
	op := &tenantecho_pb.RecordApplyOp{Verb: verb, Level: level, Key: key, Value: value}
	if verb == tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_REPLACE_IF_UNCHANGED {
		at := strings.LastIndex(value, "@")
		if at < 0 {
			return nil, fmt.Errorf("op %q: replace-if-unchanged needs KEY=VALUE@REVISION", s)
		}
		rev, err := strconv.ParseInt(value[at+1:], 10, 64)
		if err != nil {
			return nil, fmt.Errorf("op %q: revision %q is not a number", s, value[at+1:])
		}
		op.Value, op.ExpectedRevision = value[:at], rev
	}
	return op, nil
}

// recordFlags are every record subcommand's flags: the credential, the route
// field and the level.
type recordFlags struct {
	fs     *flag.FlagSet
	as     *string
	tenant *string
	level  *string
}

func newRecordFlags(name string) recordFlags {
	fs := flag.NewFlagSet("record "+name, flag.ContinueOnError)
	return recordFlags{
		fs:     fs,
		as:     fs.String("as", "root", "credential name"),
		tenant: fs.String("tenant", "", "the target tenant's tid, the route field (unset: the credential's own tenant's, its token's tid claim)"),
		level:  fs.String("level", "memory", "the record type's durability level: memory, local or remote"),
	}
}

// parse reads args, which must leave n positional arguments, and the level.
func (f recordFlags) parse(args []string, n int, usage string) (tenantecho_pb.RecordLevel, error) {
	if err := f.fs.Parse(args); err != nil {
		return 0, err
	}
	if f.fs.NArg() != n {
		return 0, errors.New("usage: seatrials record " + usage)
	}
	return parseLevel(*f.level)
}

// echo is the service manager of the flags' credential.
func (f recordFlags) echo() (*sm.ServiceManager, func(), error) { return manager(*f.as) }

func record(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: seatrials record put|get|insert-if-absent|replace-if-unchanged|apply|watch ...")
	}
	switch args[0] {
	case "put":
		return recordPut(args[1:])
	case "get":
		return recordGet(args[1:])
	case "insert-if-absent":
		return recordInsertIfAbsent(args[1:])
	case "replace-if-unchanged":
		return recordReplaceIfUnchanged(args[1:])
	case "apply":
		return recordApply(args[1:])
	case "watch":
		return recordWatch(args[1:])
	}
	return fmt.Errorf("unknown record command %q", args[0])
}

func recordPut(args []string) error {
	f := newRecordFlags("put")
	level, err := f.parse(args, 2, "put [--as NAME] [--tenant TID] [--level L] KEY VALUE")
	if err != nil {
		return err
	}
	m, done, err := f.echo()
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().ExecuteRecordPut(ctx, &tenantecho_pb.RecordPutRequest{
		Tenant: routeTenant(*f.tenant, *f.as), Level: level, Key: f.fs.Arg(0), Value: f.fs.Arg(1),
	})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// recordGet prints the record, or found: false when the tenant's store has no such key.
func recordGet(args []string) error {
	f := newRecordFlags("get")
	level, err := f.parse(args, 1, "get [--as NAME] [--tenant TID] [--level L] KEY")
	if err != nil {
		return err
	}
	m, done, err := f.echo()
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().GetRecord(ctx, &tenantecho_pb.RecordGetRequest{
		Tenant: routeTenant(*f.tenant, *f.as), Level: level, Key: f.fs.Arg(0),
	})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// recordInsertIfAbsent writes the record if its key is absent: AlreadyExists when present.
func recordInsertIfAbsent(args []string) error {
	f := newRecordFlags("insert-if-absent")
	level, err := f.parse(args, 2, "insert-if-absent [--as NAME] [--tenant TID] [--level L] KEY VALUE")
	if err != nil {
		return err
	}
	m, done, err := f.echo()
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().ExecuteRecordInsertIfAbsent(ctx, &tenantecho_pb.RecordInsertIfAbsentRequest{
		Tenant: routeTenant(*f.tenant, *f.as), Level: level, Key: f.fs.Arg(0), Value: f.fs.Arg(1),
	})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// recordReplaceIfUnchanged rewrites the record if it is still at --revision:
// Aborted when it changed since, NotFound when absent.
func recordReplaceIfUnchanged(args []string) error {
	f := newRecordFlags("replace-if-unchanged")
	revision := f.fs.Int64("revision", 0, "the revision read, which the record must still be at")
	level, err := f.parse(args, 2, "replace-if-unchanged [--as NAME] [--tenant TID] [--level L] --revision N KEY VALUE")
	if err != nil {
		return err
	}
	m, done, err := f.echo()
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().ExecuteRecordReplaceIfUnchanged(ctx, &tenantecho_pb.RecordReplaceIfUnchangedRequest{
		Tenant: routeTenant(*f.tenant, *f.as), Level: level, Key: f.fs.Arg(0), Value: f.fs.Arg(1), ExpectedRevision: *revision,
	})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// recordApply writes its ops, across record types, all or none: each op is
// VERB:LEVEL:KEY=VALUE[@REVISION] (parseApplyOp). It prints the ops' new
// revisions in the order given.
func recordApply(args []string) error {
	f := newRecordFlags("apply")
	if err := f.fs.Parse(args); err != nil {
		return err
	}
	if f.fs.NArg() == 0 {
		return errors.New("usage: seatrials record apply [--as NAME] [--tenant TID] VERB:LEVEL:KEY=VALUE[@REVISION]...")
	}
	req := &tenantecho_pb.RecordApplyRequest{Tenant: routeTenant(*f.tenant, *f.as)}
	for _, s := range f.fs.Args() {
		op, err := parseApplyOp(s)
		if err != nil {
			return err
		}
		req.Ops = append(req.Ops, op)
	}
	m, done, err := f.echo()
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().ExecuteRecordApply(ctx, req)
	if err != nil {
		return err
	}
	return printProto(resp)
}

// watchResult is what `record watch` prints: the changes it received, in
// order, and how the stream ended. With an error, main's exit status is 1.
type watchResult struct {
	Changes []json.RawMessage `json:"changes"`
	// Ended is "until" (the --until key's change came), "count" (--count
	// changes came), "server" (the server ended the stream: Code and Message
	// are its status, OK for a clean end) or "timeout" (--timeout passed with
	// the stream still open).
	Ended   string  `json:"ended"`
	Code    string  `json:"code,omitempty"`
	Message string  `json:"message,omitempty"`
	Seconds float64 `json:"seconds"` // from the stream's open to its end
	// TokenExpiresIn is, with --ttl, the seconds from the stream's open to
	// the expiry of the token it was opened with (its exp claim).
	TokenExpiresIn *float64 `json:"token_expires_in,omitempty"`
	Error          string   `json:"error,omitempty"`
}

// recordWatch relays the level's record changes from --from (0: a snapshot,
// then the changes) until the --until key's change, --count changes, the
// server's end of the stream or --timeout. With --ttl it opens the stream with
// a token of its own that kernel mints to expire in that many seconds (the
// cred pair's MintClientToken exp), never the one login saved, so the server's
// end of the stream at the token's expiry shows (the suite's
// streams/end-at-token-expiry).
func recordWatch(args []string) error {
	f := newRecordFlags("watch")
	from := f.fs.Int64("from", 0, "the revision to resume after (0: a snapshot of every entry, then the changes)")
	until := f.fs.String("until", "", "stop once a change of this key comes")
	count := f.fs.Int("count", 0, "stop after this many changes (0: no limit)")
	timeout := f.fs.Duration("timeout", time.Minute, "stop, with an error, once the stream has been open this long")
	ttl := f.fs.Int64("ttl", 0, "open the stream with a fresh token that expires in this many seconds (0: the saved login's)")
	level, err := f.parse(args, 0, "watch [--as NAME] [--tenant TID] [--level L] [--from REV] [--until KEY] [--count N] [--timeout D] [--ttl SECONDS]")
	if err != nil {
		return err
	}
	var m *sm.ServiceManager
	var done func()
	var exp int64
	if *ttl > 0 {
		m, done, exp, err = shortManager(*f.as, *ttl)
	} else {
		m, done, err = f.echo()
	}
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	opened := time.Now()
	var expiresIn *float64
	if exp > 0 {
		in := time.Unix(exp, 0).Sub(opened).Seconds()
		expiresIn = &in
	}
	stream, err := m.Grpc().Clients().Services().TenantEchoClient().SubscribeRecordChanges(ctx, &tenantecho_pb.RecordChangesRequest{
		Tenant: routeTenant(*f.tenant, *f.as), Level: level, FromRevision: *from,
	})
	if err != nil {
		return err
	}
	res := watchResult{Changes: []json.RawMessage{}, TokenExpiresIn: expiresIn}
	for {
		change, err := stream.Recv()
		if err != nil {
			res.Seconds = time.Since(opened).Seconds()
			st := status.Convert(err)
			switch {
			case errors.Is(err, io.EOF):
				res.Ended, res.Code = "server", "OK"
				res.Error = "the server ended the stream (OK) before the watch was done"
			case ctx.Err() != nil:
				res.Ended, res.Code = "timeout", st.Code().String()
				res.Error = fmt.Sprintf("the stream was still open after %s", *timeout)
			default:
				res.Ended, res.Code, res.Message = "server", st.Code().String(), st.Message()
				res.Error = err.Error()
			}
			printJSON(res)
			return errPrinted
		}
		b, err := protojson.MarshalOptions{UseProtoNames: true, EmitUnpopulated: true}.Marshal(change)
		if err != nil {
			return err
		}
		res.Changes = append(res.Changes, b)
		if (*until != "" && change.GetKey() == *until) || (*count > 0 && len(res.Changes) >= *count) {
			res.Seconds = time.Since(opened).Seconds()
			res.Ended = "count"
			if *until != "" && change.GetKey() == *until {
				res.Ended = "until"
			}
			printJSON(res)
			return nil
		}
	}
}

// shortManager is manager(name) with a token of its own, which kernel mints
// to expire ttl seconds from now, and every token exchanged from it no later
// (kernel caps an exchange at its input's exp). The saved login is neither
// read nor written. It returns that token's exp claim too.
func shortManager(name string, ttl int64) (*sm.ServiceManager, func(), int64, error) {
	conn, err := dial()
	if err != nil {
		return nil, nil, 0, err
	}
	im := client_im.New(conn, credPairSource{name: name, exp: time.Now().Unix() + ttl})
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if _, err := im.EnsureAuthenticated(ctx); err != nil {
		conn.Close()
		return nil, nil, 0, err
	}
	parsed, err := token.ParseToken(im.RefreshToken())
	if err != nil {
		conn.Close()
		return nil, nil, 0, fmt.Errorf("reading the short-lived token: %w", err)
	}
	tokenFor := func(service string) func() (string, error) {
		return func() (string, error) { return im.GetTokenFor(service) }
	}
	return sm.NewWithTokenProviderFor(conn, tokenFor), func() { conn.Close() }, parsed.GetExpiration(), nil
}

// pingPeer asks the routed tenant's tenantecho to ping PEER_TID's tenantecho
// over S2S, as itself, and prints what that call got: its code (7,
// PermissionDenied, for another tenant), its message, and who served it.
func pingPeer(args []string) error {
	fs := flag.NewFlagSet("pingpeer", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	tenant := fs.String("tenant", "", "the target tenant's tid, the route field: whose tenantecho makes the peer call (unset: the credential's own tenant's)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return errors.New("usage: seatrials pingpeer [--as NAME] [--tenant TID] PEER_TID")
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().PingPeer(ctx, &tenantecho_pb.PingPeerRequest{
		Tenant: routeTenant(*tenant, *as), PeerTenant: fs.Arg(0),
	})
	if err != nil {
		return err
	}
	return printProto(resp)
}
