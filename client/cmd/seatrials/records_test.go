// Copyright (c) 2026 Jody Scott
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"strings"
	"testing"

	"google.golang.org/protobuf/proto"

	tenantecho_pb "github.com/tacplus-dev/fleet-seatrials/client/tacplus/types/services/tenantecho"
)

// A level names one of tenantecho's two record types; anything else is refused before any call,
// remote too, since REMOTE durability was retired (tacplus#1320).
func TestParseLevel(t *testing.T) {
	for s, want := range map[string]tenantecho_pb.RecordLevel{
		"memory": tenantecho_pb.RecordLevel_RECORD_LEVEL_MEMORY,
		"local":  tenantecho_pb.RecordLevel_RECORD_LEVEL_LOCAL,
	} {
		if got, err := parseLevel(s); err != nil || got != want {
			t.Errorf("parseLevel(%q) = %v, %v; want %v", s, got, err, want)
		}
	}
	for _, s := range []string{"", "MEMORY", "unspecified", "disk", "remote"} {
		if _, err := parseLevel(s); err == nil {
			t.Errorf("parseLevel(%q): no error", s)
		}
	}
}

// record apply's ops: VERB:LEVEL:KEY=VALUE, and replace-if-unchanged's revision after the value's last @.
func TestParseApplyOp(t *testing.T) {
	for s, want := range map[string]*tenantecho_pb.RecordApplyOp{
		"put:local:e2e-1-k=v": {Verb: tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_PUT,
			Level: tenantecho_pb.RecordLevel_RECORD_LEVEL_LOCAL, Key: "e2e-1-k", Value: "v"},
		"insert-if-absent:memory:k=": {Verb: tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_INSERT_IF_ABSENT,
			Level: tenantecho_pb.RecordLevel_RECORD_LEVEL_MEMORY, Key: "k"},
		"put:local:k=a=b@c": {Verb: tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_PUT,
			Level: tenantecho_pb.RecordLevel_RECORD_LEVEL_LOCAL, Key: "k", Value: "a=b@c"},
		"replace-if-unchanged:local:k=v@1@42": {Verb: tenantecho_pb.RecordApplyVerb_RECORD_APPLY_VERB_REPLACE_IF_UNCHANGED,
			Level: tenantecho_pb.RecordLevel_RECORD_LEVEL_LOCAL, Key: "k", Value: "v@1", ExpectedRevision: 42},
	} {
		got, err := parseApplyOp(s)
		if err != nil || !proto.Equal(got, want) {
			t.Errorf("parseApplyOp(%q) = %v, %v; want %v", s, got, err, want)
		}
	}
	for s, why := range map[string]string{
		"put:local":                         "not VERB:LEVEL:KEY=VALUE",
		"put:local:k":                       "not VERB:LEVEL:KEY=VALUE",
		"put:local:=v":                      "not VERB:LEVEL:KEY=VALUE",
		"delete:local:k=v":                  "is not put, insert-if-absent or replace-if-unchanged",
		"put:disk:k=v":                      "is not memory or local",
		"put:remote:k=v":                    "is not memory or local",
		"replace-if-unchanged:local:k=v":    "needs KEY=VALUE@REVISION",
		"replace-if-unchanged:local:k=v@x1": "is not a number",
	} {
		if _, err := parseApplyOp(s); err == nil || !strings.Contains(err.Error(), why) {
			t.Errorf("parseApplyOp(%q): error %v, want one saying %q", s, err, why)
		}
	}
}
