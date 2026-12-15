module main

import host

fn prepare_workbench_update_task(result DesktopUpdateResult, target string, job host.RuntimeJob, results chan DesktopUpdateResult) {
	stage := host.prepare_workbench_install(result.update, target, job) or {
		results <- DesktopUpdateResult{...result, download_error: err.msg()}
		return
	}
	results <- DesktopUpdateResult{...result, install_stage: stage}
}
