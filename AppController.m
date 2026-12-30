//
//  AppController.m
//  Flycut
//
//  Flycut by Gennadiy Potapov and contributors. Based on Jumpcut by Steve Cook.
//  Copyright 2011 General Arcade. All rights reserved.
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

// AppController owns and interacts with the FlycutOperator, providing a user
// interface and platform-specific mechanisms.

#import "AppController.h"
#import "FlycutServerMirror.h"
#import "FlycutCredentialDetector.h"
#import "FlycutCredentialClassifier.h"
#import "FlycutRelatedChoices.h"
#import "FlycutSyncCrypto.h"
#import "RelatedChoicesWindow.h"
#import "FlycutPasteboard.h"
#import "FlycutRichClipboard.h"
#import "FlycutStartupDiagnostics.h"
#import "TextRecognition/FlycutVisionRunner.h"
#import "UKPrefsPanel/UKPrefsPanel.h"
#import "SGHotKey.h"
#import "SGHotKeyCenter.h"
#import "SRRecorderCell.h"
#import "UKLoginItemRegistry.h"
#import "NSWindow+TrueCenter.h"
#import "NSWindow+ULIZoomEffect.h"
#import "MJCloudKitUserDefaultsSync/MJCloudKitUserDefaultsSync.h"
#import <ApplicationServices/ApplicationServices.h>
#import <CoreFoundation/CoreFoundation.h>
#import <ServiceManagement/ServiceManagement.h>
#import <Carbon/Carbon.h>
#include <limits.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

static const NSTimeInterval TextRecognitionTimeout = 60;
static const NSUInteger TextRecognitionWaitingLimit = 8;
static const NSUInteger TextRecognitionRememberedResults = 32;
static const NSUInteger VideoRecognitionInputBytes = 64u << 20;
static const NSUInteger VideoRecognitionOutputBytes = 32u << 20;
static const NSUInteger VideoRecognitionPixels = 3840u * 2160u;
// Below 8 characters ordinary identifiers look random; the check is tested up to 64.
enum { MinimumRandomPasswordLengthFloor = 8, MinimumRandomPasswordLengthCeiling = 64 };
enum { VideoRecognitionPresetCount = 5, VideoRecognitionDefaultPreset = 2 };
static const NSUInteger VideoRecognitionDurations[VideoRecognitionPresetCount] = {5, 10, 20, 30, 60};
static const NSUInteger VideoRecognitionFrameLimits[VideoRecognitionPresetCount] = {4, 8, 12, 20, 32};

static NSString *const DefaultTextRecognitionLanguages = @"pl-PL,en-US";

// One copied image waiting for its text, and the clippings to give the text to. The image is read from
// the blob store (address) when its turn comes, so a waiting image takes no memory.
@interface FlycutRecognitionRequest : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, assign) NSUInteger videoBytes;
// {"id", "contents", "fingerprint": the clipping as captured; "changeCount": the clipboard's then;
// "rewritable": the clipboard can be written back from the clipping without losing anything}
@property (nonatomic, retain) NSMutableArray *targets;
@property (nonatomic, copy) NSString *level;
@property (nonatomic, copy) NSString *languages;
@property (nonatomic, assign) BOOL retried;
@end

@implementation FlycutRecognitionRequest
@synthesize address, videoBytes, targets, level, languages, retried;

-(void) dealloc
{
	[address release];
	[targets release];
	[level release];
	[languages release];
	[super dealloc];
}
@end

@implementation AppController {
	BOOL traceFirstMenuOpen;
	FlycutVideoOCRJob *currentVideoRecognitionJob;
	BOOL cancellingVideoRecognition;
	BOOL quittingAfterVideoRecognition;
	NSString *videoRecognitionIssue;
	NSTextField *videoRecognitionStatus;
	NSButton *videoRecognitionSwitch;
	NSControl *videoDurationControl;
	NSControl *videoFrameLimitControl;
}

/// Determines, through a hack of sorts, if the app is running sandboxed. The SANDBOXING define has no direct connection to being sandboxed, but this method identifies the state by looking for a directory which will have at least eight path components if sandboxed and is quite unlikely to have that many if not sandboxed. Of course, if this doesn't work for your unique case, just do a custom build with this method returning NO.
+ (BOOL)isAppSandboxed {
	// Get the Desktop directory:
	NSArray *paths = NSSearchPathForDirectoriesInDomains
	(NSDesktopDirectory, NSUserDomainMask, YES);
	NSString *desktopDirectory = [paths objectAtIndex:0];
	return ((NSArray*)[desktopDirectory componentsSeparatedByString:@"/"]).count >= 8;
}

- (id)init
{
	[[NSUserDefaults standardUserDefaults] registerDefaults:[NSDictionary dictionaryWithObjectsAndKeys:
		[NSDictionary dictionaryWithObjects:[NSArray arrayWithObjects:[NSNumber numberWithInt:9],[NSNumber numberWithLong:1179648],nil] forKeys:[NSArray arrayWithObjects:@"keyCode",@"modifierFlags",nil]],
		@"ShortcutRecorder mainHotkey",
		[NSNumber numberWithInt:10],
		@"displayNum",
		[NSNumber numberWithInt:40],
		@"displayLen",
		[NSNumber numberWithInt:0],
		@"menuIcon",
		[NSNumber numberWithFloat:.25],
		@"bezelAlpha",
		[NSNumber numberWithBool:NO],
		@"stickyBezel",
		[NSNumber numberWithBool:NO],
		@"wraparoundBezel",
		[NSNumber numberWithBool:NO],// No by default
		@"loadOnStartup",
		[NSNumber numberWithBool:YES], 
		@"menuSelectionPastes",
        // Flycut new options
        [NSNumber numberWithFloat:500.0],
        @"bezelWidth",
        [NSNumber numberWithFloat:320.0],
        @"bezelHeight",
        [NSNumber numberWithBool:NO],
        @"popUpAnimation",
        [NSNumber numberWithBool:YES],
        @"displayClippingSource",
        [NSNumber numberWithBool:NO],
        @"saveForgottenClippings",
#ifdef SANDBOXING
        [NSNumber numberWithBool:NO],
#else
        [NSNumber numberWithBool:YES],
#endif
        @"saveForgottenFavorites",
        [NSNumber numberWithBool:NO],
        @"suppressAccessibilityAlert",
        [NSNumber numberWithInt:0],
        @"mainHotkeyPopup",
        [NSNumber numberWithBool:NO],
        @"syncFolderEnabled",
        [NSNumber numberWithBool:NO],
        @"syncServerEnabled",
        [NSNumber numberWithBool:YES],
        @"richClipboardFormats",
        @YES, @"recognizeImageText",
        @YES, @"recognizeVideoText",
        @(VideoRecognitionDefaultPreset), @"videoRecognitionDurationIndex",
        @(VideoRecognitionDefaultPreset), @"videoRecognitionFrameLimitIndex",
        @"", @"videoRecognitionDecoderPath",
        @0, @"textRecognitionLevel",
        DefaultTextRecognitionLanguages, @"textRecognitionLanguages",
        @YES, @"animateIconWhileRecognizing",
		@YES, @"addRecognizedTextToClipboard",
		@YES, FlycutOfferArchiveSearch,
		@YES, FlycutAllowCredentialReveal,
		@YES, FlycutAllowRemoveEverywhere,
		@YES, FlycutMergeRelayedCopies,
		@YES, FlycutShowCredentialStart,
		@YES, FlycutMaskSignInLinks,
        nil]];

	/* For testing, the ability to force initial values of the sync settings:
	[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:NO]
											 forKey:@"syncSettingsViaICloud"];
	[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:NO]
											 forKey:@"syncClippingsViaICloud"];*/

	settingsSyncList = @[@"displayNum",
						 @"displayLen",
						 @"menuIcon",
						 @"bezelAlpha",
						 @"stickyBezel",
						 @"wraparoundBezel",
						 @"loadOnStartup",
						 @"menuSelectionPastes",
						 @"bezelWidth",
						 @"bezelHeight",
						 @"popUpAnimation",
						 @"displayClippingSource",
						 @"saveForgottenClippings",
						 @"saveForgottenFavorites",
                         @"suppressAccessibilityAlert",
                         @"mainHotkeyPopup",
                         @"richClipboardFormats",
                         @"recognizeImageText",
                         @"textRecognitionLevel",
                         @"textRecognitionLanguages",
                         @"animateIconWhileRecognizing",
                         @"addRecognizedTextToClipboard",
                        ];
	[settingsSyncList retain];

	menuQueue = dispatch_queue_create(@"com.Flycut.menuUpdateQueue", DISPATCH_QUEUE_SERIAL);

	return [super init];
}

- (void)registerOrDeregisterICloudSync
{
#if FLYCUT_CLOUDKIT_ENABLED
	if ( [[NSUserDefaults standardUserDefaults] boolForKey:@"syncSettingsViaICloud"] ) {
		[[MJCloudKitUserDefaultsSync sharedSync] removeNotificationsFor:MJSyncNotificationChanges forTarget:self];
		[[MJCloudKitUserDefaultsSync sharedSync] addNotificationFor:MJSyncNotificationChanges withSelector:@selector(checkPreferencesChanges:) withTarget: self];
		// Not registering for conflict notifications, since we just sync settings, and if the settings are conflictingly adjusted simultaneously on two systems there is nothing to say which setting is better.

		[[MJCloudKitUserDefaultsSync sharedSync] startWithKeyMatchList:settingsSyncList
					withContainerIdentifier:kiCloudId];
	}
	else {
		[[MJCloudKitUserDefaultsSync sharedSync] stopForKeyMatchList:settingsSyncList];

		[[MJCloudKitUserDefaultsSync sharedSync] removeNotificationsFor:MJSyncNotificationChanges forTarget:self];
	}

	[flycutOperator registerOrDeregisterICloudSync];
#endif
}

- (void)showAccessibilityAlert {
    BOOL suppressAlert = [[NSUserDefaults standardUserDefaults] boolForKey:@"suppressAccessibilityAlert"];
    NSDictionary* options = @{(id) (kAXTrustedCheckOptionPrompt): @NO};
    if (!suppressAlert && AXIsProcessTrustedWithOptions != NULL && !AXIsProcessTrustedWithOptions((CFDictionaryRef) (options))) {
        NSAlert *alert = [NSAlert alertWithMessageText:@"Flycut" defaultButton:@"OK" alternateButton:nil otherButton:nil informativeTextWithFormat:@"For correct functioning of the app please tick Flycut in Accessibility apps list"];
        alert.showsSuppressionButton = YES;
        [NSApp activateIgnoringOtherApps: YES];
        [alert runModal];
        if (alert.suppressionButton.state == NSOnState) {
            [[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:YES]
                                                     forKey:@"suppressAccessibilityAlert"];
        }
        NSString *urlString = @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:urlString]];
    }
}


- (void)showOldOSXAlert {
    // FIXME: Should ask Gennadii if the "#ifdef SANDBOXING" should be removed and replaced with "if (![AppController isAppSandboxed]) { return; }"
#ifdef SANDBOXING
    NSOperatingSystemVersion ver = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (ver.majorVersion == 10 && ver.minorVersion <= 13) {
        BOOL suppressAlert = [[NSUserDefaults standardUserDefaults] boolForKey:@"suppressOldOSXAlert"];
        if (!suppressAlert) {
            NSAlert *alert = [NSAlert alertWithMessageText:@"Flycut" defaultButton:@"OK" alternateButton:nil otherButton:nil informativeTextWithFormat:@"Unfortunatly due to some app sandbox security restrictions from Apple Flycut may not correctly function on MacOSX 10.13 or lower. You can download non sandboxed version here: https://github.com/TermiT/Flycut/releases"];
            alert.showsSuppressionButton = YES;
            [NSApp activateIgnoringOtherApps: YES];
            [alert runModal];
            if (alert.suppressionButton.state == NSOnState) {
                [[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:YES]
                                                         forKey:@"suppressOldOSXAlert"];
            }
        }
    }
#endif
}



- (void)awakeFromNib
{
	FlycutLogStartupStage("app-controller.awake.entry");
	FlycutLogStartupStage("preferences.appearance.begin");
	[self buildAppearancesPreferencePanel];
	FlycutLogStartupStage("preferences.appearance.complete");
	FlycutLogStartupStage("preferences.history.begin");
	[self buildHistoryFeaturePreferences];
	FlycutLogStartupStage("preferences.history.complete");
	FlycutLogStartupStage("preferences.recognition.begin");
	[self buildTextRecognitionPreferencePane];
	FlycutLogStartupStage("preferences.recognition.complete");
	FlycutLogStartupStage("preferences.panes.complete");
	[self initializeRecognition];

	// Initialize the FlycutOperator
	FlycutLogStartupStage("operator.init.begin");
	flycutOperator = [[FlycutOperator alloc] init];
	flycutOperator.delegate = self;
	[flycutOperator setClippingsStoreDelegate:self];
	[flycutOperator setFavoritesStoreDelegate:self];
	FlycutLogStartupStage("operator.delegates.complete");
	[flycutOperator awakeFromNibDisplaying:[[NSUserDefaults standardUserDefaults] integerForKey:@"displayNum"]
						 withDisplayLength:[[NSUserDefaults standardUserDefaults] integerForKey:@"displayLen"]
						  withSaveSelector:@selector(savePreferencesOnDict:)
								 forTarget:self];
	FlycutLogStartupStage("operator.load.complete");
	FlycutLogStartupStage("preferences.video.availability.begin");
	[self updateVideoRecognitionPreferences];
	FlycutLogStartupStage("preferences.video.availability.complete");

	// We no longer get autosave from ShortcutRecorder, so let's set the recorder by hand.
	// This follows the operator, which may have just imported the hotkey from an earlier Flycut.
	if ( [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"ShortcutRecorder mainHotkey"] ) {
		[mainRecorder setKeyCombo:SRMakeKeyCombo([[[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"ShortcutRecorder mainHotkey"] objectForKey:@"keyCode"] intValue],
												 [[[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"ShortcutRecorder mainHotkey"] objectForKey:@"modifierFlags"] intValue] )
		];
	};
	NSDictionary *secondHotkey = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"ShortcutRecorder secondHotkey"];
	if ( secondHotkey ) {
		[secondRecorder setKeyCombo:SRMakeKeyCombo([[secondHotkey objectForKey:@"keyCode"] intValue],
												   [[secondHotkey objectForKey:@"modifierFlags"] intValue])];
	}

    [bezel setColor:NO];
    
	// Set up the bezel window
	[self setupBezel:nil];

	// Set up the bezel date formatter
	dateFormat = [[NSDateFormatter alloc] init];
	[dateFormat setDateFormat:@"EEEE, MMMM dd 'at' h:mm a"];

	// Create our pasteboard interface
    jcPasteboard = [NSPasteboard generalPasteboard];
    [jcPasteboard declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    pbCount = [[NSNumber numberWithInt:[jcPasteboard changeCount]] retain];

	// Build the statusbar menu
    statusItem = [[[NSStatusBar systemStatusBar]
            statusItemWithLength:NSVariableStatusItemLength] retain];
    [statusItem setHighlightMode:YES];
    [self switchMenuIconTo: [[NSUserDefaults standardUserDefaults] integerForKey:@"menuIcon"]];
	[statusItem setMenu:jcMenu];
    [jcMenu setDelegate:self];
    // Next to the other way of browsing history, and counted among the base items below like the nib's own.
    historyWindowMenuItem = [[NSMenuItem alloc] initWithTitle:@"History Window…" action:@selector(showHistoryWindow:) keyEquivalent:@""];
    [historyWindowMenuItem setTarget:self];
    NSInteger webHistoryIndex = [jcMenu indexOfItemWithTarget:self andAction:@selector(openWebHistory:)];
    [jcMenu insertItem:historyWindowMenuItem atIndex:webHistoryIndex >= 0 ? webHistoryIndex : [jcMenu numberOfItems]];
    [self updateHistoryWindowMenuItemShortcut];
    // Shown only while images are being read; hidden, it still counts among the base items.
    cancelRecognitionMenuItem = [[NSMenuItem alloc] initWithTitle:@"" action:@selector(cancelTextRecognition:) keyEquivalent:@""];
    [cancelRecognitionMenuItem setTarget:self];
    [cancelRecognitionMenuItem setHidden:YES];
    NSInteger clearIndex = [jcMenu indexOfItemWithTarget:self andAction:@selector(clearClippingList:)];
    [jcMenu insertItem:cancelRecognitionMenuItem atIndex:clearIndex >= 0 ? clearIndex : [jcMenu numberOfItems]];
    jcMenuBaseItemsCount = [[[[jcMenu itemArray] reverseObjectEnumerator] allObjects] count];
    traceFirstMenuOpen = FlycutStartupDiagnosticsEnabled();
    [statusItem setEnabled:YES];
    FlycutLogStartupStage("status-item.configured");

    // If our preferences indicate that we are saving, we may have loaded the dictionary from the
    // saved plist and should update the menu.
	if ( [[NSUserDefaults standardUserDefaults] integerForKey:@"savePreference"] >= 1 ) {
        [self updateMenu];
	}

	// Build our listener timer
	NSDate *oneSecondFromNow = [NSDate dateWithTimeIntervalSinceNow:1.0];
	pollPBTimer = [[NSTimer alloc] initWithFireDate:oneSecondFromNow
										   interval:(1.0)
											 target:self
										   selector:@selector(pollPB:)
										   userInfo:nil
											repeats:YES];
	// Assign it to NSRunLoopCommonModes so that it will still poll while the menu is open.  Using a simple NSTimer scheduledTimerWithTimeInterval: would result in polling that stops while the menu is active.  In the past this was okay but with Universal Clipboard a new clipping an arrive while the user has the menu open.
	[[NSRunLoop currentRunLoop] addTimer:pollPBTimer forMode:NSRunLoopCommonModes];

    // Finish up
	srTransformer = [[[SRKeyCodeTransformer alloc] init] retain];
    pbBlockCount = [[NSNumber numberWithInt:0] retain];
    [pollPBTimer fire];
    
    
    // The load-on-startup check can be really slow, so this will be dispatched out so our thread isn't blocked.
    dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    dispatch_async(queue, ^{
        // FIXME: Should ask Gennadii if the "#ifdef SANDBOXING" should be removed and replaced with "if ([AppController isAppSandboxed])"
#ifdef SANDBOXING
        NSPredicate *predicate = [NSPredicate predicateWithFormat:@"bundleIdentifier == %@", kFlycutHelperId];
        NSArray *helperApp = [[[NSWorkspace sharedWorkspace] runningApplications] filteredArrayUsingPredicate:predicate];
        BOOL helperLaunched = ([helperApp count] != 0);
        [[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:helperLaunched]
                                                            forKey:@"loadOnStartup"];
#else
        if ( @available(macOS 13.0, *) ) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self reconcileLoadOnStartup];
            });
            return;
        }

        // This can take five seconds, perhaps more, so do it in the background instead of holding up opening of the preference panel.
        int checkLoginRegistry = [UKLoginItemRegistry indexForLoginItemWithPath:[[NSBundle mainBundle] bundlePath]];
        if ( checkLoginRegistry >= 1 ) {
            [[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:YES]
                                                     forKey:@"loadOnStartup"];
        } else {
            [[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:NO]
                                                     forKey:@"loadOnStartup"];
        }
