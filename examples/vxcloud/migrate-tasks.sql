-- Additive 0.8 task queue. Apply before enabling the scheduler.
CREATE TABLE IF NOT EXISTS wcp_tasks (
  project_id VARCHAR(128) NOT NULL,
  env_id VARCHAR(128) NOT NULL,
  task_id VARCHAR(64) NOT NULL,
  function_name VARCHAR(64) NOT NULL,
  release_id VARCHAR(64) NOT NULL,
  payload_enc TEXT NOT NULL,
  spec_hash VARCHAR(64) NOT NULL,
  task_state VARCHAR(16) NOT NULL,
  cron_expr VARCHAR(128) NOT NULL DEFAULT '',
  utc_offset INT NOT NULL DEFAULT 0,
  max_retries INT NOT NULL DEFAULT 0,
  retry_count INT NOT NULL DEFAULT 0,
  scheduled_ms BIGINT NOT NULL DEFAULT 0,
  started_ms BIGINT NOT NULL DEFAULT 0,
  wait_ms BIGINT NOT NULL DEFAULT 0,
  duration_ms BIGINT NOT NULL DEFAULT 0,
  interval_sec INT NOT NULL,
  due_ms BIGINT NOT NULL,
  created_ms BIGINT NOT NULL,
  updated_ms BIGINT NOT NULL,
  revision VARCHAR(64) NOT NULL,
  lease_until BIGINT NOT NULL DEFAULT 0,
  attempts INT NOT NULL DEFAULT 0,
  last_request VARCHAR(64) NOT NULL DEFAULT '',
  last_error VARCHAR(64) NOT NULL DEFAULT '',
  PRIMARY KEY (project_id,env_id,task_id)
);
CREATE INDEX IF NOT EXISTS wcp_tasks_due ON wcp_tasks (task_state,due_ms,task_id);
CREATE INDEX IF NOT EXISTS wcp_tasks_lease ON wcp_tasks (task_state,lease_until);
CREATE INDEX IF NOT EXISTS wcp_tasks_page ON wcp_tasks (project_id,env_id,created_ms DESC,task_id);

CREATE TABLE IF NOT EXISTS wcp_task_turns (
  owner_id VARCHAR(128) PRIMARY KEY,
  served_ms BIGINT NOT NULL
);
