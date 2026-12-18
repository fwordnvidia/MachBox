/*
 * machbox_steam_boot.exe — surviving-parent launcher for Steam games without
 * steam.exe. It impersonates the bits of the Steam client that the game's
 * steam_api64.dll checks through the registry (ActiveProcess pid /
 * SteamClientDll64, RunningAppID, Apps\<id>\Installed/Running), sets the game's
 * working directory, steam_appid.txt and SteamAppId/SteamGameId, then starts the
 * real game and waits with WaitForSingleObject (zero CPU).
 *
 * The parent must stay alive because Steamworks SDK 1.53+ validates
 * ActiveProcess\pid with OpenProcess + STILL_ACTIVE.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <wchar.h>

#define MAXW 2048

static wchar_t g_log_path[MAXW];
static wchar_t g_steam_dir[MAXW];

static void log_line(const char *fmt, ...) {
    FILE *f;
    SYSTEMTIME st;
    va_list ap;
    if (!g_log_path[0]) return;
    f = _wfopen(g_log_path, L"ab");
    if (!f) return;
    GetLocalTime(&st);
    fprintf(f, "%04d-%02d-%02d %02d:%02d:%02d ", st.wYear, st.wMonth, st.wDay,
            st.wHour, st.wMinute, st.wSecond);
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fprintf(f, "\n");
    fclose(f);
}

static void ensure_dirs_w(const wchar_t *path) {
    wchar_t tmp[MAXW];
    size_t i, n;
    if (!path || !*path) return;
    n = wcslen(path);
    if (n >= MAXW) n = MAXW - 1;
    wcsncpy(tmp, path, n);
    tmp[n] = 0;
    for (i = 1; i < n; i++) {
        if (tmp[i] == L'\\' || tmp[i] == L'/') {
            wchar_t saved = tmp[i];
            tmp[i] = 0;
            if (tmp[i - 1] != L':') CreateDirectoryW(tmp, NULL);
            tmp[i] = saved;
        }
    }
    CreateDirectoryW(tmp, NULL);
}

static void parent_dir_w(wchar_t *path) {
    wchar_t *slash = wcsrchr(path, L'\\');
    if (!slash) slash = wcsrchr(path, L'/');
    if (slash) *slash = 0;
}

static void write_appid_file(const wchar_t *game_dir, unsigned appid) {
    wchar_t path[MAXW];
    FILE *f;
    if (!game_dir || !*game_dir || !appid) return;
    swprintf(path, MAXW, L"%ls\\steam_appid.txt", game_dir);
    f = _wfopen(path, L"wb");
    if (!f) {
        log_line("WARN could not write steam_appid.txt (err %lu)", GetLastError());
        return;
    }
    fprintf(f, "%u\n", appid);
    fclose(f);
}

static unsigned read_appid_file(const wchar_t *dir) {
    wchar_t path[MAXW];
    char buf[32];
    FILE *f;
    unsigned v = 0;
    if (!dir || !*dir) return 0;
    swprintf(path, MAXW, L"%ls\\steam_appid.txt", dir);
    f = _wfopen(path, L"rb");
    if (!f) return 0;
    if (fgets(buf, sizeof(buf), f)) v = (unsigned)strtoul(buf, NULL, 10);
    fclose(f);
    return v;
}

static void reg_set_dword(HKEY root, const wchar_t *sub, const wchar_t *name, DWORD val) {
    HKEY k;
    if (RegCreateKeyExW(root, sub, 0, NULL, 0, KEY_SET_VALUE, NULL, &k, NULL) == ERROR_SUCCESS) {
        RegSetValueExW(k, name, 0, REG_DWORD, (const BYTE *)&val, sizeof(val));
        RegCloseKey(k);
    }
}

static void reg_set_sz(HKEY root, const wchar_t *sub, const wchar_t *name, const wchar_t *val) {
    HKEY k;
    if (RegCreateKeyExW(root, sub, 0, NULL, 0, KEY_SET_VALUE, NULL, &k, NULL) == ERROR_SUCCESS) {
        RegSetValueExW(k, name, 0, REG_SZ, (const BYTE *)val,
                       (DWORD)((wcslen(val) + 1) * sizeof(wchar_t)));
        RegCloseKey(k);
    }
}

static void set_env_u32(const wchar_t *name, unsigned v) {
    wchar_t buf[32];
    swprintf(buf, 32, L"%u", v);
    SetEnvironmentVariableW(name, buf);
}

static void consider_playerlog(const wchar_t *path, wchar_t *out, size_t out_cap,
                               ULARGE_INTEGER *best, int *found) {
    WIN32_FIND_DATAW fd;
    HANDLE h = FindFirstFileW(path, &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        {
            ULARGE_INTEGER t;
            t.LowPart = fd.ftLastWriteTime.dwLowDateTime;
            t.HighPart = fd.ftLastWriteTime.dwHighDateTime;
            if (!*found || t.QuadPart > best->QuadPart) {
                wcsncpy(out, path, out_cap - 1);
                out[out_cap - 1] = 0;
                *best = t;
                *found = 1;
            }
        }
    } while (FindNextFileW(h, &fd));
    FindClose(h);
}

/* Find the newest Player.log under LocalLow\<Company>\<Product> or the game dir. */
static int find_newest_playerlog(const wchar_t *game_dir, wchar_t *out, size_t out_cap) {
    WIN32_FIND_DATAW fd;
    HANDLE h;
    ULARGE_INTEGER best;
    int found = 0;
    const wchar_t *userprofile = _wgetenv(L"USERPROFILE");
    wchar_t pattern[MAXW], company[MAXW], product[MAXW], candidate[MAXW];
    best.QuadPart = 0;
    out[0] = 0;
    if (game_dir && *game_dir) {
        swprintf(candidate, MAXW, L"%ls\\Player.log", game_dir);
        consider_playerlog(candidate, out, out_cap, &best, &found);
    }
    if (userprofile && *userprofile) {
        swprintf(pattern, MAXW, L"%ls\\AppData\\LocalLow\\*", userprofile);
        h = FindFirstFileW(pattern, &fd);
        if (h != INVALID_HANDLE_VALUE) {
            do {
                HANDLE h2;
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
                if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
                wcsncpy(company, fd.cFileName, MAXW - 1);
                company[MAXW - 1] = 0;
                swprintf(pattern, MAXW, L"%ls\\AppData\\LocalLow\\%ls\\*", userprofile, company);
                h2 = FindFirstFileW(pattern, &fd);
                if (h2 == INVALID_HANDLE_VALUE) continue;
                do {
                    if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
                    if (wcscmp(fd.cFileName, L".") == 0 ||
                        wcscmp(fd.cFileName, L"..") == 0) continue;
                    wcsncpy(product, fd.cFileName, MAXW - 1);
                    product[MAXW - 1] = 0;
                    swprintf(candidate, MAXW,
                             L"%ls\\AppData\\LocalLow\\%ls\\%ls\\Player.log",
                             userprofile, company, product);
                    consider_playerlog(candidate, out, out_cap, &best, &found);
                } while (FindNextFileW(h2, &fd));
                FindClose(h2);
            } while (FindNextFileW(h, &fd));
            FindClose(h);
        }
    }
    return found;
}

