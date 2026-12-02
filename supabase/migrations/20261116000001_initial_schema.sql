-- ============================================================================
-- SMART LOST & FOUND INTELLIGENCE SYSTEM
-- Cloud-Based Campus Recovery Platform
-- Hardened Database Schema Migration (PostgreSQL 15+ / Supabase)
-- ============================================================================

-- Enable extensions for UUID generation & cryptography
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- Harden schema creation privileges so untrusted roles cannot shadow objects
-- in schemas searched by SECURITY DEFINER functions.
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM anon, authenticated;

-- ----------------------------------------------------------------------------
-- 0. CORE SECURITY & UTILITY FUNCTIONS
-- ----------------------------------------------------------------------------

-- Detects privileged backend execution without relying solely on current_user
-- (which always evaluates to the owner inside SECURITY DEFINER functions).
CREATE OR REPLACE FUNCTION public.is_privileged_context()
RETURNS BOOLEAN AS $$
DECLARE
    claims_raw TEXT;
    jwt_role TEXT;
BEGIN
    jwt_role := NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), '');

    IF jwt_role IS NULL THEN
        claims_raw := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
        IF claims_raw IS NOT NULL AND pg_catalog.left(pg_catalog.btrim(claims_raw), 1) = '{' THEN
            jwt_role := NULLIF(claims_raw::jsonb ->> 'role', '');
        END IF;
    END IF;

    -- PostgREST / Supabase API request authenticated with service_role JWT
    IF jwt_role = 'service_role' THEN
        RETURN TRUE;
    END IF;

    -- Direct SQL Editor / migration execution (no PostgREST JWT context)
    IF jwt_role IS NULL
       AND auth.uid() IS NULL
       AND session_user IN ('postgres', 'supabase_admin', 'service_role') THEN
        RETURN TRUE;
    END IF;

    RETURN FALSE;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth;

-- Updated_at automation trigger function
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = pg_catalog, public;

