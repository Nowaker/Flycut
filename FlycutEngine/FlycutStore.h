//
//  FlycutStore.h
//  Flycut
//
//  Flycut by Gennadiy Potapov and contributors. Based on Jumpcut by Steve Cook.
//  Copyright 2011 General Arcade. All rights reserved.
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//


#import <Foundation/Foundation.h>
#import "FlycutClipping.h"

// Universal Clipboard hands a copy made on one device to the Macs nearby. A Mac that records it there and syncs
// with the one it was made on would show it twice, so with this preference on (the default) a relayed copy leaves
// the list when the list holds the same copy from the machine that made it, or the same relayed copy recorded
// first. The same copy: the same data (Universal Clipboard's marker aside) or the same text, copied within
// FlycutRelayedCopySeconds of each other. The relayed copy leaves this machine's list and database only; no
// machine's log changes, and every machine leaves out the same one. Removing or reclassifying the clipping that
// stays covers the copies hidden for it (FlycutFolderSync).
extern NSString *const FlycutMergeRelayedCopies;	// "mergeUniversalClipboardCopies"
enum { FlycutRelayedCopySeconds = 300 };	// long enough for an image to be read and the text relayed again

@protocol FlycutStoreDelegate <NSObject>
@optional
- (void)beginUpdates; // allow multiple insert/delete of rows and sections to be animated simultaneously. Nestable

- (void)endUpdates; // only call insert/delete/reload calls or change the editing state inside an update block.  otherwise things like row count, etc. may be invalid.

- (void)insertClippingAtIndex:(int)index;
- (void)deleteClippingAtIndex:(int)index;
- (void)reloadClippingAtIndex:(int)index;
- (void)moveClippingAtIndex:(int)index toIndex:(int)newIndex;
@end

@protocol FlycutStoreDeleteDelegate <NSObject>
@optional
- (void)willDeleteClippingFromStore:(id)store AtIndex:(int)index;
@end

typedef NS_ENUM(int, FlycutHistoryList) {
	FlycutHistoryListClippings = 0,
	FlycutHistoryListFavorites = 1,
};

@class FlycutStore;

// Receives every change to a store's list as it happens, so the list can be persisted incrementally.
@protocol FlycutStorePersistence <NSObject>
- (void)store:(FlycutStore*)store didSaveClipping:(FlycutClipping*)clipping;
- (void)store:(FlycutStore*)store didRemoveClippings:(NSArray*)clippings;
- (void)storeDidClear:(FlycutStore*)store;
@optional
// Removed by local retention (remember limit, age) or hidden as a duplicate of an equal clipping, rather than by the user.
- (void)store:(FlycutStore*)store didDropClippings:(NSArray*)clippings;
// A relayed copy left the list, or was kept out of it, for the clipping it is a copy of (FlycutMergeRelayedCopies).
- (void)store:(FlycutStore*)store didHideClipping:(FlycutClipping*)copy relayedFrom:(FlycutClipping*)kept;
// Removed by the user everywhere (a sync shares it as a purge); without this, didRemoveClippings.
- (void)store:(FlycutStore*)store didPurgeClippings:(NSArray*)clippings;
@end

@interface FlycutStore : NSObject {

    // Our various listener-related preferences
    int jcRememberNum;		// The max we will allow users to display; 20
    int jcDisplayNum;		// How many the user actually wants to display; defaults to 10
    int jcDisplayLen;		// How many characters to display in the menu; defaults to 37

	// Our status information
	bool modifiedSinceLastSaveStore;
	NSUInteger insertionJournalCountLastSave;
	NSUInteger deletionJournalCountLastSave;
    
    // hash -- key values to clippings
    // initially we will use PasteboardCount as the key value, but this will not be guaranteed
    // to be unique once we allow for saving. Instead, we should use seconds since day 0 or some such.
    // NSMutableDictionary * jcClippings;

    // array -- stores key values for the last jcRememberNum text pasteboard items
    NSMutableArray *jcList;
	NSMutableArray *insertionJournal;
	NSMutableArray *deletionJournal;
}

