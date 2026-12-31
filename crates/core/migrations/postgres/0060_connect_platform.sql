-- Freeze the original client label before sessions.name becomes editable.
-- This is an unverified display hint, never an authorization input.
ALTER TABLE connect_devices ADD COLUMN platform TEXT CHECK (platform IN ('android', 'ios'));
UPDATE connect_devices SET platform = (
    SELECT CASE s.name WHEN 'Android' THEN 'android' WHEN 'iOS' THEN 'ios' END
    FROM sessions s WHERE s.id=connect_devices.session_id AND s.owner_id=connect_devices.owner_id
);
