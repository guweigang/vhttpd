#pragma once

#include <windows.h>
#include <oleacc.h>
#include <stdlib.h>
#include <wchar.h>

typedef struct vhttpd_menu_row {
	MSAAMENUINFO accessible;
	struct vhttpd_menu_row *next;
	HMENU menu;
	UINT position, original_type;
	int bar, submenu, separator;
	wchar_t title[512];
} vhttpd_menu_row;

static HMENU vhttpd_styled_menu;
static HBRUSH vhttpd_menu_background;
static vhttpd_menu_row *vhttpd_menu_rows;

static inline void vhttpd_set_menu_background(HMENU menu, HBRUSH brush) {
	MENUINFO colors = {0};
	colors.cbSize = sizeof(colors);
	colors.fMask = MIM_BACKGROUND | MIM_APPLYTOSUBMENUS;
	colors.hbrBack = brush;
	SetMenuInfo(menu, &colors);
}

static inline void vhttpd_clear_menu_rows(HMENU current) {
	if (current != NULL && current == vhttpd_styled_menu)
		vhttpd_set_menu_background(current, NULL);
	while (vhttpd_menu_rows != NULL) {
		vhttpd_menu_row *next = vhttpd_menu_rows->next;
		vhttpd_menu_row *row = vhttpd_menu_rows;
		if (current == vhttpd_styled_menu && current != NULL) {
			MENUITEMINFOW item = {0};
			item.cbSize = sizeof(item);
			item.fMask = MIIM_FTYPE | MIIM_DATA;
			if (GetMenuItemInfoW(row->menu, row->position, TRUE, &item)
				&& item.dwItemData == (ULONG_PTR)row) {
				item.fType = row->original_type;
				item.dwItemData = 0;
				SetMenuItemInfoW(row->menu, row->position, TRUE, &item);
			}
		}
		free(row);
		vhttpd_menu_rows = next;
	}
	vhttpd_styled_menu = NULL;
}

static inline void vhttpd_style_menu_rows(HMENU menu, int bar) {
	int count = GetMenuItemCount(menu);
	for (int i = 0; i < count; i++) {
		vhttpd_menu_row *row = (vhttpd_menu_row *)calloc(1, sizeof(*row));
		if (row == NULL) return;
		MENUITEMINFOW item = {0};
		item.cbSize = sizeof(item);
		item.fMask = MIIM_FTYPE | MIIM_SUBMENU | MIIM_STRING | MIIM_DATA;
		item.dwTypeData = row->title;
		item.cch = (UINT)(sizeof(row->title) / sizeof(row->title[0]) - 1);
		if (!GetMenuItemInfoW(menu, i, TRUE, &item)) {
			free(row);
			continue;
		}
		// Keep the existing owner-drawn menus and item data with their owners.
		if ((item.fType & MFT_OWNERDRAW) != 0 || item.dwItemData != 0) {
			free(row);
			continue;
		}
		row->menu = menu;
		row->position = (UINT)i;
		row->original_type = item.fType;
		row->bar = bar;
		row->submenu = item.hSubMenu != NULL;
		row->separator = (item.fType & MFT_SEPARATOR) != 0;
		row->accessible.dwMSAASignature = MSAA_MENU_SIG;
		row->accessible.pszWText = row->title;
		row->accessible.cchWText = (DWORD)wcslen(row->title);
		if (row->submenu) vhttpd_style_menu_rows(item.hSubMenu, 0);
		item.fMask = MIIM_FTYPE | MIIM_DATA;
		item.fType |= MFT_OWNERDRAW;
		item.dwItemData = (ULONG_PTR)row;
		if (!SetMenuItemInfoW(menu, i, TRUE, &item)) {
			free(row);
			continue;
		}
		row->next = vhttpd_menu_rows;
		vhttpd_menu_rows = row;
	}
}

static inline void vhttpd_windows_style_menu(HWND window, bool dark) {
	HMENU menu = GetMenu(window);
	if (menu == vhttpd_styled_menu && (menu == NULL || dark)) return;
	bool redraw = menu != NULL && menu == vhttpd_styled_menu;
	vhttpd_clear_menu_rows(menu);
	if (menu != NULL && dark) {
		if (vhttpd_menu_background == NULL)
			vhttpd_menu_background = CreateSolidBrush(RGB(39, 39, 39));
		if (vhttpd_menu_background == NULL) return;
		vhttpd_styled_menu = menu;
		vhttpd_set_menu_background(menu, vhttpd_menu_background);
		vhttpd_style_menu_rows(menu, 1);
		redraw = true;
	}
	if (redraw) DrawMenuBar(window);
}

// Workbench also has an independently owner-drawn environment popup.
static inline const vhttpd_menu_row *vhttpd_menu_row_for(ULONG_PTR data) {
	for (const vhttpd_menu_row *row = vhttpd_menu_rows; row != NULL; row = row->next)
		if ((ULONG_PTR)row == data) return row;
	return NULL;
}

