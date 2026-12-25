/*
 * MachBox offline steamclient64.dll bridge (Win64, no real Steam client needed).
 *
 * SteamAPI_Init() in the game's steam_api64.dll loads this DLL through the
 * registry value HKCU\Software\Valve\Steam\ActiveProcess\SteamClientDll64
 * (written by machbox_steam_boot.exe), requests SteamClient020 and then the
 * per-interface vtables below. Every virtual method is backed by a safe stub;
 * the methods that actually gate SteamAPI_Init and save data are implemented
 * for real (SteamID, logged-on state, language, app install dir, remote
 * storage mapped onto the Wine prefix, stats/achievements, input handles).
 *
 * Win64 MSVC C++ ABI notes:
 *  - every method receives `this` in RCX;
 *  - methods returning CSteamID / CGameID or another non-trivial struct get
 *    the hidden return buffer in RDX and the callee returns that pointer in
 *    RAX (writing only RAX leaves the caller's *out buffer untouched and
 *    crashes Steamworks.NET with 0xc0000005).
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "steam_vtables.h"
#include "steam_ugc_remote_core.h"

#define MB_EXPORT __declspec(dllexport)
#define STEAMID_PLAYER 0x0110000100000001ULL

typedef struct { void **vtbl; } MBInterface;

static uint64_t g_steamid = STEAMID_PLAYER;
static unsigned g_appid;
static char g_language[48] = "schinese";
static char g_persona[96] = "MachBox Player";
static char g_game_dir[1024] = "";
static char g_save_root[1024] = "";
static char g_workshop_root[1024] = "";
static char g_workshop_guest_content[1024] = "";
static char g_name_buf[512];
static volatile LONG g_init_state = 0; /* 0=not, 1=busy, 2=done */
static MBWorkshopItemEntry g_ugc_items[MB_MAX_UGC_ITEMS];
static int g_ugc_count = 0;
static int g_ugc_loaded = 0;
static MBAsyncCallSlot g_async_calls[MB_MAX_ASYNC_CALLS];
static uint64_t g_next_apicall_id = 1001ULL;

static void copy_out(char *dst, unsigned cap, const char *src) {
    size_t n;
    if (!dst || cap == 0) return;
    if (!src) src = "";
    n = strlen(src);
    if (n >= cap) n = (size_t)cap - 1;
    memcpy(dst, src, n);
    dst[n] = 0;
}

static void ensure_dirs_a(const char *path) {
    char tmp[1024];
    size_t i, n;
    if (!path || !*path) return;
    n = strlen(path);
    if (n >= sizeof(tmp)) n = sizeof(tmp) - 1;
    memcpy(tmp, path, n);
    tmp[n] = 0;
    for (i = 1; i < n; i++) {
        if (tmp[i] == '\\' || tmp[i] == '/') {
            char saved = tmp[i];
            tmp[i] = 0;
            if (tmp[i - 1] != ':') CreateDirectoryA(tmp, NULL);
            tmp[i] = saved;
        }
    }
    CreateDirectoryA(tmp, NULL);
}

static void ensure_parent_dirs_a(const char *path) {
    char tmp[1024];
    char *slash;
    size_t n;
    if (!path) return;
    n = strlen(path);
    if (n >= sizeof(tmp)) n = sizeof(tmp) - 1;
    memcpy(tmp, path, n);
    tmp[n] = 0;
    slash = strrchr(tmp, '\\');
    if (!slash) slash = strrchr(tmp, '/');
    if (slash) {
        *slash = 0;
        ensure_dirs_a(tmp);
    }
}

static unsigned read_appid_file(const char *dir) {
    char path[1024];
    char buf[32];
    FILE *f;
    unsigned v = 0;
    if (!dir || !*dir) return 0;
    snprintf(path, sizeof(path), "%s\\steam_appid.txt", dir);
    f = fopen(path, "rb");
    if (!f) return 0;
    if (fgets(buf, sizeof(buf), f)) v = (unsigned)strtoul(buf, NULL, 10);
    fclose(f);
    return v;
}

static void steam_init_once(void) {
    LONG st;
    char buf[1024];
    DWORD n;
    st = InterlockedCompareExchange(&g_init_state, 1, 0);
    if (st == 2) return;
    if (st == 1) {
        while (InterlockedCompareExchange(&g_init_state, 1, 1) == 1) Sleep(1);
        return;
    }
    n = GetEnvironmentVariableA("MACHBOX_STEAM_APPID", buf, sizeof(buf));
    if (!n) n = GetEnvironmentVariableA("SteamAppId", buf, sizeof(buf));
    if (!n) n = GetEnvironmentVariableA("SteamGameId", buf, sizeof(buf));
    if (n) g_appid = (unsigned)strtoul(buf, NULL, 10);
    if (!g_appid) {
        n = GetCurrentDirectoryA(sizeof(buf), buf);
        if (n) g_appid = read_appid_file(buf);
    }
    if (!g_appid) {
        char mod[MAX_PATH];
        if (GetModuleFileNameA(NULL, mod, sizeof(mod))) {
            char *s = strrchr(mod, '\\');
            if (s) { *s = 0; g_appid = read_appid_file(mod); }
        }
    }
    if (!g_appid) g_appid = 0;
    n = GetEnvironmentVariableA("MACHBOX_STEAM_ID", buf, sizeof(buf));
    if (n && buf[0]) {
        uint64_t sid = (uint64_t)_strtoui64(buf, NULL, 10);
        if (sid != 0) g_steamid = sid;
    }
    if (g_steamid == STEAMID_PLAYER) {
        FILE *sf = fopen("C:\\Program Files (x86)\\Steam\\machbox_steam_id.txt", "rb");
        if (sf) {
            char sbuf[64] = {0};
            if (fgets(sbuf, sizeof(sbuf), sf)) {
                uint64_t sid = (uint64_t)_strtoui64(sbuf, NULL, 10);
                if (sid != 0) g_steamid = sid;
            }
            fclose(sf);
        }
    }
    n = GetEnvironmentVariableA("MACHBOX_STEAM_LANG", buf, sizeof(buf));
    if (n && n < sizeof(g_language)) copy_out(g_language, sizeof(g_language), buf);
    n = GetEnvironmentVariableA("MACHBOX_STEAM_NAME", buf, sizeof(buf));
    if (n && n < sizeof(g_persona)) copy_out(g_persona, sizeof(g_persona), buf);
    n = GetEnvironmentVariableA("MACHBOX_STEAM_GAME_DIR", g_game_dir, sizeof(g_game_dir));
    if (!n) n = GetEnvironmentVariableA("SteamAppPath", g_game_dir, sizeof(g_game_dir));
    if (!n) {
        DWORD m = GetCurrentDirectoryA(sizeof(g_game_dir), g_game_dir);
        if (!m) g_game_dir[0] = 0;
    }
    n = GetEnvironmentVariableA("MACHBOX_STEAM_REMOTE_STORAGE_ROOT", g_save_root, sizeof(g_save_root));
    if (!n || g_save_root[0] == 0) {
        n = GetEnvironmentVariableA("MACHBOX_STEAM_SAVE_ROOT", g_save_root, sizeof(g_save_root));
    }
    if (!n || g_save_root[0] == 0) {
        snprintf(g_save_root, sizeof(g_save_root),
                 "C:\\users\\steamuser\\AppData\\Roaming\\MachBoxSteamSaves\\%u\\remote\\", g_appid);
    } else {
        size_t l = strlen(g_save_root);
        if (l < sizeof(g_save_root) && g_save_root[l - 1] != '\\') {
            g_save_root[l] = '\\';
            g_save_root[l + 1] = 0;
        }
    }
    ensure_dirs_a(g_save_root);
    n = GetEnvironmentVariableA("MACHBOX_WORKSHOP_ROOT", g_workshop_root, sizeof(g_workshop_root));
    if (!n || g_workshop_root[0] == 0) {
        char spath[1024] = {0};
        DWORD sn = GetEnvironmentVariableA("MACHBOX_STEAM_STEAM_PATH", spath, sizeof(spath));
        if (!sn || spath[0] == 0) {
            snprintf(g_workshop_root, sizeof(g_workshop_root),
                     "C:\\Program Files (x86)\\Steam\\steamapps\\workshop");
        } else {
            snprintf(g_workshop_root, sizeof(g_workshop_root), "%s\\steamapps\\workshop", spath);
        }
    }
    snprintf(g_workshop_guest_content, sizeof(g_workshop_guest_content),
             "%.980s\\content\\%u", g_workshop_root, g_appid);
    g_ugc_loaded = 0;
    InterlockedExchange(&g_init_state, 2);
}

static int save_path_for(const char *name, char *out, size_t out_cap) {
    char rel[400];
    size_t i, n;
    if (!name || !*name) return 0;
    if (strstr(name, "..")) return 0;
    if (strchr(name, ':')) return 0;
    if (name[0] == '\\' || name[0] == '/') return 0;
    n = strlen(name);
    if (n >= sizeof(rel)) return 0;
    memcpy(rel, name, n + 1);
    for (i = 0; i < n; i++) {
        if (rel[i] == '/') rel[i] = '\\';
    }
    snprintf(out, out_cap, "%s%s", g_save_root, rel);
    ensure_parent_dirs_a(out);
    return 1;
}

/* ---------------- ISteamUser ----------------
 * These specific functions are compiled with the MS x64 C++ ABI shapes that the
 * generated vtables expect; they are also exported so the host test can inspect
 * the GetSteamID hidden-return-pointer codegen. */
