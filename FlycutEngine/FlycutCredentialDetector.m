//
//  FlycutCredentialDetector.m
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import "FlycutCredentialDetector.h"
#import "FlycutBlobStore.h"
#include <math.h>

static double ShannonEntropy(NSString *text)
{
	NSUInteger length = [text length];
	if ( length == 0 )
		return 0;
	NSMutableDictionary *counts = [NSMutableDictionary dictionary];
	for ( NSUInteger i = 0; i < length; i++ ) {
		NSNumber *key = @([text characterAtIndex:i]);
		[counts setObject:@([[counts objectForKey:key] unsignedIntegerValue] + 1) forKey:key];
	}
	double entropy = 0;
	for ( NSNumber *count in [counts allValues] ) {
		double p = [count doubleValue] / length;
		entropy -= p * log2(p);
	}
	return entropy;
}

@implementation FlycutCredentialDetector {
	NSArray *rules;	// {id, regex, keywords, entropy, allowSecret}
	NSArray *standaloneAllow;
	NSDictionary *standalone;
	NSUInteger scanLimit;
	NSDictionary *random;
	NSSet *words;
	NSArray *suffixes;
	NSDictionary *titles;	// rule id -> title
}

@synthesize rulesVersion, policySignature;

+(instancetype) sharedDetector
{
	static FlycutCredentialDetector *shared;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSString *path = [[NSBundle mainBundle] pathForResource:@"credential-rules" ofType:@"json"];
		NSData *rulesData = [NSData dataWithContentsOfFile:path];
		NSString *wordList = [FlycutCredentialDetector wordListNameInRulesData:rulesData];
		NSData *wordListData = wordList ? [NSData dataWithContentsOfFile:[[NSBundle mainBundle] pathForResource:wordList ofType:nil]] : nil;
		shared = [[FlycutCredentialDetector alloc] initWithRulesData:rulesData wordListData:wordListData];
		if ( !shared )
			NSLog(@"Flycut: cannot load credential rules from %@", path);
	});
	return shared;
}

static NSRegularExpression *Compile(NSString *pattern)
{
	NSError *error = nil;
	NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:&error];
	if ( !regex )
		NSLog(@"Flycut: bad credential rule %@: %@", pattern, error);
	return regex;
}

// Tie the prefilter to the exact pattern, not its ID: custom rules can reuse the ID.
static NSString *const kGenericAPIKeyPattern = @"(?i)[\\w.-]{0,50}?(?:access|auth|api|credential|creds|key|passw(?:or)?d|secret|token)(?:[ \\t\\w.-]{0,20})[\\s'\"]{0,3}(?:=|>|:{1,3}=|\\|\\||:|=>|\\?=|,)[`'\"\\s=]{0,5}([\\w.=-]{10,150}|[a-z0-9][a-z0-9+/]{11,}={0,3})(?:[`'\"\\s;]|\\\\[nr]|$)";

+(NSString *) wordListNameInRulesData:(NSData *)data
{
	NSDictionary *config = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
	NSDictionary *randomCheck = [config isKindOfClass:[NSDictionary class]] ? [config objectForKey:@"random"] : nil;
	NSString *name = [randomCheck isKindOfClass:[NSDictionary class]] ? [randomCheck objectForKey:@"wordList"] : nil;
	return [name isKindOfClass:[NSString class]] ? name : nil;
}

static NSSet *WordsInList(NSData *data)
{
	NSString *text = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
	NSMutableSet *set = [NSMutableSet set];
	for ( NSString *line in [text componentsSeparatedByString:@"\n"] )
		if ( [line length] && ![line hasPrefix:@"#"] )
			[set addObject:line];
	return set;
}

