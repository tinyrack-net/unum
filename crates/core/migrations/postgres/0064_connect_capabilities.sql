-- Only an explicit notification-only opt-in is evidence of push consent.
ALTER TABLE connect_settings RENAME TO connect_settings_v1;
-- Installation-wide desired state. An upgrade never opts in implicitly.
CREATE TABLE connect_settings (
    slot BIGINT PRIMARY KEY NOT NULL CHECK (slot = 1),
    enabled BIGINT NOT NULL CHECK (enabled IN (0, 1)),
    remote_access_enabled BIGINT NOT NULL CHECK (remote_access_enabled IN (0, 1)),
    mobile_notifications_enabled BIGINT NOT NULL CHECK (mobile_notifications_enabled IN (0, 1)),
    origin TEXT,
    policy BIGINT NOT NULL,
    revision BIGINT NOT NULL,
    CHECK (enabled = CASE WHEN remote_access_enabled=1 OR mobile_notifications_enabled=1 THEN 1 ELSE 0 END),
    CHECK ((revision = 0 AND enabled = 0 AND policy = 0 AND origin IS NULL)
        OR (revision > 0 AND policy > 0 AND origin IS NOT NULL AND length(origin) > 0))
);
INSERT INTO connect_settings(slot,enabled,remote_access_enabled,mobile_notifications_enabled,origin,policy,revision)
    SELECT slot,enabled,enabled-push_only,push_only,origin,policy,revision FROM connect_settings_v1;
DROP TABLE connect_settings_v1;
-- Do not honor an outstanding invitation requesting a grant that did not migrate.
DELETE FROM connect_invites WHERE push=1 AND EXISTS (
    SELECT 1 FROM connect_settings WHERE enabled=1 AND mobile_notifications_enabled=0
);
