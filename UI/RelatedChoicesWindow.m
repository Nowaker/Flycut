//
//  RelatedChoicesWindow.m
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import "RelatedChoicesWindow.h"

static const CGFloat kMargin = 20;
static const CGFloat kRowHeight = 22;

// Rows are laid out top down.
@interface RelatedChoicesListView : NSView
@end

@implementation RelatedChoicesListView
- (BOOL)isFlipped
{
	return YES;
}
@end

@implementation RelatedChoicesWindow {
	FlycutRelatedChoices *choices;
	void (^apply)(FlycutRelatedChoices *);
	NSTextField *heading, *summary, *status;
	NSProgressIndicator *spinner;
	NSScrollView *scroll;
	NSButton *selectAllButton, *applyButton;
	NSMutableArray *checkboxes;
	BOOL lookingUp;
	BOOL finished;
}

static NSMutableSet *openWindows;

+(void) showWithChoices:(FlycutRelatedChoices *)local targetLabel:(NSString *)targetLabel targetMasked:(BOOL)targetMasked
				 lookUp:(void (^)(void (^)(FlycutRelatedChoices *, NSString *)))lookUp localNote:(NSString *)localNote
				  apply:(void (^)(FlycutRelatedChoices *))apply
{
	RelatedChoicesWindow *controller = [[[RelatedChoicesWindow alloc] initWithChoices:local targetLabel:targetLabel
																		 targetMasked:targetMasked apply:apply] autorelease];
	if ( !openWindows )
		openWindows = [[NSMutableSet alloc] init];
	[openWindows addObject:controller];	// kept until it closes
	[controller showWindow:nil];
	[NSApp activateIgnoringOtherApps:YES];
	[[controller window] makeKeyAndOrderFront:nil];
	if ( !lookUp ) {
		[controller showNote:localNote];
		return;
	}
	[controller lookingUp];
	lookUp(^(FlycutRelatedChoices *answer, NSString *error) {
		[controller answered:answer error:error];
	});
}

-(NSString *) headingFor:(FlycutRelatedAction)action label:(NSString *)label
{
	switch ( action ) {
		case FlycutRelatedActionMarkCredential:
			return [NSString stringWithFormat:@"Mark %@ as a credential?", label];
		case FlycutRelatedActionMarkPlain:
			return [NSString stringWithFormat:@"Mark %@ as not a credential?", label];
		case FlycutRelatedActionRemove:
			break;
	}
	return [NSString stringWithFormat:@"Remove %@ everywhere?", label];
}

-(instancetype) initWithChoices:(FlycutRelatedChoices *)local targetLabel:(NSString *)targetLabel targetMasked:(BOOL)targetMasked
						  apply:(void (^)(FlycutRelatedChoices *))anApply
{
	NSPanel *panel = [[[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 560, 440)
												 styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
												   backing:NSBackingStoreBuffered defer:YES] autorelease];
	self = [super initWithWindow:panel];
	if ( !self )
		return nil;
	choices = [local retain];
	apply = [anApply copy];
	checkboxes = [[NSMutableArray alloc] init];
	panel.delegate = self;
	panel.title = [local action] == FlycutRelatedActionRemove ? @"Remove Everywhere" : @"Credential";
	panel.minSize = NSMakeSize(420, 300);
	panel.level = NSFloatingWindowLevel;
	panel.releasedWhenClosed = NO;
	[self buildWithTargetLabel:targetLabel targetMasked:targetMasked];
	[self showChoices];
	[panel center];
	return self;
}

-(NSTextField *) wrappingLabel:(NSString *)text font:(NSFont *)font frame:(NSRect)frame
{
	NSTextField *label = [NSTextField wrappingLabelWithString:text ?: @""];
	label.font = font;
	label.frame = frame;
	label.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
	label.selectable = NO;
	return label;
}

