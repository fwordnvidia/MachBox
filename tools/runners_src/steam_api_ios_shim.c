// SPDX-License-Identifier: MIT
// MachBox Zero-JIT iOS ARM64 Steamworks C ABI + luasteam Shim (libMachBoxSteamShim.dylib)
// No link-time dependency on LuaJIT or C++ stdlib; Lua 5.1 C API is resolved at runtime.

#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <dirent.h>

#if defined(__GNUC__)
#define MB_EXPORT __attribute__((visibility("default")))
#else
#define MB_EXPORT
#endif

/* ---- Static singleton opaque interface objects ---- */
static uint8_t g_iface_apps = 1;
static uint8_t g_iface_user = 2;
static uint8_t g_iface_user_stats = 3;
static uint8_t g_iface_remote_storage = 4;
static uint8_t g_iface_friends = 5;
static uint8_t g_iface_utils = 6;
static uint8_t g_iface_generic = 7;

static bool g_steam_initialized = false;
static uintptr_t g_context_counter = 1;
static time_t g_start_time = 0;

/* Simple in-memory achievement & stat store for session consistency */
#define MB_MAX_ACHIEVEMENTS 512
#define MB_MAX_STATS 512
static char g_ach_names[MB_MAX_ACHIEVEMENTS][128];
static int g_ach_count = 0;

typedef struct {
    char name[128];
    int32_t ival;
    float fval;
    bool is_float;
} MbStatEntry;

static MbStatEntry g_stats[MB_MAX_STATS];
static int g_stat_count = 0;

/* ---- Helpers ---- */
static uint64_t mb_get_steam_id(void) {
    const char *env = getenv("MACHBOX_STEAM_ID");
    if (env && env[0]) {
        char *end = NULL;
        unsigned long long v = strtoull(env, &end, 10);
        if (end && end != env && v != 0) {
            return (uint64_t)v;
        }
    }
    return 76561198000000001ULL;
}

static uint32_t mb_get_app_id(void) {
    const char *env = getenv("MACHBOX_STEAM_APP_ID");
    if (env && env[0]) {
        char *end = NULL;
        unsigned long v = strtoul(env, &end, 10);
        if (end && end != env) {
            return (uint32_t)v;
        }
    }
    return 0u;
}

static const char *mb_get_save_dir(void) {
    const char *d = getenv("MACHBOX_STEAM_SAVE_DIR");
    if (d && d[0]) return d;
    d = getenv("MACHBOX_SAVE_DIR");
    if (d && d[0]) return d;
    return NULL;
}

static int mb_mkdir_p(const char *path) {
    if (!path || !path[0]) return -1;
    char tmp[PATH_MAX];
    size_t len = strnlen(path, sizeof(tmp));
    if (len == 0 || len >= sizeof(tmp)) return -1;
    memcpy(tmp, path, len + 1);
    if (len > 1 && tmp[len - 1] == '/') tmp[len - 1] = '\0';
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
    return 0;
}

static bool mb_is_safe_rel_path(const char *rel) {
    if (!rel || !rel[0]) return false;
    if (rel[0] == '/' || rel[0] == '\\') return false;
    const char *p = rel;
    while (*p) {
        if (*p == ':') return false;
        const char *seg_start = p;
        while (*p && *p != '/' && *p != '\\') p++;
        size_t seg_len = (size_t)(p - seg_start);
        if (seg_len == 2 && seg_start[0] == '.' && seg_start[1] == '.') {
            return false;
        }
        if (*p) p++;
    }
    return true;
}

static bool mb_resolve_remote_path(const char *pchFile, char *outPath, size_t outCap) {
    if (!outPath || outCap == 0 || !mb_is_safe_rel_path(pchFile)) return false;
    const char *base = mb_get_save_dir();
    if (!base || !base[0]) return false;

    char norm[PATH_MAX];
    size_t j = 0;
    for (size_t i = 0; pchFile[i] && j + 1 < sizeof(norm); i++) {
        norm[j++] = (pchFile[i] == '\\') ? '/' : pchFile[i];
    }
    norm[j] = '\0';

    int n = snprintf(outPath, outCap, "%s/steam_remote/%s", base, norm);
    return (n > 0 && (size_t)n < outCap);
}

static bool mb_ensure_parent_dir(const char *filepath) {
    char dir[PATH_MAX];
    size_t len = strnlen(filepath, sizeof(dir));
    if (len == 0 || len >= sizeof(dir)) return false;
    memcpy(dir, filepath, len + 1);
    char *slash = strrchr(dir, '/');
    if (!slash || slash == dir) return true;
    *slash = '\0';
    return mb_mkdir_p(dir) == 0;
}

static int mb_find_ach(const char *name) {
    if (!name || !name[0]) return -1;
    for (int i = 0; i < g_ach_count; i++) {
        if (strcmp(g_ach_names[i], name) == 0) return i;
    }
    return -1;
}

static int mb_find_or_add_stat(const char *name, bool create) {
    if (!name || !name[0]) return -1;
    for (int i = 0; i < g_stat_count; i++) {
        if (strcmp(g_stats[i].name, name) == 0) return i;
    }
    if (create && g_stat_count < MB_MAX_STATS) {
        int idx = g_stat_count++;
        strncpy(g_stats[idx].name, name, sizeof(g_stats[idx].name) - 1);
        g_stats[idx].name[sizeof(g_stats[idx].name) - 1] = '\0';
        g_stats[idx].ival = 0;
        g_stats[idx].fval = 0.0f;
        g_stats[idx].is_float = false;
        return idx;
    }
    return -1;
}

