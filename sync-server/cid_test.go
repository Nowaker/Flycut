package main

import (
	"encoding/hex"
	"encoding/json"
	"flag"
	"os"
	"testing"
)

var updateVectors = flag.Bool("update-cid-vectors", false, "rewrite testdata/cid-vectors.json from the current implementation")

type cidVectors struct {
	Comment string `json:"comment"`
	Token   string `json:"token"`
	MacHalf string `json:"macHalf"`
	Cases   []struct {
		Text    string `json:"text"`
		Trimmed string `json:"trimmed"`
		CID     string `json:"cid"`
	} `json:"cases"`
}

// The texts of testdata/cid-vectors.json: plain, whitespace of every kind around it, characters that look
// like whitespace but aren't White_Space (zero-width space, BOM, Mongolian vowel separator, U+001C), inner
// whitespace that stays, empty results, and non-ASCII text.
var cidTexts = []string{
	"hello",
	"  hello  ",
	"\t\n\v\f\rhello\r\n",
	"\u0085\u00a0\u1680hello\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a",
	"\u2028\u2029\u202f\u205f\u3000hello\u3000",
	"\u200bhello\u200b",
	"\ufeffhello",
	"\u180ehello",
	"\u001chello",
	"multi\nline\n  inner\u00a0 space ",
	"",
	" \t\n\u3000\u00a0",
	"Za\u017c\u00f3\u0142\u0107 g\u0119\u015bl\u0105 ja\u017a\u0144",
	" \U0001f511 key \U0001f511 ",
	"correct horse battery staple",
}

func TestCIDVectors(t *testing.T) {
	const path = "testdata/cid-vectors.json"
	if *updateVectors {
		const token = "flycut-cid-vectors-token-0123456789"
		s := newSealer(token)
		v := cidVectors{Comment: "cid = lowercase hex HMAC-SHA256(macKey, \"flycut-cid-v1\" || UTF-8(trim(text))); macHalf is the MAC half of FlycutSyncCrypto's key derivation from token; trim removes leading and trailing Unicode White_Space. Regenerate with: go test -run TestCIDVectors -update-cid-vectors",
			Token: token, MacHalf: hex.EncodeToString(s.macKey)}
		for _, text := range cidTexts {
			v.Cases = append(v.Cases, struct {
				Text    string `json:"text"`
				Trimmed string `json:"trimmed"`
				CID     string `json:"cid"`
			}{text, trimWhiteSpace(text), s.cid(text)})
		}
		raw, _ := json.MarshalIndent(v, "", "  ")
		os.MkdirAll("testdata", 0o755)
		if err := os.WriteFile(path, append(raw, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var v cidVectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	s := newSealer(v.Token)
	if hex.EncodeToString(s.macKey) != v.MacHalf {
		t.Fatalf("mac key: %x", s.macKey)
	}
	if len(v.Cases) < len(cidTexts) {
		t.Fatalf("%d cases", len(v.Cases))
	}
	for _, c := range v.Cases {
		if got := trimWhiteSpace(c.Text); got != c.Trimmed {
			t.Errorf("trim %q: got %q, want %q", c.Text, got, c.Trimmed)
		}
		if got := s.cid(c.Text); got != c.CID || !cidName.MatchString(got) {
			t.Errorf("cid %q: got %s, want %s", c.Text, got, c.CID)
		}
	}
	// Whitespace around a text doesn't change its id; anything else does.
	if s.cid(" a b\n") != s.cid("a b") || s.cid("a  b") == s.cid("a b") || s.cid("\u200ba") == s.cid("a") {
		t.Fatal("trimming")
	}
}
