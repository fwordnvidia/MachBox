// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import "steam_workshop_ui.h"
#import "steam_cloud_manager.h"
#import "mc_i18n.h"
#include "include/machbox_core.h"

static NSDictionary *mc_ws_parse_data_copy(NSData *data) {
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : @{@"ok": @NO, @"error": @"invalid json"};
}

static NSString *mc_ws_call_local(NSDictionary *req) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"{}";
}

@implementation MCSteamWorkshopManager

+ (instancetype)shared {
    static MCSteamWorkshopManager *sInst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInst = [[MCSteamWorkshopManager alloc] init];
    });
    return sInst;
}

- (NSString *)workshopRootForGameDir:(NSString *)gameDir {
    return gameDir ?: NSTemporaryDirectory();
}

- (NSArray<NSDictionary *> *)loadLocalItemsForAppId:(uint32_t)appId workshopRoot:(NSString *)workshopRoot {
    NSString *req = mc_ws_call_local(@{
        @"action": @"list",
        @"workshop_root": workshopRoot ?: @"",
        @"app_id": @(appId),
    });
    char *raw = machbox_steam_workshop_local_json(req.UTF8String);
    NSDictionary *res = @{@"ok": @NO};
    if (raw) {
        NSData *d = [NSData dataWithBytes:raw length:strlen(raw)];
        machbox_free_string(raw);
        res = mc_ws_parse_data_copy(d);
    }
    return [res[@"items"] isKindOfClass:NSArray.class] ? res[@"items"] : @[];
}

- (BOOL)setItemId:(uint64_t)itemId enabled:(BOOL)enabled forAppId:(uint32_t)appId workshopRoot:(NSString *)workshopRoot {
    NSString *req = mc_ws_call_local(@{
        @"action": @"set_enabled",
        @"workshop_root": workshopRoot ?: @"",
        @"app_id": @(appId),
        @"item_id": @(itemId),
        @"enabled": @(enabled),
    });
    char *raw = machbox_steam_workshop_local_json(req.UTF8String);
    NSDictionary *res = @{@"ok": @NO};
    if (raw) {
        NSData *d = [NSData dataWithBytes:raw length:strlen(raw)];
        machbox_free_string(raw);
        res = mc_ws_parse_data_copy(d);
    }
    return [res[@"ok"] boolValue];
}

- (BOOL)deleteItemId:(uint64_t)itemId forAppId:(uint32_t)appId workshopRoot:(NSString *)workshopRoot {
    NSString *req = mc_ws_call_local(@{
        @"action": @"delete",
        @"workshop_root": workshopRoot ?: @"",
        @"app_id": @(appId),
        @"item_id": @(itemId),
    });
    char *raw = machbox_steam_workshop_local_json(req.UTF8String);
    NSDictionary *res = @{@"ok": @NO};
    if (raw) {
        NSData *d = [NSData dataWithBytes:raw length:strlen(raw)];
        machbox_free_string(raw);
        res = mc_ws_parse_data_copy(d);
    }
    return [res[@"ok"] boolValue];
}

- (NSString * _Nullable)prepareArmWorkshopSymlinkForAppId:(uint32_t)appId
                                            workshopRoot:(NSString *)workshopRoot
                                                 gameDir:(NSString *)gameDir {
    NSString *req = mc_ws_call_local(@{
        @"action": @"prepare_arm_link",
        @"workshop_root": workshopRoot ?: @"",
        @"app_id": @(appId),
        @"game_dir": gameDir ?: @"",
    });
    char *raw = machbox_steam_workshop_local_json(req.UTF8String);
    NSDictionary *res = @{@"ok": @NO};
    if (raw) {
        NSData *d = [NSData dataWithBytes:raw length:strlen(raw)];
        machbox_free_string(raw);
        res = mc_ws_parse_data_copy(d);
    }
    if ([res[@"ok"] boolValue] && [res[@"content_dir"] isKindOfClass:NSString.class]) {
        return res[@"content_dir"];
    }
    return nil;
}

