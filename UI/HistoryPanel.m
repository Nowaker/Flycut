//
//  HistoryPanel.m
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import "HistoryPanel.h"
#import <Carbon/Carbon.h>
#import "FlycutCredentialClassifier.h"

static const CGFloat kMargin = 12;
static const CGFloat kRowHeight = 38;
static const NSUInteger kPreviewLimit = 100000;
static NSString * const kCellIdentifier = @"HistoryPanelClipping";

static NSFont *HistoryPreviewFont(void)
{
	if ( @available(macOS 10.15, *) )
		return [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
	return [NSFont userFixedPitchFontOfSize:12];
}

// Selected rows are drawn emphasized even though the search field, not the table, has keyboard focus.
@interface HistoryPanelRowView : NSTableRowView
@end

@implementation HistoryPanelRowView
- (BOOL)isEmphasized
{
	return YES;
}
@end

// The preview's Copy puts the whole clipping, every format it was copied with, on the pasteboard unless text of the
// clipping is selected: an image's preview has no text to copy, a masked credential shows no real text.
@interface HistoryPreviewTextView : NSTextView
@property (nonatomic, assign) BOOL copiesWholeClippingOnly;
@property (nonatomic, copy) void (^copyWholeClipping)(void);
@end

@implementation HistoryPreviewTextView
@synthesize copiesWholeClippingOnly, copyWholeClipping;

- (BOOL)selectionIsText
{
	NSRange range = [self selectedRange];
	if ( range.length == 0 || copiesWholeClippingOnly )
		return NO;
	NSString *selected = [[[self textStorage] string] substringWithRange:range];
	unichar attachment = NSAttachmentCharacter;
	return [selected rangeOfString:[NSString stringWithCharacters:&attachment length:1]].location == NSNotFound;
}

- (void)copy:(id)sender
{
	if ( copyWholeClipping && ![self selectionIsText] ) {
		copyWholeClipping();
		return;
	}
	[super copy:sender];
}

// The context menu's items go to the first responder, which is the search field's editor, not this view: Copy
// would copy the search field's (empty) selection. It is aimed here instead.
- (NSMenu *)menuForEvent:(NSEvent *)event
{
	NSMenu *menu = [super menuForEvent:event];
	for ( NSMenuItem *item in [menu itemArray] )
		if ( [item action] == @selector(copy:) )
			[item setTarget:self];
	return menu;
}

- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item
{
	if ( [item action] == @selector(copy:) && copyWholeClipping )
		return YES;
	return [super validateUserInterfaceItem:item];
}

- (void)dealloc
{
	[copyWholeClipping release];
	[super dealloc];
}
@end

NSString *const FlycutOfferArchiveSearch = @"offerArchiveSearch";
NSString *const FlycutAllowCredentialReveal = @"allowCredentialReveal";
NSString *const FlycutAllowRemoveEverywhere = @"allowRemoveEverywhere";
NSString *const FlycutShowCredentialStart = @"showCredentialStart";
NSString *const FlycutMaskSignInLinks = @"maskSignInLinks";
NSString *const FlycutMinimumRandomPasswordLength = @"minimumRandomPasswordLength";

@implementation HistoryPanel {
	NSSearchField *searchField;
	NSSegmentedControl *listSwitch;
	NSTableView *table;
	HistoryPreviewTextView *preview;
	FlycutClipping *revealedClipping;	// the credential whose text is shown, until the selection moves
	NSTextField *statusLabel;
	NSArray *allClippings;
	NSArray *shownClippings;
	BOOL showsFavorites;
	NSMutableDictionary *iconCache;
	NSDateFormatter *dateFormatter;

	// The last row offers the server's archive while searching; once searched it heads the server's results.
	BOOL showsArchiveRow;
	NSString *archiveWords;					// the search the archive results are for
	NSArray *archiveClippings, *archiveEvents;	// as the server answered
	NSArray *serverClippings, *serverEvents;	// those not listed locally above
	NSUInteger archiveMatched;
	NSString *archiveError;
	BOOL archiveSearching, archiveSearched;
	NSUInteger archiveGeneration;
}

- (instancetype)initWithHistoryDelegate:(id<HistoryPanelDelegate>)delegate
{
	self = [super initWithContentRect:NSMakeRect(0, 0, 780, 460)
							styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView | NSWindowStyleMaskResizable | NSWindowStyleMaskNonactivatingPanel
							  backing:NSBackingStoreBuffered
								defer:YES];
	if ( !self )
		return nil;

	self.historyDelegate = delegate;
	self.delegate = self;
	self.titleVisibility = NSWindowTitleHidden;
	self.titlebarAppearsTransparent = YES;
	self.movableByWindowBackground = YES;
	self.level = NSStatusWindowLevel;
	self.hidesOnDeactivate = NO;
	self.releasedWhenClosed = NO;
	self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;
	self.minSize = NSMakeSize(480, 260);
	for ( NSNumber *button in @[@(NSWindowCloseButton), @(NSWindowMiniaturizeButton), @(NSWindowZoomButton)] )
		[[self standardWindowButton:[button unsignedIntegerValue]] setHidden:YES];

	iconCache = [[NSMutableDictionary alloc] init];
	dateFormatter = [[NSDateFormatter alloc] init];
	[dateFormatter setDateStyle:NSDateFormatterMediumStyle];
	[dateFormatter setTimeStyle:NSDateFormatterShortStyle];

	[self buildContent];
	[self setFrameAutosaveName:@"HistoryPanel"];
	return self;
}

- (void)buildContent
{
	NSRect bounds = [[self contentView] bounds];
	CGFloat width = bounds.size.width;
	CGFloat height = bounds.size.height;

	NSVisualEffectView *background = [[[NSVisualEffectView alloc] initWithFrame:bounds] autorelease];
	background.material = NSVisualEffectMaterialMenu;
	background.blendingMode = NSVisualEffectBlendingModeBehindWindow;
	background.state = NSVisualEffectStateActive;
	[self setContentView:background];

	CGFloat switchWidth = 170;
	CGFloat topRowY = height - kMargin - 28;

	searchField = [[NSSearchField alloc] initWithFrame:NSMakeRect(kMargin, topRowY, width - 3 * kMargin - switchWidth, 28)];
	searchField.placeholderString = @"Search clippings";
	searchField.delegate = self;
	searchField.font = [NSFont systemFontOfSize:15];
	searchField.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
	[[searchField cell] setSendsSearchStringImmediately:YES];
	[background addSubview:searchField];

	listSwitch = [[NSSegmentedControl segmentedControlWithLabels:@[@"History", @"Favorites"]
												 trackingMode:NSSegmentSwitchTrackingSelectOne
													   target:self
													   action:@selector(listSwitchChanged:)] retain];
	listSwitch.frame = NSMakeRect(width - kMargin - switchWidth, topRowY + 2, switchWidth, 24);
	listSwitch.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
	listSwitch.refusesFirstResponder = YES;
	[listSwitch setSelectedSegment:0];
	[background addSubview:listSwitch];

	CGFloat statusHeight = 16;
	CGFloat listBottom = kMargin + statusHeight + 8;
	CGFloat listHeight = topRowY - 10 - listBottom;
	CGFloat listWidth = floor((width - 3 * kMargin) * 0.45);

	table = [[NSTableView alloc] initWithFrame:NSZeroRect];
	NSTableColumn *column = [[[NSTableColumn alloc] initWithIdentifier:@"clipping"] autorelease];
	column.resizingMask = NSTableColumnAutoresizingMask;
	[table addTableColumn:column];
	table.headerView = nil;
	table.rowHeight = kRowHeight;
	table.intercellSpacing = NSMakeSize(0, 2);
	table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
	table.backgroundColor = [NSColor clearColor];
	table.refusesFirstResponder = YES;
	table.allowsEmptySelection = YES;
	table.dataSource = self;
	table.delegate = self;
	table.target = self;
	table.action = @selector(tableClicked:);
	table.doubleAction = @selector(tableDoubleClicked:);
	NSMenu *rowMenu = [[[NSMenu alloc] initWithTitle:@""] autorelease];
	rowMenu.delegate = self;
	table.menu = rowMenu;

	NSScrollView *tableScroll = [[[NSScrollView alloc] initWithFrame:NSMakeRect(kMargin, listBottom, listWidth, listHeight)] autorelease];
	tableScroll.documentView = table;
	tableScroll.hasVerticalScroller = YES;
	tableScroll.drawsBackground = NO;
	tableScroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable | NSViewMaxXMargin;
	[background addSubview:tableScroll];
	[column setWidth:tableScroll.contentSize.width];

	NSRect previewFrame = NSMakeRect(2 * kMargin + listWidth, listBottom, width - 3 * kMargin - listWidth, listHeight);
	NSScrollView *previewScroll = [[[NSScrollView alloc] initWithFrame:previewFrame] autorelease];
	previewScroll.hasVerticalScroller = YES;
	previewScroll.borderType = NSNoBorder;
	previewScroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable | NSViewMinXMargin;
	preview = [[HistoryPreviewTextView alloc] initWithFrame:NSMakeRect(0, 0, previewScroll.contentSize.width, previewScroll.contentSize.height)];
	preview.copyWholeClipping = ^{
		[self copyWholeSelected];
	};
	preview.editable = NO;
	preview.selectable = YES;
	preview.richText = NO;
	preview.textContainerInset = NSMakeSize(6, 6);
	preview.autoresizingMask = NSViewWidthSizable;
	preview.backgroundColor = [NSColor textBackgroundColor];
	previewScroll.backgroundColor = [NSColor textBackgroundColor];
	preview.font = HistoryPreviewFont();
	previewScroll.documentView = preview;
	[background addSubview:previewScroll];

	statusLabel = [[NSTextField labelWithString:@""] retain];
	statusLabel.frame = NSMakeRect(kMargin, kMargin - 2, width - 2 * kMargin, statusHeight);
	statusLabel.font = [NSFont systemFontOfSize:11];
	statusLabel.textColor = [NSColor secondaryLabelColor];
	statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
	statusLabel.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
	[background addSubview:statusLabel];

	self.initialFirstResponder = searchField;
}

- (BOOL)canBecomeKeyWindow
{
	return YES;
}

#pragma mark Showing and hiding

- (void)showOnActiveScreen
{
	showsFavorites = NO;
	[listSwitch setSelectedSegment:0];
	searchField.stringValue = @"";
	[self reloadClippingsSelectingFirst:YES];

	NSScreen *screen = [NSScreen mainScreen];
	NSPoint mouse = [NSEvent mouseLocation];
	for ( NSScreen *candidate in [NSScreen screens] )
		if ( NSMouseInRect(mouse, [candidate frame], NO) )
			screen = candidate;

	NSRect visible = [screen visibleFrame];
	NSRect frame = [self frame];
	frame.size.width = MIN(frame.size.width, visible.size.width);
	frame.size.height = MIN(frame.size.height, visible.size.height);
	frame.origin.x = NSMidX(visible) - frame.size.width / 2;
	frame.origin.y = visible.origin.y + floor((visible.size.height - frame.size.height) * 0.6);
	[self setFrame:frame display:NO];

	[self makeKeyAndOrderFront:nil];
	[self makeFirstResponder:searchField];
}

- (void)dismiss
{
	[revealedClipping release];
	revealedClipping = nil;
	[self orderOut:nil];
}

- (void)windowDidResignKey:(NSNotification *)notification
{
	[self dismiss];
}

- (void)listSwitchChanged:(id)sender
{
	[self setShowsFavorites:[listSwitch selectedSegment] == 1];
}

- (void)setShowsFavorites:(BOOL)favorites
{
	showsFavorites = favorites;
	[self resetArchive];
	[listSwitch setSelectedSegment:favorites ? 1 : 0];
	[self reloadClippingsSelectingFirst:YES];
	[self makeFirstResponder:searchField];
}

#pragma mark Contents

- (void)reloadClippings
{
	[self reloadClippingsSelectingFirst:NO];
}

- (void)reloadClippingsSelectingFirst:(BOOL)selectFirst
{
	NSArray *clippings = [self.historyDelegate historyPanel:self clippingsInFavorites:showsFavorites];
	[allClippings release];
	allClippings = [clippings retain];
	[self applyFilterSelectingFirst:selectFirst];
}

#pragma mark Rows: local matches, then the archive row and the server's results

- (NSInteger)archiveRow
{
	return showsArchiveRow ? (NSInteger)[shownClippings count] : -1;
}

- (NSInteger)rowCount
{
	return [shownClippings count] + (showsArchiveRow ? 1 + [serverClippings count] : 0);
}

- (NSInteger)serverIndexOfRow:(NSInteger)row
{
	NSInteger index = row - [self archiveRow] - 1;
	return showsArchiveRow && index >= 0 && index < (NSInteger)[serverClippings count] ? index : -1;
}

- (FlycutClipping *)clippingAtRow:(NSInteger)row
{
	if ( row >= 0 && row < (NSInteger)[shownClippings count] )
		return [shownClippings objectAtIndex:row];
	NSInteger index = [self serverIndexOfRow:row];
	return index >= 0 ? [serverClippings objectAtIndex:index] : nil;
}

- (NSDictionary *)archiveEventAtRow:(NSInteger)row
{
	NSInteger index = [self serverIndexOfRow:row];
	return index >= 0 ? [serverEvents objectAtIndex:index] : nil;
}

// Once searched, the archive row only heads the results.
- (BOOL)isSelectableRow:(NSInteger)row
{
	return row != [self archiveRow] || !archiveSearched;
}

- (FlycutClipping *)selectedClipping
{
	return [self clippingAtRow:[table selectedRow]];
}

- (FlycutClipping *)selectedLocalClipping
{
	NSInteger row = [table selectedRow];
	return row >= 0 && row < (NSInteger)[shownClippings count] ? [shownClippings objectAtIndex:row] : nil;
}

- (BOOL)offersArchive
{
	return [[NSUserDefaults standardUserDefaults] boolForKey:FlycutOfferArchiveSearch]
		&& [[searchField stringValue] length] > 0 && [self.historyDelegate respondsToSelector:@selector(historyPanelCanSearchArchive:)]
		&& [self.historyDelegate historyPanelCanSearchArchive:self];
}

- (void)resetArchive
{
	archiveGeneration++;
	[archiveWords release];
	[archiveClippings release];
	[archiveEvents release];
	[serverClippings release];
	[serverEvents release];
	[archiveError release];
	archiveWords = nil;
	archiveClippings = archiveEvents = serverClippings = serverEvents = nil;
	archiveError = nil;
	archiveMatched = 0;
	archiveSearching = archiveSearched = NO;
}

- (void)historyPreferencesChanged
{
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey:FlycutAllowCredentialReveal] ) {
		[revealedClipping release];
		revealedClipping = nil;
	}
	if ( ![self offersArchive] )
		[self resetArchive];
	[self applyFilterSelectingFirst:NO];
	[self refreshPreview];
}

