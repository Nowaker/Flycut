//
//  FlycutFolderSync.m
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import "FlycutFolderSync.h"
#ifdef FLYCUT_MAC
#import "../FlycutStartupDiagnostics.h"
#endif
#import "FlycutCredentialClassifier.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *const kLogExtension = @"jsonl";
static const NSUInteger kTailLength = 32;
// How long a line whose data hasn't arrived yet (the folder tool copies files in any order) is waited for.
static const int64_t kMissingBlobWaitMilliseconds = 10 * 60 * 1000;
static const NSTimeInterval kUnreferencedBlobAge = 600;

#ifdef FLYCUT_ENGINE_TESTS
extern ssize_t FlycutEngineTestAppend(int fd, const void *bytes, size_t count);
#endif

static dispatch_queue_t OwnLogQueue(void)
{
	static dispatch_queue_t queue;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		queue = dispatch_queue_create("net.nowaker.flycut.own-log", DISPATCH_QUEUE_SERIAL);
	});
	return queue;
}

static NSArray *IdentityOfStat(struct stat st)
{
	if ( !S_ISREG(st.st_mode) )
		return nil;
	return @[@(st.st_ino), @(st.st_dev), @(st.st_size), @(st.st_mtimespec.tv_sec), @(st.st_mtimespec.tv_nsec),
			 @(st.st_ctimespec.tv_sec), @(st.st_ctimespec.tv_nsec)];
}

static NSArray *LogIdentity(NSString *path)
{
	struct stat st;
	return lstat([path fileSystemRepresentation], &st) == 0 ? IdentityOfStat(st) : nil;
}

