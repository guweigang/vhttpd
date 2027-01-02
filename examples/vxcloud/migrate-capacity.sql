-- Serialize capacity-changing transactions within a single environment.
CREATE TABLE IF NOT EXISTS wcp_capacity_guard (
  project_id VARCHAR(64) NOT NULL,
  env_id VARCHAR(64) NOT NULL,
  kind VARCHAR(16) NOT NULL,
  revision VARCHAR(64) NOT NULL,
  PRIMARY KEY(project_id,env_id,kind)
);
