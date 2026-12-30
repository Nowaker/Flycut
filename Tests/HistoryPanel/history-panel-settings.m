#import <Carbon/Carbon.h>
#import "HistoryPanel.h"
#import "FlycutCredentialClassifier.h"

@interface HistoryPanel (SettingsHarness)
- (void)chooseSelectedAndPaste:(BOOL)paste;
- (void)selectRow:(NSInteger)row;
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

typedef void (^ArchiveReply)(NSArray *, NSArray *, NSUInteger, NSString *);

@interface Fixtures : NSObject <HistoryPanelDelegate>
@property (nonatomic, retain) FlycutClipping *row;
@property (nonatomic, retain) FlycutClipping *removed;
@property (nonatomic, retain) NSMutableArray *replies;
@end

@implementation Fixtures
- (NSArray *)historyPanel:(HistoryPanel *)panel clippingsInFavorites:(BOOL)favorites { return @[self.row]; }
- (BOOL)historyPanelCanSearchArchive:(HistoryPanel *)panel { return YES; }
- (void)historyPanel:(HistoryPanel *)panel searchArchiveFor:(NSString *)words inFavorites:(BOOL)favorites
		 completion:(ArchiveReply)completion
{
	[self.replies addObject:[[completion copy] autorelease]];
}
- (void)historyPanel:(HistoryPanel *)panel pasteClipping:(FlycutClipping *)clipping inFavorites:(BOOL)favorites { abort(); }
- (void)historyPanel:(HistoryPanel *)panel copyClipping:(FlycutClipping *)clipping inFavorites:(BOOL)favorites { abort(); }
- (void)historyPanel:(HistoryPanel *)panel removeClipping:(FlycutClipping *)clipping inList:(int)list { self.removed = clipping; }
- (void)historyPanel:(HistoryPanel *)panel classifyClipping:(FlycutClipping *)clipping inList:(int)list asCredential:(BOOL)credential { abort(); }
- (void)dealloc
{
	[_row release];
	[_removed release];
	[_replies release];
	[super dealloc];
}
@end

static FlycutClipping *Clipping(NSString *text, FlycutCredentialState credential)
{
	FlycutClipping *clip = [[[FlycutClipping alloc] initWithContents:text withType:@"public.utf8-plain-text"
		withDisplayLength:80 withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:0] autorelease];
	clip.clipId = [[NSUUID UUID] UUIDString];
	clip.credentialState = credential;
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

static void SetPreference(HistoryPanel *panel, NSString *key, BOOL enabled)
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	NSMutableDictionary *arguments = [[[defaults volatileDomainForName:NSArgumentDomain] mutableCopy] autorelease];
	arguments[key] = @(enabled);
	[defaults removeVolatileDomainForName:NSArgumentDomain];
	[defaults setVolatileDomain:arguments forName:NSArgumentDomain];
	[panel historyPreferencesChanged];
}

static void PressCommand(HistoryPanel *panel, unsigned short key, NSString *characters)
{
	NSEvent *press = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
		modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:panel.windowNumber
		context:nil characters:characters charactersIgnoringModifiers:characters isARepeat:NO keyCode:key];
	[panel performKeyEquivalent:press];
}

static void CheckArchive(HistoryPanel *panel, Fixtures *fixtures)
{
	NSTableView *table = [panel valueForKey:@"table"];
	NSTextView *preview = [panel valueForKey:@"preview"];
	NSSearchField *search = [panel valueForKey:@"searchField"];
	search.stringValue = @"fixture";
	[panel controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:search]];
	Check(table.numberOfRows == 2, "archive is offered while enabled");
	[panel selectNext];
	[panel chooseSelectedAndPaste:NO];
	Check(fixtures.replies.count == 1, "archive action starts a request");

	SetPreference(panel, FlycutOfferArchiveSearch, NO);
	Check(table.numberOfRows == 1, "disabling archive leaves only local matches");
	SetPreference(panel, FlycutOfferArchiveSearch, YES);
	[panel selectNext];
	[panel chooseSelectedAndPaste:NO];
	Check(fixtures.replies.count == 2, "re-enabling allows a new request for the same query");
	if (fixtures.replies.count == 2) {
		ArchiveReply stale = fixtures.replies[0];
		stale(@[Clipping(@"fixture stale", FlycutCredentialNo)], @[@{}], 1, nil);
		Check(table.numberOfRows == 2, "stale reply cannot populate the restarted search");
		ArchiveReply current = fixtures.replies[1];
		current(@[Clipping(@"fixture current", FlycutCredentialNo)], @[@{}], 1, nil);
		Check(table.numberOfRows == 3 && [preview.string isEqual:@"fixture current"], "current reply displays its result");
	}
	[fixtures.replies removeAllObjects];
}

