# Fresh-install Stratum checks

Use a fresh fixture. Do not apply this fleet as an in-place migration or delete existing claims.
Pin the fleet, Operator, Stratum and generated clients together before deploying. Run the normal
pipeline render and `deploy/stratum-journal_test.sh` with that Operator. Each configured tenant
gets a three-member StatefulSet in its own namespace. Each member mounts its own ReadWriteOncePod
claim at `/var/lib/stratum`. A LOCAL write requires two durable copies.

The `stratum/durability-levels` item writes through TenantEcho, requests PodFaults through
deploymentproxy, waits for replacement pods to become Ready, and checks the LOCAL value and
revision. MEMORY may be lost. A failed or unavailable restart cannot demonstrate recovery.

For supplemental offline evidence, use `deploy/stratum-restart.jq` with the trusted captures
listed in its header. It checks all three replacement identities against their original
claims and disks. Keep only the boolean result. A restart does not prove recovery from loss
of a volume. Run the separate block-storage restore drill before accepting that claim.
