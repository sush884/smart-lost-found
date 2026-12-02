-- ============================================================================
-- SMART LOST & FOUND INTELLIGENCE SYSTEM
-- Non-Destructive RLS, Storage, Trigger & Integrity Verification Script
-- Rollback-safe transaction (BEGIN ... ROLLBACK) for Supabase SQL Editor.
-- Note: All SET LOCAL ROLE / RESET ROLE statements are top-level SQL (never
-- placed inside PL/pgSQL DO blocks) for full PostgreSQL/Supabase compatibility.
-- ============================================================================

BEGIN;

-- Helper: simulate a Supabase PostgREST JWT context inside the current transaction
CREATE OR REPLACE FUNCTION pg_temp.act_as(p_role TEXT, p_uid UUID DEFAULT NULL)
RETURNS VOID AS $$
BEGIN
    PERFORM set_config(
        'request.jwt.claims',
        CASE
            WHEN p_uid IS NOT NULL THEN json_build_object('sub', p_uid::text, 'role', p_role)::text
            ELSE json_build_object('role', p_role)::text
        END,
        true
    );
    PERFORM set_config('request.jwt.claim.role', p_role, true);
    IF p_uid IS NOT NULL THEN
        PERFORM set_config('request.jwt.claim.sub', p_uid::text, true);
    ELSE
        PERFORM set_config('request.jwt.claim.sub', '', true);
    END IF;
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- PHASE 1 (Privileged Setup): Synthetic Users, Trigger Role Check & Policy Audit
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_student_a    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1';
    v_student_b    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2';
    v_mod_active   UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb1';
    v_mod_inactive UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2';
    v_admin_active UUID := 'cccccccc-cccc-cccc-cccc-ccccccccccc1';
    v_role_check   TEXT;
    v_count        INT;
BEGIN
    -- Ensure no legacy permissive policies remain for 'item-images' on storage.objects
    SELECT COUNT(*) INTO v_count
    FROM pg_policies
    WHERE schemaname = 'storage'
      AND tablename = 'objects'
      AND policyname IN (
          'Authenticated users can upload item images',
          'Authenticated users can view item images',
          'Users can update or delete their uploaded images'
      );
    IF v_count <> 0 THEN
        RAISE EXCEPTION 'SETUP CHECK FAILED: Legacy permissive storage.objects policies still exist!';
    END IF;

    -- Insert synthetic auth.users (Student A attempts role='admin' injection in metadata)
    INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at)
    VALUES
        (v_student_a, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'verify_student_a@campus.edu', '{"display_name":"Student A","role":"admin","department":"CSE"}'::jsonb, now(), now()),
        (v_student_b, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'verify_student_b@campus.edu', '{"display_name":"Student B"}'::jsonb, now(), now()),
        (v_mod_active, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'verify_mod_active@campus.edu', '{"display_name":"Active Mod"}'::jsonb, now(), now()),
        (v_mod_inactive, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'verify_mod_inactive@campus.edu', '{"display_name":"Inactive Mod"}'::jsonb, now(), now()),
        (v_admin_active, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'verify_admin@campus.edu', '{"display_name":"Active Admin"}'::jsonb, now(), now());

    -- TEST 1: Signup trigger forced role='student' despite {"role":"admin"} metadata
    SELECT role INTO v_role_check FROM public.profiles WHERE id = v_student_a;
    IF v_role_check <> 'student' THEN
        RAISE EXCEPTION 'TEST 1 FAILED: handle_new_user allowed metadata role=% instead of student', v_role_check;
    END IF;

    -- Grant legitimate staff/admin roles in privileged context
    UPDATE public.profiles SET role = 'moderator', is_active = TRUE  WHERE id = v_mod_active;
    UPDATE public.profiles SET role = 'moderator', is_active = FALSE WHERE id = v_mod_inactive;
    UPDATE public.profiles SET role = 'admin',     is_active = TRUE  WHERE id = v_admin_active;
END $$;

-- ----------------------------------------------------------------------------
-- PHASE 2 (Authenticated Role): Schema, Profile, Report & Private Details Tests
-- ----------------------------------------------------------------------------
SET LOCAL ROLE authenticated;

