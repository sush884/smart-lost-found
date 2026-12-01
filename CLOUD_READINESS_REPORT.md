# Cloud Readiness Assessment Report
## Smart Lost & Found Intelligence System

**Audit Date:** 2026-12-02  
**Scope:** Full read-only technical audit of `client/`, `server/`, `supabase/`, environment files, and deployment configuration.  
**Purpose:** Identify gaps, local-only dependencies, and security blockers before converting this repository into a production multi-tenant Cloud Computing application.

---

## Executive Summary

The repository already has a **decoupled client/server structure** (React + Vite SPA in `client/`, Express REST API in `server/`) and a well-designed **11-table PostgreSQL + RLS schema** in `supabase/migrations/20261116000001_initial_schema.sql`. However, in its current state, **it operates primarily as a local/single-browser prototype** rather than a true cloud application:

1. **The live Supabase database has no tables yet:** Querying the configured Supabase project (`https://xztnrpenyyrzolyvkeiu.supabase.co`) returns `PGRST205` (`Could not find the table 'public.categories' in the schema cache` / `public.campus_locations`), and `SUPABASE_SERVICE_ROLE_KEY` in `server/.env` is empty.
2. **Backend controllers mostly bypass PostgreSQL:** Nearly all runtime operations (`reports`, `claims`, `matches`, `notifications`, `admin`) read/write volatile server RAM (`localStore` in `server/src/services/store.js`).
3. **Frontend masks backend outages via `localStorage`:** `client/src/services/api.js` catches network failures and delegates to `client/src/services/offlineStore.js`, storing data locally in the browser (`localStorage`) where other users/devices cannot see it.
4. **Critical authentication & authorization vulnerabilities exist:** Anyone can spoof a `demo-admin` Bearer token in production (`server/src/middleware/auth.js`), self-assign the `admin` role during registration, or modify other users' reports/matches (IDOR).

---

## 1. Frontend Technology & Folder Structure

### Technology Stack (`client/package.json`)
- **Core Framework:** React `^18.3.1`, React DOM `^18.3.1`, Vite `^6.2.0` (`@vitejs/plugin-react`)
- **Routing:** `react-router-dom` `^7.2.0`
- **Styling & Animation:** Tailwind CSS `^3.4.17` (`@tailwindcss/postcss`, `autoprefixer`, `postcss`), `framer-motion` `^12.4.7`, `gsap` `^3.12.7`, `clsx`, `tailwind-merge`, `canvas-confetti`
- **3D & Data Visualization:** `three` `^0.174.0`, `@react-three/fiber` `^8.18.0`, `@react-three/drei` `^9.122.0`, `recharts` `^2.15.1`
- **Icons & Utilities:** `lucide-react` `^0.475.0`, `qrcode.react` `^4.2.0`
- **Cloud SDK:** `@supabase/supabase-js` `^2.49.1`

### Folder Structure (`client/`)
```text
client/
├── .env / .env.example
├── package.json
├── vercel.json                 # Vercel SPA build & rewrite config
├── vite.config.js              # Vite dev server (port 5173)
└── src/
    ├── main.jsx
    ├── App.jsx
    ├── styles/
    │   └── index.css
    ├── context/
    │   └── AuthContext.jsx     # Supabase Auth + demo persona fallback + localStorage session
    ├── routes/
    │   └── AppRoutes.jsx       # Public routes & <ProtectedRoute allowedRoles={...}>
    ├── services/
    │   ├── api.js              # Fetch wrapper + automatic offline fallback hook
    │   ├── offlineStore.js     # Browser localStorage database & offline matching engine
    │   └── supabase.js         # Supabase JS browser client
    ├── components/
    │   ├── campus/CampusMap.jsx
    │   ├── common/AiAssistantModal.jsx
    │   ├── common/HandoverPassModal.jsx
    │   ├── layout/AppLayout.jsx
    │   ├── layout/Footer.jsx
    │   ├── layout/Navbar.jsx
    │   └── three/HeroScene.jsx
    └── pages/
        ├── LandingPage.jsx
        ├── LoginPage.jsx
        ├── RegisterPage.jsx
        ├── DashboardPage.jsx
        ├── BrowsePage.jsx
        ├── ReportPage.jsx
        ├── ItemDetailPage.jsx
        ├── MatchesPage.jsx
        ├── ClaimsPage.jsx
        ├── ModerationPage.jsx
        ├── AnalyticsPage.jsx
        ├── NotificationsPage.jsx
        └── ProfilePage.jsx
```

