module executor

import app_variables
import encoding.base64
import json2 as json
import net.imap
import net.mail
import os
import rand
import strings
import sync
import time
import vjsx

const mail_default_limit = 20
const mail_max_limit = 200
const mail_default_timeout_ms = 10000
const mail_min_timeout_ms = 10
const mail_max_timeout_ms = 120000
const mail_max_query_len = 4096

const mail_reserved_headers = ['from', 'to', 'cc', 'bcc', 'date', 'subject', 'message-id',
	'mime-version', 'content-type', 'content-transfer-encoding']

const mail_ca_bundle_candidates = ['/etc/ssl/cert.pem', '/etc/ssl/certs/ca-certificates.crt',
	'/etc/pki/tls/certs/ca-bundle.crt', '/usr/local/etc/openssl/cert.pem']

enum MailTlsMode {
	none
	starttls
	ssl
}

struct VjsxMailConfig {
mut:
	files app_variables.Store
	include_attachments bool
	address      string
	password     string
	identity     string
	from_address string
	imap_host    string
	imap_port    int
	imap_tls     MailTlsMode
	imap_id      VjsxMailImapID
	smtp_host    string
	smtp_port    int
	smtp_tls     MailTlsMode
	ca_bundle    string
	timeout_ms   int
	timeout      time.Duration
}

struct VjsxMailSendInput {
	attachments []MailFile
	to       []string
	to_raw   []string
	subject  string
	text     string
	headers  map[string]string
}

struct VjsxMailSendResponse {
	message_id string
}

struct VjsxMailSummary {
	uid         u32
	from        string
	subject     string
	date        string
	date_unix   i64
	message_id  string
	in_reply_to string
}

struct VjsxMailFull {
	attachments []MailFile
	attachment_error string
	uid         u32
	from        string
	to          []string
	subject     string
	date        string
	date_unix   i64
	message_id  string
	in_reply_to string
	references  string
	text        string
}

struct VjsxMailImapID {
	name    string
	version string
	host    string
}

struct VjsxMailImapOptions {
mut:
	imap_id     VjsxMailImapID
	limit       int
	unseen_only bool
	uid_page bool
	uid_after u32
	uid_until u32
	uid_validity u32
}

struct VjsxMailPage {
	uid_validity u32
	uid_until u32
	uid_after u32
	items []VjsxMailSummary
}

struct MailEncodedWord {
	decoded string
	end     int
}

enum VjsxMailMethod {
	store_attachment
	read_attachment
	send
	list
	search
	read
}

struct VjsxMailRequest {
mut:
	upload MailFileUpload
	digest string
	include_attachments bool
	method VjsxMailMethod
	send   VjsxMailSendInput
	imap   VjsxMailImapOptions
	query  string
	uid    u32
}

@[heap]
struct VjsxMailWorkers {
mut:
	mu     sync.Mutex
	active int
}

const mail_max_workers = 16
const invalid_mail_request = 'invalid_mail_request'
const mail_config_missing = 'mail_config_missing'
const invalid_mail_config = 'invalid_mail_config'
const mail_imap_failed = 'mail_imap_failed'

// Opt-in plain text projection. Keep the original available to the mail
// application, without passing action URLs or quoted history to consumers.
const mail_clean_text = r'((text) => {
  if (typeof text !== "string") throw new TypeError("invalid_mail_request")
  const lines = text.replace(/\r\n?/g,"\n").replace(/\x00/g,"").split("\n")
  const out = []
  for (const line of lines) {
    if (/^\s*(?:-{2,}\s*(?:Original Message|原始邮件)\s*-{2,}|On .{1,1000} wrote:|在.{1,1000}写道[：:])\s*$/i.test(line)) break
    if (/^\s*>/.test(line)) continue
    out.push(line.trimEnd())
  }
  return out.join("\n")
    .replace(/https?:\/\/[^\s<>"\x27]+/gi, url => {
      let decoded = url
      try { decoded = decodeURIComponent(url) } catch {}
      return /(?:unsubscribe|resubscribe|opt[-_]?out|magic[-_]?link|password[-_]?reset|[?&#;](?:[\w.-]*(?:token|signature|secret|password|credential)|sig|key|code|api_key|auth|jwt|session(?:_id)?)=)/i.test(decoded) ? "[敏感链接已隐藏]" : url
    })
    .replace(/\b(?:[\w.-]*token|api_key|signature|password|secret|jwt)=[^\s&<>]+/gi,"[敏感参数已隐藏]")
    .replace(/\n{3,}/g,"\n\n").trim()
})'

// The async wrapper turns native validation throws into Promise rejections
// and decodes worker JSON on the owning lane.
const mail_wrap_method = '((parse) => (start) => async (...args) => {
	try {
		return parse(await start(...args));
	} catch (error) {
		if (error.name === "TimeoutError") error.message = "mail_timeout";
		if (error.name === "SessionClosedError") error.message = "mail_unavailable";
		throw error;
	}
})(JSON.parse)'

fn InProcVjsxHostApi.mail_builder(mut state VjsxExecutorState, mut session vjsx.RuntimeSession) vjsx.HostValueBuilder {
	return fn [mut state, mut session] (ctx &vjsx.Context) vjsx.Value {
		wrap := ctx.eval(mail_wrap_method) or {
			return ctx.js_throw(ctx.js_error(message: 'mail_unavailable'))
		}
		defer { wrap.free() }
		mut workers := &VjsxMailWorkers{}
		obj := ctx.js_object()
		clean := ctx.eval(mail_clean_text) or {
			obj.free()
			return ctx.js_throw(ctx.js_error(message: 'mail_unavailable'))
		}
		obj.set('cleanText', clean)
		clean.free()
		for method in [VjsxMailMethod.send, .list, .search, .read, .store_attachment, .read_attachment] {
			native := ctx.js_function(fn [ctx, mut state, mut session, mut workers, method] (args []vjsx.Value) vjsx.Value {
				return vjsx_mail_host_call(ctx, mut state, mut session, mut workers, method, args)
			})
			wrapped := ctx.call(wrap, native) or {
				native.free()
				obj.free()
				return ctx.js_throw(ctx.js_error(message: 'mail_unavailable'))
			}
			native.free()
			name := match method {
				.store_attachment { 'storeAttachment' }
				.read_attachment { 'readAttachment' }
				else { method.str() }
			}
			obj.set(name, wrapped)
			wrapped.free()
		}
		return obj
	}
}