/* ---- Core SteamAPI C ABI ---- */
MB_EXPORT bool SteamAPI_Init(void) {
    if (!g_steam_initialized) {
        g_steam_initialized = true;
        g_start_time = time(NULL);
        g_context_counter++;
    }
    return true;
}

MB_EXPORT int SteamAPI_InitFlat(char *pOutErrMsg) {
    if (pOutErrMsg) pOutErrMsg[0] = '\0';
    SteamAPI_Init();
    return 0; /* k_ESteamAPIInitResult_OK */
}

MB_EXPORT bool SteamAPI_InitSafe(void) {
    return SteamAPI_Init();
}

MB_EXPORT void SteamAPI_Shutdown(void) {
    g_steam_initialized = false;
}

MB_EXPORT bool SteamAPI_RestartAppIfNecessary(uint32_t unOwnAppID) {
    (void)unOwnAppID;
    return false;
}

MB_EXPORT void SteamAPI_RunCallbacks(void) {
    /* Zero-overhead no-op on sideloaded iOS shim */
}

MB_EXPORT bool SteamAPI_IsSteamRunning(void) {
    return true;
}

MB_EXPORT int32_t SteamAPI_GetHSteamUser(void) {
    return 1;
}

MB_EXPORT int32_t SteamAPI_GetHSteamPipe(void) {
    return 1;
}

MB_EXPORT void SteamAPI_ReleaseCurrentThreadMemory(void) {
}

MB_EXPORT void SteamAPI_RegisterCallback(void *pCallback, int iCallback) {
    (void)pCallback;
    (void)iCallback;
}

MB_EXPORT void SteamAPI_UnregisterCallback(void *pCallback) {
    (void)pCallback;
}

MB_EXPORT void SteamAPI_RegisterCallResult(void *pCallback, uint64_t hAPICall) {
    (void)pCallback;
    (void)hAPICall;
}

MB_EXPORT void SteamAPI_UnregisterCallResult(void *pCallback, uint64_t hAPICall) {
    (void)pCallback;
    (void)hAPICall;
}

typedef struct {
    void (*pFn)(void *pCtx);
    uintptr_t counter;
    void *ptr;
} MbSteamContextInitData;

MB_EXPORT void *SteamInternal_ContextInit(void *pContextInitData) {
    if (!pContextInitData) return NULL;
    MbSteamContextInitData *d = (MbSteamContextInitData *)pContextInitData;
    if (d->counter != g_context_counter) {
        d->counter = g_context_counter;
        if (d->pFn) d->pFn(&d->ptr);
    }
    return d->ptr ? d->ptr : &g_iface_generic;
}

MB_EXPORT void *SteamInternal_CreateInterface(const char *ver) {
    if (!ver) return &g_iface_generic;
    if (strstr(ver, "SteamApps") || strstr(ver, "STEAMAPPS")) return &g_iface_apps;
    if (strstr(ver, "SteamUserStats") || strstr(ver, "STEAMUSERSTATS")) return &g_iface_user_stats;
    if (strstr(ver, "SteamUser") || strstr(ver, "STEAMUSER")) return &g_iface_user;
    if (strstr(ver, "SteamRemoteStorage") || strstr(ver, "STEAMREMOTESTORAGE")) return &g_iface_remote_storage;
    if (strstr(ver, "SteamFriends") || strstr(ver, "STEAMFRIENDS")) return &g_iface_friends;
    if (strstr(ver, "SteamUtils") || strstr(ver, "STEAMUTILS")) return &g_iface_utils;
    return &g_iface_generic;
}

MB_EXPORT void *SteamInternal_FindOrCreateUserInterface(int32_t hSteamUser, const char *pszVersion) {
    (void)hSteamUser;
    return SteamInternal_CreateInterface(pszVersion);
}

MB_EXPORT int SteamInternal_SteamAPI_Init(const char *pszInternalCheckInterfaceVersions, char *pOutErrMsg) {
    (void)pszInternalCheckInterfaceVersions;
    return SteamAPI_InitFlat(pOutErrMsg);
}

/* ---- Interface Accessors ---- */
MB_EXPORT void *SteamApps(void) { return &g_iface_apps; }
MB_EXPORT void *SteamUser(void) { return &g_iface_user; }
MB_EXPORT void *SteamUserStats(void) { return &g_iface_user_stats; }
MB_EXPORT void *SteamRemoteStorage(void) { return &g_iface_remote_storage; }
MB_EXPORT void *SteamFriends(void) { return &g_iface_friends; }
MB_EXPORT void *SteamUtils(void) { return &g_iface_utils; }

