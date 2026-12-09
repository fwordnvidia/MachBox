#import "lan_import.h"
#import "selfsign.h"
#import "cloud_saves.h"
#import "mc_i18n.h"
#import "ui_components.h"

#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <signal.h>
#import <sys/socket.h>
#import <unistd.h>

NSString *const MCLanServerDidImportNotification = @"MCLanServerDidImportNotification";
NSString *const MCLanServerStateDidChangeNotification = @"MCLanServerStateDidChangeNotification";

extern BOOL MCExtractZip(NSString *zipPath, NSString *destDir, NSString **outErr);
extern void ShimEnhancerReloadSettings(void);
extern NSString *ShimEnhancerSummary(void);
extern NSDictionary *ShimGetAutoHDRTelemetry(void);
extern NSDictionary *ShimGetAudioTelemetry(void);
extern void ShimAudioReloadSettings(void);
extern NSDictionary *ShimGetHapticsTelemetry(void);
extern void ShimHapticsReloadSettings(void);
extern BOOL ShimPerfHUDIsEnabled(void);
extern void ShimPerfHUDSetEnabled(BOOL enabled);
extern BOOL ShimNS2IsEnabled(void);
extern void ShimNS2SetEnabled(BOOL enabled);
extern BOOL ShimNS2IsConnected(void);
extern NSString *ShimNS2BondHostAddress(void);
extern BOOL ShimNS2SetBondHostAddress(NSString *macOrEmpty);

static int gListenFd = -1;
static uint16_t gListenPort = 0;
static volatile BOOL gServerRunning = NO;
static dispatch_queue_t gAcceptQueue = nil;
static dispatch_queue_t gClientQueue = nil;

static NSString *MCAppSupportDirPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MacContainer"];
}

static NSString *MCGamesRootDirPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Games"];
}

NSString * _Nullable MCLanServerPrimaryIPv4(void) {
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) != 0) return nil;
    NSString *wifiIP = nil;
    NSString *fallbackIP = nil;
    for (struct ifaddrs *ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;
        char buf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) continue;
        NSString *name = [NSString stringWithUTF8String:ifa->ifa_name ?: ""];
        NSString *ip = [NSString stringWithUTF8String:buf];
        if (!ip.length || [ip hasPrefix:@"127."]) continue;
        if ([name isEqualToString:@"en0"]) {
            wifiIP = ip;
            break;
        }
        if ([name hasPrefix:@"en"] && !wifiIP) {
            wifiIP = ip;
        } else if (!fallbackIP) {
            fallbackIP = ip;
        }
    }
    freeifaddrs(ifaddr);
    return wifiIP ?: fallbackIP;
}

BOOL MCLanServerIsRunning(void) { return gServerRunning && gListenFd >= 0; }
uint16_t MCLanServerPort(void) { return gServerRunning ? gListenPort : 0; }

NSString * _Nullable MCLanServerURLString(void) {
    if (!MCLanServerIsRunning()) return nil;
    NSString *ip = MCLanServerPrimaryIPv4() ?: @"127.0.0.1";
    return [NSString stringWithFormat:@"http://%@:%u/", ip, gListenPort];
}

static void MCWriteAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n <= 0) break;
        sent += (size_t)n;
    }
}

static void MCSendHTTPResponse(int fd, int code, const char *status, const char *ctype, NSData *body) {
    NSMutableString *hdr = [NSMutableString stringWithFormat:
        @"HTTP/1.1 %d %s\r\n"
         "Content-Type: %s\r\n"
         "Content-Length: %lu\r\n"
         "Access-Control-Allow-Origin: *\r\n"
         "Access-Control-Allow-Headers: Content-Type, X-Filename, X-P12-Password, X-Base-Hash, X-Source-Device\r\n"
         "Connection: close\r\n\r\n",
        code, status, ctype, (unsigned long)body.length];
    NSData *hdrData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    MCWriteAll(fd, hdrData.bytes, hdrData.length);
    if (body.length) MCWriteAll(fd, body.bytes, body.length);
}

static void MCSendJSON(int fd, int code, NSDictionary *obj) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingPrettyPrinted error:nil]
        ?: [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    MCSendHTTPResponse(fd, code, code == 200 ? "OK" : (code == 400 ? "Bad Request" : "Internal Server Error"),
                       "application/json; charset=utf-8", json);
}

static NSDictionary *MCQueryParams(NSString *rawPath) {
    NSMutableDictionary *q = [NSMutableDictionary new];
    NSRange r = [rawPath rangeOfString:@"?"];
    if (r.location == NSNotFound) return q;
    NSString *qs = [rawPath substringFromIndex:r.location + 1];
    for (NSString *pair in [qs componentsSeparatedByString:@"&"]) {
        NSArray<NSString *> *kv = [pair componentsSeparatedByString:@"="];
        if (kv.count >= 2) {
            NSString *k = [kv[0] stringByRemovingPercentEncoding] ?: kv[0];
            NSString *v = [[kv subarrayWithRange:NSMakeRange(1, kv.count - 1)] componentsJoinedByString:@"="];
            q[k] = [v stringByRemovingPercentEncoding] ?: v;
        }
    }
    return q;
}

static NSString *MCStripQuery(NSString *rawPath) {
    NSRange r = [rawPath rangeOfString:@"?"];
    return (r.location == NSNotFound) ? rawPath : [rawPath substringToIndex:r.location];
}

