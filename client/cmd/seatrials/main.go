// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

// seatrials is the local client of the proof fleet. It authenticates with a
// credential pair (an EC key whose public JWK the fleet's config holds),
// exchanges a signed proof for a kernel-minted token through the gateway, and
// calls the fleet's client-facing services with it.
//
//	seatrials keygen [--tenant NS] [--tenant-admin | --grant TOKEN ...] NAME     # prints the cred_pair to configure
//	seatrials login  [--as NAME]                                          # proof → token (~/.seatrials/NAME.token)
//	seatrials context push DIR [--as NAME] [--tenant]                     # replace a doppelganger context with DIR's Markdown
//	seatrials ask QUESTION [--as NAME] [--session ID] [--context TEXT]... # ask; --session continues an earlier one
//	seatrials tenant create [--as root] [--if-missing] [--no-ceiling] NAMESPACE # --if-missing: a tenant that exists is no error
//	seatrials tenant cred [--as root] [--replace] NAMESPACE CREDNAME       # installs CREDNAME's pair under the tenant
//	seatrials tenant config get [--as NAME] NAMESPACE FILE                 # saves the tenant config as protojson (0600)
//	seatrials tenant config put [--as NAME] NAMESPACE FILE                 # replaces the tenant config with FILE's config
//	seatrials tenant admin [--as root] /tenants/NAME CREDNAME              # bootstraps the first admin pair once
//	seatrials tenant settings-writer [--as NAME] /tenants/NAME CREDNAME    # rotates the tenant's settings-write pair
//	seatrials tenant settings [--as NAME] [--tenant TID] FILE              # writes the kernel sign-in settings in FILE
//	seatrials tenant delete [--as root] NAMESPACE
//	seatrials tenant list [--as root] PARENT                               # PARENT's immediate child tenants ("/" the top-level ones)
//	seatrials ping MESSAGE [--as NAME] [--tenant TID]                      # --tenant: the route field, whose instance answers (default: its own tenant's tid)
//	seatrials pingpigeon MESSAGE [--as NAME] [--tenant TID] [--keep]
//	seatrials trackrecord [--as NAME] [--tenant TID]                       # doppelganger's panel track record, a read
//	seatrials record put|insert-if-absent [--as NAME] [--tenant TID] [--level memory|local|remote] KEY VALUE
//	seatrials record get [--as NAME] [--tenant TID] [--level L] KEY        # found: false for a key the store has not
//	seatrials record replace-if-unchanged [...] --revision N KEY VALUE    # only if the record is still at revision N
//	seatrials record apply [--as NAME] [--tenant TID] VERB:LEVEL:KEY=VALUE[@REVISION]... # all or none, across types
//	seatrials record watch [...] [--from REV] [--until KEY] [--count N] [--timeout D] [--ttl SECONDS]
//	seatrials pingpeer [--as NAME] [--tenant TID] PEER_TID                 # the tenant's tenantecho pings PEER_TID's over S2S
//	seatrials ask QUESTION [--as NAME] [--context TEXT]...
//	seatrials trace start [--as NAME] [--tenant TID] [--scope tenant|platform] [--token-file F] # a trace token (trace.go)
//	seatrials trace watch --token-file F [--as NAME] [--until KIND|N] [--timeout D]          # the trace's events, a JSON line each
//	seatrials --trace-token-file F COMMAND ...                            # COMMAND's calls on the trace (or TACPLUS_TRACE_TOKEN_FILE)
//
// Every command prints JSON. Keys and tokens live in ~/.seatrials (0600), or
// in SEATRIALS_HOME when it is set (the pipeline's client-steps job, #77).
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"

	sm "github.com/tacplus-dev/fleet-seatrials/client/tacplus/c2sm"
	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/chassis/client_im"
	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/chassis/key"
	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/chassis/token"
	credentials_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/common/credentials"
	entitlements_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/entitlements"
	tenant_config_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/tenant_config"
	doppelganger_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/doppelganger"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
	tenantecho_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/tenantecho"
	jwk_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/jwk"
	key_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/key"
	token_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/token"
	tokenrequest_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/tokenrequest"
)

var (
	gateway = envOr("SEATRIALS_GATEWAY", "seatrials.tacplus.dev:443")
	caFile  = envOr("SEATRIALS_CA", "")
)

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

