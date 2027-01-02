module executor

import app_bundle
import app_variables
import configcache
import encoding.base64
import io
import json2 as json
import net
import net.http
import os
import time
import vjsx

struct MailHostTestSendResponse {
pub:
	message_id string
}

struct MailHostTestSummary {
pub:
	uid         u32
	from        string
	subject     string
	date        string
	message_id  string
	in_reply_to string
}

struct MailHostTestFull {
pub:
	uid         u32
	from        string
	to          []string
	subject     string
	date        string
	message_id  string
	in_reply_to string
	references  string
	text        string
}

struct MailHostTestOutcome {
pub:
	ok         bool
	payload    string
	error      string
	error_name string
}

struct MailHostTestFixture {
mut:
	session &vjsx.RuntimeSession
	cache   &configcache.Cache
}

struct MailFakeSmtpOptions {
	connections       int    = 1
	greeting          string = '220 fake ESMTP\r\n'
	ehlo_reply        string = '250-fake\r\n250 AUTH PLAIN\r\n'
	auth_reply        string = '235 2.7.0 Authentication successful\r\n'
	mail_from_reply   string = '250 2.1.0 OK\r\n'
	rcpt_reply        string = '250 2.1.5 OK\r\n'
	data_reply        string = '354 End data with <CR><LF>.<CR><LF>\r\n'
	done_reply        string = '250 2.0.0 OK queued\r\n'
	quit_reply        string = '221 2.0.0 Bye\r\n'
	silent_greeting   bool
	greeting_delay_ms int = 400
}

struct MailFakeSmtpResult {
mut:
	error      string
	transcript []string
	raw        string
}

struct MailFakeImapMessage {
	uid      u32
	envelope string
	raw      string
}

struct MailFakeImapOptions {
	connections       int    = 1
	greeting          string = '* OK [CAPABILITY IMAP4rev1] fake ready\r\n'
	login_fail        bool
	login_error_text  string
	examine_fail      bool
	uid_codes         string = '* OK [UIDVALIDITY 1] ok\r\n* OK [UIDNEXT 200] next\r\n'
	search_fail       bool
	search_all        string = '101 102 103'
	search_unseen     string = '102'
	search_other      string = '102'
	messages          []MailFakeImapMessage
	silent_greeting   bool
	greeting_delay_ms int = 400
}

struct MailFakeImapResult {
mut:
	error      string
	transcript []string
}

fn mail_host_test_root() string {
	root := os.join_path(os.temp_dir(), 'vhttpd-mail-host-${os.getpid()}-${time.now().unix_micro()}')
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn mail_host_test_store(root string) app_variables.Store {
	config_path := os.join_path(root, 'vhttpd.toml')
	return app_variables.for_application(config_path, app_bundle.ApplicationIdentity{
		app_id: '11111111-1111-1111-1111-111111111111'
	}) or { panic(err) }
}

fn mail_host_test_set(store app_variables.Store, name string, value string) {
	store.apply(app_variables.Change{
		action: 'set'
		name:   name
		value:  value
	}) or { panic(err) }
}

fn mail_host_test_set_many(store app_variables.Store, values map[string]string) {
	for name, value in values {
		mail_host_test_set(store, name, value)
	}
}

fn mail_host_test_full_config(password string, imap_port int, smtp_port int) map[string]string {
	return {
		'mail_address':     'agent@example.com'
		'mail_password':    password
		'mail_imap_host':   '127.0.0.1'
		'mail_imap_port':   imap_port.str()
		'mail_imap_tls':    'none'
		'mail_smtp_host':   '127.0.0.1'
		'mail_smtp_port':   smtp_port.str()
		'mail_smtp_tls':    'none'
		'mail_timeout_ms':  '2000'
	}
}

fn mail_host_test_fixture(store app_variables.Store, enable_network bool) MailHostTestFixture {
	mut session := vjsx.new_runtime_session()
	mut state := &VjsxExecutorState{
		hosts: [VjsxLaneHost.empty()]
		lanes: [VjsxExecutionLane{ id: 'lane_0' }]
		facade: VjsxRuntimeFacade{
			config: VjsxRuntimeFacadeConfig{
				variables: store
				enable_network: enable_network
			}
		}
	}
	cache := InProcVjsxHostApi.install(mut session, mut state, 0)
	return MailHostTestFixture{
		session: &session
		cache:   cache
	}
}

fn (mut f MailHostTestFixture) close() {
	f.cache.close()
	f.session.close()
}

fn (f MailHostTestFixture) call_outcome(expr string) MailHostTestOutcome {
	ctx := f.session.context()
	code := '(() => {
		const pending = (${expr});
		if (!(pending instanceof Promise)) throw Error("mail did not return a Promise");
		return pending.then(
			value => JSON.stringify({ ok: true, payload: JSON.stringify(value) }),
			error => JSON.stringify({ ok: false, error: error.message, error_name: error.name })
		);
	})()'
	pending := ctx.eval(code) or { panic(err) }
	defer { pending.free() }
	host := VjsxLaneHost{ session: f.session, promise_timeout_ms: 5000 }
	result := host.resolve_value(pending) or { panic(err) }
	defer { result.free() }
	return json.decode[MailHostTestOutcome](result.to_string()) or { panic(err) }
}

fn (f MailHostTestFixture) call_json(expr string) string {
	outcome := f.call_outcome(expr)
	assert outcome.ok, 'expected ${expr} to succeed, got error: ${outcome.error}'
	return outcome.payload
}

fn (f MailHostTestFixture) call_error(expr string) string {
	outcome := f.call_outcome(expr)
	assert !outcome.ok, 'expected ${expr} to fail, got payload: ${outcome.payload}'
	return outcome.error
}