fn vjsx_mail_host_call(ctx &vjsx.Context, mut state VjsxExecutorState, mut session vjsx.RuntimeSession, mut workers VjsxMailWorkers, method VjsxMailMethod, args []vjsx.Value) vjsx.Value {
	state.mu.@lock()
	enabled := state.facade.config.enable_network
	fs := state.facade.config.enable_fs
	base := state.facade.config.variables
	state.mu.unlock()
	file_only := method in [.store_attachment,.read_attachment]
	if !enabled && !file_only {
		return ctx.js_throw(ctx.js_error(message: 'network_disabled', name: 'Error'))
	}
	// Pass the bearer separately from the mail payload and revalidate on each call.
	if base.hosted() && (args.len < 2 || !args.last().is_string()) {
		return ctx.js_throw(ctx.js_error(message: 'unauthorized'))
	}
	store := if base.hosted() && method in [.list,.read] && args.last().to_string().starts_with('Job ') {
		base.read_job_scope(args.last().to_string()[4..]) or {
			return ctx.js_throw(ctx.js_error(message: 'unauthorized'))
		}
	} else if base.hosted() {
		base.authorized_scope(args.last().to_string()) or {
			return ctx.js_throw(ctx.js_error(message: 'unauthorized'))
		}
	} else { base }
	payload := if base.hosted() { args[..args.len-1] } else { args }
	request := mail_parse_request(method, payload) or {
		return ctx.js_throw(ctx.js_error(message: invalid_mail_request, name: 'TypeError'))
	}
	mut cfg := VjsxMailConfig{timeout_ms: mail_default_timeout_ms, timeout: 10 * time.second}
	if !file_only {
		cfg = mail_resolve_config(store, method != .send, method == .send) or {
			return ctx.js_throw(ctx.js_error(message: err.msg(), name: 'Error'))
		}
	}
	if file_only || request.include_attachments || request.send.attachments.len > 0 {
		if !fs || !store.declares('mail_attachments') {
			return ctx.js_throw(ctx.js_error(message: 'attachments_disabled', name: 'Error'))
		}
		cfg.files = store
		cfg.include_attachments = request.include_attachments
	}
	cfg.imap_id = request.imap.imap_id
	workers.mu.@lock()
	if workers.active >= mail_max_workers {
		workers.mu.unlock()
		return ctx.js_throw(ctx.js_error(message: 'mail_busy', name: 'Error'))
	}
	workers.active++
	workers.mu.unlock()
	clock := time.new_stopwatch()
	operation := session.start_host_async_operation(kind: 'mail', timeout_ms: cfg.timeout_ms) or {
		workers.mu.@lock()
		workers.active--
		workers.mu.unlock()
		return ctx.js_throw(ctx.js_error(message: 'mail_unavailable', name: 'Error'))
	}
	spawn vjsx_mail_worker(mut workers, cfg, request, clock, operation.completion, operation.cancel)
	return operation.promise
}

fn vjsx_mail_worker(mut workers VjsxMailWorkers, cfg VjsxMailConfig, request VjsxMailRequest, clock time.StopWatch, port vjsx.RuntimeHostAsyncCompletionPort, token vjsx.RuntimeHostAsyncCancelToken) {
	defer {
		workers.mu.@lock()
		workers.active--
		workers.mu.unlock()
	}
	if token.is_cancelled() {
		return
	}
	response := mail_run_request(cfg, request, token) or {
		if clock.elapsed() >= cfg.timeout {
			port.timeout()
		} else {
			port.reject(err.msg())
		}
		return
	}
	if clock.elapsed() >= cfg.timeout {
		port.timeout()
	} else {
		port.resolve_text(response)
	}
}

fn mail_run_request(cfg VjsxMailConfig, request VjsxMailRequest, token vjsx.RuntimeHostAsyncCancelToken) !string {
	return match request.method {
		.store_attachment { json.encode(mail_upload_file(cfg.files,request.upload)!, escape_unicode:true) }
		.read_attachment { mail_download_file(cfg.files,request.digest)! }
		.send {
			json.encode(mail_send_message(cfg, request.send, token)!, escape_unicode: true)
		}
		.list {
			if request.imap.uid_page {
				json.encode(mail_uid_page(cfg, request.imap)!, escape_unicode: true)
			} else {
				json.encode(mail_list_messages(cfg, request.imap.limit, request.imap.unseen_only)!, escape_unicode: true)
			}
		}
		.search {
			json.encode(mail_search_messages(cfg, request.query)!, escape_unicode: true)
		}
		.read {
			json.encode(mail_read_message(cfg, request.uid, request.imap.uid_validity)!, escape_unicode: true)
		}
	}
}

