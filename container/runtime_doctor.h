// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
#ifndef MACHBOX_RUNTIME_DOCTOR_H
#define MACHBOX_RUNTIME_DOCTOR_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Snapshot of the active host game view / keyboard field state, provided by main.m
/// so `runtime_doctor` can inspect live UIKit responder & layout alignment without
/// circular dependencies on private ViewController classes.
typedef struct {
    BOOL hostActive;
    BOOL windowAttached;
    BOOL windowIsKey;
    BOOL keyboardFieldAttached;
    BOOL keyboardFieldUserInteractionEnabled;
    BOOL keyboardFieldHidden;
    double keyboardFieldAlpha;
    BOOL keyboardVisible;
    CGRect metalViewFrame;
    CGRect containerBounds;
    CGSize guestSize;
    BOOL madeiraHandleLoaded;
    int bootMode;
} MCHostRuntimeDiagSnapshot;

/// Implemented in `main.m` to return current Madeira host state (or zeroed struct in Lobby/ARM).
MCHostRuntimeDiagSnapshot MCCollectHostRuntimeDiagSnapshot(void);

@interface MCRuntimeDoctorViewController : UIViewController

@property (nonatomic, copy, nullable) void (^onDismissRequested)(void);

/// Runs all 8 runtime checks (<1s), persists `Documents/machbox_doctor_report.json`,
/// and returns the structured report dictionary.
+ (NSDictionary<NSString *, id> *)runDiagnosticsAndPersistReport;

/// Formats a structured report dictionary into human-readable Chinese/English plain text.
+ (NSString *)formatPlainTextReport:(NSDictionary<NSString *, id> *)report;

@end

NS_ASSUME_NONNULL_END

#endif /* MACHBOX_RUNTIME_DOCTOR_H */