#endif
    });
    [self registerOrDeregisterICloudSync];

    // Flycut has no window at launch, so it activates only to show an alert rather than taking focus from whatever the user is doing.
    // Check if the app has Accessibility permission
    FlycutLogStartupStage("launch-alerts.before");
    [self showAccessibilityAlert];
    [self showOldOSXAlert];
    FlycutLogStartupStage("launch-alerts.after");
}

-(void)savePreferencesOnDict:(NSMutableDictionary *)saveDict
{
	[saveDict setObject:[NSNumber numberWithInt:[[NSUserDefaults standardUserDefaults] integerForKey:@"displayLen"]]
				 forKey:@"displayLen"];
	[saveDict setObject:[NSNumber numberWithInt:[[NSUserDefaults standardUserDefaults] integerForKey:@"displayNum"]]
				 forKey:@"displayNum"];
}

// An option-click on the menu icon pauses or resumes recording. [NSApp currentEvent] is only the click when a click
// opened the menu: a menu opened another way (by Accessibility, as a menu-bar manager like uBar does, or again
// after activation) sees whatever event Flycut handled last, such as the option-command-V hotkey, and used to
// pause recording silently. So it takes a mouse-down that has option held down now.
-(BOOL) menuOpenedByOptionClick
{
	NSEventType type = [[NSApp currentEvent] type];
	BOOL click = type == NSEventTypeLeftMouseDown || type == NSEventTypeRightMouseDown || type == NSEventTypeOtherMouseDown;
	return click && ([NSEvent modifierFlags] & NSEventModifierFlagOption);
}

-(void)menuNeedsUpdate:(NSMenu *)menu
{
    [self updateHistoryWindowMenuItemShortcut];
}

-(void)menuWillOpen:(NSMenu *)menu
{
    opensHistoryPanelOnResignActive = NO; // A "History Window…" choice whose hand-back never completed is stale now.
    if ( [self menuOpenedByOptionClick] ) {
        [menu cancelTracking];
        bool disableStore = [self toggleMenuIconDisabled];
        if (!disableStore)
        {
            // Update the pbCount so we don't enable and have it immediately copy the thing the user was trying to avoid.
            // Code copied from pollPB, which is disabled at this point, so the "should be okay" should still be okay.
            
            // Reload pbCount with the current changeCount
            // Probably poor coding technique, but pollPB should be the only thing messing with pbCount, so it should be okay
            [pbCount release];
            pbCount = [[NSNumber numberWithInt:[jcPasteboard changeCount]] retain];
        }
        [flycutOperator setDisableStoreTo:disableStore];
    }
    else
    {
        if ( traceFirstMenuOpen && !reopeningMenuAfterActivation )
            FlycutLogStartupStage("menu.first-open.entry");
        // We need to do a little trick to get the search box functional: the menu is closed, Flycut activated, and the
        // menu reopened. Whether Flycut is active is asked of Flycut itself, never matched by its name: the name test
        // "Flycut" stopped matching once the app was renamed "FlyCut (Dev Nowaker)", so every reopened menu was taken
        // for a first one and cancelled again, every 0.2 s, holding the keyboard focus. And the reopen happens once per
        // open at most, so no state can turn it into a loop again.
        if ( ![NSApp isActive] && !reopeningMenuAfterActivation )
        {
            NSRunningApplication *currApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
            [currentRunningApplication release];
            currentRunningApplication = [currApp isEqual:[NSRunningApplication currentApplication]] ? nil : [currApp retain]; // Remember what app we came from.
            if ( traceFirstMenuOpen )
                FlycutLogStartupStage("menu.first-open.activate");
            [menu cancelTracking]; // Prevent the menu from displaying, since activateIgnoringOtherApps would close it anyway.
            [NSApp activateIgnoringOtherApps: YES]; // Required to make the search field firstResponder any good.
            reopeningMenuAfterActivation = YES;
            [self performSelector:@selector(showMenuAfterActivation) withObject:nil afterDelay:0.2 inModes:[NSArray arrayWithObject:NSRunLoopCommonModes]]; // Because we really do want the menu open.
        }
        else
        {
            if ( traceFirstMenuOpen ) {
                traceFirstMenuOpen = NO;
                FlycutLogStartupStage("menu.first-open.tracking");
            }
            // Flycut is now active, so set the first responder once the menu opens.
            [self performSelector:@selector(activateSearchBox) withObject:nil afterDelay:0.2 inModes:[NSArray arrayWithObject:NSRunLoopCommonModes]];
        }
    }
}

-(void)menuDidClose:(NSMenu *)menu
{
    // The method the menu triggers may clear currentRunningApplication, but that method won't be called until after the menu has closed.  Queue a call to the reactivate method that will come up after the method resulting from the menu.
    [self performSelector:@selector(reactivateCurrentRunningApplication) withObject:nil afterDelay:0.0 inModes:[NSArray arrayWithObject:NSRunLoopCommonModes]];
}

-(void)reactivateCurrentRunningApplication
{
    // Return focus to application that the menu search box stole from.
    if ( nil != currentRunningApplication )
    {
        // But only if the bezel hasn't opened since the menu closed.  This happens if the bezel hotkey is pressed while the menu is open.  The bezel won't display until the menu closes, but will then display.
        if (!isBezelDisplayed)
            [currentRunningApplication activateWithOptions: NSApplicationActivateIgnoringOtherApps];
        // Paste from the bezel in this scenario works fine, so release and forget this resource in both cases.
        [currentRunningApplication release];
        currentRunningApplication = nil;
    }
}

-(bool)toggleMenuIconDisabled
{
    // Toggles the "disabled" look of the menu icon.  Returns if the icon looks disabled or not, allowing the caller to decide if anything is actually being disabled or if they just wanted the icon to be a status display.
    if (nil == statusItemText)
    {
        statusItemText = [statusItem title];
        statusItemImage = [statusItem image];
        [statusItem setTitle: @""];
        [statusItem setImage: [NSImage imageNamed:@"com.generalarcade.flycut.xout.16.png"]];
        [[statusItem button] setToolTip:@"Not recording copies. Option-click to resume."];
        return true;
    }
    else
    {
        statusItemText = nil;
        statusItemImage = nil;
        [[statusItem button] setToolTip:nil];
        [self switchMenuIconTo:(int)[[NSUserDefaults standardUserDefaults] integerForKey:@"menuIcon"]];
    }
    return false;
}

- (void)showMenuAfterActivation
{
    if ( traceFirstMenuOpen )
        FlycutLogStartupStage("menu.first-open.reopen");
    // Tracks the menu until it closes, so the reopened menu's menuWillOpen: still sees the flag.
    [statusItem popUpStatusItemMenu:jcMenu];
    reopeningMenuAfterActivation = NO;
}

- (void)activateSearchBox
{
    menuFirstResponder = [[searchBox window] firstResponder]; // So we can return control to normal menu function if the user presses an arrow key.
    [[searchBox window] makeFirstResponder:searchBox]; // So the search box works.
}

// Opens the window the history hotkey opens, over the app the menu was opened from, so a paste from it lands there.
// Opening the menu activated Flycut (see menuWillOpen:), and the panel closes as soon as it stops being key, so it
// can't open while Flycut is still to give that app back: Flycut gives it back here and opens the panel once it has
// resigned, which is how the hotkey finds things. The hand-back reactivateCurrentRunningApplication would make after
// this action is taken over here.
-(IBAction) showHistoryWindow:(id)sender
{
    NSRunningApplication *previousApplication = [currentRunningApplication autorelease];
    currentRunningApplication = nil;
    opensHistoryPanelOnResignActive = [NSApp isActive] && previousApplication != nil;
    if ( opensHistoryPanelOnResignActive && [previousApplication activateWithOptions:NSApplicationActivateIgnoringOtherApps] )
        return;
    [self showHistoryPanel];
}

- (void)applicationDidResignActive:(NSNotification *)notification
{
    if ( opensHistoryPanelOnResignActive )
        [self showHistoryPanel];
}

// The item shows the shortcut of whichever hotkey opens the history window (main or second, see mainHotkeyOpensBezel),
// read when the menu opens so it follows both preferences. It is a reminder: the hotkey is global and takes the key
// before the menu would.
-(void) updateHistoryWindowMenuItemShortcut
{
    KeyCombo combo = [([self mainHotkeyOpensBezel] ? secondRecorder : mainRecorder) keyCombo];
    NSString *key = combo.code == ShortcutRecorderEmptyCode ? @"" : [self menuKeyEquivalentForKeyCode:combo.code];
    [historyWindowMenuItem setKeyEquivalent:key ?: @""];
    [historyWindowMenuItem setKeyEquivalentModifierMask:[key length] ? combo.flags & NSEventModifierFlagDeviceIndependentFlagsMask : 0];
}

// A menu shows a letter key as its unshifted character and the keys without one as AppKit's function-key characters.
-(NSString *) menuKeyEquivalentForKeyCode:(NSInteger)keyCode
{
    static NSDictionary *specialKeys = nil;
    if ( nil == specialKeys )
        specialKeys = [@{@(kSRKeysF1): @(NSF1FunctionKey), @(kSRKeysF2): @(NSF2FunctionKey), @(kSRKeysF3): @(NSF3FunctionKey),
                         @(kSRKeysF4): @(NSF4FunctionKey), @(kSRKeysF5): @(NSF5FunctionKey), @(kSRKeysF6): @(NSF6FunctionKey),
                         @(kSRKeysF7): @(NSF7FunctionKey), @(kSRKeysF8): @(NSF8FunctionKey), @(kSRKeysF9): @(NSF9FunctionKey),
                         @(kSRKeysF10): @(NSF10FunctionKey), @(kSRKeysF11): @(NSF11FunctionKey), @(kSRKeysF12): @(NSF12FunctionKey),
                         @(kSRKeysF13): @(NSF13FunctionKey), @(kSRKeysF14): @(NSF14FunctionKey), @(kSRKeysF15): @(NSF15FunctionKey),
                         @(kSRKeysF16): @(NSF16FunctionKey), @(kSRKeysF17): @(NSF17FunctionKey), @(kSRKeysF18): @(NSF18FunctionKey),
                         @(kSRKeysF19): @(NSF19FunctionKey),
                         @(kSRKeysSpace): @(' '), @(kSRKeysTabRight): @(NSTabCharacter),
                         @(kSRKeysReturnR2L): @(NSCarriageReturnCharacter), @(kSRKeysReturn): @(NSEnterCharacter),
                         @(kSRKeysEscape): @(0x1B), @(kSRKeysDeleteLeft): @(NSBackspaceCharacter),
                         @(kSRKeysDeleteRight): @(NSDeleteFunctionKey), @(kSRKeysPadClear): @(NSClearLineFunctionKey),
                         @(kSRKeysLeftArrow): @(NSLeftArrowFunctionKey), @(kSRKeysRightArrow): @(NSRightArrowFunctionKey),
                         @(kSRKeysUpArrow): @(NSUpArrowFunctionKey), @(kSRKeysDownArrow): @(NSDownArrowFunctionKey),
                         @(kSRKeysNorthwestArrow): @(NSHomeFunctionKey), @(kSRKeysSoutheastArrow): @(NSEndFunctionKey),
                         @(kSRKeysPageUp): @(NSPageUpFunctionKey), @(kSRKeysPageDown): @(NSPageDownFunctionKey),
                         @(kSRKeysHelp): @(NSHelpFunctionKey)} retain];
    NSNumber *special = [specialKeys objectForKey:@(keyCode)];
    if ( nil == special )
        return [SRCharacterForKeyCodeAndCocoaFlags(keyCode, 0) lowercaseString];
    unichar character = [special unsignedShortValue];
    return [NSString stringWithCharacters:&character length:1];
}

-(IBAction) activateAndOrderFrontStandardAboutPanel:(id)sender
{
    [currentRunningApplication release];
    currentRunningApplication = nil; // So it doesn't get pulled foreground atop the about panel.
    [[NSApplication sharedApplication] activateIgnoringOtherApps:YES];
    [[NSApplication sharedApplication] orderFrontStandardAboutPanel:sender];
}

-(IBAction) setBezelAlpha:(id)sender
{
	// In a masterpiece of poorly-considered design--because I want to eventually 
	// allow users to select from a variety of bezels--I've decided to create the
	// bezel programatically, meaning that I have to go through AppController as
	// a cutout to allow the user interface to interact w/the bezel.
	[bezel setAlpha:[sender floatValue]];
}

-(IBAction) setBezelWidth:(id)sender
{
    NSSize bezelSize = NSMakeSize([sender floatValue], bezel.frame.size.height);
	NSRect windowFrame = NSMakeRect( 0, 0, bezelSize.width, bezelSize.height);
	[bezel setFrame:windowFrame display:NO];
    [bezel trueCenter];
}

-(IBAction) setBezelHeight:(id)sender
{
    NSSize bezelSize = NSMakeSize(bezel.frame.size.width, [sender floatValue]);
	NSRect windowFrame = NSMakeRect( 0, 0, bezelSize.width, bezelSize.height);
	[bezel setFrame:windowFrame display:NO];
    [bezel trueCenter];
}

-(IBAction) setupBezel:(id)sender
{
    NSRect windowFrame = NSMakeRect(0, 0,
                                    [[NSUserDefaults standardUserDefaults] floatForKey:@"bezelWidth"],
                                    [[NSUserDefaults standardUserDefaults] floatForKey:@"bezelHeight"]);
    bezel = [[BezelWindow alloc] initWithContentRect:windowFrame
                                           styleMask:NSBorderlessWindowMask
                                             backing:NSBackingStoreBuffered
                                               defer:NO
                                          showSource:[[NSUserDefaults standardUserDefaults] boolForKey:@"displayClippingSource"]];

    [bezel trueCenter];
    [bezel setDelegate:self];
}

-(IBAction) switchMenuIcon:(id)sender
{
    [self switchMenuIconTo: [sender indexOfSelectedItem]];
}

-(void) switchMenuIconTo:(int)number
{
    if (number == 1 ) {
        [statusItem setTitle:@""];
        [statusItem setImage:[NSImage imageNamed:@"com.generalarcade.flycut.black.16.png"]];
    } else if (number == 2 ) {
        [statusItem setImage:nil];
        [self setStatusItemGlyph:0x2704];
    } else if ( number == 3 ) {
        [statusItem setImage:nil];
        [self setStatusItemGlyph:0x2702];
    } else {
        [statusItem setTitle:@""];
        [statusItem setImage:[NSImage imageNamed:@"com.generalarcade.flycut.16.png"]];
    }
}

// The scissors glyphs take the build's FlycutScissorsColor (hex RGB in Info.plist), so one build of Flycut can be
// told apart from another in the menu bar; without one they keep the menu bar's own text color.
-(void) setStatusItemGlyph:(unichar)glyph
{
	NSString *title = [NSString stringWithCharacters:&glyph length:1];
	NSString *hex = [[[NSBundle mainBundle] objectForInfoDictionaryKey:@"FlycutScissorsColor"] description];
	unsigned int rgb = 0;
	if ( [hex length] != 6 || ![[NSScanner scannerWithString:hex] scanHexInt:&rgb] ) {
		[statusItem setTitle:title];
		return;
	}
	NSColor *color = [NSColor colorWithSRGBRed:((rgb >> 16) & 0xFF) / 255.0 green:((rgb >> 8) & 0xFF) / 255.0 blue:(rgb & 0xFF) / 255.0 alpha:1];
	NSDictionary *attributes = @{NSForegroundColorAttributeName: color, NSFontAttributeName: [NSFont menuBarFontOfSize:0]};
	[[statusItem button] setAttributedTitle:[[[NSAttributedString alloc] initWithString:title attributes:attributes] autorelease]];
}

-(NSDictionary*) checkPreferencesChanges:(NSDictionary*)changes
{
	if ( [changes valueForKey:@"rememberNum"] )
		[self checkRememberNumPref:[[NSUserDefaults standardUserDefaults] integerForKey:@"rememberNum"]
				   forPrimaryStore:YES];
	if ( [changes valueForKey:@"favoritesRememberNum"] )
		[self checkFavoritesRememberNumPref:[[NSUserDefaults standardUserDefaults] integerForKey:@"favoritesRememberNum"]];
	return nil;
}

-(IBAction) setRememberNumPref:(id)sender
{
	[self checkRememberNumPref:[sender intValue] forPrimaryStore:YES];
}

-(int) checkRememberNumPref:(int)newRemember forPrimaryStore:(BOOL) isPrimaryStore
{
	int oldRemember = [flycutOperator rememberNum];
	int setRemember = [flycutOperator setRememberNum:newRemember forPrimaryStore:isPrimaryStore];

	if ( isPrimaryStore )
	{
		if ( setRemember == oldRemember )
		{
			[self updateMenu];
		}
		else if ( setRemember < oldRemember )
		{
			// Trim down the number displayed in the menu if it is greater than the new
			// number to remember.
			if ( isPrimaryStore ) {
				if ( setRemember < [[NSUserDefaults standardUserDefaults] integerForKey:@"displayNum"] ) {
					[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithInt:setRemember]
															 forKey:@"displayNum"];
					[self updateMenu];
				}
			}
		}
	}
}

-(IBAction) setHistoryRetentionPref:(id)sender
{
	[self checkRememberNumPref:[[NSUserDefaults standardUserDefaults] integerForKey:@"rememberNum"] forPrimaryStore:YES];
	[flycutOperator pruneExpiredClippings];
	[flycutOperator enforceBinaryLimit];
	[self updateMenu];
}

-(IBAction) setFavoritesRememberNumPref:(id)sender
{
	[self checkFavoritesRememberNumPref:[sender intValue]];
}

-(void) checkFavoritesRememberNumPref:(int)newRemember
{
	[flycutOperator switchToFavoritesStore];
	[self checkRememberNumPref:newRemember forPrimaryStore:NO];
	[flycutOperator restoreStashedStore];
}

-(IBAction) setDisplayNumPref:(id)sender
{
	[self updateMenu];
}

-(NSTextField*) preferencePanelSliderLabelForText:(NSString*)text aligned:(NSTextAlignment)alignment andFrame:(NSRect)frame
{
	NSTextField *newLabel = [[NSTextField alloc] initWithFrame:frame];
	newLabel.editable = NO;
	[newLabel setAlignment:alignment];
	[newLabel setBordered:NO];
	[newLabel setDrawsBackground:NO];
	[newLabel setFont:[NSFont labelFontOfSize:10]];
	[newLabel setStringValue:text];
	return newLabel;
}