/* ---- Flat ISteamApps ---- */
MB_EXPORT bool SteamAPI_ISteamApps_BIsSubscribed(void *self) { (void)self; return true; }
MB_EXPORT bool SteamAPI_ISteamApps_BIsSubscribedApp(void *self, uint32_t appID) { (void)self; (void)appID; return true; }
MB_EXPORT bool SteamAPI_ISteamApps_BIsDlcInstalled(void *self, uint32_t appID) { (void)self; (void)appID; return true; }
MB_EXPORT bool SteamAPI_ISteamApps_BIsLowViolence(void *self) { (void)self; return false; }
MB_EXPORT bool SteamAPI_ISteamApps_BIsCybercafe(void *self) { (void)self; return false; }
MB_EXPORT bool SteamAPI_ISteamApps_BIsVACBanned(void *self) { (void)self; return false; }
MB_EXPORT bool SteamAPI_ISteamApps_BIsAppInstalled(void *self, uint32_t appID) { (void)self; (void)appID; return true; }
MB_EXPORT const char *SteamAPI_ISteamApps_GetCurrentGameLanguage(void *self) { (void)self; return "schinese"; }
MB_EXPORT const char *SteamAPI_ISteamApps_GetAvailableGameLanguages(void *self) { (void)self; return "schinese,tchinese,english"; }
MB_EXPORT uint64_t SteamAPI_ISteamApps_GetAppOwner(void *self) { (void)self; return mb_get_steam_id(); }
MB_EXPORT int SteamAPI_ISteamApps_GetAppBuildId(void *self) { (void)self; return 1; }
MB_EXPORT int SteamAPI_ISteamApps_GetDLCCount(void *self) { (void)self; return 0; }
MB_EXPORT bool SteamAPI_ISteamApps_GetCurrentBetaName(void *self, char *pchName, int cchNameBufferSize) {
    (void)self;
    if (pchName && cchNameBufferSize > 0) {
        strncpy(pchName, "public", (size_t)cchNameBufferSize - 1);
        pchName[cchNameBufferSize - 1] = '\0';
    }
    return true;
}
MB_EXPORT uint32_t SteamAPI_ISteamApps_GetAppInstallDir(void *self, uint32_t appID, char *pchFolder, uint32_t cchFolderBufferSize) {
    (void)self; (void)appID;
    const char *gd = getenv("MACHBOX_GAME_DIR");
    if (!gd || !gd[0] || !pchFolder || cchFolderBufferSize == 0) return 0;
    size_t len = strnlen(gd, cchFolderBufferSize - 1);
    memcpy(pchFolder, gd, len);
    pchFolder[len] = '\0';
    return (uint32_t)(len + 1);
}

/* ---- Flat ISteamUser ---- */
MB_EXPORT bool SteamAPI_ISteamUser_BLoggedOn(void *self) { (void)self; return true; }
MB_EXPORT uint64_t SteamAPI_ISteamUser_GetSteamID(void *self) { (void)self; return mb_get_steam_id(); }
MB_EXPORT int SteamAPI_ISteamUser_GetPlayerSteamLevel(void *self) { (void)self; return 1; }
MB_EXPORT int32_t SteamAPI_ISteamUser_GetHSteamUser(void *self) { (void)self; return 1; }
MB_EXPORT bool SteamAPI_ISteamUser_GetUserDataFolder(void *self, char *pchBuffer, int cubBuffer) {
    (void)self;
    const char *sd = mb_get_save_dir();
    if (!sd || !pchBuffer || cubBuffer <= 0) return false;
    strncpy(pchBuffer, sd, (size_t)cubBuffer - 1);
    pchBuffer[cubBuffer - 1] = '\0';
    return true;
}

/* ---- Flat ISteamUserStats ---- */
MB_EXPORT bool SteamAPI_ISteamUserStats_RequestCurrentStats(void *self) { (void)self; return true; }
MB_EXPORT bool SteamAPI_ISteamUserStats_StoreStats(void *self) { (void)self; return true; }
MB_EXPORT bool SteamAPI_ISteamUserStats_SetAchievement(void *self, const char *pchName) {
    (void)self;
    if (!pchName || !pchName[0]) return false;
    if (mb_find_ach(pchName) < 0 && g_ach_count < MB_MAX_ACHIEVEMENTS) {
        strncpy(g_ach_names[g_ach_count], pchName, sizeof(g_ach_names[0]) - 1);
        g_ach_names[g_ach_count][sizeof(g_ach_names[0]) - 1] = '\0';
        g_ach_count++;
    }
    return true;
}
MB_EXPORT bool SteamAPI_ISteamUserStats_ClearAchievement(void *self, const char *pchName) {
    (void)self;
    int idx = mb_find_ach(pchName);
    if (idx >= 0) {
        g_ach_count--;
        if (idx != g_ach_count) {
            memcpy(g_ach_names[idx], g_ach_names[g_ach_count], sizeof(g_ach_names[0]));
        }
    }
    return true;
}
MB_EXPORT bool SteamAPI_ISteamUserStats_GetAchievement(void *self, const char *pchName, bool *pbAchieved) {
    (void)self;
    if (pbAchieved) *pbAchieved = (mb_find_ach(pchName) >= 0);
    return true;
}
MB_EXPORT bool SteamAPI_ISteamUserStats_GetStatInt32(void *self, const char *pchName, int32_t *pData) {
    (void)self;
    int idx = mb_find_or_add_stat(pchName, false);
    if (pData) *pData = (idx >= 0) ? g_stats[idx].ival : 0;
    return true;
}
MB_EXPORT bool SteamAPI_ISteamUserStats_SetStatInt32(void *self, const char *pchName, int32_t nData) {
    (void)self;
    int idx = mb_find_or_add_stat(pchName, true);
    if (idx >= 0) {
        g_stats[idx].ival = nData;
        g_stats[idx].is_float = false;
    }
    return true;
}
MB_EXPORT bool SteamAPI_ISteamUserStats_GetStatFloat(void *self, const char *pchName, float *pData) {
    (void)self;
    int idx = mb_find_or_add_stat(pchName, false);
    if (pData) *pData = (idx >= 0) ? g_stats[idx].fval : 0.0f;
    return true;
}
MB_EXPORT bool SteamAPI_ISteamUserStats_SetStatFloat(void *self, const char *pchName, float fData) {
    (void)self;
    int idx = mb_find_or_add_stat(pchName, true);
    if (idx >= 0) {
        g_stats[idx].fval = fData;
        g_stats[idx].is_float = true;
    }
    return true;
}
MB_EXPORT bool SteamAPI_ISteamUserStats_IndicateAchievementProgress(void *self, const char *pchName, uint32_t nCur, uint32_t nMax) {
    (void)self; (void)pchName; (void)nCur; (void)nMax;
    return true;
}
MB_EXPORT uint32_t SteamAPI_ISteamUserStats_GetNumAchievements(void *self) { (void)self; return (uint32_t)g_ach_count; }
MB_EXPORT const char *SteamAPI_ISteamUserStats_GetAchievementName(void *self, uint32_t iAchievement) {
    (void)self;
    return (iAchievement < (uint32_t)g_ach_count) ? g_ach_names[iAchievement] : "";
}
MB_EXPORT bool SteamAPI_ISteamUserStats_ResetAllStats(void *self, bool bAchievementsToo) {
    (void)self;
    g_stat_count = 0;
    if (bAchievementsToo) g_ach_count = 0;
    return true;
}