-- ----------------------------------------------------------------------------
-- 1. PROFILES TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.profiles (
    id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    display_name TEXT NOT NULL,
    campus_email TEXT NOT NULL UNIQUE,
    role TEXT NOT NULL DEFAULT 'student' CHECK (role IN ('student', 'staff', 'moderator', 'admin')),
    department TEXT,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

CREATE INDEX IF NOT EXISTS idx_profiles_role ON public.profiles(role);
CREATE INDEX IF NOT EXISTS idx_profiles_campus_email ON public.profiles(campus_email);
CREATE INDEX IF NOT EXISTS idx_profiles_active_role ON public.profiles(role, is_active);

-- Helper: checks whether current authenticated user is an ACTIVE moderator or admin
CREATE OR REPLACE FUNCTION public.is_staff_or_admin()
RETURNS BOOLEAN AS $$
BEGIN
    RETURN EXISTS (
        SELECT 1
        FROM public.profiles
        WHERE id = auth.uid()
          AND role IN ('moderator', 'admin')
          AND is_active = TRUE
    );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth;

-- Helper: checks whether current authenticated user is an ACTIVE administrator
CREATE OR REPLACE FUNCTION public.is_active_admin()
RETURNS BOOLEAN AS $$
BEGIN
    RETURN EXISTS (
        SELECT 1
        FROM public.profiles
        WHERE id = auth.uid()
          AND role = 'admin'
          AND is_active = TRUE
    );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth;

-- Column-level guard preventing non-admins from changing role, is_active, id, or campus_email
CREATE OR REPLACE FUNCTION public.guard_profile_sensitive_columns()
RETURNS TRIGGER AS $$
BEGIN
    IF public.is_privileged_context() OR public.is_active_admin() THEN
        RETURN NEW;
    END IF;

    IF NEW.id IS DISTINCT FROM OLD.id THEN
        RAISE EXCEPTION 'Forbidden: profile id cannot be modified';
    END IF;
    IF NEW.campus_email IS DISTINCT FROM OLD.campus_email THEN
        RAISE EXCEPTION 'Forbidden: campus_email cannot be modified by user';
    END IF;
    IF NEW.role IS DISTINCT FROM OLD.role THEN
        RAISE EXCEPTION 'Forbidden: role changes require an active administrator';
    END IF;
    IF NEW.is_active IS DISTINCT FROM OLD.is_active THEN
        RAISE EXCEPTION 'Forbidden: is_active status requires an active administrator';
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth;

DROP TRIGGER IF EXISTS trg_profiles_guard_sensitive ON public.profiles;
CREATE TRIGGER trg_profiles_guard_sensitive
    BEFORE UPDATE ON public.profiles
    FOR EACH ROW EXECUTE FUNCTION public.guard_profile_sensitive_columns();

DROP TRIGGER IF EXISTS trg_profiles_set_updated_at ON public.profiles;
CREATE TRIGGER trg_profiles_set_updated_at
    BEFORE UPDATE ON public.profiles
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. CATEGORIES TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.categories (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL UNIQUE,
    description TEXT,
    icon TEXT,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

-- ----------------------------------------------------------------------------
-- 3. CAMPUS LOCATIONS TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.campus_locations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL UNIQUE,
    zone_code TEXT,
    description TEXT,
    latitude NUMERIC(10, 7),
    longitude NUMERIC(10, 7),
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

-- ----------------------------------------------------------------------------
-- 4. REPORTS & REPORT PRIVATE DETAILS TABLES
-- ----------------------------------------------------------------------------
-- Note: category_id and location_id are nullable to support optional free-text
-- category_name and location_name inputs while preserving relational links.
-- Confidential verification notes are stored separately in report_private_details.
CREATE TABLE IF NOT EXISTS public.reports (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
    report_type TEXT NOT NULL CHECK (report_type IN ('lost', 'found')),
    title TEXT NOT NULL,
    description_public TEXT NOT NULL,
    category_id UUID REFERENCES public.categories(id) ON DELETE SET NULL,
    location_id UUID REFERENCES public.campus_locations(id) ON DELETE SET NULL,
    category_name TEXT,
    location_name TEXT,
    event_at TIMESTAMPTZ NOT NULL,
    colour TEXT,
    brand TEXT,
    attributes_public JSONB NOT NULL DEFAULT '{}'::jsonb,
    status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'matched', 'claimed', 'recovered', 'closed', 'rejected')),
    held_by TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
    closed_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_reports_type_status ON public.reports(report_type, status);
CREATE INDEX IF NOT EXISTS idx_reports_owner ON public.reports(owner_id);
CREATE INDEX IF NOT EXISTS idx_reports_category ON public.reports(category_id);
CREATE INDEX IF NOT EXISTS idx_reports_location ON public.reports(location_id);
CREATE INDEX IF NOT EXISTS idx_reports_category_name ON public.reports(lower(category_name));
CREATE INDEX IF NOT EXISTS idx_reports_location_name ON public.reports(lower(location_name));
CREATE INDEX IF NOT EXISTS idx_reports_event_at ON public.reports(event_at DESC);

-- Column-level guard preventing report owners from tampering with immutable or staff-only fields
CREATE OR REPLACE FUNCTION public.guard_report_sensitive_columns()
RETURNS TRIGGER AS $$
BEGIN
    IF public.is_privileged_context() OR public.is_staff_or_admin() THEN
        RETURN NEW;
    END IF;

    IF auth.uid() IS DISTINCT FROM OLD.owner_id THEN
        RAISE EXCEPTION 'Forbidden: only the report owner or authorized staff may modify this report';
    END IF;

    -- Immutable identity and classification fields
    IF NEW.id IS DISTINCT FROM OLD.id THEN
        RAISE EXCEPTION 'Forbidden: report id cannot be modified';
    END IF;
    IF NEW.owner_id IS DISTINCT FROM OLD.owner_id THEN
        RAISE EXCEPTION 'Forbidden: report owner_id cannot be reassigned';
    END IF;
    IF NEW.report_type IS DISTINCT FROM OLD.report_type THEN
        RAISE EXCEPTION 'Forbidden: report_type cannot be changed after submission';
    END IF;
    IF NEW.created_at IS DISTINCT FROM OLD.created_at THEN
        RAISE EXCEPTION 'Forbidden: created_at cannot be modified';
    END IF;
    IF NEW.held_by IS DISTINCT FROM OLD.held_by THEN
        RAISE EXCEPTION 'Forbidden: custody location (held_by) can only be updated by staff';
    END IF;

    -- Owners cannot modify closed, recovered, claimed, or rejected reports
    IF OLD.status NOT IN ('open', 'matched') THEN
        RAISE EXCEPTION 'Forbidden: finalized or custody-locked reports cannot be modified by owner';
    END IF;

    -- Owners may keep status unchanged or close their own open/matched report
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        IF NEW.status <> 'closed' THEN
            RAISE EXCEPTION 'Forbidden: report owners may only close an open report, not set status to %', NEW.status;
        END IF;
        IF NEW.closed_at IS NULL THEN
            NEW.closed_at := now();
        END IF;
    ELSIF NEW.closed_at IS DISTINCT FROM OLD.closed_at THEN
        RAISE EXCEPTION 'Forbidden: closed_at can only be set when closing a report';
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth;

DROP TRIGGER IF EXISTS trg_reports_guard_sensitive ON public.reports;
CREATE TRIGGER trg_reports_guard_sensitive
    BEFORE UPDATE ON public.reports
    FOR EACH ROW EXECUTE FUNCTION public.guard_report_sensitive_columns();

DROP TRIGGER IF EXISTS trg_reports_set_updated_at ON public.reports;
CREATE TRIGGER trg_reports_set_updated_at
    BEFORE UPDATE ON public.reports
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Isolated confidential ownership verification notes (never exposed in public reports SELECT)
CREATE TABLE IF NOT EXISTS public.report_private_details (
    report_id UUID PRIMARY KEY REFERENCES public.reports(id) ON DELETE CASCADE,
    private_notes TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

DROP TRIGGER IF EXISTS trg_report_private_details_set_updated_at ON public.report_private_details;
CREATE TRIGGER trg_report_private_details_set_updated_at
    BEFORE UPDATE ON public.report_private_details
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 5. REPORT IMAGES TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.report_images (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    report_id UUID NOT NULL REFERENCES public.reports(id) ON DELETE CASCADE,
    storage_path TEXT NOT NULL CHECK (
        storage_path NOT LIKE '%..%'
        AND storage_path ~ '^[0-9a-fA-F-]{36}/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$'
    ),
    mime_type TEXT NOT NULL CHECK (mime_type IN ('image/jpeg', 'image/png', 'image/webp', 'image/jpg')),
    file_size_bytes BIGINT NOT NULL CHECK (file_size_bytes > 0 AND file_size_bytes <= 5242880),
    is_primary BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

CREATE INDEX IF NOT EXISTS idx_report_images_report ON public.report_images(report_id);

-- ----------------------------------------------------------------------------
-- 6. MATCHES TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.matches (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    lost_report_id UUID NOT NULL REFERENCES public.reports(id) ON DELETE CASCADE,
    found_report_id UUID NOT NULL REFERENCES public.reports(id) ON DELETE CASCADE,
    category_score NUMERIC(5, 4) NOT NULL DEFAULT 0.0,
    text_score NUMERIC(5, 4) NOT NULL DEFAULT 0.0,
    date_score NUMERIC(5, 4) NOT NULL DEFAULT 0.0,
    location_score NUMERIC(5, 4) NOT NULL DEFAULT 0.0,
    attribute_score NUMERIC(5, 4) NOT NULL DEFAULT 0.0,
    visual_score NUMERIC(5, 4),
    final_score NUMERIC(5, 2) NOT NULL,
    explanation JSONB NOT NULL DEFAULT '[]'::jsonb,
    status TEXT NOT NULL DEFAULT 'suggested' CHECK (status IN ('suggested', 'reviewed', 'dismissed', 'claimed')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
    CONSTRAINT uq_lost_found_match UNIQUE (lost_report_id, found_report_id),
    CONSTRAINT chk_matches_distinct_reports CHECK (lost_report_id <> found_report_id)
);

CREATE INDEX IF NOT EXISTS idx_matches_lost ON public.matches(lost_report_id);
CREATE INDEX IF NOT EXISTS idx_matches_found ON public.matches(found_report_id);
CREATE INDEX IF NOT EXISTS idx_matches_score ON public.matches(final_score DESC);

DROP TRIGGER IF EXISTS trg_matches_set_updated_at ON public.matches;
CREATE TRIGGER trg_matches_set_updated_at
    BEFORE UPDATE ON public.matches
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 7. CLAIMS TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.claims (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    match_id UUID REFERENCES public.matches(id) ON DELETE SET NULL,
    found_report_id UUID NOT NULL REFERENCES public.reports(id) ON DELETE CASCADE,
    claimant_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
    private_answers JSONB NOT NULL DEFAULT '{}'::jsonb,
    evidence_storage_path TEXT,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'info_requested', 'approved', 'rejected', 'cancelled')),
    moderator_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    moderator_note TEXT,
    decision_reason TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

CREATE INDEX IF NOT EXISTS idx_claims_claimant ON public.claims(claimant_id);
CREATE INDEX IF NOT EXISTS idx_claims_found_report ON public.claims(found_report_id);
CREATE INDEX IF NOT EXISTS idx_claims_moderator ON public.claims(moderator_id);
CREATE INDEX IF NOT EXISTS idx_claims_status ON public.claims(status);

-- Column-level guard preventing claimants from modifying restricted claim fields or self-approving
CREATE OR REPLACE FUNCTION public.guard_claim_sensitive_columns()
RETURNS TRIGGER AS $$
BEGIN
    IF public.is_privileged_context() OR public.is_staff_or_admin() THEN
        RETURN NEW;
    END IF;

    IF auth.uid() IS DISTINCT FROM OLD.claimant_id THEN
        RAISE EXCEPTION 'Forbidden: only the claimant or authorized staff may update this claim';
    END IF;

    IF OLD.status NOT IN ('pending', 'info_requested') THEN
        RAISE EXCEPTION 'Forbidden: finalized claims cannot be modified by claimant';
    END IF;

    IF NEW.found_report_id IS DISTINCT FROM OLD.found_report_id THEN
        RAISE EXCEPTION 'Forbidden: found_report_id cannot be modified';
    END IF;
    IF NEW.match_id IS DISTINCT FROM OLD.match_id THEN
        RAISE EXCEPTION 'Forbidden: match_id cannot be modified';
    END IF;
    IF NEW.claimant_id IS DISTINCT FROM OLD.claimant_id THEN
        RAISE EXCEPTION 'Forbidden: claimant_id cannot be modified';
    END IF;
    IF NEW.moderator_id IS DISTINCT FROM OLD.moderator_id THEN
        RAISE EXCEPTION 'Forbidden: moderator_id cannot be modified by claimant';
    END IF;
    IF NEW.moderator_note IS DISTINCT FROM OLD.moderator_note THEN
        RAISE EXCEPTION 'Forbidden: moderator_note cannot be modified by claimant';
    END IF;
    IF NEW.decision_reason IS DISTINCT FROM OLD.decision_reason THEN
        RAISE EXCEPTION 'Forbidden: decision_reason cannot be modified by claimant';
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status <> 'cancelled' THEN
        RAISE EXCEPTION 'Forbidden: claimants may only cancel pending claims, not approve or reject them';
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth;

DROP TRIGGER IF EXISTS trg_claims_guard_sensitive ON public.claims;
CREATE TRIGGER trg_claims_guard_sensitive
    BEFORE UPDATE ON public.claims
    FOR EACH ROW EXECUTE FUNCTION public.guard_claim_sensitive_columns();

DROP TRIGGER IF EXISTS trg_claims_set_updated_at ON public.claims;
CREATE TRIGGER trg_claims_set_updated_at
    BEFORE UPDATE ON public.claims
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 8. HANDOVER TOKENS TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.handover_tokens (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    claim_id UUID NOT NULL REFERENCES public.claims(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL UNIQUE,
    expires_at TIMESTAMPTZ NOT NULL,
    redeemed_at TIMESTAMPTZ,
    created_by UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

CREATE INDEX IF NOT EXISTS idx_handover_tokens_claim ON public.handover_tokens(claim_id);
CREATE INDEX IF NOT EXISTS idx_handover_tokens_hash ON public.handover_tokens(token_hash);

-- ----------------------------------------------------------------------------
-- 9. NOTIFICATIONS TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.notifications (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    type TEXT NOT NULL,
    title TEXT NOT NULL,
    body_public TEXT NOT NULL,
    related_report_id UUID REFERENCES public.reports(id) ON DELETE SET NULL,
    related_claim_id UUID REFERENCES public.claims(id) ON DELETE SET NULL,
    is_read BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

CREATE INDEX IF NOT EXISTS idx_notifications_user_read ON public.notifications(user_id, is_read);
CREATE INDEX IF NOT EXISTS idx_notifications_created_at ON public.notifications(created_at DESC);

-- Column-level guard ensuring users can only toggle is_read on their own notifications
CREATE OR REPLACE FUNCTION public.guard_notification_sensitive_columns()
RETURNS TRIGGER AS $$
BEGIN
    IF public.is_privileged_context() THEN
        RETURN NEW;
    END IF;

    IF auth.uid() IS DISTINCT FROM OLD.user_id THEN
        RAISE EXCEPTION 'Forbidden: cannot modify notifications belonging to another user';
    END IF;

    IF NEW.id IS DISTINCT FROM OLD.id THEN
        RAISE EXCEPTION 'Forbidden: notification id cannot be modified';
    END IF;
    IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
        RAISE EXCEPTION 'Forbidden: notification user_id cannot be modified';
    END IF;
    IF NEW.type IS DISTINCT FROM OLD.type THEN
        RAISE EXCEPTION 'Forbidden: notification type cannot be modified';
    END IF;
    IF NEW.title IS DISTINCT FROM OLD.title THEN
        RAISE EXCEPTION 'Forbidden: notification title cannot be modified';
    END IF;
    IF NEW.body_public IS DISTINCT FROM OLD.body_public THEN
        RAISE EXCEPTION 'Forbidden: notification body_public cannot be modified';
    END IF;
    IF NEW.related_report_id IS DISTINCT FROM OLD.related_report_id THEN
        RAISE EXCEPTION 'Forbidden: notification related_report_id cannot be modified';
    END IF;
    IF NEW.related_claim_id IS DISTINCT FROM OLD.related_claim_id THEN
        RAISE EXCEPTION 'Forbidden: notification related_claim_id cannot be modified';
    END IF;
    IF NEW.created_at IS DISTINCT FROM OLD.created_at THEN
        RAISE EXCEPTION 'Forbidden: notification created_at cannot be modified';
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth;

DROP TRIGGER IF EXISTS trg_notifications_guard_sensitive ON public.notifications;
CREATE TRIGGER trg_notifications_guard_sensitive
    BEFORE UPDATE ON public.notifications
    FOR EACH ROW EXECUTE FUNCTION public.guard_notification_sensitive_columns();

-- ----------------------------------------------------------------------------
-- 10. WATCHLISTS TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.watchlists (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    criteria JSONB NOT NULL DEFAULT '{}'::jsonb,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

CREATE INDEX IF NOT EXISTS idx_watchlists_user ON public.watchlists(user_id);

-- ----------------------------------------------------------------------------
-- 11. AUDIT LOGS TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.audit_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    actor_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    action TEXT NOT NULL,
    entity_type TEXT NOT NULL,
    entity_id UUID,
    metadata_safe JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now())
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_actor ON public.audit_logs(actor_id);
CREATE INDEX IF NOT EXISTS idx_audit_logs_created_at ON public.audit_logs(created_at DESC);

-- ----------------------------------------------------------------------------
-- 12. ROW LEVEL SECURITY (RLS) & POLICIES (CLEAN DROP + RECREATE)
-- ----------------------------------------------------------------------------

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.categories ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.campus_locations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.report_private_details ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.report_images ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.matches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.claims ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.handover_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.watchlists ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

-- PROFILES POLICIES
DROP POLICY IF EXISTS "Public profiles are viewable by authenticated users" ON public.profiles;
DROP POLICY IF EXISTS "Users can view own profile" ON public.profiles;
DROP POLICY IF EXISTS "Staff and admins can view profiles" ON public.profiles;
DROP POLICY IF EXISTS "Users can update their own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can update own safe profile fields" ON public.profiles;
DROP POLICY IF EXISTS "Admins can update any profile" ON public.profiles;

CREATE POLICY "Users can view own profile"
    ON public.profiles FOR SELECT
    TO authenticated
    USING (auth.uid() = id);

CREATE POLICY "Staff and admins can view profiles"
    ON public.profiles FOR SELECT
    TO authenticated
    USING (public.is_staff_or_admin());

CREATE POLICY "Users can update own safe profile fields"
    ON public.profiles FOR UPDATE
    TO authenticated
    USING (auth.uid() = id)
    WITH CHECK (auth.uid() = id);

CREATE POLICY "Admins can update any profile"
    ON public.profiles FOR UPDATE
    TO authenticated
    USING (public.is_active_admin())
    WITH CHECK (public.is_active_admin());

-- CATEGORIES & CAMPUS LOCATIONS POLICIES
DROP POLICY IF EXISTS "Categories viewable by everyone" ON public.categories;
DROP POLICY IF EXISTS "Active categories viewable by anon" ON public.categories;
DROP POLICY IF EXISTS "Categories viewable by authenticated" ON public.categories;
DROP POLICY IF EXISTS "Admins can manage categories" ON public.categories;
DROP POLICY IF EXISTS "Locations viewable by everyone" ON public.campus_locations;
DROP POLICY IF EXISTS "Active locations viewable by anon" ON public.campus_locations;
DROP POLICY IF EXISTS "Locations viewable by authenticated" ON public.campus_locations;
DROP POLICY IF EXISTS "Admins can manage locations" ON public.campus_locations;

CREATE POLICY "Active categories viewable by anon"
    ON public.categories FOR SELECT
    TO anon
    USING (is_active = TRUE);

CREATE POLICY "Categories viewable by authenticated"
    ON public.categories FOR SELECT
    TO authenticated
    USING (is_active = TRUE OR public.is_active_admin());

CREATE POLICY "Admins can manage categories"
    ON public.categories FOR ALL
    TO authenticated
    USING (public.is_active_admin())
    WITH CHECK (public.is_active_admin());

CREATE POLICY "Active locations viewable by anon"
    ON public.campus_locations FOR SELECT
    TO anon
    USING (is_active = TRUE);

CREATE POLICY "Locations viewable by authenticated"
    ON public.campus_locations FOR SELECT
    TO authenticated
    USING (is_active = TRUE OR public.is_active_admin());

CREATE POLICY "Admins can manage locations"
    ON public.campus_locations FOR ALL
    TO authenticated
    USING (public.is_active_admin())
    WITH CHECK (public.is_active_admin());

-- REPORTS POLICIES
DROP POLICY IF EXISTS "Active reports are viewable by authenticated users" ON public.reports;
DROP POLICY IF EXISTS "Public-safe reports are viewable" ON public.reports;
DROP POLICY IF EXISTS "Authenticated users can create reports" ON public.reports;
DROP POLICY IF EXISTS "Owners and moderators can update reports" ON public.reports;

CREATE POLICY "Public-safe reports are viewable"
    ON public.reports FOR SELECT
    TO authenticated
    USING (
        status IN ('open', 'matched', 'claimed', 'recovered')
        OR auth.uid() = owner_id
        OR public.is_staff_or_admin()
    );

CREATE POLICY "Authenticated users can create reports"
    ON public.reports FOR INSERT
    TO authenticated
    WITH CHECK (
        auth.uid() = owner_id
        AND status = 'open'
        AND held_by IS NULL
        AND closed_at IS NULL
    );

CREATE POLICY "Owners and moderators can update reports"
    ON public.reports FOR UPDATE
    TO authenticated
    USING (auth.uid() = owner_id OR public.is_staff_or_admin())
    WITH CHECK (
        (
            auth.uid() = owner_id
            AND status IN ('open', 'matched', 'closed')
        )
        OR public.is_staff_or_admin()
    );

-- REPORT PRIVATE DETAILS POLICIES
DROP POLICY IF EXISTS "Private details viewable by owner or staff" ON public.report_private_details;
DROP POLICY IF EXISTS "Private details insertable by owner or staff" ON public.report_private_details;
DROP POLICY IF EXISTS "Private details updatable by owner or staff" ON public.report_private_details;

CREATE POLICY "Private details viewable by owner or staff"
    ON public.report_private_details FOR SELECT
    TO authenticated
    USING (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.reports r
            WHERE r.id = report_id AND r.owner_id = auth.uid()
        )
    );

CREATE POLICY "Private details insertable by owner or staff"
    ON public.report_private_details FOR INSERT
    TO authenticated
    WITH CHECK (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.reports r
            WHERE r.id = report_id AND r.owner_id = auth.uid()
        )
    );

CREATE POLICY "Private details updatable by owner or staff"
    ON public.report_private_details FOR UPDATE
    TO authenticated
    USING (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.reports r
            WHERE r.id = report_id AND r.owner_id = auth.uid()
        )
    )
    WITH CHECK (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.reports r
            WHERE r.id = report_id AND r.owner_id = auth.uid()
        )
    );

-- REPORT IMAGES POLICIES
DROP POLICY IF EXISTS "Report images viewable by authenticated users" ON public.report_images;
DROP POLICY IF EXISTS "Report images viewable for permitted reports" ON public.report_images;
DROP POLICY IF EXISTS "Report owners can insert images" ON public.report_images;
DROP POLICY IF EXISTS "Report owners and staff can delete images" ON public.report_images;

CREATE POLICY "Report images viewable for permitted reports"
    ON public.report_images FOR SELECT
    TO authenticated
    USING (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.reports r
            WHERE r.id = report_id
              AND (
                  r.owner_id = auth.uid()
                  OR r.status IN ('open', 'matched', 'claimed', 'recovered')
              )
        )
    );

-- Storage path format enforced: <owner_uid>/<report_id>/<filename>
CREATE POLICY "Report owners can insert images"
    ON public.report_images FOR INSERT
    TO authenticated
    WITH CHECK (
        (
            public.is_staff_or_admin()
            AND EXISTS (
                SELECT 1 FROM public.reports r
                WHERE r.id = report_id
                  AND (
                      r.owner_id::text = split_part(storage_path, '/', 1)
                      OR split_part(storage_path, '/', 1) = auth.uid()::text
                  )
            )
            AND split_part(storage_path, '/', 2) = report_id::text
        )
        OR (
            EXISTS (
                SELECT 1 FROM public.reports r
                WHERE r.id = report_id AND r.owner_id = auth.uid()
            )
            AND split_part(storage_path, '/', 1) = auth.uid()::text
            AND split_part(storage_path, '/', 2) = report_id::text
        )
    );

CREATE POLICY "Report owners and staff can delete images"
    ON public.report_images FOR DELETE
    TO authenticated
    USING (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.reports r
            WHERE r.id = report_id AND r.owner_id = auth.uid()
        )
    );

