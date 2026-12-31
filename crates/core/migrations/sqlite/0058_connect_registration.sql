-- A nonempty envelope consumes the sole PUT authorization before network I/O.
-- Even a crash before send or a lost response permits only HEAD thereafter.
CREATE TABLE connect_registration (
    slot BIGINT PRIMARY KEY NOT NULL CHECK (slot = 1),
    generation TEXT NOT NULL,
    sealed BLOB NOT NULL,
    CHECK ((generation = '' AND length(sealed) = 0)
        OR (length(generation) = 36 AND length(sealed) = 60))
);
INSERT INTO connect_registration(slot, generation, sealed) VALUES (1, '', X'');
CREATE TRIGGER connect_registration_immutable BEFORE UPDATE ON connect_registration
WHEN length(OLD.sealed) <> 0
BEGIN
    SELECT RAISE(ABORT, 'Connect registration is immutable');
END;
CREATE TRIGGER connect_registration_required BEFORE DELETE ON connect_registration
BEGIN
    SELECT RAISE(ABORT, 'Connect registration is required');
END;
