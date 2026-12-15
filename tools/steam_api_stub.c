// Offline ARM64 Steamworks C flat-API + context stub for MachBox L2/L1 games.
// Allows Steamworks.NET / Facepunch.Steamworks / CSteamworks managed bindings
// to initialize cleanly and run offline without a running Steam client.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define STUB_EXPORT __attribute__((visibility("default")))
#define OFFLINE_STEAM_ID 76561197960287930ULL

// Non-NULL dummy interface table / objects so pointer & virtual checks succeed.
static uintptr_t dummy_vtable_noop(void) { return 0; }
static uintptr_t g_dummy_vtable[64] = {0};
static void *g_dummy_iface_storage[32] = { g_dummy_vtable };
static void *const kDummyIface = (void *)g_dummy_iface_storage;

__attribute__((constructor))
static void init_dummy_vtable(void) {
    for (size_t i = 0; i < sizeof(g_dummy_vtable) / sizeof(g_dummy_vtable[0]); ++i) {
        g_dummy_vtable[i] = (uintptr_t)dummy_vtable_noop;
    }
}

typedef int32_t HSteamPipe;
typedef int32_t HSteamUser;
typedef uint32_t AppId_t;
typedef uint64_t SteamAPICall_t;

static uint32_t read_offline_appid(void) {
    const char *env = getenv("STEAM_APP_ID");
    if (!env || !*env) env = getenv("SteamAppId");
    if (!env || !*env) env = getenv("SteamGameId");
    if (env && *env) {
        long v = strtol(env, NULL, 10);
        if (v > 0) return (uint32_t)v;
    }
    FILE *fp = fopen("steam_appid.txt", "rb");
    if (fp) {
        char buf[64] = {0};
        size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
        fclose(fp);
        if (n > 0) {
            long v = strtol(buf, NULL, 10);
            if (v > 0) return (uint32_t)v;
        }
    }
    return 480; // Spacewar / safe non-zero fallback
}

// ---------------------------------------------------------------------------
// Core SteamAPI lifecycle & manual dispatch
// ---------------------------------------------------------------------------
STUB_EXPORT bool SteamAPI_Init(void) { return true; }
STUB_EXPORT bool SteamAPI_InitSafe(void) { return true; }
STUB_EXPORT int32_t SteamAPI_InitFlat(char *pOutErrMsg) {
    if (pOutErrMsg) pOutErrMsg[0] = '\0';
    return 0; // k_ESteamAPIInitResult_OK
}
STUB_EXPORT void SteamAPI_Shutdown(void) {}
STUB_EXPORT bool SteamAPI_RestartAppIfNecessary(uint32_t unOwnAppID) { (void)unOwnAppID; return false; }
STUB_EXPORT void SteamAPI_RunCallbacks(void) {}
STUB_EXPORT bool SteamAPI_IsSteamRunning(void) { return true; }
STUB_EXPORT void SteamAPI_ReleaseCurrentThreadMemory(void) {}
STUB_EXPORT HSteamPipe SteamAPI_GetHSteamPipe(void) { return 1; }
STUB_EXPORT HSteamUser SteamAPI_GetHSteamUser(void) { return 1; }
STUB_EXPORT HSteamPipe GetHSteamPipe(void) { return 1; }
STUB_EXPORT HSteamUser GetHSteamUser(void) { return 1; }
STUB_EXPORT void SteamAPI_SetTryCatchCallbacks(bool bTryCatchCallbacks) { (void)bTryCatchCallbacks; }
STUB_EXPORT void SteamAPI_SetMiniDumpComment(const char *pchMsg) { (void)pchMsg; }
STUB_EXPORT void SteamAPI_WriteMiniDump(uint32_t uStructuredExceptionCode, void *pvExceptionInfo, uint32_t uBuildID) {
    (void)uStructuredExceptionCode; (void)pvExceptionInfo; (void)uBuildID;
}
STUB_EXPORT void SteamAPI_RegisterCallback(void *pCallback, int iCallback) { (void)pCallback; (void)iCallback; }
STUB_EXPORT void SteamAPI_UnregisterCallback(void *pCallback) { (void)pCallback; }
STUB_EXPORT void SteamAPI_RegisterCallResult(void *pCallback, SteamAPICall_t hAPICall) { (void)pCallback; (void)hAPICall; }
STUB_EXPORT void SteamAPI_UnregisterCallResult(void *pCallback, SteamAPICall_t hAPICall) { (void)pCallback; (void)hAPICall; }

