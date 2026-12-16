#ifndef VHTTPD_WORKBENCH_WINDOW_WINDOWS_H
#define VHTTPD_WORKBENCH_WINDOW_WINDOWS_H
#include <windows.h>
#include <commctrl.h>
#include <stdbool.h>
#include <dwmapi.h>
#include "menu_theme_windows.h"

#define VHTTPD_WM_APPLY_CHROME (WM_APP + 173)
static BOOL vhttpd_native_dark;
static void (*vhttpd_system_appearance_changed)(void);

static void vhttpd_workbench_schedule_windows_appearance(void *window, int dark) {
    vhttpd_native_dark = dark != 0;
    if (window) PostMessageW((HWND)window, VHTTPD_WM_APPLY_CHROME, 0, 0);
}

static void vhttpd_workbench_apply_windows_appearance(HWND hwnd) {
    HIGHCONTRASTW contrast = {sizeof(contrast)};
    BOOL dark = vhttpd_native_dark;
    if (SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0)
        && (contrast.dwFlags & HCF_HIGHCONTRASTON) != 0) dark = FALSE;
    /* Caption and text colors also honor explicit Dark when Windows is light.
       Resetting them lets DWM draw the normal light/contrast title bar. */
    COLORREF caption = dark ? RGB(32, 32, 32) : (COLORREF)0xffffffff;
    COLORREF text = dark ? RGB(245, 245, 245) : (COLORREF)0xffffffff;
    if (FAILED(DwmSetWindowAttribute(hwnd, 20, &dark, sizeof(dark)))) {
        DwmSetWindowAttribute(hwnd, 19, &dark, sizeof(dark));
    }
    if (FAILED(DwmSetWindowAttribute(hwnd, 35, &caption, sizeof(caption)))) {
        SetWindowPos(hwnd, NULL, 0, 0, 0, 0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        // Older DWM builds cache both caption surfaces until activation changes.
        BOOL active = GetActiveWindow() == hwnd;
        SendMessageW(hwnd, WM_NCACTIVATE, !active, 0);
        SendMessageW(hwnd, WM_NCACTIVATE, active, 0);
    }
    DwmSetWindowAttribute(hwnd, 36, &text, sizeof(text));
    vhttpd_windows_style_menu(hwnd, dark != FALSE);
    RedrawWindow(hwnd, NULL, NULL, RDW_INVALIDATE | RDW_FRAME | RDW_UPDATENOW | RDW_NOCHILDREN);
}

static const wchar_t vhttpd_workbench_font_family[] = L"Sarasa Term SC";

static int vhttpd_workbench_register_font_windows(const wchar_t *path) {
    return AddFontResourceExW(path, FR_PRIVATE, NULL);
}


static void vhttpd_workbench_prepare_windows_display(void) {
    // Use one system-DPI coordinate space throughout the native ui tree.
    SetProcessDPIAware();
}
static double vhttpd_workbench_windows_scale(void) {
    HDC dc = GetDC(NULL);
    if (!dc) return 1.0;
    double scale = GetDeviceCaps(dc, LOGPIXELSX) / 96.0;
    ReleaseDC(NULL, dc);
    return scale > 0 ? scale : 1.0;
}

// Match ui's 10.5pt (=14 logical px) body font and its native DPI rounding.
static double vhttpd_workbench_field_line_height(void) {
    static double cached = 0;
    if (cached > 0) return cached;
    HDC dc = GetDC(NULL);
    if (!dc) return 18;
    int dpi = GetDeviceCaps(dc, LOGPIXELSY);
    HFONT font = CreateFontW(-MulDiv(105,dpi,720),0,0,0,FW_NORMAL,FALSE,FALSE,FALSE,
        DEFAULT_CHARSET,OUT_DEFAULT_PRECIS,CLIP_DEFAULT_PRECIS,CLEARTYPE_QUALITY,
        DEFAULT_PITCH | FF_DONTCARE,vhttpd_workbench_font_family);
    HGDIOBJ previous = font ? SelectObject(dc,font) : NULL;
    TEXTMETRICW metrics;
    cached = GetTextMetricsW(dc,&metrics) ? (metrics.tmHeight + 2) * 96.0 / dpi : 18;
    if (previous) SelectObject(dc,previous);
    if (font) DeleteObject(font);
    ReleaseDC(NULL,dc);
    return cached;
}