fn (f MailHostTestFixture) expect_error(expr string, expected string) {
	outcome := f.call_outcome(expr)
	assert !outcome.ok, 'expected ${expr} to reject'
	assert outcome.error == expected, '${expr}: expected error ${expected}, got ${outcome.error}'
	assert outcome.error_name == match expected {
		'invalid_mail_request' { 'TypeError' }
		'mail_timeout' { 'TimeoutError' }
		else { 'Error' }
	}
}

fn mail_host_test_transcript_has(transcript []string, needle string) bool {
	for line in transcript {
		if line.contains(needle) {
			return true
		}
	}
	return false
}

fn mail_host_test_free_port() int {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := listener.addr() or { panic(err) }
	port := addr.port() or { panic(err) }
	listener.close() or {}
	return port
}

fn mail_fake_smtp_start(opts MailFakeSmtpOptions) (int, chan MailFakeSmtpResult) {
	ready := chan int{cap: 1}
	done := chan MailFakeSmtpResult{cap: 1}
	spawn fn [opts, ready, done] () {
		mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or {
			ready <- 0
			done <- MailFakeSmtpResult{ error: 'listen:${err.msg()}' }
			return
		}
		defer { listener.close() or {} }
		addr := listener.addr() or {
			ready <- 0
			done <- MailFakeSmtpResult{ error: 'addr:${err.msg()}' }
			return
		}
		port := addr.port() or {
			ready <- 0
			done <- MailFakeSmtpResult{ error: 'port:${err.msg()}' }
			return
		}
		ready <- port
		mut result := MailFakeSmtpResult{}
		for _ in 0 .. opts.connections {
			mut conn := listener.accept() or {
				result.error = 'accept:${err.msg()}'
				break
			}
			if opts.silent_greeting {
				time.sleep(i64(opts.greeting_delay_ms) * time.millisecond)
				conn.close() or {}
				break
			}
			if opts.greeting != '' {
				conn.write_string(opts.greeting) or {}
			}
			mut reader := io.new_buffered_reader(reader: conn)
			mut in_data := false
			mut data_lines := []string{}
			for {
				line := reader.read_line() or { break }
				result.transcript << line
				if in_data {
					if line == '.' {
						in_data = false
						result.raw = data_lines.join('\r\n') + '\r\n'
						conn.write_string(opts.done_reply) or {}
					} else if line.starts_with('..') {
						data_lines << line[1..]
					} else {
						data_lines << line
					}
					continue
				}
				upper := line.to_upper()
				if upper.starts_with('EHLO ') {
					conn.write_string(opts.ehlo_reply) or {}
				} else if upper.starts_with('AUTH PLAIN ') {
					conn.write_string(opts.auth_reply) or {}
				} else if upper.starts_with('MAIL FROM:') {
					conn.write_string(opts.mail_from_reply) or {}
				} else if upper.starts_with('RCPT TO:') {
					conn.write_string(opts.rcpt_reply) or {}
				} else if upper == 'DATA' {
					if opts.data_reply.starts_with('354') {
						in_data = true
					}
					conn.write_string(opts.data_reply) or {}
				} else if upper == 'QUIT' {
					conn.write_string(opts.quit_reply) or {}
					break
				} else if upper.starts_with('STARTTLS') {
					conn.write_string('454 TLS not available\r\n') or {}
				} else {
					conn.write_string('500 unknown command\r\n') or {}
				}
			}
			conn.close() or {}
		}
		done <- result
	}()
	port := <-ready
	return port, done
}

fn mail_fake_smtp_wait(done chan MailFakeSmtpResult) MailFakeSmtpResult {
	select {
		result := <-done {
			return result
		}
		5 * time.second {
			panic('fake SMTP server did not finish')
		}
	}
	return MailFakeSmtpResult{}
}

fn mail_fake_imap_start(opts MailFakeImapOptions) (int, chan MailFakeImapResult) {
	ready := chan int{cap: 1}
	done := chan MailFakeImapResult{cap: 1}
	spawn fn [opts, ready, done] () {
		mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or {
			ready <- 0
			done <- MailFakeImapResult{ error: 'listen:${err.msg()}' }
			return
		}
		defer { listener.close() or {} }
		addr := listener.addr() or {
			ready <- 0
			done <- MailFakeImapResult{ error: 'addr:${err.msg()}' }
			return
		}
		port := addr.port() or {
			ready <- 0
			done <- MailFakeImapResult{ error: 'port:${err.msg()}' }
			return
		}
		ready <- port
		mut result := MailFakeImapResult{}
		for _ in 0 .. opts.connections {
			mut conn := listener.accept() or {
				result.error = 'accept:${err.msg()}'
				break
			}
			if opts.silent_greeting {
				time.sleep(i64(opts.greeting_delay_ms) * time.millisecond)
				conn.close() or {}
				break
			}
			conn.write_string(opts.greeting) or {}
			mut reader := io.new_buffered_reader(reader: conn)
			for {
				line := reader.read_line() or { break }
				result.transcript << line
				tag := line.all_before(' ')
				rest := line.all_after(' ')
				if rest.starts_with('LOGIN') {
					if opts.login_fail {
						conn.write_string('${tag} NO [AUTHENTICATIONFAILED] ${opts.login_error_text}\r\n') or {}
					} else {
						conn.write_string('${tag} OK LOGIN completed\r\n') or {}
					}
				} else if rest == 'ID ("name" "vhttpd" "version" "1")' {
					conn.write_string('* ID NIL\r\n${tag} OK ID completed\r\n') or {}
				} else if rest.starts_with('EXAMINE') {
					if opts.examine_fail {
						conn.write_string('${tag} NO EXAMINE failed\r\n') or {}
					} else {
						conn.write_string('* 3 EXISTS\r\n* 0 RECENT\r\n* FLAGS (\\Seen)\r\n${opts.uid_codes}${tag} OK [READ-ONLY] EXAMINE completed\r\n') or {}
					}
				} else if rest.starts_with('UID SEARCH ') {
					query := rest.all_after('UID SEARCH ').trim_space()
					if opts.search_fail {
						conn.write_string('${tag} NO SEARCH failed\r\n') or {}
					} else {
						numbers := if query == 'UNSEEN' {
							opts.search_unseen
						} else if query == 'ALL' {
							opts.search_all
						} else {
							opts.search_other
						}
						hits := if numbers == '' { '' } else { ' ' + numbers }
						conn.write_string('* SEARCH${hits}\r\n${tag} OK SEARCH completed\r\n') or {}
					}
				} else if rest.starts_with('UID FETCH ') {
					after := rest.all_after('UID FETCH ')
					set := after.all_before(' ')
					items := after.all_after(' ')
					uids := mail_fake_parse_uids(set)
					mut seq := 1
					for uid in uids {
						for message in opts.messages {
							if message.uid != uid {
								continue
							}
							if items.contains('BODY.PEEK[]') || items.contains('BODY[]') {
								raw := message.raw
								conn.write_string('* ${seq} FETCH (UID ${message.uid} ENVELOPE ${message.envelope} BODY[] {${raw.len}}\r\n') or {}
								conn.write_string(raw) or {}
								conn.write_string(')\r\n') or {}
							} else {
								conn.write_string('* ${seq} FETCH (UID ${message.uid} ENVELOPE ${message.envelope})\r\n') or {}
							}
							seq++
						}
					}
					conn.write_string('${tag} OK FETCH completed\r\n') or {}
				} else if rest.starts_with('LOGOUT') {
					conn.write_string('* BYE Logging out\r\n${tag} OK LOGOUT completed\r\n') or {}
					break
				} else {
					conn.write_string('${tag} BAD unknown command\r\n') or {}
				}
			}
			conn.close() or {}
		}
		done <- result
	}()
	port := <-ready
	return port, done
}

