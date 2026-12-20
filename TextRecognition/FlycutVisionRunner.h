#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, FlycutVisionResult) {
    FlycutVisionResultSuccess,
    FlycutVisionResultNoText,
    FlycutVisionResultTimedOut,
    FlycutVisionResultCancelled,
    FlycutVisionResultFailed,
};

typedef void (^FlycutVisionCompletion)(FlycutVisionResult result, NSString *text);

@interface FlycutVisionJob : NSObject {
@private
    BOOL _cancelled;
}

// Returns an autoreleased job under MRC. Completion runs once on the main queue,
// after the child is reaped. Text is nil except on success. The timeout is in
// seconds and includes time waiting to start. Languages is an ordered CSV list.
+ (instancetype)startWithHelperPath:(NSString *)helperPath
                         imageData:(NSData *)imageData
                             level:(NSString *)level
                         languages:(NSString *)languages
                           timeout:(NSTimeInterval)timeout
                        completion:(FlycutVisionCompletion)completion;

// Returns immediately. The worker checks for cancellation at least every 25 ms
// while polling, subject to OS scheduling. A result already chosen is unchanged.
- (void)cancel;

@end
