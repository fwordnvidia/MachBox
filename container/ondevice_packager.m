#import "ondevice_packager.h"
#import "include/machbox_core.h"
#import "keychain_vault.h"
#import "mc_i18n.h"
#import "selfsign.h"

#import <mach-o/loader.h>
#import <unistd.h>

@implementation MCRunnerRegistry

+ (NSString *)bundledFrameworksDir {
    return [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"Frameworks"];
}

+ (NSString *)sandboxRunnersDir {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Runners"];
}

+ (BOOL)hasFile:(NSString *)name inDirs:(NSArray<NSString *> *)dirs {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *d in dirs) {
        if ([fm fileExistsAtPath:[d stringByAppendingPathComponent:name]]) return YES;
    }
    return NO;
}

+ (NSDictionary<NSString *, NSNumber *> *)availabilityMap {
    NSString *fw = [self bundledFrameworksDir];
    NSString *sr = [self sandboxRunnersDir];
    NSArray *baseDirs = @[fw, sr];
    BOOL rpgm = ([self resolvedWebRunnerDylibPath] != nil) || [self hasFile:@"libRpgMakerHost.dylib" inDirs:baseDirs];
    BOOL web = ([self resolvedWebRunnerDylibPath] != nil);
    BOOL fnaHost = ([self resolvedFnaRunnerDylibPath] != nil) || [self hasFile:@"libFNAHost.dylib" inDirs:baseDirs];
    BOOL godot3 = [self hasFile:@"libGodot3Host.dylib" inDirs:@[fw, [sr stringByAppendingPathComponent:@"godot3"], sr]];
    BOOL godot4 = ([self resolvedGodotRunnerDylibPath] != nil)
               || [self hasFile:@"libGodot4Host.dylib" inDirs:@[fw, [sr stringByAppendingPathComponent:@"godot4"], sr]]
               || [self hasFile:@"libGodotHost.dylib" inDirs:baseDirs];
    BOOL love = ([self resolvedLoveRunnerDylibPath] != nil)
             || [self hasFile:@"libLoveHost.dylib" inDirs:@[fw, [sr stringByAppendingPathComponent:@"love"], sr]];
    BOOL renpy = [self hasFile:@"libRenPyHost.dylib" inDirs:@[fw, [sr stringByAppendingPathComponent:@"renpy"], sr]];
    BOOL gm = [self hasFile:@"libGameMakerHost.dylib" inDirs:@[fw, [sr stringByAppendingPathComponent:@"gamemaker"], sr]];
    BOOL steam = ([self resolvedSteamShimDylibPath] != nil) || [self hasFile:@"libsteam_api.dylib" inDirs:baseDirs];
    BOOL madeira = ([self resolvedMadeiraEngineDylibPath] != nil);
    BOOL madeiraFull = [self isMadeiraFullRuntimeAvailable];
    BOOL monoAot = ([self resolvedMonoAotPluginPath] != nil);
    BOOL fmodReady = ([self resolvedFmodDylibPath] != nil);

    return @{
        @"RpgMaker": @(rpgm),
        @"Web": @(web),
        @"FNA": @(fnaHost),
        @"Godot3": @(godot3),
        @"Godot4": @(godot4),
        @"Love": @(love),
        @"RenPy": @(renpy),
        @"GameMaker": @(gm),
        @"SteamAPI": @(steam),
        @"Madeira": @(madeira),
        @"MadeiraFull": @(madeiraFull),
        @"MonoAOT": @(monoAot),
        @"FMOD": @(fmodReady),
    };
}

+ (nullable NSString *)resolvedMadeiraEngineDylibPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *hotSwap = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"Madeira/libMadeiraEngine.dylib"];
    if ([fm fileExistsAtPath:hotSwap]) return hotSwap;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libMadeiraEngine.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (nullable NSString *)resolvedMonoAotPluginPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sandbox = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"MonoAOT/libMachBoxMonoAOT.dylib"];
    if ([fm fileExistsAtPath:sandbox]) return sandbox;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libMachBoxMonoAOT.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (nullable NSString *)resolvedFmodDylibPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sandbox = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"FMOD/libfmod.dylib"];
    if ([fm fileExistsAtPath:sandbox]) return sandbox;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libfmod.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (nullable NSString *)resolvedLoveRunnerDylibPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sandbox = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"Love/libMachBoxLoveRunner.dylib"];
    if ([fm fileExistsAtPath:sandbox]) return sandbox;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libMachBoxLoveRunner.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (nullable NSString *)resolvedGodotRunnerDylibPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sandbox = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"Godot/libMachBoxGodotRunner.dylib"];
    if ([fm fileExistsAtPath:sandbox]) return sandbox;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libMachBoxGodotRunner.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (nullable NSString *)resolvedFnaRunnerDylibPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sandbox = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"FNA/libMachBoxFnaRunner.dylib"];
    if ([fm fileExistsAtPath:sandbox]) return sandbox;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libMachBoxFnaRunner.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (nullable NSString *)resolvedWebRunnerDylibPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sandbox = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"Web/libMachBoxWebRunner.dylib"];
    if ([fm fileExistsAtPath:sandbox]) return sandbox;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libMachBoxWebRunner.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (nullable NSString *)resolvedSteamShimDylibPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sandbox = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"SteamShim/libMachBoxSteamShim.dylib"];
    if ([fm fileExistsAtPath:sandbox]) return sandbox;
    NSString *bundled = [[self bundledFrameworksDir] stringByAppendingPathComponent:@"libMachBoxSteamShim.dylib"];
    if ([fm fileExistsAtPath:bundled]) return bundled;
    return nil;
}

