//
//  FlycutRelatedChoices.h
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

// FlycutRelatedChoices is what the Reclassify and Remove dialogs offer about one clipping, the same in Flycut, the
// CopyQ bridge and the web history (sync-server/README.md, Classifying and purging):
//   - Mark as credential / Not a credential covers the clipping and every equal copy at once (they share the
//     content id), then offers each text containing it whose status the change would actually flip.
//   - Remove covers the clipping only, then offers "N more equal entries between <first> and <last>" as one choice
//     and each text containing it.
// Every choice starts selected. Built from the server's related entries, or from this Mac's history when the server
// can't be asked (localOnly).

#import <Foundation/Foundation.h>
#import "FlycutClipping.h"

@class FlycutCredentialClassifier;

typedef NS_ENUM(int, FlycutRelatedAction) {
	FlycutRelatedActionMarkCredential = 0,
	FlycutRelatedActionMarkPlain,
	FlycutRelatedActionRemove,
};

@interface FlycutRelatedChoice : NSObject
@property (nonatomic, readonly) NSString *label;	// masked for credentials
@property (nonatomic, readonly) BOOL masked;
@property (nonatomic, readonly) BOOL equalCopies;	// the equal-entries choice, not a containing text
@property (nonatomic, readonly) NSString *contentId;
@property (nonatomic, readonly) NSArray *clippings;	// {"list", "id"}
@property (nonatomic, assign) BOOL selected;
@end

@interface FlycutRelatedChoices : NSObject

// The server's answer to {"text": the target's text} (POST /v1/archive/related, texts included).
-(instancetype) initWithAction:(FlycutRelatedAction)action target:(FlycutClipping *)target inList:(int)list
					serverAnswer:(NSDictionary *)answer classifier:(FlycutCredentialClassifier *)classifier;
// The same worked out from this Mac's lists.
-(instancetype) initWithAction:(FlycutRelatedAction)action target:(FlycutClipping *)target inList:(int)list
					   history:(NSArray *)history favorites:(NSArray *)favorites classifier:(FlycutCredentialClassifier *)classifier;

@property (nonatomic, readonly) FlycutRelatedAction action;
@property (nonatomic, readonly) BOOL localOnly;
@property (nonatomic, readonly) NSString *targetContentId;	// nil for a described clipping
@property (nonatomic, readonly) NSUInteger equalCount;
@property (nonatomic, readonly) NSArray *choices;	// of FlycutRelatedChoice

-(BOOL) allSelected;
-(void) selectAll:(BOOL)selected;

// What applying does: the content ids to classify (the target's first), or the clippings to purge (the target's first).
-(NSArray *) contentIdsToClassify;
-(NSArray *) entriesToPurge;

@end
