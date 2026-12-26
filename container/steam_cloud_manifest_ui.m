// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "steam_cloud_manifest_ui.h"
#import "steam_cloud_manager.h"
#import "mc_i18n.h"
#import "ui_components.h"

static NSString *mc_cloud_fmt_bytes(uint64_t bytes) {
    if (bytes >= 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%.2f MB", (double)bytes / (1024.0 * 1024.0)];
    }
    if (bytes >= 1024ULL) {
        return [NSString stringWithFormat:@"%.1f KB", (double)bytes / 1024.0];
    }
    return [NSString stringWithFormat:@"%llu B", (unsigned long long)bytes];
}

static NSString *mc_cloud_fmt_time(uint64_t unixTs) {
    if (unixTs == 0) return @"--";
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)unixTs];
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"MM-dd HH:mm:ss";
    return [df stringFromDate:d] ?: @"--";
}

@interface MCSteamCloudManifestViewController ()
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIButton *refreshBtn;
@property (nonatomic, strong) UIButton *syncBtn;
@property (nonatomic, strong) UIButton *closeBtn;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSDictionary *reportPayload;
@property (nonatomic, strong) NSArray<NSDictionary *> *entries;
@property (nonatomic, assign) BOOL busy;
@end

@implementation MCSteamCloudManifestViewController

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.055 green:0.068 blue:0.095 alpha:1.0];
    UIColor *accent = self.accentColor ?: [UIColor colorWithRed:0.20 green:0.86 blue:0.80 alpha:1.0];
    self.entries = @[];

    UILabel *t = [UILabel new];
    t.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    t.textColor = UIColor.whiteColor;
    t.adjustsFontSizeToFitWidth = YES;
    t.minimumScaleFactor = 0.72;
    t.text = [NSString stringWithFormat:MCLoc(@"云端清单 · %@", @"Cloud Manifest · %@"),
              self.gameTitle.length ? self.gameTitle : @"Steam"];
    self.titleLabel = t;

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *closeCfg = [UIButtonConfiguration plainButtonConfiguration];
    closeCfg.title = MCLoc(@"关闭", @"Close");
    closeCfg.baseForegroundColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    closeCfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 14, 6, 14);
    closeCfg.background.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    closeCfg.background.cornerRadius = 10;
    closeCfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *out = [inAttr mutableCopy];
        out[NSFontAttributeName] = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        return out;
    };
    closeBtn.configuration = closeCfg;
    [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    self.closeBtn = closeBtn;

    UIStackView *hdr = [[UIStackView alloc] initWithArrangedSubviews:@[t, closeBtn]];
    hdr.axis = UILayoutConstraintAxisHorizontal;
    hdr.alignment = UIStackViewAlignmentCenter;
    hdr.spacing = 10;
    hdr.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [closeBtn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *meta = [UILabel new];
    meta.translatesAutoresizingMaskIntoConstraints = NO;
    meta.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    meta.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    meta.numberOfLines = 0;
    meta.accessibilityIdentifier = @"cloud_manifest_meta_label";
    self.metaLabel = meta;

    UIButton *refreshBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [refreshBtn setTitle:MCLoc(@"刷新清单", @"Refresh List") forState:UIControlStateNormal];
    [refreshBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    refreshBtn.backgroundColor = [UIColor colorWithRed:0.17 green:0.27 blue:0.40 alpha:1.0];
    refreshBtn.layer.cornerRadius = 10;
    refreshBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [refreshBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [refreshBtn addTarget:self action:@selector(refreshTapped) forControlEvents:UIControlEventTouchUpInside];
    self.refreshBtn = refreshBtn;

    UIButton *syncBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [syncBtn setTitle:MCLoc(@"立即同步", @"Sync Now") forState:UIControlStateNormal];
    [syncBtn setTitleColor:[UIColor colorWithRed:0.04 green:0.08 blue:0.10 alpha:1.0] forState:UIControlStateNormal];
    syncBtn.backgroundColor = accent;
    syncBtn.layer.cornerRadius = 10;
    syncBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    [syncBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [syncBtn addTarget:self action:@selector(syncTapped) forControlEvents:UIControlEventTouchUpInside];
    self.syncBtn = syncBtn;

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[refreshBtn, syncBtn]];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.distribution = UIStackViewDistributionFillEqually;
    actions.spacing = 10;
    actions.translatesAutoresizingMaskIntoConstraints = NO;

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    tv.dataSource = self;
    tv.delegate = self;
    tv.estimatedRowHeight = 84;
    tv.rowHeight = UITableViewAutomaticDimension;
    tv.tableFooterView = [UIView new];
    self.tableView = tv;

    UILabel *empty = [UILabel new];
    empty.translatesAutoresizingMaskIntoConstraints = NO;
    empty.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    empty.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    empty.textAlignment = NSTextAlignmentCenter;
    empty.numberOfLines = 0;
    empty.hidden = YES;
    self.emptyLabel = empty;

    [self.view addSubview:hdr];
    [self.view addSubview:meta];
    [self.view addSubview:actions];
    [self.view addSubview:tv];
    [self.view addSubview:empty];

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:sg.topAnchor constant:16],
        [hdr.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:18],
        [hdr.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-18],

        [meta.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:10],
        [meta.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:18],
        [meta.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-18],

        [actions.topAnchor constraintEqualToAnchor:meta.bottomAnchor constant:12],
        [actions.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:18],
        [actions.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-18],

        [tv.topAnchor constraintEqualToAnchor:actions.bottomAnchor constant:12],
        [tv.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:10],
        [tv.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-10],
        [tv.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-10],

        [empty.centerXAnchor constraintEqualToAnchor:tv.centerXAnchor],
        [empty.centerYAnchor constraintEqualToAnchor:tv.centerYAnchor],
        [empty.leadingAnchor constraintGreaterThanOrEqualToAnchor:sg.leadingAnchor constant:28],
        [empty.trailingAnchor constraintLessThanOrEqualToAnchor:sg.trailingAnchor constant:-28],
    ]];

    NSDictionary *cached = [[MCSteamCloudManager shared] cachedStatusForGameDir:self.gameDir manifest:self.manifest];
    [self applyPayload:cached];
    [self refreshTapped];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[MCGamepadNavigator shared] pushTarget:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[MCGamepadNavigator shared] popTarget:self];
}

