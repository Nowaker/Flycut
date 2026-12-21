#import "../../UKPrefsPanel/UKPrefsPanel.h"
#import "../../FlycutStartupDiagnostics.h"

@interface OffscreenPreferencesWindow : NSWindow
@end

@implementation OffscreenPreferencesWindow
- (void)orderWindow:(NSWindowOrderingMode)place relativeTo:(NSInteger)other
{
	if (place != NSWindowOut)
		abort();
}
@end

static const char *lastStage;
static int failures;

bool FlycutStartupDiagnosticsEnabled(void) { return false; }
void FlycutLogStartupStage(const char *stage) { lastStage = stage; }

static void CheckEqual(const char *context, const char *behavior, id actual, id expected)
{
	if (actual == expected || [actual isEqual:expected])
		return;
	fprintf(stderr, "FAIL: %s / %s: expected %s; got %s\n", context, behavior,
		[[expected description] UTF8String] ?: "nil", [[actual description] UTF8String] ?: "nil");
	failures++;
}

static NSTabViewItem *Tab(NSString *identifier)
{
	NSTabViewItem *tab = [[[NSTabViewItem alloc] initWithIdentifier:identifier] autorelease];
	[tab setLabel:@"Fixture pane"];
	NSView *view = [[[NSView alloc] initWithFrame:NSZeroRect] autorelease];
	[view addSubview:[[[NSView alloc] initWithFrame:NSZeroRect] autorelease]];
	[tab setView:view];
	return tab;
}

static void CheckToolbar(const char *context, UKPrefsPanel *panel, NSToolbar *toolbar,
	NSArray *expectedItems, NSArray *expectedTabs)
{
	CheckEqual(context, "default item order", [panel toolbarDefaultItemIdentifiers:toolbar], expectedItems);
	CheckEqual(context, "attached item order", [[toolbar items] valueForKey:@"itemIdentifier"], expectedItems);
	CheckEqual(context, "selectable items", [NSSet setWithArray:[panel toolbarSelectableItemIdentifiers:toolbar]],
		[NSSet setWithArray:expectedTabs]);
	CheckEqual(context, "default items allowed by toolbar",
		@([[NSSet setWithArray:expectedItems] isSubsetOfSet:[NSSet setWithArray:[panel toolbarAllowedItemIdentifiers:toolbar]]]), @YES);
}

static void CheckLayout(const char *context, NSArray *identifiers, NSArray *expectedItems, BOOL remap)
{
	@autoreleasepool {
		NSRect frame = NSMakeRect(0, 0, 720, 300);
		NSWindow *window = [[[OffscreenPreferencesWindow alloc] initWithContentRect:frame
			styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES] autorelease];
		NSTabView *tabs = [[[NSTabView alloc] initWithFrame:frame] autorelease];
		[tabs setTabViewType:NSNoTabsNoBorder];
		for (NSString *identifier in identifiers)
			[tabs addTabViewItem:Tab(identifier)];
		[window setContentView:tabs];
		UKPrefsPanel *panel = [[[UKPrefsPanel alloc] init] autorelease];
		[panel setTabView:tabs];

		@try {
			[panel mapTabsToToolbar];
			CheckToolbar(context, panel, [window toolbar], expectedItems, identifiers);
			CheckEqual(context, "initial selection", [[window toolbar] selectedItemIdentifier], [identifiers firstObject]);
			if (!remap)
				return;

			[window setToolbar:nil];
			[tabs insertTabViewItem:Tab(@"text.viewfinder") atIndex:2];
			[tabs insertTabViewItem:Tab(@"film") atIndex:3];
			[tabs selectTabViewItemAtIndex:3];
			[panel mapTabsToToolbar];

			NSToolbar *toolbar = [window toolbar];
			CheckToolbar("recognition remap", panel, toolbar,
				@[identifiers[0], identifiers[1], @"text.viewfinder", @"film", NSToolbarFlexibleSpaceItemIdentifier, identifiers[2]],
				@[identifiers[0], identifiers[1], @"text.viewfinder", @"film", identifiers[2]]);
			CheckEqual("recognition remap", "selected pane preserved", [toolbar selectedItemIdentifier], @"film");
			for (NSToolbarItem *item in [toolbar items]) {
				if ([[item itemIdentifier] isEqualToString:NSToolbarFlexibleSpaceItemIdentifier])
					continue;
				[NSApp sendAction:[item action] to:[item target] from:item];
				CheckEqual("recognition remap", "toolbar action selects its pane",
					[[tabs selectedTabViewItem] identifier], [item itemIdentifier]);
			}
		} @catch (NSException *exception) {
			fprintf(stderr, "FAIL: %s / %s: %s\n", context, lastStage, [[exception reason] UTF8String]);
			failures++;
		}
	}
}

int main(void)
{
	@autoreleasepool {
		[NSApplication sharedApplication];
		NSString *acknowledgements = @"com.generalarcade.flycut.32.png";
		NSString *general = @"net.sf.jumpcut.preferences.general.tiff";
		NSString *history = @"clock.arrow.circlepath";
		CheckLayout("normal layout", @[general, history, acknowledgements],
			@[general, history, NSToolbarFlexibleSpaceItemIdentifier, acknowledgements], YES);
		CheckLayout("Acknowledgements is not last", @[general, acknowledgements, history],
			@[general, NSToolbarFlexibleSpaceItemIdentifier, acknowledgements, history], NO);
		CheckLayout("multiple tabs without Acknowledgements", @[general, history], @[general, history], NO);
		CheckLayout("only Acknowledgements", @[acknowledgements], @[NSToolbarFlexibleSpaceItemIdentifier, acknowledgements], NO);
		CheckLayout("one tab without Acknowledgements", @[general], @[general], NO);
		CheckLayout("empty layout", @[], @[], NO);
		if (!failures)
			puts("PASS: Preferences toolbar ordering, remap, selection, and actions");
		return failures ? EXIT_FAILURE : EXIT_SUCCESS;
	}
}