- (void)queryWorkshopAction:(NSString *)action
                      appId:(uint32_t)appId
                      order:(NSString * _Nullable)order
                      query:(NSString * _Nullable)query
                     itemId:(uint64_t)itemId
                 completion:(void (^)(BOOL ok, NSArray<NSDictionary *> *items, NSString *message))completion {
    NSString *sessJSON = [[MCSteamCloudManager shared] activeSteamSessionJSON];
    if (!sessJSON.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(NO, @[], MCLoc(@"请先在 Steam 直装页登录账号", @"Sign in via Steam Store first"));
        });
        return;
    }
    NSMutableDictionary *req = [@{
        @"action": action ?: @"subscribed",
        @"app_id": @(appId),
        @"session_json": sessJSON,
        @"page": @1,
    } mutableCopy];
    if (order.length) req[@"order"] = order;
    if (query.length) req[@"query"] = query;
    if (itemId != 0) req[@"item_id"] = @(itemId);
    NSString *reqStr = mc_ws_call_local(req);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = machbox_steam_workshop_query_json(reqStr.UTF8String);
        NSDictionary *res = @{@"ok": @NO};
        if (raw) {
            NSData *d = [NSData dataWithBytes:raw length:strlen(raw)];
            machbox_free_string(raw);
            res = mc_ws_parse_data_copy(d);
        }
        BOOL ok = [res[@"ok"] boolValue];
        NSArray *items = [res[@"items"] isKindOfClass:NSArray.class] ? res[@"items"] : @[];
        NSString *msg = ok
            ? [NSString stringWithFormat:MCLoc(@"已获取 %lu 个创意工坊条目", @"Loaded %lu Workshop items"), (unsigned long)items.count]
            : ([res[@"error"] description] ?: MCLoc(@"创意工坊查询失败", @"Workshop query failed"));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, items, msg);
        });
    });
}

- (void)downloadWorkshopItem:(NSDictionary *)item
                workshopRoot:(NSString *)workshopRoot
                  completion:(void (^)(BOOL ok, NSString *message))completion {
    NSString *sessJSON = [[MCSteamCloudManager shared] activeSteamSessionJSON] ?: @"";
    NSMutableDictionary *req = [@{
        @"workshop_root": workshopRoot ?: @"",
        @"item": item ?: @{},
    } mutableCopy];
    if (sessJSON.length > 0) req[@"session_json"] = sessJSON;
    NSString *reqStr = mc_ws_call_local(req);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = machbox_steam_workshop_download_json(reqStr.UTF8String);
        NSDictionary *res = @{@"ok": @NO};
        if (raw) {
            NSData *d = [NSData dataWithBytes:raw length:strlen(raw)];
            machbox_free_string(raw);
            res = mc_ws_parse_data_copy(d);
        }
        BOOL ok = [res[@"ok"] boolValue];
        NSString *msg = ok
            ? [NSString stringWithFormat:MCLoc(@"Mod 已安装 (%@ B)", @"Mod installed (%@ B)"), res[@"size_bytes"] ?: @0]
            : ([res[@"error"] description] ?: MCLoc(@"Mod 下载失败", @"Mod download failed"));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, msg);
        });
    });
}

@end

@interface MCSteamWorkshopViewController ()
@property (nonatomic, strong) UISegmentedControl *modeSeg;
@property (nonatomic, strong) UITextField *inputField;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSArray<NSDictionary *> *displayedItems;
@property (nonatomic, assign) NSInteger focusedRow;
@end

