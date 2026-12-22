// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"

	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/grants"
	credentials_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/common/credentials"
	entitlements_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/entitlements"
	tenant_config_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/tenant_config"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
	key_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/key"
)

type fakeTenantAdmin struct {
	mu            sync.Mutex
	configs       map[string]*tenant_config_pb.TenantConfig
	reads         []string
	configUpdates []*kernel_pb.SetTenantConfigRequest
	grantsUpdates []*kernel_pb.UpdateTenantGrantsRequest
	getErr        error
	configErr     error
	grantsErr     error
	callerGrants  []string
}

func (f *fakeTenantAdmin) GetTenantConfig(_ context.Context, req *kernel_pb.GetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	ns := req.GetTenantNamespace()
	f.reads = append(f.reads, ns)
	if f.getErr != nil {
		return nil, f.getErr
	}
	cfg := f.configs[ns]
	if cfg == nil {
		return nil, status.Error(codes.NotFound, "tenant has no config")
	}
	return proto.CloneOf(cfg), nil
}

func (f *fakeTenantAdmin) UpdateTenantConfig(_ context.Context, req *kernel_pb.SetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.configUpdates = append(f.configUpdates, proto.CloneOf(req))
	if f.configErr != nil {
		return nil, f.configErr
	}
	f.configs[req.GetTenantNamespace()] = proto.CloneOf(req.GetConfig())
	return proto.CloneOf(req.GetConfig()), nil
}

func (f *fakeTenantAdmin) UpdateTenantGrants(_ context.Context, req *kernel_pb.UpdateTenantGrantsRequest, _ ...grpc.CallOption) (*kernel_pb.UpdateTenantGrantsResponse, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.grantsUpdates = append(f.grantsUpdates, proto.CloneOf(req))
	if f.grantsErr != nil {
		return nil, f.grantsErr
	}
	ns := req.GetTenantNamespace()
	cfg := f.configs[ns]
	if err := f.checkGrants(cfg.GetKernel().GetCredPairs(), req.GetCredPairs()); err != nil {
		return nil, err
	}
	if cfg == nil {
		cfg = &tenant_config_pb.TenantConfig{}
		f.configs[ns] = cfg
	}
	if cfg.Kernel == nil {
		cfg.Kernel = &credentials_pb.KernelTenantConfig{}
	}
	cfg.Kernel.CredPairs = proto.CloneOf(req).GetCredPairs()
	return &kernel_pb.UpdateTenantGrantsResponse{CredPairs: cfg.Kernel.CredPairs}, nil
}

// Unchanged pairs need no delegation. Check both sides of every change.
func (f *fakeTenantAdmin) checkGrants(stored, next []*credentials_pb.CredPair) error {
	denied := status.Error(codes.PermissionDenied, "outside the caller's token")
	withinToken := func(g []string) bool {
		return len(grants.UnknownTokens(g)) == 0 && grants.ContainsAll(g, f.callerGrants)
	}
	if !withinToken([]string{"KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS"}) {
		return denied
	}
	old := make(map[string]*credentials_pb.CredPair)
	for _, pair := range stored {
		old[pair.GetId()] = pair
	}
	for _, pair := range next {
		previous := old[pair.GetId()]
		delete(old, pair.GetId())
		if !proto.Equal(pair, previous) &&
			(!withinToken(previous.GetEntitlements().GetGrants()) || !withinToken(pair.GetEntitlements().GetGrants())) {
			return denied
		}
	}
	for _, removed := range old {
		if !withinToken(removed.GetEntitlements().GetGrants()) {
			return denied
		}
	}
	return nil
}

const validSettings = `{"signin":{
	"providers":["PROVIDER_GOOGLE"], "join_mode":"JOIN_MODE_ADMIN_APPROVAL",
	"merge_redirect_seconds":60, "registration_grace_seconds":120,
	"max_proof_age_seconds":30, "dns_lapse_grace_seconds":90
}}`