static NSDictionary *MCBuildStatusPayload(void) {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    char team[64] = {0}, appid[256] = {0}, sTeam[64] = {0}, sCN[128] = {0};
    mc_read_profile_team(bundlePath.fileSystemRepresentation, team, sizeof(team));
    mc_read_profile_appid(bundlePath.fileSystemRepresentation, appid, sizeof(appid));

    SecKeyRef k = NULL;
    CFArrayRef ch = NULL;
    BOOL hasCert = (mc_load_saved_identity(MCAppSupportDirPath().fileSystemRepresentation,
                                           &k, &ch, sTeam, sizeof(sTeam), sCN, sizeof(sCN)) == 0);
    if (k) CFRelease(k);
    if (ch) CFRelease(ch);
    int certMatches = hasCert
        ? mc_profile_trusts_cert(bundlePath.fileSystemRepresentation,
                                 MCAppSupportDirPath().fileSystemRepresentation)
        : -1;

    NSMutableArray *games = [NSMutableArray new];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gamesRoot = MCGamesRootDirPath();
    for (NSString *sub in ([fm contentsOfDirectoryAtPath:gamesRoot error:nil] ?: @[])) {
        NSString *subDir = [gamesRoot stringByAppendingPathComponent:sub];
        NSString *mPath = [subDir stringByAppendingPathComponent:@"game_manifest.json"];
        if (![fm fileExistsAtPath:mPath]) {
            mPath = [subDir stringByAppendingPathComponent:@"manifest.json"];
        }
        NSData *mData = [NSData dataWithContentsOfFile:mPath];
        NSDictionary *man = mData ? [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil] : nil;
        if (![man isKindOfClass:NSDictionary.class]) continue;
        [games addObject:@{
            @"id": man[@"id"] ?: sub,
            @"name": man[@"name"] ?: sub,
            @"signed_team": man[@"signed_team"] ?: @""
        }];
    }

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSDictionary *updSnap = MCCachedUpdateSnapshot();
    NSString *devName = @"MachBox iOS";
#if TARGET_OS_IPHONE
    devName = UIDevice.currentDevice.name ?: devName;
#endif
    return @{
        @"ok": @YES,
        @"app_name": @"MachBox",
        @"device_name": devName,
        @"app_version": MCCurrentAppVersion(),
        @"release_channel": MCReleaseChannel(),
        @"update_channel": MCUpdateChannel(),
        @"latest_version": updSnap[@"latest_version"] ?: @"",
        @"update_available": updSnap[@"update_available"] ?: @NO,
        @"service": @"MacContainerLAN",
        @"port": @(MCLanServerPort()),
        @"url": MCLanServerURLString() ?: @"",
        @"team": team[0] ? [NSString stringWithUTF8String:team] : @"",
        @"app_id": appid[0] ? [NSString stringWithUTF8String:appid] : @"",
        @"cert_loaded": @(hasCert),
        @"cert_matches_profile": @(certMatches == 1),
        @"cert_team": sTeam[0] ? [NSString stringWithUTF8String:sTeam] : @"",
        @"cert_cn": sCN[0] ? [NSString stringWithUTF8String:sCN] : @"",
        @"games_count": @(games.count),
        @"games": games,
        @"cloud_saves": MCCloudStatusSummary(),
        @"enhancer": ShimEnhancerSummary() ?: @"",
        @"upscale": [ud objectForKey:@"MCUpscaleMode"] ? [ud stringForKey:@"MCUpscaleMode"] : @"auto",
        @"sharpness": [ud objectForKey:@"MCSharpnessMode"] ? [ud stringForKey:@"MCSharpnessMode"] : @"medium",
        @"temporal_passthrough": @([ud objectForKey:@"MCNativeMetalFXPassthrough"] ? [ud boolForKey:@"MCNativeMetalFXPassthrough"] : YES),
        @"frame_cap": [ud stringForKey:@"MCFrameCap"] ?: @"auto",
        @"frame_gen": [ud stringForKey:@"MCFrameGenMode"] ?: @"off",
        @"auto_hdr": [ud objectForKey:@"MCAutoHDRMode"] ? [ud stringForKey:@"MCAutoHDRMode"] : ([(ShimGetAutoHDRTelemetry() ?: @{})[@"mode"] isKindOfClass:NSString.class] ? (ShimGetAutoHDRTelemetry() ?: @{})[@"mode"] : @"pumbo"),
        @"deband": [ud objectForKey:@"MCDebandMode"] ? [ud stringForKey:@"MCDebandMode"] : MCDefaultExperimentalModeForKey(@"MCDebandMode"),
        @"ext_mirror": [ud objectForKey:@"MCExternalMirrorMode"] ? [ud stringForKey:@"MCExternalMirrorMode"] : @"tv_only",
        @"spatial_audio": [ud objectForKey:@"MCSpatialAudioMode"] ? [ud stringForKey:@"MCSpatialAudioMode"] : MCDefaultExperimentalModeForKey(@"MCSpatialAudioMode"),
        @"head_tracking": @([ud objectForKey:@"MCHeadTrackingEnabled"] ? [ud boolForKey:@"MCHeadTrackingEnabled"] : NO),
        @"haptics_mode": [ud objectForKey:@"MCHapticsMode"] ? [ud stringForKey:@"MCHapticsMode"] : MCDefaultExperimentalModeForKey(@"MCHapticsMode"),
        @"haptics_strength": [ud objectForKey:@"MCHapticsStrength"] ? [ud stringForKey:@"MCHapticsStrength"] : @"medium",
        @"hdr_telemetry": ShimGetAutoHDRTelemetry() ?: @{},
        @"audio_telemetry": ShimGetAudioTelemetry() ?: @{},
        @"haptics_telemetry": ShimGetHapticsTelemetry() ?: @{},
        @"perf_hud": @(ShimPerfHUDIsEnabled()),
        @"ns2_enabled": @(ShimNS2IsEnabled()),
        @"ns2_connected": @(ShimNS2IsConnected()),
        @"ns2_bond_host": ShimNS2BondHostAddress() ?: @""
    };
}