-(void) buildWithTargetLabel:(NSString *)targetLabel targetMasked:(BOOL)targetMasked
{
	NSView *content = [[self window] contentView];
	CGFloat width = content.bounds.size.width, height = content.bounds.size.height;
	CGFloat inner = width - 2 * kMargin;

	heading = [[self wrappingLabel:[self headingFor:[choices action] label:targetLabel] font:[NSFont boldSystemFontOfSize:14]
							 frame:NSMakeRect(kMargin, height - kMargin - 40, inner, 40)] retain];
	if ( targetMasked )
		heading.textColor = [NSColor systemRedColor];
	[content addSubview:heading];

	summary = [[self wrappingLabel:@"" font:[NSFont systemFontOfSize:12] frame:NSMakeRect(kMargin, height - kMargin - 80, inner, 34)] retain];
	summary.textColor = [NSColor secondaryLabelColor];
	[content addSubview:summary];

	spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(kMargin, height - kMargin - 104, 16, 16)];
	spinner.style = NSProgressIndicatorStyleSpinning;
	spinner.controlSize = NSControlSizeSmall;
	spinner.displayedWhenStopped = NO;
	spinner.autoresizingMask = NSViewMinYMargin;
	[content addSubview:spinner];
	status = [[self wrappingLabel:@"" font:[NSFont systemFontOfSize:12] frame:NSMakeRect(kMargin, height - kMargin - 106, inner, 18)] retain];
	[content addSubview:status];

	CGFloat buttonsY = kMargin - 6;
	scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(kMargin, buttonsY + 40, inner, height - kMargin - 116 - (buttonsY + 40))];
	scroll.hasVerticalScroller = YES;
	scroll.borderType = NSBezelBorder;
	scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
	scroll.documentView = [[[RelatedChoicesListView alloc] initWithFrame:NSMakeRect(0, 0, scroll.contentSize.width, 0)] autorelease];
	[content addSubview:scroll];

	selectAllButton = [[NSButton buttonWithTitle:@"Select None" target:self action:@selector(toggleAll:)] retain];
	selectAllButton.frame = NSMakeRect(kMargin - 6, buttonsY, 120, 32);
	selectAllButton.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
	[content addSubview:selectAllButton];

	applyButton = [[NSButton buttonWithTitle:[choices action] == FlycutRelatedActionRemove ? @"Remove" : @"Apply" target:self action:@selector(apply:)] retain];
	applyButton.frame = NSMakeRect(width - kMargin - 100 + 6, buttonsY, 100, 32);
	applyButton.keyEquivalent = @"\r";
	applyButton.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
	[content addSubview:applyButton];
	NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
	cancel.frame = NSMakeRect(width - kMargin - 200 + 6, buttonsY, 100, 32);
	cancel.keyEquivalent = @"\e";
	cancel.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
	[content addSubview:cancel];
}

-(NSString *) summaryText
{
	NSUInteger equal = [choices equalCount];
	NSString *copies = equal == 1 ? @"its 1 equal copy" : [NSString stringWithFormat:@"its %lu equal copies", (unsigned long)equal];
	switch ( [choices action] ) {
		case FlycutRelatedActionRemove:
			return @"It goes from every Mac and PC syncing with this one and from the server. Also remove:";
		case FlycutRelatedActionMarkCredential:
			return equal ? [NSString stringWithFormat:@"This covers it and %@ on every machine: shown masked, sealed in sync. Also mark these texts that contain it:", copies]
				: @"Shown masked and sealed in sync on every machine. Also mark these texts that contain it:";
		case FlycutRelatedActionMarkPlain:
			return equal ? [NSString stringWithFormat:@"This covers it and %@ on every machine: shown and synced in the open. Also unmark these texts that contain it:", copies]
				: @"Shown and synced in the open on every machine. Also unmark these texts that contain it:";
	}
	return @"";
}

