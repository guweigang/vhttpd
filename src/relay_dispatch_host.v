module main

import relay

pub struct RelayAuthIdentity {
pub:
	authenticated bool
	principal_id  string
	scopes        string
	metadata      map[string]string
}

interface RelayIngressDispatchHost {
mut:
	dispatch_and_send_relay_ingress_owned(string, string, relay.WireFrame, i64, relay.InboundLease) []RelayPipelineDispatchOutcome
	authenticate_relay_session(relay.RelayDescriptor, string, relay.WireFrame, map[string]string, string, string) !RelayAuthIdentity
}