-- MATCHES POLICIES
-- Ordinary owners can ONLY view their own matches. Modifications (scores,
-- report references, explanations, statuses) are restricted to staff or service_role.
DROP POLICY IF EXISTS "Matches viewable by report owners and moderators" ON public.matches;
DROP POLICY IF EXISTS "Owners and moderators can update matches" ON public.matches;
DROP POLICY IF EXISTS "Staff can manage matches" ON public.matches;

CREATE POLICY "Matches viewable by report owners and moderators"
    ON public.matches FOR SELECT
    TO authenticated
    USING (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.reports r
            WHERE (r.id = lost_report_id OR r.id = found_report_id)
              AND r.owner_id = auth.uid()
        )
    );

CREATE POLICY "Staff can manage matches"
    ON public.matches FOR ALL
    TO authenticated
    USING (public.is_staff_or_admin())
    WITH CHECK (public.is_staff_or_admin());

-- CLAIMS POLICIES
DROP POLICY IF EXISTS "Claims viewable only by claimant or moderator" ON public.claims;
DROP POLICY IF EXISTS "Authenticated users can create claims" ON public.claims;
DROP POLICY IF EXISTS "Claimants can update pending claims, moderators can update any" ON public.claims;
DROP POLICY IF EXISTS "Claimants can update own pending claims" ON public.claims;
DROP POLICY IF EXISTS "Staff can review and update claims" ON public.claims;