---

## 2. Backend Technology & Folder Structure

### Technology Stack (`server/package.json`)
- **Runtime & Framework:** Node.js (ES Modules, `"type": "module"`), Express `^4.21.2`
- **Cloud SDK:** `@supabase/supabase-js` `^2.49.1`
- **Security & Middleware:** `helmet` `^8.0.0`, `cors` `^2.8.5`, `express-rate-limit` `^7.5.0`, `morgan` `^1.10.0`, `dotenv` `^16.4.7`
- **Validation, Uploads & QR:** `zod` `^3.24.2`, `multer` `^1.4.5-lts.1`, `qrcode` `^1.5.4`
- **Testing:** `vitest` `^3.0.7`, `supertest` `^7.0.0`

### Folder Structure (`server/`)
```text
server/
├── .env / .env.example
├── package.json
├── test/
│   ├── auth.test.js
│   ├── health.test.js
│   └── matching.test.js
└── src/
    ├── index.js                # HTTP listener (PORT default 5000)
    ├── app.js                  # Express app, helmet, CORS, rate limiter, route mounts, error handler
    ├── config/
    │   ├── index.js            # Env loading & isSupabaseConfigured flag
    │   └── supabase.js         # supabaseAdmin & createScopedClient(jwt)
    ├── middleware/
    │   ├── auth.js             # requireAuth, requireRole, recordAuditEvent
    │   └── upload.js           # Multer memoryStorage (5 MB limit, image MIME check)
    ├── routes/
    │   ├── health.routes.js
    │   ├── user.routes.js
    │   ├── category.routes.js
    │   ├── report.routes.js
    │   ├── claim.routes.js
    │   ├── notification.routes.js
    │   └── admin.routes.js
    ├── controllers/
    │   ├── admin.controller.js
    │   ├── category.controller.js
    │   ├── claim.controller.js
    │   ├── notification.controller.js
    │   ├── report.controller.js
    │   └── user.controller.js
    └── services/
        ├── duplicate.service.js # Supabase duplicate check helper
        ├── matching.service.js  # Multi-factor scoring (0.30 cat + 0.25 text + 0.20 date + 0.15 loc + 0.10 attr)
        └── store.js             # In-memory volatile store (localStore)
```

---

## 3. Current Database Configuration

### Intended Cloud Schema (`supabase/`)
- `supabase/migrations/20261116000001_initial_schema.sql` defines **11 PostgreSQL tables**:
  1. `profiles`
  2. `categories`
  3. `campus_locations`
  4. `reports`
  5. `report_images`
  6. `matches`
  7. `claims`
  8. `handover_tokens`
  9. `notifications`
  10. `watchlists`
  11. `audit_logs`
- Also includes `RLS` enabled on all 11 tables, `public.is_staff_or_admin()`, `public.handle_new_user()` trigger on `auth.users`, `supabase/seed.sql`, and `supabase/storage_setup.sql`.

### Actual Observed Database State
1. **Supabase Schema Not Applied:** Running a live check against `SUPABASE_URL=https://xztnrpenyyrzolyvkeiu.supabase.co` failed with `PGRST205` (`Could not find the table 'public.categories' in the schema cache` and `public.campus_locations`).
2. **Missing Admin Key:** `server/.env` has `SUPABASE_SERVICE_ROLE_KEY=` left blank. In `server/src/config/supabase.js:5-7`, `supabaseAdmin` falls back to `config.supabase.anonKey`, which **cannot bypass RLS** or perform privileged server operations (`audit_logs`, cross-user matching inserts, storage signed URLs).
3. **Controllers Still Hardwired to In-Memory `localStore`:**
   - **Always `localStore` only (zero Supabase queries):** `claim.controller.js` (`submitClaim`, `getMyClaims`, `getModerationClaims`, `reviewClaim`, `generateHandoverToken`, `redeemHandoverToken`, `confirmManualHandover`), `admin.controller.js` (`getAnalytics`, `getAuditLogs`), `notification.controller.js` (`getMyNotifications`, `markAsRead`, `markAllAsRead`), and `report.controller.js` (`getReports`, `getReportById`, `getReportMatches`, `dismissMatch`, `closeReport`, `uploadReportImage`).
   - **Partial Supabase support:** `category.controller.js` (queries Supabase then falls back to `localStore` on error — though returns `[]` instead of falling back if table exists with 0 rows), `user.controller.js` (`updateMyProfile` updates `profiles` directly without `localStore` fallback), `auth.js` (`requireAuth`, `recordAuditEvent`), `duplicate.service.js` (defined, not invoked in `createReport`), and `createReport` (attempts `supabaseAdmin.from('reports').insert(...)`, then falls through to `localStore` on failure — meaning no server-side matching runs when Supabase insert succeeds!).
