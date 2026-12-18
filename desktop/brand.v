module main

import ui

fn sidebar_brand(mark string, sidebar_width f64) ui.Element {
	// AppKit's Latin baseline in the bundled CJK face sits higher than the caption.
	title_y := $if macos { 8.0 } $else { 0.0 }
	width := sidebar_width - 34
	link_width := 58.0
	link_x := width - link_width
	return ui.view('sidebar_brand', ui.rect(20, 18, width, 44), ui.BoxStyle{ transparent: true }, [
		ui.Element{ ...ui.image('brand_mark', mark, ui.rect(0, -1, 44, 44)), accessibility_label: 'vhttpd 品牌标志' },
		ui.label('brand', 'vhttpd', ui.rect(52, title_y, link_x - 52, 24), ui.TextStyle{ size: 20, color: workbench_colors.ink, bold: true }),
		ui.label('local_label', 'workbench ' + desktop_version.all_before('-').all_before('+'), ui.rect(52, 22, width - 52, 17), ui.TextStyle{ size: 11, color: workbench_colors.muted }),
		brand_link('sidebar_website', ui.rect(link_x, 5, link_width, 17), .right),
	])
}

fn brand_url(id string) ?string {
	return match id {
		'sidebar_website', 'about_website' { 'https://vhttpd.dev/' }
		'sidebar_copyright', 'about_copyright' { 'https://bullsoft.org/' }
		else { none }
	}
}

fn brand_link(id string, frame ui.Rect, align ui.Align) ui.Element {
	website := id.ends_with('_website')
	title := match id {
		'sidebar_website' { ui_text('官网 ↗') }
		'about_website' { 'vhttpd.dev ↗' }
		else { '© Bullsoft.org' }
	}
	sidebar := id.starts_with('sidebar_')
	bg := if sidebar { workbench_colors.sidebar } else { workbench_colors.paper }
	color := if website { workbench_colors.accent } else { workbench_colors.muted }
	return painted_button_with_size(id, title, frame, ui.BoxStyle{ bg: bg, radius: 3 }, color,
		true, align, 0, if sidebar { 11.0 } else { 12.0 })
}
