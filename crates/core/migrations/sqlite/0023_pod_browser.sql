ALTER TABLE pods ADD COLUMN browser BIGINT NOT NULL DEFAULT 0
    CHECK (browser IN (0,1) AND (browser = 0 OR capsule_names = 0));
