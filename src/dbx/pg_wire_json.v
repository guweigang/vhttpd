module dbx

$if enable_db ? {
	import db.pg
	import json2 as json
	import time
}

// Keep native result ownership local to run_json. Typed callers, transactions
// and scoped connections continue through the normal Response path.
struct PgJsonOutput {
	enabled bool
mut:
	body string
}

$if enable_db ? {
	fn (mut lease ConnectionLease) pg_result(req Request) !pg.Result {
		lease.mu.@lock()
		defer { lease.mu.unlock() }
		conn := lease.connection or { return error('db_lease_released') }
		handle := conn.pg_conn or { return error('pgsql_session_unavailable') }
		if req.params.len == 0 {
			return handle.exec_result(req.sql_text)!
		}
		return handle.exec_param_many_result(req.sql_text, req.params)!
	}

	// Encode column keys once. Reuse json2 for all user strings, including
	// embedded controls. The driver owns copied values after lease release.
	fn pg_result_json(result pg.Result) string {
		mut columns := []string{len: result.cols.len}
		for name, idx in result.cols {
			if idx >= 0 && idx < columns.len {
				columns[idx] = name
			}
		}
		base := Response{ ok: true, driver: 'pgsql', columns: columns, rows: []map[string]string{} }
		header := json.encode(base)
		if result.rows.len == 0 { return header }
		mut keys := [][]u8{cap: columns.len}
		mut seen := map[string]bool{}
		for i in 0 .. columns.len {
			key := QueryResult.column_key(columns, i)
			if key in seen { break }
			seen[key] = true
			keys << (json.encode(key) + ':').bytes()
		}
		marker := '"rows":['
		at := header.index(marker) or { -1 }
		if at < 0 || keys.len != columns.len || result.rows.any(it.vals.len != keys.len) {
			// Preserve the map path's last-value-wins semantics for duplicate labels.
			mut rows := []map[string]string{cap: result.rows.len}
			for row in result.rows {
				mut item := map[string]string{}
				for i in 0 .. row.vals.len {
					item[QueryResult.column_key(columns, i)] = row.val(i)
				}
				rows << item
			}
			return json.encode(Response{ ...base, rows: rows })
		}
		offset := at + marker.len
		// A small sample accounts for repeated labels and wide rows without
		// reserving an unbounded buffer for an atypical first row.
		n := if result.rows.len < 16 { result.rows.len } else { 16 }
		mut sample := i64(0)
		for row in result.rows[..n] {
			sample += 3
			for i, key in keys {
				sample += key.len + row.val(i).len + 3
			}
		}
		estimate := (sample / n + 8) * result.rows.len
		reserve := if estimate > 8388608 { 8388608 } else { int(estimate) }
		mut buf := []u8{cap: header.len + reserve + 1}
		buf << header[..offset].bytes()
		for j, row in result.rows {
			if j != 0 { buf << `,` }
			buf << `{`
			for i, key in keys {
				if i != 0 { buf << `,` }
				buf << key
				json.encode_append(row.val(i), mut buf)
			}
			buf << `}`
		}
		buf << header[offset..].bytes()
		$if gcboehm ? {
			// Transfer this private, GC-owned allocation. No other reference
			// can mutate the bytes after publication.
			buf << u8(0)
			return unsafe { tos(buf.data, buf.len - 1) }
		}
		return buf.bytestr()
	}

	@[inline]
	fn pg_clock() i64 {
		$if pg_profile ? {
			return time.sys_mono_now()
		}
		return 0
	}
}
