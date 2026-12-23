-- The old UNIQUE(env,path) cannot be dropped in SQLite. Preserve notes
-- before replacing their parent (the old FK cascades on DROP TABLE).
ALTER TABLE notes RENAME TO legacy_notes;
ALTER TABLE projects RENAME TO legacy_projects;
CREATE TABLE projects (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL, env TEXT NOT NULL, path TEXT NOT NULL,
    created_at BIGINT NOT NULL, updated_at BIGINT NOT NULL,
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    UNIQUE(owner_id,id), UNIQUE(owner_id,env,path)
);
INSERT INTO projects SELECT *, '00000000-0000-4000-8000-000000000001' FROM legacy_projects;
CREATE TABLE notes (
    id TEXT PRIMARY KEY NOT NULL,
    project_id TEXT REFERENCES projects(id) ON DELETE CASCADE,
    title TEXT NOT NULL, content TEXT NOT NULL, revision BIGINT NOT NULL,
    created_at BIGINT NOT NULL, updated_at BIGINT NOT NULL
);
INSERT INTO notes SELECT * FROM legacy_notes;
DROP TABLE legacy_notes;
DROP TABLE legacy_projects;
CREATE INDEX notes_recent ON notes(project_id, updated_at, id);

ALTER TABLE file_retention RENAME TO legacy_retention;
CREATE TABLE file_retention (
    owner_id TEXT PRIMARY KEY NOT NULL REFERENCES accounts(id), days BIGINT NOT NULL
);
INSERT INTO file_retention SELECT '00000000-0000-4000-8000-000000000001', days FROM legacy_retention;
DROP TABLE legacy_retention;

DROP VIEW file_transfers;
DROP VIEW conversation_file_access;
ALTER TABLE file_resends RENAME TO legacy_resends;
ALTER TABLE conversation_files RENAME TO legacy_links;
ALTER TABLE attachments RENAME TO legacy_attachments;
CREATE TABLE attachments (
    id TEXT PRIMARY KEY NOT NULL, conversation_id TEXT,
    name TEXT NOT NULL, mime TEXT NOT NULL, size BIGINT NOT NULL, created_at BIGINT NOT NULL,
    origin TEXT NOT NULL DEFAULT 'user' CHECK (origin IN ('user','assistant')),
    metadata TEXT NOT NULL DEFAULT '{}', kept BIGINT NOT NULL DEFAULT 0,
    removal TEXT NOT NULL DEFAULT '', purged BIGINT NOT NULL DEFAULT 0,
    queued_for TEXT REFERENCES conversations(id) ON DELETE SET NULL,
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    legacy_object BIGINT NOT NULL DEFAULT 0 CHECK (legacy_object=0 OR
        (legacy_object=1 AND owner_id='00000000-0000-4000-8000-000000000001')),
    UNIQUE(owner_id,id)
);
INSERT INTO attachments SELECT id,conversation_id,name,mime,size,created_at,origin,metadata,
    kept,removal,purged,queued_for,'00000000-0000-4000-8000-000000000001',1 FROM legacy_attachments;
CREATE TABLE conversation_files (
    owner_id TEXT NOT NULL, conversation_id TEXT NOT NULL, file_id TEXT NOT NULL,
    PRIMARY KEY(owner_id,conversation_id,file_id),
    FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE,
    FOREIGN KEY(owner_id,file_id) REFERENCES attachments(owner_id,id) ON DELETE CASCADE
);
INSERT INTO conversation_files SELECT '00000000-0000-4000-8000-000000000001',conversation_id,file_id FROM legacy_links;
CREATE TABLE file_resends (
    id TEXT PRIMARY KEY NOT NULL, owner_id TEXT NOT NULL, file_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL, sent_at BIGINT NOT NULL,
    FOREIGN KEY(owner_id,file_id) REFERENCES attachments(owner_id,id) ON DELETE CASCADE
);
INSERT INTO file_resends SELECT id,'00000000-0000-4000-8000-000000000001',file_id,conversation_id,sent_at FROM legacy_resends;
DROP TABLE legacy_links;
DROP TABLE legacy_resends;
DROP TABLE legacy_attachments;
CREATE INDEX attachments_conversation ON attachments(owner_id,conversation_id);
CREATE INDEX attachments_queued ON attachments(queued_for) WHERE queued_for IS NOT NULL;
CREATE INDEX file_resends_latest ON file_resends(owner_id,file_id,sent_at);
CREATE INDEX conversation_files_file ON conversation_files(owner_id,file_id);
CREATE VIEW file_transfers AS
    SELECT owner_id,id AS transfer_id,id AS file_id,conversation_id,created_at AS sent_at,origin
    FROM attachments WHERE conversation_id IS NOT NULL
    UNION ALL SELECT owner_id,id,file_id,conversation_id,sent_at,'assistant' FROM file_resends;
