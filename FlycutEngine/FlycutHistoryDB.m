//
//  FlycutHistoryDB.m
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import "FlycutHistoryDB.h"
#import <sqlite3.h>
#import <sys/stat.h>

static const int kSchemaVersion = 8;

@implementation FlycutHistoryDB {
	sqlite3 *db;
	sqlite3_stmt *saveStatement;
	sqlite3_stmt *removeStatement;
	sqlite3_stmt *clearStatement;
}

+(NSString *) defaultPath
{
	NSString *appSupport = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
	NSString *directory = [appSupport stringByAppendingPathComponent:[[NSBundle mainBundle] bundleIdentifier]];
	return [directory stringByAppendingPathComponent:@"History.sqlite"];
}

-(instancetype) initWithPath:(NSString *)path
{
	self = [super init];
	if ( !self )
		return nil;

	// Clipboard history routinely holds secrets, so neither the directory nor the database is readable by other users.
	NSString *directory = [path stringByDeletingLastPathComponent];
	[[NSFileManager defaultManager] createDirectoryAtPath:directory
							  withIntermediateDirectories:YES
											   attributes:@{NSFilePosixPermissions: @0700}
													error:nil];

	if ( sqlite3_open_v2([path fileSystemRepresentation], &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL) != SQLITE_OK ) {
		NSLog(@"Flycut: cannot open history database %@: %s", path, sqlite3_errmsg(db));
		[self release];
		return nil;
	}
	chmod([path fileSystemRepresentation], 0600);

	if ( ![self migrate] || ![self prepareStatements] ) {
		[self release];
		return nil;
	}
	return self;
}

-(BOOL) exec:(NSString *)sql
{
	char *error = NULL;
	if ( sqlite3_exec(db, [sql UTF8String], NULL, NULL, &error) != SQLITE_OK ) {
		NSLog(@"Flycut: history database error in \"%@\": %s", sql, error);
		sqlite3_free(error);
		return NO;
	}
	return YES;
}

-(NSString *) databasePath
{
	const char *path = sqlite3_db_filename(db, "main");
	return path && *path ? [[NSFileManager defaultManager] stringWithFileSystemRepresentation:path length:strlen(path)] : nil;
}

-(int) schemaVersion
{
	sqlite3_stmt *statement = NULL;
	int version = 0;
	if ( sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, NULL) == SQLITE_OK
		&& sqlite3_step(statement) == SQLITE_ROW )
		version = sqlite3_column_int(statement, 0);
	sqlite3_finalize(statement);
	return version;
}

