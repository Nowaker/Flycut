//
//  FlycutCredentialClassifier.h
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

// FlycutCredentialClassifier decides whether a text counts as a credential. A text is named by its content id
// (FlycutSyncCrypto -contentIdOfText:), so the decision covers every copy of it, in every list, on every machine:
//   1. the user's class for it ("credential" or "plain", from a "class" sync event; the newest (at, m) wins),
//   2. else whether the credential rules ever took it for one here (remembered, so a rules change keeps it one),
//      or another machine sealed it,
//   3. else the credential rules.
// Classes and remembered texts are kept in the history database. Main thread only.

#import <Foundation/Foundation.h>
#import "FlycutClipping.h"

@class FlycutCredentialDetector, FlycutHistoryDB, FlycutSyncCrypto;

extern NSString *const FlycutCredentialClassCredential;	// "credential"
extern NSString *const FlycutCredentialClassPlain;		// "plain"

@interface FlycutCredentialClassifier : NSObject

+(instancetype) sharedClassifier;
-(instancetype) initWithDetector:(FlycutCredentialDetector *)detector;

// Loads the classes and remembered texts it holds; nil keeps them in memory only.
@property (nonatomic, retain) FlycutHistoryDB *historyDB;
// The key content ids are made with: the server token's, so every machine agrees. Without one (no sync, or a
// sync folder) a fixed local key is used.
@property (nonatomic, retain) FlycutSyncCrypto *contentKey;
@property (nonatomic, readonly) FlycutCredentialDetector *detector;
// Changes whenever a decision may have: a class, a remembered text, the key.
@property (nonatomic, readonly) NSUInteger generation;
// Whether a masked credential shows its static start (a token's "glpat-", a password's first character). YES.
@property (nonatomic, assign) BOOL showsCredentialStart;
// The shortest random string taken for a password; 0 for the rules' own minimum, which it then returns. A longer
// minimum applies to texts not recognized before: one that was stays a credential, and sealed in sync logs, until
// the user classifies it plain.
@property (nonatomic, assign) NSUInteger minimumRandomLength;
// Whether an address with a long random sign-in value (code=, session=, ticket=) counts as a credential. YES. NO
// applies to texts not recognized before, as a longer minimum does.
@property (nonatomic, assign) BOOL recognizesSignInLinks;

// The snapshot has its own classifier dictionaries and no database connection.
-(FlycutCredentialClassifier *) detachedSnapshot;
-(NSDictionary *) rewritePolicy;
-(void) mergeRememberedRulesFrom:(FlycutCredentialClassifier *)snapshot;

-(NSString *) contentIdOfText:(NSString *)text;
// nil for a clipping without text of its own (an image, described by its contents).
-(NSString *) contentIdOfClipping:(FlycutClipping *)clipping;

// The rule the text counts as a credential by (a rule id of the detector, "user" for a user's class with no
// rule behind it, "sealed" when only another machine's sealing says so), or nil when it doesn't.
-(NSString *) credentialRuleOfText:(NSString *)text;
-(BOOL) isCredentialText:(NSString *)text;
// Worked out once per clipping and generation, so lists can ask for every row they draw.
-(BOOL) isCredentialClipping:(FlycutClipping *)clipping;
// What the credential is called ("GitHub token", "random string"), nil for a clipping that isn't one.
-(NSString *) credentialTitleOfClipping:(FlycutClipping *)clipping;
-(NSString *) credentialTitleOfText:(NSString *)text;
// How a credential shows in place of its text ("glpat-•••••••• GitLab token, 26 characters"), nil for a clipping
// or text that isn't one. The clipping keeps what it shows of itself.
-(NSString *) maskedTextOfClipping:(FlycutClipping *)clipping;
-(NSString *) maskedTextOfText:(NSString *)text;

// The user's class of a text, or nil.
-(NSString *) classOfContentId:(NSString *)cid;
// Takes a class event; NO when an equal or newer (at, machine) is already known.
-(BOOL) applyClass:(NSString *)cls toContentId:(NSString *)cid at:(int64_t)at machine:(NSString *)machine;
// Another machine sealed this text, so it counts as a credential unless the user says otherwise.
-(void) noteSealedText:(NSString *)text;

@end

// A masked credential's row text: "ghp_•••••••• GitHub token, 40 characters", start being what it shows of itself
// (nil or "" for nothing). Every masked row goes through it.
NSString *FlycutMaskedCredential(NSString *start, NSString *title, NSString *text);
// Characters as people count them: Unicode code points, not UTF-16 units.
NSUInteger FlycutCodePointCount(NSString *text);
