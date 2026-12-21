//
//  main.m
//  Flycut
//
//  Flycut by Gennadiy Potapov and contributors. Based on Jumpcut by Steve Cook.
//  Copyright 2011 General Arcade. All rights reserved.
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import <Cocoa/Cocoa.h>
#import "FlycutStartupDiagnostics.h"
#include <stdio.h>
#include <string.h>
#include <time.h>

static bool startupDiagnosticsEnabled;

bool FlycutStartupDiagnosticsEnabled(void)
{
    return startupDiagnosticsEnabled;
}

static void logStartupStageAt(const char *stage, uint64_t monotonicNanoseconds)
{
    fprintf(stderr, "flycut-startup %s monotonic_ns=%llu\n", stage, (unsigned long long)monotonicNanoseconds);
}

void FlycutLogStartupStage(const char *stage)
{
    if (startupDiagnosticsEnabled) {
        logStartupStageAt(stage, clock_gettime_nsec_np(CLOCK_MONOTONIC));
    }
}

int main(int argc, char *argv[])
{
#if defined(DEBUG) && defined(FLYCUT_OCR_HISTORY_QA) && (FLYCUT_OCR_HISTORY_QA + 0)
    extern int FlycutRunOCRHistoryQA(int argc, char *argv[]);
    return FlycutRunOCRHistoryQA(argc, argv);
#else
    uint64_t mainEntry = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--flycut-startup-diagnostics") == 0) {
            startupDiagnosticsEnabled = true;
            logStartupStageAt("main.entry", mainEntry);
            break;
        }
    }
    return NSApplicationMain(argc,  (const char **) argv);
#endif
}
