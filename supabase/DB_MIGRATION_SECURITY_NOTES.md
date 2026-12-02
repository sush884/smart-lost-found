# Database Security Fixes & Application Compatibility Guide

This document details all corrections made in [20261116000001_initial_schema.sql](./migrations/20261116000001_initial_schema.sql) and [storage_setup.sql](./storage_setup.sql), along with required backend/frontend updates for full cloud compatibility.

---

## Deliverable C: Security & Integrity Corrections Summary

### 1. Authentication, Role Locking & `SECURITY DEFINER` Hardening
- **Schema Creation Lockdown**: Executed `REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated` so untrusted users cannot create shadow functions/operators in `public`.
- **`SECURITY DEFINER` Search Path & Permissions**: Updated all `SECURITY DEFINER` and utility functions to `SET search_path = pg_catalog, public, auth` (`pg_catalog` first), and revoked direct `EXECUTE` permissions on trigger/internal helper functions (`handle_new_user`, `is_privileged_context`, `set_updated_at`, `guard_*`) from `PUBLIC, anon, authenticated`. RLS helpers (`is_staff_or_admin`, `is_active_admin`) are granted strictly to `authenticated`.
- **`public.handle_new_user()`**: Hardcodes `'student'` regardless of `raw_user_meta_data->>'role'`, safely captures optional `display_name` and `department`.
- **`public.is_privileged_context()`**: Detects Supabase `service_role` securely using `request.jwt.claim.role` / `request.jwt.claims` JSON claims (never relying solely on `current_user`, which resolves to the function owner inside `SECURITY DEFINER`), while permitting non-JWT SQL Editor / migration execution under `postgres` / `supabase_admin`.
- **`public.guard_profile_sensitive_columns()`**: `BEFORE UPDATE ON public.profiles` trigger blocks ordinary users (including `student`, `staff`, `moderator`, and deactivated admins) from modifying `id`, `campus_email`, `role`, or `is_active`. Only `is_privileged_context()` or `public.is_active_admin()` may alter roles or account status.
- **`public.is_staff_or_admin()` & `public.is_active_admin()`**: Explicitly require `is_active = TRUE` so deactivated moderators/admins immediately lose privileged RLS access.

### 2. Profile Privacy
- Dropped the overly broad `"Public profiles are viewable by authenticated users"` (`USING (TRUE)`) policy.
- Added `"Users can view own profile"` (`auth.uid() = id`) and `"Staff and admins can view profiles"` (`public.is_staff_or_admin()`), keeping `campus_email` and account details private from unrelated students while letting moderators review claimant info on `ModerationPage.jsx`.

### 3. Reports Schema Compatibility, Immutable Fields & `private_notes` Isolation
- Made `reports.category_id` and `reports.location_id` **nullable** (`ON DELETE SET NULL`) and added `category_name TEXT` and `location_name TEXT` plus lowercase indexes to persist optional free-text submissions from `ReportPage.jsx`.
- **Extracted `private_notes` out of `public.reports` into `public.report_private_details`**:
  - PostgreSQL RLS governs rows, not columns. Keeping `private_notes` on `public.reports` leaked confidential clues whenever any authenticated user queried active reports.
  - Now `public.report_private_details` restricts `SELECT`, `INSERT`, and `UPDATE` strictly to the report's `owner_id` or `public.is_staff_or_admin()`.
- Added **`public.guard_report_sensitive_columns()`** (`BEFORE UPDATE ON public.reports`) so ordinary report owners cannot modify `id`, `owner_id`, `report_type`, `created_at`, `held_by`, or tamper with finalized statuses; owners can edit public fields only while `'open'`/`'matched'` or transition their open report to `'closed'`. Moderators/admins retain full authorized management access.
- Tightened `reports` `INSERT` (`status = 'open'`, `held_by IS NULL`, `closed_at IS NULL`).