STUB_EXPORT void SteamAPI_ManualDispatch_Init(void) {}
STUB_EXPORT void SteamAPI_ManualDispatch_RunFrame(HSteamPipe hSteamPipe) { (void)hSteamPipe; }
STUB_EXPORT bool SteamAPI_ManualDispatch_GetNextCallback(HSteamPipe hSteamPipe, void *pCallbackMsg) {
    (void)hSteamPipe; (void)pCallbackMsg;
    return false;
}
STUB_EXPORT void SteamAPI_ManualDispatch_FreeLastCallback(HSteamPipe hSteamPipe) { (void)hSteamPipe; }
STUB_EXPORT bool SteamAPI_ManualDispatch_GetAPICallResult(
    HSteamPipe hSteamPipe, SteamAPICall_t hSteamAPICall, void *pCallback, int cubCallback, int iCallbackExpected, bool *pbFailed) {
    (void)hSteamPipe; (void)hSteamAPICall; (void)pCallback; (void)cubCallback; (void)iCallbackExpected;
    if (pbFailed) *pbFailed = true;
    return false;
}

// ---------------------------------------------------------------------------
// Internal context & interface accessors
// ---------------------------------------------------------------------------
STUB_EXPORT void *SteamInternal_ContextInit(void *pContextInitData) {
    // SteamInternal_ContextInit stores fn pointer + counter + interface ptr at +8/+16 in some SDKs;
    // return a non-NULL pointer if caller inspects the return directly.
    if (pContextInitData) {
        uintptr_t *words = (uintptr_t *)pContextInitData;
        if (words[2] == 0) words[2] = (uintptr_t)kDummyIface;
        return (void *)words[2];
    }
    return kDummyIface;
}
STUB_EXPORT void *SteamInternal_CreateInterface(const char *ver) { (void)ver; return kDummyIface; }
STUB_EXPORT void *SteamInternal_FindOrCreateUserInterface(HSteamUser hSteamUser, const char *pszVersion) {
    (void)hSteamUser; (void)pszVersion;
    return kDummyIface;
}
STUB_EXPORT void *SteamInternal_FindOrCreateGameServerInterface(HSteamUser hSteamUser, const char *pszVersion) {
    (void)hSteamUser; (void)pszVersion;
    return kDummyIface;
}
STUB_EXPORT int32_t SteamInternal_SteamAPI_Init(const char *pszInternalCheckInterfaceVersions, char *pOutErrMsg) {
    (void)pszInternalCheckInterfaceVersions;
    if (pOutErrMsg) pOutErrMsg[0] = '\0';
    return 0; // k_ESteamAPIInitResult_OK
}
STUB_EXPORT int32_t SteamInternal_GameServer_Init_V2(
    uint32_t unIP, uint16_t usGamePort, uint16_t usQueryPort, int eServerMode,
    const char *pchVersionString, const char *pszInternalCheckInterfaceVersions, char *pOutErrMsg) {
    (void)unIP; (void)usGamePort; (void)usQueryPort; (void)eServerMode;
    (void)pchVersionString; (void)pszInternalCheckInterfaceVersions;
    if (pOutErrMsg) pOutErrMsg[0] = '\0';
    return 0;
}