DO $$
DECLARE
    v_student_a    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1';
    v_student_b    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2';
    v_mod_active   UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb1';
    v_mod_inactive UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2';
    v_admin_active UUID := 'cccccccc-cccc-cccc-cccc-ccccccccccc1';

    v_lost_rep     UUID := '10000000-0000-0000-0000-000000000001';
    v_found_rep    UUID := '10000000-0000-0000-0000-000000000002';
    v_rejected_rep UUID := '10000000-0000-0000-0000-000000000003';

    v_count        INT;
    v_ts_before    TIMESTAMPTZ;
    v_ts_after     TIMESTAMPTZ;
    v_denied       BOOLEAN;
BEGIN
    PERFORM pg_temp.act_as('authenticated', v_student_a);

    -- TEST 2a (DENIED): Untrusted role cannot create objects in public schema
    v_denied := FALSE;
    BEGIN
        CREATE TABLE public.untrusted_shadow_table (x INT);
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 2a FAILED: authenticated created table in schema public!'; END IF;

    -- TEST 2b (DENIED): Authenticated user cannot call internal SECURITY DEFINER helper
    v_denied := FALSE;
    BEGIN
        PERFORM public.is_privileged_context();
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 2b FAILED: authenticated invoked is_privileged_context()!'; END IF;

    -- TEST 3a (PERMITTED): Student A updates own display_name & updated_at advances
    SELECT updated_at INTO v_ts_before FROM public.profiles WHERE id = v_student_a;
    PERFORM pg_sleep(0.02);
    UPDATE public.profiles SET display_name = 'Student A Updated' WHERE id = v_student_a;
    SELECT updated_at INTO v_ts_after FROM public.profiles WHERE id = v_student_a;
    IF v_ts_after <= v_ts_before THEN
        RAISE EXCEPTION 'TEST 3a FAILED: updated_at trigger did not advance on profiles update';
    END IF;

    -- TEST 3b (DENIED): Student A self-promotion to admin or is_active tampering
    v_denied := FALSE;
    BEGIN
        UPDATE public.profiles SET role = 'admin' WHERE id = v_student_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 3b FAILED: Student A changed own role to admin!'; END IF;

    v_denied := FALSE;
    BEGIN
        UPDATE public.profiles SET is_active = FALSE WHERE id = v_student_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 3b2 FAILED: Student A modified own is_active!'; END IF;

    -- TEST 3c (DENIED): Student A cannot view Student B profile / campus_email
    SELECT COUNT(*) INTO v_count FROM public.profiles WHERE id = v_student_b;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 3c FAILED: Student A viewed Student B profile (% rows)', v_count; END IF;

    -- TEST 3d (PERMITTED): Active admin promotes Student B and reverts
    PERFORM pg_temp.act_as('authenticated', v_admin_active);
    UPDATE public.profiles SET role = 'moderator' WHERE id = v_student_b;
    UPDATE public.profiles SET role = 'student' WHERE id = v_student_b;

    -- TEST 4: Reports Nullable/Free-Text, Sensitive-Column Guard & private_notes Isolation
    PERFORM pg_temp.act_as('authenticated', v_student_a);

    INSERT INTO public.reports (id, owner_id, report_type, title, description_public, category_id, location_id, category_name, location_name, event_at)
    VALUES (v_lost_rep, v_student_a, 'lost', 'Blue Hydro Flask', 'Scratched matte bottle', NULL, NULL, 'Custom Bottle', 'North Lawn Bench', now());

    INSERT INTO public.report_private_details (report_id, private_notes)
    VALUES (v_lost_rep, 'Secret engraving ABC-991 underneath');

    -- Permitted owner edit
    UPDATE public.reports SET description_public = 'Scratched blue matte bottle' WHERE id = v_lost_rep;

    -- Denied owner tampering (report_type, owner_id, held_by, recovered status)
    v_denied := FALSE;
    BEGIN UPDATE public.reports SET report_type = 'found' WHERE id = v_lost_rep;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 4a FAILED: Owner changed report_type!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.reports SET owner_id = v_student_b WHERE id = v_lost_rep;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 4b FAILED: Owner reassigned owner_id!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.reports SET held_by = 'Fake Desk' WHERE id = v_lost_rep;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 4c FAILED: Owner modified held_by!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.reports SET status = 'recovered' WHERE id = v_lost_rep;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 4d FAILED: Owner marked own report recovered!'; END IF;

    -- Student B inserts found report & spam report
    PERFORM pg_temp.act_as('authenticated', v_student_b);
    INSERT INTO public.reports (id, owner_id, report_type, title, description_public, category_name, location_name, event_at)
    VALUES (v_found_rep, v_student_b, 'found', 'Found Blue Bottle', 'Found near lawn bench', 'Custom Bottle', 'North Lawn', now());

    INSERT INTO public.reports (id, owner_id, report_type, title, description_public, event_at)
    VALUES (v_rejected_rep, v_student_b, 'found', 'Spam Listing', 'Invalid spam submission', now());

    -- Student B closes open listing (PERMITTED), then tries reopening (DENIED)
    UPDATE public.reports SET status = 'closed' WHERE id = v_rejected_rep;
    v_denied := FALSE;
    BEGIN UPDATE public.reports SET status = 'open' WHERE id = v_rejected_rep;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 4e FAILED: Owner reopened closed report!'; END IF;

    -- Active moderator sets rejected & custody fields (PERMITTED)
    PERFORM pg_temp.act_as('authenticated', v_mod_active);
    UPDATE public.reports SET status = 'rejected', held_by = 'Custody Audit Reject' WHERE id = v_rejected_rep;
    UPDATE public.reports SET held_by = 'North Gate Desk' WHERE id = v_found_rep;

    -- private_notes checks: Owner & Active Mod PERMITTED; Student B & Inactive Mod DENIED
    PERFORM pg_temp.act_as('authenticated', v_student_a);
    SELECT COUNT(*) INTO v_count FROM public.report_private_details WHERE report_id = v_lost_rep;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 4f FAILED: Owner could not view own private_notes'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_student_b);
    SELECT COUNT(*) INTO v_count FROM public.report_private_details WHERE report_id = v_lost_rep;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 4g FAILED: Student B read Student A private_notes!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_inactive);
    IF public.is_staff_or_admin() THEN RAISE EXCEPTION 'TEST 4h FAILED: Inactive mod passed is_staff_or_admin()!'; END IF;
    SELECT COUNT(*) INTO v_count FROM public.report_private_details WHERE report_id = v_lost_rep;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 4i FAILED: Inactive mod read private_notes!'; END IF;

    -- Inactive moderator cannot view other profiles or alter another user report
    SELECT COUNT(*) INTO v_count FROM public.profiles WHERE id = v_student_a;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 4j1 FAILED: Inactive mod viewed Student A profile!'; END IF;

    UPDATE public.reports SET held_by = 'Inactive Mod Override' WHERE id = v_lost_rep;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 4j2 FAILED: Inactive mod updated Student A report!'; END IF;