+ (BOOL)isMadeiraFullRuntimeAvailable {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *hotSwap = [[self sandboxRunnersDir] stringByAppendingPathComponent:@"Madeira/libMadeiraEngine.dylib"];
    if ([fm fileExistsAtPath:hotSwap]) return YES;
    NSString *modeFile = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"LICENSES/madeira_mode.txt"];
    if (![fm fileExistsAtPath:modeFile]) {
        modeFile = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"madeira_mode.txt"];
    }
    NSString *modeTxt = [[NSString stringWithContentsOfFile:modeFile encoding:NSUTF8StringEncoding error:nil]
                         stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [modeTxt isEqualToString:@"prebuilt"];
}

+ (BOOL)isEngineReady:(NSString *)engine {
    NSString *low = engine.lowercaseString;
    NSDictionary *m = [self availabilityMap];
    if ([low containsString:@"rpg"] || [low containsString:@"web"] || [low containsString:@"nwjs"]) return [m[@"RpgMaker"] boolValue] || [m[@"Web"] boolValue];
    if ([low containsString:@"fna"] || [low containsString:@"monogame"]) return [m[@"FNA"] boolValue];
    if ([low containsString:@"godot"]) return [m[@"Godot4"] boolValue] || [m[@"Godot3"] boolValue];
    if ([low containsString:@"love"]) return [m[@"Love"] boolValue];
    if ([low containsString:@"ren"]) return [m[@"RenPy"] boolValue];
    if ([low containsString:@"gamemaker"]) return [m[@"GameMaker"] boolValue];
    if ([low containsString:@"madeira"] || [low containsString:@"x86"]) return [m[@"Madeira"] boolValue];
    return YES;
}

+ (NSString *)runnerStatusSummary {
    NSDictionary *m = [self availabilityMap];
    NSMutableArray<NSString *> *ready = [NSMutableArray array];
    for (NSString *k in @[@"RpgMaker", @"Web", @"FNA", @"SteamAPI", @"Godot4", @"Godot3", @"Love", @"RenPy", @"GameMaker", @"MonoAOT", @"FMOD"]) {
        if ([m[k] boolValue]) [ready addObject:k];
    }
    if ([m[@"MadeiraFull"] boolValue]) {
        [ready addObject:@"Madeira(Full)"];
    } else if ([m[@"Madeira"] boolValue]) {
        [ready addObject:@"Madeira(Light)"];
    }
    if (!ready.count) {
        return MCLoc(@"未检测到预置引擎宿主", @"No pre-bundled engine runners detected");
    }
    return [NSString stringWithFormat:MCLoc(@"已就绪宿主: %@", @"Ready Runners: %@"), [ready componentsJoinedByString:@" · "]];
}

@end

@implementation MCOnDevicePackager

