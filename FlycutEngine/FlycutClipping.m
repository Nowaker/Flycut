//
//  FlycutClipping.m
//  Flycut
//
//  Flycut by Gennadiy Potapov and contributors. Based on Jumpcut by Steve Cook.
//  Copyright 2011 General Arcade. All rights reserved.
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//


#import "FlycutClipping.h"

NSString *const FlycutUniversalClipboardMarkerType = @"com.apple.is-remote-clipboard";

static NSRange RecognitionHeading(NSString *contents)
{
	return [contents rangeOfString:@"\n\n(Image|Video) transcription:\n" options:NSRegularExpressionSearch];
}

NSString *FlycutTextAfterRecognitionHeading(NSString *contents)
{
	NSRange heading = RecognitionHeading(contents ?: @"");
	if ( heading.location == NSNotFound )
		return nil;
	NSString *text = [contents substringFromIndex:NSMaxRange(heading)];
	// A copy that already had the heading was read again. Recognized text has no blank lines, so the second is ours too.
	NSRange again = [text rangeOfString:@"\n\nImage transcription:\n"];
	return again.location == NSNotFound ? text : [text substringToIndex:again.location];
}

@implementation FlycutClipping

@synthesize items = clipItems, contentsDescribeItems = clipContentsDescribeItems;
@synthesize hasRecognizedText = clipHasRecognizedText, itemsLabel = clipItemsLabel, headingRemoved = clipHeadingRemoved;
@synthesize relayed = clipRelayed;
@synthesize credentialRule, credentialGeneration, credentialStart;

-(id) init
{
    [self initWithContents:@""
                  withType:@""
         withDisplayLength:40
      withAppLocalizedName:@""
          withAppBundleURL:nil
             withTimestamp:0];
    return self;
}

-(id) initWithContents:(NSString *)contents withType:(NSString *)type withDisplayLength:(int)displayLength withAppLocalizedName:(NSString *)localizedName withAppBundleURL:(NSString*)bundleURL withTimestamp:(NSInteger)timestamp
{
    [super init];
    clipContents = [[[NSString alloc] init] retain];
    clipDisplayString = [[[NSString alloc] init] retain];
    clipType = [[[NSString alloc] init] retain];

    [self setContents:contents setDisplayLength:displayLength];
    [self setType:type];
    [self setAppLocalizedName:localizedName];
    [self setAppBundleURL:bundleURL];
    [self setTimestamp:timestamp];
    [self setHasName:false];
    [self setClipId:[[NSUUID UUID] UUIDString]];
    
    return self;
}

/* - (id)initWithCoder:(NSCoder *)coder
{
    NSString * newContents;
    int newDisplayLength;
    NSString *newType;
    BOOL newHasName;
    if ( self = [super init]) {
        newContents = [NSString stringWithString:[coder decodeObject]];
        [coder decodeValueOfObjCType:@encode(int) at:&newDisplayLength];
        newType = [NSString stringWithString:[coder decodeObject]];
        [coder decodeValueOfObjCType:@encode(BOOL) at:&newHasName];
        [self 	     setContents:newContents
                setDisplayLength:newDisplayLength];
        [self setType:newType];
        [self setHasName:newHasName];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder
{
    int codeDisplayLength = [self displayLength];
    BOOL codeHasName = [self hasName];
    [coder encodeObject:[self contents]];
    [coder encodeValueOfObjCType:@encode(int) at:&codeDisplayLength];
    [coder encodeObject:[self type]];
    [coder encodeValueOfObjCType:@encode(BOOL) at:&codeHasName];
} */

-(void) setContents:(NSString *)newContents setDisplayLength:(int)newDisplayLength
{
    id old = clipContents;
    [newContents retain];
    clipContents = newContents;
    [old release];
    credentialState = FlycutCredentialUnknown;
    [self setCredentialStart:nil];
    clipHasRecognizedText = NO;
    [self setItemsLabel:nil];
    if ( newDisplayLength  > 0 ) {
        clipDisplayLength = newDisplayLength;
    }
   [self resetDisplayString];
}

-(void) setContents:(NSString *)newContents
{
    id old = clipContents;
    [newContents retain];
    clipContents = newContents;
    [old release];
    credentialState = FlycutCredentialUnknown;
    [self setCredentialStart:nil];
    clipHasRecognizedText = NO;
    [self setItemsLabel:nil];
    [self resetDisplayString];
}

