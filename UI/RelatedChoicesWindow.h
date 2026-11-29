//
//  RelatedChoicesWindow.h
//  Flycut
//
//  This code is open-source software subject to the MIT License; see the homepage
//  at <https://github.com/TermiT/Flycut> for details.
//

// RelatedChoicesWindow is the dialog for Remove everywhere…, Mark as credential and Not a credential: it names the
// clipping, says what applying does, and lists the related entries (FlycutRelatedChoices) to include, each a checkbox
// that starts checked, with Select all / Select none, Apply and Cancel. It opens at once with what this Mac's history
// knows and swaps in the server's answer when that arrives; a note says when only local results are shown.

#import <Cocoa/Cocoa.h>
#import "FlycutRelatedChoices.h"

@interface RelatedChoicesWindow : NSWindowController <NSWindowDelegate>

// local: choices from this Mac's lists, shown at once. lookUp asks the server and calls back on the main thread with
// its choices, or nil and why not; nil lookUp means there is no server to ask (note says so). apply runs on Apply.
+(void) showWithChoices:(FlycutRelatedChoices *)local
			targetLabel:(NSString *)targetLabel
		   targetMasked:(BOOL)targetMasked
				 lookUp:(void (^)(void (^answered)(FlycutRelatedChoices *choices, NSString *error)))lookUp
			  localNote:(NSString *)localNote
				  apply:(void (^)(FlycutRelatedChoices *choices))apply;

@end