// The server's results minus the clippings already listed locally.
- (void)filterArchiveResults
{
	NSSet *localIds = [NSSet setWithArray:[shownClippings valueForKey:@"clipId"]];
	NSMutableArray *clippings = [NSMutableArray array], *events = [NSMutableArray array];
	[archiveClippings enumerateObjectsUsingBlock:^(FlycutClipping *clipping, NSUInteger index, BOOL *stop) {
		if ( [localIds containsObject:[clipping clipId]] )
			return;
		[clippings addObject:clipping];
		[events addObject:[archiveEvents objectAtIndex:index]];
	}];
	[serverClippings release];
	[serverEvents release];
	serverClippings = [clippings retain];
	serverEvents = [events retain];
}

- (void)searchArchive
{
	if ( archiveSearching || archiveSearched || ![self offersArchive] )
		return;
	NSString *words = [[[searchField stringValue] copy] autorelease];
	[self resetArchive];
	NSUInteger generation = archiveGeneration;
	archiveWords = [words copy];
	archiveSearching = YES;
	[self applyFilterSelectingFirst:NO];
	[self.historyDelegate historyPanel:self searchArchiveFor:words inFavorites:showsFavorites
							completion:^(NSArray *clippings, NSArray *events, NSUInteger matched, NSString *error) {
		if ( generation != archiveGeneration || !archiveSearching || ![self offersArchive] )
			return;	// the search changed meanwhile
		archiveSearching = NO;
		if ( error )
			archiveError = [error copy];
		else {
			archiveSearched = YES;
			archiveClippings = [clippings copy];
			archiveEvents = [events copy];
			archiveMatched = matched;
		}
		[self applyFilterSelectingFirst:NO];
		if ( archiveSearched && [serverClippings count] )
			[self selectRow:[self archiveRow] + 1];
	}];
}

