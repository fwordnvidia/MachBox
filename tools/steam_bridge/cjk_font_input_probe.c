#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

static WCHAR g_input_buf[256];
static int g_input_len = 0;
static int g_wm_char_count = 0;
static int g_wm_ime_char_count = 0;
static UINT g_hold_secs = 90;

static void log_utf16_event(const char *tag, WPARAM wParam) {
    wchar_t wtmp[2] = { (wchar_t)(wParam & 0xFFFFu), 0 };
    char utf8[16] = {0};
    WideCharToMultiByte(CP_UTF8, 0, wtmp, 1, utf8, sizeof(utf8) - 1, NULL, NULL);
    fprintf(stderr, "[cjk-probe] %s=0x%04lx utf8=%s total_chars=%d\n",
            tag, (unsigned long)(wParam & 0xFFFFu), utf8, g_input_len);
    fflush(stderr);
}

static void draw_line(HDC hdc, HFONT font, RECT *rc, const WCHAR *text, COLORREF color) {
    HFONT old = (HFONT)SelectObject(hdc, font);
    SetTextColor(hdc, color);
    DrawTextW(hdc, text, -1, rc, DT_LEFT | DT_WORDBREAK | DT_NOPREFIX);
    SelectObject(hdc, old);
}

static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE:
            SetTimer(hwnd, 1, g_hold_secs * 1000u, NULL);
            return 0;
        case WM_TIMER:
            if (wp == 1) DestroyWindow(hwnd);
            return 0;
        case WM_CHAR:
            g_wm_char_count++;
            if (wp == L'\b') {
                if (g_input_len > 0) g_input_buf[--g_input_len] = 0;
            } else if (wp >= 0x20 && g_input_len < 250) {
                g_input_buf[g_input_len++] = (WCHAR)wp;
                g_input_buf[g_input_len] = 0;
            }
            log_utf16_event("WM_CHAR", wp);
            InvalidateRect(hwnd, NULL, TRUE);
            return 0;
        case WM_IME_CHAR:
            g_wm_ime_char_count++;
            log_utf16_event("WM_IME_CHAR", wp);
            InvalidateRect(hwnd, NULL, TRUE);
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            RECT client;
            GetClientRect(hwnd, &client);
            HBRUSH bg = CreateSolidBrush(RGB(20, 24, 34));
            FillRect(hdc, &client, bg);
            DeleteObject(bg);
            SetBkMode(hdc, TRANSPARENT);

            HFONT fShell = CreateFontW(-28, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                                       DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                       CLEARTYPE_QUALITY, DEFAULT_PITCH, L"MS Shell Dlg");
            HFONT fTahoma = CreateFontW(-26, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                                        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                        CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Tahoma");
            HFONT fYaHei = CreateFontW(-28, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE,
                                       DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                       CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Microsoft YaHei");

            const WCHAR *sample =
                L"\u5e94\u7528\u7a0b\u5e8f\u9519\u8bef\uff1a\u7f51\u7edc\u8fde\u63a5\u4e0d\u53ef\u7528\uff08\u96e8\u5bab\u83b2 \u00b7 \u786e\u5b9a\uff09";
            RECT r1 = {32, 28, client.right - 32, 92};
            RECT r2 = {32, 96, client.right - 32, 160};
            RECT r3 = {32, 164, client.right - 32, 232};
            RECT rHdr = {32, 248, client.right - 32, 290};
            RECT rBox = {32, 296, client.right - 32, 376};
            RECT rStat = {32, 392, client.right - 32, 440};

            draw_line(hdc, fShell, &r1, sample, RGB(240, 246, 255));
            draw_line(hdc, fTahoma, &r2, sample, RGB(190, 230, 255));
            draw_line(hdc, fYaHei, &r3, sample, RGB(255, 224, 150));

            draw_line(hdc, fShell, &rHdr, L"Unicode Input Echo (WM_CHAR):", RGB(130, 230, 190));
            HBRUSH boxBr = CreateSolidBrush(RGB(38, 45, 62));
            FillRect(hdc, &rBox, boxBr);
            DeleteObject(boxBr);
            RECT rIn = {rBox.left + 14, rBox.top + 18, rBox.right - 14, rBox.bottom - 10};
            draw_line(hdc, fYaHei, &rIn, g_input_len ? g_input_buf : L"<waiting>", RGB(255, 255, 255));

            WCHAR stat[160];
            swprintf(stat, 160, L"len=%d  WM_CHAR=%d  WM_IME_CHAR=%d", g_input_len, g_wm_char_count, g_wm_ime_char_count);
            draw_line(hdc, fTahoma, &rStat, stat, RGB(170, 190, 210));

            DeleteObject(fShell);
            DeleteObject(fTahoma);
            DeleteObject(fYaHei);
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, LPWSTR cmd, int show) {
    (void)prev; (void)show;
    if (cmd && wcsstr(cmd, L"--hold-secs")) {
        const WCHAR *p = wcsstr(cmd, L"--hold-secs") + 11;
        while (*p == L' ' || *p == L'=') p++;
        int v = _wtoi(p);
        if (v >= 3 && v <= 180) g_hold_secs = (UINT)v;
    }
    const char *env_hold = getenv("MACHBOX_PROBE_HOLD_SECS");
    if (env_hold) {
        int v = atoi(env_hold);
        if (v >= 3 && v <= 180) g_hold_secs = (UINT)v;
    }

    WNDCLASSW wc = {0};
    wc.lpfnWndProc = WndProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"MachBoxCJKProbe";
    wc.hCursor = LoadCursorW(NULL, IDC_IBEAM);
    RegisterClassW(&wc);

    HWND hwnd = CreateWindowExW(0, L"MachBoxCJKProbe",
                                L"\u4e2d\u6587\u5b57\u4f53\u4e0e\u8f93\u5165\u63a2\u9488 (\u96e8\u5bab\u83b2)",
                                WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                                60, 40, 960, 480, NULL, NULL, inst, NULL);
    if (!hwnd) return 1;
    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);
    SetFocus(hwnd);
    fprintf(stderr, "[cjk-probe] ready hwnd=%p hold=%us\n", hwnd, g_hold_secs);
    fflush(stderr);

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return 0;
}
