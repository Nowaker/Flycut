#import "HistoryPanel.h"
#import "FlycutCredentialClassifier.h"

@interface HistoryPanel (FontHarness)
- (void)reloadClippingsSelectingFirst:(BOOL)selectFirst;
- (void)toggleRevealOfRow:(NSInteger)row;
- (void)chooseSelectedAndPaste:(BOOL)paste;
@end

@interface OffscreenHistoryPanel : HistoryPanel
@end

@implementation OffscreenHistoryPanel
- (BOOL)setFrameAutosaveName:(NSWindowFrameAutosaveName)name { return NO; }
- (void)orderWindow:(NSWindowOrderingMode)place relativeTo:(NSInteger)other
{
	if (place != NSWindowOut) abort();
}
@end

typedef NS_ENUM(NSUInteger, ImageState) { ImageFetching, ImageReady };

@interface Fixtures : NSObject <HistoryPanelDelegate>
@property (nonatomic, copy) NSArray *rows;
@property (nonatomic, retain) FlycutClipping *imageRow;
@property (nonatomic, retain) FlycutClipping *archiveResult;
@property (nonatomic) ImageState imageState;
@end

@implementation Fixtures
- (NSArray *)historyPanel:(HistoryPanel *)panel clippingsInFavorites:(BOOL)favorites { return self.rows; }
- (BOOL)historyPanelCanSearchArchive:(HistoryPanel *)panel { return YES; }
- (NSImage *)historyPanel:(HistoryPanel *)panel imageForClipping:(FlycutClipping *)clipping
{
	return clipping == self.imageRow && self.imageState == ImageReady
		? [[[NSImage alloc] initWithSize:NSMakeSize(16, 16)] autorelease] : nil;
}
- (BOOL)historyPanel:(HistoryPanel *)panel isFetchingDataForClipping:(FlycutClipping *)clipping
{
	return clipping == self.imageRow && self.imageState == ImageFetching;
}
- (void)historyPanel:(HistoryPanel *)panel searchArchiveFor:(NSString *)words inFavorites:(BOOL)favorites
		 completion:(void (^)(NSArray *, NSArray *, NSUInteger, NSString *))completion
{
	completion(@[self.archiveResult], @[@{}], 1, nil);
}
- (void)historyPanel:(HistoryPanel *)panel pasteClipping:(FlycutClipping *)clipping inFavorites:(BOOL)favorites { abort(); }
- (void)historyPanel:(HistoryPanel *)panel copyClipping:(FlycutClipping *)clipping inFavorites:(BOOL)favorites { abort(); }
- (void)historyPanel:(HistoryPanel *)panel removeClipping:(FlycutClipping *)clipping inList:(int)list { abort(); }
- (void)historyPanel:(HistoryPanel *)panel classifyClipping:(FlycutClipping *)clipping inList:(int)list asCredential:(BOOL)credential { abort(); }
- (void)dealloc
{
	[_rows release];
	[_imageRow release];
	[_archiveResult release];
	[super dealloc];
}
@end

static FlycutClipping *Clipping(NSString *text, NSString *type, FlycutCredentialState credential)
{
	FlycutClipping *clip = [[[FlycutClipping alloc] initWithContents:text withType:@"public.utf8-plain-text"
		withDisplayLength:80 withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:0] autorelease];
	[clip setClipId:[[NSUUID UUID] UUIDString]];
	if (type) clip.items = @[@[@{@"t": type, @"b": @"fixture", @"n": @1}]];
	[clip setCredentialState:credential];
	clip.credentialGeneration = [FlycutCredentialClassifier sharedClassifier].generation;
	return clip;
}

static int failures;

static void Check(BOOL pass, const char *label)
{
	if (!pass) {
		fprintf(stderr, "FAIL: %s\n", label);
		failures++;
	}
}

static const char *FontName(NSFont *font) { return font.fontName.UTF8String ?: "(none)"; }

