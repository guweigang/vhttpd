module devmcp

import host
import json2 as json

pub struct ManagementTargets {
pub:
	local host.Snapshot
	worker   host.ServerWorker
	servers  []host.RemoteServer
	profiles []host.RemoteProfile
	server   host.ServerSnapshot
	server_sessions map[string]host.ServerSnapshot
	runtime_sessions map[string]host.RemoteSnapshot
	runtime  host.RemoteSnapshot
}

fn (inventory &ManagementTargets) server_session(id string) host.ServerSnapshot {
	return inventory.server_sessions[id] or {
		if inventory.server.server_id == id || inventory.server_sessions.len == 0 {
			inventory.server
		} else {
			host.ServerSnapshot{}
		}
	}
}

fn (inventory &ManagementTargets) server_states() []host.ServerSnapshot {
	return if inventory.server_sessions.len > 0 { inventory.server_sessions.values() } else { [inventory.server] }
}

struct ManagementInventory {
	hosts   []ManagementHost
	targets []ManagementTarget
}

struct ManagementHost {
	id        string
	name      string
	connected bool
}

struct ManagementTarget {
	id                 string
	name               string
	host_id            string
	runtime_id         string
	runtime_version    string
	runtime_packages   []ManagementRuntimePackage
	host_connected     bool
	runtime_connected  bool
	ready              bool
	applications_known bool
	applications       []ManagementApplication
	operations         []ManagementOperation
}

struct ManagementRuntimePackage {
	id          string
	version     string
	release_tag string
}

struct ManagementOperation {
	id        string
	target_id string
	kind      string
	phase     string
	finished  bool
	recovery  string
}

struct ManagementApplication {
	id    string
	label string
}

fn (inventory &ManagementTargets) target(profile host.RemoteProfile) ManagementTarget {
	server := inventory.server_session(profile.server_id)
	runtime := inventory.runtime_sessions[profile.id] or { inventory.runtime }
	host_connected := profile.server_id != '' && server.connected && server.server_id == profile.server_id
	runtime_connected := runtime.connected && runtime.profile_id == profile.id
	known := runtime_connected && runtime.workspace.applications_available()
	mut version := ''
	if runtime_connected {
		version = runtime.instance.version
	} else if host_connected {
		for installed in server.runtimes {
			if installed.id == profile.runtime_id {
				version = installed.version
				break
			}
		}
	}
	return ManagementTarget{
		operations:         inventory.operations(profile)
		id:                 profile.id
		name:               profile.name
		host_id:            profile.server_id
		runtime_id:         profile.runtime_id
		runtime_version:    version
		runtime_packages:   if host_connected {
			server.runtimes.map(ManagementRuntimePackage{ id: it.id, version: it.version, release_tag: it.release_tag })
		} else {
			[]ManagementRuntimePackage{}
		}
		host_connected:     host_connected
		runtime_connected:  runtime_connected
		ready:              runtime_connected && runtime.instance.ready
		applications_known: known
		applications:       if known {
			runtime.workspace.applications.map(ManagementApplication{ id: it.id, label: it.label })
		} else {
			[]ManagementApplication{}
		}
	}
}

fn (inventory &ManagementTargets) report(tool string, target_id string) !string {
	if tool == 'target_status' {
		for profile in inventory.profiles {
			if profile.id == target_id {
				return json.encode(inventory.target(profile))
			}
		}
		return error('unknown_target: call targets_list')
	}
	return json.encode(ManagementInventory{
		hosts:   inventory.servers.map(ManagementHost{
			id:        it.id
			name:      it.name
			connected: inventory.server_session(it.id).connected && inventory.server_session(it.id).server_id == it.id
		})
		targets: inventory.profiles.map(inventory.target(it))
	})
}

// The server worker discovers persisted status records after reconnecting.
fn (inventory &ManagementTargets) operations(profile host.RemoteProfile) []ManagementOperation {
	mut result := []ManagementOperation{}
	server := inventory.server_session(profile.server_id)
	if !server.connected || profile.server_id == ''
		|| profile.server_id != server.server_id || profile.config_path == '' {
		return result
	}
	for deployment in server.deployments {
		if deployment.config_path == profile.config_path && deployment.id != '' {
			result << ManagementOperation{
				id:        deployment.id
				target_id: profile.id
				kind:      'application_release'
				phase:     deployment.phase
				finished:  deployment.finished()
				recovery:  operation_recovery(deployment.phase)
			}
		}
	}
	for upgrade in server.upgrades {
		if upgrade.config_path == profile.config_path && upgrade.id != '' {
			result << ManagementOperation{
				id:        upgrade.id
				target_id: profile.id
				kind:      'runtime_upgrade'
				phase:     upgrade.phase
				finished:  upgrade.finished()
				recovery:  operation_recovery(upgrade.phase)
			}
		}
	}
	return result
}

fn operation_recovery(phase string) string {
	return match phase {
		'rolling_back' { 'in_progress' }
		'rolled_back' { 'restored' }
		'rollback_failed' { 'needs_attention' }
		else { 'not_reported' }
	}
}

fn (inventory &ManagementTargets) operation_status(id string) !string {
	if id == '' {
		return error('operation_id_required')
	}
	for profile in inventory.profiles {
		for operation in inventory.operations(profile) {
			if operation.id == id {
				return json.encode(operation)
			}
		}
	}
	return error('unknown_operation: connect the original host in Workbench and call target_status')
}