CREATE POLICY "Claims viewable only by claimant or moderator"
    ON public.claims FOR SELECT
    TO authenticated
    USING (auth.uid() = claimant_id OR public.is_staff_or_admin());

CREATE POLICY "Authenticated users can create claims"
    ON public.claims FOR INSERT
    TO authenticated
    WITH CHECK (
        auth.uid() = claimant_id
        AND status = 'pending'
        AND moderator_id IS NULL
        AND moderator_note IS NULL
        AND decision_reason IS NULL
        AND NOT EXISTS (
            SELECT 1 FROM public.reports r
            WHERE r.id = found_report_id AND r.owner_id = auth.uid()
        )
    );

CREATE POLICY "Claimants can update own pending claims"
    ON public.claims FOR UPDATE
    TO authenticated
    USING (
        auth.uid() = claimant_id
        AND status IN ('pending', 'info_requested')
    )
    WITH CHECK (
        auth.uid() = claimant_id
        AND status IN ('pending', 'info_requested', 'cancelled')
        AND moderator_id IS NULL
        AND moderator_note IS NULL
        AND decision_reason IS NULL
    );

CREATE POLICY "Staff can review and update claims"
    ON public.claims FOR UPDATE
    TO authenticated
    USING (public.is_staff_or_admin())
    WITH CHECK (public.is_staff_or_admin());

