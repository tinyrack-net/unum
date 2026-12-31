-- No FK to sessions on targets: session cascade drops all credentials and
-- leaves a durable, credential-free DELETE outbox. Claim before network I/O;
-- a crash or ambiguous response must never cause automatic replay.
CREATE TABLE push_targets (
    server_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    delete_after BIGINT NOT NULL,
    claimed BIGINT NOT NULL DEFAULT 0 CHECK (claimed IN (0,1)),
    PRIMARY KEY (server_id,device_id),
    UNIQUE (owner_id,server_id,device_id)
);
CREATE INDEX push_cleanup ON push_targets(server_id,claimed,delete_after);

-- One staged PUT alongside at most one current delivery per session.
CREATE TABLE push_subscriptions (
    owner_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    server_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    expires_at BIGINT NOT NULL,
    pending BIGINT NOT NULL CHECK (pending IN (0,1)),
    sealed BYTEA,
    CHECK ((pending=1 AND sealed IS NULL) OR (pending=0 AND sealed IS NOT NULL AND length(sealed)>61)),
    PRIMARY KEY (session_id,pending),
    UNIQUE (server_id,device_id),
    FOREIGN KEY (owner_id,session_id) REFERENCES sessions(owner_id,id) ON DELETE CASCADE,
    FOREIGN KEY (owner_id,server_id,device_id) REFERENCES push_targets(owner_id,server_id,device_id)
);
CREATE INDEX push_scope ON push_subscriptions(owner_id,session_id);
CREATE FUNCTION withdraw_subscription() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM push_subscriptions WHERE session_id=NEW.session_id;
    RETURN NEW;
END;
$$;
CREATE TRIGGER push_withdraw AFTER UPDATE OF push ON connect_devices
FOR EACH ROW WHEN (NEW.push=0) EXECUTE FUNCTION withdraw_subscription();