@implementation MCSteamWorkshopViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    // v0.7.0 solid translucent dark theme (zero backdrop blur).
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.98];

    UIStackView *root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 12;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:root];

    UIStackView *header = [UIStackView new];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;

    UILabel *titleLbl = [UILabel new];
    titleLbl.text = [NSString stringWithFormat:@"🧩 %@ · %@",
                     MCLoc(@"创意工坊", @"Workshop"),
                     self.gameTitle.length ? self.gameTitle : [NSString stringWithFormat:@"App %u", self.appId]];
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    [header addArrangedSubview:titleLbl];

    UIView *spacer = [UIView new];
    [spacer setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [header addArrangedSubview:spacer];

    UIButtonConfiguration *closeCfg = [UIButtonConfiguration plainButtonConfiguration];
    closeCfg.title = MCLoc(@"关闭", @"Close");
    closeCfg.baseForegroundColor = UIColor.whiteColor;
    closeCfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 14, 6, 14);
    UIButton *closeBtn = [UIButton buttonWithConfiguration:closeCfg primaryAction:nil];
    closeBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    closeBtn.layer.cornerRadius = 10;
    [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [header addArrangedSubview:closeBtn];
    [root addArrangedSubview:header];

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
        MCLoc(@"已订阅", @"Subscribed"),
        MCLoc(@"热门榜单", @"Popular"),
        MCLoc(@"关键词搜索", @"Search"),
        MCLoc(@"ID 直装", @"Direct ID"),
    ]];
    seg.selectedSegmentIndex = 0;
    seg.selectedSegmentTintColor = [UIColor colorWithRed:0.20 green:0.52 blue:0.86 alpha:1.0];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.85 alpha:1.0]} forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor} forState:UIControlStateSelected];
    [seg addTarget:self action:@selector(onModeChanged:) forControlEvents:UIControlEventValueChanged];
    self.modeSeg = seg;
    [root addArrangedSubview:seg];

    UIStackView *inputRow = [UIStackView new];
    inputRow.axis = UILayoutConstraintAxisHorizontal;
    inputRow.spacing = 8;
    UITextField *tf = [UITextField new];
    tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    tf.textColor = UIColor.whiteColor;
    tf.layer.cornerRadius = 10;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:MCLoc(@"搜索关键词或粘贴 Workshop ID...", @"Search keyword or paste Workshop ID...")
                                                               attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.6 alpha:1.0]}];
    tf.delegate = self;
    [tf.heightAnchor constraintEqualToConstant:38].active = YES;
    self.inputField = tf;
    [inputRow addArrangedSubview:tf];

    UIButtonConfiguration *goCfg = [UIButtonConfiguration plainButtonConfiguration];
    goCfg.title = MCLoc(@"拉取", @"Fetch");
    goCfg.baseForegroundColor = UIColor.whiteColor;
    goCfg.contentInsets = NSDirectionalEdgeInsetsMake(0, 16, 0, 16);
    UIButton *goBtn = [UIButton buttonWithConfiguration:goCfg primaryAction:nil];
    goBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.46 blue:0.80 alpha:1.0];
    goBtn.layer.cornerRadius = 10;
    [goBtn addTarget:self action:@selector(onFetchTapped) forControlEvents:UIControlEventTouchUpInside];
    [inputRow addArrangedSubview:goBtn];
    [root addArrangedSubview:inputRow];

    UILabel *st = [UILabel new];
    st.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    st.textColor = [UIColor colorWithRed:0.62 green:0.86 blue:0.98 alpha:1.0];
    st.text = MCLoc(@"本地清单模式（启停无损保留文件）", @"Local manifest mode (disable keeps files)");
    self.statusLabel = st;
    [root addArrangedSubview:st];

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.09];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = 64;
    self.tableView = tv;
    [root addArrangedSubview:tv];

    UILayoutGuide *sg = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [root.topAnchor constraintEqualToAnchor:sg.topAnchor constant:16],
        [root.bottomAnchor constraintEqualToAnchor:sg.bottomAnchor constant:-12],
        [root.leadingAnchor constraintEqualToAnchor:sg.leadingAnchor constant:20],
        [root.trailingAnchor constraintEqualToAnchor:sg.trailingAnchor constant:-20],
    ]];

    [self reloadLocalItems];
    if (self.displayedItems.count == 0 && [[MCSteamCloudManager shared] activeSteamSessionJSON].length > 0 && self.appId > 0) {
        [self fetchSubscribedAndMerge];
    }
}

- (void)fetchSubscribedAndMerge {
    NSString *wsRoot = [[MCSteamWorkshopManager shared] workshopRootForGameDir:self.gameDir];
    NSArray<NSDictionary *> *localItems = [[MCSteamWorkshopManager shared] loadLocalItemsForAppId:self.appId workshopRoot:wsRoot];
    NSMutableDictionary<NSString *, NSDictionary *> *localById = [NSMutableDictionary dictionary];
    for (NSDictionary *loc in localItems) {
        NSString *key = [loc[@"id"] description];
        if (key.length) localById[key] = loc;
    }

    self.statusLabel.text = MCLoc(@"正在从 Steam 同步已订阅列表...", @"Fetching subscribed Workshop items...");
    __weak typeof(self) weakSelf = self;
    [[MCSteamWorkshopManager shared] queryWorkshopAction:@"subscribed"
                                                   appId:self.appId
                                                   order:nil
                                                   query:nil
                                                  itemId:0
                                              completion:^(BOOL ok, NSArray<NSDictionary *> *remoteItems, NSString *message) {
        if (!weakSelf) return;
        NSMutableArray<NSDictionary *> *merged = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSDictionary *loc in localItems) {
            NSMutableDictionary *m = [loc mutableCopy];
            m[@"installed"] = @YES;
            NSString *k = [m[@"id"] description];
            if (k.length) [seen addObject:k];
            [merged addObject:m];
        }
        NSUInteger remoteOnly = 0;
        if (ok) {
            for (NSDictionary *rem in remoteItems) {
                NSString *k = [rem[@"id"] description];
                if (k.length && [seen containsObject:k]) continue;
                NSMutableDictionary *m = [rem mutableCopy];
                m[@"installed"] = @NO;
                m[@"enabled"] = @NO;
                if (k.length) [seen addObject:k];
                [merged addObject:m];
                remoteOnly++;
            }
        }
        weakSelf.displayedItems = merged;
        if (ok) {
            weakSelf.statusLabel.text = [NSString stringWithFormat:
                MCLoc(@"已同步：本地已安装 %lu · 线上未下载 %lu", @"Synced: %lu installed · %lu cloud-subscribed"),
                (unsigned long)localItems.count, (unsigned long)remoteOnly];
        } else {
            weakSelf.statusLabel.text = [NSString stringWithFormat:
                MCLoc(@"本地 %lu 个（线上同步失败：%@）", @"%lu local (remote failed: %@)"),
                (unsigned long)localItems.count, message ?: @"error"];
        }
        [weakSelf.tableView reloadData];
    }];
}