fn mail_fake_imap_wait(done chan MailFakeImapResult) MailFakeImapResult {
	select {
		result := <-done {
			return result
		}
		5 * time.second {
			panic('fake IMAP server did not finish')
		}
	}
	return MailFakeImapResult{}
}

fn mail_fake_parse_uids(raw string) []u32 {
	mut out := []u32{}
	for part in raw.split(',') {
		trimmed := part.trim_space()
		if trimmed == '' || trimmed == '*' {
			continue
		}
		if trimmed.contains(':') {
			lo_s := trimmed.all_before(':')
			hi_s := trimmed.all_after(':')
			if lo_s == '*' || hi_s == '*' || lo_s == '' || hi_s == '' {
				continue
			}
			mut lo := lo_s.int()
			mut hi := hi_s.int()
			if lo > hi {
				lo, hi = hi, lo
			}
			mut n := lo
			for n <= hi {
				out << u32(n)
				n++
			}
		} else {
			out << u32(trimmed.int())
		}
	}
	return out
}

fn mail_fake_addr(name string, mailbox string, host string) string {
	return '("${name}" NIL "${mailbox}" "${host}")'
}

fn mail_fake_envelope(date string, subject string, from_name string, from_mailbox string, from_host string, to_name string, to_mailbox string, to_host string, in_reply_to string, message_id string) string {
	from := mail_fake_addr(from_name, from_mailbox, from_host)
	to := mail_fake_addr(to_name, to_mailbox, to_host)
	reply := if in_reply_to == '' { 'NIL' } else { '"${in_reply_to}"' }
	mid := if message_id == '' { 'NIL' } else { '"${message_id}"' }
	return '("${date}" "${subject}" (${from}) (${from}) (${from}) (${to}) NIL NIL ${reply} ${mid})'
}

fn mail_host_test_summary_messages() []MailFakeImapMessage {
	first := mail_fake_envelope('Mon, 1 Dec 2026 10:00:00 +0000', 'Hello', 'Alice', 'alice',
		'example.com', 'Bob', 'bob', 'example.com', '<msg-100@example.com>',
		'<msg-101@example.com>')
	second := mail_fake_envelope('Tue, 2 Dec 2026 11:00:00 +0000', '=?UTF-8?B?5L2g5aW9?=', 'Bob',
		'bob', 'example.com', 'Alice', 'alice', 'example.com', '', '<msg-102@example.com>')
	third := mail_fake_envelope('Wed, 3 Dec 2026 12:00:00 +0000', 'Third', 'Carol', 'carol',
		'example.com', 'Alice', 'alice', 'example.com',
		'=?UTF-8?B?' + base64.encode_str('<msg-102@example.com>') + '?=',
		'=?UTF-8?B?' + base64.encode_str('<msg-103@example.com>') + '?=')
	return [
		MailFakeImapMessage{ uid: 101, envelope: first },
		MailFakeImapMessage{ uid: 102, envelope: second },
		MailFakeImapMessage{ uid: 103, envelope: third },
	]
}

const mail_host_test_raw_message = 'From: Alice <alice@example.com>\r\nTo: Bob <bob@example.com>\r\nSubject: =?UTF-8?B?SGVsbG8g5LiW55WM?=\r\nDate: Mon, 1 Dec 2026 10:00:00 +0000\r\nMessage-ID: <msg-101@example.com>\r\nIn-Reply-To: <msg-100@example.com>\r\nReferences: <msg-100@example.com> <msg-99@example.com>\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\nSGVsbG8gd29ybGQgYm9keQ==\r\n'

