// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"os"
	"slices"
	"strings"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"

	"github.com/tacplus-dev/fleet-seatrials/client/tacplus/grants"
	credentials_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/common/credentials"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
	configpush_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/configpush"
	spec_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/sys/spec"
)

const (
	kernelSliceField = 1 // kernel's registered tenant_slice_field
	createSliceGrant = "STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD"
	getSliceGrant    = "STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD"
	updateSliceGrant = "STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD"
)

// sliceWriterGrants is the explicit per-tenant settings-write grant (#139).
// Each operation needs its exact grant. A separate pair holds just these
// three for least privilege (no DELETE: nothing here deletes a slice record), and the
// tenant admin pair keeps its own grants.
var sliceWriterGrants = []string{
	createSliceGrant,
	getSliceGrant,
	updateSliceGrant,
}

func tenantAdmin(args []string) error {
	return tenantGrantsCommand(args, "admin", "credential name (an ancestor admin)", installTenantAdmin)
}

func tenantSettingsWriter(args []string) error {
	return tenantGrantsCommand(args, "settings-writer", "tenant admin credential name", installSettingsWriter)
}

func tenantGrantsCommand(args []string, command, asHelp string, install func(context.Context, tenantGrantsAdmin, string, string) error) error {
	fs := flag.NewFlagSet("tenant "+command, flag.ContinueOnError)
	as := fs.String("as", "root", asHelp)
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 2 {
		return fmt.Errorf("usage: seatrials tenant %s [--as NAME] /tenants/NAME CREDNAME", command)
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	return install(ctx, m.Grpc().Clients().Services().TenantAdminClient(), fs.Arg(0), fs.Arg(1))
}

type tenantGrantsAdmin interface {
	tenantConfigReader
	UpdateTenantGrants(context.Context, *kernel_pb.UpdateTenantGrantsRequest, ...grpc.CallOption) (*kernel_pb.UpdateTenantGrantsResponse, error)
}

func installTenantAdmin(ctx context.Context, admin tenantGrantsAdmin, ns, name string) error {
	cf, _, err := loadCred(name)
	if err != nil {
		return err
	}
	pair, err := tenantPair(ns, name, cf.Pair)
	if err != nil {
		return err
	}
	cfg, err := tenantConfigForPair(ctx, admin, ns)
	if err != nil {
		return err
	}
	stored := cfg.Kernel.GetCredPairs()
	for _, p := range stored {
		if p.GetId() == pair.GetId() {
			printJSON(map[string]any{"tenant": ns, "cred_pair": pair.GetId(), "bootstrapped": false, "exists": true})
			return nil
		}
	}
	updated, err := admin.UpdateTenantGrants(ctx, &kernel_pb.UpdateTenantGrantsRequest{
		TenantNamespace: ns,
		CredPairs:       append(stored, pair),
	})
	if status.Code(err) == codes.PermissionDenied {
		secret := envOr("FLEET_ADMIN_CRED_SECRET_PREFIX", "fleet-admin-cred") + "-" + strings.TrimPrefix(ns, "/tenants/") + "-seatrials"
		return fmt.Errorf("UpdateTenantGrants: %w: kernel bootstraps a tenant's first admin pair once; if another pair was installed, %s's key is not its key (secret %s was regenerated or never installed); Jody must decide how to proceed", err, name, secret)
	}
	if err != nil {
		return fmt.Errorf("UpdateTenantGrants: %w", err)
	}
	printJSON(map[string]any{"tenant": ns, "cred_pair": pair.GetId(), "bootstrapped": true, "cred_pairs": len(updated.GetCredPairs())})
	return nil
}

func installSettingsWriter(ctx context.Context, admin tenantGrantsAdmin, ns, name string) error {
	cfg, err := tenantConfigForPair(ctx, admin, ns)
	if err != nil {
		return err
	}
	replaceID := func(id string) bool { return keygenID(name, id) }
	// A writer needs its own name. Reusing an admin's would overwrite its
	// local key before kernel could refuse to remove its pair.
	for _, p := range cfg.Kernel.GetCredPairs() {
		if !replaceID(p.GetId()) {
			continue
		}
		g := grants.Normalize(p.GetEntitlements().GetGrants())
		if slices.Contains(g, "KERNEL_TENANT_ADMIN_UPDATE_TENANT_CONFIG") || slices.Contains(g, "KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS") {
			return fmt.Errorf("credential %q administers tenant %q: the settings writer needs its own name", name, ns)
		}
	}
	public, _, err := generateCredential(name, ns, sliceWriterGrants)
	if err != nil {
		return err
	}
	pair, err := tenantPair(ns, name, public)
	if err != nil {
		return err
	}
	updated, err := admin.UpdateTenantGrants(ctx, &kernel_pb.UpdateTenantGrantsRequest{
		TenantNamespace: ns,
		CredPairs:       withPair(cfg.Kernel.GetCredPairs(), pair, replaceID),
	})
	if err != nil {
		return fmt.Errorf("UpdateTenantGrants: %w", err)
	}
	printJSON(map[string]any{
		"tenant": ns, "cred_pair": pair.GetId(), "cred_pairs": len(updated.GetCredPairs()), "grants": sliceWriterGrants,
	})
	return nil
}

// keygenID recognizes NAME followed by keygen's eight random bytes in hex.
// A longer name beginning with NAME- belongs to another credential.
func keygenID(name, id string) bool {
	suffix, ok := strings.CutPrefix(id, name+"-")
	if !ok || len(suffix) != 16 {
		return false
	}
	_, err := hex.DecodeString(suffix)
	return err == nil
}

type sliceWriter interface {
	CreateTenantSliceRecord(context.Context, *configpush_pb.CreateTenantSliceRecordRequest, ...grpc.CallOption) (*configpush_pb.CreateTenantSliceRecordResponse, error)
	GetTenantSliceRecord(context.Context, *configpush_pb.GetTenantSliceRecordRequest, ...grpc.CallOption) (*configpush_pb.GetTenantSliceRecordResponse, error)
	UpdateTenantSliceRecord(context.Context, *configpush_pb.UpdateTenantSliceRecordRequest, ...grpc.CallOption) (*configpush_pb.UpdateTenantSliceRecordResponse, error)
}

func tenantSettings(args []string) error {
	fs := flag.NewFlagSet("tenant settings", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	tenant := fs.String("tenant", "", "the target tenant's tid, the route field (unset: the credential's own tenant's, its token's tid claim)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return errors.New("usage: seatrials tenant settings [--as NAME] [--tenant TID] FILE")
	}
	return applySettingsFile(fs.Arg(0), func(item *configpush_pb.TenantSliceRecord) error {
		m, done, err := manager(*as)
		if err != nil {
			return err
		}
		defer done()
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		return writeTenantSettings(ctx, m.Grpc().Clients().Services().SliceWriterClient(), *as, routeTenant(*tenant, *as), item)
	})
}

// applySettingsFile checks the settings before opening the client. A typo
// in FILE or a setting kernel would refuse on push is a local error even
// before login. Stratum stores the deterministic binary form in kernel's slice.
func applySettingsFile(file string, write func(*configpush_pb.TenantSliceRecord) error) error {
	b, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	var settings credentials_pb.KernelTenantSettings
	if err := protojson.Unmarshal(b, &settings); err != nil {
		return fmt.Errorf("KernelTenantSettings in %s: %w", file, err)
	}
	if err := credentials_pb.ValidateKernelTenantSettings(&settings); err != nil {
		return fmt.Errorf("ValidateKernelTenantSettings in %s: %w", file, err)
	}
	value, err := proto.MarshalOptions{Deterministic: true}.Marshal(&settings)
	if err != nil {
		return fmt.Errorf("marshaling KernelTenantSettings: %w", err)
	}
	return write(&configpush_pb.TenantSliceRecord{SliceField: kernelSliceField, Value: value})
}

// Create installs the first settings; only AlreadyExists calls for a revision-checked Update.
// Surface ABORTED to the caller rather than overwriting a concurrent edit.
func writeTenantSettings(ctx context.Context, client sliceWriter, as, tenant string, item *configpush_pb.TenantSliceRecord) error {
	const local = spec_pb.Durability_DURABILITY_LOCAL
	created, err := client.CreateTenantSliceRecord(ctx, &configpush_pb.CreateTenantSliceRecordRequest{
		Item: item, Durability: local, TargetTenant: tenant,
	})
	out := map[string]any{"tenant": tenant, "slice_field": item.GetSliceField()}
	switch status.Code(err) {
	case codes.OK:
		out["written"], out["revision"], out["durability"] = "created", created.GetRevision(), created.GetDurability().String()
	case codes.AlreadyExists:
		got, err := client.GetTenantSliceRecord(ctx, &configpush_pb.GetTenantSliceRecordRequest{
			SliceField: item.GetSliceField(), TargetTenant: tenant,
		})
		if err != nil {
			return sliceWriteError("GetTenantSliceRecord", err, as, getSliceGrant)
		}
		if got.GetRevision() <= 0 {
			return errors.New("GetTenantSliceRecord: missing or invalid revision")
		}
		updated, err := client.UpdateTenantSliceRecord(ctx, &configpush_pb.UpdateTenantSliceRecordRequest{
			Item: item, Durability: local, TargetTenant: tenant, ExpectedRevision: got.GetRevision(),
		})
		if err != nil {
			return sliceWriteError("UpdateTenantSliceRecord", err, as, updateSliceGrant)
		}
		out["written"], out["revision"], out["durability"] = "updated", updated.GetRevision(), updated.GetDurability().String()
	default:
		return sliceWriteError("CreateTenantSliceRecord", err, as, createSliceGrant)
	}
	printJSON(out)
	return nil
}

func sliceWriteError(call string, err error, as, grant string) error {
	if status.Code(err) == codes.PermissionDenied {
		return fmt.Errorf("%s: %w: the credential %s needs the grant %s", call, err, as, grant)
	}
	return fmt.Errorf("%s: %w", call, err)
}
