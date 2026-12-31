module app_variables

import crypto.sha256
import json2 as json
import os
import time

// Manifest limits are host policy, never read from user-supplied settings.
pub fn (s Store) policy(name string) string {
	item := s.declarations[name] or { return '' }
	return item.default_value or { '' }
}

fn (s Store) for_workspace(id string) !Store {
	if id.len != 24 || !id.bytes().all(it.is_hex_digit()) || !s.hosted() || s.key == '' {
		return error('unauthorized')
	}
	return Store{ ...s, key: sha256.hexhash(s.key + ':' + id), workspace: id }
}

struct UsageCounter {
mut:
	day   i64
	count i64
}

// Transactional outboxes need the policy and pre-upgrade usage without
// consuming a slot or exposing the owner's audit log to a delegated caller.
struct DailyQuota {
	day         i64
	daily_limit i64
	legacy_used i64
}

fn (s Store) daily_quota() !string {
	mut db := s.open()!
	mut value := &UsageCounter{}
	// Returning the original bytes makes update a locked read. Unlike get,
	// this distinguishes an absent counter from an unreadable file.
	db.update('usage', s.key, fn [s, mut value] (raw string) !string {
		current := s.counter(raw)!
		value.day = current.day
		value.count = current.count
		return raw
	})!
	return json.encode(DailyQuota{
		day:         value.day
		daily_limit: s.policy('managed_daily_limit').i64()
		legacy_used: value.count
	})
}

struct WorkspaceAudit {
	at      i64
	actor   string
	action  string
	outcome string
}

struct WorkspaceJob {
	id string
mut:
	enabled  bool
	due      i64
	last     i64
	result   string
	failures int
}

struct WorkspaceReport {
	daily_limit i64
	daily_used  i64
	blob_limit  i64
	blob_used   i64
	job         WorkspaceJob
	events      []WorkspaceAudit
}

fn (s Store) audit(actor string, action string, outcome string) ! {
	if action.len > 48 || action == '' || !action.bytes().all(it.is_alnum() || it == 95 || it == 46)
		|| outcome !in ['ok', 'denied', 'error', 'unknown', 'accepted', 'limit'] {
		return error('invalid_event')
	}
	event := WorkspaceAudit{ at: time.now().unix(), actor: actor, action: action, outcome: outcome }
	mut db := s.open()!
	db.update('audit', s.key, fn [event] (raw string) !string {
		mut entries := if raw == '' {
			[]WorkspaceAudit{}
		} else {
			json.decode[[]WorkspaceAudit](raw)!
		}
		entries << event
		if entries.len > 200 { entries.delete(0) }
		return json.encode(entries)
	})!
}

fn (s Store) counter(raw string) !UsageCounter {
	day := time.now().unix() / 86400
	if raw != '' {
		prev := json.decode[UsageCounter](raw)!
		if prev.day >= day { return prev }
	}
	return UsageCounter{ day: day }
}

fn (s Store) consume() ! {
	limit := s.policy('managed_daily_limit').i64()
	mut db := s.open()!
	db.update('usage', s.key, fn [s, limit] (raw string) !string {
		mut value := s.counter(raw)!
		if value.count >= limit { return error('daily_limit') }
		value.count++
		return json.encode(value)
	})!
}

fn blob_usage(dir string) !i64 {
	mut size := i64(0)
	for name in os.ls(dir)! {
		path := os.join_path(dir, name)
		if os.is_link(path) || !os.is_file(path) { return error('unsafe_blob_store') }
		size += i64(os.file_size(path))
	}
	return size
}

fn (s Store) report() !string {
	mut db := s.open()!
	count := if item := db.get('usage', s.key) { s.counter(item.value)!.count } else { i64(0) }
	job := if item := db.get('subscriptions', s.key) {
		json.decode[WorkspaceJob](item.value)!
	} else {
		WorkspaceJob{}
	}
	events := if item := db.get('audit', s.key) {
		json.decode[[]WorkspaceAudit](item.value)!
	} else {
		[]WorkspaceAudit{}
	}
	return json.encode(WorkspaceReport{
		daily_limit: s.policy('managed_daily_limit').i64()
		daily_used:  count
		blob_limit:  s.policy('managed_blob_bytes').i64()
		blob_used:   blob_usage(s.blob_dir()!)!
		job:         job
		events:      events.reverse()
	})
}

