// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/base64"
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
	tenant_config_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/tenant_config"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
)

// tenant create gives the tenant the tenant admin's grants as its ceiling;
// --no-ceiling gives it none, so a sub-tenant of a tenant whose own ceiling is
// unset (the registry's, before kernel#81) is still made (the suite's
// tenants/create, #88).
func TestCreateTenantRequestCeiling(t *testing.T) {
	r := createTenantRequest("/tenants/alpha/e2e-1", false)
	if got := r.GetConstraints().GetEntitlementsCeiling().GetGrants(); r.GetTenantNamespace() != "/tenants/alpha/e2e-1" || !reflect.DeepEqual(got, tenantAdminGrants) {
		t.Fatalf("got %q with ceiling %v, want /tenants/alpha/e2e-1 with %v", r.GetTenantNamespace(), got, tenantAdminGrants)
	}
	if r := createTenantRequest("/tenants/alpha/e2e-1", true); r.GetConstraints() != nil {
		t.Fatalf("--no-ceiling: got constraints %v, want none", r.GetConstraints())
	}
}

func ids(pairs []*credentials_pb.CredPair) []string {
	out := []string{}
	for _, p := range pairs {
		out = append(out, p.GetId())
	}
	return out
}

func pairs(ids ...string) []*credentials_pb.CredPair {
	out := []*credentials_pb.CredPair{}
	for _, id := range ids {
		out = append(out, &credentials_pb.CredPair{Id: id})
	}
	return out
}

type fakeConfigAdmin struct {
	reads  []string
	writes []*kernel_pb.SetTenantConfigRequest
	answer *tenant_config_pb.TenantConfig
	err    error
}

func (f *fakeConfigAdmin) GetTenantConfig(_ context.Context, req *kernel_pb.GetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.reads = append(f.reads, req.GetTenantNamespace())
	return f.answer, f.err
}

func (f *fakeConfigAdmin) UpdateTenantConfig(_ context.Context, req *kernel_pb.SetTenantConfigRequest, _ ...grpc.CallOption) (*tenant_config_pb.TenantConfig, error) {
	f.writes = append(f.writes, req)
	return f.answer, f.err
}

func TestGetTenantConfigTo(t *testing.T) {
	ns := "/tenants/alpha"
	file := filepath.Join(t.TempDir(), "config.json")
	cfg := &tenant_config_pb.TenantConfig{Kernel: &credentials_pb.KernelTenantConfig{CredPairs: pairs("alpha-1", "alpha-2")}}
	admin := &fakeConfigAdmin{answer: cfg}
	n, err := getTenantConfigTo(t.Context(), admin, ns, file)
	if err != nil || n != 2 {
		t.Fatalf("getTenantConfigTo = %d, %v; want 2, nil", n, err)
	}
	if !reflect.DeepEqual(admin.reads, []string{ns}) || len(admin.writes) != 0 {
		t.Fatalf("got reads %v, writes %v; want one read of %s", admin.reads, admin.writes, ns)
	}
	if fi, err := os.Stat(file); err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("%s: %v, %v; want a file 0600", file, fi, err)
	}
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	var got tenant_config_pb.TenantConfig
	if err := protojson.Unmarshal(data, &got); err != nil || !proto.Equal(&got, cfg) || !strings.Contains(string(data), `"cred_pairs"`) {
		t.Fatalf("file holds %s (%v); want %v with proto field names", data, err, cfg)
	}
}

func TestGetTenantConfigRefused(t *testing.T) {
	file := filepath.Join(t.TempDir(), "config.json")
	admin := &fakeConfigAdmin{err: status.Error(codes.PermissionDenied, "stale tenant incarnation")}
	_, err := getTenantConfigTo(t.Context(), admin, "/tenants/alpha", file)
	if status.Code(err) != codes.PermissionDenied || !strings.HasPrefix(err.Error(), "GetTenantConfig: rpc error: code = PermissionDenied") {
		t.Fatalf("getTenantConfigTo = %v; want GetTenantConfig refusal", err)
	}
	if _, err := os.Stat(file); !os.IsNotExist(err) {
		t.Fatalf("stat %s: %v; want no file", file, err)
	}
}

