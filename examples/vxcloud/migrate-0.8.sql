-- Additive. Apply after schema-vxcloud-pgsql.sql before starting 0.8.
CREATE TABLE IF NOT EXISTS wcp_collection_access (
  project_id VARCHAR(128) NOT NULL,
  env_id VARCHAR(128) NOT NULL,
  collection_name VARCHAR(128) NOT NULL,
  access_mode VARCHAR(16) NOT NULL CHECK (access_mode IN ('write','read','deny')),
  revision VARCHAR(64) NOT NULL,
  PRIMARY KEY (project_id,env_id,collection_name)
);
CREATE INDEX IF NOT EXISTS wcp_logs_function_time_idx ON wcp_function_logs (env_id,function_name,created_ms DESC);
