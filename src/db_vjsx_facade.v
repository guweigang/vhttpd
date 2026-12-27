module main

import dbx
import executor
import json2 as json
import net.unix
import time
import upstream.transport

// Optional EmbeddedHost capability. Credentials never enter JavaScript.
pub fn (mut app App) vjsx_database_backend(engine_id string) !executor.DatabaseBackend {
	view := app.pipeline_dispatch_view()
	if resource := view.plan.listener_resource(app.app_build_cfg.plan_listener_id, 'db') {
		if resource.options.strings['relay'] != '' {
			return app.relay_database_backend(resource)
		}
	}
	app.mu.@lock()
	if !app.transport.db.enabled {
		app.mu.unlock()
		return error('database_disabled')
	}
	access := dbx.AsyncDatabaseAccess{ settings: app.transport.db.settings(), owner: app.transport.db.pool_owner }
	app.mu.unlock()
	// Only expose explicitly bound database resources with private scoped gateways.
	mut gateways := map[string]string{}
	if engine := view.plan.engines[engine_id] {
		for reference in engine.resources {
			if reference.domain != .resource { continue }
			resource := view.plan.resources[reference.id] or { continue }
			if resource.category != 'db' || resource.options.strings['scoped_reads'] != 'true' { continue }
			socket := resource.options.strings['socket']
			if socket != '' { gateways[reference.id] = socket }
		}
	}
	mut database := dbx.AsyncDatabase.new(access)
	database.start_transaction_sweeper()
	return executor.DatabaseBackend{
		run_fn:   fn [mut database, gateways] (request string, cancelled fn () bool) !string {
			if request.contains('"gateway"') {
				route := json.decode[DatabaseRoute](request)!
				if route.gateway != '' {
					socket := gateways[route.gateway] or { return error('database_gateway_not_bound') }
					if cancelled() { return error('database_operation_cancelled') }
					return database_gateway_exchange(socket, request)
				}
			}
			return database.run_json(request, cancelled)
		}
		close_fn: fn [mut database] () { database.close() }
	}
}

struct DatabaseRoute {
	gateway string
}

// Use the existing framed DB gateway and its pool, lease checks and sweeper.
// Runs on the async DB worker. No JS handles cross the thread boundary.
fn database_gateway_exchange(socket string, request string) !string {
	if request.len > 16 * 1024 * 1024 { return error('database_frame_too_large') }
	mut conn := unix.connect_stream(socket)!
	defer { conn.close() or {} }
	conn.set_read_timeout(4 * time.second)
	conn.set_write_timeout(4 * time.second)
	transport.write_frame(mut conn, request)!
	return transport.read_frame(mut conn)
}