func TestPutTenantConfigFrom(t *testing.T) {
	ns := "/tenants/alpha"
	file := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(file, []byte(`{"kernel":{"cred_pairs":[{"id":"alpha-1"},{"id":"alpha-2"}]}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg := &tenant_config_pb.TenantConfig{Kernel: &credentials_pb.KernelTenantConfig{CredPairs: pairs("alpha-1", "alpha-2")}}
	admin := &fakeConfigAdmin{answer: &tenant_config_pb.TenantConfig{Kernel: &credentials_pb.KernelTenantConfig{CredPairs: pairs("alpha-1")}}}
	n, err := putTenantConfigFrom(t.Context(), admin, ns, file)
	if err != nil || n != 1 {
		t.Fatalf("putTenantConfigFrom = %d, %v; want the answer's one pair", n, err)
	}
	want := &kernel_pb.SetTenantConfigRequest{TenantNamespace: ns, Config: cfg}
	if len(admin.reads) != 0 || len(admin.writes) != 1 || !proto.Equal(admin.writes[0], want) {
		t.Fatalf("got reads %v, writes %v; want one write of %v", admin.reads, admin.writes, want)
	}
}

func TestPutTenantConfigRefused(t *testing.T) {
	file := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(file, []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	admin := &fakeConfigAdmin{err: status.Error(codes.PermissionDenied, "stale tenant incarnation")}
	_, err := putTenantConfigFrom(t.Context(), admin, "/tenants/alpha", file)
	if status.Code(err) != codes.PermissionDenied || !strings.HasPrefix(err.Error(), "UpdateTenantConfig: rpc error: code = PermissionDenied") {
		t.Fatalf("putTenantConfigFrom = %v; want UpdateTenantConfig refusal", err)
	}
}

func TestPutTenantConfigInvalidFile(t *testing.T) {
	file := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(file, []byte(`{"unknown":true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	admin := &fakeConfigAdmin{}
	_, err := putTenantConfigFrom(t.Context(), admin, "/tenants/alpha", file)
	if err == nil || !strings.Contains(err.Error(), file) || len(admin.reads) != 0 || len(admin.writes) != 0 {
		t.Fatalf("got %v, reads %v, writes %v; want an error naming %s and no RPC", err, admin.reads, admin.writes, file)
	}
}

// tenant cred keeps every other pair, and replaces one of the same id.
func TestWithPairKeepsOthers(t *testing.T) {
	got := ids(withPair(pairs("alpha-1", "ci-alpha-1", "alpha-2"), &credentials_pb.CredPair{Id: "alpha-2"}, tenantCredReplacement("alpha", false)))
	if want := []string{"alpha-1", "ci-alpha-1", "alpha-2"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

// tenant cred --replace drops the earlier pairs of the credential's name, and
// only those: the client-steps job's fresh pair each run leaves one (#77).
func TestWithPairReplacesTheName(t *testing.T) {
	got := ids(withPair(pairs("ci-alpha-1", "alpha-1", "ci-alpha-2", "ci-alphabet-1"), &credentials_pb.CredPair{Id: "ci-alpha-3"}, tenantCredReplacement("ci-alpha", true)))
	if want := []string{"alpha-1", "ci-alphabet-1", "ci-alpha-3"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

// SEATRIALS_HOME is where keys and tokens live when it is set.
func TestHomeFromTheEnvironment(t *testing.T) {
	d := filepath.Join(t.TempDir(), "seatrials")
	t.Setenv("SEATRIALS_HOME", d)
	got, err := home()
	if err != nil || got != d {
		t.Fatalf("home() = %q, %v; want %q", got, err, d)
	}
	if fi, err := os.Stat(d); err != nil || fi.Mode().Perm() != 0o700 {
		t.Fatalf("%s: %v, %v; want a directory 0700", d, fi, err)
	}
}

// jwt is an unsigned-looking JWT with the given payload, as ParseToken reads it.
func jwt(payload string) string {
	enc := base64.RawURLEncoding.EncodeToString
	return enc([]byte(`{"alg":"ES256","kid":"kernel"}`)) + "." + enc([]byte(payload)) + "." + enc([]byte("sig"))
}

// The route field defaults to the tid of the credential's own tenant, the tid
// claim of the token login saved (kernel#32): a tenant credential's ping is
// routed to its own tenant's instance, and is not refused for an empty route
// (#95). --tenant names another; a token with no tid (root's) leaves it unset.
func TestRouteTenantFromTheToken(t *testing.T) {
	d := t.TempDir()
	t.Setenv("SEATRIALS_HOME", d)
	if err := os.WriteFile(filepath.Join(d, "ci-alpha.token"), []byte(jwt(`{"iss":"kernel","namespace":"/tenants/alpha","tid":"741kqltx"}`)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(d, "root.token"), []byte(jwt(`{"iss":"kernel","namespace":"/"}`)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct{ flag, cred, want string }{
		{"", "ci-alpha", "741kqltx"},
		{"ewqybj38", "ci-alpha", "ewqybj38"},
		{"", "root", ""},
		{"741kqltx", "root", "741kqltx"},
		{"", "nobody", ""},
	} {
		if got := routeTenant(c.flag, c.cred); got != c.want {
			t.Errorf("routeTenant(%q, %q) = %q, want %q", c.flag, c.cred, got, c.want)
		}
	}
}