fn mail_parse_request(method VjsxMailMethod, args []vjsx.Value) !VjsxMailRequest {
	mut req := VjsxMailRequest{method: method}
	if method in [.read, .search] && args.len == 2 {
		if !args[1].is_object() || args[1].is_array() {
			return error(invalid_mail_request)
		}
		options := json.decode[map[string]json.Any](args[1].json_stringify()) or {
			return error(invalid_mail_request)
		}
		req.imap.imap_id = mail_parse_imap_id(options)!
		if method == .read {
			if validity := options['uid_validity'] {
				req.imap.uid_validity = mail_parse_uid_value(json.encode(validity))!
			}
			if flag := options['include_attachments'] {
				if flag !is bool { return error(invalid_mail_request) }
				req.include_attachments = flag as bool
			}
		}
	}
	match method {
		.store_attachment {
			if args.len!=1 || !args[0].is_object() {return error(invalid_mail_request)}
			raw := args[0].json_stringify()
			if raw.len > 8*1024*1024 {return error(invalid_mail_request)}
			req.upload = json.decode[MailFileUpload](raw)!
		}
		.read_attachment {
			if args.len!=1 || !args[0].is_string() {return error(invalid_mail_request)}
			req.digest = args[0].to_string()
		}
		.send {
			if args.len != 1 || !args[0].is_object() || args[0].is_array() {
				return error(invalid_mail_request)
			}
			req.send = mail_parse_send_request(args[0].json_stringify())!
		}
		.list {
			if args.len > 1 {
				return error(invalid_mail_request)
			}
			has_arg := args.len == 1 && !args[0].is_undefined() && !args[0].is_null()
			mut raw := ''
			if has_arg {
				if !args[0].is_object() || args[0].is_array() {
					return error(invalid_mail_request)
				}
				raw = args[0].json_stringify()
			}
			req.imap = mail_parse_list_request(raw, has_arg)!
		}
		.search {
			if args.len !in [1, 2] || !args[0].is_string() {
				return error(invalid_mail_request)
			}
			query := args[0].to_string().trim_space()
			if query == '' || query.len > mail_max_query_len || mail_has_control(query) {
				return error(invalid_mail_request)
			}
			req.query = query
		}
		.read {
			if args.len !in [1, 2] || !args[0].is_number() {
				return error(invalid_mail_request)
			}
			req.uid = mail_parse_uid_value(args[0].json_stringify())!
		}
	}
	return req
}

fn mail_parse_uid_value(raw string) !u32 {
	n := mail_uid_number(raw)!
	if n == 0 {
		return error(invalid_mail_request)
	}
	return n
}

fn mail_uid_number(raw string) !u32 {
	if raw.len == 0 || raw.len > 10 || !raw.bytes().all(it.is_digit()) || raw.u64() > 4294967295 {
		return error(invalid_mail_request)
	}
	return raw.u32()
}

fn mail_parse_send_request(raw string) !VjsxMailSendInput {
	root := json.decode[json.Any](raw) or { return error(invalid_mail_request) }
	if !(root is map[string]json.Any) {
		return error(invalid_mail_request)
	}
	fields := root as map[string]json.Any
	to_value := fields['to'] or { return error(invalid_mail_request) }
	mut raw_recipients := []string{}
	if to_value is string {
		raw_recipients = mail_split_recipients(to_value)
	} else if to_value is []json.Any {
		for item in to_value {
			if item is string {
				raw_recipients << mail_split_recipients(item)
			} else {
				return error(invalid_mail_request)
			}
		}
	} else {
		return error(invalid_mail_request)
	}
	mut recipients := []string{}
	for raw_recipient in raw_recipients {
		trimmed := raw_recipient.trim_space()
		if trimmed == '' {
			continue
		}
		addr := mail_extract_addr(trimmed)
		if !mail_valid_mailbox(addr) {
			return error(invalid_mail_request)
		}
		recipients << addr
	}
	if recipients.len == 0 {
		return error(invalid_mail_request)
	}
	subject_value := fields['subject'] or { return error(invalid_mail_request) }
	if !(subject_value is string) {
		return error(invalid_mail_request)
	}
	subject := subject_value as string
	if mail_has_control(subject) || subject.len > 4096 {
		return error(invalid_mail_request)
	}
	text_value := fields['text'] or { return error(invalid_mail_request) }
	if !(text_value is string) {
		return error(invalid_mail_request)
	}
	text := text_value as string
	if text.contains('\x00') {
		return error(invalid_mail_request)
	}
	mut headers := map[string]string{}
	if headers_value := fields['headers'] {
		if headers_value is map[string]json.Any {
			for name, value in headers_value {
				if !mail_valid_header_name(name) {
					return error(invalid_mail_request)
				}
				if !(value is string) {
					return error(invalid_mail_request)
				}
				header_value := value as string
				if !mail_valid_header_value(header_value) {
					return error(invalid_mail_request)
				}
				if name.to_lower() in mail_reserved_headers {
					return error(invalid_mail_request)
				}
				headers[name] = header_value
			}
		} else {
			return error(invalid_mail_request)
		}
	}
	if raw_parent := fields['in_reply_to'] {
		if raw_parent !is string { return error(invalid_mail_request) }
		parent := raw_parent as string
		if !mail_valid_thread_id(parent) || headers.keys().any(it.to_lower() in ['in-reply-to', 'references']) {
			return error(invalid_mail_request)
		}
		mut chain := []string{}
		if refs := fields['references'] {
			if refs !is []json.Any { return error(invalid_mail_request) }
			for ref in refs {
				if ref !is string { return error(invalid_mail_request) }
				id := ref as string
				if !mail_valid_thread_id(id) || chain.len >= 64 { return error(invalid_mail_request) }
				if id != parent && id !in chain { chain << id }
			}
		}
		chain << parent
		for chain.len > 1 && chain.join(' ').len > 970 { chain.delete(0) }
		headers['In-Reply-To'] = parent
		headers['References'] = chain.join(' ')
	} else if 'references' in fields {
		return error(invalid_mail_request)
	}
	mut files := []MailFile{}
	if attachments := fields['attachments'] {
		if attachments !is []json.Any {return error(invalid_mail_request)}
		files = json.decode[[]MailFile](json.encode(attachments))!
		if files.len > mail_attachment_count {return error(invalid_mail_request)}
	}
	return VjsxMailSendInput{
		attachments: files
		to: recipients
		to_raw: raw_recipients
		subject: subject
		text: text
		headers: headers
	}
}

