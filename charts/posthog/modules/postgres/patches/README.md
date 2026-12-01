# PostgreSQL Post-Migration Patches

SQL files in this directory compensate for upstream PostHog PostgreSQL migration gaps (for example squashed migrations dropping `DEFAULT` clauses required by non-Django services).

## Contract
- **Naming**: Files must match `^[0-9]{3}-[a-z0-9][a-z0-9._-]*\.sql$` (for example `001-event-definition-default.sql`).
- **Execution**: Helm auto-discovers all `.sql` files here in sorted order, mounts them at `/opt/posthog/patches/`, and executes them in the single `postgres-patches` initContainer right after `migrate-postgres`.
- **Safety & Idempotency**:
  - Wrap each file in an explicit transaction (`BEGIN; ... COMMIT;`) with bounded `SET LOCAL lock_timeout` and `SET LOCAL statement_timeout`.
  - Check catalog state before acquiring `ACCESS EXCLUSIVE` locks so subsequent upgrades are non-blocking no-ops once fixed.
  - Validate expected tables/columns and abort on mismatch (`psql --set=ON_ERROR_STOP=1`).
- **Lifecycle**: Delete a patch file here once upstream PostHog includes the fix in its squashed migrations (if no `.sql` files remain, the `postgres-patches` initContainer is omitted automatically).

## Patches

| File | Description |
| --- | --- |
| `001-event-definition-default.sql` | Restores `DEFAULT 'allow'` on `public.posthog_eventdefinition.enforcement_mode`. Upstream PostHog's squashed initial migrations dropped migration `1013`'s database default, leaving a Python-only Django default that causes non-Django Rust writers (`property-defs-rs` and `property-defs-ai`) to fail inserts with `SQLSTATE 23502` (`NOT NULL` violation). |