static NSData *ReadOwnLog(NSString *path, NSArray *identity)
{
	int fd = open([path fileSystemRepresentation], O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
	if ( fd < 0 )
		return nil;
	struct stat st;
	NSData *contents = nil;
	if ( fstat(fd, &st) == 0 && st.st_size <= UINT32_MAX && [IdentityOfStat(st) isEqual:identity] ) {
		NSUInteger size = (NSUInteger)st.st_size, offset = 0;
		NSMutableData *data = [NSMutableData dataWithLength:size];
		char *bytes = [data mutableBytes];
		while ( offset < size ) {
			ssize_t count = read(fd, bytes + offset, MIN(size - offset, (NSUInteger)SSIZE_MAX));
			if ( count < 0 && errno == EINTR )
				continue;
			if ( count <= 0 )
				break;
			offset += count;
		}
		if ( offset == size && fstat(fd, &st) == 0 && [IdentityOfStat(st) isEqual:identity] )
			contents = data;
	}
	close(fd);
	return contents;
}

static NSString *StagePrivateFile(NSData *bytes, NSString *folder)
{
	NSString *path = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.rewriting", [[NSUUID UUID] UUIDString]]];
	const char *file = [path fileSystemRepresentation];
	int fd = open(file, O_WRONLY | O_CREAT | O_EXCL, 0600);
	if ( fd < 0 )
		return nil;
	BOOL written = write(fd, [bytes bytes], [bytes length]) == (ssize_t)[bytes length] && fsync(fd) == 0;
	if ( close(fd) == 0 && written )
		return path;
	unlink(file);
	return nil;
}

typedef NS_ENUM(int, FlycutEventOutcome) {
	FlycutEventIgnored = 0,
	FlycutEventApplied,
	FlycutEventWaiting,	// refers to data that isn't in the folder yet; read again from this line next time
};

static int64_t NowMilliseconds(void)
{
	return (int64_t)([[NSDate date] timeIntervalSince1970] * 1000);
}

// Whether a change made at (at, machine) beats one made at (otherAt, otherMachine).
static BOOL ChangeIsNewer(int64_t at, NSString *machine, int64_t otherAt, NSString *otherMachine)
{
	if ( at != otherAt )
		return at > otherAt;
	return [machine ?: @"" compare:otherMachine ?: @""] == NSOrderedDescending;
}

static NSString *HexString(NSData *data)
{
	NSMutableString *hex = [NSMutableString stringWithCapacity:[data length] * 2];
	const unsigned char *bytes = [data bytes];
	for ( NSUInteger i = 0; i < [data length]; i++ )
		[hex appendFormat:@"%02x", bytes[i]];
	return hex;
}

@implementation FlycutFolderSync {
	FlycutHistoryDB *historyDB;
	FlycutStore *clippingStore;
	FlycutStore *favoritesStore;
	NSTimer *pollTimer;
	BOOL applyingRemoteChanges;
	int64_t lastLocalAt;
	NSMutableSet *otherMachines;
	NSMutableDictionary *pendingChanges[2];	// per list: clip id -> clipping to place, or NSNull to remove
	NSMutableDictionary *purges;	// "<list>/<clip id>" -> the newest purge's at
	BOOL ownLogNeedsRewrite;
	NSMutableArray *purgedTexts;	// of clippings purged by other machines in this poll
	BOOL started, stopped, ready, needsInitialExport, maintainingOwnLog, startupMaintenance, pollComplete, localWriteFailed;
	BOOL localWriteBlockNeedsRecording;
	NSUInteger lifetime, logRevision, incompletePollRevision;
	NSMutableArray *uploadWaiters;
	NSArray *validatedIdentity;
	NSDictionary *validatedPolicy;
	NSString *validatedSignature;
	NSMutableData *appendedSinceValidation;
	NSMutableDictionary *stagedBlobs;
}

@synthesize folder, machineId, lastError, pollInterval, compactionThreshold, didApplyRemoteChanges, didPurgeClippings, crypto, classifier, blobStore;
@synthesize sealingRevision, ready, needsInitialExport;

static NSString *PurgeKey(int list, NSString *clipId)
{
	return [NSString stringWithFormat:@"%d/%@", list, clipId];
}

+(NSString *) blobDirectoryForMachine:(NSString *)machine inFolder:(NSString *)aFolder
{
	return [[aFolder stringByAppendingPathComponent:@"blobs"] stringByAppendingPathComponent:machine];
}

+(NSSet *) blobAddressesInLog:(NSData *)log
{
	NSMutableSet *addresses = [NSMutableSet set];
	const char *bytes = [log bytes];
	NSUInteger lineStart = 0, length = [log length];
	for ( NSUInteger i = 0; i < length; i++ ) {
		if ( bytes[i] != '\n' )
			continue;
		// Only lines with items are parsed; most are text clippings.
		NSData *line = [NSData dataWithBytesNoCopy:(void *)(bytes + lineStart) length:i - lineStart freeWhenDone:NO];
		lineStart = i + 1;
		if ( [line rangeOfData:[@"\"items\"" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, [line length])].location == NSNotFound )
			continue;
		NSDictionary *event = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
		NSArray *items = [event isKindOfClass:[NSDictionary class]] ? [event objectForKey:@"items"] : nil;
		if ( ![items isKindOfClass:[NSArray class]] )
			continue;
		for ( NSArray *item in items )
			if ( [item isKindOfClass:[NSArray class]] )
				for ( NSDictionary *representation in item )
					if ( [representation isKindOfClass:[NSDictionary class]] && [FlycutBlobStore isAddress:[representation objectForKey:@"b"]] )
						[addresses addObject:[representation objectForKey:@"b"]];
	}
	return addresses;
}

-(FlycutBlobStore *) blobsOfMachine:(NSString *)machine
{
	return [[[FlycutBlobStore alloc] initWithDirectory:[FlycutFolderSync blobDirectoryForMachine:machine inFolder:folder]] autorelease];
}

-(instancetype) initWithFolder:(NSString *)aFolder
					 historyDB:(FlycutHistoryDB *)aHistoryDB
				 clippingStore:(FlycutStore *)aClippingStore
				favoritesStore:(FlycutStore *)aFavoritesStore
{
	self = [super init];
	if ( !self )
		return nil;
	folder = [[aFolder stringByStandardizingPath] copy];
	historyDB = [aHistoryDB retain];
	clippingStore = [aClippingStore retain];
	favoritesStore = [aFavoritesStore retain];
	otherMachines = [[NSMutableSet alloc] init];
	pendingChanges[FlycutHistoryListClippings] = [[NSMutableDictionary alloc] init];
	pendingChanges[FlycutHistoryListFavorites] = [[NSMutableDictionary alloc] init];
	pollInterval = 2.0;
	compactionThreshold = 1000;
	machineId = [[self loadOrCreateMachineId] copy];
	classifier = [[FlycutCredentialClassifier sharedClassifier] retain];
	purges = [[historyDB purges] mutableCopy] ?: [[NSMutableDictionary alloc] init];
	purgedTexts = [[NSMutableArray alloc] init];
	uploadWaiters = [[NSMutableArray alloc] init];
	appendedSinceValidation = [[NSMutableData alloc] init];
	[self loadLocalWriteLatch];
	needsInitialExport = ![[NSFileManager defaultManager] fileExistsAtPath:[self ownLogPath]]
		|| [[historyDB metaValueForKey:[self initialExportKey]] isEqual:@"pending"];
	if ( needsInitialExport )
		[historyDB setMetaValue:@"pending" forKey:[self initialExportKey]];
	return self;
}

-(NSString *) loadOrCreateMachineId
{
	NSString *existing = [historyDB metaValueForKey:@"sync-machine-id"];
	if ( [existing length] )
		return existing;

	// gethostname, not -[NSProcessInfo hostName], which can wait seconds on a DNS lookup.
	char hostBuffer[256] = "";
	gethostname(hostBuffer, sizeof hostBuffer - 1);
	NSString *host = [[[NSString stringWithUTF8String:hostBuffer] componentsSeparatedByString:@"."] firstObject];
	NSCharacterSet *unsafe = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"] invertedSet];
	host = [[host componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@""];
	if ( [host length] == 0 )
		host = @"mac";
	NSString *suffix = [[[[NSUUID UUID] UUIDString] substringToIndex:8] lowercaseString];
	NSString *created = [NSString stringWithFormat:@"%@-%@", [host lowercaseString], suffix];
	[historyDB setMetaValue:created forKey:@"sync-machine-id"];
	return created;
}

-(NSString *) ownLogPath
{
	return [folder stringByAppendingPathComponent:[machineId stringByAppendingPathExtension:kLogExtension]];
}

-(NSString *) initialExportKey
{
	return [@"sync-initial-export:" stringByAppendingString:[self ownLogPath]];
}

-(NSString *) localWriteKey
{
	return [@"sync-own-log-write:" stringByAppendingString:[self ownLogPath]];
}

-(NSString *) localWriteFallbackPath
{
	NSString *database = [historyDB databasePath];
	if ( !database )
		return nil;
	NSString *scope = [FlycutBlobStore addressOfData:[[self ownLogPath] dataUsingEncoding:NSUTF8StringEncoding]];
	return [database stringByAppendingFormat:@".sync-write-%@.pending", scope];
}

-(void) loadLocalWriteLatch
{
	if ( localWriteFailed )
		return;
	NSString *writeState = nil;
	BOOL read = [historyDB readMetaValue:&writeState forKey:[self localWriteKey]];
	BOOL knownPending = read && writeState && ![writeState isEqual:@"complete"];
	NSString *fallback = [self localWriteFallbackPath];
	struct stat st;
	int result = fallback ? lstat([fallback fileSystemRepresentation], &st) : -1;
	BOOL fallbackUnreadable = fallback && result != 0 && errno != ENOENT;
	localWriteBlockNeedsRecording = !knownPending && result != 0 && (!read || fallbackUnreadable);
	localWriteFailed = knownPending || result == 0 || localWriteBlockNeedsRecording;
	if ( localWriteFailed )
		[self setLastError:localWriteBlockNeedsRecording ? @"cannot read sync write state; uploads are paused"
			: @"sync history has an unfinished local write; uploads are paused"];
}

-(BOOL) persistLocalWriteFallback
{
	NSString *path = [self localWriteFallbackPath];
	if ( !path )
		return NO;
	int fd = open([path fileSystemRepresentation], O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
	if ( fd < 0 )
		return errno == EEXIST;
	BOOL saved = fsync(fd) == 0;
	saved = close(fd) == 0 && saved;
	fd = open([[path stringByDeletingLastPathComponent] fileSystemRepresentation], O_RDONLY | O_DIRECTORY);
	if ( fd < 0 )
		return NO;
	saved = fsync(fd) == 0 && saved;
	return close(fd) == 0 && saved;
}

-(FlycutStore *) storeForList:(FlycutHistoryList)list
{
	return list == FlycutHistoryListFavorites ? favoritesStore : clippingStore;
}

-(void) setLastError:(NSString *)error
{
	if ( error )
		NSLog(@"Flycut sync: %@", error);
	[lastError release];
	lastError = [error copy];
}

#pragma mark Lifecycle

-(BOOL) start
{
	return [self startTracingFirstPoll:NO];
}

-(BOOL) startTracingFirstPoll:(BOOL)traceFirstPoll
{
	if ( started )
		return YES;
	BOOL isDirectory = NO;
	if ( ![[NSFileManager defaultManager] fileExistsAtPath:folder isDirectory:&isDirectory] || !isDirectory ) {
		[self setLastError:[NSString stringWithFormat:@"sync folder %@ does not exist", folder]];
		return NO;
	}
	if ( ![[NSFileManager defaultManager] isWritableFileAtPath:folder] ) {
		[self setLastError:[NSString stringWithFormat:@"sync folder %@ is not writable", folder]];
		return NO;
	}
	if ( !localWriteFailed )
		[self setLastError:nil];
	stopped = NO;
	[self loadLocalWriteLatch];
	started = YES;
	startupMaintenance = YES;
#ifdef FLYCUT_MAC
	if ( traceFirstPoll )
		FlycutLogStartupStage("sync.first-poll.begin");
#endif
	[self pollTimerFired:nil];
#ifdef FLYCUT_MAC
	if ( traceFirstPoll )
		FlycutLogStartupStage("sync.first-poll.complete");
#endif

	[pollTimer invalidate];
	[pollTimer release];
	pollTimer = [[NSTimer timerWithTimeInterval:pollInterval target:self selector:@selector(pollTimerFired:) userInfo:nil repeats:YES] retain];
	[[NSRunLoop mainRunLoop] addTimer:pollTimer forMode:NSRunLoopCommonModes];
	return YES;
}

-(void) stop
{
	lifetime++;
	stopped = YES;
	started = ready = NO;
	maintainingOwnLog = NO;
	[self finishOwnLogWaiters:nil identity:nil];
	[pollTimer invalidate];
	[pollTimer release];
	pollTimer = nil;
}

-(void) pollTimerFired:(NSTimer *)timer
{
	[self poll];
	if ( localWriteFailed || stopped )
		return;
	if ( needsInitialExport && pollComplete && [historyDB setMetaValue:@"pending" forKey:[self initialExportKey]] && [self exportHistory] ) {
		if ( [historyDB setMetaValue:@"complete" forKey:[self initialExportKey]] )
			needsInitialExport = NO;
		else
			[self failLocalWrite];
	}
	if ( !pollComplete ) {
		[self setLastError:@"waiting for other machines' sync history"];
		return;
	}
	[self maintainOwnLog];
}

-(NSUInteger) otherMachineCount
{
	return [otherMachines count];
}

#pragma mark Writing this machine's events

-(int64_t) nextLocalAtAfter:(int64_t)seen
{
	lastLocalAt = MAX(MAX(NowMilliseconds(), seen + 1), lastLocalAt + 1);
	return lastLocalAt;
}

-(NSData *) lineForEvent:(NSDictionary *)event
{
	if ( !event || ![NSJSONSerialization isValidJSONObject:event] )
		return nil;
	NSError *error = nil;
	NSMutableData *line = [[[NSJSONSerialization dataWithJSONObject:event options:0 error:&error] mutableCopy] autorelease];
	if ( !line ) {
		NSLog(@"Flycut sync: cannot encode event: %@", error);
		return nil;
	}
	[line appendBytes:"\n" length:1];
	return line;
}

-(void) failLocalWrite
{
	localWriteFailed = YES;
	ready = NO;
	BOOL recorded = [historyDB setMetaValue:@"pending" forKey:[self localWriteKey]] || [self persistLocalWriteFallback];
	localWriteBlockNeedsRecording = !recorded;
	[self setLastError:recorded ? @"sync history has an unfinished local write; uploads are paused"
		: @"uploads are paused, but the unfinished local write could not be recorded for restart"];
	[self finishOwnLogWaiters:nil identity:nil];
}

-(BOOL) mayRecordLocalEvent
{
	if ( stopped )
		return NO;
	if ( localWriteBlockNeedsRecording )
		[self failLocalWrite];
	return !localWriteFailed;
}

// An interrupted or short write can end on a newline. Keep the intent until every byte reaches disk.
-(BOOL) appendToOwnLog:(NSData *)lines
{
	if ( lines && [lines length] == 0 )
		return !stopped && !localWriteFailed;
	if ( !stopped )
		[self loadLocalWriteLatch];
	if ( ![self mayRecordLocalEvent] )
		return NO;
	if ( !lines ) {
		[self failLocalWrite];
		return NO;
	}
	logRevision++;
	if ( ![historyDB setMetaValue:@"pending" forKey:[self localWriteKey]] ) {
		[self failLocalWrite];
		return NO;
	}
	NSString *path = [self ownLogPath];
	int fd = open([path fileSystemRepresentation], O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0600);
	if ( fd < 0 ) {
		[self failLocalWrite];
		return NO;
	}
	struct stat st;
	char last;
	if ( fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)
		|| (st.st_size > 0 && (pread(fd, &last, 1, st.st_size - 1) != 1 || last != '\n')) ) {
		close(fd);
		[self failLocalWrite];
		return NO;
	}
#ifdef FLYCUT_ENGINE_TESTS
	ssize_t written = FlycutEngineTestAppend(fd, [lines bytes], [lines length]);
#else
	ssize_t written = write(fd, [lines bytes], [lines length]);
#endif
	BOOL complete = written == (ssize_t)[lines length] && fsync(fd) == 0;
	complete = close(fd) == 0 && complete;
	if ( !complete || ![historyDB setMetaValue:@"complete" forKey:[self localWriteKey]] ) {
		[self failLocalWrite];
		return NO;
	}
	if ( validatedIdentity )
		[appendedSinceValidation appendData:lines];
	return YES;
}

-(NSDictionary *) putEventForClipping:(FlycutClipping *)clipping inList:(FlycutHistoryList)list at:(int64_t)at
{
	NSMutableDictionary *event = [NSMutableDictionary dictionaryWithDictionary:@{
		@"v": @1, @"op": @"put", @"list": @(list), @"id": [clipping clipId], @"at": @(at), @"m": machineId,
		@"rank": @([clipping rank]), @"contents": [clipping contents] ?: @"", @"ts": @([clipping timestamp])}];
	if ( [clipping contentsDescribeItems] )
		[event setObject:@YES forKey:@"described"];
	else
		[event setObject:[classifier contentIdOfText:[clipping contents]] forKey:@"cid"];
	if ( [clipping hasRecognizedText] )
		[event setObject:@YES forKey:@"recognizedText"];
	if ( [clipping itemsLabel] )
		[event setObject:[clipping itemsLabel] forKey:@"itemsLabel"];
	if ( [clipping relayed] )
		[event setObject:@YES forKey:@"relayed"];
	NSArray *items = [self eventItemsForClipping:clipping sealed:[self eventNeedsSealing:event]];
	if ( [items count] )
		[event setObject:items forKey:@"items"];
	if ( [self eventNeedsSealing:event] && ![self sealContentsOfEvent:event] ) {
		[self setLastError:@"cannot seal a credential for sync"];
		return nil;
	}
	if ( [clipping type] )
		[event setObject:[clipping type] forKey:@"type"];
	if ( [clipping appLocalizedName] )
		[event setObject:[clipping appLocalizedName] forKey:@"app"];
	if ( [clipping appBundleURL] )
		[event setObject:[clipping appBundleURL] forKey:@"appPath"];
	return event;
}

-(BOOL) eventNeedsSealing:(NSDictionary *)event
{
	NSString *contents = [event objectForKey:@"contents"];
	if ( !crypto || [[event objectForKey:@"described"] boolValue] || ![contents isKindOfClass:[NSString class]] )
		return NO;
	if ( [classifier isCredentialText:contents] )
		return YES;
	// Lines from before 1.9.8.11 hold recognized text under a heading, but the user classifies the text alone.
	NSString *text = [[event objectForKey:@"recognizedText"] isEqual:@YES] ? FlycutTextAfterRecognitionHeading(contents) : nil;
	return [text length] && [classifier isCredentialText:text];
}

// Puts the items' data in this machine's blob directory, sealed or as hard links to the blob store.
// Data no longer in the blob store is left out.
-(NSArray *) eventItemsForClipping:(FlycutClipping *)clipping sealed:(BOOL)sealed
{
	if ( !blobStore || [[clipping items] count] == 0 )
		return nil;
	FlycutBlobStore *ownBlobs = [self blobsOfMachine:machineId];
	NSMutableArray *eventItems = [NSMutableArray arrayWithCapacity:[[clipping items] count]];
	for ( NSArray *item in [clipping items] ) {
		NSMutableArray *eventItem = [NSMutableArray arrayWithCapacity:[item count]];
		for ( NSDictionary *representation in item ) {
			NSString *address = [representation objectForKey:@"b"];
			NSMutableDictionary *eventRepresentation = [NSMutableDictionary dictionaryWithDictionary:representation];
			if ( sealed ) {
				NSData *data = [blobStore dataAtAddress:address];
				NSString *sealedAddress = data ? [ownBlobs storeData:[crypto sealData:data]] : nil;
				if ( !sealedAddress )
					continue;
				[eventRepresentation setObject:sealedAddress forKey:@"b"];
				[eventRepresentation setObject:@YES forKey:@"s"];
			} else if ( ![blobStore exportAddress:address toPath:[ownBlobs pathForAddress:address]] )
				continue;
			[eventItem addObject:eventRepresentation];
		}
		if ( [eventItem count] )
			[eventItems addObject:eventItem];
	}
	return eventItems;
}

// Replaces a credential's "contents" with its sealed form "enc", and its items' data with sealed data,
// read from this machine's blob directory. Returns whether it did.
-(BOOL) sealContentsOfEvent:(NSMutableDictionary *)event
{
	if ( ![self eventNeedsSealing:event] )
		return NO;
	NSString *sealed = [crypto seal:[event objectForKey:@"contents"]];
	if ( !sealed )
		return NO;
	[event setObject:sealed forKey:@"enc"];
	if ( ![event objectForKey:@"cid"] )
		[event setObject:[classifier contentIdOfText:[event objectForKey:@"contents"]] forKey:@"cid"];
	[event removeObjectForKey:@"contents"];

	FlycutBlobStore *ownBlobs = [self blobsOfMachine:machineId];
	NSMutableArray *sealedItems = [NSMutableArray array];
	for ( NSArray *item in [event objectForKey:@"items"] ) {
		NSMutableArray *sealedItem = [NSMutableArray array];
		for ( NSDictionary *representation in item ) {
			if ( [[representation objectForKey:@"s"] boolValue] ) {
				[sealedItem addObject:representation];
				continue;
			}
			NSData *data = [ownBlobs dataAtAddress:[representation objectForKey:@"b"]];
			NSString *sealedAddress = data ? [self storeRewrittenBlob:[crypto sealData:data] in:ownBlobs] : nil;
			if ( !sealedAddress )
				continue;
			NSMutableDictionary *sealedRepresentation = [[representation mutableCopy] autorelease];
			[sealedRepresentation setObject:sealedAddress forKey:@"b"];
			[sealedRepresentation setObject:@YES forKey:@"s"];
			[sealedItem addObject:sealedRepresentation];
		}
		if ( [sealedItem count] )
			[sealedItems addObject:sealedItem];
	}
	if ( [event objectForKey:@"items"] )
		[event setObject:sealedItems forKey:@"items"];
	return YES;
}

-(BOOL) sharesClipping:(FlycutClipping *)clipping inList:(FlycutHistoryList)list
{
	return [[historyDB syncStateForClipId:[clipping clipId] inList:list].machine isEqualToString:machineId];
}

-(NSDictionary *) localPutOfClipping:(FlycutClipping *)clipping inList:(FlycutHistoryList)list
{
	FlycutSyncState state = [historyDB syncStateForClipId:[clipping clipId] inList:list];
	int64_t at = [self nextLocalAtAfter:MAX(state.at, [self clearMarkerForList:list].at)];
	return [self putEventForClipping:clipping inList:list at:at];
}

-(void) recordExportedPut:(NSDictionary *)event
{
	[historyDB setSyncState:(FlycutSyncState){ [[event objectForKey:@"at"] longLongValue], machineId, NO }
				 forClipId:[event objectForKey:@"id"] inList:[[event objectForKey:@"list"] intValue]];
}

-(BOOL) exportHistory
{
	NSMutableData *lines = [NSMutableData data];
	NSMutableArray *events = [NSMutableArray array];
	for ( FlycutStore *store in @[clippingStore, favoritesStore] )
		for ( FlycutClipping *clipping in [[store allClippings] reverseObjectEnumerator] ) {
			NSDictionary *event = [self localPutOfClipping:clipping inList:[store persistenceListId]];
			NSData *line = [self lineForEvent:event];
			if ( !line ) {
				[self setLastError:@"cannot encode initial sync history; export will retry"];
				return NO;
			}
			[events addObject:event];
			[lines appendData:line];
		}
	if ( ![self appendToOwnLog:lines] )
		return NO;
	// An empty history still creates the file, so the folder shows this machine takes part.
	if ( [lines length] == 0 )
	{
		int fd = open([[self ownLogPath] fileSystemRepresentation], O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0600);
		return fd >= 0 && close(fd) == 0;
	}
	[historyDB beginTransaction];
	for ( NSDictionary *event in events )
		[self recordExportedPut:event];
	[historyDB commitTransaction];
	return YES;
}

#pragma mark FlycutStorePersistence

- (void)store:(FlycutStore *)store didSaveClipping:(FlycutClipping *)clipping
{
	[historyDB store:store didSaveClipping:clipping];
	if ( !applyingRemoteChanges && [self mayRecordLocalEvent] && !needsInitialExport ) {
		NSDictionary *event = [self localPutOfClipping:clipping inList:[store persistenceListId]];
		if ( [self appendToOwnLog:[self lineForEvent:event]] )
			[self recordExportedPut:event];
	}
}

- (void)store:(FlycutStore *)store didRemoveClippings:(NSArray *)clippings
{
	[historyDB store:store didRemoveClippings:clippings];
	if ( applyingRemoteChanges || [clippings count] == 0 || ![self mayRecordLocalEvent] )
		return;

	FlycutHistoryList list = [store persistenceListId];
	NSMutableData *lines = [NSMutableData data];
	for ( FlycutClipping *clipping in clippings ) {
		FlycutSyncState state = [historyDB syncStateForClipId:[clipping clipId] inList:list];
		int64_t at = [self nextLocalAtAfter:state.at];
		FlycutSyncState newState = { at, machineId, YES };
		[historyDB setSyncState:newState forClipId:[clipping clipId] inList:list];
		NSData *line = [self lineForEvent:@{@"v": @1, @"op": @"del", @"list": @(list), @"id": [clipping clipId], @"at": @(at), @"m": machineId}];
		if ( !line )
			lines = nil;
		else
			[lines appendData:line];
	}
	[self appendToOwnLog:lines];
}

- (void)store:(FlycutStore *)store didDropClippings:(NSArray *)clippings
{
	[historyDB store:store didDropClippings:clippings];
}

// Kept even while another machine's changes apply: that is when most copies are hidden.
- (void)store:(FlycutStore *)store didHideClipping:(FlycutClipping *)copy relayedFrom:(FlycutClipping *)kept
{
	if ( [copy clipId] && [kept clipId] )
		[historyDB setRelayedCopy:copy contentId:[classifier contentIdOfClipping:copy] of:kept inList:[store persistenceListId]];
}

- (void)store:(FlycutStore *)store didPurgeClippings:(NSArray *)clippings
{
	[historyDB store:store didPurgeClippings:clippings];
	if ( stopped || applyingRemoteChanges )
		return;
	FlycutHistoryList list = [store persistenceListId];
	NSMutableData *lines = [NSMutableData data];
	NSMutableArray *texts = [NSMutableArray array];
	for ( FlycutClipping *clipping in clippings ) {
		NSData *line = [self purgeLinesForClipId:[clipping clipId] inList:list];
		if ( !line )
			lines = nil;
		else
			[lines appendData:line];
		if ( ![clipping contentsDescribeItems] && [clipping contents] )
			[texts addObject:[clipping contents]];
	}
	[self appendToOwnLog:lines];
	[self maintainOwnLog];
	if ( [texts count] && didPurgeClippings )
		didPurgeClippings(texts);
}

// A purge voids every put and del of the clipping as old as it, from any machine, so it is made later than
// anything seen of it.
-(NSData *) purgeLineForClipId:(NSString *)clipId inList:(FlycutHistoryList)list
{
	FlycutSyncState state = [historyDB syncStateForClipId:clipId inList:list];
	int64_t at = [self nextLocalAtAfter:MAX(state.at, [[purges objectForKey:PurgeKey(list, clipId)] longLongValue])];
	[historyDB setSyncState:(FlycutSyncState){ at, machineId, YES } forClipId:clipId inList:list];
	[self notePurgeOfClipId:clipId inList:list at:at];
	return [self lineForEvent:@{@"v": @1, @"op": @"purge", @"list": @(list), @"id": clipId, @"at": @(at), @"m": machineId}];
}

// Purges the relayed copies hidden for the clipping with it: no list shows them, so nothing else could.
-(NSData *) purgeLinesForClipId:(NSString *)clipId inList:(FlycutHistoryList)list
{
	NSMutableArray *ids = [NSMutableArray arrayWithObject:clipId];
	[ids addObjectsFromArray:[[historyDB relayedCopiesOfClipId:clipId inList:list] valueForKey:@"id"]];
	NSMutableData *lines = [NSMutableData data];
	for ( NSString *purged in ids ) {
		NSData *line = [self purgeLineForClipId:purged inList:list];
		if ( !line )
			return nil;
		[lines appendData:line];
		[historyDB forgetRelayedCopy:purged inList:list];
	}
	return lines;
}

-(void) notePurgeOfClipId:(NSString *)clipId inList:(FlycutHistoryList)list at:(int64_t)at
{
	NSString *key = PurgeKey(list, clipId);
	if ( at <= [[purges objectForKey:key] longLongValue] )
		return;
	[purges setObject:@(at) forKey:key];
	[historyDB setPurgeAt:at forClipId:clipId inList:list];
	ownLogNeedsRewrite = YES;
}

-(void) purgeEntries:(NSArray *)entries
{
	if ( stopped )
		return;
	NSMutableSet *ids[2] = { [NSMutableSet set], [NSMutableSet set] };
	NSMutableData *lines = [NSMutableData data];
	[historyDB beginTransaction];
	for ( NSDictionary *entry in entries ) {
		int list = [[entry objectForKey:@"list"] intValue];
		NSString *clipId = [entry objectForKey:@"id"];
		if ( (list != FlycutHistoryListClippings && list != FlycutHistoryListFavorites) || ![clipId isKindOfClass:[NSString class]] || [clipId length] == 0 )
			continue;
		if ( [[self storeForList:list] indexOfClippingWithId:clipId] >= 0 )
			[ids[list] addObject:clipId];
		else {
			NSData *line = [self purgeLinesForClipId:clipId inList:list];
			if ( !line )
				lines = nil;
			else
				[lines appendData:line];
		}
	}
	[historyDB commitTransaction];
	[self appendToOwnLog:lines];
	for ( FlycutHistoryList list = FlycutHistoryListClippings; list <= FlycutHistoryListFavorites; list++ )
		if ( [ids[list] count] )
			[[self storeForList:list] purgeClippingsWithIds:ids[list]];
	if ( ownLogNeedsRewrite )
		[self maintainOwnLog];
}

// The content ids, and those of the relayed copies hidden for clippings with one of them: a copy's text can differ
// by a byte order mark, or by how another machine read its image.
-(NSOrderedSet *) contentIdsWithRelayedCopies:(NSArray *)cids
{
	NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithArray:cids];
	if ( ![historyDB hasRelayedCopies] )
		return all;
	NSSet *asked = [NSSet setWithArray:cids];
	for ( FlycutStore *store in @[clippingStore, favoritesStore] )
		for ( FlycutClipping *clipping in [store allClippings] ) {
			NSString *cid = [classifier contentIdOfClipping:clipping];
			if ( cid && [asked containsObject:cid] )
				for ( NSDictionary *copy in [historyDB relayedCopiesOfClipId:[clipping clipId] inList:[store persistenceListId]] )
					if ( [copy objectForKey:@"cid"] )
						[all addObject:[copy objectForKey:@"cid"]];
		}
	return all;
}

-(void) classifyContentIds:(NSArray *)cids as:(NSString *)cls
{
	if ( stopped )
		return;
	NSMutableData *lines = [NSMutableData data];
	for ( NSString *cid in [self contentIdsWithRelayedCopies:cids] ) {
		int64_t at = [self nextLocalAtAfter:0];
		if ( ![classifier applyClass:cls toContentId:cid at:at machine:machineId] )
			continue;
		NSData *line = [self lineForEvent:@{@"v": @1, @"op": @"class", @"cid": cid, @"cls": cls, @"at": @(at), @"m": machineId}];
		if ( !line )
			lines = nil;
		else
			[lines appendData:line];
		ownLogNeedsRewrite = YES;
	}
	[self appendToOwnLog:lines];
	if ( ownLogNeedsRewrite )
		[self maintainOwnLog];
}

- (void)storeDidClear:(FlycutStore *)store
{
	[historyDB storeDidClear:store];
	if ( applyingRemoteChanges || ![self mayRecordLocalEvent] )
		return;

	// The clear covers everything this machine has seen in the list, whatever the other machines' clocks say.
	FlycutHistoryList list = [store persistenceListId];
	int64_t at = [self nextLocalAtAfter:MAX([self clearMarkerForList:list].at, [historyDB latestSyncChangeInList:list])];
	[self setClearMarker:(FlycutSyncState){ at, machineId, YES } forList:list];
	[self appendToOwnLog:[self lineForEvent:@{@"v": @1, @"op": @"clear", @"list": @(list), @"at": @(at), @"m": machineId}]];
}

#pragma mark Clear markers

-(FlycutSyncState) clearMarkerForList:(FlycutHistoryList)list
{
	FlycutSyncState marker = { 0, nil, YES };
	NSArray *parts = [[historyDB metaValueForKey:[NSString stringWithFormat:@"sync-clear:%d", list]] componentsSeparatedByString:@" "];
	if ( [parts count] == 2 ) {
		marker.at = [[parts objectAtIndex:0] longLongValue];
		marker.machine = [parts objectAtIndex:1];
	}
	return marker;
}

-(void) setClearMarker:(FlycutSyncState)marker forList:(FlycutHistoryList)list
{
	[historyDB setMetaValue:[NSString stringWithFormat:@"%lld %@", marker.at, marker.machine]
					 forKey:[NSString stringWithFormat:@"sync-clear:%d", list]];
}

#pragma mark Reading other machines' events

-(NSString *) readPositionKeyForFile:(NSString *)name
{
	return [NSString stringWithFormat:@"sync-read:%@/%@", folder, name];
}

-(NSArray *) otherLogNamesWithPlaceholders:(BOOL *)unresolved
{
	NSMutableArray *names = [NSMutableArray array];
	NSString *ownName = [[self ownLogPath] lastPathComponent];
	NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:folder error:nil];
	if ( !entries )
		return nil;
	for ( NSString *name in entries ) {
		// iCloud Drive leaves ".<name>.icloud" in place of a file it hasn't downloaded; ask for it.
		if ( [name hasPrefix:@"."] && [name hasSuffix:@".jsonl.icloud"] ) {
			NSString *realName = [[name substringFromIndex:1] stringByDeletingPathExtension];
			if ( ![entries containsObject:realName] ) {
				*unresolved = YES;
				[[NSFileManager defaultManager] startDownloadingUbiquitousItemAtURL:[NSURL fileURLWithPath:[folder stringByAppendingPathComponent:realName]] error:nil];
			}
			continue;
		}
		if ( [name hasPrefix:@"."] || ![[name pathExtension] isEqualToString:kLogExtension] || [name isEqualToString:ownName] )
			continue;
		[names addObject:name];
	}
	[names sortUsingSelector:@selector(compare:)];
	return names;
}

