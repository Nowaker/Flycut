#import "FlycutVisionRunner.h"
#import <dispatch/dispatch.h>

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static const NSUInteger MaximumImageBytes = 64 * 1024 * 1024;
static const NSUInteger MaximumTextBytes = 1024 * 1024;
static const int PollMilliseconds = 25;

static double MonotonicSeconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1e9;
}

static void CloseDescriptor(int *descriptor)
{
    if (*descriptor >= 0) close(*descriptor);
    *descriptor = -1;
}

static BOOL OpenPipe(int descriptors[2])
{
    if (pipe(descriptors) < 0) return NO;
    for (int index = 0; index < 2; index++) {
        if (descriptors[index] <= STDERR_FILENO) {
            int duplicate = fcntl(descriptors[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            if (duplicate < 0) return NO;
            close(descriptors[index]);
            descriptors[index] = duplicate;
        } else if (fcntl(descriptors[index], F_SETFD, FD_CLOEXEC) < 0) {
            return NO;
        }
    }
    return YES;
}

static BOOL SpawnWorker(pid_t *pid, char *const arguments[], int input, int output)
{
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) return NO;
    posix_spawnattr_t attributes;
    int error = posix_spawnattr_init(&attributes);
    if (!error) {
        error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT)
            ?: posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO)
            ?: posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO)
            ?: posix_spawn_file_actions_addclose(&actions, input)
            ?: posix_spawn_file_actions_addclose(&actions, output)
            ?: posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
            ?: posix_spawn(pid, arguments[0], &actions, &attributes, arguments, environ);
        posix_spawnattr_destroy(&attributes);
    }
    posix_spawn_file_actions_destroy(&actions);
    return error == 0;
}

static pid_t WaitForWorker(pid_t pid, int *status, int options)
{
    pid_t waited;
    do {
        waited = waitpid(pid, status, options);
    } while (waited < 0 && errno == EINTR);
    return waited;
}

@implementation FlycutVisionJob

- (void)cancel
{
    @synchronized (self) {
        _cancelled = YES;
    }
}

- (FlycutVisionResult)interruptionAtDeadline:(double)deadline
{
    @synchronized (self) {
        if (_cancelled) return FlycutVisionResultCancelled;
    }
    return MonotonicSeconds() >= deadline ? FlycutVisionResultTimedOut : FlycutVisionResultSuccess;
}

- (FlycutVisionResult)exchangeWithWorker:(pid_t *)pid
                                  pipes:(struct pollfd [2])pipes
                                  image:(NSData *)image
                               deadline:(double)deadline
                                 output:(NSMutableData *)output
{
    NSUInteger sent = 0;
    const char *bytes = image.bytes;
    for (;;) {
        FlycutVisionResult interruption = [self interruptionAtDeadline:deadline];
        if (interruption != FlycutVisionResultSuccess) return interruption;
        if (sent == image.length) CloseDescriptor(&pipes[0].fd);
        if (pipes[0].fd < 0 && pipes[1].fd < 0) {
            int status;
            pid_t waited = WaitForWorker(*pid, &status, WNOHANG);
            if (waited != 0) {
                // Once waitpid reaps the child (or reports ECHILD), never signal its PID.
                *pid = 0;
                return waited > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0
                    ? FlycutVisionResultSuccess : FlycutVisionResultFailed;
            }
        }

        int milliseconds = (int)MIN(PollMilliseconds, ceil(MAX(0, deadline - MonotonicSeconds()) * 1000));
        int ready = poll(pipes, 2, milliseconds);
        if (ready < 0 && errno != EINTR) return FlycutVisionResultFailed;
        if (ready <= 0) continue;

        if (pipes[1].revents) {
            char buffer[16384];
            ssize_t count = read(pipes[1].fd, buffer, sizeof(buffer));
            if (count == 0) CloseDescriptor(&pipes[1].fd);
            else if (count > 0 && (NSUInteger)count <= MaximumTextBytes - output.length) {
                [output appendBytes:buffer length:(NSUInteger)count];
            } else if (count > 0 || (errno != EINTR && errno != EAGAIN)) {
                return FlycutVisionResultFailed;
            }
        }
        if (pipes[0].revents) {
            ssize_t count = write(pipes[0].fd, bytes + sent, MIN(image.length - sent, 16384));
            if (count > 0) sent += (NSUInteger)count;
            else if (count == 0 || (errno != EINTR && errno != EAGAIN)) return FlycutVisionResultFailed;
        }
    }
}