4. **Schema Drift vs. Current UI:** `reports.category_id` and `reports.location_id` are `UUID NOT NULL` in `20261116000001_initial_schema.sql:64-65`, whereas `ReportPage.jsx` and `report.controller.js` now support optional/free-text `categoryName` and `locationName` (`category_id` / `location_id` nullable, `category_name` / `location_name` columns not yet in SQL migration).

---

## 4. Storage Mode: `localStorage`, Database, or Both?

The app currently uses **all three layers in a fallback chain**, creating split-brain state:

| Layer | Where Used | Persistence | Scope |
|---|---|---|---|
| **Browser `localStorage`** | `client/src/context/AuthContext.jsx` (`smart_lost_found_demo_user`), `client/src/services/offlineStore.js` (`smart_lost_found_offline_db_v1`) | Persists in one browser only until cleared | Single user / single browser tab group |
| **Node.js RAM (`localStore`)** | `server/src/services/store.js` | **Volatile** — resets every server restart / Render spin-down | Shared only among users hitting the exact same Node process |
| **Supabase PostgreSQL** | `supabase/` schema + partial backend hooks | Durable cloud database | Multi-user / cloud-wide (once migrations & controllers are wired) |

### Special Analysis: `client/src/services/api.js` and `client/src/services/offlineStore.js`
- **`api.js` (`apiFetch`)**:
  - Reads JWT from `supabase.auth.getSession()`, and if unavailable, reads `localStorage.getItem('smart_lost_found_demo_user')` and synthesizes a fake bearer token: `` `demo-jwt-${parsed.role || 'student'}` ``.
  - Wraps `fetch(\`${API_BASE}${endpoint}\`, ...)` in `try / catch`.
  - If an HTTP response returns (`4xx`/`5xx`), it throws an `Error` cleanly.
  - If `fetch` rejects with a network error (e.g. `Failed to fetch` when backend is down or unconfigured), it logs a warning and calls `handleOfflineRequest(endpoint, options)` in `offlineStore.js`.
- **`offlineStore.js`**:
  - Acts as an **entire client-side shadow backend** stored under `localStorage` key `smart_lost_found_offline_db_v1`.
  - Pre-seeds 9 categories, 8 locations, and 2 sample reports (`Black Dell XPS 15 Laptop Sleeve` lost/found pair).
  - Re-implements report creation, matching score computation, claim creation, moderation queue, and basic analytics locally.
  - **Cloud problem:** While great for offline demos, in a Cloud application **quietly falling back to `localStorage` on network hiccups causes silent data divergence**: a student thinks they filed a real campus report, receives a `200`-like success response and navigates to `/items/rep-...`, while in reality the report **never reached the cloud database**, campus security never sees it, and it disappears on any other device.
  - Additionally, `offlineStore.js` has gaps compared to the real workflow: `getReportById` returns `private_notes` unconditionally without checking ownership, `reviewClaim` / `generateHandoverToken` / `redeemHandoverToken` / `confirmManualHandover` / `dismissMatch` hit the default `return { status: 'ok', data: [] }` catch-all, and `localStorage` quota (~5 MB total per origin) will throw/silently fail (`catch {}` on line 89!) if users attach multiple photos as Data URLs.

---

## 5. Complete API Endpoint Inventory

Base URL prefix in `server/src/app.js`: `/api` (with global `express-rate-limit` of 500 req / 15 min per IP).

