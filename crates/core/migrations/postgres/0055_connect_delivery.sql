-- Reserve a central identity until its remote DELETE succeeds. No session FK:
-- a target without a delivery is the durable, credential-free deletion queue.
CREATE TABLE connect_delivery_targets (
    server_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    PRIMARY KEY (server_id, device_id),
    UNIQUE (owner_id, server_id, device_id)
);

CREATE UNIQUE INDEX connect_device_binding ON connect_devices(owner_id, session_id, fingerprint);
CREATE TABLE connect_deliveries (
    owner_id TEXT NOT NULL,
    session_id TEXT PRIMARY KEY NOT NULL,
    fingerprint TEXT NOT NULL,
    server_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    sealed BYTEA NOT NULL CHECK (length(sealed) = 61),
    UNIQUE (server_id, device_id),
    FOREIGN KEY (owner_id, session_id, fingerprint)
        REFERENCES connect_devices(owner_id, session_id, fingerprint) ON DELETE CASCADE,
    FOREIGN KEY (owner_id, server_id, device_id)
        REFERENCES connect_delivery_targets(owner_id, server_id, device_id)
);

CREATE FUNCTION clear_connect_delivery() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM connect_deliveries WHERE session_id = NEW.session_id;
    RETURN NEW;
END;
$$;
CREATE TRIGGER connect_push_disabled AFTER UPDATE OF push ON connect_devices
FOR EACH ROW WHEN (NEW.push = 0) EXECUTE FUNCTION clear_connect_delivery();