// CI probes run inside the Desktop process: private faces must not be looked
// up in PowerShell's separate font collection, which cannot see FR_PRIVATE.
static int vhttpd_workbench_verify_private_fonts(void) {
    HDC dc = GetDC(NULL);
    if (!dc) return 0;
    int valid = 1;
    for (int i=0;i<2;++i) {
        HFONT font = CreateFontW(-14,0,0,0,i==1 ? FW_BOLD : FW_NORMAL,FALSE,FALSE,FALSE,
            DEFAULT_CHARSET,OUT_DEFAULT_PRECIS,CLIP_DEFAULT_PRECIS,DEFAULT_QUALITY,DEFAULT_PITCH,vhttpd_workbench_font_family);
        HGDIOBJ previous = SelectObject(dc,font);
        wchar_t actual[128] = {0};
        TEXTMETRICW metrics;
        GetTextFaceW(dc,128,actual);
        if (wcscmp(actual,vhttpd_workbench_font_family) != 0 || !GetTextMetricsW(dc,&metrics) || (i==1 && metrics.tmWeight < 700)) valid=0;
        const wchar_t sample[] = L"\u9879\u76ee \u4e2d\u6587 \u65e5\u672c\u8a9e \ud55c\uad6d\uc5b4 SSH vjsx 123";
        WORD glyphs[sizeof(sample)/sizeof(wchar_t)] = {0};
        int count = (int)(sizeof(sample)/sizeof(wchar_t))-1;
        if (GetGlyphIndicesW(dc,sample,count,glyphs,GGI_MARK_NONEXISTING_GLYPHS)==GDI_ERROR) valid=0;
        for (int j=0;j<count;++j) if (glyphs[j]==0xffff) valid=0;
        SelectObject(dc,previous);
        DeleteObject(font);
    }
    ReleaseDC(NULL,dc);
    return valid;
}

static LRESULT CALLBACK vhttpd_workbench_size_proc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam, UINT_PTR id, DWORD_PTR data) {
    if (message == VHTTPD_WM_APPLY_CHROME) {
        vhttpd_workbench_apply_windows_appearance(hwnd);
        return 0;
    }
    if (message == WM_SETTINGCHANGE || message == WM_THEMECHANGED) {
        if (vhttpd_system_appearance_changed && (message == WM_THEMECHANGED
            || (lparam && _wcsicmp((const wchar_t *)lparam, L"ImmersiveColorSet") == 0)))
            vhttpd_system_appearance_changed();
        PostMessageW(hwnd, VHTTPD_WM_APPLY_CHROME, 0, 0);
    }
    if (message == WM_MEASUREITEM && vhttpd_measure_menu(hwnd, (MEASUREITEMSTRUCT *)lparam))
        return TRUE;
    if (message == WM_DRAWITEM && vhttpd_draw_menu((DRAWITEMSTRUCT *)lparam))
        return TRUE;
    if (message == WM_NCPAINT && vhttpd_styled_menu != NULL) {
        LRESULT result = DefSubclassProc(hwnd, message, wparam, lparam);
        vhttpd_paint_menu_bar_tail(hwnd);
        return result;
    }
    if (message == WM_NCDESTROY) {
        vhttpd_clear_menu_rows(GetMenu(hwnd));
        if (vhttpd_menu_background != NULL) DeleteObject(vhttpd_menu_background);
        vhttpd_menu_background = NULL;
        RemoveWindowSubclass(hwnd, vhttpd_workbench_size_proc, id);
    }
    if (message == WM_CLOSE && GetPropW(hwnd,L"VHTTPDCloseToTray")) {
        ShowWindow(hwnd,SW_HIDE);
        return 0;
    }
    if (message == WM_GETMINMAXINFO) {
        double scale = vhttpd_workbench_windows_scale();
        RECT frame = {0,0,(LONG)(760*scale),(LONG)(660*scale)};
        AdjustWindowRectEx(&frame,(DWORD)GetWindowLongPtrW(hwnd,GWL_STYLE),GetMenu(hwnd)!=NULL,(DWORD)GetWindowLongPtrW(hwnd,GWL_EXSTYLE));
        MINMAXINFO *info = (MINMAXINFO*)lparam;
        info->ptMinTrackSize.x = frame.right-frame.left;
        info->ptMinTrackSize.y = frame.bottom-frame.top;
        return 0;
    }
    return DefSubclassProc(hwnd,message,wparam,lparam);
}
static void vhttpd_workbench_configure_windows(void *window, void (*appearance_changed)(void)) {
    if (!window) return;
    vhttpd_system_appearance_changed = appearance_changed;
    // All painted hit-test overlays have been replaced by native button
    // surfaces/popups. Present container backgrounds and transparent labels
    // as one composed frame rather than exposing partially painted siblings.
    LONG_PTR extended = GetWindowLongPtrW((HWND)window,GWL_EXSTYLE);
    SetWindowLongPtrW((HWND)window,GWL_EXSTYLE,extended | WS_EX_COMPOSITED);
    SetWindowSubclass((HWND)window,vhttpd_workbench_size_proc,73,0);
    MONITORINFO monitor = {sizeof(MONITORINFO)};
    RECT frame;
    if (GetMonitorInfoW(MonitorFromWindow((HWND)window,MONITOR_DEFAULTTONEAREST),&monitor) && GetWindowRect((HWND)window,&frame)) {
        int margin = (int)(8*vhttpd_workbench_windows_scale());
        int width = frame.right-frame.left, height = frame.bottom-frame.top;
        int max_width = monitor.rcWork.right-monitor.rcWork.left-2*margin;
        int max_height = monitor.rcWork.bottom-monitor.rcWork.top-2*margin;
        if(width>max_width) width=max_width;
        if(height>max_height) height=max_height;
        int x=frame.left, y=frame.top;
        if(x+width>monitor.rcWork.right-margin) x=monitor.rcWork.right-margin-width;
        if(y+height>monitor.rcWork.bottom-margin) y=monitor.rcWork.bottom-margin-height;
        if(x<monitor.rcWork.left+margin) x=monitor.rcWork.left+margin;
        if(y<monitor.rcWork.top+margin) y=monitor.rcWork.top+margin;
        SetWindowPos((HWND)window,NULL,x,y,width,height,SWP_NOACTIVATE|SWP_NOZORDER);
    }
    HINSTANCE module = GetModuleHandleW(NULL);
    HICON large = (HICON)LoadImageW(module,MAKEINTRESOURCEW(1),IMAGE_ICON,GetSystemMetrics(SM_CXICON),GetSystemMetrics(SM_CYICON),LR_SHARED);
    HICON small = (HICON)LoadImageW(module,MAKEINTRESOURCEW(1),IMAGE_ICON,GetSystemMetrics(SM_CXSMICON),GetSystemMetrics(SM_CYSMICON),LR_SHARED);
    if(large) SendMessageW((HWND)window,WM_SETICON,ICON_BIG,(LPARAM)large);
    if(small) SendMessageW((HWND)window,WM_SETICON,ICON_SMALL,(LPARAM)small);
    RedrawWindow((HWND)window,NULL,NULL,RDW_INVALIDATE | RDW_ALLCHILDREN | RDW_FRAME | RDW_UPDATENOW | RDW_ERASE);
}