fn test_mail_host_surface_and_config_validation() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	surface := fixture.session.context().eval('JSON.stringify({send: typeof vhttpdHost.mail.send, list: typeof vhttpdHost.mail.list, search: typeof vhttpdHost.mail.search, read: typeof vhttpdHost.mail.read})') or { panic(err) }
	defer { surface.free() }
	assert surface.to_string() == '{"send":"function","list":"function","search":"function","read":"function"}'
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_config_missing')
	fixture.expect_error('vhttpdHost.mail.list()', 'mail_config_missing')
	fixture.expect_error('vhttpdHost.mail.list(null)', 'mail_config_missing')
	fixture.expect_error('vhttpdHost.mail.list(undefined)', 'mail_config_missing')
	mail_host_test_set(store, 'mail_address', 'not-an-address')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_address', 'agent@example.com')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_config_missing')
	fixture.expect_error('vhttpdHost.mail.list()', 'mail_config_missing')
	mail_host_test_set(store, 'mail_password', 's3cr3t-pass')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_config_missing')
	mail_host_test_set(store, 'mail_smtp_host', '127.0.0.1')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_config_missing')
	mail_host_test_set(store, 'mail_smtp_port', 'abc')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_smtp_port', '70000')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_smtp_port', '2525')
	mail_host_test_set(store, 'mail_smtp_tls', 'bogus')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_smtp_tls', 'ssl')
	mail_host_test_set(store, 'mail_ca_bundle', '/nonexistent/vhttpd-ca.pem')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_smtp_tls', 'none')
	mail_host_test_set(store, 'mail_identity', 'bad id')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_identity', '')
	mail_host_test_set(store, 'mail_timeout_ms', '5')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_timeout_ms', 'abc')
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'invalid_mail_config')
	mail_host_test_set(store, 'mail_timeout_ms', '1000')
	fixture.expect_error('vhttpdHost.mail.list()', 'mail_config_missing')
	mail_host_test_set(store, 'mail_imap_host', '127.0.0.1')
	fixture.expect_error('vhttpdHost.mail.list()', 'mail_config_missing')
	mail_host_test_set(store, 'mail_imap_port', '993')
	mail_host_test_set(store, 'mail_imap_tls', 'bogus')
	fixture.expect_error('vhttpdHost.mail.list()', 'invalid_mail_config')
}

fn test_mail_host_rejects_invalid_arguments() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.send()', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send("x")', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send([])', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({}, {})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "", subject: "s", text: "t"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "not-an-address", subject: "s", text: "t"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: 123, subject: "s", text: "t"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: ["a@example.com", 7], subject: "s", text: "t"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: 5, text: "t"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "bad" + String.fromCharCode(13) + String.fromCharCode(10) + "Bcc: x", text: "t"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: 5})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: "a" + String.fromCharCode(0) + "b"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: "t", headers: "x"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: "t", headers: {"X-A": 1}})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: "t", headers: {"Bad Name": "x"}})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: "t", headers: {"X-A": "x" + String.fromCharCode(10) + "Bcc: evil@example.com"}})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: "t", headers: {"Subject": "override"}})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.send({to: "a@example.com", subject: "s", text: "t", headers: {"Message-ID": "x"}})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({uid_after:-1})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({uid_after:5})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({uid_after:0,unseen_only:true})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(1,{uid_validity:4294967296})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list(1)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list([])', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({}, 1)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({limit: 0})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({limit: 201})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({limit: "5"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({limit: null})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({limit: 1.5})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.list({unseen_only: "yes"})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.search()', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.search(1)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.search("   ")', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.search("a" + String.fromCharCode(10) + "b")', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.search("a", "b")', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read()', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read("101")', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(0)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(-1)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(1.5)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(true)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(1, 2)', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(4294967296)', 'invalid_mail_request')
}

fn test_mail_host_network_disabled() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	mut fixture := mail_host_test_fixture(store, false)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'network_disabled')
	fixture.expect_error('vhttpdHost.mail.list()', 'network_disabled')
	fixture.expect_error('vhttpdHost.mail.search("ALL")', 'network_disabled')
	fixture.expect_error('vhttpdHost.mail.read(1)', 'network_disabled')
}

fn test_mail_send_delivers_message_with_headers_and_identity() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	password := 's3cr3t-pass'
	smtp_port, done := mail_fake_smtp_start(MailFakeSmtpOptions{})
	mail_host_test_set_many(store, mail_host_test_full_config(password, 2525, smtp_port))
	mail_host_test_set(store, 'mail_identity', 'codex')
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	payload := fixture.call_json('vhttpdHost.mail.send({to: "Bob <bob@example.com>", subject: "Hello 世界", text: "Line 1\\nLine 2", headers: {"X-Trace-Id": "abc-123"}})')
	response := json.decode[MailHostTestSendResponse](payload) or { panic(err) }
	assert response.message_id.starts_with('<')
	assert response.message_id.ends_with('@example.com>')
	result := mail_fake_smtp_wait(done)
	assert result.error == ''
	assert result.transcript.len >= 5
	assert result.transcript[0] == 'EHLO example.com'
	assert result.transcript[1].starts_with('AUTH PLAIN ')
	auth_payload := result.transcript[1].all_after('AUTH PLAIN ')
	auth_plain := base64.decode(auth_payload).bytestr()
	assert auth_plain == '\x00agent@example.com\x00${password}'
	assert result.transcript[2] == 'MAIL FROM:<agent+codex@example.com>'
	assert result.transcript[3] == 'RCPT TO:<bob@example.com>'
	assert result.transcript[4] == 'DATA'
	assert result.transcript[result.transcript.len - 1] == 'QUIT'
	assert result.raw.contains('From: <agent+codex@example.com>\r\n')
	assert result.raw.contains('To: Bob <bob@example.com>\r\n')
	assert result.raw.contains('Subject: =?UTF-8?B?SGVsbG8g5LiW55WM?=\r\n')
	assert result.raw.contains('Message-ID: ${response.message_id}\r\n')
	assert result.raw.contains('X-Trace-Id: abc-123\r\n')
	assert result.raw.contains('MIME-Version: 1.0\r\n')
	assert result.raw.contains('Content-Type: text/plain; charset=UTF-8\r\n')
	assert result.raw.contains('Content-Transfer-Encoding: base64\r\n\r\n')
	body := result.raw.all_after('\r\n\r\n').replace('\r\n', '')
	assert base64.decode(body).bytestr() == 'Line 1\nLine 2'
}