| Method | Full Path | Auth & RBAC Middleware | Current Persistence | Notes |
|---|---|---|---|---|
| `GET` | `/api/health` | Public | N/A | Reports hardcoded cloud service labels (`config.imageServiceUrl`) |
| `GET` | `/api/me` | `requireAuth` | Req context (`req.profile`) | Works offline/demo & Supabase |
| `PATCH` | `/api/me` | `requireAuth` | Supabase `profiles` only | Fails in `localStore`/offline mode when Supabase tables missing |
| `GET` | `/api/me/moderator-only` | `requireAuth`, `requireRole(['moderator','admin'])` | N/A | Test/demo RBAC endpoint |
| `GET` | `/api/categories` | Public | Supabase → `localStore` fallback | Should fall back when Supabase array is empty `[]` too |
| `GET` | `/api/locations` | Public | Supabase → `localStore` fallback | Same as above |
| `GET` | `/api/reports` | Public | `localStore` only | Line 147 Supabase branch is an empty comment stub (`// Standard supabase queries`) |
| `GET` | `/api/reports/:id` | Public (no `requireAuth`) | `localStore` only | `req.user` is always `undefined`, breaking owner/staff `private_notes` visibility |
| `POST` | `/api/reports` | `requireAuth` | Supabase insert (no matches) or `localStore` | `checkForDuplicates` imported but unused |
| `POST` | `/api/reports/:id/close` | `requireAuth` | `localStore` only | Missing owner/staff authorization check |
| `POST` | `/api/reports/:id/images` | `requireAuth`, `upload.single('image')` | **None (Stub)** | Discards uploaded buffer; returns `signedUrl: null` |
| `GET` | `/api/reports/:id/matches` | `requireAuth` | `localStore` only | Missing owner/staff check |
| `POST` | `/api/reports/matches/:id/dismiss` | `requireAuth` | `localStore` only | Missing owner/staff check |
| `POST` | `/api/claims` | `requireAuth` | `localStore` only | — |
| `GET` | `/api/claims/mine` | `requireAuth` | `localStore` only | — |
| `GET` | `/api/claims/moderation/queue` | `requireAuth`, `requireRole(['moderator','admin'])` | `localStore` only | — |
| `PATCH` | `/api/claims/moderation/:id` | `requireAuth`, `requireRole(['moderator','admin'])` | `localStore` only | `reviewClaimSchema` defined but unused |
| `POST` | `/api/claims/:id/handover-token` | `requireAuth`, `requireRole(['moderator','admin'])` | `localStore` only | Stores both `token_hash` and `rawToken` in memory |
| `POST` | `/api/claims/handover/redeem` | `requireAuth`, `requireRole(['moderator','admin'])` | `localStore` only | Does **not** validate `expires_at` expiration |
| `POST` | `/api/claims/handover/:claimId/confirm` | `requireAuth`, `requireRole(['moderator','admin'])` | **None (Stub)** | Returns `200 OK` without updating claim or report |
| `GET` | `/api/notifications` | `requireAuth` | `localStore` only | — |
| `PATCH` | `/api/notifications/read-all` | `requireAuth` | `localStore` only | — |
| `PATCH` | `/api/notifications/:id/read` | `requireAuth` | `localStore` only | Missing `n.user_id === req.user.id` ownership check |
| `GET` | `/api/admin/analytics` | `requireAuth`, `requireRole(['admin'])` | `localStore` only | `avgRecoveryHours: 12.4` hardcoded |
| `GET` | `/api/admin/audit-logs` | `requireAuth`, `requireRole(['admin'])` | `localStore` only | — |

---

## 6. Image Upload & Storage Implementation

- **Frontend (`client/src/pages/ReportPage.jsx`):**
  - Accepts `image/jpeg`, `image/png`, `image/webp` up to `5 MB`.
  - First calls `ReportService.createReport(...)`, then uploads the file as `multipart/form-data` (`image` field) to `POST /api/reports/:id/images`.
- **Backend Middleware (`server/src/middleware/upload.js`):**
  - Uses `multer.memoryStorage()` with a `5 MB` limit and MIME whitelist (`image/jpeg`, `image/png`, `image/webp`, `image/jpg`).