static NSString *MCHtmlDashboard(void) {
    NSString *tpl =
@"<!doctype html><html lang='en'><head><meta charset='utf-8'>"
 "<meta name='viewport' content='width=device-width,initial-scale=1'>"
 "<title data-i18n='title'>MachBox LAN Companion</title>"
 "<style>"
 "body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;background:#11141b;color:#eef2f7;margin:0;padding:20px;}"
 ".wrap{max-width:740px;margin:0 auto;}"
 ".card{background:#1b202b;border:1px solid #2b3344;border-radius:14px;padding:18px;margin-bottom:16px;}"
 ".head-row{display:flex;align-items:center;justify-content:space-between;gap:12px;}"
 ".lang-btn{width:auto;margin:0;padding:6px 12px;font-size:12px;background:#273042;border:1px solid #3c4862;color:#dce6f5;}"
 ".lang-btn:hover{background:#323d54;}"
 "h1{font-size:22px;margin:0 0 6px;} h2{font-size:16px;margin:0 0 10px;color:#7ee0d6;}"
 ".muted{color:#9aa7bd;font-size:13px;line-height:1.5;}"
 "input,select,button{font-size:14px;padding:10px 12px;border-radius:10px;border:1px solid #323c52;background:#10141c;color:#fff;width:100%;box-sizing:border-box;margin-top:8px;}"
 "button{background:#238b83;border:none;font-weight:600;cursor:pointer;margin-top:12px;} button:hover{background:#29a299;}"
 "pre{background:#0b0e14;padding:12px;border-radius:10px;overflow:auto;font-size:12px;color:#bfe8e2;}"
 ".row{display:grid;grid-template-columns:1fr 1fr;gap:10px;}"
 "</style></head><body><div class='wrap'>"
 "<div class='card'><div class='head-row'><h1 data-i18n='title'>MachBox LAN Companion</h1>"
 "<button class='lang-btn' id='langToggle' onclick='toggleLang()'>中文 / EN</button></div>"
 "<div class='muted' data-i18n='subtitle'>Push packed game bundles (.zip), .p12 signing certs, and graphics presets directly from Mac / Windows / Android without Xcode.</div>"
 "<pre id='status'>Loading...</pre></div>"
 "<div class='card'><h2 data-i18n='s1_title'>1. Import Packed Game (.zip)</h2>"
 "<div class='muted' data-i18n='s1_desc'>Choose a game archive packed with companion/maccontainer_companion.py or tools/pack_game.py.</div>"
 "<input type='file' id='gameZip' accept='.zip'>"
 "<button onclick='uploadGame()' data-i18n='s1_btn'>Upload & Extract to Device</button><div class='muted' id='gameMsg'></div></div>"
 "<div class='card'><h2 data-i18n='s2_title'>2. Import Signing Certificate (.p12)</h2>"
 "<div class='row'><input type='file' id='p12File' accept='.p12,.pfx'>"
 "<input type='password' id='p12Pass' data-i18n-ph='s2_ph' placeholder='Certificate password (optional)'></div>"
 "<button onclick='uploadP12()' data-i18n='s2_btn'>Import Certificate</button><div class='muted' id='p12Msg'></div></div>"
 "<div class='card'><h2 data-i18n='s3_title'>3. Graphics & Performance Presets</h2>"
 "<div class='row'><select id='upscale'>"
 "<option value='auto' data-i18n='u_auto'>Scale: Auto (Per-Device)</option>"
 "<option value='off' data-i18n='u_off'>Scale: Native 100%</option>"
 "<option value='quality'>Quality 75%</option>"
 "<option value='balanced'>Balanced 67%</option>"
 "<option value='performance'>Performance 50%</option></select>"
 "<select id='sharpness'>"
 "<option value='off' data-i18n='sh_off'>RCAS: Off</option>"
 "<option value='medium' data-i18n='sh_med'>RCAS: Medium (Scaled)</option>"
 "<option value='high' data-i18n='sh_hi'>RCAS: High (Global)</option></select></div>"
 "<div class='row'><select id='temporal_passthrough'>"
 "<option value='true' data-i18n='tp_on'>MFX-T Passthrough: Prefer Native</option>"
 "<option value='false' data-i18n='tp_off'>MFX-T Passthrough: Off</option></select>"
 "<select id='frame_cap'>"
 "<option value='auto' data-i18n='fc_auto'>Frame Cap: Auto (SoC)</option>"
 "<option value='30'>30 FPS</option><option value='60'>60 FPS</option>"
 "<option value='80'>80 FPS</option><option value='120'>120 FPS</option>"
 "<option value='0' data-i18n='fc_0'>Frame Cap: Unlimited</option></select></div>"
 "<div class='row'><select id='frame_gen'>"
 "<option value='off' data-i18n='fg_off'>Frame Gen: Off</option>"
 "<option value='2x' data-i18n='fg_2x'>Frame Gen: Optical Flow 2x</option></select>"
 "<select id='auto_hdr'>"
 "<option value='off' data-i18n='hdr_off'>Auto HDR: Off</option>"
 "<option value='nhdr' data-i18n='hdr_nhdr'>HDR: NHDR Pure</option>"
 "<option value='pumbo' data-i18n='hdr_pumbo'>HDR: Pumbo Balanced</option>"
 "<option value='bt2446a' data-i18n='hdr_bt'>HDR: BT.2446A Vivid</option></select></div>"
 "<div class='row'><select id='ext_mirror'>"
 "<option value='tv_only' data-i18n='ext_tv'>External: TV-Only (Recommended)</option>"
 "<option value='mirror' data-i18n='ext_mir'>External: Async Mirror</option>"
 "<option value='off' data-i18n='ext_off'>External: Off</option></select>"
 "<select id='deband'>"
 "<option value='off' data-i18n='db_off'>Debanding: Off</option>"
 "<option value='low' data-i18n='db_low'>Debanding: Low (Rec)</option>"
 "<option value='medium' data-i18n='db_med'>Debanding: Medium</option></select></div>"
 "<div class='row'><select id='spatial_audio'>"
 "<option value='auto' data-i18n='sa_auto'>Spatial Audio: Auto (Rec)</option>"
 "<option value='native' data-i18n='sa_nat'>Spatial Audio: Native 7.1</option>"
 "<option value='off' data-i18n='sa_off'>Spatial Audio: Off (2.0)</option></select>"
 "<select id='head_tracking'>"
 "<option value='false' data-i18n='ht_off'>Head Tracking: Off (Fixed)</option>"
 "<option value='true' data-i18n='ht_on'>Head Tracking: On</option></select></div>"
 "<div class='row'><select id='haptics_mode'>"
 "<option value='auto' data-i18n='hp_auto'>Haptics: Auto (Rec)</option>"
 "<option value='native' data-i18n='hp_nat'>Haptics: Native Rumble</option>"
 "<option value='audio' data-i18n='hp_aud'>Haptics: Audio Assist</option>"
 "<option value='off' data-i18n='hp_off'>Haptics: Off</option></select>"
 "<select id='haptics_strength'>"
 "<option value='low' data-i18n='hs_low'>Strength: Low</option>"
 "<option value='medium' data-i18n='hs_med'>Strength: Med (Rec)</option>"
 "<option value='high' data-i18n='hs_hi'>Strength: High</option></select></div>"
 "<div class='row'><select id='perf_hud'>"
 "<option value='true' data-i18n='hud_on'>PerfHUD: On</option>"
 "<option value='false' data-i18n='hud_off'>PerfHUD: Off</option></select><div></div></div>"
 "<button onclick='saveCfg()' data-i18n='s3_btn'>Apply to Device</button><div class='muted' id='cfgMsg'></div></div>"
 "</div><script>"
 "const DEF_LANG='__MC_DEF_LANG__';"
 "const I18N={"
 "zh:{title:'MachBox 局域网导入伴侣',subtitle:'支持 Mac / Windows / Android 浏览器免 Xcode 直接推送游戏包 (.zip)、签名证书 (.p12) 与画质设置。',"
 "s1_title:'1. 导入已打包游戏 (.zip)',s1_desc:'选择由 maccontainer_companion.py 或 pack_game.py 生成的游戏包压缩文件。',s1_btn:'上传并解压到设备',"
 "s2_title:'2. 导入签名证书 (.p12)',s2_ph:'证书密码（无密码可留空）',s2_btn:'导入证书',"
 "s3_title:'3. 画质与性能预设',s3_btn:'应用到设备',u_auto:'超分: 智能推荐 (按屏幕)',u_off:'超分: 原生',"
 "sh_off:'RCAS锐化: 关闭',sh_med:'RCAS锐化: 适中(超分)',sh_hi:'RCAS锐化: 清晰(全局)',"
 "tp_on:'时间超分透传: 优先原生(开)',tp_off:'时间超分透传: 关闭',fc_auto:'锁帧: 自动 (芯片感知)',fc_0:'锁帧: 不限',"
 "fg_off:'插帧: 关闭',fg_2x:'插帧: 光流 2×',hdr_off:'HDR: 关闭',hdr_nhdr:'HDR: NHDR 原味',hdr_pumbo:'HDR: Pumbo 均衡',hdr_bt:'HDR: BT.2446A 鲜明',"
 "db_off:'去色带: 关闭',db_low:'去色带: 低 (推荐)',db_med:'去色带: 中',"
 "sa_auto:'空间音频: 自动 7.1/HRTF (推荐)',sa_nat:'空间音频: 仅原生多声道',sa_off:'空间音频: 关闭 (2.0)',ht_off:'头部追踪: 关闭 (固定声场)',ht_on:'头部追踪: 开启',"
 "hp_auto:'Taptic触感: 自动 (推荐)',hp_nat:'Taptic触感: 仅原生震动',hp_aud:'Taptic触感: 音频辅助',hp_off:'Taptic触感: 关闭',"
 "hs_low:'触感强度: 弱 (55%)',hs_med:'触感强度: 中 (85% 推荐)',hs_hi:'触感强度: 强 (100%)',"
 "ext_tv:'外屏: 电视独占 (推荐)',ext_mir:'外屏: 镜像外屏 (双屏)',ext_off:'外屏: 关闭',hud_on:'性能 HUD: 开启',hud_off:'性能 HUD: 关闭',"
 "uploading:'上传中',imported:'导入成功: ',failed:'失败: ',importing:'导入中...',cert_ok:'证书已加载: ',saved:'已保存',btn:'English'},"
 "en:{title:'MachBox LAN Companion',subtitle:'Push packed game bundles (.zip), .p12 signing certs, and graphics presets wirelessly from Mac / Windows / Android without Xcode.',"
 "s1_title:'1. Import Packed Game (.zip)',s1_desc:'Choose a game archive packed with companion/maccontainer_companion.py or tools/pack_game.py.',s1_btn:'Upload & Extract to Device',"
 "s2_title:'2. Import Signing Certificate (.p12)',s2_ph:'Certificate password (leave blank if none)',s2_btn:'Import Certificate',"
 "s3_title:'3. Graphics & Performance Presets',s3_btn:'Apply to Device',u_auto:'Scale: Auto (Per-Device)',u_off:'Scale: Native 100%',"
 "sh_off:'RCAS: Off',sh_med:'RCAS: Medium (Scaled)',sh_hi:'RCAS: High (Global)',"
 "tp_on:'MFX-T Passthrough: Prefer Native',tp_off:'MFX-T Passthrough: Off',fc_auto:'Frame Cap: Auto (SoC)',fc_0:'Frame Cap: Unlimited',"
 "fg_off:'Frame Gen: Off',fg_2x:'Frame Gen: Optical Flow 2x',hdr_off:'Auto HDR: Off',hdr_nhdr:'HDR: NHDR Pure',hdr_pumbo:'HDR: Pumbo Balanced',hdr_bt:'HDR: BT.2446A Vivid',"
 "db_off:'Debanding: Off',db_low:'Debanding: Low (Rec)',db_med:'Debanding: Medium',"
 "sa_auto:'Spatial Audio: Auto 7.1/HRTF (Rec)',sa_nat:'Spatial Audio: Native Only',sa_off:'Spatial Audio: Off (2.0)',ht_off:'Head Tracking: Off (Fixed)',ht_on:'Head Tracking: On',"
 "hp_auto:'Haptics: Auto (Rec)',hp_nat:'Haptics: Native Rumble',hp_aud:'Haptics: Audio Assist',hp_off:'Haptics: Off',"
 "hs_low:'Strength: Low',hs_med:'Strength: Med (Rec)',hs_hi:'Strength: High',"
 "ext_tv:'External: TV-Only (Recommended)',ext_mir:'External: Async Mirror',ext_off:'External: Off',hud_on:'PerfHUD: On',hud_off:'PerfHUD: Off',"
 "uploading:'Uploading',imported:'Imported: ',failed:'Failed: ',importing:'Importing...',cert_ok:'Certificate loaded: ',saved:'Saved',btn:'中文'}"
 "};"
 "let curLang=(localStorage.getItem('mc_web_lang')||DEF_LANG||'en');"
 "if(curLang!=='zh'&&curLang!=='en')curLang='en';"
 "function tr(k){return (I18N[curLang]&&I18N[curLang][k])||I18N.en[k]||k;}"
 "function applyLang(){document.documentElement.lang=(curLang==='zh'?'zh-CN':'en');document.title=tr('title');"
 "document.querySelectorAll('[data-i18n]').forEach(el=>{el.textContent=tr(el.getAttribute('data-i18n'));});"
 "document.querySelectorAll('[data-i18n-ph]').forEach(el=>{el.placeholder=tr(el.getAttribute('data-i18n-ph'));});"
 "document.getElementById('langToggle').textContent=tr('btn');}"
 "function toggleLang(){curLang=(curLang==='zh'?'en':'zh');localStorage.setItem('mc_web_lang',curLang);applyLang();}"
 "async function refresh(){const r=await fetch('/api/status');const j=await r.json();"
 "document.getElementById('status').textContent=JSON.stringify(j,null,2);"
 "document.getElementById('upscale').value=j.upscale||'auto';"
 "document.getElementById('sharpness').value=j.sharpness||'medium';"
 "document.getElementById('temporal_passthrough').value=(j.temporal_passthrough===false)?'false':'true';"
 "document.getElementById('frame_cap').value=j.frame_cap||'auto';"
 "document.getElementById('frame_gen').value=j.frame_gen||'off';"
 "let h=j.auto_hdr||'pumbo';if(h==='soft')h='nhdr';else if(h==='standard'||h==='on'||h==='1')h='pumbo';else if(h==='vivid')h='bt2446a';"
 "document.getElementById('auto_hdr').value=h;"
 "document.getElementById('deband').value=j.deband||'low';"
 "document.getElementById('ext_mirror').value=(j.ext_mirror==='on'?'mirror':(j.ext_mirror||'tv_only'));"
 "document.getElementById('spatial_audio').value=j.spatial_audio||'auto';"
 "document.getElementById('head_tracking').value=j.head_tracking?'true':'false';"
 "document.getElementById('haptics_mode').value=j.haptics_mode||'auto';"
 "document.getElementById('haptics_strength').value=j.haptics_strength||'medium';"
 "document.getElementById('perf_hud').value=j.perf_hud?'true':'false';}"
 "async function uploadGame(){const f=document.getElementById('gameZip').files[0];if(!f)return;"
 "const m=document.getElementById('gameMsg');m.textContent=tr('uploading')+' ('+Math.round(f.size/1048576)+' MB)...';"
 "const r=await fetch('/api/import/game?filename='+encodeURIComponent(f.name),{method:'POST',headers:{'Content-Type':'application/octet-stream','X-Filename':encodeURIComponent(f.name)},body:f});"
 "const j=await r.json();m.textContent=j.ok?(tr('imported')+j.game_id):(tr('failed')+j.error);refresh();}"
 "async function uploadP12(){const f=document.getElementById('p12File').files[0];if(!f)return;"
 "const pw=document.getElementById('p12Pass').value||'';"
 "const m=document.getElementById('p12Msg');m.textContent=tr('importing');"
 "const r=await fetch('/api/import/p12',{method:'POST',headers:{'Content-Type':'application/octet-stream','X-P12-Password':pw},body:f});"
 "const j=await r.json();m.textContent=j.ok?(tr('cert_ok')+j.team):(tr('failed')+j.error);refresh();}"
 "async function saveCfg(){const body={upscale:document.getElementById('upscale').value,sharpness:document.getElementById('sharpness').value,temporal_passthrough:document.getElementById('temporal_passthrough').value==='true',frame_cap:document.getElementById('frame_cap').value,frame_gen:document.getElementById('frame_gen').value,auto_hdr:document.getElementById('auto_hdr').value,deband:document.getElementById('deband').value,ext_mirror:document.getElementById('ext_mirror').value,spatial_audio:document.getElementById('spatial_audio').value,head_tracking:document.getElementById('head_tracking').value==='true',haptics_mode:document.getElementById('haptics_mode').value,haptics_strength:document.getElementById('haptics_strength').value,perf_hud:document.getElementById('perf_hud').value==='true'};"
 "const r=await fetch('/api/config',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});"
 "const j=await r.json();document.getElementById('cfgMsg').textContent=j.ok?tr('saved'):tr('failed');refresh();}"
 "applyLang();refresh();</script></body></html>";
    return [tpl stringByReplacingOccurrencesOfString:@"__MC_DEF_LANG__" withString:(MCIsChineseUI() ? @"zh" : @"en")];
}