static void CheckReveal(HistoryPanel *panel, Fixtures *fixtures)
{
	NSTextView *preview = [panel valueForKey:@"preview"];
	NSString *text = fixtures.row.contents;
	Check(preview.string.length && ![preview.string isEqual:text], "credential starts masked");
	PressCommand(panel, kVK_ANSI_R, @"r");
	Check([preview.string isEqual:text], "enabled keyboard reveal shows the fixture");
	SetPreference(panel, FlycutAllowCredentialReveal, NO);
	Check(preview.string.length && ![preview.string isEqual:text], "disabling reveal remasks the selected preview immediately");
	PressCommand(panel, kVK_ANSI_R, @"r");
	Check(preview.string.length && ![preview.string isEqual:text], "disabled keyboard reveal cannot unmask the fixture");
	SetPreference(panel, FlycutAllowCredentialReveal, YES);
	Check(preview.string.length && ![preview.string isEqual:text], "re-enabling does not restore the old reveal");
}

static void CheckRemoval(HistoryPanel *panel, Fixtures *fixtures)
{
	SetPreference(panel, FlycutAllowRemoveEverywhere, NO);
	PressCommand(panel, kVK_Delete, @"\x7f");
	Check(fixtures.removed == nil, "disabled keyboard removal does not reach the delegate");
	SetPreference(panel, FlycutAllowRemoveEverywhere, YES);
	PressCommand(panel, kVK_Delete, @"\x7f");
	Check(fixtures.removed == fixtures.row, "enabled keyboard removal delivers the selected row for confirmation");
}

// Text recognized in an image arrives as a change to the selected row's clipping; the list reloads with the same
// row selected, which changes no selection, and the preview must still show the text.
static void CheckRecognizedTextRefresh(HistoryPanel *panel, Fixtures *fixtures)
{
	NSTextView *preview = [panel valueForKey:@"preview"];
	NSSearchField *search = [panel valueForKey:@"searchField"];
	search.stringValue = @"";
	FlycutClipping *image = Clipping(@"[image: PNG, 2×2, 70 bytes]", FlycutCredentialNo);
	image.contentsDescribeItems = YES;
	fixtures.row = image;
	[panel reloadClippings];
	[panel selectRow:0];
	Check([preview.string hasPrefix:@"[image: PNG"], "image row previews its description");
	NSString *recognized = @"fixture words";
	image.contentsDescribeItems = NO;
	image.contents = recognized;
	image.hasRecognizedText = YES;
	image.itemsLabel = @"[image: PNG, 2×2, 70 bytes]";
	image.credentialState = FlycutCredentialNo;
	[panel reloadClippings];
	Check([preview.string hasPrefix:recognized], "the selected row's preview shows text recognized after it was drawn");
	NSTableView *table = [panel valueForKey:@"table"];
	NSTableCellView *cell = (NSTableCellView *)[(id<NSTableViewDelegate>)panel tableView:table viewForTableColumn:table.tableColumns.firstObject row:0];
	NSString *subtitle = ((NSTextField *)[cell viewWithTag:2]).stringValue;
	Check([cell.textField.stringValue isEqual:recognized] && [subtitle hasPrefix:image.itemsLabel], "the row shows the text, and below it that it is an image");
	search.stringValue = @"png fixture";
	[panel reloadClippings];
	Check([panel numberOfRowsInTableView:table] > 0, "a search finds the label and the text");
	search.stringValue = @"";
	[panel reloadClippings];
}

int main(void)
{
	@autoreleasepool {
		[NSApplication sharedApplication];
		NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
		[defaults removeVolatileDomainForName:NSArgumentDomain];
		[defaults setVolatileDomain:@{FlycutOfferArchiveSearch: @YES, FlycutAllowCredentialReveal: @YES,
			FlycutAllowRemoveEverywhere: @YES} forName:NSArgumentDomain];
		Fixtures *fixtures = [[[Fixtures alloc] init] autorelease];
		fixtures.replies = [NSMutableArray array];
		fixtures.row = Clipping(@"fixture local", FlycutCredentialYes);
		HistoryPanel *panel = [[OffscreenHistoryPanel alloc] initWithHistoryDelegate:fixtures];
		[panel reloadClippings];
		CheckReveal(panel, fixtures);
		CheckArchive(panel, fixtures);
		[panel selectPrevious];
		CheckRemoval(panel, fixtures);
		CheckRecognizedTextRefresh(panel, fixtures);
		[panel release];
	}
	if (!failures) puts("PASS: offscreen History archive, reveal, and removal preferences");
	return failures ? EXIT_FAILURE : EXIT_SUCCESS;
}
