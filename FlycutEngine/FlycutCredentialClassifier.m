//
//  FlycutCredentialClassifier.m
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import "FlycutCredentialClassifier.h"
#import "FlycutCredentialDetector.h"
#import "FlycutHistoryDB.h"
#import "FlycutSyncCrypto.h"

NSString *const FlycutCredentialClassCredential = @"credential";
NSString *const FlycutCredentialClassPlain = @"plain";

static NSString *const kUserRule = @"user";
static NSString *const kSealedRule = @"sealed";

NSUInteger FlycutCodePointCount(NSString *text)
{
	NSUInteger length = [text length], count = 0;
	for ( NSUInteger i = 0; i < length; i++, count++ )
		if ( CFStringIsSurrogateHighCharacter([text characterAtIndex:i]) && i + 1 < length
			&& CFStringIsSurrogateLowCharacter([text characterAtIndex:i + 1]) )
			i++;
	return count;
}

NSString *FlycutMaskedCredential(NSString *start, NSString *title, NSString *text)
{
	return [NSString stringWithFormat:@"%@•••••••• %@, %lu characters", start ?: @"", title ?: @"credential", (unsigned long)FlycutCodePointCount(text)];
}

@implementation FlycutCredentialClassifier {
	NSMutableDictionary *classes;		// cid -> {"cls", "at", "m"}
	NSMutableDictionary *remembered;	// cid -> rule id
	FlycutSyncCrypto *localKey;
	NSUInteger minimumRandomLength;
}

@synthesize historyDB, contentKey, detector, generation, showsCredentialStart, recognizesSignInLinks;

+(instancetype) sharedClassifier
{
	static FlycutCredentialClassifier *shared;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		shared = [[FlycutCredentialClassifier alloc] initWithDetector:[FlycutCredentialDetector sharedDetector]];
	});
	return shared;
}

-(instancetype) initWithDetector:(FlycutCredentialDetector *)aDetector
{
	self = [super init];
	if ( !self )
		return nil;
	detector = [aDetector retain];
	classes = [[NSMutableDictionary alloc] init];
	remembered = [[NSMutableDictionary alloc] init];
	localKey = [[FlycutSyncCrypto alloc] initWithToken:@""];
	showsCredentialStart = YES;
	recognizesSignInLinks = YES;
	return self;
}

-(void) setHistoryDB:(FlycutHistoryDB *)aHistoryDB
{
	[aHistoryDB retain];
	[historyDB release];
	historyDB = aHistoryDB;
	[classes setDictionary:[historyDB credentialClasses] ?: @{}];
	[remembered setDictionary:[historyDB rememberedCredentials] ?: @{}];
	generation++;
}

-(void) setContentKey:(FlycutSyncCrypto *)aKey
{
	if ( aKey == contentKey )
		return;
	[aKey retain];
	[contentKey release];
	contentKey = aKey;
	generation++;
}

-(FlycutCredentialClassifier *) detachedSnapshot
{
	FlycutCredentialClassifier *snapshot = [[[FlycutCredentialClassifier alloc] initWithDetector:detector] autorelease];
	[snapshot setContentKey:contentKey];
	[snapshot setShowsCredentialStart:showsCredentialStart];
	[snapshot setMinimumRandomLength:minimumRandomLength];
	[snapshot setRecognizesSignInLinks:recognizesSignInLinks];
	[snapshot->classes setDictionary:classes];
	[snapshot->remembered setDictionary:remembered];
	return snapshot;
}

-(NSUInteger) minimumRandomLength
{
	return minimumRandomLength ?: [detector minimumRandomLength];
}

-(void) setMinimumRandomLength:(NSUInteger)minimum
{
	NSUInteger before = [self minimumRandomLength];
	minimumRandomLength = minimum;
	if ( [self minimumRandomLength] != before )
		generation++;
}

-(void) setRecognizesSignInLinks:(BOOL)recognizes
{
	if ( recognizes != recognizesSignInLinks )
		generation++;
	recognizesSignInLinks = recognizes;
}

-(NSDictionary *) rewritePolicy
{
	return @{@"rules": [detector policySignature] ?: @"none", @"minimumRandomLength": @([self minimumRandomLength]),
			 @"signInLinks": @(recognizesSignInLinks), @"classes": [[classes copy] autorelease],
			 @"remembered": [[remembered copy] autorelease]};
}

-(void) mergeRememberedRulesFrom:(FlycutCredentialClassifier *)snapshot
{
	for ( NSString *cid in snapshot->remembered )
		if ( ![remembered objectForKey:cid] )
			[self remember:[snapshot->remembered objectForKey:cid] forContentId:cid];
}

-(NSString *) contentIdOfText:(NSString *)text
{
	return [contentKey ?: localKey contentIdOfText:text];
}

-(NSString *) contentIdOfClipping:(FlycutClipping *)clipping
{
	return clipping && ![clipping contentsDescribeItems] ? [self contentIdOfText:[clipping contents]] : nil;
}