// Drain exact Content-Length bytes into a temp file, unwrapping multipart/form-data if present.
static NSString * _Nullable MCStreamRequestBodyToTempFile(int fd,
                                                          NSData *initialBodyChunk,
                                                          NSUInteger contentLength,
                                                          NSString *contentType,
                                                          NSError **outError) {
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"mc_upload_%@.bin", NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createFileAtPath:tmpPath contents:nil attributes:nil];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:tmpPath];
    if (!fh) return nil;

    NSUInteger remaining = contentLength;
    if (initialBodyChunk.length) {
        NSUInteger take = MIN(initialBodyChunk.length, remaining);
        if (take > 0) {
            [fh writeData:[initialBodyChunk subdataWithRange:NSMakeRange(0, take)]];
            remaining -= take;
        }
    }

    uint8_t buf[65536];
    while (remaining > 0) {
        size_t want = MIN(sizeof(buf), remaining);
        ssize_t n = recv(fd, buf, want, 0);
        if (n <= 0) {
            [fh closeFile];
            [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
            if (outError) {
                *outError = [NSError errorWithDomain:@"MCLanImport" code:1
                                            userInfo:@{NSLocalizedDescriptionKey: MCLoc(@"客户端上传提前断开", @"Client disconnected mid-upload")}];
            }
            return nil;
        }
        [fh writeData:[NSData dataWithBytesNoCopy:buf length:(NSUInteger)n freeWhenDone:NO]];
        remaining -= (NSUInteger)n;
    }
    [fh closeFile];

    // If multipart/form-data, unwrap single part in-place to extract raw payload.
    NSString *lowerCT = contentType.lowercaseString;
    if ([lowerCT containsString:@"multipart/form-data"]) {
        NSRange bRange = [contentType rangeOfString:@"boundary=" options:NSCaseInsensitiveSearch];
        if (bRange.location != NSNotFound) {
            NSString *boundary = [[contentType substringFromIndex:NSMaxRange(bRange)]
                                  stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\" ;"]];
            NSFileHandle *rfh = [NSFileHandle fileHandleForReadingAtPath:tmpPath];
            unsigned long long fileSize = [rfh seekToEndOfFile];
            [rfh seekToFileOffset:0];
            NSData *head = [rfh readDataOfLength:(NSUInteger)MIN((unsigned long long)8192, fileSize)];
            [rfh closeFile];
            NSData *hdrSep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
            NSRange sepRange = [head rangeOfData:hdrSep options:0 range:NSMakeRange(0, head.length)];
            if (sepRange.location != NSNotFound) {
                NSUInteger payloadStart = NSMaxRange(sepRange);
                NSData *endMarker = [[NSString stringWithFormat:@"\r\n--%@", boundary] dataUsingEncoding:NSUTF8StringEncoding];
                NSFileHandle *tfh = [NSFileHandle fileHandleForReadingAtPath:tmpPath];
                unsigned long long tailScanStart = fileSize > (unsigned long long)(endMarker.length + 512)
                    ? fileSize - (unsigned long long)(endMarker.length + 512) : payloadStart;
                [tfh seekToFileOffset:tailScanStart];
                NSData *tailData = [tfh readDataToEndOfFile];
                [tfh closeFile];
                NSRange endRange = [tailData rangeOfData:endMarker options:NSDataSearchBackwards range:NSMakeRange(0, tailData.length)];
                unsigned long long payloadEnd = (endRange.location != NSNotFound)
                    ? (tailScanStart + endRange.location)
                    : fileSize;
                if (payloadEnd >= payloadStart) {
                    NSString *cleanPath = [tmpPath stringByAppendingString:@".clean"];
                    [NSFileManager.defaultManager createFileAtPath:cleanPath contents:nil attributes:nil];
                    NSFileHandle *inF = [NSFileHandle fileHandleForReadingAtPath:tmpPath];
                    NSFileHandle *outF = [NSFileHandle fileHandleForWritingAtPath:cleanPath];
                    [inF seekToFileOffset:payloadStart];
                    unsigned long long left = payloadEnd - payloadStart;
                    while (left > 0) {
                        NSData *chunk = [inF readDataOfLength:(NSUInteger)MIN((unsigned long long)65536, left)];
                        if (!chunk.length) break;
                        [outF writeData:chunk];
                        left -= chunk.length;
                    }
                    [inF closeFile];
                    [outF closeFile];
                    [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                    return cleanPath;
                }
            }
        }
    }
    return tmpPath;
}

