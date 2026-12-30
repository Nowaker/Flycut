// Tests for the engine: credential detection (rules v3, what a masked credential shows of itself, the random-string check against pwgen corpora and a
// negatives corpus), content ids against the server's vectors, credential classes, purges and the related-entries
// dialog model, and two machines syncing through a folder (classes, purges, tombstones, own-log scrub). No clipping
// contents are printed: failures name the case, not its text.
// Usage: engine-tests <FlycutEngine dir> <pwgen corpora dir> <fixtures dir> <sync-server testdata dir>
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonCrypto.h>
#import "FlycutCredentialDetector.h"
#import "FlycutSyncCrypto.h"
#import "FlycutCredentialClassifier.h"
#import "FlycutRelatedChoices.h"
#import "FlycutFolderSync.h"
#import "FlycutServerMirror.h"
#import "FlycutHistoryDB.h"
#import "FlycutStore.h"
#import "FlycutBlobStore.h"
#include <fcntl.h>
#include <sqlite3.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures = 0, checks = 0;
#define CHECK(cond, ...) do { checks++; if ( !(cond) ) { failures++; printf("FAIL "); printf(__VA_ARGS__); printf("\n"); } } while (0)
#define SECTION(name) printf("== %s\n", name)

static NSString *engineDirectory, *corporaDirectory, *fixturesDirectory, *testdataDirectory;

static FlycutCredentialDetector *Detector(void)
{
	static FlycutCredentialDetector *detector;
	if ( !detector ) {
		NSData *rules = [NSData dataWithContentsOfFile:[engineDirectory stringByAppendingPathComponent:@"credential-rules.json"]];
		NSString *wordList = [FlycutCredentialDetector wordListNameInRulesData:rules];
		detector = [[FlycutCredentialDetector alloc] initWithRulesData:rules
														  wordListData:[NSData dataWithContentsOfFile:[engineDirectory stringByAppendingPathComponent:wordList]]];
	}
	return detector;
}

static NSArray *Lines(NSString *path)
{
	NSMutableArray *lines = [NSMutableArray array];
	for ( NSString *line in [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"] )
		if ( [line length] && ![line hasPrefix:@"#"] )
			[lines addObject:line];
	return lines;
}

static NSString *Hex(const unsigned char *bytes, NSUInteger length)
{
	NSMutableString *hex = [NSMutableString string];
	for ( NSUInteger i = 0; i < length; i++ )
		[hex appendFormat:@"%02x", bytes[i]];
	return hex;
}

static void DetectorRules(void)
{
	SECTION("detector rules v4");
	FlycutCredentialDetector *detector = Detector();
	CHECK(detector != nil, "rules load");
	CHECK([detector rulesVersion] == 4, "rules version is 4, got %d", [detector rulesVersion]);
	NSString *github = [@"ghp_" stringByAppendingString:@"Xk29fQ0aLmN3pR7sT1uV5wY8zB4cD6eF2gH0"];
	CHECK([[detector credentialRuleInText:github] isEqualToString:@"github-token"], "a GitHub token is one");
	NSString *transcriptionPrefix = @"Image (PNG)\n\nImage transcription:\n";
	CHECK([[detector credentialRuleInText:[transcriptionPrefix stringByAppendingString:github]] isEqualToString:@"github-token"], "a provider token is detected in a headed transcription");
	CHECK(![detector isCredential:[transcriptionPrefix stringByAppendingString:@"Tr0ub4dor&3xyz"]], "the standalone password heuristic does not cover a headed transcription");
	CHECK([[detector titleForRule:@"github-token"] isEqualToString:@"GitHub token"], "GitHub token title");
	CHECK([[detector credentialRuleInText:@"Tr0ub4dor&3xyz"] isEqualToString:@"password"], "a lone password-like word is a password");
	CHECK([[detector titleForRule:@"password"] isEqualToString:@"password"], "password title");
	CHECK([[detector credentialRuleInText:@"q8Hn2VxL0pRt"] isEqualToString:@"random-string"], "a pwgen-like word is a random string");
	CHECK([[detector titleForRule:@"random-string"] isEqualToString:@"random string"], "random string title");
	CHECK([[detector titleForRule:@"no-such-rule"] isEqualToString:@"credential"], "unknown rules are called credential");
	CHECK(![detector isCredential:@"hello world"], "plain words aren't");
	CHECK(![detector isCredential:@"Q8hn2vx"], "shorter than minRandomLength isn't");
	for ( NSString *separator in @[@"=", @">", @":=", @"::=", @":::=", @"||", @":", @"=>", @"?=", @","] ) {
		NSString *sample = [NSString stringWithFormat:@"secret %@ 'Q7fV9jLm2xR4kT8p'", separator];
		CHECK([[detector credentialRuleInText:sample] isEqualToString:@"generic-api-key"],
			  "generic rule detects a synthetic value after %s", [separator UTF8String]);
	}
	NSString *prose = [@"" stringByPaddingToLength:65536 withString:@"The password instructions are in the help center.\n" startingAtIndex:0];
	CHECK(![detector isCredential:prose], "ordinary prose mentioning passwords stays plain");
	FlycutCredentialDetector *custom = [[[FlycutCredentialDetector alloc] initWithRulesData:
		[@"{\"rules\":[{\"id\":\"generic-api-key\",\"regex\":\"sample value\"}]}" dataUsingEncoding:NSUTF8StringEncoding]] autorelease];
	CHECK([[custom credentialRuleInText:@"sample value"] isEqualToString:@"generic-api-key"],
		  "a custom regex does not inherit the bundled rule's separator requirement by ID");

	FlycutCredentialDetector *withoutWords = [[[FlycutCredentialDetector alloc] initWithRulesData:
		[NSData dataWithContentsOfFile:[engineDirectory stringByAppendingPathComponent:@"credential-rules.json"]]] autorelease];
	CHECK(![withoutWords isCredential:@"q8Hn2VxL0pRt"], "without the word list the random-string check is off");
}

static void RandomCorpora(void)
{
	SECTION("random-string check: pwgen -sn corpora");
	NSUInteger total = 0, missed = 0, lengths = 0;
	for ( int length = 10; length <= 64; length++ ) {
		NSArray *corpus = Lines([corporaDirectory stringByAppendingPathComponent:[NSString stringWithFormat:@"%d.txt", length]]);
		CHECK([corpus count] >= 100, "corpus for length %d has %lu strings", length, (unsigned long)[corpus count]);
		NSUInteger missedHere = 0;
		for ( NSString *word in corpus ) {
			if ( [word length] != (NSUInteger)length )
				continue;
			total++;
			if ( ![[Detector() credentialRuleInText:word] isEqualToString:@"random-string"] && ![Detector() isCredential:word] )
				missedHere++;
		}
		CHECK(missedHere == 0, "length %d: %lu pwgen strings not flagged", length, (unsigned long)missedHere);
		missed += missedHere;
		lengths++;
	}
	printf("   %lu pwgen strings over %lu lengths, %lu not flagged\n", (unsigned long)total, (unsigned long)lengths, (unsigned long)missed);
}

static void RandomNegatives(void)
{
	SECTION("random-string check: negatives corpus");
	NSMutableArray *negatives = [NSMutableArray arrayWithArray:Lines([fixturesDirectory stringByAppendingPathComponent:@"random-negatives.txt"])];
	for ( int i = 0; i < 50; i++ ) {
		NSData *seed = [[NSString stringWithFormat:@"flycut-%d", i] dataUsingEncoding:NSUTF8StringEncoding];
		unsigned char md5[CC_MD5_DIGEST_LENGTH], sha1[CC_SHA1_DIGEST_LENGTH], sha256[CC_SHA256_DIGEST_LENGTH], sha512[CC_SHA512_DIGEST_LENGTH];
		CC_MD5([seed bytes], (CC_LONG)[seed length], md5);
		CC_SHA1([seed bytes], (CC_LONG)[seed length], sha1);
		CC_SHA256([seed bytes], (CC_LONG)[seed length], sha256);
		CC_SHA512([seed bytes], (CC_LONG)[seed length], sha512);
		NSUUID *uuid = [[[NSUUID alloc] initWithUUIDBytes:md5] autorelease];
		[negatives addObjectsFromArray:@[[uuid UUIDString], [[uuid UUIDString] lowercaseString],
										 [[[uuid UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""] uppercaseString],
										 Hex(md5, sizeof md5), [Hex(md5, sizeof md5) uppercaseString], Hex(sha1, sizeof sha1),
										 [Hex(sha1, sizeof sha1) substringToIndex:7], [Hex(sha1, sizeof sha1) substringToIndex:12],
										 Hex(sha256, sizeof sha256), [Hex(sha256, sizeof sha256) uppercaseString],
										 Hex(sha512, sizeof sha512), [Hex(sha512, sizeof sha512) uppercaseString]]];
	}
	NSUInteger flagged = 0;
	for ( NSString *word in negatives ) {
		BOOL random = [[Detector() credentialRuleInText:word] isEqualToString:@"random-string"];
		CHECK(!random, "negative #%lu taken for a random string", (unsigned long)[negatives indexOfObject:word]);
		flagged += random;
	}
	printf("   %lu negatives, %lu flagged as random strings\n", (unsigned long)[negatives count], (unsigned long)flagged);
}

static void ContentIds(void)
{
	SECTION("content ids: sync-server/testdata/cid-vectors.json");
	// NSJSONSerialization drops a U+FEFF that starts a string value, so it is passed through as U+FDD0 (a
	// noncharacter no vector holds) and turned back.
	NSString *json = [NSString stringWithContentsOfFile:[testdataDirectory stringByAppendingPathComponent:@"cid-vectors.json"] encoding:NSUTF8StringEncoding error:nil];
	unichar bom = 0xFEFF, standIn = 0xFDD0;
	NSString *bomString = [NSString stringWithCharacters:&bom length:1], *standInString = [NSString stringWithCharacters:&standIn length:1];
	json = [[json stringByReplacingOccurrencesOfString:bomString withString:standInString] stringByReplacingOccurrencesOfString:@"\\ufeff" withString:@"\\ufdd0"];
	NSDictionary *vectors = [NSJSONSerialization JSONObjectWithData:[FlycutSyncCrypto UTF8OfText:json] options:0 error:nil];
	NSMutableArray *cases = [NSMutableArray array];
	for ( NSDictionary *c in [vectors objectForKey:@"cases"] )
		[cases addObject:@{@"text": [[c objectForKey:@"text"] stringByReplacingOccurrencesOfString:standInString withString:bomString],
						   @"trimmed": [[c objectForKey:@"trimmed"] stringByReplacingOccurrencesOfString:standInString withString:bomString],
						   @"cid": [c objectForKey:@"cid"]}];
	CHECK([cases count] >= 15, "%lu vectors", (unsigned long)[cases count]);
	FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:[vectors objectForKey:@"token"]] autorelease];
	[cases enumerateObjectsUsingBlock:^(NSDictionary *c, NSUInteger i, BOOL *stop) {
		NSString *trimmed = [FlycutSyncCrypto trimmedText:[c objectForKey:@"text"]];
		CHECK([[FlycutSyncCrypto UTF8OfText:trimmed] isEqualToData:[FlycutSyncCrypto UTF8OfText:[c objectForKey:@"trimmed"]]], "vector %lu: trimmed text", (unsigned long)i);
		CHECK([[crypto contentIdOfText:[c objectForKey:@"text"]] isEqualToString:[c objectForKey:@"cid"]], "vector %lu: cid", (unsigned long)i);
	}];
}


static NSString *scratch;

static NSString *ScratchPath(NSString *name)
{
	return [scratch stringByAppendingPathComponent:name];
}

static FlycutHistoryDB *NewHistoryDB(NSString *name, NSString *machine)
{
	FlycutHistoryDB *db = [[[FlycutHistoryDB alloc] initWithPath:ScratchPath([name stringByAppendingPathExtension:@"sqlite"])] autorelease];
	if ( machine )
		[db setMetaValue:machine forKey:@"sync-machine-id"];
	return db;
}

static void ClassPrecedence(void)
{
	SECTION("credential classes: precedence");
	FlycutHistoryDB *db = NewHistoryDB(@"classes", nil);
	FlycutCredentialClassifier *classifier = [[[FlycutCredentialClassifier alloc] initWithDetector:Detector()] autorelease];
	[classifier setHistoryDB:db];
	NSString *random = @"q8Hn2VxL0pRt", *plain = @"a plain sentence of words";
	NSString *randomId = [classifier contentIdOfText:random], *plainId = [classifier contentIdOfText:plain];
	CHECK([classifier isCredentialText:random], "the rules flag a random string");
	CHECK(![classifier isCredentialText:plain], "the rules leave plain words");
	CHECK([[classifier credentialRuleOfText:random] isEqualToString:@"random-string"], "rule of the random string");
	CHECK([[classifier contentIdOfText:@"  q8Hn2VxL0pRt\n"] isEqualToString:randomId], "whitespace around a text keeps its content id");

	NSUInteger generation = [classifier generation];
	CHECK([classifier applyClass:FlycutCredentialClassPlain toContentId:randomId at:1000 machine:@"mac-a"], "a class applies");
	CHECK([classifier generation] != generation, "a class changes the generation");
	CHECK(![classifier isCredentialText:random], "the user's plain beats the rules");
	CHECK(![classifier applyClass:FlycutCredentialClassCredential toContentId:randomId at:999 machine:@"mac-z"], "an older class is ignored");
	CHECK(![classifier applyClass:FlycutCredentialClassCredential toContentId:randomId at:1000 machine:@"mac-0"], "the same time from a lower machine loses");
	CHECK([classifier applyClass:FlycutCredentialClassCredential toContentId:randomId at:1000 machine:@"mac-b"], "the same time from a higher machine wins");
	CHECK([classifier isCredentialText:random], "credential again");
	CHECK([classifier applyClass:FlycutCredentialClassCredential toContentId:plainId at:2000 machine:@"mac-a"], "a plain text classified credential");
	CHECK([classifier isCredentialText:plain], "the user's credential beats the rules");
	CHECK([[classifier credentialTitleOfText:plain] isEqualToString:@"credential"], "a user's credential is titled credential");

	FlycutClipping *clipping = [[[FlycutClipping alloc] initWithContents:@"Zx9Lm2Qp7Rt4" withType:@"" withDisplayLength:40 withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:1] autorelease];
	CHECK([classifier isCredentialClipping:clipping], "a clipping of a random string");
	CHECK([[classifier credentialTitleOfClipping:clipping] isEqualToString:@"random string"], "its title");
	[classifier applyClass:FlycutCredentialClassPlain toContentId:[classifier contentIdOfClipping:clipping] at:3000 machine:@"mac-a"];
	CHECK(![classifier isCredentialClipping:clipping], "a clipping's cached decision follows a new class");
	[clipping setContentsDescribeItems:YES];
	CHECK(![classifier contentIdOfClipping:clipping], "a described clipping has no content id");

	// Remembered: a later classifier with rules that wouldn't flag it (no word list) still does, from the database.
	FlycutCredentialDetector *weaker = [[[FlycutCredentialDetector alloc] initWithRulesData:
		[NSData dataWithContentsOfFile:[engineDirectory stringByAppendingPathComponent:@"credential-rules.json"]]] autorelease];
	CHECK(![weaker isCredential:@"Wd5Pq8Ns3Kv6"], "the weaker rules don't flag it");
	FlycutCredentialClassifier *first = [[[FlycutCredentialClassifier alloc] initWithDetector:Detector()] autorelease];
	[first setHistoryDB:db];
	CHECK([first isCredentialText:@"Wd5Pq8Ns3Kv6"], "flagged once");
	FlycutCredentialClassifier *later = [[[FlycutCredentialClassifier alloc] initWithDetector:weaker] autorelease];
	[later setHistoryDB:db];
	CHECK([later isCredentialText:@"Wd5Pq8Ns3Kv6"], "remembered after the rules change");
	CHECK([[later classOfContentId:plainId] isEqualToString:FlycutCredentialClassCredential], "classes are persisted");

	CHECK(FlycutCodePointCount(@"🔑 key") == 5, "code points, not UTF-16 units");
	CHECK([FlycutMaskedCredential(@"gh", @"GitHub token", @"🔑🔑") isEqualToString:@"gh•••••••• GitHub token, 2 characters"], "masked row text");
	CHECK([FlycutMaskedCredential(nil, @"GitHub token", @"🔑🔑") isEqualToString:@"•••••••• GitHub token, 2 characters"], "masked row text without a start");

	FlycutClipping *token = [[[FlycutClipping alloc] initWithContents:[@"glpat-" stringByAppendingString:@"Ab3dE5gH7jK9mN1pQ3sT"] withType:@""
												  withDisplayLength:40 withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:1] autorelease];
	CHECK([[classifier maskedTextOfClipping:token] isEqualToString:@"glpat-•••••••• GitLab token, 26 characters"], "a token shows its static start");
	[classifier setShowsCredentialStart:NO];
	CHECK([[classifier maskedTextOfClipping:token] isEqualToString:@"•••••••• GitLab token, 26 characters"], "the switch hides the start");
	CHECK([[classifier maskedTextOfText:@"Tr0ub4dor&3xyz"] isEqualToString:@"•••••••• password, 14 characters"], "and a password's first character");
	[classifier setShowsCredentialStart:YES];
	CHECK([[classifier maskedTextOfText:@"Tr0ub4dor&3xyz"] isEqualToString:@"T•••••••• password, 14 characters"], "a password shows its first character");
	CHECK([[classifier maskedTextOfClipping:token] hasPrefix:@"glpat-••"], "the switch turns back on");
	CHECK(![classifier maskedTextOfText:@"hello world"], "plain text isn't masked");
	[token setContents:[@"ghp_" stringByAppendingString:@"Xk29fQ0aLmN3pR7sT1uV5wY8zB4cD6eF2gH0"]];
	CHECK([[classifier maskedTextOfClipping:token] hasPrefix:@"ghp_••"], "new contents show their own start");
}

static void StaticStarts(void)
{
	SECTION("what a masked credential shows of itself");
	FlycutCredentialDetector *detector = Detector();
	NSString *(^start)(NSString *) = ^(NSString *text) {
		return [detector visibleStartOfText:text rule:[detector credentialRuleInText:text]];
	};
	NSString *gitlab = [@"glpat-" stringByAppendingString:@"Ab3dE5gH7jK9mN1pQ3sT"];
	CHECK([start(gitlab) isEqualToString:@"glpat-"], "a GitLab token shows glpat-");
	CHECK([start([@"export GITLAB_TOKEN=" stringByAppendingString:gitlab]) isEqualToString:@"glpat-"], "a token inside a line shows its own start");
	CHECK([start([@"sk-proj-" stringByAppendingString:@"Ab3dE5gH7jK9mN1pQ3sTv5wX7yZ9"]) isEqualToString:@"sk-proj-"], "the longest prefix wins");
	CHECK([start([@"ghp_" stringByAppendingString:@"Xk29fQ0aLmN3pR7sT1uV5wY8zB4cD6eF2gH0"]) isEqualToString:@"ghp_"], "a GitHub token shows ghp_");
	NSString *linear = [@"lin_api_" stringByAppendingString:@"Ab3dE5gH7jK9mN1pQ3sTv5wX7yZ9aB2cD4eF6gH8"];
	CHECK([[detector credentialRuleInText:linear] isEqualToString:@"linear-api-key"], "a gitleaks rule we had no copy of finds its token");
	CHECK([start(linear) isEqualToString:@"lin_api_"], "and shows its static start");
	CHECK([start(@"Tr0ub4dor&3xyz") isEqualToString:@"T"], "a password shows its first character");
	CHECK([start(@"q8Hn2VxL0pRt") isEqualToString:@"q"], "a random string shows its first character");
	CHECK([start(@"https://deploy:Hunter2xyz@git.example.com/repo") isEqualToString:@"H"], "a password in a URL shows the password's first character");
	CHECK([start([@"secret = 'Q7fV9jLm" stringByAppendingString:@"2xR4kT8p'"]) isEqualToString:@"Q"], "a generic key shows its value's first character");
	CHECK([start(@"-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----") isEqualToString:@"-"],
		  "a private key shows its first character");
	CHECK([[detector visibleStartOfText:@"🔑 hunter2" rule:@"user"] isEqualToString:@"🔑"], "a user's credential shows its first character, whole");
	CHECK([[detector visibleStartOfText:@"Tr0ub4dor" rule:@"github-token"] isEqualToString:@"T"], "a rule that no longer finds it shows the first character");
	CHECK([[detector visibleStartOfText:@"  " rule:@"user"] isEqualToString:@""], "nothing for blank text");

	CHECK([[detector credentialRuleInText:@"abcDEF-123ghi-jkl456"] isEqualToString:@"apple-generated-password"], "an Apple password with an upper and a digit");
	CHECK(![[detector credentialRuleInText:@"abcdef-ghijkl-mnopqr"] isEqualToString:@"apple-generated-password"], "requireSecret: without upper or digit it isn't one");
	FlycutCredentialDetector *grouped = [[[FlycutCredentialDetector alloc] initWithRulesData:[@"{\"rules\":[{\"id\":\"pair\",\"regex\":\"(a+)-(b+)\",\"secretGroup\":2,\"visible\":[]},"
		"{\"id\":\"first\",\"regex\":\"x(y*)(z+)\",\"visible\":[]}]}" dataUsingEncoding:NSUTF8StringEncoding]] autorelease];
	CHECK([[grouped visibleStartOfText:@"aa-bbb" rule:@"pair"] isEqualToString:@"b"], "secretGroup picks the secret");
	CHECK([[grouped visibleStartOfText:@"xzz" rule:@"first"] isEqualToString:@"z"], "else the first non-empty group");

	// The worst a clipping can cost: every keyword in it, so every rule's regex runs over all of it, and no match.
	NSDictionary *config = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:
		[engineDirectory stringByAppendingPathComponent:@"credential-rules.json"]] options:0 error:nil];
	NSMutableString *keywords = [NSMutableString string];
	while ( [keywords length] < 60000 )
		for ( NSDictionary *rule in [config objectForKey:@"rules"] )
			for ( NSString *keyword in [rule objectForKey:@"keywords"] )
				[keywords appendFormat:@"%@ = x\n", keyword];
	// CPU time, with room for a slow core: a rule that backtracks out of hand passes it by far, a busy machine doesn't.
	uint64_t began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
	CHECK(![detector isCredential:keywords], "keywords alone aren't a credential");
	double seconds = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1e9;
	printf("   every rule on %lu KB holding every keyword: %.0f ms\n", (unsigned long)[keywords length] / 1024, seconds * 1000);
	CHECK(seconds < 10, "every rule on a clipping holding every keyword takes %.1f s", seconds);
}