STUB_EXPORT void *SteamClient(void) { return kDummyIface; }
STUB_EXPORT void *SteamUser(void) { return kDummyIface; }
STUB_EXPORT void *SteamFriends(void) { return kDummyIface; }
STUB_EXPORT void *SteamUtils(void) { return kDummyIface; }
STUB_EXPORT void *SteamMatchmaking(void) { return kDummyIface; }
STUB_EXPORT void *SteamUserStats(void) { return kDummyIface; }
STUB_EXPORT void *SteamApps(void) { return kDummyIface; }
STUB_EXPORT void *SteamNetworking(void) { return kDummyIface; }
STUB_EXPORT void *SteamMatchmakingServers(void) { return kDummyIface; }
STUB_EXPORT void *SteamRemoteStorage(void) { return kDummyIface; }
STUB_EXPORT void *SteamScreenshots(void) { return kDummyIface; }
STUB_EXPORT void *SteamHTTP(void) { return kDummyIface; }
STUB_EXPORT void *SteamController(void) { return kDummyIface; }
STUB_EXPORT void *SteamUGC(void) { return kDummyIface; }
STUB_EXPORT void *SteamAppList(void) { return kDummyIface; }
STUB_EXPORT void *SteamMusic(void) { return kDummyIface; }
STUB_EXPORT void *SteamMusicRemote(void) { return kDummyIface; }
STUB_EXPORT void *SteamHTMLSurface(void) { return kDummyIface; }
STUB_EXPORT void *SteamInventory(void) { return kDummyIface; }
STUB_EXPORT void *SteamVideo(void) { return kDummyIface; }
STUB_EXPORT void *SteamParentalSettings(void) { return kDummyIface; }
STUB_EXPORT void *SteamInput(void) { return kDummyIface; }
STUB_EXPORT void *SteamNetworkingUtils(void) { return kDummyIface; }
STUB_EXPORT void *SteamNetworkingSockets(void) { return kDummyIface; }
STUB_EXPORT void *SteamNetworkingMessages(void) { return kDummyIface; }

