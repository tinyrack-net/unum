-- NULL identifies a local password session, including all pre-OIDC devices.
ALTER TABLE sessions ADD COLUMN identity_hash TEXT;
INSERT INTO settings (key, value) SELECT 'setup_completed', 'true'
WHERE EXISTS (SELECT 1 FROM settings WHERE key = 'admin_password_hash')
AND EXISTS (SELECT 1 FROM settings WHERE key = 'llm');
