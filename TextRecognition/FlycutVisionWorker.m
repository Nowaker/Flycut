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

// Vision scales an image down to a fixed size, so it drops words, or whole lines, of a very long one: a one-line
// terminal message 60 times as wide as it is high, a narrow list of a hundred rows. Such an image is also read
// rearranged: cut at blank gaps and stacked into a shape Vision reads well. Vision now and then drops text from
// that too, but not from the same image in another arrangement, so two are tried, and a reading replaces the
// first one only if it is clearly more complete. Images of ordinary shape are read as they are.
static const double kLongWidthRatio = 8, kLongHeightRatio = 4;
static const double kPieceWidthRatios[] = { 20, 10 };       // widest piece of a line, in line heights
static const double kPieceHeightRatios[] = { 1.5, 0.8 };    // tallest part of a narrow image, in widths
static const double kLongestFirstArrangement = 15;          // seconds
static const double kWordGap = 0.22;             // narrowest gap between two words, in line heights
static const int kBlankTolerance = 24;          // brightness differences that still count as blank, of 255

typedef struct { size_t x, y, width, height; } Area;

static NSValue *AreaValue(Area area)
{
    return [NSValue valueWithBytes:&area objCType:@encode(Area)];
}

static Area AreaOf(NSValue *value)
{
    Area area;
    [value getValue:&area];
    return area;
}

// Runs of positions along one side at which everything across it is blank, as ranges of the given range.
static NSArray<NSValue *> *BlankRuns(const unsigned char *gray, size_t stride, Area area, BOOL alongWidth)
{
    NSMutableArray<NSValue *> *runs = [NSMutableArray array];
    size_t length = alongWidth ? area.width : area.height, across = alongWidth ? area.height : area.width;
    size_t start = 0;
    BOOL inRun = NO;
    for (size_t position = 0; position <= length; position++) {
        BOOL blank = position < length;
        unsigned char low = 255, high = 0;
        for (size_t other = 0; blank && other < across; other++) {
            unsigned char value = alongWidth ? gray[(area.y + other) * stride + area.x + position]
                                             : gray[(area.y + position) * stride + area.x + other];
            low = MIN(low, value);
            high = MAX(high, value);
            blank = high - low <= kBlankTolerance;
        }
        if (blank && !inRun) start = position;
        if (!blank && inRun) [runs addObject:[NSValue valueWithRange:NSMakeRange(start, position - start)]];
        inRun = blank;
    }
    return runs;
}

// The rows of content between blank bands. What is much lower than the row next to it and close to it, such as the
// accents of a line without tall letters, belongs to that row.
static NSArray<NSValue *> *ContentRows(const unsigned char *gray, size_t stride, Area area)
{
    NSMutableArray<NSValue *> *rows = [NSMutableArray array];
    size_t top = 0;
    NSMutableArray<NSValue *> *bands = [BlankRuns(gray, stride, area, NO) mutableCopy];
    [bands addObject:[NSValue valueWithRange:NSMakeRange(area.height, 0)]];
    for (NSValue *band in bands) {
        NSRange range = band.rangeValue;
        if (range.location > top) {
            Area row = { area.x, area.y + top, area.width, range.location - top };
            Area previous = rows.count ? AreaOf(rows.lastObject) : row;
            size_t gap = row.y - (previous.y + previous.height);
            if (rows.count && gap * 4 < MAX(previous.height, row.height)
                && MIN(previous.height, row.height) * 5 < MAX(previous.height, row.height) * 2) {
                previous.height = row.y + row.height - previous.y;
                [rows replaceObjectAtIndex:rows.count - 1 withObject:AreaValue(previous)];
            } else {
                [rows addObject:AreaValue(row)];
            }
        }
        top = NSMaxRange(range);
    }
    return rows;
}

// Cuts an area into pieces of about longest, between words or lines: at the widest gap within reach if it is that
// wide, else at the next one that is, else, inside a very long word, at the widest gap there is.
static NSArray<NSValue *> *Pieces(const unsigned char *gray, size_t stride, Area area, BOOL alongWidth, double longest)
{
    NSMutableArray<NSValue *> *pieces = [NSMutableArray array];
    NSArray<NSValue *> *runs = BlankRuns(gray, stride, area, alongWidth);
    size_t length = alongWidth ? area.width : area.height, start = 0;
    size_t narrowest = MAX(2, MIN(6, area.height / 5)), betweenWords = MAX(narrowest, MIN(10, area.height * kWordGap));
    while (length - start > longest) {
        NSRange best = NSMakeRange(0, 0);
        for (NSValue *run in runs) {
            NSRange gap = run.rangeValue;
            size_t middle = gap.location + gap.length / 2;
            if (gap.length < narrowest || middle < start + longest / 2 || NSMaxRange(gap) >= length) continue;
            if (middle > start + longest) {
                if (best.length >= betweenWords || middle > start + 2 * longest) break;
                if (gap.length < betweenWords) continue;
                best = gap;
                break;
            }
            if (gap.length >= best.length) best = gap;
        }
        if (!best.length) break;
        size_t cut = best.location + best.length / 2;
        Area piece = area;
        if (alongWidth) { piece.x += start; piece.width = cut - start; } else { piece.y += start; piece.height = cut - start; }
        [pieces addObject:AreaValue(piece)];
        start = cut;
    }
    Area rest = area;
    if (alongWidth) { rest.x += start; rest.width = length - start; } else { rest.y += start; rest.height = length - start; }
    [pieces addObject:AreaValue(rest)];
    return pieces;
}

