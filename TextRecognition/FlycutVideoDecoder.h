#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, FlycutVideoDecodeError) {
    FlycutVideoInvalidInput = 1,
    FlycutVideoLaunchFailed,
    FlycutVideoCancelled,
    FlycutVideoTimedOut,
    FlycutVideoOutputLimit,
    FlycutVideoDecodeFailed,
    FlycutVideoInvalidOutput,
};

extern NSString * _Nonnull const FlycutVideoDecodeErrorDomain;

typedef struct {
    NSUInteger inputBytes, outputBytes, pixels, frames;
    int64_t scanMicroseconds;
    double monotonicDeadline; // CLOCK_MONOTONIC seconds, absolute
} FlycutVideoLimits;

typedef struct {
    int descriptor;
    __unsafe_unretained NSString * _Nonnull executable;
    FlycutVideoLimits limits;
    BOOL (^ __unsafe_unretained _Nullable cancelled)(void);
} FlycutVideoDecodeRequest;

@interface FlycutVideoFrame : NSObject
@property(nonatomic, readonly) int64_t timestampMicroseconds;
@property(nonatomic, readonly, copy, nonnull) NSData *PNG;
@end

// Synchronous; call off the main thread. Borrow an immutable regular file opened O_RDONLY.
// The caller owns the descriptor and must not use its shared offset until return.
// The executable must be a caller-vetted absolute path, never derived from media.
// Success returns ordered frames with normalized observed PTS; failure returns nil,
// a generic typed error, and no partial frames. No decoder scratch files are used.
NSArray<FlycutVideoFrame *> * _Nullable FlycutDecodeVideo(FlycutVideoDecodeRequest request,
                                                         NSError * _Nullable * _Nullable error);
