#import "FlycutVideoDecoder.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

NSString *const FlycutVideoDecodeErrorDomain = @"FlycutVideoDecode";

@interface FlycutVideoFrame ()
- (instancetype)initWithTimestamp:(int64_t)timestamp PNG:(NSData *)png;
@end

@implementation FlycutVideoFrame
- (instancetype)initWithTimestamp:(int64_t)timestamp PNG:(NSData *)png
{
    if ((self = [super init])) {
        _timestampMicroseconds = timestamp;
        _PNG = [png copy];
    }
    return self;
}
@end

static FlycutVideoDecodeError Interrupted(FlycutVideoDecodeRequest request)
{
    if (request.cancelled && request.cancelled()) return FlycutVideoCancelled;
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9 >= request.limits.monotonicDeadline ? FlycutVideoTimedOut : 0;
}

static BOOL ValidInput(FlycutVideoDecodeRequest request)
{
    FlycutVideoLimits l = request.limits;
    struct stat info;
    int flags = fcntl(request.descriptor, F_GETFL);
    return request.executable.isAbsolutePath && l.inputBytes > 0 && l.inputBytes <= 64u << 20
        && l.outputBytes > 0 && l.outputBytes <= 64u << 20 && l.pixels > 0 && l.pixels <= 16777216
        && l.frames > 0 && l.frames <= 128 && l.scanMicroseconds > 0 && l.scanMicroseconds <= 60000000
        && isfinite(l.monotonicDeadline) && flags >= 0 && (flags & O_ACCMODE) == O_RDONLY
        && fstat(request.descriptor, &info) == 0 && S_ISREG(info.st_mode)
        && info.st_size > 0 && (uint64_t)info.st_size <= l.inputBytes;
}

static pid_t StartDecoder(FlycutVideoDecodeRequest request, struct pollfd streams[2])
{
    int pipes[2][2] = {{-1, -1}, {-1, -1}};
    int input = fcntl(request.descriptor, F_DUPFD_CLOEXEC, 3);
    pid_t pid = -1;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    if (input < 0 || posix_spawn_file_actions_init(&actions)) goto cleanup;
    if (posix_spawnattr_init(&attributes)) goto closeActions;
    int failure = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT)
        ?: posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO);
    for (int i = 0; i < 2 && !failure; i++) {
        if (pipe(pipes[i]) || pipes[i][0] <= STDERR_FILENO || pipes[i][1] <= STDERR_FILENO
            || fcntl(pipes[i][0], F_SETFL, O_NONBLOCK) < 0) failure = EIO;
        else failure = posix_spawn_file_actions_adddup2(&actions, pipes[i][1], STDOUT_FILENO + i);
    }
    if (!failure) {
        FlycutVideoLimits l = request.limits;
        NSString *filter = [NSString stringWithFormat:@"setpts=PTS-STARTPTS,trim=end=%lldus,select=isnan(prev_selected_t)+gte(t-prev_selected_t\\,2)+gt(scene\\,0.30)*gte(t-prev_selected_t\\,0.25),format=rgb24,settb=1/1000000,showinfo=checksum=0", (long long)l.scanMicroseconds];
        NSString *pixels = [NSString stringWithFormat:@"%lu", (unsigned long)l.pixels];
        NSString *frames = [NSString stringWithFormat:@"%lu", (unsigned long)l.frames];
        const char *path = request.executable.fileSystemRepresentation;
        const char *args[] = {path, "-hide_banner", "-nostats", "-nostdin", "-loglevel", "level+info", "-xerror",
            "-max_alloc", "134217728", "-filter_threads", "1", "-threads", "1", "-protocol_whitelist", "fd",
            "-format_whitelist", "mov", "-f", "mov", "-enable_drefs", "0", "-use_absolute_path", "0",
            "-max_pixels", pixels.UTF8String, "-fd", "0", "-i", "fd:", "-map", "0:V:0", "-an", "-sn", "-dn",
            "-vf", filter.UTF8String, "-frames:v", frames.UTF8String, "-fps_mode", "passthrough",
            "-enc_time_base", "filter", "-c:v", "png", "-threads", "1", "-f", "image2pipe", "pipe:1", NULL};
        char *environment[] = {"LC_ALL=C", "AV_LOG_FORCE_NOCOLOR=1", NULL};
        if (posix_spawn(&pid, path, &actions, &attributes, (char *const *)args, environment)) pid = -1;
        if (pid > 0) for (int i = 0; i < 2; i++) {
            streams[i] = (struct pollfd){pipes[i][0], POLLIN, 0};
            pipes[i][0] = -1;
        }
    }
    posix_spawnattr_destroy(&attributes);
closeActions:
    posix_spawn_file_actions_destroy(&actions);
cleanup:
    if (input >= 0) close(input);
    for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) if (pipes[i][j] >= 0) close(pipes[i][j]);
    return pid;
}

