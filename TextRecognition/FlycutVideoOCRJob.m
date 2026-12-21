#import "FlycutVideoOCRJob.h"
#include <fcntl.h>
#include <math.h>
#include <unistd.h>

static const NSUInteger TextBytes = 1024 * 1024;
static const NSUInteger TextLines = 4096;

@interface FlycutVideoOCRLine : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic) int64_t first;
@property(nonatomic) int64_t last;
@end

@implementation FlycutVideoOCRLine
@end

static NSString *Stamp(int64_t micros)
{
    long long seconds = micros / 1000000, fraction = micros % 1000000;
    if (!fraction) return [NSString stringWithFormat:@"%llds", seconds];
    NSString *digits = [NSString stringWithFormat:@"%06lld", fraction];
    NSUInteger length = digits.length;
    while ([digits characterAtIndex:length - 1] == '0') length--;
    return [NSString stringWithFormat:@"%lld.%@s", seconds, [digits substringToIndex:length]];
}

@interface FlycutVideoOCRJob ()
@property(atomic) BOOL cancelled;
@end

@implementation FlycutVideoOCRJob {
    double _deadline;
    NSString *_helper, *_level, *_languages;
    FlycutVideoOCRClassifier _classifier;
    FlycutVideoOCRCompletion _completion;
    NSArray<FlycutVideoFrame *> *_frames;
    FlycutVisionJob *_vision;
    NSMutableArray<FlycutVideoOCRLine *> *_lines;
    NSDictionary<NSString *, NSArray<FlycutVideoOCRLine *> *> *_previous;
    NSUInteger _offset, _remainingBytes, _remainingLines;
}

+ (instancetype)startWithRequest:(FlycutVideoOCRRequest)request
                       classifier:(FlycutVideoOCRClassifier)classifier
                       completion:(FlycutVideoOCRCompletion)completion
{
    NSParameterAssert(NSThread.isMainThread && completion);
    FlycutVideoOCRJob *job = [self new];
    job->_deadline = request.decoder.limits.monotonicDeadline;
    job->_helper = [request.visionHelperPath copy];
    job->_level = [request.level copy];
    job->_languages = [request.languages copy];
    job->_classifier = [classifier copy];
    job->_completion = [completion copy];
    job->_lines = [NSMutableArray array];
    job->_remainingBytes = TextBytes;
    job->_remainingLines = TextLines;
    int fd = fcntl(request.decoder.descriptor, F_DUPFD_CLOEXEC, 3);
    NSString *ffmpeg = [request.decoder.executable copy];
    FlycutVideoLimits limits = request.decoder.limits;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSError *error = nil;
            BOOL (^cancelled)(void) = ^BOOL { return job.cancelled; };
            NSArray *frames = FlycutDecodeVideo((FlycutVideoDecodeRequest){fd, ffmpeg, limits, cancelled}, &error);
            if (fd >= 0) close(fd);
            dispatch_async(dispatch_get_main_queue(), ^{ [job didDecode:frames error:error]; });
        }
    });
    return job;
}

- (void)cancel
{
    NSAssert(NSThread.isMainThread, @"Cancel video OCR on main");
    self.cancelled = YES;
    [_vision cancel];
}

- (double)remainingTime
{
    return _deadline - clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
}

- (void)finish:(FlycutVideoOCRResult)result text:(NSString *)text error:(NSError *)error
{
    if (self.cancelled) result = FlycutVideoOCRCancelled;
    else if (isfinite(_deadline) && [self remainingTime] <= 0) result = FlycutVideoOCRTimedOut;
    FlycutVideoOCRCompletion completion = _completion;
    _completion = nil;
    _classifier = nil;
    _frames = nil;
    _previous = nil;
    _lines = nil;
    _vision = nil;
    completion(result, result == FlycutVideoOCRSuccess ? text : nil, result == FlycutVideoOCRDecodeFailed ? error : nil);
}

- (void)didDecode:(NSArray<FlycutVideoFrame *> *)frames error:(NSError *)error
{
    if (!frames) {
        [self finish:FlycutVideoOCRDecodeFailed text:nil error:error];
        return;
    }
    _frames = frames;
    [self nextFrame];
}

