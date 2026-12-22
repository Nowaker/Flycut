#import "FlycutCredentialDetector.h"

#include <stdio.h>

int main(int argc, const char *argv[])
{
	@autoreleasepool {
		if ( argc != 3 )
			return 2;
		NSString *rulesPath = [NSString stringWithUTF8String:argv[1]];
		NSString *wordsPath = [NSString stringWithUTF8String:argv[2]];
		if ( ![rulesPath isAbsolutePath] || ![wordsPath isAbsolutePath] )
			return 2;
		NSData *rules = [NSData dataWithContentsOfFile:rulesPath];
		NSData *words = [NSData dataWithContentsOfFile:wordsPath];
		if ( !rules.length || !words.length )
			return 1;
		FlycutCredentialDetector *detector = [[FlycutCredentialDetector alloc] initWithRulesData:rules wordListData:words];
		if ( detector.rulesVersion != 4 ) {
			[detector release];
			return 1;
		}

		const NSUInteger limit = 1024 * 1024;
		NSMutableData *data = [NSMutableData data];
		unsigned char buffer[16384];
		size_t count;
		while ( (count = fread(buffer, 1, sizeof(buffer), stdin)) != 0 ) {
			if ( count > limit - data.length ) {
				[detector release];
				return 1;
			}
			[data appendBytes:buffer length:count];
		}
		NSString *text = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
		if ( ferror(stdin) || !text ) {
			[detector release];
			return 1;
		}

		BOOL sensitive = [detector isCredential:text];
		if ( !sensitive ) {
			for ( NSString *line in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] ) {
				if ( [detector isCredential:line] ) {
					sensitive = YES;
					break;
				}
			}
		}
		[detector release];
		return fputs(sensitive ? "credential\n" : "plain\n", stdout) == EOF || fflush(stdout) != 0;
	}
}
