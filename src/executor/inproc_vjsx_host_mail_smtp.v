module executor

import encoding.base64
import io
import net
import net.sasl
import net.ssl
import strings

struct MailSmtpReply {
	code int
	text string
}

struct MailSmtpConnection {
mut:
	tcp       net.TcpConn
	ssl_conn  ?&ssl.SSLConn
	reader    ?&io.BufferedReader
	encrypted bool
	closed    bool
}

fn mail_sasl_plain(username string, password string) ?string {
	plain := sasl.encode_plain(authcid: username, password: password) or { return none }
	return plain
}

fn mail_smtp_tls_hostname(hostname string) string {
	if hostname.len > 2 && hostname[0] == `[` && hostname[hostname.len - 1] == `]` {
		return hostname[1..hostname.len - 1]
	}
	return hostname
}

fn mail_smtp_deliver(cfg VjsxMailConfig, recipients []string, raw_message string) ! {
	mut conn := mail_smtp_open(cfg)!
	defer {
		conn.close()
	}
	conn.ehlo(cfg)!
	if cfg.smtp_tls == MailTlsMode.starttls {
		conn.write('STARTTLS\r\n')!
		reply := conn.read_reply()!
		if reply.code != 220 {
			return error('mail_smtp_error:starttls_refused:${reply.code}')
		}
		conn.upgrade_tls(cfg)!
		conn.ehlo(cfg)!
	}
	plain := mail_sasl_plain(cfg.address, cfg.password) or {
		return error('mail_smtp_error:auth_encode_failed')
	}
	conn.write('AUTH PLAIN ${base64.encode_str(plain)}\r\n')!
	auth_reply := conn.read_reply()!
	if auth_reply.code != 235 {
		return error('mail_smtp_error:auth_failed:${auth_reply.code}')
	}
	conn.write('MAIL FROM:<${cfg.from_address}>\r\n')!
	from_reply := conn.read_reply()!
	if from_reply.code != 250 {
		return error('mail_smtp_error:mail_from_failed:${from_reply.code}')
	}
	for recipient in recipients {
		conn.write('RCPT TO:<${recipient}>\r\n')!
		rcpt_reply := conn.read_reply()!
		if rcpt_reply.code != 250 && rcpt_reply.code != 251 {
			return error('mail_smtp_error:rcpt_failed:${rcpt_reply.code}')
		}
	}
	conn.write('DATA\r\n')!
	data_reply := conn.read_reply()!
	if data_reply.code != 354 {
		return error('mail_smtp_error:data_refused:${data_reply.code}')
	}
	conn.write(mail_dot_stuff(raw_message) + '.\r\n')!
	done_reply := conn.read_reply()!
	if done_reply.code != 250 {
		return error('mail_smtp_error:delivery_failed:${done_reply.code}')
	}
	conn.write('QUIT\r\n') or {}
	_ := conn.read_reply() or { MailSmtpReply{} }
}

fn mail_smtp_open(cfg VjsxMailConfig) !&MailSmtpConnection {
	mut conn := &MailSmtpConnection{}
	conn.tcp = net.dial_tcp('${cfg.smtp_host}:${cfg.smtp_port}') or {
		return error('mail_smtp_error:connect_failed')
	}
	conn.tcp.set_read_timeout(cfg.timeout)
	conn.tcp.set_write_timeout(cfg.timeout)
	if cfg.smtp_tls == MailTlsMode.ssl {
		conn.upgrade_tls(cfg) or {
			conn.close()
			return err
		}
	} else {
		conn.reader = io.new_buffered_reader(reader: conn.tcp)
	}
	reply := conn.read_reply() or {
		conn.close()
		return err
	}
	if reply.code != 220 {
		conn.close()
		return error('mail_smtp_error:unexpected_greeting:${reply.code}')
	}
	return conn
}

fn (mut c MailSmtpConnection) upgrade_tls(cfg VjsxMailConfig) ! {
	c.ssl_conn = ssl.new_ssl_conn(
		validate:               true
		verify:                 cfg.ca_bundle
		in_memory_verification: false
	) or { return error('mail_smtp_error:tls_init_failed') }
	mut ssl_conn := c.ssl_conn or { return error('mail_smtp_error:tls_not_ready') }
	ssl_conn.connect(mut c.tcp, mail_smtp_tls_hostname(cfg.smtp_host)) or {
		return error('mail_smtp_error:tls_handshake_failed')
	}
	c.encrypted = true
	c.reader = io.new_buffered_reader(reader: ssl_conn)
}

fn (mut c MailSmtpConnection) ehlo(cfg VjsxMailConfig) ! {
	domain := cfg.address.all_after('@')
	host := if domain != '' { domain } else { 'localhost' }
	c.write('EHLO ${host}\r\n')!
	reply := c.read_reply()!
	if reply.code != 250 {
		return error('mail_smtp_error:ehlo_failed:${reply.code}')
	}
}

fn (mut c MailSmtpConnection) write(data string) ! {
	bytes := data.bytes()
	if c.encrypted {
		mut ssl_conn := c.ssl_conn or { return error('mail_smtp_error:tls_not_ready') }
		ssl_conn.write(bytes) or { return error('mail_smtp_error:write_failed') }
		return
	}
	c.tcp.write(bytes) or { return error('mail_smtp_error:write_failed') }
}

fn (mut c MailSmtpConnection) read_reply() !MailSmtpReply {
	mut code := 0
	mut text := ''
	for {
		mut reader := c.reader or { return error('mail_smtp_error:not_connected') }
		line := reader.read_line() or { return error('mail_smtp_error:read_failed') }
		if line.len < 3 || !mail_is_digits(line[..3]) {
			return error('mail_smtp_error:invalid_response')
		}
		code = line[..3].int()
		text = if line.len > 4 { line[4..].trim_space() } else { '' }
		if line.len > 3 && line[3] == `-` {
			continue
		}
		break
	}
	return MailSmtpReply{
		code: code
		text: text
	}
}

fn (mut c MailSmtpConnection) close() {
	if c.closed {
		return
	}
	c.closed = true
	if c.encrypted {
		if mut ssl_conn := c.ssl_conn {
			ssl_conn.shutdown() or {}
		}
		c.encrypted = false
	}
	c.tcp.close() or {}
}

fn mail_dot_stuff(message string) string {
	mut sb := strings.new_builder(message.len + 16)
	lines := message.split('\r\n')
	for i, line in lines {
		if line.starts_with('.') {
			sb.write_string('.')
		}
		sb.write_string(line)
		if i < lines.len - 1 {
			sb.write_string('\r\n')
		}
	}
	return sb.str()
}