fn mail_valid_thread_id(id string) bool {
	if id.len < 5 || id.len > 512 || !id.starts_with('<') || !id.ends_with('>') { return false }
	inner := id[1..id.len-1]
	return inner.contains('@') && !inner.bytes().any(it < 33 || it > 126 || it == 60 || it == 62)
}

fn mail_parse_imap_id(fields map[string]json.Any) !VjsxMailImapID {
	value := fields['imap_id'] or { return VjsxMailImapID{} }
	if value !is map[string]json.Any {
		return error(invalid_mail_request)
	}
	mut parts := map[string]string{}
	for key, part in value {
		if key !in ['name', 'version', 'host'] || part !is string {
			return error(invalid_mail_request)
		}
		field := part as string
		// Only printable quoted-string characters, never literal or command syntax.
		if field.trim_space() == '' || field.len > 255
			|| field.bytes().any(it < 32 || it > 126 || it == 34 || it == 92) {
			return error(invalid_mail_request)
		}
		parts[key] = field
	}
	if parts['name'] == '' || parts['version'] == '' {
		return error(invalid_mail_request)
	}
	return VjsxMailImapID{name: parts['name'], version: parts['version'], host: parts['host']}
}

fn mail_parse_list_request(raw string, has_arg bool) !VjsxMailImapOptions {
	mut input := VjsxMailImapOptions{
		limit: mail_default_limit
		unseen_only: false
	}
	if !has_arg {
		return input
	}
	root := json.decode[json.Any](raw) or { return error(invalid_mail_request) }
	if !(root is map[string]json.Any) {
		return error(invalid_mail_request)
	}
	fields := root as map[string]json.Any
	input.imap_id = mail_parse_imap_id(fields)!
	if limit_value := fields['limit'] {
		if limit_value is json.Null {
			return error(invalid_mail_request)
		}
		limit := mail_json_int(limit_value) or { return error(invalid_mail_request) }
		if limit < 1 || limit > mail_max_limit {
			return error(invalid_mail_request)
		}
		input.limit = limit
	}
	if unseen_value := fields['unseen_only'] {
		if !(unseen_value is bool) {
			return error(invalid_mail_request)
		}
		input.unseen_only = unseen_value as bool
	}
	if after := fields['uid_after'] {
		if input.unseen_only {
			return error(invalid_mail_request)
		}
		input.uid_page = true
		input.uid_after = mail_uid_number(json.encode(after))!
		if until := fields['uid_until'] {
			input.uid_until = mail_parse_uid_value(json.encode(until))!
		}
		if validity := fields['uid_validity'] {
			input.uid_validity = mail_parse_uid_value(json.encode(validity))!
		}
		if input.uid_validity == 0 && (input.uid_after != 0 || input.uid_until != 0) {
			return error(invalid_mail_request)
		}
	} else if 'uid_validity' in fields || 'uid_until' in fields {
		return error(invalid_mail_request)
	}
	return input
}

fn mail_json_int(value json.Any) ?int {
	if value is f64 {
		if value < -2147483648.0 || value > 2147483647.0 {
			return none
		}
		n := int(value)
		if f64(n) != value {
			return none
		}
		return n
	}
	if value is f32 {
		n := int(value)
		if f32(n) != value {
			return none
		}
		return n
	}
	if value is i64 {
		if value < -2147483648 || value > 2147483647 {
			return none
		}
		return int(value)
	}
	if value is int {
		return value
	}
	if value is i32 {
		return int(value)
	}
	if value is i16 {
		return int(value)
	}
	if value is i8 {
		return int(value)
	}
	if value is u64 {
		if value > 2147483647 {
			return none
		}
		return int(value)
	}
	if value is u32 {
		return int(value)
	}
	if value is u16 {
		return int(value)
	}
	if value is u8 {
		return int(value)
	}
	return none
}

fn mail_resolve_config(store app_variables.Store, need_imap bool, need_smtp bool) !VjsxMailConfig {
	// Read all managed fields from one snapshot, never combine a saved password
	// with an endpoint from a deployment variable or a different revision.
	creds := if store.managed_access() {
		store.managed_mail() or { return error(mail_config_missing) }
	} else {
		store.credentials('mail') or { map[string]string{} }
	}
	address := mail_config_value(store, creds, 'mail_address').trim_space()
	if address == '' {
		return error(mail_config_missing)
	}
	if !mail_valid_mailbox(address) {
		return error(invalid_mail_config)
	}
	password := mail_config_value(store, creds, 'mail_password')
	if password == '' {
		return error(mail_config_missing)
	}
	identity := mail_config_value(store, creds, 'mail_identity').trim_space()
	from_address := mail_from_address(address, identity)!
	mut cfg := VjsxMailConfig{
		address: address
		password: password
		identity: identity
		from_address: from_address
	}
	timeout_raw := mail_config_value(store, creds, 'mail_timeout_ms').trim_space()
	mut timeout_ms := mail_default_timeout_ms
	if timeout_raw != '' {
		if !mail_is_digits(timeout_raw) {
			return error(invalid_mail_config)
		}
		timeout_ms = timeout_raw.int()
		if timeout_ms < mail_min_timeout_ms || timeout_ms > mail_max_timeout_ms {
			return error(invalid_mail_config)
		}
	}
	cfg.timeout_ms = timeout_ms
	cfg.timeout = time.millisecond * i64(timeout_ms)
	mut need_tls := false
	if need_imap {
		host := mail_config_value(store, creds, 'mail_imap_host').trim_space()
		if host == '' {
			return error(mail_config_missing)
		}
		if !mail_valid_host(host) {
			return error(invalid_mail_config)
		}
		port := mail_config_port(store, creds, 'mail_imap_port')!
		tls := mail_config_tls(store, creds, 'mail_imap_tls', port)!
		cfg.imap_host = host
		cfg.imap_port = port
		cfg.imap_tls = tls
		if tls != MailTlsMode.none {
			need_tls = true
		}
	}
	if need_smtp {
		host := mail_config_value(store, creds, 'mail_smtp_host').trim_space()
		if host == '' {
			return error(mail_config_missing)
		}
		if !mail_valid_host(host) {
			return error(invalid_mail_config)
		}
		port := mail_config_port(store, creds, 'mail_smtp_port')!
		tls := mail_config_tls(store, creds, 'mail_smtp_tls', port)!
		cfg.smtp_host = host
		cfg.smtp_port = port
		cfg.smtp_tls = tls
		if tls != MailTlsMode.none {
			need_tls = true
		}
	}
	if need_tls {
		cfg.ca_bundle = mail_ca_bundle(store, creds)!
	}
	return cfg
}

