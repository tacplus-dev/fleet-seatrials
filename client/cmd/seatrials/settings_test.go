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
	"strings"
	"testing"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"

	credentials_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/common/credentials"
	entitlements_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/entitlements"
	tenant_config_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/tenant_config"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
	configpush_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/configpush"
	key_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/key"
	spec_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/spec"
)

type fakeTenantAdmin struct {
	config          *tenant_config_pb.TenantConfig
	getNS, updateNS string
}

func (f *fakeTenantAdmin) GetTenantConfig(_ context.Context, req *kernel_pb.GetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.getNS = req.GetTenantNamespace()
	return proto.CloneOf(f.config), nil
}

func (f *fakeTenantAdmin) UpdateTenantConfig(_ context.Context, req *kernel_pb.SetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.updateNS, f.config = req.GetTenantNamespace(), req.GetConfig()
	return f.config, nil
}

// settings-writer generates keygen's tenant pair with just the three exact
// grants. Only the public half can reach the tenant config or stdout.
func TestSettingsWriterCredential(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("SEATRIALS_HOME", dir)
	want := []string{
		"STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD",
		"STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD",
		"STRATUM_SLICE_WRITER_DELETE_TENANT_SLICE_RECORD",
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
	admin := &fakeTenantAdmin{config: &tenant_config_pb.TenantConfig{Kernel: &credentials_pb.KernelTenantConfig{CredPairs: existing}}}
	out, err := captured(t, func() error {
		return installSettingsWriter(context.Background(), admin, ns, name)
	})
	if err != nil {
		t.Fatal(err)
	}
	if admin.getNS != ns || admin.updateNS != ns {
		t.Fatalf("read tenant %q, updated %q, want %q", admin.getNS, admin.updateNS, ns)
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
	installed := admin.config.GetKernel().GetCredPairs()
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
	admin := &fakeTenantAdmin{config: &tenant_config_pb.TenantConfig{Kernel: &credentials_pb.KernelTenantConfig{CredPairs: []*credentials_pb.CredPair{pair}}}}
	err := installSettingsWriter(context.Background(), admin, pair.GetTenantName(), "alpha")
	if err == nil || !strings.Contains(err.Error(), "administers tenant") || admin.updateNS != "" {
		t.Fatalf("admin name: %v, updated %q", err, admin.updateNS)
	}
	if _, err := os.Stat(filepath.Join(dir, "alpha.cred.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("admin name: wrote a key, stat returned %v", err)
	}
}

type fakeSliceWriter struct {
	creates   []*configpush_pb.CreateTenantSliceRecordRequest
	updates   []*configpush_pb.UpdateTenantSliceRecordRequest
	createErr error
	updateErr error
}

func (f *fakeSliceWriter) CreateTenantSliceRecord(_ context.Context, req *configpush_pb.CreateTenantSliceRecordRequest, _ ...grpc.CallOption) (*configpush_pb.CreateTenantSliceRecordResponse, error) {
	f.creates = append(f.creates, req)
	if f.createErr != nil {
		return nil, f.createErr
	}
	return &configpush_pb.CreateTenantSliceRecordResponse{Revision: 7, Durability: spec_pb.Durability_DURABILITY_LOCAL}, nil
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
			if len(f.creates)+len(f.updates) != 0 {
				t.Fatal("invalid settings reached SliceWriter")
			}
		})
	}
}

// Only AlreadyExists falls back to Update, with the same route, durability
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
	other := status.Error(codes.Unavailable, "down")
	for _, c := range []struct {
		name                 string
		createErr, updateErr error
		wantUpdates          int
		written              string
		revision             int
		wantErr              string
	}{
		{"create", nil, nil, 0, "created", 7, ""},
		{"update", exists, nil, 1, "updated", 12, ""},
		{"create denied", denied, nil, 0, "", 0, "CreateTenantSliceRecord: " + denied.Error() + ": the credential writer needs the grant STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD"},
		{"update denied", exists, denied, 1, "", 0, "UpdateTenantSliceRecord: " + denied.Error() + ": the credential writer needs the grant STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD"},
		{"create unavailable", other, nil, 0, "", 0, "CreateTenantSliceRecord: " + other.Error()},
		{"update unavailable", exists, other, 1, "", 0, "UpdateTenantSliceRecord: " + other.Error()},
	} {
		t.Run(c.name, func(t *testing.T) {
			f := &fakeSliceWriter{createErr: c.createErr, updateErr: c.updateErr}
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
			if c.wantUpdates == 1 {
				u := f.updates[0]
				if u.GetTargetTenant() != tid || u.GetDurability() != req.GetDurability() || !proto.Equal(u.GetItem(), req.GetItem()) {
					t.Fatalf("Update request = %v, Create = %v", u, req)
				}
			}
			if c.wantErr != "" {
				cause := c.createErr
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