/* ---- Flat ISteamRemoteStorage ---- */
MB_EXPORT bool SteamAPI_ISteamRemoteStorage_FileWrite(void *self, const char *pchFile, const void *pvData, int32_t cubData) {
    (void)self;
    if (!pchFile || cubData < 0 || (cubData > 0 && !pvData)) return false;
    char full[PATH_MAX];
    if (!mb_resolve_remote_path(pchFile, full, sizeof(full))) return false;
    if (!mb_ensure_parent_dir(full)) return false;
    FILE *fp = fopen(full, "wb");
    if (!fp) return false;
    size_t wrote = (cubData > 0) ? fwrite(pvData, 1, (size_t)cubData, fp) : 0;
    fclose(fp);
    return wrote == (size_t)cubData;
}

MB_EXPORT int32_t SteamAPI_ISteamRemoteStorage_FileRead(void *self, const char *pchFile, void *pvData, int32_t cubDataToRead) {
    (void)self;
    if (!pchFile || !pvData || cubDataToRead <= 0) return 0;
    char full[PATH_MAX];
    if (!mb_resolve_remote_path(pchFile, full, sizeof(full))) return 0;
    FILE *fp = fopen(full, "rb");
    if (!fp) return 0;
    size_t got = fread(pvData, 1, (size_t)cubDataToRead, fp);
    fclose(fp);
    return (int32_t)got;
}

MB_EXPORT bool SteamAPI_ISteamRemoteStorage_FileExists(void *self, const char *pchFile) {
    (void)self;
    char full[PATH_MAX];
    if (!mb_resolve_remote_path(pchFile, full, sizeof(full))) return false;
    struct stat st;
    return stat(full, &st) == 0 && S_ISREG(st.st_mode);
}

MB_EXPORT bool SteamAPI_ISteamRemoteStorage_FileDelete(void *self, const char *pchFile) {
    (void)self;
    char full[PATH_MAX];
    if (!mb_resolve_remote_path(pchFile, full, sizeof(full))) return false;
    return unlink(full) == 0;
}

MB_EXPORT int32_t SteamAPI_ISteamRemoteStorage_GetFileSize(void *self, const char *pchFile) {
    (void)self;
    char full[PATH_MAX];
    if (!mb_resolve_remote_path(pchFile, full, sizeof(full))) return 0;
    struct stat st;
    if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) return 0;
    return (int32_t)st.st_size;
}

MB_EXPORT int64_t SteamAPI_ISteamRemoteStorage_GetFileTimestamp(void *self, const char *pchFile) {
    (void)self;
    char full[PATH_MAX];
    if (!mb_resolve_remote_path(pchFile, full, sizeof(full))) return 0;
    struct stat st;
    if (stat(full, &st) != 0) return 0;
    return (int64_t)st.st_mtime;
}

MB_EXPORT int32_t SteamAPI_ISteamRemoteStorage_GetFileCount(void *self) {
    (void)self;
    const char *base = mb_get_save_dir();
    if (!base) return 0;
    char root[PATH_MAX];
    snprintf(root, sizeof(root), "%s/steam_remote", base);
    DIR *d = opendir(root);
    if (!d) return 0;
    int32_t count = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        count++;
    }
    closedir(d);
    return count;
}

MB_EXPORT const char *SteamAPI_ISteamRemoteStorage_GetFileNameAndSize(void *self, int iFile, int32_t *pnFileSizeInBytes) {
    (void)self;
    static char s_name[NAME_MAX + 1];
    s_name[0] = '\0';
    if (pnFileSizeInBytes) *pnFileSizeInBytes = 0;
    if (iFile < 0) return s_name;
    const char *base = mb_get_save_dir();
    if (!base) return s_name;
    char root[PATH_MAX];
    snprintf(root, sizeof(root), "%s/steam_remote", base);
    DIR *d = opendir(root);
    if (!d) return s_name;
    int idx = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        if (idx == iFile) {
            strncpy(s_name, ent->d_name, sizeof(s_name) - 1);
            s_name[sizeof(s_name) - 1] = '\0';
            char fp[PATH_MAX];
            snprintf(fp, sizeof(fp), "%s/%s", root, s_name);
            struct stat st;
            if (pnFileSizeInBytes && stat(fp, &st) == 0) {
                *pnFileSizeInBytes = (int32_t)st.st_size;
            }
            break;
        }
        idx++;
    }
    closedir(d);
    return s_name;
}