fn mail_config_value(store app_variables.Store, creds map[string]string, name string) string {
	if !store.managed_access() {
		if value := store.lookup(name) { return value }
	}
	key := if name.starts_with('mail_') { name[5..] } else { name }
	return creds[key] or { '' }
}

fn mail_config_port(store app_variables.Store, creds map[string]string, name string) !int {
	raw := mail_config_value(store, creds, name).trim_space()
	if raw == '' {
		return error(mail_config_missing)
	}
	if !mail_is_digits(raw) {
		return error(invalid_mail_config)
	}
	port := raw.int()
	if port < 1 || port > 65535 {
		return error(invalid_mail_config)
	}
	return port
}

fn mail_config_tls(store app_variables.Store, creds map[string]string, name string, port int) !MailTlsMode {
	raw := mail_config_value(store, creds, name).trim_space().to_lower()
	if raw == '' {
		if port in [993, 465] {
			return MailTlsMode.ssl
		}
		return MailTlsMode.starttls
	}
	return match raw {
		'ssl', 'tls', 'implicit' { MailTlsMode.ssl }
		'starttls', 'start-tls' { MailTlsMode.starttls }
		'none', 'plain', 'insecure' { MailTlsMode.none }
		else { return error(invalid_mail_config) }
	}
}

fn mail_ca_bundle(store app_variables.Store, creds map[string]string) !string {
	configured := mail_config_value(store, creds, 'mail_ca_bundle').trim_space()
	if configured != '' {
		if !os.exists(configured) {
			return error(invalid_mail_config)
		}
		return configured
	}
	for path in mail_ca_bundle_candidates {
		if os.exists(path) {
			return path
		}
	}
	return error(mail_config_missing)
}

fn mail_from_address(address string, identity string) !string {
	if identity == '' {
		return address
	}
	if !mail_valid_identity(identity) {
		return error(invalid_mail_config)
	}
	at := address.last_index_u8(`@`)
	if at <= 0 || at >= address.len - 1 {
		return error(invalid_mail_config)
	}
	return '${address[..at]}+${identity}${address[at..]}'
}

fn mail_valid_mailbox(address string) bool {
	if address == '' || address.len > 320 {
		return false
	}
	if address.bytes().any(it <= 32 || it == 127) {
		return false
	}
	at := address.index_u8(`@`)
	if at <= 0 || at >= address.len - 1 {
		return false
	}
	if address[at + 1..].contains('@') {
		return false
	}
	return true
}

fn mail_valid_identity(identity string) bool {
	if identity == '' || identity.len > 64 {
		return false
	}
	for ch in identity.bytes() {
		if !(ch.is_alnum() || ch in [`-`, `_`, `.`]) {
			return false
		}
	}
	return true
}

fn mail_valid_host(host string) bool {
	if host == '' || host.len > 255 {
		return false
	}
	if host.bytes().any(it <= 32 || it == 127) {
		return false
	}
	return true
}

fn mail_is_digits(s string) bool {
	if s == '' {
		return false
	}
	for ch in s.bytes() {
		if ch < `0` || ch > `9` {
			return false
		}
	}
	return true
}

fn mail_has_control(s string) bool {
	return s.bytes().any(it < 32 || it == 127)
}

fn mail_split_recipients(raw string) []string {
	mut out := []string{}
	for part in raw.split_any(',;') {
		trimmed := part.trim_space()
		if trimmed != '' {
			out << trimmed
		}
	}
	return out
}

fn mail_extract_addr(raw string) string {
	trimmed := raw.trim_space()
	open := trimmed.last_index_u8(`<`)
	close := trimmed.last_index_u8(`>`)
	if open >= 0 && close > open {
		return trimmed[open + 1..close].trim_space()
	}
	return trimmed
}

fn mail_valid_header_name(name string) bool {
	if name == '' || name.len > 128 {
		return false
	}
	for ch in name.bytes() {
		if !(ch.is_alnum() || ch == `-`) {
			return false
		}
	}
	return true
}

fn mail_valid_header_value(value string) bool {
	if value.len > 4096 {
		return false
	}
	for ch in value.bytes() {
		if ch == `\r` || ch == `\n` || ch == 0 || (ch < 32 && ch != `\t`) || ch == 127 {
			return false
		}
	}
	return true
}

fn mail_send_message(cfg VjsxMailConfig, input VjsxMailSendInput, token vjsx.RuntimeHostAsyncCancelToken) !VjsxMailSendResponse {
	message_id := mail_new_message_id(cfg)
	raw := mail_build_outgoing_message(cfg, input, message_id)!
	mail_smtp_deliver(cfg, input.to, raw, token) or { return error(mail_smtp_failed) }
	return VjsxMailSendResponse{
		message_id: message_id
	}
}

fn mail_new_message_id(cfg VjsxMailConfig) string {
	mut domain := 'localhost'
	at := cfg.from_address.last_index_u8(`@`)
	if at >= 0 && at + 1 < cfg.from_address.len {
		domain = cfg.from_address[at + 1..]
	}
	return '<${rand.uuid_v4()}@${domain}>'
}