-(BOOL) migrate
{
	if ( ![self exec:@"PRAGMA journal_mode = WAL"] || ![self exec:@"PRAGMA synchronous = NORMAL"] )
		return NO;

	if ( [self schemaVersion] < 1 ) {
		BOOL created = [self exec:@"BEGIN"]
			&& [self exec:@"CREATE TABLE clips ("
				 "list INTEGER NOT NULL, "
				 "id TEXT NOT NULL, "
				 "rank REAL NOT NULL, "
				 "contents TEXT NOT NULL, "
				 "type TEXT, "
				 "app_name TEXT, "
				 "app_bundle_path TEXT, "
				 "timestamp INTEGER NOT NULL DEFAULT 0, "
				 "PRIMARY KEY (list, id))"]
			&& [self exec:@"CREATE INDEX clips_by_rank ON clips (list, rank)"]
			&& [self exec:@"CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)"]
			&& [self exec:@"PRAGMA user_version = 1"]
			&& [self exec:@"COMMIT"];
		if ( !created ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	if ( [self schemaVersion] < 2 ) {
		// The newest change sync has seen per clipping, kept after deletion so an older change can't bring it back.
		BOOL created = [self exec:@"BEGIN"]
			&& [self exec:@"CREATE TABLE sync_state ("
				 "list INTEGER NOT NULL, "
				 "id TEXT NOT NULL, "
				 "at INTEGER NOT NULL, "
				 "machine TEXT NOT NULL, "
				 "deleted INTEGER NOT NULL DEFAULT 0, "
				 "PRIMARY KEY (list, id))"]
			&& [self exec:@"PRAGMA user_version = 2"]
			&& [self exec:@"COMMIT"];
		if ( !created ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	if ( [self schemaVersion] < 3 ) {
		// The pasteboard items as JSON (see FlycutClipping -items), and whether contents only describes them.
		BOOL added = [self exec:@"BEGIN"]
			&& [self exec:@"ALTER TABLE clips ADD COLUMN items TEXT"]
			&& [self exec:@"ALTER TABLE clips ADD COLUMN described INTEGER NOT NULL DEFAULT 0"]
			&& [self exec:@"PRAGMA user_version = 3"]
			&& [self exec:@"COMMIT"];
		if ( !added ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	if ( [self schemaVersion] < 4 ) {
		// Texts the user classified (newest change per content id wins), texts the rules ever took for credentials
		// (so they stay credentials when the rules change), and purges: no put or del of a purged clipping as old
		// as the purge counts again, from any machine.
		BOOL created = [self exec:@"BEGIN"]
			&& [self exec:@"CREATE TABLE credential_class (cid TEXT PRIMARY KEY, cls TEXT NOT NULL, at INTEGER NOT NULL, machine TEXT NOT NULL)"]
			&& [self exec:@"CREATE TABLE credential_remembered (cid TEXT PRIMARY KEY, rule TEXT NOT NULL)"]
			&& [self exec:@"CREATE TABLE sync_purge (list INTEGER NOT NULL, id TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (list, id))"]
			&& [self exec:@"PRAGMA user_version = 4"]
			&& [self exec:@"COMMIT"];
		if ( !created ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	if ( [self schemaVersion] < 5 ) {
		BOOL added = [self exec:@"BEGIN"]
			&& [self exec:@"ALTER TABLE clips ADD COLUMN recognized_text INTEGER NOT NULL DEFAULT 0"]
			&& [self exec:@"PRAGMA user_version = 5"]
			&& [self exec:@"COMMIT"];
		if ( !added ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	if ( [self schemaVersion] < 6 ) {
		BOOL added = [self exec:@"BEGIN"]
			&& [self exec:@"ALTER TABLE clips ADD COLUMN relayed INTEGER NOT NULL DEFAULT 0"]
			&& [self exec:@"PRAGMA user_version = 6"]
			&& [self exec:@"COMMIT"];
		if ( !added ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	if ( [self schemaVersion] < 7 ) {
		// The relayed copies hidden for a clipping, which its purge and its class cover too.
		BOOL created = [self exec:@"BEGIN"]
			&& [self exec:@"CREATE TABLE relayed_copy (list INTEGER NOT NULL, id TEXT NOT NULL, kept TEXT NOT NULL, cid TEXT, timestamp INTEGER NOT NULL, PRIMARY KEY (list, id))"]
			&& [self exec:@"PRAGMA user_version = 7"]
			&& [self exec:@"COMMIT"];
		if ( !created ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	if ( [self schemaVersion] < 8 ) {
		BOOL added = [self exec:@"BEGIN"]
			&& [self exec:@"ALTER TABLE clips ADD COLUMN items_label TEXT"]
			&& [self exec:[NSString stringWithFormat:@"PRAGMA user_version = %d", kSchemaVersion]]
			&& [self exec:@"COMMIT"];
		if ( !added ) {
			[self exec:@"ROLLBACK"];
			return NO;
		}
	}
	return YES;
}

-(BOOL) prepare:(const char *)sql into:(sqlite3_stmt **)statement
{
	if ( sqlite3_prepare_v2(db, sql, -1, statement, NULL) != SQLITE_OK ) {
		NSLog(@"Flycut: cannot prepare \"%s\": %s", sql, sqlite3_errmsg(db));
		return NO;
	}
	return YES;
}

-(BOOL) prepareStatements
{
	return [self prepare:"INSERT OR REPLACE INTO clips (list, id, rank, contents, type, app_name, app_bundle_path, timestamp, items, described, recognized_text, relayed, items_label) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)" into:&saveStatement]
		&& [self prepare:"DELETE FROM clips WHERE list = ? AND id = ?" into:&removeStatement]
		&& [self prepare:"DELETE FROM clips WHERE list = ?" into:&clearStatement];
}

static void bindString(sqlite3_stmt *statement, int column, NSString *value)
{
	if ( nil == value ) {
		sqlite3_bind_null(statement, column);
		return;
	}
	NSData *utf8 = [value dataUsingEncoding:NSUTF8StringEncoding];
	sqlite3_bind_text(statement, column, [utf8 bytes], (int)[utf8 length], SQLITE_TRANSIENT);
}

static NSString *columnString(sqlite3_stmt *statement, int column)
{
	const void *bytes = sqlite3_column_text(statement, column);
	if ( NULL == bytes )
		return nil;
	return [[[NSString alloc] initWithBytes:bytes length:sqlite3_column_bytes(statement, column) encoding:NSUTF8StringEncoding] autorelease];
}

static NSString *ItemsJSON(NSArray *items)
{
	if ( [items count] == 0 )
		return nil;
	NSData *json = [NSJSONSerialization dataWithJSONObject:items options:0 error:nil];
	return json ? [[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] autorelease] : nil;
}

static NSArray *ItemsFromJSON(NSString *json)
{
	if ( [json length] == 0 )
		return nil;
	id items = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
	return [items isKindOfClass:[NSArray class]] ? items : nil;
}

-(void) step:(sqlite3_stmt *)statement
{
	if ( sqlite3_step(statement) != SQLITE_DONE )
		NSLog(@"Flycut: history database write failed: %s", sqlite3_errmsg(db));
	sqlite3_reset(statement);
	sqlite3_clear_bindings(statement);
}

-(void) saveClipping:(FlycutClipping *)clipping inList:(int)list
{
	sqlite3_bind_int(saveStatement, 1, list);
	bindString(saveStatement, 2, [clipping clipId]);
	sqlite3_bind_double(saveStatement, 3, [clipping rank]);
	bindString(saveStatement, 4, [clipping contents] ?: @"");
	bindString(saveStatement, 5, [clipping type]);
	bindString(saveStatement, 6, [clipping appLocalizedName]);
	bindString(saveStatement, 7, [clipping appBundleURL]);
	sqlite3_bind_int64(saveStatement, 8, [clipping timestamp]);
	bindString(saveStatement, 9, ItemsJSON([clipping items]));
	sqlite3_bind_int(saveStatement, 10, [clipping contentsDescribeItems] ? 1 : 0);
	sqlite3_bind_int(saveStatement, 11, [clipping hasRecognizedText] ? 1 : 0);
	sqlite3_bind_int(saveStatement, 12, [clipping relayed] ? 1 : 0);
	bindString(saveStatement, 13, [clipping itemsLabel]);
	[self step:saveStatement];
}

-(void) clearList:(int)list
{
	sqlite3_bind_int(clearStatement, 1, list);
	[self step:clearStatement];
}

-(NSArray *) clippingsInList:(FlycutHistoryList)list withDisplayLength:(int)displayLength
{
	return [self clippingsInList:list withDisplayLength:displayLength complete:NULL];
}

-(NSArray *) clippingsInList:(FlycutHistoryList)list withDisplayLength:(int)displayLength complete:(BOOL *)complete
{
	if ( complete )
		*complete = NO;
	NSMutableArray *clippings = [NSMutableArray array];
	sqlite3_stmt *statement = NULL;
	if ( ![self prepare:"SELECT id, rank, contents, type, app_name, app_bundle_path, timestamp, items, described, recognized_text, relayed, items_label FROM clips WHERE list = ? ORDER BY rank DESC" into:&statement] )
		return clippings;

	sqlite3_bind_int(statement, 1, list);
	int result;
	BOOL allItemsReadable = YES;
	while ( (result = sqlite3_step(statement)) == SQLITE_ROW ) {
		FlycutClipping *clipping = [[FlycutClipping alloc] initWithContents:columnString(statement, 2) ?: @""
																   withType:columnString(statement, 3)
														  withDisplayLength:displayLength
													   withAppLocalizedName:columnString(statement, 4)
														   withAppBundleURL:columnString(statement, 5)
															  withTimestamp:(NSInteger)sqlite3_column_int64(statement, 6)];
		[clipping setClipId:columnString(statement, 0)];
		[clipping setRank:sqlite3_column_double(statement, 1)];
		BOOL hasStoredItems = complete && sqlite3_column_type(statement, 7) != SQLITE_NULL;
		NSArray *items = ItemsFromJSON(columnString(statement, 7));
		if ( hasStoredItems && !items )
			allItemsReadable = NO;
		[clipping setItems:items];
		[clipping setContentsDescribeItems:sqlite3_column_int(statement, 8) != 0];
		[clipping setHasRecognizedText:sqlite3_column_int(statement, 9) != 0];
		[clipping setRelayed:sqlite3_column_int(statement, 10) != 0];
		[clipping setItemsLabel:columnString(statement, 11)];
		[clipping removeRecognizedTextHeading];
		[clipping resetDisplayString];
		[clippings addObject:clipping];
		[clipping release];
	}
	sqlite3_finalize(statement);
	if ( complete )
		*complete = result == SQLITE_DONE && allItemsReadable;
	return clippings;
}

-(void) replaceList:(FlycutHistoryList)list withClippings:(NSArray *)clippings
{
	[self exec:@"BEGIN IMMEDIATE"];
	[self clearList:list];
	for ( FlycutClipping *clipping in clippings )
		[self saveClipping:clipping inList:list];
	[self exec:@"COMMIT"];
}

-(void) clearAll
{
	[self exec:@"DELETE FROM clips"];
}

-(FlycutSyncState) syncStateForClipId:(NSString *)clipId inList:(FlycutHistoryList)list
{
	FlycutSyncState state = { 0, nil, NO };
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"SELECT at, machine, deleted FROM sync_state WHERE list = ? AND id = ?" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, clipId);
		if ( sqlite3_step(statement) == SQLITE_ROW ) {
			state.at = sqlite3_column_int64(statement, 0);
			state.machine = columnString(statement, 1);
			state.deleted = sqlite3_column_int(statement, 2) != 0;
		}
	}
	sqlite3_finalize(statement);
	return state;
}

-(void) setSyncState:(FlycutSyncState)state forClipId:(NSString *)clipId inList:(FlycutHistoryList)list
{
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"INSERT OR REPLACE INTO sync_state (list, id, at, machine, deleted) VALUES (?, ?, ?, ?, ?)" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, clipId);
		sqlite3_bind_int64(statement, 3, state.at);
		bindString(statement, 4, state.machine ?: @"");
		sqlite3_bind_int(statement, 5, state.deleted ? 1 : 0);
		[self step:statement];
	}
	sqlite3_finalize(statement);
}

-(int64_t) latestSyncChangeInList:(FlycutHistoryList)list
{
	sqlite3_stmt *statement = NULL;
	int64_t at = 0;
	if ( [self prepare:"SELECT MAX(at) FROM sync_state WHERE list = ?" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		if ( sqlite3_step(statement) == SQLITE_ROW )
			at = sqlite3_column_int64(statement, 0);
	}
	sqlite3_finalize(statement);
	return at;
}

-(void) beginTransaction
{
	[self exec:@"BEGIN IMMEDIATE"];
}

-(void) commitTransaction
{
	[self exec:@"COMMIT"];
}

-(NSString *) metaValueForKey:(NSString *)key
{
	NSString *value = nil;
	[self readMetaValue:&value forKey:key];
	return value;
}

-(BOOL) readMetaValue:(NSString **)value forKey:(NSString *)key
{
	sqlite3_stmt *statement = NULL;
	*value = nil;
	BOOL read = NO;
	if ( [self prepare:"SELECT value FROM meta WHERE key = ?" into:&statement] ) {
		bindString(statement, 1, key);
		int result = sqlite3_step(statement);
		if ( result == SQLITE_ROW )
			*value = columnString(statement, 0);
		read = result == SQLITE_ROW || result == SQLITE_DONE;
	}
	return sqlite3_finalize(statement) == SQLITE_OK && read;
}

-(BOOL) setMetaValue:(NSString *)value forKey:(NSString *)key
{
	sqlite3_stmt *statement = NULL;
	BOOL written = NO;
	if ( [self prepare:"INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)" into:&statement] ) {
		bindString(statement, 1, key);
		bindString(statement, 2, value);
		written = sqlite3_step(statement) == SQLITE_DONE && sqlite3_changes(db) == 1;
		if ( !written )
			NSLog(@"Flycut: history metadata write failed: %s", sqlite3_errmsg(db));
	}
	return sqlite3_finalize(statement) == SQLITE_OK && written;
}

#pragma mark Credential classes and purges

-(NSDictionary *) credentialClasses
{
	NSMutableDictionary *classes = [NSMutableDictionary dictionary];
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"SELECT cid, cls, at, machine FROM credential_class" into:&statement] )
		while ( sqlite3_step(statement) == SQLITE_ROW )
			[classes setObject:@{@"cls": columnString(statement, 1), @"at": @(sqlite3_column_int64(statement, 2)), @"m": columnString(statement, 3)}
						forKey:columnString(statement, 0)];
	sqlite3_finalize(statement);
	return classes;
}

-(void) setCredentialClass:(NSString *)cls at:(int64_t)at machine:(NSString *)machine forContentId:(NSString *)cid
{
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"INSERT OR REPLACE INTO credential_class (cid, cls, at, machine) VALUES (?, ?, ?, ?)" into:&statement] ) {
		bindString(statement, 1, cid);
		bindString(statement, 2, cls);
		sqlite3_bind_int64(statement, 3, at);
		bindString(statement, 4, machine ?: @"");
		[self step:statement];
	}
	sqlite3_finalize(statement);
}

-(NSDictionary *) rememberedCredentials
{
	NSMutableDictionary *remembered = [NSMutableDictionary dictionary];
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"SELECT cid, rule FROM credential_remembered" into:&statement] )
		while ( sqlite3_step(statement) == SQLITE_ROW )
			[remembered setObject:columnString(statement, 1) forKey:columnString(statement, 0)];
	sqlite3_finalize(statement);
	return remembered;
}

-(void) rememberCredentialRule:(NSString *)rule forContentId:(NSString *)cid
{
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"INSERT OR REPLACE INTO credential_remembered (cid, rule) VALUES (?, ?)" into:&statement] ) {
		bindString(statement, 1, cid);
		bindString(statement, 2, rule);
		[self step:statement];
	}
	sqlite3_finalize(statement);
}

-(NSDictionary *) purges
{
	NSMutableDictionary *purges = [NSMutableDictionary dictionary];
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"SELECT list, id, at FROM sync_purge" into:&statement] )
		while ( sqlite3_step(statement) == SQLITE_ROW )
			[purges setObject:@(sqlite3_column_int64(statement, 2))
					   forKey:[NSString stringWithFormat:@"%d/%@", sqlite3_column_int(statement, 0), columnString(statement, 1)]];
	sqlite3_finalize(statement);
	return purges;
}

-(int64_t) purgeAtForClipId:(NSString *)clipId inList:(FlycutHistoryList)list
{
	sqlite3_stmt *statement = NULL;
	int64_t at = 0;
	if ( [self prepare:"SELECT at FROM sync_purge WHERE list = ? AND id = ?" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, clipId);
		if ( sqlite3_step(statement) == SQLITE_ROW )
			at = sqlite3_column_int64(statement, 0);
	}
	sqlite3_finalize(statement);
	return at;
}

-(void) setPurgeAt:(int64_t)at forClipId:(NSString *)clipId inList:(FlycutHistoryList)list
{
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"INSERT INTO sync_purge (list, id, at) VALUES (?, ?, ?) ON CONFLICT (list, id) DO UPDATE SET at = MAX(at, excluded.at)" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, clipId);
		sqlite3_bind_int64(statement, 3, at);
		[self step:statement];
	}
	sqlite3_finalize(statement);
}

