-- The first profile used bare site origins. Give it the same namespace as every
-- other profile, so it can be renamed and deleted like them.
UPDATE secrets SET origin = 'profile:default:' || origin
WHERE kind = 'browser_state' AND origin LIKE 'https://%';
