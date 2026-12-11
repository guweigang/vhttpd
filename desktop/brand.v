module main

import ui

fn sidebar_brand(mark string) ui.Element {
	// AppKit's Latin baseline in the bundled CJK face sits higher than the caption.
	title_y := $if macos {8.0} $else {0.0}
	return ui.view('sidebar_brand',ui.rect(20,20,176,42),ui.BoxStyle{transparent:true},[
		ui.Element{...ui.image('brand_mark',mark,ui.rect(0,-1,44,44)),accessibility_label:'vhttpd 品牌标志'},
		ui.label('brand','vhttpd',ui.rect(52,title_y,124,24),ui.TextStyle{size:20,color:workbench_colors.ink,bold:true}),
		ui.label('local_label','workbench ' + desktop_version.all_before('-').all_before('+'),ui.rect(52,22,124,17),ui.TextStyle{size:11,color:workbench_colors.muted}),
	])
}
