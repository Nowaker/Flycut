#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>

#include <stdio.h>
#include <string.h>

static int Fail(const char *reason)
{
    fputs(reason, stderr);
    return 1;
}

static NSArray<NSString *> *SupportedLanguages(VNRecognizeTextRequest *request)
{
    if (@available(macOS 12.0, *)) {
        return [request supportedRecognitionLanguagesAndReturnError:nil];
    }
    return [VNRecognizeTextRequest supportedRecognitionLanguagesForTextRecognitionLevel:request.recognitionLevel
                                                                              revision:request.revision
                                                                                 error:nil];
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        NSArray<NSString *> *requestedLanguages = @[@"pl-PL", @"en-US"];
        for (int index = 1; index < argc; index += 2) {
            if (index + 1 == argc) return Fail("invalid arguments\n");
            const char *value = argv[index + 1];
            if (strcmp(argv[index], "--level") == 0) {
                if (strcmp(value, "accurate") == 0) request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
                else if (strcmp(value, "fast") == 0) request.recognitionLevel = VNRequestTextRecognitionLevelFast;
                else return Fail("invalid arguments\n");
            } else if (strcmp(argv[index], "--languages") == 0) {
                requestedLanguages = [[NSString stringWithUTF8String:value] componentsSeparatedByString:@","];
                if (!requestedLanguages || [requestedLanguages containsObject:@""]) return Fail("invalid arguments\n");
            } else {
                return Fail("invalid arguments\n");
            }
        }
        request.usesLanguageCorrection = request.recognitionLevel == VNRequestTextRecognitionLevelAccurate;
        request.minimumTextHeight = 0;

        NSArray<NSString *> *supportedLanguages = SupportedLanguages(request);
        if (!supportedLanguages) return Fail("language query failed\n");
        NSMutableArray<NSString *> *languages = [NSMutableArray array];
        for (NSString *language in requestedLanguages) {
            if ([supportedLanguages containsObject:language]) [languages addObject:language];
        }
        if (!languages.count) return Fail("no supported languages\n");
        request.recognitionLanguages = languages;

        const NSUInteger maximumInputBytes = 64 * 1024 * 1024;
        unsigned char buffer[65536];
        NSMutableData *data = [NSMutableData data];
        while (data.length < maximumInputBytes) {
            size_t capacity = MIN(sizeof(buffer), maximumInputBytes - data.length);
            size_t count = fread(buffer, 1, capacity, stdin);
            [data appendBytes:buffer length:count];
            if (count < capacity) break;
        }
        if (data.length == maximumInputBytes && fgetc(stdin) != EOF) return Fail("image input too large\n");
        if (ferror(stdin)) return Fail("image input failed\n");

        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (!source) return Fail("invalid image\n");
        CGImageRef image = CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete
            ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
        if (!image) {
            CFRelease(source);
            return Fail("invalid image\n");
        }
        NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        CFRelease(source);
        NSInteger orientation = [properties[(__bridge NSString *)kCGImagePropertyOrientation] integerValue];
        if (orientation < kCGImagePropertyOrientationUp || orientation > kCGImagePropertyOrientationLeft) {
            orientation = kCGImagePropertyOrientationUp;
        }
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image
                                                                           orientation:(CGImagePropertyOrientation)orientation
                                                                               options:@{}];
        CGImageRelease(image);
        if (![handler performRequests:@[request] error:nil]) return Fail("text recognition failed\n");

        NSMutableString *text = [NSMutableString string];
        for (VNRecognizedTextObservation *observation in request.results) {
            NSString *line = [[observation topCandidates:1] firstObject].string;
            if (line.length) [text appendFormat:@"%@\n", line];
        }
        NSData *output = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (!output || fwrite(output.bytes, 1, output.length, stdout) != output.length || fflush(stdout) != 0) {
            return Fail("text output failed\n");
        }
        return 0;
    }
}