END $$;

-- ----------------------------------------------------------------------------
-- PHASE 3 (Privileged Setup): Match Seed, Notifications & Audit Log Seed
-- ----------------------------------------------------------------------------
RESET ROLE;

DO $$
DECLARE
    v_student_a UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1';
    v_student_b UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2';
    v_lost_rep  UUID := '10000000-0000-0000-0000-000000000001';
    v_found_rep UUID := '10000000-0000-0000-0000-000000000002';
    v_match_id  UUID := '20000000-0000-0000-0000-000000000001';
    v_notif_a   UUID := '50000000-0000-0000-0000-000000000001';
    v_notif_b   UUID := '50000000-0000-0000-0000-000000000002';
    v_audit_id  UUID := '60000000-0000-0000-0000-000000000001';
    v_denied    BOOLEAN;
BEGIN
    -- TEST 5a (DENIED): Self-match rejected by CHECK constraint
    v_denied := FALSE;
    BEGIN
        INSERT INTO public.matches (lost_report_id, found_report_id, final_score)
        VALUES (v_lost_rep, v_lost_rep, 99.0);
    EXCEPTION WHEN check_violation THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 5a FAILED: matches allowed identical lost/found report IDs!'; END IF;

    INSERT INTO public.matches (id, lost_report_id, found_report_id, final_score, explanation)
    VALUES (v_match_id, v_lost_rep, v_found_rep, 88.50, '["Same custom category"]'::jsonb);

    -- Seed notifications & immutable audit log via privileged context
    INSERT INTO public.notifications (id, user_id, type, title, body_public, related_report_id, is_read)
    VALUES
        (v_notif_a, v_student_a, 'MATCH_ALERT', 'Potential Match Found', 'Check Central Library listing', v_lost_rep, FALSE),
        (v_notif_b, v_student_b, 'SYSTEM', 'Welcome', 'Account active', NULL, FALSE);

    INSERT INTO public.audit_logs (id, actor_id, action, entity_type, entity_id, metadata_safe)
    VALUES (v_audit_id, v_student_a, 'REPORT_CREATED', 'reports', v_lost_rep, '{"source":"verify_script"}'::jsonb);