-(NSBox*) preferencePanelSliderRowForText:(NSString*)title withTicks:(int)ticks minText:(NSString*)minText maxText:(NSString*)maxText minValue:(double)min maxValue:(double)max frameMaxY:(int)frameMaxY binding:(NSString*)keyPath action:(SEL)action
{
	NSRect panelFrame = [appearancePanel frame];

	if ( frameMaxY < 0 )
		frameMaxY = panelFrame.size.height-8;

	int height = 63;

	NSBox *newRow = [[NSBox alloc] initWithFrame:NSMakeRect(0, frameMaxY-height, panelFrame.size.width-10, height)];
	[newRow setTitlePosition:NSNoTitle];
	[newRow setBorderType:NSNoBorder];

	[newRow addSubview:[self preferencePanelSliderLabelForText:title aligned:NSNaturalTextAlignment andFrame:NSMakeRect(8, 25, 100, 25)]];

	[newRow addSubview:[self preferencePanelSliderLabelForText:minText aligned:NSLeftTextAlignment andFrame:NSMakeRect(113, 0, 151, 25)]];
	[newRow addSubview:[self preferencePanelSliderLabelForText:maxText aligned:NSRightTextAlignment andFrame:NSMakeRect(109+310-151-4, 0, 151, 25)]];

	NSSlider *newControl = [[NSSlider alloc] initWithFrame:NSMakeRect(109, 29, 310, 25)];

	newControl.numberOfTickMarks=ticks;
	[newControl setMinValue:min];
	[newControl setMaxValue:max];

	[self setBinding:@"value" forKey:keyPath andOrAction:action on:newControl];

	[newRow addSubview:newControl];

	return newRow;
}

-(NSBox*) preferencePanelPopUpRowForText:(NSString*)title items:(NSArray*)items frameMaxY:(int)frameMaxY binding:(NSString*)keyPath action:(SEL)action
{
	NSRect panelFrame = [appearancePanel frame];

	if ( frameMaxY < 0 )
		frameMaxY = panelFrame.size.height-8;

	int height = 40;

	NSBox *newRow = [[NSBox alloc] initWithFrame:NSMakeRect(0, frameMaxY-height+5, panelFrame.size.width-10, height)];
	[newRow setTitlePosition:NSNoTitle];
	[newRow setBorderType:NSNoBorder];

	[newRow addSubview:[self preferencePanelSliderLabelForText:title aligned:NSNaturalTextAlignment andFrame:NSMakeRect(8, -2, 100, 25)]];

	NSPopUpButton *newControl = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(109, 4, 150, 25) pullsDown:NO];

	[newControl addItemsWithTitles:items];

	[self setBinding:@"selectedIndex" forKey:keyPath andOrAction:action on:newControl];

	[newRow addSubview:newControl];

	return newRow;
}

-(NSBox*) preferencePanelCheckboxRowForText:(NSString*)title frameMaxY:(int)frameMaxY binding:(NSString*)keyPath action:(SEL)action
{
	NSRect panelFrame = [appearancePanel frame];

	if ( frameMaxY < 0 )
		frameMaxY = panelFrame.size.height-8;

	int height = 40;

	NSBox *newRow = [[NSBox alloc] initWithFrame:NSMakeRect(0, frameMaxY-height+5, panelFrame.size.width-10, height)];
	[newRow setTitlePosition:NSNoTitle];
	[newRow setBorderType:NSNoBorder];

	NSButton *newControl = [[NSButton alloc] initWithFrame:NSMakeRect(8, 4, panelFrame.size.width-20, 25)];

	[newControl setButtonType:NSSwitchButton];
	[newControl setTitle:title];

	[self setBinding:@"value" forKey:keyPath andOrAction:action on:newControl];

	[newRow addSubview:newControl];

	return newRow;
}

-(void)setBinding:(NSString*)binding forKey:(NSString*)keyPath andOrAction:(SEL)action on:(NSControl*)newControl
{
	if ( keyPath )
		[newControl bind:binding
			toObject:[NSUserDefaults standardUserDefaults]
		 withKeyPath:keyPath
			 options:[NSDictionary dictionaryWithObject:[NSNumber numberWithBool:YES]
												 forKey:@"NSContinuouslyUpdatesValue"]];
	if ( nil != action )
	{
		[newControl setTarget:self];
		[newControl setAction:action];
	}
}

-(void) buildAppearancesPreferencePanel
{
	NSRect screenFrame = [[NSScreen mainScreen] frame];

	int nextYMax = -1;
	NSView *row = [self preferencePanelSliderRowForText:@"Bezel transparency"
											 withTicks:16
											   minText:@"Lighter"
											   maxText:@"Darker"
											  minValue:0.1
											  maxValue:0.9
											 frameMaxY:nextYMax
											   binding:@"bezelAlpha"
												action:@selector(setBezelAlpha:)];
	[appearancePanel addSubview:row];
	nextYMax = row.frame.origin.y;

	row = [self preferencePanelSliderRowForText:@"Bezel width"
									  withTicks:50
										minText:@"Smaller"
										maxText:@"Bigger"
									   minValue:200
									   maxValue:screenFrame.size.width
									  frameMaxY:nextYMax
										binding:@"bezelWidth"
										 action:@selector(setBezelWidth:)];
	[appearancePanel addSubview:row];
	nextYMax = row.frame.origin.y;

	row = [self preferencePanelSliderRowForText:@"Bezel height"
									  withTicks:50
										minText:@"Smaller"
										maxText:@"Bigger"
									   minValue:200
									   maxValue:screenFrame.size.height
									  frameMaxY:nextYMax
										binding:@"bezelHeight"
										 action:@selector(setBezelHeight:)];
	[appearancePanel addSubview:row];
	nextYMax = row.frame.origin.y;

	row = [self preferencePanelPopUpRowForText:@"Menu item icon"
										 items:[NSArray arrayWithObjects:
												@"Flycut icon",
												@"Black Flycut icon",
												@"White scissors",
												@"Black scissors",nil]
									 frameMaxY:nextYMax
									   binding:@"menuIcon"
										action:@selector(switchMenuIcon:)];
	[appearancePanel addSubview:row];
	nextYMax = row.frame.origin.y;

//	row = [self preferencePanelCheckboxRowForText:@"Animate bezel appearance"
//										frameMaxY:nextYMax
//										  binding:@"popUpAnimation"
//										   action:nil];
//	[appearancePanel addSubview:row];
//	nextYMax = row.frame.origin.y;

    row = [self preferencePanelCheckboxRowForText:@"Show clipping source app and time"
                                        frameMaxY:nextYMax
                                          binding:@"displayClippingSource"
                                           action:@selector(setupBezel:)];
    [appearancePanel addSubview:row];
    nextYMax = row.frame.origin.y;
#ifdef SANDBOXING
    // Hide the Save Clippings preferences. These work fine when sandboxed. They just save to somwehere under ~/Library/Containers. If SANDBOXING isn't set, automatic saving of forgotten clippings will go somewhere under ~/Library/Containers while manual saving (s or S in the bezel) will open an NSSavePanel to prompt the user to pick.
    forgottenItemLabel.hidden = YES;
    forgottenClippingsCheckbox.hidden = YES;
    forgottenFavoritesCheckbox.hidden = YES;
    savingSectionLabel.hidden = YES;
    saveToLocationButton.hidden = YES;
    autoSaveToLocationButton.hidden = YES;
    saveFromBezelToLabel.hidden = YES;
#endif
#if !FLYCUT_CLOUDKIT_ENABLED
    [self hideICloudSyncPreferencesIn:[prefsPanel contentView]];
#endif
    if ([AppController isAppSandboxed]) {
        // Saving to a prior-selected location while sandboxed would be unpleasant, so these really should be disabled always when sandboxed but can still show where the saves happen so the user knows what to expect.
        saveToLocationButton.enabled = NO;
        [saveToLocationButton setTitle:@"Ask User"];
        autoSaveToLocationButton.enabled = NO;
        [autoSaveToLocationButton setTitle:@"App Sandbox"];
    }
}

// The iCloud Sync label and checkboxes have no outlets, so they are found by their title and bindings.
-(void) hideICloudSyncPreferencesIn:(NSView*)view
{
	for ( NSView *subview in [view subviews] ) {
		NSString *boundKeyPath = [[subview infoForBinding:@"value"] objectForKey:NSObservedKeyPathKey];
		BOOL isSyncCheckbox = [boundKeyPath hasSuffix:@"ViaICloud"];
		BOOL isSyncLabel = [subview isKindOfClass:[NSTextField class]] && [[(NSTextField*)subview stringValue] isEqualToString:@"iCloud Sync:"];
		if ( isSyncCheckbox || isSyncLabel )
			subview.hidden = YES;
		else
			[self hideICloudSyncPreferencesIn:subview];
	}
}

-(void) buildHistoryFeaturePreferences
{
	NSView *pane = nil;
	for ( NSView *view in [[prefsPanel contentView] subviews] ) {
		if ( ![view isKindOfClass:[NSTabView class]] )
			continue;
		for ( NSTabViewItem *tab in [(NSTabView *)view tabViewItems] )
			if ( [[tab identifier] isEqual:@"clock.arrow.circlepath"] )
				pane = [tab view];
	}
	NSArray *titles = @[@"Offer server archive search", @"Allow temporary credential reveal", @"Enable Remove Everywhere",
						@"Merge Universal Clipboard copies", @"Show start of masked credentials", @"Mask sign-in links"];
	NSArray *keys = @[FlycutOfferArchiveSearch, FlycutAllowCredentialReveal, FlycutAllowRemoveEverywhere, FlycutMergeRelayedCopies,
					  FlycutShowCredentialStart, FlycutMaskSignInLinks];
	[[FlycutCredentialClassifier sharedClassifier] setShowsCredentialStart:[[NSUserDefaults standardUserDefaults] boolForKey:FlycutShowCredentialStart]];
	[[FlycutCredentialClassifier sharedClassifier] setRecognizesSignInLinks:[[NSUserDefaults standardUserDefaults] boolForKey:FlycutMaskSignInLinks]];
	NSMutableArray *switches = [NSMutableArray array];
	for ( NSUInteger i = 0; i < [keys count]; i++ ) {
		NSButton *button = [[[NSButton alloc] initWithFrame:NSZeroRect] autorelease];
		[button setButtonType:NSSwitchButton];
		[button setTitle:[titles objectAtIndex:i]];
		[button setIdentifier:[keys objectAtIndex:i]];
		[self setBinding:@"value" forKey:[keys objectAtIndex:i] andOrAction:@selector(historyFeaturePreferenceChanged:) on:button];
		if ( [[keys objectAtIndex:i] isEqual:FlycutMaskSignInLinks] )
			[button setToolTip:@"An address with a long random sign-in value, such as code= or session=, is masked and sealed in sync. "
				@"Turning it off doesn't unmask what was already recognized; use Not a Credential for that."];
		[switches addObject:button];
	}
	[self applyMinimumRandomPasswordLength];
	[switches addObject:[self minimumRandomPasswordLengthControl]];
	[UKPrefsPanel addRowsOfViews:switches belowBox:[[pane subviews] firstObject]];
}

-(NSView *) minimumRandomPasswordLengthControl
{
	NSString *help = @"Random letters and digits of at least this many characters are treated as a password: masked, and sealed in sync. "
		@"Raising it doesn't unmask what was already recognized; use Not a Credential for that.";
	NSView *cell = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 232, 18)] autorelease];
	NSTextField *label = [NSTextField labelWithString:@"Shortest random password"];
	[label setFrame:NSMakeRect(2, 1, 170, 17)];
	[label setToolTip:help];
	NSTextField *field = [[[NSTextField alloc] initWithFrame:NSMakeRect(174, -1, 40, 21)] autorelease];
	NSNumberFormatter *formatter = [[[NSNumberFormatter alloc] init] autorelease];
	[formatter setAllowsFloats:NO];
	[field setFormatter:formatter];
	[field setIntegerValue:[[FlycutCredentialClassifier sharedClassifier] minimumRandomLength]];
	[field setToolTip:help];
	// Not bound: a binding would apply each digit as it is typed, and what a short minimum recognizes is remembered.
	[[field cell] setSendsActionOnEndEditing:YES];
	[field setTarget:self];
	[field setAction:@selector(minimumRandomPasswordLengthChanged:)];
	[cell addSubview:label];
	[cell addSubview:field];
	return cell;
}

-(void) applyMinimumRandomPasswordLength
{
	NSInteger chosen = [[NSUserDefaults standardUserDefaults] integerForKey:FlycutMinimumRandomPasswordLength];
	[[FlycutCredentialClassifier sharedClassifier] setMinimumRandomLength:chosen > 0
		? MIN(MAX(chosen, MinimumRandomPasswordLengthFloor), MinimumRandomPasswordLengthCeiling) : 0];
}

-(IBAction) minimumRandomPasswordLengthChanged:(NSTextField *)sender
{
	FlycutCredentialClassifier *classifier = [FlycutCredentialClassifier sharedClassifier];
	NSInteger chosen = [sender integerValue];
	if ( chosen > 0 && chosen != (NSInteger)[classifier minimumRandomLength] ) {
		[[NSUserDefaults standardUserDefaults] setInteger:MIN(MAX(chosen, MinimumRandomPasswordLengthFloor), MinimumRandomPasswordLengthCeiling)
												   forKey:FlycutMinimumRandomPasswordLength];
		[self applyMinimumRandomPasswordLength];
		[self updateMenu];
		[historyPanel historyPreferencesChanged];
	}
	[sender setIntegerValue:[classifier minimumRandomLength]];
}

-(IBAction) historyFeaturePreferenceChanged:(NSButton *)sender
{
	if ( [[sender identifier] isEqual:FlycutAllowRemoveEverywhere] && [sender state] == NSControlStateValueOff )
		historyRemovalGeneration++;
	if ( [[sender identifier] isEqual:FlycutShowCredentialStart] )
		[[FlycutCredentialClassifier sharedClassifier] setShowsCredentialStart:[sender state] == NSControlStateValueOn];
	if ( [[sender identifier] isEqual:FlycutMaskSignInLinks] ) {
		[[FlycutCredentialClassifier sharedClassifier] setRecognizesSignInLinks:[sender state] == NSControlStateValueOn];
		[self updateMenu];
	}
	[historyPanel historyPreferencesChanged];
}

-(NSBox*) preferencePanelTextFieldRowForText:(NSString*)title placeholder:(NSString*)placeholder frameMaxY:(int)frameMaxY binding:(NSString*)keyPath action:(SEL)action
{
	NSRect panelFrame = [appearancePanel frame];
	int height = 40;
	NSBox *newRow = [[[NSBox alloc] initWithFrame:NSMakeRect(0, frameMaxY-height+5, panelFrame.size.width-10, height)] autorelease];
	[newRow setTitlePosition:NSNoTitle];
	[newRow setBorderType:NSNoBorder];
	[newRow addSubview:[[self preferencePanelSliderLabelForText:title aligned:NSTextAlignmentNatural andFrame:NSMakeRect(8, -2, 100, 25)] autorelease]];
	NSTextField *newControl = [[[NSTextField alloc] initWithFrame:NSMakeRect(109, 6, 300, 22)] autorelease];
	[newControl setPlaceholderString:placeholder];
	[self setBinding:@"value" forKey:keyPath andOrAction:action on:newControl];
	[newRow addSubview:newControl];
	return newRow;
}

// The control a preference row was built around: the last view added to it.
-(NSControl*) controlOfPreferenceRow:(NSBox*)row
{
	NSArray *views = [[[row contentView] subviews] count] ? [[row contentView] subviews] : [row subviews];
	return [views lastObject];
}

// A pane of its own, added to the Preferences tabs before Acknowledgements. UKPrefsPanel turns the tabs into
// the toolbar when the nib loads, which may happen before this runs, so it is asked to do that again.
-(void) buildTextRecognitionPreferencePane
{
	FlycutLogStartupStage("preferences.recognition.find-tabs.begin");
	NSTabView *tabs = nil;
	for ( NSView *view in [[prefsPanel contentView] subviews] )
		if ( [view isKindOfClass:[NSTabView class]] )
			tabs = (NSTabView *)view;
	if ( !tabs || [tabs numberOfTabViewItems] == 0 ) {
		FlycutLogStartupStage("preferences.recognition.find-tabs.skipped");
		return;
	}
	FlycutLogStartupStage("preferences.recognition.find-tabs.complete");

	FlycutLogStartupStage("preferences.image.helper.begin");
	NSString *unavailable = nil;
	if ( @available(macOS 10.15, *) ) {
		if ( ![self textRecognitionHelperPath] )
			unavailable = @"This copy of Flycut is missing its text recognition helper, so images aren't read.";
	} else {
		unavailable = @"Reading text in images needs macOS 10.15 or later.";
	}
	FlycutLogStartupStage("preferences.image.helper.complete");

	FlycutLogStartupStage("preferences.image.controls.begin");
	int paneHeight = 250;
	NSRect paneFrame = [[[tabs tabViewItemAtIndex:0] view] frame];
	NSBox *pane = [[[NSBox alloc] initWithFrame:NSMakeRect(0, paneFrame.size.height - paneHeight, [appearancePanel frame].size.width, paneHeight)] autorelease];
	[pane setTitlePosition:NSNoTitle];
	[pane setBorderType:NSNoBorder];
	[pane setAutoresizingMask:NSViewMinYMargin];

	int nextYMax = paneHeight - 8;
	NSMutableArray *dependentControls = [NSMutableArray array];
	NSBox *row = [self preferencePanelCheckboxRowForText:@"Read text in copied images and add it to their clippings"
											   frameMaxY:nextYMax binding:@"recognizeImageText" action:@selector(toggleTextRecognition:)];
	NSControl *mainSwitch = [self controlOfPreferenceRow:row];
	[pane addSubview:row];
	nextYMax = row.frame.origin.y;

	row = [self preferencePanelPopUpRowForText:@"Accuracy" items:@[@"Accurate", @"Fast"]
									 frameMaxY:nextYMax binding:@"textRecognitionLevel" action:nil];
	[dependentControls addObject:[self controlOfPreferenceRow:row]];
	[pane addSubview:row];
	nextYMax = row.frame.origin.y;

	row = [self preferencePanelTextFieldRowForText:@"Languages" placeholder:DefaultTextRecognitionLanguages
										 frameMaxY:nextYMax binding:@"textRecognitionLanguages" action:@selector(setTextRecognitionLanguages:)];
	[dependentControls addObject:[self controlOfPreferenceRow:row]];
	[pane addSubview:row];
	nextYMax = row.frame.origin.y;

	row = [self preferencePanelCheckboxRowForText:@"Pulse the menu bar icon while reading"
										frameMaxY:nextYMax binding:@"animateIconWhileRecognizing" action:@selector(setTextRecognitionAnimation:)];
	[dependentControls addObject:[self controlOfPreferenceRow:row]];
	[pane addSubview:row];
	nextYMax = row.frame.origin.y;

	row = [self preferencePanelCheckboxRowForText:@"Also put the text on the clipboard, next to the image"
										frameMaxY:nextYMax binding:@"addRecognizedTextToClipboard" action:nil];
	[dependentControls addObject:[self controlOfPreferenceRow:row]];
	[pane addSubview:row];
	nextYMax = row.frame.origin.y;

	NSString *note = unavailable ?: @"macOS reads the text on this Mac; nothing is sent anywhere. Languages are codes such as en-US or pl-PL, most important first. Cancel Text Recognition in the Flycut menu stops it.";
	NSTextField *noteLabel = [NSTextField wrappingLabelWithString:note];
	[noteLabel setFont:[NSFont labelFontOfSize:[NSFont smallSystemFontSize]]];
	[noteLabel setTextColor:[NSColor secondaryLabelColor]];
	[noteLabel setFrame:NSMakeRect(10, nextYMax - 52, [pane frame].size.width - 30, 44)];
	[pane addSubview:noteLabel];
	FlycutLogStartupStage("preferences.image.controls.complete");

	FlycutLogStartupStage("preferences.image.enabled-state.begin");
	if ( unavailable ) {
		[mainSwitch setEnabled:NO];
		for ( NSControl *control in dependentControls )
			[control setEnabled:NO];
	} else {
		[[dependentControls lastObject] bind:@"enabled" toObject:[NSUserDefaults standardUserDefaults] withKeyPath:@"recognizeImageText" options:nil];
	}
	FlycutLogStartupStage("preferences.image.enabled-state.complete");

	FlycutLogStartupStage("preferences.image.tab.begin");
	NSView *view = [[[NSView alloc] initWithFrame:paneFrame] autorelease];
	[view addSubview:pane];
	NSTabViewItem *item = [[[NSTabViewItem alloc] initWithIdentifier:@"text.viewfinder"] autorelease];
	[item setLabel:@"Text Recognition"];
	[item setView:view];
	[tabs insertTabViewItem:item atIndex:[tabs numberOfTabViewItems] - 1];
	FlycutLogStartupStage("preferences.image.tab.complete");
	FlycutLogStartupStage("preferences.video.pane.begin");
	[self addVideoRecognitionPreferencesToTabs:tabs frame:paneFrame];
	FlycutLogStartupStage("preferences.video.pane.complete");

	FlycutLogStartupStage("preferences.toolbar.delegate-lookup.begin");
	id switcher = [[prefsPanel toolbar] delegate];
	FlycutLogStartupStage("preferences.toolbar.delegate-lookup.complete");
	if ( [switcher isKindOfClass:[UKPrefsPanel class]] ) {
		FlycutLogStartupStage("preferences.toolbar.detach.begin");
		[prefsPanel setToolbar:nil];
		FlycutLogStartupStage("preferences.toolbar.detach.complete");
		FlycutLogStartupStage("preferences.toolbar.remap.begin");
		[switcher mapTabsToToolbar];
		FlycutLogStartupStage("preferences.toolbar.remap.complete");
	}
}