MB_EXPORT uint32_t mb_user_GetHSteamUser(void *self) { (void)self; steam_init_once(); return 1u; }
MB_EXPORT int mb_user_BLoggedOn(void *self) { (void)self; return 1; }
MB_EXPORT uint64_t *mb_user_GetSteamID(void *self, uint64_t *out) {
    (void)self;
    steam_init_once();
    if (out) *out = g_steamid;
    return out;
}
MB_EXPORT uint32_t mb_user_GetAuthSessionTicket(void *self, void *ticket, int cb_max, uint32_t *out_size) {
    (void)self;
    unsigned char *p = (unsigned char *)ticket;
    int n;
    steam_init_once();
    n = cb_max < 16 ? cb_max : 16;
    if (n < 0) n = 0;
    if (p && n > 0) {
        int i;
        for (i = 0; i < n; i++) p[i] = (unsigned char)(0xA0 + i);
    }
    if (out_size) *out_size = (uint32_t)n;
    return 1u; /* non-zero offline HAuthTicket */
}
MB_EXPORT uint32_t mb_user_GetAuthTicketForWebApi(void *self, const char *identity) {
    /* SDK 1.57+ (SteamUser023, slot 14): the ticket arrives later via the
       GetTicketForWebApiResponse_t callback; an offline non-zero handle keeps
       the caller's session flow alive. */
    (void)self; (void)identity;
    steam_init_once();
    return 1u;
}
MB_EXPORT int mb_user_BeginAuthSession(void *self, const void *ticket, int cb, uint64_t steamid) {
    (void)self; (void)ticket; (void)cb; (void)steamid;
    return 0; /* k_EBeginAuthSessionResultOK */
}
/* ---------------- EncryptedAppTicket & Callback Queue (DenuvoCompat) ---------------- */
typedef struct {
    int32_t m_hSteamUser;
    int32_t m_iCallback;
    uint8_t *m_pubParam;
    int32_t m_cubParam;
} MBCallbackMsg;

typedef struct {
    int32_t m_eResult;
} MBEncryptedAppTicketResponse;

#pragma pack(push, 8)
typedef struct {
    uint64_t m_hAsyncCall;
    int32_t m_iCallback;
    uint32_t m_cubParam;
} MBSteamAPICallCompleted;
#pragma pack(pop)

static unsigned char g_enc_ticket[8192];
static uint32_t g_enc_ticket_len = 0;
static volatile LONG g_enc_ticket_cb_pending = 0;
static volatile LONG g_enc_ticket_req_seq = 0;
static int32_t g_enc_ticket_eresult = 2; /* k_EResultFail */
static MBEncryptedAppTicketResponse g_enc_ticket_cb_payload;
static MBSteamAPICallCompleted g_enc_ticket_apicall_completed;
static uint64_t g_enc_ticket_call_id = 0x4D420001ULL;
static volatile LONG g_enc_ticket_api_ready = 0;

static int mb_load_encrypted_ticket_file(const char *path) {
    FILE *f;
    size_t n;
    if (!path || !path[0]) return 0;
    f = fopen(path, "rb");
    if (!f) return 0;
    n = fread(g_enc_ticket, 1, sizeof(g_enc_ticket), f);
    fclose(f);
    if (n == 0) return 0;
    g_enc_ticket_len = (uint32_t)n;
    return 1;
}

