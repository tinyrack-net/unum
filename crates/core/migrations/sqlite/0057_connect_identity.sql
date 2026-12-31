-- A missing singleton is corruption, never permission to create an identity.
-- Remember pre-existing manual deployments even after logout/cleanup.
CREATE TABLE connect_identity (
    slot BIGINT PRIMARY KEY NOT NULL CHECK (slot = 1),
    state TEXT NOT NULL,
    sealed BLOB NOT NULL,
    CHECK ((state IN ('fresh', 'legacy') AND length(sealed) = 0)
        OR (state = 'ready' AND length(sealed) BETWEEN 30 AND 8192))
);
INSERT INTO connect_identity (slot, state, sealed)
SELECT 1, CASE WHEN EXISTS (SELECT 1 FROM connect_devices)
                 OR EXISTS (SELECT 1 FROM connect_invites)
                 OR EXISTS (SELECT 1 FROM connect_delivery_targets)
                 OR EXISTS (SELECT 1 FROM connect_remote_targets)
               THEN 'legacy' ELSE 'fresh' END, X'';

CREATE TRIGGER connect_identity_no_reset BEFORE UPDATE ON connect_identity
WHEN OLD.state <> 'fresh' AND NEW.state <> OLD.state
BEGIN
    SELECT RAISE(ABORT, 'cannot reset Connect identity');
END;