// Reads the complete lines appended since the last read, each as {"event", "position"}: the read position
// just past its line. A file that no longer has the bytes the last read ended with was rewritten (compacted,
// or replaced by the sync tool), so it is read from the start; applying an event twice changes nothing.
-(NSArray *) newEventsInFile:(NSString *)name complete:(BOOL *)complete
{
	NSString *path = [folder stringByAppendingPathComponent:name];
	NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
	if ( !file )
		return nil;

	unsigned long long offset = 0;
	NSArray *saved = [[historyDB metaValueForKey:[self readPositionKeyForFile:name]] componentsSeparatedByString:@" "];
	if ( [saved count] == 2 ) {
		unsigned long long savedOffset = strtoull([[saved objectAtIndex:0] UTF8String], NULL, 10);
		NSString *savedTail = [saved objectAtIndex:1];
		unsigned long long tailLength = MIN((unsigned long long)kTailLength, savedOffset);
		[file seekToFileOffset:savedOffset - tailLength];
		NSData *tail = [file readDataOfLength:(NSUInteger)tailLength];
		if ( [tail length] == tailLength && [HexString(tail) isEqualToString:savedTail] )
			offset = savedOffset;
	}

	[file seekToFileOffset:offset];
	NSData *data = [file readDataToEndOfFile];
	[file closeFile];

	const char *bytes = [data bytes];
	NSUInteger end = [data length];
	while ( end > 0 && bytes[end - 1] != '\n' )
		end--;
	*complete = end == [data length];
	if ( end == 0 )
		return @[];

	NSMutableArray *events = [NSMutableArray array];
	NSUInteger lineStart = 0;
	for ( NSUInteger i = 0; i < end; i++ ) {
		if ( bytes[i] != '\n' )
			continue;
		id event = nil;
		if ( i > lineStart ) {
			NSData *line = [NSData dataWithBytesNoCopy:(void *)(bytes + lineStart) length:i - lineStart freeWhenDone:NO];
			event = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
			if ( !([event isKindOfClass:[NSDictionary class]] && [[event objectForKey:@"v"] intValue] == 1) ) {
				NSLog(@"Flycut sync: skipping an unreadable line in %@ at byte %llu", name, offset + lineStart);
				event = nil;
			}
		}
		NSUInteger lineEnd = i + 1;
		lineStart = lineEnd;
		// The last line always gets a position, so the read moves past trailing unreadable lines too.
		if ( !event && lineEnd < end )
			continue;
		NSUInteger tailLength = MIN((NSUInteger)kTailLength, (NSUInteger)(offset + lineEnd));
		NSData *tail = lineEnd >= tailLength ? [data subdataWithRange:NSMakeRange(lineEnd - tailLength, tailLength)] : nil;
		if ( !tail ) {
			// The tail reaches back before this read's start; take it from the file.
			NSFileHandle *again = [NSFileHandle fileHandleForReadingAtPath:path];
			[again seekToFileOffset:offset + lineEnd - tailLength];
			tail = [again readDataOfLength:tailLength];
			[again closeFile];
		}
		[events addObject:@{@"event": event ?: [NSNull null],
							@"position": [NSString stringWithFormat:@"%llu %@", offset + lineEnd, HexString(tail)]}];
	}
	return events;
}