// Letters with a stroke or bar have no Unicode decomposition, so diacritic-insensitive search leaves them
// alone; folding them lets "zolc" find "żółć". Strings without any are returned as they are.
static NSString *FoldUndecomposableLetters(NSString *string)
{
	static NSDictionary *replacements;
	static NSCharacterSet *letters;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		replacements = [@{@"ł": @"l", @"Ł": @"L", @"đ": @"d", @"Đ": @"D", @"ø": @"o", @"Ø": @"O",
						  @"ħ": @"h", @"Ħ": @"H", @"ŧ": @"t", @"Ŧ": @"T", @"ı": @"i"} retain];
		letters = [[NSCharacterSet characterSetWithCharactersInString:[[replacements allKeys] componentsJoinedByString:@""]] retain];
	});
	if ( [string rangeOfCharacterFromSet:letters].location == NSNotFound )
		return string;
	NSMutableString *folded = [[string mutableCopy] autorelease];
	for ( NSString *letter in replacements )
		[folded replaceOccurrencesOfString:letter withString:[replacements objectForKey:letter] options:0 range:NSMakeRange(0, [folded length])];
	return folded;
}

// Every whitespace-separated word must appear somewhere in the clipping, in any order.
- (NSArray *)clippingsMatching:(NSString *)search
{
	NSMutableArray *words = [NSMutableArray array];
	for ( NSString *word in [FoldUndecomposableLetters(search) componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] )
		if ( [word length] > 0 )
			[words addObject:word];
	if ( [words count] == 0 )
		return allClippings;

	NSStringCompareOptions options = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
	NSIndexSet *matching = [allClippings indexesOfObjectsWithOptions:NSEnumerationConcurrent passingTest:^BOOL(FlycutClipping *clipping, NSUInteger idx, BOOL *stop) {
		NSString *contents = FoldUndecomposableLetters([clipping searchableText]);
		for ( NSString *word in words )
			if ( [contents rangeOfString:word options:options].location == NSNotFound )
				return NO;
		return YES;
	}];
	return [allClippings objectsAtIndexes:matching];
}

