-- Keep automation IDs stable for scheduled tasks and manifest references.
-- Move only colliding views (including history) to fresh, ungranted IDs.
ALTER TABLE pods RENAME TO capsule_projects;
ALTER TABLE pod_history RENAME TO capsule_history;
ALTER TABLE pod_ids RENAME TO capsule_ids;
ALTER TABLE capsule_history ADD COLUMN has_view BIGINT NOT NULL DEFAULT 1 CHECK (has_view IN (0,1));
ALTER TABLE capsule_projects ADD COLUMN has_view BIGINT NOT NULL DEFAULT 1 CHECK (has_view IN (0,1));
ALTER TABLE capsule_projects ADD COLUMN agent_tools BIGINT NOT NULL DEFAULT 0 CHECK (agent_tools IN (0,1));
ALTER TABLE capsule_projects ADD COLUMN epoch TEXT NOT NULL DEFAULT '';
CREATE TEMP TABLE capsule_conflicts AS
 SELECT id, 'v' || substr(replace(gen_random_uuid()::text,'-',''),1,24) AS fresh FROM capsule_projects WHERE id IN (SELECT name FROM capsules);
INSERT INTO capsule_ids SELECT fresh FROM capsule_conflicts;
INSERT INTO capsule_projects(id,title,code,files,revision,generation,storage,db_image)
 SELECT fresh,title,code,files,revision+1,generation,storage,db_image FROM capsule_projects p JOIN capsule_conflicts m ON p.id=m.id;
UPDATE capsule_history SET id=(SELECT fresh FROM capsule_conflicts m WHERE m.id=capsule_history.id)
 WHERE id IN (SELECT id FROM capsule_conflicts);
DELETE FROM capsule_projects WHERE id IN (SELECT id FROM capsule_conflicts);
DROP TABLE capsule_conflicts;
INSERT INTO capsule_projects(id,title,code,files,revision,storage,has_view,agent_tools,epoch)
 SELECT name,name,'',COALESCE((SELECT json_object_agg(path,content)::text FROM capsule_files WHERE capsule=name),'{}'),revision,storage,0,1,generation FROM capsules;
DROP TABLE capsule_files;
DROP TABLE capsules;