-(void) poll
{
	if ( stopped )
		return;
	BOOL changed = NO;
	BOOL unresolved = NO;
	NSArray *names = [self otherLogNamesWithPlaceholders:&unresolved];
	pollComplete = names != nil && !unresolved;
	for ( NSString *name in names ) {
		[otherMachines addObject:[name stringByDeletingPathExtension]];
		BOOL complete = NO;
		NSArray *events = [self newEventsInFile:name complete:&complete];
		if ( !complete )
			pollComplete = NO;
		if ( [events count] == 0 )
			continue;

		NSString *nextPosition = nil;
		[historyDB beginTransaction];
		applyingRemoteChanges = YES;
		for ( NSDictionary *entry in events ) {
			NSDictionary *event = [entry objectForKey:@"event"];
			FlycutEventOutcome outcome = event == (id)[NSNull null] ? FlycutEventIgnored : [self applyEvent:event];
			if ( outcome == FlycutEventWaiting ) {
				pollComplete = NO;
				break;
			}
			changed |= outcome == FlycutEventApplied;
			nextPosition = [entry objectForKey:@"position"];
		}
		[self applyPendingChanges];
		applyingRemoteChanges = NO;
		if ( nextPosition )
			[historyDB setMetaValue:nextPosition forKey:[self readPositionKeyForFile:name]];
		[historyDB commitTransaction];
	}
	if ( !pollComplete )
		incompletePollRevision++;
	if ( changed && didApplyRemoteChanges )
		didApplyRemoteChanges();
	if ( [purgedTexts count] && didPurgeClippings ) {
		NSArray *texts = [[purgedTexts copy] autorelease];
		[purgedTexts removeAllObjects];
		didPurgeClippings(texts);
	}
}