static NSArray *VideoRecognitionPresetTitles(const NSUInteger *values, NSString *suffix)
{
	NSMutableArray *titles = [NSMutableArray arrayWithCapacity:VideoRecognitionPresetCount];
	for ( NSUInteger i = 0; i < VideoRecognitionPresetCount; i++ )
		[titles addObject:[NSString stringWithFormat:@"%lu%@", (unsigned long)values[i], suffix]];
	return titles;
}

-(void) addVideoRecognitionPreferencesToTabs:(NSTabView *)tabs frame:(NSRect)paneFrame
{
	FlycutLogStartupStage("preferences.video.container.begin");
	int paneHeight = 250;
	NSBox *pane = [[[NSBox alloc] initWithFrame:NSMakeRect(0, paneFrame.size.height - paneHeight, [appearancePanel frame].size.width, paneHeight)] autorelease];
	[pane setTitlePosition:NSNoTitle];
	[pane setBorderType:NSNoBorder];
	[pane setAutoresizingMask:NSViewMinYMargin];
	FlycutLogStartupStage("preferences.video.container.complete");

	FlycutLogStartupStage("preferences.video.toggle.begin");
	NSBox *row = [self preferencePanelCheckboxRowForText:@"Read text in copied MOV and MP4 videos"
											   frameMaxY:paneHeight - 8 binding:nil action:@selector(toggleVideoRecognition:)];
	videoRecognitionSwitch = (NSButton *)[self controlOfPreferenceRow:row];
	[pane addSubview:row];
	FlycutLogStartupStage("preferences.video.toggle.complete");
	FlycutLogStartupStage("preferences.video.duration.begin");
	row = [self preferencePanelPopUpRowForText:@"Scan duration" items:VideoRecognitionPresetTitles(VideoRecognitionDurations, @" seconds")
									 frameMaxY:row.frame.origin.y binding:@"videoRecognitionDurationIndex" action:nil];
	videoDurationControl = [self controlOfPreferenceRow:row];
	[pane addSubview:row];
	FlycutLogStartupStage("preferences.video.duration.complete");
	FlycutLogStartupStage("preferences.video.frame-limit.begin");
	row = [self preferencePanelPopUpRowForText:@"Frame limit" items:VideoRecognitionPresetTitles(VideoRecognitionFrameLimits, @" frames")
									 frameMaxY:row.frame.origin.y binding:@"videoRecognitionFrameLimitIndex" action:nil];
	videoFrameLimitControl = [self controlOfPreferenceRow:row];
	[pane addSubview:row];
	FlycutLogStartupStage("preferences.video.frame-limit.complete");
	FlycutLogStartupStage("preferences.video.decoder-field.begin");
	row = [self preferencePanelTextFieldRowForText:@"Decoder path" placeholder:@"/absolute/path/to/ffmpeg"
										 frameMaxY:row.frame.origin.y binding:nil action:@selector(setVideoDecoderPath:)];
	NSTextField *path = (NSTextField *)[self controlOfPreferenceRow:row];
	FlycutLogStartupStage("preferences.video.decoder-field.complete");
	FlycutLogStartupStage("preferences.video.decoder-default.begin");
	NSString *configuredDecoder = [[NSUserDefaults standardUserDefaults] stringForKey:@"videoRecognitionDecoderPath"];
	FlycutLogStartupStage("preferences.video.decoder-default.complete");
	FlycutLogStartupStage("preferences.video.decoder-display.begin");
	[path setStringValue:configuredDecoder ?: @""];
	FlycutLogStartupStage("preferences.video.decoder-display.complete");
	FlycutLogStartupStage("preferences.video.decoder-attach.begin");
	[pane addSubview:row];
	FlycutLogStartupStage("preferences.video.decoder-attach.complete");

	FlycutLogStartupStage("preferences.video.labels.begin");
	videoRecognitionStatus = [NSTextField wrappingLabelWithString:@""];
	[videoRecognitionStatus setFont:[NSFont labelFontOfSize:[NSFont smallSystemFontSize]]];
	[videoRecognitionStatus setTextColor:[NSColor secondaryLabelColor]];
	[videoRecognitionStatus setFrame:NSMakeRect(10, row.frame.origin.y - 45, pane.frame.size.width - 30, 36)];
	[pane addSubview:videoRecognitionStatus];
	NSTextField *note = [NSTextField wrappingLabelWithString:@"Text goes into history, not the live clipboard. Videos use the accuracy and languages in Text Recognition. Only enter the path to FFmpeg you trust."];
	[note setFont:[NSFont labelFontOfSize:[NSFont smallSystemFontSize]]];
	[note setTextColor:[NSColor secondaryLabelColor]];
	[note setFrame:NSMakeRect(10, 8, pane.frame.size.width - 30, 44)];
	[pane addSubview:note];
	FlycutLogStartupStage("preferences.video.labels.complete");

	FlycutLogStartupStage("preferences.video.tab.begin");
	NSView *view = [[[NSView alloc] initWithFrame:paneFrame] autorelease];
	[view addSubview:pane];
	NSTabViewItem *item = [[[NSTabViewItem alloc] initWithIdentifier:@"film"] autorelease];
	[item setLabel:@"Video OCR"];
	[item setView:view];
	FlycutLogStartupStage("preferences.video.tab.complete");
	FlycutLogStartupStage("preferences.video.tab-insert.begin");
	[tabs insertTabViewItem:item atIndex:[tabs numberOfTabViewItems] - 1];
	FlycutLogStartupStage("preferences.video.tab-insert.complete");
}

-(IBAction) showPreferencePanel:(id)sender
{
    [currentRunningApplication release];
    currentRunningApplication = nil; // So it doesn't get pulled foreground atop the preference panel.
	if ([prefsPanel respondsToSelector:@selector(setCollectionBehavior:)])
		[prefsPanel setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces];
	[NSApp activateIgnoringOtherApps: YES];
	[prefsPanel makeKeyAndOrderFront:self];
	NSString *fileRoot = [[NSBundle mainBundle] pathForResource:@"acknowledgements" ofType:@"txt"];
	NSString *contents = [NSString stringWithContentsOfFile:fileRoot
												   encoding:NSUTF8StringEncoding
													  error:NULL];
	[acknowledgementsView setString:contents];
	if (![AppController isAppSandboxed]) {
		NSURL* saveToLocation = [[NSUserDefaults standardUserDefaults] URLForKey:@"saveToLocation"];
		if (saveToLocation) {
			[saveToLocationButton setTitle:[saveToLocation lastPathComponent]];
		}
		NSURL* autoSaveToLocation = [[NSUserDefaults standardUserDefaults] URLForKey:@"autoSaveToLocation"];
		if (autoSaveToLocation) {
			[autoSaveToLocationButton setTitle:[autoSaveToLocation lastPathComponent]];
		}
	}
	[flycutOperator willShowPreferences];
	[self showSyncServerToken];
	[self updateSyncLabels];
	[self updateVideoRecognitionPreferences];
}

-(void) updateSyncLabels
{
	NSString *folder = [[NSUserDefaults standardUserDefaults] stringForKey:@"syncFolderPath"];
	[syncFolderLabel setStringValue:[folder length] ? [folder stringByAbbreviatingWithTildeInPath] : @"No folder chosen"];
	[syncStatusLabel setStringValue:[flycutOperator syncStatus]];
	// A server problem can show up any time, so the status keeps itself current while it can be seen.
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(updateSyncLabels) object:nil];
	if ( [prefsPanel isVisible] )
		[self performSelector:@selector(updateSyncLabels) withObject:nil afterDelay:2];
}

-(void) showSyncServerToken
{
	// A token read from a file is changed in that file, so the field only says where it comes from.
	NSString *file = [FlycutServerMirror tokenFilePath];
	[syncServerTokenField setEnabled:nil == file];
	if ( file ) {
		[syncServerTokenField setPlaceholderString:[NSString stringWithFormat:@"From %@", [file stringByAbbreviatingWithTildeInPath]]];
		[syncServerTokenField setStringValue:@""];
		return;
	}
	NSURL *server = [NSURL URLWithString:[[NSUserDefaults standardUserDefaults] stringForKey:@"syncServerURL"] ?: @""];
	[syncServerTokenField setStringValue:[FlycutServerMirror tokenForServerURL:server] ?: @""];
}

-(IBAction) toggleFolderSync:(id)sender
{
	BOOL enabled = [[NSUserDefaults standardUserDefaults] boolForKey:@"syncFolderEnabled"];
	if ( enabled )
		[[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"syncServerEnabled"];
	if ( enabled && [[[NSUserDefaults standardUserDefaults] stringForKey:@"syncFolderPath"] length] == 0 ) {
		[self chooseSyncFolder:sender];
		return;
	}
	[flycutOperator syncPreferenceDidChange];
	[self updateSyncLabels];
}

-(IBAction) chooseSyncFolder:(id)sender
{
	NSOpenPanel *panel = [NSOpenPanel openPanel];
	[panel setCanChooseFiles:NO];
	[panel setCanChooseDirectories:YES];
	[panel setCanCreateDirectories:YES];
	[panel setAllowsMultipleSelection:NO];
	[panel setPrompt:@"Sync Here"];
	[panel setMessage:@"Choose a folder that iCloud Drive, Dropbox or Syncthing keeps in sync between your machines. Each machine writes its own file there."];
	[panel beginSheetModalForWindow:prefsPanel completionHandler:^(NSInteger result) {
		NSURL *url = [[panel URLs] firstObject];
		if ( result == NSModalResponseOK && url ) {
			[[NSUserDefaults standardUserDefaults] setObject:[url path] forKey:@"syncFolderPath"];
			[[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"syncFolderEnabled"];
			[[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"syncServerEnabled"];
		} else if ( [[[NSUserDefaults standardUserDefaults] stringForKey:@"syncFolderPath"] length] == 0 ) {
			[[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"syncFolderEnabled"];
		}
		[flycutOperator syncPreferenceDidChange];
		[self updateSyncLabels];
	}];
}

-(IBAction) toggleServerSync:(id)sender
{
	if ( [[NSUserDefaults standardUserDefaults] boolForKey:@"syncServerEnabled"] )
		[[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"syncFolderEnabled"];
	[flycutOperator syncPreferenceDidChange];
	[self updateSyncLabels];
}

-(IBAction) setSyncServer:(id)sender
{
	// The address field is bound to the preference; the token goes to the keychain under the address it belongs to.
	NSString *address = [[syncServerURLField stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
	[[NSUserDefaults standardUserDefaults] setObject:address forKey:@"syncServerURL"];
	NSURL *server = [NSURL URLWithString:address];
	if ( sender == syncServerTokenField )
		[FlycutServerMirror setToken:[syncServerTokenField stringValue] forServerURL:server];
	else
		[self showSyncServerToken];
	[flycutOperator restartSync];
	[self updateSyncLabels];
}

// On the Preferences window when it is open, as a window of its own when Flycut is used from the menu.
-(void) showWebHistoryAlert:(NSAlert *)alert then:(void (^)(NSModalResponse response))handler
{
	if ( [prefsPanel isVisible] ) {
		[alert beginSheetModalForWindow:prefsPanel completionHandler:handler];
		return;
	}
	[NSApp activateIgnoringOtherApps:YES];
	NSModalResponse response = [alert runModal];
	if ( handler )
		handler(response);
}

-(void) tellWebHistory:(NSString *)message details:(NSString *)details
{
	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setMessageText:message];
	[alert setInformativeText:details ?: @""];
	[self showWebHistoryAlert:alert then:nil];
}

-(FlycutServerMirror *) webHistoryMirror
{
	FlycutServerMirror *mirror = [flycutOperator serverMirror];
	if ( !mirror )
		[self tellWebHistory:@"The web history needs a sync server"
					 details:@"It is part of flycut-sync-server. Turn on Sync history through a server in Preferences > History."];
	return mirror;
}

// The server hands out a link that signs the browser in once, so no password is needed and none is typed.
-(IBAction) openWebHistory:(id)sender
{
	[[self webHistoryMirror] requestWebAdmission:^(NSURL *link, NSString *error) {
		if ( link )
			[[NSWorkspace sharedWorkspace] openURL:link];
		else
			[self tellWebHistory:@"Can't open the web history" details:error];
	}];
}

-(IBAction) editWebLogin:(id)sender
{
	FlycutServerMirror *mirror = [self webHistoryMirror];
	[mirror fetchWebLogin:^(NSString *login, BOOL hasPassword, NSString *error) {
		if ( error )
			[self tellWebHistory:@"Can't reach the web history" details:error];
		else
			[self askForWebLogin:login hasPassword:hasPassword mirror:mirror];
	}];
}

-(void) askForWebLogin:(NSString *)login hasPassword:(BOOL)hasPassword mirror:(FlycutServerMirror *)mirror
{
	NSView *fields = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 56)] autorelease];
	NSTextField *loginField = [[[NSTextField alloc] initWithFrame:NSMakeRect(0, 32, 300, 22)] autorelease];
	loginField.placeholderString = @"Login (may be left empty)";
	loginField.stringValue = login ?: @"";
	NSSecureTextField *passwordField = [[[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 22)] autorelease];
	passwordField.placeholderString = hasPassword ? @"New password" : @"Password";
	[fields addSubview:loginField];
	[fields addSubview:passwordField];

	NSString *address = [NSString stringWithFormat:@"%@/web/", [[[mirror serverURL] absoluteString] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]]];
	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setMessageText:@"Browser Login"];
	[alert setInformativeText:hasPassword
		? [NSString stringWithFormat:@"A password signs browsers in at %@. Set a new one, or remove it. Open History in Browser works either way.", address]
		: [NSString stringWithFormat:@"With a password, any browser on your tailnet can sign in at %@. Without one, only Open History in Browser does, from a Mac running Flycut.", address]];
	[alert addButtonWithTitle:@"Save"];
	[alert addButtonWithTitle:@"Cancel"];
	if ( hasPassword )
		[alert addButtonWithTitle:@"Remove Password"];
	[alert setAccessoryView:fields];
	[[alert window] setInitialFirstResponder:hasPassword ? passwordField : loginField];
	[self showWebHistoryAlert:alert then:^(NSModalResponse response) {
		BOOL removing = response == NSAlertThirdButtonReturn;
		if ( response != NSAlertFirstButtonReturn && !removing )
			return;
		NSString *password = removing ? nil : [passwordField stringValue];
		if ( !removing && [password length] == 0 ) {
			[self performSelector:@selector(tellWebHistoryNeedsPassword) withObject:nil afterDelay:0];
			return;
		}
		[mirror setWebLogin:[loginField stringValue] password:password completion:^(NSString *error) {
			if ( error )
				[self tellWebHistory:@"The login wasn't changed" details:error];
			else
				[self tellWebHistory:removing ? @"Password removed" : @"Password saved"
							 details:removing ? @"Browsers sign in only through Open History in Browser now."
											  : [NSString stringWithFormat:@"Sign in at %@.", address]];
		}];
	}];
}

// After the sheet that asked for it is gone, since a window takes one sheet at a time.
-(void) tellWebHistoryNeedsPassword
{
	[self tellWebHistory:@"No password entered" details:@"Enter a password to save, or choose Remove Password."];
}

// macOS 13 dropped the login-item list UKLoginItemRegistry edits; SMAppService registers the app itself.
// loadOnStartupApplied records what was last applied, so a preference changed while Flycut was quit
// (defaults write) takes effect at the next launch, while one turned off in System Settings stays off.
-(void) applyLoadOnStartup API_AVAILABLE(macos(13.0))
{
	BOOL wanted = [[NSUserDefaults standardUserDefaults] boolForKey:@"loadOnStartup"];
	SMAppService *service = [SMAppService mainAppService];
	NSError *error = nil;
	if ( wanted && [service status] != SMAppServiceStatusEnabled && ![service registerAndReturnError:&error] )
		NSLog(@"Flycut: cannot open at login: %@", error);
	else if ( !wanted && [service status] == SMAppServiceStatusEnabled && ![service unregisterAndReturnError:&error] )
		NSLog(@"Flycut: cannot stop opening at login: %@", error);
	[[NSUserDefaults standardUserDefaults] setBool:wanted forKey:@"loadOnStartupApplied"];
}

-(void) reconcileLoadOnStartup API_AVAILABLE(macos(13.0))
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	if ( [defaults boolForKey:@"loadOnStartup"] != [defaults boolForKey:@"loadOnStartupApplied"] )
		[self applyLoadOnStartup];
	BOOL enabled = [[SMAppService mainAppService] status] == SMAppServiceStatusEnabled;
	[defaults setBool:enabled forKey:@"loadOnStartup"];
	[defaults setBool:enabled forKey:@"loadOnStartupApplied"];
}