static BOOL MCValidateChildGamePath(NSString *rawId, NSString **outGameId, NSString **outDestDir) {
    if (![rawId isKindOfClass:NSString.class]) return NO;
    NSString *gid = [rawId stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!gid.length || [gid isEqualToString:@"."] || [gid isEqualToString:@".."] ||
        [gid containsString:@"/"] || [gid containsString:@"\\"] || [gid containsString:@".."] ||
        [gid containsString:@"\0"]) {
        return NO;
    }
    NSString *gamesRoot = [MCGamesRootDirPath() stringByStandardizingPath];
    NSString *rootPrefix = [gamesRoot hasSuffix:@"/"] ? gamesRoot : [gamesRoot stringByAppendingString:@"/"];
    NSString *destDir = [[gamesRoot stringByAppendingPathComponent:gid] stringByStandardizingPath];
    if (![destDir hasPrefix:rootPrefix] || [destDir isEqualToString:gamesRoot]) {
        return NO;
    }
    if (outGameId) *outGameId = gid;
    if (outDestDir) *outDestDir = destDir;
    return YES;
}

static void MCHandleImportGame(int fd, NSString *zipTempPath, NSDictionary *query, NSDictionary *headers) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *stageDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"mc_stage_%@", NSUUID.UUID.UUIDString]];
    NSString *unzipErr = nil;
    if (!MCExtractZip(zipTempPath, stageDir, &unzipErr)) {
        [fm removeItemAtPath:zipTempPath error:nil];
        [fm removeItemAtPath:stageDir error:nil];
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": unzipErr ?: MCLoc(@"ZIP 解压失败", @"ZIP extraction failed")});
        return;
    }
    [fm removeItemAtPath:zipTempPath error:nil];

    // Support both root game_manifest.json/manifest.json and single top-level folder <game>/game_manifest.json.
    NSString *srcRoot = stageDir;
    NSString *manifestPath = [stageDir stringByAppendingPathComponent:@"game_manifest.json"];
    if (![fm fileExistsAtPath:manifestPath]) {
        manifestPath = [stageDir stringByAppendingPathComponent:@"manifest.json"];
    }
    if (![fm fileExistsAtPath:manifestPath]) {
        for (NSString *sub in ([fm contentsOfDirectoryAtPath:stageDir error:nil] ?: @[])) {
            if ([sub hasPrefix:@"."] || [sub isEqualToString:@"__MACOSX"]) continue;
            NSString *subDir = [stageDir stringByAppendingPathComponent:sub];
            NSString *cand = [subDir stringByAppendingPathComponent:@"game_manifest.json"];
            if (![fm fileExistsAtPath:cand]) cand = [subDir stringByAppendingPathComponent:@"manifest.json"];
            if ([fm fileExistsAtPath:cand]) {
                srcRoot = subDir;
                manifestPath = cand;
                break;
            }
        }
    }

    NSData *mData = [NSData dataWithContentsOfFile:manifestPath];
    NSDictionary *manifest = mData ? [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil] : nil;
    if (![manifest isKindOfClass:NSDictionary.class]) {
        [fm removeItemAtPath:stageDir error:nil];
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"导入包缺少有效的 game_manifest.json", @"Package is missing valid game_manifest.json")});
        return;
    }

    NSString *hdrFile = [headers[@"x-filename"] stringByRemovingPercentEncoding] ?: headers[@"x-filename"];
    NSString *rawFilename = query[@"filename"] ?: hdrFile ?: @"";
    NSString *gameId = [manifest[@"id"] isKindOfClass:NSString.class] && [manifest[@"id"] length]
        ? manifest[@"id"] : (rawFilename.stringByDeletingPathExtension.length ? rawFilename.stringByDeletingPathExtension : @"imported_game");
    gameId = [gameId stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    gameId = [gameId stringByReplacingOccurrencesOfString:@"\\" withString:@"_"];
    gameId = [gameId stringByReplacingOccurrencesOfString:@".." withString:@"_"];
    if ([gameId isEqualToString:@"."]) gameId = @"imported_game";

    NSString *safeGameId = nil;
    NSString *destDir = nil;
    if (!MCValidateChildGamePath(gameId, &safeGameId, &destDir)) {
        [fm removeItemAtPath:stageDir error:nil];
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"无效的 game_id", @"Invalid game_id")});
        return;
    }
    gameId = safeGameId;

    NSString *gamesRoot = MCGamesRootDirPath();
    [fm createDirectoryAtPath:gamesRoot withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:destDir error:nil];
    NSError *mvErr = nil;
    if (![fm moveItemAtPath:srcRoot toPath:destDir error:&mvErr]) {
        [fm removeItemAtPath:stageDir error:nil];
        MCSendJSON(fd, 500, @{@"ok": @NO, @"error": mvErr.localizedDescription ?: MCLoc(@"移动游戏目录失败", @"Failed to move game directory")});
        return;
    }
    [fm removeItemAtPath:stageDir error:nil];

    // Auto re-sign if a signing certificate is available in container storage.
    NSInteger signedCount = 0;
    char hostTeam[64] = {0}, hostAppId[256] = {0}, why[256] = {0};
    mc_read_profile_team(NSBundle.mainBundle.bundlePath.fileSystemRepresentation, hostTeam, sizeof(hostTeam));
    mc_read_profile_appid(NSBundle.mainBundle.bundlePath.fileSystemRepresentation, hostAppId, sizeof(hostAppId));
    int sc = 0;
    if (mc_resign_game_dir(destDir.fileSystemRepresentation,
                           MCAppSupportDirPath().fileSystemRepresentation,
                           hostTeam,
                           hostAppId,
                           0,
                           &sc,
                           why,
                           sizeof(why)) == 0) {
        signedCount = sc;
        if (sc > 0 && hostTeam[0]) {
            NSString *destManPath = [destDir stringByAppendingPathComponent:@"game_manifest.json"];
            if (![fm fileExistsAtPath:destManPath]) {
                destManPath = [destDir stringByAppendingPathComponent:@"manifest.json"];
            }
            NSData *dmData = [NSData dataWithContentsOfFile:destManPath];
            NSDictionary *dmObj = dmData ? [NSJSONSerialization JSONObjectWithData:dmData options:0 error:nil] : nil;
            if ([dmObj isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *mut = [dmObj mutableCopy];
                mut[@"signed_team"] = [NSString stringWithUTF8String:hostTeam];
                NSData *outJson = [NSJSONSerialization dataWithJSONObject:mut options:NSJSONWritingPrettyPrinted error:nil];
                if (outJson) [outJson writeToFile:destManPath atomically:YES];
            }
        }
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCLanServerDidImportNotification
                                                            object:nil
                                                          userInfo:@{@"type": @"game", @"game_id": gameId}];
    });
    MCSendJSON(fd, 200, @{
        @"ok": @YES,
        @"game_id": gameId,
        @"name": manifest[@"name"] ?: gameId,
        @"resigned_files": @(signedCount)
    });
}

static void MCHandleImportP12(int fd, NSString *p12TempPath, NSDictionary *headers) {
    NSData *p12 = [NSData dataWithContentsOfFile:p12TempPath];
    [NSFileManager.defaultManager removeItemAtPath:p12TempPath error:nil];
    if (!p12.length) {
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"空证书文件", @"Empty certificate file")});
        return;
    }
    NSString *pw = headers[@"x-p12-password"] ?: @"";
    char team[64] = {0}, cn[128] = {0}, why[256] = {0};
    int rc = mc_p12_import(MCAppSupportDirPath().fileSystemRepresentation,
                           p12.bytes,
                           p12.length,
                           pw.UTF8String,
                           team, sizeof(team),
                           cn, sizeof(cn),
                           why, sizeof(why));
    if (rc != 0) {
        MCSendJSON(fd, 400, @{
            @"ok": @NO,
            @"need_password": @(rc == 1),
            @"error": why[0] ? [NSString stringWithUTF8String:why] : MCLoc(@"导入失败", @"Import failed")
        });
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCLanServerDidImportNotification
                                                            object:nil
                                                          userInfo:@{@"type": @"p12"}];
    });
    MCSendJSON(fd, 200, @{
        @"ok": @YES,
        @"team": [NSString stringWithUTF8String:team],
        @"cn": [NSString stringWithUTF8String:cn]
    });
}

