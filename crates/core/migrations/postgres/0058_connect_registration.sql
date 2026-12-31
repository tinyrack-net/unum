-- A nonempty envelope consumes the sole PUT authorization before network I/O.
-- Even a crash before send or a lost response permits only HEAD thereafter.
CREATE TABLE connect_registration (
    slot BIGINT PRIMARY KEY NOT NULL CHECK (slot = 1),
    generation TEXT NOT NULL,
    sealed BYTEA NOT NULL,
    CHECK ((generation = '' AND length(sealed) = 0)
        OR (length(generation) = 36 AND length(sealed) = 60))
);
INSERT INTO connect_registration(slot, generation, sealed) VALUES (1, '', ''::bytea);
CREATE FUNCTION protect_connect_registration() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' OR length(OLD.sealed) <> 0 THEN
        RAISE EXCEPTION 'Connect registration is immutable';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER connect_registration_immutable BEFORE UPDATE OR DELETE ON connect_registration
FOR EACH ROW EXECUTE FUNCTION protect_connect_registration();
