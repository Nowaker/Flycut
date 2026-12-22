// Usage: history-pane <compiled MainMenu.nib> [png to draw the pane into]
#import "../../UKPrefsPanel/UKPrefsPanel.h"
#import "../../FlycutStartupDiagnostics.h"

bool FlycutStartupDiagnosticsEnabled(void) { return false; }
void FlycutLogStartupStage(const char *stage) {}

// Stands in for the app's controller: takes the nib's outlets, runs nothing.
@interface AppController : NSObject
@property (nonatomic, assign) NSPanel *prefsPanel;
@end
@implementation AppController
- (void)setValue:(id)value forUndefinedKey:(NSString *)key {}
@end
@interface SRRecorderControl : NSControl
@end
@implementation SRRecorderControl
@end

static void Require(BOOL condition, NSString *message)
{
	if (condition)
		return;
	fprintf(stderr, "FAIL: %s\n", message.UTF8String);
	exit(1);
}

static void CollectControls(NSView *view, NSMutableArray *controls)
{
	for (NSView *subview in view.subviews) {
		if (subview.hidden)
			continue;
		if ([subview isKindOfClass:[NSControl class]])
			[controls addObject:subview];
		else
			CollectControls(subview, controls);
	}
}

static NSString *Name(NSControl *control)
{
	return [control isKindOfClass:[NSButton class]] ? [(NSButton *)control title] : control.stringValue;
}

int main(int argc, const char *argv[])
{
	@autoreleasepool {
		[NSApplication sharedApplication];
		NSNib *nib = [[NSNib alloc] initWithNibData:[NSData dataWithContentsOfFile:@(argv[1])] bundle:nil];
		NSArray *objects = nil;
		Require([nib instantiateWithOwner:NSApp topLevelObjects:&objects], @"the nib loads");
		NSPanel *panel = nil;
		for (id object in objects)
			if ([object isKindOfClass:[AppController class]])
				panel = [object prefsPanel];
		Require(panel && !panel.visible, @"the Preferences panel loads offscreen");
		NSTabView *tabs = nil;
		for (NSView *view in panel.contentView.subviews)
			if ([view isKindOfClass:[NSTabView class]])
				tabs = (NSTabView *)view;
		NSUInteger index = [tabs indexOfTabViewItemWithIdentifier:@"clock.arrow.circlepath"];
		Require(index != NSNotFound, @"the History pane exists");
		NSBox *box = [tabs tabViewItemAtIndex:index].view.subviews.firstObject;

		NSMutableArray *switches = [NSMutableArray array];
		// The titles AppController -buildHistoryFeaturePreferences gives them.
		for (NSString *title in @[@"Offer server archive search", @"Allow temporary credential reveal", @"Enable Remove Everywhere",
			@"Merge Universal Clipboard copies", @"Show start of masked credentials", @"Mask sign-in links"]) {
			NSButton *button = [[[NSButton alloc] initWithFrame:NSZeroRect] autorelease];
			button.buttonType = NSButtonTypeSwitch;
			button.title = title;
			[switches addObject:button];
		}
		NSView *cell = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 232, 18)] autorelease];
		NSTextField *label = [NSTextField labelWithString:@"Shortest random password"];
		label.frame = NSMakeRect(2, 1, 170, 17);
		NSTextField *field = [[[NSTextField alloc] initWithFrame:NSMakeRect(174, -1, 40, 21)] autorelease];
		field.integerValue = 10;
		[cell addSubview:label];
		[cell addSubview:field];
		NSArray *added = [switches arrayByAddingObject:cell];
		[UKPrefsPanel addRowsOfViews:added belowBox:box];
		panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];	// readable without the window behind it
		[tabs selectTabViewItemAtIndex:index];
		UKPrefsPanel *preferences = [[[UKPrefsPanel alloc] init] autorelease];
		[preferences setTabView:tabs];
		[preferences resizeToFit:box];
		[panel layoutIfNeeded];

		NSMutableArray *controls = [NSMutableArray array];
		CollectControls(box, controls);
		Require(controls.count > 20, @"the pane's own controls are found");
		for (NSButton *button in switches) {
			Require(button.fittingSize.width <= NSWidth(button.frame), [button.title stringByAppendingString:@" fits its column"]);
			NSRect frame = [button convertRect:button.bounds toView:nil];
			Require(NSContainsRect(panel.contentView.frame, frame), [button.title stringByAppendingString:@" is inside the window"]);
			for (NSControl *control in controls)
				if (control != button)
					Require(!NSIntersectsRect(frame, [control convertRect:control.bounds toView:nil]),
						[NSString stringWithFormat:@"%@ covers %@", button.title, Name(control)]);
		}
		for (NSControl *control in controls)
			Require(NSContainsRect(panel.contentView.frame, [control convertRect:control.bounds toView:nil]),
				[Name(control) stringByAppendingString:@" is inside the window"]);
		if (argc > 2) {
			NSBitmapImageRep *image = [box bitmapImageRepForCachingDisplayInRect:box.bounds];
			[box cacheDisplayInRect:box.bounds toBitmapImageRep:image];
			[[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[2]) atomically:YES];
		}
	}
	puts("PASS: History pane switches cover none of its controls");
	return 0;
}