### 4. Matches Protection
- Removed direct `UPDATE` access (`"Owners and moderators can update matches"`) for ordinary report owners on `public.matches`.
- Added `"Staff can manage matches"` (`public.is_staff_or_admin()`), ensuring users can **only view** (`SELECT`) their own match suggestions while scores, report references, explanations, and statuses can only be modified by authorized moderators/admins or the trusted `service_role` backend (e.g., after verifying ownership in `POST /api/reports/matches/:id/dismiss`).
- Added `CONSTRAINT chk_matches_distinct_reports CHECK (lost_report_id <> found_report_id)`.

### 5. Claims Row & Column-Level Protection
- Replaced the combined update policy with separate policies for claimants (`"Claimants can update own pending claims"`) and staff (`"Staff can review and update claims"`).
- Added **`public.guard_claim_sensitive_columns()`** (`BEFORE UPDATE ON public.claims`) so claimants can **only** update `private_answers`, `evidence_storage_path`, or cancel (`status = 'cancelled'`) while `'pending'`/`'info_requested'`, and are strictly blocked from modifying `found_report_id`, `match_id`, `claimant_id`, `moderator_id`, `moderator_note`, `decision_reason`, or setting `status` to `'approved'` / `'rejected'`.
- Prevented owners from filing claims against their own found reports on `INSERT`.

### 6. Private Images & Storage Validation
- Hardened `public.report_images` constraints & RLS:
  - Enforced `storage_path` pattern `<36-char-UUID>/<36-char-UUID>/<safe-filename>` with no `..` traversal.
  - Enforced `mime_type IN ('image/jpeg', 'image/png', 'image/webp', 'image/jpg')` and `file_size_bytes BETWEEN 1 AND 5242880`.
  - Restricted `INSERT` `WITH CHECK` so owners must reference an existing report they own AND satisfy `<auth.uid()>/<report_id>/<filename>`, while staff insertions must reference an existing report and `<report_id>` segment with valid UID prefix.
  - Excluded `'rejected'`/`'closed'` reports from non-owner/non-staff `SELECT`, and restricted `DELETE` to owner or active staff.
- Updated [storage_setup.sql](./storage_setup.sql):
  - Inspected `pg_policies` on `storage.objects` and safely dropped **only** legacy or `'item-images'`-scoped policies (preserving all unrelated Supabase system and other-bucket policies).
  - Kept `'item-images'` private (`public = FALSE`, 5 MB, JPEG/PNG/WebP).
  - Enforced `<user_id>/<report_id>/<filename>` path format on `INSERT` (`storage.objects`), validating that the first segment matches `auth.uid()::text` and the second segment matches an existing report owned by the uploader (or active staff).
  - Jailed `SELECT` and `DELETE` on `storage.objects` (`bucket_id = 'item-images'`) strictly to `<auth.uid()>/...` or `public.is_staff_or_admin()`.

### 7. Notifications Column Lock, `set_updated_at()` & Least-Privilege Table Grants
- **Notifications (`public.notifications`):**
  - Dropped and recreated user `SELECT`/`UPDATE` policies (`USING (auth.uid() = user_id)` / `WITH CHECK (auth.uid() = user_id)`), then explicitly ran `REVOKE UPDATE ON TABLE public.notifications FROM PUBLIC, anon, authenticated;` and `GRANT UPDATE (is_read) ON TABLE public.notifications TO authenticated;` (mirrored in Section 15 alongside `SELECT`, with no `INSERT` or `DELETE` grants for clients).
  - Added `public.guard_notification_sensitive_columns()` (`BEFORE UPDATE ON public.notifications`) rejecting modifications to `id`, `user_id`, `type`, `title`, `body_public`, `related_report_id`, `related_claim_id`, and `created_at` outside privileged `service_role` calls, while preserving `service_role` `ALL` privileges for trusted backend alerts.
- **`set_updated_at()` Fix:** Assigned `NEW.updated_at := now();` (avoiding `timezone('utc'::text, now())`, which returns `timestamp without time zone` and shifts when cast back to `timestamptz` under non-UTC session timezones). Also updated `closed_at := now()` in `guard_report_sensitive_columns()`.
- **Least-Privilege Role Grants (Section 15):** Revoked default broad `PUBLIC`/`anon`/`authenticated` grants across all 12 tables and explicitly granted minimal required permissions:
  - `anon`: `SELECT` only on `categories` and `campus_locations`.
  - `authenticated`: scoped `SELECT`/`INSERT`/`UPDATE`/`DELETE` matching application workflows (e.g., `audit_logs` is `SELECT`-only, `profiles` excludes `INSERT`/`DELETE` and `id`/`campus_email` updates, `reports`/`report_private_details`/`claims` disallow client `DELETE`, `report_images` disallows client `UPDATE`, and `notifications` allows `SELECT, UPDATE (is_read)` only).
  - `service_role`: full `ALL` privileges across all 12 tables.