-(FlycutEventOutcome) applyEvent:(NSDictionary *)event
{
	NSString *op = [event objectForKey:@"op"];
	int64_t at = [[event objectForKey:@"at"] longLongValue];
	NSString *machine = [event objectForKey:@"m"];
	if ( ![machine isKindOfClass:[NSString class]] || [machine isEqualToString:machineId] || [machine containsString:@"/"] || [machine hasPrefix:@"."] )
		return FlycutEventIgnored;

	// A class names a text, in no list in particular.
	if ( [op isEqualToString:@"class"] ) {
		NSString *cid = [self stringIn:event forKey:@"cid"], *cls = [self stringIn:event forKey:@"cls"];
		if ( ![classifier applyClass:cls toContentId:cid at:at machine:machine] )
			return FlycutEventIgnored;
		ownLogNeedsRewrite = YES;
		return FlycutEventApplied;
	}

	int listNumber = [[event objectForKey:@"list"] intValue];
	if ( listNumber != FlycutHistoryListClippings && listNumber != FlycutHistoryListFavorites )
		return FlycutEventIgnored;
	FlycutHistoryList list = (FlycutHistoryList)listNumber;

	if ( [op isEqualToString:@"clear"] ) {
		[self applyPendingChanges];
		return [self applyClearOfList:list at:at by:machine] ? FlycutEventApplied : FlycutEventIgnored;
	}

	NSString *clipId = [event objectForKey:@"id"];
	if ( ![clipId isKindOfClass:[NSString class]] || [clipId length] == 0 )
		return FlycutEventIgnored;
	if ( [op isEqualToString:@"purge"] )
		return [self applyPurgeOfClipId:clipId inList:list at:at by:machine];
	// Voided by a purge, whoever wrote it.
	if ( at <= [[purges objectForKey:PurgeKey(list, clipId)] longLongValue] )
		return FlycutEventIgnored;
	FlycutSyncState cleared = [self clearMarkerForList:list];
	if ( !ChangeIsNewer(at, machine, cleared.at, cleared.machine) )
		return FlycutEventIgnored;
	FlycutSyncState state = [historyDB syncStateForClipId:clipId inList:list];
	if ( state.at != 0 && !ChangeIsNewer(at, machine, state.at, state.machine) )
		return FlycutEventIgnored;

	if ( [op isEqualToString:@"put"] ) {
		NSString *contents = [event objectForKey:@"contents"];
		BOOL sealed = nil == contents && nil != [event objectForKey:@"enc"];
		if ( sealed )
			contents = [crypto open:[event objectForKey:@"enc"]];
		if ( ![contents isKindOfClass:[NSString class]] || [contents length] == 0 )
			return FlycutEventIgnored;
		if ( sealed && ![[event objectForKey:@"described"] boolValue] )
		{
			NSUInteger generation = [classifier generation];
			[classifier noteSealedText:contents];
			ownLogNeedsRewrite |= generation != [classifier generation];
		}
		BOOL missingData = NO;
		NSArray *items = [self clippingItemsOfEvent:event fromMachine:machine missingData:&missingData];
		if ( missingData && NowMilliseconds() - at < kMissingBlobWaitMilliseconds )
			return FlycutEventWaiting;
		[historyDB setSyncState:(FlycutSyncState){ at, machine, NO } forClipId:clipId inList:list];
		FlycutClipping *clipping = [[FlycutClipping alloc] initWithContents:contents
																   withType:[self stringIn:event forKey:@"type"]
														  withDisplayLength:[[self storeForList:list] displayLen]
													   withAppLocalizedName:[self stringIn:event forKey:@"app"]
														   withAppBundleURL:[self stringIn:event forKey:@"appPath"]
															  withTimestamp:[[event objectForKey:@"ts"] integerValue]];
		[clipping setClipId:clipId];
		[clipping setRank:[[event objectForKey:@"rank"] doubleValue]];
		[clipping setItems:items];
		[clipping setContentsDescribeItems:[[event objectForKey:@"described"] boolValue]];
		[clipping setHasRecognizedText:[[event objectForKey:@"recognizedText"] isEqual:@YES]];
		[clipping setRelayed:[[event objectForKey:@"relayed"] isEqual:@YES]];
		[clipping setItemsLabel:[self stringIn:event forKey:@"itemsLabel"]];
		[clipping removeRecognizedTextHeading];
		[clipping resetDisplayString];
		[pendingChanges[list] setObject:clipping forKey:clipId];
		[clipping release];
		return FlycutEventApplied;
	}
	if ( [op isEqualToString:@"del"] ) {
		[historyDB setSyncState:(FlycutSyncState){ at, machine, YES } forClipId:clipId inList:list];
		[pendingChanges[list] setObject:[NSNull null] forKey:clipId];
		return FlycutEventApplied;
	}
	return FlycutEventIgnored;
}

