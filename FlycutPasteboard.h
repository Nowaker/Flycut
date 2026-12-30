//
//  FlycutPasteboard.h
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

// Reads everything a copy put on a pasteboard and puts it back on paste.
//
// A pasteboard holds items (one per copied object), each in several representations ("flavors"):
// text, HTML, RTF, an image, an app's private format. macOS also advertises flavors it would only
// produce on request by translating another one (a PNG offers TIFF, JPEG, HEIC and a dozen more);
// those are left out, as are flavors the copying app marked as not to be saved. Flavors the app
// promised are read, which makes it provide them. Pasting writes back exactly what was kept, and
// macOS offers its translations again from there.

#import <Cocoa/Cocoa.h>
#import "FlycutClipping.h"
#import "FlycutBlobStore.h"

@interface FlycutPasteboardCapture : NSObject

// Nil if the pasteboard holds nothing, or only empty text. Representations are dropped, largest first and never plain text,
// until the rest fit in sizeLimit bytes.
// A Universal Clipboard copy can be on the pasteboard before its data is, or without it ever coming. One in which every
// representation has zero bytes is read again for up to 7.5 seconds, as long as the pasteboard still holds it, and is
// nil if nothing came. That blocks the calling thread, so don't call this on the main one.
+(instancetype) captureFromPasteboardNamed:(NSString *)name sizeLimit:(unsigned long long)sizeLimit;
// The same with a wait of the caller's: before each further reading it gets the number of readings so far, and returns
// NO to give up.
+(instancetype) captureFromPasteboardNamed:(NSString *)name sizeLimit:(unsigned long long)sizeLimit waitForRelayedData:(BOOL (^)(NSUInteger readings))wait;

// Arrays of {"t": type, "d": NSData}, one per pasteboard item.
@property (nonatomic, readonly) NSArray *items;
// Every type the pasteboard offered, including translations, for the types the user chose to skip.
@property (nonatomic, readonly) NSArray *types;
// The plain text, or text read from RTF or HTML when there is no plain text; nil when there is neither.
@property (nonatomic, readonly) NSString *text;
// Says what the items are, for a copy without text: "[image: PNG, 1920×1080, 1.2 MB]".
@property (nonatomic, readonly) NSString *itemsDescription;
// The type that best names the copy: plain text if it has any, otherwise the first item's main type.
@property (nonatomic, readonly) NSString *primaryType;
// Nothing but plain text in one item; such a clipping needs no stored items.
@property (nonatomic, readonly) BOOL onlyPlainText;
// Universal Clipboard brought the copy from another device (it offers com.apple.is-remote-clipboard). Such a copy
// is never written back: the write would be relayed to the device it came from and replace its clipboard there.
@property (nonatomic, readonly) BOOL relayed;

// Stores the data and returns the items in FlycutClipping's form, or nil if any of it can't be stored.
-(NSArray *) clippingItemsStoredIn:(FlycutBlobStore *)store;

// Works out the flavors that keep a Markdown or Slack copy's formatting when pasted (see FlycutRichClipboard.h):
// HTML and Slack's delta, and for a copy out of Slack laid-out plain text. They go to richItems and richText;
// items stay exactly what the copying app offered, because the clipping stores only those and the flavors are
// worked out again when it is pasted. NO for a copy that needs none, has more than one item, holds an image,
// file or other media, is marked concealed, transient or auto-generated, or lost a representation to the size
// limit (writing it back would lose that from the pasteboard too).
-(BOOL) prepareRichFormats;
@property (nonatomic, readonly) NSArray *richItems;
// The plain text richItems offer: the Markdown source, or a Slack copy laid out.
@property (nonatomic, readonly) NSString *richText;

// Puts richItems on the pasteboard, so the copy just made pastes with its formatting.
-(BOOL) writeRichFormatsToPasteboard:(NSPasteboard *)pasteboard;

// The image to read text from: the first image of a copy that holds no file and isn't marked concealed, transient or auto-generated. Nil for any other copy, or when the size
// limit dropped the image.
-(NSData *) recognizableImageData;
// The single retained inline MOV/MP4 representation in storedItems, or nil. Eligibility uses the
// original offered flavors and flags, including those not retained by the normal capture.
-(NSDictionary *) recognizableVideoInStoredItems:(NSArray *)storedItems;
// Writing the stored items back would put everything the copying app offered on the pasteboard again:
// nothing was dropped for the size limit, and no flavor was left out as request-only or not to be saved.
// (Flavors macOS translates are left out too, and macOS offers them again from what is written.)
@property (nonatomic, readonly) BOOL rewritableWithoutLoss;

@end

// Describes items holding {"t", "d"} representations, e.g. "[image: GIF, 480×270, 1.1 MB, 20 frames]".
NSString *FlycutDescribePasteboardItems(NSArray *items);

// Puts the clipping's items on the pasteboard. NO, leaving the pasteboard alone, if it has no items
// or none of their data is in the store.
BOOL FlycutWriteClippingItems(FlycutClipping *clipping, FlycutBlobStore *store, NSPasteboard *pasteboard);
// The same, with the flavors that keep a Markdown or Slack copy's formatting worked out from the stored ones
// and added, under the rules of prepareRichFormats. A clipping already holding them is written as it is.
BOOL FlycutWriteClippingItemsWithRichFormats(FlycutClipping *clipping, FlycutBlobStore *store, NSPasteboard *pasteboard);
// Either of the above (richFormats), with two additions. A non-empty offeredText becomes the copy's only plain
// text: it takes the place of the plain-text representations the copy had, or joins the image or movie item when it
// had none; images, rich text and app formats are written as stored. The caller decides what to offer (text
// recognized in the image, say); nothing is worked out from the contents. An expectedChangeCount other than
// NSNotFound is compared with the pasteboard's change count right before writing: NO, writing nothing, if it moved.
BOOL FlycutWriteClippingItemsOfferingText(FlycutClipping *clipping, FlycutBlobStore *store, NSString *offeredText, BOOL richFormats,
										  NSInteger expectedChangeCount, NSPasteboard *pasteboard);

// The clipping's first image (or PDF), for previews; nil if it has none.
NSImage *FlycutClippingImage(FlycutClipping *clipping, FlycutBlobStore *store);
