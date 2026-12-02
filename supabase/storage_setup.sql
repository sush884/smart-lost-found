-- ============================================================================
-- SUPABASE STORAGE CONFIGURATION (HARDENED)
-- Private bucket for item photos and confidential evidence
-- Execute AFTER 20261116000001_initial_schema.sql (uses public.is_staff_or_admin)
-- ============================================================================

-- 1. Create or enforce private bucket configuration for 'item-images'
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
    'item-images',
    'item-images',
    FALSE, -- Private bucket! Never allow unauthenticated public object URLs
    5242880, -- 5 MB max file size
    ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/jpg']
)
ON CONFLICT (id) DO UPDATE SET
    public = FALSE,
    file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/jpg'];

-- 2. Inspect existing storage.objects policies and drop ONLY policies targeting
--    the 'item-images' bucket (leaving unrelated Supabase system/bucket policies intact).
DO $$
DECLARE
    pol RECORD;
BEGIN
    FOR pol IN
        SELECT policyname
        FROM pg_policies
        WHERE schemaname = 'storage'
          AND tablename = 'objects'
          AND (
              policyname IN (
                  'Authenticated users can upload item images',
                  'Authenticated users can view item images',
                  'Users can update or delete their uploaded images',
                  'Owners can upload item images to own folder',
                  'Owners and active staff can view private item images',
                  'Owners and active staff can delete item images'
              )
              OR COALESCE(qual, '') ILIKE '%item-images%'
              OR COALESCE(with_check, '') ILIKE '%item-images%'
          )
    LOOP
        EXECUTE pg_catalog.format('DROP POLICY IF EXISTS %I ON storage.objects', pol.policyname);
    END LOOP;
END $$;

-- 3. Strict Storage RLS Policies for bucket 'item-images'
-- Required path format: <user_id>/<report_id>/<filename>
-- (e.g. 11111111-1111-1111-1111-111111111111/22222222-2222-2222-2222-222222222222/photo.jpg)

CREATE POLICY "Owners can upload item images to own folder"
    ON storage.objects FOR INSERT
    TO authenticated
    WITH CHECK (
        bucket_id = 'item-images'
        AND name NOT LIKE '%..%'
        AND name ~ '^[0-9a-fA-F-]{36}/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$'
        AND (
            (
                split_part(name, '/', 1) = auth.uid()::text
                AND EXISTS (
                    SELECT 1 FROM public.reports r
                    WHERE r.id::text = split_part(name, '/', 2)
                      AND r.owner_id = auth.uid()
                )
            )
            OR (
                public.is_staff_or_admin()
                AND EXISTS (
                    SELECT 1 FROM public.reports r
                    WHERE r.id::text = split_part(name, '/', 2)
                      AND (
                          r.owner_id::text = split_part(name, '/', 1)
                          OR split_part(name, '/', 1) = auth.uid()::text
                      )
                )
            )
        )
    );

-- Prevent arbitrary object browsing by students: only the file's owner UID folder
-- or active staff/admins can read directly via Supabase Storage.
-- General report thumbnails must be served via backend-minted short-lived signed URLs.
CREATE POLICY "Owners and active staff can view private item images"
    ON storage.objects FOR SELECT
    TO authenticated
    USING (
        bucket_id = 'item-images'
        AND (
            split_part(name, '/', 1) = auth.uid()::text
            OR public.is_staff_or_admin()
        )
    );

-- Delete restricted strictly to the object's owner UID folder or active staff
CREATE POLICY "Owners and active staff can delete item images"
    ON storage.objects FOR DELETE
    TO authenticated
    USING (
        bucket_id = 'item-images'
        AND (
            split_part(name, '/', 1) = auth.uid()::text
            OR public.is_staff_or_admin()
        )
    );
