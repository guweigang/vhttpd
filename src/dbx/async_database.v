module dbx

import provider
import sync
import json2 as json

$if enable_db ? {
	import time
}

// Plain V capability: no QuickJS pointers or values may cross into a worker.
pub struct AsyncDatabaseAccess {
pub:
	settings provider.DbRuntimeSettings
	owner    &PoolOwner = &PoolOwner{}
	scoped bool
	id_prefix string
}

@[heap]
pub struct AsyncDatabase {
	access AsyncDatabaseAccess
mut:
	mu           sync.Mutex
	closed       bool
	sweeper_started bool
	next_id      u64
	transactions map[string]&AsyncDatabaseTransaction
}

@[heap]
struct AsyncDatabaseTransaction {
	lease    &ConnectionLease @[required]
	deadline i64
	branch string
	scope_mode string
mut:
	mu     sync.Mutex
	closed bool
}

pub fn AsyncDatabase.new(access AsyncDatabaseAccess) &AsyncDatabase {
	return &AsyncDatabase{ access: access }
}

pub fn (mut database AsyncDatabase) start_transaction_sweeper() {
	$if enable_db ? {
		database.mu.@lock()
		if database.closed || database.sweeper_started {
			database.mu.unlock()
			return
		}
		database.sweeper_started = true
		database.mu.unlock()
		spawn database.sweep_transactions()
	}
}

$if enable_db ? {
	fn (mut database AsyncDatabase) sweep_transactions() {
		for !database.is_closed() {
			time.sleep(100 * time.millisecond)
			if database.is_closed() { return }
			database.expire_transactions()
		}
	}
}

pub fn (mut database AsyncDatabase) run_json(request string, cancelled fn () bool) !string {
	req := json.decode[Request](request)!
	mut wire := PgJsonOutput{enabled: true}
	response := database.run_inner(req, cancelled, mut wire)!
	if wire.body != '' { return wire.body }
	return json.encode(response)
}

fn (mut database AsyncDatabase) has_transactions() bool {
	database.mu.@lock()
	defer { database.mu.unlock() }
	return database.transactions.len > 0
}

pub fn (mut database AsyncDatabase) is_closed() bool {
	database.mu.@lock()
	defer { database.mu.unlock() }
	return database.closed
}

// Call off the JS lane. Closing a lane never closes the application's pool.
pub fn (mut database AsyncDatabase) close() {
	database.mu.@lock()
	database.closed = true
	mut entries := database.transactions.values()
	database.transactions.clear()
	database.mu.unlock()
	$if enable_db ? {
		for mut tx in entries {
			tx.mu.@lock()
			tx.finish(false) or {}
			tx.mu.unlock()
		}
	}
}

// Network-backed users may disappear after BEGIN without sending rollback.
// Do not wait on executing native SQL; its owning lease remains exclusive.
pub fn (mut database AsyncDatabase) expire_transactions() {
	$if enable_db ? {
		database.mu.@lock()
		mut entries := database.transactions.clone()
		database.mu.unlock()
		for id, mut tx in entries {
			if !tx.mu.try_lock() { continue }
			if !tx.closed && tx.deadline > 0 && time.sys_mono_now() >= tx.deadline {
				tx.finish(false) or {}
				tx.mu.unlock()
				database.forget(id)
			} else { tx.mu.unlock() }
		}
	}
}

// Blocking native driver calls run only on background workers. Cancellation is
// logical: an executing SQL statement is not interrupted, and its lease stays
// reserved until the driver returns. Never retry SQL automatically.
pub fn (mut database AsyncDatabase) run(req Request, cancelled fn () bool) !Response {
	mut wire := PgJsonOutput{}
	return database.run_inner(req, cancelled, mut wire)!
}