CREATE VIEW conversation_file_access AS
    SELECT owner_id,conversation_id,id AS file_id FROM attachments WHERE conversation_id IS NOT NULL
    UNION ALL SELECT owner_id,conversation_id,file_id FROM conversation_files;

-- Files retain their original transfer IDs after chat deletion. Likewise,
-- project deletion precedes cleanup of its conversations. Validate assignment
-- rather than cascading those relationships, and forbid owner reassignment.
CREATE FUNCTION reject_owner_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'immutable owner'; END;
$$;
CREATE TRIGGER projects_fixed_owner BEFORE UPDATE OF owner_id ON projects
FOR EACH ROW WHEN (NEW.owner_id <> OLD.owner_id) EXECUTE FUNCTION reject_owner_change();
CREATE TRIGGER conversations_fixed_owner BEFORE UPDATE OF owner_id ON conversations
FOR EACH ROW WHEN (NEW.owner_id <> OLD.owner_id) EXECUTE FUNCTION reject_owner_change();
CREATE TRIGGER attachments_fixed_owner BEFORE UPDATE OF owner_id ON attachments
FOR EACH ROW WHEN (NEW.owner_id <> OLD.owner_id) EXECUTE FUNCTION reject_owner_change();
CREATE TRIGGER file_resends_fixed_owner BEFORE UPDATE OF owner_id ON file_resends
FOR EACH ROW WHEN (NEW.owner_id <> OLD.owner_id) EXECUTE FUNCTION reject_owner_change();
CREATE FUNCTION conversations_project_id_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.project_id IS NOT NULL THEN
        PERFORM 1 FROM projects WHERE owner_id=NEW.owner_id AND id=NEW.project_id FOR KEY SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'invalid project_id owner'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER conversations_project_id_owner BEFORE INSERT OR UPDATE OF project_id ON conversations
FOR EACH ROW EXECUTE FUNCTION conversations_project_id_owner();
CREATE FUNCTION attachments_conversation_id_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.conversation_id IS NOT NULL THEN
        PERFORM 1 FROM conversations WHERE owner_id=NEW.owner_id AND id=NEW.conversation_id FOR KEY SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'invalid conversation_id owner'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER attachments_conversation_id_owner BEFORE INSERT OR UPDATE OF conversation_id ON attachments
FOR EACH ROW EXECUTE FUNCTION attachments_conversation_id_owner();
CREATE FUNCTION attachments_queued_for_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.queued_for IS NOT NULL THEN
        PERFORM 1 FROM conversations WHERE owner_id=NEW.owner_id AND id=NEW.queued_for FOR KEY SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'invalid queued_for owner'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER attachments_queued_for_owner BEFORE INSERT OR UPDATE OF queued_for ON attachments
FOR EACH ROW EXECUTE FUNCTION attachments_queued_for_owner();
CREATE FUNCTION file_resends_conversation_id_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.conversation_id IS NOT NULL THEN
        PERFORM 1 FROM conversations WHERE owner_id=NEW.owner_id AND id=NEW.conversation_id FOR KEY SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'invalid conversation_id owner'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER file_resends_conversation_id_owner BEFORE INSERT OR UPDATE OF conversation_id ON file_resends
FOR EACH ROW EXECUTE FUNCTION file_resends_conversation_id_owner();