- **Backend Controller (`server/src/controllers/report.controller.js:288-303`):**
  - **Currently a non-functional stub.** It ignores `req.file.buffer`, never uploads to Supabase Storage (`item-images`), never writes a row to `public.report_images`, and always responds with `signedUrl: null`.
  - Similarly, `getReportById` (`line 218`) hardcodes `report.images = []`, so uploaded images never appear on `ItemDetailPage.jsx` or `BrowsePage.jsx` when using the backend server.
- **Offline Fallback (`client/src/services/offlineStore.js`):**
  - Converts the uploaded `File` to a base64 Data URL via `FileReader` and saves it on `rep.imageUrl` inside `localStorage`.
- **Supabase Storage Script (`supabase/storage_setup.sql`):**
  - Defines a private `item-images` bucket (`public = FALSE`, `5242880` bytes limit), which is not yet invoked by the backend.
- **Image Microservice Reference:** `server/src/config/index.js:14` and `health.routes.js:18` reference `IMAGE_SERVICE_URL` (`http://localhost:8000`), which does not exist in this repository.

---

## 7. Authentication Implementation

- **Client Auth (`client/src/context/AuthContext.jsx`):**
  - Maintains `user`, `profile`, `session`, and `isConfigured`.
  - **Startup:** Checks `localStorage` (`smart_lost_found_demo_user`) first; if absent and `!isConfigured`, auto-logs the visitor in as `student@campus.edu` with fake token `'demo-jwt-student'`.
  - **Login (`login`):** Attempts `supabase.auth.signInWithPassword`. On failure (including wrong password or missing Supabase user), catches the exception and falls back to `DEMO_USERS` (`student@campus.edu`, `moderator@campus.edu`, `admin@campus.edu`) or creates an ad-hoc `usr-${Date.now()}` student session in `localStorage`.
  - **One-Click Personas (`client/src/pages/LoginPage.jsx:31-118`):** Exposes buttons that auto-fill and submit credentials (`StudentPass123!`, `ModeratorPass123!`, `AdminPass123!`) for Student, Moderator, and Admin.
  - **Registration (`client/src/pages/RegisterPage.jsx:118-130`):** Allows users to choose their own `role` (`student`, `staff`, `moderator`, `admin`) from a dropdown and sends it to `supabase.auth.signUp({ options: { data: { role } } })`.
- **Backend Auth Middleware (`server/src/middleware/auth.js`):**
  - Parses `Authorization: Bearer <token>`.
  - If `token.startsWith('demo-')` OR `(!isSupabaseConfigured && NODE_ENV !== 'test')`, bypasses JWT verification and assigns `student`, `moderator`, or `admin` based on substring match (`token.includes('moderator')` / `token.includes('admin')`).
  - Otherwise validates token via `supabaseAdmin.auth.getUser(token)` and fetches the user row from `public.profiles`.

---

## 8. Environment Variables Required

### Frontend (`client/.env`)
| Variable | Purpose | Cloud Requirement |
|---|---|---|
| `VITE_SUPABASE_URL` | Supabase project URL for browser Auth client | Required |
| `VITE_SUPABASE_ANON_KEY` | Supabase public `anon` / publishable key | Required |
| `VITE_API_BASE_URL` | HTTPS URL of deployed Express API (e.g. `https://api.example.com/api`) | Required in production (currently defaults to `http://localhost:5000/api`) |

### Backend (`server/.env`)
| Variable | Purpose | Cloud Requirement |
|---|---|---|
| `PORT` | HTTP listen port (`5000` local, `10000` on Render) | Required |
| `NODE_ENV` | `development` / `production` / `test` | Must be `production` in cloud |
| `APP_ORIGIN` | Allowed frontend origin URL for CORS | Required in production |
| `SUPABASE_URL` | Supabase project URL | Required |
| `SUPABASE_ANON_KEY` | Supabase anon key (used for `createScopedClient`) | Required |
| `SUPABASE_SERVICE_ROLE_KEY` | **Privileged secret key** for server writes, Storage signed URLs, & audit logs | **Currently blank in `server/.env`** — mandatory for cloud backend |
| `HANDOVER_TOKEN_SECRET` | HMAC-SHA256 secret for hashing QR handover tokens | Must be a strong random secret (not default fallback) |
| `IMAGE_SERVICE_URL` | Optional future CV/image matching microservice URL | Optional (remove or implement if unneeded) |