// The clipping goes, here and in this machine's file, unless a change newer than the purge brought it back.
-(FlycutEventOutcome) applyPurgeOfClipId:(NSString *)clipId inList:(FlycutHistoryList)list at:(int64_t)at by:(NSString *)machine
{
	if ( at <= [[purges objectForKey:PurgeKey(list, clipId)] longLongValue] )
		return FlycutEventIgnored;
	[self notePurgeOfClipId:clipId inList:list at:at];
	FlycutSyncState state = [historyDB syncStateForClipId:clipId inList:list];
	if ( state.at > at )
		return FlycutEventApplied;
	[historyDB setSyncState:(FlycutSyncState){ at, machine, YES } forClipId:clipId inList:list];
	FlycutStore *store = [self storeForList:list];
	int index = [store indexOfClippingWithId:clipId];
	FlycutClipping *clipping = index >= 0 ? [store clippingAtPosition:index] : nil;
	if ( clipping && ![clipping contentsDescribeItems] && [clipping contents] )
		[purgedTexts addObject:[clipping contents]];
	[pendingChanges[list] setObject:[NSNull null] forKey:clipId];
	return FlycutEventApplied;
}

// Copies the items' data from the machine's blob directory into the blob store, opening sealed data.
// Data that isn't there sets missingData and is left out, as is data that doesn't open or match its address.
-(NSArray *) clippingItemsOfEvent:(NSDictionary *)event fromMachine:(NSString *)machine missingData:(BOOL *)missingData
{
	NSArray *eventItems = [event objectForKey:@"items"];
	if ( !blobStore || ![eventItems isKindOfClass:[NSArray class]] || [eventItems count] == 0 )
		return nil;
	FlycutBlobStore *machineBlobs = [self blobsOfMachine:machine];
	NSMutableArray *items = [NSMutableArray arrayWithCapacity:[eventItems count]];
	for ( NSArray *eventItem in eventItems ) {
		if ( ![eventItem isKindOfClass:[NSArray class]] )
			continue;
		NSMutableArray *item = [NSMutableArray arrayWithCapacity:[eventItem count]];
		for ( NSDictionary *representation in eventItem ) {
			NSString *type = [representation isKindOfClass:[NSDictionary class]] ? [representation objectForKey:@"t"] : nil;
			NSString *address = [representation isKindOfClass:[NSDictionary class]] ? [representation objectForKey:@"b"] : nil;
			if ( ![type isKindOfClass:[NSString class]] || ![FlycutBlobStore isAddress:address] )
				continue;
			NSData *data = [machineBlobs dataAtAddress:address];
			if ( !data ) {
				*missingData = YES;
				NSString *placeholder = [[machineBlobs directory] stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.icloud", address]];
				if ( [[NSFileManager defaultManager] fileExistsAtPath:placeholder] )
					[[NSFileManager defaultManager] startDownloadingUbiquitousItemAtURL:[NSURL fileURLWithPath:[machineBlobs pathForAddress:address]] error:nil];
				continue;
			}
			if ( ![[FlycutBlobStore addressOfData:data] isEqualToString:address] )
				continue;
			if ( [[representation objectForKey:@"s"] boolValue] )
				data = [crypto openData:data];
			NSString *localAddress = data ? [blobStore storeData:data] : nil;
			if ( localAddress )
				[item addObject:@{@"t": type, @"b": localAddress, @"n": @([data length])}];
		}
		if ( [item count] )
			[items addObject:item];
	}
	return [items count] ? items : nil;
}

// Stores take changes in batches: placing one clipping at a time costs a pass over the whole list each.
-(void) applyPendingChanges
{
	for ( FlycutHistoryList list = FlycutHistoryListClippings; list <= FlycutHistoryListFavorites; list++ ) {
		NSMutableSet *removed = [NSMutableSet set];
		NSMutableArray *placed = [NSMutableArray array];
		[pendingChanges[list] enumerateKeysAndObjectsUsingBlock:^(NSString *clipId, id change, BOOL *stop) {
			if ( change == [NSNull null] )
				[removed addObject:clipId];
			else
				[placed addObject:change];
		}];
		[pendingChanges[list] removeAllObjects];
		if ( [removed count] )
			[[self storeForList:list] removeClippingsWithIds:removed];
		[[self storeForList:list] placeClippings:placed];
	}
}

-(NSString *) stringIn:(NSDictionary *)event forKey:(NSString *)key
{
	id value = [event objectForKey:key];
	return [value isKindOfClass:[NSString class]] ? value : nil;
}

// Removes every clipping last changed before the clear; later changes, from any machine, survive it.
-(BOOL) applyClearOfList:(FlycutHistoryList)list at:(int64_t)at by:(NSString *)machine
{
	FlycutSyncState cleared = [self clearMarkerForList:list];
	if ( !ChangeIsNewer(at, machine, cleared.at, cleared.machine) )
		return NO;
	[self setClearMarker:(FlycutSyncState){ at, machine, YES } forList:list];

	NSMutableSet *removed = [NSMutableSet set];
	for ( FlycutClipping *clipping in [[self storeForList:list] allClippings] ) {
		FlycutSyncState state = [historyDB syncStateForClipId:[clipping clipId] inList:list];
		if ( state.at == 0 || ChangeIsNewer(at, machine, state.at, state.machine) )
			[removed addObject:[clipping clipId]];
	}
	[[self storeForList:list] removeClippingsWithIds:removed];
	return [removed count] > 0;
}

#pragma mark Sealing

-(NSDictionary *) ownLogPolicy
{
	return @{@"version": @2, @"build": [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"fixture",
			 @"classifier": [classifier rewritePolicy], @"purges": [[purges copy] autorelease],
			 @"compact": @(compactionThreshold), @"sealing": sealingRevision ?: (crypto ? @"unknown" : @"folder")};
}

-(void) prepareOwnLogForUpload:(FlycutOwnLogCompletion)completion
{
	if ( !started || localWriteFailed || needsInitialExport ) {
		completion(nil, nil, nil);
		return;
	}
	[self poll];
	if ( !started || localWriteFailed || !pollComplete ) {
		completion(nil, nil, nil);
		return;
	}
	[uploadWaiters addObject:[[completion copy] autorelease]];
	[self maintainOwnLog];
}

-(void) finishOwnLogWaiters:(NSData *)log identity:(NSArray *)identity
{
	NSArray *waiters = [[uploadWaiters copy] autorelease];
	[uploadWaiters removeAllObjects];
	NSUInteger epoch = lifetime, revision = logRevision, classifierGeneration = [classifier generation];
	NSUInteger incomplete = incompletePollRevision;
	BOOL (^isCurrent)(void) = identity ? [[^BOOL {
		return started && lifetime == epoch && logRevision == revision && pollComplete && incompletePollRevision == incomplete
			&& !ownLogNeedsRewrite && !localWriteFailed
			&& [classifier generation] == classifierGeneration && [LogIdentity([self ownLogPath]) isEqual:identity];
	} copy] autorelease] : nil;
	for ( FlycutOwnLogCompletion completion in waiters )
		completion(log, [identity firstObject], isCurrent);
}

-(void) maintainOwnLog
{
	if ( !started || !pollComplete || localWriteFailed || needsInitialExport || maintainingOwnLog )
		return;
	NSString *path = [self ownLogPath];
	NSArray *identity = LogIdentity(path);
	NSDictionary *policy = [self ownLogPolicy];
	BOOL known = !startupMaintenance && !ownLogNeedsRewrite && [identity isEqual:validatedIdentity] && [policy isEqual:validatedPolicy];
	BOOL verifyAppend = !startupMaintenance && !ownLogNeedsRewrite && [appendedSinceValidation length] && [policy isEqual:validatedPolicy];
	NSData *expectedTail = verifyAppend ? [[appendedSinceValidation copy] autorelease] : nil;
	NSString *prefixSignature = [[validatedSignature retain] autorelease];
	NSUInteger prefixLength = verifyAppend ? [[validatedIdentity objectAtIndex:2] unsignedIntegerValue] : 0;
	NSUInteger epoch = lifetime, revision = logRevision;
	NSUInteger incomplete = incompletePollRevision;
	NSString *key = [@"sync-own-log-checkpoint:" stringByAppendingString:path];
	BOOL cacheable = !crypto || [sealingRevision length] > 0;
	NSString *cleanupKey = [@"sync-own-log-cleanup:" stringByAppendingString:path];
	NSString *pendingCleanupRecord = nil;
	BOOL readCleanup = [historyDB readMetaValue:&pendingCleanupRecord forKey:cleanupKey];
	NSData *cleanupData = [pendingCleanupRecord dataUsingEncoding:NSUTF8StringEncoding];
	NSArray *pendingCleanup = cleanupData ? [NSJSONSerialization JSONObjectWithData:cleanupData options:0 error:nil] : nil;
	if ( !readCleanup || (pendingCleanupRecord && ![pendingCleanup isKindOfClass:[NSArray class]]) ) {
		[self failMaintenanceForLifetime:epoch reason:@"cannot read pending sync blob cleanup"];
		return;
	}
	if ( known && [pendingCleanup count] == 0 && [uploadWaiters count] == 0 )
		return;
	maintainingOwnLog = YES;
	NSString *checkpoint = cacheable ? [historyDB metaValueForKey:key] : nil;
	BOOL compact = startupMaintenance;
	NSTimeInterval startedAt = [[NSProcessInfo processInfo] systemUptime];
	FlycutFolderSync *snapshot = [[[FlycutFolderSync alloc] init] autorelease];
	snapshot->folder = [folder copy];
	snapshot->machineId = [machineId copy];
	snapshot->purges = [purges mutableCopy];
	snapshot->classifier = [[classifier detachedSnapshot] retain];
	snapshot->crypto = [crypto retain];
	snapshot->compactionThreshold = compactionThreshold;
	snapshot->stagedBlobs = [[NSMutableDictionary alloc] init];
	dispatch_async(OwnLogQueue(), ^{
		@autoreleasepool {
			NSData *original = identity ? ReadOwnLog(path, identity) : nil;
			BOOL complete = [original length] == 0 || ((const char *)[original bytes])[[original length] - 1] == '\n';
			NSString *inputSignature = original ? [FlycutBlobStore addressOfData:original] : nil;
			NSData *policyBytes = [NSJSONSerialization dataWithJSONObject:policy options:NSJSONWritingSortedKeys error:nil];
			NSString *fingerprint = original && policyBytes ? [NSString stringWithFormat:@"%@/%@/%@", identity,
				inputSignature, [FlycutBlobStore addressOfData:policyBytes]] : nil;
			BOOL hit = complete && [fingerprint isEqual:checkpoint];
			BOOL verifiedKnown = known && [prefixSignature isEqual:inputSignature];
			BOOL verifiedAppend = expectedTail && [original length] == prefixLength + [expectedTail length]
				&& [expectedTail isEqualToData:[original subdataWithRange:NSMakeRange(prefixLength, [expectedTail length])]]
				&& [prefixSignature isEqual:[FlycutBlobStore addressOfData:[original subdataWithRange:NSMakeRange(0, prefixLength)]]];
			BOOL dropped = NO;
			NSData *final = complete ? original : nil;
			if ( final && !verifiedKnown && !hit && !verifiedAppend ) {
				BOOL anotherPass;
				do {
					NSUInteger generation = [snapshot->classifier generation];
					BOOL passDropped = NO;
					final = [snapshot rewriteData:final dropped:&passDropped];
					dropped |= passDropped;
					anotherPass = final && generation != [snapshot->classifier generation];
				} while ( anotherPass );
				if ( final && compact )
					final = [snapshot compactedData:final];
			}
			NSSet *references = final && (compact || dropped || [pendingCleanup count] || [snapshot->stagedBlobs count])
				? [FlycutFolderSync blobAddressesInLog:final] : nil;
			NSMutableDictionary *agedOrphans = [NSMutableDictionary dictionary];
			if ( final && compact ) {
				NSString *directory = [FlycutFolderSync blobDirectoryForMachine:machineId inFolder:folder];
				NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-kUnreferencedBlobAge];
				for ( NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil] ) {
					if ( !([name hasSuffix:@".partial"] || [FlycutBlobStore isAddress:name]) || [references containsObject:name] )
						continue;
					NSString *candidate = [directory stringByAppendingPathComponent:name];
					NSArray *candidateIdentity = LogIdentity(candidate);
					if ( candidateIdentity && [[candidateIdentity objectAtIndex:3] doubleValue] < [cutoff timeIntervalSince1970] )
						[agedOrphans setObject:candidateIdentity forKey:candidate];
				}
			}
			NSString *stagingFolder = nil;
			if ( final && final != original ) {
				NSURL *staging = [[NSFileManager defaultManager] URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
									appropriateForURL:[NSURL fileURLWithPath:path] create:YES error:nil];
				stagingFolder = [staging path];
				if ( !stagingFolder || chmod([stagingFolder fileSystemRepresentation], 0700) != 0 )
					final = nil;
			}
			NSMutableDictionary *preparedBlobs = [NSMutableDictionary dictionary];
			for ( NSString *address in snapshot->stagedBlobs ) {
				if ( ![references containsObject:address] )
					continue;
				NSString *prepared = StagePrivateFile([snapshot->stagedBlobs objectForKey:address], stagingFolder);
				if ( !prepared ) {
					final = nil;
					break;
				}
				[preparedBlobs setObject:prepared forKey:address];
			}
			NSMutableSet *purgedAddresses = [NSMutableSet setWithArray:pendingCleanup ?: @[]];
			if ( dropped && final )
				[purgedAddresses unionSet:[FlycutFolderSync blobAddressesInLog:original]];
			if ( references )
				[purgedAddresses minusSet:references];
			NSData *cleanup = [NSJSONSerialization dataWithJSONObject:[purgedAddresses allObjects] options:0 error:nil];
			NSString *cleanupRecord = [[[NSString alloc] initWithData:cleanup encoding:NSUTF8StringEncoding] autorelease];
			NSString *replacement = final && final != original ? StagePrivateFile(final, stagingFolder) : nil;
			NSArray *expectedOutput = replacement ? LogIdentity(replacement) : identity;
			NSString *bytesSignature = final == original ? inputSignature : final ? [FlycutBlobStore addressOfData:final] : nil;
			NSMutableDictionary *finalPolicy = [[policy mutableCopy] autorelease];
			[finalPolicy setObject:[snapshot->classifier rewritePolicy] forKey:@"classifier"];
			NSData *serializedPolicy = [NSJSONSerialization dataWithJSONObject:finalPolicy options:NSJSONWritingSortedKeys error:nil];
			NSString *policySignature = serializedPolicy ? [FlycutBlobStore addressOfData:serializedPolicy] : nil;
			void (^commit)(void) = ^{
				if ( lifetime != epoch || !started )
					return;
				maintainingOwnLog = NO;
				if ( localWriteFailed || !pollComplete || incompletePollRevision != incomplete || logRevision != revision
					|| ![policy isEqual:[self ownLogPolicy]] || (identity && ![LogIdentity(path) isEqual:identity]) ) {
					[self finishOwnLogWaiters:nil identity:nil];
					return;
				}
				if ( final && (final == original || replacement) && expectedOutput && [purgedAddresses count]
					&& (!cleanupRecord || ![historyDB setMetaValue:cleanupRecord forKey:cleanupKey]) ) {
					[self failMaintenanceForLifetime:epoch reason:@"cannot record pending sync blob cleanup"];
					return;
				}
				NSArray *committedIdentity = final && (final == original || replacement) && expectedOutput
					? [self publishReplacement:replacement replacingIdentity:identity expectedOutput:expectedOutput
										   blobs:preparedBlobs purged:purgedAddresses] : nil;
				if ( !committedIdentity ) {
					ready = NO;
					[self setLastError:@"cannot prepare this machine's sync history"];
					[self finishOwnLogWaiters:nil identity:nil];
					return;
				}
				if ( ([pendingCleanup count] || [purgedAddresses count]) && ![historyDB setMetaValue:@"[]" forKey:cleanupKey] ) {
					[self failMaintenanceForLifetime:epoch reason:@"cannot finish pending sync blob cleanup"];
					return;
				}
				[classifier mergeRememberedRulesFrom:snapshot->classifier];
				[validatedIdentity release];
				validatedIdentity = [committedIdentity retain];
				[validatedPolicy release];
				validatedPolicy = [finalPolicy retain];
				[validatedSignature release];
				validatedSignature = [bytesSignature copy];
				[appendedSinceValidation setLength:0];
				for ( NSString *file in agedOrphans )
					if ( [LogIdentity(file) isEqual:[agedOrphans objectForKey:file]] )
						unlink([file fileSystemRepresentation]);
				if ( compact && cacheable && validatedIdentity && policySignature && !hit )
					[historyDB setMetaValue:[NSString stringWithFormat:@"%@/%@/%@", validatedIdentity, bytesSignature, policySignature] forKey:key];
				startupMaintenance = ownLogNeedsRewrite = NO;
				ready = YES;
				if ( compact )
					NSLog(@"Flycut sync: startup log maintenance %@ in %.0f ms", hit ? @"checkpoint hit" : @"scanned",
						  ([[NSProcessInfo processInfo] systemUptime] - startedAt) * 1000);
				[self setLastError:nil];
				[self finishOwnLogWaiters:final identity:validatedIdentity];
			};
			if ( replacement && !snapshot->crypto ) {
				NSFileCoordinator *coordinator = [[[NSFileCoordinator alloc] initWithFilePresenter:nil] autorelease];
				NSError *error = nil;
				[coordinator coordinateWritingItemAtURL:[NSURL fileURLWithPath:path] options:NSFileCoordinatorWritingForReplacing
												 error:&error byAccessor:^(NSURL *url) {
					if ( [[url path] isEqual:path] )
						dispatch_sync(dispatch_get_main_queue(), commit);
					else
						dispatch_async(dispatch_get_main_queue(), ^{ [self failMaintenanceForLifetime:epoch reason:@"cannot coordinate this machine's sync history"]; });
				}];
				if ( error )
					dispatch_async(dispatch_get_main_queue(), ^{ [self failMaintenanceForLifetime:epoch reason:@"cannot coordinate this machine's sync history"]; });
				unlink([replacement fileSystemRepresentation]);
			} else if ( replacement || [preparedBlobs count] ) {
				dispatch_sync(dispatch_get_main_queue(), commit);
				if ( replacement )
					unlink([replacement fileSystemRepresentation]);
			} else {
				dispatch_async(dispatch_get_main_queue(), commit);
			}
			for ( NSString *file in [preparedBlobs allValues] )
				unlink([file fileSystemRepresentation]);
			if ( stagingFolder )
				rmdir([stagingFolder fileSystemRepresentation]);
		}
	});
}