// Keep Win32's popup lifetime, keyboard navigation, accessibility strings and
// monitor placement, but draw only this menu's rows with workbench typography.
// No full-window transparent child is mounted over the ui sibling controls.
typedef struct {
    HFONT font;
    double scale;
    UINT width;
    COLORREF foreground, accent, selection, hover;
    HBRUSH background_brush;
} VhttpdEnvironmentMenu;

static COLORREF vhttpd_workbench_rgb(unsigned int color) {
    return RGB((color >> 16) & 255, (color >> 8) & 255, color & 255);
}

static LRESULT CALLBACK vhttpd_workbench_environment_proc(HWND hwnd, UINT message,
        WPARAM wparam, LPARAM lparam, UINT_PTR id, DWORD_PTR data) {
    VhttpdEnvironmentMenu *style = (VhttpdEnvironmentMenu *)data;
    if (message == WM_MEASUREITEM) {
        MEASUREITEMSTRUCT *item = (MEASUREITEMSTRUCT *)lparam;
        if (item && item->CtlType == ODT_MENU && item->itemData && !vhttpd_menu_row_for(item->itemData)) {
            item->itemWidth = style->width;
            item->itemHeight = (UINT)(38 * style->scale);
            return TRUE;
        }
    }
    if (message == WM_DRAWITEM) {
        DRAWITEMSTRUCT *item = (DRAWITEMSTRUCT *)lparam;
        if (item && item->CtlType == ODT_MENU && item->itemData && !vhttpd_menu_row_for(item->itemData)) {
            int saved = SaveDC(item->hDC);
            double scale = style->scale;
            BOOL high_contrast = FALSE;
            HIGHCONTRASTW contrast = {sizeof(HIGHCONTRASTW)};
            if (SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0))
                high_contrast = (contrast.dwFlags & HCF_HIGHCONTRASTON) != 0;
            BOOL hover = (item->itemState & ODS_SELECTED) != 0;
            BOOL checked = (item->itemState & ODS_CHECKED) != 0;
            COLORREF foreground = high_contrast ? GetSysColor(COLOR_MENUTEXT) : style->foreground;
            COLORREF accent = high_contrast ? GetSysColor(COLOR_HIGHLIGHTTEXT) : style->accent;
            FillRect(item->hDC, &item->rcItem,
                high_contrast ? GetSysColorBrush(COLOR_MENU) : style->background_brush);
            RECT row = item->rcItem;
            InflateRect(&row, -(int)(4*scale), -(int)(2*scale));
            if (hover || checked) {
                COLORREF fill = high_contrast ? GetSysColor(COLOR_HIGHLIGHT) :
                    (checked ? style->selection : style->hover);
                HBRUSH brush = CreateSolidBrush(fill);
                HGDIOBJ previous_brush = SelectObject(item->hDC, brush);
                HGDIOBJ previous_pen = SelectObject(item->hDC, GetStockObject(NULL_PEN));
                RoundRect(item->hDC,row.left,row.top,row.right,row.bottom,(int)(10*scale),(int)(10*scale));
                SelectObject(item->hDC,previous_pen);
                SelectObject(item->hDC,previous_brush);
                DeleteObject(brush);
                if (high_contrast) foreground = GetSysColor(COLOR_HIGHLIGHTTEXT);
            }
            SetBkMode(item->hDC,TRANSPARENT);
            SetTextColor(item->hDC,checked ? accent : foreground);
            SelectObject(item->hDC,style->font);
            RECT text = row;
            text.left += (int)(12*scale);
            text.right -= (int)(32*scale);
            DrawTextW(item->hDC,(const wchar_t *)item->itemData,-1,&text,
                DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_HIDEPREFIX);
            if (checked) {
                int cx = row.right-(int)(17*scale);
                int cy = (row.top+row.bottom)/2;
                HPEN pen = CreatePen(PS_SOLID,(int)(2*scale),accent);
                HGDIOBJ previous = SelectObject(item->hDC,pen);
                MoveToEx(item->hDC,cx-(int)(5*scale),cy,NULL);
                LineTo(item->hDC,cx-(int)(1*scale),cy+(int)(4*scale));
                LineTo(item->hDC,cx+(int)(6*scale),cy-(int)(4*scale));
                SelectObject(item->hDC,previous);
                DeleteObject(pen);
            }
            RestoreDC(item->hDC,saved);
            return TRUE;
        }
    }
    return DefSubclassProc(hwnd,message,wparam,lparam);
}