static FlycutVideoDecodeError Collect(FlycutVideoDecodeRequest request, NSArray<NSMutableData *> *output)
{
    struct pollfd streams[2];
    pid_t pid = StartDecoder(request, streams);
    if (pid < 0) return FlycutVideoLaunchFailed;
    NSUInteger caps[] = {request.limits.outputBytes, 256u << 10};
    FlycutVideoDecodeError failure;
    while (!(failure = Interrupted(request))) {
        int status;
        if (streams[0].fd < 0 && streams[1].fd < 0) {
            pid_t waited = waitpid(pid, &status, WNOHANG);
            if (waited > 0) return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : FlycutVideoDecodeFailed;
            if (waited < 0 && errno != EINTR) return FlycutVideoDecodeFailed;
        }
        if (poll(streams, 2, 25) < 0) {
            if (errno == EINTR) continue;
            failure = FlycutVideoDecodeFailed;
            break;
        }
        for (int i = 0; i < 2 && !failure; i++) if (streams[i].revents) {
            uint8_t buffer[16384];
            ssize_t n = read(streams[i].fd, buffer, sizeof buffer);
            if (n == 0) { close(streams[i].fd); streams[i].fd = -1; }
            else if (n > 0 && (NSUInteger)n <= caps[i] - output[i].length) [output[i] appendBytes:buffer length:(NSUInteger)n];
            else if (n > 0) failure = FlycutVideoOutputLimit;
            else if (errno != EINTR && errno != EAGAIN) failure = FlycutVideoDecodeFailed;
        }
        if (failure) break;
    }
    for (int i = 0; i < 2; i++) if (streams[i].fd >= 0) close(streams[i].fd);
    kill(pid, SIGKILL);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    return failure;
}

static uint32_t BigEndian(const uint8_t *bytes)
{
    return (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 | (uint32_t)bytes[2] << 8 | bytes[3];
}

static NSData *NextPNG(NSData *payload, NSUInteger *offset, NSUInteger pixels)
{
    const uint8_t *bytes = payload.bytes;
    NSUInteger start = *offset, end = payload.length;
    if (end - start < 33 || memcmp(bytes + start, "\x89PNG\r\n\x1a\n", 8)
        || memcmp(bytes + start + 8, "\0\0\0\rIHDR", 8)) return nil;
    uint32_t width = BigEndian(bytes + start + 16), height = BigEndian(bytes + start + 20);
    if (!width || !height || width > pixels / height) return nil;
    for (NSUInteger pos = start + 8; end - pos >= 12;) {
        uint32_t size = BigEndian(bytes + pos);
        if (size > end - pos - 12) return nil;
        BOOL last = memcmp(bytes + pos + 4, "IEND", 4) == 0;
        pos += 12 + size;
        if (last) {
            if (size) return nil;
            *offset = pos;
            return [payload subdataWithRange:NSMakeRange(start, pos - start)];
        }
    }
    return nil;
}

static NSArray<FlycutVideoFrame *> *PairFrames(FlycutVideoDecodeRequest request, NSArray<NSData *> *output)
{
    NSString *diagnostics = [[NSString alloc] initWithData:output[1] encoding:NSISOLatin1StringEncoding];
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:@"(?m)^\\[Parsed_showinfo_[0-9]+ @ 0x[0-9a-fA-F]+\\] \\[info\\] n:\\s*([0-9]+)\\s+pts:\\s*([0-9]+)\\s+pts_time:"
        options:0 error:NULL];
    NSArray<NSTextCheckingResult *> *stamps = [pattern matchesInString:diagnostics options:0 range:NSMakeRange(0, diagnostics.length)];
    if (!stamps.count || stamps.count > request.limits.frames) return nil;
    NSMutableArray<FlycutVideoFrame *> *frames = [NSMutableArray array];
    NSUInteger offset = 0, index = 0;
    int64_t previous = -1;
    for (NSTextCheckingResult *stamp in stamps) {
        if (Interrupted(request)) return nil;
        NSString *frameIndex = [diagnostics substringWithRange:[stamp rangeAtIndex:1]];
        int64_t timestamp = [diagnostics substringWithRange:[stamp rangeAtIndex:2]].longLongValue;
        if (frameIndex.longLongValue != (int64_t)index++ || timestamp <= previous || timestamp >= request.limits.scanMicroseconds) return nil;
        previous = timestamp;
        NSData *png = NextPNG(output[0], &offset, request.limits.pixels);
        if (!png) return nil;
        if (![frames.lastObject.PNG isEqualToData:png])
            [frames addObject:[[FlycutVideoFrame alloc] initWithTimestamp:timestamp PNG:png]];
    }
    return offset == output[0].length ? [frames copy] : nil;
}

NSArray<FlycutVideoFrame *> *FlycutDecodeVideo(FlycutVideoDecodeRequest request, NSError **error)
{
    FlycutVideoDecodeError failure = FlycutVideoInvalidInput;
    if (ValidInput(request) && lseek(request.descriptor, 0, SEEK_SET) == 0) {
        NSArray<NSMutableData *> *output = @[[NSMutableData data], [NSMutableData data]];
        failure = Interrupted(request) ?: Collect(request, output);
        if (!failure) {
            NSArray *frames = PairFrames(request, output);
            failure = Interrupted(request);
            if (!failure && frames) return frames;
            if (!failure) failure = FlycutVideoInvalidOutput;
        }
    }
    if (error) *error = [NSError errorWithDomain:FlycutVideoDecodeErrorDomain code:failure userInfo:nil];
    return nil;
}