-(IBAction)toggleLoadOnStartup:(id)sender {
	// Since the control in Interface Builder is bound to User Defaults and sends this action, this method is called after User Defaults already reflects the newly-selected state and merely conveys that value to the relevant mechanisms rather than acting to negate the User Defaults state.
#ifndef SANDBOXING
	if ( @available(macOS 13.0, *) ) {
		[self applyLoadOnStartup];
		return;
	}
#endif
	if ( [[NSUserDefaults standardUserDefaults] boolForKey:@"loadOnStartup"] ) {
        // FIXME: Should ask Gennadii if the "#ifdef SANDBOXING" should be removed and replaced with "if ([AppController isAppSandboxed])"
#ifdef SANDBOXING
        SMLoginItemSetEnabled((__bridge CFStringRef)kFlycutHelperId, YES);
#else
    [UKLoginItemRegistry addLoginItemWithPath:[[NSBundle mainBundle] bundlePath] hideIt:NO];
#endif
	} else {
        // FIXME: Should ask Gennadii if the "#ifdef SANDBOXING" should be removed and replaced with "if ([AppController isAppSandboxed])"
#ifdef SANDBOXING
        SMLoginItemSetEnabled((__bridge CFStringRef)kFlycutHelperId, NO);
#else
		[UKLoginItemRegistry removeLoginItemWithPath:[[NSBundle mainBundle] bundlePath]];
#endif
	}
}

- (void)restoreStashedStoreAndUpdate
{
    if ([flycutOperator restoreStashedStore])
    {
        [bezel setColor:NO];
        [self updateBezel];
    }
}