static int vhttpd_workbench_choose_environment(void *window, void *label_table,
        int count, int selected, int x, int y,
        unsigned int background, unsigned int foreground, unsigned int accent, unsigned int selection, unsigned int hover) {
    HWND owner = (HWND)window;
    const wchar_t *const *labels = (const wchar_t *const *)label_table;
    if (!owner || !IsWindow(owner) || !labels || count <= 0) return 0;
    HMENU menu = CreatePopupMenu();
    if (!menu) return 0;
    VhttpdEnvironmentMenu style = {0};
    style.foreground = vhttpd_workbench_rgb(foreground);
    style.accent = vhttpd_workbench_rgb(accent);
    style.selection = vhttpd_workbench_rgb(selection);
    style.hover = vhttpd_workbench_rgb(hover);
    style.background_brush = CreateSolidBrush(vhttpd_workbench_rgb(background));
    if (!style.background_brush) {
        DestroyMenu(menu);
        return 0;
    }
    style.scale = vhttpd_workbench_windows_scale();
    style.font = CreateFontW(-(int)(14*style.scale),0,0,0,FW_NORMAL,FALSE,FALSE,FALSE,
        DEFAULT_CHARSET,OUT_DEFAULT_PRECIS,CLIP_DEFAULT_PRECIS,CLEARTYPE_QUALITY,
        DEFAULT_PITCH,vhttpd_workbench_font_family);
    style.width = (UINT)(220*style.scale);
    HDC dc = GetDC(owner);
    if (dc) {
        HGDIOBJ previous = SelectObject(dc,style.font);
        for (int i=0;i<count;++i) {
            RECT extent = {0};
            DrawTextW(dc,labels[i],-1,&extent,DT_CALCRECT | DT_SINGLELINE | DT_HIDEPREFIX);
            UINT width = (UINT)(extent.right-extent.left+56*style.scale);
            if (width > style.width) style.width = width;
        }
        SelectObject(dc,previous);
        ReleaseDC(owner,dc);
    }
    MONITORINFO monitor = {sizeof(MONITORINFO)};
    if (GetMonitorInfoW(MonitorFromWindow(owner,MONITOR_DEFAULTTONEAREST),&monitor)) {
        UINT maximum = (UINT)((monitor.rcWork.right-monitor.rcWork.left)*0.75);
        if (style.width > maximum) style.width = maximum;
    }
    if (!SetWindowSubclass(owner,vhttpd_workbench_environment_proc,74,(DWORD_PTR)&style)) {
        if (style.font) DeleteObject(style.font);
        DestroyMenu(menu);
        DeleteObject(style.background_brush);
        return 0;
    }
    BOOL valid = TRUE;
    for (int i = 0; i < count; ++i) {
        MENUITEMINFOW item = {sizeof(MENUITEMINFOW)};
        // Keep the actual title as well as owner-draw data: screen readers and
        // native menu inspection must still expose the environment's name.
        item.fMask = MIIM_STRING | MIIM_ID | MIIM_STATE | MIIM_FTYPE | MIIM_DATA;
        item.fType = MFT_OWNERDRAW;
        item.fState = i == selected ? MFS_CHECKED : MFS_UNCHECKED;
        item.wID = (UINT)(i + 1);
        item.dwTypeData = (LPWSTR)labels[i];
        item.dwItemData = (ULONG_PTR)labels[i];
        if (!InsertMenuItemW(menu, (UINT)i, TRUE, &item)) { valid = FALSE; break; }
    }
    MENUINFO info = {sizeof(MENUINFO)};
    info.fMask = MIM_BACKGROUND | MIM_STYLE;
    HIGHCONTRASTW contrast = {sizeof(HIGHCONTRASTW)};
    info.hbrBack = SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0)
        && (contrast.dwFlags & HCF_HIGHCONTRASTON) ? GetSysColorBrush(COLOR_MENU) : style.background_brush;
    info.dwStyle = MNS_NOCHECK;
    SetMenuInfo(menu,&info);
    POINT anchor = {x,y};
    ClientToScreen(owner,&anchor);
    SetForegroundWindow(owner);
    UINT chosen = valid ? TrackPopupMenuEx(menu,TPM_RETURNCMD | TPM_NONOTIFY | TPM_LEFTALIGN | TPM_TOPALIGN,
        anchor.x,anchor.y,owner,NULL) : 0;
    RemoveWindowSubclass(owner,vhttpd_workbench_environment_proc,74);
    info.fMask = MIM_BACKGROUND;
    info.hbrBack = NULL;
    SetMenuInfo(menu, &info);
    DestroyMenu(menu);
    DeleteObject(style.background_brush);
    if (style.font) DeleteObject(style.font);
    PostMessageW(owner,WM_NULL,0,0);
    return chosen <= (UINT)count ? (int)chosen : 0;
}