fn test_mail_send_without_identity_uses_address_and_recipient_list() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	smtp_port, done := mail_fake_smtp_start(MailFakeSmtpOptions{})
	mail_host_test_set_many(store, mail_host_test_full_config('pw', 2525, smtp_port))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	payload := fixture.call_json('vhttpdHost.mail.send({to: ["bob@example.com", "Carol <carol@example.com>"], subject: "Plain", text: "Hi"})')
	response := json.decode[MailHostTestSendResponse](payload) or { panic(err) }
	assert response.message_id.ends_with('@example.com>')
	result := mail_fake_smtp_wait(done)
	assert result.error == ''
	assert result.transcript[2] == 'MAIL FROM:<agent@example.com>'
	assert result.transcript[3] == 'RCPT TO:<bob@example.com>'
	assert result.transcript[4] == 'RCPT TO:<carol@example.com>'
	assert result.transcript[5] == 'DATA'
	assert result.raw.contains('From: <agent@example.com>\r\n')
	assert result.raw.contains('To: <bob@example.com>, Carol <carol@example.com>\r\n')
	assert result.raw.contains('Subject: Plain\r\n')
	assert result.raw.contains('\r\n\r\nSGk=\r\n')
}

fn test_mail_send_smtp_auth_failure() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	password := 's3cr3t-pass'
	smtp_port, done := mail_fake_smtp_start(MailFakeSmtpOptions{
		auth_reply: '535 5.7.8 Invalid credentials: ${password}\r\n'
	})
	mail_host_test_set_many(store, mail_host_test_full_config(password, 2525, smtp_port))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	actual := fixture.call_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})')
	assert actual == 'mail_smtp_failed'
	assert !actual.contains(password)
	_ := mail_fake_smtp_wait(done)
}

fn test_mail_send_smtp_rcpt_failure() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	smtp_port, done := mail_fake_smtp_start(MailFakeSmtpOptions{
		rcpt_reply: '550 5.1.1 User unknown\r\n'
	})
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', 2525, smtp_port))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_smtp_failed')
	_ := mail_fake_smtp_wait(done)
}

fn test_mail_send_smtp_greeting_failure() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	smtp_port, done := mail_fake_smtp_start(MailFakeSmtpOptions{
		greeting: '554 5.7.1 Service unavailable\r\n'
	})
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', 2525, smtp_port))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_smtp_failed')
	_ := mail_fake_smtp_wait(done)
}

fn test_mail_send_smtp_connect_failure() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	port := mail_host_test_free_port()
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', 2525, port))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_smtp_failed')
}

fn test_mail_send_smtp_timeout() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	password := 's3cr3t-pass'
	smtp_port, done := mail_fake_smtp_start(MailFakeSmtpOptions{
		silent_greeting:   true
		greeting_delay_ms: 400
	})
	mail_host_test_set_many(store, mail_host_test_full_config(password, 2525, smtp_port))
	mail_host_test_set(store, 'mail_timeout_ms', '100')
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.send({to: "bob@example.com", subject: "s", text: "t"})', 'mail_timeout')
	_ := mail_fake_smtp_wait(done)
}

fn test_mail_host_pending_smtp_does_not_block_lane_timers() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	port, done := mail_fake_smtp_start(MailFakeSmtpOptions{
		silent_greeting: true
		greeting_delay_ms: 600
	})
	mail_host_test_set_many(store, mail_host_test_full_config('test-password', 2525, port))
	mail_host_test_set(store, 'mail_timeout_ms', '400')
	entry := os.join_path(root, 'app.js')
	os.write_file(entry, '
		globalThis.__vhttpd_handle = async ctx => {
			const pending = vhttpdHost.mail.send({ to: "bob@example.com", subject: "s", text: "t" });
			if (!(pending instanceof Promise)) throw Error("expected a Promise");
			const settled = pending.then(() => "sent", error => error.name + ":" + error.message);
			const timer = new Promise(resolve => setTimeout(() => resolve("timer"), 5));
			if (await Promise.race([settled, timer]) !== "timer") throw Error("SMTP blocked the timer");
			return ctx.text(await settled);
		};
	') or { panic(err) }
	exec := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count: 1
		app_entry: entry
		module_root: root
		runtime_profile: 'node'
		enable_network: true
		variables: store
	})
	defer { exec.close() }
	mut host := NoOpAppFacade{}
	result := exec.dispatch_http_with_host(mut host, HttpLogicDispatchRequest{
		method: 'GET'
		path: '/'
		req: http.Request{ method: .get, url: '/', host: 'example.test' }
	}) or { panic(err) }
	assert result.response.status == 200, result.response.body
	assert result.response.body == 'TimeoutError:mail_timeout'
	_ := mail_fake_smtp_wait(done)
}

fn test_mail_projection_date_and_reply_headers() ! {
	assert mail_date_unix('Sat, 26 Dec 2026 22:52:53 +0800') == 1798296773
	assert mail_date_unix('invalid') == 0
	assert mail_date_unix('26 Dec 2026 14:52:53 +0000') == 1798296773
	input := mail_parse_send_request('{"to":"a@example.org","subject":"s","text":"t","in_reply_to":"<p@example.org>","references":["<root@example.org>","<p@example.org>"]}')!
	assert input.headers['References'] == '<root@example.org> <p@example.org>'
	assert input.headers['In-Reply-To'] == '<p@example.org>'
	for id in ['bad', '<test@a> <x@b>', '<test@a>\r\nBcc: <x@b>'] {
		assert !mail_valid_thread_id(id)
	}
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	mut fixture := mail_host_test_fixture(mail_host_test_store(root), false)
	defer { fixture.close() }
	value := fixture.session.context().eval('vhttpdHost.mail.cleanText("OK https://example.org/doc https://example.org/a?access_token=SECRET\\n> quoted")')!
	defer { value.free() }
	assert value.to_string() == 'OK https://example.org/doc [敏感链接已隐藏]'
}

