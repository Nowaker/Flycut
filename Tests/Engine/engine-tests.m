// Tests for the engine: credential detection (rules v2, the random-string check against pwgen corpora and a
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
#import "FlycutHistoryDB.h"
#import "FlycutStore.h"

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
	SECTION("detector rules v2");
	FlycutCredentialDetector *detector = Detector();
	CHECK(detector != nil, "rules load");
	CHECK([detector rulesVersion] == 2, "rules version is 2, got %d", [detector rulesVersion]);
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
	CHECK([FlycutMaskedCredential(@"GitHub token", @"🔑🔑") hasSuffix:@"GitHub token, 2 characters"], "masked row text");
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

	[b.sync poll];
	CHECK([b has:noteId] && [b has:secretId] && [b has:otherId], "mac-b has mac-a's clippings");

	// Classes: mac-b says the note is a credential; mac-a seals its own line of it.
	[b.sync classifyContentIds:@[[crypto contentIdOfText:plainText]] as:FlycutCredentialClassCredential];
	CHECK([b ownLinesOf:@"class" id:nil] == 1, "mac-b wrote a class event");
	CHECK([b.classifier isCredentialText:plainText], "mac-b counts it a credential");
	[a.sync poll];
	CHECK([a.classifier isCredentialText:plainText], "mac-a took the class");
	CHECK([[a ownPutOf:noteId] objectForKey:@"enc"] && ![[a ownPutOf:noteId] objectForKey:@"contents"], "mac-a sealed its own line of the text");
	// And back: plain opens it again, and the secret marked plain is opened too.
	[b.sync classifyContentIds:@[[crypto contentIdOfText:plainText], [crypto contentIdOfText:secretText]] as:FlycutCredentialClassPlain];
	[a.sync poll];
	CHECK([[[a ownPutOf:noteId] objectForKey:@"contents"] isEqualToString:plainText], "mac-a opened its line again");
	CHECK([[[a ownPutOf:secretId] objectForKey:@"contents"] isEqualToString:secretText], "a rules credential classified plain is opened");
	CHECK(![a.classifier isCredentialText:secretText], "and no longer counts");

	// Purge on mac-b of a clipping mac-a wrote: gone on both, mac-a's own lines of it scrubbed, mac-b's clipboard told.
	[b.sync purgeEntries:@[@{@"list": @0, @"id": noteId}]];
	CHECK(![b has:noteId], "purged on mac-b");
	CHECK([b ownLinesOf:@"purge" id:noteId] == 1, "mac-b wrote a purge");
	CHECK([b.purgedTexts containsObject:plainText], "mac-b was told the purged text");
	[a.sync poll];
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
	CHECK([again ownLinesOf:@"put" id:[busy clipId]] == 1, "compaction keeps one put");
	CHECK([again ownLinesOf:@"purge" id:otherId] == 1 && [again ownLinesOf:@"purge" id:@"no-such-clipping"] == 1, "compaction keeps purges");
	CHECK([again ownLinesOf:@"put" id:otherId] == 0, "and the purged clipping stays gone");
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
		RandomCorpora();
		RandomNegatives();
		ContentIds();
		scratch = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"flycut-engine-tests-%d", getpid()]];
		[[NSFileManager defaultManager] createDirectoryAtPath:scratch withIntermediateDirectories:YES attributes:nil error:nil];
		ClassPrecedence();
		SyncClassesAndPurges();
		UpdatedClippingPersistence();
		DialogModel();
		[[NSFileManager defaultManager] removeItemAtPath:scratch error:nil];
		printf("%d checks, %d failed\n", checks, failures);
	}
	return failures ? 1 : 0;
}
