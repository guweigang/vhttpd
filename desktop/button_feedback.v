module main

import ui2

struct ButtonFeedback {
mut:
	pending    string
	active     string
	background u32
	seen       bool
}

fn button_feedback_progress(progress f64) f64 {
	// Reach the tint in about 30 ms, then fade back over the rest of the pulse.
	return if progress < 0.2 { progress / 0.2 } else { (1.0 - progress) / 0.8 }
}

fn button_feedback_tint(background u32, foreground u32) u32 {
	if background == workbench_colors.primary_background {
		return mix_workbench_color(background, 0x000000, 16)
	}
	return mix_workbench_color(background, foreground, 10)
}

fn (mut feedback ButtonFeedback) paint(id string, background u32, foreground u32, enabled bool) {
	if !enabled { return }
	if feedback.active == id && feedback.background == background {
		feedback.seen = true
	}
	if feedback.pending != id { return }
	feedback.clear_active()
	feedback.pending = ''
	feedback.active = id
	feedback.background = background
	feedback.seen = true
	ui2.animation(ui2.AnimationConfig{
		duration:      0.16
		transition_fn: button_feedback_progress
		background:    button_feedback_tint(background, foreground)
		fill_mode:     'none'
	}).start('${id}_container')
}

fn (mut feedback ButtonFeedback) finish_frame() {
	feedback.pending = ''
	if feedback.active != '' && (!feedback.seen
		|| ui2.animation_info('${feedback.active}_container').status != .running) {
		feedback.clear_active()
	}
	feedback.seen = false
}

fn (mut feedback ButtonFeedback) clear_active() {
	if feedback.active == '' { return }
	target := '${feedback.active}_container'
	if ui2.animation_info(target).status != .idle {
		ui2.clear_animation(target)
	}
	feedback.active = ''
}

fn handle_workbench_input(event string) {
	mut app := unsafe { workshop }
	app.button_feedback.pending = event
	handle_event(event)
}