// tenantAdminGrants is what a tenant's cred pair may hold: read and replace
// its own tenant config. It is also the ceiling `tenant create` gives a tenant.
var tenantAdminGrants = []string{
	"KERNEL_TENANT_ADMIN_GET_TENANT_CONFIG",
	"KERNEL_TENANT_ADMIN_UPDATE_TENANT_CONFIG",
	// The tenant's shared doppelganger context is the tenant admin's to set.
	"DOPPELGANGER_DOPPELGANGER_UPDATE_TENANT_CONTEXT",
}

// tenantFirstAdminGrants lets the first admin read the tenant's pairs and
// delegate the two exact slice grants to settings-T with UpdateTenantGrants.
var tenantFirstAdminGrants = []string{
	"KERNEL_TENANT_ADMIN_GET_TENANT_CONFIG",
	"KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS",
	createSliceGrant,
	updateSliceGrant,
}

func main() {
	if err := run(os.Args[1:]); errors.Is(err, errPrinted) {
		os.Exit(1)
	} else if err != nil {
		printJSON(map[string]string{"error": err.Error()})
		os.Exit(1)
	}
}

func run(args []string) error {
	traceFile, args, err := globalTraceFlag(args)
	if err != nil {
		return err
	}
	if len(args) == 0 {
		return errors.New("usage: seatrials [--trace-token-file F] keygen|login|tenant|ping|pingpigeon|pingpeer|record|trackrecord|context|ask|trace ...")
	}
	// The trace commands make and watch a trace; they are not on one.
	if traceFile != "" && args[0] != "trace" {
		if err := attachTraceFrom(traceFile); err != nil {
			return err
		}
	}
	switch args[0] {
	case "trace":
		return trace(args[1:])
	case "keygen":
		return keygen(args[1:])
	case "login":
		return login(args[1:])
	case "tenant":
		if len(args) < 2 {
			return errors.New("usage: seatrials tenant create|delete|cred|config|admin|list|settings-writer|settings ...")
		}
		switch args[1] {
		case "create":
			return tenantCreate(args[2:])
		case "cred":
			return tenantCred(args[2:])
		case "config":
			if len(args) >= 3 {
				switch args[2] {
				case "get", "put":
					return tenantConfig(args[2], args[3:])
				}
			}
			return errors.New("usage: seatrials tenant config get|put [--as NAME] NAMESPACE FILE")
		case "admin":
			return tenantAdmin(args[2:])
		case "settings-writer":
			return tenantSettingsWriter(args[2:])
		case "settings":
			return tenantSettings(args[2:])
		case "delete":
			return tenantDelete(args[2:])
		case "list":
			return tenantList(args[2:])
		}
		return fmt.Errorf("unknown tenant command %q", args[1])
	case "pingpigeon":
		return pingPigeon(args[1:])
	case "ping":
		return ping(args[1:])
	case "pingpeer":
		return pingPeer(args[1:])
	case "record":
		return record(args[1:])
	case "trackrecord":
		return trackRecord(args[1:])
	case "context":
		if len(args) < 2 || args[1] != "push" {
			return errors.New("usage: seatrials context push DIR [--as NAME] [--tenant]")
		}
		return contextPush(args[2:])
	case "ask":
		return ask(args[1:])
	}
	return fmt.Errorf("unknown command %q", args[0])
}

// ---------------------------------------------------------------- credentials

func home() (string, error) {
	d := os.Getenv("SEATRIALS_HOME")
	if d == "" {
		h, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		d = filepath.Join(h, ".seatrials")
	}
	return d, os.MkdirAll(d, 0o700)
}

type credFile struct {
	Key     json.RawMessage `json:"key"`  // sys/key.Key as protojson (private)
	Pair    json.RawMessage `json:"pair"` // common/credentials.CredPair as protojson (public)
	PairID  string          `json:"pair_id"`
	Tenant  string          `json:"tenant"`
	Created int64           `json:"created"`
}

func loadCred(name string) (*credFile, *key.ImmutableKey, error) {
	d, err := home()
	if err != nil {
		return nil, nil, err
	}
	data, err := os.ReadFile(filepath.Join(d, name+".cred.json"))
	if err != nil {
		return nil, nil, fmt.Errorf("no credential %q: run seatrials keygen %s (%w)", name, name, err)
	}
	var cf credFile
	if err := json.Unmarshal(data, &cf); err != nil {
		return nil, nil, err
	}
	var k key_pb.Key
	if err := protojson.Unmarshal(cf.Key, &k); err != nil {
		return nil, nil, err
	}
	ik, err := key.NewImmutableKey(&k)
	if err != nil {
		return nil, nil, err
	}
	return &cf, ik, nil
}

