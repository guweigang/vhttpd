module main

import executor
import net.http

// Background dispatch is for embedded VJSX only. Native streaming and
// upgrades continue through their existing socket ownership paths.
fn (app &App) background_http_request(req http.Request, fd int) bool {
	view := app.http_dispatch_view()
	rule := view.preview_http_route(req, fd)
	if selected := rule {
		if selected.forward_listener != '' { return false }
		plan := view.pipelines.http_dispatch_plan(selected, req.url)
		return view.plan.engines[plan.executor].kind == 'vjsx'
	}
	return view.engines.primary.logic_executor is executor.InProcVjsxExecutor
}