static void MCHandleDeleteGame(int fd, NSString *bodyPath) {
    NSData *data = [NSData dataWithContentsOfFile:bodyPath];
    [NSFileManager.defaultManager removeItemAtPath:bodyPath error:nil];
    NSDictionary *obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSString *rawId = [obj[@"game_id"] isKindOfClass:NSString.class] ? obj[@"game_id"] : @"";
    NSString *gameId = nil;
    NSString *targetDir = nil;
    if (!MCValidateChildGamePath(rawId, &gameId, &targetDir)) {
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"无效的 game_id", @"Invalid game_id")});
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:targetDir]) {
        MCSendJSON(fd, 404, @{@"ok": @NO, @"error": MCLoc(@"游戏目录不存在", @"Game directory not found")});
        return;
    }
    NSError *err = nil;
    if (![fm removeItemAtPath:targetDir error:&err]) {
        MCSendJSON(fd, 500, @{@"ok": @NO, @"error": err.localizedDescription ?: MCLoc(@"删除失败", @"Delete failed")});
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCLanServerDidImportNotification
                                                            object:nil
                                                          userInfo:@{@"type": @"delete", @"game_id": gameId}];
    });
    MCSendJSON(fd, 200, @{@"ok": @YES, @"deleted": gameId});
}

static void MCHandleConfigPost(int fd, NSString *bodyPath) {
    NSData *data = [NSData dataWithContentsOfFile:bodyPath];
    [NSFileManager.defaultManager removeItemAtPath:bodyPath error:nil];
    NSDictionary *obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![obj isKindOfClass:NSDictionary.class]) {
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"无效 JSON", @"Invalid JSON")});
        return;
    }
    __block BOOL bondValid = YES;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if ([obj[@"ns2_bond_host"] isKindOfClass:NSString.class]) {
            if (!ShimNS2SetBondHostAddress(obj[@"ns2_bond_host"])) {
                bondValid = NO;
                return;
            }
        }
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        if ([obj[@"upscale"] isKindOfClass:NSString.class]) [ud setObject:obj[@"upscale"] forKey:@"MCUpscaleMode"];
        if ([obj[@"sharpness"] isKindOfClass:NSString.class]) [ud setObject:obj[@"sharpness"] forKey:@"MCSharpnessMode"];
        if (obj[@"temporal_passthrough"] != nil) [ud setBool:[obj[@"temporal_passthrough"] boolValue] forKey:@"MCNativeMetalFXPassthrough"];
        if (obj[@"frame_cap"]) [ud setObject:[NSString stringWithFormat:@"%@", obj[@"frame_cap"]] forKey:@"MCFrameCap"];
        if ([obj[@"frame_gen"] isKindOfClass:NSString.class]) [ud setObject:obj[@"frame_gen"] forKey:@"MCFrameGenMode"];
        if ([obj[@"auto_hdr"] isKindOfClass:NSString.class]) [ud setObject:obj[@"auto_hdr"] forKey:@"MCAutoHDRMode"];
        if ([obj[@"deband"] isKindOfClass:NSString.class]) [ud setObject:obj[@"deband"] forKey:@"MCDebandMode"];
        if ([obj[@"ext_mirror"] isKindOfClass:NSString.class]) [ud setObject:obj[@"ext_mirror"] forKey:@"MCExternalMirrorMode"];
        if ([obj[@"spatial_audio"] isKindOfClass:NSString.class]) [ud setObject:obj[@"spatial_audio"] forKey:@"MCSpatialAudioMode"];
        if (obj[@"head_tracking"] != nil) [ud setBool:[obj[@"head_tracking"] boolValue] forKey:@"MCHeadTrackingEnabled"];
        if ([obj[@"haptics_mode"] isKindOfClass:NSString.class]) [ud setObject:obj[@"haptics_mode"] forKey:@"MCHapticsMode"];
        if ([obj[@"haptics_strength"] isKindOfClass:NSString.class]) [ud setObject:obj[@"haptics_strength"] forKey:@"MCHapticsStrength"];
        if (obj[@"perf_hud"] != nil) ShimPerfHUDSetEnabled([obj[@"perf_hud"] boolValue]);
        if (obj[@"ns2_enabled"] != nil) ShimNS2SetEnabled([obj[@"ns2_enabled"] boolValue]);
        [ud synchronize];
        ShimEnhancerReloadSettings();
        ShimAudioReloadSettings();
        ShimHapticsReloadSettings();
        [NSNotificationCenter.defaultCenter postNotificationName:MCLanServerDidImportNotification
                                                            object:nil
                                                          userInfo:@{@"type": @"config"}];
    });
    if (!bondValid) {
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"蓝牙地址格式无效（需 xx:xx:xx:xx:xx:xx）", @"Invalid Bluetooth MAC address (expected xx:xx:xx:xx:xx:xx)")});
        return;
    }
    MCSendJSON(fd, 200, @{@"ok": @YES, @"enhancer": ShimEnhancerSummary() ?: @""});
}

static NSString *MCSanitizeSaveRel(NSString *rawRel) {
    if (![rawRel isKindOfClass:NSString.class]) return nil;
    NSString *s = [rawRel stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    if (!s.length || [s containsString:@".."] || [s containsString:@"\0"]) return nil;

    NSArray<NSString *> *parts = [s pathComponents];
    if (!parts.count) return nil;
    for (NSString *p in parts) {
        if (!p.length || [p isEqualToString:@"."] || [p isEqualToString:@".."]) return nil;
        NSString *pl = p.lowercaseString;
        if ([pl isEqualToString:@"maccontainer"] ||
            [pl isEqualToString:@"machbox_savevault"] ||
            [pl isEqualToString:@"preferences"] ||
            [pl isEqualToString:@"caches"] ||
            [pl isEqualToString:@"systemdata"]) {
            return nil;
        }
    }

    NSString *home = [NSHomeDirectory() stringByStandardizingPath];
    NSString *homePrefix = [home hasSuffix:@"/"] ? home : [home stringByAppendingString:@"/"];
    NSString *full = [[home stringByAppendingPathComponent:s] stringByStandardizingPath];
    if (![full hasPrefix:homePrefix] || [full isEqualToString:home]) return nil;

    NSString *normRel = [full substringFromIndex:homePrefix.length];
    NSString *lowRel = normRel.lowercaseString;
    BOOL allowed = NO;
    if ([lowRel isEqualToString:@"documents/saves"] || [lowRel hasPrefix:@"documents/saves/"]) {
        allowed = YES;
    } else if ([lowRel isEqualToString:@"library/application support"] ||
               [lowRel hasPrefix:@"library/application support/"]) {
        // MacContainer cert dir already blocked above, double-check prefix explicitly:
        if (![lowRel isEqualToString:@"library/application support/maccontainer"] &&
            ![lowRel hasPrefix:@"library/application support/maccontainer/"]) {
            allowed = YES;
        }
    } else if ([lowRel hasPrefix:@"documents/games/"]) {
        // Only allow game-scoped Saves subfolders, never game binaries/dylibs
        NSArray<NSString *> *gParts = [normRel pathComponents];
        if (gParts.count >= 4 && [gParts[3].lowercaseString isEqualToString:@"saves"]) {
            allowed = YES;
        }
    }
    return allowed ? normRel : nil;
}

static BOOL MCLookupInstalledGame(NSString *gameId, NSString **outDir, NSDictionary **outManifest) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gamesRoot = MCGamesRootDirPath();
    NSString *targetSafe = MCSaveGameSafeId(gameId);
    for (NSString *sub in ([fm contentsOfDirectoryAtPath:gamesRoot error:nil] ?: @[])) {
        NSString *subDir = [gamesRoot stringByAppendingPathComponent:sub];
        NSString *mPath = [subDir stringByAppendingPathComponent:@"game_manifest.json"];
        if (![fm fileExistsAtPath:mPath]) mPath = [subDir stringByAppendingPathComponent:@"manifest.json"];
        NSData *mData = [NSData dataWithContentsOfFile:mPath];
        NSDictionary *man = mData ? [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil] : nil;
        if (![man isKindOfClass:NSDictionary.class]) continue;
        NSString *mid = man[@"id"] ?: sub;
        if ([mid isEqualToString:gameId] || [MCSaveGameSafeId(mid) isEqualToString:targetSafe]) {
            if (outDir) *outDir = subDir;
            if (outManifest) *outManifest = man;
            return YES;
        }
    }
    return NO;
}