// One machine taking part in a folder sync, with its own database, lists and classifier.
@interface TestMachine : NSObject
@property (nonatomic, retain) FlycutHistoryDB *db;
@property (nonatomic, retain) FlycutStore *history, *favorites;
@property (nonatomic, retain) FlycutFolderSync *sync;
@property (nonatomic, retain) FlycutCredentialClassifier *classifier;
@property (nonatomic, retain) NSMutableArray *purgedTexts;
@end
@implementation TestMachine
@synthesize db, history, favorites, sync, classifier, purgedTexts;
-(instancetype) initNamed:(NSString *)name folder:(NSString *)folder crypto:(FlycutSyncCrypto *)crypto
{
	self = [super init];
	db = [NewHistoryDB(name, name) retain];
	history = [[FlycutStore alloc] initRemembering:100 displaying:10 withDisplayLength:40];
	history.persistenceListId = FlycutHistoryListClippings;
	favorites = [[FlycutStore alloc] initRemembering:100 displaying:10 withDisplayLength:40];
	favorites.persistenceListId = FlycutHistoryListFavorites;
	classifier = [[FlycutCredentialClassifier alloc] initWithDetector:Detector()];
	[classifier setHistoryDB:db];
	[classifier setContentKey:crypto];
	sync = [[FlycutFolderSync alloc] initWithFolder:folder historyDB:db clippingStore:history favoritesStore:favorites];
	[sync setCrypto:crypto];
	[sync setClassifier:classifier];
	purgedTexts = [[NSMutableArray alloc] init];
	NSMutableArray *texts = purgedTexts;
	[sync setDidPurgeClippings:^(NSArray *purged) { [texts addObjectsFromArray:purged]; }];
	history.persistence = sync;
	favorites.persistence = sync;
	return self;
}
-(FlycutClipping *) copyText:(NSString *)text
{
	[history addClipping:text ofType:@"public.utf8-plain-text" fromAppLocalizedName:@"Test" fromAppBundleURL:nil atTimestamp:(int)[[NSDate date] timeIntervalSince1970]];
	return [history clippingAtPosition:0];
}
-(BOOL) has:(NSString *)clipId
{
	return [history indexOfClippingWithId:clipId] >= 0;
}
-(NSArray *) ownLines
{
	NSString *log = [NSString stringWithContentsOfFile:[[sync folder] stringByAppendingPathComponent:[[sync machineId] stringByAppendingPathExtension:@"jsonl"]] encoding:NSUTF8StringEncoding error:nil];
	NSMutableArray *events = [NSMutableArray array];
	for ( NSString *line in [log componentsSeparatedByString:@"\n"] )
		if ( [line length] )
			[events addObject:[NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] ?: @{}];
	return events;
}
-(NSUInteger) ownLinesOf:(NSString *)op id:(NSString *)clipId
{
	NSUInteger count = 0;
	for ( NSDictionary *event in [self ownLines] )
		if ( [[event objectForKey:@"op"] isEqual:op] && (!clipId || [[event objectForKey:@"id"] isEqual:clipId]) )
			count++;
	return count;
}
-(NSDictionary *) ownPutOf:(NSString *)clipId
{
	NSDictionary *found = nil;
	for ( NSDictionary *event in [self ownLines] )
		if ( [[event objectForKey:@"op"] isEqual:@"put"] && [[event objectForKey:@"id"] isEqual:clipId] )
			found = event;
	return found;
}
-(void) dealloc
{
	history.persistence = nil;
	favorites.persistence = nil;
	[sync stop];
	[sync release]; [db release]; [history release]; [favorites release]; [classifier release]; [purgedTexts release];
	[super dealloc];
}
@end