- (void)applyFilterSelectingFirst:(BOOL)selectFirst
{
	FlycutClipping *previouslySelected = [[[self selectedClipping] retain] autorelease];
	NSInteger previousRow = [table selectedRow];
	BOOL archiveRowWasSelected = previousRow >= 0 && previousRow == [self archiveRow];

	NSString *search = [searchField stringValue];
	if ( archiveWords && ![archiveWords isEqualToString:search] )
		[self resetArchive];
	[shownClippings release];
	shownClippings = [[self clippingsMatching:search] retain];
	showsArchiveRow = [self offersArchive];
	[self filterArchiveResults];
	[table reloadData];

	NSInteger row = 0;
	if ( !selectFirst && archiveRowWasSelected )
		row = [self archiveRow];
	else if ( !selectFirst && previouslySelected ) {
		NSUInteger local = [shownClippings indexOfObjectIdenticalTo:previouslySelected];
		NSUInteger server = [serverClippings indexOfObjectIdenticalTo:previouslySelected];
		row = NSNotFound != local ? (NSInteger)local : NSNotFound != server ? [self archiveRow] + 1 + (NSInteger)server : MAX(previousRow, 0);
	}
	[self selectRow:row];
	[self updateStatus];
}

- (void)selectRow:(NSInteger)row
{
	[self selectRow:row towards:1];
}

