module executor

import encoding.base64
import io
import net
import net.sasl
import net.ssl
import strings
import vjsx

const mail_smtp_failed = 'mail_smtp_failed'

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

fn mail_smtp_deliver(cfg VjsxMailConfig, recipients []string, raw_message string, token vjsx.RuntimeHostAsyncCancelToken) ! {
	mut conn := mail_smtp_open(cfg)!
	defer {
		conn.close()
	}
	conn.ehlo(cfg)!
	if cfg.smtp_tls == MailTlsMode.starttls {
		conn.write('STARTTLS\r\n')!
		reply := conn.read_reply_code()!
		if reply != 220 {
			return error(mail_smtp_failed)
		}
		conn.upgrade_tls(cfg)!
		conn.ehlo(cfg)!
	}
	plain := mail_sasl_plain(cfg.address, cfg.password) or {
		return error(mail_smtp_failed)
	}
	conn.write('AUTH PLAIN ${base64.encode_str(plain)}\r\n')!
	auth_reply := conn.read_reply_code()!
	if auth_reply != 235 {
		return error(mail_smtp_failed)
	}
	conn.write('MAIL FROM:<${cfg.from_address}>\r\n')!
	from_reply := conn.read_reply_code()!
	if from_reply != 250 {
		return error(mail_smtp_failed)
	}
	for recipient in recipients {
		conn.write('RCPT TO:<${recipient}>\r\n')!
		rcpt_reply := conn.read_reply_code()!
		if rcpt_reply != 250 && rcpt_reply != 251 {
			return error(mail_smtp_failed)
		}
	}
	if token.is_cancelled() {
		return error('mail_smtp_cancelled')
	}
	conn.write('DATA\r\n')!
	data_reply := conn.read_reply_code()!
	if data_reply != 354 {
		return error(mail_smtp_failed)
	}
	if token.is_cancelled() {
		return error('mail_smtp_cancelled')
	}
	conn.write(mail_dot_stuff(raw_message) + '.\r\n')!
	done_reply := conn.read_reply_code()!
	if done_reply != 250 {
		return error(mail_smtp_failed)
	}
	conn.write('QUIT\r\n') or {}
	_ := conn.read_reply_code() or { 0 }
}

fn mail_smtp_open(cfg VjsxMailConfig) !&MailSmtpConnection {
	mut conn := &MailSmtpConnection{}
	conn.tcp = net.dial_tcp('${cfg.smtp_host}:${cfg.smtp_port}') or {
		return error(mail_smtp_failed)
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
	reply := conn.read_reply_code() or {
		conn.close()
		return err
	}
	if reply != 220 {
		conn.close()
		return error(mail_smtp_failed)
	}
	return conn
}

fn (mut c MailSmtpConnection) upgrade_tls(cfg VjsxMailConfig) ! {
	c.ssl_conn = ssl.new_ssl_conn(
		validate:               true
		verify:                 cfg.ca_bundle
		in_memory_verification: false
	) or { return error(mail_smtp_failed) }
	mut ssl_conn := c.ssl_conn or { return error(mail_smtp_failed) }
	ssl_conn.connect(mut c.tcp, mail_smtp_tls_hostname(cfg.smtp_host)) or {
		return error(mail_smtp_failed)
	}
	c.encrypted = true
	c.reader = io.new_buffered_reader(reader: ssl_conn)
}

fn (mut c MailSmtpConnection) ehlo(cfg VjsxMailConfig) ! {
	domain := cfg.address.all_after('@')
	host := if domain != '' { domain } else { 'localhost' }
	c.write('EHLO ${host}\r\n')!
	reply := c.read_reply_code()!
	if reply != 250 {
		return error(mail_smtp_failed)
	}
}

fn (mut c MailSmtpConnection) write(data string) ! {
	bytes := data.bytes()
	if c.encrypted {
		mut ssl_conn := c.ssl_conn or { return error(mail_smtp_failed) }
		ssl_conn.write(bytes) or { return error(mail_smtp_failed) }
		return
	}
	c.tcp.write(bytes) or { return error(mail_smtp_failed) }
}

fn (mut c MailSmtpConnection) read_reply_code() !int {
	for {
		mut reader := c.reader or { return error(mail_smtp_failed) }
		line := reader.read_line() or { return error(mail_smtp_failed) }
		if line.len < 3 || !mail_is_digits(line[..3]) {
			return error(mail_smtp_failed)
		}
		if line.len > 3 && line[3] == `-` {
			continue
		}
		return line[..3].int()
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