fn mail_build_outgoing_message(cfg VjsxMailConfig, input VjsxMailSendInput, message_id string) !string {
	date := time.now().custom_format('ddd, D MMM YYYY HH:mm ZZ')
	mut to_header := []string{}
	for recipient in input.to_raw {
		trimmed := recipient.trim_space()
		if trimmed == '' {
			continue
		}
		if trimmed.contains('<') {
			to_header << trimmed
		} else {
			to_header << '<${trimmed}>'
		}
	}
	mut header_keys := input.headers.keys()
	header_keys.sort()
	mut sb := strings.new_builder(512 + input.text.len)
	sb.write_string('From: <${cfg.from_address}>\r\n')
	sb.write_string('To: ${to_header.join(', ')}\r\n')
	sb.write_string('Date: ${date}\r\n')
	sb.write_string('Subject: ${mail_encode_header(input.subject)}\r\n')
	sb.write_string('Message-ID: ${message_id}\r\n')
	for key in header_keys {
		sb.write_string('${key}: ${input.headers[key]}\r\n')
	}
	sb.write_string('MIME-Version: 1.0\r\n')
	if input.attachments.len > 0 {
		mail_attachment_body(mut sb,cfg,input)!
		return sb.str()
	}
	sb.write_string('Content-Type: text/plain; charset=UTF-8\r\n')
	sb.write_string('Content-Transfer-Encoding: base64\r\n\r\n')
	sb.write_string(mail_fold_base64(base64.encode_str(input.text)))
	sb.write_string('\r\n')
	return sb.str()
}

fn mail_fold_base64(encoded string) string {
	if encoded.len <= 76 {
		return encoded
	}
	mut sb := strings.new_builder(encoded.len + encoded.len / 76 * 2)
	mut start := 0
	for start < encoded.len {
		end := if start + 76 < encoded.len { start + 76 } else { encoded.len }
		if start > 0 {
			sb.write_string('\r\n')
		}
		sb.write_string(encoded[start..end])
		start = end
	}
	return sb.str()
}

fn mail_encode_header(value string) string {
	if value == '' {
		return ''
	}
	if value.is_ascii() && !value.bytes().any(it < 32 || it == 127) {
		return value
	}
	mut words := []string{}
	mut start := 0
	for start < value.len {
		mut end := if start + 45 < value.len { start + 45 } else { value.len }
		for end > start && end < value.len && value[end] & 0xc0 == 0x80 {
			end--
		}
		if end == start {
			end = if start + 45 < value.len { start + 45 } else { value.len }
		}
		words << '=?UTF-8?B?${base64.encode_str(value[start..end])}?='
		start = end
	}
	return words.join('\r\n ')
}

fn mail_decode_header(value string) string {
	if value == '' || !value.contains('=?') {
		return value
	}
	mut out := strings.new_builder(value.len)
	mut pos := 0
	mut i := 0
	mut last_encoded := false
	mut found := false
	for i < value.len {
		if value[i] == `=` && i + 1 < value.len && value[i + 1] == `?` {
			if word := mail_parse_encoded_word(value, i) {
				found = true
				segment := value[pos..i]
				if !(last_encoded && segment.trim_space() == '') {
					out.write_string(segment)
				}
				out.write_string(word.decoded)
				i = word.end
				pos = i
				last_encoded = true
				continue
			}
		}
		i++
	}
	if !found {
		return value
	}
	if pos < value.len {
		out.write_string(value[pos..])
	}
	return out.str()
}

fn mail_parse_encoded_word(value string, start int) ?MailEncodedWord {
	if start + 2 >= value.len {
		return none
	}
	rest := value[start + 2..]
	q1 := rest.index_u8(`?`)
	if q1 <= 0 {
		return none
	}
	charset := rest[..q1].trim_space().to_lower()
	if !(charset == 'utf-8' || charset == 'utf8' || charset == 'us-ascii' || charset == 'ascii') {
		return none
	}
	after1 := rest[q1 + 1..]
	q2 := after1.index_u8(`?`)
	if q2 <= 0 {
		return none
	}
	encoding := after1[..q2].to_upper()
	payload_start := q1 + q2 + 2
	if payload_start >= rest.len {
		return none
	}
	payload_rest := rest[payload_start..]
	end_marker := payload_rest.index('?=') or { return none }
	payload := payload_rest[..end_marker]
	decoded := match encoding {
		'B' { mail_decode_base64_word(payload) or { return none } }
		'Q' { mail_decode_q_word(payload) }
		else { return none }
	}
	return MailEncodedWord{
		decoded: decoded
		end: start + 2 + payload_start + end_marker + 2
	}
}

fn mail_decode_base64_word(payload string) ?string {
	if payload.len == 0 || payload.len % 4 != 0 {
		return none
	}
	for ch in payload.bytes() {
		if !(ch.is_alnum() || ch in [`+`, `/`, `=`]) {
			return none
		}
	}
	return base64.decode(payload).bytestr()
}

fn mail_decode_q_word(payload string) string {
	mut out := []u8{cap: payload.len}
	mut i := 0
	for i < payload.len {
		ch := payload[i]
		if ch == `_` {
			out << ` `
			i++
			continue
		}
		if ch == `=` && i + 2 < payload.len {
			hi := mail_hex_value(payload[i + 1])
			lo := mail_hex_value(payload[i + 2])
			if hi >= 0 && lo >= 0 {
				out << u8(hi * 16 + lo)
				i += 3
				continue
			}
		}
		out << ch
		i++
	}
	return out.bytestr()
}

fn mail_hex_value(ch u8) int {
	if ch >= `0` && ch <= `9` {
		return int(ch - `0`)
	}
	if ch >= `a` && ch <= `f` {
		return int(ch - `a`) + 10
	}
	if ch >= `A` && ch <= `F` {
		return int(ch - `A`) + 10
	}
	return -1
}

