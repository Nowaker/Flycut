// Offscreen tests for FlycutRichClipboard: the fixtures shared with opencode-tools' _lib/rich-clipboard,
// and enrichment through FlycutPasteboardCapture on private pasteboards (the general one is never touched).
// Usage: rich-clipboard-qa <fixtures directory> [a real Slack composer copy's web custom data, structure only]
#import <Cocoa/Cocoa.h>
#import "FlycutRichClipboard.h"
#import "FlycutPasteboard.h"
#import "FlycutBlobStore.h"
#import "FlycutClipping.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (cond) printf("ok   "); else { printf("FAIL "); failures++; } printf(__VA_ARGS__); printf("\n"); } while (0)

static NSString *fixturesDirectory;

static NSArray *Fixture(NSString *name)
{
	NSData *data = [NSData dataWithContentsOfFile:[fixturesDirectory stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"json"]]];
	return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
}

static NSString *JSON(id object)
{
	NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:NULL];
	return [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
}

// Where a mismatch starts, so a failure says what differs without dumping both strings.
static NSString *Diff(NSString *got, NSString *want)
{
	if ( [got isEqualToString:want] )
		return @"";
	NSUInteger i = 0;
	while ( i < [got length] && i < [want length] && [got characterAtIndex:i] == [want characterAtIndex:i] )
		i++;
	NSString *(^around)(NSString *) = ^NSString *(NSString *s) {
		NSUInteger start = i > 20 ? i - 20 : 0;
		return [[s substringWithRange:NSMakeRange(start, MIN([s length], i + 30) - start)] stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
	};
	return [NSString stringWithFormat:@" (differs at %lu: got \"%@\" want \"%@\")", (unsigned long)i, around(got), around(want)];
}

static void CheckString(NSString *got, NSString *want, NSString *what)
{
	CHECK([got isEqualToString:want], "%s%s", [what UTF8String], [Diff(got ?: @"(nil)", want ?: @"(nil)") UTF8String]);
}

static void MarkdownFixtures(void)
{
	for ( NSDictionary *c in Fixture(@"markdown") ) {
		NSString *name = [c objectForKey:@"name"], *markdown = [c objectForKey:@"markdown"];
		CheckString(FlycutMarkdownToPlain(markdown, NO), [c objectForKey:@"plain"], [NSString stringWithFormat:@"markdown %@: plain", name]);
		CheckString(FlycutMarkdownToPlain(markdown, YES), [c objectForKey:@"readable"], [NSString stringWithFormat:@"markdown %@: readable", name]);
		CheckString(FlycutMarkdownToHTML(markdown), [c objectForKey:@"html"], [NSString stringWithFormat:@"markdown %@: html", name]);
		CheckString(JSON(FlycutMarkdownToSlackDelta(markdown)), JSON([c objectForKey:@"delta"]), [NSString stringWithFormat:@"markdown %@: delta", name]);
	}
}

static void ConversionFixtures(void)
{
	for ( NSDictionary *c in Fixture(@"delta") ) {
		NSString *name = [c objectForKey:@"name"], *markdown = [c objectForKey:@"markdown"];
		CheckString(FlycutSlackDeltaToMarkdown([c objectForKey:@"delta"]), markdown, [NSString stringWithFormat:@"delta %@", name]);
		CheckString(FlycutSlackDeltaToMarkdown(FlycutMarkdownToSlackDelta(markdown)), markdown, [NSString stringWithFormat:@"delta %@: settles", name]);
	}
	for ( NSDictionary *c in Fixture(@"html") )
		CheckString(FlycutHTMLToMarkdown([c objectForKey:@"html"]), [c objectForKey:@"markdown"], [NSString stringWithFormat:@"html %@", [c objectForKey:@"name"]]);
	for ( NSDictionary *c in Fixture(@"detect") )
		CHECK(FlycutLooksLikeMarkdown([c objectForKey:@"text"]) == [[c objectForKey:@"markdown"] boolValue], "detect %s", [[c objectForKey:@"name"] UTF8String]);
}

static void EnrichFixtures(void)
{
	for ( NSDictionary *c in Fixture(@"enrich") ) {
		NSString *name = [c objectForKey:@"name"];
		NSDictionary *input = [c objectForKey:@"input"];
		id expected = [c objectForKey:@"expected"];
		NSString *custom = [input objectForKey:@"webCustomData"];
		FlycutRichEnrichment *result = FlycutEnrichFlavors([input objectForKey:@"text"], [input objectForKey:@"html"], [input objectForKey:@"markdown"],
														   custom ? [[[NSData alloc] initWithBase64EncodedString:custom options:0] autorelease] : nil);
		if ( expected == [NSNull null] ) {
			CHECK(result == nil, "enrich %s: nothing to add", [name UTF8String]);
			continue;
		}
		CheckString([result kind], [expected objectForKey:@"kind"], [NSString stringWithFormat:@"enrich %@: kind", name]);
		CheckString([result markdown], [expected objectForKey:@"markdown"], [NSString stringWithFormat:@"enrich %@: markdown", name]);
		CheckString([result text], [expected objectForKey:@"text"], [NSString stringWithFormat:@"enrich %@: text", name]);
		CheckString([result html], [expected objectForKey:@"html"], [NSString stringWithFormat:@"enrich %@: html", name]);
		// Byte for byte, the delta JSON included, so Slack reads the same thing from either port.
		CHECK([FlycutParseChromiumWebCustomData([result webCustomData]) isEqualToArray:[expected objectForKey:@"pairs"]], "enrich %s: web custom data pairs", [name UTF8String]);
		CHECK(FlycutEnrichFlavors([result text], [result html], nil, [result webCustomData]) == nil, "enrich %s: never enriched twice", [name UTF8String]);
	}
}

static void PickleRoundTrip(void)
{
	NSArray *pairs = @[@[@"a", @"xyz"], @[@"slack/texty", @"ünï 👋"]];
	CHECK([FlycutParseChromiumWebCustomData(FlycutChromiumWebCustomData(pairs)) isEqualToArray:pairs], "pickle round trip with odd lengths and surrogates");
	NSData *data = FlycutChromiumWebCustomData(@[@[@"k", @"value"]]);
	CHECK([FlycutParseChromiumWebCustomData([data subdataWithRange:NSMakeRange(0, [data length] - 4)]) count] == 0, "pickle: truncated container is empty");
}

static NSPasteboardItem *Item(NSDictionary *typesToData)
{
	NSPasteboardItem *item = [[[NSPasteboardItem alloc] init] autorelease];
	for ( NSString *type in typesToData ) {
		id value = [typesToData objectForKey:type];
		if ( [value isKindOfClass:[NSString class]] )
			[item setString:value forType:type];
		else
			[item setData:value forType:type];
	}
	return item;
}

static FlycutPasteboardCapture *CaptureOf(NSArray *objects, unsigned long long limit)
{
	NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
	[pasteboard clearContents];
	[pasteboard writeObjects:objects];
	FlycutPasteboardCapture *capture = [FlycutPasteboardCapture captureFromPasteboardNamed:[pasteboard name] sizeLimit:limit];
	[pasteboard releaseGlobally];
	return capture;
}

static NSData *RepresentationIn(NSArray *items, NSString *type)
{
	for ( NSDictionary *representation in [items firstObject] )
		if ( [[representation objectForKey:@"t"] isEqualToString:type] )
			return [representation objectForKey:@"d"];
	return nil;
}

static BOOL HasDerivedTypes(NSArray *items)
{
	for ( NSArray *item in items )
		for ( NSDictionary *representation in item )
			if ( [@[@"public.html", FlycutWebCustomDataType] containsObject:[representation objectForKey:@"t"]] )
				return YES;
	return NO;
}

// What pasting a clipping from history puts on a pasteboard: the stored items with the rich formats worked
// out again, or, for a clipping with no items, its text as AppController's addClipToPasteboard writes it.
static NSPasteboard *PastedFromHistory(FlycutClipping *clipping, FlycutBlobStore *store)
{
	NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
	if ( !FlycutWriteClippingItemsWithRichFormats(clipping, store, pasteboard) && !FlycutWriteRichMarkdown([clipping contents], pasteboard) ) {
		[pasteboard clearContents];
		[pasteboard setString:[clipping contents] forType:NSPasteboardTypeString];
	}
	return pasteboard;
}

static FlycutClipping *Stored(FlycutPasteboardCapture *capture, NSString *contents, FlycutBlobStore *store)
{
	FlycutClipping *clipping = [[[FlycutClipping alloc] initWithContents:contents withType:@"NSStringPboardType" withDisplayLength:40
													 withAppLocalizedName:@"QA" withAppBundleURL:nil withTimestamp:0] autorelease];
	[clipping setItems:[capture onlyPlainText] ? nil : [capture clippingItemsStoredIn:store]];
	return clipping;
}

static NSArray *Keys(NSArray *pairs)
{
	NSMutableArray *keys = [NSMutableArray array];
	for ( NSArray *pair in pairs )
		[keys addObject:[pair firstObject]];
	return keys;
}

static NSString *Utf8(NSData *data)
{
	return data ? [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] : nil;
}

static void CaptureEnrichment(void)
{
	NSString *storeDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
	FlycutBlobStore *store = [[[FlycutBlobStore alloc] initWithDirectory:storeDirectory] autorelease];

	NSString *source = @"Plan:\n\n1. **one**\n2. two\n   - [link](https://l.test)\n";
	FlycutPasteboardCapture *capture = CaptureOf(@[Item(@{NSPasteboardTypeString: source})], 1 << 20);
	CHECK([capture prepareRichFormats], "markdown copy gets rich formats");
	CHECK([capture onlyPlainText] && [[capture items] count] == 1 && !HasDerivedTypes([capture items]), "the capture keeps only what was copied");
	NSArray *rich = [capture richItems];
	CHECK([Utf8(RepresentationIn(rich, NSPasteboardTypeString)) isEqualToString:source] && [[capture richText] isEqualToString:source], "its plain text stays the Markdown source");
	CHECK([Utf8(RepresentationIn(rich, NSPasteboardTypeHTML)) hasPrefix:@"<meta charset=\"utf-8\"><p>Plan:</p>\n<ol>"], "it carries HTML");
	NSArray *pairs = FlycutParseChromiumWebCustomData(RepresentationIn(rich, FlycutWebCustomDataType));
	CHECK(([Keys(pairs) isEqualToArray:@[@"public.utf8-plain-text", @"slack/texty", FlycutRichSourceMarkerType]]), "and Slack's delta with the marker");

	NSPasteboard *target = [NSPasteboard pasteboardWithUniqueName];
	CHECK([capture writeRichFormatsToPasteboard:target], "rich copy written to the live pasteboard");
	NSSet *types = [NSSet setWithArray:[[[target pasteboardItems] firstObject] types]];
	CHECK([types containsObject:NSPasteboardTypeString] && [types containsObject:NSPasteboardTypeHTML] && [types containsObject:FlycutWebCustomDataType], "the pasteboard offers text, HTML and web custom data");
	FlycutPasteboardCapture *again = [FlycutPasteboardCapture captureFromPasteboardNamed:[target name] sizeLimit:1 << 20];
	CHECK(![again prepareRichFormats], "a copy already enriched is left alone");
	[target releaseGlobally];

	FlycutClipping *stored = Stored(capture, source, store);
	CHECK([stored items] == nil, "a stored Markdown clipping has no items");
	NSPasteboard *pasted = PastedFromHistory(stored, store);
	CHECK([[pasted stringForType:NSPasteboardTypeString] isEqualToString:source] && [pasted stringForType:NSPasteboardTypeHTML] && [pasted dataForType:FlycutWebCustomDataType],
		  "pasting it from history puts the source, HTML and web custom data back");
	[pasted releaseGlobally];

	NSString *webHTML = @"<p>x</p>";
	capture = CaptureOf(@[Item(@{NSPasteboardTypeString: source, NSPasteboardTypeHTML: webHTML, @"com.example.private": @"p"})], 1 << 20);
	CHECK([capture prepareRichFormats], "a Markdown copy with an app's own HTML gets rich formats");
	stored = Stored(capture, source, store);
	NSSet *storedTypes = [NSSet setWithArray:[[[stored items] firstObject] valueForKey:@"t"]];
	NSSet *copiedTypes = [NSSet setWithObjects:NSPasteboardTypeString, NSPasteboardTypeHTML, @"com.example.private", nil];
	// macOS adds UTF-16 and MacRoman plain text for a string; those came from the copy too.
	CHECK([copiedTypes isSubsetOfSet:storedTypes] && ![storedTypes containsObject:FlycutWebCustomDataType], "its clipping stores what the app offered and nothing derived");
	BOOL originalHTML = NO;
	for ( NSDictionary *representation in [[stored items] firstObject] )
		if ( [[representation objectForKey:@"t"] isEqualToString:NSPasteboardTypeHTML] )
			originalHTML = [Utf8([store dataAtAddress:[representation objectForKey:@"b"]]) isEqualToString:webHTML];
	CHECK(originalHTML, "byte for byte, the app's HTML included");
	pasted = PastedFromHistory(stored, store);
	CHECK([[pasted stringForType:NSPasteboardTypeHTML] hasPrefix:@"<meta charset=\"utf-8\"><p>Plan:</p>"] && [pasted dataForType:FlycutWebCustomDataType]
		  && [pasted stringForType:@"com.example.private"], "pasting it from history rebuilds the rich formats and keeps the app's own");
	[pasted releaseGlobally];

	NSString *texty = JSON(@{@"ops": @[@{@"insert": @"Intro:\n"}, @{@"attributes": @{@"bold": @YES}, @"insert": @"a"}, @{@"attributes": @{@"list": @"ordered"}, @"insert": @"\n"},
									   @{@"insert": @"b"}, @{@"attributes": @{@"indent": @1, @"list": @"bullet"}, @"insert": @"\n"}]});
	NSData *slack = FlycutChromiumWebCustomData(@[@[@"public.utf8-plain-text", @"Intro:\na\nb"], @[@"slack/texty", texty]]);
	capture = CaptureOf(@[Item(@{NSPasteboardTypeString: @"Intro:\na\nb", FlycutWebCustomDataType: slack})], 1 << 20);
	CHECK([capture prepareRichFormats], "Slack copy gets rich formats");
	rich = [capture richItems];
	CHECK([[capture richText] isEqualToString:@"Intro:\n1. a\n   - b"] && [Utf8(RepresentationIn(rich, NSPasteboardTypeString)) isEqualToString:[capture richText]], "its plain text is laid out");
	CHECK([Utf8(RepresentationIn(rich, NSPasteboardTypeHTML)) rangeOfString:@"<li><strong>a</strong>"].location != NSNotFound, "it carries HTML");
	pairs = FlycutParseChromiumWebCustomData(RepresentationIn(rich, FlycutWebCustomDataType));
	CHECK([[[pairs objectAtIndex:1] lastObject] isEqualToString:texty] && [[[pairs lastObject] firstObject] isEqualToString:FlycutRichSourceMarkerType], "Slack's own delta is kept as it was");
	stored = Stored(capture, [capture richText], store);
	CHECK([RepresentationIn([capture items], FlycutWebCustomDataType) isEqualToData:slack] && !RepresentationIn([capture items], NSPasteboardTypeHTML)
		  && [Utf8(RepresentationIn([capture items], NSPasteboardTypeString)) isEqualToString:@"Intro:\na\nb"], "the Slack clipping stores Slack's flavors unchanged");
	pasted = PastedFromHistory(stored, store);
	CHECK([[pasted stringForType:NSPasteboardTypeString] isEqualToString:@"Intro:\n1. a\n   - b"] && [[pasted stringForType:NSPasteboardTypeHTML] rangeOfString:@"<li><strong>a</strong>"].location != NSNotFound,
		  "pasting it from history lays it out again");
	[pasted releaseGlobally];

	// A clipping stored with the rich formats before they stopped being stored pastes exactly as stored.
	NSPasteboard *old = [NSPasteboard pasteboardWithUniqueName];
	FlycutWriteRichMarkdown(source, old);
	FlycutPasteboardCapture *oldCapture = [FlycutPasteboardCapture captureFromPasteboardNamed:[old name] sizeLimit:1 << 20];
	[old releaseGlobally];
	stored = Stored(oldCapture, source, store);
	pasted = PastedFromHistory(stored, store);
	CHECK([[pasted dataForType:FlycutWebCustomDataType] isEqualToData:RepresentationIn([oldCapture items], FlycutWebCustomDataType)], "an old enriched clipping pastes as it was stored");
	[pasted releaseGlobally];

	NSArray *declined = @[
		@[@"plain prose", @[Item(@{NSPasteboardTypeString: @"Hello there,\nhow are you?"})]],
		@[@"concealed", @[Item(@{NSPasteboardTypeString: source, @"org.nspasteboard.ConcealedType": @""})]],
		@[@"transient", @[Item(@{NSPasteboardTypeString: source, @"org.nspasteboard.TransientType": @""})]],
		@[@"with an image", @[Item(@{NSPasteboardTypeString: source, NSPasteboardTypePNG: [NSData dataWithBytes:"\x89PNG" length:4]})]],
		@[@"two items", @[Item(@{NSPasteboardTypeString: source}), Item(@{NSPasteboardTypeString: source})]],
	];
	for ( NSArray *c in declined ) {
		FlycutPasteboardCapture *declinedCapture = CaptureOf([c lastObject], 1 << 20);
		CHECK(![declinedCapture prepareRichFormats], "left alone: %s", [[c firstObject] UTF8String]);
		if ( [[c firstObject] isEqualToString:@"concealed"] ) {
			FlycutClipping *concealed = Stored(declinedCapture, source, store);
			CHECK([[[[concealed items] firstObject] valueForKey:@"t"] containsObject:@"org.nspasteboard.ConcealedType"], "a concealed text clipping keeps its marker");
			NSPasteboard *out = [NSPasteboard pasteboardWithUniqueName];
			CHECK(FlycutWriteClippingItemsWithRichFormats(concealed, store, out) && ![out dataForType:FlycutWebCustomDataType] && ![out stringForType:NSPasteboardTypeHTML],
				  "a concealed clipping pastes from history without rich formats");
			[out releaseGlobally];
		}
	}
	NSString *bigHTML = [@"<p>" stringByPaddingToLength:4096 withString:@"x" startingAtIndex:0];
	FlycutPasteboardCapture *trimmed = CaptureOf(@[Item(@{NSPasteboardTypeString: source, NSPasteboardTypeHTML: bigHTML})], 1024);
	CHECK(![trimmed prepareRichFormats], "left alone: lost a representation to the size limit");

	NSPasteboard *paste = [NSPasteboard pasteboardWithUniqueName];
	CHECK(FlycutWriteRichMarkdown(source, paste), "pasting Markdown text writes rich formats");
	CHECK([[paste stringForType:NSPasteboardTypeString] isEqualToString:source] && [paste dataForType:FlycutWebCustomDataType] && [paste stringForType:NSPasteboardTypeHTML], "with the source as its plain text");
	CHECK(!FlycutWriteRichMarkdown(@"just words\nand more", paste), "plain text is not written as rich");
	[paste releaseGlobally];
	[[NSFileManager defaultManager] removeItemAtPath:storeDirectory error:NULL];
}

// A real Slack composer copy kept outside the repository: only its structure is checked and printed.
static void RealSlackCopy(NSString *path)
{
	NSArray *pairs = FlycutParseChromiumWebCustomData([NSData dataWithContentsOfFile:path]);
	CHECK(([Keys(pairs) isEqualToArray:@[@"public.utf8-plain-text", @"slack/texty"]]), "real Slack copy: two pairs");
	NSDictionary *delta = [NSJSONSerialization JSONObjectWithData:[[[pairs lastObject] lastObject] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
	NSString *markdown = FlycutSlackDeltaToMarkdown(delta);
	CHECK([FlycutSlackDeltaToMarkdown(FlycutMarkdownToSlackDelta(markdown)) isEqualToString:markdown], "real Slack copy: settles through Markdown");
	NSUInteger (^listLines)(NSDictionary *) = ^NSUInteger(NSDictionary *d) {
		NSUInteger count = 0;
		for ( NSDictionary *op in [d objectForKey:@"ops"] )
			count += [[op objectForKey:@"attributes"] objectForKey:@"list"] != nil ? [[op objectForKey:@"insert"] length] : 0;
		return count;
	};
	CHECK(listLines(FlycutMarkdownToSlackDelta(markdown)) == listLines(delta), "real Slack copy: %lu list lines kept", (unsigned long)listLines(delta));
	FlycutRichEnrichment *enrichment = FlycutEnrichFlavors(@"flat", nil, nil, [NSData dataWithContentsOfFile:path]);
	CHECK([[enrichment kind] isEqualToString:@"slack"] && [[enrichment text] length] > 0, "real Slack copy: enriched as a Slack copy");
}

// Universal Clipboard can deliver text that starts with a byte order mark; the clipping's text must not keep it,
// or the copy it relays doesn't match the copying machine's clipping.
static void CaptureWithoutByteOrderMark(void)
{
	NSString *text = @"copied on the other Mac";
	NSMutableData *utf16 = [NSMutableData dataWithBytes:"\xff\xfe" length:2];
	[utf16 appendData:[text dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
	NSPasteboardItem *item = [[[NSPasteboardItem alloc] init] autorelease];
	[item setData:utf16 forType:@"public.utf16-plain-text"];
	[item setData:[NSData data] forType:FlycutUniversalClipboardMarkerType];
	FlycutPasteboardCapture *capture = CaptureOf(@[item], 1 << 20);
	CHECK([[capture text] isEqualToString:text], "a relayed text's leading byte order mark is dropped");
	CHECK([capture relayed], "and the copy is known as relayed");
	item = [[[NSPasteboardItem alloc] init] autorelease];
	[item setString:[@"\uFEFF" stringByAppendingString:text] forType:NSPasteboardTypeString];
	CHECK([[CaptureOf(@[item], 1 << 20) text] isEqualToString:text], "also from UTF-8 text");
	item = [[[NSPasteboardItem alloc] init] autorelease];
	[item setString:[text stringByAppendingString:@"\uFEFF"] forType:NSPasteboardTypeString];
	CHECK([[CaptureOf(@[item], 1 << 20) text] hasSuffix:@"\uFEFF"], "only a leading one");
}

// Clearing the clipboard by copying empty text, as `pbcopy < /dev/null` does, isn't a copy of anything.
static void CaptureOfEmptyText(void)
{
	NSString *text = NSPasteboardTypeString, *other = @"com.example.shape";
	NSData *nothing = [NSData data];
	CHECK(!CaptureOf(@[Item(@{text: @""})], 1 << 20), "empty text is no copy");
	CHECK(!CaptureOf(@[Item(@{text: @"", @"public.utf16-plain-text": nothing})], 1 << 20), "nor in two encodings");
	CHECK((!CaptureOf(@[Item(@{text: @""}), Item(@{text: @""})], 1 << 20)), "nor as two items");
	CHECK((!CaptureOf(@[Item(@{text: @"", @"org.nspasteboard.ConcealedType": nothing})], 1 << 20)), "nor with a marker");

	CHECK([[CaptureOf(@[Item(@{text: @" \n"})], 1 << 20) text] isEqualToString:@" \n"], "white space is text");
	NSData *undecodable = [NSData dataWithBytes:"\xff\xfe\xff" length:3];
	CHECK(CaptureOf(@[Item(@{text: undecodable})], 1 << 20), "text that can't be read isn't empty");
	for ( NSDictionary *content in @[@{NSPasteboardTypePNG: undecodable}, @{NSPasteboardTypeFileURL: @"file:///tmp/a"}, @{other: @"shape"}, @{other: nothing}] ) {
		NSMutableDictionary *both = [NSMutableDictionary dictionaryWithObject:@"" forKey:text];
		[both addEntriesFromDictionary:content];
		FlycutPasteboardCapture *capture = CaptureOf(@[Item(both)], 1 << 20);
		CHECK(![capture text] && [[capture itemsDescription] length], "%s beside empty text is a copy", [[[content allKeys] firstObject] UTF8String]);
	}
	CHECK((CaptureOf(@[Item(@{text: @""}), Item(@{NSPasteboardTypeFileURL: @"file:///tmp/a"})], 1 << 20)), "so is a file in another item");
}

// Universal Clipboard can put a copy on the pasteboard whose data comes later, or never.
static void CaptureOfRelayedCopyWithoutData(void)
{
	NSString *text = NSPasteboardTypeString, *html = NSPasteboardTypeHTML, *png = NSPasteboardTypePNG;
	NSData *nothing = [NSData data];
	__block NSUInteger waits = 0;
	FlycutPasteboardCapture *(^capture)(NSArray *, void (^)(NSPasteboard *, NSUInteger)) = ^FlycutPasteboardCapture *(NSArray *types, void (^meanwhile)(NSPasteboard *, NSUInteger)) {
		waits = 0;
		NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
		[pasteboard declareTypes:types owner:nil];
		for ( NSString *type in types )
			[pasteboard setData:nothing forType:type];
		FlycutPasteboardCapture *result = [FlycutPasteboardCapture captureFromPasteboardNamed:[pasteboard name] sizeLimit:1 << 20 waitForRelayedData:^BOOL(NSUInteger readings) {
			waits++;
			if ( meanwhile )
				meanwhile(pasteboard, readings);
			return readings < 5;
		}];
		[pasteboard releaseGlobally];
		return result;
	};
	NSArray *relayed = @[FlycutUniversalClipboardMarkerType, text, html];

	CHECK(!capture(relayed, nil) && waits == 5, "a relayed copy whose data never comes is no copy, after %lu waits", (unsigned long)waits);
	CHECK((!capture(@[FlycutUniversalClipboardMarkerType, png], nil)), "nor is an image");
	CHECK(!capture(@[FlycutUniversalClipboardMarkerType], nil), "nor the marker alone");

	FlycutPasteboardCapture *late = capture(relayed, ^(NSPasteboard *pasteboard, NSUInteger readings) {
		if ( readings == 3 )
			[pasteboard setString:@"came late" forType:text];
	});
	CHECK([[late text] isEqualToString:@"came late"] && [late relayed] && waits == 3, "data that comes later is captured, and the reading stops, after %lu waits", (unsigned long)waits);

	CHECK(!capture(relayed, ^(NSPasteboard *pasteboard, NSUInteger readings) {
		if ( readings == 2 ) {
			[pasteboard clearContents];
			[pasteboard setString:@"another copy" forType:text];
		}
	}) && waits == 2, "another copy meanwhile isn't taken for this one, after %lu waits", (unsigned long)waits);

	CHECK(capture(@[text, html], nil) && !waits, "a copy made here is captured as before, without waiting");
	CHECK(!capture(@[text], nil) && !waits, "and its empty text isn't waited for");
}

int main(int argc, const char *argv[])
{
	@autoreleasepool {
		if ( argc < 2 ) {
			fprintf(stderr, "usage: rich-clipboard-qa <fixtures directory> [slack-custom.bin]\n");
			return 2;
		}
		fixturesDirectory = [NSString stringWithUTF8String:argv[1]];
		CHECK([Fixture(@"markdown") count] && [Fixture(@"enrich") count], "fixtures load");
		MarkdownFixtures();
		ConversionFixtures();
		EnrichFixtures();
		PickleRoundTrip();
		CaptureEnrichment();
		CaptureWithoutByteOrderMark();
		CaptureOfEmptyText();
		CaptureOfRelayedCopyWithoutData();
		if ( argc > 2 )
			RealSlackCopy([NSString stringWithUTF8String:argv[2]]);
		printf("%d failure%s\n", failures, failures == 1 ? "" : "s");
	}
	return failures ? 1 : 0;
}
