#import "FlycutVideoDecoder.h"
#import "FlycutVisionRunner.h"

typedef NS_ENUM(NSInteger, FlycutVideoOCRResult) {
    FlycutVideoOCRSuccess, FlycutVideoOCRNoText, FlycutVideoOCRCancelled,
    FlycutVideoOCRTimedOut, FlycutVideoOCRDecodeFailed, FlycutVideoOCRVisionFailed,
    FlycutVideoOCRRejected, FlycutVideoOCRClassificationFailed, FlycutVideoOCRTextLimit,
};

typedef NS_ENUM(NSInteger, FlycutVideoOCRClassification) {
    FlycutVideoOCRSafe, FlycutVideoOCRSensitive, FlycutVideoOCRUnclassified,
};

typedef FlycutVideoOCRClassification (^FlycutVideoOCRClassifier)(NSString *rawText);
typedef void (^FlycutVideoOCRCompletion)(FlycutVideoOCRResult result, NSString *text, NSError *decoderError);

typedef struct {
    FlycutVideoDecodeRequest decoder;
    __unsafe_unretained NSString *visionHelperPath;
    __unsafe_unretained NSString *level;
    __unsafe_unretained NSString *languages;
} FlycutVideoOCRRequest;

@interface FlycutVideoOCRJob : NSObject
// Start and cancel on the main thread. The job duplicates the fd before returning;
// the caller may close its original but must not change the shared file offset.
// Use cancel on the job, not request.decoder.cancelled. The same absolute deadline
// covers decoding and every Vision frame. Classifier runs synchronously on main for
// each raw frame and nonblank raw line; it must be quick and must not retain text.
// One main-queue completion follows cleanup. Text exists only on success;
// decoderError is present only for decoder/input failures.
+ (instancetype)startWithRequest:(FlycutVideoOCRRequest)request
                       classifier:(FlycutVideoOCRClassifier)classifier
                       completion:(FlycutVideoOCRCompletion)completion;
- (void)cancel;
@end