fn (mut database AsyncDatabase) run_inner(req Request, cancelled fn () bool, mut wire PgJsonOutput) !Response {
	$if enable_db ? {
		stop := fn [mut database, cancelled] () bool { return cancelled() || database.is_closed() }
		if stop() { return error('db_cancelled') }
		settings := database.access.settings
		if !settings.enabled { return error('database_disabled') }
		if req.op !in ['query', 'execute', 'begin', 'commit', 'rollback'] {
			return error('unsupported_db_operation')
		}
		if req.session_id != '' {
			database.mu.@lock()
			mut tx := database.transactions[req.session_id] or {
				database.mu.unlock()
				return error('invalid_transaction')
			}
			database.mu.unlock()
			for !tx.mu.try_lock() {
				if stop() { return error('db_cancelled') }
				time.sleep(time.millisecond)
			}
			defer { tx.mu.unlock() }
			if tx.closed { return error('transaction_closed') }
			if stop() || (tx.deadline > 0 && time.sys_mono_now() >= tx.deadline) {
				tx.finish(false) or {}
				database.forget(req.session_id)
				return error('db_cancelled')
			}
			if database.access.scoped && (tx.branch != req.branch || tx.scope_mode != req.mode) {
				return error('scoped_transaction_mismatch')
			}
			if req.op in ['commit', 'rollback'] {
				defer { database.forget(req.session_id) }
				tx.finish_with_message(req.op == 'commit', if database.access.scoped { req.commit_message } else { '' })!
				return Response{ ok: true, driver: settings.driver }
			}
			started := if req.timing { time.sys_mono_now() } else { i64(0) }
			result := if database.access.scoped {
				scoped_database_query(mut tx.lease, req)
			} else {
				async_database_query(mut tx.lease, req, settings.driver)
			} or {
				tx.finish(false) or {}
				database.forget(req.session_id)
				return err
			}
			if stop() {
				tx.finish(false) or {}
				database.forget(req.session_id)
				return error('db_cancelled')
			}
			if req.timing {
				return Response{ ...result, timings: ResponseTimings{
					statement_us: (time.sys_mono_now() - started) / time.microsecond
				} }
			}
			return result
		}
		if req.op in ['commit', 'rollback'] { return error('missing_transaction') }
		profile_start := pg_clock()
		pool_started := if req.timing { time.sys_mono_now() } else { i64(0) }
		mut owner := database.access.owner
		owner.ensure(settings, PoolFactory.native())!
		if stop() { return error('db_cancelled') }
		mut lease := owner.acquire_until(stop)!
		leased_at := if req.timing { time.sys_mono_now() } else { i64(0) }
		if req.op == 'begin' {
			if database.access.scoped {
				lease.execute('SWITCH BRANCH "' + req.branch + '"', []) or {
					async_database_discard(mut lease)
					return err
				}
				begin_scoped_transaction(mut lease, req) or {
					failure := err
					lease.rollback() or {
						lease.quarantine()
						return failure
					}
					lease.release_to_pool()
					return failure
				}
			} else {
				lease.begin() or {
					async_database_discard(mut lease)
					return err
				}
			}
			database.mu.@lock()
			database.next_id++
			id := database.access.id_prefix + database.next_id.str()
			mut tx := &AsyncDatabaseTransaction{
				lease:    lease
				branch: req.branch
				scope_mode: req.mode
				deadline: if req.timeout_ms > 0 {
					time.sys_mono_now() + i64(req.timeout_ms) * time.millisecond
				} else {
					i64(0)
				}
			}
			if database.closed || cancelled() || database.transactions.len >= 32 {
				database.mu.unlock()
				tx.finish(false) or {}
				return error('database_closed_cancelled_or_transaction_limit')
			}
			database.transactions[id] = tx
			database.mu.unlock()
			if req.timing {
				return Response{ ok: true, driver: settings.driver, session_id: id, timings: ResponseTimings{
					pool_acquire_us: (leased_at - pool_started) / time.microsecond
					branch_setup_us: (time.sys_mono_now() - leased_at) / time.microsecond
				} }
			}
			return Response{ ok: true, driver: settings.driver, session_id: id }
		}
		if wire.enabled && !database.access.scoped && settings.driver == 'pgsql' && req.op == 'query' {
			acquired := pg_clock()
			raw := lease.pg_result(req) or {
				if is_connection_lost_error(err.msg()) {
					async_database_discard(mut lease)
				} else {
					lease.release_to_pool()
				}
				return err
			}
			received := pg_clock()
			lease.release_to_pool()
			wire.body = pg_result_json(raw)
			$if pg_profile ? {
				if raw.rows.len >= 128 {
					eprintln('pg_client rows=${raw.rows.len} pool_us=${(acquired-profile_start)/1000} driver_us=${(received-acquired)/1000} convert_us=${(pg_clock()-received)/1000}')
				}
			}
			return Response{ok: true}
		}
		result := async_database_query(mut lease, req, settings.driver) or {
			if is_connection_lost_error(err.msg()) {
				async_database_discard(mut lease)
			} else {
				lease.release_to_pool()
			}
			return err
		}
		lease.release_to_pool()
		return result
	} $else {
		return error('database_not_compiled')
	}
}