// Selection is bounded to one due subscription per invocation. The persisted
// lease defers retries after interruption, including process restarts.
fn (s Store) next_job() !string {
	mut db := s.open()!
	now := time.now().unix()
	mut selected := WorkspaceJob{}
	for row in db.list('subscriptions')! {
		job := json.decode[WorkspaceJob](row.value)!
		if !job.enabled || job.due > now || (selected.id != '' && selected.due <= job.due) {
			continue
		}
		if s.for_workspace(job.id)!.key == row.key { selected = job }
	}
	if selected.id == '' { return '{}' }
	scoped := s.for_workspace(selected.id)!
	db.update('subscriptions', scoped.key, fn [now] (raw string) !string {
		mut job := json.decode[WorkspaceJob](raw)!
		if !job.enabled || job.due > now { return error('job_busy') }
		job.due = now + 120
		return json.encode(job)
	})!
	return json.encode({
		'workspace_id': selected.id
		'lease': (now + 120).str()
		'mailbox':      scoped.managed_mail()!['address']
	})
}

pub fn (s Store) read_job_scope(id string) !Store {
	scoped := s.for_workspace(id)!
	mut db := scoped.open()!
	job := json.decode[WorkspaceJob](db.get('subscriptions', scoped.key)!.value)!
	if !job.enabled || job.id != id { return error('unauthorized') }
	return scoped
}

fn (s Store) validate_job(id string, lease string, mailbox string) !string {
	scoped := s.read_job_scope(id)!
	mut db := scoped.open()!
	job := json.decode[WorkspaceJob](db.get('subscriptions', scoped.key)!.value)!
	if lease == '' || job.due.str() != lease || !job.enabled
		|| scoped.managed_mail()!['address'] != mailbox {
		return error('stale_job')
	}
	return '{"ok":true}'
}

fn (s Store) finish_job(id string, ok bool, lease string) !string {
	scoped := s.read_job_scope(id)!
	mut db := scoped.open()!
	now := time.now().unix()
	interval := s.policy('managed_job_seconds').int()
	if interval < 1 { return error('invalid_interval') }
	db.update('subscriptions', scoped.key, fn [now, ok, interval, lease] (raw string) !string {
		mut job := json.decode[WorkspaceJob](raw)!
		if !job.enabled || (lease != '' && lease != job.due.str()) { return error('stale_job') }
		job.last = now
		job.result = if ok { 'ok' } else { 'error' }
		job.failures = if ok {
			0
		} else if job.failures >= 5 {
			5
		} else {
			job.failures + 1
		}
		job.due = now + i64(interval) * (1 << job.failures)
		return json.encode(job)
	})!
	scoped.audit('scheduler', 'scheduled', if ok { 'ok' } else { 'error' })!
	return '{"ok":true}'
}

fn (s Store) control(op string, auth string, input map[string]string) !string {
	who := s.local_principal(auth)
	if who == '' { return error('unauthorized') }
	if op == 'daily_quota' { return s.daily_quota()! }
	if op == 'audit' {
		s.audit(who, input['action'], input['outcome'])!
	} else if op == 'consume' {
		s.consume() or {
			s.audit(who, 'quota', 'limit')!
			return err
		}
	} else {
		if who != 'owner' { return error('forbidden') }
		if op == 'report' { return s.report()! }
		if op != 'subscribe' || input['enabled'] !in ['true', 'false'] {
			return error('invalid_action')
		}
		enabled := input['enabled'] == 'true'
		if enabled && s.managed_mail()!['password'] == '' { return error('mailbox_required') }
		mut db := s.open()!
		job := WorkspaceJob{ id: s.workspace, enabled: enabled }
		db.put('subscriptions', s.key, json.encode(job))!
		s.audit(who, if enabled { 'subscribe' } else { 'unsubscribe' }, 'ok')!
	}
	return '{"ok":true}'
}