type stringList []string

func (s *stringList) String() string     { return fmt.Sprint(*s) }
func (s *stringList) Set(v string) error { *s = append(*s, v); return nil }

// keygen makes a credential pair: the private key stays in ~/.seatrials, the
// public half is printed as the cred_pair the fleet config (operator.yaml
// root_cred_pairs, or a tenant's kernel.cred_pairs) must carry.
func keygen(args []string) error {
	fs := flag.NewFlagSet("keygen", flag.ContinueOnError)
	tenant := fs.String("tenant", "/", `owning tenant namespace: "/" for the root pair, or /tenants/<name>`)
	firstAdmin := fs.Bool("tenant-admin", false, "make the tenant's first admin pair to install its settings writer")
	var grants stringList
	fs.Var(&grants, "grant", "entitlement grant token (repeatable); default KERNEL_ANY for the root pair, the tenant's own config admin otherwise")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return errors.New("usage: seatrials keygen [--tenant NS] [--tenant-admin | --grant TOKEN ...] NAME")
	}
	if *firstAdmin {
		if len(grants) != 0 {
			return errors.New("--tenant-admin cannot be combined with --grant")
		}
		if *tenant == "/" || *tenant == "" {
			return errors.New("--tenant-admin needs a non-root --tenant")
		}
		grants = tenantFirstAdminGrants
	}
	name := fs.Arg(0)
	pairJSON, file, err := generateCredential(name, *tenant, grants)
	if err != nil {
		return err
	}
	// The public half, as the config wants it.
	var pairMap map[string]any
	_ = json.Unmarshal(pairJSON, &pairMap)
	printJSON(map[string]any{"credential": name, "file": file, "cred_pair": pairMap})
	return nil
}

// generateCredential keeps the private key in the credential file. Callers
// get the public pair in config form and the path keygen reports.
func generateCredential(name, tenant string, grants []string) (json.RawMessage, string, error) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, "", err
	}
	kp, err := key.NewKey(priv)
	if err != nil {
		return nil, "", err
	}
	idb := make([]byte, 8)
	if _, err := rand.Read(idb); err != nil {
		return nil, "", err
	}
	pairID := name + "-" + hex.EncodeToString(idb)
	kp.Id = pairID // the key is known by the pair id it backs; the proof's kid is the same
	// Defaults: the root pair administers the fleet; a tenant pair administers
	// its own tenant config (the kernel requires one such pair per tenant and
	// `tenant create` sets the ceiling to exactly these). tenantecho and
	// doppelganger take any authenticated user, so no grant is needed for them.
	if len(grants) == 0 {
		if tenant == "/" {
			grants = []string{"KERNEL_ANY"}
		} else {
			grants = tenantAdminGrants
		}
	}
	now := time.Now().Unix()
	pair := &credentials_pb.CredPair{
		Id:         pairID,
		TenantName: tenant,
		PublicKey: &jwk_pb.Jwk{
			Kty:     key_pb.KeyType_KEY_TYPE_EC,
			Alg:     "ES256",
			Kid:     pairID,
			Use:     jwk_pb.JwkUseType_JWK_USE_TYPE_SIG,
			Crv:     "P-256",
			X:       base64.RawURLEncoding.EncodeToString(priv.X.FillBytes(make([]byte, 32))),
			Y:       base64.RawURLEncoding.EncodeToString(priv.Y.FillBytes(make([]byte, 32))),
			Created: now,
		},
		Entitlements: &entitlements_pb.TokenEntitlements{Grants: grants},
		Namespaces:   []string{"*"},
		Description:  "seatrials client " + name,
	}
	keyJSON, err := protojson.Marshal(kp)
	if err != nil {
		return nil, "", err
	}
	pairJSON, err := protojson.MarshalOptions{UseProtoNames: true}.Marshal(pair)
	if err != nil {
		return nil, "", err
	}
	d, err := home()
	if err != nil {
		return nil, "", err
	}
	cf := credFile{Key: keyJSON, Pair: pairJSON, PairID: pairID, Tenant: tenant, Created: now}
	data, _ := json.MarshalIndent(cf, "", "  ")
	file := filepath.Join(d, name+".cred.json")
	if err := writeSecretFile(file, string(data)); err != nil {
		return nil, "", err
	}
	return pairJSON, file, nil
}