static BOOL AwaitFlag(BOOL (^done)(void))
{
	NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
	while ( !done() && [deadline timeIntervalSinceNow] > 0 )
		[[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:deadline];
	return done();
}

static BOOL PrepareLog(FlycutFolderSync *sync)
{
	__block BOOL done = NO, ready = NO;
	[sync prepareOwnLogForUpload:^(NSData *log, NSNumber *fileNumber, BOOL (^isCurrent)(void)) {
		ready = log && fileNumber && isCurrent && isCurrent();
		done = YES;
	}];
	BOOL delivered = AwaitFlag(^BOOL { return done; });
	CHECK(delivered, "own-log preparation completed");
	return delivered && ready;
}

@interface RewriteDetector : FlycutCredentialDetector
@property (atomic) NSUInteger scans;
@property (atomic) BOOL scannedOnMain;
@end

@implementation RewriteDetector
-(NSString *) credentialRuleInText:(NSString *)text minimumRandomLength:(NSUInteger)minimum signInLinks:(BOOL)signInLinks
{
	if ( [text hasPrefix:@"synthetic rewrite candidate"] ) {
		self.scans++;
		self.scannedOnMain |= [NSThread isMainThread];
	}
	return [super credentialRuleInText:text minimumRandomLength:minimum signInLinks:signInLinks];
}
@end

static void PersistedRewriteCheckpoint(void)
{
	SECTION("own-log maintenance: off-main, persistent checkpoint, invalidation and stop");
	NSString *folder = ScratchPath(@"checkpoint");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "checkpoint folder exists");
	NSString *path = [folder stringByAppendingPathComponent:@"checkpoint-mac.jsonl"];
	NSString *first = @"{\"v\":1,\"op\":\"put\",\"list\":0,\"id\":\"synthetic-id\",\"at\":100,\"contents\":\"synthetic rewrite candidate A\"}\n";
	CHECK([first writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil], "seeded an existing log");
	NSData *rules = [NSData dataWithContentsOfFile:[engineDirectory stringByAppendingPathComponent:@"credential-rules.json"]];
	RewriteDetector *detector = [[[RewriteDetector alloc] initWithRulesData:rules] autorelease];
	for ( NSUInteger launch = 0; launch < 4; launch++ ) {
		@autoreleasepool {
			FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:@"synthetic-checkpoint-fixture"] autorelease];
			TestMachine *machine = [[[TestMachine alloc] initNamed:@"checkpoint-mac" folder:folder crypto:crypto] autorelease];
			FlycutCredentialClassifier *classifier = [[[FlycutCredentialClassifier alloc] initWithDetector:detector] autorelease];
			[classifier setContentKey:crypto];
			[classifier setHistoryDB:machine.db];
			[machine.sync setClassifier:classifier];
			[machine.sync setSealingRevision:@"fixture-key-1"];
			if ( launch == 2 ) {
				NSDate *mtime = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] fileModificationDate];
				NSFileHandle *file = [NSFileHandle fileHandleForUpdatingAtPath:path];
				[file seekToFileOffset:[first rangeOfString:@"candidate A"].location + [@"candidate " length]];
				[file writeData:[@"B" dataUsingEncoding:NSUTF8StringEncoding]];
				[file closeFile];
				CHECK([[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: mtime} ofItemAtPath:path error:nil], "restored external edit mtime");
			}
			if ( launch == 3 )
				[classifier applyClass:FlycutCredentialClassCredential toContentId:[classifier contentIdOfText:@"synthetic rewrite candidate B"] at:200 machine:@"peer"];
			NSUInteger before = detector.scans;
			CHECK([machine.sync start], "startup accepted");
			CHECK(PrepareLog(machine.sync), "current startup supplies an upload snapshot");
			if ( launch <= 2 ) {
				CHECK(detector.scans - before == (launch == 1 ? 0 : 1), "only unchanged reopen skips the classifier scan");
				CHECK(!detector.scannedOnMain, "own-log classification ran off-main");
			}
			if ( launch == 3 ) {
				NSDictionary *put = [machine ownPutOf:@"synthetic-id"];
				CHECK([put objectForKey:@"enc"] && ![put objectForKey:@"contents"], "policy-only change seals the existing line before upload");
			}
			[machine.sync stop];
		}
	}
	@autoreleasepool {
		NSString *otherFolder = ScratchPath(@"interrupted-rewrite");
		CHECK([[NSFileManager defaultManager] createDirectoryAtPath:otherFolder withIntermediateDirectories:YES attributes:nil error:nil], "interruption folder exists");
		NSString *path = [otherFolder stringByAppendingPathComponent:@"interrupted-mac.jsonl"];
		CHECK([first writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil], "seeded the interrupted lifetime's log");
		FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:@"test-only-interrupted-rewrite"] autorelease];
		TestMachine *machine = [[[TestMachine alloc] initNamed:@"interrupted-mac" folder:otherFolder crypto:crypto] autorelease];
		[machine.classifier applyClass:FlycutCredentialClassCredential toContentId:[machine.classifier contentIdOfText:@"synthetic rewrite candidate A"] at:200 machine:@"peer"];
		CHECK([machine.sync start], "startup begins before an external replacement");
		__block BOOL stopped = NO;
		[machine.sync prepareOwnLogForUpload:^(NSData *log, NSNumber *fileNumber, BOOL (^isCurrent)(void)) {
			stopped = !log && !isCurrent;
		}];
		[machine.sync stop];
		CHECK(stopped, "stop denies the pending upload without waiting for the worker");
		CHECK([machine.sync start], "new lifetime starts after stop");
		__block BOOL done = NO, rejected = NO;
		[machine.sync prepareOwnLogForUpload:^(NSData *log, NSNumber *fileNumber, BOOL (^isCurrent)(void)) {
			rejected = !log && !isCurrent;
			done = YES;
		}];
		CHECK([first writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil], "externally replaced the captured file before its commit");
		CHECK(AwaitFlag(^BOOL { return done; }) && rejected, "stale scan cannot authorize upload");
		CHECK([[NSData dataWithContentsOfFile:path] isEqual:[first dataUsingEncoding:NSUTF8StringEncoding]], "the external replacement survives");
		CHECK(PrepareLog(machine.sync), "the replaced file can be validated by the next round");
		NSString *torn = [first substringToIndex:[first length] - 1];
		CHECK([torn writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil], "seeded an interrupted final line");
		CHECK(!PrepareLog(machine.sync), "an interrupted final line does not authorize upload");
		CHECK([first writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil], "repaired fixture log externally");
		CHECK(PrepareLog(machine.sync), "a failed scrub retries once its input is valid");
		[machine.sync stop];
	}
}

@interface NoNetworkMirror : FlycutServerMirror
@property (atomic, retain) NSData *uploaded;
@end

@implementation NoNetworkMirror
-(NSData *) request:(NSString *)method path:(NSString *)path query:(NSString *)query body:(NSData *)body
			headers:(NSDictionary *)headers response:(NSHTTPURLResponse **)responseOut error:(NSString **)errorOut
{
	BOOL listing = [method isEqual:@"GET"] && [path isEqual:@"/v1/logs"];
	BOOL put = [method isEqual:@"PUT"] && [path isEqual:@"/v1/logs/checkpoint-mac"];
	if ( put )
		self.uploaded = body;
	*responseOut = [[[NSHTTPURLResponse alloc] initWithURL:[self serverURL] statusCode:listing ? 200 : put ? 204 : 500
		HTTPVersion:@"HTTP/1.1" headerFields:@{}] autorelease];
	return listing ? [@"[]" dataUsingEncoding:NSUTF8StringEncoding] : [NSData data];
}
-(void) dealloc
{
	[_uploaded release];
	[super dealloc];
}
@end

static void MirrorWaitsForApprovedSnapshot(void)
{
	SECTION("mirror: every successful download phase requires an upload permit");
	NoNetworkMirror *mirror = [[[NoNetworkMirror alloc] initWithServerURL:[NSURL URLWithString:@"https://unused.invalid"]
		token:@"synthetic" localFolder:ScratchPath(@"mirror") machineId:@"checkpoint-mac"] autorelease];
	__block FlycutOwnLogCompletion permit = nil;
	[mirror setBeforeUpload:^(FlycutOwnLogCompletion completion) { permit = [completion copy]; }];
	__block BOOL done = NO;
	[mirror syncWithCompletion:^(BOOL downloaded) { done = YES; }];
	CHECK(AwaitFlag(^BOOL { return permit != nil || done; }) && permit && !done && !mirror.uploaded, "a no-change round waits for approval");
	if ( permit ) {
		permit(nil, nil, nil);
		[permit release];
		permit = nil;
	}
	CHECK(done && !mirror.uploaded, "a failed scrub does not upload");
	done = NO;
	[mirror syncWithCompletion:^(BOOL downloaded) { done = YES; }];
	CHECK(AwaitFlag(^BOOL { return permit != nil || done; }) && permit && !done, "the next round waits again");
	NSData *expected = [@"{\"v\":1,\"op\":\"clear\"}\n" dataUsingEncoding:NSUTF8StringEncoding];
	if ( permit ) {
		permit(expected, @123, ^BOOL { return YES; });
		[permit release];
		permit = nil;
	}
	CHECK(AwaitFlag(^BOOL { return done; }) && [mirror.uploaded isEqual:expected], "uploads the approved bytes, not a new file read");
	[mirror stop];
}

static void FirstExportAppliesPeerDeletions(void)
{
	SECTION("first export: peer deletions precede local history export");
	NSString *folder = ScratchPath(@"bootstrap");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "bootstrap folder exists");
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"bootstrap-mac" folder:folder crypto:nil] autorelease];
	NSString *deleted = [[machine copyText:@"synthetic deleted prior history"] clipId];
	NSString *kept = [[machine copyText:@"synthetic copy while starting"] clipId];
	NSData *remote = [[NSString stringWithFormat:@"{\"v\":1,\"op\":\"del\",\"list\":0,\"id\":\"%@\",\"at\":100,\"m\":\"peer\"}\n", deleted] dataUsingEncoding:NSUTF8StringEncoding];
	NSString *placeholder = [folder stringByAppendingPathComponent:@".peer.jsonl.icloud"];
	CHECK([[NSData data] writeToFile:placeholder atomically:YES], "peer history is still a placeholder");
	CHECK([machine.sync start] && !PrepareLog(machine.sync) && [machine.sync needsInitialExport], "an unresolved peer blocks bootstrap export");
	CHECK([remote writeToFile:[folder stringByAppendingPathComponent:@"peer.jsonl"] atomically:YES], "seeded a peer deletion");
	CHECK([[NSFileManager defaultManager] removeItemAtPath:placeholder error:nil], "peer placeholder resolved");
	[machine.sync stop];
	CHECK([machine.sync start] && PrepareLog(machine.sync), "first export completes after polling the peer");
	CHECK(![machine has:deleted] && ![machine ownPutOf:deleted] && [machine ownLinesOf:@"put" id:kept] == 1,
		"the deletion stands and the local copy is exported once");
	NSArray *rows = [machine.db clippingsInList:FlycutHistoryListClippings withDisplayLength:40];
	CHECK([rows count] == 1 && [[(FlycutClipping *)[rows firstObject] clipId] isEqual:kept], "SQLite agrees with the store after bootstrap");
	[machine.sync stop];
}

static void FailedAppendBlocksUpload(void)
{
	SECTION("own-log write failure survives log repair and sync restart");
	NSString *folder = ScratchPath(@"failed-append");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "append fixture folder exists");
	NSString *path = [folder stringByAppendingPathComponent:@"failed-append.jsonl"];
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"failed-append" folder:folder crypto:nil] autorelease];
	CHECK([machine.sync start] && PrepareLog(machine.sync), "initial history is ready");
	CHECK([[NSFileManager defaultManager] removeItemAtPath:path error:nil] &&
		[[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:NO attributes:nil error:nil], "own path refuses append");
	[machine copyText:@"synthetic unlogged put"];
	CHECK([[NSFileManager defaultManager] removeItemAtPath:path error:nil] && [[NSData data] writeToFile:path atomically:YES], "restored an apparently valid log");
	CHECK(!PrepareLog(machine.sync), "a repaired path does not prove a failed put was logged");
	[machine.sync stop];
	TestMachine *reopened = [[[TestMachine alloc] initNamed:@"failed-append" folder:folder crypto:nil] autorelease];
	NSString *writeKey = [@"sync-own-log-write:" stringByAppendingString:path];
	CHECK([[reopened.db metaValueForKey:writeKey] isEqual:@"pending"], "new sync instance starts with the persisted pending marker");
	FlycutClipping *beforeStart = [reopened copyText:@"synthetic save before deferred start"];
	[reopened.sync store:reopened.history didSaveClipping:beforeStart];
	CHECK([[reopened.db metaValueForKey:writeKey] isEqual:@"pending"] && [[NSData dataWithContentsOfFile:path] isEqual:[NSData data]],
		"save and edit before start cannot overwrite the pending marker or append");
	CHECK([reopened.sync start] && !PrepareLog(reopened.sync), "a fresh sync instance still refuses to upload the incomplete history");
	[reopened.sync stop];
}

static void AppendRechecksPendingMarker(void)
{
	SECTION("append rechecks a marker written after sync initialization");
	NSString *folder = ScratchPath(@"late-pending");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "late marker fixture exists");
	NSString *path = [folder stringByAppendingPathComponent:@"late-pending.jsonl"];
	CHECK([[NSData data] writeToFile:path atomically:YES], "seeded an empty own log");
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"late-pending" folder:folder crypto:nil] autorelease];
	NSString *key = [@"sync-own-log-write:" stringByAppendingString:path];
	CHECK([machine.db setMetaValue:@"pending" forKey:key], "wrote a pending marker after constructing sync");
	[machine copyText:@"synthetic save after the pending marker"];
	CHECK([[machine.db metaValueForKey:key] isEqual:@"pending"] && [[NSData dataWithContentsOfFile:path] isEqual:[NSData data]],
		"append observes the newly pending marker and leaves the log unchanged");
	CHECK([machine.sync start] && !PrepareLog(machine.sync), "newly pending state denies upload");
	[machine.sync stop];
}

static void RejectedSQLiteLatchSurvivesReopen(void)
{
	SECTION("local file latch survives when SQLite rejects both pending writes");
	NSString *folder = ScratchPath(@"sqlite-latch");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "SQLite latch fixture exists");
	NSString *path = [folder stringByAppendingPathComponent:@"sqlite-latch.jsonl"];
	NSString *key = [@"sync-own-log-write:" stringByAppendingString:path];
	CHECK([[NSData data] writeToFile:path atomically:YES], "seeded an existing own log");
	@autoreleasepool {
		TestMachine *machine = [[[TestMachine alloc] initNamed:@"sqlite-latch" folder:folder crypto:nil] autorelease];
		sqlite3 *db = NULL;
		CHECK(sqlite3_open([ScratchPath(@"sqlite-latch.sqlite") fileSystemRepresentation], &db) == SQLITE_OK, "opened synthetic SQLite for error injection");
		CHECK(sqlite3_exec(db, "CREATE TRIGGER reject_pending BEFORE INSERT ON meta WHEN new.key LIKE 'sync-own-log-write:%' AND new.value = 'pending' BEGIN SELECT RAISE(ABORT, 'synthetic pending write failure'); END", NULL, NULL, NULL) == SQLITE_OK, "SQLite rejects every attempt to persist pending");
		[machine copyText:@"synthetic local save while SQLite rejects the marker"];
		CHECK([machine.db metaValueForKey:key] == nil && [[NSData dataWithContentsOfFile:path] isEqual:[NSData data]], "neither SQLite nor the log recorded the append");
		CHECK([machine.sync start] && !PrepareLog(machine.sync), "current instance denies upload");
		[machine.sync stop];
		CHECK(sqlite3_exec(db, "DROP TRIGGER reject_pending", NULL, NULL, NULL) == SQLITE_OK && sqlite3_close(db) == SQLITE_OK, "SQLite faults cleared before reopening");
	}
	TestMachine *reopened = [[[TestMachine alloc] initNamed:@"sqlite-latch" folder:folder crypto:nil] autorelease];
	[reopened copyText:@"synthetic pre-start save after SQLite recovered"];
	CHECK([[NSData dataWithContentsOfFile:path] isEqual:[NSData data]], "fallback blocks a save before start after reopening");
	CHECK([reopened.sync start] && !PrepareLog(reopened.sync), "fallback survives reopening with healthy SQLite and a valid log");
	[reopened.sync stop];
}

@interface UnreadableWriteLatchDB : FlycutHistoryDB
@end

@implementation UnreadableWriteLatchDB
-(BOOL) readMetaValue:(NSString **)value forKey:(NSString *)key
{
	if ( [key hasPrefix:@"sync-own-log-write:"] ) {
		*value = nil;
		return NO;
	}
	return [super readMetaValue:value forKey:key];
}
@end