- (void)pasteFromStack
{
	FlycutClipping *clipping = [flycutOperator clippingForPasteFromStackPosition];
	if ( nil != clipping ) {
		[self putClippingOnPasteboard:clipping then:^{
			[self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
			[self performSelector:@selector(fakeCommandV) withObject:nil afterDelay:0.2];
		}];
	} else {
		[self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
	}
    [self restoreStashedStoreAndUpdate];
}

- (void)moveItemAtStackPositionToTopOfStack
{
	if ( [flycutOperator stackPositionIsInBounds] ) {
		[self pasteIndexAndUpdate:[flycutOperator stackPosition] then:nil];
		[self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
	} else {
		[self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
	}
}

- (void)pasteIndexAndUpdate:(int) position then:(void (^)(void))afterwards {
    // If there is an active search, we need to map the menu index to the stack position.
    NSString* search = [searchBox stringValue];
    if ( nil != search && 0 != search.length )
    {
        NSArray *mapping = [flycutOperator previousIndexes:[[NSUserDefaults standardUserDefaults] integerForKey:@"displayNum"] containing:search];
        position = [mapping[position] intValue];
    }

    FlycutClipping *clipping = [flycutOperator clippingForPasteFromIndex: position];
    if ( nil != clipping )
    {
        [self putClippingOnPasteboard:clipping then:afterwards];
        [self updateMenu];
	}
}

- (void)metaKeysReleased
{
	if ( ! isBezelPinned ) {
		[self pasteFromStack];
	}
}

- (void)windowDidResignKey:(NSNotification *)notification {
	if ( isBezelPinned ) {
		[self hideApp];
	}
}

-(void)fakeKey:(NSNumber*) keyCode withCommandFlag:(BOOL) setFlag
	/*" +fakeKey synthesizes keyboard events. "*/
{     
    CGEventSourceRef sourceRef = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    if (!sourceRef)
    {
        DLog(@"No event source");
        return;
    }
    CGKeyCode veeCode = (CGKeyCode)[keyCode intValue];
    CGEventRef eventDown = CGEventCreateKeyboardEvent(sourceRef, veeCode, true);
    if ( setFlag )
        CGEventSetFlags(eventDown, kCGEventFlagMaskCommand|0x000008); // some apps want bit set for one of the command keys
    CGEventRef eventUp = CGEventCreateKeyboardEvent(sourceRef, veeCode, false);
    CGEventPost(kCGHIDEventTap, eventDown);
    CGEventPost(kCGHIDEventTap, eventUp);
    CFRelease(eventDown);
    CFRelease(eventUp);
    CFRelease(sourceRef);
}

/*" +fakeCommandV synthesizes keyboard events for Cmd-v Paste shortcut. "*/
-(void)fakeCommandV { [self fakeKey:@(kVK_ANSI_V) withCommandFlag:TRUE]; }

/*" +fakeDownArrow synthesizes keyboard events for the down-arrow key. "*/
-(void)fakeDownArrow { [self fakeKey:@125 withCommandFlag:FALSE]; }

/*" +fakeUpArrow synthesizes keyboard events for the up-arrow key. "*/
-(void)fakeUpArrow { [self fakeKey:@126 withCommandFlag:FALSE]; }

// Perform the search and display updated results when the user types.
-(void)controlTextDidChange:(NSNotification *)aNotification
{
    NSString* search = [searchBox stringValue];
    [self updateMenuContaining:search];
}

// Perform the search and display updated results when the search field performs its action.
-(IBAction)searchItems:(id)sender
{
    NSString* search = [searchBox stringValue];
    [self updateMenuContaining:search];
}

// Catch keystrokes in the search field and look for arrows.
-(BOOL)control:(NSControl *)control textView:(NSTextView *)fieldEditor doCommandBySelector:(SEL)commandSelector
{
    if( commandSelector == @selector(moveUp:) )
    {
        [[searchBox window] makeFirstResponder:menuFirstResponder];
        [self fakeUpArrow];
        return YES;    // We handled this command; don't pass it on
    }
    if( commandSelector == @selector(moveDown:) )
    {
        [[searchBox window] makeFirstResponder:menuFirstResponder];
        [self fakeDownArrow];
        return YES;    // We handled this command; don't pass it on
    }

    return NO;    // Default handling of the command
}

-(void)pollPB:(NSTimer *)timer
{
    if ( [pbCount intValue] != [jcPasteboard changeCount] && ![flycutOperator storeDisabled] ) {
        // Reload pbCount with the current changeCount
        // Probably poor coding technique, but pollPB should be the only thing messing with pbCount, so it should be okay
        [pbCount release];
        pbCount = [[NSNumber numberWithInt:[jcPasteboard changeCount]] retain];
        // Flycut's own paste: never given rich formats again (setPBBlockCount marked it).
        if ( [[jcPasteboard pasteboardItems] count] > 0 ) {
			NSRunningApplication *currRunningApp = nil;
			for (NSRunningApplication *currApp in [[NSWorkspace sharedWorkspace] runningApplications])
				if ([currApp isActive])
					currRunningApp = currApp;
			bool largeCopyRisk = nil != currRunningApp && [[currRunningApp localizedName] rangeOfString:@"Remote Desktop Connection"].location != NSNotFound;

			// Microsoft's Remote Desktop Connection has an issue with large copy actions, which appears to be in the time it takes to transer them over the network.  The copy starts being registered with OS X prior to completion of the transfer, and if the active application changes during the transfer the copy will be lost.  Indicate this time period by toggling the menu icon at the beginning of all RDC trasfers and back at the end.  Apple's Screen Sharing does not demonstrate this problem.
			if (largeCopyRisk)
				[self toggleMenuIconDisabled];
			[self capturePasteboardNamed:(NSString *)kPasteboardClipboard fromApplication:currRunningApp indicatingTransfer:largeCopyRisk];
		}
	}
}

-(void)capturePasteboardNamed:(NSString *)name fromApplication:(NSRunningApplication *)currRunningApp indicatingTransfer:(BOOL)largeCopyRisk
{
	BOOL ownWrite = [pbCount isEqualTo:pbBlockCount];
	NSInteger capturedCount = [pbCount integerValue];
			// In case we need to do a status visual, this will be dispatched out so our thread isn't blocked.
			dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
			dispatch_async(queue, ^{

				// This operation blocks until the transfer is complete, though it was was here before the RDC issue was discovered.  Convenient.
				unsigned long long sizeLimit = (unsigned long long)MAX(1, [[NSUserDefaults standardUserDefaults] integerForKey:@"clippingSizeLimitMB"]) << 20;
				FlycutPasteboardCapture *capture = [FlycutPasteboardCapture captureFromPasteboardNamed:name sizeLimit:sizeLimit];

				// Toggle back if dealing with the RDC issue.
				if (largeCopyRisk) {
					dispatch_async(dispatch_get_main_queue(), ^{
						[self toggleMenuIconDisabled];
					});
				}

				NSString *contents = [capture text] ?: [capture itemsDescription];
				if ( contents == nil || [flycutOperator shouldSkip:contents ofType:[capture primaryType] fromAvailableTypes:[capture types]] ) {
                   DLog(@"Contents: Empty or skipped");
               } else {
                   // The clipping keeps only what the app copied; the rich formats go on the pasteboard alone.
                   // A Universal Clipboard copy is never written back (FlycutPasteboardCapture -relayed).
                   BOOL relayed = [capture relayed];
                   BOOL enriched = !ownWrite && !relayed && [self richFormatsAllowedFor:contents] && [capture prepareRichFormats];
                   if ( enriched )
                       contents = [capture richText] ?: contents;
                   // A plain-text copy is all in its contents; anything more is kept with it.
                   BOOL plainText = [capture onlyPlainText];
                   FlycutBlobStore *store = plainText ? nil : [flycutOperator blobStore];
                   [store beginBlobHandoff];
                   NSArray *items = plainText ? nil : [capture clippingItemsStoredIn:store];
                   BOOL described = nil == [capture text];
                   NSString *type = [capture primaryType];
                   // The image's text is read later, from the copy of it the clipping stored.
                    NSData *image = items && !ownWrite && [self recognizesImageText] ? [capture recognizableImageData] : nil;
                    NSString *imageAddress = image ? [FlycutBlobStore addressOfData:image] : nil;
                    NSDictionary *video = !ownWrite && !imageAddress ? [capture recognizableVideoInStoredItems:items] : nil;
                   BOOL rewritable = !relayed && [capture rewritableWithoutLoss];
                   // Dispatch back to main queue to safely modify the clipping store and update UI.
                   // jcList (NSMutableArray) is not thread-safe, and concurrent access from this
                   // background queue and the main thread (e.g. showing the bezel) causes crashes.
                   dispatch_async(dispatch_get_main_queue(), ^{
                       if ( ! [pbCount isEqualTo:pbBlockCount] ) {
                           BOOL added = [flycutOperator addClipping:contents ofType:type items:items contentsDescribeItems:described relayed:relayed fromApp:[currRunningApp localizedName] withAppBundleURL:currRunningApp.bundleURL.path target:self clippingAddedSelector:@selector(updateMenu)];
                            // The newest clipping copied again isn't added again, but its text goes on the clipboard again.
                            FlycutClipping *newest = imageAddress ? [flycutOperator clippingAtStackPosition] : nil;
                            if ( imageAddress && (added || [[newest items] isEqual:items]) )
                                [self recognizeTextInImageAt:imageAddress ofClipping:newest copiedAtChangeCount:capturedCount rewritable:rewritable];
                            else if ( added && video && [jcPasteboard changeCount] == capturedCount ) {
                                FlycutClipping *clipping = [flycutOperator clippingAtStackPosition];
                                if ( [[clipping items] isEqual:items] && [[clipping contents] isEqual:contents] )
                                    [self recognizeTextInVideo:video ofClipping:clipping];
                            }
                           // The rich formats go back on the pasteboard too, unless something was copied since.
                           if ( enriched && [jcPasteboard changeCount] == capturedCount && [capture writeRichFormatsToPasteboard:jcPasteboard] ) {
                               [self setPBBlockCount:[NSNumber numberWithInt:[jcPasteboard changeCount]]];
                               [pbCount release];
                               pbCount = [[NSNumber numberWithInt:[jcPasteboard changeCount]] retain];
                           }
                       }
                       [store endBlobHandoff];
                   });
               }
            });
}

- (void)processBezelKeyDown:(NSEvent *)theEvent {
	int newStackPosition;
	// AppControl should only be getting these directly from bezel via delegation
	if ([theEvent type] == NSKeyDown) {
		if ([theEvent keyCode] == [mainRecorder keyCombo].code ) {
			if ([theEvent modifierFlags] & NSShiftKeyMask) [self stackUp];
			 else [self stackDown];
			return;
		}
		unichar pressed = [[theEvent charactersIgnoringModifiers] characterAtIndex:0];
        NSUInteger modifiers = [theEvent modifierFlags];
		switch (pressed) {
			case 0x1B:
				[self hideApp];
				break;
            case 0xD: // Enter or Return
				[self pasteFromStack];
				break;
			case 0x3:
                [self moveItemAtStackPositionToTopOfStack];
                break;
            case 0x2C: // Comma
                if ( modifiers & NSCommandKeyMask ) {
                    [self showPreferencePanel:nil];
                }
                break;
			case NSUpArrowFunctionKey: 
			case NSLeftArrowFunctionKey: 
            case 0x6B: // k
				[self stackUp];
				break;
			case NSDownArrowFunctionKey: 
			case NSRightArrowFunctionKey:
            case 0x6A: // j
				[self stackDown];
				break;
            case NSHomeFunctionKey:
				if ( [flycutOperator setStackPositionToFirstItem] ) {
					[self updateBezel];
				}
				break;
            case NSEndFunctionKey:
				if ( [flycutOperator setStackPositionToLastItem] ) {
					[self updateBezel];
				}
				break;
            case NSPageUpFunctionKey:
				if ( [flycutOperator setStackPositionToTenMoreRecent] ) {
					[self updateBezel];
				}
				break;
			case NSPageDownFunctionKey:
				if ( [flycutOperator setStackPositionToTenLessRecent] ) {
                    [self updateBezel];
                }
				break;
			case NSBackspaceCharacter:
            case NSDeleteCharacter:
                if ( [flycutOperator purgeItemAtStackPosition] ) {
                    [self updateBezel];
                    [self updateMenu];
                }
                break;
            case NSDeleteFunctionKey: break;
			case 0x30: case 0x31: case 0x32: case 0x33: case 0x34: 				// Numeral 
			case 0x35: case 0x36: case 0x37: case 0x38: case 0x39:
				// We'll currently ignore the possibility that the user wants to do something with shift.
				// First, let's set the new stack count to "10" if the user pressed "0"
				newStackPosition = pressed == 0x30 ? 9 : [[NSString stringWithCharacters:&pressed length:1] intValue] - 1;
				if ( [flycutOperator setStackPositionTo: newStackPosition] ) {
					[self fillBezel];
				}
				break;
            case 's': case 'S': // Save / Save-and-delete
                {
                    bool success = [flycutOperator saveFromStack];
                    [self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
                    [self restoreStashedStoreAndUpdate];

                    if ( success ) {
                        if ( modifiers & NSShiftKeyMask ) {
                            [flycutOperator purgeItemAtStackPosition];
                            [self updateBezel];
                            [self updateMenu];
                        }
                    }
                }
                break;
            case 'f':
                [flycutOperator toggleToFromFavoritesStore];
                [bezel setColor:[flycutOperator favoritesStoreIsSelected]];
                [self updateBezel];
                [self hideBezel];
                [self showBezel];
                break;
            case 'F':
                if ( [flycutOperator saveFromStackToFavorites] )
                {
                    [self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
                    [self restoreStashedStoreAndUpdate];
                    [self updateBezel];
                    [self updateMenu];
                }

                [self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
                break;
            default: // It's not a navigation/application-defined thing, so let's figure out what to do with it.
				DLog(@"PRESSED %d", pressed);
				DLog(@"CODE %ld", (long)[mainRecorder keyCombo].code);
				break;
		}		
    }
}

-(void) processBezelMouseEvents:(NSEvent *)theEvent {
    if (theEvent.type == NSScrollWheel) {
        if (theEvent.deltaY > 0.0f) {
            [self stackUp];
        } else if (theEvent.deltaY < 0.0f) {
            [self stackDown];
        }
    } else if (theEvent.type == NSLeftMouseUp && theEvent.clickCount == 2) {
        [self pasteFromStack];
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
	FlycutLogStartupStage("application.did-finish-launching");
#if FLYCUT_CLOUDKIT_ENABLED
	// Enable notification from CloudKit
	[NSApp registerForRemoteNotificationTypes:NSRemoteNotificationTypeNone];// silent push notification!
#endif

	[self performSelector:@selector(reviseEarlierRecognitions) withObject:nil afterDelay:30];

	//Create our hot key
	[self toggleMainHotKey:[NSNull null]];
	[self toggleSecondHotKey];
	if (FlycutStartupDiagnosticsEnabled()) {
		dispatch_async(dispatch_get_main_queue(), ^{
			FlycutLogStartupStage("application.first-main-dispatch");
		});
	}
}

// Remote Notifications (APN, aka Push Notifications) are only available on apps distributed via the App Store.
// To support building for both distribution channels, include the following two methods to detect if Remote Notifications are available and inform MJCloudKitUserDefaultsSync.
- (void)application:(NSApplication *)application
didRegisterForRemoteNotificationsWithDeviceToken:(NSData *)deviceToken {
	// Forward the token to your provider, using a custom method.
	NSLog(@"Registered for remote notifications.");
	[[MJCloudKitUserDefaultsSync sharedSync] setRemoteNotificationsEnabled:YES];
}

- (void)application:(NSApplication *)application
didFailToRegisterForRemoteNotificationsWithError:(NSError *)error {
	NSLog(@"Remote notification support is unavailable due to error: %@", error);
	[[MJCloudKitUserDefaultsSync sharedSync] setRemoteNotificationsEnabled:NO];
}

- (void)application:(NSApplication *)application didReceiveRemoteNotification:(NSDictionary *)userInfo
{
	[flycutOperator checkCloudKitUpdates];
}

- (void) updateBezel
{
	[flycutOperator adjustStackPositionIfOutOfBounds];
	if ([flycutOperator jcListCount] == 0) { // empty
		[bezel setText:@""];
		[bezel setCharString:@"Empty"];
        [bezel setSource:@""];
        [bezel setDate:@""];
        [bezel setSourceIcon:nil];
	}
	else { // normal
		[self fillBezel];
	}
}

- (void) showBezel
{
	if ( [flycutOperator stackPositionIsInBounds] ) {
		[self fillBezel];
	}
	NSRect mainScreenRect = [NSScreen mainScreen].visibleFrame;
	[bezel setFrame:NSMakeRect(mainScreenRect.origin.x + mainScreenRect.size.width/2 - bezel.frame.size.width/2,
							   mainScreenRect.origin.y + mainScreenRect.size.height/2 - bezel.frame.size.height/2,
							   bezel.frame.size.width,
							   bezel.frame.size.height) display:YES];
	if ([bezel respondsToSelector:@selector(setCollectionBehavior:)])
		[bezel setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces];
//	if ([[NSUserDefaults standardUserDefaults] boolForKey:@"popUpAnimation"])
//		[bezel makeKeyAndOrderFrontWithPopEffect];
//	else
    [bezel makeKeyAndOrderFront:self];
	isBezelDisplayed = YES;
}

- (void) hideBezel
{
	[bezel orderOut:nil];
	[bezel setCharString:@"Empty"];
	isBezelDisplayed = NO;
}

-(void)hideApp
{
	isBezelPinned = NO;
	[self hideBezel];
	[NSApp hide:self];
}

- (void) applicationWillResignActive:(NSApplication *)app; {
	// This should be hidden anyway, but just in case it's not.
	[self hideBezel];
}


// The main hotkey opens the history window unless the user picked the bezel; the second hotkey opens the other one.
-(BOOL) mainHotkeyOpensBezel
{
	return [[NSUserDefaults standardUserDefaults] integerForKey:@"mainHotkeyPopup"] == 1;
}

- (void)hitMainHotKey:(SGHotKey *)hotKey
{
	if ( [self mainHotkeyOpensBezel] )
		[self showOrAdvanceBezel];
	else
		[self showOrAdvanceHistoryPanel];
}

- (void)hitSecondHotKey:(SGHotKey *)hotKey
{
	if ( [self mainHotkeyOpensBezel] )
		[self showOrAdvanceHistoryPanel];
	else
		[self showOrAdvanceBezel];
}

-(HistoryPanel *) historyPanel
{
	if ( nil == historyPanel )
		historyPanel = [[HistoryPanel alloc] initWithHistoryDelegate:self];
	return historyPanel;
}

-(void) showOrAdvanceHistoryPanel
{
	if ( ![[self historyPanel] isVisible] ) {
		[self showHistoryPanel];
		return;
	}
	if ( isBezelDisplayed ) {
		isBezelPinned = NO;
		[self hideBezel];
	}
	if ( [NSEvent modifierFlags] & NSEventModifierFlagShift )
		[historyPanel selectPrevious];
	else
		[historyPanel selectNext];
}

// Opens the history window fresh, or leaves an open one as it is.
-(void) showHistoryPanel
{
	opensHistoryPanelOnResignActive = NO;
	if ( isBezelDisplayed ) {
		isBezelPinned = NO;
		[self hideBezel];
	}
	if ( [[self historyPanel] isVisible] ) {
		[historyPanel makeKeyAndOrderFront:nil];
		return;
	}
	[self restoreStashedStoreAndUpdate];
	historyPanel.recordingPaused = [flycutOperator storeDisabled];
	[historyPanel showOnActiveScreen];
}

-(void) showOrAdvanceBezel
{
	[historyPanel dismiss];
	if ( ! isBezelDisplayed ) {
		//Do NOT activate the app so focus stays on app the user is interacting with
		//https://github.com/TermiT/Flycut/issues/45
		//[NSApp activateIgnoringOtherApps:YES];
		if ( [[NSUserDefaults standardUserDefaults] boolForKey:@"stickyBezel"] ) {
			isBezelPinned = YES;
		}
		[self showBezel];
	} else {
		[self stackDown];
	}
}

- (void)toggleSecondHotKey
{
	if ( secondHotKey != nil ) {
		[[SGHotKeyCenter sharedCenter] unregisterHotKey:secondHotKey];
		[secondHotKey release];
		secondHotKey = nil;
	}
	KeyCombo combo = [secondRecorder keyCombo];
	if ( combo.code == ShortcutRecorderEmptyCode )
		return;
	secondHotKey = [[SGHotKey alloc] initWithIdentifier:@"secondHotKey"
											   keyCombo:[SGKeyCombo keyComboWithKeyCode:combo.code
																			  modifiers:[secondRecorder cocoaToCarbonFlags:combo.flags]]];
	[secondHotKey setName:@"Flycut Second HotKey"];
	[secondHotKey setTarget:self];
	[secondHotKey setAction:@selector(hitSecondHotKey:)];
	[[SGHotKeyCenter sharedCenter] registerHotKey:secondHotKey];
}

- (IBAction)toggleMainHotKey:(id)sender
{
	if (mainHotKey != nil)
	{
		[[SGHotKeyCenter sharedCenter] unregisterHotKey:mainHotKey];
		[mainHotKey release];
		mainHotKey = nil;
	}
	mainHotKey = [[SGHotKey alloc] initWithIdentifier:@"mainHotKey"
											   keyCombo:[SGKeyCombo keyComboWithKeyCode:[mainRecorder keyCombo].code
																			  modifiers:[mainRecorder cocoaToCarbonFlags: [mainRecorder keyCombo].flags]]];
	[mainHotKey setName: @"Activate Flycut HotKey"]; //This is typically used by PTKeyComboPanel
	[mainHotKey setTarget: self];
	[mainHotKey setAction: @selector(hitMainHotKey:)];
	[[SGHotKeyCenter sharedCenter] registerHotKey:mainHotKey];
}

- (IBAction)toggleICloudSyncSettings:(id)sender
{
	if ( [[NSUserDefaults standardUserDefaults] boolForKey:@"syncSettingsViaICloud"] ) {
		NSAlert *alert = [[NSAlert alloc] init];
		[alert setMessageText:@"Warning"];
		[alert addButtonWithTitle:@"Ok"];
		[alert addButtonWithTitle:@"Cancel"];
		[alert setInformativeText:@"Enabling iCloud Settings Sync will overwrite local settings if your iCloud account already has Flycut settings.  If you have never enabled this in Flycut on any computer, your current settings will be retained and loaded into iCloud."];
		if ( [alert runModal] != NSAlertFirstButtonReturn )
		{
			[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:NO]
													 forKey:@"syncSettingsViaICloud"];
		}
		[alert release];
		// Add option to overwrite iCloud.
	}

	[self registerOrDeregisterICloudSync];
}

- (IBAction)toggleICloudSyncClippings:(id)sender
{
	if ( [[NSUserDefaults standardUserDefaults] boolForKey:@"syncClippingsViaICloud"] ) {
		if ( [[NSUserDefaults standardUserDefaults] integerForKey:@"savePreference"] < 2 ) {
			// Must set syncClippingsViaICloud = 2
			NSAlert *alert = [[NSAlert alloc] init];
			[alert setMessageText:@"Settings Change"];
			[alert addButtonWithTitle:@"Ok"];
			[alert addButtonWithTitle:@"Cancel"];
			[alert setInformativeText:@"iCloud Clippings Sync will set 'Save: After each clip'."];
			if ( [alert runModal] == NSAlertFirstButtonReturn )
			{
				[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithInt:2]
														 forKey:@"savePreference"];
			} else {
				[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:NO]
														 forKey:@"syncClippingsViaICloud"];
			}
			[alert release];
		}
	}

	[self registerOrDeregisterICloudSync];
}

- (IBAction)setSavePreference:(id)sender
{
	if ( [[NSUserDefaults standardUserDefaults] integerForKey:@"savePreference"] < 2 ) {
		if ( [[NSUserDefaults standardUserDefaults] boolForKey:@"syncClippingsViaICloud"] ) {
			// Must disable syncClippingsViaICloud
			NSAlert *alert = [[NSAlert alloc] init];
			[alert setMessageText:@"Settings Change"];
			[alert addButtonWithTitle:@"Ok"];
			[alert addButtonWithTitle:@"Cancel"];
			[alert setInformativeText:@"Disabling 'Save: After each clip' will disable iCloud Clippings Sync."];

			if ( [alert runModal] == NSAlertFirstButtonReturn )
			{
				[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithBool:NO]
														 forKey:@"syncClippingsViaICloud"];
			}
			else
			{
				[[NSUserDefaults standardUserDefaults] setValue:[NSNumber numberWithInt:2]
														 forKey:@"savePreference"];
			}
			[alert release];
		}
	}
	[flycutOperator savePreferenceDidChange];
	[self updateSyncLabels];
}

- (IBAction)selectSaveLocation:(id)sender {
	// Create and configure the panel.
	NSOpenPanel* panel = [NSOpenPanel openPanel];
	[panel retain];
	[panel setCanChooseFiles:NO];
	[panel setCanChooseDirectories:YES];
	[panel setCanCreateDirectories:YES];
	[panel setAllowsMultipleSelection:NO];
	[panel setMessage:@"Select a directory."];

	// Display the panel attached to the document's window.
	[panel beginSheetModalForWindow:prefsPanel completionHandler:^(NSInteger result){
		if (result == NSFileHandlingPanelOKButton) {
			NSURL* url = [[panel URLs] firstObject];

			[panel release];

			if (!url) { return; }

			if (sender == saveToLocationButton) {
				[[NSUserDefaults standardUserDefaults] setURL:url forKey:@"saveToLocation"];
			}
			else if (sender == autoSaveToLocationButton) {
				[[NSUserDefaults standardUserDefaults] setURL:url forKey:@"autoSaveToLocation"];
			}
			[sender setTitle:[url lastPathComponent]];
		}

	}];
}

-(IBAction)clearClippingList:(id)sender {
    int choice;
	
	[NSApp activateIgnoringOtherApps:YES];
    choice = NSRunAlertPanel(@"Clear Clipping List", 
							 @"Do you want to clear all recent clippings?",
							 @"Clear", @"Cancel", nil);
	
    // on clear, zap the list and redraw the menu
    if ( choice == NSAlertDefaultReturn ) {
        [self restoreStashedStoreAndUpdate]; // Only clear the clipping store.  Never the favorites.
        [flycutOperator clearList];
        [self updateMenu];
		if ( [[NSUserDefaults standardUserDefaults] integerForKey:@"savePreference"] >= 1 ) {
			[flycutOperator saveEngine];
		}
		[bezel setText:@""];
    }
}

-(IBAction)mergeClippingList:(id)sender {
    [flycutOperator mergeList];
    [self updateMenu];
}

- (void)updateMenu {
    dispatch_async(dispatch_get_main_queue(), ^{
    if ( !statusItem || !statusItem.isEnabled )
        return;

        [self updateMenuContaining:nil];
        // Clear the search box whenever the is reason for updateMenu to be called, since the nil call will produce non-searched results.
        [searchBox setStringValue:@""];
        [[[searchBox cell] cancelButtonCell] performClick:self];
    });
}

- (void)updateMenuContaining:(NSString*)search {
	// Use GDC to prevent concurrent modification of the menu, since that would be messy.
	dispatch_async(dispatch_get_main_queue(), ^{
		static BOOL didTraceFirstRebuild;
		BOOL traceRebuild = !didTraceFirstRebuild && FlycutStartupDiagnosticsEnabled();
		if ( traceRebuild ) {
			didTraceFirstRebuild = YES;
			FlycutLogStartupStage("menu.first-rebuild.begin");
		}
		[jcMenu setMenuChangedMessagesEnabled:NO];

		NSArray *returnedDisplayStrings = [flycutOperator previousDisplayStrings:[[NSUserDefaults standardUserDefaults] integerForKey:@"displayNum"] containing:search];

		NSArray *menuItems = [[[jcMenu itemArray] reverseObjectEnumerator] allObjects];

		NSArray *clipStrings = [[returnedDisplayStrings reverseObjectEnumerator] allObjects];
		NSArray *maskedTitles = [[[self maskedTitlesForDisplayed:[returnedDisplayStrings count] containing:search] reverseObjectEnumerator] allObjects];

		// Figure out if the number of menu items is changing and add or remove entries as necessary.
		// If we remove all of them and add all new ones, the menu won't redraw if the count is unchanged, so just reuse them by changing their title.
		int oldItems = [menuItems count]-jcMenuBaseItemsCount;
		int newItems = [clipStrings count];
        DLog(@"list=%@, oldItems=%d, newItems=%d", returnedDisplayStrings, oldItems, newItems);
        
        for ( int i = 0; i < oldItems; i++ )
            [jcMenu removeItemAtIndex:0];
        
        for ( int i = 0; i < newItems; i++ )
        {
            NSMenuItem *item;
            item = [[NSMenuItem alloc] initWithTitle:[clipStrings objectAtIndex:i]
                                              action:@selector(processMenuClippingSelection:)
                                       keyEquivalent:@""];
            [item setTarget:self];
            [item setEnabled:YES];
            if ( i < [maskedTitles count] && [maskedTitles objectAtIndex:i] != [NSNull null] )
                [item setAttributedTitle:[[[NSAttributedString alloc] initWithString:[maskedTitles objectAtIndex:i]
                                                                           attributes:@{NSForegroundColorAttributeName: [NSColor systemRedColor],
                                                                                        NSFontAttributeName: [NSFont menuFontOfSize:0]}] autorelease]];
            [jcMenu insertItem:item atIndex:0];
            // Way back in 0.2, failure to release the new item here was causing a quite atrocious memory leak.
            [item release];
        }
		if ( traceRebuild )
			FlycutLogStartupStage("menu.first-rebuild.complete");
    });
}

// Newest first, like the display strings the menu is built from: a credential's masked title, NSNull otherwise.
-(NSArray *) maskedTitlesForDisplayed:(NSUInteger)count containing:(NSString *)search
{
	NSArray *indexes = [flycutOperator previousIndexes:(int)count containing:search];
	NSArray *clippings = [flycutOperator clippingsInFavorites:NO];
	FlycutCredentialClassifier *classifier = [FlycutCredentialClassifier sharedClassifier];
	NSMutableArray *titles = [NSMutableArray arrayWithCapacity:count];
	for ( NSUInteger i = 0; i < count && i < [indexes count]; i++ ) {
		NSUInteger index = [[indexes objectAtIndex:i] unsignedIntegerValue];
		FlycutClipping *clipping = index < [clippings count] ? [clippings objectAtIndex:index] : nil;
		[titles addObject:[classifier isCredentialClipping:clipping]
			? [classifier maskedTextOfClipping:clipping] : (id)[NSNull null]];
	}
	return titles;
}

-(IBAction)processMenuClippingSelection:(id)sender
{
	int index=[[sender menu] indexOfItem:sender];
	BOOL pastes = [[NSUserDefaults standardUserDefaults] boolForKey:@"menuSelectionPastes"];
	if ( pastes )
		[self performSelector:@selector(hideApp) withObject:nil];
	[self pasteIndexAndUpdate:index then:pastes ? ^{
		[self performSelector:@selector(fakeCommandV) withObject:nil afterDelay:0.2];
	} : nil];
}

-(void) setPBBlockCount:(NSNumber *)newPBBlockCount
{
    [newPBBlockCount retain];
    [pbBlockCount release];
    pbBlockCount = newPBBlockCount;
}

// Rich formats are a preference, and never added to a credential.
-(BOOL) richFormatsAllowedFor:(NSString *)contents
{
	return [[NSUserDefaults standardUserDefaults] boolForKey:@"richClipboardFormats"]
		&& ![[FlycutCredentialClassifier sharedClassifier] isCredentialText:contents];
}

-(void)addClipToPasteboard:(NSString*)pbFullText
{
    if ( [self richFormatsAllowedFor:pbFullText] && FlycutWriteRichMarkdown(pbFullText, jcPasteboard) ) {
        [self setPBBlockCount:[NSNumber numberWithInt:[jcPasteboard changeCount]]];
        return;
    }
    NSArray *pbTypes;
    pbTypes = [NSArray arrayWithObjects:@"NSStringPboardType",NULL];
    
    [jcPasteboard declareTypes:pbTypes owner:NULL];
	
    [jcPasteboard setString:pbFullText forType:@"NSStringPboardType"];
    [self setPBBlockCount:[NSNumber numberWithInt:[jcPasteboard changeCount]]];
}

// Everything the clipping was copied with, or just its text if that is all it has (or all that's left), plus the
// formats that keep a Markdown or Slack copy's formatting, worked out again because the clipping never stores them.
// Data dropped here for the size limit is fetched back from the server first, then afterwards runs.
-(void)putClippingOnPasteboard:(FlycutClipping *)clipping then:(void (^)(void))afterwards
{
	void (^done)(void) = [[afterwards copy] autorelease];
	[[clipping retain] autorelease];
	[flycutOperator restoreDataOfClipping:clipping completion:^{
		BOOL written = FlycutWriteClippingItemsOfferingText(clipping, [flycutOperator blobStore], [self recognizedTextToOfferForClipping:clipping],
															[self richFormatsAllowedFor:[clipping contents]], NSNotFound, jcPasteboard);
		if ( written )
			[self setPBBlockCount:[NSNumber numberWithInt:[jcPasteboard changeCount]]];
		else
			[self addClipToPasteboard:[clipping contents]];
		if ( done )
			done();
	}];
}

#pragma mark Text recognition

// Text is read from an image by FlycutVisionWorker, a separate executable using macOS's Vision framework
// (macOS 10.15 or later), one image at a time. The text becomes what the image's clipping pastes when it's ready,
// so the copy itself goes into the history at once, as always. An image whose reading timed out gets one
// more try, behind the images already waiting.

-(NSString *) textRecognitionHelperPath
{
	if ( @available(macOS 10.15, *) ) {
		NSString *path = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Helpers/FlycutVisionWorker"];
		return [[NSFileManager defaultManager] isExecutableFileAtPath:path] ? path : nil;
	}
	return nil;
}

-(void) initializeRecognition
{
	recognitionQueue = [[NSMutableArray alloc] init];
	recognitionResults = [[NSMutableDictionary alloc] init];
	recognitionResultOrder = [[NSMutableArray alloc] init];
}

-(BOOL) recognizesImageText
{
	return [[NSUserDefaults standardUserDefaults] boolForKey:@"recognizeImageText"] && [self textRecognitionHelperPath];
}

-(NSString *) videoDecoderPath
{
	NSString *configured = [[NSUserDefaults standardUserDefaults] stringForKey:@"videoRecognitionDecoderPath"];
	NSString *path = [configured length] ? configured
		: [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Helpers/ffmpeg"];
	if ( ![path hasPrefix:@"/"] || [path rangeOfString:@"\0" options:NSLiteralSearch].location != NSNotFound )
		return nil;
	char resolved[PATH_MAX];
	struct stat file;
	struct statfs filesystem;
	if ( !realpath([path fileSystemRepresentation], resolved) || lstat(resolved, &file) != 0 || !S_ISREG(file.st_mode)
		|| (file.st_uid != 0 && file.st_uid != geteuid()) || (file.st_mode & 0022) || access(resolved, X_OK) != 0
		|| statfs(resolved, &filesystem) != 0 || !(filesystem.f_flags & MNT_LOCAL) )
		return nil;
	return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
}

-(NSString *) textRecognitionLevel
{
	return [[NSUserDefaults standardUserDefaults] integerForKey:@"textRecognitionLevel"] == 1 ? @"fast" : @"accurate";
}

// "en-US, pl-PL" or "en-US pl-PL" as the comma-separated list the worker takes.
-(NSString *) textRecognitionLanguages
{
	NSString *setting = [[NSUserDefaults standardUserDefaults] stringForKey:@"textRecognitionLanguages"] ?: @"";
	NSMutableArray *languages = [NSMutableArray array];
	for ( NSString *language in [setting componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", ;\t\n"]] )
		if ( [language length] && ![languages containsObject:language] )
			[languages addObject:language];
	return [languages count] ? [languages componentsJoinedByString:@","] : DefaultTextRecognitionLanguages;
}

-(NSString *) recognitionResultKeyForAddress:(NSString *)address level:(NSString *)level languages:(NSString *)languages
{
	return [NSString stringWithFormat:@"%@|%@|%@", address, level, languages];
}

// Kept in memory only, and only text some clipping took, so a credential the classifier refused isn't kept.
-(void) rememberRecognitionResult:(id)result forKey:(NSString *)key
{
	[recognitionResultOrder removeObject:key];
	[recognitionResultOrder addObject:key];
	[recognitionResults setObject:result forKey:key];
	while ( [recognitionResultOrder count] > TextRecognitionRememberedResults ) {
		[recognitionResults removeObjectForKey:[recognitionResultOrder objectAtIndex:0]];
		[recognitionResultOrder removeObjectAtIndex:0];
	}
}

-(FlycutRecognitionRequest *) recognitionRequestForAddress:(NSString *)address
{
	if ( ![currentRecognition videoBytes] && [[currentRecognition address] isEqualToString:address] )
		return currentRecognition;
	for ( FlycutRecognitionRequest *request in recognitionQueue )
		if ( ![request videoBytes] && [[request address] isEqualToString:address] )
			return request;
	return nil;
}

// Called on the main queue right after the copy became the clipping. A copy whose image is being read
// already joins that reading instead of starting another.
-(void) recognizeTextInImageAt:(NSString *)address ofClipping:(FlycutClipping *)clipping copiedAtChangeCount:(NSInteger)changeCount rewritable:(BOOL)rewritable
{
	if ( ![self recognizesImageText] || ![[clipping blobAddresses] containsObject:address] )
		return;
	if ( [clipping hasRecognizedText] ) {
		[self putRecognizedTextOfClipping:clipping onClipboardCopiedAt:changeCount rewritable:rewritable];
		return;
	}
	// Copied with text of its own, which is what it pastes and shows.
	if ( ![clipping contentsDescribeItems] )
		return;
	NSDictionary *target = @{@"id": [clipping clipId], @"contents": [clipping contents], @"fingerprint": [clipping itemsFingerprint],
							 @"changeCount": @(changeCount), @"rewritable": @(rewritable)};
	id known = [recognitionResults objectForKey:[self recognitionResultKeyForAddress:address level:[self textRecognitionLevel] languages:[self textRecognitionLanguages]]];
	if ( known ) {
		if ( [known isKindOfClass:[NSString class]] )
			[self attachRecognizedText:known toTargets:@[target]];
		return;
	}
	FlycutRecognitionRequest *request = [self recognitionRequestForAddress:address];
	if ( request ) {
		[[request targets] addObject:target];
		return;
	}
	request = [[[FlycutRecognitionRequest alloc] init] autorelease];
	[request setAddress:address];
	[request setTargets:[NSMutableArray arrayWithObject:target]];
	[self enqueueRecognition:request];
}

// Once per history: what FlyCut before 1.9.8.11 stored with recognized text is brought in line, and images it read
// incompletely are read again. Waits for the history to load and sync, and for text recognition to be switched on.
-(void) reviseEarlierRecognitions
{
	NSString *revised = @"recognizedTextRevision";
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	if ( [defaults integerForKey:revised] >= 1 )
		return;
	if ( ![flycutOperator shareRecognizedTextsWithoutHeading] ) {
		[self performSelector:_cmd withObject:nil afterDelay:30];
		return;
	}
	if ( ![self recognizesImageText] )
		return;
	NSString *level = [self textRecognitionLevel], *languages = [self textRecognitionLanguages];
	for ( FlycutClipping *clipping in [flycutOperator clippingsOfLongImages] )
		[flycutOperator restoreDataOfClipping:clipping completion:^{
			for ( NSArray *item in [clipping items] )
				for ( NSDictionary *representation in item ) {
					NSString *address = [representation objectForKey:@"b"];
					if ( ![(NSString *)[representation objectForKey:@"t"] isEqual:NSPasteboardTypePNG] || [recognitionResults objectForKey:[self recognitionResultKeyForAddress:address level:level languages:languages]] )
						continue;
					FlycutRecognitionRequest *request = [[[FlycutRecognitionRequest alloc] init] autorelease];
					[request setAddress:address];
					[request setTargets:[NSMutableArray arrayWithObject:@{@"id": [clipping clipId], @"contents": [clipping contents],
						@"fingerprint": [clipping itemsFingerprint], @"changeCount": @(NSNotFound), @"rewritable": @NO}]];
					// Past the limit for new copies, which drops the oldest.
					[recognitionQueue addObject:request];
				}
			[self startNextRecognition];
			[self updateRecognitionIndicator];
		}];
	[defaults setInteger:1 forKey:revised];
}

-(void) recognizeTextInVideo:(NSDictionary *)video ofClipping:(FlycutClipping *)clipping
{
	unsigned long long bytes = [[video objectForKey:@"n"] unsignedLongLongValue];
	if ( !bytes || bytes > VideoRecognitionInputBytes || ![[NSUserDefaults standardUserDefaults] boolForKey:@"recognizeVideoText"]
		|| ![self textRecognitionHelperPath] || ![self videoDecoderPath] )
		return;
	FlycutRecognitionRequest *request = [[[FlycutRecognitionRequest alloc] init] autorelease];
	[request setAddress:[video objectForKey:@"b"]];
	[request setVideoBytes:(NSUInteger)bytes];
	[request setTargets:[NSMutableArray arrayWithObject:@{ @"id": [clipping clipId], @"contents": [clipping contents],
																   @"fingerprint": [clipping itemsFingerprint] }]];
	[self enqueueRecognition:request];
}

-(void) enqueueRecognition:(FlycutRecognitionRequest *)request
{
	if ( quittingAfterVideoRecognition )
		return;
	if ( [recognitionQueue count] >= TextRecognitionWaitingLimit )
		[recognitionQueue removeObjectAtIndex:0];
	[recognitionQueue addObject:request];
	[self startNextRecognition];
	[self updateRecognitionIndicator];
}

-(void) startNextRecognition
{
	while ( !currentRecognition && [recognitionQueue count] ) {
		FlycutRecognitionRequest *request = [[[recognitionQueue objectAtIndex:0] retain] autorelease];
		[recognitionQueue removeObjectAtIndex:0];
		if ( [request videoBytes] ) {
			[self startVideoRecognition:request];
			continue;
		}
		if ( ![self recognizesImageText] )
			continue;
		NSData *image = [[flycutOperator blobStore] dataAtAddress:[request address]];
		NSString *helper = [self textRecognitionHelperPath];
		if ( !image || !helper )
			continue;
		[request setLevel:[self textRecognitionLevel]];
		[request setLanguages:[self textRecognitionLanguages]];
		// A cancelled or replaced reading may still finish; its generation no longer matches, so it is ignored.
		NSUInteger generation = ++recognitionGeneration;
		currentRecognition = [request retain];
		currentRecognitionJob = [[FlycutVisionJob startWithHelperPath:helper imageData:image level:[request level] languages:[request languages]
															   timeout:TextRecognitionTimeout completion:^(FlycutVisionResult result, NSString *text) {
			if ( generation == recognitionGeneration )
				[self finishRecognitionWithResult:result text:text];
		}] retain];
	}
}

-(void) startVideoRecognition:(FlycutRecognitionRequest *)request
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	if ( ![defaults boolForKey:@"recognizeVideoText"] )
		return;
	NSString *helper = [self textRecognitionHelperPath], *decoder = [self videoDecoderPath];
	NSDictionary *target = [[request targets] firstObject];
	FlycutClipping *clipping = [flycutOperator videoClippingForRecognitionTarget:target];
	if ( !helper || !decoder || ![[clipping blobAddresses] containsObject:[request address]] )
		return;
	FlycutBlobStore *store = [flycutOperator blobStore];
	NSUInteger bytes = [request videoBytes];
	int fd = [store openLocalAddress:[request address] expectedSize:bytes];
	if ( fd < 0 )
		return;
	struct stat source;
	if ( fstat(fd, &source) != 0 ) {
		close(fd);
		return;
	}
	NSInteger duration = [defaults integerForKey:@"videoRecognitionDurationIndex"];
	NSInteger frames = [defaults integerForKey:@"videoRecognitionFrameLimitIndex"];
	NSUInteger seconds = VideoRecognitionDurations[duration >= 0 && duration < VideoRecognitionPresetCount ? duration : VideoRecognitionDefaultPreset];
	NSUInteger frameLimit = VideoRecognitionFrameLimits[frames >= 0 && frames < VideoRecognitionPresetCount ? frames : VideoRecognitionDefaultPreset];
	FlycutVideoLimits limits = { bytes, VideoRecognitionOutputBytes, VideoRecognitionPixels, frameLimit,
		(int64_t)seconds * 1000000, clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9 + TextRecognitionTimeout };
	FlycutVideoOCRRequest work = { {fd, decoder, limits, nil}, helper, [self textRecognitionLevel], [self textRecognitionLanguages] };
	currentRecognition = [request retain];
	currentVideoRecognitionJob = [[FlycutVideoOCRJob startWithRequest:work classifier:^FlycutVideoOCRClassification(NSString *raw) {
		return [flycutOperator classifyVideoOCRText:raw];
	} completion:^(FlycutVideoOCRResult result, NSString *text, NSError *error) {
		if ( !cancellingVideoRecognition && [defaults boolForKey:@"recognizeVideoText"] && [[self videoDecoderPath] isEqual:decoder] ) {
			if ( result == FlycutVideoOCRSuccess ) {
				struct stat current;
				int retained = [store openLocalAddress:[request address] expectedSize:bytes];
				if ( retained >= 0 ) {
					if ( fstat(retained, &current) == 0 && current.st_dev == source.st_dev && current.st_ino == source.st_ino
						&& current.st_mtimespec.tv_sec == source.st_mtimespec.tv_sec && current.st_mtimespec.tv_nsec == source.st_mtimespec.tv_nsec )
						[flycutOperator attachVideoTranscription:text toTarget:target];
					close(retained);
				}
			}
			[self reportVideoRecognitionResult:result decoderError:error];
		}
		[currentVideoRecognitionJob release];
		currentVideoRecognitionJob = nil;
		[currentRecognition release];
		currentRecognition = nil;
		cancellingVideoRecognition = NO;
		if ( quittingAfterVideoRecognition ) {
			[NSApp replyToApplicationShouldTerminate:YES];
			return;
		}
		[self startNextRecognition];
		[self updateRecognitionIndicator];
	}] retain];
	close(fd);
}

-(void) finishRecognitionWithResult:(FlycutVisionResult)result text:(NSString *)text
{
	FlycutRecognitionRequest *request = [currentRecognition autorelease];
	currentRecognition = nil;
	[currentRecognitionJob release];
	currentRecognitionJob = nil;
	NSString *key = [self recognitionResultKeyForAddress:[request address] level:[request level] languages:[request languages]];
	NSString *recognized = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if ( result == FlycutVisionResultSuccess && [recognized length] ) {
		if ( [self attachRecognizedText:recognized toTargets:[request targets]] )
			[self rememberRecognitionResult:recognized forKey:key];
	} else if ( result == FlycutVisionResultSuccess || result == FlycutVisionResultNoText ) {
		[self rememberRecognitionResult:[NSNull null] forKey:key];
	} else if ( result == FlycutVisionResultTimedOut && ![request retried] ) {
		[request setRetried:YES];
		[recognitionQueue addObject:request];
	}
	[self startNextRecognition];
	[self updateRecognitionIndicator];
}

-(BOOL) attachRecognizedText:(NSString *)text toTargets:(NSArray *)targets
{
	BOOL attached = NO;
	for ( NSDictionary *target in targets ) {
		FlycutClipping *clipping = [flycutOperator attachTranscription:text toClippingID:[target objectForKey:@"id"]
													  expectedContents:[target objectForKey:@"contents"]
											  expectedItemsFingerprint:[target objectForKey:@"fingerprint"]];
		if ( !clipping )
			continue;
		attached = YES;
		[self putRecognizedTextOfClipping:clipping onClipboardCopiedAt:[[target objectForKey:@"changeCount"] integerValue]
							   rewritable:[[target objectForKey:@"rewritable"] boolValue]];
	}
	return attached;
}

-(NSString *) recognizedTextToOfferForClipping:(FlycutClipping *)clipping
{
	return [clipping hasRecognizedText] ? [clipping contents] : nil;
}

// When the preference asks for it, the clipboard gets the text next to the image, but only while it still holds
// exactly the copy the image came from, and everything that copy offered can be written back. macOS lets no app
// add a type to another app's copy, so the clipboard is written anew from the clipping, which then pastes the same.
// The change count is checked again by the writer, right before it writes.
-(void) putRecognizedTextOfClipping:(FlycutClipping *)clipping onClipboardCopiedAt:(NSInteger)changeCount rewritable:(BOOL)rewritable
{
	NSString *offered = [self recognizedTextToOfferForClipping:clipping];
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey:@"addRecognizedTextToClipboard"] || !rewritable || !offered
		|| [jcPasteboard changeCount] != changeCount || [flycutOperator storeDisabled]
		|| [[FlycutCredentialClassifier sharedClassifier] isCredentialClipping:clipping] )
		return;
	FlycutBlobStore *store = [flycutOperator blobStore];
	for ( NSString *address in [clipping blobAddresses] )
		if ( ![store hasAddress:address] )
			return;
	if ( !FlycutWriteClippingItemsOfferingText(clipping, store, offered, NO, changeCount, jcPasteboard) )
		return;
	[self setPBBlockCount:[NSNumber numberWithInteger:[jcPasteboard changeCount]]];
	[pbCount release];
	pbCount = [[NSNumber numberWithInteger:[jcPasteboard changeCount]] retain];
}

-(IBAction) cancelTextRecognition:(id)sender
{
	[recognitionQueue removeAllObjects];
	[self cancelCurrentRecognition];
	[self updateRecognitionIndicator];
}

-(void) cancelCurrentRecognition
{
	if ( currentVideoRecognitionJob ) {
		cancellingVideoRecognition = YES;
		[currentVideoRecognitionJob cancel];
	} else {
		recognitionGeneration++;
		[currentRecognitionJob cancel];
		[currentRecognitionJob release];
		currentRecognitionJob = nil;
		[currentRecognition release];
		currentRecognition = nil;
	}
}

-(void) cancelRecognitionForVideo:(BOOL)video
{
	[recognitionQueue removeObjectsAtIndexes:[recognitionQueue indexesOfObjectsPassingTest:^BOOL(FlycutRecognitionRequest *request, NSUInteger index, BOOL *stop) {
		return ([request videoBytes] != 0) == video;
	}]];
	if ( currentRecognition && ([currentRecognition videoBytes] != 0) == video )
		[self cancelCurrentRecognition];
	[self startNextRecognition];
	[self updateRecognitionIndicator];
}

-(NSUInteger) recognitionCount
{
	return [recognitionQueue count] + (currentRecognition && !cancellingVideoRecognition ? 1 : 0);
}

// With Reduce Motion enabled, the normal icon stays in place and dimmed while recognition runs.
-(void) updateRecognitionIndicator
{
	NSUInteger count = [self recognitionCount];
	[cancelRecognitionMenuItem setHidden:count == 0];
	[cancelRecognitionMenuItem setTitle:[NSString stringWithFormat:@"Cancel Text Recognition (%lu)", (unsigned long)count]];
	BOOL indicates = count > 0 && [[NSUserDefaults standardUserDefaults] boolForKey:@"animateIconWhileRecognizing"];
	BOOL pulses = indicates && ![[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
	if ( pulses && !recognitionIndicatorTimer ) {
		recognitionIndicatorTimer = [[NSTimer timerWithTimeInterval:1.0 / 20 target:self selector:@selector(pulseRecognitionIndicator:) userInfo:nil repeats:YES] retain];
		[[NSRunLoop currentRunLoop] addTimer:recognitionIndicatorTimer forMode:NSRunLoopCommonModes];
	} else if ( !pulses && recognitionIndicatorTimer ) {
		[recognitionIndicatorTimer invalidate];
		[recognitionIndicatorTimer release];
		recognitionIndicatorTimer = nil;
		if ( ![flycutOperator storeDisabled] )
			[self switchMenuIconTo:(int)[[NSUserDefaults standardUserDefaults] integerForKey:@"menuIcon"]];
	}
	if ( !pulses )
		[[statusItem button] setAlphaValue:indicates ? 0.45 : 1];
}

-(void) pulseRecognitionIndicator:(NSTimer *)timer
{
	if ( [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion] ) {
		[self updateRecognitionIndicator];
		return;
	}
	if ( [flycutOperator storeDisabled] )
		return;
	static NSArray *frames;
	if ( !frames ) {
		NSMutableArray *images = [NSMutableArray array];
		for ( CGFloat opening = 1; opening <= 5; opening++ ) {
			NSImage *image = [NSImage imageWithSize:NSMakeSize(17, 16) flipped:NO drawingHandler:^BOOL(NSRect rect) {
				[[NSColor colorWithSRGBRed:0.1 green:0.72 blue:0.69 alpha:1] setStroke];
				NSBezierPath *scissors = [NSBezierPath bezierPath];
				for ( NSInteger side = -1; side <= 1; side += 2 ) {
					[scissors appendBezierPathWithOvalInRect:NSMakeRect(1, 6 + side * 4, 4, 4)];
					[scissors moveToPoint:NSMakePoint(4.5, 8 + side * 3)];
					[scissors lineToPoint:NSMakePoint(8, 8)];
					[scissors lineToPoint:NSMakePoint(16, 8 - side * opening)];
				}
				[scissors setLineWidth:1.25];
				[scissors setLineCapStyle:NSRoundLineCapStyle];
				[scissors stroke];
				return YES;
			}];
			[images addObject:image];
		}
		frames = [images copy];
	}
	NSUInteger tick = (NSUInteger)([NSDate timeIntervalSinceReferenceDate] * 12) % 8;
	[statusItem setTitle:@""];
	[statusItem setImage:[frames objectAtIndex:MIN(tick, 8 - tick)]];
}

-(IBAction) toggleTextRecognition:(id)sender
{
	if ( ![self recognizesImageText] )
		[self cancelRecognitionForVideo:NO];
}

-(IBAction) toggleVideoRecognition:(NSButton *)sender
{
	BOOL enabled = [sender state] == NSControlStateValueOn;
	[[NSUserDefaults standardUserDefaults] setBool:enabled forKey:@"recognizeVideoText"];
	if ( !enabled )
		[self cancelRecognitionForVideo:YES];
	videoRecognitionIssue = nil;
	[self updateVideoRecognitionPreferences];
}

-(IBAction) setVideoDecoderPath:(NSTextField *)sender
{
	NSString *path = [[sender stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	if ( ![path isEqual:[defaults stringForKey:@"videoRecognitionDecoderPath"]] ) {
		[defaults setObject:path forKey:@"videoRecognitionDecoderPath"];
		videoRecognitionIssue = nil;
		[self cancelRecognitionForVideo:YES];
	}
	[sender setStringValue:path];
	[self updateVideoRecognitionPreferences];
}

-(void) updateVideoRecognitionPreferences
{
	if ( !videoRecognitionStatus )
		return;
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	BOOL custom = [[defaults stringForKey:@"videoRecognitionDecoderPath"] length] != 0;
	NSString *unavailable = nil;
	if ( ![self textRecognitionHelperPath] )
		unavailable = @"Video OCR unavailable: the text recognition helper is missing or unsupported.";
	else if ( ![self videoDecoderPath] )
		unavailable = custom ? @"Video OCR unavailable: use an absolute path to a trusted local FFmpeg executable."
			: @"Video OCR unavailable: no bundled decoder. Enter a trusted FFmpeg path to enable it.";
	else if ( [flycutOperator classifyVideoOCRText:@""] != FlycutVideoOCRSafe )
		unavailable = @"Video OCR unavailable: the credential detection rules could not be loaded.";
	BOOL enabled = !unavailable && [defaults boolForKey:@"recognizeVideoText"];
	[videoRecognitionSwitch setEnabled:!unavailable];
	[videoRecognitionSwitch setState:enabled ? NSControlStateValueOn : NSControlStateValueOff];
	[videoDurationControl setEnabled:enabled];
	[videoFrameLimitControl setEnabled:enabled];
	[videoRecognitionStatus setStringValue:unavailable ?: (!enabled ? @"Video OCR is off." : videoRecognitionIssue ?:
		(custom ? @"Using the configured FFmpeg executable." : @"Using the bundled FFmpeg executable."))];
}

-(void) reportVideoRecognitionResult:(FlycutVideoOCRResult)result decoderError:(NSError *)error
{
	switch ( result ) {
		case FlycutVideoOCRSuccess:
		case FlycutVideoOCRNoText:
		case FlycutVideoOCRCancelled:
			videoRecognitionIssue = nil;
			break;
		case FlycutVideoOCRDecodeFailed:
			videoRecognitionIssue = [error code] == FlycutVideoLaunchFailed
				? @"FFmpeg could not start. Check the decoder path. The copy was kept unchanged."
				: @"FFmpeg couldn't read the last video. Check the FFmpeg build or try another video.";
			break;
		case FlycutVideoOCRTimedOut:
		case FlycutVideoOCRVisionFailed:
		case FlycutVideoOCRRejected:
		case FlycutVideoOCRClassificationFailed:
		case FlycutVideoOCRTextLimit:
			videoRecognitionIssue = @"The last video transcription wasn't added. The copy was kept unchanged.";
			break;
	}
	[self updateVideoRecognitionPreferences];
}

-(IBAction) setTextRecognitionAnimation:(id)sender
{
	[self updateRecognitionIndicator];
}

-(IBAction) setTextRecognitionLanguages:(id)sender
{
	[[NSUserDefaults standardUserDefaults] setObject:[self textRecognitionLanguages] forKey:@"textRecognitionLanguages"];
}

-(void) stackDown
{
	if ( [flycutOperator setStackPositionToOneLessRecent] ) {
		[self fillBezel];
	}
}

-(void) fillBezel
{
    FlycutClipping* clipping = [flycutOperator clippingAtStackPosition];
    // A credential stays masked here too; pasting it works as usual.
    FlycutCredentialClassifier *classifier = [FlycutCredentialClassifier sharedClassifier];
    [bezel setText:[classifier isCredentialClipping:clipping]
        ? [classifier maskedTextOfClipping:clipping]
        : [clipping itemsLabel] ? [NSString stringWithFormat:@"%@\n%@", [clipping itemsLabel], [clipping contents]]
        : [NSString stringWithFormat:@"%@", [clipping contents]]];
    [bezel setCharString:[NSString stringWithFormat:@"%d of %d", [flycutOperator stackPosition] + 1, [flycutOperator jcListCount]]];
    NSString *localizedName = [clipping appLocalizedName];
    if ( nil == localizedName )
        localizedName = @"";
    NSString* dateString = @"";
    if ( [clipping timestamp] > 0)
        dateString = [dateFormat stringFromDate:[NSDate dateWithTimeIntervalSince1970: [clipping timestamp]]];
    NSImage* icon = nil;
    if (nil != [clipping appBundleURL])
        icon = [[NSWorkspace sharedWorkspace] iconForFile:[clipping appBundleURL]];
    [bezel setSource:localizedName];
    [bezel setDate:dateString];
    [bezel setSourceIcon:icon];
}

-(void) stackUp
{
	if ( [flycutOperator setStackPositionToOneMoreRecent] ) {
		[self fillBezel];
	}
}

- (void)setHotKeyPreferenceForRecorder:(SRRecorderControl *)aRecorder {
	if (aRecorder == mainRecorder) {
		[[NSUserDefaults standardUserDefaults] setObject:
			[NSDictionary dictionaryWithObjects:[NSArray arrayWithObjects:[NSNumber numberWithInt:[mainRecorder keyCombo].code],[NSNumber numberWithInt:[mainRecorder keyCombo].flags],nil] forKeys:[NSArray arrayWithObjects:@"keyCode",@"modifierFlags",nil]]
		forKey:@"ShortcutRecorder mainHotkey"];
	}
	else if (aRecorder == secondRecorder) {
		[[NSUserDefaults standardUserDefaults] setObject:@{@"keyCode": @([secondRecorder keyCombo].code),
														   @"modifierFlags": @([secondRecorder keyCombo].flags)}
												  forKey:@"ShortcutRecorder secondHotkey"];
	}
}

- (BOOL)shortcutRecorder:(SRRecorderControl *)aRecorder isKeyCode:(NSInteger)keyCode andFlagsTaken:(NSUInteger)flags reason:(NSString **)aReason {
	return NO;
}

- (void)shortcutRecorder:(SRRecorderControl *)aRecorder keyComboDidChange:(KeyCombo)newKeyCombo {
	if (aRecorder == mainRecorder) {
		[self toggleMainHotKey: aRecorder];
		[self setHotKeyPreferenceForRecorder: aRecorder];
	}
	else if (aRecorder == secondRecorder) {
		[self toggleSecondHotKey];
		[self setHotKeyPreferenceForRecorder: aRecorder];
	}
	DLog(@"code: %ld, flags: %lu", (long)newKeyCombo.code, (unsigned long)newKeyCombo.flags);
}

- (NSString*)alertWithMessageText:(NSString*)message informationText:(NSString*)information buttonsTexts:(NSArray*)buttons {
	NSAlert *alert = [[NSAlert alloc] init];
	[alert setMessageText:message];
	[buttons enumerateObjectsUsingBlock:^(id  _Nonnull obj, NSUInteger idx, BOOL * _Nonnull stop) {
		[alert addButtonWithTitle:obj];
	}];
	[alert setInformativeText:information];
	NSInteger result = [alert runModal];
	[alert release];
	if ( result < NSAlertFirstButtonReturn || result >= NSAlertFirstButtonReturn + [buttons count] )
		return nil;
	return buttons[result - NSAlertFirstButtonReturn];
}

- (void)beginUpdates {
	needBezelUpdate = NO;
	needMenuUpdate = NO;
}

- (void)endUpdates {
	DLog(@"ending updates");
	if ( needBezelUpdate && isBezelDisplayed )
		[self updateBezel];
	if ( [historyPanel isVisible] )
		[historyPanel reloadClippings];
	if ( needMenuUpdate )
	{
		DLog(@"launching updateMenu");
		// Timers attach to the run loop of the process, which isn't present on all processes, so we must dispatch to the main queue to ensure we have a run loop for the timer.
		dispatch_async(dispatch_get_main_queue(), ^{
			// Menu updates need to be in NSRunLoopCommonModes to reliably happen.
			[[NSRunLoop currentRunLoop] performSelector:@selector(updateMenu) target:self argument:nil order:0 modes:[NSArray arrayWithObject:NSRunLoopCommonModes]];
		});
	}
	needBezelUpdate = needMenuUpdate = NO;
}

- (NSArray *)historyPanel:(HistoryPanel *)panel clippingsInFavorites:(BOOL)favorites {
	return [flycutOperator clippingsInFavorites:favorites];
}

- (void)historyPanel:(HistoryPanel *)panel pasteClipping:(FlycutClipping *)clipping inFavorites:(BOOL)favorites {
	if ( nil == [flycutOperator pasteContentsOfClipping:clipping inFavorites:favorites] )
		return;
	[self putClippingOnPasteboard:clipping then:^{
		[self updateMenu];
		// Same as pasting from the bezel: give focus back to the app the user came from before synthesizing Cmd-V.
		[self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
		[self performSelector:@selector(fakeCommandV) withObject:nil afterDelay:0.2];
	}];
}

- (void)historyPanel:(HistoryPanel *)panel copyClipping:(FlycutClipping *)clipping inFavorites:(BOOL)favorites {
	if ( nil == [flycutOperator pasteContentsOfClipping:clipping inFavorites:favorites] )
		return;
	[self putClippingOnPasteboard:clipping then:^{
		[self updateMenu];
	}];
}

- (NSImage *)historyPanel:(HistoryPanel *)panel imageForClipping:(FlycutClipping *)clipping {
	NSImage *image = FlycutClippingImage(clipping, [flycutOperator blobStore]);
	if ( !image && [flycutOperator clippingHasDataOnServer:clipping] && ![flycutOperator isRestoringDataOfClipping:clipping] )
		[flycutOperator restoreDataOfClipping:clipping completion:^{
			if ( [historyPanel isVisible] )
				[historyPanel refreshPreview];
		}];
	return image;
}

- (BOOL)historyPanel:(HistoryPanel *)panel isFetchingDataForClipping:(FlycutClipping *)clipping {
	return [flycutOperator isRestoringDataOfClipping:clipping];
}

- (BOOL)historyPanelCanSearchArchive:(HistoryPanel *)panel {
	return nil != [flycutOperator serverMirror];
}

- (void)historyPanel:(HistoryPanel *)panel searchArchiveFor:(NSString *)words inFavorites:(BOOL)favorites
		  completion:(void (^)(NSArray *clippings, NSArray *events, NSUInteger matched, NSString *error))completion {
	FlycutServerMirror *mirror = [flycutOperator serverMirror];
	if ( !mirror ) {
		completion(@[], @[], 0, @"not syncing through a server");
		return;
	}
	[mirror searchArchive:words inList:favorites ? 1 : 0 limit:200 completion:completion];
}

- (void)historyPanel:(HistoryPanel *)panel chooseArchivedClipping:(FlycutClipping *)clipping event:(NSDictionary *)event paste:(BOOL)paste {
	[flycutOperator addArchivedClipping:clipping fromEvent:event completion:^(FlycutClipping *added) {
		if ( !added ) {
			NSBeep();
			return;
		}
		[self putClippingOnPasteboard:added then:^{
			[self updateMenu];
			if ( paste ) {
				[self performSelector:@selector(hideApp) withObject:nil afterDelay:0.2];
				[self performSelector:@selector(fakeCommandV) withObject:nil afterDelay:0.2];
			}
		}];
	}];
}

// The row's name in the dialog heading: a short preview, or the masked credential.
- (NSString *)dialogLabelForClipping:(FlycutClipping *)clipping masked:(BOOL *)masked {
	FlycutCredentialClassifier *classifier = [FlycutCredentialClassifier sharedClassifier];
	*masked = [classifier isCredentialClipping:clipping];
	if ( *masked )
		return [classifier maskedTextOfClipping:clipping];
	NSString *text = [[clipping contents] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	NSRange lineEnd = [text rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]];
	if ( lineEnd.location != NSNotFound )
		text = [[text substringToIndex:lineEnd.location] stringByAppendingString:@" …"];
	if ( [text length] > 60 )
		text = [[text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:60].location] stringByAppendingString:@"…"];
	return [NSString stringWithFormat:@"“%@”", text];
}

- (void)showRelatedDialogFor:(FlycutClipping *)clipping inList:(int)list action:(FlycutRelatedAction)action {
	NSUInteger removalGeneration = historyRemovalGeneration;
	FlycutCredentialClassifier *classifier = [FlycutCredentialClassifier sharedClassifier];
	FlycutRelatedChoices *local = [[[FlycutRelatedChoices alloc] initWithAction:action target:clipping inList:list
		history:[flycutOperator clippingsInFavorites:NO] favorites:[flycutOperator clippingsInFavorites:YES] classifier:classifier] autorelease];
	BOOL masked = NO;
	NSString *label = [self dialogLabelForClipping:clipping masked:&masked];
	FlycutServerMirror *mirror = [flycutOperator serverMirror];
	void (^lookUp)(void (^)(FlycutRelatedChoices *, NSString *)) = nil;
	if ( mirror && ![clipping contentsDescribeItems] )
		lookUp = ^(void (^answered)(FlycutRelatedChoices *, NSString *)) {
			[mirror fetchRelatedEntries:@{@"text": [clipping contents] ?: @""} completion:^(NSDictionary *answer, NSString *error) {
				answered(answer ? [[[FlycutRelatedChoices alloc] initWithAction:action target:clipping inList:list serverAnswer:answer classifier:classifier] autorelease] : nil, error);
			}];
		};
	[RelatedChoicesWindow showWithChoices:local targetLabel:label targetMasked:masked lookUp:lookUp
								localNote:mirror ? nil : @"Not syncing through a server: this Mac's history only."
									apply:^(FlycutRelatedChoices *choices) {
		if ( action == FlycutRelatedActionRemove ) {
			if ( removalGeneration != historyRemovalGeneration || ![[NSUserDefaults standardUserDefaults] boolForKey:FlycutAllowRemoveEverywhere] )
				return;
			[flycutOperator purgeEntries:[choices entriesToPurge]];
		} else
			[flycutOperator classifyContentIds:[choices contentIdsToClassify]
											as:action == FlycutRelatedActionMarkCredential ? FlycutCredentialClassCredential : FlycutCredentialClassPlain];
		[self updateMenu];
		if ( [historyPanel isVisible] )
			[historyPanel reloadClippings];
	}];
}

- (void)historyPanel:(HistoryPanel *)panel removeClipping:(FlycutClipping *)clipping inList:(int)list {
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey:FlycutAllowRemoveEverywhere] )
		return;
	[self showRelatedDialogFor:clipping inList:list action:FlycutRelatedActionRemove];
}

- (void)historyPanel:(HistoryPanel *)panel classifyClipping:(FlycutClipping *)clipping inList:(int)list asCredential:(BOOL)credential {
	[self showRelatedDialogFor:clipping inList:list action:credential ? FlycutRelatedActionMarkCredential : FlycutRelatedActionMarkPlain];
}

// A purged clipping must not linger on the clipboard either.
- (void)operatorDidPurgeTexts:(NSArray *)texts {
	NSString *current = [jcPasteboard stringForType:NSPasteboardTypeString];
	if ( !current )
		return;
	NSString *trimmed = [FlycutSyncCrypto trimmedText:current];
	for ( NSString *text in texts )
		if ( [[FlycutSyncCrypto trimmedText:text] isEqualToString:trimmed] ) {
			[jcPasteboard clearContents];
			[self setPBBlockCount:[NSNumber numberWithInt:[jcPasteboard changeCount]]];
			return;
		}
}

- (void)insertClippingAtIndex:(int)index {
	[self noteChangeAtIndex:index];
}

- (void)deleteClippingAtIndex:(int)index {
	[self noteChangeAtIndex:index];
}

- (void)reloadClippingAtIndex:(int)index {
	[self noteChangeAtIndex:index];
}

- (void)moveClippingAtIndex:(int)index toIndex:(int)newIndex {
	[self noteChangeAtIndex:index];
	[self noteChangeAtIndex:newIndex];
}

- (void)noteChangeAtIndex:(int)index {
	// Always give bezel update, since the count may need updating and the possibility of concurrent user bezel navigation and store changes make need detection risky.
	needBezelUpdate = YES;
	if ( index < [[NSUserDefaults standardUserDefaults] integerForKey:@"displayNum"] )
		needMenuUpdate = YES;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)application
{
	if ( !currentVideoRecognitionJob )
		return NSTerminateNow;
	quittingAfterVideoRecognition = YES;
	[self cancelTextRecognition:nil];
	return NSTerminateLater;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
	[self cancelTextRecognition:nil];
	[flycutOperator applicationWillTerminate];
	//Unregister our hot key (not required)
	[[SGHotKeyCenter sharedCenter] unregisterHotKey: mainHotKey];
	[mainHotKey release];
	mainHotKey = nil;
	if ( secondHotKey ) {
		[[SGHotKeyCenter sharedCenter] unregisterHotKey: secondHotKey];
		[secondHotKey release];
		secondHotKey = nil;
	}
	[historyPanel dismiss];
	[self hideBezel];
	[[NSDistributedNotificationCenter defaultCenter]
		removeObserver:self
        		  name:@"AppleKeyboardPreferencesChangedNotification"
				object:nil];
	[[NSDistributedNotificationCenter defaultCenter]
		removeObserver:self
				  name:@"AppleSelectedInputSourcesChangedNotification"
				object:nil];
}

- (void) dealloc {
	[bezel release];
	[historyPanel release];
	[historyWindowMenuItem release];
	[cancelRecognitionMenuItem release];
	[recognitionIndicatorTimer invalidate];
	[recognitionIndicatorTimer release];
	[recognitionQueue release];
	[recognitionResults release];
	[recognitionResultOrder release];
	[srTransformer release];
	[super dealloc];
}

@end

#if defined(DEBUG) && defined(FLYCUT_OCR_HISTORY_QA) && (FLYCUT_OCR_HISTORY_QA + 0)
#import "Tests/TextRecognition/ocr-history-qa.inc"
#endif