// ---------------------------------------------------------------- transport

func dial() (*grpc.ClientConn, error) {
	pool, err := x509.SystemCertPool()
	if err != nil || pool == nil {
		pool = x509.NewCertPool()
	}
	if caFile != "" {
		pem, err := os.ReadFile(caFile)
		if err != nil {
			return nil, fmt.Errorf("reading CA %s: %w", caFile, err)
		}
		if !pool.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("no certificates in %s", caFile)
		}
	}
	host := gateway
	if i := strings.LastIndex(host, ":"); i > 0 {
		host = host[:i]
	}
	opts := []grpc.DialOption{grpc.WithTransportCredentials(credentials.NewTLS(&tls.Config{RootCAs: pool, ServerName: host, MinVersion: tls.VersionTLS13}))}
	if attachedTrace != "" {
		opts = append(opts, traceInterceptors()...)
	}
	return grpc.NewClient(gateway, opts...)
}

func tokenPath(name string) (string, error) {
	d, err := home()
	if err != nil {
		return "", err
	}
	return filepath.Join(d, name+".token"), nil
}

// credPairSource is the generated identity manager's TokenSource for a
// credential pair: it signs a short-lived proof with the pair's key (kid = the
// pair id, audience kernel, a fresh jti) and exchanges it through the gateway
// for a kernel-minted token (kernel.Mint/MintClientToken carries its own proof,
// so no bearer is needed for that one call). The identity manager then
// exchanges that token for one scoped to each service the client calls. exp,
// when set, is the token's expiry kernel is asked for (MintClientToken's exp;
// unset, kernel's default lifetime).
type credPairSource struct {
	name string
	exp  int64
}

func (c credPairSource) SupportsAutoAcquire() bool { return true }

func (c credPairSource) Acquire(ctx context.Context, conn grpc.ClientConnInterface) (client_im.RefreshResult, error) {
	cf, ik, err := loadCred(c.name)
	if err != nil {
		return client_im.RefreshResult{}, err
	}
	now := time.Now().Unix()
	jti := make([]byte, 16)
	if _, err := rand.Read(jti); err != nil {
		return client_im.RefreshResult{}, err
	}
	proof := token.NewImmutableToken(&token_pb.Token{})
	proof.SetKid(cf.PairID).SetIssuer("seatrials").SetSubject(cf.PairID).SetAudience("kernel").
		SetNamespace(cf.Tenant). // the pair's owner; kernel sets the minted token's namespace from the pair itself
		SetIssuedAt(now).SetExpiration(now + 30).SetJTI(hex.EncodeToString(jti))
	if err := proof.Sign(ik); err != nil {
		return client_im.RefreshResult{}, fmt.Errorf("signing proof: %w", err)
	}
	resp, err := kernel_pb.NewMintClient(conn).MintClientToken(ctx, &tokenrequest_pb.MintClientTokenRequest{InputToken: proof.GetBase64(), Exp: c.exp})
	if err != nil {
		return client_im.RefreshResult{}, fmt.Errorf("MintClientToken: %w", err)
	}
	tok := resp.GetAccessToken().GetBase64()
	if tok == "" {
		return client_im.RefreshResult{}, errors.New("MintClientToken returned no access token")
	}
	return client_im.RefreshResult{RefreshToken: tok}, nil
}

// identity returns the identity manager for a credential, primed with the
// token `login` saved so commands do not re-prove on every run.
func identity(name string, conn grpc.ClientConnInterface) (*client_im.ClientIdentityManager, error) {
	im := client_im.New(conn, credPairSource{name: name})
	p, err := tokenPath(name)
	if err != nil {
		return nil, err
	}
	b, err := os.ReadFile(p)
	if err != nil {
		return nil, fmt.Errorf("not logged in as %q: run seatrials login --as %s (%w)", name, name, err)
	}
	im.SetRefreshToken(strings.TrimSpace(string(b)))
	return im, nil
}