static void MCHandleSavesList(int fd) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gamesRoot = MCGamesRootDirPath();
    NSMutableArray *list = [NSMutableArray new];
    for (NSString *sub in ([fm contentsOfDirectoryAtPath:gamesRoot error:nil] ?: @[])) {
        NSString *subDir = [gamesRoot stringByAppendingPathComponent:sub];
        NSString *mPath = [subDir stringByAppendingPathComponent:@"game_manifest.json"];
        if (![fm fileExistsAtPath:mPath]) mPath = [subDir stringByAppendingPathComponent:@"manifest.json"];
        NSData *mData = [NSData dataWithContentsOfFile:mPath];
        NSDictionary *man = mData ? [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil] : nil;
        if (![man isKindOfClass:NSDictionary.class]) continue;
        NSString *gid = man[@"id"] ?: sub;
        NSDictionary *st = MCSaveComputeLocalStats(subDir, man, nil);
        NSArray *snaps = MCSaveListSnapshots(gid);
        [list addObject:@{
            @"game_id": gid,
            @"name": man[@"name"] ?: gid,
            @"clean_exit": @(MCSaveLastSessionWasClean(gid)),
            @"file_count": st[@"file_count"] ?: @0,
            @"total_bytes": st[@"total_bytes"] ?: @0,
            @"tree_hash": st[@"tree_hash"] ?: @"",
            @"rel_paths": st[@"rel_paths"] ?: @[],
            @"snapshot_count": @(snaps.count),
        }];
    }
    MCSendJSON(fd, 200, @{@"ok": @YES, @"games": list});
}

static void MCHandleSavesPull(int fd, NSDictionary *query) {
    NSString *gameId = [query[@"game_id"] isKindOfClass:NSString.class] ? query[@"game_id"] : @"default";
    NSString *rawSaveRel = [query[@"save_rel"] isKindOfClass:NSString.class]
        ? [query[@"save_rel"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
        : @"";
    NSString *explicitRel = rawSaveRel.length ? MCSanitizeSaveRel(rawSaveRel) : nil;
    if (rawSaveRel.length && !explicitRel.length) {
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"非法的存档相对路径 save_rel", @"Invalid or restricted save_rel path")});
        return;
    }
    NSString *gameDir = nil;
    NSDictionary *man = nil;
    MCLookupInstalledGame(gameId, &gameDir, &man);
    NSDictionary *effMan = man ?: @{@"id": gameId};

    NSString *chosenRel = explicitRel;
    if (!chosenRel.length) {
        NSArray<NSString *> *rels = MCCloudResolveSaveRelPaths(gameDir, effMan);
        chosenRel = rels.firstObject ?: @"Documents/Saves";
        for (NSString *r in rels) {
            NSDictionary *s = MCSaveComputeLocalStats(gameDir, effMan, r);
            if ([s[@"file_count"] unsignedIntegerValue] > 0) {
                chosenRel = r;
                break;
            }
        }
    }

    NSString *srcDir = [NSHomeDirectory() stringByAppendingPathComponent:chosenRel];
    NSString *tmpZip = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"mc_lan_pull_%@.zip", NSUUID.UUID.UUIDString]];
    NSError *err = nil;
    if (!MCCloudCreateZip(srcDir, tmpZip, nil, &err)) {
        MCSendJSON(fd, 404, @{@"ok": @NO, @"error": err.localizedDescription ?: MCLoc(@"找不到本地存档目录", @"Local save directory not found")});
        return;
    }

    NSData *zipData = [NSData dataWithContentsOfFile:tmpZip];
    [NSFileManager.defaultManager removeItemAtPath:tmpZip error:nil];
    if (!zipData.length) {
        MCSendJSON(fd, 404, @{@"ok": @NO, @"error": MCLoc(@"存档压缩包为空", @"Save archive is empty")});
        return;
    }

    NSDictionary *st = MCSaveComputeLocalStats(gameDir, effMan, chosenRel);
    NSString *baseHash = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"mc_save_last_hash_map_v1"][MCSaveGameSafeId(gameId)]
        ?: (st[@"tree_hash"] ?: @"");
    NSString *devName = @"MachBox iOS";
#if TARGET_OS_IPHONE
    __block NSString *dname = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        dname = UIDevice.currentDevice.name;
    });
    if (dname.length) devName = dname;
#endif
    NSMutableString *hdr = [NSMutableString stringWithFormat:
        @"HTTP/1.1 200 OK\r\n"
         "Content-Type: application/zip\r\n"
         "Content-Length: %lu\r\n"
         "X-Game-Id: %@\r\n"
         "X-Clean-Exit: %s\r\n"
         "X-Base-Hash: %@\r\n"
         "X-Source-Device: %@\r\n"
         "Access-Control-Allow-Origin: *\r\n"
         "Connection: close\r\n\r\n",
        (unsigned long)zipData.length,
        MCSaveGameSafeId(gameId),
        MCSaveLastSessionWasClean(gameId) ? "1" : "0",
        baseHash ?: @"",
        [devName stringByReplacingOccurrencesOfString:@"\r" withString:@" "]];
    NSData *hdrData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    MCWriteAll(fd, hdrData.bytes, hdrData.length);
    MCWriteAll(fd, zipData.bytes, zipData.length);
}

static void MCHandleSavesPush(int fd, NSString *zipTempPath, NSDictionary *query, NSDictionary *headers) {
    NSString *gameId = [query[@"game_id"] isKindOfClass:NSString.class] ? query[@"game_id"] : @"default";
    NSString *rawSaveRel = [query[@"save_rel"] isKindOfClass:NSString.class]
        ? [query[@"save_rel"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
        : @"";
    NSString *saveRel = rawSaveRel.length ? MCSanitizeSaveRel(rawSaveRel) : nil;
    if (rawSaveRel.length && !saveRel.length) {
        [NSFileManager.defaultManager removeItemAtPath:zipTempPath error:nil];
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": MCLoc(@"非法的存档相对路径 save_rel", @"Invalid or restricted save_rel path")});
        return;
    }
    NSString *gameDir = nil;
    NSDictionary *man = nil;
    MCLookupInstalledGame(gameId, &gameDir, &man);
    NSDictionary *effMan = man ?: (saveRel.length ? @{@"id": gameId, @"save_rel": saveRel} : @{@"id": gameId});

    if (!saveRel.length) {
        saveRel = MCCloudResolveSaveRelPaths(gameDir, effMan).firstObject ?: @"Documents/Saves";
    }

    // Safety: snapshot current iOS saves before applying incoming PC save
    NSDictionary *preSnap = nil;
    NSDictionary *curStats = MCSaveComputeLocalStats(gameDir, effMan, saveRel);
    if ([curStats[@"file_count"] unsignedIntegerValue] > 0) {
        preSnap = MCSaveCreateSnapshot(gameDir, effMan, @"pre_lan_sync_backup", NO, nil);
    }

    NSString *destDir = [NSHomeDirectory() stringByAppendingPathComponent:saveRel];
    NSError *err = nil;
    BOOL ok = MCCloudExtractZip(zipTempPath, destDir, &err);
    [NSFileManager.defaultManager removeItemAtPath:zipTempPath error:nil];

    if (!ok) {
        MCSendJSON(fd, 400, @{@"ok": @NO, @"error": err.localizedDescription ?: MCLoc(@"存档解压失败", @"Failed extracting save archive")});
        return;
    }

    NSDictionary *after = MCSaveComputeLocalStats(gameDir, effMan, saveRel);
    NSString *hdrBase = headers[@"x-base-hash"];
    NSString *recHash = (hdrBase.length ? hdrBase : after[@"tree_hash"]) ?: @"";
    if (recHash.length) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSMutableDictionary *map = [[ud dictionaryForKey:@"mc_save_last_hash_map_v1"] mutableCopy] ?: [NSMutableDictionary new];
        map[MCSaveGameSafeId(gameId)] = recHash;
        [ud setObject:map forKey:@"mc_save_last_hash_map_v1"];
        [ud synchronize];
    }
    MCSaveClearCrashGuard(gameId);

    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCCloudSyncDidUpdateNotification object:nil];
    });
    MCSendJSON(fd, 200, @{
        @"ok": @YES,
        @"game_id": MCSaveGameSafeId(gameId),
        @"save_rel": saveRel,
        @"copied_files": after[@"file_count"] ?: @0,
        @"backup_snapshot_id": preSnap[@"snapshot_id"] ?: @"",
    });
}

