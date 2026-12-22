//
//  FlycutRelatedChoices.m
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import "FlycutRelatedChoices.h"
#import "FlycutCredentialClassifier.h"
#import "FlycutSyncCrypto.h"

static const NSUInteger kMinimumContainedLength = 6;	// code points of the target's trimmed text
static const NSUInteger kMaximumGroups = 200;
static const NSUInteger kPreviewLength = 80;

@interface FlycutRelatedChoice ()
@property (nonatomic, copy) NSString *label;
@property (nonatomic, assign) BOOL masked;
@property (nonatomic, assign) BOOL equalCopies;
@property (nonatomic, copy) NSString *contentId;
@property (nonatomic, copy) NSArray *clippings;
@end

@implementation FlycutRelatedChoice
@synthesize label, masked, equalCopies, contentId, clippings, selected;
-(void) dealloc
{
	[label release];
	[contentId release];
	[clippings release];
	[super dealloc];
}
@end

static NSString *DateText(int64_t seconds)
{
	static NSDateFormatter *formatter;
	if ( !formatter ) {
		formatter = [[NSDateFormatter alloc] init];
		[formatter setDateStyle:NSDateFormatterMediumStyle];
		[formatter setTimeStyle:NSDateFormatterShortStyle];
	}
	return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)seconds]];
}

static NSString *Preview(NSString *text)
{
	NSRange lineEnd = [text rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]];
	NSString *line = lineEnd.location == NSNotFound ? text : [[text substringToIndex:lineEnd.location] stringByAppendingString:@" …"];
	if ( [line length] > kPreviewLength )
		line = [[line substringToIndex:[line rangeOfComposedCharacterSequenceAtIndex:kPreviewLength].location] stringByAppendingString:@"…"];
	return line;
}

@implementation FlycutRelatedChoices {
	FlycutClipping *target;
	int targetList;
	NSMutableArray *choices;
}

@synthesize action, localOnly, targetContentId, equalCount, choices;

-(instancetype) initWithAction:(FlycutRelatedAction)anAction target:(FlycutClipping *)aTarget inList:(int)list
{
	self = [super init];
	if ( !self )
		return nil;
	action = anAction;
	target = [aTarget retain];
	targetList = list;
	choices = [[NSMutableArray alloc] init];
	return self;
}

-(BOOL) isTarget:(NSDictionary *)clipping
{
	return [[clipping objectForKey:@"list"] intValue] == targetList && [[clipping objectForKey:@"id"] isEqual:[target clipId]];
}

// equal: {"first", "last", "clippings"}; groups: {"cid", "text", "credential", "count", "last", "clippings"}, in order.
-(void) buildFromEqual:(NSArray *)equalClippings groups:(NSArray *)groups classifier:(FlycutCredentialClassifier *)classifier
{
	NSMutableArray *equal = [NSMutableArray array];
	int64_t first = 0, last = 0;
	for ( NSDictionary *clipping in equalClippings ) {
		if ( ![clipping isKindOfClass:[NSDictionary class]] || [self isTarget:clipping] )
			continue;
		int64_t ts = [[clipping objectForKey:@"ts"] longLongValue];
		first = [equal count] == 0 ? ts : MIN(first, ts);
		last = MAX(last, ts);
		[equal addObject:@{@"list": @([[clipping objectForKey:@"list"] intValue]), @"id": [clipping objectForKey:@"id"] ?: @""}];
	}
	equalCount = [equal count];
	if ( action == FlycutRelatedActionRemove && equalCount > 0 ) {
		FlycutRelatedChoice *choice = [[[FlycutRelatedChoice alloc] init] autorelease];
		NSString *entries = equalCount == 1 ? @"1 more equal entry" : [NSString stringWithFormat:@"%lu more equal entries", (unsigned long)equalCount];
		choice.label = first == last ? [NSString stringWithFormat:@"%@ on %@", entries, DateText(first)]
			: [NSString stringWithFormat:@"%@ between %@ and %@", entries, DateText(first), DateText(last)];
		choice.equalCopies = YES;
		choice.contentId = targetContentId;
		choice.clippings = equal;
		choice.selected = YES;
		[choices addObject:choice];
	}
	for ( NSDictionary *group in groups ) {
		NSString *text = [group objectForKey:@"text"];
		if ( ![text isKindOfClass:[NSString class]] )
			text = nil;
		BOOL credential = [[group objectForKey:@"credential"] boolValue] || (text && [classifier isCredentialText:text]);
		if ( (action == FlycutRelatedActionMarkCredential && credential) || (action == FlycutRelatedActionMarkPlain && !credential) )
			continue;	// already what it would become
		NSUInteger count = [[group objectForKey:@"count"] unsignedIntegerValue];
		FlycutRelatedChoice *choice = [[[FlycutRelatedChoice alloc] init] autorelease];
		NSString *label = text && !credential ? [NSString stringWithFormat:@"“%@”", Preview(text)]
			: text ? [classifier maskedTextOfText:text] ?: FlycutMaskedCredential(nil, nil, text)
			: [NSString stringWithFormat:@"•••••••• credential, %@ characters", [group objectForKey:@"length"]];
		choice.label = count > 1 ? [NSString stringWithFormat:@"%@ (%lu copies)", label, (unsigned long)count] : label;
		choice.masked = credential || !text;
		choice.contentId = [group objectForKey:@"cid"];
		choice.clippings = [group objectForKey:@"clippings"];
		choice.selected = YES;
		[choices addObject:choice];
	}
}