STUB_EXPORT void *SteamAPI_SteamClient(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUser_v020(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUser_v021(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUser_v023(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamFriends_v015(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamFriends_v017(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUtils_v009(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUtils_v010(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUserStats_v011(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUserStats_v012(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUserStats_v013(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamApps_v008(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamRemoteStorage_v014(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamRemoteStorage_v016(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamMatchmaking_v009(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamNetworking_v005(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamNetworking_v006(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamInput_v002(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamInput_v006(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamController_v007(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamController_v008(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUGC_v014(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUGC_v016(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUGC_v018(void) { return kDummyIface; }
STUB_EXPORT void *SteamAPI_SteamUGC_v020(void) { return kDummyIface; }

STUB_EXPORT bool SteamGameServer_Init(uint32_t unIP, uint16_t usSteamPort, uint16_t usGamePort, uint16_t usQueryPort, int eServerMode, const char *pchVersionString) {
    (void)unIP; (void)usSteamPort; (void)usGamePort; (void)usQueryPort; (void)eServerMode; (void)pchVersionString;
    return true;
}
STUB_EXPORT void SteamGameServer_Shutdown(void) {}
STUB_EXPORT void SteamGameServer_RunCallbacks(void) {}
STUB_EXPORT HSteamUser SteamGameServer_GetHSteamUser(void) { return 1; }
STUB_EXPORT HSteamPipe SteamGameServer_GetHSteamPipe(void) { return 1; }
STUB_EXPORT HSteamUser SteamAPI_SteamGameServer_GetHSteamUser(void) { return 1; }
STUB_EXPORT HSteamPipe SteamAPI_SteamGameServer_GetHSteamPipe(void) { return 1; }
STUB_EXPORT bool SteamGameServer_BSecure(void) { return false; }
STUB_EXPORT uint64_t SteamGameServer_GetSteamID(void) { return OFFLINE_STEAM_ID; }

// ---------------------------------------------------------------------------
// ISteamUser flat C API (both SteamAPI_ISteamUser_* and CSteamworks ISteamUser_*)
// ---------------------------------------------------------------------------
STUB_EXPORT bool SteamAPI_ISteamUser_BLoggedOn(void *self) { (void)self; return true; }
STUB_EXPORT uint64_t SteamAPI_ISteamUser_GetSteamID(void *self) { (void)self; return OFFLINE_STEAM_ID; }
STUB_EXPORT int SteamAPI_ISteamUser_GetPlayerSteamLevel(void *self) { (void)self; return 1; }
STUB_EXPORT bool SteamAPI_ISteamUser_BIsBehindNAT(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamUser_GetUserDataFolder(void *self, char *pchBuffer, int cubBuffer) {
    (void)self;
    if (!pchBuffer || cubBuffer <= 0) return false;
    const char *home = getenv("HOME");
    if (home && *home) {
        snprintf(pchBuffer, (size_t)cubBuffer, "%s", home);
        return true;
    }
    return getcwd(pchBuffer, (size_t)cubBuffer) != NULL;
}
STUB_EXPORT uint32_t SteamAPI_ISteamUser_GetAuthSessionTicket(void *self, void *pTicket, int cbMaxTicket, uint32_t *pcbTicket, const void *pSteamNetworkingIdentity) {
    (void)self; (void)pTicket; (void)cbMaxTicket; (void)pSteamNetworkingIdentity;
    if (pcbTicket) *pcbTicket = 0;
    return 1;
}
STUB_EXPORT void SteamAPI_ISteamUser_CancelAuthTicket(void *self, uint32_t hAuthTicket) { (void)self; (void)hAuthTicket; }
STUB_EXPORT bool ISteamUser_BLoggedOn(void) { return true; }
STUB_EXPORT uint64_t ISteamUser_GetSteamID(void) { return OFFLINE_STEAM_ID; }

// ---------------------------------------------------------------------------
// ISteamUserStats flat C API
// ---------------------------------------------------------------------------
STUB_EXPORT bool SteamAPI_ISteamUserStats_RequestCurrentStats(void *self) { (void)self; return true; }
STUB_EXPORT bool SteamAPI_ISteamUserStats_StoreStats(void *self) { (void)self; return true; }
STUB_EXPORT bool SteamAPI_ISteamUserStats_GetStatInt32(void *self, const char *pchName, int32_t *pData) {
    (void)self; (void)pchName;
    if (pData) *pData = 0;
    return true;
}
STUB_EXPORT bool SteamAPI_ISteamUserStats_GetStatFloat(void *self, const char *pchName, float *pData) {
    (void)self; (void)pchName;
    if (pData) *pData = 0.0f;
    return true;
}
STUB_EXPORT bool SteamAPI_ISteamUserStats_SetStatInt32(void *self, const char *pchName, int32_t nData) {
    (void)self; (void)pchName; (void)nData;
    return true;
}
STUB_EXPORT bool SteamAPI_ISteamUserStats_SetStatFloat(void *self, const char *pchName, float fData) {
    (void)self; (void)pchName; (void)fData;
    return true;
}
STUB_EXPORT bool SteamAPI_ISteamUserStats_GetAchievement(void *self, const char *pchName, bool *pbAchieved) {
    (void)self; (void)pchName;
    if (pbAchieved) *pbAchieved = false;
    return true;
}
STUB_EXPORT bool SteamAPI_ISteamUserStats_SetAchievement(void *self, const char *pchName) { (void)self; (void)pchName; return true; }
STUB_EXPORT bool SteamAPI_ISteamUserStats_ClearAchievement(void *self, const char *pchName) { (void)self; (void)pchName; return true; }
STUB_EXPORT uint32_t SteamAPI_ISteamUserStats_GetNumAchievements(void *self) { (void)self; return 0; }
STUB_EXPORT const char *SteamAPI_ISteamUserStats_GetAchievementName(void *self, uint32_t iAchievement) { (void)self; (void)iAchievement; return ""; }
STUB_EXPORT bool SteamAPI_ISteamUserStats_IndicateAchievementProgress(void *self, const char *pchName, uint32_t nCurProgress, uint32_t nMaxProgress) {
    (void)self; (void)pchName; (void)nCurProgress; (void)nMaxProgress;
    return true;
}
STUB_EXPORT bool SteamAPI_ISteamUserStats_ResetAllStats(void *self, bool bAchievementsToo) { (void)self; (void)bAchievementsToo; return true; }
STUB_EXPORT SteamAPICall_t SteamAPI_ISteamUserStats_FindLeaderboard(void *self, const char *pchLeaderboardName) {
    (void)self; (void)pchLeaderboardName;
    return 1;
}
STUB_EXPORT SteamAPICall_t SteamAPI_ISteamUserStats_FindOrCreateLeaderboard(void *self, const char *pchLeaderboardName, int eLeaderboardSortMethod, int eLeaderboardDisplayType) {
    (void)self; (void)pchLeaderboardName; (void)eLeaderboardSortMethod; (void)eLeaderboardDisplayType;
    return 1;
}

// ---------------------------------------------------------------------------
// ISteamFriends flat C API
// ---------------------------------------------------------------------------
STUB_EXPORT const char *SteamAPI_ISteamFriends_GetPersonaName(void *self) { (void)self; return "Player"; }
STUB_EXPORT int SteamAPI_ISteamFriends_GetPersonaState(void *self) { (void)self; return 1; }
STUB_EXPORT int SteamAPI_ISteamFriends_GetFriendCount(void *self, int iFriendFlags) { (void)self; (void)iFriendFlags; return 0; }
STUB_EXPORT uint64_t SteamAPI_ISteamFriends_GetFriendByIndex(void *self, int iFriend, int iFriendFlags) { (void)self; (void)iFriend; (void)iFriendFlags; return 0; }
STUB_EXPORT bool SteamAPI_ISteamFriends_SetRichPresence(void *self, const char *pchKey, const char *pchValue) { (void)self; (void)pchKey; (void)pchValue; return true; }
STUB_EXPORT void SteamAPI_ISteamFriends_ClearRichPresence(void *self) { (void)self; }
STUB_EXPORT void SteamAPI_ISteamFriends_ActivateGameOverlay(void *self, const char *pchDialog) { (void)self; (void)pchDialog; }
STUB_EXPORT void SteamAPI_ISteamFriends_ActivateGameOverlayToWebPage(void *self, const char *pchURL, int eMode) { (void)self; (void)pchURL; (void)eMode; }
STUB_EXPORT const char *SteamAPI_ISteamFriends_GetFriendPersonaName(void *self, uint64_t steamIDFriend) { (void)self; (void)steamIDFriend; return "Player"; }

// ---------------------------------------------------------------------------
// ISteamApps flat C API
// ---------------------------------------------------------------------------
STUB_EXPORT bool SteamAPI_ISteamApps_BIsSubscribed(void *self) { (void)self; return true; }
STUB_EXPORT bool SteamAPI_ISteamApps_BIsLowViolence(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamApps_BIsCybercafe(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamApps_BIsVACBanned(void *self) { (void)self; return false; }
STUB_EXPORT const char *SteamAPI_ISteamApps_GetCurrentGameLanguage(void *self) { (void)self; return "english"; }
STUB_EXPORT const char *SteamAPI_ISteamApps_GetAvailableGameLanguages(void *self) { (void)self; return "english"; }
STUB_EXPORT bool SteamAPI_ISteamApps_BIsSubscribedApp(void *self, AppId_t appID) { (void)self; (void)appID; return true; }
STUB_EXPORT bool SteamAPI_ISteamApps_BIsDlcInstalled(void *self, AppId_t appID) { (void)self; (void)appID; return true; }
STUB_EXPORT uint64_t SteamAPI_ISteamApps_GetAppOwner(void *self) { (void)self; return OFFLINE_STEAM_ID; }
STUB_EXPORT int SteamAPI_ISteamApps_GetAppBuildId(void *self) { (void)self; return 1; }
STUB_EXPORT bool SteamAPI_ISteamApps_GetCurrentBetaName(void *self, char *pchName, int cchNameBufferSize) {
    (void)self;
    if (pchName && cchNameBufferSize > 0) pchName[0] = '\0';
    return false;
}
STUB_EXPORT uint32_t SteamAPI_ISteamApps_GetAppInstallDir(void *self, AppId_t appID, char *pchFolder, uint32_t cchFolderBufferSize) {
    (void)self; (void)appID;
    if (!pchFolder || cchFolderBufferSize == 0) return 0;
    if (!getcwd(pchFolder, cchFolderBufferSize)) {
        pchFolder[0] = '.';
        if (cchFolderBufferSize > 1) pchFolder[1] = '\0';
    }
    return (uint32_t)strlen(pchFolder);
}

// ---------------------------------------------------------------------------
// ISteamUtils flat C API
// ---------------------------------------------------------------------------
STUB_EXPORT uint32_t SteamAPI_ISteamUtils_GetAppID(void *self) { (void)self; return read_offline_appid(); }
STUB_EXPORT uint32_t SteamAPI_ISteamUtils_GetSecondsSinceAppActive(void *self) { (void)self; return 1; }
STUB_EXPORT uint32_t SteamAPI_ISteamUtils_GetSecondsSinceComputerActive(void *self) { (void)self; return 60; }
STUB_EXPORT int SteamAPI_ISteamUtils_GetConnectedUniverse(void *self) { (void)self; return 1; } // k_EUniversePublic
STUB_EXPORT uint32_t SteamAPI_ISteamUtils_GetServerRealTime(void *self) { (void)self; return (uint32_t)time(NULL); }
STUB_EXPORT const char *SteamAPI_ISteamUtils_GetIPCountry(void *self) { (void)self; return "US"; }
STUB_EXPORT bool SteamAPI_ISteamUtils_IsOverlayEnabled(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamUtils_BOverlayNeedsPresent(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamUtils_IsSteamInBigPictureMode(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamUtils_IsSteamRunningOnSteamDeck(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamUtils_IsAPICallCompleted(void *self, SteamAPICall_t hSteamAPICall, bool *pbFailed) {
    (void)self; (void)hSteamAPICall;
    if (pbFailed) *pbFailed = false;
    return true;
}
STUB_EXPORT bool SteamAPI_ISteamUtils_GetAPICallResult(void *self, SteamAPICall_t hSteamAPICall, void *pCallback, int cubCallback, int iCallbackExpected, bool *pbFailed) {
    (void)self; (void)hSteamAPICall; (void)pCallback; (void)cubCallback; (void)iCallbackExpected;
    if (pbFailed) *pbFailed = true;
    return false;
}
STUB_EXPORT void SteamAPI_ISteamUtils_SetOverlayNotificationPosition(void *self, int eNotificationPosition) { (void)self; (void)eNotificationPosition; }
STUB_EXPORT bool SteamAPI_ISteamUtils_ShowGamepadTextInput(void *self, int eInputMode, int eLineInputMode, const char *pchDescription, uint32_t unCharMax, const char *pchExistingText) {
    (void)self; (void)eInputMode; (void)eLineInputMode; (void)pchDescription; (void)unCharMax; (void)pchExistingText;
    return false;
}

// ---------------------------------------------------------------------------
// ISteamRemoteStorage flat C API
// ---------------------------------------------------------------------------
STUB_EXPORT bool SteamAPI_ISteamRemoteStorage_IsCloudEnabledForAccount(void *self) { (void)self; return false; }
STUB_EXPORT bool SteamAPI_ISteamRemoteStorage_IsCloudEnabledForApp(void *self) { (void)self; return false; }
STUB_EXPORT int32_t SteamAPI_ISteamRemoteStorage_GetFileCount(void *self) { (void)self; return 0; }
STUB_EXPORT const char *SteamAPI_ISteamRemoteStorage_GetFileNameAndSize(void *self, int iFile, int32_t *pnFileSizeInBytes) {
    (void)self; (void)iFile;
    if (pnFileSizeInBytes) *pnFileSizeInBytes = 0;
    return "";
}
STUB_EXPORT bool SteamAPI_ISteamRemoteStorage_FileExists(void *self, const char *pchFile) { (void)self; (void)pchFile; return false; }
STUB_EXPORT int32_t SteamAPI_ISteamRemoteStorage_FileRead(void *self, const char *pchFile, void *pvData, int32_t cubDataToRead) {
    (void)self; (void)pchFile; (void)pvData; (void)cubDataToRead;
    return 0;
}
STUB_EXPORT bool SteamAPI_ISteamRemoteStorage_FileWrite(void *self, const char *pchFile, const void *pvData, int32_t cubData) {
    (void)self; (void)pchFile; (void)pvData; (void)cubData;
    return false;
}
STUB_EXPORT bool SteamAPI_ISteamRemoteStorage_FileDelete(void *self, const char *pchFile) { (void)self; (void)pchFile; return false; }
STUB_EXPORT int32_t SteamAPI_ISteamRemoteStorage_GetFileSize(void *self, const char *pchFile) { (void)self; (void)pchFile; return 0; }
STUB_EXPORT bool SteamAPI_ISteamRemoteStorage_GetQuota(void *self, uint64_t *pnTotalBytes, uint64_t *puAvailableBytes) {
    (void)self;
    if (pnTotalBytes) *pnTotalBytes = 1024ULL * 1024ULL * 1024ULL;
    if (puAvailableBytes) *puAvailableBytes = 1024ULL * 1024ULL * 1024ULL;
    return true;
}

// ---------------------------------------------------------------------------
// ISteamInput / ISteamController flat C API
// ---------------------------------------------------------------------------
STUB_EXPORT bool SteamAPI_ISteamInput_Init(void *self, bool bExplicitlyCallRunFrame) { (void)self; (void)bExplicitlyCallRunFrame; return true; }
STUB_EXPORT bool SteamAPI_ISteamInput_Shutdown(void *self) { (void)self; return true; }
STUB_EXPORT void SteamAPI_ISteamInput_RunFrame(void *self, bool bReservedValue) { (void)self; (void)bReservedValue; }
STUB_EXPORT int SteamAPI_ISteamInput_GetConnectedControllers(void *self, uint64_t *handlesOut) { (void)self; (void)handlesOut; return 0; }
STUB_EXPORT uint64_t SteamAPI_ISteamInput_GetActionSetHandle(void *self, const char *pszActionSetName) { (void)self; (void)pszActionSetName; return 0; }
STUB_EXPORT uint64_t SteamAPI_ISteamInput_GetDigitalActionHandle(void *self, const char *pszActionName) { (void)self; (void)pszActionName; return 0; }
STUB_EXPORT uint64_t SteamAPI_ISteamInput_GetAnalogActionHandle(void *self, const char *pszActionName) { (void)self; (void)pszActionName; return 0; }
STUB_EXPORT bool SteamAPI_ISteamController_Init(void *self) { (void)self; return true; }
STUB_EXPORT bool SteamAPI_ISteamController_Shutdown(void *self) { (void)self; return true; }
STUB_EXPORT void SteamAPI_ISteamController_RunFrame(void *self) { (void)self; }
STUB_EXPORT int SteamAPI_ISteamController_GetConnectedControllers(void *self, uint64_t *handlesOut) { (void)self; (void)handlesOut; return 0; }

// ---------------------------------------------------------------------------
// ISteamMatchmaking / ISteamNetworking / ISteamUGC offline safe defaults
// ---------------------------------------------------------------------------
STUB_EXPORT int SteamAPI_ISteamMatchmaking_GetNumLobbyMembers(void *self, uint64_t steamIDLobby) { (void)self; (void)steamIDLobby; return 0; }
STUB_EXPORT SteamAPICall_t SteamAPI_ISteamMatchmaking_RequestLobbyList(void *self) { (void)self; return 0; }
STUB_EXPORT SteamAPICall_t SteamAPI_ISteamMatchmaking_CreateLobby(void *self, int eLobbyType, int cMaxMembers) { (void)self; (void)eLobbyType; (void)cMaxMembers; return 0; }
STUB_EXPORT SteamAPICall_t SteamAPI_ISteamMatchmaking_JoinLobby(void *self, uint64_t steamIDLobby) { (void)self; (void)steamIDLobby; return 0; }
STUB_EXPORT void SteamAPI_ISteamMatchmaking_LeaveLobby(void *self, uint64_t steamIDLobby) { (void)self; (void)steamIDLobby; }

STUB_EXPORT bool SteamAPI_ISteamNetworking_SendP2PPacket(void *self, uint64_t steamIDRemote, const void *pubData, uint32_t cubData, int eP2PSendType, int nChannel) {
    (void)self; (void)steamIDRemote; (void)pubData; (void)cubData; (void)eP2PSendType; (void)nChannel;
    return false;
}
STUB_EXPORT bool SteamAPI_ISteamNetworking_IsP2PPacketAvailable(void *self, uint32_t *pcubMsgSize, int nChannel) {
    (void)self; (void)nChannel;
    if (pcubMsgSize) *pcubMsgSize = 0;
    return false;
}
STUB_EXPORT bool SteamAPI_ISteamNetworking_ReadP2PPacket(void *self, void *pubDest, uint32_t cubDest, uint32_t *pcubMsgSize, uint64_t *psteamIDRemote, int nChannel) {
    (void)self; (void)pubDest; (void)cubDest; (void)psteamIDRemote; (void)nChannel;
    if (pcubMsgSize) *pcubMsgSize = 0;
    return false;
}

STUB_EXPORT uint32_t SteamAPI_ISteamUGC_GetNumSubscribedItems(void *self) { (void)self; return 0; }
STUB_EXPORT uint32_t SteamAPI_ISteamUGC_GetSubscribedItems(void *self, uint64_t *pvecPublishedFileID, uint32_t cMaxEntries) {
    (void)self; (void)pvecPublishedFileID; (void)cMaxEntries;
    return 0;
}
STUB_EXPORT uint32_t SteamAPI_ISteamUGC_GetItemState(void *self, uint64_t nPublishedFileID) { (void)self; (void)nPublishedFileID; return 0; }