static void UnreadableLatchWithLocalSaveSurvivesReopen(void)
{
	SECTION("unreadable local write latch is recorded when a pre-start save cannot sync");
	NSString *name = @"unreadable-latch";
	NSString *folder = ScratchPath(name);
	NSString *path = [folder stringByAppendingPathComponent:@"unreadable-latch.jsonl"];
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil]
		&& [[NSData data] writeToFile:path atomically:YES], "seeded a valid empty own log");
	@autoreleasepool {
		FlycutHistoryDB *db = [[[UnreadableWriteLatchDB alloc] initWithPath:ScratchPath(@"unreadable-latch.sqlite")] autorelease];
		CHECK([db setMetaValue:name forKey:@"sync-machine-id"], "seeded the synthetic machine id");
		FlycutStore *history = [[[FlycutStore alloc] initRemembering:10 displaying:10 withDisplayLength:40] autorelease];
		FlycutStore *favorites = [[[FlycutStore alloc] initRemembering:10 displaying:10 withDisplayLength:40] autorelease];
		favorites.persistenceListId = FlycutHistoryListFavorites;
		FlycutFolderSync *sync = [[[FlycutFolderSync alloc] initWithFolder:folder historyDB:db clippingStore:history favoritesStore:favorites] autorelease];
		history.persistence = sync;
		[history addClipping:@"synthetic save behind unreadable latch" ofType:@"public.utf8-plain-text" fromAppLocalizedName:nil fromAppBundleURL:nil atTimestamp:1];
		CHECK([[db clippingsInList:FlycutHistoryListClippings withDisplayLength:40] count] == 1
			&& [[NSData dataWithContentsOfFile:path] isEqual:[NSData data]], "save reaches SQLite but not the sync log");
		CHECK([sync start] && !PrepareLog(sync), "unreadable state blocks upload in the current instance");
		[sync stop];
		history.persistence = nil;
	}
	TestMachine *reopened = [[[TestMachine alloc] initNamed:name folder:folder crypto:nil] autorelease];
	CHECK([[reopened.db metaValueForKey:[@"sync-own-log-write:" stringByAppendingString:path]] isEqual:@"pending"], "healthy reopen finds the write block persisted");
	CHECK([reopened.sync start] && !PrepareLog(reopened.sync), "healthy reopen cannot upload the log missing the saved event");
	[reopened.sync stop];
}

static void IncompletePollRevokesPermit(void)
{
	SECTION("a newer incomplete peer poll revokes a validated upload permit");
	NSString *folder = ScratchPath(@"permit-poll");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "permit fixture folder exists");
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"permit-poll" folder:folder crypto:nil] autorelease];
	CHECK([machine.sync start], "permit fixture started");
	__block BOOL done = NO;
	__block BOOL (^permit)(void) = nil;
	[machine.sync prepareOwnLogForUpload:^(NSData *log, NSNumber *fileNumber, BOOL (^isCurrent)(void)) {
		permit = [isCurrent copy];
		done = YES;
	}];
	CHECK(AwaitFlag(^BOOL { return done; }) && permit && permit(), "initial permit is current");
	CHECK([@"{" writeToFile:[folder stringByAppendingPathComponent:@"peer.jsonl"] atomically:YES encoding:NSUTF8StringEncoding error:nil], "peer append is incomplete");
	[machine.sync poll];
	CHECK(permit && !permit(), "an incomplete peer poll invalidates an issued permit");
	[permit release];
	[machine.sync stop];
}

@interface UnencodableClipping : FlycutClipping
@end

@implementation UnencodableClipping
-(NSString *) appLocalizedName { return (id)[NSDate date]; }
@end

static void BootstrapRejectsUnencodableHistory(void)
{
	SECTION("first export leaves history pending if any put cannot be encoded");
	NSString *folder = ScratchPath(@"encode-bootstrap");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "encoding fixture folder exists");
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"encode-bootstrap" folder:folder crypto:nil] autorelease];
	UnencodableClipping *bad = [[[UnencodableClipping alloc] initWithContents:@"synthetic bootstrap encoding failure"
		withType:@"public.utf8-plain-text" withDisplayLength:40 withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:1] autorelease];
	[bad setClipId:@"bad-bootstrap-put"];
	[machine.history loadPersistedClippings:@[bad]];
	[machine copyText:@"synthetic bootstrap valid put"];
	NSString *path = [folder stringByAppendingPathComponent:@"encode-bootstrap.jsonl"];
	CHECK([machine.sync start] && !PrepareLog(machine.sync) && [machine.sync needsInitialExport], "failed encoding does not complete bootstrap");
	CHECK(![[NSFileManager defaultManager] fileExistsAtPath:path], "no partial bootstrap export was published");
	[machine.sync stop];
}

static BOOL shortNextAppend;

ssize_t FlycutEngineTestAppend(int fd, const void *bytes, size_t count)
{
	if ( shortNextAppend ) {
		shortNextAppend = NO;
		const char *newline = memchr(bytes, '\n', count);
		if ( newline )
			count = (size_t)(newline - (const char *)bytes + 1);
	}
	return write(fd, bytes, count);
}

static void CompleteLinesFromShortWriteCannotUpload(void)
{
	SECTION("a short append ending on a complete line is still blocked");
	NSString *folder = ScratchPath(@"short-append");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "short-write fixture folder exists");
	NSString *path = [folder stringByAppendingPathComponent:@"short-append.jsonl"];
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"short-append" folder:folder crypto:nil] autorelease];
	CHECK([machine.sync start] && PrepareLog(machine.sync), "short-write fixture is ready");
	NSString *a = [[machine copyText:@"synthetic first short-write removal"] clipId];
	NSString *b = [[machine copyText:@"synthetic other short-write removal"] clipId];
	shortNextAppend = YES;
	[machine.history removeClippingsWithIds:[NSSet setWithObjects:a, b, nil]];
	NSData *log = [NSData dataWithContentsOfFile:path];
	CHECK(!shortNextAppend && [machine ownLinesOf:@"del" id:nil] == 1 && [log length] > 0
		&& ((const char *)[log bytes])[[log length] - 1] == '\n', "fault injection wrote one entire line of a two-line append");
	CHECK(!PrepareLog(machine.sync), "valid JSONL prefix does not clear a failed append");
	[machine.sync stop];
}

static void PurgeKeepsCleanupUntilItCanFinish(void)
{
	SECTION("purge requires a durable cleanup record and retains it on unlink failure");
	NSString *folder = ScratchPath(@"cleanup-gate");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "cleanup fixture folder exists");
	NSString *path = [folder stringByAppendingPathComponent:@"cleanup-gate.jsonl"];
	NSString *cleanupKey = [@"sync-own-log-cleanup:" stringByAppendingString:path];
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"cleanup-gate" folder:folder crypto:nil] autorelease];
	NSString *address = [FlycutBlobStore addressOfData:[@"synthetic purge blob" dataUsingEncoding:NSUTF8StringEncoding]];
	NSString *blob = [[FlycutFolderSync blobDirectoryForMachine:@"cleanup-gate" inFolder:folder] stringByAppendingPathComponent:address];
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:blob withIntermediateDirectories:YES attributes:nil error:nil], "a directory at the blob address forces unlink to fail");
	NSString *put = [NSString stringWithFormat:@"{\"v\":1,\"op\":\"put\",\"list\":0,\"id\":\"dead\",\"at\":1,\"contents\":\"synthetic purge text\",\"items\":[[{\"b\":\"%@\"}]]}\n", address];
	CHECK([machine.sync start] && PrepareLog(machine.sync) && [put writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil], "seeded own log with a purge target");
	sqlite3 *db = NULL;
	NSString *dbPath = ScratchPath(@"cleanup-gate.sqlite");
	CHECK(sqlite3_open([dbPath fileSystemRepresentation], &db) == SQLITE_OK, "opened synthetic database for fault injection");
	CHECK(sqlite3_exec(db, "CREATE TRIGGER reject_cleanup BEFORE INSERT ON meta WHEN new.key LIKE 'sync-own-log-cleanup:%' BEGIN SELECT RAISE(ABORT, 'synthetic cleanup failure'); END", NULL, NULL, NULL) == SQLITE_OK, "SQLite rejects cleanup writes only");
	[machine.sync purgeEntries:@[@{@"list": @0, @"id": @"dead"}]];
	CHECK(!PrepareLog(machine.sync) && [machine ownPutOf:@"dead"], "no replacement or permit if cleanup record cannot be stored");
	CHECK(sqlite3_exec(db, "DROP TRIGGER reject_cleanup", NULL, NULL, NULL) == SQLITE_OK && sqlite3_close(db) == SQLITE_OK, "restored metadata writes");
	CHECK(!PrepareLog(machine.sync) && ![machine ownPutOf:@"dead"], "replacement committed but unlink failure denies upload");
	CHECK([[machine.db metaValueForKey:cleanupKey] containsString:address], "failed unlink retains its durable cleanup record");
	CHECK([[NSFileManager defaultManager] removeItemAtPath:blob error:nil], "fixed synthetic unlink obstruction");
	CHECK(PrepareLog(machine.sync) && [[machine.db metaValueForKey:cleanupKey] isEqual:@"[]"], "retry completes cleanup before allowing upload");
	[machine.sync stop];
}

static void RuntimeAppendDoesNotMaskLaunchCompaction(void)
{
	SECTION("a runtime append checkpoint cannot stand in for startup compaction");
	NSString *folder = ScratchPath(@"startup-compaction");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "compaction fixture folder exists");
	NSString *clipID = nil;
	@autoreleasepool {
		TestMachine *machine = [[[TestMachine alloc] initNamed:@"startup-compaction" folder:folder crypto:nil] autorelease];
		[machine.sync setCompactionThreshold:4];
		CHECK([machine.sync start] && PrepareLog(machine.sync), "initial launch checked compaction below threshold");
		FlycutClipping *clip = [machine copyText:@"synthetic repeated compaction put"];
		clipID = [[clip clipId] copy];
		for (NSUInteger i = 0; i < 6; i++)
			[machine.sync store:machine.history didSaveClipping:clip];
		CHECK(PrepareLog(machine.sync) && [machine ownLinesOf:@"put" id:clipID] == 7, "runtime round validated the appends without compacting");
		[machine.sync stop];
	}
	TestMachine *reopened = [[[TestMachine alloc] initNamed:@"startup-compaction" folder:folder crypto:nil] autorelease];
	[reopened.sync setCompactionThreshold:4];
	CHECK([reopened.sync start] && PrepareLog(reopened.sync) && [reopened ownLinesOf:@"put" id:clipID] == 1, "next launch still compacts the threshold-crossing log");
	[reopened.sync stop];
	[clipID release];
}

static void SyncClassesAndPurges(void)
{
	SECTION("folder sync: classes, purges, tombstones, own-log scrub");
	NSString *folder = ScratchPath(@"folder");
	[[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
	NSString *token = [@[@"engine", @"tests", @"token", @"7f3a"] componentsJoinedByString:@"-"];
	FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:token] autorelease];
	TestMachine *a = [[[TestMachine alloc] initNamed:@"mac-a" folder:folder crypto:crypto] autorelease];
	TestMachine *b = [[[TestMachine alloc] initNamed:@"mac-b" folder:folder crypto:crypto] autorelease];
	CHECK([a.sync start] && [b.sync start], "both machines start");
	CHECK(PrepareLog(a.sync) && PrepareLog(b.sync), "both machines finish startup");

	NSString *plainText = @"a note copied on mac-a for the purge test", *secretText = @"Jk7Rw2Xn5Bq9Lt";
	FlycutClipping *note = [a copyText:plainText];
	FlycutClipping *secret = [a copyText:secretText];
	FlycutClipping *other = [a copyText:@"another plain note from mac-a"];
	NSString *noteId = [note clipId], *secretId = [secret clipId], *otherId = [other clipId];
	NSDictionary *notePut = [a ownPutOf:noteId], *secretPut = [a ownPutOf:secretId];
	CHECK([[notePut objectForKey:@"cid"] isEqualToString:[crypto contentIdOfText:plainText]], "a put carries the text's cid");
	CHECK([notePut objectForKey:@"contents"] && ![notePut objectForKey:@"enc"], "plain text is written in the open");
	CHECK([secretPut objectForKey:@"enc"] && ![secretPut objectForKey:@"contents"], "a credential is sealed");
	CHECK([[secretPut objectForKey:@"cid"] isEqualToString:[crypto contentIdOfText:secretText]], "a sealed put carries the cid too");

	CHECK(PrepareLog(b.sync), "mac-b applies mac-a's puts before its upload");
	CHECK([b has:noteId] && [b has:secretId] && [b has:otherId], "mac-b has mac-a's clippings");

	// Classes: mac-b says the note is a credential; mac-a seals its own line of it.
	[b.sync classifyContentIds:@[[crypto contentIdOfText:plainText]] as:FlycutCredentialClassCredential];
	CHECK([b ownLinesOf:@"class" id:nil] == 1, "mac-b wrote a class event");
	CHECK([b.classifier isCredentialText:plainText], "mac-b counts it a credential");
	CHECK(PrepareLog(a.sync), "mac-a applies the credential class before its upload");
	CHECK([a.classifier isCredentialText:plainText], "mac-a took the class");
	CHECK([[a ownPutOf:noteId] objectForKey:@"enc"] && ![[a ownPutOf:noteId] objectForKey:@"contents"], "mac-a sealed its own line of the text");
	// And back: plain opens it again, and the secret marked plain is opened too.
	[b.sync classifyContentIds:@[[crypto contentIdOfText:plainText], [crypto contentIdOfText:secretText]] as:FlycutCredentialClassPlain];
	CHECK(PrepareLog(a.sync), "mac-a applies plain classes before its upload");
	CHECK([[[a ownPutOf:noteId] objectForKey:@"contents"] isEqualToString:plainText], "mac-a opened its line again");
	CHECK([[[a ownPutOf:secretId] objectForKey:@"contents"] isEqualToString:secretText], "a rules credential classified plain is opened");
	CHECK(![a.classifier isCredentialText:secretText], "and no longer counts");

	// Purge on mac-b of a clipping mac-a wrote: gone on both, mac-a's own lines of it scrubbed, mac-b's clipboard told.
	[b.sync purgeEntries:@[@{@"list": @0, @"id": noteId}]];
	CHECK(![b has:noteId], "purged on mac-b");
	CHECK([b ownLinesOf:@"purge" id:noteId] == 1, "mac-b wrote a purge");
	CHECK([b.purgedTexts containsObject:plainText], "mac-b was told the purged text");
	CHECK(PrepareLog(a.sync), "mac-a completes the remote purge before its upload");
	CHECK(![a has:noteId], "purged on mac-a");
	CHECK([a ownLinesOf:@"put" id:noteId] == 0, "mac-a's own put lines of it are gone");
	CHECK([a.purgedTexts containsObject:plainText], "mac-a was told the purged text");
	CHECK([a has:otherId], "other clippings stay");

	// Tombstone: an older put of it from a third machine doesn't bring it back.
	NSMutableDictionary *stale = [[notePut mutableCopy] autorelease];
	[stale setObject:@"mac-c" forKey:@"m"];
	[stale setObject:@([[notePut objectForKey:@"at"] longLongValue] + 1) forKey:@"at"];
	NSMutableData *line = [[[NSJSONSerialization dataWithJSONObject:stale options:0 error:nil] mutableCopy] autorelease];
	[line appendBytes:"\n" length:1];
	[line writeToFile:[folder stringByAppendingPathComponent:@"mac-c.jsonl"] atomically:YES];
	[a.sync poll];
	[b.sync poll];
	CHECK(![a has:noteId] && ![b has:noteId], "an older put after the purge is ignored on both");

	// A user delete of the machine's own clipping: its own put lines go at once.
	[a.history purgeClippingsWithIds:[NSSet setWithObject:otherId]];
	CHECK(PrepareLog(a.sync), "mac-a completes the local purge before its upload");
	CHECK([a ownLinesOf:@"put" id:otherId] == 0 && [a ownLinesOf:@"purge" id:otherId] == 1, "a delete writes a purge and scrubs the own log");
	[b.sync poll];
	CHECK(![b has:otherId], "mac-b drops it");

	// A purge of an id mac-a never had still goes out.
	[a.sync purgeEntries:@[@{@"list": @1, @"id": @"no-such-clipping"}]];
	CHECK([a ownLinesOf:@"purge" id:@"no-such-clipping"] == 1, "a purge of an unknown id is written");

	// Compaction keeps purges and classes.
	FlycutClipping *busy = [a copyText:@"a clipping saved many times over"];
	for ( int i = 0; i < 30; i++ )
		[a.sync store:a.history didSaveClipping:busy];
	[a.sync stop];
	TestMachine *again = [[[TestMachine alloc] initNamed:@"mac-a" folder:folder crypto:crypto] autorelease];
	[again.sync setCompactionThreshold:10];
	CHECK([again.sync start], "mac-a starts again");
	CHECK(PrepareLog(again.sync), "mac-a finishes startup compaction");
	CHECK([again ownLinesOf:@"put" id:[busy clipId]] == 1, "compaction keeps one put");
	CHECK([again ownLinesOf:@"purge" id:otherId] == 1 && [again ownLinesOf:@"purge" id:@"no-such-clipping"] == 1, "compaction keeps purges");
	CHECK([again ownLinesOf:@"put" id:otherId] == 0, "and the purged clipping stays gone");
}