END $$;

-- ----------------------------------------------------------------------------
-- PHASE 3b (Anon Role): Least-Privilege & Public Active-Taxonomy Check
-- ----------------------------------------------------------------------------
SET LOCAL ROLE anon;

DO $$
DECLARE
    v_count  INT;
    v_denied BOOLEAN;
BEGIN
    PERFORM pg_temp.act_as('anon', NULL);

    -- PERMITTED: anon reads active categories & campus_locations without invoking is_active_admin()
    SELECT COUNT(*) INTO v_count FROM public.categories;
    SELECT COUNT(*) INTO v_count FROM public.campus_locations;

    -- DENIED: anon cannot read private/protected tables
    v_denied := FALSE;
    BEGIN
        PERFORM COUNT(*) FROM public.reports;
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST ANON-1 FAILED: anon accessed public.reports!'; END IF;

    v_denied := FALSE;
    BEGIN
        PERFORM COUNT(*) FROM public.profiles;
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST ANON-2 FAILED: anon accessed public.profiles!'; END IF;

    v_denied := FALSE;
    BEGIN
        PERFORM COUNT(*) FROM public.notifications;
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST ANON-3 FAILED: anon accessed public.notifications!'; END IF;
END $$;

RESET ROLE;

-- ----------------------------------------------------------------------------
-- PHASE 3c (Genuine service_role Execution): Protected Notification Update Test
-- ----------------------------------------------------------------------------
SET LOCAL ROLE service_role;

DO $$
DECLARE
    v_notif_a UUID := '50000000-0000-0000-0000-000000000001';
    v_title   TEXT;
BEGIN
    PERFORM pg_temp.act_as('service_role', NULL);

    UPDATE public.notifications
    SET title = 'Potential Match Found (Verified)'
    WHERE id = v_notif_a;

    SELECT title INTO v_title FROM public.notifications WHERE id = v_notif_a;
    IF v_title <> 'Potential Match Found (Verified)' THEN
        RAISE EXCEPTION 'TEST SERVICE-ROLE FAILED: service_role could not update notification title!';
    END IF;
END $$;

RESET ROLE;
SELECT set_config('request.jwt.claims', '', true),
       set_config('request.jwt.claim.role', '', true),
       set_config('request.jwt.claim.sub', '', true);

-- ----------------------------------------------------------------------------
-- PHASE 4 (Authenticated Role): Matches, Claims, Image Metadata & Storage Tests
-- ----------------------------------------------------------------------------
SET LOCAL ROLE authenticated;

DO $$
DECLARE
    v_student_a    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1';
    v_student_b    UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2';
    v_mod_active   UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb1';
    v_mod_inactive UUID := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2';
    v_admin_active UUID := 'cccccccc-cccc-cccc-cccc-ccccccccccc1';

    v_lost_rep     UUID := '10000000-0000-0000-0000-000000000001';
    v_found_rep    UUID := '10000000-0000-0000-0000-000000000002';
    v_rejected_rep UUID := '10000000-0000-0000-0000-000000000003';
    v_match_id     UUID := '20000000-0000-0000-0000-000000000001';
    v_claim_id     UUID := '30000000-0000-0000-0000-000000000001';
    v_notif_a      UUID := '50000000-0000-0000-0000-000000000001';
    v_notif_b      UUID := '50000000-0000-0000-0000-000000000002';

    v_path_a       TEXT;
    v_path_b       TEXT;
    v_count        INT;
    v_denied       BOOLEAN;