/// Writes a minimal valid 16KB-aligned thin ARM64 MH_DYLIB Mach-O suitable for verifying .p12 signing.
+ (BOOL)writeMinimalTestDylibToPath:(NSString *)path {
    NSMutableData *buf = [NSMutableData dataWithLength:16384];
    uint8_t *p = (uint8_t *)buf.mutableBytes;

    struct mach_header_64 mh = {0};
    mh.magic = MH_MAGIC_64;
    mh.cputype = CPU_TYPE_ARM64;
    mh.cpusubtype = CPU_SUBTYPE_ARM64_ALL;
    mh.filetype = MH_DYLIB;
    mh.ncmds = 2;
    mh.sizeofcmds = sizeof(struct segment_command_64) * 2;
    mh.flags = MH_DYLDLINK;
    memcpy(p, &mh, sizeof(mh));

    struct segment_command_64 textSeg = {0};
    textSeg.cmd = LC_SEGMENT_64;
    textSeg.cmdsize = sizeof(textSeg);
    memcpy(textSeg.segname, "__TEXT", 6);
    textSeg.vmaddr = 0;
    textSeg.vmsize = 16384;
    textSeg.fileoff = 0;
    textSeg.filesize = 16384;
    textSeg.maxprot = 5;
    textSeg.initprot = 5;
    memcpy(p + sizeof(mh), &textSeg, sizeof(textSeg));

    struct segment_command_64 leSeg = {0};
    leSeg.cmd = LC_SEGMENT_64;
    leSeg.cmdsize = sizeof(leSeg);
    memcpy(leSeg.segname, "__LINKEDIT", 10);
    leSeg.vmaddr = 16384;
    leSeg.vmsize = 16384;
    leSeg.fileoff = 16384;
    leSeg.filesize = 0;
    leSeg.maxprot = 1;
    leSeg.initprot = 1;
    memcpy(p + sizeof(mh) + sizeof(textSeg), &leSeg, sizeof(leSeg));

    return [buf writeToFile:path atomically:YES];
}

+ (int)validateAndSaveP12Data:(NSData *)p12Data
                     password:(nullable NSString *)password
                appSupportDir:(NSString *)appSupportDir
                      outTeam:(NSString * _Nullable * _Nullable)outTeam
                        outCN:(NSString * _Nullable * _Nullable)outCN
                     outError:(NSString * _Nullable * _Nullable)outError {
    if (!p12Data.length) {
        if (outError) *outError = MCLoc(@"证书文件为空", @"Certificate file is empty");
        return -1;
    }
    char team[64] = "", cn[256] = "", why[256] = "";
    int rc = mc_p12_import(appSupportDir.fileSystemRepresentation,
                           p12Data.bytes, p12Data.length,
                           password ? password.UTF8String : "",
                           team, sizeof(team), cn, sizeof(cn), why, sizeof(why));
    if (rc == 1) {
        if (outError) *outError = MCLoc(@"需要或错误的 .p12 证书密码", @".p12 password required or incorrect");
        return 1;
    }
    if (rc != 0) {
        if (outError) *outError = @(why);
        return -1;
    }

    // Load identity and test-sign a minimal ARM64 Mach-O to confirm the key actually signs cleanly
    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;
    if (mc_load_saved_identity(appSupportDir.fileSystemRepresentation,
                               &key, &chain, team, sizeof(team), cn, sizeof(cn)) != 0 || !key || !chain) {
        if (key) CFRelease(key);
        if (chain) CFRelease(chain);
        if (outError) *outError = MCLoc(@"无法从钥匙串加载签名私钥", @"Failed loading signing key from Keychain");
        return -1;
    }

    NSString *probeDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"mc_p12_probe_%@", NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtPath:probeDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *tmpUnsigned = [probeDir stringByAppendingPathComponent:@"probe.dylib.signing_tmp"];
    NSString *finalPath = [probeDir stringByAppendingPathComponent:@"probe.dylib"];
    BOOL signedOK = NO;
    if ([self writeMinimalTestDylibToPath:tmpUnsigned]) {
        uint64_t oldIno = 0, newIno = 0;
        signedOK = (mc_sign_new_inode_atomic(tmpUnsigned.fileSystemRepresentation,
                                             finalPath.fileSystemRepresentation,
                                             "com.macosgametoios.p12probe",
                                             team,
                                             key,
                                             chain,
                                             &oldIno,
                                             &newIno,
                                             why, sizeof(why)) == 0);
    }
    CFRelease(key);
    CFRelease(chain);
    [NSFileManager.defaultManager removeItemAtPath:probeDir error:nil];

    if (!signedOK) {
        if (outError) *outError = [NSString stringWithFormat:MCLoc(@"证书试签验证失败: %s", @"Certificate test-sign validation failed: %s"), why];
        return -1;
    }

    MCKeychainSaveP12Data(p12Data, password);
    if (outTeam) *outTeam = @(team);
    if (outCN) *outCN = @(cn);
    return 0;
}