- (void)reloadLocalItems {
    NSString *wsRoot = [[MCSteamWorkshopManager shared] workshopRootForGameDir:self.gameDir];
    NSArray *items = [[MCSteamWorkshopManager shared] loadLocalItemsForAppId:self.appId workshopRoot:wsRoot];
    self.displayedItems = items;
    NSUInteger enabledCnt = 0;
    for (NSDictionary *it in items) {
        if ([it[@"enabled"] boolValue]) enabledCnt++;
    }
    self.statusLabel.text = [NSString stringWithFormat:MCLoc(@"本地 Mod：%lu 个（启用 %lu / 停用 %lu）", @"Local Mods: %lu (%lu enabled / %lu disabled)"),
                             (unsigned long)items.count, (unsigned long)enabledCnt, (unsigned long)(items.count - enabledCnt)];
    [self.tableView reloadData];
}

- (void)onModeChanged:(UISegmentedControl *)sender {
    if (sender.selectedSegmentIndex == 0) {
        [self reloadLocalItems];
    } else if (sender.selectedSegmentIndex == 1) {
        [self onFetchTapped];
    }
}

- (void)onFetchTapped {
    NSInteger idx = self.modeSeg.selectedSegmentIndex;
    if (idx == 0) {
        [self fetchSubscribedAndMerge];
        return;
    }
    __weak typeof(self) weakSelf = self;
    NSString *action = @"browse";
    NSString *order = @"trend";
    NSString *q = self.inputField.text ?: @"";
    uint64_t itemId = 0;
    if (idx == 2) {
        order = @"search";
    } else if (idx == 3) {
        action = @"details";
        itemId = strtoull(q.UTF8String, NULL, 10);
        if (itemId == 0) {
            self.statusLabel.text = MCLoc(@"请输入有效的 Workshop ID", @"Enter a valid Workshop ID");
            return;
        }
    }
    self.statusLabel.text = MCLoc(@"正在连接 Steam PublishedFile...", @"Querying Steam PublishedFile...");
    [[MCSteamWorkshopManager shared] queryWorkshopAction:action
                                                   appId:self.appId
                                                   order:order
                                                   query:q
                                                  itemId:itemId
                                              completion:^(BOOL ok, NSArray<NSDictionary *> *items, NSString *message) {
        weakSelf.statusLabel.text = message;
        if (ok) {
            weakSelf.displayedItems = items;
            [weakSelf.tableView reloadData];
        }
    }];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    [self onFetchTapped];
    return YES;
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - UITableViewDataSource / Delegate

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.displayedItems.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ws_cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"ws_cell"];
        cell.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
        cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
        UISwitch *sw = [UISwitch new];
        [sw addTarget:self action:@selector(onToggleModSwitch:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    }
    NSDictionary *item = self.displayedItems[(NSUInteger)indexPath.row];
    cell.textLabel.text = [item[@"title"] description] ?: [NSString stringWithFormat:@"Mod %@", item[@"id"]];
    BOOL enabled = [item[@"enabled"] boolValue];
    BOOL installed = (self.modeSeg.selectedSegmentIndex == 0)
        ? (item[@"installed"] == nil || [item[@"installed"] boolValue])
        : NO;
    uint64_t sz = [item[@"size_bytes"] unsignedLongLongValue];
    NSString *stateTxt = nil;
    if (self.modeSeg.selectedSegmentIndex == 0) {
        if (!installed) {
            stateTxt = MCLoc(@"未下载 · 点击安装", @"Not downloaded · Tap to install");
        } else {
            stateTxt = enabled ? MCLoc(@"已启用", @"Enabled") : MCLoc(@"已停用（保留文件）", @"Disabled (kept)");
        }
    } else {
        stateTxt = MCLoc(@"点击下载安装", @"Tap to download");
    }
    cell.detailTextLabel.text = [NSString stringWithFormat:@"ID %@  ·  %llu B  ·  %@",
                                 item[@"id"], (unsigned long long)sz, stateTxt];
    UISwitch *sw = (UISwitch *)cell.accessoryView;
    sw.tag = indexPath.row;
    sw.hidden = !(self.modeSeg.selectedSegmentIndex == 0 && installed);
    sw.on = enabled;
    cell.layer.borderWidth = (indexPath.row == self.focusedRow) ? 1.5 : 0.0;
    cell.layer.borderColor = [UIColor colorWithRed:0.35 green:0.78 blue:1.0 alpha:0.85].CGColor;
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (self.modeSeg.selectedSegmentIndex != 0) return NO;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.displayedItems.count) return NO;
    NSDictionary *item = self.displayedItems[(NSUInteger)indexPath.row];
    return (item[@"installed"] == nil || [item[@"installed"] boolValue]);
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.displayedItems.count) return;
    NSDictionary *item = self.displayedItems[(NSUInteger)indexPath.row];
    uint64_t modId = [item[@"id"] unsignedLongLongValue];
    NSString *wsRoot = [[MCSteamWorkshopManager shared] workshopRootForGameDir:self.gameDir];
    [[MCSteamWorkshopManager shared] deleteItemId:modId forAppId:self.appId workshopRoot:wsRoot];
    [self reloadLocalItems];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.displayedItems.count) return;
    NSDictionary *item = self.displayedItems[(NSUInteger)indexPath.row];
    BOOL installed = (item[@"installed"] == nil || [item[@"installed"] boolValue]);
    if (self.modeSeg.selectedSegmentIndex == 0 && installed) return;
    NSString *wsRoot = [[MCSteamWorkshopManager shared] workshopRootForGameDir:self.gameDir];
    self.statusLabel.text = [NSString stringWithFormat:MCLoc(@"正在下载 %@...", @"Downloading %@..."), item[@"title"] ?: item[@"id"]];
    __weak typeof(self) weakSelf = self;
    [[MCSteamWorkshopManager shared] downloadWorkshopItem:item workshopRoot:wsRoot completion:^(BOOL ok, NSString *message) {
        weakSelf.statusLabel.text = message;
        if (ok) {
            weakSelf.modeSeg.selectedSegmentIndex = 0;
            [weakSelf reloadLocalItems];
        }
    }];
}