// A row that can't be selected passes the selection on in the direction it was moving.
- (void)selectRow:(NSInteger)row towards:(NSInteger)direction
{
	NSInteger count = [self rowCount];
	if ( count == 0 ) {
		[table deselectAll:nil];
		[self updatePreview];
		return;
	}
	row = MAX(0, MIN(row, count - 1));
	if ( ![self isSelectableRow:row] )
		row = row + direction >= 0 && row + direction < count ? row + direction : row - direction;
	if ( row < 0 || row >= count || ![self isSelectableRow:row] ) {
		[table deselectAll:nil];
		[self updatePreview];
		return;
	}
	[table selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
	[table scrollRowToVisible:row];
}

- (void)moveSelectionBy:(NSInteger)delta
{
	NSInteger row = [table selectedRow];
	[self selectRow:row < 0 ? 0 : row + delta towards:delta < 0 ? -1 : 1];
}

- (void)selectNext
{
	[self moveSelectionBy:1];
}

- (void)selectPrevious
{
	[self moveSelectionBy:-1];
}

- (BOOL)isMasked:(FlycutClipping *)clipping
{
	return clipping != revealedClipping && [[FlycutCredentialClassifier sharedClassifier] isCredentialClipping:clipping];
}

- (void)updatePreview
{
	FlycutClipping *clipping = [self selectedClipping];
	BOOL masked = [self isMasked:clipping];
	preview.copiesWholeClippingOnly = masked || [clipping contentsDescribeItems];
	NSString *contents = masked ? [[[FlycutCredentialClassifier sharedClassifier] maskedTextOfClipping:clipping]
								   stringByAppendingString:@"\n\nReveal it with ⌘R or the row's context menu. Copy and paste work as usual."]
		: [clipping contents] ?: @"";
	if ( [contents length] > kPreviewLimit )
		contents = [[contents substringToIndex:kPreviewLimit] stringByAppendingString:@"\n…"];
	// Replacing plain text can inherit the previous preview's first run or typing attributes.
	NSFont *font = HistoryPreviewFont();
	NSDictionary *bodyAttributes = @{NSFontAttributeName: font,
		NSForegroundColorAttributeName: masked ? [NSColor systemRedColor] : [NSColor textColor]};
	preview.font = font;
	preview.typingAttributes = bodyAttributes;
	[[preview textStorage] setAttributedString:[[[NSAttributedString alloc] initWithString:contents attributes:bodyAttributes] autorelease]];

	NSImage *image = nil;
	if ( [clipping items] && [self.historyDelegate respondsToSelector:@selector(historyPanel:imageForClipping:)] )
		image = [self.historyDelegate historyPanel:self imageForClipping:clipping];
	if ( image && image.size.width > 0 && image.size.height > 0 ) {
		CGFloat width = MIN(image.size.width, preview.textContainer.size.width - 2 * preview.textContainer.lineFragmentPadding);
		NSTextAttachment *attachment = [[[NSTextAttachment alloc] init] autorelease];
		attachment.image = image;
		attachment.bounds = NSMakeRect(0, 0, width, width * image.size.height / image.size.width);
		[[preview textStorage] appendAttributedString:[[[NSAttributedString alloc] initWithString:@"\n\n"] autorelease]];
		[[preview textStorage] appendAttributedString:[NSAttributedString attributedStringWithAttachment:attachment]];
	} else if ( [clipping items] && [self.historyDelegate respondsToSelector:@selector(historyPanel:isFetchingDataForClipping:)]
			   && [self.historyDelegate historyPanel:self isFetchingDataForClipping:clipping] ) {
		NSDictionary *note = @{NSForegroundColorAttributeName: [NSColor secondaryLabelColor], NSFontAttributeName: [NSFont systemFontOfSize:12]};
		[[preview textStorage] appendAttributedString:[[[NSAttributedString alloc] initWithString:@"\n\n☁︎ Fetching its data from the server…" attributes:note] autorelease]];
	}
	[preview scrollRangeToVisible:NSMakeRange(0, 0)];
}

- (void)refreshPreview
{
	[self updatePreview];
}

- (void)updateStatus
{
	NSString *count = [shownClippings count] == [allClippings count]
		? [NSString stringWithFormat:@"%lu clippings", (unsigned long)[allClippings count]]
		: [NSString stringWithFormat:@"%lu of %lu clippings matched locally", (unsigned long)[shownClippings count], (unsigned long)[allClippings count]];
	if ( archiveSearched && [archiveClippings count] < archiveMatched )
		count = [count stringByAppendingFormat:@" · %lu more on server (newest %lu of %lu matches)", (unsigned long)[serverClippings count],
				 (unsigned long)[archiveClippings count], (unsigned long)archiveMatched];
	else if ( archiveSearched )
		count = [count stringByAppendingFormat:@" · %lu more on server", (unsigned long)[serverClippings count]];
	NSString *other = showsFavorites ? @"history" : @"favorites";
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	NSString *revealHint = [defaults boolForKey:FlycutAllowCredentialReveal] ? @"    ⌘R reveal" : @"";
	NSString *removeHint = [defaults boolForKey:FlycutAllowRemoveEverywhere] ? @"    ⌘⌫ remove" : @"";
	statusLabel.stringValue = [NSString stringWithFormat:@"%@     ⏎ paste    ⌘⏎ copy%@%@    ⇥ %@    esc close", count, revealHint, removeHint, other];
	if ( self.recordingPaused ) {
		statusLabel.stringValue = [@"Not recording copies (option-click ✄ to resume) · " stringByAppendingString:statusLabel.stringValue];
		statusLabel.textColor = [NSColor systemRedColor];
	} else
		statusLabel.textColor = [NSColor secondaryLabelColor];
}

#pragma mark Choosing

- (void)chooseSelectedAndPaste:(BOOL)paste
{
	NSInteger row = [table selectedRow];
	if ( row >= 0 && row == [self archiveRow] ) {
		[self searchArchive];
		return;
	}
	FlycutClipping *clipping = [[[self clippingAtRow:row] retain] autorelease];
	NSDictionary *event = [[[self archiveEventAtRow:row] retain] autorelease];
	if ( nil == clipping )
		return;
	[self dismiss];
	if ( event )
		[self.historyDelegate historyPanel:self chooseArchivedClipping:clipping event:event paste:paste];
	else if ( paste )
		[self.historyDelegate historyPanel:self pasteClipping:clipping inFavorites:showsFavorites];
	else
		[self.historyDelegate historyPanel:self copyClipping:clipping inFavorites:showsFavorites];
}

- (int)listOfRow:(NSInteger)row
{
	NSDictionary *event = [self archiveEventAtRow:row];
	return event ? [[event objectForKey:@"list"] intValue] : showsFavorites ? 1 : 0;
}

- (void)removeRow:(NSInteger)row
{
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey:FlycutAllowRemoveEverywhere] )
		return;
	FlycutClipping *clipping = [[[self clippingAtRow:row] retain] autorelease];
	if ( nil == clipping )
		return;
	int list = [self listOfRow:row];
	[self dismiss];
	[self.historyDelegate historyPanel:self removeClipping:clipping inList:list];
}

