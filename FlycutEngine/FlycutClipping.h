//
//  FlycutClipping.h
//  Flycut
//
//  Flycut by Gennadiy Potapov and contributors. Based on Jumpcut by Steve Cook.
//  Copyright 2011 General Arcade. All rights reserved.
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

#import <Foundation/Foundation.h>

typedef NS_ENUM(int, FlycutCredentialState) {
	FlycutCredentialUnknown = 0,
	FlycutCredentialNo,
	FlycutCredentialYes,
};

// The empty flavor macOS adds to a copy Universal Clipboard brought from another device.
extern NSString *const FlycutUniversalClipboardMarkerType;

// The text after the heading removeRecognizedTextHeading looks for; nil without one.
NSString *FlycutTextAfterRecognitionHeading(NSString *contents);

@interface FlycutClipping : NSObject {
// What must a clipping hold?
// The text
    NSString * clipContents;
// The text type
    NSString * clipType;
// The display length
    int clipDisplayLength;
// The display string
    NSString * clipDisplayString;
// Does it have a name?
    BOOL clipHasName;
// The app name it came from
    NSString * appLocalizedName;
// The the bunle URL of the app it came from
    NSString * appBundleURL;
// The time
    NSInteger clipTimestamp;
// Stable identity for persistence and sync; contents alone are not unique when duplicates are kept
    NSString * clipId;
// Sort key within a persisted list, higher is more recent
    double clipRank;
// Whether the contents look like a credential, worked out on first use (FlycutCredentialDetector)
    FlycutCredentialState credentialState;
    NSString * credentialRule;
    NSUInteger credentialGeneration;
    NSString * credentialStart;
    NSArray * clipItems;
    BOOL clipContentsDescribeItems;
    BOOL clipHasRecognizedText;
    NSString * clipItemsLabel;
    BOOL clipHeadingRemoved;
    BOOL clipRelayed;
}

// The pasteboard items the clipping was copied with, each an array of representations
// {"t": pasteboard type, "b": FlycutBlobStore address, "n": byte count}. nil when the copy was
// plain text only, so the contents are all there is.
@property (nonatomic, copy) NSArray *items;
// Why it counts as a credential, and which FlycutCredentialClassifier generation decided; with credentialState.
@property (nonatomic, copy) NSString *credentialRule;
@property (nonatomic, assign) NSUInteger credentialGeneration;
// What a masked credential shows of itself (FlycutCredentialDetector -visibleStartOfText:rule:), worked out on first use.
@property (nonatomic, copy) NSString *credentialStart;
// The contents describe the items ("[image: PNG, 1920×1080, 1.2 MB]") because they have no text.
@property (nonatomic, assign) BOOL contentsDescribeItems;
// The contents are text read from the items' image or video. itemsLabel then says what the items are, as the
// contents did before the text was read ("[image: PNG, 1920×1080, 1.2 MB]"); it is shown, never pasted.
@property (nonatomic, assign) BOOL hasRecognizedText;
@property (nonatomic, copy) NSString *itemsLabel;
// Copied on another device and handed over by Universal Clipboard (the copy offered com.apple.is-remote-clipboard).
@property (nonatomic, assign) BOOL relayed;

// FlyCut before 1.9.8.11 kept label and text together in the contents, under a heading. Takes such contents apart, for
// a clipping with recognized text and for the copy of one that Universal Clipboard brought; the same words in any
// other clipping are what the user copied. Call it once everything else about a stored clipping is set.
-(void) removeRecognizedTextHeading;
// removeRecognizedTextHeading changed the contents, so what is stored still has the heading.
@property (nonatomic, readonly) BOOL headingRemoved;

// Identifies the items' data: equal for two copies of the same data, empty without items.
-(NSString *) itemsFingerprint;
// What a search looks through: the contents, and the label shown with them.
-(NSString *) searchableText;
// What duplicate removal compares: the text, or for a clipping that was copied without text, its data.
-(NSString *) dedupeKey;
-(NSArray *) blobAddresses;
// Takes the representations whose data is at those addresses out of the items; YES if any were.
-(BOOL) dropRepresentationsAtAddresses:(NSSet *)addresses;

-(id) initWithContents:(NSString *)contents withType:(NSString *)type withDisplayLength:(int)displayLength withAppLocalizedName:(NSString *)localizedName withAppBundleURL:(NSString *)bundleURL withTimestamp:(NSInteger)timestamp;
/* -(id) initWithCoder:(NSCoder *)coder;
-(void) decodeWithCoder:(NSCoder *)coder; */
-(NSString *) description;

// set values
-(void) setContents:(NSString *)newContents setDisplayLength:(int)newDisplayLength;
-(void) setContents:(NSString *)newContents;
-(void) setType:(NSString *)newType;
-(void) setDisplayLength:(int)newDisplayLength;
-(void) setHasName:(BOOL)newHasName;
-(void) setClipId:(NSString *)newClipId;
-(void) setRank:(double)newRank;
-(void) setCredentialState:(FlycutCredentialState)newState;

// Retrieve values
-(FlycutClipping *) clipping;
-(NSString *) contents;
-(int) displayLength;
-(NSString *) displayString;
-(NSString *) type;
-(NSString *) appLocalizedName;
-(NSString *) appBundleURL;
-(NSInteger) timestamp;
-(BOOL) hasName;
-(NSString *) clipId;
-(double) rank;
-(FlycutCredentialState) credentialState;

// Additional functions
-(void) resetDisplayString;

@end