---

## 9. Independent Deployment Feasibility (Frontend vs. Backend)

**Yes — the frontend and backend are already cleanly separated for independent deployment:**
- **Frontend (`client/`):** Builds into static assets (`dist/`) via `vite build`. Includes `client/vercel.json` with SPA rewrite rules (`/(.*) -> /index.html`). Can be hosted independently on Vercel, Netlify, Cloudflare Pages, or Render Static Sites.
- **Backend (`server/`):** Standalone Node.js Express app (`npm start` → `node src/index.js`) with a matching `render.yaml` Blueprint service definition (`rootDir: server`). Can be hosted independently on Render, Railway, Fly.io, AWS ECS, or Google Cloud Run.

**Cloud Coupling Blockers to Resolve First:**
1. Set `VITE_API_BASE_URL` at frontend build time to the deployed backend's `https://.../api` URL.
2. Set `APP_ORIGIN` on the backend to the exact deployed frontend HTTPS origin.
3. Replace volatile `localStore` with real Supabase PostgreSQL queries; otherwise, cloud container restarts, deploys, or autoscaling across >1 replica will wipe or fragment data.
4. Remove or gate `offlineStore.js` so real production users don't silently save cloud reports into their local browser on transient network errors.

---

## 10. Hardcoded `localhost` & Placeholder URLs

| File & Line | Hardcoded Value | Risk |
|---|---|---|
| `client/src/services/api.js:4` | `'http://localhost:5000/api'` fallback for `API_BASE` | Production frontend hits user's own `localhost` if `VITE_API_BASE_URL` is unset at build time |
| `server/src/app.js:26` | `origin.startsWith('http://localhost:')` in CORS `origin` check | Permits any local origin to issue authenticated CORS calls against production API |
| `server/src/config/index.js:7` | `'http://localhost:5173'` fallback for `appOrigin` | CORS breaks in prod if `APP_ORIGIN` env var is missed |
| `server/src/config/index.js:14` | `'http://localhost:8000'` fallback for `imageServiceUrl` | Points to non-existent local microservice |
| `server/src/index.js:10` | `` `http://localhost:${PORT}/api/health` `` log output | Misleading startup log in cloud containers |
| `client/src/services/supabase.js:3-4,8` | `'https://placeholder-project.supabase.co'`, `'placeholder-anon-key'` | Placeholder fallbacks |
| `server/src/config/index.js:9-10,21` | `'https://placeholder-project.supabase.co'`, `'placeholder-anon-key'` | Placeholder fallbacks |
| `client/.env:6` & `client/.env.example:6` | `VITE_API_BASE_URL=http://localhost:5000/api` | Local dev value |
| `server/.env:4,13` & `server/.env.example:4,13` | `APP_ORIGIN=http://localhost:5173`, `IMAGE_SERVICE_URL=http://localhost:8000` | Local dev values |

---

## 11. Security Issues That Must Be Fixed Before Cloud Deployment

### Critical Severity
1. **Unauthenticated Admin Impersonation via `demo-` Token Prefix (`server/src/middleware/auth.js:28-57`):**
   - `if (token.startsWith('demo-') || (!isSupabaseConfigured && process.env.NODE_ENV !== 'test'))` runs unconditionally even when `NODE_ENV === 'production'` and Supabase is configured.
   - **Impact:** Any unauthenticated user on the internet can pass `Authorization: Bearer demo-admin` to `/api/admin/analytics`, `/api/admin/audit-logs`, `/api/claims/moderation/queue`, or `/api/claims/handover/redeem` and gain full administrator control.
   - **Fix:** Completely disable `demo-` token acceptance whenever `NODE_ENV === 'production'` (and ideally require `ALLOW_DEMO_AUTH=true` strictly in local dev).

