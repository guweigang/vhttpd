BEGIN;
CREATE TABLE IF NOT EXISTS wcp_function_budget (
  project_id VARCHAR(64) NOT NULL,
  env_id VARCHAR(64) NOT NULL,
  minute_ms BIGINT NOT NULL,
  calls BIGINT NOT NULL,
  event_bytes BIGINT NOT NULL,
  revision VARCHAR(64) NOT NULL,
  PRIMARY KEY (project_id,env_id)
);
CREATE INDEX IF NOT EXISTS wcp_logs_request_idx ON wcp_function_logs (env_id,request_id);
ALTER TABLE wcp_function_logs ADD COLUMN trace_json TEXT;
COMMIT;