func settingsFile(t *testing.T, settings string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(settings), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// A typo in FILE or a setting kernel would refuse is a local error, before any login or call.
func TestInvalidSettingsFile(t *testing.T) {
	for _, c := range []struct{ from, to, want string }{
		{`"signin"`, `"unknown":true,"signin"`, "unknown field"},
		{`["PROVIDER_GOOGLE"]`, "[]", "Providers"},
		{`"max_proof_age_seconds":30`, `"max_proof_age_seconds":0`, "MaxProofAgeSeconds"},
		{`"dns_lapse_grace_seconds":90`, `"dns_lapse_grace_seconds":0`, "DnsLapseGraceSeconds"},
	} {
		t.Run(c.want, func(t *testing.T) {
			t.Setenv("SEATRIALS_HOME", t.TempDir())
			err := tenantSettings([]string{"/tenants/alpha", settingsFile(t, strings.Replace(validSettings, c.from, c.to, 1))})
			if err == nil || !strings.Contains(err.Error(), c.want) || !strings.Contains(err.Error(), "KernelTenantSettings") {
				t.Errorf("got %v, want KernelTenantSettings error naming %s", err, c.want)
			}
		})
	}
}

// fullTenantConfig sets every field of the config, so a write that drops one shows.
func fullTenantConfig(t *testing.T) *tenant_config_pb.TenantConfig {
	t.Helper()
	cfg := &tenant_config_pb.TenantConfig{}
	fields := cfg.ProtoReflect().Descriptor().Fields()
	for i := range fields.Len() {
		fd := fields.Get(i)
		if fd.Message() == nil || fd.IsList() || fd.IsMap() {
			t.Fatalf("TenantConfig.%s is not a service's slice", fd.Name())
		}
		slice := cfg.ProtoReflect().Mutable(fd).Message()
		slice.SetUnknown(protowire.AppendVarint(protowire.AppendTag(nil, 9999, protowire.VarintType), uint64(i+1)))
	}
	cfg.Kernel.CredPairs = pairs("admin-alpha-1", "ci-alpha-1")
	cfg.Kernel.WorkloadKeys = []*credentials_pb.WorkloadKey{{Id: "key-1"}}
	cfg.Kernel.WorkloadKeyPolicy = &credentials_pb.WorkloadKeyPolicy{MaxLifetimeSeconds: 3600}
	return cfg
}

// The write replaces kernel's whole TenantConfig, so it sends back all it read
// with only the settings changed. A run that finds them stored writes nothing.
func TestWriteTenantSettings(t *testing.T) {
	const ns = "/tenants/alpha"
	settings, err := readSettingsFile(settingsFile(t, validSettings))
	if err != nil {
		t.Fatal(err)
	}
	older := proto.CloneOf(settings)
	older.AccessTokenLifetimeSeconds = 60
	for _, stored := range []*credentials_pb.KernelTenantSettings{nil, older} {
		want := fullTenantConfig(t)
		want.Kernel.Settings = proto.CloneOf(stored)
		admin := &fakeTenantAdmin{configs: map[string]*tenant_config_pb.TenantConfig{ns: proto.CloneOf(want)}}
		want.Kernel.Settings = settings
		for _, written := range []string{"updated", "unchanged"} {
			out, err := captured(t, func() error { return writeTenantSettings(context.Background(), admin, ns, settings) })
			var got map[string]any
			if err != nil || json.Unmarshal([]byte(out), &got) != nil || !reflect.DeepEqual(got, map[string]any{"tenant": ns, "written": written}) {
				t.Fatalf("got %s, %v; want %s", out, err, written)
			}
			if len(admin.configUpdates) != 1 || len(admin.grantsUpdates) != 0 {
				t.Fatalf("%s: config updates %d, grants updates %d; want 1 and 0 across both runs", written, len(admin.configUpdates), len(admin.grantsUpdates))
			}
		}
		if req := admin.configUpdates[0]; req.GetTenantNamespace() != ns || !proto.Equal(req.GetConfig(), want) {
			t.Fatalf("UpdateTenantConfig = %v, want %v", req, want)
		}
	}
}

func TestWriteTenantSettingsErrors(t *testing.T) {
	const ns = "/tenants/alpha"
	denied := status.Error(codes.PermissionDenied, "refused")
	for call, admin := range map[string]*fakeTenantAdmin{
		"GetTenantConfig":    {getErr: denied},
		"UpdateTenantConfig": {configErr: denied, configs: map[string]*tenant_config_pb.TenantConfig{ns: fullTenantConfig(t)}},
	} {
		out, err := captured(t, func() error {
			return writeTenantSettings(context.Background(), admin, ns, &credentials_pb.KernelTenantSettings{AccessTokenLifetimeSeconds: 60})
		})
		if !errors.Is(err, denied) || !strings.HasPrefix(err.Error(), call+": ") || out != "" {
			t.Errorf("%s refused: got %q, %v", call, out, err)
		}
		if call == "GetTenantConfig" && len(admin.configUpdates) != 0 {
			t.Error("wrote a config it could not read")
		}
	}
}

// installTenantPair is the only other UpdateTenantConfig caller: a pair's rotation keeps the sign-in settings.
func TestTenantPairKeepsSettings(t *testing.T) {
	const ns = "/tenants/alpha"
	settings, err := readSettingsFile(settingsFile(t, validSettings))
	if err != nil {
		t.Fatal(err)
	}
	want := fullTenantConfig(t)
	want.Kernel.Settings = settings
	admin := &fakeTenantAdmin{configs: map[string]*tenant_config_pb.TenantConfig{ns: proto.CloneOf(want)}}
	cfg, err := tenantConfigForPair(context.Background(), admin, ns)
	if err != nil {
		t.Fatal(err)
	}
	pair := &credentials_pb.CredPair{Id: "ci-alpha-2", TenantName: ns}
	if _, err := installTenantPair(context.Background(), admin, cfg, pair, tenantCredReplacement("ci-alpha", true)); err != nil {
		t.Fatal(err)
	}
	want.Kernel.CredPairs = append(want.Kernel.CredPairs[:1], pair)
	if got := admin.configs[ns]; !proto.Equal(got, want) {
		t.Fatalf("config after a rotation = %v, want %v", got, want)
	}
}

func TestKeygenTenantAdmin(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("SEATRIALS_HOME", dir)
	const ns, name = "/tenants/alpha", "admin-alpha"
	out, err := captured(t, func() error { return keygen([]string{"--tenant-admin", "--tenant", ns, name}) })
	if err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, name+".cred.json")
	if st, err := os.Stat(file); err != nil || st.Mode().Perm() != 0o600 {
		t.Fatal("first admin credential must have mode 0600")
	}
	cf, _, err := loadCred(name)
	if err != nil {
		t.Fatal(err)
	}
	pair, err := tenantPair(ns, name, cf.Pair)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"KERNEL_TENANT_ADMIN_GET_TENANT_CONFIG", "KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS"}
	if !reflect.DeepEqual(pair.GetEntitlements().GetGrants(), want) {
		t.Fatalf("first admin grants = %v, want %v", pair.GetEntitlements().GetGrants(), want)
	}
	var key key_pb.Key
	if err := protojson.Unmarshal(cf.Key, &key); err != nil || key.GetBase64() == "" || strings.Contains(out, key.GetBase64()) {
		t.Fatal("expected a private key in the credential file only")
	}
	for _, args := range [][]string{{"--tenant", "/", "--tenant-admin"}, {"--tenant-admin", "--tenant", ns, "--grant", want[0]}} {
		if err := keygen(append(args, name)); err == nil {
			t.Errorf("keygen %v passed", args)
		}
	}
	saved, _, err := loadCred(name)
	if err != nil || saved.PairID != cf.PairID {
		t.Fatal("invalid keygen flags replaced the admin credential")
	}
}

