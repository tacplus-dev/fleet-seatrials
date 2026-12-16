# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Renderers can omit default fields, but the explicit message must survive.
# Unknown fields (including alternate JSON spellings) must not grant a role.
{tenant_services: [], platform_services: [], requester_may_watch: false} as $empty |
(has("traceRoles") | not) and
(.trace_roles | type == "object" and ($empty + .) == $empty)
