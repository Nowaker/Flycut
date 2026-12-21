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

@interface FlycutOCRHistoryQA : AppController
@property (nonatomic, copy) NSString *historyPath;
@property (nonatomic, retain) FlycutClipping *initialClip;
@end

@implementation FlycutOCRHistoryQA
-(void)updateMenu
{
	NSArray *rows = QAReadHistory(self.historyPath);
	QARequire(rows.count == 1, "capture did not insert exactly one scratch row");
	self.initialClip = rows.firstObject;
}
@end

@implementation AppController (OCRHistoryQA)
-(void)exerciseOCRHistoryIn:(NSString *)directory image:(NSData *)image
{
	FlycutOCRHistoryQA *fixture = (FlycutOCRHistoryQA *)self;
	NSString *caption = @"Synthetic caption";
	fixture.historyPath = [directory stringByAppendingPathComponent:@"History.sqlite"];
	[self initializeRecognition];
	flycutOperator = [[FlycutOperator alloc] init];
	[flycutOperator initializeStores];
	[flycutOperator bindLocalHistoryAtPath:fixture.historyPath];
	[flycutOperator attachHistoryDB];
	QARequire(QAReadHistory(fixture.historyPath).count == 0, "scratch history was not empty");
	QARequire([self recognizesImageText], "bundled Vision helper unavailable");

	jcPasteboard = [NSPasteboard pasteboardWithUniqueName];
	NSPasteboardItem *item = [[[NSPasteboardItem alloc] init] autorelease];
	[item setString:caption forType:NSPasteboardTypeString];
	[item setData:image forType:NSPasteboardTypePNG];
	QARequire([jcPasteboard writeObjects:@[item]], "could not write named pasteboard");
	NSInteger changeCount = [jcPasteboard changeCount];
	pbCount = [[NSNumber alloc] initWithInteger:changeCount];
	FlycutPasteboardCapture *source = [FlycutPasteboardCapture captureFromPasteboardNamed:[jcPasteboard name] sizeLimit:64ULL << 20];
	QARequire(source.rewritableWithoutLoss && [source.text isEqualToString:caption] && [source.recognizableImageData isEqualToData:image],
		"source must have the original caption and a rewritable PNG");

	[self capturePasteboardNamed:[jcPasteboard name] fromApplication:nil indicatingTransfer:NO];
	NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + TextRecognitionTimeout + 5;
	while ((!fixture.initialClip || [self imagesBeingRecognized]) && NSProcessInfo.processInfo.systemUptime < deadline)
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
	FlycutClipping *initial = fixture.initialClip;
	QARequire([initial.contents isEqualToString:caption] && !initial.hasRecognizedText, "initial persisted caption missing");
	NSArray *rows = QAReadHistory(fixture.historyPath);
	FlycutClipping *result = rows.firstObject;
	QARequire(rows.count == 1 && [result.clipId isEqualToString:initial.clipId] && result.rank == initial.rank,
		"OCR did not update the original history row in place");
	QARequire(result.hasRecognizedText && [result.contents isEqualToString:@"Synthetic caption\n\nImage transcription:\nClipboard test"],
		"fresh history connection did not find the exact transcription");
	QARequire([result.items isEqual:initial.items] && result.items.count == 1, "persisted representation references changed");
	NSMutableDictionary *stored = [NSMutableDictionary dictionary];
	for (NSDictionary *representation in result.items.firstObject) {
		NSData *data = [[flycutOperator blobStore] dataAtAddress:representation[@"b"]];
		QARequire(data != nil, "persisted representation blob missing");
		stored[representation[@"t"]] = data;
	}
	QARequire([stored[NSPasteboardTypeString] isEqualToData:[caption dataUsingEncoding:NSUTF8StringEncoding]]
		&& [stored[NSPasteboardTypePNG] isEqualToData:image], "persisted caption or original PNG bytes changed");
	QARequire([jcPasteboard changeCount] == changeCount && [[jcPasteboard stringForType:NSPasteboardTypeString] isEqualToString:caption]
		&& [[jcPasteboard dataForType:NSPasteboardTypePNG] isEqualToData:image], "OCR rewrote the source pasteboard by default");
	[jcPasteboard releaseGlobally];
}
@end

int FlycutRunOCRHistoryQA(int argc, char *argv[])
{
	@autoreleasepool {
		QARequire(argc == 2, "expected only the private scratch directory");
		NSString *directory = [NSString stringWithUTF8String:argv[1]];
		struct stat info;
		QARequire(directory.isAbsolutePath && lstat(directory.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode)
			&& info.st_uid == getuid() && (info.st_mode & 0777) == 0700, "scratch must be an owned private directory");
		NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:NULL];
		QARequire(entries && entries.count == 0, "scratch must be empty");
		NSString *identity = [[NSBundle mainBundle] bundleIdentifier];
		QARequire([identity hasPrefix:@"net.flycut.ocr-history-qa."], "refusing non-fixture defaults identity");
		[[NSUserDefaults standardUserDefaults] setVolatileDomain:@{@"animateIconWhileRecognizing": @NO, @"textRecognitionLanguages": @"en-US"}
													 forName:NSArgumentDomain];
		NSData *image = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
		QARequire(image.length != 0, "missing synthetic PNG on stdin");
		FlycutOCRHistoryQA *fixture = [[FlycutOCRHistoryQA alloc] init];
		[fixture exerciseOCRHistoryIn:directory image:image];
		[fixture release];
		puts("PASS: named capture, real Vision OCR, SQLite reload, original media and no source rewrite");
		return 0;
	}
}