// What a store reported to its persistence, by clipping id.
@interface RecordingPersistence : NSObject <FlycutStorePersistence>
@property (nonatomic, retain) NSMutableArray *saved, *removed, *dropped, *purged;
@end
@implementation RecordingPersistence
@synthesize saved, removed, dropped, purged;
-(instancetype) init
{
	self = [super init];
	saved = [[NSMutableArray alloc] init]; removed = [[NSMutableArray alloc] init];
	dropped = [[NSMutableArray alloc] init]; purged = [[NSMutableArray alloc] init];
	return self;
}
- (void)store:(FlycutStore *)store didSaveClipping:(FlycutClipping *)clipping { [saved addObject:[clipping clipId]]; }
- (void)store:(FlycutStore *)store didRemoveClippings:(NSArray *)clippings { [removed addObjectsFromArray:[clippings valueForKey:@"clipId"]]; }
- (void)store:(FlycutStore *)store didDropClippings:(NSArray *)clippings { [dropped addObjectsFromArray:[clippings valueForKey:@"clipId"]]; }
- (void)store:(FlycutStore *)store didPurgeClippings:(NSArray *)clippings { [purged addObjectsFromArray:[clippings valueForKey:@"clipId"]]; }
- (void)storeDidClear:(FlycutStore *)store {}
-(void) dealloc { [saved release]; [removed release]; [dropped release]; [purged release]; [super dealloc]; }
@end

static NSString *const kImageDescription = @"[image: PNG, 2×2, 70 bytes]";

// An image copy; relayed ones also offer Universal Clipboard's empty marker flavor, as macOS gives them.
static FlycutClipping *ImageCopy(NSString *clipId, NSString *png, NSInteger timestamp, double rank, BOOL relayed)
{
	FlycutClipping *clipping = [[[FlycutClipping alloc] initWithContents:kImageDescription withType:@"public.png" withDisplayLength:40
													withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:timestamp] autorelease];
	NSMutableArray *item = [NSMutableArray arrayWithObject:@{@"t": @"public.png", @"b": png, @"n": @70}];
	if ( relayed )
		[item addObject:@{@"t": @"com.apple.is-remote-clipboard", @"b": @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", @"n": @0}];
	[clipping setItems:@[item]];
	[clipping setContentsDescribeItems:YES];
	[clipping setRelayed:relayed];
	[clipping setClipId:clipId];
	[clipping setRank:rank];
	return clipping;
}

static FlycutClipping *TextCopy(NSString *clipId, NSString *text, NSInteger timestamp, double rank, BOOL relayed)
{
	FlycutClipping *clipping = [[[FlycutClipping alloc] initWithContents:text withType:@"public.utf8-plain-text" withDisplayLength:40
													withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:timestamp] autorelease];
	[clipping setRelayed:relayed];
	[clipping setClipId:clipId];
	[clipping setRank:rank];
	return clipping;
}

static NSArray *Ids(FlycutStore *store)
{
	return [[store allClippings] valueForKey:@"clipId"];
}

static void SetArgumentDefault(NSString *key, id value)
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	NSMutableDictionary *arguments = [[[defaults volatileDomainForName:NSArgumentDomain] mutableCopy] autorelease] ?: [NSMutableDictionary dictionary];
	if ( value )
		[arguments setObject:value forKey:key];
	else
		[arguments removeObjectForKey:key];
	[defaults removeVolatileDomainForName:NSArgumentDomain];
	[defaults setVolatileDomain:arguments forName:NSArgumentDomain];
}

static void RelayedCopiesInStore(void)
{
	SECTION("Universal Clipboard copies: one entry, the copying machine's");
	NSString *png = @"1d8258c15d97aaaa1d8258c15d97aaaa1d8258c15d97aaaa1d8258c15d97aaaa";
	NSString *otherPng = @"77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa";
	NSString *recognized = @"fixture words";
	SetArgumentDefault(FlycutMergeRelayedCopies, nil);

	// The copying machine's entry first, then the relayed copy from the pasteboard.
	FlycutStore *store = [[[FlycutStore alloc] init] autorelease];
	RecordingPersistence *persistence = [[[RecordingPersistence alloc] init] autorelease];
	store.persistence = persistence;
	CHECK([store mergesRelayedCopies], "merging is on without a saved preference");
	[store addClipping:ImageCopy(@"ORIGINAL", png, 100, 0, NO)];
	FlycutClipping *relayed = ImageCopy(@"RELAYED", png, 103, 0, YES);
	CHECK([store holdsCopyRelayedAs:relayed], "the relayed image is recognized as the same copy, marker aside");
	[store addClipping:relayed];
	CHECK([Ids(store) isEqual:@[@"ORIGINAL"]] && ![persistence.saved containsObject:@"RELAYED"], "a relayed copy of a held clipping isn't recorded");

	// The same copy arriving from the copying machine's log after this machine recorded the relayed one.
	store = [[[FlycutStore alloc] init] autorelease];
	persistence = [[[RecordingPersistence alloc] init] autorelease];
	store.persistence = persistence;
	[store addClipping:ImageCopy(@"RELAYED", png, 103, 0, YES)];
	CHECK([Ids(store) isEqual:@[@"RELAYED"]], "a relayed copy nobody else recorded is kept (an iPhone's)");
	[store placeClippings:@[ImageCopy(@"ORIGINAL", png, 100, -5, NO)]];
	CHECK([Ids(store) isEqual:@[@"ORIGINAL"]], "the copying machine's entry replaces the relayed one, even ranked lower");
	CHECK([persistence.dropped isEqual:@[@"RELAYED"]] && [persistence.removed count] == 0 && [persistence.purged count] == 0,
		  "the relayed copy is dropped here only, not deleted or purged everywhere");

	// Another machine's relayed copy arriving after the copying machine's entry.
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:ImageCopy(@"ORIGINAL", png, 100, 0, NO)];
	[store placeClippings:@[ImageCopy(@"RELAYED", png, 104, 50, YES)]];
	CHECK([Ids(store) isEqual:@[@"ORIGINAL"]], "another machine's relayed copy isn't placed, though ranked higher");

	// The copy written back with its recognized text is relayed again, before and after the text reaches here.
	store = [[[FlycutStore alloc] init] autorelease];
	FlycutClipping *original = ImageCopy(@"ORIGINAL", png, 100, 0, NO);
	[store addClipping:original];
	FlycutClipping *echo = TextCopy(@"ECHO", recognized, 130, 0, YES);
	[echo setItems:@[@[@{@"t": @"public.png", @"b": png, @"n": @70}, @{@"t": @"public.utf8-plain-text", @"b": otherPng, @"n": @60},
						@{@"t": @"com.apple.is-remote-clipboard", @"b": png, @"n": @0}]]];
	[store addClipping:echo];
	CHECK([Ids(store) count] == 2, "the rewritten copy waits while the original has no text yet");
	[original setContentsDescribeItems:NO];
	[original setContents:recognized];
	[original setHasRecognizedText:YES];
	[store persistUpdatedClipping:original];
	CHECK([Ids(store) isEqual:@[@"ORIGINAL"]], "the original's recognized text makes the rewritten copy the same copy");
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:ImageCopy(@"ORIGINAL", png, 100, 0, NO)];
	FlycutClipping *recognizedOriginal = ImageCopy(@"ORIGINAL", png, 100, 0, NO);
	[recognizedOriginal setContentsDescribeItems:NO];
	[recognizedOriginal setContents:recognized];
	[store placeClippings:@[recognizedOriginal]];
	[store addClipping:[[echo retain] autorelease]];
	CHECK([Ids(store) isEqual:@[@"ORIGINAL"]], "a rewritten copy relayed after the text arrived isn't recorded");

	// Text copies, both orders.
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:TextCopy(@"TEXT", @"copied on the other Mac", 200, 0, NO)];
	[store addClipping:TextCopy(@"TEXT-RELAYED", @"copied on the other Mac", 201, 0, YES)];
	CHECK([Ids(store) isEqual:@[@"TEXT"]], "a relayed text copy isn't recorded twice");
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:TextCopy(@"TEXT-RELAYED", @"copied on the other Mac", 201, 0, YES)];
	[store placeClippings:@[TextCopy(@"TEXT", @"copied on the other Mac", 200, 0, NO)]];
	CHECK([Ids(store) isEqual:@[@"TEXT"]], "the copying machine's text replaces the relayed one");
	// FlyCut 1.9.8.7 kept the byte order mark Universal Clipboard put in front of some relayed text.
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:TextCopy(@"TEXT", @"copied on the other Mac", 200, 0, NO)];
	[store placeClippings:@[TextCopy(@"TEXT-BOM", @"\uFEFFcopied on the other Mac", 201, 5, YES)]];
	CHECK([Ids(store) isEqual:@[@"TEXT"]], "a relayed copy carrying a leading byte order mark is the same copy");

	// With duplicates hidden, as a user can set it, a relayed copy ranked higher must not win as the newest duplicate.
	SetArgumentDefault(@"removeDuplicates", @YES);
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:TextCopy(@"TEXT", @"copied on the other Mac", 200, 0, NO)];
	[store placeClippings:@[TextCopy(@"TEXT-RELAYED", @"copied on the other Mac", 201, 1e12, YES)]];
	CHECK([Ids(store) isEqual:@[@"TEXT"]], "hiding duplicates keeps the copying machine's text, not the higher-ranked relayed one");
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:TextCopy(@"TEXT-RELAYED", @"copied on the other Mac", 201, 0, YES)];
	[store addClipping:TextCopy(@"TEXT", @"copied on the other Mac", 202, 0, NO)];
	CHECK([Ids(store) isEqual:@[@"TEXT"]], "and an own copy replaces the relayed one");
	SetArgumentDefault(@"removeDuplicates", nil);

	// Two Macs both record an iPhone's copy: every machine keeps the earlier.
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:TextCopy(@"B-LATER", @"copied on an iPhone", 301, 0, YES)];
	[store placeClippings:@[TextCopy(@"A-EARLIER", @"copied on an iPhone", 300, -1, YES)]];
	CHECK([Ids(store) isEqual:@[@"A-EARLIER"]], "of two relayed copies the earlier stays");
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:TextCopy(@"A-EARLIER", @"copied on an iPhone", 300, 0, YES)];
	[store placeClippings:@[TextCopy(@"B-LATER", @"copied on an iPhone", 301, 5, YES)]];
	CHECK([Ids(store) isEqual:@[@"A-EARLIER"]], "on the other machine too");

	// Not the same copy: other data, or copied long apart.
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:ImageCopy(@"ORIGINAL", png, 100, 0, NO)];
	[store addClipping:ImageCopy(@"OTHER", otherPng, 101, 0, YES)];
	[store addClipping:ImageCopy(@"LATER", png, 100 + FlycutRelayedCopySeconds + 1, 0, YES)];
	CHECK([Ids(store) count] == 3, "other images and copies made far apart are kept");

	// Nor one near only to a hidden copy: chained, copies would reach ever further from what is shown.
	store = [[[FlycutStore alloc] init] autorelease];
	[store placeClippings:@[ImageCopy(@"ORIGINAL", png, 1000, 1, NO), ImageCopy(@"RELAYED", png, 1003, 2, YES), ImageCopy(@"CHAINED", png, 1301, 3, YES)]];
	CHECK(([Ids(store) isEqual:@[@"CHAINED", @"ORIGINAL"]]), "a copy within reach of the hidden copy only is kept");

	// The switch.
	SetArgumentDefault(FlycutMergeRelayedCopies, @NO);
	store = [[[FlycutStore alloc] init] autorelease];
	[store addClipping:ImageCopy(@"ORIGINAL", png, 100, 0, NO)];
	[store addClipping:ImageCopy(@"RELAYED", png, 103, 0, YES)];
	CHECK([Ids(store) count] == 2, "with merging off, relayed copies are recorded");
	SetArgumentDefault(FlycutMergeRelayedCopies, nil);
}