-- HANDOVER TOKENS POLICIES
DROP POLICY IF EXISTS "Handover tokens managed by moderators or claimants" ON public.handover_tokens;
DROP POLICY IF EXISTS "Handover tokens viewable by staff or claim owner" ON public.handover_tokens;
DROP POLICY IF EXISTS "Staff can manage handover tokens" ON public.handover_tokens;

CREATE POLICY "Handover tokens viewable by staff or claim owner"
    ON public.handover_tokens FOR SELECT
    TO authenticated
    USING (
        public.is_staff_or_admin()
        OR EXISTS (
            SELECT 1 FROM public.claims c
            WHERE c.id = claim_id AND c.claimant_id = auth.uid()
        )
    );

CREATE POLICY "Staff can manage handover tokens"
    ON public.handover_tokens FOR ALL
    TO authenticated
    USING (public.is_staff_or_admin())
    WITH CHECK (public.is_staff_or_admin());

-- NOTIFICATIONS POLICIES
DROP POLICY IF EXISTS "Users can only view their own notifications"
    ON public.notifications;

DROP POLICY IF EXISTS "Users can update their own notifications"
    ON public.notifications;

CREATE POLICY "Users can only view their own notifications"
    ON public.notifications FOR SELECT
    TO authenticated
    USING (auth.uid() = user_id);

