#import "FlycutVideoDecoder.h"
#import <ImageIO/ImageIO.h>
#include <fcntl.h>
#include <unistd.h>

static void Require(BOOL ok, const char *name, NSError *error)
{
    if (ok) return;
    fprintf(stderr, "%s (error %ld)\n", name, (long)error.code);
    exit(1);
}

static void ExpectError(FlycutVideoDecodeRequest request, FlycutVideoDecodeError code, const char *name)
{
    NSError *error = nil;
    NSArray *frames = FlycutDecodeVideo(request, &error);
    Require(!frames && [error.domain isEqual:FlycutVideoDecodeErrorDomain] && error.code == code, name, error);
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc != 6) return 2;
        NSString *decoder = [NSString stringWithUTF8String:argv[1]];
        double now = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
        FlycutVideoDecodeRequest request = {-1, decoder, {1 << 20, 1 << 20, 128 * 128, 8, 8000000, now + 30}, nil};
        for (int i = 2; i <= 3; i++) {
            request.descriptor = open(argv[i], O_RDONLY | O_CLOEXEC);
            Require(request.descriptor >= 0 && unlink(argv[i]) == 0, "anonymous synthetic movie", nil);
            NSError *error = nil;
            NSArray<FlycutVideoFrame *> *frames = FlycutDecodeVideo(request, &error);
            Require(frames.count == 2 && frames[0].timestampMicroseconds == 0 && frames[1].timestampMicroseconds == 3400000,
                    "tail-index movie yields two independently timed scene frames", error);
            int index = 0;
            for (FlycutVideoFrame *frame in frames) {
                CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)frame.PNG, NULL);
                CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
                uint8_t pixel = 0;
                CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
                CGContextRef context = CGBitmapContextCreate(&pixel, 1, 1, 8, 1, gray, 0);
                Require(image && context, "PNG payload decodes", nil);
                CGContextDrawImage(context, CGRectMake(0, 0, 1, 1), image);
                Require(index++ ? pixel > 240 : pixel < 15, "PNG payload belongs to timestamp", nil);
                CGContextRelease(context);
                CGColorSpaceRelease(gray);
                CGImageRelease(image);
                CFRelease(source);
            }
            FlycutVideoDecodeRequest limited = request;
            limited.limits.outputBytes = 32;
            ExpectError(limited, FlycutVideoOutputLimit, "output cap returns no partial frames");
            limited = request;
            limited.limits.frames = 1;
            error = nil;
            frames = FlycutDecodeVideo(limited, &error);
            Require(frames.count == 1 && frames.firstObject.timestampMicroseconds == 0, "frame cap preserves first frame", error);
            limited = request;
            limited.limits.pixels = 1;
            ExpectError(limited, FlycutVideoDecodeFailed, "pixel cap rejects decoding");
            limited = request;
            limited.limits.monotonicDeadline = now;
            ExpectError(limited, FlycutVideoTimedOut, "expired deadline");
            limited = request;
            __block unsigned checks = 0;
            BOOL (^cancel)(void) = ^BOOL { return ++checks >= 2; };
            limited.cancelled = cancel;
            ExpectError(limited, FlycutVideoCancelled, "cancellation after decoder launch");
            close(request.descriptor);
        }
        request.descriptor = open(argv[4], O_RDONLY | O_CLOEXEC);
        Require(request.descriptor >= 0, "open malformed synthetic movie", nil);
        ExpectError(request, FlycutVideoDecodeFailed, "malformed movie");
        close(request.descriptor);
        request.descriptor = open(argv[5], O_RDONLY | O_CLOEXEC);
        Require(request.descriptor >= 0, "open synthetic movie with external track", nil);
        ExpectError(request, FlycutVideoDecodeFailed, "external track cannot produce frames through private decoder");
        close(request.descriptor);
        int descriptors[2];
        Require(pipe(descriptors) == 0, "create synthetic pipe", nil);
        request.descriptor = descriptors[0];
        ExpectError(request, FlycutVideoInvalidInput, "non-seekable source rejected before launch");
        close(descriptors[0]);
        close(descriptors[1]);
    }
    return 0;
}
