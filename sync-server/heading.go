package main

// Text a Mac reads from an image becomes the clipping's contents, marked "recognizedText", with "itemsLabel" saying
// what the image is. FlyCut before 1.9.8.11 kept both in the contents: the label, a heading, then the text. Such lines
// stay in the logs, and what they say is taken apart here, as FlycutClipping -removeRecognizedTextHeading does on
// the Macs. The same goes for the copy of such a clipping that Universal Clipboard brought to another Mac; anywhere
// else, the same words are what the user copied.

import (
	"regexp"
	"strings"
)

var (
	recognizedTextHeading = regexp.MustCompile(`\n\n(?:Image|Video) transcription:\n`)
	itemsLabel            = regexp.MustCompile(`^\[[a-z]+: [^\]\n]+\](?: \[[a-z]+: [^\]\n]+\])*$`)
)

func (c *clipContent) hasImage() bool {
	for _, item := range c.Items {
		for _, r := range item {
			if isImageType(r.T) || r.T == "public.tiff" || r.T == "public.heic" {
				return true
			}
		}
	}
	return false
}

func (c *clipContent) removeRecognizedTextHeading(marked bool) {
	heading := recognizedTextHeading.FindStringIndex(c.text)
	if heading == nil {
		return
	}
	before, text := c.text[:heading[0]], c.text[heading[1]:]
	// Before 1.9.8.12 the text of a browser's Copy Image was U+FFFC, the character that stands for the picture.
	placeholder := before == "\ufffc"
	labelled := placeholder || itemsLabel.MatchString(before)
	if !labelled && !marked {
		return
	}
	// A copy that already had the heading was read again. Recognized text has no blank lines, so this is ours too.
	text, _, _ = strings.Cut(text, "\n\nImage transcription:\n")
	if labelled && strings.TrimSpace(text) != "" {
		c.text = text
		if !placeholder {
			c.Label = before
		}
		return
	}
	// Copied with text of its own, which is what it pastes; or nothing was read.
	c.text, c.Described = before, labelled
}