// Editing targets the focused native EDIT, including its normal change events.
static int vhttpd_workbench_edit_selection(void) {
    HWND field = GetFocus();
    wchar_t kind[32] = {0};
    if (!field || !GetClassNameW(field,kind,32) || wcscmp(kind,L"Edit") != 0) return 0;
    DWORD start=0,end=0;
    SendMessageW(field,EM_GETSEL,(WPARAM)&start,(LPARAM)&end);
    return end > start;
}
static void vhttpd_workbench_edit_command(int command) {
    HWND field = GetFocus();
    wchar_t kind[32] = {0};
    if (!field || !GetClassNameW(field,kind,32) || wcscmp(kind,L"Edit") != 0) return;
    LONG_PTR style=GetWindowLongPtrW(field,GWL_STYLE);
    if ((command == 1 || command == 2) && (style & ES_PASSWORD)) return;
    if ((command == 1 || command == 3) && (style & ES_READONLY)) return;
    if (command == 0) SendMessageW(field,EM_SETSEL,0,-1);
    if (command == 1) SendMessageW(field,WM_CUT,0,0);
    if (command == 2) SendMessageW(field,WM_COPY,0,0);
    if (command == 3) SendMessageW(field,WM_PASTE,0,0);
}

static void vhttpd_workbench_close_to_tray(void *window, int enabled) {
    if (!window) return;
    if (enabled) SetPropW((HWND)window,L"VHTTPDCloseToTray",(HANDLE)1);
    else RemovePropW((HWND)window,L"VHTTPDCloseToTray");
}
static void vhttpd_workbench_hide_windows(void *window) { if (window) ShowWindow((HWND)window,SW_HIDE); }
static void vhttpd_workbench_activate_windows(void *native_window) {
    HWND window = (HWND)native_window;
    if (!window || !IsWindow(window)) return;
    ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(window);
}
#endif
