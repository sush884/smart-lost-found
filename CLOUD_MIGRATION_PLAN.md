# Cloud Migration Plan
## Smart Lost & Found — An Intelligent Cloud-Based Recovery Platform

**Reference Baseline:** [CLOUD_READINESS_REPORT.md](./CLOUD_READINESS_REPORT.md)  
**Target Architecture:** Multi-user, stateless cloud backend (`Node.js + Express`), decoupled SPA frontend (`React + Vite + Three.js`), backed by `Supabase PostgreSQL`, `Supabase Auth`, and private `Supabase Storage` (`item-images`).  
**Non-Negotiable Constraints:**
- Preserve all existing pages, Three.js 3D hero animations (`HeroScene.jsx`), interactive Campus Zone Map (`CampusMap.jsx`), AI Assistant modal, QR handover pass UX, and optional free-text Category / Zone inputs.
- Zero fake data, zero mock/passwordless auth, and zero silent `localStorage` persistence in production.
- Never expose `SUPABASE_SERVICE_ROLE_KEY` or server secrets in `client/`.

---

## 1. Existing Functionality to Preserve

Every user-facing route and capability in `client/src/routes/AppRoutes.jsx` and `server/src/app.js` must remain intact while switching persistence from `localStore` / `localStorage` to Supabase cloud services:

| Area | Existing Pages & Components | Preserved Behavior |
|---|---|---|
| **Public Experience** | `LandingPage.jsx`, `HeroScene.jsx`, `BrowsePage.jsx`, `CampusMap.jsx`, `ItemDetailPage.jsx` | 3D interactive canvas, searchable item catalog with type/category/zone/status filters, clickable campus map zones, public-safe item details (`private_notes` hidden from non-owners/non-staff). |
| **Authentication & Profiles** | `LoginPage.jsx`, `RegisterPage.jsx`, `ProfilePage.jsx`, `AuthContext.jsx` | Real email/password sign-in, student self-registration, profile `display_name` and `department` updates (role read-only in UI). |
| **Reporting & Images** | `ReportPage.jsx`, `upload.js` | Lost/Found toggle, title auto-suggestions, optional free-text Campus Category & Campus Zone/Location, color/brand attributes, confidential `private_notes`, up to 5 MB JPEG/PNG/WebP upload. |
| **AI Matching & Duplicate Alert** | `MatchesPage.jsx`, `matching.service.js`, `duplicate.service.js` | Composite score `0.30*category + 0.25*text + 0.20*date + 0.15*location + 0.10*attributes`, explainable reasons, dismissible suggestions, duplicate-submission warning on create. |
| **Claims & QR Handover** | `ClaimsPage.jsx`, `ModerationPage.jsx`, `HandoverPassModal.jsx` | Confidential claim submission, staff/moderator review queue (`approved`, `rejected`, `info_requested`), cryptographic one-time QR handover pass (`qrcode.react`) & token redemption / manual handover confirmation. |
| **Notifications & Admin** | `NotificationsPage.jsx`, `AnalyticsPage.jsx`, `Navbar.jsx` | Match & claim decision alerts, mark read / mark all read, Recharts category/hotspot distributions, KPI cards, immutable audit logs. |

---

## 2. Database Migration Requirements (`supabase/`)

### Current State Observed
- Live Supabase (`https://xztnrpenyyrzolyvkeiu.supabase.co`) returns `PGRST205` (`Could not find the table 'public.categories'` / `'public.campus_locations'`) — schema has not yet been applied.
- `20261116000001_initial_schema.sql` currently enforces `category_id UUID NOT NULL` and `location_id UUID NOT NULL`, which breaks optional free-text submissions from `ReportPage.jsx`.
- `handle_new_user()` trigger currently reads `NEW.raw_user_meta_data->>'role'`, creating a critical privilege-escalation vector.