static int mb_read_ticket_response_file(const char *resp_path,
                                        uint32_t expected_seq,
                                        int32_t *out_eresult) {
    HANDLE h;
    unsigned char buf[16 + sizeof(g_enc_ticket)];
    DWORD got = 0;
    uint32_t magic = 0, seq = 0, ticket_len = 0;
    int32_t eresult = 2;
    if (!resp_path || !resp_path[0]) return 0;
    h = CreateFileA(resp_path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    BOOL ok = ReadFile(h, buf, sizeof(buf), &got, NULL);
    CloseHandle(h);
    if (!ok || got < 16) return 0;
    memcpy(&magic, buf, 4);
    memcpy(&seq, buf + 4, 4);
    memcpy(&eresult, buf + 8, 4);
    memcpy(&ticket_len, buf + 12, 4);
    if (magic != 0x5054424Du || seq != expected_seq) {
        return 0; /* stale or partial response */
    }
    if (ticket_len > sizeof(g_enc_ticket) || 16u + ticket_len > got) {
        return 0;
    }
    DeleteFileA(resp_path);
    if (out_eresult) *out_eresult = eresult;
    if (eresult == 1 && ticket_len > 0) {
        memcpy(g_enc_ticket, buf + 16, ticket_len);
        g_enc_ticket_len = ticket_len;
    } else {
        g_enc_ticket_len = 0;
    }
    return 1;
}

MB_EXPORT uint64_t mb_user_RequestEncryptedAppTicket(void *self, const void *userdata, int cb_userdata) {
    char env_path[1024];
    char fallback_path[1024];
    char req_path[1024];
    char tmp_path[1024];
    char resp_path[1024];
    DWORD n;
    int loaded = 0;
    int got_resp = 0;
    int posted_req = 0;
    int32_t eresult = 2; /* k_EResultFail */
    LONG req_seq = InterlockedIncrement(&g_enc_ticket_req_seq);
    (void)self;
    steam_init_once();

    env_path[0] = '\0';
    resp_path[0] = '\0';
    n = GetEnvironmentVariableA("MACHBOX_ENC_TICKET_PATH", env_path, sizeof(env_path));
    g_enc_ticket_len = 0;

    if (cb_userdata < 0) cb_userdata = 0;
    if (cb_userdata > 1024) cb_userdata = 1024;
    if (n > 0 && n < sizeof(env_path)) {
        DeleteFileA(env_path);
    }
    if (g_game_dir[0]) {
        snprintf(req_path, sizeof(req_path), "%s\\.machbox_enc_ticket_req.bin", g_game_dir);
        snprintf(tmp_path, sizeof(tmp_path), "%s\\.machbox_enc_ticket_req.bin.tmp", g_game_dir);
        snprintf(resp_path, sizeof(resp_path), "%s\\.machbox_enc_ticket_resp.bin", g_game_dir);
        DeleteFileA(resp_path);

        HANDLE hf = CreateFileA(tmp_path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hf != INVALID_HANDLE_VALUE) {
            uint32_t hdr[4] = { 0x5254424Du /* "MBTR" */, (uint32_t)req_seq, g_appid, (uint32_t)cb_userdata };
            DWORD wr = 0;
            BOOL w_ok = WriteFile(hf, hdr, sizeof(hdr), &wr, NULL) && wr == sizeof(hdr);
            if (w_ok && userdata && cb_userdata > 0) {
                w_ok = WriteFile(hf, userdata, (DWORD)cb_userdata, &wr, NULL) && wr == (DWORD)cb_userdata;
            }
            if (w_ok) FlushFileBuffers(hf);
            CloseHandle(hf);
            if (w_ok && MoveFileExA(tmp_path, req_path, MOVEFILE_REPLACE_EXISTING)) {
                posted_req = 1;
            } else {
                DeleteFileA(tmp_path);
            }
        }
    }

    fallback_path[0] = '\0';
    if (g_game_dir[0]) {
        snprintf(fallback_path, sizeof(fallback_path), "%s\\.machbox_enc_ticket_%u_%llu.bin",
                 g_game_dir, (unsigned)g_appid, (unsigned long long)g_steamid);
    }
    if (posted_req) {
        int wait_i;
        for (wait_i = 0; wait_i < 1500 && !got_resp; wait_i++) {
            Sleep(20);
            if (mb_read_ticket_response_file(resp_path, (uint32_t)req_seq, &eresult)) {
                got_resp = 1;
                loaded = (eresult == 1 && g_enc_ticket_len > 0);
                break;
            }
        }
    }
    if (!got_resp && !loaded && n > 0 && n < sizeof(env_path)) {
        loaded = mb_load_encrypted_ticket_file(env_path);
        if (loaded) eresult = 1;
    }
    if (!got_resp && !loaded && fallback_path[0]) {
        loaded = mb_load_encrypted_ticket_file(fallback_path);
        if (loaded) eresult = 1;
    }

    uint64_t call_id = 0x4D420000ULL + (uint64_t)(uint32_t)req_seq;
    g_enc_ticket_call_id = call_id;
    g_enc_ticket_eresult = got_resp ? eresult : (loaded ? 1 /* k_EResultOK */ : 2 /* k_EResultFail */);
    g_enc_ticket_cb_payload.m_eResult = g_enc_ticket_eresult;
    g_enc_ticket_apicall_completed.m_hAsyncCall = call_id;
    g_enc_ticket_apicall_completed.m_iCallback = 154; /* EncryptedAppTicketResponse_t */
    g_enc_ticket_apicall_completed.m_cubParam = (uint32_t)sizeof(MBEncryptedAppTicketResponse);
    InterlockedExchange(&g_enc_ticket_api_ready, 1);
    InterlockedExchange(&g_enc_ticket_cb_pending, 1);
    fprintf(stderr, "[SteamBridge] RequestEncryptedAppTicket appid=%u sid=%llu call=0x%llx eresult=%d tlen=%u\n",
            (unsigned)g_appid, (unsigned long long)g_steamid,
            (unsigned long long)call_id, (int)g_enc_ticket_eresult, (unsigned)g_enc_ticket_len);
    fflush(stderr);
    return call_id;
}

MB_EXPORT int mb_user_GetEncryptedAppTicket(void *self, void *ticket, int cb_max, uint32_t *out_size) {
    (void)self;
    steam_init_once();
    if (g_enc_ticket_len == 0) {
        char env_path[1024];
        DWORD n = GetEnvironmentVariableA("MACHBOX_ENC_TICKET_PATH", env_path, sizeof(env_path));
        if (n > 0 && n < sizeof(env_path)) mb_load_encrypted_ticket_file(env_path);
    }
    if (out_size) *out_size = g_enc_ticket_len;
    if (g_enc_ticket_len == 0 || !ticket || cb_max < (int)g_enc_ticket_len) return 0;
    memcpy(ticket, g_enc_ticket, g_enc_ticket_len);
    fprintf(stderr, "[SteamBridge] GetEncryptedAppTicket -> 1 tlen=%u sid=%llu\n",
            (unsigned)g_enc_ticket_len, (unsigned long long)g_steamid);
    fflush(stderr);
    return 1;
}

MB_EXPORT int mb_user_UserHasLicenseForApp(void *self, uint64_t steamid, uint32_t appid) {
    (void)self; (void)steamid; (void)appid;
    return 0; /* k_EUserHasLicenseResultHasLicense */
}

/* ---------------- ISteamApps ---------------- */
MB_EXPORT const char *mb_apps_GetCurrentGameLanguage(void *self) { (void)self; steam_init_once(); return g_language; }
MB_EXPORT const char *mb_apps_GetAvailableGameLanguages(void *self) {
    (void)self;
    return "schinese,tchinese,english,japanese";
}
MB_EXPORT int mb_apps_BIsSubscribed(void *self) { (void)self; return 1; }
MB_EXPORT int mb_apps_BIsSubscribedApp(void *self, uint32_t appid) { (void)self; (void)appid; return 1; }
MB_EXPORT int mb_apps_BIsDlcInstalled(void *self, uint32_t appid) { (void)self; (void)appid; return 0; }
MB_EXPORT int mb_apps_BIsAppInstalled(void *self, uint32_t appid) { (void)self; (void)appid; return 1; }
MB_EXPORT int mb_apps_GetDLCCount(void *self) { (void)self; return 0; }
MB_EXPORT int mb_apps_BGetDLCDataByIndex(void *self, int i, uint32_t *appid, int *avail, char *name, int cap) {
    (void)self; (void)i; (void)appid; (void)avail; (void)name; (void)cap;
    return 0;
}
MB_EXPORT uint32_t mb_apps_GetAppInstallDir(void *self, uint32_t appid, char *buf, uint32_t cap) {
    (void)self; (void)appid;
    steam_init_once();
    copy_out(buf, cap, g_game_dir);
    return (uint32_t)strlen(buf ? buf : "");
}
MB_EXPORT uint64_t *mb_apps_GetAppOwner(void *self, uint64_t *out) {
    (void)self;
    steam_init_once();
    if (out) *out = g_steamid;
    return out;
}
MB_EXPORT const char *mb_apps_GetLaunchQueryParam(void *self, const char *key) { (void)self; (void)key; return ""; }
MB_EXPORT int mb_apps_GetCurrentBetaName(void *self, char *buf, int cap) {
    (void)self;
    copy_out(buf, cap > 0 ? (unsigned)cap : 0, "public");
    return 1;
}
MB_EXPORT int mb_apps_MarkContentCorrupt(void *self, int missing) { (void)self; (void)missing; return 0; }
MB_EXPORT uint32_t mb_apps_GetInstalledDepots(void *self, uint32_t appid, uint32_t *depots, uint32_t max) {
    (void)self; (void)appid; (void)depots; (void)max;
    return 0;
}
MB_EXPORT int mb_apps_GetAppBuildId(void *self) { (void)self; return 1; }
MB_EXPORT int mb_apps_BIsTimedTrial(void *self, uint32_t *secs_allowed, uint32_t *secs_played) {
    (void)self;
    if (secs_allowed) *secs_allowed = 0;
    if (secs_played) *secs_played = 0;
    return 0;
}
MB_EXPORT int mb_apps_GetLaunchCommandLine(void *self, char *buf, int cap) {
    (void)self;
    copy_out(buf, cap > 0 ? (unsigned)cap : 0, "");
    return 0;
}

/* ---------------- ISteamRemoteStorage ---------------- */
MB_EXPORT int mb_rs_FileWrite(void *self, const char *file, const void *data, int32_t size) {
    char path[1024];
    HANDLE h;
    DWORD written = 0;
    (void)self;
    steam_init_once();
    if (!data || size < 0) return 0;
    if (!save_path_for(file, path, sizeof(path))) return 0;
    h = CreateFileA(path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    if (!WriteFile(h, data, (DWORD)size, &written, NULL)) written = 0;
    CloseHandle(h);
    if (written == (DWORD)size) {
        mb_rs_core_write_remotecache(g_save_root, g_appid);
        return 1;
    }
    return 0;
}
static MBAsyncCallSlot *mb_alloc_async_slot(void) {
    int i;
    MBAsyncCallSlot *slot = &g_async_calls[g_next_apicall_id % MB_MAX_ASYNC_CALLS];
    if (slot->buf) { free(slot->buf); slot->buf = NULL; }
    memset(slot, 0, sizeof(*slot));
    slot->call_id = g_next_apicall_id++;
    for (i = 0; i < MB_MAX_ASYNC_CALLS; i++) {
        if (&g_async_calls[i] != slot && g_async_calls[i].call_id == slot->call_id) {
            g_async_calls[i].call_id = 0;
        }
    }
    return slot;
}
static MBAsyncCallSlot *mb_find_async_slot(uint64_t call) {
    int i;
    if (!call) return NULL;
    for (i = 0; i < MB_MAX_ASYNC_CALLS; i++) {
        if (g_async_calls[i].call_id == call) return &g_async_calls[i];
    }
    return NULL;
}
MB_EXPORT uint64_t mb_rs_FileWriteAsync(void *self, const char *file, const void *data, uint32_t size) {
    int ok = mb_rs_FileWrite(self, file, data, (int32_t)size);
    MBAsyncCallSlot *slot = mb_alloc_async_slot();
    slot->completed = 1;
    slot->is_read = 0;
    slot->eresult = ok ? 1 : 2; /* k_EResultOK / k_EResultFail */
    return slot->call_id;
}
MB_EXPORT uint64_t mb_rs_FileReadAsync(void *self, const char *file, uint32_t offset, uint32_t to_read) {
    char path[1024];
    HANDLE h;
    DWORD rd = 0;
    MBAsyncCallSlot *slot;
    (void)self;
    steam_init_once();
    slot = mb_alloc_async_slot();
    slot->is_read = 1;
    slot->offset = offset;
    slot->completed = 1;
    if (!save_path_for(file, path, sizeof(path))) {
        slot->eresult = 2;
        return slot->call_id;
    }
    h = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        slot->eresult = 9; /* k_EResultFileNotFound */
        return slot->call_id;
    }
    SetFilePointer(h, (LONG)offset, NULL, FILE_BEGIN);
    slot->buf = (uint8_t *)malloc(to_read > 0 ? to_read : 1);
    slot->buf_cap = to_read;
    if (slot->buf && to_read > 0 && ReadFile(h, slot->buf, (DWORD)to_read, &rd, NULL)) {
        slot->read_len = (uint32_t)rd;
        slot->eresult = 1;
    } else if (to_read == 0) {
        slot->read_len = 0;
        slot->eresult = 1;
    } else {
        slot->eresult = 2;
    }
    CloseHandle(h);
    return slot->call_id;
}
MB_EXPORT int mb_rs_FileReadAsyncComplete(void *self, uint64_t call, void *buf, uint32_t to_read) {
    MBAsyncCallSlot *slot = mb_find_async_slot(call);
    uint32_t n;
    (void)self;
    if (!slot || !slot->is_read || slot->eresult != 1 || !buf) return 0;
    n = slot->read_len < to_read ? slot->read_len : to_read;
    if (n > 0 && slot->buf) memcpy(buf, slot->buf, n);
    if (slot->buf) { free(slot->buf); slot->buf = NULL; }
    slot->buf_cap = 0;
    return 1;
}
MB_EXPORT int32_t mb_rs_FileRead(void *self, const char *file, void *data, int32_t size) {
    char path[1024];
    HANDLE h;
    DWORD rd = 0;
    (void)self;
    steam_init_once();
    if (!data || size < 0) return 0;
    if (!save_path_for(file, path, sizeof(path))) return 0;
    h = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    if (!ReadFile(h, data, (DWORD)size, &rd, NULL)) rd = 0;
    CloseHandle(h);
    return (int32_t)rd;
}
MB_EXPORT int mb_rs_FileExists(void *self, const char *file) {
    char path[1024];
    (void)self;
    steam_init_once();
    if (!save_path_for(file, path, sizeof(path))) return 0;
    return GetFileAttributesA(path) != INVALID_FILE_ATTRIBUTES ? 1 : 0;
}
MB_EXPORT int mb_rs_FileDelete(void *self, const char *file) {
    char path[1024];
    (void)self;
    steam_init_once();
    if (!save_path_for(file, path, sizeof(path))) return 0;
    if (DeleteFileA(path)) {
        mb_rs_core_write_remotecache(g_save_root, g_appid);
        return 1;
    }
    return GetLastError() == ERROR_FILE_NOT_FOUND ? 1 : 0;
}
MB_EXPORT int mb_rs_FileForget(void *self, const char *file) { return mb_rs_FileDelete(self, file); }
MB_EXPORT int32_t mb_rs_GetFileSize(void *self, const char *file) {
    char path[1024];
    WIN32_FILE_ATTRIBUTE_DATA fad;
    (void)self;
    steam_init_once();
    if (!save_path_for(file, path, sizeof(path))) return 0;
    if (!GetFileAttributesExA(path, GetFileExInfoStandard, &fad)) return 0;
    return (int32_t)fad.nFileSizeLow;
}
MB_EXPORT int64_t mb_rs_GetFileTimestamp(void *self, const char *file) {
    char path[1024];
    WIN32_FILE_ATTRIBUTE_DATA fad;
    ULARGE_INTEGER t;
    (void)self;
    steam_init_once();
    if (!save_path_for(file, path, sizeof(path))) return 0;
    if (!GetFileAttributesExA(path, GetFileExInfoStandard, &fad)) return 0;
    t.LowPart = fad.ftLastWriteTime.dwLowDateTime;
    t.HighPart = fad.ftLastWriteTime.dwHighDateTime;
    return (int64_t)((t.QuadPart / 10000000ULL) - 11644473600ULL);
}
MB_EXPORT int mb_rs_FilePersisted(void *self, const char *file) { return mb_rs_FileExists(self, file); }
MB_EXPORT int32_t mb_rs_GetFileCount(void *self) {
    MBRsFileMeta *items;
    int count = 0;
    (void)self;
    steam_init_once();
    items = (MBRsFileMeta *)calloc(MB_MAX_RS_FILES, sizeof(MBRsFileMeta));
    if (!items) return 0;
    mb_rs_collect_dir(g_save_root, items, &count, MB_MAX_RS_FILES);
    free(items);
    return (int32_t)count;
}
MB_EXPORT const char *mb_rs_GetFileNameAndSize(void *self, int index, int32_t *size) {
    MBRsFileMeta *items;
    int count = 0;
    (void)self;
    steam_init_once();
    if (size) *size = 0;
    if (index < 0) return "";
    items = (MBRsFileMeta *)calloc(MB_MAX_RS_FILES, sizeof(MBRsFileMeta));
    if (!items) return "";
    mb_rs_collect_dir(g_save_root, items, &count, MB_MAX_RS_FILES);
    if (index < count) {
        copy_out(g_name_buf, sizeof(g_name_buf), items[index].name);
        if (size) *size = (int32_t)items[index].size;
        free(items);
        return g_name_buf;
    }
    free(items);
    return "";
}
MB_EXPORT int mb_rs_GetQuota(void *self, uint64_t *total, uint64_t *avail) {
    (void)self;
    if (total) *total = 1024ULL * 1024ULL * 1024ULL;
    if (avail) *avail = 1024ULL * 1024ULL * 1024ULL;
    return 1;
}
MB_EXPORT int mb_rs_IsCloudEnabledForAccount(void *self) { (void)self; return 1; }
MB_EXPORT int mb_rs_IsCloudEnabledForApp(void *self) { (void)self; return 1; }
MB_EXPORT int mb_rs_SetSyncPlatforms(void *self, const char *file, uint32_t platforms) {
    (void)self; (void)file; (void)platforms;
    return 1;
}
MB_EXPORT int mb_rs_BeginFileWriteBatch(void *self) { (void)self; return 1; }
MB_EXPORT int mb_rs_EndFileWriteBatch(void *self) { (void)self; return 1; }

/* ---------------- ISteamUserStats ---------------- */
MB_EXPORT int mb_stats_RequestCurrentStats(void *self) { (void)self; return 1; }
MB_EXPORT int mb_stats_GetStat(void *self, const char *name, void *data) {
    (void)self; (void)name;
    if (data) memset(data, 0, 4);
    return 1;
}
MB_EXPORT int mb_stats_SetStat(void *self, const char *name) { (void)self; (void)name; return 1; }
MB_EXPORT int mb_stats_GetAchievement(void *self, const char *name, int *achieved) {
    (void)self; (void)name;
    if (achieved) *achieved = 0;
    return 1;
}
MB_EXPORT int mb_stats_GetAchievementAndUnlockTime(void *self, const char *name, int *achieved, uint32_t *unlock) {
    (void)self; (void)name;
    if (achieved) *achieved = 0;
    if (unlock) *unlock = 0;
    return 1;
}
MB_EXPORT int mb_stats_SetAchievement(void *self, const char *name) { (void)self; (void)name; return 1; }
MB_EXPORT int mb_stats_ClearAchievement(void *self, const char *name) { (void)self; (void)name; return 1; }
MB_EXPORT int mb_stats_StoreStats(void *self) { (void)self; return 1; }
MB_EXPORT int mb_stats_GetAchievementIcon(void *self, const char *name) { (void)self; (void)name; return 0; }
MB_EXPORT const char *mb_stats_GetAchievementDisplayAttribute(void *self, const char *name, const char *key) {
    (void)self; (void)name; (void)key;
    return "";
}
MB_EXPORT uint32_t mb_stats_GetNumAchievements(void *self) { (void)self; return 0; }
MB_EXPORT const char *mb_stats_GetAchievementName(void *self, uint32_t index) { (void)self; (void)index; return ""; }
MB_EXPORT int mb_stats_ResetAllStats(void *self, int achievements) { (void)self; (void)achievements; return 1; }
MB_EXPORT int mb_stats_IndicateAchievementProgress(void *self, const char *name, uint32_t cur, uint32_t max) {
    (void)self; (void)name; (void)cur; (void)max;
    return 1;
}

/* ---------------- ISteamUGC (Local Workshop Enumeration) ---------------- */
static void mb_ugc_ensure_loaded(void) {
    steam_init_once();
    if (!g_ugc_loaded) {
        g_ugc_count = mb_ugc_core_load(g_workshop_root, g_workshop_guest_content,
                                       g_appid, g_ugc_items, MB_MAX_UGC_ITEMS);
        g_ugc_loaded = 1;
    }
}
MB_EXPORT uint32_t mb_ugc_GetNumSubscribedItems(void *self) {
    (void)self;
    mb_ugc_ensure_loaded();
    return (uint32_t)g_ugc_count;
}
MB_EXPORT uint32_t mb_ugc_GetSubscribedItems(void *self, uint64_t *ids, uint32_t max_entries) {
    uint32_t n = 0, i;
    (void)self;
    mb_ugc_ensure_loaded();
    if (!ids || max_entries == 0) return 0;
    n = (uint32_t)g_ugc_count < max_entries ? (uint32_t)g_ugc_count : max_entries;
    for (i = 0; i < n; i++) ids[i] = g_ugc_items[i].id;
    return n;
}
MB_EXPORT uint32_t mb_ugc_GetItemState(void *self, uint64_t file_id) {
    (void)self;
    mb_ugc_ensure_loaded();
    return mb_ugc_core_find(g_ugc_items, g_ugc_count, file_id) ? MB_EITEM_STATE_READY : MB_EITEM_STATE_NONE;
}
MB_EXPORT int mb_ugc_GetItemInstallInfo(void *self, uint64_t file_id, uint64_t *size_on_disk,
                                        char *folder, uint32_t folder_cap, uint32_t *time_stamp) {
    const MBWorkshopItemEntry *it;
    (void)self;
    mb_ugc_ensure_loaded();
    it = mb_ugc_core_find(g_ugc_items, g_ugc_count, file_id);
    if (!it) return 0;
    if (size_on_disk) *size_on_disk = it->size_bytes;
    if (folder && folder_cap > 0) copy_out(folder, folder_cap, it->guest_dir);
    if (time_stamp) *time_stamp = it->time_updated;
    return 1;
}
MB_EXPORT int mb_ugc_GetItemDownloadInfo(void *self, uint64_t file_id,
                                         uint64_t *bytes_downloaded, uint64_t *bytes_total) {
    const MBWorkshopItemEntry *it;
    (void)self;
    mb_ugc_ensure_loaded();
    it = mb_ugc_core_find(g_ugc_items, g_ugc_count, file_id);
    if (!it) return 0;
    if (bytes_downloaded) *bytes_downloaded = it->size_bytes;
    if (bytes_total) *bytes_total = it->size_bytes;
    return 1;
}

/* ---------------- ISteamUtils ---------------- */
MB_EXPORT uint32_t mb_utils_GetSecondsSinceAppActive(void *self) { (void)self; return 0; }
MB_EXPORT uint32_t mb_utils_GetSecondsSinceComputerActive(void *self) { (void)self; return 1; }
MB_EXPORT uint32_t mb_utils_GetConnectedUniverse(void *self) { (void)self; return 1; }
MB_EXPORT uint32_t mb_utils_GetServerRealTime(void *self) { (void)self; return (uint32_t)time(NULL); }
MB_EXPORT const char *mb_utils_GetIPCountry(void *self) { (void)self; return "CN"; }
MB_EXPORT const char *mb_utils_GetSteamUILanguage(void *self) { (void)self; steam_init_once(); return g_language; }
MB_EXPORT uint8_t mb_utils_GetCurrentBatteryPower(void *self) { (void)self; return 255; }
MB_EXPORT uint32_t mb_utils_GetAppID(void *self) { (void)self; steam_init_once(); return g_appid; }
MB_EXPORT uint32_t mb_utils_GetIPCCallCount(void *self) { (void)self; return 0; }
MB_EXPORT int mb_utils_IsOverlayEnabled(void *self) { (void)self; return 0; }
MB_EXPORT int mb_utils_BOverlayNeedsPresent(void *self) { (void)self; return 0; }
MB_EXPORT int mb_utils_IsSteamRunningInVR(void *self) { (void)self; return 0; }
MB_EXPORT int mb_utils_IsSteamInBigPictureMode(void *self) { (void)self; return 0; }
MB_EXPORT int mb_utils_IsSteamRunningOnSteamDeck(void *self) { (void)self; return 0; }
MB_EXPORT int mb_utils_IsSteamChinaLauncher(void *self) { (void)self; return 0; }
MB_EXPORT int mb_utils_IsAPICallCompleted(void *self, uint64_t call, uint8_t *failed) {
    MBAsyncCallSlot *slot;
    (void)self;
    if (call != 0 && call == g_enc_ticket_call_id && InterlockedCompareExchange(&g_enc_ticket_api_ready, 1, 1) == 1) {
        if (failed) *failed = 0;
        return 1;
    }
    slot = mb_find_async_slot(call);
    if (slot) {
        if (failed) *failed = (slot->eresult != 1) ? 1 : 0;
        return slot->completed;
    }
    if (failed) *failed = 1;
    return 0;
}
MB_EXPORT uint32_t mb_utils_GetAPICallFailureReason(void *self, uint64_t call) {
    (void)self; (void)call;
    return 0xFFFFFFFFu; /* k_ESteamAPICallFailureNone = -1 */
}
MB_EXPORT int mb_utils_GetAPICallResult(void *self, uint64_t call, void *cb, int cap, int expected, uint8_t *failed) {
    MBAsyncCallSlot *slot;
    (void)self;
    if (call != 0 && call == g_enc_ticket_call_id &&
        InterlockedCompareExchange(&g_enc_ticket_api_ready, 1, 1) == 1 &&
        (expected == 0 || expected == 154) && cb && cap >= (int)sizeof(MBEncryptedAppTicketResponse)) {
        memcpy(cb, &g_enc_ticket_cb_payload, sizeof(MBEncryptedAppTicketResponse));
        if (failed) *failed = 0;
        fprintf(stderr, "[SteamBridge] ISteamUtils::GetAPICallResult call=0x%llx cb=154 eresult=%d\n",
                (unsigned long long)call, (int)g_enc_ticket_cb_payload.m_eResult);
        fflush(stderr);
        return 1;
    }
    slot = mb_find_async_slot(call);
    if (slot && slot->completed) {
        if (failed) *failed = (slot->eresult != 1) ? 1 : 0;
        if (slot->is_read && cb && cap >= 24) {
            uint8_t *out = (uint8_t *)cb;
            memset(out, 0, (size_t)cap);
            memcpy(out + 0, &slot->call_id, 8);
            memcpy(out + 8, &slot->eresult, 4);
            memcpy(out + 12, &slot->offset, 4);
            memcpy(out + 16, &slot->read_len, 4);
            return 1;
        }
        if (!slot->is_read && cb && cap >= 4) {
            memcpy(cb, &slot->eresult, 4);
            return 1;
        }
    }
    if (failed) *failed = 1;
    return 0;
}

/* ---------------- ISteamFriends ---------------- */
MB_EXPORT const char *mb_friends_GetPersonaName(void *self) { (void)self; steam_init_once(); return g_persona; }
MB_EXPORT uint32_t mb_friends_SetPersonaName(void *self, const char *name) {
    (void)self;
    if (name && *name) copy_out(g_persona, sizeof(g_persona), name);
    return 0;
}
MB_EXPORT int mb_friends_GetPersonaState(void *self) { (void)self; return 1; }
MB_EXPORT int mb_friends_GetFriendCount(void *self, int flags) { (void)self; (void)flags; return 0; }
MB_EXPORT uint64_t *mb_friends_GetFriendByIndex(void *self, uint64_t *out, int i, int flags) {
    (void)self; (void)i; (void)flags;
    if (out) *out = g_steamid;
    return out;
}
MB_EXPORT const char *mb_friends_GetFriendPersonaName(void *self, uint64_t id) {
    (void)self; (void)id;
    steam_init_once();
    return g_persona;
}
MB_EXPORT const char *mb_friends_GetPlayerNickname(void *self, uint64_t id) {
    (void)self; (void)id;
    steam_init_once();
    return g_persona;
}
MB_EXPORT int mb_friends_IsUserInSource(void *self, uint64_t id, uint64_t group) {
    (void)self; (void)id; (void)group;
    return 0;
}
MB_EXPORT int mb_friends_SetRichPresence(void *self, const char *key, const char *value) {
    (void)self; (void)key; (void)value;
    return 1;
}
MB_EXPORT int mb_friends_RequestUserInformation(void *self, uint64_t id, int name_only) {
    (void)self; (void)id; (void)name_only;
    return 1;
}

/* ---------------- ISteamClient ---------------- */
MB_EXPORT uint32_t mb_client_CreateSteamPipe(void *self) { (void)self; return 1u; }
MB_EXPORT int mb_client_BReleaseSteamPipe(void *self, uint32_t pipe) { (void)self; (void)pipe; return 1; }
MB_EXPORT uint32_t mb_client_ConnectToGlobalUser(void *self, uint32_t pipe) { (void)self; (void)pipe; return 1u; }
MB_EXPORT uint32_t mb_client_CreateLocalUser(void *self, uint32_t *pipe, int account_type) {
    (void)self; (void)account_type;
    if (pipe) *pipe = 1u;
    return 1u;
}
MB_EXPORT void mb_client_ReleaseUser(void *self, uint32_t pipe, uint32_t user) { (void)self; (void)pipe; (void)user; }
MB_EXPORT void mb_client_SetLocalIPBinding(void *self, uint32_t ip, uint16_t port) { (void)self; (void)ip; (void)port; }
MB_EXPORT void mb_client_RunFrame(void *self) { (void)self; }
MB_EXPORT uint32_t mb_client_GetIPCCallCount(void *self) { (void)self; return 0; }
MB_EXPORT void mb_client_SetWarningMessageHook(void *self, void *fn) { (void)self; (void)fn; }
MB_EXPORT int mb_client_BShutdownIfAllPipesClosed(void *self) { (void)self; return 0; }
MB_EXPORT void mb_client_DestroyAllInterfaces(void *self) { (void)self; }

static void *dispatch_name(const char *name);

MB_EXPORT void *mb_client_GetISteamGenericInterface(void *self, uint32_t user, uint32_t pipe, const char *name) {
    (void)self; (void)user; (void)pipe;
    return dispatch_name(name);
}

/* ISteamInput / ISteamController struct-return helpers (hidden pointer in RDX). */
static void *mb_zero_ret_16(void *self, void *out) { (void)self; if (out) memset(out, 0, 16); return out; }
static void *mb_zero_ret_64(void *self, void *out) { (void)self; if (out) memset(out, 0, 64); return out; }
MB_EXPORT int mb_input_Init(void *self) { (void)self; return 1; }
MB_EXPORT int mb_input_Shutdown(void *self) { (void)self; return 1; }
MB_EXPORT void mb_input_RunFrame(void *self) { (void)self; }
MB_EXPORT int mb_input_GetConnectedControllers(void *self, void *handles) {
    (void)self; (void)handles;
    return 0;
}

/* ---------------- interface objects + vtables ---------------- */
#define MB_IFACE(name) static MBInterface g_iface_##name = { Vtbl_##name }

static void *Vtbl_ISteamUserNew[128];
static MBInterface g_iface_ISteamUserNew = { Vtbl_ISteamUserNew };

MB_IFACE(ISteamClient);
MB_IFACE(ISteamUser);
MB_IFACE(ISteamApps);
MB_IFACE(ISteamRemoteStorage);
MB_IFACE(ISteamUserStats);
MB_IFACE(ISteamUtils);
MB_IFACE(ISteamFriends);
MB_IFACE(ISteamInput);
MB_IFACE(ISteamController);
MB_IFACE(ISteamScreenshots);
MB_IFACE(ISteamNetworking);
MB_IFACE(ISteamHTTP);
MB_IFACE(ISteamUGC);
MB_IFACE(ISteamMusic);
MB_IFACE(ISteamMusicRemote);
MB_IFACE(ISteamHTMLSurface);
MB_IFACE(ISteamInventory);
MB_IFACE(ISteamVideo);
MB_IFACE(ISteamParentalSettings);
MB_IFACE(ISteamParties);
MB_IFACE(ISteamRemotePlay);
MB_IFACE(ISteamAppList);
MB_IFACE(ISteamGameServer);
MB_IFACE(ISteamGameServerStats);
MB_IFACE(ISteamMatchmaking);
MB_IFACE(ISteamMatchmakingServers);
MB_IFACE(ISteamNetworkingMessages);
MB_IFACE(ISteamNetworkingSockets);
MB_IFACE(ISteamNetworkingUtils);
MB_IFACE(ISteamGameCoordinator);

static int str_eq(const char *a, const char *b) { return a && b && strcmp(a, b) == 0; }
static int str_starts(const char *s, const char *p) {
    return s && p && strncmp(s, p, strlen(p)) == 0;
}

static void *dispatch_name(const char *name) {
    if (!name || !*name) return NULL;
    if (str_eq(name, "SteamClient020") || str_eq(name, "SteamClient017") ||
        str_starts(name, "SteamClient") || str_starts(name, "STEAMCLIENT_INTERFACE_VERSION"))
        return &g_iface_ISteamClient;
    if (str_eq(name, "SteamUser023") || str_starts(name, "STEAMUSER_INTERFACE_VERSION023") ||
        str_eq(name, "SteamUser022") || str_starts(name, "STEAMUSER_INTERFACE_VERSION022"))
        return &g_iface_ISteamUserNew;
    if (str_starts(name, "SteamUser") || str_starts(name, "STEAMUSER_INTERFACE_VERSION"))
        return &g_iface_ISteamUser;
    if (str_starts(name, "STEAMAPPS_INTERFACE_VERSION") || str_starts(name, "SteamApps"))
        return &g_iface_ISteamApps;
    if (str_starts(name, "STEAMREMOTESTORAGE_INTERFACE_VERSION") || str_starts(name, "SteamRemoteStorage"))
        return &g_iface_ISteamRemoteStorage;
    if (str_starts(name, "STEAMUSERSTATS_INTERFACE_VERSION") || str_starts(name, "SteamUserStats"))
        return &g_iface_ISteamUserStats;
    if (str_starts(name, "SteamUtils") || str_starts(name, "STEAMUTILS_INTERFACE_VERSION"))
        return &g_iface_ISteamUtils;
    if (str_starts(name, "SteamFriends") || str_starts(name, "STEAMFRIENDS_INTERFACE_VERSION"))
        return &g_iface_ISteamFriends;
    if (str_starts(name, "SteamInput") || str_starts(name, "STEAMINPUT_INTERFACE_VERSION"))
        return &g_iface_ISteamInput;
    if (str_starts(name, "SteamController") || str_starts(name, "STEAMCONTROLLER_INTERFACE_VERSION"))
        return &g_iface_ISteamController;
    if (str_starts(name, "STEAMSCREENSHOTS_INTERFACE_VERSION") || str_starts(name, "SteamScreenshots"))
        return &g_iface_ISteamScreenshots;
    if (str_starts(name, "SteamNetworkingMessages")) return &g_iface_ISteamNetworkingMessages;
    if (str_starts(name, "SteamNetworkingSockets")) return &g_iface_ISteamNetworkingSockets;
    if (str_starts(name, "SteamNetworkingUtils")) return &g_iface_ISteamNetworkingUtils;
    if (str_starts(name, "SteamNetworking")) return &g_iface_ISteamNetworking;
    if (str_starts(name, "STEAMHTTP_INTERFACE_VERSION") || str_starts(name, "SteamHTTP"))
        return &g_iface_ISteamHTTP;
    if (str_starts(name, "STEAMUGC_INTERFACE_VERSION") || str_starts(name, "SteamUGC"))
        return &g_iface_ISteamUGC;
    if (str_starts(name, "SteamMusicRemote")) return &g_iface_ISteamMusicRemote;
    if (str_starts(name, "SteamMusic")) return &g_iface_ISteamMusic;
    if (str_starts(name, "SteamHTMLSurface")) return &g_iface_ISteamHTMLSurface;
    if (str_starts(name, "SteamInventory")) return &g_iface_ISteamInventory;
    if (str_starts(name, "SteamVideo")) return &g_iface_ISteamVideo;
    if (str_starts(name, "SteamParentalSettings")) return &g_iface_ISteamParentalSettings;
    if (str_starts(name, "SteamParties")) return &g_iface_ISteamParties;
    if (str_starts(name, "SteamRemotePlay")) return &g_iface_ISteamRemotePlay;
    if (str_starts(name, "SteamAppList")) return &g_iface_ISteamAppList;
    if (str_starts(name, "SteamGameServerStats")) return &g_iface_ISteamGameServerStats;
    if (str_starts(name, "SteamGameServer")) return &g_iface_ISteamGameServer;
    if (str_starts(name, "SteamMatchMakingServers")) return &g_iface_ISteamMatchmakingServers;
    if (str_starts(name, "SteamMatchMaking")) return &g_iface_ISteamMatchmaking;
    if (str_starts(name, "SteamGameCoordinator")) return &g_iface_ISteamGameCoordinator;
    return NULL;
}

int mb_user_GetGameBadgeLevel(void *self, int series, int foil);
int mb_zero_bool(void *self);

static void init_vtables_once(void) {
    steam_init_once();
    /* ISteamUser */
    Vtbl_ISteamUser[IDX_ISteamUser_GetHSteamUser] = (void *)mb_user_GetHSteamUser;
    Vtbl_ISteamUser[IDX_ISteamUser_BLoggedOn] = (void *)mb_user_BLoggedOn;
    Vtbl_ISteamUser[IDX_ISteamUser_GetSteamID] = (void *)mb_user_GetSteamID;
    Vtbl_ISteamUser[IDX_ISteamUser_GetAuthSessionTicket] = (void *)mb_user_GetAuthSessionTicket;
    Vtbl_ISteamUser[IDX_ISteamUser_BeginAuthSession] = (void *)mb_user_BeginAuthSession;
    Vtbl_ISteamUser[IDX_ISteamUser_UserHasLicenseForApp] = (void *)mb_user_UserHasLicenseForApp;
    Vtbl_ISteamUser[IDX_ISteamUser_GetGameBadgeLevel] = (void *)mb_user_GetGameBadgeLevel;
    Vtbl_ISteamUser[IDX_ISteamUser_BIsBehindNAT] = (void *)mb_zero_bool;
    Vtbl_ISteamUser[IDX_ISteamUser_RequestEncryptedAppTicket] = (void *)mb_user_RequestEncryptedAppTicket;
    Vtbl_ISteamUser[IDX_ISteamUser_GetEncryptedAppTicket] = (void *)mb_user_GetEncryptedAppTicket;
    /* ISteamApps */
    Vtbl_ISteamApps[IDX_ISteamApps_BIsSubscribed] = (void *)mb_apps_BIsSubscribed;
    Vtbl_ISteamApps[IDX_ISteamApps_GetCurrentGameLanguage] = (void *)mb_apps_GetCurrentGameLanguage;
    Vtbl_ISteamApps[IDX_ISteamApps_GetAvailableGameLanguages] = (void *)mb_apps_GetAvailableGameLanguages;
    Vtbl_ISteamApps[IDX_ISteamApps_BIsSubscribedApp] = (void *)mb_apps_BIsSubscribedApp;
    Vtbl_ISteamApps[IDX_ISteamApps_BIsDlcInstalled] = (void *)mb_apps_BIsDlcInstalled;
    Vtbl_ISteamApps[IDX_ISteamApps_GetDLCCount] = (void *)mb_apps_GetDLCCount;
    Vtbl_ISteamApps[IDX_ISteamApps_BGetDLCDataByIndex] = (void *)mb_apps_BGetDLCDataByIndex;
    Vtbl_ISteamApps[IDX_ISteamApps_GetCurrentBetaName] = (void *)mb_apps_GetCurrentBetaName;
    Vtbl_ISteamApps[IDX_ISteamApps_MarkContentCorrupt] = (void *)mb_apps_MarkContentCorrupt;
    Vtbl_ISteamApps[IDX_ISteamApps_GetInstalledDepots] = (void *)mb_apps_GetInstalledDepots;
    Vtbl_ISteamApps[IDX_ISteamApps_GetAppInstallDir] = (void *)mb_apps_GetAppInstallDir;
    Vtbl_ISteamApps[IDX_ISteamApps_BIsAppInstalled] = (void *)mb_apps_BIsAppInstalled;
    Vtbl_ISteamApps[IDX_ISteamApps_GetAppOwner] = (void *)mb_apps_GetAppOwner;
    Vtbl_ISteamApps[IDX_ISteamApps_GetLaunchQueryParam] = (void *)mb_apps_GetLaunchQueryParam;
    Vtbl_ISteamApps[IDX_ISteamApps_GetAppBuildId] = (void *)mb_apps_GetAppBuildId;
    Vtbl_ISteamApps[IDX_ISteamApps_GetLaunchCommandLine] = (void *)mb_apps_GetLaunchCommandLine;
    Vtbl_ISteamApps[IDX_ISteamApps_BIsTimedTrial] = (void *)mb_apps_BIsTimedTrial;
    /* ISteamRemoteStorage */
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileWrite] = (void *)mb_rs_FileWrite;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileRead] = (void *)mb_rs_FileRead;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileWriteAsync] = (void *)mb_rs_FileWriteAsync;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileReadAsync] = (void *)mb_rs_FileReadAsync;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileReadAsyncComplete] = (void *)mb_rs_FileReadAsyncComplete;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileForget] = (void *)mb_rs_FileForget;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileDelete] = (void *)mb_rs_FileDelete;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FileExists] = (void *)mb_rs_FileExists;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_FilePersisted] = (void *)mb_rs_FilePersisted;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_GetFileSize] = (void *)mb_rs_GetFileSize;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_GetFileTimestamp] = (void *)mb_rs_GetFileTimestamp;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_SetSyncPlatforms] = (void *)mb_rs_SetSyncPlatforms;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_GetFileCount] = (void *)mb_rs_GetFileCount;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_GetFileNameAndSize] = (void *)mb_rs_GetFileNameAndSize;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_GetQuota] = (void *)mb_rs_GetQuota;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_IsCloudEnabledForAccount] = (void *)mb_rs_IsCloudEnabledForAccount;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_IsCloudEnabledForApp] = (void *)mb_rs_IsCloudEnabledForApp;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_BeginFileWriteBatch] = (void *)mb_rs_BeginFileWriteBatch;
    Vtbl_ISteamRemoteStorage[IDX_ISteamRemoteStorage_EndFileWriteBatch] = (void *)mb_rs_EndFileWriteBatch;
    /* ISteamUGC */
    Vtbl_ISteamUGC[IDX_ISteamUGC_GetNumSubscribedItems] = (void *)mb_ugc_GetNumSubscribedItems;
    Vtbl_ISteamUGC[IDX_ISteamUGC_GetSubscribedItems] = (void *)mb_ugc_GetSubscribedItems;
    Vtbl_ISteamUGC[IDX_ISteamUGC_GetItemState] = (void *)mb_ugc_GetItemState;
    Vtbl_ISteamUGC[IDX_ISteamUGC_GetItemInstallInfo] = (void *)mb_ugc_GetItemInstallInfo;
    Vtbl_ISteamUGC[IDX_ISteamUGC_GetItemDownloadInfo] = (void *)mb_ugc_GetItemDownloadInfo;
    /* ISteamUserStats */
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_RequestCurrentStats] = (void *)mb_stats_RequestCurrentStats;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_GetStat] = (void *)mb_stats_GetStat;
    Vtbl_ISteamUserStats[2] = (void *)mb_stats_GetStat; /* float overload */
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_SetStat] = (void *)mb_stats_SetStat;
    Vtbl_ISteamUserStats[4] = (void *)mb_stats_SetStat; /* float overload */
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_UpdateAvgRateStat] = (void *)mb_stats_SetStat;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_GetAchievement] = (void *)mb_stats_GetAchievement;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_SetAchievement] = (void *)mb_stats_SetAchievement;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_ClearAchievement] = (void *)mb_stats_ClearAchievement;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_GetAchievementAndUnlockTime] = (void *)mb_stats_GetAchievementAndUnlockTime;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_StoreStats] = (void *)mb_stats_StoreStats;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_GetAchievementIcon] = (void *)mb_stats_GetAchievementIcon;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_GetAchievementDisplayAttribute] = (void *)mb_stats_GetAchievementDisplayAttribute;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_IndicateAchievementProgress] = (void *)mb_stats_IndicateAchievementProgress;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_GetNumAchievements] = (void *)mb_stats_GetNumAchievements;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_GetAchievementName] = (void *)mb_stats_GetAchievementName;
    Vtbl_ISteamUserStats[IDX_ISteamUserStats_ResetAllStats] = (void *)mb_stats_ResetAllStats;
    /* ISteamUtils */
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetSecondsSinceAppActive] = (void *)mb_utils_GetSecondsSinceAppActive;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetSecondsSinceComputerActive] = (void *)mb_utils_GetSecondsSinceComputerActive;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetConnectedUniverse] = (void *)mb_utils_GetConnectedUniverse;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetServerRealTime] = (void *)mb_utils_GetServerRealTime;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetIPCountry] = (void *)mb_utils_GetIPCountry;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetCurrentBatteryPower] = (void *)mb_utils_GetCurrentBatteryPower;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetAppID] = (void *)mb_utils_GetAppID;
    Vtbl_ISteamUtils[IDX_ISteamUtils_IsAPICallCompleted] = (void *)mb_utils_IsAPICallCompleted;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetAPICallFailureReason] = (void *)mb_utils_GetAPICallFailureReason;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetAPICallResult] = (void *)mb_utils_GetAPICallResult;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetIPCCallCount] = (void *)mb_utils_GetIPCCallCount;
    Vtbl_ISteamUtils[IDX_ISteamUtils_IsOverlayEnabled] = (void *)mb_utils_IsOverlayEnabled;
    Vtbl_ISteamUtils[IDX_ISteamUtils_BOverlayNeedsPresent] = (void *)mb_utils_BOverlayNeedsPresent;
    Vtbl_ISteamUtils[IDX_ISteamUtils_GetSteamUILanguage] = (void *)mb_utils_GetSteamUILanguage;
    Vtbl_ISteamUtils[IDX_ISteamUtils_IsSteamRunningInVR] = (void *)mb_utils_IsSteamRunningInVR;
    Vtbl_ISteamUtils[IDX_ISteamUtils_IsSteamInBigPictureMode] = (void *)mb_utils_IsSteamInBigPictureMode;
    Vtbl_ISteamUtils[IDX_ISteamUtils_IsSteamChinaLauncher] = (void *)mb_utils_IsSteamChinaLauncher;
    Vtbl_ISteamUtils[IDX_ISteamUtils_IsSteamRunningOnSteamDeck] = (void *)mb_utils_IsSteamRunningOnSteamDeck;
    /* ISteamFriends */
    Vtbl_ISteamFriends[IDX_ISteamFriends_GetPersonaName] = (void *)mb_friends_GetPersonaName;
    Vtbl_ISteamFriends[IDX_ISteamFriends_SetPersonaName] = (void *)mb_friends_SetPersonaName;
    Vtbl_ISteamFriends[IDX_ISteamFriends_GetPersonaState] = (void *)mb_friends_GetPersonaState;
    Vtbl_ISteamFriends[IDX_ISteamFriends_GetFriendCount] = (void *)mb_friends_GetFriendCount;
    Vtbl_ISteamFriends[IDX_ISteamFriends_GetFriendByIndex] = (void *)mb_friends_GetFriendByIndex;
    Vtbl_ISteamFriends[IDX_ISteamFriends_GetFriendPersonaName] = (void *)mb_friends_GetFriendPersonaName;
    Vtbl_ISteamFriends[IDX_ISteamFriends_GetPlayerNickname] = (void *)mb_friends_GetPlayerNickname;
    Vtbl_ISteamFriends[IDX_ISteamFriends_IsUserInSource] = (void *)mb_friends_IsUserInSource;
    Vtbl_ISteamFriends[IDX_ISteamFriends_SetRichPresence] = (void *)mb_friends_SetRichPresence;
    Vtbl_ISteamFriends[IDX_ISteamFriends_RequestUserInformation] = (void *)mb_friends_RequestUserInformation;
    /* ISteamInput / ISteamController */
    Vtbl_ISteamInput[IDX_ISteamInput_Init] = (void *)mb_input_Init;
    Vtbl_ISteamInput[IDX_ISteamInput_Shutdown] = (void *)mb_input_Shutdown;
    Vtbl_ISteamInput[IDX_ISteamInput_RunFrame] = (void *)mb_input_RunFrame;
    Vtbl_ISteamInput[IDX_ISteamInput_GetConnectedControllers] = (void *)mb_input_GetConnectedControllers;
    Vtbl_ISteamInput[IDX_ISteamInput_GetAnalogActionData] = (void *)mb_zero_ret_16;
    Vtbl_ISteamInput[IDX_ISteamInput_GetMotionData] = (void *)mb_zero_ret_64;
    Vtbl_ISteamController[IDX_ISteamController_Init] = (void *)mb_input_Init;
    Vtbl_ISteamController[IDX_ISteamController_Shutdown] = (void *)mb_input_Shutdown;
    Vtbl_ISteamController[IDX_ISteamController_RunFrame] = (void *)mb_input_RunFrame;
    Vtbl_ISteamController[IDX_ISteamController_GetConnectedControllers] = (void *)mb_input_GetConnectedControllers;
    Vtbl_ISteamController[IDX_ISteamController_GetAnalogActionData] = (void *)mb_zero_ret_16;
    Vtbl_ISteamController[IDX_ISteamController_GetMotionData] = (void *)mb_zero_ret_16;
    /* ISteamClient */
    Vtbl_ISteamClient[IDX_ISteamClient_CreateSteamPipe] = (void *)mb_client_CreateSteamPipe;
    Vtbl_ISteamClient[IDX_ISteamClient_BReleaseSteamPipe] = (void *)mb_client_BReleaseSteamPipe;
    Vtbl_ISteamClient[IDX_ISteamClient_ConnectToGlobalUser] = (void *)mb_client_ConnectToGlobalUser;
    Vtbl_ISteamClient[IDX_ISteamClient_CreateLocalUser] = (void *)mb_client_CreateLocalUser;
    Vtbl_ISteamClient[IDX_ISteamClient_ReleaseUser] = (void *)mb_client_ReleaseUser;
    Vtbl_ISteamClient[IDX_ISteamClient_SetLocalIPBinding] = (void *)mb_client_SetLocalIPBinding;
    Vtbl_ISteamClient[IDX_ISteamClient_GetISteamGenericInterface] = (void *)mb_client_GetISteamGenericInterface;
    Vtbl_ISteamClient[IDX_ISteamClient_RunFrame] = (void *)mb_client_RunFrame;
    Vtbl_ISteamClient[IDX_ISteamClient_GetIPCCallCount] = (void *)mb_client_GetIPCCallCount;
    Vtbl_ISteamClient[IDX_ISteamClient_SetWarningMessageHook] = (void *)mb_client_SetWarningMessageHook;
    Vtbl_ISteamClient[IDX_ISteamClient_BShutdownIfAllPipesClosed] = (void *)mb_client_BShutdownIfAllPipesClosed;
    Vtbl_ISteamClient[IDX_ISteamClient_DestroyAllInterfaces] = (void *)mb_client_DestroyAllInterfaces;
}

