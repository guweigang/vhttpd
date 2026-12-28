-- vxcloud PostgreSQL Schema (Control Plane wcp_* + Compatible Cloud Data Plane wcf_*)
-- Apply explicitly to the PostgreSQL database before starting vxcloud.

-- ============================================================================
-- 1. Control Plane Tables (wcp_*)
-- ============================================================================

CREATE TABLE IF NOT EXISTS wcp_invite_codes (
  code VARCHAR(64) PRIMARY KEY,
  max_uses INT NOT NULL DEFAULT 1 CHECK (max_uses > 0),
  used_count INT NOT NULL DEFAULT 0 CHECK (used_count >= 0),
  note VARCHAR(256) NOT NULL DEFAULT '',
  expires_ms BIGINT NOT NULL DEFAULT 0,
  created_ms BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS wcp_users (
  user_id VARCHAR(64) PRIMARY KEY,
  email VARCHAR(256) NOT NULL UNIQUE,
  display_name VARCHAR(128) NOT NULL DEFAULT '',
  password_salt VARCHAR(64) NOT NULL,
  password_hash VARCHAR(128) NOT NULL,
  role VARCHAR(32) NOT NULL DEFAULT 'developer',
  invite_code VARCHAR(64) NOT NULL DEFAULT '',
  status VARCHAR(32) NOT NULL DEFAULT 'active',
  created_ms BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS wcp_vman_links (
  subject_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS wcp_vman_accounts (
  user_id TEXT PRIMARY KEY,
  account_label TEXT NOT NULL,
  binding_id TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS wcp_console_sessions (
  token_hash VARCHAR(64) PRIMARY KEY,
  user_id VARCHAR(64) NOT NULL REFERENCES wcp_users(user_id) ON DELETE CASCADE,
  expires_ms BIGINT NOT NULL,
  created_ms BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS wcp_console_sessions_user_idx ON wcp_console_sessions (user_id);

CREATE TABLE IF NOT EXISTS wcp_access_tokens (
  token_id VARCHAR(64) PRIMARY KEY,
  token_hash VARCHAR(64) NOT NULL UNIQUE,
  user_id VARCHAR(64) NOT NULL REFERENCES wcp_users(user_id) ON DELETE CASCADE,
  name VARCHAR(128) NOT NULL DEFAULT 'workbench',
  scopes VARCHAR(256) NOT NULL DEFAULT 'envs,deploy,rollback,vars,logs,takeover',
  expires_ms BIGINT NOT NULL DEFAULT 0,
  revoked_ms BIGINT NOT NULL DEFAULT 0,
  last_used_ms BIGINT NOT NULL DEFAULT 0,
  created_ms BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS wcp_access_tokens_user_idx ON wcp_access_tokens (user_id);

CREATE TABLE IF NOT EXISTS wcp_projects (
  project_id VARCHAR(64) PRIMARY KEY,
  owner_user_id VARCHAR(64) NOT NULL REFERENCES wcp_users(user_id) ON DELETE CASCADE,
  name VARCHAR(128) NOT NULL,
  description VARCHAR(512) NOT NULL DEFAULT '',
  created_ms BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS wcp_projects_owner_idx ON wcp_projects (owner_user_id);

CREATE TABLE IF NOT EXISTS wcp_envs (
  env_id VARCHAR(64) PRIMARY KEY,
  project_id VARCHAR(64) NOT NULL REFERENCES wcp_projects(project_id) ON DELETE CASCADE,
  name VARCHAR(64) NOT NULL,
  wx_app_id VARCHAR(128) NOT NULL DEFAULT '',
  wx_app_secret_enc TEXT NOT NULL DEFAULT '',
  active_release_id VARCHAR(64) NOT NULL DEFAULT '',
  status VARCHAR(32) NOT NULL DEFAULT 'active',
  config_json JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_ms BIGINT NOT NULL,
  updated_ms BIGINT NOT NULL,
  UNIQUE (project_id, name)
);
CREATE INDEX IF NOT EXISTS wcp_envs_project_idx ON wcp_envs (project_id);

CREATE TABLE IF NOT EXISTS wcp_env_vars (
  env_id VARCHAR(64) NOT NULL REFERENCES wcp_envs(env_id) ON DELETE CASCADE,
  var_key VARCHAR(128) NOT NULL,
  value_enc TEXT NOT NULL,
  is_secret BOOLEAN NOT NULL DEFAULT FALSE,
  updated_ms BIGINT NOT NULL,
  PRIMARY KEY (env_id, var_key)
);

CREATE TABLE IF NOT EXISTS wcp_releases (
  release_id VARCHAR(64) PRIMARY KEY,
  env_id VARCHAR(64) NOT NULL REFERENCES wcp_envs(env_id) ON DELETE CASCADE,
  artifact_sha256 VARCHAR(64) NOT NULL,
  manifest_json JSONB NOT NULL DEFAULT '{}'::jsonb,
  note VARCHAR(256) NOT NULL DEFAULT '',
  status VARCHAR(32) NOT NULL DEFAULT 'ready',
  deployed_by VARCHAR(64) NOT NULL,
  created_ms BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS wcp_releases_env_idx ON wcp_releases (env_id, created_ms DESC);

CREATE TABLE IF NOT EXISTS wcp_function_logs (
  log_id VARCHAR(64) PRIMARY KEY,
  env_id VARCHAR(64) NOT NULL,
  function_name VARCHAR(128) NOT NULL,
  request_id VARCHAR(128) NOT NULL,
  open_id VARCHAR(128) NOT NULL DEFAULT '',
  status INT NOT NULL,
  duration_ms INT NOT NULL,
  error_code VARCHAR(64) NOT NULL DEFAULT '',
  message TEXT NOT NULL DEFAULT '',
  created_ms BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS wcp_function_logs_env_idx ON wcp_function_logs (env_id, created_ms DESC);

-- ============================================================================
-- 2. Compatible Cloud Data Plane Tables (wcf_*)
--    app_id stores vxcloud project_id; env_id stores vxcloud env_id.
--    Schema stays 100% compatible with examples/wechat-cloud-functions.
-- ============================================================================

CREATE TABLE IF NOT EXISTS wcf_users (
  user_id VARCHAR(64) PRIMARY KEY,
  app_id VARCHAR(128) NOT NULL,
  open_id VARCHAR(128) NOT NULL,
  union_id VARCHAR(128) NOT NULL,
  display_name VARCHAR(128) NOT NULL
);

CREATE TABLE IF NOT EXISTS wcf_sessions (
  token_hash VARCHAR(64) PRIMARY KEY,
  app_id VARCHAR(128) NOT NULL,
  user_id VARCHAR(64) NOT NULL,
  open_id VARCHAR(128) NOT NULL,
  union_id VARCHAR(128) NOT NULL,
  expires_ms BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS wcf_documents (
  app_id VARCHAR(128) NOT NULL,
  env_id VARCHAR(128) NOT NULL,
  collection_name VARCHAR(128) NOT NULL,
  doc_id VARCHAR(128) NOT NULL,
  body JSONB NOT NULL CHECK (jsonb_typeof(body) = 'object'),
  PRIMARY KEY (app_id, env_id, collection_name, doc_id),
  CHECK (body ? '_id' AND jsonb_typeof(body->'_id') = 'string' AND body->>'_id' = doc_id)
);
CREATE INDEX IF NOT EXISTS wcf_documents_body_idx ON wcf_documents USING GIN (body);

CREATE TABLE IF NOT EXISTS wcf_files (
  app_id VARCHAR(128) NOT NULL,
  env_id VARCHAR(128) NOT NULL,
  file_id VARCHAR(64) NOT NULL,
  owner_id VARCHAR(128) NOT NULL,
  cloud_path TEXT NOT NULL,
  object_key VARCHAR(32) NOT NULL,
  size_bytes BIGINT NOT NULL,
  sha256 VARCHAR(64) NOT NULL,
  PRIMARY KEY (app_id, env_id, file_id)
);
