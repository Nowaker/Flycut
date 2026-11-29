package main

// A clipping's content id names its text without telling it: lowercase hex HMAC-SHA256 with the sealing MAC
// key over "flycut-cid-v1" and the text, trimmed of leading and trailing Unicode White_Space. Equal texts
// (as far as whitespace around them goes) have equal ids on every machine holding the token, so a
// classification ("class" events) follows the text wherever it was copied. testdata/cid-vectors.json has
// the vectors every client reproduces.

import (
	"encoding/hex"
	"regexp"
	"strings"
)

var cidName = regexp.MustCompile(`^[0-9a-f]{64}$`)

// The Unicode White_Space property, spelled out so every client trims exactly the same characters.
func whiteSpace(r rune) bool {
	switch {
	case r >= 0x09 && r <= 0x0d, r == 0x20, r == 0x85, r == 0xa0, r == 0x1680, r >= 0x2000 && r <= 0x200a,
		r == 0x2028, r == 0x2029, r == 0x202f, r == 0x205f, r == 0x3000:
		return true
	}
	return false
}

func trimWhiteSpace(text string) string {
	return strings.TrimFunc(text, whiteSpace)
}

func (s *sealer) cid(text string) string {
	return hex.EncodeToString(hmacSHA256(s.macKey, []byte("flycut-cid-v1"+trimWhiteSpace(text))))
}
