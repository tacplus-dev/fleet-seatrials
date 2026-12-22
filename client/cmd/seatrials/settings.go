// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"

	credentials_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/common/credentials"
	entitlements_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/generated/entitlements"
	kernel_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/kernel"
)

func tenantAdmin(args []string) error {
	fs := flag.NewFlagSet("tenant admin", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name (an ancestor admin)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 2 {
		return errors.New("usage: seatrials tenant admin [--as NAME] /tenants/NAME CREDNAME")
	}
	m, done, err := manager(*as)
	if err != nil {
		return err
	}
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	return installTenantAdmin(ctx, m.Grpc().Clients().Services().TenantAdminClient(), fs.Arg(0), fs.Arg(1))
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
	// A credential file an older client wrote may name grants this one no longer gives.
	pair.Entitlements = &entitlements_pb.TokenEntitlements{Grants: tenantFirstAdminGrants}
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
	if err != nil {
		return fmt.Errorf("UpdateTenantGrants: %w", err)
	}
	printJSON(map[string]any{"tenant": ns, "cred_pair": pair.GetId(), "bootstrapped": true, "cred_pairs": len(updated.GetCredPairs())})
	return nil
}

func tenantSettings(args []string) error {
	fs := flag.NewFlagSet("tenant settings", flag.ContinueOnError)
	as := fs.String("as", "root", "credential name")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 2 {
		return errors.New("usage: seatrials tenant settings [--as NAME] /tenants/NAME FILE")
	}
	settings, err := readSettingsFile(fs.Arg(1))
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
	return writeTenantSettings(ctx, m.Grpc().Clients().Services().TenantAdminClient(), fs.Arg(0), settings)
}

func readSettingsFile(file string) (*credentials_pb.KernelTenantSettings, error) {
	b, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	var settings credentials_pb.KernelTenantSettings
	if err := protojson.Unmarshal(b, &settings); err != nil {
		return nil, fmt.Errorf("KernelTenantSettings in %s: %w", file, err)
	}
	if err := credentials_pb.ValidateKernelTenantSettings(&settings); err != nil {
		return nil, fmt.Errorf("ValidateKernelTenantSettings in %s: %w", file, err)
	}
	return &settings, nil
}

// writeTenantSettings sets the tenant's sign-in settings, which kernel keeps in
// the tenant's config (kernel#134). UpdateTenantConfig replaces that config and
// takes no revision, so this sends back all it read: of two writers that read
// the same config the later one wins, and the earlier one's change is lost.
// Settings already stored are not written again.
func writeTenantSettings(ctx context.Context, admin tenantConfigAdmin, ns string, settings *credentials_pb.KernelTenantSettings) error {
	cfg, err := tenantConfigForPair(ctx, admin, ns)
	if err != nil {
		return err
	}
	written := "unchanged"
	if !proto.Equal(cfg.Kernel.GetSettings(), settings) {
		cfg.Kernel.Settings = settings
		if _, err := admin.UpdateTenantConfig(ctx, &kernel_pb.SetTenantConfigRequest{TenantNamespace: ns, Config: cfg}); err != nil {
			return fmt.Errorf("UpdateTenantConfig: %w", err)
		}
		written = "updated"
	}
	printJSON(map[string]any{"tenant": ns, "written": written})
	return nil
}