- (void)onToggleModSwitch:(UISwitch *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)self.displayedItems.count) return;
    NSDictionary *item = self.displayedItems[(NSUInteger)row];
    uint64_t modId = [item[@"id"] unsignedLongLongValue];
    NSString *wsRoot = [[MCSteamWorkshopManager shared] workshopRootForGameDir:self.gameDir];
    [[MCSteamWorkshopManager shared] setItemId:modId enabled:sender.on forAppId:self.appId workshopRoot:wsRoot];
    [self reloadLocalItems];
}

#pragma mark - MCGamepadNavTarget

- (void)handleGamepadAction:(MCGamepadAction)action {
    switch (action) {
        case MCGamepadActionUp:
            if (self.focusedRow > 0) self.focusedRow--;
            [self.tableView reloadData];
            break;
        case MCGamepadActionDown:
            if (self.focusedRow + 1 < (NSInteger)self.displayedItems.count) self.focusedRow++;
            [self.tableView reloadData];
            break;
        case MCGamepadActionLB:
            if (self.modeSeg.selectedSegmentIndex > 0) {
                self.modeSeg.selectedSegmentIndex -= 1;
                [self onModeChanged:self.modeSeg];
            }
            break;
        case MCGamepadActionRB:
            if (self.modeSeg.selectedSegmentIndex + 1 < self.modeSeg.numberOfSegments) {
                self.modeSeg.selectedSegmentIndex += 1;
                [self onModeChanged:self.modeSeg];
            }
            break;
        case MCGamepadActionConfirm:
            if (self.modeSeg.selectedSegmentIndex == 0 && self.focusedRow < (NSInteger)self.displayedItems.count) {
                NSDictionary *item = self.displayedItems[(NSUInteger)self.focusedRow];
                uint64_t modId = [item[@"id"] unsignedLongLongValue];
                BOOL cur = [item[@"enabled"] boolValue];
                NSString *wsRoot = [[MCSteamWorkshopManager shared] workshopRootForGameDir:self.gameDir];
                [[MCSteamWorkshopManager shared] setItemId:modId enabled:!cur forAppId:self.appId workshopRoot:wsRoot];
                [self reloadLocalItems];
            }
            break;
        case MCGamepadActionBack:
            [self closeTapped];
            break;
        default:
            break;
    }
}

@end
