-- A pre-migration zero cannot be distinguished from an administrator withdrawal.
ALTER TABLE connect_devices ADD COLUMN push_blocked BIGINT NOT NULL DEFAULT 0 CHECK (push_blocked IN (0,1));
ALTER TABLE connect_devices ADD COLUMN push_epoch TEXT NOT NULL DEFAULT '';
UPDATE connect_devices SET push_blocked=1 WHERE push=0;

-- Self-service transitions rotate the epoch. A management PATCH does not;
-- record it even if the device was already off. Never reset this bit.
CREATE TRIGGER connect_push_block AFTER UPDATE OF push ON connect_devices
WHEN NEW.push=0 AND NEW.push_epoch=OLD.push_epoch
BEGIN
    UPDATE connect_devices SET push_blocked=1 WHERE session_id=NEW.session_id;
END;
