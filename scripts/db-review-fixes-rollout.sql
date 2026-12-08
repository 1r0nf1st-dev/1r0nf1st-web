-- One-off rollout for existing Supabase projects.
-- Run in Supabase Dashboard → SQL Editor. Idempotent-safe to re-run.
-- Keep in sync with scripts/db-bootstrap.sql.

-- 1. note-attachments: users may only touch objects under their own folder.
--    Object paths are <area>/<user id>/<parent id>/<file> (notes/, ob-nodes/, sb-thoughts/).
DROP POLICY IF EXISTS "Allow authenticated uploads to note-attachments" ON storage.objects;
DROP POLICY IF EXISTS "Allow authenticated reads from note-attachments" ON storage.objects;
DROP POLICY IF EXISTS "Allow authenticated deletes from note-attachments" ON storage.objects;
CREATE POLICY "Allow authenticated uploads to note-attachments"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'note-attachments' AND (storage.foldername(name))[2] = auth.uid()::text);
CREATE POLICY "Allow authenticated reads from note-attachments"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'note-attachments' AND (storage.foldername(name))[2] = auth.uid()::text);
CREATE POLICY "Allow authenticated deletes from note-attachments"
  ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'note-attachments' AND (storage.foldername(name))[2] = auth.uid()::text);

-- 2. Recipients can read notes (and their attachment rows) shared with them while the share is live.
DROP POLICY IF EXISTS "Recipients can view notes shared with them" ON notes;
CREATE POLICY "Recipients can view notes shared with them" ON notes FOR SELECT USING (
  EXISTS (SELECT 1 FROM shared_notes s WHERE s.note_id = notes.id AND s.shared_with_user_id = auth.uid()
    AND (s.expires_at IS NULL OR s.expires_at > NOW())));
DROP POLICY IF EXISTS "Recipients can view attachments of shared notes" ON attachments;
CREATE POLICY "Recipients can view attachments of shared notes" ON attachments FOR SELECT USING (
  EXISTS (SELECT 1 FROM shared_notes s WHERE s.note_id = attachments.note_id AND s.shared_with_user_id = auth.uid()
    AND (s.expires_at IS NULL OR s.expires_at > NOW())));
