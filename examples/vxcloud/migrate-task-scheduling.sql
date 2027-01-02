-- One-time upgrade from alpha.2 only. Do not run on a fresh schema.
BEGIN;
ALTER TABLE wcp_tasks ADD COLUMN cron_expr VARCHAR(128) DEFAULT '';
ALTER TABLE wcp_tasks ADD COLUMN utc_offset INT DEFAULT 0;
ALTER TABLE wcp_tasks ADD COLUMN max_retries INT DEFAULT 0;
ALTER TABLE wcp_tasks ADD COLUMN retry_count INT DEFAULT 0;
ALTER TABLE wcp_tasks ADD COLUMN scheduled_ms BIGINT DEFAULT 0;
ALTER TABLE wcp_tasks ADD COLUMN started_ms BIGINT DEFAULT 0;
ALTER TABLE wcp_tasks ADD COLUMN wait_ms BIGINT DEFAULT 0;
ALTER TABLE wcp_tasks ADD COLUMN duration_ms BIGINT DEFAULT 0;

UPDATE wcp_tasks SET cron_expr='',utc_offset=0,max_retries=0,retry_count=0,
  scheduled_ms=due_ms,started_ms=0,wait_ms=0,duration_ms=0;
ALTER TABLE wcp_tasks ALTER COLUMN cron_expr SET NOT NULL;
ALTER TABLE wcp_tasks ALTER COLUMN utc_offset SET NOT NULL;
ALTER TABLE wcp_tasks ALTER COLUMN max_retries SET NOT NULL;
ALTER TABLE wcp_tasks ALTER COLUMN retry_count SET NOT NULL;
ALTER TABLE wcp_tasks ALTER COLUMN scheduled_ms SET NOT NULL;
ALTER TABLE wcp_tasks ALTER COLUMN started_ms SET NOT NULL;
ALTER TABLE wcp_tasks ALTER COLUMN wait_ms SET NOT NULL;
ALTER TABLE wcp_tasks ALTER COLUMN duration_ms SET NOT NULL;
CREATE TABLE IF NOT EXISTS wcp_task_turns (
  owner_id VARCHAR(128) PRIMARY KEY,
  served_ms BIGINT NOT NULL
);
COMMIT;
