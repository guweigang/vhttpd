-- PollyDB. Before running, verify ownership of all active users and back up
-- the stopped database. Preserve old rows and credential columns for rollback.
ALTER TABLE wcp_users ALTER email DROP NOT NULL;
ALTER TABLE wcp_users ALTER password_salt DROP NOT NULL;
ALTER TABLE wcp_users ALTER password_hash DROP NOT NULL;
ALTER TABLE wcp_vman_links ADD CONSTRAINT wcp_vman_links_user_unique UNIQUE (user_id);
