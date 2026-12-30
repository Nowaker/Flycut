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
	BOOL relayed;	// offered as Universal Clipboard delivers another device's copy
	BOOL captioned;	// copied together with text of its own
	BOOL blank;		// an image without text
	BOOL browser;	// a browser's Copy Image: the image and an HTML tag for it
} QAInput;

static NSPasteboardItem *QAItem(QAInput input)
{
	NSPasteboardItem *item = [[[NSPasteboardItem alloc] init] autorelease];
	QARequire((!input.browser || [item setString:@"<meta charset='utf-8'><img src=\"https://example.invalid/picture.png\"/>" forType:NSPasteboardTypeHTML])
		&& (!input.captioned || [item setString:QACaption forType:NSPasteboardTypeString])
		&& [item setData:input.media forType:input.mediaType]
		&& (!input.relayed || [item setData:[NSData data] forType:@"com.apple.is-remote-clipboard"]), "could not create synthetic copy");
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
-(void)openScratchHistoryIn:(NSString *)directory
{
	FlycutOCRHistoryQA *fixture = (FlycutOCRHistoryQA *)self;
	fixture.historyPath = [directory stringByAppendingPathComponent:@"History.sqlite"];
	[self initializeRecognition];
	flycutOperator = [[FlycutOperator alloc] init];
	[flycutOperator initializeStores];
	[flycutOperator bindLocalHistoryAtPath:fixture.historyPath];
	[flycutOperator attachHistoryDB];
	QARequire(QAReadHistory(fixture.historyPath).count == 0, "scratch history was not empty");
	QARequire([self recognizesImageText], "bundled Vision helper unavailable");
}

-(BOOL)waitFor:(BOOL (^)(void))done
{
	NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + TextRecognitionTimeout + 5;
	while (!done() && NSProcessInfo.processInfo.systemUptime < deadline)
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
	return done();
}

// What FlyCut before 1.9.8.11 left: the text under a heading, and of a very wide image only some of it.
-(void)exerciseEarlierHistoryIn:(NSString *)directory image:(NSData *)wide shown:(NSString *)shown
{
	[self openScratchHistoryIn:directory];
	jcPasteboard = [NSPasteboard pasteboardWithUniqueName];
	NSInteger changeCount = [jcPasteboard changeCount];
	NSBitmapImageRep *size = [NSBitmapImageRep imageRepWithData:wide];
	NSString *address = [[flycutOperator blobStore] storeData:wide];
	NSString *label = [NSString stringWithFormat:@"[image: PNG, %ld×%ld, 20 KB]", (long)size.pixelsWide, (long)size.pixelsHigh];
	NSMutableArray *clips = [NSMutableArray array];
	for (NSString *known in @[@"words it missed", [shown stringByAppendingString:@" and a line read better than now"]]) {
		FlycutClipping *clip = [[[FlycutClipping alloc] initWithContents:[NSString stringWithFormat:@"%@\n\nImage transcription:\n%@", label, known] withType:@"public.png"
			withDisplayLength:40 withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:100 + clips.count] autorelease];
		clip.items = @[@[@{@"t": NSPasteboardTypePNG, @"b": address, @"n": @(wide.length)}]];
		clip.hasRecognizedText = YES;
		[clip setRank:10 - (double)clips.count];
		[clip removeRecognizedTextHeading];
		[clips addObject:clip];
	}
	[[flycutOperator primaryStore] placeClippings:clips];
	[self reviseEarlierRecognitions];
	QARequire([self waitFor:^BOOL { return [self recognitionCount] == 0; }], "reading earlier images again did not settle");
	NSArray *rows = QAReadHistory(((FlycutOCRHistoryQA *)self).historyPath);
	QARequire(rows.count == 2 && [[rows valueForKey:@"clipId"] isEqual:[clips valueForKey:@"clipId"]] && [rows.firstObject rank] == 10, "earlier rows keep their ids and places");
	QARequire([[rows.firstObject contents] isEqualToString:shown], "an image read incompletely before was not read in full");
	QARequire([[rows.lastObject contents] isEqualToString:[shown stringByAppendingString:@" and a line read better than now"]], "a more complete earlier text was replaced");
	for (FlycutClipping *row in rows)
		QARequire(!row.headingRemoved && [row.itemsLabel isEqualToString:label] && row.hasRecognizedText, "an earlier row was not stored without its heading");
	QARequire([jcPasteboard changeCount] == changeCount, "reading earlier images again touched the clipboard");
	[jcPasteboard releaseGlobally];
}

-(void)exerciseOCRHistoryIn:(NSString *)directory input:(QAInput)input
{
	FlycutOCRHistoryQA *fixture = (FlycutOCRHistoryQA *)self;
	BOOL image = [input.mediaType isEqual:NSPasteboardTypePNG];
	NSString *caption = input.captioned ? QACaption : nil;
	[self openScratchHistoryIn:directory];
	if (!image)
		QARequire([self videoDecoderPath] != nil, "app refused the configured decoder path");

	jcPasteboard = [NSPasteboard pasteboardWithUniqueName];
	QARequire([jcPasteboard writeObjects:@[QAItem(input)]], "could not write named pasteboard");
	NSInteger changeCount = [jcPasteboard changeCount];
	pbCount = [[NSNumber alloc] initWithInteger:changeCount];
	FlycutPasteboardCapture *source = [FlycutPasteboardCapture captureFromPasteboardNamed:[jcPasteboard name] sizeLimit:64ULL << 20];
	QARequire(source.rewritableWithoutLoss && (source.text == caption || [source.text isEqualToString:caption]), "source must retain the original caption and flavors");
	QARequire(source.relayed == input.relayed, "capture must tell a Universal Clipboard copy");
	if (image)
		QARequire([source.recognizableImageData isEqualToData:input.media], "source must have a rewritable PNG");

	[self capturePasteboardNamed:[jcPasteboard name] fromApplication:nil indicatingTransfer:NO];
	QARequire([self waitFor:^BOOL { return fixture.initialClip && [self recognitionCount] == 0; }], "capture and OCR did not settle before the deadline");
	if (!image)
		QARequire(fixture.videoFinished, "eligible movie did not reach video OCR completion");
	FlycutClipping *initial = fixture.initialClip;
	QARequire(initial.contentsDescribeItems == !caption && !initial.hasRecognizedText && [initial.contents hasPrefix:caption ?: @"["],
		"the copy goes into the history at once, with its caption or a description");
	NSArray *rows = QAReadHistory(fixture.historyPath);
	FlycutClipping *result = rows.firstObject;
	QARequire(rows.count == 1 && [result.clipId isEqualToString:initial.clipId] && result.rank == initial.rank,
		"OCR did not update the original history row in place");
	NSString *expected = caption || input.blank ? initial.contents : image ? @"Clipboard test" : @"[0s] Clipboard test\n[3s] Second frame";
	BOOL recognized = !caption && !input.blank;
	QARequire(result.hasRecognizedText == recognized && [result.contents isEqualToString:expected] && result.contentsDescribeItems == input.blank,
		"fresh history connection did not find exactly the recognized text, or the unchanged copy");
	QARequire(recognized ? [result.itemsLabel isEqualToString:initial.contents] : !result.itemsLabel, "the description must become the label, beside the text");
	QARequire([result.items isEqual:initial.items] && result.items.count == 1, "persisted representation references changed");
	QARequire(result.relayed == input.relayed, "the row records whether Universal Clipboard delivered it");
	NSMutableDictionary *stored = [NSMutableDictionary dictionary];
	for (NSDictionary *representation in result.items.firstObject) {
		NSData *data = [[flycutOperator blobStore] dataAtAddress:representation[@"b"]];
		QARequire(data != nil, "persisted representation blob missing");
		stored[representation[@"t"]] = data;
	}
	NSData *storedCaption = stored[NSPasteboardTypeString];
	QARequire((caption ? [storedCaption isEqualToData:[caption dataUsingEncoding:NSUTF8StringEncoding]] : !storedCaption)
		&& [stored[input.mediaType] isEqualToData:input.media], "persisted caption or original media bytes changed");
	// The image's text goes on the clipboard next to it (addRecognizedTextToClipboard is on by default), except for
	// a Universal Clipboard copy, which is never written back; video never changes the clipboard.
	BOOL rewritten = image && recognized && !input.relayed;
	NSString *clipboardText = rewritten ? expected : caption, *found = [jcPasteboard stringForType:NSPasteboardTypeString];
	QARequire(([jcPasteboard changeCount] != changeCount) == rewritten && (found == clipboardText || [found isEqualToString:clipboardText])
		&& [[jcPasteboard dataForType:input.mediaType] isEqualToData:input.media],
		rewritten ? "OCR did not offer the text next to the unchanged image" : "OCR rewrote the source pasteboard");
	if (!image)
		QARejectVideoSources(jcPasteboard, [flycutOperator blobStore], input);
	if (rewritten) {
		// The same image copied again is the same entry, and offers its text again.
		[jcPasteboard clearContents];
		QARequire([jcPasteboard writeObjects:@[QAItem(input)]], "could not copy the image again");
		NSInteger again = [jcPasteboard changeCount];
		[pbCount release];
		pbCount = [[NSNumber alloc] initWithInteger:again];
		[self capturePasteboardNamed:[jcPasteboard name] fromApplication:nil indicatingTransfer:NO];
		QARequire([self waitFor:^BOOL { return [jcPasteboard changeCount] != again; }] && [[jcPasteboard stringForType:NSPasteboardTypeString] isEqualToString:expected],
			"the image copied again did not offer its text");
		QARequire(QAReadHistory(fixture.historyPath).count == 1, "the image copied again became a second entry");
	}
	if (recognized) {
		// Pasted from the history: the text and the original, nothing else.
		[jcPasteboard clearContents];
		[self putClippingOnPasteboard:[flycutOperator clippingAtStackPosition] then:nil];
		QARequire([[jcPasteboard stringForType:NSPasteboardTypeString] isEqualToString:expected]
			&& [[jcPasteboard dataForType:input.mediaType] isEqualToData:input.media], "pasting from the history must offer the text alone and the original media");
	}
	[jcPasteboard releaseGlobally];
}
@end

int FlycutRunOCRHistoryQA(int argc, char *argv[])
{
	@autoreleasepool {
		NSString *mode = argc == 3 || (argc == 4 && strcmp(argv[2], "earlier") == 0) ? @(argv[2]) : @"";
		QARequire(argc == 2 || argc == 4 || [@[@"relayed", @"captioned", @"blank", @"browser"] containsObject:mode],
			"expected private scratch directory [relayed | captioned | blank | browser | earlier and the image's text | absolute FFmpeg path and movie type]");
		BOOL earlier = [mode isEqual:@"earlier"], relayed = [mode isEqual:@"relayed"];
		NSString *directory = [NSString stringWithUTF8String:argv[1]];
		struct stat info;
		QARequire(directory.isAbsolutePath && lstat(directory.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode)
			&& info.st_uid == getuid() && (info.st_mode & 0777) == 0700, "scratch must be an owned private directory");
		NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:NULL];
		QARequire(entries && entries.count == 0, "scratch must be empty");
		NSString *identity = [[NSBundle mainBundle] bundleIdentifier];
		QARequire([identity hasPrefix:@"net.flycut.ocr-history-qa."], "refusing non-fixture defaults identity");
		NSMutableDictionary *settings = [@{@"animateIconWhileRecognizing": @NO, @"textRecognitionLanguages": earlier ? @"pl-PL,en-US" : @"en-US"} mutableCopy];
		NSString *type = NSPasteboardTypePNG;
		if (argc == 4 && !earlier) {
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
		if (earlier) {
			[fixture exerciseEarlierHistoryIn:directory image:media shown:@(argv[3])];
			[[NSUserDefaults standardUserDefaults] removePersistentDomainForName:identity];
			puts("PASS earlier history: heading removed, a very wide image read again in full, a better text kept");
			return 0;
		}
		[fixture exerciseOCRHistoryIn:directory input:(QAInput){type, media, relayed, [mode isEqual:@"captioned"], [mode isEqual:@"blank"], [mode isEqual:@"browser"]}];
		[fixture release];
		printf("PASS %s%s: named capture, real OCR, SQLite reload, original media, %s%s\n", type.UTF8String, mode.length ? [NSString stringWithFormat:@" (%@)", mode].UTF8String : "",
			argc == 4 || (mode.length && ![mode isEqual:@"browser"]) ? "no source rewrite" : "text offered next to the image",
			argc == 4 ? "; file URL and dropped privacy marker rejected" : "");
		return 0;
	}
}