fn test_mail_list_and_search_imap() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	imap_port, done := mail_fake_imap_start(MailFakeImapOptions{
		connections: 4
		messages:    mail_host_test_summary_messages()
	})
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', imap_port, 2525))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	all_payload := fixture.call_json('vhttpdHost.mail.list()')
	all_messages := json.decode[[]MailHostTestSummary](all_payload) or { panic(err) }
	assert all_messages.len == 3
	assert all_messages[0].uid == 103
	assert all_messages[1].uid == 102
	assert all_messages[2].uid == 101
	assert all_messages[0].from == 'Carol <carol@example.com>'
	assert all_messages[0].subject == 'Third'
	assert all_messages[0].date == 'Wed, 3 Dec 2026 12:00:00 +0000'
	assert all_messages[0].message_id == '<msg-103@example.com>'
	assert all_messages[0].in_reply_to == '<msg-102@example.com>'
	assert all_messages[1].from == 'Bob <bob@example.com>'
	assert all_messages[1].subject == '你好'
	assert all_messages[1].in_reply_to == ''
	assert all_messages[2].subject == 'Hello'
	assert all_messages[2].in_reply_to == '<msg-100@example.com>'
	limited_payload := fixture.call_json('vhttpdHost.mail.list({limit: 2})')
	limited := json.decode[[]MailHostTestSummary](limited_payload) or { panic(err) }
	assert limited.len == 2
	assert limited[0].uid == 103
	assert limited[1].uid == 102
	unseen_payload := fixture.call_json('vhttpdHost.mail.list({unseen_only: true})')
	unseen := json.decode[[]MailHostTestSummary](unseen_payload) or { panic(err) }
	assert unseen.len == 1
	assert unseen[0].uid == 102
	search_payload := fixture.call_json('vhttpdHost.mail.search("SUBJECT hello")')
	searched := json.decode[[]MailHostTestSummary](search_payload) or { panic(err) }
	assert searched.len == 1
	assert searched[0].uid == 102
	result := mail_fake_imap_wait(done)
	assert result.error == ''
	assert mail_host_test_transcript_has(result.transcript, 'LOGIN "agent@example.com" "s3cr3t-pass"')
	assert mail_host_test_transcript_has(result.transcript, 'EXAMINE "INBOX"')
	assert mail_host_test_transcript_has(result.transcript, 'UID SEARCH ALL')
	assert mail_host_test_transcript_has(result.transcript, 'UID FETCH 101:103 (UID ENVELOPE)')
	assert mail_host_test_transcript_has(result.transcript, 'UID FETCH 102:103 (UID ENVELOPE)')
	assert mail_host_test_transcript_has(result.transcript, 'UID SEARCH UNSEEN')
	assert mail_host_test_transcript_has(result.transcript, 'UID FETCH 102 (UID ENVELOPE)')
	assert mail_host_test_transcript_has(result.transcript, 'UID SEARCH SUBJECT hello')
}

fn test_mail_uid_page_keeps_upper_bound_and_rejects_stale_reads() ! {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	imap_port, done := mail_fake_imap_start(MailFakeImapOptions{
		connections: 3
		search_other: '101 102 103'
		messages: mail_host_test_summary_messages()
	})
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', imap_port, 2525))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	first := json.decode[VjsxMailPage](fixture.call_json('vhttpdHost.mail.list({uid_after:0,limit:2})'))!
	assert first.uid_validity == 1 && first.uid_until == 199 && first.uid_after == 102
	assert first.items.map(it.uid) == [u32(101), 102]
	last := json.decode[VjsxMailPage](fixture.call_json('vhttpdHost.mail.list({uid_after:102,uid_until:199,uid_validity:1})'))!
	assert last.items.map(it.uid) == [u32(103)]
	assert last.uid_after == 199
	fixture.expect_error('vhttpdHost.mail.read(101,{uid_validity:2})', 'mail_imap_failed')
	result := mail_fake_imap_wait(done)
	assert mail_host_test_transcript_has(result.transcript, 'UID SEARCH UID 103:199')
	assert !mail_host_test_transcript_has(result.transcript, 'BODY.PEEK')
}

fn test_mail_uid_page_without_uidnext_freezes_search_and_resumes() ! {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	imap_port, done := mail_fake_imap_start(MailFakeImapOptions{
		connections: 5
		uid_codes: '* OK [UIDVALIDITY 1] ok\r\n'
		search_other: '101 102 103'
		messages: mail_host_test_summary_messages()
	})
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', imap_port, 2525))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	first := json.decode[VjsxMailPage](fixture.call_json('vhttpdHost.mail.list({uid_after:0,limit:2})'))!
	assert first.uid_validity == 1 && first.uid_until == 103 && first.uid_after == 102
	assert first.items.map(it.uid) == [u32(101), 102]
	next := json.decode[VjsxMailPage](fixture.call_json('vhttpdHost.mail.list({uid_after:102,uid_until:103,uid_validity:1})'))!
	assert next.items.map(it.uid) == [u32(103)]
	assert next.uid_until == 103 && next.uid_after == 103
	// The server also returns 103, which arrived outside this older snapshot.
	last := json.decode[VjsxMailPage](fixture.call_json('vhttpdHost.mail.list({uid_after:101,uid_until:102,uid_validity:1})'))!
	assert last.items.map(it.uid) == [u32(102)]
	assert last.uid_after == 102 && last.uid_until == 102
	idle := json.decode[VjsxMailPage](fixture.call_json('vhttpdHost.mail.list({uid_after:110,uid_validity:1})'))!
	assert idle.items.len == 0 && idle.uid_until == 110 && idle.uid_after == 110
	reset := json.decode[VjsxMailPage](fixture.call_json('vhttpdHost.mail.list({uid_after:110,uid_until:120,uid_validity:2})'))!
	assert reset.uid_validity == 1 && reset.uid_after == 103 && reset.uid_until == 103
	assert reset.items.len == 3
	result := mail_fake_imap_wait(done)
	assert result.transcript.filter(it.contains('UID SEARCH ')).len == 5
	assert mail_host_test_transcript_has(result.transcript, 'UID SEARCH UID 1:*')
	assert mail_host_test_transcript_has(result.transcript, 'UID SEARCH UID 102:102')
	assert mail_host_test_transcript_has(result.transcript, 'UID SEARCH UID 111:*')
	assert !mail_host_test_transcript_has(result.transcript, 'BODY.PEEK')
}

