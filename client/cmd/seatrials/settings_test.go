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
	"google.golang.org/protobuf/proto"

	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/grants"
	credentials_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/common/credentials"
	entitlements_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/entitlements"
	tenant_config_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/tenant_config"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
	configpush_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/configpush"
	key_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/key"
	spec_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/spec"
)

type fakeTenantAdmin struct {
	mu            sync.Mutex
	configs       map[string]*tenant_config_pb.TenantConfig
	reads         []string
	configUpdates []*kernel_pb.SetTenantConfigRequest
	grantsUpdates []*kernel_pb.UpdateTenantGrantsRequest
	afterRead     func(*tenant_config_pb.TenantConfig)
	grantsErr     error
	callerGrants  []string
	ancestor      bool
	bootstrapped  map[string]bool
}

func (f *fakeTenantAdmin) GetTenantConfig(_ context.Context, req *kernel_pb.GetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	ns := req.GetTenantNamespace()
	f.reads = append(f.reads, ns)
	cfg := f.configs[ns]
	if cfg == nil {
		return nil, status.Error(codes.NotFound, "tenant has no config")
	}
	snapshot := proto.CloneOf(cfg)
	if f.afterRead != nil {
		f.afterRead(cfg)
	}
	return snapshot, nil
}

func (f *fakeTenantAdmin) UpdateTenantConfig(_ context.Context, req *kernel_pb.SetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.configUpdates = append(f.configUpdates, proto.CloneOf(req))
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
	if err := f.checkGrants(ns, cfg.GetKernel().GetCredPairs(), req.GetCredPairs()); err != nil {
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
func (f *fakeTenantAdmin) checkGrants(ns string, stored, next []*credentials_pb.CredPair) error {
	const update = "KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS"
	denied := status.Error(codes.PermissionDenied, "outside the caller's token")
	if !grants.ContainsAll([]string{update}, f.callerGrants) {
		return denied
	}
	withinToken := func(g []string) bool {
		return len(grants.UnknownTokens(g)) == 0 && grants.ContainsAll(g, f.callerGrants)
	}
	old := make(map[string]*credentials_pb.CredPair)
	for _, pair := range stored {
		old[pair.GetId()] = pair
	}
	bootstrap := false
	for _, pair := range next {
		previous := old[pair.GetId()]
		delete(old, pair.GetId())
		if proto.Equal(pair, previous) {
			continue
		}
		if !withinToken(previous.GetEntitlements().GetGrants()) {
			return denied
		}
		g := pair.GetEntitlements().GetGrants()
		if withinToken(g) {
			continue
		}
		allowed := slices.Concat(f.callerGrants, sliceWriterGrants)
		if !f.ancestor || previous != nil || bootstrap || !slices.Contains(grants.Normalize(g), update) ||
			len(grants.UnknownTokens(g)) != 0 || !grants.ContainsAll(g, allowed) {
			return denied
		}
		if f.bootstrapped[ns] {
			return status.Error(codes.PermissionDenied, "outside the caller's token; the tenant's first admin pair was already bootstrapped")
		}
		bootstrap = true
	}
	for _, removed := range old {
		if !withinToken(removed.GetEntitlements().GetGrants()) {
			return denied
		}
	}
	if bootstrap {
		f.bootstrapped[ns] = true
	}
	return nil
}

// settings-writer generates keygen's tenant pair with just the three exact
// grants. Only the public half can reach the tenant config or stdout.
func TestSettingsWriterCredential(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("SEATRIALS_HOME", dir)
	want := []string{
		"STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD",
		"STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD",
		"STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD",
	}
	if !reflect.DeepEqual(sliceWriterGrants, want) {
		t.Fatalf("sliceWriterGrants = %v, want %v", sliceWriterGrants, want)
	}

	const name, ns, suffix = "ci", "/tenants/alpha", "-0123456789abcdef"
	file := filepath.Join(dir, name+".cred.json")
	if err := os.WriteFile(file, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	// Even a writer named ci must keep ci-alpha's pair as well as the admin's.
	existing := pairs("alpha"+suffix, "ci"+suffix, "ci-alpha"+suffix, "e2e-alpha"+suffix, "ci-another")
	for _, p := range existing {
		p.TenantName = ns
		p.Description = p.GetId()
		p.Namespaces = []string{"prod", "default"}
	}
	existing[0].Entitlements = &entitlements_pb.TokenEntitlements{Grants: []string{"KERNEL_ANY"}}
	admin := &fakeTenantAdmin{callerGrants: tenantFirstAdminGrants, configs: map[string]*tenant_config_pb.TenantConfig{
		ns: {Kernel: &credentials_pb.KernelTenantConfig{CredPairs: existing}},
	}}
	out, err := captured(t, func() error {
		return installSettingsWriter(context.Background(), admin, ns, name)
	})
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(admin.reads, []string{ns}) || len(admin.configUpdates) != 0 || len(admin.grantsUpdates) != 1 {
		t.Fatalf("reads %v, config updates %d, grants updates %d", admin.reads, len(admin.configUpdates), len(admin.grantsUpdates))
	}
	req := admin.grantsUpdates[0]
	if req.GetTenantNamespace() != ns {
		t.Fatalf("UpdateTenantGrants tenant = %q, want %q", req.GetTenantNamespace(), ns)
	}
	siblings := []*credentials_pb.CredPair{existing[0], existing[2], existing[3], existing[4]}
	if len(req.GetCredPairs()) != len(siblings)+1 {
		t.Fatalf("UpdateTenantGrants sent pairs %v", ids(req.GetCredPairs()))
	}
	for i, sibling := range siblings {
		if !proto.Equal(req.GetCredPairs()[i], sibling) {
			t.Errorf("UpdateTenantGrants changed sibling %q: got %v, want %v", sibling.GetId(), req.GetCredPairs()[i], sibling)
		}
	}
	if st, err := os.Stat(file); err != nil || st.Mode().Perm() != 0o600 {
		t.Fatalf("credential file: %v, %v; want 0600", st, err)
	}
	cf, _, err := loadCred(name)
	if err != nil {
		t.Fatal(err)
	}
	var key key_pb.Key
	if err := protojson.Unmarshal(cf.Key, &key); err != nil || key.GetBase64() == "" {
		t.Fatal("credential file is missing its private key")
	}
	var pair credentials_pb.CredPair
	if err := protojson.Unmarshal(cf.Pair, &pair); err != nil {
		t.Fatal(err)
	}
	if pair.GetTenantName() != ns || !keygenID(name, pair.GetId()) || pair.GetId() == "ci"+suffix || pair.GetId() != cf.PairID || !reflect.DeepEqual(pair.GetEntitlements().GetGrants(), want) {
		t.Fatalf("pair %q, tenant %q, grants %v", pair.GetId(), pair.GetTenantName(), pair.GetEntitlements().GetGrants())
	}
	installed := admin.configs[ns].GetKernel().GetCredPairs()
	wantIDs := []string{"alpha" + suffix, "ci-alpha" + suffix, "e2e-alpha" + suffix, "ci-another", pair.GetId()}
	if got := ids(installed); !reflect.DeepEqual(got, wantIDs) {
		t.Fatalf("installed %v, want %v", got, wantIDs)
	}
	if !proto.Equal(installed[len(installed)-1], &pair) {
		t.Fatal("installed credential differs from the saved public pair")
	}
	for _, public := range []string{out, string(cf.Pair)} {
		if strings.Contains(public, key.GetBase64()) || strings.Contains(public, `"d"`) || strings.Contains(public, `"key"`) {
			t.Fatal("private key in the public pair or stdout")
		}
	}
	var result map[string]any
	wantResult := map[string]any{"tenant": ns, "cred_pair": pair.GetId(), "cred_pairs": float64(len(wantIDs)), "grants": []any{want[0], want[1], want[2]}}
	if json.Unmarshal([]byte(out), &result) != nil || !reflect.DeepEqual(result, wantResult) {
		t.Fatalf("got %s, want %v", out, wantResult)
	}
}

// Even when kernel could keep a second admin, the writer must not take an
// admin's name and replace its key. Wildcards can grant tenant config admin.
func TestSettingsWriterKeepsAdminCredential(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("SEATRIALS_HOME", dir)
	pair := &credentials_pb.CredPair{
		Id: "alpha-0123456789abcdef", TenantName: "/tenants/alpha",
		Entitlements: &entitlements_pb.TokenEntitlements{Grants: []string{"KERNEL_ANY"}},
	}
	admin := &fakeTenantAdmin{configs: map[string]*tenant_config_pb.TenantConfig{
		pair.GetTenantName(): {Kernel: &credentials_pb.KernelTenantConfig{CredPairs: []*credentials_pb.CredPair{pair}}},
	}}
	err := installSettingsWriter(context.Background(), admin, pair.GetTenantName(), "alpha")
	if err == nil || !strings.Contains(err.Error(), "administers tenant") || len(admin.configUpdates)+len(admin.grantsUpdates) != 0 {
		t.Fatalf("admin name: %v, config updates %d, grants updates %d", err, len(admin.configUpdates), len(admin.grantsUpdates))
	}
	if _, err := os.Stat(filepath.Join(dir, "alpha.cred.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("admin name: wrote a key, stat returned %v", err)
	}
}

func TestSettingsWriterKeepsConcurrentConfigEdit(t *testing.T) {
	t.Setenv("SEATRIALS_HOME", t.TempDir())
	const ns = "/tenants/alpha"
	policy := &credentials_pb.WorkloadKeyPolicy{MaxLifetimeSeconds: 3600}
	admin := &fakeTenantAdmin{
		callerGrants: tenantFirstAdminGrants,
		configs:      map[string]*tenant_config_pb.TenantConfig{ns: {Kernel: &credentials_pb.KernelTenantConfig{}}},
		afterRead: func(stored *tenant_config_pb.TenantConfig) {
			stored.Kernel.WorkloadKeyPolicy = proto.CloneOf(policy)
		},
	}
	if err := installSettingsWriter(context.Background(), admin, ns, "settings-alpha"); err != nil {
		t.Fatal(err)
	}
	if got := admin.configs[ns].GetKernel().GetWorkloadKeyPolicy(); !proto.Equal(got, policy) {
		t.Fatalf("workload key policy after rotation = %v, want %v", got, policy)
	}
}

func TestSettingsWriterConcurrentTenants(t *testing.T) {
	t.Setenv("SEATRIALS_HOME", t.TempDir())
	admin := &fakeTenantAdmin{callerGrants: tenantFirstAdminGrants, configs: make(map[string]*tenant_config_pb.TenantConfig)}
	original := make(map[string]*tenant_config_pb.TenantConfig)
	tenants := []string{"alpha", "beta"}
	for i, tenant := range tenants {
		ns := "/tenants/" + tenant
		cfg := &tenant_config_pb.TenantConfig{Kernel: &credentials_pb.KernelTenantConfig{
			CredPairs:         pairs(tenant+"-admin", tenant+"-ci"),
			WorkloadKeyPolicy: &credentials_pb.WorkloadKeyPolicy{MaxLifetimeSeconds: int64(i+1) * 3600},
		}}
		admin.configs[ns] = proto.CloneOf(cfg)
		original[ns] = cfg
	}
	var wg sync.WaitGroup
	for _, tenant := range tenants {
		wg.Go(func() {
			if err := installSettingsWriter(context.Background(), admin, "/tenants/"+tenant, "settings-"+tenant); err != nil {
				t.Errorf("%s: %v", tenant, err)
			}
		})
	}
	wg.Wait()
	if len(admin.configUpdates) != 0 || len(admin.grantsUpdates) != len(tenants) {
		t.Fatalf("config updates %d, grants updates %d", len(admin.configUpdates), len(admin.grantsUpdates))
	}
	for _, tenant := range tenants {
		ns, name := "/tenants/"+tenant, "settings-"+tenant
		cf, _, err := loadCred(name)
		if err != nil {
			t.Fatal(err)
		}
		pair, err := tenantPair(ns, name, cf.Pair)
		if err != nil {
			t.Fatal(err)
		}
		want := original[ns]
		want.Kernel.CredPairs = append(want.Kernel.CredPairs, pair)
		if got := admin.configs[ns]; !proto.Equal(got, want) {
			t.Errorf("%s config = %v, want %v", ns, got, want)
		}
	}
}

func TestSettingsWriterGrantsDenied(t *testing.T) {
	t.Setenv("SEATRIALS_HOME", t.TempDir())
	const ns = "/tenants/alpha"
	denied := status.Error(codes.PermissionDenied, "refused")
	admin := &fakeTenantAdmin{configs: make(map[string]*tenant_config_pb.TenantConfig), grantsErr: denied}
	err := installSettingsWriter(context.Background(), admin, ns, "settings-alpha")
	if !errors.Is(err, denied) || !strings.Contains(err.Error(), "UpdateTenantGrants") {
		t.Fatalf("got %v, want UpdateTenantGrants permission error", err)
	}
	if len(admin.configUpdates) != 0 || len(admin.grantsUpdates) != 1 {
		t.Fatalf("config updates %d, grants updates %d", len(admin.configUpdates), len(admin.grantsUpdates))
	}
	// GetTenantConfig returned NotFound, so only the new writer was sent.
	req := admin.grantsUpdates[0]
	if req.GetTenantNamespace() != ns || len(req.GetCredPairs()) != 1 || !keygenID("settings-alpha", req.GetCredPairs()[0].GetId()) {
		t.Fatalf("unexpected grants for a new tenant: %v", req)
	}
}

type fakeSliceWriter struct {
	creates     []*configpush_pb.CreateTenantSliceRecordRequest
	gets        []*configpush_pb.GetTenantSliceRecordRequest
	getErr      error
	getRevision int64
	updates     []*configpush_pb.UpdateTenantSliceRecordRequest
	createErr   error
	updateErr   error
}

func (f *fakeSliceWriter) CreateTenantSliceRecord(_ context.Context, req *configpush_pb.CreateTenantSliceRecordRequest, _ ...grpc.CallOption) (*configpush_pb.CreateTenantSliceRecordResponse, error) {
	f.creates = append(f.creates, req)
	if f.createErr != nil {
		return nil, f.createErr
	}
	return &configpush_pb.CreateTenantSliceRecordResponse{Revision: 7, Durability: spec_pb.Durability_DURABILITY_LOCAL}, nil
}

func (f *fakeSliceWriter) GetTenantSliceRecord(_ context.Context, req *configpush_pb.GetTenantSliceRecordRequest, _ ...grpc.CallOption) (*configpush_pb.GetTenantSliceRecordResponse, error) {
	f.gets = append(f.gets, req)
	if f.getErr != nil {
		return nil, f.getErr
	}
	return &configpush_pb.GetTenantSliceRecordResponse{Revision: f.getRevision}, nil
}

func (f *fakeSliceWriter) UpdateTenantSliceRecord(_ context.Context, req *configpush_pb.UpdateTenantSliceRecordRequest, _ ...grpc.CallOption) (*configpush_pb.UpdateTenantSliceRecordResponse, error) {
	f.updates = append(f.updates, req)
	if f.updateErr != nil {
		return nil, f.updateErr
	}
	return &configpush_pb.UpdateTenantSliceRecordResponse{Revision: 12, Durability: spec_pb.Durability_DURABILITY_LOCAL}, nil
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

func TestInvalidSettingsMakeNoCall(t *testing.T) {
	for _, c := range []struct{ from, to, want string }{
		{`"signin"`, `"unknown":true,"signin"`, "unknown field"},
		{`["PROVIDER_GOOGLE"]`, "[]", "Providers"},
		{`"max_proof_age_seconds":30`, `"max_proof_age_seconds":0`, "MaxProofAgeSeconds"},
		{`"dns_lapse_grace_seconds":90`, `"dns_lapse_grace_seconds":0`, "DnsLapseGraceSeconds"},
	} {
		t.Run(c.want, func(t *testing.T) {
			file := settingsFile(t, strings.Replace(validSettings, c.from, c.to, 1))
			f := &fakeSliceWriter{}
			err := applySettingsFile(file, func(item *configpush_pb.TenantSliceRecord) error {
				return writeTenantSettings(context.Background(), f, "writer", "741kqltx", item)
			})
			if err == nil || !strings.Contains(err.Error(), c.want) || !strings.Contains(err.Error(), "KernelTenantSettings") {
				t.Errorf("got %v, want KernelTenantSettings error naming %s", err, c.want)
			}
			if len(f.creates)+len(f.gets)+len(f.updates) != 0 {
				t.Fatal("invalid settings reached SliceWriter")
			}
		})
	}
}

func TestNoUpdateWithoutReadRevision(t *testing.T) {
	for _, revision := range []int64{0, -1} {
		f := &fakeSliceWriter{getRevision: revision, createErr: status.Error(codes.AlreadyExists, "existing slice")}
		err := writeTenantSettings(context.Background(), f, "writer", "741kqltx", &configpush_pb.TenantSliceRecord{SliceField: 1})
		if err == nil || !strings.Contains(err.Error(), "GetTenantSliceRecord") || len(f.gets) != 1 || len(f.updates) != 0 {
			t.Fatalf("invalid revision %d: Get %d, Update %d, error %v", revision, len(f.gets), len(f.updates), err)
		}
	}
}

// Only AlreadyExists calls Get before Update, with the same route, durability
// and binary value. The reported revision comes from the successful call.
func TestWriteTenantSettings(t *testing.T) {
	const tid = "741kqltx"
	file := settingsFile(t, validSettings)
	var wantSettings credentials_pb.KernelTenantSettings
	if err := protojson.Unmarshal([]byte(validSettings), &wantSettings); err != nil {
		t.Fatal(err)
	}
	exists := status.Error(codes.AlreadyExists, "existing slice")
	denied := status.Error(codes.PermissionDenied, "refused")
	missing := status.Error(codes.NotFound, "deleted")
	stale := status.Error(codes.Aborted, "stale revision")
	other := status.Error(codes.Unavailable, "down")
	for _, c := range []struct {
		name                         string
		createErr, getErr, updateErr error
		wantUpdates                  int
		written                      string
		revision                     int
		wantErr                      string
	}{
		{"create", nil, nil, nil, 0, "created", 7, ""},
		{"update", exists, nil, nil, 1, "updated", 12, ""},
		{"create denied", denied, nil, nil, 0, "", 0, "CreateTenantSliceRecord: " + denied.Error() + ": the credential writer needs the grant STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD"},
		{"get unavailable", exists, other, nil, 0, "", 0, "GetTenantSliceRecord: " + other.Error()},
		{"get missing", exists, missing, nil, 0, "", 0, "GetTenantSliceRecord: " + missing.Error()},
		{"get denied", exists, denied, nil, 0, "", 0, "GetTenantSliceRecord: " + denied.Error() + ": the credential writer needs the grant STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD"},
		{"stale", exists, nil, stale, 1, "", 0, "UpdateTenantSliceRecord: " + stale.Error()},
		{"update denied", exists, nil, denied, 1, "", 0, "UpdateTenantSliceRecord: " + denied.Error() + ": the credential writer needs the grant STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD"},
		{"create unavailable", other, nil, nil, 0, "", 0, "CreateTenantSliceRecord: " + other.Error()},
		{"update unavailable", exists, nil, other, 1, "", 0, "UpdateTenantSliceRecord: " + other.Error()},
	} {
		t.Run(c.name, func(t *testing.T) {
			f := &fakeSliceWriter{getRevision: 11, createErr: c.createErr, getErr: c.getErr, updateErr: c.updateErr}
			out, err := captured(t, func() error {
				return applySettingsFile(file, func(item *configpush_pb.TenantSliceRecord) error {
					return writeTenantSettings(context.Background(), f, "writer", tid, item)
				})
			})
			if len(f.creates) != 1 || len(f.updates) != c.wantUpdates {
				t.Fatalf("Create called %d times, Update %d; want 1, %d", len(f.creates), len(f.updates), c.wantUpdates)
			}
			req := f.creates[0]
			if req.GetItem().GetSliceField() != 1 || req.GetDurability() != spec_pb.Durability_DURABILITY_LOCAL || req.GetTargetTenant() != tid {
				t.Fatalf("Create request = %v", req)
			}
			var got credentials_pb.KernelTenantSettings
			if err := proto.Unmarshal(req.GetItem().GetValue(), &got); err != nil || !proto.Equal(&got, &wantSettings) {
				t.Fatalf("slice value = %v, %v; want %v", &got, err, &wantSettings)
			}
			if c.createErr == exists {
				if len(f.gets) != 1 || f.gets[0].GetTargetTenant() != tid || f.gets[0].GetSliceField() != req.GetItem().GetSliceField() {
					t.Fatalf("Get calls = %v, want one on the same route and field", f.gets)
				}
			} else if len(f.gets) != 0 {
				t.Fatal("unexpected Get")
			}
			if c.wantUpdates == 1 {
				u := f.updates[0]
				if u.GetExpectedRevision() != 11 || u.GetTargetTenant() != tid || u.GetDurability() != req.GetDurability() || !proto.Equal(u.GetItem(), req.GetItem()) {
					t.Fatalf("Update request = %v, Create = %v", u, req)
				}
			}
			if c.wantErr != "" {
				cause := c.createErr
				if c.getErr != nil {
					cause = c.getErr
				}
				if c.wantUpdates == 1 {
					cause = c.updateErr
				}
				if !errors.Is(err, cause) || err.Error() != c.wantErr || out != "" {
					t.Fatalf("got %q, %v; want only %s", out, err, c.wantErr)
				}
				return
			}
			var result map[string]any
			want := map[string]any{"tenant": tid, "slice_field": float64(1), "written": c.written, "revision": float64(c.revision), "durability": "DURABILITY_LOCAL"}
			if err != nil || json.Unmarshal([]byte(out), &result) != nil || !reflect.DeepEqual(result, want) {
				t.Fatalf("got %s, %v; want %v", out, err, want)
			}
		})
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
	want := []string{"KERNEL_TENANT_ADMIN_GET_TENANT_CONFIG", "KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS",
		"STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD", "STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD", "STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD"}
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

func TestBootstrapTenantAdmin(t *testing.T) {
	t.Setenv("SEATRIALS_HOME", t.TempDir())
	t.Setenv("FLEET_ADMIN_CRED_SECRET_PREFIX", "")
	const ns, name = "/tenants/alpha", "admin-alpha"
	ctx := context.Background()
	siblings := pairs("ci-1", "admin-alpha-0123456789abcdef")
	for _, p := range siblings {
		p.TenantName, p.Description = ns, p.GetId()
		p.Namespaces = []string{"prod", "default"}
		p.Entitlements = &entitlements_pb.TokenEntitlements{Grants: tenantAdminGrants}
	}
	admin := &fakeTenantAdmin{ancestor: true, callerGrants: []string{"KERNEL_ANY"}, bootstrapped: map[string]bool{},
		configs: map[string]*tenant_config_pb.TenantConfig{ns: {Kernel: &credentials_pb.KernelTenantConfig{CredPairs: siblings}}}}
	public, _, err := generateCredential(name, ns, tenantFirstAdminGrants)
	if err != nil {
		t.Fatal(err)
	}
	pair, err := tenantPair(ns, name, public)
	if err != nil {
		t.Fatal(err)
	}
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
			t.Fatalf("unexpected bootstrap result, want %v", want)
		}
		if len(admin.grantsUpdates) != 1 || len(admin.configUpdates) != 0 {
			t.Fatal("expected one grants update across both runs")
		}
		stored := admin.configs[ns].GetKernel().GetCredPairs()
		if !slices.EqualFunc(stored, append(slices.Clone(siblings), pair), equalPair) {
			t.Fatal("bootstrap must append the saved pair and keep every sibling as read")
		}
	}
	if err := installSettingsWriter(ctx, admin, ns, name); err == nil || !strings.Contains(err.Error(), "administers tenant") {
		t.Fatalf("writer reusing the first admin's name: %v", err)
	}
	cf, _, err := loadCred(name)
	if err != nil || cf.PairID != pair.GetId() {
		t.Fatal("writer replaced the first admin's saved credential")
	}
	if _, _, err := generateCredential("replacement", ns, tenantFirstAdminGrants); err != nil {
		t.Fatal(err)
	}
	err = installTenantAdmin(ctx, admin, ns, "replacement")
	if status.Code(err) != codes.PermissionDenied || !strings.Contains(err.Error(), "UpdateTenantGrants") ||
		!strings.Contains(err.Error(), "once") || !strings.Contains(err.Error(), "fleet-admin-cred-alpha-seatrials") {
		t.Fatalf("second bootstrap: %v", err)
	}
	stored := admin.configs[ns].GetKernel().GetCredPairs()
	if !slices.EqualFunc(stored, append(slices.Clone(siblings), pair), equalPair) {
		t.Fatal("refused bootstrap changed the stored pairs")
	}
	if err := installSettingsWriter(ctx, admin, ns, "settings-alpha"); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("writer install as root: %v", err)
	}
	admin.ancestor, admin.callerGrants = false, stored[len(siblings)].GetEntitlements().GetGrants()
	if err := installSettingsWriter(ctx, admin, ns, "settings-alpha"); err != nil {
		t.Fatal(err)
	}
	installed := admin.configs[ns].GetKernel().GetCredPairs()
	if len(installed) != len(stored)+1 || !slices.EqualFunc(installed[:len(stored)], stored, equalPair) ||
		!reflect.DeepEqual(installed[len(stored)].GetEntitlements().GetGrants(), sliceWriterGrants) {
		t.Fatal("admin must delegate just the writer grants and keep the other pairs")
	}
}

func TestBootstrapTenantAdminConcurrentTenants(t *testing.T) {
	t.Setenv("SEATRIALS_HOME", t.TempDir())
	admin := &fakeTenantAdmin{ancestor: true, callerGrants: []string{"KERNEL_ANY"}, bootstrapped: map[string]bool{},
		configs: map[string]*tenant_config_pb.TenantConfig{}}
	var wg sync.WaitGroup
	for _, tenant := range []string{"alpha", "beta"} {
		wg.Go(func() {
			ns, name := "/tenants/"+tenant, "admin-"+tenant
			public, _, err := generateCredential(name, ns, tenantFirstAdminGrants)
			if err != nil {
				t.Error(err)
				return
			}
			if err := installTenantAdmin(context.Background(), admin, ns, name); err != nil {
				t.Error(err)
				return
			}
			pair, err := tenantPair(ns, name, public)
			admin.mu.Lock()
			defer admin.mu.Unlock()
			stored := admin.configs[ns].GetKernel().GetCredPairs()
			if err != nil || !admin.bootstrapped[ns] || len(stored) != 1 || !proto.Equal(stored[0], pair) {
				t.Errorf("%s did not bootstrap its own admin", ns)
			}
		})
	}
	wg.Wait()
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