- (void)classifyRow:(NSInteger)row asCredential:(BOOL)credential
{
	FlycutClipping *clipping = [[[self clippingAtRow:row] retain] autorelease];
	if ( nil == clipping || [clipping contentsDescribeItems] )
		return;
	int list = [self listOfRow:row];
	[self dismiss];
	[self.historyDelegate historyPanel:self classifyClipping:clipping inList:list asCredential:credential];
}

- (void)deleteSelected
{
	[self removeRow:[table selectedRow]];
}

- (void)toggleRevealOfRow:(NSInteger)row
{
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey:FlycutAllowCredentialReveal] )
		return;
	FlycutClipping *clipping = [self clippingAtRow:row];
	if ( ![[FlycutCredentialClassifier sharedClassifier] isCredentialClipping:clipping] )
		return;
	[revealedClipping release];
	revealedClipping = clipping == revealedClipping ? nil : [clipping retain];
	[table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:row] columnIndexes:[NSIndexSet indexSetWithIndex:0]];
	if ( row == [table selectedRow] )
		[self updatePreview];
}

// Every format the clipping was copied with, without closing the window or pasting.
- (void)copyWholeSelected
{
	NSInteger row = [table selectedRow];
	FlycutClipping *clipping = [self clippingAtRow:row];
	NSDictionary *event = [self archiveEventAtRow:row];
	if ( nil == clipping )
		return;
	if ( event )
		[self.historyDelegate historyPanel:self chooseArchivedClipping:clipping event:event paste:NO];
	else
		[self.historyDelegate historyPanel:self copyClipping:clipping inFavorites:showsFavorites];
}

#pragma mark Row menu

- (void)menuNeedsUpdate:(NSMenu *)menu
{
	[menu removeAllItems];
	NSInteger row = [table clickedRow];
	FlycutClipping *clipping = [self clippingAtRow:row];
	if ( nil == clipping || ![self isSelectableRow:row] )
		return;
	[self selectRow:row];
	BOOL credential = [[FlycutCredentialClassifier sharedClassifier] isCredentialClipping:clipping];
	NSMenuItem *item;
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	if ( credential && [defaults boolForKey:FlycutAllowCredentialReveal] ) {
		item = [menu addItemWithTitle:clipping == revealedClipping ? @"Hide" : @"Reveal" action:@selector(revealClickedRow:) keyEquivalent:@"r"];
		item.target = self;
	}
	item = [menu addItemWithTitle:@"Copy" action:@selector(copyClickedRow:) keyEquivalent:@""];
	item.target = self;
	[menu addItem:[NSMenuItem separatorItem]];
	if ( ![clipping contentsDescribeItems] ) {
		item = [menu addItemWithTitle:credential ? @"Not a Credential…" : @"Mark as Credential…" action:@selector(classifyClickedRow:) keyEquivalent:@""];
		item.target = self;
		item.tag = credential ? 0 : 1;
	}
	if ( [defaults boolForKey:FlycutAllowRemoveEverywhere] ) {
		item = [menu addItemWithTitle:@"Remove Everywhere…" action:@selector(removeClickedRow:) keyEquivalent:@"\b"];
		item.target = self;
	}
}

- (void)revealClickedRow:(id)sender
{
	[self toggleRevealOfRow:[table clickedRow]];
}

- (void)copyClickedRow:(id)sender
{
	[self selectRow:[table clickedRow]];
	[self copyWholeSelected];
}

- (void)classifyClickedRow:(NSMenuItem *)sender
{
	[self classifyRow:[table clickedRow] asCredential:sender.tag == 1];
}