static void append_playerlog_tail(const wchar_t *game_dir) {
    wchar_t path[MAXW];
    FILE *f;
    long size;
    long start;
    char buf[8193];
    size_t got;
    if (!find_newest_playerlog(game_dir, path, MAXW)) {
        log_line("Player.log not found");
        return;
    }
    f = _wfopen(path, L"rb");
    if (!f) {
        log_line("Player.log open failed");
        return;
    }
    fseek(f, 0, SEEK_END);
    size = ftell(f);
    start = size > 8192 ? size - 8192 : 0;
    fseek(f, start, SEEK_SET);
    got = fread(buf, 1, 8192, f);
    fclose(f);
    buf[got] = 0;
    log_line("Player.log tail (%ld bytes, path=%ls):", size, path);
    {
        char *line = buf;
        char *nl;
        int count = 0;
        while ((nl = strchr(line, '\n')) != NULL && count < 120) {
            *nl = 0;
            if (strstr(line, "Error") || strstr(line, "error") || strstr(line, "Exception") ||
                strstr(line, "Steam") || strstr(line, "Fail") || strstr(line, "fail")) {
                log_line("PLOG %s", line);
            }
            line = nl + 1;
            count++;
        }
        if (line && *line) log_line("PLOG %s", line);
    }
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, LPWSTR cmd, int show) {
    wchar_t self[MAXW], *game_exe = NULL, game_dir[MAXW] = L"", mod_dir[MAXW];
    wchar_t cmdline[MAXW * 2];
    wchar_t args_env[1024], lang[64] = L"schinese";
    wchar_t steamsave[MAXW];
    unsigned appid = 0;
    const wchar_t *env;
    int argc = 0;
    LPWSTR *argv;
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    DWORD exit_code = 0;
    ULONGLONG t0;
    int ok;
    wchar_t appid_key[256];
    (void)inst; (void)prev; (void)cmd; (void)show;

    if (GetModuleFileNameW(NULL, self, MAXW) == 0) return 2;
    wcsncpy(mod_dir, self, MAXW - 1);
    mod_dir[MAXW - 1] = 0;
    parent_dir_w(mod_dir);
    wcsncpy(g_steam_dir, mod_dir, MAXW - 1);
    g_steam_dir[MAXW - 1] = 0;
    swprintf(g_log_path, MAXW, L"%ls\\machbox_steam_boot.log", g_steam_dir);

    argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    env = _wgetenv(L"MACHBOX_STEAM_GAME_EXE");
    if (env && *env) {
        game_exe = _wcsdup(env);
    } else if (argv && argc >= 2) {
        game_exe = _wcsdup(argv[1]);
    }
    if (!game_exe || !*game_exe) {
        log_line("ERROR MACHBOX_STEAM_GAME_EXE / argv[1] missing");
        return 2;
    }
    log_line("boot self=%ls game=%ls", self, game_exe);

    wcsncpy(game_dir, game_exe, MAXW - 1);
    game_dir[MAXW - 1] = 0;
    parent_dir_w(game_dir);

    env = _wgetenv(L"MACHBOX_STEAM_APPID");
    if (!env || !*env) env = _wgetenv(L"SteamAppId");
    if (env && *env) appid = (unsigned)_wtoi(env);
    if (!appid) appid = read_appid_file(game_dir);
    env = _wgetenv(L"MACHBOX_STEAM_LANG");
    if (env && *env && wcslen(env) < 63) wcsncpy(lang, env, 63);
    if (!appid) {
        log_line("ERROR appid missing (MACHBOX_STEAM_APPID / steam_appid.txt)");
        return 3;
    }
    log_line("appid=%u dir=%ls", appid, game_dir);

    reg_set_dword(HKEY_CURRENT_USER, L"Software\\Valve\\Steam\\ActiveProcess", L"pid",
                  GetCurrentProcessId());
    {
        wchar_t dll[MAXW];
        swprintf(dll, MAXW, L"%ls\\steamclient64.dll", g_steam_dir);
        reg_set_sz(HKEY_CURRENT_USER, L"Software\\Valve\\Steam\\ActiveProcess",
                   L"SteamClientDll64", dll);
    }
    reg_set_dword(HKEY_CURRENT_USER, L"Software\\Valve\\Steam\\ActiveProcess", L"ActiveUser", 1);
    reg_set_sz(HKEY_CURRENT_USER, L"Software\\Valve\\Steam\\ActiveProcess", L"Universe",
               L"Public");
    reg_set_dword(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", L"RunningAppID", appid);
    reg_set_sz(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", L"SteamPath", g_steam_dir);
    reg_set_sz(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", L"Language", lang);
    swprintf(appid_key, 256, L"Software\\Valve\\Steam\\Apps\\%u", appid);
    reg_set_dword(HKEY_CURRENT_USER, appid_key, L"Installed", 1);
    reg_set_dword(HKEY_CURRENT_USER, appid_key, L"Running", 1);

    write_appid_file(game_dir, appid);
    set_env_u32(L"SteamAppId", appid);
    set_env_u32(L"SteamGameId", appid);
    set_env_u32(L"MACHBOX_STEAM_APPID", appid);
    SetEnvironmentVariableW(L"SteamAppPath", game_dir);
    SetEnvironmentVariableW(L"MACHBOX_STEAM_GAME_DIR", game_dir);
    SetEnvironmentVariableW(L"MACHBOX_STEAM_LANG", lang);
    {
        const wchar_t *profile = _wgetenv(L"USERPROFILE");
        swprintf(steamsave, MAXW, L"%ls\\AppData\\Roaming\\MachBoxSteamSaves\\%u\\remote\\",
                 (profile && *profile) ? profile : L"C:\\users\\steamuser", appid);
        ensure_dirs_w(steamsave);
        SetEnvironmentVariableW(L"MACHBOX_STEAM_SAVE_ROOT", steamsave);
    }

    args_env[0] = 0;
    env = _wgetenv(L"MACHBOX_STEAM_GAME_ARGS");
    if (env && *env) wcsncpy(args_env, env, 1023);
    args_env[1023] = 0;
    swprintf(cmdline, MAXW * 2, L"\"%ls\"%ls%ls", game_exe, args_env[0] ? L" " : L"", args_env);

    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si);
    memset(&pi, 0, sizeof(pi));
    t0 = GetTickCount64();
    ok = CreateProcessW(game_exe, cmdline, NULL, NULL, TRUE, 0, NULL, game_dir, &si, &pi);
    if (!ok) {
        log_line("ERROR CreateProcessW(%ls) failed err=%lu", game_exe, GetLastError());
        return 4;
    }
    log_line("child pid=%lu waiting", pi.dwProcessId);
    WaitForSingleObject(pi.hProcess, INFINITE);
    GetExitCodeProcess(pi.hProcess, &exit_code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    {
        ULONGLONG elapsed = GetTickCount64() - t0;
        log_line("child exited code=%lu elapsed_ms=%llu", exit_code, elapsed);
        if (exit_code != 0 || elapsed < 20000) {
            append_playerlog_tail(game_dir);
        }
    }
    reg_set_dword(HKEY_CURRENT_USER, appid_key, L"Running", 0);
    if (argv) LocalFree(argv);
    free(game_exe);
    return (int)exit_code;
}