static void MinimumRandomLength(void)
{
	SECTION("shortest random password: a setting, which never opens a sealed line");
	FlycutCredentialClassifier *classifier = [[[FlycutCredentialClassifier alloc] initWithDetector:Detector()] autorelease];
	NSString *eight = @"k7Rw2Xn5", *twelve = @"Jk7Rw2Xn5Bq9", *sixteen = @"Jk7Rw2Xn5Bq9LtZ4";
	CHECK([classifier minimumRandomLength] == 10, "10 characters unless set");
	CHECK(![classifier isCredentialText:eight], "8 random characters aren't a password by default");
	NSUInteger generation = [classifier generation];
	[classifier setMinimumRandomLength:10];
	CHECK([classifier generation] == generation, "setting the same length changes nothing");
	[classifier setMinimumRandomLength:16];
	CHECK([classifier generation] != generation, "another length has lists ask again");
	CHECK(![classifier isCredentialText:twelve] && [classifier isCredentialText:sixteen], "at 16, 12 characters are plain and 16 a password");
	CHECK([classifier isCredentialText:@"Tr0ub4dor&3xyz"] && [classifier isCredentialText:@"abcDEF-123ghi-jkl456"], "the other checks keep their own lengths");
	CHECK([[classifier detachedSnapshot] minimumRandomLength] == 16, "a background rewrite uses the length it started with");
	[classifier setMinimumRandomLength:8];
	CHECK([classifier isCredentialText:eight] && [classifier isCredentialText:twelve], "at 8, both are");
	[classifier setMinimumRandomLength:0];
	CHECK([classifier minimumRandomLength] == 10 && [[classifier detector] rulesVersion] == 4, "0 returns to the rules' length, their version unchanged");

	NSString *folder = ScratchPath(@"minimum-folder");
	[[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
	FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:@"engine-tests-minimum-token-0001"] autorelease];
	TestMachine *mac = [[[TestMachine alloc] initNamed:@"mac-minimum" folder:folder crypto:crypto] autorelease];
	CHECK([mac.sync start] && PrepareLog(mac.sync), "the machine starts");
	BOOL (^sealed)(NSString *) = ^BOOL (NSString *clipId) {
		NSDictionary *put = [mac ownPutOf:clipId];
		return [put objectForKey:@"enc"] && ![put objectForKey:@"contents"];
	};
	NSString *before = [[mac copyText:twelve] clipId], *plain = [[mac copyText:eight] clipId];
	CHECK(sealed(before) && !sealed(plain), "at 10, 12 characters are sealed and 8 aren't");
	[mac.classifier setMinimumRandomLength:16];
	NSString *after = [[mac copyText:@"Wd5Pq8Ns3Kv6"] clipId];
	CHECK(PrepareLog(mac.sync), "the log is maintained after raising it");
	CHECK(sealed(before) && !sealed(after), "raising it leaves the sealed line sealed; new text of that length is plain");
	[mac.history persistUpdatedClipping:[mac.history clippingAtPosition:[mac.history indexOfClippingWithId:before]]];
	CHECK(sealed(before) && [mac.classifier isCredentialText:twelve], "written again, it is sealed again");
	[mac.classifier setMinimumRandomLength:8];
	CHECK(PrepareLog(mac.sync), "the log is maintained after lowering it");
	CHECK(sealed(before) && sealed(after) && sealed(plain), "lowering it seals the lines it now covers");
	[mac.classifier setMinimumRandomLength:64];
	CHECK(PrepareLog(mac.sync), "and after raising it again");
	CHECK(sealed(before) && sealed(after) && sealed(plain), "which opens none of them");
}

static void SignInLinks(void)
{
	SECTION("sign-in links: whole parameter names, long random values, a switch that never opens a sealed line");
	FlycutCredentialDetector *detector = Detector();
	NSString *value = @"4Kd9Zq2Lm7Xw5Rt8Vb3Nc6";	// 22 characters
	NSString *(^rule)(NSString *, NSString *) = ^NSString *(NSString *format, NSString *with) {
		return [detector credentialRuleInText:[format stringByReplacingOccurrencesOfString:@"$" withString:with]];
	};
	for ( NSString *link in @[@"https://login.example.com/cb?code=$", @"https://login.example.com/cb?x=1&code=$&lang=en", @"https://login.example.com/cb#code=$",
							  @"https://login.example.com/#/cb?ID_Token=$", @"https://login.example.com/cb#a=b&SAMLResponse=$", @"see https://login.example.com/?Session=$ now",
							  @"login.example.com/cb?ticket=$", @"<a href=\"https://login.example.com/?a=b&amp;sid=$\">"] )
		CHECK([rule(link, value) isEqualToString:@"url-sign-in-parameter"], "%s is a sign-in link", [link UTF8String]);
	CHECK([[detector titleForRule:@"url-sign-in-parameter"] isEqualToString:@"sign-in link"], "its title");
	CHECK([[detector visibleStartOfText:[@"https://login.example.com/cb?code=" stringByAppendingString:value] rule:@"url-sign-in-parameter"] isEqualToString:@"4"], "it shows its secret's first character");
	for ( NSString *link in @[@"https://shop.example.com/?ticket=12345", @"https://shop.example.com/?code=PL", @"https://shop.example.com/?code=aaaaaaaaaaaaaaaaaaaaaaaa1B",
							  @"https://shop.example.com/?ticket=a-perfectly-ordinary-event-name", @"https://shop.example.com/?session=4Kd9Zq2Lm7Xw5Rt8Vb3"] )
		CHECK(!rule(link, @""), "%s stays visible", [link UTF8String]);
	for ( NSString *name in @[@"state", @"nonce", @"zipcode", @"barcode", @"code_challenge", @"dib", @"utm_campaign", @"rec"] )
		CHECK(!rule([NSString stringWithFormat:@"https://shop.example.com/?a=b&%@=$", name], value), "%s isn't one of the names", [name UTF8String]);

	// Vibeterm ids are exempt, alone; whatever else a text holds isn't.
	NSString *vibetermId = @"ses_d6f16a5f9ffeORY17qaVLPqCNH";
	for ( NSString *text in @[@"$", @"$@m4max", @"$@", @"$)", @"$]", @"?$", @"($@mini).", @"(https://portal.example.net/session/$)", @"(https://portal.example.net/session/$",
							  @"https://portal.example.net/session/$", @"https://portal.example.net/?sessionId=$", @"https://portal.example.net/#sessionID=$%40mini", @"session token: $",
							  @"https://portal.example.net/?token=$"] )
		CHECK(!rule(text, vibetermId), "%s is a Vibeterm id", [text UTF8String]);
	NSString *github = [@"ghp_" stringByAppendingString:@"Xk29fQ0aLmN3pR7sT1uV5wY8zB4cD6eF2gH0"];
	CHECK([rule([@"$ " stringByAppendingString:github], vibetermId) isEqualToString:@"github-token"], "an id beside a token");
	CHECK([rule([@"https://portal.example.net/session/$?code=" stringByAppendingString:value], vibetermId) isEqualToString:@"url-sign-in-parameter"], "an id in a sign-in link");
	CHECK([rule([@"https://portal.example.net/?sessionId=$&ticket=" stringByAppendingString:value], vibetermId) isEqualToString:@"url-sign-in-parameter"], "an exempt value before a real one");
	CHECK([rule([@"session token: $\napi key: " stringByAppendingString:value], vibetermId) isEqualToString:@"generic-api-key"], "an id before an API key");
	CHECK(rule(@"$Tr0ub4dor&3xyz", vibetermId) && rule(@"https://portal.example.net/?sessionId=$x9Q", vibetermId), "a value that only starts like an id");

	// The switch.
	FlycutCredentialClassifier *classifier = [[[FlycutCredentialClassifier alloc] initWithDetector:detector] autorelease];
	NSString *link = [@"https://login.example.com/cb?code=" stringByAppendingString:value];
	CHECK([classifier recognizesSignInLinks], "on unless turned off");
	NSUInteger generation = [classifier generation];
	[classifier setRecognizesSignInLinks:NO];
	CHECK([classifier generation] != generation && ![[classifier detachedSnapshot] recognizesSignInLinks], "lists ask again, and a background rewrite uses it");
	CHECK(![classifier isCredentialText:link], "off, a sign-in link is plain");
	CHECK([classifier isCredentialText:[@"https://login.example.com/cb?token=" stringByAppendingString:value]] && [classifier isCredentialText:github], "every other rule stays on");
	[classifier setRecognizesSignInLinks:YES];
	CHECK([classifier isCredentialText:link], "on again, it is one");

	NSString *folder = ScratchPath(@"sign-in-folder");
	[[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
	FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:@"engine-tests-sign-in-token-0001"] autorelease];
	TestMachine *mac = [[[TestMachine alloc] initNamed:@"mac-sign-in" folder:folder crypto:crypto] autorelease];
	CHECK([mac.sync start] && PrepareLog(mac.sync), "the machine starts");
	BOOL (^sealed)(NSString *) = ^BOOL (NSString *clipId) {
		NSDictionary *put = [mac ownPutOf:clipId];
		return [put objectForKey:@"enc"] && ![put objectForKey:@"contents"];
	};
	NSString *before = [[mac copyText:link] clipId], *unmarked = [[mac copyText:[link stringByAppendingString:@"2"]] clipId];
	// As the rules before this version left them: an id recognized and sealed, and one the user marked.
	NSString *oldId = @"ses_0123456789abAbCdEfGhIjKlMn", *markedId = @"ses_ba9876543210AbCdEfGhIjKlMn";
	[mac.classifier noteSealedText:oldId];
	[mac.classifier applyClass:FlycutCredentialClassCredential toContentId:[mac.classifier contentIdOfText:markedId] at:100 machine:@"peer"];
	NSString *old = [[mac copyText:oldId] clipId], *marked = [[mac copyText:markedId] clipId], *fresh = [[mac copyText:vibetermId] clipId];
	CHECK(sealed(before) && sealed(unmarked) && sealed(old) && sealed(marked) && !sealed(fresh), "what was sealed or marked stays so, a new id is plain");
	[mac.classifier setRecognizesSignInLinks:NO];
	NSString *after = [[mac copyText:[link stringByAppendingString:@"3"]] clipId];
	CHECK(PrepareLog(mac.sync), "the log is maintained after turning it off");
	CHECK(sealed(before) && sealed(old) && sealed(marked) && !sealed(after), "turning it off opens nothing; new links are plain");
	[mac.classifier applyClass:FlycutCredentialClassPlain toContentId:[mac.classifier contentIdOfText:[link stringByAppendingString:@"2"]] at:200 machine:@"peer"];
	CHECK(PrepareLog(mac.sync), "and after marking one Not a Credential");
	CHECK(!sealed(unmarked) && sealed(before), "which opens that one only");
}

static NSUInteger EntriesWithText(TestMachine *machine, NSString *text)
{
	NSUInteger count = 0;
	for ( FlycutClipping *clipping in [machine.history allClippings] )
		count += [[clipping contents] isEqualToString:text];
	return count;
}