- (void)removeClickedRow:(id)sender
{
	[self removeRow:[table clickedRow]];
}

- (void)tableClicked:(id)sender
{
	if ( [table clickedRow] >= 0 && [table clickedRow] == [self archiveRow] )
		[self searchArchive];
}

- (void)tableDoubleClicked:(id)sender
{
	if ( [table clickedRow] >= 0 && [table clickedRow] != [self archiveRow] )
		[self chooseSelectedAndPaste:YES];
}

#pragma mark Keyboard

// Command-key shortcuts reach the window before the search field's editor sees them.
- (BOOL)performKeyEquivalent:(NSEvent *)event
{
	NSEventModifierFlags modifiers = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
	if ( [event type] == NSEventTypeKeyDown && modifiers == NSEventModifierFlagCommand ) {
		switch ( [event keyCode] ) {
			case kVK_Return:
			case kVK_ANSI_KeypadEnter:
				[self chooseSelectedAndPaste:NO];
				return YES;
			case kVK_Delete:
			case kVK_ForwardDelete:
				[self deleteSelected];
				return YES;
			case kVK_ANSI_R:
				[self toggleRevealOfRow:[table selectedRow]];
				return YES;
			case kVK_ANSI_W:
				[self dismiss];
				return YES;
			case kVK_ANSI_F:
				[self makeFirstResponder:searchField];
				[[searchField currentEditor] selectAll:nil];
				return YES;
		}
	}
	return [super performKeyEquivalent:event];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)command
{
	if ( command == @selector(moveDown:) )
		[self moveSelectionBy:1];
	else if ( command == @selector(moveUp:) )
		[self moveSelectionBy:-1];
	else if ( command == @selector(scrollPageDown:) || command == @selector(pageDown:) )
		[self moveSelectionBy:10];
	else if ( command == @selector(scrollPageUp:) || command == @selector(pageUp:) )
		[self moveSelectionBy:-10];
	else if ( command == @selector(moveToBeginningOfDocument:) || command == @selector(scrollToBeginningOfDocument:) )
		[self selectRow:0];
	else if ( command == @selector(moveToEndOfDocument:) || command == @selector(scrollToEndOfDocument:) )
		[self selectRow:[self rowCount] - 1 towards:-1];
	else if ( command == @selector(insertNewline:) )
		[self chooseSelectedAndPaste:YES];
	// Delete removes the selected clipping once there is no search left to edit; holding it down to clear the
	// search doesn't run on into a removal.
	else if ( (command == @selector(deleteBackward:) || command == @selector(deleteForward:)) && [[searchField stringValue] length] == 0 ) {
		if ( ![[NSApp currentEvent] isARepeat] )
			[self deleteSelected];
	}
	else if ( command == @selector(insertTab:) || command == @selector(insertBacktab:) )
		[self setShowsFavorites:!showsFavorites];
	else if ( command == @selector(cancelOperation:) ) {
		if ( [[searchField stringValue] length] > 0 ) {
			searchField.stringValue = @"";
			[self applyFilterSelectingFirst:YES];
		} else
			[self dismiss];
	}
	else
		return NO;
	return YES;
}

- (void)controlTextDidChange:(NSNotification *)notification
{
	[self applyFilterSelectingFirst:YES];
}

#pragma mark Table

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView
{
	return [self rowCount];
}

- (BOOL)tableView:(NSTableView *)tableView shouldSelectRow:(NSInteger)row
{
	return [self isSelectableRow:row];
}

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row
{
	return [[[HistoryPanelRowView alloc] initWithFrame:NSZeroRect] autorelease];
}

