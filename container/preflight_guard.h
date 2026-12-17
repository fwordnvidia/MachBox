// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    uint64_t physicalBytes;
    uint64_t availableBytes;
    double physicalGB;
    uint64_t availableMB;
    BOOL isHighMemoryDevice;          // physical >= 7.5 GiB
    BOOL highMemEntitlementMissing;   // isHighMemoryDevice && available < 3584 MiB
    BOOL shouldWarn;
} MCPreflightMemoryStatus;

/// Queries `os_proc_available_memory()` and `NSProcessInfo.processInfo.physicalMemory`.
MCPreflightMemoryStatus MCPreflightCheckMemoryForMode(NSString *mode, BOOL bypassFlag);

/// Presents a memory entitlement warning sheet when `status.shouldWarn` is YES.
void MCPresentMemoryGuardAlertOnVC(UIViewController *vc,
                                   MCPreflightMemoryStatus status,
                                   NSString *gameTitle,
                                   void (^onBypass)(void),
                                   void (^ _Nullable onCancel)(void));

/// Presents the compliance `csops` (`CS_DEBUGGED`) live-polling JIT activation wizard.
@interface MCJitWizardViewController : UIViewController
@property (nonatomic, copy) NSString *gameTitle;
@property (nonatomic, strong, nullable) UIColor *accentColor;
@property (nonatomic, assign) BOOL standalonePanelMode;
@property (nonatomic, copy, nullable) void (^onJitReady)(void);
@property (nonatomic, copy, nullable) void (^onCancel)(void);
@end

/// Checks `.crash_blackbox.json` for abnormal termination during the prior boot and
/// shows a diagnostic modal (covering Stage 04 dylib/symbol, 04->05 GPU/shader, or 05 Jetsam OOM).
void MCPresentBlackboxDiagnosisIfNeededOnVC(UIViewController *vc, const char *homeDir);

/// Shows an alert if a stale launch ticket (>45s old) was discarded during startup.
void MCPresentExpiredTicketAlertIfNeededOnVC(UIViewController *vc, BOOL ticketExpired);

/// Presents bundled GPLv3 / Exception / Third-Party notices inside the container UI.
void MCPresentLicensesViewerOnVC(UIViewController *vc);

NS_ASSUME_NONNULL_END