static void MCHandleClientSocket(int clientFd) {
    int yes = 1;
    setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    struct timeval tv = { .tv_sec = 30, .tv_usec = 0 };
    setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    NSMutableData *hdrBuf = [NSMutableData new];
    uint8_t tmp[4096];
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange hdrEnd = NSMakeRange(NSNotFound, 0);

    while (hdrBuf.length < 65536) {
        ssize_t n = recv(clientFd, tmp, sizeof(tmp), 0);
        if (n <= 0) break;
        [hdrBuf appendBytes:tmp length:(NSUInteger)n];
        hdrEnd = [hdrBuf rangeOfData:sep options:0 range:NSMakeRange(0, hdrBuf.length)];
        if (hdrEnd.location != NSNotFound) break;
    }

    if (hdrEnd.location == NSNotFound) {
        close(clientFd);
        return;
    }

    NSString *hdrText = [[NSString alloc] initWithData:[hdrBuf subdataWithRange:NSMakeRange(0, hdrEnd.location)]
                                              encoding:NSUTF8StringEncoding];
    NSData *initialBody = [hdrBuf subdataWithRange:NSMakeRange(NSMaxRange(hdrEnd),
                                                               hdrBuf.length - NSMaxRange(hdrEnd))];
    NSArray<NSString *> *lines = [hdrText componentsSeparatedByString:@"\r\n"];
    if (!lines.count) {
        close(clientFd);
        return;
    }

    NSArray<NSString *> *reqParts = [lines[0] componentsSeparatedByString:@" "];
    if (reqParts.count < 2) {
        close(clientFd);
        return;
    }
    NSString *method = reqParts[0].uppercaseString;
    NSString *rawPath = reqParts[1];
    NSString *path = MCStripQuery(rawPath);
    NSDictionary *query = MCQueryParams(rawPath);

    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary new];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSRange colon = [lines[i] rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *k = [[lines[i] substringToIndex:colon.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
        NSString *v = [[lines[i] substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (k.length) headers[k] = v;
    }

    NSString *rawContentLen = headers[@"content-length"];
    long long parsedLen = rawContentLen.length ? [rawContentLen longLongValue] : 0LL;
    const long long kMaxUploadBytes = 4LL * 1024LL * 1024LL * 1024LL; // 4 GiB cap
    NSString *contentType = headers[@"content-type"] ?: @"application/octet-stream";

    if ([method isEqualToString:@"OPTIONS"]) {
        MCSendHTTPResponse(clientFd, 204, "No Content", "text/plain", [NSData data]);
    } else if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/"]) {
        NSData *html = [MCHtmlDashboard() dataUsingEncoding:NSUTF8StringEncoding];
        MCSendHTTPResponse(clientFd, 200, "OK", "text/html; charset=utf-8", html);
    } else if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/status"]) {
        __block NSDictionary *payload = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            payload = MCBuildStatusPayload();
        });
        MCSendJSON(clientFd, 200, payload);
    } else if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/saves/list"]) {
        MCHandleSavesList(clientFd);
    } else if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/saves/pull"]) {
        MCHandleSavesPull(clientFd, query);
    } else if ([method isEqualToString:@"POST"] &&
               ([path isEqualToString:@"/api/import/game"] ||
                [path isEqualToString:@"/api/import/p12"] ||
                [path isEqualToString:@"/api/delete-game"] ||
                [path isEqualToString:@"/api/config"] ||
                [path isEqualToString:@"/api/saves/push"])) {
        if (!rawContentLen.length || parsedLen <= 0 || parsedLen > kMaxUploadBytes) {
            MCSendJSON(clientFd, 400, @{@"ok": @NO, @"error": MCLoc(@"无效或缺失的 Content-Length", @"Missing or out-of-range Content-Length")});
        } else {
            NSUInteger contentLen = (NSUInteger)parsedLen;
            NSError *ioErr = nil;
            NSString *bodyFile = MCStreamRequestBodyToTempFile(clientFd, initialBody, contentLen, contentType, &ioErr);
            if (!bodyFile) {
                MCSendJSON(clientFd, 400, @{@"ok": @NO, @"error": ioErr.localizedDescription ?: MCLoc(@"上传失败", @"Upload failed")});
            } else if ([path isEqualToString:@"/api/import/game"]) {
                MCHandleImportGame(clientFd, bodyFile, query, headers);
            } else if ([path isEqualToString:@"/api/import/p12"]) {
                MCHandleImportP12(clientFd, bodyFile, headers);
            } else if ([path isEqualToString:@"/api/delete-game"]) {
                MCHandleDeleteGame(clientFd, bodyFile);
            } else if ([path isEqualToString:@"/api/saves/push"]) {
                MCHandleSavesPush(clientFd, bodyFile, query, headers);
            } else {
                MCHandleConfigPost(clientFd, bodyFile);
            }
        }
    } else {
        MCSendJSON(clientFd, 404, @{@"ok": @NO, @"error": @"Not Found"});
    }
    close(clientFd);
}

BOOL MCLanServerStart(NSError **outError) {
    if (MCLanServerIsRunning()) return YES;

    signal(SIGPIPE, SIG_IGN);
    static dispatch_once_t qOnce;
    dispatch_once(&qOnce, ^{
        gAcceptQueue = dispatch_queue_create("com.maccontainer.lan.accept", DISPATCH_QUEUE_SERIAL);
        gClientQueue = dispatch_queue_create("com.maccontainer.lan.client", DISPATCH_QUEUE_CONCURRENT);
    });

    int fd = -1;
    uint16_t boundPort = 0;
    for (uint16_t port = 18420; port <= 18429; port++) {
        int cand = socket(AF_INET, SOCK_STREAM, 0);
        if (cand < 0) continue;
        int yes = 1;
        setsockopt(cand, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        setsockopt(cand, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));

        struct sockaddr_in addr = {0};
        addr.sin_len = sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
        addr.sin_port = htons(port);
        if (bind(cand, (struct sockaddr *)&addr, sizeof(addr)) == 0 && listen(cand, 16) == 0) {
            fd = cand;
            boundPort = port;
            break;
        }
        close(cand);
    }

    if (fd < 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"MCLanImport" code:2
                                        userInfo:@{NSLocalizedDescriptionKey: MCLoc(@"无法绑定局域网端口 18420-18429", @"Failed to bind LAN ports 18420-18429")}];
        }
        return NO;
    }

    gListenFd = fd;
    gListenPort = boundPort;
    gServerRunning = YES;

    dispatch_async(gAcceptQueue, ^{
        while (gServerRunning && gListenFd >= 0) {
            struct sockaddr_in cli = {0};
            socklen_t clen = sizeof(cli);
            int cfd = accept(gListenFd, (struct sockaddr *)&cli, &clen);
            if (cfd < 0) break;
            dispatch_async(gClientQueue, ^{
                MCHandleClientSocket(cfd);
            });
        }
    });

    NSLog(@"MCLanServer started at %@", MCLanServerURLString());
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCLanServerStateDidChangeNotification object:nil];
    });
    return YES;
}

void MCLanServerStop(void) {
    if (!gServerRunning && gListenFd < 0) return;
    gServerRunning = NO;
    int fd = gListenFd;
    gListenFd = -1;
    gListenPort = 0;
    if (fd >= 0) close(fd);
    NSLog(@"MCLanServer stopped");
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:MCLanServerStateDidChangeNotification object:nil];
    });
}
