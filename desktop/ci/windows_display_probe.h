#include <stdlib.h>
#include <wchar.h>

static HWND vhttpd_probe_multiline_edit(void *window, int readonly) {
    HWND child = NULL;
    while ((child = FindWindowExW((HWND)window, child, L"EDIT", NULL)) != NULL) {
        LONG_PTR style = GetWindowLongPtrW(child, GWL_STYLE);
        if ((style & ES_MULTILINE) && (!!(style & ES_READONLY) == !!readonly)) return child;
    }
    return NULL;
}

static int vhttpd_probe_multiline_text(void *window, const wchar_t *expected, int readonly) {
    HWND child = vhttpd_probe_multiline_edit(window, readonly);
    if (child == NULL) return -1;
    int length = GetWindowTextLengthW(child);
    wchar_t *actual = (wchar_t *)calloc((size_t)length + 1, sizeof(wchar_t));
    if (actual == NULL) return -2;
    GetWindowTextW(child, actual, length + 1);
    int equal = wcscmp(actual, expected) == 0;
    free(actual);
    int lines = 1;
    for (const wchar_t *p = expected; *p; ++p) if (*p == L'\n') ++lines;
    // Word wrap can add visual lines, but explicit and blank lines must remain.
    if (!equal) return -3;
    return SendMessageW(child, EM_GETLINECOUNT, 0, 0) >= lines ? 1 : -4;
}

static int vhttpd_probe_multiline_copy(void *window, const wchar_t *expected) {
    HWND child = vhttpd_probe_multiline_edit(window, 1);
    if (child == NULL) return -1;
    SendMessageW(child, WM_COPY, 0, 0);
    int opened = 0;
    for (int attempt = 0; attempt < 10 && !opened; ++attempt) {
        opened = OpenClipboard(NULL);
        if (!opened) Sleep(10);
    }
    if (!opened) return -2;
    HANDLE data = GetClipboardData(CF_UNICODETEXT);
    const wchar_t *text = data == NULL ? NULL : (const wchar_t *)GlobalLock(data);
    int equal = text != NULL && wcscmp(text, expected) == 0;
    if (text != NULL) GlobalUnlock(data);
    CloseClipboard();
    return equal ? 1 : -3;
}

static BOOL CALLBACK vhttpd_probe_count_update(HWND hwnd, LPARAM data) {
    if (GetUpdateRect(hwnd, NULL, FALSE)) ++*(int *)data;
    return TRUE;
}

static BOOL CALLBACK vhttpd_probe_validate_child(HWND hwnd, LPARAM data) {
    ValidateRect(hwnd, NULL);
    ++*(int *)data;
    return TRUE;
}

static int vhttpd_probe_unchanged_children(void *window, int reset) {
    int count = 0;
    if (reset) {
        ValidateRect((HWND)window, NULL);
        EnumChildWindows((HWND)window, vhttpd_probe_validate_child, (LPARAM)&count);
    } else {
        vhttpd_probe_count_update((HWND)window, (LPARAM)&count);
        EnumChildWindows((HWND)window, vhttpd_probe_count_update, (LPARAM)&count);
    }
    return count;
}

static int vhttpd_probe_edit_needs_repaint(void *window) {
    HWND edit = FindWindowExW((HWND)window, NULL, L"Edit", NULL);
    return edit == NULL || GetUpdateRect(edit, NULL, FALSE);
}
