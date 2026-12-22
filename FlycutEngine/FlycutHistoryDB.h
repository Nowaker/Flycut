//
//  FlycutHistoryDB.h
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

// FlycutHistoryDB persists clipping lists in SQLite, one row per clipping,
// written as each change happens rather than rewriting the whole history.

#import <Foundation/Foundation.h>
#import "FlycutStore.h"

typedef struct {
	int64_t at;			// milliseconds since 1970 of the newest change seen; 0 if none
	NSString *machine;	// the machine that made it
	BOOL deleted;
} FlycutSyncState;

@interface FlycutHistoryDB : NSObject <FlycutStorePersistence>

+(NSString *) defaultPath;

// Returns nil if the database cannot be opened or created.
-(instancetype) initWithPath:(NSString *)path;
@property (nonatomic, readonly) NSString *databasePath;

-(NSArray *) clippingsInList:(FlycutHistoryList)list withDisplayLength:(int)displayLength;
-(NSArray *) clippingsInList:(FlycutHistoryList)list withDisplayLength:(int)displayLength complete:(BOOL *)complete;
-(void) replaceList:(FlycutHistoryList)list withClippings:(NSArray *)clippings;
-(void) clearAll;

-(NSString *) metaValueForKey:(NSString *)key;
-(FlycutSyncState) syncStateForClipId:(NSString *)clipId inList:(FlycutHistoryList)list;
-(void) setSyncState:(FlycutSyncState)state forClipId:(NSString *)clipId inList:(FlycutHistoryList)list;
-(int64_t) latestSyncChangeInList:(FlycutHistoryList)list;
-(void) beginTransaction;
-(void) commitTransaction;
-(BOOL) setMetaValue:(NSString *)value forKey:(NSString *)key;
-(BOOL) readMetaValue:(NSString **)value forKey:(NSString *)key;

// Content id -> {"cls": "credential" or "plain", "at", "m"}: the newest classification of each text.
-(NSDictionary *) credentialClasses;
-(void) setCredentialClass:(NSString *)cls at:(int64_t)at machine:(NSString *)machine forContentId:(NSString *)cid;
// Content id -> rule id, for every text the credential rules ever took for a credential.
-(NSDictionary *) rememberedCredentials;
-(void) rememberCredentialRule:(NSString *)rule forContentId:(NSString *)cid;
// "<list>/<clip id>" -> the newest purge's at. A purge only ever moves later.
-(NSDictionary *) purges;
-(int64_t) purgeAtForClipId:(NSString *)clipId inList:(FlycutHistoryList)list;
-(void) setPurgeAt:(int64_t)at forClipId:(NSString *)clipId inList:(FlycutHistoryList)list;
// The relayed copies hidden for a clipping (FlycutStore): {"id", "cid" if it is a text}.
-(NSArray *) relayedCopiesOfClipId:(NSString *)clipId inList:(FlycutHistoryList)list;
-(BOOL) hasRelayedCopies;
-(void) setRelayedCopy:(FlycutClipping *)copy contentId:(NSString *)cid of:(FlycutClipping *)kept inList:(FlycutHistoryList)list;
-(void) forgetRelayedCopy:(NSString *)copyId inList:(FlycutHistoryList)list;

@end
