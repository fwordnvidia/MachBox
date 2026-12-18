/* MachBox offline Steam identity proxy (Win64, same-process injection).
 *
 * This DLL replaces the game's steam_api64.dll. Every one of Valve's original
 * exports is forwarded to steam_api64_orig.dll (the renamed original shipped
 * with the game), while DllMain publishes the *current game process* as a live
 * Steam client identity before the original wrapper calls SteamAPI_Init():
 *
 *   HKCU\Software\Valve\Steam\ActiveProcess
 *       pid              = GetCurrentProcessId()   (always STILL_ACTIVE)
 *       ActiveUser       = 1
 *       Universe         = "Public"
 *       SteamClientDll64 = <prefix>\...\Steam\steamclient64.dll
 *   HKCU\Software\Valve\Steam
 *       RunningAppID, SteamPath, Language
 *   HKCU\Software\Valve\Steam\Apps\<appid>
 *       Installed = 1, Running = 1
 *
 * No process is spawned: on iOS Madeira the Wine runtime is single-process and
 * the game executable keeps its reserved 0x140000000 image window.
 */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <wchar.h>

#define MB_MAX_PATH 1024
#define MB_PROXY_MARKER "MACHBOX_STEAM_API_PROXY"

static char g_appid[32];
static char g_steam_path[MB_MAX_PATH];
static char g_client_dll[MB_MAX_PATH];
static char g_save_root[MB_MAX_PATH];
static char g_game_dir[MB_MAX_PATH];
static char g_log_path[MB_MAX_PATH];
static HMODULE g_orig;