- (NSTableCellView *)newCellView
{
	NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 300, kRowHeight)];
	cell.identifier = kCellIdentifier;

	NSImageView *icon = [[[NSImageView alloc] initWithFrame:NSMakeRect(6, (kRowHeight - 22) / 2, 22, 22)] autorelease];
	icon.imageScaling = NSImageScaleProportionallyUpOrDown;
	cell.imageView = icon;
	[cell addSubview:icon];

	NSTextField *title = [NSTextField labelWithString:@""];
	title.frame = NSMakeRect(36, 18, 300 - 42, 17);
	title.font = [NSFont systemFontOfSize:13];
	title.lineBreakMode = NSLineBreakByTruncatingTail;
	title.autoresizingMask = NSViewWidthSizable;
	cell.textField = title;
	[cell addSubview:title];

	NSTextField *subtitle = [NSTextField labelWithString:@""];
	subtitle.frame = NSMakeRect(36, 3, 300 - 42, 14);
	subtitle.font = [NSFont systemFontOfSize:11];
	subtitle.textColor = [NSColor secondaryLabelColor];
	subtitle.lineBreakMode = NSLineBreakByTruncatingTail;
	subtitle.autoresizingMask = NSViewWidthSizable;
	subtitle.tag = 2;
	[cell addSubview:subtitle];
	return cell;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row
{
	NSTableCellView *cell = [tableView makeViewWithIdentifier:kCellIdentifier owner:self];
	if ( nil == cell )
		cell = [[self newCellView] autorelease];
	NSTextField *subtitle = (NSTextField *)[cell viewWithTag:2];

	if ( row == [self archiveRow] ) {
		cell.textField.stringValue = archiveSearched ? @"On server" : archiveSearching ? @"Searching full archive on server…" : @"Search full archive on server…";
		cell.textField.textColor = archiveSearched ? [NSColor secondaryLabelColor] : [NSColor linkColor];
		subtitle.stringValue = archiveError ? [@"Failed: " stringByAppendingString:archiveError]
			: archiveSearched ? ([serverClippings count] ? @"Every machine's history" : @"No other matches on the server")
			: @"Every machine's history, beyond what this Mac keeps";
		if ( @available(macOS 11.0, *) )
			cell.imageView.image = [NSImage imageWithSystemSymbolName:archiveSearched ? @"icloud" : @"magnifyingglass" accessibilityDescription:nil];
		else
			cell.imageView.image = [NSImage imageNamed:NSImageNameNetwork];
		return cell;
	}

	FlycutClipping *clipping = [self clippingAtRow:row];
	NSDictionary *event = [self archiveEventAtRow:row];
	FlycutCredentialClassifier *classifier = [FlycutCredentialClassifier sharedClassifier];
	BOOL credential = [classifier isCredentialClipping:clipping];
	cell.textField.stringValue = credential && clipping != revealedClipping
		? [classifier maskedTextOfClipping:clipping] : [self titleForClipping:clipping];
	cell.textField.textColor = credential ? [NSColor systemRedColor]
		: [clipping contentsDescribeItems] ? [NSColor secondaryLabelColor] : [NSColor labelColor];
	NSString *details = [self subtitleForClipping:clipping];
	if ( event ) {
		NSString *machine = [[event objectForKey:@"m"] isKindOfClass:[NSString class]] ? [event objectForKey:@"m"] : nil;
		NSString *origin = machine ? [@"☁︎ on server · " stringByAppendingString:machine] : @"☁︎ on server";
		details = [details length] ? [NSString stringWithFormat:@"%@ · %@", origin, details] : origin;
	}
	subtitle.stringValue = details;
	cell.imageView.image = [self iconForClipping:clipping];
	return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification
{
	// A revealed credential is masked again once another row is chosen.
	if ( revealedClipping && revealedClipping != [self selectedClipping] ) {
		NSUInteger local = [shownClippings indexOfObjectIdenticalTo:revealedClipping];
		[revealedClipping release];
		revealedClipping = nil;
		if ( local != NSNotFound )
			[table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:local] columnIndexes:[NSIndexSet indexSetWithIndex:0]];
		else
			[table reloadData];
	}
	[self updatePreview];
}

// The first non-blank line, taken from the start of the clipping so long clippings cost nothing extra.
- (NSString *)titleForClipping:(FlycutClipping *)clipping
{
	NSString *contents = [clipping contents];
	NSString *head = [contents length] > 400 ? [contents substringToIndex:400] : contents;
	head = [head stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	NSRange lineEnd = [head rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]];
	if ( NSNotFound != lineEnd.location )
		head = [[head substringToIndex:lineEnd.location] stringByAppendingString:@" …"];
	return head;
}

- (NSString *)subtitleForClipping:(FlycutClipping *)clipping
{
	NSMutableArray *parts = [NSMutableArray array];
	if ( [clipping itemsLabel] )
		[parts addObject:[clipping itemsLabel]];
	NSString *app = [clipping appLocalizedName];
	if ( [app length] > 0 )
		[parts addObject:app];
	if ( [clipping timestamp] > 0 )
		[parts addObject:[self relativeTime:[clipping timestamp]]];
	NSUInteger length = [[clipping contents] length];
	if ( length > 200 )
		[parts addObject:[NSString stringWithFormat:@"%lu characters", (unsigned long)length]];
	return [parts componentsJoinedByString:@" · "];
}

- (NSString *)relativeTime:(NSInteger)timestamp
{
	NSTimeInterval age = [[NSDate date] timeIntervalSince1970] - timestamp;
	if ( age < 60 )
		return @"just now";
	if ( age < 3600 )
		return [NSString stringWithFormat:@"%d min ago", (int)(age / 60)];
	if ( age < 86400 )
		return [NSString stringWithFormat:@"%d h ago", (int)(age / 3600)];
	if ( age < 7 * 86400 )
		return [NSString stringWithFormat:@"%d d ago", (int)(age / 86400)];
	return [dateFormatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}

- (NSImage *)iconForClipping:(FlycutClipping *)clipping
{
	NSString *path = [clipping appBundleURL];
	if ( [path length] == 0 )
		return [NSImage imageNamed:NSImageNameMultipleDocuments];
	NSImage *icon = [iconCache objectForKey:path];
	if ( nil == icon ) {
		icon = [[NSWorkspace sharedWorkspace] iconForFile:path];
		[iconCache setObject:icon forKey:path];
	}
	return icon;
}

- (void)dealloc
{
	[searchField release];
	[listSwitch release];
	[table release];
	[preview release];
	[revealedClipping release];
	[statusLabel release];
	[allClippings release];
	[shownClippings release];
	[self resetArchive];
	[iconCache release];
	[dateFormatter release];
	[super dealloc];
}

@end