+ (BOOL)ensureIdentityLoadedFromAppSupport:(NSString *)appSupportDir
                                    outKey:(SecKeyRef *)outKey
                                  outChain:(CFArrayRef *)outChain
                                   outTeam:(char *)teamBuf
                                  teamSize:(size_t)teamSize
                                     outCN:(char *)cnBuf
                                    cnSize:(size_t)cnSize {
    if (mc_load_saved_identity(appSupportDir.fileSystemRepresentation,
                               outKey, outChain, teamBuf, teamSize, cnBuf, cnSize) == 0) {
        return YES;
    }
    // Attempt automatic hydration from Keychain p12 vault if identity metadata cleared
    NSData *p12Data = nil;
    NSString *pass = nil;
    if (MCKeychainLoadP12Data(&p12Data, &pass) && p12Data.length) {
        char why[256] = "";
        if (mc_p12_import(appSupportDir.fileSystemRepresentation,
                          p12Data.bytes, p12Data.length,
                          pass ? pass.UTF8String : "",
                          teamBuf, teamSize, cnBuf, cnSize, why, sizeof(why)) == 0) {
            return mc_load_saved_identity(appSupportDir.fileSystemRepresentation,
                                          outKey, outChain, teamBuf, teamSize, cnBuf, cnSize) == 0;
        }
    }
    return NO;
}

+ (MCStageSignStatus)stageAndSignGameFromDir:(NSString *)rawDownloadDir
                                   toGameDir:(NSString *)stagedGameDir
                             installPlanJSON:(NSString *)installPlanJSON
                               appSupportDir:(NSString *)appSupportDir
                              outManifestDir:(NSString * _Nullable * _Nullable)outManifestDir
                                outSignedCnt:(NSInteger * _Nullable)outSignedCnt
                                    outError:(NSString * _Nullable * _Nullable)outError {
    if (outSignedCnt) *outSignedCnt = 0;
    if (outManifestDir) *outManifestDir = stagedGameDir;

    NSString *fwDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
    char *rawJson = machbox_stage_game_for_ios_json(rawDownloadDir.fileSystemRepresentation,
                                                    stagedGameDir.fileSystemRepresentation,
                                                    fwDir.fileSystemRepresentation,
                                                    installPlanJSON.UTF8String);
    if (!rawJson) {
        if (outError) *outError = MCLoc(@"machbox_stage_game_for_ios_json 返回空指针", @"machbox_stage_game_for_ios_json returned NULL");
        return MCStageSignStatusFailed;
    }
    NSData *jsonData = [NSData dataWithBytes:rawJson length:strlen(rawJson)];
    machbox_free_string(rawJson);

    NSError *jErr = nil;
    NSDictionary *res = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jErr];
    if (![res isKindOfClass:NSDictionary.class] || ![res[@"ok"] boolValue]) {
        if (outError) *outError = res[@"error"] ?: jErr.localizedDescription ?: MCLoc(@"端侧整包暂存失败", @"On-device staging failed");
        return MCStageSignStatusFailed;
    }

    BOOL requiresP12 = [res[@"requires_p12_signing"] boolValue];
    NSArray<NSDictionary *> *filesToSign = [res[@"files_to_sign"] isKindOfClass:NSArray.class] ? res[@"files_to_sign"] : @[];
    if (!requiresP12 || filesToSign.count == 0) {
        return MCStageSignStatusSuccess;
    }

    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;
    char team[64] = "", cn[256] = "";
    BOOL adhocSim = NO;
    if (![self ensureIdentityLoadedFromAppSupport:appSupportDir
                                           outKey:&key
                                         outChain:&chain
                                          outTeam:team
                                         teamSize:sizeof(team)
                                            outCN:cn
                                           cnSize:sizeof(cn)]) {
#if TARGET_OS_SIMULATOR
        adhocSim = YES;
#else
        if (outError) *outError = MCLoc(@"该游戏包含原生 ARM64 模块，需先导入个人 .p12 证书完成签名。", @"This title includes native ARM64 modules and requires a .p12 certificate for on-device signing.");
        return MCStageSignStatusNeedsP12;
#endif
    }

    char hostTeam[64] = "";
    mc_read_profile_team(NSBundle.mainBundle.bundlePath.fileSystemRepresentation, hostTeam, sizeof(hostTeam));
    const char *signTeam = adhocSim ? "" : (hostTeam[0] ? hostTeam : team);

    NSInteger signedCnt = 0;
    BOOL ok = YES;
    char why[256] = "";
    for (NSDictionary *item in filesToSign) {
        NSString *tmpPath = item[@"tmp_unsigned_path"];
        NSString *finalPath = item[@"final_target_path"];
        if (!tmpPath.length || !finalPath.length) continue;

        uint64_t oldIno = 0, newIno = 0;
        if (mc_sign_new_inode_atomic(tmpPath.fileSystemRepresentation,
                                     finalPath.fileSystemRepresentation,
                                     finalPath.lastPathComponent.UTF8String,
                                     signTeam,
                                     key,
                                     chain,
                                     &oldIno,
                                     &newIno,
                                     why, sizeof(why)) != 0) {
            ok = NO;
            break;
        }
        signedCnt++;
    }

    if (key) CFRelease(key);
    if (chain) CFRelease(chain);

    if (!ok) {
        for (NSDictionary *item in filesToSign) {
            NSString *tmpPath = item[@"tmp_unsigned_path"];
            if (tmpPath.length) unlink(tmpPath.fileSystemRepresentation);
        }
        if (outError) *outError = [NSString stringWithFormat:MCLoc(@"新 Inode 签名失败: %s", @"New-inode signing failed: %s"), why];
        return MCStageSignStatusFailed;
    }

    // Update signed_team inside staged game_manifest.json
    NSString *manPath = [stagedGameDir stringByAppendingPathComponent:@"game_manifest.json"];
    NSData *manData = [NSData dataWithContentsOfFile:manPath];
    if (manData.length) {
        NSMutableDictionary *man = [[NSJSONSerialization JSONObjectWithData:manData options:NSJSONReadingMutableContainers error:nil] mutableCopy];
        if ([man isKindOfClass:NSMutableDictionary.class]) {
            man[@"signed_team"] = @(signTeam);
            NSData *updated = [NSJSONSerialization dataWithJSONObject:man options:NSJSONWritingPrettyPrinted error:nil];
            [updated writeToFile:manPath atomically:YES];
        }
    }

    if (outSignedCnt) *outSignedCnt = signedCnt;
    return MCStageSignStatusSuccess;
}

