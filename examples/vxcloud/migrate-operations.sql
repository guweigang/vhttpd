-- Additive 0.5 operations schema. Apply before switching the application.
CREATE TABLE IF NOT EXISTS wcp_backup_policies (
  env_id VARCHAR(64) PRIMARY KEY REFERENCES wcp_envs(env_id) ON DELETE CASCADE,
  interval_hours INT NOT NULL,
  keep_count INT NOT NULL,
  keep_days INT NOT NULL,
  next_ms BIGINT NOT NULL,
  lease_id VARCHAR(64) NOT NULL DEFAULT '',
  lease_until BIGINT NOT NULL DEFAULT 0,
  last_success_ms BIGINT NOT NULL DEFAULT 0,
  last_error VARCHAR(64) NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS wcp_backup_due_idx ON wcp_backup_policies (next_ms);

CREATE TABLE IF NOT EXISTS wcp_operation_audit (
  event_id VARCHAR(64) PRIMARY KEY,
  env_id VARCHAR(64) NOT NULL,
  project_id VARCHAR(64) NOT NULL,
  actor_id VARCHAR(64) NOT NULL,
  channel VARCHAR(16) NOT NULL,
  action VARCHAR(64) NOT NULL,
  target VARCHAR(256) NOT NULL,
  request_id VARCHAR(128) NOT NULL,
  outcome VARCHAR(16) NOT NULL,
  error_code VARCHAR(64) NOT NULL DEFAULT '',
  created_ms BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS wcp_operation_audit_idx ON wcp_operation_audit (env_id, created_ms DESC);
