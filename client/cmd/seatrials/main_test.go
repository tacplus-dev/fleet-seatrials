// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	credentials_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/common/credentials"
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
