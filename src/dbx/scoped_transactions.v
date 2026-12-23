module dbx

import os
import provider
import rand
import sync

// These pools are reachable only from an explicitly opted-in Unix DB gateway.
// All catalogs use the resource's fixed endpoint and credential.
@[heap]
pub struct ScopedTransactions {
mut:
	mu      sync.Mutex
	catalog map[string]&ScopedCatalog
	clock   u64
}

@[heap]
struct ScopedCatalog {
	db    &AsyncDatabase @[required]
	owner &PoolOwner     @[required]
mut:
	inflight int
	last     u64
}

fn valid_scope(req Request) bool {
	return req.database.len in 1 .. 64 && req.database.bytes().all(it.is_alnum() || it in [
		`_`,
		`.`,
		`-`,
	])
		&& req.database_oid.len in 1 .. 21 && req.database_oid.bytes().all(it.is_digit())
		&& req.branch.len in 1 .. 101 && req.branch.bytes().all(it.is_alnum() || it in [
		`_`,
		`.`,
		`-`,
		`/`,
	])
}

fn (mut pools ScopedTransactions) acquire(req Request, settings provider.DbRuntimeSettings) !&ScopedCatalog {
	pools.mu.@lock()
	defer { pools.mu.unlock() }
	key := req.database + ':' + req.database_oid
	pools.clock++
	if mut entry := pools.catalog[key] {
		if !entry.owner.unavailable() {
			entry.inflight++
			entry.last = pools.clock
			return entry
		}
		if req.op != 'begin' || entry.inflight > 0 || entry.db.has_transactions() {
			return error('scoped_database_pool_recovering')
		}
		pools.catalog.delete(key)
		entry.db.close()
		entry.owner.close()
	}
	if req.op != 'begin' { return error('invalid_scoped_transaction') }
	if pools.catalog.len >= 6 {
		mut oldest := pools.clock
		mut victim := ''
		for id, entry in pools.catalog {
			if entry.inflight == 0 && entry.last < oldest && !entry.db.has_transactions() {
				oldest = entry.last
				victim = id
			}
		}
		mut entry := pools.catalog[victim] or { return error('scoped_database_pool_busy') }
		pools.catalog.delete(victim)
		entry.db.close()
		entry.owner.close()
	}
	mut owner := &PoolOwner{}
	mut db := AsyncDatabase.new(AsyncDatabaseAccess{
		settings:  provider.DbRuntimeSettings{ ...settings, database: req.database }
		owner:     owner
		scoped:    true
		id_prefix: rand.uuid_v4() + ':'
	})
	db.start_transaction_sweeper()
	entry := &ScopedCatalog{ db: db, owner: owner, inflight: 1, last: pools.clock }
	pools.catalog[key] = entry
	return entry
}

pub fn (mut pools ScopedTransactions) run(req Request, settings provider.DbRuntimeSettings) !Response {
	enabled := if req.mode == 'db_scoped_write' {
		settings.scoped_writes
	} else {
		settings.scoped_reads
	}
	if !enabled || settings.driver != 'pgsql' || !valid_scope(req) {
		return error('scoped_database_unavailable')
	}
	if req.commit_message != '' && (req.mode != 'db_scoped_write' || req.op != 'commit'
		|| req.commit_message.len > 65536 || req.commit_message.contains_u8(0)) {
		return error('invalid_scoped_commit_message')
	}
	if req.op !in ['begin', 'query', 'commit', 'rollback'] {
		return error('invalid_scoped_transaction')
	}
	if req.op == 'begin' {
		$if !windows {
			parent := os.stat(os.dir(settings.socket))!
			if parent.uid != u32(os.getuid()) || parent.mode & 0o077 != 0 {
				return error('scoped_database_requires_private_socket_directory')
			}
		} $else {
			return error('scoped_database_requires_unix_socket')
		}
		if req.session_id != '' || req.timeout_ms < 1 || req.timeout_ms > 15000 {
			return error('invalid_scoped_transaction')
		}
	} else if req.op !in ['query', 'commit', 'rollback'] || req.session_id == '' {
		return error('invalid_scoped_transaction')
	}
	mut entry := pools.acquire(req, settings)!
	defer {
		pools.mu.@lock()
		entry.inflight--
		pools.mu.unlock()
	}
	return entry.db.run(req, fn () bool { return false })!
}

pub fn (mut pools ScopedTransactions) close() {
	pools.mu.@lock()
	mut entries := pools.catalog.values()
	pools.catalog.clear()
	pools.mu.unlock()
	for mut entry in entries {
		entry.db.close()
		entry.owner.close()
	}
}