-(instancetype) initWithAction:(FlycutRelatedAction)anAction target:(FlycutClipping *)aTarget inList:(int)list
					serverAnswer:(NSDictionary *)answer classifier:(FlycutCredentialClassifier *)classifier
{
	self = [self initWithAction:anAction target:aTarget inList:list];
	if ( !self )
		return nil;
	targetContentId = [[classifier contentIdOfClipping:target] copy];
	if ( !targetContentId )
		return self;
	NSDictionary *equal = [answer objectForKey:@"equal"];
	NSArray *containing = [answer objectForKey:@"containing"];
	[self buildFromEqual:[equal isKindOfClass:[NSDictionary class]] ? [equal objectForKey:@"clippings"] : nil
				  groups:[containing isKindOfClass:[NSArray class]] ? containing : @[] classifier:classifier];
	return self;
}

-(instancetype) initWithAction:(FlycutRelatedAction)anAction target:(FlycutClipping *)aTarget inList:(int)list
					   history:(NSArray *)history favorites:(NSArray *)favorites classifier:(FlycutCredentialClassifier *)classifier
{
	self = [self initWithAction:anAction target:aTarget inList:list];
	if ( !self )
		return nil;
	localOnly = YES;
	targetContentId = [[classifier contentIdOfClipping:target] copy];
	if ( !targetContentId )
		return self;
	NSString *trimmed = [FlycutSyncCrypto trimmedText:[target contents]];
	BOOL searchContaining = FlycutCodePointCount(trimmed) >= kMinimumContainedLength;
	NSMutableArray *equal = [NSMutableArray array];
	NSMutableDictionary *groups = [NSMutableDictionary dictionary];	// trimmed text -> group
	NSArray *lists = @[history ?: @[], favorites ?: @[]];
	for ( int listIndex = 0; listIndex < 2; listIndex++ )
		for ( FlycutClipping *clipping in [lists objectAtIndex:listIndex] ) {
			if ( [clipping contentsDescribeItems] || [[clipping contents] length] == 0 )
				continue;
			NSDictionary *reference = @{@"list": @(listIndex), @"id": [clipping clipId] ?: @"", @"ts": @([clipping timestamp])};
			NSString *other = [FlycutSyncCrypto trimmedText:[clipping contents]];
			if ( [other isEqualToString:trimmed] ) {
				[equal addObject:reference];
				continue;
			}
			if ( !searchContaining || [other rangeOfString:trimmed options:NSLiteralSearch].location == NSNotFound )
				continue;
			NSMutableDictionary *group = [groups objectForKey:other];
			if ( !group ) {
				group = [NSMutableDictionary dictionaryWithDictionary:@{@"cid": [classifier contentIdOfText:other], @"text": other,
					@"length": @(FlycutCodePointCount(other)), @"credential": @NO, @"count": @0, @"last": @0, @"clippings": [NSMutableArray array]}];
				[groups setObject:group forKey:other];
			}
			if ( [classifier isCredentialClipping:clipping] )
				[group setObject:@YES forKey:@"credential"];
			[group setObject:@([[group objectForKey:@"count"] unsignedIntegerValue] + 1) forKey:@"count"];
			[group setObject:@(MAX([[group objectForKey:@"last"] longLongValue], (long long)[clipping timestamp])) forKey:@"last"];
			[[group objectForKey:@"clippings"] addObject:@{@"list": @(listIndex), @"id": [clipping clipId] ?: @""}];
		}
	NSArray *sorted = [[groups allValues] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
		long long lastA = [[a objectForKey:@"last"] longLongValue], lastB = [[b objectForKey:@"last"] longLongValue];
		if ( lastA != lastB )
			return lastA > lastB ? NSOrderedAscending : NSOrderedDescending;
		return [[a objectForKey:@"cid"] compare:[b objectForKey:@"cid"]];
	}];
	if ( [sorted count] > kMaximumGroups )
		sorted = [sorted subarrayWithRange:NSMakeRange(0, kMaximumGroups)];
	[self buildFromEqual:equal groups:sorted classifier:classifier];
	return self;
}

-(BOOL) allSelected
{
	for ( FlycutRelatedChoice *choice in choices )
		if ( !choice.selected )
			return NO;
	return YES;
}

-(void) selectAll:(BOOL)selected
{
	for ( FlycutRelatedChoice *choice in choices )
		choice.selected = selected;
}

-(NSArray *) contentIdsToClassify
{
	if ( action == FlycutRelatedActionRemove || !targetContentId )
		return @[];
	NSMutableArray *cids = [NSMutableArray arrayWithObject:targetContentId];
	for ( FlycutRelatedChoice *choice in choices )
		if ( choice.selected && [choice.contentId length] )
			[cids addObject:choice.contentId];
	return cids;
}

-(NSArray *) entriesToPurge
{
	if ( action != FlycutRelatedActionRemove )
		return @[];
	NSMutableArray *entries = [NSMutableArray arrayWithObject:@{@"list": @(targetList), @"id": [target clipId] ?: @""}];
	for ( FlycutRelatedChoice *choice in choices )
		if ( choice.selected )
			for ( NSDictionary *clipping in choice.clippings )
				if ( [clipping isKindOfClass:[NSDictionary class]] && [[clipping objectForKey:@"id"] length] )
					[entries addObject:@{@"list": @([[clipping objectForKey:@"list"] intValue]), @"id": [clipping objectForKey:@"id"]}];
	return entries;
}

-(void) dealloc
{
	[target release];
	[targetContentId release];
	[choices release];
	[super dealloc];
}

@end