func equalPair(a, b *credentials_pb.CredPair) bool { return proto.Equal(a, b) }

// Root installs the saved pair once, with today's grants whatever the saved
// file says, and leaves every other pair as read.
func TestInstallTenantAdmin(t *testing.T) {
	t.Setenv("SEATRIALS_HOME", t.TempDir())
	const ns, name = "/tenants/alpha", "admin-alpha"
	ctx := context.Background()
	siblings := pairs("ci-1", "admin-alpha-0123456789abcdef")
	for _, p := range siblings {
		p.TenantName, p.Description = ns, p.GetId()
		p.Namespaces = []string{"prod", "default"}
		p.Entitlements = &entitlements_pb.TokenEntitlements{Grants: tenantAdminGrants}
	}
	admin := &fakeTenantAdmin{callerGrants: []string{"KERNEL_ANY"},
		configs: map[string]*tenant_config_pb.TenantConfig{ns: {Kernel: &credentials_pb.KernelTenantConfig{CredPairs: siblings}}}}
	// A credential saved before kernel#134 names a grant root cannot delegate.
	public, _, err := generateCredential(name, ns, append(slices.Clone(tenantFirstAdminGrants), "STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD"))
	if err != nil {
		t.Fatal(err)
	}
	pair, err := tenantPair(ns, name, public)
	if err != nil {
		t.Fatal(err)
	}
	pair.Entitlements = &entitlements_pb.TokenEntitlements{Grants: tenantFirstAdminGrants}
	if err := installTenantAdmin(ctx, admin, "/tenants/beta", name); err == nil || len(admin.reads) != 0 {
		t.Fatal("credential made for another tenant must fail before reading the config")
	}
	for _, first := range []bool{true, false} {
		out, err := captured(t, func() error { return installTenantAdmin(ctx, admin, ns, name) })
		if err != nil {
			t.Fatal(err)
		}
		want := map[string]any{"tenant": ns, "cred_pair": pair.GetId(), "bootstrapped": first}
		if first {
			want["cred_pairs"] = float64(len(siblings) + 1)
		} else {
			want["exists"] = true
		}
		var got map[string]any
		if json.Unmarshal([]byte(out), &got) != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("got %s, want %v", out, want)
		}
		if len(admin.grantsUpdates) != 1 || len(admin.configUpdates) != 0 {
			t.Fatal("expected one grants update across both runs")
		}
		stored := admin.configs[ns].GetKernel().GetCredPairs()
		if !slices.EqualFunc(stored, append(slices.Clone(siblings), pair), equalPair) {
			t.Fatalf("stored %v, want the siblings as read, then %v", stored, pair)
		}
	}
	admin.grantsErr = status.Error(codes.PermissionDenied, "refused")
	if _, _, err := generateCredential("other", ns, tenantFirstAdminGrants); err != nil {
		t.Fatal(err)
	}
	if err := installTenantAdmin(ctx, admin, ns, "other"); !errors.Is(err, admin.grantsErr) || !strings.HasPrefix(err.Error(), "UpdateTenantGrants: ") {
		t.Fatalf("refused install: %v", err)
	}
}

func TestPersonalContextUserHasNoAdminGrants(t *testing.T) {
	t.Setenv("SEATRIALS_HOME", t.TempDir())
	public, _, err := generateCredential("personal", "/tenants/alpha", []string{})
	if err != nil {
		t.Fatal(err)
	}
	pair, err := tenantPair("/tenants/alpha", "personal", public)
	if err != nil {
		t.Fatal(err)
	}
	if len(pair.GetEntitlements().GetGrants()) != 0 {
		t.Fatal("personal user received grants")
	}
}