- (BOOL)classify:(NSString *)raw
{
    if (self.cancelled || [self remainingTime] <= 0) {
        [self finish:FlycutVideoOCRCancelled text:nil error:nil];
        return NO;
    }
    switch (_classifier ? _classifier(raw) : FlycutVideoOCRUnclassified) {
        case FlycutVideoOCRSafe: return YES;
        case FlycutVideoOCRSensitive: [self finish:FlycutVideoOCRRejected text:nil error:nil]; return NO;
        case FlycutVideoOCRUnclassified: break;
    }
    [self finish:FlycutVideoOCRClassificationFailed text:nil error:nil];
    return NO;
}

- (BOOL)mergeRaw:(NSString *)raw at:(int64_t)timestamp
{
    NSUInteger bytes = [raw lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (bytes <= _remainingBytes) {
        _remainingBytes -= bytes;
        if (![self classify:raw]) return NO;
        NSMutableDictionary<NSString *, NSMutableArray<FlycutVideoOCRLine *> *> *current = [NSMutableDictionary dictionary];
        for (NSString *rawLine in [raw componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!line.length) continue;
            if (!_remainingLines) {
                [self finish:FlycutVideoOCRTextLimit text:nil error:nil];
                return NO;
            }
            if (![rawLine isEqualToString:raw] && ![self classify:rawLine]) return NO;
            _remainingLines--;
            NSMutableArray *seen = current[line];
            if (!seen) current[line] = seen = [NSMutableArray array];
            NSArray<FlycutVideoOCRLine *> *prior = _previous[line];
            FlycutVideoOCRLine *observation;
            if (seen.count < prior.count) observation = prior[seen.count];
            else {
                observation = [FlycutVideoOCRLine new];
                observation.text = line;
                observation.first = timestamp;
                [_lines addObject:observation];
            }
            observation.last = timestamp;
            [seen addObject:observation];
        }
        _previous = current;
        return YES;
    }
    [self finish:FlycutVideoOCRTextLimit text:nil error:nil];
    return NO;
}

- (void)publish
{
    NSMutableString *text = [NSMutableString string];
    NSUInteger remaining = TextBytes;
    for (FlycutVideoOCRLine *line in _lines) {
        NSString *stamp = Stamp(line.first);
        if (line.first != line.last) stamp = [stamp stringByAppendingFormat:@"-%@", Stamp(line.last)];
        NSString *entry = [NSString stringWithFormat:@"%@[%@] %@", text.length ? @"\n" : @"", stamp, line.text];
        NSUInteger bytes = [entry lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (bytes > remaining) {
            [self finish:FlycutVideoOCRTextLimit text:nil error:nil];
            return;
        }
        remaining -= bytes;
        [text appendString:entry];
    }
    [self finish:text.length ? FlycutVideoOCRSuccess : FlycutVideoOCRNoText text:[text copy] error:nil];
}

- (void)nextFrame
{
    double remaining = [self remainingTime];
    if (self.cancelled || remaining <= 0) {
        [self finish:FlycutVideoOCRTimedOut text:nil error:nil];
        return;
    }
    if (_offset == _frames.count) { [self publish]; return; }
    FlycutVideoFrame *frame = _frames[_offset++];
    _vision = [FlycutVisionJob startWithHelperPath:_helper imageData:frame.PNG level:_level languages:_languages
        timeout:remaining completion:^(FlycutVisionResult result, NSString *text) {
            self->_vision = nil;
            switch (result) {
                case FlycutVisionResultSuccess: if ([self mergeRaw:text at:frame.timestampMicroseconds]) [self nextFrame]; break;
                case FlycutVisionResultNoText: if ([self mergeRaw:@"" at:frame.timestampMicroseconds]) [self nextFrame]; break;
                case FlycutVisionResultCancelled: [self finish:FlycutVideoOCRCancelled text:nil error:nil]; break;
                case FlycutVisionResultTimedOut: [self finish:FlycutVideoOCRTimedOut text:nil error:nil]; break;
                case FlycutVisionResultFailed: [self finish:FlycutVideoOCRVisionFailed text:nil error:nil]; break;
            }
        }];
}
@end
