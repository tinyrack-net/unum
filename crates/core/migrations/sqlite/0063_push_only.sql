-- A notification-only opt-in is never consent for remote access.
ALTER TABLE connect_settings ADD COLUMN push_only BIGINT NOT NULL DEFAULT 0 CHECK (push_only IN (0,1) AND push_only <= enabled);