static inline HFONT vhttpd_menu_font(void) {
	NONCLIENTMETRICSW metrics = {0};
	metrics.cbSize = sizeof(metrics);
	if (SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0))
		return CreateFontIndirectW(&metrics.lfMenuFont);
	return NULL;
}

static inline bool vhttpd_measure_menu(HWND window, MEASUREITEMSTRUCT *item) {
	if (item == NULL || item->CtlType != ODT_MENU || item->itemData == 0) return false;
	const vhttpd_menu_row *row = vhttpd_menu_row_for(item->itemData);
	if (row == NULL) return false;
	if (row->separator) {
		item->itemHeight = 8;
		item->itemWidth = 1;
		return true;
	}
	HDC dc = GetDC(window);
	if (dc == NULL) return false;
	HFONT font = vhttpd_menu_font();
	HGDIOBJ previous = font != NULL ? SelectObject(dc, font) : NULL;
	SIZE size = {0};
	GetTextExtentPoint32W(dc, row->title, (int)row->accessible.cchWText, &size);
	if (previous != NULL) SelectObject(dc, previous);
	if (font != NULL) DeleteObject(font);
	ReleaseDC(window, dc);
	item->itemHeight = size.cy + (row->bar ? 5 : 9);
	item->itemWidth = size.cx + (row->bar ? 10 : 54);
	if (!row->bar && wcschr(row->title, L'	') != NULL) item->itemWidth += 24;
	return true;
}

static inline bool vhttpd_draw_menu(DRAWITEMSTRUCT *item) {
	if (item == NULL || item->CtlType != ODT_MENU || item->itemData == 0) return false;
	const vhttpd_menu_row *row = vhttpd_menu_row_for(item->itemData);
	if (row == NULL) return false;
	bool selected = (item->itemState & (ODS_SELECTED | ODS_HOTLIGHT)) != 0;
	HBRUSH background = selected ? CreateSolidBrush(RGB(62, 62, 62)) : vhttpd_menu_background;
	FillRect(item->hDC, &item->rcItem, background);
	if (selected) DeleteObject(background);
	if (row->separator) {
		RECT line = item->rcItem;
		line.top = (line.top + line.bottom) / 2;
		line.bottom = line.top + 1;
		InflateRect(&line, -8, 0);
		HBRUSH brush = CreateSolidBrush(RGB(79, 79, 79));
		FillRect(item->hDC, &line, brush);
		DeleteObject(brush);
		return true;
	}
	int saved = SaveDC(item->hDC);
	HFONT font = vhttpd_menu_font();
	if (font != NULL) SelectObject(item->hDC, font);
	SetBkMode(item->hDC, TRANSPARENT);
	SetTextColor(item->hDC, item->itemState & (ODS_DISABLED | ODS_GRAYED)
		? RGB(156, 156, 156) : RGB(245, 245, 245));
	RECT caption = item->rcItem;
	caption.left += row->bar ? 6 : 26;
	caption.right -= row->bar ? 6 : 23;
	UINT flags = DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX;
	const wchar_t *shortcut = wcschr(row->title, L'	');
	DrawTextW(item->hDC, row->title, shortcut != NULL ? (int)(shortcut - row->title) : -1,
		&caption, flags);
	if (shortcut != NULL) DrawTextW(item->hDC, shortcut + 1, -1, &caption, flags | DT_RIGHT);
	if (item->itemState & ODS_CHECKED) {
		RECT check = item->rcItem;
		check.left += 6;
		DrawTextW(item->hDC, L"\x2713", 1, &check, flags);
	}
	if (row->submenu && !row->bar) {
		RECT indicator = item->rcItem;
		indicator.right -= 8;
		DrawTextW(item->hDC, L"\x203a", 1, &indicator, flags | DT_RIGHT);
	}
	if (saved != 0) RestoreDC(item->hDC, saved);
	if (font != NULL) DeleteObject(font);
	return true;
}

static inline void vhttpd_paint_menu_bar_tail(HWND window) {
	if (vhttpd_styled_menu == NULL || GetMenu(window) != vhttpd_styled_menu) return;
	int count = GetMenuItemCount(vhttpd_styled_menu);
	MENUBARINFO bar = {0};
	bar.cbSize = sizeof(bar);
	RECT tail, last, bounds;
	if (count <= 0 || !GetMenuBarInfo(window, OBJID_MENU, 0, &bar)
		|| !GetMenuItemRect(window, vhttpd_styled_menu, count - 1, &last)
		|| !GetWindowRect(window, &bounds)) return;
	tail = bar.rcBar;
	tail.left = last.right;
	OffsetRect(&tail, -bounds.left, -bounds.top);
	HDC dc = GetWindowDC(window);
	if (dc != NULL) {
		FillRect(dc, &tail, vhttpd_menu_background);
		ReleaseDC(window, dc);
	}
}