### Required Database Changes
1. **Security Hardening Migration (`20261116000001_initial_schema.sql` or follow-up migration `20261202000001_cloud_hardening_and_freetext.sql`):**
   - Lock `public.handle_new_user()` so new sign-ups **always** insert `role = 'student'` (never read `raw_user_meta_data->>'role'`).
   - Add a `BEFORE UPDATE ON public.profiles` trigger/check preventing non-admin callers from updating their own `role` or `is_active` columns.
   - Alter `public.reports`:
     - Drop `NOT NULL` constraint on `category_id` and `location_id`.
     - Add `category_name TEXT` and `location_name TEXT` columns + trigram/lowercase indexes (`idx_reports_category_name`, `idx_reports_location_name`) to support free-text category & campus zone queries.
   - Change or ensure `audit_logs.entity_id` accepts `TEXT` (or strictly enforce Postgres UUIDs everywhere so inserts never fail).
   - Restrict `public.report_images` `SELECT` RLS policy so only authenticated users viewing non-rejected reports (and private evidence belonging to owners/moderators) have access, while signed URL generation remains exclusively server-mediated via `supabaseAdmin`.
2. **Apply Migrations & Seeds on Live Supabase Project:**
   - Execute `20261116000001_initial_schema.sql`
   - Execute `20261202000001_cloud_hardening_and_freetext.sql`
   - Execute `supabase/seed.sql` (9 default categories + 8 campus zones)
   - Execute hardened `supabase/storage_setup.sql`
3. **Provision Initial Staff/Admin Accounts:**
   - Create verified `moderator` and `admin` users via Supabase Auth dashboard / server admin script (`supabaseAdmin.auth.admin.createUser`) and set their `public.profiles.role` directly via privileged SQL, avoiding public admin registration.

---

## 3. Cloud Storage Requirements (`Supabase Storage`)

1. **Private Bucket Policies (`supabase/storage_setup.sql`):**
   - Keep `item-images` bucket `public = FALSE`, `5 MB` limit, `image/jpeg, image/png, image/webp, image/jpg`.
   - Tighten storage RLS on `storage.objects`:
     - `INSERT` / `DELETE`: restrict folder prefix to `auth.uid()::text` or use `supabaseAdmin` via backend API (`reports/<reportId>/<uuid>.<ext>`).
     - Remove blanket `TO authenticated USING (bucket_id = 'item-images')` `SELECT` policy so users cannot enumerate arbitrary objects directly from the Supabase REST API; serve images exclusively via short-lived server-generated signed URLs.
2. **Backend Upload & Hydration (`server/src/controllers/report.controller.js`):**
   - Implement `uploadReportImage` (`POST /api/reports/:id/images`):
     - Verify report exists and `report.owner_id === req.user.id` (or `moderator`/`admin`).
     - Upload `req.file.buffer` via `supabaseAdmin.storage.from('item-images').upload(storagePath, req.file.buffer, { contentType: req.file.mimetype })`.
     - Insert record into `public.report_images` (`report_id`, `storage_path`, `mime_type`, `file_size_bytes`, `is_primary`).
     - Return short-lived `createSignedUrl(storagePath, 3600)`.
   - Hydrate `imageUrl` (first/primary signed URL) in `getReports` and `images: [{ id, signedUrl }]` in `getReportById`.
   - Update `getMyClaims` / `getModerationClaims` to attach signed report images when needed.

---

## 4. Backend Migration Changes (`server/src/`)

Eliminate volatile `localStore` (`server/src/services/store.js`) from all production controllers and persist 100% of state in Supabase PostgreSQL:

