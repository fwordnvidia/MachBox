#include <stdarg.h>
/*
 * test_steamapi_harness.cpp — Win64 self-test for the offline steamclient64.dll.
 * Exercises the real C++ virtual dispatch (including the MS x64 hidden-pointer
 * return of CSteamID) and the RemoteStorage write/read round trip.
 *
 * Build with x86_64-w64-mingw32-g++ and run in the Wine prefix along with
 * steamclient64.dll (auto-loaded from the exe's directory or C:\Program Files
 * (x86)\Steam, or passed as argv[1]).
 */
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Vtable indices for Steamworks SDK 1.53a (SteamClient020). Kept literal so
   this test translation unit does not pull in the C-only stub header. */
#define IDX_ISteamClient_GetISteamUser 5
#define IDX_ISteamClient_GetISteamUtils 9
#define IDX_ISteamClient_GetISteamApps 15
#define IDX_ISteamClient_GetISteamRemoteStorage 17
#define IDX_ISteamClient_GetISteamUGC 22
#define IDX_ISteamUtils_GetAppID 9
#define IDX_ISteamUGC_GetNumSubscribedItems 67
#define IDX_ISteamUGC_GetSubscribedItems 68
#define IDX_ISteamUGC_GetItemState 69
#define IDX_ISteamUGC_GetItemInstallInfo 70
#define IDX_ISteamUGC_GetItemDownloadInfo 71

static char g_log_path[MAX_PATH];
static int g_fail = 0;

static void out(const char *fmt, ...) {
    va_list ap;
    char line[1024];
    va_start(ap, fmt);
    vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);
    printf("%s\n", line);
    fflush(stdout);
    if (g_log_path[0]) {
        FILE *f = fopen(g_log_path, "ab");
        if (f) {
            fprintf(f, "%s\n", line);
            fclose(f);
        }
    }
}

static void check(int cond, const char *what) {
    if (cond) out("PASS: %s", what);
    else { out("FAIL: %s", what); g_fail++; }
}

typedef uint32_t HSteamPipe;
typedef uint32_t HSteamUser;

class CSteamID {
public:
    CSteamID() : m_unAll64Bits(0) {}
    explicit CSteamID(uint64_t v) : m_unAll64Bits(v) {}
    uint64_t ConvertToUint64() const { return m_unAll64Bits; }
private:
    uint64_t m_unAll64Bits;
};

/* Minimal ISteamUser vtable prefix: indices 0..2 match SteamUser021. */
class ISteamUserStub {
public:
    virtual HSteamUser GetHSteamUser() = 0;
    virtual bool BLoggedOn() = 0;
    virtual CSteamID GetSteamID() = 0;
};

/* Minimal ISteamApps vtable prefix: index 4 = GetCurrentGameLanguage. */
class ISteamAppsStub {
public:
    virtual bool BIsSubscribed() = 0;
    virtual bool BIsLowViolence() = 0;
    virtual bool BIsCybercafe() = 0;
    virtual bool BIsVACBanned() = 0;
    virtual const char *GetCurrentGameLanguage() = 0;
};

/* Minimal ISteamRemoteStorage vtable prefix: indices 0..7. */
class ISteamRemoteStorageStub {
public:
    virtual bool FileWrite(const char *file, const void *data, int32_t size) = 0;
    virtual int32_t FileRead(const char *file, void *data, int32_t size) = 0;
    virtual bool FileForget(const char *file) = 0;
    virtual bool FileDelete(const char *file) = 0;
    virtual bool FileExists(const char *file) = 0;
    virtual bool FilePersisted(const char *file) = 0;
    virtual int32_t GetFileSize(const char *file) = 0;
    virtual int64_t GetFileTimestamp(const char *file) = 0;
};

typedef void *(*CreateInterfaceFn)(const char *, int *);
typedef void *(*GetInterfaceFn)(void *, HSteamUser, HSteamPipe, const char *);
typedef uint32_t (*GetAppIdFn)(void *);