- **Verification Coverage ([verify_policies.sql](./verification/verify_policies.sql)):** Covers `anon` isolation, trigger role-injection prevention, self-escalation rejection, report/claim/notification column locks, `service_role` notification updates, inactive moderator denials across profiles/reports/matches/claims/notifications/storage, and image/storage path rules inside a rollback-safe `BEGIN ... ROLLBACK` transaction. *(Must be executed manually in Supabase SQL Editor.)*

---

## Deliverable D: Frontend & Backend Changes Required for Compatibility (Next Step)

*(No application code has been changed yet; below is what must be updated in Phases 2–4 to match this hardened schema.)*

### Backend (`server/`)
1. **Use Real UUIDs (Not String Prefixes):** Remove `rep-${Date.now()}` and `claim-${Date.now()}` ID generation when inserting into Supabase so `UUID` primary keys and `audit_logs.entity_id UUID` work cleanly.
2. **`report.controller.js` (`report_private_details` & `private_notes` exclusion):**
   - In `createReport`: insert report fields into `public.reports` (`category_id`, `location_id`, `category_name`, `location_name` — omitting `private_notes`), then if `privateNotes` is present, upsert into `public.report_private_details`.
   - In `getReports`: **never** join or return `report_private_details` / `private_notes` in browse/list responses.
   - In `getReportById`: attach optional Bearer auth check (`optionalAuth`); fetch `report_private_details` **only** if `req.user` is verified as `report.owner_id` or `moderator`/`admin`, otherwise omit `private_notes`.
3. **`report.controller.js` (`item-images` Signed URLs):**
   - Implement `uploadReportImage` to upload `req.file.buffer` into `item-images` under path `${report.owner_id}/${report.id}/${uuid}.${ext}`, insert metadata into `public.report_images`, and return short-lived `createSignedUrl`.
   - Hydrate primary thumbnail `imageUrl` in `getReports` and full `images` array in `getReportById` using `createSignedUrl`.
4. **Auth Middleware (`server/src/middleware/auth.js`):**
   - Reject `demo-` bearer tokens unconditionally in `production`, and add ownership checks (`owner_id === req.user.id`) on `closeReport`, `uploadReportImage`, `dismissMatch`, `getReportMatches`, and `notifications`.
5. **Claims Controller (`server/src/controllers/claim.controller.js`):**
   - Migrate to Postgres `claims` & `handover_tokens`; validate `reviewClaimSchema`; validate `expires_at > now()` on `redeemHandoverToken`; verify `claim.controller` handles `POST /api/claims/:id/handover-token` access cleanly (note: `ClaimsPage.jsx:41` calls `generateHandoverToken` as a student for an `approved` claim, so either allow approved claimant retrieval or have moderator approval generate & notify).

### Frontend (`client/`)
1. **`RegisterPage.jsx`:** Remove the self-selectable Account Role dropdown (`student`/`staff`/`moderator`/`admin`), since Postgres now locks all public registrations to `'student'`.
2. **`AuthContext.jsx` & `LoginPage.jsx`:** Remove passwordless fallback and auto-login demo personas in production builds; gate dev demo buttons strictly behind `import.meta.env.DEV`.
3. **`api.js` & `offlineStore.js`:** Disable silent `localStorage` fallback in production so real backend/network errors surface cleanly to the user.
4. **`ItemDetailPage.jsx`, `BrowsePage.jsx`, `ReportPage.jsx`:** **Zero UI changes required** — once the backend maps `report_private_details.private_notes` for authorized owners/staff and signed URLs for `imageUrl` / `images[0].signedUrl`, existing components work as designed.