static void Inspect(NSTextView *preview, const char *step, NSUInteger bodyLength)
{
	NSTextStorage *storage = preview.textStorage;
	NSFont *mono;
	if (@available(macOS 10.15, *))
		mono = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
	else
		mono = [NSFont userFixedPitchFontOfSize:12];
	NSFont *typing = preview.typingAttributes[NSFontAttributeName];
	BOOL bodyMono = bodyLength <= storage.length;
	printf("%s: view=%s typing=%s selection=%lu:%lu length=%lu runs:", step, FontName(preview.font),
		FontName(typing), preview.selectedRange.location, preview.selectedRange.length, storage.length);
	for (NSUInteger i = 0; i < storage.length;) {
		NSRange run;
		NSDictionary *attributes = [storage attributesAtIndex:i effectiveRange:&run];
		NSFont *font = attributes[NSFontAttributeName];
		printf(" %lu:%lu=%s(attached=%d)", run.location, run.length, FontName(font), attributes[NSAttachmentAttributeName] != nil);
		if (i < bodyLength && ![font isEqual:mono]) bodyMono = NO;
		i = NSMaxRange(run);
	}
	puts("");
	Check(bodyMono, step);
}

static void CheckControls(HistoryPanel *panel, NSTableView *table, const char *step)
{
	NSTextField *search = [panel valueForKey:@"searchField"];
	NSTextField *status = [panel valueForKey:@"statusLabel"];
	NSTableCellView *cell = [table viewAtColumn:0 row:table.selectedRow makeIfNecessary:YES];
	NSTextField *subtitle = [cell viewWithTag:2];
	printf("%s: list=%s/%s search=%s status=%s\n", step, FontName(cell.textField.font),
		FontName(subtitle.font), FontName(search.font), FontName(status.font));
	Check([cell.textField.font isEqual:[NSFont systemFontOfSize:13]], "list title remains proportional");
	Check([subtitle.font isEqual:[NSFont systemFontOfSize:11]], "list subtitle remains proportional");
	Check([search.font isEqual:[NSFont systemFontOfSize:15]], "search remains proportional");
	Check([status.font isEqual:[NSFont systemFontOfSize:11]], "status remains proportional");
}

static void CheckRenderedUnicode(HistoryPanel *panel, Fixtures *fixtures, NSTextView *preview)
{
	NSArray *prefixes = @[@"A", @"中", @"😀", @"𐍈", @"\uFFFC", @"\u0378", @"A中"];
	const char *cases[] = {"ASCII", "CJK", "emoji", "Gothic", "object replacement", "unassigned", "ASCII then CJK"};
	FlycutClipping *next = Clipping(@"fixture ASCII control", nil, FlycutCredentialNo);
	for (NSUInteger i = 0; i < prefixes.count; i++) {
		NSString *text = [prefixes[i] stringByPaddingToLength:3200 withString:@" fixture line\n" startingAtIndex:0];
		FlycutClipping *unicode = Clipping(text, @"public.html", FlycutCredentialNo);
		fixtures.rows = @[unicode, next];
		[panel reloadClippingsSelectingFirst:YES];
		[panel refreshPreview];
		printf("Unicode case: %s\n", cases[i]);
		// A fallback for the prefix is legitimate; it must not leak into the next ASCII clipping.
		Inspect(preview, "before bitmap layout", 0);
		NSScrollView *scroll = preview.enclosingScrollView;
		NSRect bounds = scroll.bounds;
		NSBitmapImageRep *bitmap = [scroll bitmapImageRepForCachingDisplayInRect:bounds];
		Check(bitmap != nil, "offscreen bitmap is available");
		if (bitmap) [scroll cacheDisplayInRect:bounds toBitmapImageRep:bitmap];
		Inspect(preview, "after bitmap layout", 0);
		[preview scrollRangeToVisible:NSMakeRange(text.length - 1, 1)];
		if (bitmap) [scroll cacheDisplayInRect:bounds toBitmapImageRep:bitmap];
		Check(NSMinY(preview.visibleRect) > 0, "long preview scrolls offscreen");
		Inspect(preview, "after bitmap scroll", 0);
		NSAttributedString *accessible = [preview accessibilityAttributedStringForRange:NSMakeRange(0, 24)];
		Check(accessible.length == 24, "accessibility returns the requested offscreen range");
		printf("AX font runs:");
		for (NSUInteger index = 0; index < accessible.length;) {
			NSRange run;
			NSDictionary *font = [accessible attribute:NSAccessibilityFontTextAttribute atIndex:index effectiveRange:&run];
			NSString *name = [font objectForKey:NSAccessibilityFontNameKey];
			printf(" %lu:%lu=%s", run.location, run.length, name.UTF8String ?: "(none)");
			index = NSMaxRange(run);
		}
		puts("");
		Inspect(preview, "after AX range query", 0);
		[panel selectNext];
		Inspect(preview, "ASCII row after rendered Unicode", next.contents.length);
	}
}

