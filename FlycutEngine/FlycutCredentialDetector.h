//
//  FlycutCredentialDetector.h
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

// FlycutCredentialDetector tells whether a clipping holds a credential, using the gitleaks-style rules in
// credential-rules.json (shared with the Linux bridge) plus checks for a lone random-looking word, which is
// what a copied password or token looks like, and for a random string of letters and digits, told apart from
// identifiers by the word list credential-words.txt. Credentials are shown in red and encrypted in sync logs.

#import <Foundation/Foundation.h>
#import "FlycutClipping.h"

@interface FlycutCredentialDetector : NSObject

@property (nonatomic, readonly) NSString *policySignature;

// Rules from credential-rules.json in the main bundle.
+(instancetype) sharedDetector;

// Returns nil if the rules can't be read or don't compile. Without the word list the random-string check is off.
-(instancetype) initWithRulesData:(NSData *)data wordListData:(NSData *)wordListData;
-(instancetype) initWithRulesData:(NSData *)data;
// The word list file the rules name ("random" / "wordList"), looked up beside them.
+(NSString *) wordListNameInRulesData:(NSData *)data;

// The id of the first rule that matches, or nil: a rule's id, "password" or "token" (a lone random-looking
// word), or "random-string".
-(NSString *) credentialRuleInText:(NSString *)text;
// The same, taking random strings of at least that many characters for one, instead of the rules' minimum, and
// leaving out the rules of the "signInLinks" switch when signInLinks is NO.
-(NSString *) credentialRuleInText:(NSString *)text minimumRandomLength:(NSUInteger)minimum signInLinks:(BOOL)signInLinks;
@property (nonatomic, readonly) NSUInteger minimumRandomLength;	// the rules' ("random" / "minRandomLength")
// What a rule's matches are called ("GitHub token", "password", "random string"); "credential" for an unknown id.
-(NSString *) titleForRule:(NSString *)ruleId;
// What a masked credential may show of itself: the static start of the rule's secret ("glpat-" of a GitLab token),
// the longest of the rule's visible prefixes the secret starts with, else the secret's first character. For an id
// without a rule of its own ("password", "random-string", a user's class) or a text the rule no longer finds a
// secret in, the text's first character. "" for an empty text.
-(NSString *) visibleStartOfText:(NSString *)text rule:(NSString *)ruleId;
-(BOOL) isCredential:(NSString *)text;

// Remembered on the clipping, so lists can ask for every row they draw.
-(BOOL) isCredentialClipping:(FlycutClipping *)clipping;

@property (nonatomic, readonly) int rulesVersion;

@end