MB_EXPORT bool SteamAPI_ISteamRemoteStorage_GetQuota(void *self, uint64_t *pnTotalBytes, uint64_t *puAvailableBytes) {
    (void)self;
    if (pnTotalBytes) *pnTotalBytes = 100ULL * 1024ULL * 1024ULL;
    if (puAvailableBytes) *puAvailableBytes = 99ULL * 1024ULL * 1024ULL;
    return true;
}
MB_EXPORT bool SteamAPI_ISteamRemoteStorage_IsCloudEnabledForAccount(void *self) { (void)self; return true; }
MB_EXPORT bool SteamAPI_ISteamRemoteStorage_IsCloudEnabledForApp(void *self) { (void)self; return true; }
MB_EXPORT void SteamAPI_ISteamRemoteStorage_SetCloudEnabledForApp(void *self, bool bEnabled) { (void)self; (void)bEnabled; }

/* ---- Flat ISteamFriends ---- */
MB_EXPORT const char *SteamAPI_ISteamFriends_GetPersonaName(void *self) {
    (void)self;
    const char *n = getenv("MACHBOX_STEAM_NAME");
    return (n && n[0]) ? n : "MachBoxPlayer";
}
MB_EXPORT int SteamAPI_ISteamFriends_GetPersonaState(void *self) { (void)self; return 1; }
MB_EXPORT int SteamAPI_ISteamFriends_GetFriendCount(void *self, int iFriendFlags) { (void)self; (void)iFriendFlags; return 0; }
MB_EXPORT bool SteamAPI_ISteamFriends_SetRichPresence(void *self, const char *pchKey, const char *pchValue) {
    (void)self; (void)pchKey; (void)pchValue;
    return true;
}
MB_EXPORT void SteamAPI_ISteamFriends_ClearRichPresence(void *self) { (void)self; }
MB_EXPORT void SteamAPI_ISteamFriends_ActivateGameOverlay(void *self, const char *pchDialog) { (void)self; (void)pchDialog; }
MB_EXPORT void SteamAPI_ISteamFriends_ActivateGameOverlayToWebPage(void *self, const char *pchURL, int eMode) {
    (void)self; (void)pchURL; (void)eMode;
}

/* ---- Flat ISteamUtils ---- */
MB_EXPORT uint32_t SteamAPI_ISteamUtils_GetAppID(void *self) { (void)self; return mb_get_app_id(); }
MB_EXPORT const char *SteamAPI_ISteamUtils_GetSteamUILanguage(void *self) { (void)self; return "schinese"; }
MB_EXPORT bool SteamAPI_ISteamUtils_IsOverlayEnabled(void *self) { (void)self; return false; }
MB_EXPORT bool SteamAPI_ISteamUtils_IsSteamInBigPictureMode(void *self) { (void)self; return false; }
MB_EXPORT bool SteamAPI_ISteamUtils_IsSteamRunningOnSteamDeck(void *self) { (void)self; return false; }
MB_EXPORT uint32_t SteamAPI_ISteamUtils_GetServerRealTime(void *self) { (void)self; return (uint32_t)time(NULL); }
MB_EXPORT uint32_t SteamAPI_ISteamUtils_GetSecondsSinceAppActive(void *self) {
    (void)self;
    if (g_start_time == 0) return 0;
    time_t now = time(NULL);
    return (now > g_start_time) ? (uint32_t)(now - g_start_time) : 0;
}
MB_EXPORT uint8_t SteamAPI_ISteamUtils_GetCurrentBatteryPower(void *self) { (void)self; return 255; }
MB_EXPORT const char *SteamAPI_ISteamUtils_GetIPCountry(void *self) { (void)self; return "CN"; }
MB_EXPORT bool SteamAPI_ISteamUtils_IsAPICallCompleted(void *self, uint64_t hSteamAPICall, bool *pbFailed) {
    (void)self; (void)hSteamAPICall;
    if (pbFailed) *pbFailed = false;
    return false;
}
MB_EXPORT bool SteamAPI_ISteamUtils_GetAPICallResult(void *self, uint64_t hSteamAPICall, void *pCallback, int cubCallback, int iCallbackExpected, bool *pbFailed) {
    (void)self; (void)hSteamAPICall; (void)pCallback; (void)cubCallback; (void)iCallbackExpected;
    if (pbFailed) *pbFailed = false;
    return false;
}
MB_EXPORT bool SteamAPI_ISteamUtils_ShowFloatingGamepadTextInput(void *self, int eKeyboardMode, int nTextFieldXPosition, int nTextFieldYPosition, int nTextFieldWidth, int nTextFieldHeight) {
    (void)self; (void)eKeyboardMode; (void)nTextFieldXPosition; (void)nTextFieldYPosition; (void)nTextFieldWidth; (void)nTextFieldHeight;
    return false;
}
MB_EXPORT bool SteamAPI_ISteamUtils_DismissFloatingGamepadTextInput(void *self) { (void)self; return false; }
MB_EXPORT void SteamAPI_ISteamUtils_SetOverlayNotificationPosition(void *self, int eNotificationPosition) {
    (void)self; (void)eNotificationPosition;
}

/* ---- Dynamic Lua 5.1 C API bindings (zero link-time LuaJIT dependency) ---- */
typedef int (*mb_lua_CFunction)(void *L);
typedef void *(*mb_lua_sym_resolver_fn)(const char *name);

static mb_lua_sym_resolver_fn g_lua_sym_resolver = NULL;

MB_EXPORT void machbox_steam_shim_set_lua_resolver(mb_lua_sym_resolver_fn fn) {
    g_lua_sym_resolver = fn;
}