-(void) showChoices
{
	summary.stringValue = [self summaryText];
	[checkboxes removeAllObjects];
	NSView *list = scroll.documentView;
	for ( NSView *view in [[[list subviews] copy] autorelease] )
		[view removeFromSuperview];
	CGFloat width = scroll.contentSize.width;
	NSArray *rows = [choices choices];
	[rows enumerateObjectsUsingBlock:^(FlycutRelatedChoice *choice, NSUInteger index, BOOL *stop) {
		NSButton *box = [NSButton checkboxWithTitle:choice.label target:self action:@selector(choiceToggled:)];
		box.frame = NSMakeRect(8, 4 + index * kRowHeight, width - 16, kRowHeight);
		box.autoresizingMask = NSViewWidthSizable;
		box.tag = (NSInteger)index;
		box.state = choice.selected ? NSControlStateValueOn : NSControlStateValueOff;
		[[box cell] setLineBreakMode:NSLineBreakByTruncatingTail];
		if ( choice.masked )
			box.attributedTitle = [[[NSAttributedString alloc] initWithString:choice.label
																   attributes:@{NSForegroundColorAttributeName: [NSColor systemRedColor],
																				NSFontAttributeName: [NSFont systemFontOfSize:13]}] autorelease];
		[list addSubview:box];
		[checkboxes addObject:box];
	}];
	[list setFrame:NSMakeRect(0, 0, width, MAX(scroll.contentSize.height, 8 + [rows count] * kRowHeight))];
	[list scrollPoint:NSZeroPoint];
	[self updateSelectAll];
}

-(void) updateSelectAll
{
	selectAllButton.enabled = [checkboxes count] > 0;
	selectAllButton.title = [choices allSelected] && [checkboxes count] ? @"Select None" : @"Select All";
}

-(void) lookingUp
{
	lookingUp = YES;
	[spinner startAnimation:nil];
	[self setStatus:@"Looking up related entries on the server…" indented:YES];
}

-(void) setStatus:(NSString *)text indented:(BOOL)indented
{
	NSRect frame = status.frame;
	CGFloat x = kMargin + (indented ? 22 : 0);
	frame.size.width += frame.origin.x - x;
	frame.origin.x = x;
	status.frame = frame;
	status.stringValue = text ?: @"";
}

-(void) showNote:(NSString *)note
{
	[spinner stopAnimation:nil];
	NSString *empty = [[choices choices] count] ? @"" : @" No related entries.";
	[self setStatus:[(note ?: @"") stringByAppendingString:empty] indented:NO];
	status.textColor = note ? [NSColor systemOrangeColor] : [NSColor secondaryLabelColor];
}

-(void) answered:(FlycutRelatedChoices *)answer error:(NSString *)error
{
	if ( finished )
		return;
	lookingUp = NO;
	if ( answer ) {
		[choices release];
		choices = [answer retain];
		[self showChoices];
		[self showNote:nil];
		status.stringValue = [[choices choices] count] ? @"" : @"No related entries.";
	} else
		[self showNote:[NSString stringWithFormat:@"Server unreachable (%@): local results only.", error ?: @"no answer"]];
}

-(void) choiceToggled:(NSButton *)sender
{
	FlycutRelatedChoice *choice = [[choices choices] objectAtIndex:(NSUInteger)sender.tag];
	choice.selected = sender.state == NSControlStateValueOn;
	[self updateSelectAll];
}

-(void) toggleAll:(id)sender
{
	BOOL select = ![choices allSelected];
	[choices selectAll:select];
	for ( NSButton *box in checkboxes )
		box.state = select ? NSControlStateValueOn : NSControlStateValueOff;
	[self updateSelectAll];
}

-(void) apply:(id)sender
{
	finished = YES;
	FlycutRelatedChoices *chosen = [[choices retain] autorelease];
	void (^run)(FlycutRelatedChoices *) = [[apply retain] autorelease];
	[[self window] close];
	if ( run )
		run(chosen);
}

-(void) cancel:(id)sender
{
	finished = YES;
	[[self window] close];
}

-(void) windowWillClose:(NSNotification *)notification
{
	finished = YES;
	[[[self retain] autorelease] window].delegate = nil;
	[openWindows removeObject:self];
}

-(void) dealloc
{
	[choices release];
	[apply release];
	[heading release];
	[summary release];
	[status release];
	[spinner release];
	[scroll release];
	[selectAllButton release];
	[applyButton release];
	[checkboxes release];
	[super dealloc];
}

@end