2. **Privilege Escalation on Registration (`RegisterPage.jsx:120-130`, `AuthContext.jsx:106-110`, `20261116000001_initial_schema.sql:379`):**
   - `RegisterPage` sends a user-chosen `role` (`student`, `staff`, `moderator`, `admin`) in `supabase.auth.signUp` metadata, and the Postgres trigger `handle_new_user()` trusts `NEW.raw_user_meta_data->>'role'` directly!
   - **Impact:** Any attacker can register an account with `role: 'admin'` and immediately pass Supabase RLS `is_staff_or_admin()` checks across the entire database.
   - **Fix:** Hardcode `'student'` inside `handle_new_user()` in SQL, remove the role selector from public registration, and only allow existing admins to promote staff/moderators via a protected admin API/SQL migration.

3. **Broken Object-Level Authorization (IDOR) Across Controllers:**
   - `closeReport` (`report.controller.js:271-283`), `uploadReportImage` (`report.controller.js:288-303`), and `dismissMatch` (`report.controller.js:257-266`) only verify `requireAuth` — they **never verify** that `req.user.id === report.owner_id` (or `moderator`/`admin`).
   - `getReportMatches` (`report.controller.js:228-252`) leaks match suggestions for any report ID to any authenticated user.
   - `markAsRead` (`notification.controller.js:12-17`) updates any notification ID without checking `n.user_id === req.user.id`.

4. **Missing `SUPABASE_SERVICE_ROLE_KEY` & Hardcoded Secret Fallback (`server/.env`, `server/src/config/index.js:13`, `server/src/config/supabase.js:7`):**
   - `supabaseAdmin` silently initializes with `anonKey` when `serviceRoleKey` is empty, breaking privileged server operations.
   - `HANDOVER_TOKEN_SECRET` defaults to a static string (`'default-handover-secret-salt-2026'`) in source code if omitted from environment variables. Fail fast on boot in production if required secrets are missing.

### High Severity
5. **Authentication Fallback Bypasses Wrong Passwords & Exposes Demo Accounts (`client/src/context/AuthContext.jsx:59-98`, `client/src/pages/LoginPage.jsx:30-118`):**
   - Catching `supabase.auth.signInWithPassword` errors and falling back to `DEMO_USERS` lets anyone sign into `admin@campus.edu` or `moderator@campus.edu` on the UI with any password, and auto-logs unauthenticated visitors into a student account. Remove 1-click admin/moderator persona buttons and demo fallbacks in production builds.
6. **`GET /api/reports/:id` Never Identifies Owners/Staff (`server/src/routes/report.routes.js:18`, `report.controller.js:210-216`):**
   - Route has no auth or optional-auth middleware, so `req.user` is always `undefined`; legitimate item owners and moderators cannot retrieve `private_notes` via the API. Conversely, `offlineStore.js` returns `private_notes` to everyone.
7. **Handover Token Expiration Not Enforced & Review Validation Skipped (`server/src/controllers/claim.controller.js:126-238`):**
   - `redeemHandoverToken` never checks `new Date(token.expires_at) < new Date()`. Expired passes remain valid indefinitely.
   - `reviewClaim` defines `reviewClaimSchema` (`line 15`) but never invokes `safeParse` on `req.body`.
   - `confirmManualHandover` is a stub returning `200 OK` without updating state or auditing.
8. **Overly Permissive Storage & Image Table RLS (`supabase/storage_setup.sql:22-31`, `initial_schema.sql:282-285`):**
   - Any authenticated user can `SELECT` from `report_images` (`USING (TRUE)`) and `SELECT`/`INSERT` anywhere inside `storage.objects` (`bucket_id = 'item-images'`), allowing users to inspect private item photos belonging to other students. Scope SELECT access to report owners, moderators/admins, or backend-minted short-lived signed URLs for verified claims.
