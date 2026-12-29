ALTER TABLE model_catalog ADD COLUMN input_limit BIGINT CHECK (input_limit > 0);
