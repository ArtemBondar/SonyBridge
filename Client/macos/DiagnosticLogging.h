#pragma once
#import <Foundation/Foundation.h>

// Read the same persistent preference as the Settings switch on each event, including
// callbacks on background threads. NSUserDefaults is thread-safe and defaults to NO.
static inline BOOL SHCDiagnosticsEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"ExtendedDiagnosticLogging"];
}

#define SHC_DIAGNOSTIC(...) do { if (SHCDiagnosticsEnabled()) NSLog(__VA_ARGS__); } while (0)