/* Interface getters for ISteamClient: all return non-null safe interface objects. */
#define MB_GETTER(fn, idx, iface) \
    MB_EXPORT void *fn(void *self, uint32_t user, uint32_t pipe) { (void)self; (void)user; (void)pipe; return &g_iface_##iface; }
MB_GETTER(mb_client_GetISteamUser, IDX_ISteamClient_GetISteamUser, ISteamUser)
MB_GETTER(mb_client_GetISteamGameServer, IDX_ISteamClient_GetISteamGameServer, ISteamGameServer)
MB_GETTER(mb_client_GetISteamFriends, IDX_ISteamClient_GetISteamFriends, ISteamFriends)
MB_GETTER(mb_client_GetISteamUtils, IDX_ISteamClient_GetISteamUtils, ISteamUtils)
MB_GETTER(mb_client_GetISteamMatchmaking, IDX_ISteamClient_GetISteamMatchmaking, ISteamMatchmaking)
MB_GETTER(mb_client_GetISteamMatchmakingServers, IDX_ISteamClient_GetISteamMatchmakingServers, ISteamMatchmakingServers)
MB_GETTER(mb_client_GetISteamUserStats, IDX_ISteamClient_GetISteamUserStats, ISteamUserStats)
MB_GETTER(mb_client_GetISteamGameServerStats, IDX_ISteamClient_GetISteamGameServerStats, ISteamGameServerStats)
MB_GETTER(mb_client_GetISteamApps, IDX_ISteamClient_GetISteamApps, ISteamApps)
MB_GETTER(mb_client_GetISteamNetworking, IDX_ISteamClient_GetISteamNetworking, ISteamNetworking)
MB_GETTER(mb_client_GetISteamRemoteStorage, IDX_ISteamClient_GetISteamRemoteStorage, ISteamRemoteStorage)
MB_GETTER(mb_client_GetISteamScreenshots, IDX_ISteamClient_GetISteamScreenshots, ISteamScreenshots)
/* ISteamGameSearch is not in the generated 1.53a header set; CSteamAPIContext.Init()
 * still requires a non-null pointer. Return a safe embedded interface. */
MB_EXPORT void *mb_client_GetISteamGameSearch(void *self, uint32_t user, uint32_t pipe) {
    (void)self; (void)user; (void)pipe;
    return &g_iface_ISteamGameServer;
}
MB_GETTER(mb_client_GetISteamHTTP, IDX_ISteamClient_GetISteamHTTP, ISteamHTTP)
MB_GETTER(mb_client_GetISteamController, IDX_ISteamClient_GetISteamController, ISteamController)
MB_GETTER(mb_client_GetISteamUGC, IDX_ISteamClient_GetISteamUGC, ISteamUGC)
MB_GETTER(mb_client_GetISteamAppList, IDX_ISteamClient_GetISteamAppList, ISteamAppList)
MB_GETTER(mb_client_GetISteamMusic, IDX_ISteamClient_GetISteamMusic, ISteamMusic)
MB_GETTER(mb_client_GetISteamMusicRemote, IDX_ISteamClient_GetISteamMusicRemote, ISteamMusicRemote)
MB_GETTER(mb_client_GetISteamHTMLSurface, IDX_ISteamClient_GetISteamHTMLSurface, ISteamHTMLSurface)
MB_GETTER(mb_client_GetISteamInventory, IDX_ISteamClient_GetISteamInventory, ISteamInventory)
MB_GETTER(mb_client_GetISteamVideo, IDX_ISteamClient_GetISteamVideo, ISteamVideo)
MB_GETTER(mb_client_GetISteamParentalSettings, IDX_ISteamClient_GetISteamParentalSettings, ISteamParentalSettings)
MB_GETTER(mb_client_GetISteamInput, IDX_ISteamClient_GetISteamInput, ISteamInput)
MB_GETTER(mb_client_GetISteamParties, IDX_ISteamClient_GetISteamParties, ISteamParties)
MB_GETTER(mb_client_GetISteamRemotePlay, IDX_ISteamClient_GetISteamRemotePlay, ISteamRemotePlay)

static LONG g_apply_state = 0;
static void apply_overrides(void) {
    if (InterlockedCompareExchange(&g_apply_state, 1, 0) == 0) {
        init_vtables_once();
        {
            int i;
            memcpy(Vtbl_ISteamUserNew, Vtbl_ISteamUser, sizeof(Vtbl_ISteamUserNew));
            for (i = 31; i >= 14; i--) Vtbl_ISteamUserNew[i + 1] = Vtbl_ISteamUser[i];
            Vtbl_ISteamUserNew[14] = (void *)mb_user_GetAuthTicketForWebApi;
            for (i = 33; i < 128; i++) Vtbl_ISteamUserNew[i] = (void *)vtstub_generic;
        }
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamUser] = (void *)mb_client_GetISteamUser;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamGameServer] = (void *)mb_client_GetISteamGameServer;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamFriends] = (void *)mb_client_GetISteamFriends;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamUtils] = (void *)mb_client_GetISteamUtils;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamMatchmaking] = (void *)mb_client_GetISteamMatchmaking;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamMatchmakingServers] = (void *)mb_client_GetISteamMatchmakingServers;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamUserStats] = (void *)mb_client_GetISteamUserStats;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamGameServerStats] = (void *)mb_client_GetISteamGameServerStats;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamApps] = (void *)mb_client_GetISteamApps;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamNetworking] = (void *)mb_client_GetISteamNetworking;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamRemoteStorage] = (void *)mb_client_GetISteamRemoteStorage;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamScreenshots] = (void *)mb_client_GetISteamScreenshots;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamGameSearch] = (void *)mb_client_GetISteamGameSearch;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamHTTP] = (void *)mb_client_GetISteamHTTP;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamController] = (void *)mb_client_GetISteamController;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamUGC] = (void *)mb_client_GetISteamUGC;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamAppList] = (void *)mb_client_GetISteamAppList;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamMusic] = (void *)mb_client_GetISteamMusic;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamMusicRemote] = (void *)mb_client_GetISteamMusicRemote;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamHTMLSurface] = (void *)mb_client_GetISteamHTMLSurface;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamInventory] = (void *)mb_client_GetISteamInventory;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamVideo] = (void *)mb_client_GetISteamVideo;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamParentalSettings] = (void *)mb_client_GetISteamParentalSettings;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamInput] = (void *)mb_client_GetISteamInput;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamParties] = (void *)mb_client_GetISteamParties;
        Vtbl_ISteamClient[IDX_ISteamClient_GetISteamRemotePlay] = (void *)mb_client_GetISteamRemotePlay;
        InterlockedExchange(&g_apply_state, 2);
    } else {
        while (InterlockedCompareExchange(&g_apply_state, 2, 2) != 2) Sleep(1);
    }
}