- (void)handleGamepadAction:(MCGamepadAction)action {
    if (action == MCGamepadActionBack || action == MCGamepadActionMenu) {
        [self closeTapped];
    } else if (action == MCGamepadActionX) {
        [self refreshTapped];
    } else if (action == MCGamepadActionConfirm) {
        [self syncTapped];
    }
}

- (void)applyPayload:(NSDictionary * _Nullable)payload {
    self.reportPayload = payload ?: @{};
    NSArray *rawEntries = [self.reportPayload[@"entries"] isKindOfClass:NSArray.class] ? self.reportPayload[@"entries"] : @[];
    self.entries = rawEntries;
    MCSteamCloudManager *mgr = [MCSteamCloudManager shared];
    NSString *appId = [mgr steamAppIdFromManifest:self.manifest] ?: @"--";
    uint64_t cn = [self.reportPayload[@"change_number"] unsignedLongLongValue];
    NSInteger cCount = [self.reportPayload[@"cloud_file_count"] integerValue];
    uint64_t cBytes = [self.reportPayload[@"cloud_total_bytes"] unsignedLongLongValue];
    NSInteger ufsRules = [self.reportPayload[@"ufs_rule_count"] integerValue];
    NSString *ufsSrc = [self.reportPayload[@"ufs_source"] description] ?: @"none";
    NSString *src = [self.reportPayload[@"source"] description] ?: @"offline";
    NSString *prefix = [self.reportPayload[@"wine_prefix_dir"] isKindOfClass:NSString.class]
        ? self.reportPayload[@"wine_prefix_dir"]
        : [self.reportPayload[@"remote_storage_dir"] description];
    NSString *err = [self.reportPayload[@"error"] isKindOfClass:NSString.class] ? self.reportPayload[@"error"] : nil;
    NSMutableString *m = [NSMutableString stringWithFormat:
        MCLoc(@"AppID %@ · Change #%llu · 云端 %ld 个文件 (%@)\nUFS 规则：%ld 条 (%@) · 数据源：%@",
              @"AppID %@ · Change #%llu · %ld cloud file(s) (%@)\nUFS rules: %ld (%@) · Source: %@"),
        appId, (unsigned long long)cn, (long)cCount, mc_cloud_fmt_bytes(cBytes),
        (long)ufsRules, ufsSrc, src];
    if (prefix.length > 0) {
        [m appendFormat:@"\n%@: %@", MCLoc(@"映射根目录", @"Mapped Root"), prefix];
    }
    if (err.length > 0) {
        [m appendFormat:@"\n%@: %@", MCLoc(@"提示", @"Note"), err];
    }
    self.metaLabel.text = m;
    self.emptyLabel.hidden = (self.entries.count > 0);
    if (self.entries.count == 0) {
        self.emptyLabel.text = [mgr formattedStatusBarTextForPayload:self.reportPayload
                                                            signedIn:([mgr activeSteamSessionJSON].length > 0 || [mgr hasMockGatewayConfigured])];
    }
    [self.tableView reloadData];
}