// The areas below each other on the image's own background, with room around them; where each went is in placed.
static CGImageRef CreateStack(CGImageRef image, NSArray<NSValue *> *areas, const unsigned char *pixel, NSMutableArray<NSValue *> *placed)
{
    size_t width = 0, height = 0, room = 0;
    for (NSValue *value in areas) {
        Area area = AreaOf(value);
        width = MAX(width, area.width);
        room = MAX(room, MIN(area.height, 60));
    }
    for (NSValue *value in areas) height += AreaOf(value).height + room;
    width += 2 * room;
    height += room;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(space);
    if (!context) return NULL;
    CGContextSetRGBFillColor(context, pixel[0] / 255.0, pixel[1] / 255.0, pixel[2] / 255.0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    size_t y = room;
    for (NSValue *value in areas) {
        Area area = AreaOf(value);
        CGImageRef part = CGImageCreateWithImageInRect(image, CGRectMake(area.x, area.y, area.width, area.height));
        if (part) {
            CGContextDrawImage(context, CGRectMake(room, height - y - area.height, area.width, area.height), part);
            CGImageRelease(part);
        }
        Area place = { room, y, area.width, area.height };
        [placed addObject:AreaValue(place)];
        y += area.height + room;
    }
    CGImageRef stack = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return stack;
}

static NSArray<VNRecognizedTextObservation *> *Read(CGImageRef image, CGImagePropertyOrientation orientation, VNRecognizeTextRequest *request)
{
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image orientation:orientation options:@{}];
    return [handler performRequests:@[request] error:nil] ? request.results ?: @[] : nil;
}

static NSString *TextOf(NSArray<VNRecognizedTextObservation *> *observations)
{
    NSMutableString *text = [NSMutableString string];
    for (VNRecognizedTextObservation *observation in observations) {
        NSString *line = [[observation topCandidates:1] firstObject].string;
        if (line.length) [text appendFormat:@"%@\n", line];
    }
    return text;
}

// A line cut into pieces comes back as one line: what was read is put where it was in the row, line by line.
static NSString *TextOfRow(NSArray<NSDictionary *> *found)
{
    NSMutableArray<NSMutableArray<NSDictionary *> *> *lines = [NSMutableArray array];
    for (NSDictionary *part in [found sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"middle" ascending:YES]]]) {
        NSDictionary *last = lines.lastObject.lastObject;
        if (last && [part[@"middle"] doubleValue] - [last[@"middle"] doubleValue] < [part[@"height"] doubleValue] / 2) [lines.lastObject addObject:part];
        else [lines addObject:[NSMutableArray arrayWithObject:part]];
    }
    NSMutableString *text = [NSMutableString string];
    for (NSMutableArray<NSDictionary *> *line in lines) {
        [line sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"left" ascending:YES]]];
        for (NSDictionary *part in line) {
            BOOL cutInsideWord = [part[@"gap"] doubleValue] < [part[@"height"] doubleValue] * kWordGap;
            if (part != line.firstObject && !cutInsideWord) [text appendString:@" "];
            [text appendString:part[@"text"]];
        }
        [text appendString:@"\n"];
    }
    return text;
}