-(instancetype) initWithRulesData:(NSData *)data wordListData:(NSData *)wordListData
{
	self = [super init];
	if ( !self )
		return nil;
	NSDictionary *config = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
	if ( ![config isKindOfClass:[NSDictionary class]] ) {
		[self release];
		return nil;
	}
	rulesVersion = [[config objectForKey:@"version"] intValue];
	policySignature = [[NSString alloc] initWithFormat:@"%@/%@", [FlycutBlobStore addressOfData:data],
					   wordListData ? [FlycutBlobStore addressOfData:wordListData] : @"none"];
	scanLimit = [[config objectForKey:@"scanLimit"] unsignedIntegerValue] ?: 65536;

	NSMutableDictionary *ruleTitles = [NSMutableDictionary dictionary];
	NSMutableArray *compiled = [NSMutableArray array];
	for ( NSDictionary *rule in [config objectForKey:@"rules"] ) {
		NSRegularExpression *regex = Compile([rule objectForKey:@"regex"]);
		if ( !regex ) {
			[self release];
			return nil;
		}
		NSMutableArray *allowSecret = [NSMutableArray array];
		for ( NSString *pattern in [rule objectForKey:@"allowSecret"] ) {
			NSRegularExpression *allow = Compile(pattern);
			if ( !allow ) {
				[self release];
				return nil;
			}
			[allowSecret addObject:allow];
		}
		if ( [rule objectForKey:@"title"] )
			[ruleTitles setObject:[rule objectForKey:@"title"] forKey:[rule objectForKey:@"id"]];
		NSMutableDictionary *compiledRule = [NSMutableDictionary dictionaryWithDictionary:@{@"id": [rule objectForKey:@"id"], @"regex": regex,
							  @"keywords": [rule objectForKey:@"keywords"] ?: @[],
							  @"entropy": [rule objectForKey:@"entropy"] ?: @0, @"allowSecret": allowSecret}];
		if ( [[rule objectForKey:@"id"] isEqual:@"generic-api-key"]
			&& [[rule objectForKey:@"regex"] isEqualToString:kGenericAPIKeyPattern] )
			[compiledRule setObject:[NSCharacterSet characterSetWithCharactersInString:@"=>:|,"] forKey:@"requiredSeparator"];
		[compiled addObject:compiledRule];
	}
	rules = [compiled copy];

	standalone = [[config objectForKey:@"standalone"] retain];
	NSMutableArray *allow = [NSMutableArray array];
	for ( NSString *pattern in [standalone objectForKey:@"allow"] ) {
		NSRegularExpression *regex = Compile(pattern);
		if ( !regex ) {
			[self release];
			return nil;
		}
		[allow addObject:regex];
	}
	standaloneAllow = [allow copy];
	[ruleTitles addEntriesFromDictionary:[standalone objectForKey:@"titles"] ?: @{}];

	// Without its word list the check would take every identifier for a random string, so it is left out.
	NSDictionary *randomCheck = [config objectForKey:@"random"];
	if ( [randomCheck isKindOfClass:[NSDictionary class]] && wordListData ) {
		random = [randomCheck retain];
		words = [WordsInList(wordListData) retain];
		suffixes = [[randomCheck objectForKey:@"suffixes"] copy];
		if ( [randomCheck objectForKey:@"title"] )
			[ruleTitles setObject:[randomCheck objectForKey:@"title"] forKey:@"random-string"];
	}
	titles = [ruleTitles copy];
	return self;
}

-(instancetype) initWithRulesData:(NSData *)data
{
	return [self initWithRulesData:data wordListData:nil];
}

-(BOOL) rule:(NSDictionary *)rule matchesText:(NSString *)text lowercase:(NSString *)lowercase
{
	NSArray *keywords = [rule objectForKey:@"keywords"];
	if ( [keywords count] ) {
		BOOL found = NO;
		for ( NSString *keyword in keywords )
			if ( [lowercase rangeOfString:keyword].location != NSNotFound ) {
				found = YES;
				break;
			}
		if ( !found )
			return NO;
	}
	// Every alternative in the mandatory separator contains at least one of these characters.
	NSCharacterSet *separator = [rule objectForKey:@"requiredSeparator"];
	if ( separator && [text rangeOfCharacterFromSet:separator].location == NSNotFound )
		return NO;
	double minimumEntropy = [[rule objectForKey:@"entropy"] doubleValue];
	NSRegularExpression *regex = [rule objectForKey:@"regex"];
	NSArray *allowSecret = [rule objectForKey:@"allowSecret"];
	for ( NSTextCheckingResult *match in [regex matchesInString:text options:0 range:NSMakeRange(0, [text length])] ) {
		NSRange range = [match numberOfRanges] > 1 && [match rangeAtIndex:1].location != NSNotFound ? [match rangeAtIndex:1] : [match range];
		NSString *secret = [text substringWithRange:range];
		if ( minimumEntropy > 0 && ShannonEntropy(secret) < minimumEntropy )
			continue;
		BOOL allowed = NO;
		for ( NSRegularExpression *allow in allowSecret )
			if ( [allow firstMatchInString:secret options:0 range:NSMakeRange(0, [secret length])] )
				allowed = YES;
		if ( !allowed )
			return YES;
	}
	return NO;
}