-(void) failMaintenanceForLifetime:(NSUInteger)epoch reason:(NSString *)reason
{
	if ( !started || lifetime != epoch )
		return;
	maintainingOwnLog = NO;
	ready = NO;
	[self setLastError:reason];
	[self finishOwnLogWaiters:nil identity:nil];
}

-(NSArray *) publishReplacement:(NSString *)replacement replacingIdentity:(NSArray *)identity expectedOutput:(NSArray *)expectedOutput
						   blobs:(NSDictionary *)blobs purged:(NSSet *)purged
{
	FlycutBlobStore *ownBlobs = ([blobs count] || [purged count]) ? [self blobsOfMachine:machineId] : nil;
	for ( NSString *address in blobs ) {
		NSString *target = [ownBlobs pathForAddress:address];
		if ( !target || (![ownBlobs hasAddress:address] && rename([[blobs objectForKey:address] fileSystemRepresentation], [target fileSystemRepresentation]) != 0) )
			return nil;
	}
	NSString *path = [self ownLogPath];
	if ( ![LogIdentity(path) isEqual:identity] )
		return nil;
	if ( replacement && rename([replacement fileSystemRepresentation], [path fileSystemRepresentation]) != 0 )
		return nil;
	NSArray *committed = LogIdentity(path);
	NSRange unchangedByRename = NSMakeRange(0, 5);
	if ( ![[committed subarrayWithRange:unchangedByRename] isEqual:[expectedOutput subarrayWithRange:unchangedByRename]] )
		return nil;
	for ( NSString *address in purged ) {
		NSString *blobPath = [ownBlobs pathForAddress:address];
		if ( blobPath && unlink([blobPath fileSystemRepresentation]) != 0 && errno != ENOENT )
			return nil;
	}
	return committed;
}

