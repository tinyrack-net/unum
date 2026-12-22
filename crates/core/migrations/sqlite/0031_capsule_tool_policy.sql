-- Keep the applied 0029 checksum; declared tools now use the normal tool policy.
ALTER TABLE capsule_projects DROP COLUMN agent_tools;