typedef struct {
    void (*createtable)(void *L, int narr, int nrec);
    void (*pushcclosure)(void *L, mb_lua_CFunction fn, int n);
    void (*pushboolean)(void *L, int b);
    void (*pushinteger)(void *L, ptrdiff_t n);
    void (*pushnumber)(void *L, double n);
    void (*pushstring)(void *L, const char *s);
    void (*pushlstring)(void *L, const char *s, size_t len);
    void (*pushnil)(void *L);
    void (*setfield)(void *L, int idx, const char *k);
    const char *(*tolstring)(void *L, int idx, size_t *len);
    int (*toboolean)(void *L, int idx);
    ptrdiff_t (*tointeger)(void *L, int idx);
    double (*tonumber)(void *L, int idx);
    int (*gettop)(void *L);
} MbLuaApi;

static MbLuaApi g_lua = {0};
static bool g_lua_ready = false;

static void *mb_resolve_lua_sym(const char *name) {
    void *p = dlsym(RTLD_DEFAULT, name);
    if (!p && g_lua_sym_resolver) {
        p = g_lua_sym_resolver(name);
    }
    return p;
}

static bool mb_ensure_lua_api(void) {
    if (g_lua_ready) return true;
    g_lua.createtable = mb_resolve_lua_sym("lua_createtable");
    g_lua.pushcclosure = mb_resolve_lua_sym("lua_pushcclosure");
    g_lua.pushboolean = mb_resolve_lua_sym("lua_pushboolean");
    g_lua.pushinteger = mb_resolve_lua_sym("lua_pushinteger");
    g_lua.pushnumber = mb_resolve_lua_sym("lua_pushnumber");
    g_lua.pushstring = mb_resolve_lua_sym("lua_pushstring");
    g_lua.pushlstring = mb_resolve_lua_sym("lua_pushlstring");
    g_lua.pushnil = mb_resolve_lua_sym("lua_pushnil");
    g_lua.setfield = mb_resolve_lua_sym("lua_setfield");
    g_lua.tolstring = mb_resolve_lua_sym("lua_tolstring");
    g_lua.toboolean = mb_resolve_lua_sym("lua_toboolean");
    g_lua.tointeger = mb_resolve_lua_sym("lua_tointeger");
    g_lua.tonumber = mb_resolve_lua_sym("lua_tonumber");
    g_lua.gettop = mb_resolve_lua_sym("lua_gettop");
    g_lua_ready = g_lua.createtable && g_lua.pushcclosure && g_lua.pushboolean &&
                  g_lua.pushstring && g_lua.pushlstring && g_lua.pushnil &&
                  g_lua.setfield && g_lua.tolstring && g_lua.gettop;
    return g_lua_ready;
}

static void mb_set_fn(void *L, const char *name, mb_lua_CFunction fn) {
    g_lua.pushcclosure(L, fn, 0);
    g_lua.setfield(L, -2, name);
}

static const char *mb_lua_optstr(void *L, int idx) {
    if (g_lua.gettop(L) < idx) return "";
    const char *s = g_lua.tolstring(L, idx, NULL);
    return s ? s : "";
}

/* Lua closures */
static int l_init(void *L) { g_lua.pushboolean(L, SteamAPI_Init() ? 1 : 0); return 1; }
static int l_shutdown(void *L) { (void)L; SteamAPI_Shutdown(); return 0; }
static int l_run_callbacks(void *L) { (void)L; SteamAPI_RunCallbacks(); return 0; }

/* apps */
static int l_apps_get_lang(void *L) { g_lua.pushstring(L, SteamAPI_ISteamApps_GetCurrentGameLanguage(&g_iface_apps)); return 1; }
static int l_apps_get_avail_langs(void *L) { g_lua.pushstring(L, SteamAPI_ISteamApps_GetAvailableGameLanguages(&g_iface_apps)); return 1; }
static int l_apps_is_subscribed(void *L) { g_lua.pushboolean(L, 1); return 1; }
static int l_apps_is_dlc_installed(void *L) { g_lua.pushboolean(L, 1); return 1; }
static int l_apps_is_low_violence(void *L) { g_lua.pushboolean(L, 0); return 1; }
static int l_apps_is_cybercafe(void *L) { g_lua.pushboolean(L, 0); return 1; }
static int l_apps_is_vac_banned(void *L) { g_lua.pushboolean(L, 0); return 1; }
static int l_apps_get_app_owner(void *L) {
    char buf[32];
    snprintf(buf, sizeof(buf), "%llu", (unsigned long long)mb_get_steam_id());
    g_lua.pushstring(L, buf);
    return 1;
}
static int l_apps_get_build_id(void *L) {
    if (g_lua.pushinteger) g_lua.pushinteger(L, 1);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, 1.0);
    return 1;
}

/* user */
static int l_user_logged_on(void *L) { g_lua.pushboolean(L, 1); return 1; }
static int l_user_get_steam_id(void *L) {
    char buf[32];
    snprintf(buf, sizeof(buf), "%llu", (unsigned long long)mb_get_steam_id());
    g_lua.pushstring(L, buf);
    return 1;
}
static int l_user_get_level(void *L) {
    if (g_lua.pushinteger) g_lua.pushinteger(L, 1);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, 1.0);
    return 1;
}

