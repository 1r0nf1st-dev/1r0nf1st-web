-- Canonical schema for this app (single source of truth).
-- Usage: psql $DATABASE_URL -f scripts/db-bootstrap.sql
-- Purpose: Fresh DB with correct schema and RLS in one run.
-- Prerequisite: Run scripts/db-reset.sql first when re-instantiating, or use on a new database.
--              Requires Supabase auth.users. From repo root: pnpm db:reset-bootstrap
-- Note: Do not maintain parallel migration files — extend this script and keep db-reset.sql in sync.

-- pgvector: keep extension out of public (Supabase linter). Supabase often pre-installs vector in public — move if needed.
-- Existing DBs: scripts/db-supabase-linter-rollout.sql
CREATE SCHEMA IF NOT EXISTS extensions;
GRANT USAGE ON SCHEMA extensions TO postgres, anon, authenticated, service_role;
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_extension e
    JOIN pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'vector' AND n.nspname = 'public'
  ) THEN
    ALTER EXTENSION vector SET SCHEMA extensions;
  ELSIF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'vector') THEN
    CREATE EXTENSION vector WITH SCHEMA extensions;
  END IF;
END $$;

-- PostgREST schema cache: use only public (sb_* tables live here; second_brain schema is dropped by reset)
ALTER ROLE authenticator SET pgrst.db_schemas = 'public';

-- Helper function for updated_at
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$;

