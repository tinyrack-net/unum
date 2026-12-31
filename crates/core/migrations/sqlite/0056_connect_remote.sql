-- A remote target survives logout solely for central DELETE retries.
-- Never copy Push IDs or persist rendezvous credentials.
CREATE TABLE connect_remote_targets (
    server_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    PRIMARY KEY (server_id, device_id),
    UNIQUE (owner_id, server_id, device_id)
);
CREATE TABLE connect_remotes (
    owner_id TEXT NOT NULL,
    session_id TEXT PRIMARY KEY NOT NULL,
    fingerprint TEXT NOT NULL,
    server_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    UNIQUE (server_id, device_id),
    FOREIGN KEY (owner_id, session_id, fingerprint)
        REFERENCES connect_devices(owner_id, session_id, fingerprint) ON DELETE CASCADE,
    FOREIGN KEY (owner_id, server_id, device_id)
        REFERENCES connect_remote_targets(owner_id, server_id, device_id)
);

CREATE VIEW active_connect_remotes AS
SELECT r.owner_id, r.session_id, r.server_id, r.device_id FROM connect_remotes r
JOIN connect_devices d ON d.owner_id=r.owner_id AND d.session_id=r.session_id AND d.fingerprint=r.fingerprint
JOIN sessions s ON s.owner_id=d.owner_id AND s.id=d.session_id
JOIN accounts a ON a.id=s.owner_id
WHERE d.remote=1 AND a.status='active';

CREATE TRIGGER connect_remote_disabled AFTER UPDATE OF remote ON connect_devices
WHEN NEW.remote = 0
BEGIN
    DELETE FROM connect_remotes WHERE session_id = NEW.session_id;
END;

CREATE TRIGGER connect_remote_exclusive BEFORE INSERT ON connect_remote_targets
WHEN EXISTS (SELECT 1 FROM connect_delivery_targets
             WHERE server_id=NEW.server_id AND device_id=NEW.device_id)
BEGIN
    SELECT RAISE(IGNORE);
END;

CREATE TRIGGER connect_delivery_exclusive BEFORE INSERT ON connect_delivery_targets
WHEN EXISTS (SELECT 1 FROM connect_remote_targets
             WHERE server_id=NEW.server_id AND device_id=NEW.device_id)
BEGIN
    SELECT RAISE(IGNORE);
END;
