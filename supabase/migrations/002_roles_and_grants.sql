-- ============================================================================
-- WeCare PMS — Phase 1 Least-Privilege Roles & Grants (002_roles_and_grants.sql)
-- Separates:
--   1. wecare_migrator      : Non-superuser schema & trigger/function owner
--   2. wecare_app_user      : Express rlsPool login (NOINHERIT, NOBYPASSRLS ->
--                             switches to role 'authenticated' per transaction)
--   3. authenticated        : Application employee role enforced by RLS
--   4. wecare_outbox_worker : Express servicePool login (NOBYPASSRLS; strictly
--                             scoped to sheets outbox/tab rows/oauth/alerts)
--   5. anon / PUBLIC        : Zero privileges on public schema objects
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Create Non-Privileged Roles Idempotently
-- NOTE: Passwords for LOGIN roles must be set/rotated out-of-band during Staging
-- provisioning via Vault / psql \password (never hardcoded in migration files).
-- ----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN NOINHERIT;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wecare_migrator') THEN
    CREATE ROLE wecare_migrator NOLOGIN NOINHERIT NOBYPASSRLS NOSUPERUSER NOCREATEDB NOCREATEROLE;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wecare_app_user') THEN
    CREATE ROLE wecare_app_user LOGIN NOINHERIT NOBYPASSRLS NOSUPERUSER NOCREATEDB NOCREATEROLE;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wecare_outbox_worker') THEN
    CREATE ROLE wecare_outbox_worker LOGIN NOINHERIT NOBYPASSRLS NOSUPERUSER NOCREATEDB NOCREATEROLE;
  END IF;
END
$$;

-- Ensure current migration runner (postgres in Supabase) can transfer ownership
-- to wecare_migrator and Express rlsPool (wecare_app_user) can run SET LOCAL ROLE authenticated.
-- In Supabase, `postgres` is NOSUPERUSER with CREATEROLE + ADMIN OPTION on anon/authenticated/service_role.
GRANT wecare_migrator TO CURRENT_USER;
GRANT authenticated TO wecare_app_user;
GRANT USAGE, CREATE ON SCHEMA public TO wecare_migrator;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticator') THEN
    GRANT anon, authenticated TO authenticator;
  END IF;
END
$$;

-- ----------------------------------------------------------------------------
-- 2. Transfer Object Ownership to wecare_migrator (Locks DDL/ALTER/DROP/DISABLE TRIGGER)
-- Application, worker, and PostgREST roles never own any relation in public.
-- ----------------------------------------------------------------------------
ALTER TABLE public.users OWNER TO wecare_migrator;
ALTER TABLE public.universities OWNER TO wecare_migrator;
ALTER TABLE public.admission_intakes OWNER TO wecare_migrator;
ALTER TABLE public.university_programs OWNER TO wecare_migrator;
ALTER TABLE public.university_refund_policies OWNER TO wecare_migrator;
ALTER TABLE public.university_bank_accounts OWNER TO wecare_migrator;
ALTER TABLE public.university_documents OWNER TO wecare_migrator;
ALTER TABLE public.intake_projects OWNER TO wecare_migrator;
ALTER TABLE public.project_consultants OWNER TO wecare_migrator;
ALTER TABLE public.student_applications OWNER TO wecare_migrator;
ALTER TABLE public.intake_student_applications OWNER TO wecare_migrator;
ALTER TABLE public.tasks OWNER TO wecare_migrator;
ALTER TABLE public.notifications OWNER TO wecare_migrator;
ALTER TABLE public.audit_logs OWNER TO wecare_migrator;
ALTER TABLE public.google_sheets_config OWNER TO wecare_migrator;
ALTER TABLE public.handover_sequences OWNER TO wecare_migrator;
ALTER TABLE public.document_handovers OWNER TO wecare_migrator;
ALTER TABLE public.handover_events OWNER TO wecare_migrator;
ALTER TABLE public.sheets_sync_queue OWNER TO wecare_migrator;
ALTER TABLE public.google_sheet_tab_rows OWNER TO wecare_migrator;
ALTER TABLE public.handover_request_sequences OWNER TO wecare_migrator;
ALTER TABLE public.document_requests OWNER TO wecare_migrator;
ALTER TABLE public.system_maintenance_state OWNER TO wecare_migrator;
ALTER TABLE public.google_oauth_credentials OWNER TO wecare_migrator;
ALTER SEQUENCE public.task_id_seq OWNER TO wecare_migrator;

-- ----------------------------------------------------------------------------
-- 3. Baseline Global Revoke (Zero Implicit / Anon / Public / DDL / Truncate)
-- ----------------------------------------------------------------------------
REVOKE ALL ON SCHEMA public FROM PUBLIC, anon;
REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;