// routeTenant is the route field a call as credential name carries: tid when
// --tenant names one, else the tid of the credential's own tenant, its saved
// token's tid claim, which kernel stamps on every token of a tenant (kernel#32).
// Since kernel 0.2 a tenant-scoped call with an empty route is refused before it
// leaves (#95). A token with no tid (root's, a namespace in no tenant) leaves it
// empty.
func routeTenant(tid, name string) string {
	if tid != "" {
		return tid
	}
	p, err := tokenPath(name)
	if err != nil {
		return ""
	}
	b, err := os.ReadFile(p)
	if err != nil {
		return ""
	}
	parsed, err := token.ParseToken(strings.TrimSpace(string(b)))
	if err != nil {
		return ""
	}
	return parsed.GetTid()
}

func manager(name string) (*sm.ServiceManager, func(), error) {
	conn, err := dial()
	if err != nil {
		return nil, nil, err
	}
	im, err := identity(name, conn)
	if err != nil {
		conn.Close()
		return nil, nil, err
	}
	// Each service checks the token's audience against its own id, so every
	// client gets a token exchanged for that service.
	tokenFor := func(service string) func() (string, error) {
		return func() (string, error) { return im.GetTokenFor(service) }
	}
	return sm.NewWithTokenProviderFor(conn, tokenFor), func() { conn.Close() }, nil
}

// ---------------------------------------------------------------- login