1. **Config & Supabase Initialization (`config/index.js`, `config/supabase.js`):**
   - Require `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_ROLE_KEY`, `HANDOVER_TOKEN_SECRET`, and `APP_ORIGIN` in `production` (fail fast on startup if missing or placeholder).
   - Remove unused `http://localhost:8000` `imageServiceUrl` default (or make it strictly optional/null when unset so `/api/health` doesn't advertise a localhost URL in cloud logs).
2. **Categories & Locations (`category.controller.js`):**
   - Query `public.categories` and `public.campus_locations`; only fall back to `localStore` in explicit non-production/test mode, not when production Supabase returns an empty list `[]`.
3. **Reports, Duplicates & Matching (`report.controller.js`, `duplicate.service.js`):**
   - `createReport`:
     - Validate input with `zod` (`categoryId`, `locationId`, `categoryName`, `locationName` optional; resolve matching category/location IDs by name from DB when possible).
     - Invoke `checkForDuplicates` (`duplicate.service.js` updated to support free-text category or title similarity) and return `duplicateWarning` in response.
     - Insert into `public.reports` and run server-side matching (`compareReports` from `matching.service.js`) against opposite-type `open` reports in `public.reports`, inserting qualifying matches (`finalScore >= 50`) into `public.matches` and alerts into `public.notifications`.
     - Record `REPORT_CREATED` in `public.audit_logs`.
   - `getReports`:
     - Query `public.reports` joined with `categories`, `campus_locations`, and `report_images`; apply `type`, `category` (by UUID or `ilike` on `category_name`/`categories.name`), `location` (by UUID or `ilike` on `location_name`/`campus_locations.name`), `status`, `search` (`title` / `description_public`), and pagination (`page`, `limit`, `total`, `totalPages`).
     - Strip `private_notes` completely from list responses (`getReports` should never leak `private_notes`).
   - `getReportById`:
     - Support optional bearer token inspection (`optionalAuth` middleware) so public viewers can inspect public report details (`private_notes` stripped) while authenticated owners and `moderator`/`admin` staff receive `private_notes`.
   - `getReportMatches`, `dismissMatch`, `closeReport`:
     - Replace `localStore` with Postgres queries and enforce ownership (`owner_id === req.user.id` or `moderator`/`admin`).
4. **Claims & Handover Tokens (`claim.controller.js`):**
   - Migrate all 7 handlers (`submitClaim`, `getMyClaims`, `getModerationClaims`, `reviewClaim`, `generateHandoverToken`, `redeemHandoverToken`, `confirmManualHandover`) to Supabase Postgres (`claims`, `handover_tokens`, `reports`, `notifications`, `audit_logs`).
   - Enforce `reviewClaimSchema.safeParse(req.body)` in `reviewClaim`.
   - Do **not** store `rawToken` in Postgres (`handover_tokens` only stores HMAC-SHA256 `token_hash`); validate `redeemed_at IS NULL` **and** `expires_at > now()` in `redeemHandoverToken`.
   - Implement `confirmManualHandover` cleanly (verify claim is approved, mark report `'recovered'`, set `closed_at`, send notification, write audit log).
5. **Notifications & Admin Telemetry (`notification.controller.js`, `admin.controller.js`, `user.controller.js`):**
   - Read/update `public.notifications` scoped by `.eq('user_id', req.user.id)`.
   - Compute real analytics in `getAnalytics` from Postgres `reports` and `claims` (computing actual `avgRecoveryHours` from `closed_at - created_at` on recovered reports rather than hardcoded `12.4`).
   - Query real `public.audit_logs` joined with actor display names/emails in `getAuditLogs`.
   - Update `user.controller.js` audit logs and ensure non-Supabase fallback only exists if explicitly running isolated unit tests without DB.

---

## 5. Authentication & Security Fixes

| Priority | Vulnerability Observed | Planned Fix |
|---|---|---|
| **CRITICAL** | `auth.js:28` accepts any `Bearer demo-*` token (e.g. `demo-admin`) even in production with Supabase configured. | Reject `demo-` tokens unconditionally when `NODE_ENV === 'production'`; restrict demo auth solely to automated tests or explicit `ENABLE_DEMO_AUTH=true` in local `development`. |
| **CRITICAL** | Self-assignable `admin`/`moderator` role on registration (`RegisterPage.jsx:120`, `AuthContext.jsx:109`, `initial_schema.sql:379`). | Remove role dropdown from `RegisterPage.jsx`; lock `handle_new_user()` SQL trigger to `'student'`; protect `profiles.role` updates via trigger/RLS. |
| **CRITICAL** | Broken Object-Level Auth (IDOR) on `closeReport`, `uploadReportImage`, `dismissMatch`, `getReportMatches`, `markAsRead`. | Enforce `owner_id === req.user.id` (or `moderator`/`admin` where appropriate) before returning private matches or mutating reports/notifications. |
| **CRITICAL** | Blank `SUPABASE_SERVICE_ROLE_KEY` & static fallback `HANDOVER_TOKEN_SECRET`. | Load service-role key and strong 32+ byte secret via env vars; abort server boot in `production` if missing. |
| **HIGH** | `AuthContext.jsx` passwordless fallback & auto-login as `student@campus.edu`; `LoginPage.jsx` hardcoded 1-click Admin/Moderator buttons. | Remove silent demo fallback & auto-login in production (`if (import.meta.env.PROD)` or always require real Supabase Auth when `isConfigured` is true); hide quick-demo persona buttons unless `import.meta.env.DEV && import.meta.env.VITE_ENABLE_DEMO_LOGIN === 'true'`. |
| **HIGH** | `api.js` + `offlineStore.js` silently saving production submissions into `localStorage` on API failure. | Disable `offlineStore` fallback when `import.meta.env.PROD` (or remove silent catch in production) so failed API requests display a clear retry/connection alert instead of losing reports to local browser storage. |
| **HIGH** | `app.js:26` wildcard CORS for `!origin` and `http://localhost:*`; missing `trust proxy`. | In `production`, allow only configured `APP_ORIGIN` (comma-separated allowlist supported); set `app.set('trust proxy', 1)` for accurate IP rate limiting behind Render/Cloudflare proxies. |
| **HIGH** | `redeemHandoverToken` skips `expires_at` expiry check; `reviewClaim` skips `reviewClaimSchema`. | Enforce `new Date(token.expires_at) > new Date()`, wrap `reviewClaim` in Zod validation, and wrap `confirmManualHandover` with state transition checks. |

---

## 6. Deployment & Infrastructure Requirements

### Cloud Topology
```text
[Vercel / Netlify SPA]  ──HTTPS (Bearer JWT)──▶  [Render / Cloud Run API]  ──Service Role──▶  [Supabase PostgreSQL + Auth + Storage]
  (client/dist)                                     (server/src/index.js)                       (Managed Cloud DB & Private Bucket)
```

### Environment Variables Matrix
- **Frontend Host (Vercel / Render Static — `client/`):**
  - `VITE_SUPABASE_URL` (Supabase Project URL)
  - `VITE_SUPABASE_ANON_KEY` (Public Anon Key only — never service role key)
  - `VITE_API_BASE_URL` (`https://<backend-domain>/api` — fail build or throw explicit config error if missing in prod)
- **Backend Host (Render / Railway — `server/`):**
  - `NODE_ENV=production`
  - `PORT=10000` (or platform-injected port)
  - `APP_ORIGIN=https://<frontend-domain>`
  - `SUPABASE_URL`
  - `SUPABASE_ANON_KEY`
  - `SUPABASE_SERVICE_ROLE_KEY` *(Secret)*
  - `HANDOVER_TOKEN_SECRET` *(32+ char cryptographically random secret)*

### Pre-Deploy Operational Checklist
- Update `render.yaml` and `.env.example` files with sanitized cloud config (no `localhost` or `IMAGE_SERVICE_URL` dead links).
- Verify Vercel SPA rewrite (`client/vercel.json`) handles deep links (`/items/:id`, `/moderation`, `/admin/analytics`).
- Configure Supabase Auth **Site URL** and **Redirect URLs** to the production frontend domain.

---

## 7. Testing Strategy

1. **Automated Backend Security & API Integration Tests (`server/test/` via `Vitest` + `Supertest`):**
   - `auth.test.js`: Verify `Bearer demo-admin` and `Bearer demo-student` return `401 Unauthorized` when `NODE_ENV=production`.
   - `authorization.test.js` *(new)*: Verify IDOR protections (User B cannot close User A's report, dismiss User A's match, upload images to User A's report, or mark User A's notification read; students cannot access `/api/claims/moderation/*` or `/api/admin/*`).
   - `claims.test.js` *(new)*: Verify Zod rejection of invalid claim review statuses, expired handover token (`expires_at < now`) returning `400/410`, already-redeemed token returning `400`, and `confirmManualHandover` transitioning report to `'recovered'`.
   - `matching.test.js`: Maintain existing heuristic unit tests (exact UUID & optional/free-text category/location matching).
   - `health.test.js`: Verify health endpoint metadata without leaking internal secrets.
2. **Frontend Build & Smoke Verification:**
   - Run `npm run build` (`vite build`) in `client/` after removing production demo auth & offline silent fallbacks.
   - Verify no `SUPABASE_SERVICE_ROLE_KEY` or `HANDOVER_TOKEN_SECRET` string exists inside `client/dist/` bundle.
3. **End-to-End Multi-User Cloud Verification (Two Separate Browsers / Incognito):**
   - Browser A (Student 1) registers (`role` forced to `'student'`), submits Lost item + image → uploaded to `item-images`, saved in Postgres `reports`.
   - Browser B (Student 2) submits matching Found item + image → match computed in `public.matches`, alert created in `public.notifications`, both images render via signed URLs.
   - Browser A views match, submits private claim → invisible to other students via RLS.
   - Browser C (Moderator) logs in, reviews claim, generates one-time QR pass, redeems token → claim approved, report marked `'recovered'`, analytics updated, `audit_logs` populated.

---

## 8. Phased Implementation Roadmap

1. **Phase 1 (First Task): Database Schema Hardening, Supabase Provisioning & Environment Guardrails**
   - Update SQL schema/migrations (lock signup role to `'student'`, nullable/free-text category & zone support, tighter `report_images` & `storage_setup.sql` policies), update `server/src/config/index.js` & `server/src/app.js` (strict production env validation & CORS/trust-proxy), and verify migration readiness on your Supabase project.
2. **Phase 2: Backend Auth & Ownership Security Fixes (`auth.js`, `report.routes.js`)**
   - Remove production `demo-` token bypass, add `optionalAuth` for `GET /api/reports/:id`, enforce owner/staff checks on mutating & private endpoints.
3. **Phase 3: Full Supabase Persistence Across Backend Controllers + Cloud Image Storage**
   - Migrate `report.controller.js` (including real `item-images` upload & signed URLs + server matching persistence + `duplicate.service.js`), `claim.controller.js` (with token expiry & validation), `notification.controller.js`, and `admin.controller.js` from `localStore` to Postgres.
4. **Phase 4: Frontend Cloud Hardening (`AuthContext.jsx`, `LoginPage.jsx`, `RegisterPage.jsx`, `api.js`)**
   - Remove self-assigned role selector, disable passwordless/demo login & silent `localStorage` fallback in production builds, wire clean error states while preserving all UI, 3D hero animations, and free-text inputs.
5. **Phase 5: Automated Tests, Production Build & Cloud Deployment Verification**
   - Expand `Vitest` suite for auth/IDOR/claims/expiry, verify `vite build`, deploy backend + frontend, and run multi-user end-to-end tests.

---

## Proposed First Implementation Task (Awaiting Your Approval)

**Phase 1 — Database Schema Migration, Supabase Setup & Config Hardening:**
1. Create a backward-compatible migration file `supabase/migrations/20261202000001_cloud_hardening_and_freetext.sql` (plus tighten `supabase/storage_setup.sql`) that:
   - Locks `handle_new_user()` so self-registration always assigns `role = 'student'` and blocks non-admin role tampering.
   - Makes `reports.category_id` and `reports.location_id` nullable and adds `category_name` / `location_name` columns + indexes for free-text Campus Category and Campus Zone/Location.
   - Tightens `report_images` and `storage.objects` RLS policies for private bucket access.
   - Aligns `audit_logs` / `notifications` constraints for clean backend inserts.
2. Harden `server/src/config/index.js`, `server/src/config/supabase.js`, and `server/src/app.js` so production boots fail fast if `SUPABASE_SERVICE_ROLE_KEY` or `HANDOVER_TOKEN_SECRET` are missing, enable `trust proxy`, and restrict production CORS strictly to configured `APP_ORIGIN`.
3. Guide you (with exact SQL/env steps) on pasting your `SUPABASE_SERVICE_ROLE_KEY` into `server/.env` and applying the SQL scripts to your live Supabase project (`xztnrpenyyrzolyvkeiu.supabase.co`).