9. **CORS & Network Hardening (`server/src/app.js:23-34`):**
   - Reject `!origin` or `http://localhost:*` in production (`NODE_ENV === 'production'`), and set `app.set('trust proxy', 1)` before `express-rate-limit` when running behind Render/Vercel/Cloudflare reverse proxies (otherwise all users share the proxy's IP rate-limit bucket).

### Medium Severity
10. **Error Stack Exposure / Schema Type Mismatch:**
    - `audit_logs.entity_id` is typed `UUID` in `initial_schema.sql:201`, which will fail Postgres inserts if non-UUID IDs (`rep-...`) are passed; standardize on Postgres `gen_random_uuid()` IDs.
    - Rate limiter uses in-memory storage; use a shared store (or Supabase/Upstash Redis) if horizontally scaling backend instances.

---

## 12. Feature Matrix: What Works Locally vs. Requires Cloud

| Feature | Works Locally Today (`server` + `client` / `offlineStore`) | Cloud Readiness Status |
|---|---|---|
| **3D Landing Hero, Interactive Campus Map, Static UI** | Yes (fully functional) | Ready (no backend dependency) |
| **Report Lost / Found Item (with free-text Category & Zone)** | Yes (`localStore` in server RAM, or `localStorage` offline) | **Needs Cloud Fix:** Apply SQL migration with nullable/text category & location; wire `getReports`/`getReportById` to Postgres |
| **Image Upload & Viewing** | Partial (`offlineStore.js` uses base64 in `localStorage`; backend discards file and returns `signedUrl: null`) | **Requires Cloud Storage:** Backend must upload `req.file.buffer` to Supabase `item-images` bucket, insert into `report_images`, and generate signed URLs |
| **Multi-Factor Matching Engine** | Yes (runs in `matching.service.js` against `localStore`, or `offlineStore.js` offline) | **Needs Cloud Fix:** Persist generated matches into `public.matches` and query candidates from Postgres instead of `localStore` |
| **Duplicate Detection** | Not wired (helper exists in `duplicate.service.js` only) | **Requires Cloud DB:** Invoke against Postgres `reports` during `createReport` |
| **Authentication & Role Protection (RBAC)** | Demo/localStorage mode works locally | **Requires Cloud Auth Fix:** Apply DB trigger fix (`student` default), set `SUPABASE_SERVICE_ROLE_KEY`, remove `demo-` token bypass in prod |
| **Ownership Claims & Moderation Queue** | Yes in single server RAM (`localStore` only) | **Requires Cloud DB:** Migrate `claim.controller.js` queries/mutations to Postgres `claims` with RLS & Zod validation |
| **QR Handover Pass Generation & Redemption** | Yes in single server RAM (`localStore` only) | **Requires Cloud DB + Fix:** Persist hashed tokens in `handover_tokens`, enforce `expires_at`, implement `confirmManualHandover` |
| **Notifications & Real-Time Alerts** | In-memory polling only (`localStore`) | **Requires Cloud DB / Realtime:** Persist to `public.notifications` and enable Supabase Realtime subscriptions |
| **Admin Analytics & Audit Logs** | Partial (`localStore` counts + hardcoded `avgRecoveryHours: 12.4`) | **Requires Cloud DB:** Aggregate real metrics & `audit_logs` from Postgres |

---

## Recommended Next Steps to Convert to Production Cloud Architecture

1. **Provision & Migrate Supabase:** Set `SUPABASE_SERVICE_ROLE_KEY` in backend `.env`/host secrets; update `20261116000001_initial_schema.sql` (`handle_new_user()` locked to `'student'`, nullable/text category & location support, tightened `report_images` & `storage.objects` RLS); run `initial_schema.sql`, `seed.sql`, and `storage_setup.sql` in Supabase SQL Editor.
2. **Replace `localStore` in Backend Controllers:** Refactor `report.controller.js`, `claim.controller.js`, `notification.controller.js`, and `admin.controller.js` to read/write exclusively from Supabase PostgreSQL & Storage (returning `503` if DB is down rather than silent RAM fallback in production).
3. **Implement Real Image Uploads:** Upload `req.file.buffer` via `supabaseAdmin.storage.from('item-images').upload(...)`, store metadata in `public.report_images`, and sign URLs in `getReportById` / `getReports`.
4. **Lock Down Auth & Authorization:** Remove `demo-` token acceptance in production `auth.js`, remove `LoginPage` demo persona auto-login and `AuthContext` passwordless fallback in production builds, add ownership (`owner_id === req.user.id`) checks on report/match/notification endpoints, and validate token expiration in `redeemHandoverToken`.
5. **Harden Cloud Networking & Frontend Mode:** Remove hardcoded `http://localhost:*` CORS bypass in production `app.js`, enable `app.set('trust proxy', 1)`, and configure `offlineStore.js` so production builds show an actionable connection error instead of silently diverging into `localStorage`.
