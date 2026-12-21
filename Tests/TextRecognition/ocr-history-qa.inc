#import "FlycutHistoryDB.h"
#include <sys/stat.h>
#include <unistd.h>

@interface FlycutOperator (OCRHistoryQA)
-(void)initializeStores;
-(void)bindLocalHistoryAtPath:(NSString *)path;
-(void)attachHistoryDB;
@end

static void QARequire(BOOL condition, const char *message)
{
	if (!condition) {
		fprintf(stderr, "FAIL: %s\n", message);
		exit(1);
	}
}

static NSArray *QAReadHistory(NSString *path)
{
	FlycutHistoryDB *reader = [[FlycutHistoryDB alloc] initWithPath:path];
	QARequire(reader != nil, "could not open scratch history");
	NSArray *rows = [[reader clippingsInList:FlycutHistoryListClippings withDisplayLength:40] retain];
	[reader release];
	return [rows autorelease];
}

static NSString *const QACaption = @"Synthetic caption";

typedef struct {
	NSString *mediaType;
	NSData *media;
} QAInput;

static NSPasteboardItem *QAItem(QAInput input)
{
	NSPasteboardItem *item = [[[NSPasteboardItem alloc] init] autorelease];
	QARequire([item setString:QACaption forType:NSPasteboardTypeString]
		&& [item setData:input.media forType:input.mediaType], "could not create synthetic copy");
	return item;
}

static void QARejectVideoSources(NSPasteboard *board, FlycutBlobStore *store, QAInput input)
{
	NSString *privacyType = @"org.nspasteboard.ConcealedType";
	NSArray *cases = @[
		@{ @"type": NSPasteboardTypeFileURL, @"data": [@"file:///synthetic-uncopied-video.mov" dataUsingEncoding:NSUTF8StringEncoding] },
		@{ @"type": privacyType, @"data": [NSMutableData dataWithLength:input.media.length + 4096] }
	];
	for (NSDictionary *test in cases) {
		NSString *type = test[@"type"];
		BOOL droppedMarker = [type isEqual:privacyType];
		NSPasteboardItem *item = QAItem(input);
		QARequire([item setData:test[@"data"] forType:type], "could not add disqualifying flavor");
		[board clearContents];
		QARequire([board writeObjects:@[item]], "could not write exclusion case to named pasteboard");
		FlycutPasteboardCapture *source = [FlycutPasteboardCapture captureFromPasteboardNamed:board.name sizeLimit:input.media.length + 1024];
		NSArray *stored = [source clippingItemsStoredIn:store];
		NSArray *retainedTypes = [stored.firstObject valueForKey:@"t"];
		QARequire([source.types containsObject:type] && [retainedTypes containsObject:input.mediaType]
			&& [retainedTypes containsObject:type] != droppedMarker, "exclusion fixture must retain inline bytes and exercise the requested flavor");
		QARequire(![source recognizableVideoInStoredItems:stored], droppedMarker ? "dropped privacy marker allowed video OCR" : "file URL allowed video OCR");
	}
}

@interface FlycutOCRHistoryQA : AppController
@property (nonatomic, copy) NSString *historyPath;
@property (nonatomic, retain) FlycutClipping *initialClip;
@property (nonatomic) BOOL videoFinished;
@end

@implementation FlycutOCRHistoryQA
-(void)updateMenu
{
	NSArray *rows = QAReadHistory(self.historyPath);
	QARequire(rows.count == 1, "capture did not insert exactly one scratch row");
	self.initialClip = rows.firstObject;
}

-(void)reportVideoRecognitionResult:(FlycutVideoOCRResult)result decoderError:(NSError *)error
{
	[super reportVideoRecognitionResult:result decoderError:error];
	if (result != FlycutVideoOCRSuccess)
		fprintf(stderr, "Video OCR result: %ld; decoder error: %ld\n", (long)result, (long)error.code);
	self.videoFinished = YES;
}
@end