-(NSString *) classOfContentId:(NSString *)cid
{
	return cid ? [[classes objectForKey:cid] objectForKey:@"cls"] : nil;
}

-(NSString *) credentialRuleOfText:(NSString *)text
{
	if ( [text length] == 0 )
		return nil;
	NSString *cid = [self contentIdOfText:text];
	NSString *cls = [self classOfContentId:cid];
	if ( [cls isEqualToString:FlycutCredentialClassPlain] )
		return nil;
	NSString *rule = [remembered objectForKey:cid];
	if ( !rule ) {
		rule = [detector credentialRuleInText:text minimumRandomLength:[self minimumRandomLength] signInLinks:recognizesSignInLinks];
		if ( rule )
			[self remember:rule forContentId:cid];
	}
	if ( [cls isEqualToString:FlycutCredentialClassCredential] )
		return rule ?: kUserRule;
	return rule;
}

-(void) remember:(NSString *)rule forContentId:(NSString *)cid
{
	[remembered setObject:rule forKey:cid];
	[historyDB rememberCredentialRule:rule forContentId:cid];
	generation++;
}

-(BOOL) isCredentialText:(NSString *)text
{
	return nil != [self credentialRuleOfText:text];
}

-(BOOL) isCredentialClipping:(FlycutClipping *)clipping
{
	if ( !clipping || [clipping contentsDescribeItems] )
		return NO;
	if ( [clipping credentialState] == FlycutCredentialUnknown || [clipping credentialGeneration] != generation ) {
		NSString *rule = [self credentialRuleOfText:[clipping contents]];
		if ( ![rule isEqualToString:[clipping credentialRule]] )
			[clipping setCredentialStart:nil];
		[clipping setCredentialRule:rule];
		[clipping setCredentialState:rule ? FlycutCredentialYes : FlycutCredentialNo];
		[clipping setCredentialGeneration:generation];
	}
	return [clipping credentialState] == FlycutCredentialYes;
}

-(NSString *) titleOfRule:(NSString *)rule
{
	if ( !rule )
		return nil;
	if ( [rule isEqualToString:kUserRule] || [rule isEqualToString:kSealedRule] )
		return @"credential";
	return [detector titleForRule:rule];
}

-(NSString *) credentialTitleOfClipping:(FlycutClipping *)clipping
{
	return [self isCredentialClipping:clipping] ? [self titleOfRule:[clipping credentialRule]] : nil;
}

-(NSString *) credentialTitleOfText:(NSString *)text
{
	return [self titleOfRule:[self credentialRuleOfText:text]];
}

-(NSString *) maskedTextOfClipping:(FlycutClipping *)clipping
{
	if ( ![self isCredentialClipping:clipping] )
		return nil;
	NSString *start = nil;
	if ( showsCredentialStart ) {
		if ( ![clipping credentialStart] )
			[clipping setCredentialStart:[detector visibleStartOfText:[clipping contents] rule:[clipping credentialRule]]];
		start = [clipping credentialStart];
	}
	return FlycutMaskedCredential(start, [self titleOfRule:[clipping credentialRule]], [clipping contents]);
}

-(NSString *) maskedTextOfText:(NSString *)text
{
	NSString *rule = [self credentialRuleOfText:text];
	if ( !rule )
		return nil;
	return FlycutMaskedCredential(showsCredentialStart ? [detector visibleStartOfText:text rule:rule] : nil, [self titleOfRule:rule], text);
}

-(BOOL) applyClass:(NSString *)cls toContentId:(NSString *)cid at:(int64_t)at machine:(NSString *)machine
{
	if ( !([cls isEqualToString:FlycutCredentialClassCredential] || [cls isEqualToString:FlycutCredentialClassPlain]) || [cid length] == 0 )
		return NO;
	NSDictionary *known = [classes objectForKey:cid];
	int64_t knownAt = [[known objectForKey:@"at"] longLongValue];
	if ( known && (at < knownAt || (at == knownAt && [machine ?: @"" compare:[known objectForKey:@"m"] ?: @""] != NSOrderedDescending)) )
		return NO;
	[classes setObject:@{@"cls": cls, @"at": @(at), @"m": machine ?: @""} forKey:cid];
	[historyDB setCredentialClass:cls at:at machine:machine forContentId:cid];
	generation++;
	return YES;
}

-(void) noteSealedText:(NSString *)text
{
	NSString *cid = [text length] ? [self contentIdOfText:text] : nil;
	if ( !cid || [remembered objectForKey:cid] )
		return;
	[self remember:[detector credentialRuleInText:text minimumRandomLength:[self minimumRandomLength] signInLinks:YES] ?: kSealedRule forContentId:cid];
}

-(void) dealloc
{
	[historyDB release];
	[contentKey release];
	[detector release];
	[classes release];
	[remembered release];
	[localKey release];
	[super dealloc];
}

@end