-(id) initRemembering:(int)nowRemembering
        displaying:(int)nowDisplaying
        withDisplayLength:(int)displayLength;

// Set various values
-(void) setRememberNum:(int)nowRemembering;
-(void) setDisplayNum:(int)nowDisplaying;
-(void) setDisplayLen:(int)newDisplayLength;
-(void) clearModifiedSinceLastSaveStore;
-(void) pruneJournals;
-(void) clearInsertionJournalCount:(NSUInteger)count;
-(void) clearDeletionJournalCount:(NSUInteger)count;

// Retrieve various values
-(int) rememberNum;
-(int) displayLen;
-(int) jcListCount;
-(bool) modifiedSinceLastSaveStore;
-(NSArray *) insertionJournal;
-(NSArray *) deletionJournal;
-(FlycutClipping *) clippingAtPosition:(int)index;
-(NSString *) clippingContentsAtPosition:(int)index;
-(NSString *) clippingDisplayStringAtPosition:(int)index;
-(NSString *) clippingTypeAtPosition:(int)index;
-(NSArray *) previousContents:(int)howMany;
-(NSArray *) previousDisplayStrings:(int)howMany;
-(NSArray *) previousDisplayStrings:(int)howMany containing:(NSString*)search;
-(NSArray *) previousIndexes:(int)howMany containing:(NSString*)search; // This method is in newest-first order.
-(NSArray *) allClippings;
-(int) indexOfClipping:(FlycutClipping*) clipping;
-(int) indexOfClippingIdenticalTo:(FlycutClipping*) clipping;
-(int) indexOfClipping:(NSString *)clipping ofType:(NSString *)type fromAppLocalizedName:(NSString *)appLocalizedName fromAppBundleURL:(NSString *)bundleURL atTimestamp:(int) timestamp;
-(bool) removeDuplicates;
-(BOOL) mergesRelayedCopies;
// Whether the clipping is a relayed copy of one the list already holds (FlycutMergeRelayedCopies).
-(BOOL) holdsCopyRelayedAs:(FlycutClipping *)clipping;

// Add a clipping
-(bool) addClipping:(NSString *)clipping ofType:(NSString *)type fromAppLocalizedName:(NSString *)appLocalizedName fromAppBundleURL:(NSString *)bundleURL atTimestamp:(NSInteger) timestamp;
-(void) addClipping:(FlycutClipping*) clipping;
-(void) insertClipping:(FlycutClipping*) clipping atIndex:(int) index;

// Replace the list with already-persisted clippings, newest first, without reporting them back to persistence
-(void) loadPersistedClippings:(NSArray *)clippings;

// Place clippings that already have their ids and ranks (from another machine) where their ranks put them.
// An existing clipping with the same id is replaced; with duplicates removed, of two equal clippings
// the higher-ranked one stays, so every machine keeps the same one.
-(void) placeClippings:(NSArray *)clippings;
-(void) persistUpdatedClipping:(FlycutClipping *)clipping;
-(int) indexOfClippingWithId:(NSString *)clipId;
-(void) removeClippingsWithIds:(NSSet *)clipIds;
// The user's delete: gone from every machine, not only from this list here.
-(void) purgeClippingsWithIds:(NSSet *)clipIds;

// Delete a clipping
-(void) clearItem:(int)index;
-(void) removeClippingsOlderThan:(NSInteger)cutoffTimestamp;

// Delete all list clippings
-(void) clearList;

// Merge all list clippings
-(void) mergeList;

// Move the clipping at index to the top
-(void) clippingMoveToTop:(int)index;
-(void) clippingMoveFrom:(int)index To:(int)toIndex;

/** optional delegate (not retained) */
@property (nonatomic, nullable, assign) id<FlycutStoreDelegate> delegate;

/** optional delegate (not retained) */
@property (nonatomic, nullable, assign) id<FlycutStoreDeleteDelegate> deleteDelegate;

/** optional persistence (not retained) */
@property (nonatomic, nullable, assign) id<FlycutStorePersistence> persistence;

/** which persisted list this store is */
@property (nonatomic, assign) FlycutHistoryList persistenceListId;

// Delete all named clippings
@end