/* Default stubs referenced above by name; declared after the generated tables. */
int mb_user_GetGameBadgeLevel(void *self, int series, int foil) { (void)self; (void)series; (void)foil; return 0; }
int mb_zero_bool(void *self) { (void)self; return 0; }

MB_EXPORT void *CreateInterface(const char *name, int *ret) {
    void *p;
    apply_overrides();
    if (ret) *ret = 1;
    if (!name) return NULL;
    p = dispatch_name(name);
    if (p && ret) *ret = 0;
    if (!p) {
        /* Unknown version requested by a newer wrapper: keep SteamAPI_Init alive
           with a universal stub object rather than returning NULL. */
        static void *universal_vtbl[96];
        static MBInterface universal;
        static volatile LONG universal_init = 0;
        if (InterlockedCompareExchange(&universal_init, 1, 0) == 0) {
            int i;
            for (i = 0; i < 96; i++) universal_vtbl[i] = (void *)mb_zero_bool;
            universal.vtbl = universal_vtbl;
            InterlockedExchange(&universal_init, 2);
        }
        p = &universal;
        if (ret) *ret = 0;
    }
    return p;
}

MB_EXPORT void *SteamInternal_CreateInterface(const char *name) { return CreateInterface(name, NULL); }
MB_EXPORT void *SteamInternal_FindOrCreateUserInterface(uint32_t user, const char *name) {
    (void)user;
    return CreateInterface(name, NULL);
}
MB_EXPORT void *SteamInternal_FindOrCreateGameServerInterface(uint32_t user, const char *name) {
    (void)user;
    return CreateInterface(name, NULL);
}

