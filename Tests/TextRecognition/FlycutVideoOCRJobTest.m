#import "FlycutVideoOCRJob.h"
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, const char **argv)
{
    if (argc != 5) return 2;
    if (strcmp(argv[1], "--level") == 0) {
        char input[4096];
        while (read(STDIN_FILENO, input, sizeof input) > 0) {}
        int first = open("first-vision-frame", O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (first >= 0) {
            close(first);
            return puts("Clipboard test") < 0;
        }
        if (errno != EEXIST) return 2;
        int signalFD = open("vision-started", O_WRONLY);
        pid_t pid = getpid();
        if (signalFD < 0 || write(signalFD, &pid, sizeof pid) != sizeof pid) return 2;
        close(signalFD);
        for (;;) pause();
    }
    @autoreleasepool {
        NSString *mode = [NSString stringWithUTF8String:argv[4]];
        int fd = open(argv[3], O_RDONLY | O_CLOEXEC);
        if (fd < 0) return 2;
        double deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9 + 20;
        NSString *decoder = [NSString stringWithUTF8String:argv[1]];
        NSString *worker = [NSString stringWithUTF8String:argv[2]];
        FlycutVideoOCRRequest request = {{fd, decoder, {2 << 20, 8 << 20, 500000, 8, 8000000, deadline}, nil},
            worker, @"accurate", @"en-US"};
        BOOL cancel = [mode isEqual:@"cancel"], deny = [mode isEqual:@"deny"];
        BOOL fail = [mode isEqual:@"fail"];
        __block NSUInteger calls = 0;
        __block NSUInteger observations = 0;
        __block pid_t activePID = 0;
        int startupFD = cancel ? open("vision-started", O_RDWR | O_NONBLOCK | O_CLOEXEC) : -1;
        if (cancel && startupFD < 0) return 2;
        FlycutVideoOCRJob *job = [FlycutVideoOCRJob startWithRequest:request classifier:^FlycutVideoOCRClassification(NSString *raw) {
            NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            observations++;
            if (!NSThread.isMainThread || !([trimmed isEqual:@"Clipboard test"] || [trimmed isEqual:@"Clipboard tests"])) {
                fprintf(stderr, "unexpected synthetic observation: %s\n", raw.UTF8String);
                _exit(3);
            }
            return deny && [trimmed isEqual:@"Clipboard tests"] && [raw rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound
                ? FlycutVideoOCRSensitive : FlycutVideoOCRSafe;
        } completion:^(FlycutVideoOCRResult result, NSString *text, NSError *error) {
            FlycutVideoOCRResult expected = cancel ? FlycutVideoOCRCancelled : deny ? FlycutVideoOCRRejected
                : fail ? FlycutVideoOCRVisionFailed : FlycutVideoOCRSuccess;
            NSString *expectedText = expected == FlycutVideoOCRSuccess
                ? @"[0s-2s] Clipboard test\n[4s] Clipboard tests\n[6s] Clipboard test" : nil;
            if (!NSThread.isMainThread || ++calls != 1 || error || result != expected
                || (expectedText ? ![expectedText isEqual:text] : text != nil)) {
                fprintf(stderr, "synthetic job %s returned %ld, expected %ld (text: %s)\n", argv[4], (long)result,
                    (long)expected, text.UTF8String ?: "none");
                _exit(1);
            }
            if (cancel) {
                int status;
                if (activePID <= 0 || observations != 2 || waitpid(activePID, &status, WNOHANG) != -1 || errno != ECHILD
                    || kill(activePID, 0) != -1 || errno != ESRCH) {
                    fprintf(stderr, "cancel did not reap the active second worker after classifying the first frame\n");
                    _exit(1);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{ _exit(calls == 1 ? 0 : 1); });
        }];
        close(fd);
        if (cancel) {
            dispatch_source_t startup = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)startupFD, 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(startup, ^{
                if (read(startupFD, &activePID, sizeof activePID) != sizeof activePID || activePID <= 0 || kill(activePID, 0) != 0) _exit(5);
                [job cancel];
                dispatch_source_cancel(startup);
            });
            dispatch_source_set_cancel_handler(startup, ^{ close(startupFD); });
            dispatch_resume(startup);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ _exit(4); });
        CFRunLoopRun();
        return 4;
    }
}