fn mail_imap_client(cfg VjsxMailConfig) !&imap.Client {
	validate := cfg.imap_tls != MailTlsMode.none
	verify := if validate { cfg.ca_bundle } else { '' }
	mut client := imap.new_client(imap.Config{
		server: cfg.imap_host
		port: cfg.imap_port
		username: cfg.address
		password: cfg.password
		ssl: cfg.imap_tls == MailTlsMode.ssl
		starttls: cfg.imap_tls == MailTlsMode.starttls
		timeout: cfg.timeout
		validate: validate
		verify: verify
		allow_insecure_auth: cfg.imap_tls == MailTlsMode.none
	}) or { return error(mail_imap_failed) }
	id := cfg.imap_id
	if id.name != '' && (id.host == '' || id.host.to_lower().trim_right('.') == cfg.imap_host.to_lower().trim_right('.')) {
		client.command('ID ("name" "${id.name}" "version" "${id.version}")') or {
			client.close() or {}
			return error(mail_imap_failed)
		}
	}
	return client
}

// Freeze the high UID at EXAMINE or, without UIDNEXT, at the first SEARCH.
// Reuse that search for page one and keep the same bound on subsequent pages.
fn mail_uid_page(cfg VjsxMailConfig, opts VjsxMailImapOptions) !VjsxMailPage {
	mut client := mail_imap_client(cfg)!
	defer {
		client.close() or {}
	}
	box := client.examine_mailbox('INBOX') or { return error(mail_imap_failed) }
	if box.uid_validity == 0 {
		return error(mail_imap_failed)
	}
	reset := box.uid_validity != opts.uid_validity
	after := if reset { u32(0) } else { opts.uid_after }
	mut upper := if reset { u32(0) } else { opts.uid_until }
	discover := upper == 0 && box.uid_next == 0
	if upper == 0 && box.uid_next != 0 {
		upper = box.uid_next - 1
	}
	if (box.uid_next != 0 && upper >= box.uid_next) || (!discover && after > upper) {
		return error(mail_imap_failed)
	}
	if (!discover && after == upper) || after == max_u32 {
		return VjsxMailPage{uid_validity: box.uid_validity, uid_until: after, uid_after: after}
	}
	end := if discover { '*' } else { upper.str() }
	set := client.uid_search('UID ${after + 1}:${end}') or { return error(mail_imap_failed) }
	if discover {
		// n:* can include the last existing UID even when it is below n.
		// Expunges and empty mailboxes must never move the checkpoint back.
		upper = after
		for r in set.ranges {
			if r.stop > upper { upper = r.stop }
		}
	}
	mut uids := []u32{}
	for r in set.ranges {
		mut uid := if r.start <= after { after + 1 } else { r.start }
		for uid <= r.stop && uid <= upper && uids.len <= opts.limit {
			uids << uid
			if uid == upper { break }
			uid++
		}
		if uids.len > opts.limit { break }
	}
	more := uids.len > opts.limit
	if more { uids.pop() }
	items := mail_imap_summaries(mut client, uids)!
	if items.len != uids.len { return error(mail_imap_failed) }
	return VjsxMailPage{
		uid_validity: box.uid_validity
		uid_until: upper
		uid_after: if more { uids.last() } else { upper }
		items: items
	}
}

fn mail_list_messages(cfg VjsxMailConfig, limit int, unseen_only bool) ![]VjsxMailSummary {
	mut client := mail_imap_client(cfg)!
	defer {
		client.close() or {}
	}
	client.examine_mailbox('INBOX') or {
		return error(mail_imap_failed)
	}
	criteria := if unseen_only { 'UNSEEN' } else { 'ALL' }
	set := client.uid_search(criteria) or {
		return error(mail_imap_failed)
	}
	uids := mail_seqset_uids_desc(set, limit)
	return mail_imap_summaries(mut client, uids)!
}

fn mail_search_messages(cfg VjsxMailConfig, query string) ![]VjsxMailSummary {
	mut client := mail_imap_client(cfg)!
	defer {
		client.close() or {}
	}
	client.examine_mailbox('INBOX') or {
		return error(mail_imap_failed)
	}
	set := client.uid_search(query) or {
		return error(mail_imap_failed)
	}
	uids := mail_seqset_uids_desc(set, 0)
	return mail_imap_summaries(mut client, uids)!
}

fn mail_seqset_uids_desc(set imap.SeqSet, limit int) []u32 {
	mut out := []u32{}
	for i := set.ranges.len - 1; i >= 0; i-- {
		range_info := set.ranges[i]
		if range_info.start == 0 || range_info.stop == 0 {
			continue
		}
		mut lo := int(range_info.start)
		mut hi := int(range_info.stop)
		if lo > hi {
			lo, hi = hi, lo
		}
		mut n := hi
		for n >= lo && n > 0 {
			out << u32(n)
			if limit > 0 && out.len >= limit {
				return out
			}
			n--
		}
	}
	return out
}

fn mail_imap_summaries(mut client imap.Client, uids []u32) ![]VjsxMailSummary {
	if uids.len == 0 {
		return []VjsxMailSummary{}
	}
	messages := client.uid_fetch(imap.seq_set(uids), '(UID ENVELOPE)') or {
		return error(mail_imap_failed)
	}
	mut by_uid := map[u32]VjsxMailSummary{}
	for message in messages {
		by_uid[message.uid] = mail_summary_from_message(message)
	}
	mut out := []VjsxMailSummary{cap: uids.len}
	for uid in uids {
		if summary := by_uid[uid] {
			out << summary
		}
	}
	return out
}

// Some IMAP servers wrap ENVELOPE identifiers in RFC 2047 encoded
// words even though the underlying wire headers are plain message IDs.
fn mail_decode_identifier(value string) string {
	id := value.trim_space()
	if !id.starts_with('=?') || !id.ends_with('?=') {
		return id
	}
	decoded := mail_decode_header(id).trim_space()
	if mail_has_control(decoded) || !decoded.starts_with('<') || !decoded.ends_with('>') {
		return id
	}
	return decoded
}