- (FlycutVisionResult)runWithArguments:(char *const [])arguments
                                image:(NSData *)image
                             deadline:(double)deadline
                               output:(NSMutableData *)output
{
    FlycutVisionResult interruption = [self interruptionAtDeadline:deadline];
    if (interruption != FlycutVisionResultSuccess) return interruption;

    FlycutVisionResult result = FlycutVisionResultFailed;
    int input[] = {-1, -1}, text[] = {-1, -1};
    pid_t pid = 0;
    if (OpenPipe(input) && OpenPipe(text)
        && fcntl(input[1], F_SETNOSIGPIPE, 1) == 0
        && fcntl(input[1], F_SETFL, O_NONBLOCK) == 0
        && fcntl(text[0], F_SETFL, O_NONBLOCK) == 0
        && SpawnWorker(&pid, arguments, input[0], text[1])) {
        CloseDescriptor(&input[0]);
        CloseDescriptor(&text[1]);
        struct pollfd pipes[] = {{input[1], POLLOUT, 0}, {text[0], POLLIN, 0}};
        input[1] = text[0] = -1;
        result = [self exchangeWithWorker:&pid pipes:pipes image:image deadline:deadline output:output];
        CloseDescriptor(&pipes[0].fd);
        CloseDescriptor(&pipes[1].fd);
        // This queue is the sole waiter. An unreaped child still owns its PID.
        if (pid > 0 && WaitForWorker(pid, NULL, WNOHANG) == 0) {
            kill(pid, SIGKILL);
            WaitForWorker(pid, NULL, 0);
        }
    }
    CloseDescriptor(&input[0]);
    CloseDescriptor(&input[1]);
    CloseDescriptor(&text[0]);
    CloseDescriptor(&text[1]);
    return result;
}

+ (instancetype)startWithHelperPath:(NSString *)helperPath
                         imageData:(NSData *)imageData
                             level:(NSString *)level
                         languages:(NSString *)languages
                           timeout:(NSTimeInterval)timeout
                        completion:(FlycutVisionCompletion)completion
{
    NSParameterAssert(completion);
    FlycutVisionJob *job = [[[self alloc] init] autorelease];
    double deadline = MonotonicSeconds() + timeout;
    NSData *image = imageData.length <= MaximumImageBytes ? [imageData copy] : nil;
    NSString *path = [helperPath copy];
    NSString *levelOption = [level copy];
    NSString *languageList = [languages copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            FlycutVisionResult result = FlycutVisionResultFailed;
            NSString *text = nil;
            const char *executable = [path fileSystemRepresentation];
            const char *recognitionLevel = [levelOption UTF8String];
            const char *recognitionLanguages = [languageList UTF8String];
            if (image.length && [path isAbsolutePath] && executable && recognitionLevel && recognitionLanguages
                && isfinite(timeout) && timeout > 0) {
                char *arguments[] = {(char *)executable, "--level", (char *)recognitionLevel,
                    "--languages", (char *)recognitionLanguages, NULL};
                NSMutableData *output = [NSMutableData data];
                result = [job runWithArguments:arguments image:image deadline:deadline output:output];
                if (result == FlycutVisionResultSuccess) {
                    if (output.length == 0) result = FlycutVisionResultNoText;
                    else {
                        text = [[[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding] autorelease];
                        if (!text) result = FlycutVisionResultFailed;
                    }
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, text); });
        }
    });
    [image release];
    [path release];
    [levelOption release];
    [languageList release];
    return job;
}

@end