@implementation AppController (OCRHistoryQA)
-(void)exerciseOCRHistoryIn:(NSString *)directory input:(QAInput)input
{
	FlycutOCRHistoryQA *fixture = (FlycutOCRHistoryQA *)self;
	BOOL image = [input.mediaType isEqual:NSPasteboardTypePNG];
	fixture.historyPath = [directory stringByAppendingPathComponent:@"History.sqlite"];
	[self initializeRecognition];
	flycutOperator = [[FlycutOperator alloc] init];
	[flycutOperator initializeStores];
	[flycutOperator bindLocalHistoryAtPath:fixture.historyPath];
	[flycutOperator attachHistoryDB];
	QARequire(QAReadHistory(fixture.historyPath).count == 0, "scratch history was not empty");
	QARequire([self recognizesImageText], "bundled Vision helper unavailable");
	if (!image)
		QARequire([self videoDecoderPath] != nil, "app refused the configured decoder path");

	jcPasteboard = [NSPasteboard pasteboardWithUniqueName];
	QARequire([jcPasteboard writeObjects:@[QAItem(input)]], "could not write named pasteboard");
	NSInteger changeCount = [jcPasteboard changeCount];
	pbCount = [[NSNumber alloc] initWithInteger:changeCount];
	FlycutPasteboardCapture *source = [FlycutPasteboardCapture captureFromPasteboardNamed:[jcPasteboard name] sizeLimit:64ULL << 20];
	QARequire(source.rewritableWithoutLoss && [source.text isEqualToString:QACaption], "source must retain the original caption and flavors");
	if (image)
		QARequire([source.recognizableImageData isEqualToData:input.media], "source must have a rewritable PNG");

	[self capturePasteboardNamed:[jcPasteboard name] fromApplication:nil indicatingTransfer:NO];
	NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + TextRecognitionTimeout + 5;
	while ((!fixture.initialClip || [self recognitionCount]) && NSProcessInfo.processInfo.systemUptime < deadline)
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
	QARequire(fixture.initialClip && [self recognitionCount] == 0, "capture and OCR did not settle before the deadline");
	if (!image)
		QARequire(fixture.videoFinished, "eligible movie did not reach video OCR completion");
	FlycutClipping *initial = fixture.initialClip;
	QARequire([initial.contents isEqualToString:QACaption] && !initial.hasRecognizedText, "initial persisted caption missing");
	NSArray *rows = QAReadHistory(fixture.historyPath);
	FlycutClipping *result = rows.firstObject;
	QARequire(rows.count == 1 && [result.clipId isEqualToString:initial.clipId] && result.rank == initial.rank,
		"OCR did not update the original history row in place");
	NSString *expected = image ? @"Synthetic caption\n\nImage transcription:\nClipboard test"
		: @"Synthetic caption\n\nVideo transcription:\n[0s] Clipboard test\n[3s] Second frame";
	QARequire(result.hasRecognizedText && [result.contents isEqualToString:expected],
		"fresh history connection did not find the exact transcription");
	QARequire([result.items isEqual:initial.items] && result.items.count == 1, "persisted representation references changed");
	NSMutableDictionary *stored = [NSMutableDictionary dictionary];
	for (NSDictionary *representation in result.items.firstObject) {
		NSData *data = [[flycutOperator blobStore] dataAtAddress:representation[@"b"]];
		QARequire(data != nil, "persisted representation blob missing");
		stored[representation[@"t"]] = data;
	}
	QARequire([stored[NSPasteboardTypeString] isEqualToData:[QACaption dataUsingEncoding:NSUTF8StringEncoding]]
		&& [stored[input.mediaType] isEqualToData:input.media], "persisted caption or original media bytes changed");
	QARequire([jcPasteboard changeCount] == changeCount && [[jcPasteboard stringForType:NSPasteboardTypeString] isEqualToString:QACaption]
		&& [[jcPasteboard dataForType:input.mediaType] isEqualToData:input.media], "OCR rewrote the source pasteboard");
	if (!image)
		QARejectVideoSources(jcPasteboard, [flycutOperator blobStore], input);
	[jcPasteboard releaseGlobally];
}
@end

int FlycutRunOCRHistoryQA(int argc, char *argv[])
{
	@autoreleasepool {
		QARequire(argc == 2 || argc == 4, "expected private scratch directory [absolute FFmpeg path and movie type]");
		NSString *directory = [NSString stringWithUTF8String:argv[1]];
		struct stat info;
		QARequire(directory.isAbsolutePath && lstat(directory.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode)
			&& info.st_uid == getuid() && (info.st_mode & 0777) == 0700, "scratch must be an owned private directory");
		NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:NULL];
		QARequire(entries && entries.count == 0, "scratch must be empty");
		NSString *identity = [[NSBundle mainBundle] bundleIdentifier];
		QARequire([identity hasPrefix:@"net.flycut.ocr-history-qa."], "refusing non-fixture defaults identity");
		NSMutableDictionary *settings = [@{@"animateIconWhileRecognizing": @NO, @"textRecognitionLanguages": @"en-US"} mutableCopy];
		NSString *type = NSPasteboardTypePNG;
		if (argc == 4) {
			NSString *decoder = [NSString stringWithUTF8String:argv[2]];
			type = [NSString stringWithUTF8String:argv[3]];
			QARequire([decoder hasPrefix:@"/"] && [[NSFileManager defaultManager] isExecutableFileAtPath:decoder], "expected a trusted absolute FFmpeg executable");
			QARequire([@[@"com.apple.quicktime-movie", @"public.mpeg-4"] containsObject:type], "expected MOV or MP4 type");
			settings[@"videoRecognitionDecoderPath"] = decoder;
		}
		[[NSUserDefaults standardUserDefaults] setVolatileDomain:settings forName:NSArgumentDomain];
		[settings release];
		NSData *media = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
		QARequire(media.length != 0, "missing synthetic media on stdin");
		FlycutOCRHistoryQA *fixture = [[FlycutOCRHistoryQA alloc] init];
		[fixture exerciseOCRHistoryIn:directory input:(QAInput){type, media}];
		[fixture release];
		printf("PASS %s: named capture, real OCR, SQLite reload, original media and no source rewrite%s\n", type.UTF8String,
			argc == 4 ? "; file URL and dropped privacy marker rejected" : "");
		return 0;
	}
}
