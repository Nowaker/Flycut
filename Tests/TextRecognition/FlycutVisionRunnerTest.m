#import "../../TextRecognition/FlycutVisionRunner.h"
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const size_t BlockSize = 256 * 1024;

static int Child(const char *mode)
{
    if (!strcmp(mode, "early")) {
        close(STDIN_FILENO);
        return 2;
    }
    if (!strcmp(mode, "duplex") || !strcmp(mode, "overflow")) {
        for (size_t i = 0; i < BlockSize; i++) fputc('x', stdout);
        if (!strcmp(mode, "overflow")) {
            for (size_t i = 0; i < 1024 * 1024; i++) fputc('x', stdout);
        }
        fflush(stdout);
    }
    size_t readBytes = 0;
    for (int byte; (byte = getchar()) != EOF; readBytes++) {
        if (byte != 'A') return 2;
    }
    if (ferror(stdin) || readBytes != BlockSize) return 2;

    if (!strcmp(mode, "hang")) {
        FILE *marker = fopen(getenv("FLYCUT_TEST_PID_FILE"), "w");
        if (!marker) return 2;
        fprintf(marker, "%d\n", getpid());
        fclose(marker);
        for (;;) pause();
    }
    if (!strcmp(mode, "duplex")) fputc('\n', stdout);
    if (!strcmp(mode, "invalid")) fputc(0xff, stdout);
    fputs("synthetic stderr must be discarded\n", stderr);
    return 0;
}

static void Check(BOOL condition, const char *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        exit(1);
    }
}

static pid_t ChildPID(NSString *marker)
{
    NSString *value = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:NULL];
    return value.intValue;
}

int main(int argc, char *argv[])
{
    if (argc == 5 && !strcmp(argv[1], "--level") && !strcmp(argv[3], "--languages")) return Child(argv[4]);
    @autoreleasepool {
        Check(argc == 2, "missing PID marker path");
        NSString *testPath = [NSString stringWithUTF8String:argv[0]];
        NSString *marker = [NSString stringWithUTF8String:argv[1]];
        Check(setenv("FLYCUT_TEST_PID_FILE", argv[1], 1) == 0, "could not set marker path");
        NSMutableData *image = [NSMutableData dataWithLength:BlockSize];
        memset(image.mutableBytes, 'A', image.length);
        NSString *expectedText = [[@"" stringByPaddingToLength:BlockSize withString:@"x" startingAtIndex:0]
            stringByAppendingString:@"\n"];

        const struct {
            const char *mode;
            FlycutVisionResult expected;
        } cases[] = {
            {"duplex", FlycutVisionResultSuccess}, {"empty", FlycutVisionResultNoText},
            {"early", FlycutVisionResultFailed}, {"overflow", FlycutVisionResultFailed},
            {"invalid", FlycutVisionResultFailed}, {"hang", FlycutVisionResultTimedOut},
            {"hang", FlycutVisionResultCancelled},
        };
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
            const char *mode = cases[i].mode;
            const FlycutVisionResult expected = cases[i].expected;
            __block unsigned callbacks = 0;
            if (expected == FlycutVisionResultCancelled) {
                Check(unlink(marker.fileSystemRepresentation) == 0, "could not clear previous test marker");
            }
            FlycutVisionJob *job = [FlycutVisionJob startWithHelperPath:testPath imageData:image
                level:@"accurate" languages:[NSString stringWithUTF8String:mode]
                timeout:expected == FlycutVisionResultTimedOut ? 2 : 10
                completion:^(FlycutVisionResult result, NSString *text) {
                    Check([NSThread isMainThread], "completion did not run on main");
                    Check(++callbacks == 1, "duplicate completion");
                    Check(result == expected, mode);
                    Check(expected == FlycutVisionResultSuccess ? [text isEqualToString:expectedText] : text == nil,
                        "incorrect completion text");
                }];
            unsigned ticks = 0;
            while (!callbacks && ticks++ < 240) {
                if (expected == FlycutVisionResultCancelled && ChildPID(marker) > 0) [job cancel];
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
            }
            Check(callbacks == 1, "completion missing");
            if (!strcmp(mode, "hang")) {
                pid_t pid = ChildPID(marker);
                Check(pid > 0 && kill(pid, 0) == -1 && errno == ESRCH, "completion left a child alive or unreaped");
            }
        }
        printf("PASS: duplex I/O, no text, early exit, output cap, UTF-8 rejection, timeout and cancellation\n");
    }
    return 0;
}