/* userStats */
static int l_stats_request(void *L) { g_lua.pushboolean(L, 1); return 1; }
static int l_stats_store(void *L) { g_lua.pushboolean(L, 1); return 1; }
static int l_stats_set_ach(void *L) {
    bool ok = SteamAPI_ISteamUserStats_SetAchievement(&g_iface_user_stats, mb_lua_optstr(L, 1));
    g_lua.pushboolean(L, ok ? 1 : 0);
    return 1;
}
static int l_stats_clear_ach(void *L) {
    bool ok = SteamAPI_ISteamUserStats_ClearAchievement(&g_iface_user_stats, mb_lua_optstr(L, 1));
    g_lua.pushboolean(L, ok ? 1 : 0);
    return 1;
}
static int l_stats_get_ach(void *L) {
    bool achieved = false;
    bool ok = SteamAPI_ISteamUserStats_GetAchievement(&g_iface_user_stats, mb_lua_optstr(L, 1), &achieved);
    g_lua.pushboolean(L, ok ? 1 : 0);
    g_lua.pushboolean(L, achieved ? 1 : 0);
    return 2;
}
static int l_stats_get_int(void *L) {
    int32_t v = 0;
    SteamAPI_ISteamUserStats_GetStatInt32(&g_iface_user_stats, mb_lua_optstr(L, 1), &v);
    g_lua.pushboolean(L, 1);
    if (g_lua.pushinteger) g_lua.pushinteger(L, (ptrdiff_t)v);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, (double)v);
    return 2;
}
static int l_stats_set_int(void *L) {
    int32_t v = (g_lua.gettop(L) >= 2 && g_lua.tointeger) ? (int32_t)g_lua.tointeger(L, 2) : 0;
    bool ok = SteamAPI_ISteamUserStats_SetStatInt32(&g_iface_user_stats, mb_lua_optstr(L, 1), v);
    g_lua.pushboolean(L, ok ? 1 : 0);
    return 1;
}
static int l_stats_get_float(void *L) {
    float v = 0.0f;
    SteamAPI_ISteamUserStats_GetStatFloat(&g_iface_user_stats, mb_lua_optstr(L, 1), &v);
    g_lua.pushboolean(L, 1);
    if (g_lua.pushnumber) g_lua.pushnumber(L, (double)v);
    else g_lua.pushnil(L);
    return 2;
}
static int l_stats_set_float(void *L) {
    float v = (g_lua.gettop(L) >= 2 && g_lua.tonumber) ? (float)g_lua.tonumber(L, 2) : 0.0f;
    bool ok = SteamAPI_ISteamUserStats_SetStatFloat(&g_iface_user_stats, mb_lua_optstr(L, 1), v);
    g_lua.pushboolean(L, ok ? 1 : 0);
    return 1;
}
static int l_stats_progress(void *L) { (void)L; g_lua.pushboolean(L, 1); return 1; }

/* remoteStorage */
static int l_rs_file_write(void *L) {
    const char *name = mb_lua_optstr(L, 1);
    size_t len = 0;
    const char *data = (g_lua.gettop(L) >= 2) ? g_lua.tolstring(L, 2, &len) : NULL;
    bool ok = SteamAPI_ISteamRemoteStorage_FileWrite(&g_iface_remote_storage, name, data, (int32_t)len);
    g_lua.pushboolean(L, ok ? 1 : 0);
    return 1;
}
static int l_rs_file_read(void *L) {
    const char *name = mb_lua_optstr(L, 1);
    int32_t sz = SteamAPI_ISteamRemoteStorage_GetFileSize(&g_iface_remote_storage, name);
    if (sz <= 0) {
        g_lua.pushnil(L);
        if (g_lua.pushinteger) g_lua.pushinteger(L, 0);
        else g_lua.pushnil(L);
        return 2;
    }
    char *buf = (char *)malloc((size_t)sz);
    if (!buf) {
        g_lua.pushnil(L);
        return 1;
    }
    int32_t got = SteamAPI_ISteamRemoteStorage_FileRead(&g_iface_remote_storage, name, buf, sz);
    if (got > 0) {
        g_lua.pushlstring(L, buf, (size_t)got);
    } else {
        g_lua.pushnil(L);
    }
    free(buf);
    if (g_lua.pushinteger) g_lua.pushinteger(L, (ptrdiff_t)(got > 0 ? got : 0));
    else if (g_lua.pushnumber) g_lua.pushnumber(L, (double)(got > 0 ? got : 0));
    return 2;
}
static int l_rs_file_exists(void *L) {
    g_lua.pushboolean(L, SteamAPI_ISteamRemoteStorage_FileExists(&g_iface_remote_storage, mb_lua_optstr(L, 1)) ? 1 : 0);
    return 1;
}
static int l_rs_file_delete(void *L) {
    g_lua.pushboolean(L, SteamAPI_ISteamRemoteStorage_FileDelete(&g_iface_remote_storage, mb_lua_optstr(L, 1)) ? 1 : 0);
    return 1;
}
static int l_rs_get_file_size(void *L) {
    int32_t sz = SteamAPI_ISteamRemoteStorage_GetFileSize(&g_iface_remote_storage, mb_lua_optstr(L, 1));
    if (g_lua.pushinteger) g_lua.pushinteger(L, (ptrdiff_t)sz);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, (double)sz);
    return 1;
}
static int l_rs_get_file_count(void *L) {
    int32_t cnt = SteamAPI_ISteamRemoteStorage_GetFileCount(&g_iface_remote_storage);
    if (g_lua.pushinteger) g_lua.pushinteger(L, (ptrdiff_t)cnt);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, (double)cnt);
    return 1;
}
static int l_rs_cloud_enabled(void *L) { g_lua.pushboolean(L, 1); return 1; }

/* friends */
static int l_friends_persona_name(void *L) {
    g_lua.pushstring(L, SteamAPI_ISteamFriends_GetPersonaName(&g_iface_friends));
    return 1;
}
static int l_friends_persona_state(void *L) {
    if (g_lua.pushinteger) g_lua.pushinteger(L, 1);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, 1.0);
    return 1;
}
static int l_friends_set_rich(void *L) { (void)L; g_lua.pushboolean(L, 1); return 1; }
static int l_friends_noop(void *L) { (void)L; return 0; }