-- Goals
CREATE TABLE IF NOT EXISTS goals (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title VARCHAR(255) NOT NULL,
  description TEXT,
  target_date DATE,
  progress_percentage INTEGER DEFAULT 0 CHECK (progress_percentage >= 0 AND progress_percentage <= 100),
  status VARCHAR(20) DEFAULT 'active' CHECK (status IN ('active', 'completed', 'paused', 'cancelled')),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_goals_user_id ON goals(user_id);
CREATE INDEX IF NOT EXISTS idx_goals_status ON goals(status);
CREATE INDEX IF NOT EXISTS idx_goals_target_date ON goals(target_date);

CREATE TABLE IF NOT EXISTS goal_milestones (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  goal_id UUID NOT NULL REFERENCES goals(id) ON DELETE CASCADE,
  title VARCHAR(255) NOT NULL,
  description TEXT,
  completed BOOLEAN DEFAULT FALSE,
  completed_at TIMESTAMP WITH TIME ZONE,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_goal_milestones_goal_id ON goal_milestones(goal_id);

CREATE TRIGGER update_goals_updated_at BEFORE UPDATE ON goals FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
CREATE TRIGGER update_goal_milestones_updated_at BEFORE UPDATE ON goal_milestones FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- Notes tables
CREATE TABLE IF NOT EXISTS notebooks (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  name VARCHAR(255) NOT NULL,
  parent_id UUID REFERENCES notebooks(id) ON DELETE CASCADE,
  color VARCHAR(50),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS tags (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  name VARCHAR(255) NOT NULL,
  color VARCHAR(50),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  UNIQUE(user_id, name)
);

CREATE TABLE IF NOT EXISTS notes (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title TEXT NOT NULL DEFAULT '',
  content JSONB NOT NULL DEFAULT '{}',
  content_text TEXT,
  notebook_id UUID REFERENCES notebooks(id) ON DELETE SET NULL,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  deleted_at TIMESTAMP WITH TIME ZONE,
  is_pinned BOOLEAN NOT NULL DEFAULT FALSE,
  is_archived BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS note_tags (
  note_id UUID NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  tag_id UUID NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
  PRIMARY KEY (note_id, tag_id)
);

CREATE TABLE IF NOT EXISTS attachments (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  note_id UUID NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  file_name TEXT NOT NULL,
  file_path TEXT NOT NULL,
  file_type VARCHAR(50) NOT NULL,
  file_size BIGINT NOT NULL,
  mime_type VARCHAR(255),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS note_versions (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  note_id UUID NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  content JSONB NOT NULL,
  content_text TEXT,
  version_number INTEGER NOT NULL,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_notebooks_user_id ON notebooks(user_id);
CREATE INDEX IF NOT EXISTS idx_notebooks_parent_id ON notebooks(parent_id);
CREATE INDEX IF NOT EXISTS idx_tags_user_id ON tags(user_id);
CREATE INDEX IF NOT EXISTS idx_notes_user_id ON notes(user_id);
CREATE INDEX IF NOT EXISTS idx_notes_notebook_id ON notes(notebook_id);
CREATE INDEX IF NOT EXISTS idx_notes_created_at ON notes(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_notes_updated_at ON notes(updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_notes_deleted_at ON notes(deleted_at) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_notes_is_pinned ON notes(is_pinned) WHERE is_pinned = TRUE;
CREATE INDEX IF NOT EXISTS idx_notes_is_archived ON notes(is_archived) WHERE is_archived = FALSE;
CREATE INDEX IF NOT EXISTS idx_notes_user_notebook ON notes(user_id, notebook_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_note_tags_note_id ON note_tags(note_id);
CREATE INDEX IF NOT EXISTS idx_note_tags_tag_id ON note_tags(tag_id);
CREATE INDEX IF NOT EXISTS idx_attachments_note_id ON attachments(note_id);
CREATE INDEX IF NOT EXISTS idx_note_versions_note_id ON note_versions(note_id);
CREATE INDEX IF NOT EXISTS idx_note_versions_version_number ON note_versions(note_id, version_number DESC);
CREATE INDEX IF NOT EXISTS idx_notes_content_text_search ON notes USING gin(to_tsvector('english', COALESCE(content_text, '')));

-- Triggers for notes
CREATE OR REPLACE FUNCTION extract_text_from_content(content JSONB)
RETURNS TEXT AS $$
DECLARE result TEXT := ''; elem JSONB; text_elem JSONB; text_content TEXT;
BEGIN
  IF content ? 'content' AND jsonb_typeof(content->'content') = 'array' THEN
    FOR elem IN SELECT * FROM jsonb_array_elements(content->'content') LOOP
      IF elem->>'type' IN ('paragraph', 'heading', 'bulletList', 'orderedList') THEN
        IF elem ? 'content' AND jsonb_typeof(elem->'content') = 'array' THEN
          FOR text_elem IN SELECT * FROM jsonb_array_elements(elem->'content') LOOP
            IF text_elem->>'type' = 'text' AND text_elem ? 'text' THEN
              text_content := text_elem->>'text';
              IF text_content IS NOT NULL AND text_content != '' THEN result := result || ' ' || text_content; END IF;
            END IF;
          END LOOP;
        END IF;
      ELSIF elem->>'type' = 'text' AND elem ? 'text' THEN
        text_content := elem->>'text';
        IF text_content IS NOT NULL AND text_content != '' THEN result := result || ' ' || text_content; END IF;
      END IF;
    END LOOP;
  END IF;
  RETURN TRIM(result);
END;
$$;

CREATE OR REPLACE FUNCTION update_note_content_text()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN NEW.content_text = extract_text_from_content(NEW.content); RETURN NEW; END;
$$;

CREATE TRIGGER update_notebooks_updated_at BEFORE UPDATE ON notebooks FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
CREATE TRIGGER update_notes_updated_at BEFORE UPDATE ON notes FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
CREATE TRIGGER update_note_content_text_trigger BEFORE INSERT OR UPDATE ON notes FOR EACH ROW EXECUTE FUNCTION update_note_content_text();

-- RLS on notes tables
ALTER TABLE notebooks ENABLE ROW LEVEL SECURITY;
ALTER TABLE tags ENABLE ROW LEVEL SECURITY;
ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE note_tags ENABLE ROW LEVEL SECURITY;
ALTER TABLE attachments ENABLE ROW LEVEL SECURITY;
ALTER TABLE note_versions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can view their own notebooks" ON notebooks FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "Users can insert their own notebooks" ON notebooks FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "Users can update their own notebooks" ON notebooks FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "Users can delete their own notebooks" ON notebooks FOR DELETE USING (auth.uid() = user_id);

CREATE POLICY "Users can view their own tags" ON tags FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "Users can insert their own tags" ON tags FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "Users can update their own tags" ON tags FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "Users can delete their own tags" ON tags FOR DELETE USING (auth.uid() = user_id);

CREATE POLICY "Users can view their own notes" ON notes FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "Users can insert their own notes" ON notes FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "Users can update their own notes" ON notes FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "Users can delete their own notes" ON notes FOR DELETE USING (auth.uid() = user_id);

CREATE POLICY "Users can view note_tags for their own notes" ON note_tags FOR SELECT USING (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = note_tags.note_id AND notes.user_id = auth.uid()));
CREATE POLICY "Users can insert note_tags for their own notes" ON note_tags FOR INSERT WITH CHECK (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = note_tags.note_id AND notes.user_id = auth.uid()));
CREATE POLICY "Users can delete note_tags for their own notes" ON note_tags FOR DELETE USING (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = note_tags.note_id AND notes.user_id = auth.uid()));

CREATE POLICY "Users can view attachments for their own notes" ON attachments FOR SELECT USING (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = attachments.note_id AND notes.user_id = auth.uid()));
CREATE POLICY "Users can insert attachments for their own notes" ON attachments FOR INSERT WITH CHECK (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = attachments.note_id AND notes.user_id = auth.uid()));
CREATE POLICY "Users can delete attachments for their own notes" ON attachments FOR DELETE USING (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = attachments.note_id AND notes.user_id = auth.uid()));

CREATE POLICY "Users can view note_versions for their own notes" ON note_versions FOR SELECT USING (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = note_versions.note_id AND notes.user_id = auth.uid()));
CREATE POLICY "Users can insert note_versions for their own notes" ON note_versions FOR INSERT WITH CHECK (
  EXISTS (SELECT 1 FROM notes WHERE notes.id = note_versions.note_id AND notes.user_id = auth.uid()));

-- Goals RLS
ALTER TABLE goals ENABLE ROW LEVEL SECURITY;
ALTER TABLE goal_milestones ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can view their own goals" ON goals FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "Users can insert their own goals" ON goals FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "Users can update their own goals" ON goals FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "Users can delete their own goals" ON goals FOR DELETE USING (auth.uid() = user_id);

CREATE POLICY "Users can view their own goal milestones" ON goal_milestones FOR SELECT USING (
  EXISTS (SELECT 1 FROM goals WHERE goals.id = goal_milestones.goal_id AND goals.user_id = auth.uid()));
CREATE POLICY "Users can insert their own goal milestones" ON goal_milestones FOR INSERT WITH CHECK (
  EXISTS (SELECT 1 FROM goals WHERE goals.id = goal_milestones.goal_id AND goals.user_id = auth.uid()));
CREATE POLICY "Users can update their own goal milestones" ON goal_milestones FOR UPDATE USING (
  EXISTS (SELECT 1 FROM goals WHERE goals.id = goal_milestones.goal_id AND goals.user_id = auth.uid()));
CREATE POLICY "Users can delete their own goal milestones" ON goal_milestones FOR DELETE USING (
  EXISTS (SELECT 1 FROM goals WHERE goals.id = goal_milestones.goal_id AND goals.user_id = auth.uid()));

-- Shared notes
CREATE TABLE IF NOT EXISTS shared_notes (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  note_id UUID NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  owner_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  shared_with_user_id UUID REFERENCES auth.users(id) ON DELETE CASCADE,
  share_token UUID DEFAULT gen_random_uuid() UNIQUE NOT NULL,
  permission VARCHAR(20) NOT NULL DEFAULT 'view' CHECK (permission IN ('view', 'edit')),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  expires_at TIMESTAMP WITH TIME ZONE,
  UNIQUE(note_id, shared_with_user_id)
);
CREATE INDEX IF NOT EXISTS idx_shared_notes_note_id ON shared_notes(note_id);
CREATE INDEX IF NOT EXISTS idx_shared_notes_owner_id ON shared_notes(owner_id);
CREATE INDEX IF NOT EXISTS idx_shared_notes_shared_with_user_id ON shared_notes(shared_with_user_id);
CREATE INDEX IF NOT EXISTS idx_shared_notes_share_token ON shared_notes(share_token);
CREATE INDEX IF NOT EXISTS idx_shared_notes_expires_at ON shared_notes(expires_at) WHERE expires_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_shared_notes_user_active ON shared_notes(shared_with_user_id) WHERE expires_at IS NULL;

CREATE TRIGGER update_shared_notes_updated_at BEFORE UPDATE ON shared_notes FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE OR REPLACE FUNCTION is_share_expired(share_record shared_notes)
RETURNS BOOLEAN AS $$ BEGIN RETURN share_record.expires_at IS NOT NULL AND share_record.expires_at < NOW(); END;
$$ LANGUAGE plpgsql IMMUTABLE;

ALTER TABLE shared_notes ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Owners can view their shares" ON shared_notes FOR SELECT USING (auth.uid() = owner_id);
CREATE POLICY "Owners can insert shares" ON shared_notes FOR INSERT WITH CHECK (auth.uid() = owner_id);
CREATE POLICY "Owners can update their shares" ON shared_notes FOR UPDATE USING (auth.uid() = owner_id);
CREATE POLICY "Owners can delete their shares" ON shared_notes FOR DELETE USING (auth.uid() = owner_id);
CREATE POLICY "Recipients can view shares with them" ON shared_notes FOR SELECT USING (auth.uid() = shared_with_user_id);

-- Recipients can read notes (and their attachment rows) shared with them while the share is live.
CREATE POLICY "Recipients can view notes shared with them" ON notes FOR SELECT USING (
  EXISTS (SELECT 1 FROM shared_notes s WHERE s.note_id = notes.id AND s.shared_with_user_id = auth.uid()
    AND (s.expires_at IS NULL OR s.expires_at > NOW())));
CREATE POLICY "Recipients can view attachments of shared notes" ON attachments FOR SELECT USING (
  EXISTS (SELECT 1 FROM shared_notes s WHERE s.note_id = attachments.note_id AND s.shared_with_user_id = auth.uid()
    AND (s.expires_at IS NULL OR s.expires_at > NOW())));

-- Versioning triggers
CREATE OR REPLACE FUNCTION create_note_version()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE next_version INTEGER;
BEGIN
  IF OLD.content IS DISTINCT FROM NEW.content THEN
    SELECT COALESCE(MAX(version_number), 0) + 1 INTO next_version FROM note_versions WHERE note_id = NEW.id;
    INSERT INTO note_versions (note_id, content, content_text, version_number)
    VALUES (NEW.id, OLD.content, extract_text_from_content(OLD.content), next_version);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION cleanup_old_versions()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE max_version INTEGER; cutoff_version INTEGER;
BEGIN
  SELECT MAX(version_number) INTO max_version FROM note_versions WHERE note_id = NEW.note_id;
  cutoff_version := max_version - 50;
  IF cutoff_version > 0 THEN
    DELETE FROM note_versions WHERE note_id = NEW.note_id AND version_number < cutoff_version;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER create_note_version_trigger AFTER UPDATE ON notes FOR EACH ROW
  WHEN (OLD.content IS DISTINCT FROM NEW.content) EXECUTE FUNCTION create_note_version();
CREATE TRIGGER cleanup_old_versions_trigger AFTER INSERT ON note_versions FOR EACH ROW EXECUTE FUNCTION cleanup_old_versions();

-- Saved searches
CREATE TABLE IF NOT EXISTS saved_searches (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  name VARCHAR(255) NOT NULL,
  query TEXT NOT NULL,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_saved_searches_user_id ON saved_searches(user_id);
ALTER TABLE saved_searches ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can manage their own saved searches" ON saved_searches FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

-- Web clipper tokens
CREATE TABLE IF NOT EXISTS web_clipper_tokens (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  token_hash VARCHAR(64) NOT NULL UNIQUE,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_web_clipper_tokens_user_id ON web_clipper_tokens(user_id);
CREATE INDEX IF NOT EXISTS idx_web_clipper_tokens_token_hash ON web_clipper_tokens(token_hash);
ALTER TABLE web_clipper_tokens ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can manage their own web clipper tokens" ON web_clipper_tokens FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

-- Note links and templates
CREATE TABLE IF NOT EXISTS note_links (
  source_note_id UUID NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  target_note_id UUID NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  PRIMARY KEY (source_note_id, target_note_id),
  CONSTRAINT note_links_no_self CHECK (source_note_id != target_note_id)
);
CREATE INDEX IF NOT EXISTS idx_note_links_target ON note_links(target_note_id);
ALTER TABLE note_links ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can manage note_links for their notes" ON note_links FOR ALL USING (
  EXISTS (SELECT 1 FROM notes n WHERE n.id = note_links.source_note_id AND n.user_id = auth.uid())) WITH CHECK (
  EXISTS (SELECT 1 FROM notes n WHERE n.id = note_links.source_note_id AND n.user_id = auth.uid()));

CREATE TABLE IF NOT EXISTS note_templates (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  name VARCHAR(255) NOT NULL,
  content JSONB NOT NULL DEFAULT '{}',
  created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_note_templates_user ON note_templates(user_id);
CREATE TRIGGER update_note_templates_updated_at BEFORE UPDATE ON note_templates FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
ALTER TABLE note_templates ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can manage their own note templates" ON note_templates FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

-- Storage policies (011 + 012)
DROP POLICY IF EXISTS "Allow authenticated uploads to note-attachments" ON storage.objects;
DROP POLICY IF EXISTS "Allow authenticated reads from note-attachments" ON storage.objects;
DROP POLICY IF EXISTS "Allow authenticated deletes from note-attachments" ON storage.objects;
-- Object paths are <area>/<user id>/<parent id>/<file>, so the second folder must be the caller.
CREATE POLICY "Allow authenticated uploads to note-attachments"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'note-attachments' AND (storage.foldername(name))[2] = auth.uid()::text);
CREATE POLICY "Allow authenticated reads from note-attachments"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'note-attachments' AND (storage.foldername(name))[2] = auth.uid()::text);
CREATE POLICY "Allow authenticated deletes from note-attachments"
  ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'note-attachments' AND (storage.foldername(name))[2] = auth.uid()::text);

DROP POLICY IF EXISTS "Allow service_role uploads to note-attachments" ON storage.objects;
DROP POLICY IF EXISTS "Allow service_role reads from note-attachments" ON storage.objects;
DROP POLICY IF EXISTS "Allow service_role deletes from note-attachments" ON storage.objects;
DROP POLICY IF EXISTS "Allow service_role updates in note-attachments" ON storage.objects;
CREATE POLICY "Allow service_role uploads to note-attachments" ON storage.objects FOR INSERT TO service_role WITH CHECK (bucket_id = 'note-attachments');
CREATE POLICY "Allow service_role reads from note-attachments" ON storage.objects FOR SELECT TO service_role USING (bucket_id = 'note-attachments');
CREATE POLICY "Allow service_role deletes from note-attachments" ON storage.objects FOR DELETE TO service_role USING (bucket_id = 'note-attachments');
CREATE POLICY "Allow service_role updates in note-attachments" ON storage.objects FOR UPDATE TO service_role USING (bucket_id = 'note-attachments') WITH CHECK (bucket_id = 'note-attachments');

-- Second Brain (public.sb_*)
CREATE TABLE IF NOT EXISTS public.sb_thoughts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  raw_text TEXT NOT NULL,
  source TEXT, category TEXT, confidence INT, routed BOOLEAN DEFAULT FALSE,
  embedding vector(768), created_at TIMESTAMPTZ DEFAULT NOW(), updated_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS public.sb_thought_attachments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  thought_id UUID NOT NULL REFERENCES public.sb_thoughts(id) ON DELETE CASCADE,
  uploaded_by UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  file_path TEXT NOT NULL,
  file_name TEXT NOT NULL,
  file_type TEXT NOT NULL,
  file_size BIGINT NOT NULL,
  mime_type TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_sb_thought_attachments_thought ON public.sb_thought_attachments(thought_id);
CREATE INDEX IF NOT EXISTS idx_sb_thought_attachments_uploaded_by ON public.sb_thought_attachments(uploaded_by);
ALTER TABLE public.sb_thought_attachments ENABLE ROW LEVEL SECURITY;
CREATE POLICY "block_anon_authenticated_sb_thought_attachments"
  ON public.sb_thought_attachments FOR ALL TO anon, authenticated
  USING (false) WITH CHECK (false);

CREATE TABLE IF NOT EXISTS public.sb_projects (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL, goal TEXT, next_action TEXT, status TEXT DEFAULT 'active',
  due_date DATE, area TEXT, notes TEXT, embedding vector(768),
  created_at TIMESTAMPTZ DEFAULT NOW(), updated_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS public.sb_people (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL, relationship TEXT, last_interaction DATE, follow_up_date DATE,
  notes TEXT, embedding vector(768), created_at TIMESTAMPTZ DEFAULT NOW(), updated_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS public.sb_ideas (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL, body TEXT, area TEXT, status TEXT DEFAULT 'raw',
  embedding vector(768), created_at TIMESTAMPTZ DEFAULT NOW(), updated_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS public.sb_admin (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  task TEXT NOT NULL, due_date DATE, status TEXT DEFAULT 'pending',
  notes TEXT, embedding vector(768), created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS public.sb_resources (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL, url TEXT, summary TEXT, tags TEXT[],
  embedding vector(768), created_at TIMESTAMPTZ DEFAULT NOW(), updated_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE OR REPLACE FUNCTION public.sb_search_all(
  query_embedding vector(768), match_threshold float DEFAULT 0.70, match_count int DEFAULT 5
)
RETURNS TABLE (table_name text, record_id uuid, label text, detail text, similarity float, created_at timestamptz)
LANGUAGE sql STABLE
SET search_path = public, extensions
AS $$
  SELECT 'projects'::text, id, name, notes, (1 - (embedding <=> query_embedding))::float AS similarity, created_at FROM public.sb_projects WHERE embedding IS NOT NULL AND 1 - (embedding <=> query_embedding) > match_threshold
  UNION ALL SELECT 'people'::text, id, name, notes, (1 - (embedding <=> query_embedding))::float AS similarity, created_at FROM public.sb_people WHERE embedding IS NOT NULL AND 1 - (embedding <=> query_embedding) > match_threshold
  UNION ALL SELECT 'ideas'::text, id, title, body, (1 - (embedding <=> query_embedding))::float AS similarity, created_at FROM public.sb_ideas WHERE embedding IS NOT NULL AND 1 - (embedding <=> query_embedding) > match_threshold
  UNION ALL SELECT 'admin'::text, id, task, notes, (1 - (embedding <=> query_embedding))::float AS similarity, created_at FROM public.sb_admin WHERE embedding IS NOT NULL AND 1 - (embedding <=> query_embedding) > match_threshold
  UNION ALL SELECT 'resources'::text, id, title, summary, (1 - (embedding <=> query_embedding))::float AS similarity, created_at FROM public.sb_resources WHERE embedding IS NOT NULL AND 1 - (embedding <=> query_embedding) > match_threshold
  ORDER BY similarity DESC LIMIT match_count;
$$;

CREATE INDEX IF NOT EXISTS idx_sb_thoughts_emb ON public.sb_thoughts USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS idx_sb_projects_emb ON public.sb_projects USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS idx_sb_people_emb ON public.sb_people USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS idx_sb_ideas_emb ON public.sb_ideas USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS idx_sb_admin_emb ON public.sb_admin USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS idx_sb_resources_emb ON public.sb_resources USING hnsw (embedding vector_cosine_ops);

DROP TRIGGER IF EXISTS update_sb_projects_updated_at ON public.sb_projects;
CREATE TRIGGER update_sb_projects_updated_at BEFORE UPDATE ON public.sb_projects FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
DROP TRIGGER IF EXISTS update_sb_people_updated_at ON public.sb_people;
CREATE TRIGGER update_sb_people_updated_at BEFORE UPDATE ON public.sb_people FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
DROP TRIGGER IF EXISTS update_sb_thoughts_updated_at ON public.sb_thoughts;
CREATE TRIGGER update_sb_thoughts_updated_at BEFORE UPDATE ON public.sb_thoughts FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
DROP TRIGGER IF EXISTS update_sb_ideas_updated_at ON public.sb_ideas;
CREATE TRIGGER update_sb_ideas_updated_at BEFORE UPDATE ON public.sb_ideas FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
DROP TRIGGER IF EXISTS update_sb_resources_updated_at ON public.sb_resources;
CREATE TRIGGER update_sb_resources_updated_at BEFORE UPDATE ON public.sb_resources FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

ALTER TABLE public.sb_thoughts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sb_projects ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sb_people ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sb_ideas ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sb_admin ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sb_resources ENABLE ROW LEVEL SECURITY;

CREATE POLICY "block_anon_authenticated_sb_thoughts"
  ON public.sb_thoughts FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
CREATE POLICY "block_anon_authenticated_sb_projects"
  ON public.sb_projects FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
CREATE POLICY "block_anon_authenticated_sb_people"
  ON public.sb_people FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
CREATE POLICY "block_anon_authenticated_sb_ideas"
  ON public.sb_ideas FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
CREATE POLICY "block_anon_authenticated_sb_admin"
  ON public.sb_admin FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
CREATE POLICY "block_anon_authenticated_sb_resources"
  ON public.sb_resources FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);

-- ---------------------------------------------------------------------------
-- OpenBrain: public knowledge graph (ob_*)
-- ---------------------------------------------------------------------------
CREATE TYPE ob_node_type AS ENUM ('note', 'concept', 'question', 'source', 'project');
CREATE TYPE ob_visibility AS ENUM ('public', 'private', 'shared');
CREATE TYPE ob_edge_type AS ENUM ('supports', 'contradicts', 'extends', 'inspired_by', 'references');
CREATE TYPE ob_edge_creator AS ENUM ('user', 'ai');
CREATE TYPE ob_reaction_type AS ENUM ('resonates', 'challenges', 'expands', 'bookmarks');
CREATE TYPE ob_session_type AS ENUM ('search', 'chat', 'synthesis', 'challenge');

CREATE TABLE IF NOT EXISTS public.ob_nodes (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id      UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title        TEXT NOT NULL,
  body         TEXT,
  node_type    ob_node_type NOT NULL DEFAULT 'note',
  visibility   ob_visibility NOT NULL DEFAULT 'private',
  embedding    vector(768),
  ai_summary   TEXT,
  ai_tags      TEXT[] DEFAULT '{}',
  user_tags    TEXT[] DEFAULT '{}',
  source_url   TEXT,
  linked_note_id UUID REFERENCES public.notes(id) ON DELETE SET NULL,
  created_at   TIMESTAMPTZ DEFAULT NOW(),
  updated_at   TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_ob_nodes_user_id ON public.ob_nodes(user_id);
CREATE INDEX IF NOT EXISTS idx_ob_nodes_visibility ON public.ob_nodes(visibility);
CREATE INDEX IF NOT EXISTS idx_ob_nodes_emb ON public.ob_nodes USING hnsw (embedding vector_cosine_ops);

DROP TRIGGER IF EXISTS ob_nodes_updated_at ON public.ob_nodes;
CREATE TRIGGER ob_nodes_updated_at
  BEFORE UPDATE ON public.ob_nodes
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

ALTER TABLE public.ob_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Public ob_nodes viewable by all"
  ON public.ob_nodes FOR SELECT
  USING (visibility = 'public' OR auth.uid() = user_id);
CREATE POLICY "Users insert own ob_nodes"
  ON public.ob_nodes FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "Users update own ob_nodes"
  ON public.ob_nodes FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "Users delete own ob_nodes"
  ON public.ob_nodes FOR DELETE USING (auth.uid() = user_id);

CREATE TABLE IF NOT EXISTS public.ob_edges (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  from_node_id   UUID NOT NULL REFERENCES public.ob_nodes(id) ON DELETE CASCADE,
  to_node_id     UUID NOT NULL REFERENCES public.ob_nodes(id) ON DELETE CASCADE,
  edge_type      ob_edge_type NOT NULL DEFAULT 'references',
  created_by     ob_edge_creator NOT NULL DEFAULT 'user',
  weight         FLOAT DEFAULT 1.0 CHECK (weight >= 0 AND weight <= 1),
  created_at     TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE(from_node_id, to_node_id, edge_type)
);
CREATE INDEX IF NOT EXISTS idx_ob_edges_from ON public.ob_edges(from_node_id);
CREATE INDEX IF NOT EXISTS idx_ob_edges_to ON public.ob_edges(to_node_id);
ALTER TABLE public.ob_edges ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Edges on visible ob_nodes are viewable"
  ON public.ob_edges FOR SELECT
  USING (
    EXISTS (
      SELECT 1 FROM public.ob_nodes
      WHERE id = from_node_id AND (visibility = 'public' OR user_id = auth.uid())
    )
  );
CREATE POLICY "Users manage edges on own ob_nodes"
  ON public.ob_edges FOR ALL
  USING (
    EXISTS (SELECT 1 FROM public.ob_nodes WHERE id = from_node_id AND user_id = auth.uid())
  );

CREATE TABLE IF NOT EXISTS public.ob_collections (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id        UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  name           TEXT NOT NULL,
  description    TEXT,
  visibility     ob_visibility NOT NULL DEFAULT 'private',
  cover_node_id  UUID REFERENCES public.ob_nodes(id) ON DELETE SET NULL,
  created_at     TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS public.ob_node_collections (
  node_id        UUID NOT NULL REFERENCES public.ob_nodes(id) ON DELETE CASCADE,
  collection_id  UUID NOT NULL REFERENCES public.ob_collections(id) ON DELETE CASCADE,
  position       INT DEFAULT 0,
  added_at       TIMESTAMPTZ DEFAULT NOW(),
  PRIMARY KEY (node_id, collection_id)
);
ALTER TABLE public.ob_collections ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ob_node_collections ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Public ob_collections viewable by all"
  ON public.ob_collections FOR SELECT
  USING (visibility = 'public' OR auth.uid() = user_id);
CREATE POLICY "Users manage own ob_collections"
  ON public.ob_collections FOR ALL USING (auth.uid() = user_id);
CREATE POLICY "ob_node_collections viewable if collection visible"
  ON public.ob_node_collections FOR SELECT
  USING (
    EXISTS (
      SELECT 1 FROM public.ob_collections
      WHERE id = collection_id AND (visibility = 'public' OR user_id = auth.uid())
    )
  );
CREATE POLICY "Users manage ob_node_collections for own collections"
  ON public.ob_node_collections FOR ALL
  USING (
    EXISTS (SELECT 1 FROM public.ob_collections WHERE id = collection_id AND user_id = auth.uid())
  );

CREATE TABLE IF NOT EXISTS public.ob_reactions (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  node_id     UUID NOT NULL REFERENCES public.ob_nodes(id) ON DELETE CASCADE,
  user_id     UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  type        ob_reaction_type NOT NULL,
  note        TEXT,
  created_at  TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE(node_id, user_id, type)
);
ALTER TABLE public.ob_reactions ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Reactions on public ob_nodes are viewable"
  ON public.ob_reactions FOR SELECT
  USING (
    EXISTS (
      SELECT 1 FROM public.ob_nodes
      WHERE id = node_id AND (visibility = 'public' OR user_id = auth.uid())
    )
  );
CREATE POLICY "Users manage own ob_reactions"
  ON public.ob_reactions FOR ALL USING (auth.uid() = user_id);

CREATE TABLE IF NOT EXISTS public.ob_ai_sessions (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id          UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  brain_owner_id   UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  query            TEXT NOT NULL,
  response         TEXT,
  cited_node_ids   UUID[] DEFAULT '{}',
  messages         JSONB NOT NULL DEFAULT '[]'::jsonb,
  session_type     ob_session_type NOT NULL DEFAULT 'chat',
  created_at       TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.ob_ai_sessions ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users see own ob_ai_sessions"
  ON public.ob_ai_sessions FOR SELECT
  USING (auth.uid() = user_id OR auth.uid() = brain_owner_id);
CREATE POLICY "authenticated_insert_own_ob_ai_sessions"
  ON public.ob_ai_sessions FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id);

CREATE TABLE IF NOT EXISTS public.ob_profiles (
  id           UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  username     TEXT UNIQUE NOT NULL,
  display_name TEXT,
  bio          TEXT,
  brain_slug   TEXT UNIQUE NOT NULL,
  settings     JSONB DEFAULT '{}'::jsonb,
  created_at   TIMESTAMPTZ DEFAULT NOW()
);
CREATE OR REPLACE FUNCTION public.handle_new_ob_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.ob_profiles (id, username, brain_slug)
  VALUES (
    NEW.id,
    split_part(NEW.email, '@', 1),
    split_part(NEW.email, '@', 1)
  )
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created_ob ON auth.users;
CREATE TRIGGER on_auth_user_created_ob
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_ob_user();

ALTER TABLE public.ob_profiles ENABLE ROW LEVEL SECURITY;
CREATE POLICY "ob_profiles are publicly viewable"
  ON public.ob_profiles FOR SELECT USING (true);
CREATE POLICY "Users can update own ob_profile"
  ON public.ob_profiles FOR UPDATE USING (auth.uid() = id);

CREATE TABLE IF NOT EXISTS public.ob_node_attachments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  node_id UUID NOT NULL REFERENCES public.ob_nodes(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  file_path TEXT NOT NULL,
  file_name TEXT NOT NULL,
  file_type TEXT NOT NULL,
  file_size BIGINT NOT NULL,
  mime_type TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_ob_node_attachments_node_id ON public.ob_node_attachments(node_id);
CREATE INDEX IF NOT EXISTS idx_ob_node_attachments_user_id ON public.ob_node_attachments(user_id);
ALTER TABLE public.ob_node_attachments ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users manage own ob_node_attachments"
  ON public.ob_node_attachments FOR ALL
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- Semantic search across ob_nodes.
-- When owner_id IS NULL: search public nodes across all users (for Explore).
-- When owner_id IS NOT NULL: search all nodes (public + private) for that user (for /brain).
CREATE OR REPLACE FUNCTION public.ob_search_nodes(
  query_embedding    vector(768),
  match_threshold    FLOAT DEFAULT 0.70,
  match_count        INT DEFAULT 10,
  owner_id           UUID DEFAULT NULL,
  filter_node_type   ob_node_type DEFAULT NULL
)
RETURNS TABLE (
  id           UUID,
  title        TEXT,
  body         TEXT,
  node_type    ob_node_type,
  ai_summary   TEXT,
  ai_tags      TEXT[],
  user_tags    TEXT[],
  user_id      UUID,
  similarity   FLOAT
)
LANGUAGE sql STABLE
SET search_path = public, extensions
AS $$
  SELECT
    n.id, n.title, n.body, n.node_type,
    n.ai_summary, n.ai_tags, n.user_tags, n.user_id,
    1 - (n.embedding <=> query_embedding) AS similarity
  FROM public.ob_nodes n
  WHERE
    (
      (owner_id IS NULL AND n.visibility = 'public')
      OR
      (owner_id IS NOT NULL AND n.user_id = owner_id)
    )
    AND (filter_node_type IS NULL OR n.node_type = filter_node_type)
    AND n.embedding IS NOT NULL
    AND 1 - (n.embedding <=> query_embedding) > match_threshold
  ORDER BY n.embedding <=> query_embedding
  LIMIT match_count;
$$;

-- Combined search: ob_nodes + sb_* for one brain owner (service_role / API).
-- viewer_id: when equal to owner_id, include private ob_nodes (your /brain). Otherwise public ob_nodes only (another user's public brain).
CREATE OR REPLACE FUNCTION public.ob_search_all_brain(
  query_embedding  vector(768),
  owner_id         UUID,
  match_threshold  FLOAT DEFAULT 0.55,
  match_count      INT DEFAULT 15,
  viewer_id        UUID DEFAULT NULL
)
RETURNS TABLE (
  source_table  TEXT,
  record_id     UUID,
  label         TEXT,
  detail        TEXT,
  similarity    FLOAT,
  created_at    TIMESTAMPTZ
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, extensions
AS $$
  SELECT * FROM (
    SELECT 'ob_nodes'::text AS source_table, id AS record_id, title AS label, COALESCE(ai_summary, body, '') AS detail,
      (1 - (embedding <=> query_embedding))::float AS similarity, created_at
    FROM public.ob_nodes
    WHERE user_id = owner_id AND embedding IS NOT NULL
      AND (
        visibility = 'public'
        OR (viewer_id IS NOT NULL AND viewer_id = owner_id)
      )
      AND 1 - (embedding <=> query_embedding) > match_threshold
    UNION ALL
    SELECT 'sb_thoughts'::text, id, LEFT(raw_text, 200), COALESCE(raw_text, ''),
      (1 - (embedding <=> query_embedding))::float, created_at
    FROM public.sb_thoughts WHERE embedding IS NOT NULL
      AND 1 - (embedding <=> query_embedding) > match_threshold
    UNION ALL
    SELECT 'sb_projects'::text, id, name, COALESCE(notes, ''),
      (1 - (embedding <=> query_embedding))::float, created_at
    FROM public.sb_projects WHERE embedding IS NOT NULL
      AND 1 - (embedding <=> query_embedding) > match_threshold
    UNION ALL
    SELECT 'sb_ideas'::text, id, title, COALESCE(body, ''),
      (1 - (embedding <=> query_embedding))::float, created_at
    FROM public.sb_ideas WHERE embedding IS NOT NULL
      AND 1 - (embedding <=> query_embedding) > match_threshold
    UNION ALL
    SELECT 'sb_resources'::text, id, title, COALESCE(summary, ''),
      (1 - (embedding <=> query_embedding))::float, created_at
    FROM public.sb_resources WHERE embedding IS NOT NULL
      AND 1 - (embedding <=> query_embedding) > match_threshold
  ) sub
  ORDER BY similarity DESC
  LIMIT match_count;
$$;

-- Vector search RPCs: fixed search_path + service_role-only execute (SECURITY DEFINER on ob_search_all_brain).
REVOKE EXECUTE ON FUNCTION public.sb_search_all(vector, double precision, integer)
  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.ob_search_nodes(vector, double precision, integer, uuid, ob_node_type)
  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.ob_search_all_brain(vector, uuid, double precision, integer, uuid)
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.sb_search_all(vector, double precision, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.ob_search_nodes(vector, double precision, integer, uuid, ob_node_type) TO service_role;
GRANT EXECUTE ON FUNCTION public.ob_search_all_brain(vector, uuid, double precision, integer, uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- Application logging (server + client errors, API interactions, platform)
-- RLS + explicit deny policies for anon/authenticated (Supabase linter). Access
-- only through service_role / Express (service role bypasses RLS). No PII
-- (no user ids). Admin dashboards: time series, path breakdowns, platform feed.
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.app_interaction_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  kind TEXT NOT NULL,
  name TEXT NOT NULL,
  request_id TEXT,
  session_anon_id TEXT,
  duration_ms INTEGER,
  path TEXT,
  http_method TEXT,
  status_code INTEGER,
  environment TEXT,
  release TEXT,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_app_interaction_created ON public.app_interaction_events (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_app_interaction_request_id ON public.app_interaction_events (request_id)
  WHERE request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_app_interaction_path ON public.app_interaction_events (path)
  WHERE path IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.app_error_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  source TEXT NOT NULL,
  severity TEXT NOT NULL DEFAULT 'error',
  error_type TEXT,
  message TEXT NOT NULL,
  stack TEXT,
  component_stack TEXT,
  http_method TEXT,
  path TEXT,
  status_code INTEGER,
  request_id TEXT,
  session_anon_id TEXT,
  environment TEXT,
  release TEXT,
  payload JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_app_error_created ON public.app_error_events (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_app_error_source ON public.app_error_events (source, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_app_error_request_id ON public.app_error_events (request_id)
  WHERE request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_app_error_path ON public.app_error_events (path)
  WHERE path IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.app_platform_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  provider TEXT NOT NULL,
  category TEXT NOT NULL,
  severity TEXT,
  title TEXT,
  message TEXT,
  external_id TEXT,
  occurred_at TIMESTAMPTZ,
  environment TEXT,
  release TEXT,
  payload JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_app_platform_created ON public.app_platform_events (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_app_platform_provider ON public.app_platform_events (provider, created_at DESC);

ALTER TABLE public.app_interaction_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_error_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_platform_events ENABLE ROW LEVEL SECURITY;

CREATE POLICY "block_anon_authenticated_app_interaction_events"
  ON public.app_interaction_events FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
CREATE POLICY "block_anon_authenticated_app_error_events"
  ON public.app_error_events FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
CREATE POLICY "block_anon_authenticated_app_platform_events"
  ON public.app_platform_events FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);

-- Reporting RPCs for admin UI (time-series charts, breakdowns). Called from server only.
CREATE OR REPLACE FUNCTION public.app_log_error_bucket_counts(
  p_from TIMESTAMPTZ,
  p_to TIMESTAMPTZ,
  p_step TEXT
)
RETURNS TABLE (bucket_start TIMESTAMPTZ, event_count BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT date_trunc(p_step, created_at) AS bucket_start, count(*)::bigint AS event_count
  FROM public.app_error_events
  WHERE created_at >= p_from AND created_at <= p_to
  GROUP BY 1
  ORDER BY 1;
$$;

CREATE OR REPLACE FUNCTION public.app_log_interaction_bucket_counts(
  p_from TIMESTAMPTZ,
  p_to TIMESTAMPTZ,
  p_step TEXT
)
RETURNS TABLE (bucket_start TIMESTAMPTZ, event_count BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT date_trunc(p_step, created_at) AS bucket_start, count(*)::bigint AS event_count
  FROM public.app_interaction_events
  WHERE created_at >= p_from AND created_at <= p_to
  GROUP BY 1
  ORDER BY 1;
$$;

CREATE OR REPLACE FUNCTION public.app_log_platform_bucket_counts(
  p_from TIMESTAMPTZ,
  p_to TIMESTAMPTZ,
  p_step TEXT
)
RETURNS TABLE (bucket_start TIMESTAMPTZ, event_count BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT date_trunc(p_step, created_at) AS bucket_start, count(*)::bigint AS event_count
  FROM public.app_platform_events
  WHERE created_at >= p_from AND created_at <= p_to
  GROUP BY 1
  ORDER BY 1;
$$;

CREATE OR REPLACE FUNCTION public.app_log_errors_by_path(
  p_from TIMESTAMPTZ,
  p_to TIMESTAMPTZ,
  p_limit INTEGER DEFAULT 20
)
RETURNS TABLE (path TEXT, event_count BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(e.path, '') AS path, count(*)::bigint AS event_count
  FROM public.app_error_events e
  WHERE e.created_at >= p_from AND e.created_at <= p_to
  GROUP BY 1
  ORDER BY event_count DESC
  LIMIT GREATEST(1, LEAST(p_limit, 100));
$$;

CREATE OR REPLACE FUNCTION public.app_log_errors_by_source(
  p_from TIMESTAMPTZ,
  p_to TIMESTAMPTZ
)
RETURNS TABLE (source TEXT, event_count BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT e.source, count(*)::bigint AS event_count
  FROM public.app_error_events e
  WHERE e.created_at >= p_from AND e.created_at <= p_to
  GROUP BY e.source
  ORDER BY event_count DESC;
$$;

CREATE OR REPLACE FUNCTION public.app_log_interactions_by_path(
  p_from TIMESTAMPTZ,
  p_to TIMESTAMPTZ,
  p_limit INTEGER DEFAULT 20
)
RETURNS TABLE (path TEXT, event_count BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(i.path, '') AS path, count(*)::bigint AS event_count
  FROM public.app_interaction_events i
  WHERE i.created_at >= p_from AND i.created_at <= p_to
  GROUP BY 1
  ORDER BY event_count DESC
  LIMIT GREATEST(1, LEAST(p_limit, 100));
$$;

-- app_log_* RPCs are SECURITY DEFINER; restrict EXECUTE to service_role so
-- anon/authenticated cannot aggregate-read log data via PostgREST.
REVOKE EXECUTE ON FUNCTION public.app_log_error_bucket_counts(TIMESTAMPTZ, TIMESTAMPTZ, TEXT)
  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.app_log_interaction_bucket_counts(TIMESTAMPTZ, TIMESTAMPTZ, TEXT)
  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.app_log_platform_bucket_counts(TIMESTAMPTZ, TIMESTAMPTZ, TEXT)
  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.app_log_errors_by_path(TIMESTAMPTZ, TIMESTAMPTZ, INTEGER)
  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.app_log_errors_by_source(TIMESTAMPTZ, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.app_log_interactions_by_path(TIMESTAMPTZ, TIMESTAMPTZ, INTEGER)
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.app_log_error_bucket_counts(TIMESTAMPTZ, TIMESTAMPTZ, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.app_log_interaction_bucket_counts(TIMESTAMPTZ, TIMESTAMPTZ, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.app_log_platform_bucket_counts(TIMESTAMPTZ, TIMESTAMPTZ, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.app_log_errors_by_path(TIMESTAMPTZ, TIMESTAMPTZ, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.app_log_errors_by_source(TIMESTAMPTZ, TIMESTAMPTZ) TO service_role;
GRANT EXECUTE ON FUNCTION public.app_log_interactions_by_path(TIMESTAMPTZ, TIMESTAMPTZ, INTEGER) TO service_role;