static void RelayedCopiesSync(void)
{
	SECTION("Universal Clipboard copies through folder sync, both arrival orders");
	NSString *folder = ScratchPath(@"relayed-folder");
	[[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
	FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:@"engine-tests-relayed-token-0001"] autorelease];
	TestMachine *copier = [[[TestMachine alloc] initNamed:@"mac-copier" folder:folder crypto:crypto] autorelease];
	TestMachine *nearby = [[[TestMachine alloc] initNamed:@"mac-nearby" folder:folder crypto:crypto] autorelease];
	CHECK([copier.sync start] && [nearby.sync start] && PrepareLog(copier.sync) && PrepareLog(nearby.sync), "both machines start");
	NSInteger now = (NSInteger)[[NSDate date] timeIntervalSince1970];

	// The sync event arrives first: the pasteboard's relayed copy isn't recorded.
	NSString *first = @"a note copied on mac-copier, synced before Universal Clipboard delivered it";
	FlycutClipping *made = [copier copyText:first];
	[nearby.sync poll];
	CHECK([nearby has:[made clipId]], "mac-nearby has the copier's entry");
	[nearby.history addClipping:TextCopy([[NSUUID UUID] UUIDString], first, now + 2, 0, YES)];
	CHECK(EntriesWithText(nearby, first) == 1 && [nearby has:[made clipId]], "the relayed copy adds nothing");
	CHECK([nearby ownLinesOf:@"put" id:nil] == 0, "and nothing is written to mac-nearby's log");

	// The pasteboard comes first: mac-nearby records it, then the copier's entry replaces it on both machines.
	NSString *second = @"a note Universal Clipboard delivered before its sync event";
	FlycutClipping *relayed = TextCopy([[NSUUID UUID] UUIDString], second, now, 0, YES);
	[nearby.history addClipping:relayed];
	CHECK([nearby has:[relayed clipId]] && [[[nearby ownPutOf:[relayed clipId]] objectForKey:@"relayed"] isEqual:@YES],
		  "mac-nearby records it, marked relayed in its put");
	FlycutClipping *copied = [copier copyText:second];
	[copier.sync poll];
	CHECK(EntriesWithText(copier, second) == 1 && [copier has:[copied clipId]] && ![copier has:[relayed clipId]],
		  "the copier keeps only its own entry");
	[nearby.sync poll];
	CHECK(EntriesWithText(nearby, second) == 1 && [nearby has:[copied clipId]] && ![nearby has:[relayed clipId]],
		  "mac-nearby ends with the copier's entry only");
	CHECK([nearby ownPutOf:[relayed clipId]] && [nearby ownLinesOf:@"del" id:nil] == 0 && [nearby ownLinesOf:@"purge" id:nil] == 0
		  && [copier ownLinesOf:@"del" id:nil] == 0 && [copier ownLinesOf:@"purge" id:nil] == 0,
		  "no machine's log loses or deletes anything");

	// Removing or reclassifying the entry covers the relayed copy it hides, whatever machine wrote it.
	NSString *third = @"a note removed after its relayed copy was hidden";
	FlycutClipping *thirdRelayed = TextCopy([[NSUUID UUID] UUIDString], [@"\uFEFF" stringByAppendingString:third], now, 0, YES);
	[nearby.history addClipping:thirdRelayed];
	FlycutClipping *thirdCopied = [copier copyText:third];
	[copier.sync poll];
	[nearby.sync poll];
	CHECK(EntriesWithText(copier, third) == 1 && ![copier has:[thirdRelayed clipId]] && ![nearby has:[thirdRelayed clipId]], "the relayed copy with a byte order mark is hidden on both");
	[copier.sync classifyContentIds:@[[crypto contentIdOfText:third]] as:FlycutCredentialClassCredential];
	CHECK(PrepareLog(nearby.sync), "mac-nearby applies the class");
	CHECK([[nearby ownPutOf:[thirdRelayed clipId]] objectForKey:@"enc"] && ![[nearby ownPutOf:[thirdRelayed clipId]] objectForKey:@"contents"],
		  "and seals its own line of the hidden copy");
	[copier.sync purgeEntries:@[@{@"list": @0, @"id": [thirdCopied clipId]}]];
	CHECK([copier ownLinesOf:@"purge" id:[thirdRelayed clipId]] == 1, "removing the entry purges the hidden copy too");
	CHECK(PrepareLog(nearby.sync), "mac-nearby applies the purges");
	CHECK(![nearby ownPutOf:[thirdRelayed clipId]] && ![nearby has:[thirdCopied clipId]] && ![nearby has:[thirdRelayed clipId]],
		  "nothing of it is left in mac-nearby's log or list");

	// An image both machines read, a little differently: one copy, two texts, and a third copy relayed from the second.
	NSString *png = @"1d8258c15d97aaaa1d8258c15d97aaaa1d8258c15d97aaaa1d8258c15d97aaaa";
	FlycutClipping *image = ImageCopy(@"READ-ORIGINAL", png, now, 0, NO), *copy = ImageCopy(@"READ-COPY", png, now + 2, 5, YES);
	FlycutClipping *later = ImageCopy(@"READ-LATER", png, now + 4, 6, YES);
	for ( FlycutClipping *clipping in @[image, copy, later] ) {
		[clipping setContentsDescribeItems:NO];
		[clipping setContents:[@"text read as " stringByAppendingString:[clipping clipId]]];
	}
	[copier.history placeClippings:@[copy]];
	[copier.history placeClippings:@[later]];
	[copier.history addClipping:image];
	CHECK([copier has:@"READ-ORIGINAL"] && ![copier has:@"READ-COPY"] && ![copier has:@"READ-LATER"], "one entry for the image");
	[copier.sync classifyContentIds:@[[crypto contentIdOfText:[image contents]]] as:FlycutCredentialClassCredential];
	CHECK([copier.classifier isCredentialText:[copy contents]] && [copier.classifier isCredentialText:[later contents]],
		  "marking it a credential covers what the other machines read, through a copy of a copy");
	// The same image relayed again more than FlycutRelayedCopySeconds later is another copy, and stays.
	[copier.history addClipping:ImageCopy(@"READ-LOOKALIKE", png, now + 2 * FlycutRelayedCopySeconds, 0, YES)];
	NSMutableSet *others = [NSMutableSet setWithArray:Ids(copier.history)];
	[others removeObject:@"READ-ORIGINAL"];
	NSUInteger purgesBefore = [copier ownLinesOf:@"purge" id:nil];
	[copier.history purgeClippingsWithIds:[NSSet setWithObject:@"READ-ORIGINAL"]];
	CHECK([copier ownLinesOf:@"purge" id:nil] == purgesBefore + 3, "three purges: the entry and its two hidden copies");
	CHECK([others containsObject:@"READ-LOOKALIKE"] && [[NSSet setWithArray:Ids(copier.history)] isEqual:others] && [copier ownPutOf:@"READ-LOOKALIKE"],
		  "and nothing else goes, the lookalike included");
	CHECK([copier ownLinesOf:@"purge" id:@"READ-COPY"] == 1 && [copier ownLinesOf:@"purge" id:@"READ-LATER"] == 1, "and deleting it purges them");
	// Hidden for a relayed copy before that one's original arrives, 301 seconds from the original: not its copy.
	[copier.history addClipping:ImageCopy(@"CHAIN-COPY", @"77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa", now + 5003, 0, YES)];
	[copier.history placeClippings:@[ImageCopy(@"CHAIN-LATER", @"77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa", now + 5301, 7, YES)]];
	[copier.history addClipping:ImageCopy(@"CHAIN-ORIGINAL", @"77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa77aa", now + 5000, 0, NO)];
	CHECK([[[copier.db relayedCopiesOfClipId:@"CHAIN-ORIGINAL" inList:0] valueForKey:@"id"] isEqual:@[@"CHAIN-COPY"]], "only the near copy is the original's");
	[copier.history purgeClippingsWithIds:[NSSet setWithObject:@"CHAIN-ORIGINAL"]];
	CHECK([copier ownLinesOf:@"purge" id:@"CHAIN-COPY"] == 1 && [copier ownLinesOf:@"purge" id:@"CHAIN-LATER"] == 0, "and only it goes with the original");
	CHECK(![copier.db hasRelayedCopies] || [[copier.db relayedCopiesOfClipId:@"READ-ORIGINAL" inList:0] count] == 0, "purged copies are forgotten");

	// Restarting reads the same one entry back.
	[nearby.sync stop];
	TestMachine *again = [[[TestMachine alloc] initNamed:@"mac-nearby" folder:folder crypto:crypto] autorelease];
	[again.history loadPersistedClippings:[again.db clippingsInList:FlycutHistoryListClippings withDisplayLength:40]];
	CHECK([again.sync start] && PrepareLog(again.sync), "mac-nearby starts again");
	CHECK(EntriesWithText(again, second) == 1 && [again has:[copied clipId]], "after a restart it still holds one entry");
	CHECK([[again.db clippingsInList:FlycutHistoryListClippings withDisplayLength:40] count] == [[again.history allClippings] count],
		  "the database holds what the list shows");
}

static NSArray *PngItem(BOOL relayed)
{
	NSString *png = @"1d8258c15d97aaaa1d8258c15d97aaaa1d8258c15d97aaaa1d8258c15d97aaaa";
	NSDictionary *image = @{@"t": @"public.png", @"b": png, @"n": @70};
	return relayed ? @[@[image, @{@"t": FlycutUniversalClipboardMarkerType, @"b": png, @"n": @0}]] : @[@[image]];
}

static FlycutClipping *Headed(NSString *contents, BOOL marked, BOOL relayed)
{
	FlycutClipping *clipping = TextCopy(@"HEADED", contents, 100, 7, relayed);
	[clipping setItems:PngItem(relayed)];
	[clipping setHasRecognizedText:marked];
	return clipping;
}

static void RecognizedTextWithoutHeading(void)
{
	SECTION("recognized text: stored, shown and shared without the heading of earlier versions");
	NSString *label = @"[image: PNG, 2×2, 70 bytes]", *heading = @"\n\nImage transcription:\n";
	NSString *old = [NSString stringWithFormat:@"%@%@first line\nsecond line", label, heading];

	FlycutClipping *clipping = Headed(old, YES, NO);
	[clipping removeRecognizedTextHeading];
	CHECK([[clipping contents] isEqual:@"first line\nsecond line"] && [[clipping itemsLabel] isEqual:label] && clipping.hasRecognizedText && clipping.headingRemoved,
		"the text is the contents, the label is kept apart");
	CHECK([[clipping displayString] isEqual:[label stringByAppendingString:@" first line"]], "a menu shows both");
	CHECK([[clipping searchableText] containsString:@"2×2"] && [[clipping searchableText] containsString:@"second"], "a search finds both");
	FlycutClipping *copied = Headed(old, NO, NO);
	[copied removeRecognizedTextHeading];
	CHECK([[copied contents] isEqual:old] && !copied.headingRemoved && ![copied itemsLabel], "the same words copied by the user stay");
	FlycutClipping *relayed = Headed(old, NO, YES);
	[relayed removeRecognizedTextHeading];
	CHECK([[relayed contents] isEqual:@"first line\nsecond line"] && relayed.hasRecognizedText, "Universal Clipboard's copy of such a clipping loses it too");
	FlycutClipping *twice = Headed([old stringByAppendingFormat:@"%@first line\nsecond line", heading], YES, NO);
	[twice removeRecognizedTextHeading];
	CHECK([[twice contents] isEqual:@"first line\nsecond line"], "text read twice is kept once");
	FlycutClipping *caption = Headed([@"my own caption" stringByAppendingFormat:@"%@words in the image", heading], YES, NO);
	[caption removeRecognizedTextHeading];
	CHECK([[caption contents] isEqual:@"my own caption"] && !caption.hasRecognizedText && !caption.contentsDescribeItems, "a copy with text of its own keeps that text");
	FlycutClipping *browser = Headed([@"\uFFFC" stringByAppendingFormat:@"%@words in the image", heading], YES, NO);
	[browser removeRecognizedTextHeading];
	CHECK([[browser contents] isEqual:@"words in the image"] && browser.hasRecognizedText && ![browser itemsLabel], "the character for a picture in HTML isn't text of its own");
	FlycutClipping *empty = Headed([label stringByAppendingFormat:@"%@ \n", heading], YES, NO);
	[empty removeRecognizedTextHeading];
	CHECK([[empty contents] isEqual:label] && empty.contentsDescribeItems && !empty.hasRecognizedText, "without text it is an image again");
	FlycutClipping *video = Headed(@"[video: MP4, 1 MB]\n\nVideo transcription:\n[0s] one\n[3s] two", YES, NO);
	[video removeRecognizedTextHeading];
	CHECK([[video contents] isEqual:@"[0s] one\n[3s] two"] && [[video itemsLabel] isEqual:@"[video: MP4, 1 MB]"], "a video's text keeps its times");

	// An image that says "OK" and a copied "OK" aren't duplicates of each other.
	CHECK(![clipping isEqual:TextCopy(@"TEXT", [clipping contents], 100, 1, NO)], "an image isn't a duplicate of a text it shows");

	NSString *folder = ScratchPath(@"heading");
	CHECK([[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil], "heading folder exists");
	FlycutSyncCrypto *crypto = [[[FlycutSyncCrypto alloc] initWithToken:@"test-only-heading"] autorelease];
	NSString *own = [folder stringByAppendingPathComponent:@"own-mac.jsonl"];
	NSString *(^line)(NSString *, NSString *, NSString *) = ^NSString *(NSString *clipId, NSString *machine, NSString *contents) {
		NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"v": @1, @"op": @"put", @"list": @0, @"id": clipId, @"at": @100, @"m": machine, @"rank": @7,
			@"contents": contents, @"recognizedText": @YES, @"ts": @100} options:0 error:nil];
		return [[[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] autorelease] stringByAppendingString:@"\n"];
	};
	CHECK([line(@"OWN", @"own-mac", old) writeToFile:own atomically:YES encoding:NSUTF8StringEncoding error:nil], "an earlier version's own log");
	CHECK([line(@"PEER", @"peer-mac", old) writeToFile:[folder stringByAppendingPathComponent:@"peer-mac.jsonl"] atomically:YES encoding:NSUTF8StringEncoding error:nil], "and a peer's");
	TestMachine *machine = [[[TestMachine alloc] initNamed:@"own-mac" folder:folder crypto:crypto] autorelease];
	FlycutClipping *stored = Headed(old, YES, NO);
	[stored setItems:nil];
	[stored setClipId:@"OWN"];
	[machine.db replaceList:FlycutHistoryListClippings withClippings:@[stored]];
	[machine.db setSyncState:(FlycutSyncState){ 100, @"own-mac", NO } forClipId:@"OWN" inList:FlycutHistoryListClippings];
	FlycutClipping *loaded = [[machine.db clippingsInList:FlycutHistoryListClippings withDisplayLength:40] firstObject];
	CHECK(loaded.headingRemoved && [[loaded contents] isEqual:@"first line\nsecond line"] && [[loaded itemsLabel] isEqual:label] && loaded.rank == 7, "an earlier version's database row loads without it");
	CHECK([machine.sync start] && PrepareLog(machine.sync), "the log is read");
	int peerIndex = [machine.history indexOfClippingWithId:@"PEER"];
	FlycutClipping *peer = peerIndex >= 0 ? [machine.history clippingAtPosition:peerIndex] : nil;
	CHECK([[peer contents] isEqual:@"first line\nsecond line"] && [[peer itemsLabel] isEqual:label], "an earlier version's line arrives without it");
	CHECK([machine.sync sharesClipping:loaded inList:FlycutHistoryListClippings] && ![machine.sync sharesClipping:peer inList:FlycutHistoryListClippings], "each machine corrects its own lines only");
	CHECK([[[machine ownPutOf:@"OWN"] objectForKey:@"contents"] isEqual:old], "reading rewrites no line");

	// Classifying the text covers the line that still has the heading.
	[machine.sync classifyContentIds:@[[machine.classifier contentIdOfText:@"first line\nsecond line"]] as:FlycutCredentialClassCredential];
	CHECK(PrepareLog(machine.sync) && [[machine ownPutOf:@"OWN"] objectForKey:@"enc"] && ![[machine ownPutOf:@"OWN"] objectForKey:@"contents"],
		"a text marked as a credential is sealed in a line with the heading");
	[machine.sync stop];

	// What this version shares.
	FlycutHistoryDB *db = NewHistoryDB(@"label", @"label");
	[db replaceList:FlycutHistoryListClippings withClippings:@[clipping]];
	FlycutClipping *reloaded = [[db clippingsInList:FlycutHistoryListClippings withDisplayLength:40] firstObject];
	CHECK([[reloaded itemsLabel] isEqual:label] && [[reloaded contents] isEqual:[clipping contents]] && !reloaded.headingRemoved && [[reloaded displayString] hasPrefix:label],
		"the label survives the database");
}

static NSDictionary *Ref(int list, FlycutClipping *clipping)
{
	return @{@"list": @(list), @"id": [clipping clipId], @"ts": @([clipping timestamp])};
}

static void UpdatedClippingPersistence(void)
{
	SECTION("in-place clipping updates persist without changing rank or restoring removed rows");
	FlycutHistoryDB *db = NewHistoryDB(@"updated-clipping", @"updated-clipping");
	FlycutStore *store = [[[FlycutStore alloc] init] autorelease];
	store.persistenceListId = FlycutHistoryListClippings;
	store.persistence = db;
	[store addClipping:@"Original" ofType:@"public.utf8-plain-text" fromAppLocalizedName:nil fromAppBundleURL:nil atTimestamp:1];
	FlycutClipping *original = [store clippingAtPosition:0];
	double rank = original.rank;
	[store addClipping:@"Newer" ofType:@"public.utf8-plain-text" fromAppLocalizedName:nil fromAppBundleURL:nil atTimestamp:2];
	[original setContents:@"Updated"];
	[original setHasRecognizedText:YES];
	[store persistUpdatedClipping:original];
	NSArray *rows = [db clippingsInList:FlycutHistoryListClippings withDisplayLength:40];
	FlycutClipping *updated = [rows lastObject];
	CHECK([rows count] == 2 && [[updated clipId] isEqualToString:[original clipId]] && updated.rank == rank && [[updated contents] isEqualToString:@"Updated"], "the database reflects new text at the original id and rank");
	CHECK(updated.hasRecognizedText && ![[rows firstObject] hasRecognizedText], "only the OCR clipping persists its recognized-text marker");

	[store purgeClippingsWithIds:[NSSet setWithObject:[original clipId]]];
	[store persistUpdatedClipping:original];
	rows = [db clippingsInList:FlycutHistoryListClippings withDisplayLength:40];
	CHECK([rows count] == 1 && [[[rows firstObject] contents] isEqualToString:@"Newer"], "persisting an old object does not resurrect a purged row");
}