fn test_mail_uid_page_without_uidnext_empty_and_errors() ! {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	for i, options in [
		MailFakeImapOptions{uid_codes: '* OK [UIDVALIDITY 1] ok\r\n* OK [UIDNEXT 0] next\r\n', search_other: ''},
		MailFakeImapOptions{uid_codes: ''},
		MailFakeImapOptions{uid_codes: '* OK [UIDVALIDITY 1] ok\r\n', search_fail: true},
		MailFakeImapOptions{uid_codes: '* OK [UIDVALIDITY 1] ok\r\n', search_other: '102'},
	] {
		imap_port, done := mail_fake_imap_start(options)
		mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', imap_port, 2525))
		mut fixture := mail_host_test_fixture(store, true)
		defer { fixture.close() }
		js := 'vhttpdHost.mail.list({uid_after:0})'
		if i == 0 {
			page := json.decode[VjsxMailPage](fixture.call_json(js))!
			assert page.uid_validity == 1 && page.uid_after == 0 && page.uid_until == 0
			assert page.items.len == 0
		} else {
			fixture.expect_error(js, 'mail_imap_failed')
		}
		result := mail_fake_imap_wait(done)
		if i == 1 { assert !mail_host_test_transcript_has(result.transcript, 'UID SEARCH') }
	}
}

fn test_mail_read_imap_full_message_uses_body_peek() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	envelope := mail_fake_envelope('Mon, 1 Dec 2026 10:00:00 +0000', '', 'Alice', 'alice',
		'example.com', 'Bob', 'bob', 'example.com',
		'=?UTF-8?B?' + base64.encode_str('<msg-100@example.com>') + '?=',
		'=?UTF-8?B?' + base64.encode_str('<msg-101@example.com>') + '?=')
	imap_port, done := mail_fake_imap_start(MailFakeImapOptions{
		messages: [
			MailFakeImapMessage{
				uid: 101
				envelope: envelope
				raw: mail_host_test_raw_message
			},
		]
	})
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', imap_port, 2525))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	payload := fixture.call_json('vhttpdHost.mail.read(101)')
	message := json.decode[MailHostTestFull](payload) or { panic(err) }
	assert message.uid == 101
	assert message.from == 'Alice <alice@example.com>'
	assert message.to == ['Bob <bob@example.com>']
	assert message.subject == 'Hello 世界'
	assert message.date == 'Mon, 1 Dec 2026 10:00:00 +0000'
	assert message.message_id == '<msg-101@example.com>'
	assert message.in_reply_to == '<msg-100@example.com>'
	assert message.references == '<msg-100@example.com> <msg-99@example.com>'
	assert message.text == 'Hello world body'
	result := mail_fake_imap_wait(done)
	assert result.error == ''
	assert mail_host_test_transcript_has(result.transcript, 'UID FETCH 101 (UID ENVELOPE BODY.PEEK[])')
	assert mail_host_test_transcript_has(result.transcript, 'LOGOUT')
}

fn test_mail_read_missing_uid() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	imap_port, done := mail_fake_imap_start(MailFakeImapOptions{})
	mail_host_test_set_many(store, mail_host_test_full_config('s3cr3t-pass', imap_port, 2525))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.read(999)', 'mail_message_not_found')
	result := mail_fake_imap_wait(done)
	assert result.error == ''
	assert mail_host_test_transcript_has(result.transcript, 'UID FETCH 999 (UID ENVELOPE BODY.PEEK[])')
	assert mail_host_test_transcript_has(result.transcript, 'LOGOUT')
}

fn test_mail_imap_identification_is_opt_in_and_host_scoped() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	port, done := mail_fake_imap_start(MailFakeImapOptions{
		connections: 3
		messages: mail_host_test_summary_messages()
	})
	mail_host_test_set_many(store, mail_host_test_full_config('test', port, 2525))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	fixture.expect_error('vhttpdHost.mail.list({imap_id:{name:"x"+String.fromCharCode(13),version:"1"}})', 'invalid_mail_request')
	fixture.expect_error('vhttpdHost.mail.read(101,{imap_id:{name:"x",version:1}})', 'invalid_mail_request')
	fixture.call_json('vhttpdHost.mail.list({imap_id:{name:"vhttpd",version:"1",host:"127.0.0.1"}})')
	fixture.call_json('vhttpdHost.mail.search("ALL",{imap_id:{name:"vhttpd",version:"1",host:"other.test"}})')
	fixture.call_json('vhttpdHost.mail.read(101,{imap_id:{name:"vhttpd",version:"1"}})')
	lines := mail_fake_imap_wait(done).transcript
	assert lines.filter(it.contains(' ID ')).len == 2
	assert lines[1].ends_with('ID ("name" "vhttpd" "version" "1")')
	assert lines[2].contains(' EXAMINE ')
}