-(NSString *) storeRewrittenBlob:(NSData *)data in:(FlycutBlobStore *)store
{
	if ( [data length] > UINT32_MAX )
		return nil;
	if ( !stagedBlobs )
		return [store storeData:data];
	if ( !data )
		return nil;
	NSString *address = [FlycutBlobStore addressOfData:data];
	[stagedBlobs setObject:data forKey:address];
	return address;
}

// Brings this machine's file in line with what is known now: lines a purge voided go (and the blobs only they
// referred to, at once), credentials written in plain text are sealed, and lines of texts the user classified plain
// are opened again. Lines that need no change are kept byte for byte; the file is only replaced when one did.
// Runs at start and whenever a class or purge arrived, before the server mirror uploads the file.
-(NSData *) rewriteData:(NSData *)data dropped:(BOOL *)didDrop
{
	NSString *text = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
	if ( !text )
		return nil;
	NSMutableData *rewritten = [NSMutableData dataWithCapacity:[data length]];
	NSUInteger dropped = 0, sealed = 0, opened = 0;
	for ( NSString *line in [text componentsSeparatedByString:@"\n"] ) {
		if ( [line length] == 0 )
			continue;
		NSMutableDictionary *event = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding]
															 options:NSJSONReadingMutableContainers error:nil];
		if ( crypto && ![event isKindOfClass:[NSMutableDictionary class]] )
			return nil;
		NSString *op = [event isKindOfClass:[NSMutableDictionary class]] ? [event objectForKey:@"op"] : nil;
		if ( [op isEqual:@"put"] || [op isEqual:@"del"] ) {
			NSString *key = PurgeKey([[event objectForKey:@"list"] intValue], [self stringIn:event forKey:@"id"]);
			if ( [[event objectForKey:@"at"] longLongValue] <= [[purges objectForKey:key] longLongValue] ) {
				dropped++;
				continue;
			}
		}
		if ( [op isEqual:@"put"] && [self eventNeedsSealing:event] ) {
			if ( ![self sealContentsOfEvent:event] )
				return nil;
			sealed++;
			NSData *lineData = [self lineForEvent:event];
			if ( !lineData )
				return nil;
			[rewritten appendData:lineData];
			continue;
		}
		if ( [op isEqual:@"put"] && [self openContentsOfEvent:event] ) {
			opened++;
			NSData *lineData = [self lineForEvent:event];
			if ( !lineData )
				return nil;
			[rewritten appendData:lineData];
			continue;
		}
		[rewritten appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
		[rewritten appendBytes:"\n" length:1];
	}
	*didDrop = dropped != 0;
	return dropped + sealed + opened == 0 ? data : rewritten;
}

// A sealed line of a text the user classified plain gets its contents and data back in the open. Returns whether it did.
-(BOOL) openContentsOfEvent:(NSMutableDictionary *)event
{
	NSString *enc = [self stringIn:event forKey:@"enc"];
	if ( !crypto || !enc || [[event objectForKey:@"described"] boolValue] )
		return NO;
	NSString *contents = [crypto open:enc];
	if ( !contents || ![[classifier classOfContentId:[classifier contentIdOfText:contents]] isEqualToString:FlycutCredentialClassPlain] )
		return NO;
	FlycutBlobStore *ownBlobs = [self blobsOfMachine:machineId];
	NSMutableArray *openedItems = [NSMutableArray array];
	for ( NSArray *item in [event objectForKey:@"items"] ) {
		NSMutableArray *openedItem = [NSMutableArray array];
		for ( NSDictionary *representation in item ) {
			if ( ![[representation objectForKey:@"s"] boolValue] ) {
				[openedItem addObject:representation];
				continue;
			}
			NSData *sealedData = [ownBlobs dataAtAddress:[representation objectForKey:@"b"]];
			NSData *plain = sealedData ? [crypto openData:sealedData] : nil;
			NSString *address = plain ? [self storeRewrittenBlob:plain in:ownBlobs] : nil;
			if ( !address )
				continue;
			NSMutableDictionary *openedRepresentation = [[representation mutableCopy] autorelease];
			[openedRepresentation setObject:address forKey:@"b"];
			[openedRepresentation removeObjectForKey:@"s"];
			[openedItem addObject:openedRepresentation];
		}
		if ( [openedItem count] )
			[openedItems addObject:openedItem];
	}
	if ( [event objectForKey:@"items"] )
		[event setObject:openedItems forKey:@"items"];
	[event removeObjectForKey:@"enc"];
	[event setObject:contents forKey:@"contents"];
	[event setObject:[classifier contentIdOfText:contents] forKey:@"cid"];
	return YES;
}

#pragma mark Compaction

// Keeps only the newest event per clipping (and the newest clear per list) once the file has grown to
// more than twice that. Written beside the file and renamed over it, so readers see the old or the new one.
-(NSData *) compactedData:(NSData *)data
{
	NSArray *lines = [[[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] componentsSeparatedByString:@"\n"];
	if ( [lines count] < compactionThreshold )
		return data;

	NSMutableDictionary *latest = [NSMutableDictionary dictionary];
	NSMutableArray *order = [NSMutableArray array];
	NSUInteger eventCount = 0;
	for ( NSString *line in lines ) {
		if ( [line length] == 0 )
			continue;
		NSDictionary *event = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
		if ( ![event isKindOfClass:[NSDictionary class]] )
			continue;
		eventCount++;
		// Purges are tombstones and stay; a class is kept once per text.
		NSString *op = [event objectForKey:@"op"];
		NSString *key = [op isEqualToString:@"clear"] ? [NSString stringWithFormat:@"clear/%@", [event objectForKey:@"list"]]
			: [op isEqualToString:@"purge"] ? [NSString stringWithFormat:@"purge/%@/%@", [event objectForKey:@"list"], [event objectForKey:@"id"]]
			: [op isEqualToString:@"class"] ? [NSString stringWithFormat:@"class/%@", [event objectForKey:@"cid"]]
			: [NSString stringWithFormat:@"%@/%@", [event objectForKey:@"list"], [event objectForKey:@"id"]];
		if ( ![latest objectForKey:key] )
			[order addObject:key];
		[latest setObject:@{@"line": line, @"event": event} forKey:key];
	}
	if ( [latest count] * 2 > eventCount )
		return data;

	NSMutableData *compacted = [NSMutableData data];
	for ( NSString *key in order ) {
		NSDictionary *entry = [latest objectForKey:key];
		NSDictionary *event = [entry objectForKey:@"event"];
		NSString *op = [event objectForKey:@"op"];
		if ( [op isEqualToString:@"put"] || [op isEqualToString:@"del"] ) {
			NSDictionary *clear = [[latest objectForKey:[NSString stringWithFormat:@"clear/%@", [event objectForKey:@"list"]]] objectForKey:@"event"];
			if ( clear && !ChangeIsNewer([[event objectForKey:@"at"] longLongValue], [event objectForKey:@"m"],
										  [[clear objectForKey:@"at"] longLongValue], [clear objectForKey:@"m"]) )
				continue;
		}
		[compacted appendData:[[entry objectForKey:@"line"] dataUsingEncoding:NSUTF8StringEncoding]];
		[compacted appendBytes:"\n" length:1];
	}

	return compacted;
}

-(void) dealloc
{
	[pollTimer invalidate];
	[pollTimer release];
	[folder release];
	[machineId release];
	[lastError release];
	[didApplyRemoteChanges release];
	[historyDB release];
	[clippingStore release];
	[favoritesStore release];
	[otherMachines release];
	[crypto release];
	[classifier release];
	[purges release];
	[sealingRevision release];
	[uploadWaiters release];
	[validatedIdentity release];
	[validatedPolicy release];
	[validatedSignature release];
	[appendedSinceValidation release];
	[stagedBlobs release];
	[purgedTexts release];
	[didPurgeClippings release];
	[blobStore release];
	[pendingChanges[FlycutHistoryListClippings] release];
	[pendingChanges[FlycutHistoryListFavorites] release];
	[super dealloc];
}

@end