/* utils */
static int l_utils_get_app_id(void *L) {
    uint32_t id = mb_get_app_id();
    if (g_lua.pushinteger) g_lua.pushinteger(L, (ptrdiff_t)id);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, (double)id);
    return 1;
}
static int l_utils_get_ui_lang(void *L) { g_lua.pushstring(L, "schinese"); return 1; }
static int l_utils_false(void *L) { g_lua.pushboolean(L, 0); return 1; }
static int l_utils_server_time(void *L) {
    uint32_t t = (uint32_t)time(NULL);
    if (g_lua.pushinteger) g_lua.pushinteger(L, (ptrdiff_t)t);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, (double)t);
    return 1;
}
static int l_utils_battery(void *L) {
    if (g_lua.pushinteger) g_lua.pushinteger(L, 255);
    else if (g_lua.pushnumber) g_lua.pushnumber(L, 255.0);
    return 1;
}
static int l_utils_country(void *L) { g_lua.pushstring(L, "CN"); return 1; }

MB_EXPORT int luaopen_luasteam(void *L) {
    if (!L || !mb_ensure_lua_api()) {
        return 0;
    }

    g_lua.createtable(L, 0, 10);
    mb_set_fn(L, "init", l_init);
    mb_set_fn(L, "shutdown", l_shutdown);
    mb_set_fn(L, "runCallbacks", l_run_callbacks);

    /* apps */
    g_lua.createtable(L, 0, 10);
    mb_set_fn(L, "getCurrentGameLanguage", l_apps_get_lang);
    mb_set_fn(L, "getAvailableGameLanguages", l_apps_get_avail_langs);
    mb_set_fn(L, "isSubscribed", l_apps_is_subscribed);
    mb_set_fn(L, "isSubscribedApp", l_apps_is_subscribed);
    mb_set_fn(L, "isDlcInstalled", l_apps_is_dlc_installed);
    mb_set_fn(L, "isLowViolence", l_apps_is_low_violence);
    mb_set_fn(L, "isCybercafe", l_apps_is_cybercafe);
    mb_set_fn(L, "isVACBanned", l_apps_is_vac_banned);
    mb_set_fn(L, "getAppOwner", l_apps_get_app_owner);
    mb_set_fn(L, "getAppBuildId", l_apps_get_build_id);
    g_lua.setfield(L, -2, "apps");

    /* user */
    g_lua.createtable(L, 0, 3);
    mb_set_fn(L, "loggedOn", l_user_logged_on);
    mb_set_fn(L, "getSteamID", l_user_get_steam_id);
    mb_set_fn(L, "getPlayerSteamLevel", l_user_get_level);
    g_lua.setfield(L, -2, "user");

    /* userStats */
    g_lua.createtable(L, 0, 10);
    mb_set_fn(L, "requestCurrentStats", l_stats_request);
    mb_set_fn(L, "storeStats", l_stats_store);
    mb_set_fn(L, "setAchievement", l_stats_set_ach);
    mb_set_fn(L, "clearAchievement", l_stats_clear_ach);
    mb_set_fn(L, "getAchievement", l_stats_get_ach);
    mb_set_fn(L, "getStatInt", l_stats_get_int);
    mb_set_fn(L, "setStatInt", l_stats_set_int);
    mb_set_fn(L, "getStatFloat", l_stats_get_float);
    mb_set_fn(L, "setStatFloat", l_stats_set_float);
    mb_set_fn(L, "indicateAchievementProgress", l_stats_progress);
    g_lua.setfield(L, -2, "userStats");

    /* remoteStorage */
    g_lua.createtable(L, 0, 8);
    mb_set_fn(L, "fileWrite", l_rs_file_write);
    mb_set_fn(L, "fileRead", l_rs_file_read);
    mb_set_fn(L, "fileExists", l_rs_file_exists);
    mb_set_fn(L, "fileDelete", l_rs_file_delete);
    mb_set_fn(L, "getFileSize", l_rs_get_file_size);
    mb_set_fn(L, "getFileCount", l_rs_get_file_count);
    mb_set_fn(L, "isCloudEnabledForAccount", l_rs_cloud_enabled);
    mb_set_fn(L, "isCloudEnabledForApp", l_rs_cloud_enabled);
    g_lua.setfield(L, -2, "remoteStorage");

    /* friends */
    g_lua.createtable(L, 0, 5);
    mb_set_fn(L, "getPersonaName", l_friends_persona_name);
    mb_set_fn(L, "getPersonaState", l_friends_persona_state);
    mb_set_fn(L, "setRichPresence", l_friends_set_rich);
    mb_set_fn(L, "clearRichPresence", l_friends_noop);
    mb_set_fn(L, "activateGameOverlay", l_friends_noop);
    g_lua.setfield(L, -2, "friends");

    /* utils */
    g_lua.createtable(L, 0, 7);
    mb_set_fn(L, "getAppID", l_utils_get_app_id);
    mb_set_fn(L, "getSteamUILanguage", l_utils_get_ui_lang);
    mb_set_fn(L, "isOverlayEnabled", l_utils_false);
    mb_set_fn(L, "isSteamInBigPictureMode", l_utils_false);
    mb_set_fn(L, "isSteamRunningOnSteamDeck", l_utils_false);
    mb_set_fn(L, "getServerRealTime", l_utils_server_time);
    mb_set_fn(L, "getCurrentBatteryPower", l_utils_battery);
    mb_set_fn(L, "getIPCountry", l_utils_country);
    g_lua.setfield(L, -2, "utils");

    return 1;
}
