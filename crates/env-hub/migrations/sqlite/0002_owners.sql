CREATE TABLE owned_environments (
    owner TEXT NOT NULL,
    name TEXT NOT NULL,
    token TEXT NOT NULL UNIQUE,
    record TEXT NOT NULL,
    PRIMARY KEY (owner, name)
);

INSERT INTO owned_environments (owner, name, token, record)
SELECT '00000000-0000-4000-8000-000000000001', name, json_extract(record, '$.token'), record
FROM environments;

DROP TABLE environments;
ALTER TABLE owned_environments RENAME TO environments;
