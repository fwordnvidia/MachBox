#ifndef SHIM_APPKIT_NS2_CONTROLLER_H
#define SHIM_APPKIT_NS2_CONTROLLER_H

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

extern NSString *const ShimNS2StatusDidChangeNotification;

void ShimNS2BootIfEnabled(void);
BOOL ShimNS2IsEnabled(void);
void ShimNS2SetEnabled(BOOL enabled);
BOOL ShimNS2IsConnected(void);
void ShimNS2ScanNow(void);

BOOL ShimNS2IsOpticalMouseEnabled(void);
void ShimNS2SetOpticalMouseEnabled(BOOL enabled);

BOOL ShimNS2IsSwapABXYEnabled(void);
void ShimNS2SetSwapABXYEnabled(BOOL swapABXY);

BOOL ShimNS2IsSplitPlayersEnabled(void);
void ShimNS2SetSplitPlayersEnabled(BOOL splitPlayers);

NSString *ShimNS2StatusSummary(void);
NSDictionary *ShimNS2TelemetrySnapshot(void);
void ShimNS2SendRumble(float lowAmp, float highAmp);
NSString *ShimNS2BondHostAddress(void);
BOOL ShimNS2SetBondHostAddress(NSString *macOrEmpty);

#ifdef __cplusplus
}
#endif

#endif