#pragma mark Relayed copies

-(NSArray *) relayedCopiesOfClipId:(NSString *)clipId inList:(FlycutHistoryList)list
{
	NSMutableArray *copies = [NSMutableArray array];
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"SELECT id, cid FROM relayed_copy WHERE list = ? AND kept = ? ORDER BY id" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, clipId);
		while ( sqlite3_step(statement) == SQLITE_ROW ) {
			NSString *cid = columnString(statement, 1);
			NSMutableDictionary *copy = [NSMutableDictionary dictionaryWithObject:columnString(statement, 0) forKey:@"id"];
			if ( cid )
				[copy setObject:cid forKey:@"cid"];
			[copies addObject:copy];
		}
	}
	sqlite3_finalize(statement);
	return copies;
}

-(BOOL) hasRelayedCopies
{
	sqlite3_stmt *statement = NULL;
	BOOL has = [self prepare:"SELECT 1 FROM relayed_copy LIMIT 1" into:&statement] && sqlite3_step(statement) == SQLITE_ROW;
	sqlite3_finalize(statement);
	return has;
}

-(void) setRelayedCopy:(FlycutClipping *)copy contentId:(NSString *)cid of:(FlycutClipping *)kept inList:(FlycutHistoryList)list
{
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"INSERT OR REPLACE INTO relayed_copy (list, id, kept, cid, timestamp) VALUES (?, ?, ?, ?, ?)" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, [copy clipId]);
		bindString(statement, 3, [kept clipId]);
		bindString(statement, 4, cid);
		sqlite3_bind_int64(statement, 5, [copy timestamp]);
		[self step:statement];
	}
	sqlite3_finalize(statement);
	// What was hidden for the copy is now the kept clipping's, if it was copied near enough to that to be the same
	// copy; otherwise it is a copy of its own again.
	statement = NULL;
	if ( [self prepare:"UPDATE relayed_copy SET kept = ? WHERE list = ? AND kept = ? AND ABS(timestamp - ?) <= ?" into:&statement] ) {
		bindString(statement, 1, [kept clipId]);
		sqlite3_bind_int(statement, 2, list);
		bindString(statement, 3, [copy clipId]);
		sqlite3_bind_int64(statement, 4, [kept timestamp]);
		sqlite3_bind_int(statement, 5, FlycutRelayedCopySeconds);
		[self step:statement];
	}
	sqlite3_finalize(statement);
	statement = NULL;
	if ( [self prepare:"DELETE FROM relayed_copy WHERE list = ? AND kept = ?" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, [copy clipId]);
		[self step:statement];
	}
	sqlite3_finalize(statement);
}