- (void)setBusyState:(BOOL)busy {
    self.busy = busy;
    self.refreshBtn.enabled = !busy;
    self.syncBtn.enabled = !busy;
    [self.refreshBtn setTitle:(busy ? MCLoc(@"查询中...", @"Loading...") : MCLoc(@"刷新清单", @"Refresh List"))
                     forState:UIControlStateNormal];
}

- (void)refreshTapped {
    if (self.busy) return;
    [self setBusyState:YES];
    __weak typeof(self) weakSelf = self;
    [[MCSteamCloudManager shared] inspectCloudStatusForGameDir:self.gameDir
                                                      manifest:self.manifest
                                                     timeoutMs:5000
                                                    completion:^(NSDictionary *report) {
        __strong typeof(weakSelf) ss = weakSelf;
        if (!ss) return;
        [ss setBusyState:NO];
        [ss applyPayload:report];
        if (ss.onSyncCompleted) ss.onSyncCompleted(report);
    }];
}

- (void)syncTapped {
    if (self.busy) return;
    [self setBusyState:YES];
    NSString *gameDir = [self.gameDir copy];
    NSDictionary *man = [self.manifest copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        MCSteamCloudResolution pol = [[MCSteamCloudManager shared] envConflictPolicy];
        if (pol == MCSteamCloudResolutionPrompt) pol = MCSteamCloudResolutionPreferCloud;
        NSDictionary *exec = [[MCSteamCloudManager shared] executeSyncForGameDir:gameDir
                                                                        manifest:man
                                                                       direction:@"auto"
                                                                          policy:pol];
        (void)exec;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ss = weakSelf;
            if (!ss) return;
            [ss setBusyState:NO];
            [ss refreshTapped];
        });
    });
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - UITableViewDataSource

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.entries.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *kCellId = @"mc_cloud_entry";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:kCellId];
        cell.backgroundColor = UIColor.clearColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UILabel *pathLbl = [UILabel new];
        pathLbl.tag = 101;
        pathLbl.translatesAutoresizingMaskIntoConstraints = NO;
        pathLbl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
        pathLbl.textColor = UIColor.whiteColor;
        pathLbl.numberOfLines = 0;

        UILabel *detLbl = [UILabel new];
        detLbl.tag = 102;
        detLbl.translatesAutoresizingMaskIntoConstraints = NO;
        detLbl.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
        detLbl.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
        detLbl.numberOfLines = 0;

        UILabel *locLbl = [UILabel new];
        locLbl.tag = 103;
        locLbl.translatesAutoresizingMaskIntoConstraints = NO;
        locLbl.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
        locLbl.textColor = [UIColor colorWithRed:0.56 green:0.86 blue:0.96 alpha:0.92];
        locLbl.numberOfLines = 0;

        [cell.contentView addSubview:pathLbl];
        [cell.contentView addSubview:detLbl];
        [cell.contentView addSubview:locLbl];
        [NSLayoutConstraint activateConstraints:@[
            [pathLbl.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],
            [pathLbl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:12],
            [pathLbl.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-12],
            [detLbl.topAnchor constraintEqualToAnchor:pathLbl.bottomAnchor constant:4],
            [detLbl.leadingAnchor constraintEqualToAnchor:pathLbl.leadingAnchor],
            [detLbl.trailingAnchor constraintEqualToAnchor:pathLbl.trailingAnchor],
            [locLbl.topAnchor constraintEqualToAnchor:detLbl.bottomAnchor constant:3],
            [locLbl.leadingAnchor constraintEqualToAnchor:pathLbl.leadingAnchor],
            [locLbl.trailingAnchor constraintEqualToAnchor:pathLbl.trailingAnchor],
            [locLbl.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8],
        ]];
    }
    NSDictionary *e = self.entries[(NSUInteger)indexPath.row];
    UILabel *pathLbl = [cell.contentView viewWithTag:101];
    UILabel *detLbl = [cell.contentView viewWithTag:102];
    UILabel *locLbl = [cell.contentView viewWithTag:103];
    NSString *cPath = [e[@"path"] description] ?: @"?";
    NSString *st = [e[@"state"] description] ?: @"unknown";
    BOOL cExists = [e[@"cloud_exists"] boolValue];
    uint64_t cSz = [e[@"cloud_size"] unsignedLongLongValue];
    uint64_t cTs = [e[@"cloud_timestamp"] unsignedLongLongValue];
    NSString *cSha = [e[@"cloud_sha1"] description] ?: @"";
    NSString *cSha8 = cSha.length >= 8 ? [cSha substringToIndex:8] : (cSha.length ? cSha : @"--------");
    BOOL lExists = [e[@"local_exists"] boolValue];
    uint64_t lSz = [e[@"local_size"] unsignedLongLongValue];
    NSString *lSha = [e[@"local_sha1"] description] ?: @"";
    NSString *lSha8 = lSha.length >= 8 ? [lSha substringToIndex:8] : @"--------";
    NSString *lPath = [e[@"local_path"] description] ?: @"";

    NSString *badge = MCLoc(@"已同步", @"Synced");
    UIColor *badgeColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.65 alpha:1.0];
    if ([st isEqualToString:@"cloud_only"] || [st isEqualToString:@"cloud_newer"]) {
        badge = MCLoc(@"待拉取", @"Pull Needed");
        badgeColor = [UIColor colorWithRed:0.42 green:0.82 blue:1.0 alpha:1.0];
    } else if ([st isEqualToString:@"local_only"] || [st isEqualToString:@"local_newer"]) {
        badge = MCLoc(@"待上传", @"Push Needed");
        badgeColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:1.0];
    } else if ([st isEqualToString:@"conflict"]) {
        badge = MCLoc(@"冲突", @"Conflict");
        badgeColor = [UIColor colorWithRed:1.0 green:0.44 blue:0.42 alpha:1.0];
    }
    pathLbl.text = [NSString stringWithFormat:@"[%@] %@", badge, cPath];
    pathLbl.textColor = badgeColor;
    detLbl.text = [NSString stringWithFormat:
        MCLoc(@"云端: %@ · %@ · SHA1 %@ | 本机: %@ (SHA1 %@)",
              @"Cloud: %@ · %@ · SHA1 %@ | Local: %@ (SHA1 %@)"),
        cExists ? mc_cloud_fmt_bytes(cSz) : MCLoc(@"无", @"None"),
        cExists ? mc_cloud_fmt_time(cTs) : @"--",
        cSha8,
        lExists ? mc_cloud_fmt_bytes(lSz) : MCLoc(@"缺失", @"Missing"),
        lExists ? lSha8 : @"--------"];
    locLbl.text = [NSString stringWithFormat:@"→ %@", lPath];
    return cell;
}

@end