+ (BOOL)installHotSwapMadeiraDylibFromPath:(NSString *)sourceDylibPath
                             appSupportDir:(NSString *)appSupportDir
                                   outTeam:(NSString * _Nullable * _Nullable)outTeam
                                  outError:(NSString * _Nullable * _Nullable)outError {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!sourceDylibPath.length || ![fm fileExistsAtPath:sourceDylibPath]) {
        if (outError) *outError = MCLoc(@"找不到 Madeira 引擎动态库文件", @"Madeira dylib file not found");
        return NO;
    }

    SecKeyRef key = NULL;
    CFArrayRef chain = NULL;
    char team[64] = "", cn[256] = "";
    if (![self ensureIdentityLoadedFromAppSupport:appSupportDir
                                           outKey:&key
                                         outChain:&chain
                                          outTeam:team
                                         teamSize:sizeof(team)
                                            outCN:cn
                                           cnSize:sizeof(cn)]) {
        if (outError) *outError = MCLoc(@"热插拔 Madeira 引擎前需先导入个人 .p12 证书", @"A valid .p12 certificate is required to sign the hot-swapped Madeira engine");
        return NO;
    }

    NSString *dstDir = [[MCRunnerRegistry sandboxRunnersDir] stringByAppendingPathComponent:@"Madeira"];
    [fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *tmpPath = [dstDir stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"libMadeiraEngine.dylib.signing_tmp_%@", NSUUID.UUID.UUIDString]];
    NSString *finalPath = [dstDir stringByAppendingPathComponent:@"libMadeiraEngine.dylib"];

    NSError *cpErr = nil;
    if (![fm copyItemAtPath:sourceDylibPath toPath:tmpPath error:&cpErr]) {
        CFRelease(key);
        CFRelease(chain);
        if (outError) *outError = cpErr.localizedDescription ?: MCLoc(@"复制动态库失败", @"Failed copying dylib");
        return NO;
    }

    char hostTeam[64] = "";
    mc_read_profile_team(NSBundle.mainBundle.bundlePath.fileSystemRepresentation, hostTeam, sizeof(hostTeam));
    const char *signTeam = hostTeam[0] ? hostTeam : team;

    uint64_t oldIno = 0, newIno = 0;
    char why[256] = "";
    int rc = mc_sign_new_inode_atomic(tmpPath.fileSystemRepresentation,
                                      finalPath.fileSystemRepresentation,
                                      "com.macosgametoios.madeiraengine",
                                      signTeam,
                                      key,
                                      chain,
                                      &oldIno,
                                      &newIno,
                                      why, sizeof(why));
    CFRelease(key);
    CFRelease(chain);

    if (rc != 0) {
        unlink(tmpPath.fileSystemRepresentation);
        if (outError) *outError = [NSString stringWithFormat:MCLoc(@"Madeira 热插拔签名失败: %s", @"Madeira hot-swap signing failed: %s"), why];
        return NO;
    }

    if (outTeam) *outTeam = @(signTeam);
    return YES;
}

@end
