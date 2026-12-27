module executor

import app_variables
import encoding.base64
import json2 as json
import net.mail
import rand
import strings

const mail_attachment_limit = 5 * 1024 * 1024
const mail_aggregate_limit = 10 * 1024 * 1024
const mail_attachment_count = 8

struct MailFile {
	filename     string
	content_type string
	sha256       string
	size         int
}

struct MailFileUpload {
	filename     string
	content_type string
	data_base64  string
}

fn mail_safe_filename(name string) bool {
	return name.trim_space() == name && name.len > 0 && name.len <= 180 && name !in [
		'.',
		'..',
	]
		&& !mail_has_control(name) && !name.contains_any('/\\:"') && !name.contains('\u202e')
}

fn mail_safe_type(mime string) bool {
	return mime.len > 2 && mime.len <= 100 && mime.count('/') == 1 && !mime.starts_with('/') && !mime.ends_with('/')
		&& mime.bytes().all(it.is_alnum() || '+-._/'.bytes().contains(it))
}

fn mail_store_file(store app_variables.Store, name string, mime string, bytes []u8) !MailFile {
	if bytes.len > mail_attachment_limit { return error('attachment_too_large') }
	if !mail_safe_filename(name) || !mail_safe_type(mime) { return error(invalid_mail_request) }
	digest := store.put_blob(bytes) or {
		if err.msg() == 'storage_limit' {return err}
		return error('attachment_write_failed')
	}
	return MailFile{ filename: name, content_type: mime, sha256: digest, size: bytes.len }
}

fn mail_upload_file(store app_variables.Store, input MailFileUpload) !MailFile {
	if input.data_base64.len > ((mail_attachment_limit + 2) / 3) * 4 {
		return error('attachment_too_large')
	}
	data := base64.decode(input.data_base64)
	if base64.encode(data) != input.data_base64 { return error('invalid_attachment_encoding') }
	mime := if input.content_type == '' { 'application/octet-stream' } else { input.content_type }
	return mail_store_file(store, input.filename, mime, data)!
}

fn mail_download_file(store app_variables.Store, digest string) !string {
	data := store.get_blob(digest, mail_attachment_limit) or { return error('attachment_unavailable') }
	return json.encode({
		'data_base64': base64.encode(data)
	})
}

fn mail_import_files(store app_variables.Store, parts []mail.Attachment) ![]MailFile {
	if parts.len > mail_attachment_count { return error('attachment_limit') }
	mut size := 0
	for part in parts {
		size += part.data.len
		if part.data.len > mail_attachment_limit || size > mail_aggregate_limit {
			return error('attachment_limit')
		}
	}
	mut out := []MailFile{}
	for i, part in parts {
		name := mail_decode_header(part.filename).trim_space()
		out << mail_store_file(store, if mail_safe_filename(name) {
			name
		} else {
			'attachment-' + (i + 1).str() + '.bin'
		},
			if mail_safe_type(part.mime_type) { part.mime_type } else { 'application/octet-stream' }, part.data)!
	}
	return out
}

fn mail_attachment_body(mut sb strings.Builder, cfg VjsxMailConfig, input VjsxMailSendInput) ! {
	boundary := 'vhttpd-' + rand.uuid_v4()
	sb.write_string('Content-Type: multipart/mixed; boundary="${boundary}"\r\n\r\n')
	sb.write_string('--${boundary}\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n')
	sb.write_string(mail_fold_base64(base64.encode_str(input.text)) + '\r\n')
	mut total := 0
	for file in input.attachments {
		if !mail_safe_filename(file.filename) || !mail_safe_type(file.content_type) {
			return error(invalid_mail_request)
		}
		data := cfg.files.get_blob(file.sha256, mail_attachment_limit) or { return error('attachment_unavailable') }
		total += data.len
		if total > mail_aggregate_limit { return error('attachment_limit') }
		sb.write_string('--${boundary}\r\nContent-Type: ${file.content_type}\r\n')
		encoded := mail_encode_header(file.filename)
		sb.write_string('Content-Disposition: attachment; filename="${encoded}"')
		if !file.filename.is_ascii() {
			escaped := file.filename.bytes().map('%' + it.hex()).join('')
			sb.write_string(";\r\n filename*=UTF-8''${escaped}")
		}
		sb.write_string('\r\nContent-Transfer-Encoding: base64\r\n\r\n')
		sb.write_string(mail_fold_base64(base64.encode(data)) + '\r\n')
	}
	sb.write_string('--${boundary}--\r\n')
}