-(void) forgetRelayedCopy:(NSString *)copyId inList:(FlycutHistoryList)list
{
	sqlite3_stmt *statement = NULL;
	if ( [self prepare:"DELETE FROM relayed_copy WHERE list = ? AND id = ?" into:&statement] ) {
		sqlite3_bind_int(statement, 1, list);
		bindString(statement, 2, copyId);
		[self step:statement];
	}
	sqlite3_finalize(statement);
}

#pragma mark FlycutStorePersistence

- (void)store:(FlycutStore *)store didSaveClipping:(FlycutClipping *)clipping
{
	[self saveClipping:clipping inList:[store persistenceListId]];
}

- (void)store:(FlycutStore *)store didRemoveClippings:(NSArray *)clippings
{
	[self exec:@"SAVEPOINT remove_clippings"];
	for ( FlycutClipping *clipping in clippings ) {
		sqlite3_bind_int(removeStatement, 1, [store persistenceListId]);
		bindString(removeStatement, 2, [clipping clipId]);
		[self step:removeStatement];
	}
	[self exec:@"RELEASE remove_clippings"];
}

- (void)store:(FlycutStore *)store didPurgeClippings:(NSArray *)clippings
{
	[self store:store didRemoveClippings:clippings];
}

- (void)store:(FlycutStore *)store didDropClippings:(NSArray *)clippings
{
	[self store:store didRemoveClippings:clippings];
}

- (void)storeDidClear:(FlycutStore *)store
{
	[self clearList:[store persistenceListId]];
}

-(void) dealloc
{
	sqlite3_finalize(saveStatement);
	sqlite3_finalize(removeStatement);
	sqlite3_finalize(clearStatement);
	sqlite3_close(db);
	[super dealloc];
}

@end
