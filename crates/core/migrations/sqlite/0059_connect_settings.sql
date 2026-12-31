-- Installation-wide desired state. An upgrade never opts in implicitly.
CREATE TABLE connect_settings (
    slot BIGINT PRIMARY KEY NOT NULL CHECK (slot = 1),
    enabled BIGINT NOT NULL CHECK (enabled IN (0, 1)),
    origin TEXT,
    policy BIGINT NOT NULL,
    revision BIGINT NOT NULL,
    CHECK ((revision = 0 AND enabled = 0 AND policy = 0 AND origin IS NULL)
        OR (revision > 0 AND policy > 0 AND origin IS NOT NULL AND length(origin) > 0))
);
INSERT INTO connect_settings(slot, enabled, origin, policy, revision) VALUES (1, 0, NULL, 0, 0);