static void mb_log(const char *fmt, ...) {
    if (!g_log_path[0]) return;
    FILE *f = fopen(g_log_path, "a");
    if (!f) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

static void mb_copy_env(const char *name, const char *fallback, char *out, size_t out_n) {
    DWORD n = GetEnvironmentVariableA(name, out, (DWORD)out_n);
    if (n == 0 || n >= out_n) {
        strncpy(out, fallback, out_n - 1);
        out[out_n - 1] = '\0';
    }
}

static int mb_read_appid_file(const char *dir) {
    char path[MB_MAX_PATH];
    if (!dir || !dir[0]) return 0;
    _snprintf(path, sizeof(path), "%s\\steam_appid.txt", dir);
    path[sizeof(path) - 1] = '\0';
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    char buf[64] = {0};
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    if (!n) return 0;
    char *p = buf;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    unsigned long v = strtoul(p, NULL, 10);
    if (v == 0 || v > 0x7fffffffUL) return 0;
    _snprintf(g_appid, sizeof(g_appid), "%lu", v);
    g_appid[sizeof(g_appid) - 1] = '\0';
    return 1;
}

static int mb_resolve_appid(void) {
    char tmp[64];
    const char *names[] = {"MACHBOX_STEAM_APPID", "SteamAppId", "SteamGameId", NULL};
    for (int i = 0; names[i]; i++) {
        DWORD n = GetEnvironmentVariableA(names[i], tmp, sizeof(tmp));
        if (n > 0 && n < sizeof(tmp)) {
            char *end = NULL;
            unsigned long v = strtoul(tmp, &end, 10);
            if (end && end != tmp && v > 0 && v <= 0x7fffffffUL) {
                _snprintf(g_appid, sizeof(g_appid), "%lu", v);
                g_appid[sizeof(g_appid) - 1] = '\0';
                return 1;
            }
        }
    }
    mb_copy_env("MACHBOX_STEAM_GAME_DIR", "", g_game_dir, sizeof(g_game_dir));
    if (!mb_read_appid_file(g_game_dir[0] ? g_game_dir : NULL)) {
        char cwd[MB_MAX_PATH];
        if (GetCurrentDirectoryA(sizeof(cwd), cwd)) mb_read_appid_file(cwd);
    }
    return g_appid[0] != '\0';
}

static void mb_reg_set_dword(HKEY root, const char *subkey, const char *name, DWORD value) {
    HKEY h = NULL;
    if (RegCreateKeyExA(root, subkey, 0, NULL, 0, KEY_SET_VALUE, NULL, &h, NULL) == ERROR_SUCCESS) {
        RegSetValueExA(h, name, 0, REG_DWORD, (const BYTE *)&value, sizeof(value));
        RegCloseKey(h);
    }
}

static void mb_reg_set_sz(HKEY root, const char *subkey, const char *name, const char *value) {
    HKEY h = NULL;
    if (RegCreateKeyExA(root, subkey, 0, NULL, 0, KEY_SET_VALUE, NULL, &h, NULL) == ERROR_SUCCESS) {
        RegSetValueExA(h, name, 0, REG_SZ, (const BYTE *)value, (DWORD)strlen(value) + 1);
        RegCloseKey(h);
    }
}

static void mb_install_identity(void) {
    if (!mb_resolve_appid()) {
        mb_log("[steam_api64_proxy] appid not found (no MACHBOX_STEAM_APPID env or steam_appid.txt); leaving registry untouched");
        return;
    }
    mb_copy_env("MACHBOX_STEAM_GAME_DIR", "", g_game_dir, sizeof(g_game_dir));
    if (!g_game_dir[0]) GetCurrentDirectoryA(sizeof(g_game_dir), g_game_dir);
    mb_copy_env("MACHBOX_STEAM_STEAM_PATH", "C:\\Program Files (x86)\\Steam", g_steam_path, sizeof(g_steam_path));
    mb_copy_env("MACHBOX_STEAM_CLIENT_DLL", "", g_client_dll, sizeof(g_client_dll));
    if (!g_client_dll[0]) {
        _snprintf(g_client_dll, sizeof(g_client_dll), "%s\\steamclient64.dll", g_steam_path);
        g_client_dll[sizeof(g_client_dll) - 1] = '\0';
    }
    mb_copy_env("MACHBOX_STEAM_SAVE_ROOT", "", g_save_root, sizeof(g_save_root));
    if (!g_save_root[0]) {
        _snprintf(g_save_root, sizeof(g_save_root),
                  "C:\\users\\steamuser\\AppData\\Roaming\\MachBoxSteamSaves\\%s\\remote", g_appid);
        g_save_root[sizeof(g_save_root) - 1] = '\0';
    }
    _snprintf(g_log_path, sizeof(g_log_path), "%s\\steam_api_proxy.log", g_steam_path);
    g_log_path[sizeof(g_log_path) - 1] = '\0';

    char lang[64];
    mb_copy_env("MACHBOX_STEAM_LANG", "schinese", lang, sizeof(lang));

    /* Exact process-local environment read by both the official wrapper and our offline client. */
    SetEnvironmentVariableA("SteamAppId", g_appid);
    SetEnvironmentVariableA("SteamGameId", g_appid);
    SetEnvironmentVariableA("SteamAppPath", g_game_dir);
    SetEnvironmentVariableA("MACHBOX_STEAM_APPID", g_appid);
    SetEnvironmentVariableA("MACHBOX_STEAM_GAME_DIR", g_game_dir);
    SetEnvironmentVariableA("MACHBOX_STEAM_STEAM_PATH", g_steam_path);
    SetEnvironmentVariableA("MACHBOX_STEAM_CLIENT_DLL", g_client_dll);
    SetEnvironmentVariableA("MACHBOX_STEAM_SAVE_ROOT", g_save_root);

    /* Make sure the wrapper's file-based fallback carries the same identity. */
    char appid_file[MB_MAX_PATH];
    _snprintf(appid_file, sizeof(appid_file), "%s\\steam_appid.txt", g_game_dir);
    appid_file[sizeof(appid_file) - 1] = '\0';
    FILE *probe = fopen(appid_file, "rb");
    if (!probe) {
        probe = fopen(appid_file, "wb");
        if (probe) { fputs(g_appid, probe); fputc('\n', probe); fclose(probe); }
    } else {
        fclose(probe);
    }

    const DWORD pid = GetCurrentProcessId();
    mb_reg_set_dword(HKEY_CURRENT_USER, "Software\\Valve\\Steam\\ActiveProcess", "pid", pid);
    mb_reg_set_dword(HKEY_CURRENT_USER, "Software\\Valve\\Steam\\ActiveProcess", "ActiveUser", 1);
    mb_reg_set_sz(HKEY_CURRENT_USER, "Software\\Valve\\Steam\\ActiveProcess", "Universe", "Public");
    mb_reg_set_sz(HKEY_CURRENT_USER, "Software\\Valve\\Steam\\ActiveProcess", "SteamClientDll64", g_client_dll);
    mb_reg_set_dword(HKEY_CURRENT_USER, "Software\\Valve\\Steam", "RunningAppID", (DWORD)strtoul(g_appid, NULL, 10));
    mb_reg_set_sz(HKEY_CURRENT_USER, "Software\\Valve\\Steam", "SteamPath", g_steam_path);
    mb_reg_set_sz(HKEY_CURRENT_USER, "Software\\Valve\\Steam", "Language", lang);
    char apps_key[128];
    _snprintf(apps_key, sizeof(apps_key), "Software\\Valve\\Steam\\Apps\\%s", g_appid);
    apps_key[sizeof(apps_key) - 1] = '\0';
    mb_reg_set_dword(HKEY_CURRENT_USER, apps_key, "Installed", 1);
    mb_reg_set_dword(HKEY_CURRENT_USER, apps_key, "Running", 1);

    /* Remove any stale "we failed to connect" marker the wrapper may have left. */
    char marker_key[128];
    _snprintf(marker_key, sizeof(marker_key), "Software\\Valve\\Steam\\Apps\\%s", g_appid);
    marker_key[sizeof(marker_key) - 1] = '\0';
    HKEY h = NULL;
    if (RegOpenKeyExA(HKEY_CURRENT_USER, marker_key, 0, KEY_SET_VALUE, &h) == ERROR_SUCCESS) {
        RegDeleteValueA(h, "IsOwnedBySteam");
        RegCloseKey(h);
    }

    DWORD reg_pid = 0, reg_user = 0;
    char reg_client[MB_MAX_PATH] = {0};
    DWORD reg_size = sizeof(reg_client), reg_type = 0;
    HKEY check = NULL;
    if (RegOpenKeyExA(HKEY_CURRENT_USER, "Software\\Valve\\Steam\\ActiveProcess", 0, KEY_QUERY_VALUE, &check) == ERROR_SUCCESS) {
        DWORD n = sizeof(reg_pid);
        RegQueryValueExA(check, "pid", NULL, &reg_type, (LPBYTE)&reg_pid, &n);
        n = sizeof(reg_user);
        RegQueryValueExA(check, "ActiveUser", NULL, &reg_type, (LPBYTE)&reg_user, &n);
        RegQueryValueExA(check, "SteamClientDll64", NULL, &reg_type, (LPBYTE)reg_client, &reg_size);
        RegCloseKey(check);
    }
    mb_log("[steam_api64_proxy] %s pid=%lu appid=%s steam=%s client=%s save=%s game=%s reg_pid=%lu reg_user=%lu reg_client=%s",
           MB_PROXY_MARKER, (unsigned long)pid, g_appid, g_steam_path, g_client_dll, g_save_root, g_game_dir,
           (unsigned long)reg_pid, (unsigned long)reg_user, reg_client);
}

/* Explicit entry point (not a forwarder) so the log proves the original wrapper
 * actually accepted the identity and returned success. */
unsigned char SteamAPI_Init(void) {
    if (!g_appid[0]) mb_install_identity();
    HMODULE orig = g_orig;
    if (!orig) orig = GetModuleHandleA("steam_api64_orig.dll");
    if (!orig) orig = LoadLibraryA("steam_api64_orig.dll");
    typedef unsigned char (*mb_init_fn)(void);
    mb_init_fn fn = orig ? (mb_init_fn)GetProcAddress(orig, "SteamAPI_Init") : NULL;
    unsigned char ok = fn ? fn() : 0;
    mb_log("[steam_api64_proxy] SteamAPI_Init returned %u orig=0x%p", (unsigned)ok, (void *)fn);
    return ok;
}

/* Offline: never ask Steam to relaunch the game. The stock wrapper would consult the
 * local ActiveProcess/Steam app state and could return true (game exits) even though
 * our same-process identity is valid. */
unsigned char SteamAPI_RestartAppIfNecessary(unsigned int appid) {
    mb_log("[steam_api64_proxy] RestartAppIfNecessary(%u) -> 0 (offline)", appid);
    return 0;
}

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        /* The proxy lives next to steam_api64_orig.dll in the game's Plugins/x86_64
         * directory, which is not in the default DLL search order. Add that directory
         * before the forwarded exports and the original wrapper are resolved. */
        wchar_t self[MAX_PATH];
        DWORD n = GetModuleFileNameW(hinst, self, MAX_PATH);
        if (n > 0 && n < MAX_PATH) {
            wchar_t *slash = wcsrchr(self, L'\\');
            if (slash) {
                *slash = L'\0';
                SetDllDirectoryW(self);
                /* Preload the renamed original by full path: Wine's forwarder
                 * lookup by base name is not guaranteed to search the plugin dir. */
                wchar_t orig[MAX_PATH + 32];
                _snwprintf(orig, MAX_PATH + 32 - 1, L"%s\\steam_api64_orig.dll", self);
                orig[MAX_PATH + 32 - 1] = L'\0';
                g_orig = LoadLibraryW(orig);
            }
        }
        DisableThreadLibraryCalls(hinst);
        mb_install_identity();
    }
    return TRUE;
}
