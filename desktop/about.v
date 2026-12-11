module main

import os
import ui

fn (app &Workshop) workbench_about_view(width f64) ui.Element {
    dark := ui.component_theme_mode_is_dark(workbench_appearance_mode, workbench_system_appearance)
    logo := os.join_path(os.dir(app.brand_mark), if dark { 'vhttpd-logo-light.png' } else { 'vhttpd-logo.png' })
    return ui.screen(workbench_colors.paper, [
        back_button('about_back', '返回工作台', 24, 20, 132, true),
        ui.view('about_brand', ui.rect((width - 364) / 2, 88, 364, 149), ui.BoxStyle{transparent: true}, [
            ui.Element{...ui.image('about_logo', logo, ui.rect(24, 24, 316, 101)), accessibility_label: 'vhttpd'},
        ]),
        ui.label('about_product', 'vhttpd workbench ' + desktop_version, ui.rect(24, 246, width - 48, 34), ui.TextStyle{size: 18, bold: true, color: workbench_colors.ink, align: .center}),
        ui.label('about_release', ui_text('发布于 {0}').replace('{0}', desktop_release_date()), ui.rect(24, 286, width - 48, 24), ui.TextStyle{size: 13, color: workbench_colors.muted, align: .center}),
        ui.label('about_powered', 'Powered by vlang & ui', ui.rect(24, 326, width - 48, 22), ui.TextStyle{size: 12, color: workbench_colors.muted, align: .center}),
        ui.label('about_copyright', '© Bullsoft.org', ui.rect(24, 370, width - 48, 22), ui.TextStyle{size: 12, color: workbench_colors.muted, align: .center}),
    ])
}