fn (mut database AsyncDatabase) forget(id string) {
	database.mu.@lock()
	database.transactions.delete(id)
	database.mu.unlock()
}

$if enable_db ? {
	fn begin_scoped_transaction(mut lease ConnectionLease, req Request) ! {
		lease.execute(if req.mode == 'db_scoped_read' { 'BEGIN READ ONLY' } else { 'BEGIN' }, [])!
		identity := lease.query('SELECT oid AS "ctx_oid" FROM pg_catalog.pg_database WHERE datname = current_database() AND datname = $1',
			[req.database])!
		if identity.rows.len != 1 || identity.rows[0]['ctx_oid'] != req.database_oid {
			return error('scoped_database_identity_changed')
		}
	}

	fn scoped_database_query(mut lease ConnectionLease, req Request) !Response {
		words := req.sql_text.trim_space().split_any(' \t\r\n')
		verb := (words[0] or { '' }).to_upper_ascii()
		object := (words[1] or { '' }).to_upper_ascii()
		if req.mode == 'db_scoped_read' && verb != 'SELECT' { return error('scoped_read_requires_select') }
		allowed := match verb {
			'SELECT', 'INSERT', 'UPDATE', 'DELETE' { true }
			'CREATE', 'DROP' { object in ['TABLE', 'SCHEMA', 'INDEX', 'BRANCH'] }
			'ALTER' { object == 'TABLE' }
			'MERGE' { object == 'BRANCH' }
			'REVERT' { object == 'COMMIT' }
			else { false }
		}
		if !allowed { return error('unsupported_scoped_statement') }
		// The extended protocol rejects multiple statements in one query.
		result := lease.query_extended(req.sql_text, req.params)!
		return Response.query_result('pgsql', result, req.session_id)
	}

	fn async_database_query(mut lease ConnectionLease, req Request, driver string) !Response {
		return match req.op {
			'query' {
				Response.query_result(driver, lease.query(req.sql_text, req.params)!, req.session_id)
			}
			'execute' {
				Response.exec_result(driver, lease.execute(req.sql_text, req.params)!, req.session_id)
			}
			else { return error('unsupported_db_operation') }
		}
	}

	fn async_database_discard(mut lease ConnectionLease) {
		if mut conn := lease.retire() {
			driver := conn.driver
			lease.close_connection(mut conn)
			if driver == 'mysql' { lease.refill_pool() or {} }
		}
	}

	fn commit_scoped_message(mut lease ConnectionLease, message string) ! {
		if message == '' {
			lease.commit()!
		} else {
			lease.query_extended('COMMIT MESSAGE $1', [message])!
		}
	}

	// Caller holds tx.mu; a connection cannot be reused before rollback/reset.
	fn (mut tx AsyncDatabaseTransaction) finish(commit bool) ! {
		tx.finish_with_message(commit, '')!
	}

	fn (mut tx AsyncDatabaseTransaction) finish_with_message(commit bool, message string) ! {
		if tx.closed { return }
		tx.closed = true
		if commit {
			commit_scoped_message(mut tx.lease, message) or {
				failure := err
				// A failed COMMIT can leave a pooled PostgreSQL handle in
				// an aborted transaction. Clean it before returning the lease.
				tx.lease.rollback() or {
					if tx.scope_mode != '' {
						tx.lease.quarantine()
					} else {
						async_database_discard(mut tx.lease)
					}
					return failure
				}
				async_database_discard(mut tx.lease)
				return failure
			}
		} else {
			tx.lease.rollback() or {
				if tx.scope_mode != '' {
					tx.lease.quarantine()
				} else {
					async_database_discard(mut tx.lease)
				}
				return err
			}
		}
		mut conn := tx.lease.retire() or { return }
		conn.reset_for_pool() or {
			driver := conn.driver
			tx.lease.close_connection(mut conn)
			if driver == 'mysql' { tx.lease.refill_pool() or {} }
			return err
		}
		tx.lease.return_connection(conn)
	}
}
