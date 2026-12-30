package main

import (
	"net/http"
	"strings"
	"testing"
)

func TestRecognizedTextWithoutHeading(t *testing.T) {
	ts, dir := newTestServer(t)
	const label, heading, marked = "[image: PNG, 2×2, 70 bytes]", "\n\nImage transcription:\n", `,"recognizedText":true`
	items := strings.Replace(pngItems(strings.Repeat("1d", 32), false), `,"described":true`, "", 1)
	relayed := strings.Replace(pngItems(strings.Repeat("77", 32), true), `,"described":true`, "", 1)
	writeLog(t, dir, "mac-a",
		relayedPut("OLD", 10, "mac-a", label+heading+"walnut words", 1000, items+marked),
		relayedPut("TWICE", 20, "mac-a", label+heading+"maple words"+heading+"maple words", 2000, items+marked),
		relayedPut("CAPTION", 30, "mac-a", "my caption"+heading+"birch words", 3000, items+marked),
		relayedPut("EMPTY", 40, "mac-a", label+heading, 4000, items+marked),
		relayedPut("NEW", 50, "mac-a", "cedar words", 5000, items+marked+`,"itemsLabel":"`+label+`"`),
		relayedPut("BROWSER", 55, "mac-a", "\ufffc"+heading+"aspen words", 5500, items+marked),
		relayedPut("PASTED", 60, "mac-a", label+heading+"copied by hand", 6000, ""),
		relayedPut("PHONE", 70, "mac-a", label+heading+"willow words", 7000, relayed))
	index, err := (&server{dir: dir, token: []byte(testToken)}).web().currentIndex()
	if err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string][3]string{
		"OLD": {"walnut words", label}, "TWICE": {"maple words", label}, "CAPTION": {"my caption", ""},
		"EMPTY": {label, "", "described"}, "NEW": {"cedar words", label},
		"BROWSER": {"aspen words", ""},
		"PASTED":  {label + heading + "copied by hand", ""}, "PHONE": {"willow words", label},
	} {
		c := index.byKey[clipKey(0, id)]
		if c == nil || c.text != want[0] || c.Label != want[1] || c.Described != (want[2] != "") {
			t.Errorf("%s: %+v", id, c)
		}
		if c != nil && !c.Described && c.cid != index.sealer.cid(want[0]) {
			t.Errorf("%s: the content id isn't the text's", id)
		}
	}
	get := func(path string) (*http.Response, string) { return do(t, ts, "GET", path, "", nil) }
	if ids := eventIDs(t, archiveSearch(t, get, "q=walnut+png")); ids != "OLD" {
		t.Errorf("text and label are searched: %q", ids)
	}
	if ids := eventIDs(t, archiveSearch(t, get, "q=birch")); ids != "" {
		t.Errorf("a caption's image text: %q", ids)
	}
	b := &browser{t: t, ts: ts}
	b.admit()
	if _, body := b.do("GET", "/web/api/clippings?list=0&q=walnut", "", nil); !strings.Contains(body, `"title":"walnut words"`) || !strings.Contains(body, `"label":"`+label) {
		t.Errorf("web list: %s", body)
	}
}