CREATE POLICY "Users can update their own notifications"
    ON public.notifications FOR UPDATE
    TO authenticated
    USING (auth.uid() = user_id)
    WITH CHECK (auth.uid() = user_id);

-- Users may update only the is_read column.
REVOKE UPDATE ON TABLE public.notifications
    FROM PUBLIC, anon, authenticated;

GRANT UPDATE (is_read) ON TABLE public.notifications
    TO authenticated;

-- WATCHLISTS POLICIES
DROP POLICY IF EXISTS "Users view their own watchlists" ON public.watchlists;

CREATE POLICY "Users view their own watchlists"
    ON public.watchlists FOR ALL
    TO authenticated
    USING (auth.uid() = user_id)
    WITH CHECK (auth.uid() = user_id);

-- AUDIT LOGS POLICIES
DROP POLICY IF EXISTS "Audit logs viewable only by admins" ON public.audit_logs;

CREATE POLICY "Audit logs viewable only by admins"
    ON public.audit_logs FOR SELECT
    TO authenticated
    USING (public.is_active_admin());

-- ----------------------------------------------------------------------------
-- 13. AUTOMATIC PROFILE CREATION TRIGGER (LOCKED TO 'student')
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER AS $$
BEGIN
    INSERT INTO public.profiles (id, display_name, campus_email, role, department, is_active)
    VALUES (
        NEW.id,
        COALESCE(NULLIF(pg_catalog.btrim(NEW.raw_user_meta_data->>'display_name'), ''), pg_catalog.split_part(NEW.email, '@', 1)),
        NEW.email,
        'student', -- Never trust client-supplied role metadata
        NULLIF(pg_catalog.btrim(NEW.raw_user_meta_data->>'department'), ''),
        TRUE
    )
    ON CONFLICT (id) DO UPDATE
    SET display_name = EXCLUDED.display_name,
        campus_email = EXCLUDED.campus_email,
        department = COALESCE(EXCLUDED.department, public.profiles.department);
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
    AFTER INSERT ON auth.users
    FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- ----------------------------------------------------------------------------