int main(void)
{
	@autoreleasepool {
		[NSApplication sharedApplication];
		[[NSUserDefaults standardUserDefaults] registerDefaults:@{
			FlycutOfferArchiveSearch: @YES, FlycutAllowCredentialReveal: @YES, FlycutAllowRemoveEverywhere: @YES}];
		Fixtures *fixtures = [[[Fixtures alloc] init] autorelease];
		FlycutClipping *rich = Clipping(@"fixture rich\nsecond line", @"public.html", FlycutCredentialNo);
		FlycutClipping *plain = Clipping(@"fixture plain", nil, FlycutCredentialNo);
		FlycutClipping *credential = Clipping(@"fixture", nil, FlycutCredentialYes);
		fixtures.imageRow = Clipping(@"fixture image", @"public.png", FlycutCredentialNo);
		fixtures.imageRow.contentsDescribeItems = YES;
		fixtures.archiveResult = Clipping(@"fixture archived", nil, FlycutCredentialNo);
		NSMutableArray *rows = [NSMutableArray arrayWithObject:rich];
		for (NSUInteger index = 0; index < 20; index++)
			[rows addObject:Clipping(@"fixture spacer", nil, FlycutCredentialNo)];
		[rows addObjectsFromArray:@[fixtures.imageRow, plain, credential]];
		fixtures.rows = rows;

		HistoryPanel *panel = [[OffscreenHistoryPanel alloc] initWithHistoryDelegate:fixtures];
		NSTextView *preview = [panel valueForKey:@"preview"];
		NSTableView *table = [panel valueForKey:@"table"];
		NSSearchField *search = [panel valueForKey:@"searchField"];
		[panel reloadClippings];
		Inspect(preview, "initial HTML", rich.contents.length);
		CheckControls(panel, table, "initial controls");
		CGFloat initialScroll = NSMinY(table.visibleRect);
		for (NSUInteger i = 0; i < 21; i++) [panel selectNext];
		Check(table.selectedRow == 21 && NSMinY(table.visibleRect) > initialScroll, "selection scrolled to image");
		Inspect(preview, "image fetching", fixtures.imageRow.contents.length);
		if (preview.string.length <= fixtures.imageRow.contents.length) {
			fputs("FAIL: fetch note missing\n", stderr);
			return EXIT_FAILURE;
		}
		NSUInteger noteIndex = preview.string.length - 1;
		NSFont *noteFont = [preview.textStorage attribute:NSFontAttributeName atIndex:noteIndex effectiveRange:NULL];
		Check(noteIndex >= fixtures.imageRow.contents.length && [noteFont isEqual:[NSFont systemFontOfSize:12]],
			"fetch note uses its own proportional font");
		[preview setSelectedRange:NSMakeRange(noteIndex, 1)];
		Inspect(preview, "selected fetch note", fixtures.imageRow.contents.length);
		[panel selectNext];
		Inspect(preview, "plain after selected fetch note", plain.contents.length);
		[panel selectPrevious];
		Check([panel makeFirstResponder:preview], "offscreen preview accepts focus");
		[preview setSelectedRange:NSMakeRange(noteIndex, 0)];
		Inspect(preview, "caret in fetch note", fixtures.imageRow.contents.length);
		[panel selectNext];
		Inspect(preview, "plain after fetch note caret", plain.contents.length);
		search.stringValue = @"image";
		[panel controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:search]];
		Check(table.selectedRow == 0 && table.numberOfRows == 2, "image filter offers archive action");
		[preview setSelectedRange:NSMakeRange(noteIndex, 0)];
		[panel selectNext];
		Check(preview.string.length == 0, "archive clears image and fetch note");
		Inspect(preview, "empty archive action after fetch note", 0);
		search.stringValue = @"";
		[panel reloadClippingsSelectingFirst:YES];
		Inspect(preview, "HTML after fetch note and empty archive action", rich.contents.length);
		for (NSUInteger i = 0; i < 21; i++) [panel selectNext];
		fixtures.imageState = ImageReady;
		[panel refreshPreview];
		Inspect(preview, "fetch completed with image", fixtures.imageRow.contents.length);
		Check([preview.textStorage attribute:NSAttachmentAttributeName atIndex:preview.string.length - 1 effectiveRange:NULL] != nil,
			"image attachment replaces fetch note");
		[preview setSelectedRange:NSMakeRange(preview.string.length - 1, 1)];
		Inspect(preview, "selected image attachment", fixtures.imageRow.contents.length);
		[panel selectNext];
		Inspect(preview, "plain after selected attachment", plain.contents.length);
		[panel selectNext];
		Check(![preview.string isEqualToString:credential.contents], "credential is masked");
		Check([[preview.textStorage attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL]
			isEqual:[NSColor systemRedColor]], "masked credential body is red");
		Inspect(preview, "masked credential", preview.string.length);
		[panel toggleRevealOfRow:table.selectedRow];
		Check([preview.string isEqualToString:credential.contents], "credential was revealed");
		Check([[preview.textStorage attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL]
			isEqual:[NSColor textColor]], "revealed credential body uses normal text color");
		Inspect(preview, "revealed credential", credential.contents.length);

		search.stringValue = @"fixture";
		[panel controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:search]];
		for (NSUInteger i = 0; i < rows.count; i++) [panel selectNext];
		Check(table.selectedRow == (NSInteger)rows.count && preview.string.length == 0, "archive action has empty preview");
		Inspect(preview, "empty archive action", 0);
		CheckControls(panel, table, "archive controls");
		[panel selectPrevious];
		Check(![preview.string isEqualToString:credential.contents], "revisiting credential leaves it masked");
		Inspect(preview, "credential after empty archive action", preview.string.length);
		[panel selectNext];
		[panel chooseSelectedAndPaste:NO];
		Check([preview.string isEqualToString:fixtures.archiveResult.contents], "archive result selected");
		Inspect(preview, "result after empty archive action", fixtures.archiveResult.contents.length);

		[panel dismiss];
		search.stringValue = @"";
		[panel reloadClippingsSelectingFirst:YES];
		Check([preview.string isEqualToString:rich.contents] && !panel.visible, "offscreen reopen reloads first row");
		Inspect(preview, "HTML after offscreen reopen", rich.contents.length);
		CheckControls(panel, table, "reopened controls");
		NSFont *priorFont = [NSFont fontWithName:@"Menlo-Regular" size:12];
		Check(priorFont != nil, "Menlo available for prior-state fixture");
		if (priorFont) {
			[preview.textStorage addAttribute:NSFontAttributeName value:priorFont range:NSMakeRange(0, 1)];
			preview.typingAttributes = @{NSFontAttributeName: priorFont};
			Inspect(preview, "injected prior font state", 0);
			fixtures.rows = @[rich, plain];
			[panel reloadClippings];
			[panel selectNext];
			Check([preview.string isEqualToString:plain.contents], "selection advanced to plain clipping");
			Inspect(preview, "plain after injected prior font", plain.contents.length);
		}
		CheckRenderedUnicode(panel, fixtures, preview);
		[preview setValue:nil forKey:@"copyWholeClipping"];
		[panel release];
	}
	return failures ? EXIT_FAILURE : EXIT_SUCCESS;
}
