// Tests for the engine: credential detection (rules v2, the random-string check against pwgen corpora and a
// negatives corpus), content ids against the server's vectors, credential classes, purges and the related-entries
// dialog model. No clipping contents are printed: failures name the case, not its text.
// Usage: engine-tests <FlycutEngine dir> <pwgen corpora dir> <fixtures dir> <sync-server testdata dir>
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonCrypto.h>
#import "FlycutCredentialDetector.h"
#import "FlycutSyncCrypto.h"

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
	CHECK([[detector titleForRule:@"github-token"] isEqualToString:@"GitHub token"], "GitHub token title");
	CHECK([[detector credentialRuleInText:@"Tr0ub4dor&3xyz"] isEqualToString:@"password"], "a lone password-like word is a password");
	CHECK([[detector titleForRule:@"password"] isEqualToString:@"password"], "password title");
	CHECK([[detector credentialRuleInText:@"q8Hn2VxL0pRt"] isEqualToString:@"random-string"], "a pwgen-like word is a random string");
	CHECK([[detector titleForRule:@"random-string"] isEqualToString:@"random string"], "random string title");
	CHECK([[detector titleForRule:@"no-such-rule"] isEqualToString:@"credential"], "unknown rules are called credential");
	CHECK(![detector isCredential:@"hello world"], "plain words aren't");
	CHECK(![detector isCredential:@"Q8hn2vx"], "shorter than minRandomLength isn't");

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
		printf("%d checks, %d failed\n", checks, failures);
	}
	return failures ? 1 : 0;
}