-- 14. PRIVILEGED FUNCTION EXECUTION HARDENING
-- ----------------------------------------------------------------------------
-- Prevent untrusted client roles from invoking trigger/internal helper functions directly via RPC.
REVOKE ALL ON FUNCTION public.is_privileged_context() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_updated_at() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_profile_sensitive_columns() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_report_sensitive_columns() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_claim_sensitive_columns() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_notification_sensitive_columns() FROM PUBLIC, anon, authenticated;

-- RLS helper functions are evaluated in authenticated policies only (not anon)
REVOKE ALL ON FUNCTION public.is_staff_or_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_staff_or_admin() TO authenticated;

REVOKE ALL ON FUNCTION public.is_active_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_active_admin() TO authenticated;

-- ----------------------------------------------------------------------------
-- 15. LEAST-PRIVILEGE TABLE GRANTS FOR SUPABASE ROLES
-- ----------------------------------------------------------------------------
-- Strip overly broad default schema privileges before assigning minimal grants.
REVOKE ALL ON TABLE public.profiles FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.categories FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.campus_locations FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.reports FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.report_private_details FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.report_images FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.matches FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.claims FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.handover_tokens FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.notifications FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.watchlists FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.audit_logs FROM PUBLIC, anon, authenticated;

-- Anonymous (unauthenticated) callers: public taxonomy lookup only
GRANT SELECT ON TABLE public.categories TO anon;
GRANT SELECT ON TABLE public.campus_locations TO anon;