// login proves the credential once (credPairSource) and saves the kernel token
// the identity manager keeps as its root; every command exchanges it per service.
func login(args []string) error {
	fs := flag.NewFlagSet("login", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	if err := fs.Parse(args); err != nil {
		return err
	}
	conn, err := dial()
	if err != nil {
		return err
	}
	defer conn.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	im := client_im.New(conn, credPairSource{name: *as})
	if _, err := im.EnsureAuthenticated(ctx); err != nil {
		return err
	}
	tok := im.RefreshToken()
	p, err := tokenPath(*as)
	if err != nil {
		return err
	}
	if err := os.WriteFile(p, []byte(tok+"\n"), 0o600); err != nil {
		return err
	}
	parsed, _ := token.ParseToken(tok)
	out := map[string]any{"credential": *as, "token_file": p, "token_received": true}
	if parsed != nil {
		out["subject"] = parsed.GetSubject()
		out["namespace"] = parsed.GetNamespace()
		out["audience"] = parsed.GetAudience()
		out["tid"] = parsed.GetTid()
	}
	printJSON(out)
	return nil
}

// ---------------------------------------------------------------- tenants

func tenantCreate(args []string) error {
	fs := flag.NewFlagSet("tenant create", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name (a root pair)")
	ifMissing := fs.Bool("if-missing", false, "a tenant that exists already is no error")
	noCeiling := fs.Bool("no-ceiling", false, "give the tenant no entitlements ceiling (its pairs may hold no grant)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return errors.New("usage: seatrials tenant create [--as root] [--if-missing] [--no-ceiling] /tenants/NAME[/SUB]")
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	t, err := m.Grpc().Clients().Services().TenantAdminClient().CreateTenant(ctx, createTenantRequest(fs.Arg(0), *noCeiling))
	if *ifMissing && status.Code(err) == codes.AlreadyExists {
		printJSON(map[string]any{"tenant": fs.Arg(0), "exists": true})
		return nil
	}
	if err != nil {
		return err
	}
	return printProto(t)
}

// createTenantRequest asks for the tenant ns with the tenant admin's grants as
// its ceiling, or with no ceiling at all: kernel bounds a sub-tenant's ceiling
// by its parent's, and reads a sub-tenant's unset one as nothing granted.
func createTenantRequest(ns string, noCeiling bool) *kernel_pb.CreateTenantRequest {
	r := &kernel_pb.CreateTenantRequest{TenantNamespace: ns}
	if !noCeiling {
		r.Constraints = &kernel_pb.Constraints{
			EntitlementsCeiling: &entitlements_pb.TokenEntitlements{Grants: tenantAdminGrants},
		}
	}
	return r
}

// tenantList prints PARENT's immediate child tenants, every page of them.
func tenantList(args []string) error {
	fs := flag.NewFlagSet("tenant list", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name (a root pair, or a tenant admin's for its own subtree)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return errors.New("usage: seatrials tenant list [--as root] PARENT")
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	all := &kernel_pb.ListTenantsResponse{}
	// The generated auto-pager follows next_page_token to the last page.
	for t, err := range m.Grpc().Clients().Services().TenantAdminClient().ListTenants(ctx, &kernel_pb.ListTenantsRequest{ParentNamespace: fs.Arg(0)}) {
		if err != nil {
			return err
		}
		all.Tenants = append(all.Tenants, t)
	}
	all.TotalCount = int64(len(all.Tenants))
	return printProto(all)
}

func tenantDelete(args []string) error {
	fs := flag.NewFlagSet("tenant delete", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name (a root pair)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return errors.New("usage: seatrials tenant delete /tenants/NAME [--as root]")
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	r, err := m.Grpc().Clients().Services().TenantAdminClient().DeleteTenant(ctx, &kernel_pb.DeleteTenantRequest{TenantNamespace: fs.Arg(0)})
	if err != nil {
		return err
	}
	return printProto(r)
}

// tenantCred installs a credential pair (made by keygen --tenant NS) under the
// tenant: the pair's owner decides the namespace its tokens carry. With
// --replace, the tenant's earlier pairs of the same name (keygen's ids,
// CREDNAME-<hex>) go, so a job that makes a fresh pair each run keeps one.
func tenantCred(args []string) error {
	fs := flag.NewFlagSet("tenant cred", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name (a root pair)")
	replace := fs.Bool("replace", false, "drop the tenant's earlier pairs of CREDNAME")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 2 {
		return errors.New("usage: seatrials tenant cred [--as root] [--replace] /tenants/NAME CREDNAME")
	}
	ns, credName := fs.Arg(0), fs.Arg(1)
	cf, _, err := loadCred(credName)
	if err != nil {
		return err
	}
	pair, err := tenantPair(ns, credName, cf.Pair)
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
	admin := m.Grpc().Clients().Services().TenantAdminClient()
	cfg, err := tenantConfigForPair(ctx, admin, ns)
	if err != nil {
		return err
	}
	out, err := installTenantPair(ctx, admin, cfg, pair, tenantCredReplacement(credName, *replace))
	if err != nil {
		return err
	}
	printJSON(out)
	return nil
}

func tenantCredReplacement(name string, replace bool) func(string) bool {
	return func(id string) bool { return replace && strings.HasPrefix(id, name+"-") }
}

func tenantPair(ns, credName string, pairJSON json.RawMessage) (*credentials_pb.CredPair, error) {
	var pair credentials_pb.CredPair
	if err := protojson.Unmarshal(pairJSON, &pair); err != nil {
		return nil, err
	}
	if pair.GetTenantName() != ns {
		return nil, fmt.Errorf("credential %q was made for tenant %q, not %q", credName, pair.GetTenantName(), ns)
	}
	return &pair, nil
}

type tenantConfigReader interface {
	GetTenantConfig(context.Context, *kernel_pb.GetTenantConfigRequest, ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error)
}

type tenantConfigAdmin interface {
	tenantConfigReader
	UpdateTenantConfig(context.Context, *kernel_pb.SetTenantConfigRequest, ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error)
}

// tenantConfig makes one kernel tenant-admin RPC with the credential's saved
// token for tenants/recreate-refuses-old-token (deploy/e2e-rpc.sh, kernel#35).
// Each refusal names the call it refused. tenant cred reads before it writes,
// so a refused read would hide the write. The config may hold secrets and
// travels through FILE. Only the summary goes to stdout.
func tenantConfig(op string, args []string) error {
	fs := flag.NewFlagSet("tenant config "+op, flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 2 {
		return fmt.Errorf("usage: seatrials tenant config %s [--as NAME] NAMESPACE FILE", op)
	}
	ns, file := fs.Arg(0), fs.Arg(1)
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	admin := m.Grpc().Clients().Services().TenantAdminClient()
	if op == "get" {
		n, err := getTenantConfigTo(ctx, admin, ns, file)
		if err != nil {
			return err
		}
		printJSON(map[string]any{"tenant": ns, "file": file, "cred_pairs": n})
		return nil
	}
	n, err := putTenantConfigFrom(ctx, admin, ns, file)
	if err != nil {
		return err
	}
	printJSON(map[string]any{"tenant": ns, "cred_pairs": n})
	return nil
}

func getTenantConfigTo(ctx context.Context, admin tenantConfigReader, ns, file string) (int, error) {
	cfg, err := admin.GetTenantConfig(ctx, &kernel_pb.GetTenantConfigRequest{TenantNamespace: ns})
	if err != nil {
		return 0, fmt.Errorf("GetTenantConfig: %w", err)
	}
	data, err := (protojson.MarshalOptions{UseProtoNames: true}).Marshal(cfg)
	if err != nil {
		return 0, err
	}
	if err := writeSecretFile(file, string(data)); err != nil {
		return 0, err
	}
	return len(cfg.GetKernel().GetCredPairs()), nil
}

func putTenantConfigFrom(ctx context.Context, admin tenantConfigAdmin, ns, file string) (int, error) {
	data, err := os.ReadFile(file)
	if err != nil {
		return 0, err
	}
	cfg := &tenant_config_pb.TenantConfig{}
	if err := protojson.Unmarshal(data, cfg); err != nil {
		return 0, fmt.Errorf("TenantConfig in %s: %w", file, err)
	}
	answer, err := admin.UpdateTenantConfig(ctx, &kernel_pb.SetTenantConfigRequest{TenantNamespace: ns, Config: cfg})
	if err != nil {
		return 0, fmt.Errorf("UpdateTenantConfig: %w", err)
	}
	return len(answer.GetKernel().GetCredPairs()), nil
}

// Both credential commands read the current pairs. The bootstrap command
// also needs the rest of the config for UpdateTenantConfig.
func tenantConfigForPair(ctx context.Context, admin tenantConfigReader, ns string) (*tenant_config_pb.TenantConfig, error) {
	cfg, err := admin.GetTenantConfig(ctx, &kernel_pb.GetTenantConfigRequest{TenantNamespace: ns})
	if status.Code(err) == codes.NotFound {
		cfg = &tenant_config_pb.TenantConfig{} // a fresh tenant has no config yet
	} else if err != nil {
		return nil, fmt.Errorf("GetTenantConfig: %w", err)
	}
	if cfg.Kernel == nil {
		cfg.Kernel = &credentials_pb.KernelTenantConfig{}
	}
	return cfg, nil
}

func installTenantPair(ctx context.Context, admin tenantConfigAdmin, cfg *tenant_config_pb.TenantConfig, pair *credentials_pb.CredPair, replaceID func(string) bool) (map[string]any, error) {
	ns := pair.GetTenantName()
	cfg.Kernel.CredPairs = withPair(cfg.Kernel.CredPairs, pair, replaceID)
	_, err := admin.UpdateTenantConfig(ctx, &kernel_pb.SetTenantConfigRequest{TenantNamespace: ns, Config: cfg})
	if err != nil {
		return nil, fmt.Errorf("UpdateTenantConfig: %w", err)
	}
	return map[string]any{"tenant": ns, "cred_pair": pair.GetId(), "cred_pairs": len(cfg.Kernel.CredPairs)}, nil
}

// withPair keeps every pair except one of the same id or one being rotated.
func withPair(pairs []*credentials_pb.CredPair, pair *credentials_pb.CredPair, replaceID func(string) bool) []*credentials_pb.CredPair {
	kept := make([]*credentials_pb.CredPair, 0, len(pairs)+1)
	for _, cp := range pairs {
		if cp.GetId() == pair.GetId() || replaceID(cp.GetId()) {
			continue
		}
		kept = append(kept, cp)
	}
	return append(kept, pair)
}

// ---------------------------------------------------------------- the proofs

func ping(args []string) error {
	fs := flag.NewFlagSet("ping", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	tenant := fs.String("tenant", "", "the target tenant's tid, the route field (unset: the credential's own tenant's, its token's tid claim)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	msg := strings.Join(fs.Args(), " ")
	if msg == "" {
		msg = "ping"
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().Ping(ctx, &tenantecho_pb.PingRequest{Message: msg, Tenant: routeTenant(*tenant, *as)})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// pingPigeon pings through a pigeon: the tenant's tenantecho asks the coop
// for an echo.ping pigeon and relays its result, the proof that a tenant
// service's round trip through the coop works.
func pingPigeon(args []string) error {
	fs := flag.NewFlagSet("pingpigeon", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	keep := fs.Bool("keep", false, "leave the run alive after the result, so the coop's deadline ends it")
	tenant := fs.String("tenant", "", "the target tenant's tid, the route field (unset: the credential's own tenant's, its token's tid claim)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	msg := strings.Join(fs.Args(), " ")
	if msg == "" {
		msg = "ping"
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().TenantEchoClient().PingPigeon(ctx, &tenantecho_pb.PingPigeonRequest{Message: msg, Keep: *keep, Tenant: routeTenant(*tenant, *as)})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// trackRecord reads the caller's panel track record from the tenant's
// doppelganger: a call that writes nothing, the suite's proof that doppelganger
// answers through the gateway (#88).
func trackRecord(args []string) error {
	fs := flag.NewFlagSet("trackrecord", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	tenant := fs.String("tenant", "", "the target tenant's tid, the route field (unset: the credential's own tenant's, its token's tid claim)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	resp, err := m.Grpc().Clients().Services().DoppelgangerClient().GetPanelTrackRecord(ctx, &doppelganger_pb.GetPanelTrackRecordRequest{Tenant: routeTenant(*tenant, *as)})
	if err != nil {
		return err
	}
	return printProto(resp)
}

func ask(args []string) error {
	fs := flag.NewFlagSet("ask", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	session := fs.String("session", "", "continue this session instead of opening one (the id every answer prints)")
	var ctxs stringList
	fs.Var(&ctxs, "context", "session context (repeatable)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	q := strings.Join(fs.Args(), " ")
	if q == "" {
		return errors.New("usage: seatrials ask QUESTION [--as NAME] [--context TEXT]...")
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	c := m.Grpc().Clients().Services().DoppelgangerClient()
	sessionID := *session
	if sessionID == "" {
		sess, err := c.CreateSession(ctx, &doppelganger_pb.CreateSessionRequest{Context: ctxs})
		if err != nil {
			return err
		}
		sessionID = sess.GetSessionId()
	} else if len(ctxs) > 0 {
		if _, err := c.UpdateSession(ctx, &doppelganger_pb.UpdateSessionRequest{SessionId: sessionID, Context: ctxs}); err != nil {
			return err
		}
	}
	// Printed before the answer so the session can be continued whether or
	// not this turn's answer comes back.
	fmt.Fprintln(os.Stderr, "session:", sessionID)
	resp, err := c.GenerateAnswer(ctx, &doppelganger_pb.GenerateAnswerRequest{SessionId: sessionID, Question: q})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// contextPush replaces a doppelganger context with the Markdown files under
// DIR: the caller's own by default, the tenant's shared context with --tenant
// (the caller's pair must hold that RPC's grant). .git and inbox are skipped,
// as doppelganger itself skips them.
func contextPush(args []string) error {
	fs := flag.NewFlagSet("context push", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	tenant := fs.Bool("tenant", false, "replace the tenant's shared context instead of the caller's own")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return errors.New("usage: seatrials context push DIR [--as NAME] [--tenant]")
	}
	dir := fs.Arg(0)
	var files []*doppelganger_pb.ContextFile
	err := filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() && (d.Name() == ".git" || d.Name() == "inbox") {
			return filepath.SkipDir
		}
		if d.IsDir() || !strings.HasSuffix(p, ".md") {
			return nil
		}
		content, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(dir, p)
		if err != nil {
			return err
		}
		files = append(files, &doppelganger_pb.ContextFile{Path: filepath.ToSlash(rel), Content: content})
		return nil
	})
	if err != nil {
		return err
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	c := m.Grpc().Clients().Services().DoppelgangerClient()
	if *tenant {
		resp, err := c.UpdateTenantContext(ctx, &doppelganger_pb.UpdateTenantContextRequest{Files: files})
		if err != nil {
			return err
		}
		return printProto(resp)
	}
	resp, err := c.UpdateContext(ctx, &doppelganger_pb.UpdateContextRequest{Files: files})
	if err != nil {
		return err
	}
	return printProto(resp)
}

// ---------------------------------------------------------------- output

func printProto(m proto.Message) error {
	b, err := protojson.MarshalOptions{UseProtoNames: true, EmitUnpopulated: true}.Marshal(m)
	if err != nil {
		return err
	}
	fmt.Println(string(b))
	return nil
}

func printJSON(v any) {
	b, _ := json.MarshalIndent(v, "", "  ")
	fmt.Println(string(b))
}
