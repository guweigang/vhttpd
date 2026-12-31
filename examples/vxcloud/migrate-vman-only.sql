-- Apply with psql -v ON_ERROR_STOP=1 after backing up and draining writes.
-- Migrate ownership with the previous release before cutover. Never guess by email.
BEGIN;
LOCK TABLE wcp_users, wcp_vman_links, wcp_vman_accounts IN SHARE ROW EXCLUSIVE MODE;
DO $migration$
BEGIN
  IF EXISTS (
    SELECT u.user_id FROM wcp_users u
    LEFT JOIN wcp_vman_links l ON l.user_id=u.user_id
    WHERE u.status='active' GROUP BY u.user_id HAVING count(l.subject_hash)<>1
  ) OR EXISTS (
    SELECT 1 FROM wcp_vman_links l LEFT JOIN wcp_users u USING(user_id)
    WHERE u.user_id IS NULL OR l.subject_hash !~ '^[0-9a-f]{64}$'
  ) OR EXISTS (
    SELECT 1 FROM wcp_vman_accounts a LEFT JOIN wcp_vman_links l USING(user_id)
    WHERE l.user_id IS NULL
  ) THEN
    RAISE EXCEPTION 'VMan ownership must be resolved before cutover';
  END IF;
END
$migration$;
CREATE UNIQUE INDEX IF NOT EXISTS wcp_vman_links_user_unique ON wcp_vman_links(user_id);
ALTER TABLE wcp_users ALTER COLUMN email DROP NOT NULL;
DO $migration$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns
    WHERE table_schema=current_schema() AND table_name='wcp_users' AND column_name='password_salt') THEN
    ALTER TABLE wcp_users ALTER COLUMN password_salt DROP NOT NULL,
      ALTER COLUMN password_hash DROP NOT NULL;
  END IF;
END
$migration$;
-- Retain all previous data including addresses for rollback. vxvm_ sessions
-- are distinct from legacy vxcs_ sessions. Never touch project access tokens.
COMMIT;
