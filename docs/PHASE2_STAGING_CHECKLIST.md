# WeCare PMS — Phase 2 Staging Go/No-Go Checklist

**Target Architecture:** Cloudflare Pages Free + Render Free + Supabase Free (**$0/month**)  
**Rule:** Do **NOT** begin Phase 3 (application cutover) or Production migration until every `[ ]` gate below is verified and signed off on Staging.

---

## Gate 0: Pre-Execution Approvals & Clean Baseline (`STOP GATE`)
- [x] **`P1-FIX-01`** (Admin handover authorization & deadlock elimination across `003_triggers_and_functions.sql` & `004_rls_policies.sql`) implemented and locally verified against PG 15.
- [x] **`P1-FIX-01b` (Option A)** (strictly original assigned counselor follow-up deliveries only across `003` & `004`) implemented and locally verified against PG 15.
- [x] **`P1-FIX-02`** (`scripts/backup_crypto.ts` portable key-path resolution, 256 MB memory guard, and buffer zeroization) implemented and unit tested.
- [ ] User explicitly approved Phase 2 Staging execution after reviewing revised ZIP.
- [ ] Production SQLite file `/app/applet/data/consultancy_pms.sqlite` SHA-256 verified untouched and isolated encrypted snapshot created in protected backup directory.

---

## Gate 1: Staging Provisioning & Secret Hygiene
- [ ] Separate **Supabase Free Staging project** provisioned (`wecare-pms-staging`).
- [ ] `.env.staging.local` created locally (never committed to repo, never pasted into chat).
- [ ] Passwords set for `wecare_migrator`, `wecare_app_user`, and `wecare_outbox_worker`.
- [ ] IPv4 **Session Pooler (`:5432`)** and **Transaction Pooler (`:6543`)** URLs tested from Render-like IPv4 egress.

---

## Gate 2: Schema, Roles, Triggers, RLS & Realtime Verification
- [ ] `001_schema.sql`, `002_roles_and_grants.sql`, `003_triggers_and_functions.sql`, and `004_rls_policies.sql` applied cleanly with zero SQL errors.
- [ ] `pg_publication_tables` confirms `tasks`, `notifications`, and `document_handovers` are active in `supabase_realtime` (enabled via Dashboard Replication if `003` emitted privilege notice).
- [ ] `scripts/verify_schema_security.sql` passed with 0 failures on Staging.
- [ ] `RUN_LIVE_PG_TESTS=1 npx tsx --test tests/phase1_security_and_migration.test.ts` executed on Staging with Test #12 passing (`0 failed, 0 skipped`).

---

## Gate 3: Data Migration & Parity Verification
- [ ] Isolated SQLite snapshot + `tests/fixtures/handover_sync_synthetic_fixture.json` dry-run SQL inspected.
- [ ] `migrate_sqlite_to_pg.ts --apply` succeeded in single transaction with zero skipped conflicts.
- [ ] All 24 tables show **exact row count & SHA-256 content parity** between Staging SQLite source and Staging Postgres.
- [ ] `task_id_seq` (> `1000` / max numeric task ID), `handover_sequences`, `handover_request_sequences`, and `sheets_sync_queue_id_seq` verified cleanly advanced.

---

## Gate 4: 4-Role Isolation, Handover Triggers & Non-Bypassable Freeze
- [ ] `anon` blocked from all 24 tables (`0` rows / `permission denied`).
- [ ] `Admission Team` consultant blocked from reading/updating unowned students and unowned restricted handovers/notifications.
- [ ] `Counseling Team` consultant can initiate handovers; only the original assigned counselor can submit follow-up deliveries (`P1-FIX-01b` Option A); `Admission_Manager` in `Admission Team` cannot initiate handovers (`P1-FIX-01`) or hijack follow-ups; no actor can self-acknowledge or alter `counselor_id` / `receiving_employee_id` / `student_id`.
- [ ] `wecare_outbox_worker` cannot read `student_applications`, `users.email`, `documents_json`, or `google_oauth_credentials`, and succeeds on `sheets_sync_queue` + `document_handovers` sync columns.
- [ ] `system_maintenance_state.is_read_only = TRUE` blocks `wecare_app_user`, PostgREST `authenticated`, `wecare_outbox_worker`, `TRUNCATE`, and sequence RPCs (`next_task_id`, `next_handover_id`, `next_request_id`), and rejects custom GUC bypass attempts.

---

## Gate 5: Auth Cutover, Realtime & Google OAuth Dry Run
- [ ] Supabase Auth `ENABLE_SIGNUP = false` confirmed on Staging.
- [ ] 20 Staging employee accounts provisioned via Admin API and bound to `public.users.auth_user_id`.
- [ ] Inactive user (`is_active = FALSE`) rejected cleanly by RLS and Auth verification checks.
- [ ] Realtime `postgres_changes` verified with per-consultant RLS filtering.
- [ ] Google OAuth `offline` refresh token encrypted (`AES-256-GCM`), persisted in `google_oauth_credentials`, survived simulated Render restart, synced test Google Sheet, and handled key rotation + simulated revocation gracefully.

---

## Gate 6: Rollback, Disaster Recovery & $0/mo Free-Tier Stress
- [ ] `rollback_pg_to_sqlite.ts` drill exported Staging PG changes (including `is_active = false`, follow-up events, tasks, sequences) back to `/tmp/staging_rollback_verify.sqlite` passing `integrity_check` and `foreign_key_check`.
- [ ] Encrypted `pg_dump` -> `backup_crypto.ts` -> decrypt -> restore into clean DB + Admin API Auth recreation & `auth_user_id` relinking drill completed successfully.
- [ ] Staging PG size verified well under **500 MB** Supabase Free cap (<10 MB expected); Transaction Pooler (`:6543`) concurrency tested with zero leaked session role/JWT state; Render cold-start outbox drain verified.

---

**Phase 2 Sign-Off:** Ready to proceed to Phase 3 Application Cutover? `[ ] YES` / `[ ] NO`
