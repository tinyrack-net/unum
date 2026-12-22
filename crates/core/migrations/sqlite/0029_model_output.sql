ALTER TABLE model_catalog ADD COLUMN output_limit BIGINT CHECK (output_limit > 0);
