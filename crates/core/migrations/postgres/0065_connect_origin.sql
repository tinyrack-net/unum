-- Build-time defaults never select an operator override. Remember required key
-- material even across repeated switches before the next activation.
ALTER TABLE connect_settings ADD COLUMN custom_origin BIGINT NOT NULL DEFAULT 0 CHECK (custom_origin IN (0,1));
ALTER TABLE connect_settings ADD COLUMN restore_keys BIGINT NOT NULL DEFAULT 0 CHECK (restore_keys IN (0,1));

-- Each singleton consumes the explicit disabled origin revision once. Ordinary
-- updates cannot clear an identity or replay a consumed registration PUT.
ALTER TABLE connect_settings ADD COLUMN origin_revision BIGINT NOT NULL DEFAULT 0;
ALTER TABLE connect_identity ADD COLUMN origin_revision BIGINT NOT NULL DEFAULT 0;
ALTER TABLE connect_registration ADD COLUMN origin_revision BIGINT NOT NULL DEFAULT 0;

DROP TRIGGER connect_identity_no_reset ON connect_identity;
CREATE OR REPLACE FUNCTION prevent_connect_identity_reset() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' OR ((OLD.state <> 'fresh' AND NEW.state <> OLD.state OR NEW.origin_revision <> OLD.origin_revision)
    AND NOT (OLD.state IN ('fresh','ready') AND NEW.state = 'fresh' AND length(NEW.sealed) = 0
        AND NEW.origin_revision > OLD.origin_revision
        AND EXISTS (SELECT 1 FROM connect_settings WHERE slot=1 AND enabled=0
                    AND custom_origin=1 AND revision=connect_settings.origin_revision AND revision=NEW.origin_revision))) THEN
        RAISE EXCEPTION 'cannot reset Connect identity';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER connect_identity_no_reset BEFORE UPDATE ON connect_identity
FOR EACH ROW EXECUTE FUNCTION prevent_connect_identity_reset();

DROP TRIGGER connect_registration_immutable ON connect_registration;
CREATE OR REPLACE FUNCTION protect_connect_registration() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' OR ((length(OLD.sealed) <> 0 OR NEW.origin_revision <> OLD.origin_revision)
    AND NOT (NEW.generation = '' AND length(NEW.sealed) = 0
        AND NEW.origin_revision > OLD.origin_revision
        AND EXISTS (SELECT 1 FROM connect_settings WHERE slot=1 AND enabled=0
                    AND custom_origin=1 AND revision=connect_settings.origin_revision AND revision=NEW.origin_revision))) THEN
        RAISE EXCEPTION 'Connect registration is immutable';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER connect_registration_immutable BEFORE UPDATE OR DELETE ON connect_registration
FOR EACH ROW EXECUTE FUNCTION protect_connect_registration();