// "[image: PNG, 1920×1080, 1.2 MB]", or several in a row, as FlycutDescribePasteboardItems writes them.
static BOOL IsItemsLabel(NSString *text)
{
	return [text rangeOfString:@"^\\[[a-z]+: [^\\]\n]+\\]( \\[[a-z]+: [^\\]\n]+\\])*$" options:NSRegularExpressionSearch].location != NSNotFound;
}

-(BOOL) broughtImage
{
	BOOL image = NO, marked = clipRelayed;
	for ( NSArray *item in clipItems )
		for ( NSDictionary *representation in item ) {
			NSString *type = [representation objectForKey:@"t"];
			image = image || [@[@"public.png", @"public.jpeg", @"public.tiff", @"public.heic", @"com.compuserve.gif"] containsObject:type];
			marked = marked || [type isEqual:FlycutUniversalClipboardMarkerType];
		}
	return image && marked;
}

-(void) removeRecognizedTextHeading
{
	if ( !clipHasRecognizedText && ![self broughtImage] )
		return;
	NSString *text = FlycutTextAfterRecognitionHeading(clipContents);
	if ( !text )
		return;
	NSString *before = [clipContents substringToIndex:RecognitionHeading(clipContents).location];
	// Before 1.9.8.12 the text of a browser's Copy Image was U+FFFC, the character that stands for the picture.
	BOOL placeholder = [before isEqualToString:@"\uFFFC"], labelled = placeholder || IsItemsLabel(before);
	if ( !labelled && !clipHasRecognizedText )
		return;
	if ( labelled && [[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] ) {
		[self setContents:text];
		[self setHasRecognizedText:YES];
		[self setItemsLabel:placeholder ? nil : before];
		[self resetDisplayString];
	} else {
		// Copied with text of its own, which is what it pastes; or nothing was read.
		[self setContents:before];
		[self setContentsDescribeItems:labelled];
	}
	clipHeadingRemoved = YES;
}

-(void) setType:(NSString *)newType
{
    id old = clipType;
    [newType retain];
    clipType = newType;
    [old release];
}

-(void) setDisplayLength:(int)newDisplayLength
{
    if ( newDisplayLength > 0 && clipDisplayLength != newDisplayLength ) {
        clipDisplayLength = newDisplayLength;
        [self resetDisplayString];
    }
}

-(void) setAppLocalizedName:(NSString *)new
{
    id old = appLocalizedName;
    [new retain];
    appLocalizedName = new;
    [old release];
}

-(void) setAppBundleURL:(NSString *)new
{
    id old = appBundleURL;
    [new retain];
    appBundleURL = new;
    [old release];
}

-(void) setTimestamp:(NSInteger)newTimestamp
{
    clipTimestamp = newTimestamp;
}

-(void) setHasName:(BOOL)newHasName
{
        clipHasName = newHasName;
}

-(void) setClipId:(NSString *)newClipId
{
    id old = clipId;
    clipId = [newClipId copy];
    [old release];
}

-(void) setRank:(double)newRank
{
    clipRank = newRank;
}

-(void) resetDisplayString
{
    NSString *newDisplayString, *firstLineOfClipping, *trimmedString;
	NSUInteger start, lineEnd, contentsEnd;
	NSRange startRange = NSMakeRange(0,0);
	NSRange contentsRange;
	// We're resetting the display string, so release the old one.
    [clipDisplayString release];
	// We want to restrict the display string to the clipping contents through the first line break.
    trimmedString = [clipContents stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [trimmedString getLineStart:&start end:&lineEnd contentsEnd:&contentsEnd forRange:startRange];
	contentsRange = NSMakeRange(0, contentsEnd);
	firstLineOfClipping = [trimmedString substringWithRange:contentsRange];
    if ( [firstLineOfClipping length] > clipDisplayLength ) {
        newDisplayString = [[NSString stringWithString:[firstLineOfClipping substringToIndex:clipDisplayLength]] stringByAppendingString:@"…"];   
    } else {
        newDisplayString = [NSString stringWithString:firstLineOfClipping];
    }
    if ( [clipItemsLabel length] )
        newDisplayString = [NSString stringWithFormat:@"%@ %@", clipItemsLabel, newDisplayString];
    [newDisplayString retain];
    clipDisplayString = newDisplayString;
}

-(NSString *) description
{
    NSString *description = [[super description] stringByAppendingString:@": "];
    description = [description stringByAppendingString:[self displayString]];   
    return description;
}

-(FlycutClipping *) clipping
{
    return self;
}

-(NSString *) contents
{
//    NSString *returnClipContents;
//    returnClipContents = [NSString stringWithString:clipContents];
//    return returnClipContents;
    return clipContents;
}

-(NSString *) appLocalizedName
{
    return appLocalizedName;
}

-(NSString *) appBundleURL
{
    return appBundleURL;
}

-(NSInteger) timestamp
{
    return clipTimestamp;
}

-(int) displayLength
{
    return clipDisplayLength;
}

-(NSString *) type
{
    return clipType;
}

-(NSString *) displayString
{
    // QUESTION
    // Why doesn't the below work?
    // NSString *returnClipDisplayString;
    // returnClipDisplayString = [NSString stringWithString:clipDisplayString];
    // return returnClipDisplayString;
    return clipDisplayString;
}

-(BOOL) hasName
{
    return clipHasName;
}

-(NSString *) clipId
{
    return clipId;
}

-(double) rank
{
    return clipRank;
}

-(FlycutCredentialState) credentialState
{
    return credentialState;
}

-(void) setCredentialState:(FlycutCredentialState)newState
{
    credentialState = newState;
}

-(NSString *) itemsFingerprint
{
	NSMutableString *fingerprint = [NSMutableString string];
	for ( NSArray *item in clipItems ) {
		[fingerprint appendString:@"|"];
		for ( NSDictionary *representation in item )
			[fingerprint appendFormat:@"%@=%@;", [representation objectForKey:@"t"], [representation objectForKey:@"b"]];
	}
	return fingerprint;
}

-(NSString *) searchableText
{
	return [clipItemsLabel length] ? [NSString stringWithFormat:@"%@\n%@", clipItemsLabel, clipContents] : clipContents;
}

-(NSString *) dedupeKey
{
	return clipContentsDescribeItems || (clipHasRecognizedText && [clipItems count])
		? [@"\x01" stringByAppendingString:[self itemsFingerprint]] : clipContents;
}

-(NSArray *) blobAddresses
{
	NSMutableArray *addresses = [NSMutableArray array];
	for ( NSArray *item in clipItems )
		for ( NSDictionary *representation in item )
			if ( [representation objectForKey:@"b"] )
				[addresses addObject:[representation objectForKey:@"b"]];
	return addresses;
}

-(BOOL) dropRepresentationsAtAddresses:(NSSet *)addresses
{
	if ( ![addresses intersectsSet:[NSSet setWithArray:[self blobAddresses]]] )
		return NO;
	NSMutableArray *items = [NSMutableArray array];
	for ( NSArray *item in clipItems ) {
		NSIndexSet *kept = [item indexesOfObjectsPassingTest:^BOOL(NSDictionary *representation, NSUInteger index, BOOL *stop) {
			return ![addresses containsObject:[representation objectForKey:@"b"]];
		}];
		if ( [kept count] )
			[items addObject:[item objectsAtIndexes:kept]];
	}
	[self setItems:[items count] ? items : nil];
	return YES;
}

// Text clippings are equal when their text is, whatever else they were copied with; clippings that
// only describe their data (images, files) are equal when that data is.
- (BOOL)isEqual:(id)other {
    if (other == self)
        return YES;
    if (!other || ![other isKindOfClass:[self class]])
        return NO;
    FlycutClipping * otherClip = (FlycutClipping *)other;
    return (/*[self.type isEqualToString:otherClip.type] &&*/ // Type is under-utilized a this time and will mismatch on cross-device (macOS <-> iOS) usage.  This should be revisited once we have support for more than just raw text clippings.
            [self.dedupeKey isEqualToString:otherClip.dedupeKey]);
}



-(void) dealloc
{
    [clipContents release];
    [clipType release];
    [appLocalizedName release];
    [appBundleURL release];
    [clipId release];
    [clipItems release];
    [clipItemsLabel release];
    [credentialRule release];
    [credentialStart release];
    clipDisplayLength = 0;
    [clipDisplayString release];
    clipHasName = 0;
    [super dealloc];
}
@end