fn test_mail_imap_error_paths_redact_password() {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	password := 's3cr3t-pass'
	mail_host_test_set_many(store, mail_host_test_full_config(password, 2525, 2525))
	mut fixture := mail_host_test_fixture(store, true)
	defer { fixture.close() }
	// LOGIN rejected, and the server echoes the password in its error text.
	login_port, login_done := mail_fake_imap_start(MailFakeImapOptions{
		login_fail:       true
		login_error_text: 'bad password ${password}'
	})
	mail_host_test_set(store, 'mail_imap_port', login_port.str())
	login_error := fixture.call_error('vhttpdHost.mail.list()')
	assert login_error == 'mail_imap_failed'
	assert !login_error.contains(password)
	_ := mail_fake_imap_wait(login_done)
	// EXAMINE rejected.
	examine_port, examine_done := mail_fake_imap_start(MailFakeImapOptions{
		examine_fail: true
	})
	mail_host_test_set(store, 'mail_imap_port', examine_port.str())
	examine_error := fixture.call_error('vhttpdHost.mail.list()')
	assert examine_error == 'mail_imap_failed'
	assert !examine_error.contains(password)
	_ := mail_fake_imap_wait(examine_done)
	// UID SEARCH rejected.
	search_port, search_done := mail_fake_imap_start(MailFakeImapOptions{
		search_fail: true
	})
	mail_host_test_set(store, 'mail_imap_port', search_port.str())
	search_error := fixture.call_error('vhttpdHost.mail.search("ALL")')
	assert search_error == 'mail_imap_failed'
	assert !search_error.contains(password)
	_ := mail_fake_imap_wait(search_done)
	// Server refuses the session at the greeting.
	bye_port, bye_done := mail_fake_imap_start(MailFakeImapOptions{
		greeting: '* BYE maintenance\r\n'
	})
	mail_host_test_set(store, 'mail_imap_port', bye_port.str())
	bye_error := fixture.call_error('vhttpdHost.mail.list()')
	assert bye_error == 'mail_imap_failed'
	assert !bye_error.contains(password)
	_ := mail_fake_imap_wait(bye_done)
	// No response within the configured timeout.
	timeout_port, timeout_done := mail_fake_imap_start(MailFakeImapOptions{
		silent_greeting:   true
		greeting_delay_ms: 400
	})
	mail_host_test_set(store, 'mail_imap_port', timeout_port.str())
	mail_host_test_set(store, 'mail_timeout_ms', '100')
	fixture.expect_error('vhttpdHost.mail.list()', 'mail_timeout')
	_ := mail_fake_imap_wait(timeout_done)
}

fn test_mail_config_resolution_identity_and_tls_defaults() ! {
	root := mail_host_test_root()
	defer { os.rmdir_all(root) or {} }
	store := mail_host_test_store(root)
	mail_host_test_set_many(store, {
		'mail_address':   'agent@example.com'
		'mail_password':  's3cr3t-pass'
		'mail_identity':  'codex'
		'mail_imap_host': 'imap.example.com'
		'mail_imap_port': '993'
		'mail_smtp_host': 'smtp.example.com'
		'mail_smtp_port': '465'
	})
	cfg := mail_resolve_config(store, true, true)!
	assert cfg.from_address == 'agent+codex@example.com'
	assert cfg.imap_tls == .ssl
	assert cfg.smtp_tls == .ssl
	assert cfg.timeout_ms == mail_default_timeout_ms
	mail_host_test_set(store, 'mail_imap_port', '143')
	mail_host_test_set(store, 'mail_smtp_port', '587')
	cfg_starttls := mail_resolve_config(store, true, true)!
	assert cfg_starttls.imap_tls == .starttls
	assert cfg_starttls.smtp_tls == .starttls
	mail_host_test_set(store, 'mail_imap_tls', 'none')
	mail_host_test_set(store, 'mail_smtp_tls', 'none')
	cfg_plain := mail_resolve_config(store, true, true)!
	assert cfg_plain.imap_tls == .none
	assert cfg_plain.smtp_tls == .none
	assert cfg_plain.ca_bundle == ''
	mail_host_test_set(store, 'mail_identity', '')
	cfg_plain_identity := mail_resolve_config(store, true, true)!
	assert cfg_plain_identity.from_address == 'agent@example.com'
}

fn test_mail_header_encoding_helpers() {
	encoded := mail_encode_header('Hello 世界')
	assert encoded.starts_with('=?UTF-8?B?')
	assert mail_decode_header(encoded) == 'Hello 世界'
	assert mail_decode_header('=?UTF-8?Q?Hello_=E4=B8=96=E7=95=8C?=') == 'Hello 世界'
	assert mail_decode_header('plain subject') == 'plain subject'
	assert mail_dot_stuff('a\r\n.b\r\n..c\r\n') == 'a\r\n..b\r\n...c\r\n'
}

fn test_mail_attachments_validation_and_limits() {
 for name in ['../x','/etc/passwd','a\\b','bad\r\nBcc:x','.','..','a\u202eexe.png','ok".txt'] {
  assert !mail_safe_filename(name)
 }
 assert mail_safe_filename('周报.pdf')
 assert !mail_safe_type('text/plain\r\nBad: true')
 assert !mail_safe_type('a/b/c')
 if _:=mail_upload_file(app_variables.Store{},MailFileUpload{filename:'x',data_base64:'!not-base64'}) {
  assert false
 }else{
  assert err.msg()=='invalid_attachment_encoding'
 }
 if _:=mail_store_file(app_variables.Store{},'x','text/plain',[]u8{len:mail_attachment_limit+1}) {
  assert false
 }else{
  assert err.msg()=='attachment_too_large'
 }
}