BEGIN
    v_path_a := v_student_a::text || '/' || v_lost_rep::text || '/photo.jpg';
    v_path_b := v_student_b::text || '/' || v_found_rep::text || '/found_photo.jpg';

    -- TEST 5b-e: Matches read vs modification restrictions
    PERFORM pg_temp.act_as('authenticated', v_student_a);
    SELECT COUNT(*) INTO v_count FROM public.matches WHERE id = v_match_id;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 5b FAILED: Report owner could not view own match'; END IF;

    UPDATE public.matches SET final_score = 100.00 WHERE id = v_match_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 5c FAILED: Report owner modified match final_score!'; END IF;

    UPDATE public.matches SET status = 'dismissed' WHERE id = v_match_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 5d FAILED: Report owner modified match status!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_active);
    UPDATE public.matches SET status = 'reviewed' WHERE id = v_match_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 5e FAILED: Active moderator could not update match'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_inactive);
    UPDATE public.matches SET status = 'dismissed' WHERE id = v_match_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 5f FAILED: Inactive moderator updated match!'; END IF;

    -- TEST 6: Claims Self-Approval, Column-Level Guard & Inactive Moderator Denial
    PERFORM pg_temp.act_as('authenticated', v_student_b);
    v_denied := FALSE;
    BEGIN
        INSERT INTO public.claims (found_report_id, claimant_id, private_answers)
        VALUES (v_found_rep, v_student_b, '{"clue":"fake"}'::jsonb);
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 6a FAILED: Owner claimed own found report!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_student_a);
    INSERT INTO public.claims (id, found_report_id, match_id, claimant_id, private_answers)
    VALUES (v_claim_id, v_found_rep, v_match_id, v_student_a, '{"identifyingMarks":"ABC-991"}'::jsonb);

    UPDATE public.claims
    SET private_answers = '{"identifyingMarks":"ABC-991 under base"}'::jsonb
    WHERE id = v_claim_id;

    v_denied := FALSE;
    BEGIN UPDATE public.claims SET status = 'approved' WHERE id = v_claim_id;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 6b FAILED: Claimant approved own claim!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.claims SET decision_reason = 'Self forged' WHERE id = v_claim_id;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 6c FAILED: Claimant modified decision_reason!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.claims SET found_report_id = v_lost_rep WHERE id = v_claim_id;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 6d FAILED: Claimant modified found_report_id!'; END IF;

    -- Inactive moderator cannot view or approve claim
    PERFORM pg_temp.act_as('authenticated', v_mod_inactive);
    SELECT COUNT(*) INTO v_count FROM public.claims WHERE id = v_claim_id;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 6e1 FAILED: Inactive moderator viewed pending claim!'; END IF;

    UPDATE public.claims SET status = 'approved', moderator_id = v_mod_inactive WHERE id = v_claim_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 6e2 FAILED: Inactive moderator approved claim!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_active);
    UPDATE public.claims
    SET status = 'approved', moderator_id = v_mod_active, decision_reason = 'Verified at custody desk'
    WHERE id = v_claim_id;

    -- TEST 7: report_images Metadata Validation
    PERFORM pg_temp.act_as('authenticated', v_student_a);
    INSERT INTO public.report_images (report_id, storage_path, mime_type, file_size_bytes, is_primary)
    VALUES (v_lost_rep, v_path_a, 'image/jpeg', 102400, TRUE);

    v_denied := FALSE;
    BEGIN
        INSERT INTO public.report_images (report_id, storage_path, mime_type, file_size_bytes)
        VALUES (v_lost_rep, v_student_b::text || '/' || v_lost_rep::text || '/spoof.jpg', 'image/jpeg', 1024);
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 7a FAILED: Accepted storage_path with spoofed UID!'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO public.report_images (report_id, storage_path, mime_type, file_size_bytes)
        VALUES (v_lost_rep, v_student_a::text || '/' || v_found_rep::text || '/wrong_rep.jpg', 'image/jpeg', 1024);
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 7b FAILED: Accepted storage_path with wrong report_id!'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO public.report_images (report_id, storage_path, mime_type, file_size_bytes)
        VALUES (v_lost_rep, v_student_a::text || '/../etc/passwd.jpg', 'image/jpeg', 1024);
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 7c FAILED: Accepted path traversal in storage_path!'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO public.report_images (report_id, storage_path, mime_type, file_size_bytes)
        VALUES (v_lost_rep, v_student_a::text || '/' || v_lost_rep::text || '/bad.svg', 'image/svg+xml', 1024);
    EXCEPTION WHEN check_violation THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 7d FAILED: Accepted disallowed MIME type!'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO public.report_images (report_id, storage_path, mime_type, file_size_bytes)
        VALUES (v_lost_rep, v_student_a::text || '/' || v_lost_rep::text || '/huge.jpg', 'image/jpeg', 6000000);
    EXCEPTION WHEN check_violation THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 7e FAILED: Accepted file > 5 MB!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_active);
    INSERT INTO public.report_images (report_id, storage_path, mime_type, file_size_bytes)
    VALUES (v_rejected_rep, v_student_b::text || '/' || v_rejected_rep::text || '/spam.png', 'image/png', 2048);

    PERFORM pg_temp.act_as('authenticated', v_student_a);
    SELECT COUNT(*) INTO v_count FROM public.report_images WHERE report_id = v_rejected_rep;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 7f FAILED: Student A viewed rejected report image metadata!'; END IF;

    -- TEST 8: storage.objects Upload, Read & Delete Authorization ('item-images')
    PERFORM pg_temp.act_as('authenticated', v_student_a);

    -- 8a PERMITTED: Student A uploads valid <student_a>/<lost_rep>/photo.jpg
    INSERT INTO storage.objects (bucket_id, name, metadata)
    VALUES ('item-images', v_path_a, '{"mimetype":"image/jpeg","size":102400}'::jsonb);

    -- 8b DENIED: Unauthorized storage paths (wrong UID, wrong report owner, missing segment, traversal)
    v_denied := FALSE;
    BEGIN
        INSERT INTO storage.objects (bucket_id, name) VALUES ('item-images', v_student_b::text || '/' || v_lost_rep::text || '/spoof.jpg');
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 8b1 FAILED: storage.objects allowed upload to another UID folder!'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO storage.objects (bucket_id, name) VALUES ('item-images', v_student_a::text || '/' || v_found_rep::text || '/hijack.jpg');
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 8b2 FAILED: storage.objects allowed upload referencing another user report!'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO storage.objects (bucket_id, name) VALUES ('item-images', v_student_a::text || '/flat_file.jpg');
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 8b3 FAILED: storage.objects allowed upload without <report_id> segment!'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO storage.objects (bucket_id, name) VALUES ('item-images', v_student_a::text || '/../evil.jpg');
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 8b4 FAILED: storage.objects allowed path traversal!'; END IF;

    -- Student B uploads valid image to own found report
    PERFORM pg_temp.act_as('authenticated', v_student_b);
    INSERT INTO storage.objects (bucket_id, name, metadata)
    VALUES ('item-images', v_path_b, '{"mimetype":"image/jpeg","size":51200}'::jsonb);

    -- 8c DENIED: Student A cannot view Student B private storage object
    PERFORM pg_temp.act_as('authenticated', v_student_a);
    SELECT COUNT(*) INTO v_count FROM storage.objects WHERE bucket_id = 'item-images' AND name = v_path_b;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 8c1 FAILED: Student A viewed Student B private storage object!'; END IF;

    SELECT COUNT(*) INTO v_count FROM storage.objects WHERE bucket_id = 'item-images' AND name = v_path_a;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 8c2 FAILED: Student A could not view own private storage object'; END IF;

    -- 8d Staff checks: Inactive Moderator DENIED read/delete; Active Moderator PERMITTED read
    PERFORM pg_temp.act_as('authenticated', v_mod_inactive);
    SELECT COUNT(*) INTO v_count FROM storage.objects WHERE bucket_id = 'item-images' AND name IN (v_path_a, v_path_b);
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 8d1 FAILED: Inactive moderator viewed private storage objects!'; END IF;

    DELETE FROM storage.objects WHERE bucket_id = 'item-images' AND name = v_path_a;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 8d2 FAILED: Inactive moderator deleted storage object!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_active);
    SELECT COUNT(*) INTO v_count FROM storage.objects WHERE bucket_id = 'item-images' AND name IN (v_path_a, v_path_b);
    IF v_count <> 2 THEN RAISE EXCEPTION 'TEST 8d3 FAILED: Active moderator could not view storage objects (saw %)', v_count; END IF;

    -- 8e DELETE checks: Student B CANNOT delete Student A's object; Student A CAN delete own object
    PERFORM pg_temp.act_as('authenticated', v_student_b);
    DELETE FROM storage.objects WHERE bucket_id = 'item-images' AND name = v_path_a;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 8e1 FAILED: Student B deleted Student A private storage object!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_student_a);
    DELETE FROM storage.objects WHERE bucket_id = 'item-images' AND name = v_path_a;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 8e2 FAILED: Student A could not delete own storage object'; END IF;

    -- TEST 9: Notifications Column-Level & Cross-User Protection
    PERFORM pg_temp.act_as('authenticated', v_student_a);

    -- 9a PERMITTED: Student A sees own notification only & toggles is_read = TRUE
    SELECT COUNT(*) INTO v_count FROM public.notifications WHERE id = v_notif_a;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 9a1 FAILED: Student A could not view own notification'; END IF;

    SELECT COUNT(*) INTO v_count FROM public.notifications WHERE id = v_notif_b;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 9a2 FAILED: Student A viewed Student B notification!'; END IF;

    UPDATE public.notifications SET is_read = TRUE WHERE id = v_notif_a;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 9a3 FAILED: Student A could not update is_read on own notification'; END IF;

    -- 9b DENIED: Student A cannot modify title, body_public, type, user_id, or related IDs
    v_denied := FALSE;
    BEGIN UPDATE public.notifications SET title = 'Forged Title' WHERE id = v_notif_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9b1 FAILED: User modified notification title!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.notifications SET body_public = 'Forged Body' WHERE id = v_notif_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9b2 FAILED: User modified notification body_public!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.notifications SET type = 'ADMIN_OVERRIDE' WHERE id = v_notif_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9b3 FAILED: User modified notification type!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.notifications SET user_id = v_student_b WHERE id = v_notif_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9b4 FAILED: User modified notification user_id!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.notifications SET related_report_id = v_found_rep WHERE id = v_notif_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9b5 FAILED: User modified notification related_report_id!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.notifications SET related_claim_id = v_claim_id WHERE id = v_notif_a;
    EXCEPTION WHEN OTHERS THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9b6 FAILED: User modified notification related_claim_id!'; END IF;

    -- 9c DENIED: Student A cannot INSERT or DELETE notifications; Student B cannot mark Student A notification read
    v_denied := FALSE;
    BEGIN
        INSERT INTO public.notifications (user_id, type, title, body_public)
        VALUES (v_student_b, 'SPOOF', 'Fake', 'Fake body');
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9c1 FAILED: Authenticated user inserted notification!'; END IF;

    v_denied := FALSE;
    BEGIN DELETE FROM public.notifications WHERE id = v_notif_a;
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 9c2 FAILED: Authenticated user deleted notification!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_student_b);
    UPDATE public.notifications SET is_read = TRUE WHERE id = v_notif_a;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 9c3 FAILED: Student B toggled Student A notification is_read!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_inactive);
    SELECT COUNT(*) INTO v_count FROM public.notifications WHERE id = v_notif_a;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 9d1 FAILED: Inactive moderator read Student A notification!'; END IF;

    UPDATE public.notifications SET is_read = TRUE WHERE id = v_notif_a;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 9d2 FAILED: Inactive moderator updated Student A notification!'; END IF;

    -- TEST 10: Audit Logs & Least-Privilege Table Grants
    PERFORM pg_temp.act_as('authenticated', v_student_a);
    SELECT COUNT(*) INTO v_count FROM public.audit_logs;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 10a1 FAILED: Student saw audit_logs!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_mod_active);
    SELECT COUNT(*) INTO v_count FROM public.audit_logs;
    IF v_count <> 0 THEN RAISE EXCEPTION 'TEST 10a2 FAILED: Non-admin moderator saw audit_logs!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_admin_active);
    SELECT COUNT(*) INTO v_count FROM public.audit_logs;
    IF v_count <> 1 THEN RAISE EXCEPTION 'TEST 10a3 FAILED: Active admin could not view audit_logs'; END IF;

    v_denied := FALSE;
    BEGIN
        INSERT INTO public.audit_logs (actor_id, action, entity_type) VALUES (v_admin_active, 'FAKE', 'reports');
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 10b1 FAILED: Admin inserted directly into audit_logs!'; END IF;

    v_denied := FALSE;
    BEGIN DELETE FROM public.audit_logs;
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 10b2 FAILED: Admin deleted audit_logs!'; END IF;

    PERFORM pg_temp.act_as('authenticated', v_student_a);
    v_denied := FALSE;
    BEGIN DELETE FROM public.reports WHERE id = v_lost_rep;
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 10c1 FAILED: User deleted report row instead of closing!'; END IF;

    v_denied := FALSE;
    BEGIN UPDATE public.profiles SET campus_email = 'hijack@campus.edu' WHERE id = v_student_a;
    EXCEPTION WHEN insufficient_privilege THEN v_denied := TRUE; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'TEST 10c2 FAILED: User updated campus_email!'; END IF;

    RAISE NOTICE 'ALL VERIFICATION CHECKS (TABLES, TRIGGERS, GRANTS, NOTIFICATIONS & STORAGE) PASSED SUCCESSFULLY!';
END $$;

RESET ROLE;
ROLLBACK;