static void DialogModel(void)
{
	SECTION("related-entries dialog model");
	FlycutCredentialClassifier *classifier = [[[FlycutCredentialClassifier alloc] initWithDetector:Detector()] autorelease];
	FlycutClipping *(^clip)(NSString *, NSInteger) = ^FlycutClipping *(NSString *text, NSInteger ts) {
		return [[[FlycutClipping alloc] initWithContents:text withType:@"" withDisplayLength:40 withAppLocalizedName:nil withAppBundleURL:nil withTimestamp:ts] autorelease];
	};
	FlycutClipping *target = clip(@"deploy-key", 100), *copy1 = clip(@" deploy-key\n", 200), *copy2 = clip(@"deploy-key", 300);
	FlycutClipping *variantA = clip(@"export deploy-key now", 400), *variantA2 = clip(@"export deploy-key now", 500);
	FlycutClipping *variantSecret = clip(@"deploy-keyQ8hN2vX0pR", 450), *unrelated = clip(@"nothing alike", 600);
	NSArray *history = @[unrelated, variantA2, variantSecret, variantA, copy2, target], *favorites = @[copy1];

	FlycutRelatedChoices *remove = [[[FlycutRelatedChoices alloc] initWithAction:FlycutRelatedActionRemove target:target inList:0
		history:history favorites:favorites classifier:classifier] autorelease];
	CHECK([remove localOnly], "local choices say so");
	CHECK([remove equalCount] == 2, "two equal copies (whitespace ignored, both lists), got %lu", (unsigned long)[remove equalCount]);
	CHECK([[remove choices] count] == 3, "equal row and two variants, got %lu", (unsigned long)[[remove choices] count]);
	FlycutRelatedChoice *equalRow = [[remove choices] firstObject];
	CHECK(equalRow.equalCopies && [equalRow.label hasPrefix:@"2 more equal entries between "], "the equal-entries row");
	FlycutRelatedChoice *newest = [[remove choices] objectAtIndex:1];
	CHECK([newest.clippings count] == 2 && !newest.masked, "copies of one variant form one group, newest first");
	CHECK([[[remove choices] objectAtIndex:2] masked], "a credential variant is masked");
	CHECK([remove allSelected], "everything starts selected");
	NSArray *purge = [remove entriesToPurge];
	CHECK([purge count] == 1 + 2 + 2 + 1 && [[[purge firstObject] objectForKey:@"id"] isEqual:[target clipId]], "remove purges the target first and every selected entry");
	[remove selectAll:NO];
	CHECK(![remove allSelected] && [[remove entriesToPurge] count] == 1, "select none leaves the target only");
	[remove selectAll:YES];
	CHECK([remove allSelected], "select all");

	FlycutRelatedChoices *mark = [[[FlycutRelatedChoices alloc] initWithAction:FlycutRelatedActionMarkCredential target:target inList:0
		history:history favorites:favorites classifier:classifier] autorelease];
	CHECK([[mark choices] count] == 1 && ![[[mark choices] firstObject] masked], "marking as credential offers only variants that aren't credentials yet");
	CHECK([[[mark contentIdsToClassify] firstObject] isEqual:[classifier contentIdOfText:@"deploy-key"]] && [[mark contentIdsToClassify] count] == 2, "the target's cid first, then the variant's");
	CHECK([[mark entriesToPurge] count] == 0, "classifying purges nothing");
	FlycutRelatedChoices *unmark = [[[FlycutRelatedChoices alloc] initWithAction:FlycutRelatedActionMarkPlain target:target inList:0
		history:history favorites:favorites classifier:classifier] autorelease];
	CHECK([[unmark choices] count] == 1 && [[[unmark choices] firstObject] masked], "marking plain offers only the credential variants");

	FlycutRelatedChoices *shortTarget = [[[FlycutRelatedChoices alloc] initWithAction:FlycutRelatedActionRemove target:clip(@"dep", 1) inList:0
		history:@[clip(@"deploy", 2), clip(@"dep", 3)] favorites:@[] classifier:classifier] autorelease];
	CHECK([[shortTarget choices] count] == 1 && [[[shortTarget choices] firstObject] equalCopies], "no containing search under 6 characters");
	CHECK([[[[shortTarget choices] firstObject] label] rangeOfString:@" on "].location != NSNotFound, "one equal entry reads on <date>");

	NSDictionary *answer = @{@"target": @{@"cid": [classifier contentIdOfText:@"deploy-key"], @"length": @10, @"credential": @NO},
		@"equal": @{@"count": @3, @"first": @100, @"last": @300, @"clippings": @[Ref(0, target), Ref(0, copy2), @{@"list": @1, @"id": @"remote-copy", @"ts": @250}]},
		@"containing": @[@{@"cid": @"c1", @"text": @"export deploy-key now", @"length": @21, @"credential": @NO, @"count": @3, @"first": @400, @"last": @700,
						   @"clippings": @[@{@"list": @0, @"id": @"r1"}, @{@"list": @0, @"id": @"r2"}, @{@"list": @1, @"id": @"r3"}]},
						 @{@"cid": @"c2", @"length": @30, @"credential": @YES, @"count": @1, @"first": @450, @"last": @450, @"clippings": @[@{@"list": @0, @"id": @"r4"}]}]};
	FlycutRelatedChoices *server = [[[FlycutRelatedChoices alloc] initWithAction:FlycutRelatedActionRemove target:target inList:0
		serverAnswer:answer classifier:classifier] autorelease];
	CHECK(![server localOnly] && [server equalCount] == 2, "the server's equal copies without the target itself");
	CHECK([[server choices] count] == 3 && [[[server choices] objectAtIndex:2] masked], "server variants, a credential without text masked");
	CHECK([[[[server choices] objectAtIndex:2] label] rangeOfString:@"30 characters"].location != NSNotFound, "its length comes from the server");
	CHECK([[server entriesToPurge] count] == 1 + 2 + 3 + 1, "every selected server entry is purged");
}

static void LocalOrphanSweep(void)
{
	SECTION("local orphan sweep");
	NSFileManager *files = [NSFileManager defaultManager];
	FlycutBlobStore *store = [[[FlycutBlobStore alloc] initWithDirectory:[scratch stringByAppendingPathComponent:@"local-orphans"]] autorelease];
	NSData *(^bytes)(NSString *) = ^NSData *(NSString *text) { return [text dataUsingEncoding:NSUTF8StringEncoding]; };
	NSDate *old = [NSDate dateWithTimeIntervalSinceNow:-1200];
	BOOL (^age)(NSString *) = ^BOOL(NSString *path) { return [files setAttributes:@{NSFileModificationDate: old} ofItemAtPath:path error:nil]; };
	NSString *orphan = [store storeData:bytes(@"old unreferenced")];
	NSString *kept = [store storeData:bytes(@"old referenced")];
	NSString *young = [store storeData:bytes(@"new unreferenced")];
	NSString *replaced = [store storeData:bytes(@"replaced with the same bytes")];
	NSString *inFlight = [store storeData:bytes(@"old data reused by a new clipping")];
	NSString *partial = [[store directory] stringByAppendingPathComponent:@".abandoned.partial"];
	NSString *directory = [store pathForAddress:[FlycutBlobStore addressOfData:bytes(@"non-regular")]];
	CHECK(orphan && kept && young && replaced && inFlight && age([store pathForAddress:orphan]) && age([store pathForAddress:kept])
		&& age([store pathForAddress:replaced]) && age([store pathForAddress:inFlight]), "seed old and young blobs");
	CHECK([files createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:nil] && age(directory), "seed old non-regular entry");
	CHECK([bytes(@"abandoned") writeToFile:partial atomically:NO] && age(partial), "seed old partial");
	NSString *hardLink = [scratch stringByAppendingPathComponent:@"old-linked-copy"];
	CHECK([files linkItemAtPath:[store pathForAddress:inFlight] toPath:hardLink error:nil], "link old data without refreshing its mtime");

	NSArray *candidates = [store orphanCandidatesOlderThan:600 excluding:[NSSet set]];
	CHECK([candidates count] == 5, "scan finds exactly the four aged blobs and aged partial");
	NSString *renamed = [[store directory] stringByAppendingPathComponent:@"original-replaced"];
	CHECK([files moveItemAtPath:[store pathForAddress:replaced] toPath:renamed error:nil]
		&& [[store storeData:bytes(@"replaced with the same bytes")] isEqual:replaced] && age([store pathForAddress:replaced]), "replace a candidate with equally old, equal-length data at the same name");
	NSString *newAfterScan = [store storeData:bytes(@"new after enumeration")];

	[store beginBlobHandoff];
	CHECK([[store storeData:bytes(@"old data reused by a new clipping")] isEqual:inFlight], "dedup reuses the aged hard-linked file");
	[store removeOrphanCandidates:candidates keeping:[NSSet setWithObject:kept]];
	CHECK([[store dataAtAddress:inFlight] isEqual:bytes(@"old data reused by a new clipping")], "sweep cannot delete data before its clipping is published");
	[store endBlobHandoff];

	NSSet *published = [NSSet setWithArray:@[kept, inFlight]];
	CHECK([store removeOrphanCandidates:candidates keeping:published] == 2, "a fresh keep set allows only the old orphan and abandoned partial to be removed");
	CHECK(![store hasAddress:orphan], "old orphan is removed");
	CHECK(![files fileExistsAtPath:partial], "old partial is removed");
	CHECK([store hasAddress:kept] && [store hasAddress:inFlight], "old and newly published references both survive");
	CHECK([store hasAddress:young] && [store hasAddress:newAfterScan], "data written inside the grace period or after enumeration survives");
	CHECK([store hasAddress:replaced], "stale candidate cannot unlink a replacement at the same name");
	CHECK([files fileExistsAtPath:directory], "an old directory is not a blob and must not be recursively deleted");
}

static void LocalBlobDescriptor(void)
{
	SECTION("local blob descriptor");
	NSFileManager *files = [NSFileManager defaultManager];
	FlycutBlobStore *store = [[[FlycutBlobStore alloc] initWithDirectory:[scratch stringByAppendingPathComponent:@"descriptor-blobs"]] autorelease];
	const char fixture[] = "synthetic movie bytes";
	NSData *bytes = [NSData dataWithBytes:fixture length:sizeof fixture];
	NSString *address = [store storeData:bytes];
	NSString *path = [store pathForAddress:address];
	int fd = [store openLocalAddress:address expectedSize:sizeof fixture];
	char actual[sizeof fixture];
	CHECK(fd >= 0 && read(fd, actual, sizeof actual) == sizeof actual && !memcmp(actual, fixture, sizeof fixture), "descriptor reads the retained bytes");
	CHECK(fd >= 0 && (fcntl(fd, F_GETFL) & O_ACCMODE) == O_RDONLY && (fcntl(fd, F_GETFD) & FD_CLOEXEC), "descriptor is read-only and closes across exec");
	if ( fd >= 0 ) close(fd);
	CHECK([store openLocalAddress:address expectedSize:sizeof fixture - 1] == -1, "a changed length is rejected");
	CHECK(chmod([path fileSystemRepresentation], 0660) == 0, "make a writable-by-group test entry");
	CHECK([store openLocalAddress:address expectedSize:sizeof fixture] == -1, "a writable-by-group blob is rejected");

	NSString *outside = [scratch stringByAppendingPathComponent:@"outside-video-blob"];
	CHECK(chmod([path fileSystemRepresentation], 0600) == 0 && [files moveItemAtPath:path toPath:outside error:nil], "move fixture outside the blob directory");
	CHECK([store openLocalAddress:address expectedSize:sizeof fixture] == -1, "a missing blob is rejected");
	CHECK(symlink([outside fileSystemRepresentation], [path fileSystemRepresentation]) == 0, "seed a symlink to the exact same bytes");
	CHECK([store openLocalAddress:address expectedSize:sizeof fixture] == -1, "a matching symlink is still rejected");
	CHECK(unlink([path fileSystemRepresentation]) == 0 && mkfifo([path fileSystemRepresentation], 0600) == 0, "seed a FIFO at the blob address");
	CHECK([store openLocalAddress:address expectedSize:sizeof fixture] == -1, "a FIFO is rejected without waiting for a writer");
}

int main(int argc, const char *argv[])
{
	@autoreleasepool {
		if ( argc < 5 ) {
			fprintf(stderr, "usage: engine-tests <FlycutEngine dir> <pwgen corpora dir> <fixtures dir> <sync-server testdata dir>\n");
			return 2;
		}
		engineDirectory = [NSString stringWithUTF8String:argv[1]];
		corporaDirectory = [NSString stringWithUTF8String:argv[2]];
		fixturesDirectory = [NSString stringWithUTF8String:argv[3]];
		testdataDirectory = [NSString stringWithUTF8String:argv[4]];
		DetectorRules();
		StaticStarts();
		RandomCorpora();
		RandomNegatives();
		ContentIds();
		scratch = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"flycut-engine-tests-%d", getpid()]];
		[[NSFileManager defaultManager] createDirectoryAtPath:scratch withIntermediateDirectories:YES attributes:nil error:nil];
		LocalOrphanSweep();
		LocalBlobDescriptor();
		ClassPrecedence();
		SyncClassesAndPurges();
		RelayedCopiesInStore();
		RelayedCopiesSync();
		MinimumRandomLength();
		SignInLinks();
		PersistedRewriteCheckpoint();
		MirrorWaitsForApprovedSnapshot();
		FirstExportAppliesPeerDeletions();
		FailedAppendBlocksUpload();
		AppendRechecksPendingMarker();
		RejectedSQLiteLatchSurvivesReopen();
		UnreadableLatchWithLocalSaveSurvivesReopen();
		IncompletePollRevokesPermit();
		BootstrapRejectsUnencodableHistory();
		CompleteLinesFromShortWriteCannotUpload();
		PurgeKeepsCleanupUntilItCanFinish();
		RuntimeAppendDoesNotMaskLaunchCompaction();
		UpdatedClippingPersistence();
		RecognizedTextWithoutHeading();
		DialogModel();
		[[NSFileManager defaultManager] removeItemAtPath:scratch error:nil];
		printf("%d checks, %d failed\n", checks, failures);
	}
	return failures ? 1 : 0;
}