static NSString *TextOfRearranged(CGImageRef image, int arrangement, VNRecognizeTextRequest *request)
{
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceGray();
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(space);
    if (!context) return nil;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    const unsigned char *gray = CGBitmapContextGetData(context);
    size_t stride = CGBitmapContextGetBytesPerRow(context);
    Area whole = { 0, 0, width, height };

    // The background: the colour of the first corner.
    unsigned char pixel[4] = { 255, 255, 255, 255 };
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef corner = CGBitmapContextCreate(pixel, 1, 1, 8, 4, colors, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(colors);
    if (corner) {
        CGContextDrawImage(corner, CGRectMake(0, 1 - (double)height, width, height), image);
        CGContextRelease(corner);
    }

    NSMutableString *text = [NSMutableString string];
    if (width > height) {
        NSMutableArray<NSValue *> *pieces = [NSMutableArray array], *placed = [NSMutableArray array];
        NSMutableArray<NSNumber *> *rowOfPiece = [NSMutableArray array];
        NSArray<NSValue *> *rows = ContentRows(gray, stride, whole);
        for (NSUInteger row = 0; row < rows.count; row++) {
            Area area = AreaOf(rows[row]);
            for (NSValue *piece in Pieces(gray, stride, area, YES, area.height * kPieceWidthRatios[arrangement])) {
                [pieces addObject:piece];
                [rowOfPiece addObject:@(row)];
            }
        }
        CGImageRef stack = pieces.count ? CreateStack(image, pieces, pixel, placed) : NULL;
        if (stack) {
            NSMutableDictionary<NSNumber *, NSMutableArray *> *found = [NSMutableDictionary dictionary];
            double stackHeight = CGImageGetHeight(stack), stackWidth = CGImageGetWidth(stack);
            for (VNRecognizedTextObservation *observation in Read(stack, kCGImagePropertyOrientationUp, request)) {
                NSString *string = [[observation topCandidates:1] firstObject].string;
                CGRect box = observation.boundingBox;
                double middle = (1 - CGRectGetMidY(box)) * stackHeight;
                NSUInteger nearest = 0;
                double distance = INFINITY;
                for (NSUInteger index = 0; index < placed.count; index++) {
                    Area place = AreaOf(placed[index]);
                    double away = fabs(middle - (place.y + place.height / 2.0)) - place.height / 2.0;
                    if (away < distance) { distance = away; nearest = index; }
                }
                if (!string.length) continue;
                Area place = AreaOf(placed[nearest]), piece = AreaOf(pieces[nearest]);
                NSNumber *row = rowOfPiece[nearest];
                if (!found[row]) found[row] = [NSMutableArray array];
                // How wide the gap was at which this piece begins; anything further in is a gap of its own.
                double left = box.origin.x * stackWidth - place.x, gap = INFINITY;
                if (left < box.size.height * stackHeight) {
                    gap = 0;
                    for (NSValue *run in BlankRuns(gray, stride, AreaOf(rows[row.unsignedIntegerValue]), YES))
                        if (NSLocationInRange(piece.x, run.rangeValue)) gap = run.rangeValue.length;
                }
                [found[row] addObject:@{@"text": string, @"gap": @(gap), @"middle": @(middle - place.y), @"height": @(box.size.height * stackHeight),
                                        @"left": @(piece.x + left)}];
            }
            CGImageRelease(stack);
            for (NSUInteger row = 0; row < rows.count; row++) if (found[@(row)]) [text appendString:TextOfRow(found[@(row)])];
        }
    } else {
        for (NSValue *piece in Pieces(gray, stride, whole, NO, width * kPieceHeightRatios[arrangement])) {
            CGImageRef part = CreateStack(image, @[piece], pixel, [NSMutableArray array]);
            if (!part) continue;
            [text appendString:TextOf(Read(part, kCGImagePropertyOrientationUp, request) ?: @[])];
            CGImageRelease(part);
        }
    }
    CGContextRelease(context);
    return text;
}

static NSUInteger LettersAndDigits(NSString *text)
{
    NSCharacterSet *counted = [NSCharacterSet alphanumericCharacterSet];
    NSUInteger count = 0;
    for (NSUInteger index = 0; index < text.length; index++) count += [counted characterIsMember:[text characterAtIndex:index]];
    return count;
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
        NSArray<VNRecognizedTextObservation *> *observations = Read(image, (CGImagePropertyOrientation)orientation, request);
        if (!observations) {
            CGImageRelease(image);
            return Fail("text recognition failed\n");
        }
        NSString *text = TextOf(observations);
        double width = CGImageGetWidth(image), height = CGImageGetHeight(image);
        if (orientation == kCGImagePropertyOrientationUp && (width >= height * kLongWidthRatio || height >= width * kLongHeightRatio)) {
            NSDate *start = [NSDate date];
            // A page of tens of thousands of pixels takes long in parts; running out of time would lose all of it.
            for (int arrangement = 0; arrangement < 2 && -start.timeIntervalSinceNow < kLongestFirstArrangement; arrangement++) {
                NSString *rearranged = TextOfRearranged(image, arrangement, request);
                // A letter or two more is a different misreading, not a more complete one.
                NSUInteger read = LettersAndDigits(text);
                if (LettersAndDigits(rearranged) >= read + MAX(3, read / 100)) text = rearranged;
            }
        }
        CGImageRelease(image);
        NSData *output = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (!output || fwrite(output.bytes, 1, output.length, stdout) != output.length || fflush(stdout) != 0) {
            return Fail("text output failed\n");
        }
        return 0;
    }
}