-- Authenticated callers: minimal privileges enforced alongside RLS & column triggers
GRANT SELECT, UPDATE (display_name, department, role, is_active) ON TABLE public.profiles TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.categories TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.campus_locations TO authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.reports TO authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.report_private_details TO authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.report_images TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.matches TO authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.claims TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.handover_tokens TO authenticated;
GRANT SELECT, UPDATE (is_read) ON TABLE public.notifications TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.watchlists TO authenticated;
GRANT SELECT ON TABLE public.audit_logs TO authenticated;

-- Backend service_role retains full access across all application tables
GRANT ALL ON TABLE public.profiles TO service_role;
GRANT ALL ON TABLE public.categories TO service_role;
GRANT ALL ON TABLE public.campus_locations TO service_role;
GRANT ALL ON TABLE public.reports TO service_role;
GRANT ALL ON TABLE public.report_private_details TO service_role;
GRANT ALL ON TABLE public.report_images TO service_role;
GRANT ALL ON TABLE public.matches TO service_role;
GRANT ALL ON TABLE public.claims TO service_role;
GRANT ALL ON TABLE public.handover_tokens TO service_role;
GRANT ALL ON TABLE public.notifications TO service_role;
GRANT ALL ON TABLE public.watchlists TO service_role;
GRANT ALL ON TABLE public.audit_logs TO service_role;