/* Flat API exports the Valve wrapper resolves from steamclient64.dll. */
MB_EXPORT int Steam_BConnected(uint32_t user, uint32_t pipe) { (void)user; (void)pipe; steam_init_once(); return 1; }
MB_EXPORT int Steam_BLoggedOn(uint32_t user, uint32_t pipe) { (void)user; (void)pipe; steam_init_once(); return 1; }
MB_EXPORT uint32_t Steam_GetHSteamPipe(void) { return 1u; }
MB_EXPORT uint32_t Steam_GetHSteamUser(void) { return 1u; }
MB_EXPORT uint32_t Steam_ConnectToGlobalUser(uint32_t pipe) { (void)pipe; return 1u; }
MB_EXPORT void Steam_ReleaseUser(uint32_t pipe, uint32_t user) { (void)pipe; (void)user; }
MB_EXPORT void Steam_ReleaseSteamPipe(uint32_t pipe) { (void)pipe; }
MB_EXPORT int Steam_BGetCallback(uint32_t pipe, void *callback_msg) {
    (void)pipe;
    if (callback_msg && InterlockedCompareExchange(&g_enc_ticket_cb_pending, 0, 1) == 1) {
        MBCallbackMsg *m = (MBCallbackMsg *)callback_msg;
        m->m_hSteamUser = 1;
        m->m_iCallback = 703; /* SteamAPICallCompleted_t */
        m->m_pubParam = (uint8_t *)&g_enc_ticket_apicall_completed;
        m->m_cubParam = (int32_t)sizeof(g_enc_ticket_apicall_completed);
        fprintf(stderr, "[SteamBridge] Steam_BGetCallback -> 703 call=0x%llx inner=154 cub=%u\n",
                (unsigned long long)g_enc_ticket_apicall_completed.m_hAsyncCall,
                (unsigned)g_enc_ticket_apicall_completed.m_cubParam);
        fflush(stderr);
        return 1;
    }
    return 0;
}
MB_EXPORT void Steam_FreeLastCallback(uint32_t pipe) { (void)pipe; }
MB_EXPORT int Steam_GetAPICallResult(uint32_t pipe, uint64_t call, void *cb, int cap, int expected, uint8_t *failed) {
    (void)pipe;
    if (call != 0 && call == g_enc_ticket_call_id &&
        InterlockedCompareExchange(&g_enc_ticket_api_ready, 1, 1) == 1 &&
        (expected == 0 || expected == 154) && cb && cap >= (int)sizeof(MBEncryptedAppTicketResponse)) {
        memcpy(cb, &g_enc_ticket_cb_payload, sizeof(MBEncryptedAppTicketResponse));
        if (failed) *failed = 0;
        fprintf(stderr, "[SteamBridge] Steam_GetAPICallResult -> 1 call=0x%llx expected=%d eresult=%d\n",
                (unsigned long long)call, expected, (int)g_enc_ticket_cb_payload.m_eResult);
        fflush(stderr);
        return 1;
    }
    if (failed) *failed = 0;
    return 0;
}
MB_EXPORT void Steam_ReleaseThreadLocalMemory(int all) { (void)all; }

DWORD WINAPI DllMain(HINSTANCE inst, DWORD reason, LPVOID reserved) {
    (void)inst; (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        steam_init_once();
        apply_overrides();
    }
    return TRUE;
}