fn mail_date_unix(date string) i64 {
	parsed := time.parse_rfc2822(date.trim_space()) or { return 0 }
	return parsed.unix()
}

fn mail_summary_from_message(message imap.Message) VjsxMailSummary {
	mut from := ''
	mut subject := ''
	mut date := ''
	mut message_id := ''
	mut in_reply_to := ''
	if envelope := message.envelope {
		from = mail_format_imap_addresses(envelope.from)
		subject = mail_decode_header(envelope.subject)
		date = envelope.date
		message_id = mail_decode_identifier(envelope.message_id)
		in_reply_to = mail_decode_identifier(envelope.in_reply_to)
	}
	return VjsxMailSummary{
		date_unix: mail_date_unix(date)
		uid: message.uid
		from: from
		subject: subject
		date: date
		message_id: message_id
		in_reply_to: in_reply_to
	}
}

fn mail_format_imap_addresses(addresses []imap.Address) string {
	mut parts := []string{cap: addresses.len}
	for address in addresses {
		addr := address.addr()
		if addr == '' {
			continue
		}
		name := mail_decode_header(address.name).trim_space()
		if name != '' {
			parts << '${name} <${addr}>'
		} else {
			parts << addr
		}
	}
	return parts.join(', ')
}

fn mail_read_message(cfg VjsxMailConfig, uid u32, validity u32) !VjsxMailFull {
	mut client := mail_imap_client(cfg)!
	defer {
		client.close() or {}
	}
	box := client.examine_mailbox('INBOX') or { return error(mail_imap_failed) }
	if validity != 0 && validity != box.uid_validity {
		return error(mail_imap_failed)
	}
	messages := client.uid_fetch(imap.seq_set([uid]), '(UID ENVELOPE BODY.PEEK[])') or {
		return error(mail_imap_failed)
	}
	if messages.len == 0 {
		return error('mail_message_not_found')
	}
	message := messages[0]
	if message.uid != uid { return error(mail_imap_failed) }
	raw := message.body()
	raw_headers := mail_parse_raw_headers(raw)
	mut from := ''
	mut to := []string{}
	mut subject := ''
	mut date := ''
	mut message_id := ''
	mut in_reply_to := ''
	if envelope := message.envelope {
		from = mail_format_imap_addresses(envelope.from)
		to = mail_format_imap_address_list(envelope.to)
		subject = mail_decode_header(envelope.subject)
		date = envelope.date
		message_id = envelope.message_id
		in_reply_to = envelope.in_reply_to
	}
	mut parsed_text := ''
	mut parsed_to := []string{}
	mut files := []MailFile{}
	mut file_error := ''
	if parsed := mail.parse(raw) {
		parsed_text = parsed.text_body
		parsed_to = parsed.to
		if cfg.include_attachments {
			files = mail_import_files(cfg.files,parsed.attachments) or {
				if err.msg() !in ['storage_limit','attachment_limit'] {return error('attachment_write_failed')}
				file_error = err.msg()
				[]MailFile{}
			}
		}
	} else if raw_headers['content-type'].to_lower().contains('multipart/') {
		file_error = 'invalid_mime'
	} else {
		parsed_text = mail_raw_text_body(raw)
	}
	if from == '' {
		if raw_from := raw_headers['from'] {
			from = mail_decode_header(raw_from)
		}
	}
	if to.len == 0 {
		if raw_to := raw_headers['to'] {
			to = mail_split_recipients(mail_decode_header(raw_to))
		} else if parsed_to.len > 0 {
			to = parsed_to.clone()
		}
	}
	if subject == '' {
		if raw_subject := raw_headers['subject'] {
			subject = mail_decode_header(raw_subject)
		}
	}
	if date == '' {
		date = raw_headers['date'] or { '' }
	}
	message_id = mail_decode_identifier(raw_headers['message-id'] or { message_id })
	in_reply_to = mail_decode_identifier(raw_headers['in-reply-to'] or { in_reply_to })
	references := mail_decode_identifier(raw_headers['references'] or { '' })
	return VjsxMailFull{
		attachments: files
		attachment_error: file_error
		date_unix: mail_date_unix(date)
		uid: uid
		from: from
		to: to
		subject: subject
		date: date
		message_id: message_id
		in_reply_to: in_reply_to
		references: references
		text: parsed_text
	}
}

fn mail_format_imap_address_list(addresses []imap.Address) []string {
	mut out := []string{cap: addresses.len}
	for address in addresses {
		addr := address.addr()
		if addr == '' {
			continue
		}
		name := mail_decode_header(address.name).trim_space()
		if name != '' {
			out << '${name} <${addr}>'
		} else {
			out << addr
		}
	}
	return out
}

fn mail_parse_raw_headers(raw string) map[string]string {
	mut headers := map[string]string{}
	lines := raw.replace('\r\n', '\n').split('\n')
	mut last := ''
	for line in lines {
		if line == '' {
			break
		}
		if line.starts_with(' ') || line.starts_with('\t') {
			if last != '' {
				headers[last] = headers[last] + ' ' + line.trim_space()
			}
			continue
		}
		colon := line.index_u8(`:`)
		if colon <= 0 {
			continue
		}
		last = line[..colon].trim_space().to_lower()
		headers[last] = line[colon + 1..].trim_space()
	}
	return headers
}

fn mail_raw_text_body(raw string) string {
	crlf_sep := raw.index('\r\n\r\n') or { -1 }
	lf_sep := raw.index('\n\n') or { -1 }
	if crlf_sep < 0 && lf_sep < 0 {
		return ''
	}
	if lf_sep >= 0 && (crlf_sep < 0 || lf_sep < crlf_sep) {
		return raw[lf_sep + 2..]
	}
	return raw[crlf_sep + 4..]
}