ALTER DEFAULT PRIVILEGES FOR ROLE wecare_migrator IN SCHEMA public
  REVOKE ALL ON TABLES FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE wecare_migrator IN SCHEMA public
  REVOKE ALL ON SEQUENCES FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE wecare_migrator IN SCHEMA public
  REVOKE ALL ON FUNCTIONS FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;

-- ----------------------------------------------------------------------------
-- 4. Schema USAGE Grants
-- Note: wecare_app_user gets ZERO direct table grants — queries MUST run
-- inside a transaction that has executed `SET LOCAL ROLE authenticated`.
-- ----------------------------------------------------------------------------
GRANT USAGE ON SCHEMA public TO wecare_app_user, authenticated, wecare_outbox_worker, service_role;

-- ----------------------------------------------------------------------------
-- 5. Grants for `authenticated` (Enforced Further by RLS in 004_rls_policies.sql)
-- ----------------------------------------------------------------------------
-- Read-only configuration / state
GRANT SELECT ON public.system_maintenance_state TO authenticated;
GRANT SELECT ON public.google_sheet_tab_rows TO authenticated;

-- Append-only ledger & audit tables (NO UPDATE, NO DELETE, NO TRUNCATE)
GRANT SELECT, INSERT ON public.audit_logs TO authenticated;
GRANT SELECT, INSERT ON public.handover_events TO authenticated;

-- Protected custody & request tables (NO DELETE, NO TRUNCATE)
GRANT SELECT, INSERT, UPDATE ON public.document_handovers TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.document_requests TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.sheets_sync_queue TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.google_sheets_config TO authenticated;

-- Notifications (NO DELETE, NO TRUNCATE)
GRANT SELECT, INSERT, UPDATE ON public.notifications TO authenticated;

-- Core operational tables (NO TRUNCATE; DELETE gated strictly by RLS)
GRANT SELECT, INSERT, UPDATE, DELETE ON public.users TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.universities TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.admission_intakes TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.university_programs TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.university_refund_policies TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.university_bank_accounts TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.university_documents TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.intake_projects TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.project_consultants TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.student_applications TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.intake_student_applications TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.tasks TO authenticated;

-- Sequence tables (handover_sequences, handover_request_sequences) and
-- task_id_seq receive ZERO direct grants for authenticated — incremented ONLY
-- through maintenance-freeze-checked SECURITY DEFINER functions in 003.
-- google_oauth_credentials receives ZERO privileges for authenticated/anon.

-- ----------------------------------------------------------------------------
-- 6. Grants for `wecare_outbox_worker` (Express servicePool — NO PII/Tasks/Audit)
-- ----------------------------------------------------------------------------
GRANT SELECT ON public.system_maintenance_state TO wecare_outbox_worker;
GRANT SELECT ON public.google_sheets_config TO wecare_outbox_worker;

GRANT SELECT, INSERT, UPDATE ON public.sheets_sync_queue TO wecare_outbox_worker;
GRANT SELECT, INSERT, UPDATE ON public.google_sheet_tab_rows TO wecare_outbox_worker;
GRANT SELECT, INSERT, UPDATE ON public.google_oauth_credentials TO wecare_outbox_worker;

-- Column-restricted access on document_handovers (cannot read documents_json or
-- general_remarks; cannot modify handover status or document items; no INSERT/DELETE)
GRANT SELECT (
  id,
  version,
  counselor_id,
  receiving_employee_id,
  counselor_sheet_sync_status,
  receiver_sheet_sync_status,
  master_sheet_sync_status,
  last_sync_error
) ON public.document_handovers TO wecare_outbox_worker;

GRANT UPDATE (
  counselor_sheet_sync_status,
  receiver_sheet_sync_status,
  master_sheet_sync_status,
  last_sync_error
) ON public.document_handovers TO wecare_outbox_worker;

-- Column-restricted read on users solely to render worksheet employee headers
-- (zero access to email, phone, auth_user_id, or role)
GRANT SELECT (id, name, title, team, is_active) ON public.users TO wecare_outbox_worker;

-- Alert-only INSERT into notifications (no SELECT/UPDATE/DELETE)
GRANT INSERT ON public.notifications TO wecare_outbox_worker;

-- ----------------------------------------------------------------------------
-- 7. Service Role (Supabase Admin API / Server Admin Context if ever invoked)
-- ----------------------------------------------------------------------------
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;
GRANT ALL ON ALL FUNCTIONS IN SCHEMA public TO service_role;

COMMIT;