// "password", "token" or nil.
-(NSString *) loneRandomWordKind:(NSString *)word
{
	NSUInteger length = [word length];
	if ( length < [[standalone objectForKey:@"minLength"] unsignedIntegerValue] || length > [[standalone objectForKey:@"maxLength"] unsignedIntegerValue] )
		return nil;
	if ( [word rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound )
		return nil;
	for ( NSRegularExpression *allow in standaloneAllow )
		if ( [allow firstMatchInString:word options:0 range:NSMakeRange(0, length)] )
			return nil;

	BOOL lower = NO, upper = NO, digit = NO, other = NO, tokenCharactersOnly = YES;
	NSUInteger digitRuns = 0, alphanumericRun = 0, longestAlphanumericRun = 0;
	BOOL inDigits = NO;
	for ( NSUInteger i = 0; i < length; i++ ) {
		unichar c = [word characterAtIndex:i];
		BOOL isDigit = c >= '0' && c <= '9';
		BOOL isAlphanumeric = isDigit || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
		alphanumericRun = isAlphanumeric ? alphanumericRun + 1 : 0;
		longestAlphanumericRun = MAX(longestAlphanumericRun, alphanumericRun);
		if ( c >= 'a' && c <= 'z' )
			lower = YES;
		else if ( c >= 'A' && c <= 'Z' )
			upper = YES;
		else if ( isDigit )
			digit = YES;
		else {
			other = YES;
			if ( c > 127 || !strchr("_+/=.-", (char)c) )
				tokenCharactersOnly = NO;
		}
		if ( isDigit && !inDigits )
			digitRuns++;
		inDigits = isDigit;
	}
	double entropy = ShannonEntropy(word);
	if ( lower && upper && digit && other && entropy >= [[standalone objectForKey:@"passwordEntropy"] doubleValue] )
		return @"password";
	BOOL token = tokenCharactersOnly && (lower || upper) && digit
		&& length >= [[standalone objectForKey:@"tokenMinLength"] unsignedIntegerValue]
		&& digitRuns >= [[standalone objectForKey:@"tokenDigitRuns"] unsignedIntegerValue]
		&& longestAlphanumericRun >= [[standalone objectForKey:@"tokenLongestRun"] unsignedIntegerValue]
		&& entropy >= [[standalone objectForKey:@"tokenEntropy"] doubleValue];
	return token ? @"token" : nil;
}

#pragma mark Random strings

// A word of the list, or one with a common suffix added to a listed word (credential-rules.json, "random").
-(BOOL) isWord:(NSString *)lowercase
{
	NSUInteger length = [lowercase length];
	if ( [words containsObject:lowercase] )
		return length >= 2;
	if ( length < 4 )
		return NO;
	for ( NSString *suffix in suffixes ) {
		if ( ![lowercase hasSuffix:suffix] || length - [suffix length] < 3 )
			continue;
		NSString *base = [lowercase substringToIndex:length - [suffix length]];
		NSUInteger baseLength = [base length];
		if ( [words containsObject:base] || [words containsObject:[base stringByAppendingString:@"e"]] )
			return YES;
		if ( [base hasSuffix:@"i"] && [words containsObject:[[base substringToIndex:baseLength - 1] stringByAppendingString:@"y"]] )
			return YES;
		if ( baseLength > 3 && [base characterAtIndex:baseLength - 1] == [base characterAtIndex:baseLength - 2]
			&& [words containsObject:[base substringToIndex:baseLength - 1]] )
			return YES;
	}
	return NO;
}

// How much better than random characters the cheapest split into words, abbreviations and numbers explains the
// word, in nats; below the threshold the word is random. Only for words of ASCII letters and digits.
-(double) identifierLikelihoodOf:(NSString *)word
{
	NSDictionary *costs = [random objectForKey:@"costs"];
	double charCost = log(62) + [[costs objectForKey:@"char"] doubleValue];
	double digitsCost = [[costs objectForKey:@"digits"] doubleValue], wordCost = [[costs objectForKey:@"word"] doubleValue];
	double capsCost = [[costs objectForKey:@"caps"] doubleValue], shortCost = [[costs objectForKey:@"short"] doubleValue];
	NSUInteger capsMaxLength = [[costs objectForKey:@"capsMaxLength"] unsignedIntegerValue];
	NSUInteger shortMaxLength = [[costs objectForKey:@"shortMaxLength"] unsignedIntegerValue];
	NSUInteger maxPiece = [[costs objectForKey:@"maxPiece"] unsignedIntegerValue];

	NSUInteger n = [word length];
	unichar *c = malloc(n * sizeof(unichar));
	double *best = malloc((n + 1) * sizeof(double));
	[word getCharacters:c range:NSMakeRange(0, n)];
	best[0] = 0;
	for ( NSUInteger i = 1; i <= n; i++ )
		best[i] = INFINITY;
	for ( NSUInteger i = 0; i < n; i++ ) {
		double b = best[i];
		best[i + 1] = MIN(best[i + 1], b + charCost);
		BOOL startsWithDigit = c[i] >= '0' && c[i] <= '9';
		BOOL startsUpper = c[i] >= 'A' && c[i] <= 'Z';
		BOOL allDigits = YES, allLower = YES, allUpper = YES, restLower = YES;	// over c[i..j)
		for ( NSUInteger j = i + 1; j <= MIN(n, i + maxPiece); j++ ) {
			unichar last = c[j - 1];
			BOOL isDigit = last >= '0' && last <= '9', isLower = last >= 'a' && last <= 'z', isUpper = last >= 'A' && last <= 'Z';
			allDigits &= isDigit;
			allLower &= isLower;
			allUpper &= isUpper;
			if ( j > i + 1 )
				restLower &= isLower;
			if ( !allDigits && !allLower && !allUpper && !(startsUpper && restLower) )
				break;	// no longer piece starting at i can be one either
			NSUInteger pieceLength = j - i;
			double cost = INFINITY;
			if ( allDigits )
				cost = pieceLength * log(10) + digitsCost;
			else if ( !startsWithDigit && pieceLength >= 2 ) {
				BOOL capitalized = startsUpper && restLower;
				if ( [self isWord:[[word substringWithRange:NSMakeRange(i, pieceLength)] lowercaseString]] )
					cost = wordCost;
				if ( allUpper && pieceLength <= capsMaxLength )
					cost = MIN(cost, pieceLength * log(26) + capsCost);
				if ( (allLower || capitalized) && pieceLength <= shortMaxLength )
					cost = MIN(cost, pieceLength * log(26) + shortCost);
			}
			best[j] = MIN(best[j], b + cost);
		}
	}
	double likelihood = n * log(62) - best[n];
	free(c);
	free(best);
	return likelihood;
}

-(BOOL) isRandomString:(NSString *)word
{
	NSUInteger length = [word length];
	if ( !random || length < [[random objectForKey:@"minRandomLength"] unsignedIntegerValue] || length > [[random objectForKey:@"maxLength"] unsignedIntegerValue] )
		return NO;
	BOOL upper = NO, digit = NO, allHex = YES;
	for ( NSUInteger i = 0; i < length; i++ ) {
		unichar ch = [word characterAtIndex:i];
		BOOL isDigit = ch >= '0' && ch <= '9', isUpper = ch >= 'A' && ch <= 'Z', isLower = ch >= 'a' && ch <= 'z';
		if ( !isDigit && !isUpper && !isLower )
			return NO;
		upper |= isUpper;
		digit |= isDigit;
		allHex &= isDigit || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
	}
	return upper && digit && !allHex && [self identifierLikelihoodOf:word] < [[random objectForKey:@"threshold"] doubleValue];
}

-(NSString *) credentialRuleInText:(NSString *)text
{
	if ( [text length] > scanLimit )
		text = [text substringToIndex:scanLimit];
	text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if ( [text length] == 0 )
		return nil;
	NSString *lowercase = [text lowercaseString];
	for ( NSDictionary *rule in rules )
		if ( [self rule:rule matchesText:text lowercase:lowercase] )
			return [rule objectForKey:@"id"];
	NSString *kind = standalone ? [self loneRandomWordKind:text] : nil;
	if ( kind )
		return kind;
	if ( [self isRandomString:text] )
		return @"random-string";
	return nil;
}

-(NSString *) titleForRule:(NSString *)ruleId
{
	return ruleId ? [titles objectForKey:ruleId] ?: @"credential" : nil;
}

-(BOOL) isCredential:(NSString *)text
{
	return nil != [self credentialRuleInText:text];
}

-(BOOL) isCredentialClipping:(FlycutClipping *)clipping
{
	if ( [clipping credentialState] == FlycutCredentialUnknown )
		[clipping setCredentialState:[self isCredential:[clipping contents]] ? FlycutCredentialYes : FlycutCredentialNo];
	return [clipping credentialState] == FlycutCredentialYes;
}

-(void) dealloc
{
	[policySignature release];
	[rules release];
	[standaloneAllow release];
	[standalone release];
	[random release];
	[words release];
	[suffixes release];
	[titles release];
	[super dealloc];
}

@end
