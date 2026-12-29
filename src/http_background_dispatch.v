module main

import executor
import net.http
import upstream.transport

// Background dispatch is for embedded VJSX only. Native streaming and
// upgrades continue through their existing socket ownership paths.
fn (app &App) background_http_request(req http.Request) bool {
	view := app.http_dispatch_view()
	if view.pipelines.http.source_enabled { return false }
	path, query_string := transport.normalize_request_target(req.url)
	rule := view.pipelines.match_http_request(HttpPipelineMatchRequest{
		method:            req.method.str()
		normalized_target: transport.normalize_path(path)
		query:             transport.parse_query_map(query_string)
		headers:           transport.header_map_from_request(req)
		body:              req.data
	})
	if selected := rule {
		if selected.forward_listener != '' { return false }
		plan := view.pipelines.http_dispatch_plan(selected, req.url)
		return view.plan.engines[plan.executor].kind == 'vjsx'
	}
	return view.engines.primary.logic_executor is executor.InProcVjsxExecutor
}