int main(int argc, char **argv) {
    char exe_dir[MAX_PATH];
    char dll_path[MAX_PATH];
    SetEnvironmentVariableA("SteamAppId", "2106840");
    SetEnvironmentVariableA("MACHBOX_STEAM_APPID", "2106840");
    SetEnvironmentVariableA("MACHBOX_STEAM_LANG", "schinese");
    GetModuleFileNameA(NULL, exe_dir, sizeof(exe_dir));
    {
        char *slash = strrchr(exe_dir, '\\');
        if (slash) *slash = 0;
    }
    snprintf(g_log_path, sizeof(g_log_path), "%s\\machbox_steam_bridge_selftest.log", exe_dir);
    if (argc >= 2 && argv[1][0]) {
        snprintf(dll_path, sizeof(dll_path), "%s", argv[1]);
    } else {
        snprintf(dll_path, sizeof(dll_path), "%s\\steamclient64.dll", exe_dir);
    }
    out("harness exe=%s dll=%s", exe_dir, dll_path);
    HMODULE dll = LoadLibraryA(dll_path);
    if (!dll) {
        out("FAIL: LoadLibraryA err=%lu", GetLastError());
        return 1;
    }
    CreateInterfaceFn create = (CreateInterfaceFn)GetProcAddress(dll, "CreateInterface");
    check(create != NULL, "CreateInterface exported");
    if (!create) return 1;
    int ret = 7;
    void *client = create("SteamClient020", &ret);
    check(client != NULL && ret == 0, "CreateInterface(SteamClient020) non-null ret=0");
    if (!client) return 1;
    void **cvt = *(void ***)client;
    GetInterfaceFn get_iface = (GetInterfaceFn)cvt[IDX_ISteamClient_GetISteamUser];
    (void)get_iface; /* index checked below */
    /* Use the vtable directly for the remaining interface getters so the test
       does not need to redeclare all 42 ISteamClient methods. */
    void *user = ((GetInterfaceFn)cvt[IDX_ISteamClient_GetISteamUser])(client, 1, 1, "SteamUser021");
    void *apps = ((GetInterfaceFn)cvt[IDX_ISteamClient_GetISteamApps])(client, 1, 1, "STEAMAPPS_INTERFACE_VERSION008");
    void *remote = ((GetInterfaceFn)cvt[IDX_ISteamClient_GetISteamRemoteStorage])(client, 1, 1, "STEAMREMOTESTORAGE_INTERFACE_VERSION016");
    void *utils = ((GetInterfaceFn)cvt[IDX_ISteamClient_GetISteamUtils])(client, 1, 1, "SteamUtils010");
    check(user && apps && remote && utils, "ISteamUser/Apps/RemoteStorage/Utils non-null");

    ISteamUserStub *u = (ISteamUserStub *)user;
    check(u->GetHSteamUser() == 1, "GetHSteamUser == 1");
    check(u->BLoggedOn(), "BLoggedOn == true");
    CSteamID sid = u->GetSteamID();
    check(sid.ConvertToUint64() == 0x0110000100000001ULL, "GetSteamID hidden-pointer ABI returns 0x0110000100000001");

    ISteamAppsStub *a = (ISteamAppsStub *)apps;
    const char *lang = a->GetCurrentGameLanguage();
    check(lang && strcmp(lang, "schinese") == 0, "GetCurrentGameLanguage == schinese");

    ISteamRemoteStorageStub *rs = (ISteamRemoteStorageStub *)remote;
    unsigned char pattern[4096], readback[4096];
    int i;
    for (i = 0; i < (int)sizeof(pattern); i++) pattern[i] = (unsigned char)(i * 7 + 3);
    memset(readback, 0xA5, sizeof(readback));
    check(rs->FileWrite("machbox_selftest.bin", pattern, (int32_t)sizeof(pattern)), "RemoteStorage FileWrite");
    check(rs->FileExists("machbox_selftest.bin"), "RemoteStorage FileExists");
    check(rs->GetFileSize("machbox_selftest.bin") == (int32_t)sizeof(pattern), "RemoteStorage GetFileSize == 4096");
    check(rs->FileRead("machbox_selftest.bin", readback, (int32_t)sizeof(readback)) == (int32_t)sizeof(pattern),
          "RemoteStorage FileRead returns 4096");
    check(memcmp(pattern, readback, sizeof(pattern)) == 0, "RemoteStorage 4096 bytes round-trip identical");
    check(rs->FileDelete("machbox_selftest.bin"), "RemoteStorage FileDelete");
    check(!rs->FileExists("machbox_selftest.bin"), "RemoteStorage file gone after delete");

    {
        void **uvt = *(void ***)utils;
        GetAppIdFn get_appid = (GetAppIdFn)uvt[IDX_ISteamUtils_GetAppID];
        check(get_appid(utils) == 2106840u, "ISteamUtils::GetAppID == 2106840");
    }

    out(g_fail == 0 ? "SELFTEST_RESULT: ALL PASS" : "SELFTEST_RESULT: FAILURES=%d", g_fail);
    FreeLibrary(dll);
    return g_fail == 0 ? 0 : 1;
}
