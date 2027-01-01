module dbx

$if enable_db ? {
	import db.pg
	import json2 as json
}

fn test_pg_json_preserves_response_contract() {
	$if enable_db ? {
		mut row := pg.Row{}
		row.vals << ?string('a\n"交接📎\\')
		row.vals << ?string(none)
		for names in [['"rows":[', ''], ['same', 'same'], ['', '0'], ['title', 'body']] {
			mut cols := map[string]int{}
			for i, name in names { cols[name] = i }
			mut columns := []string{len: cols.len}
			for name, i in cols {
				if i < columns.len { columns[i] = name }
			}
			mut item := map[string]string{}
			for i in 0 .. row.vals.len {
				item[QueryResult.column_key(columns, i)] = row.val(i)
			}
			for n in [0, 1, 128] {
				result := pg.Result{ cols: cols, rows: []pg.Row{len: n, init: row} }
				expected := Response.query_result('pgsql', QueryResult{ columns: columns, rows: []map[string]string{len: n, init: item} }, '')
				// json2 sorts map keys. Column order is carried by columns.
				actual := json.decode[Response](pg_result_json(result)) or { panic(err) }
				assert actual == expected
			}
		}
	}
}

fn test_pg_json_survives_growth_and_collection() ! {
	$if enable_db ? {
		mut rows := []pg.Row{}
		for i in 0 .. 300 {
			mut row := pg.Row{}
			row.vals << ?string(if i < 16 { 'a' } else { '"\\\n交接'.repeat(256) })
			rows << row
		}
		body := pg_result_json(pg.Result{cols: {'title': 0}, rows: rows})
		gc_collect()
		decoded := json.decode[Response](body)!
		assert decoded.rows.len == rows.len
		assert decoded.rows.first()['title'] == 'a'
		assert decoded.rows.last()['title'] == rows.last().val(0)
	}
}
