package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func relayedPut(id string, at int64, machine, contents string, ts int64, extra string) string {
	raw, _ := json.Marshal(contents)
	return fmt.Sprintf(`{"v":1,"op":"put","list":0,"id":%q,"at":%d,"m":%q,"rank":%d,"contents":%s,"ts":%d%s}`, id, at, machine, at, raw, ts, extra)
}

func pngItems(blob string, marker bool) string {
	flavors := `{"t":"public.png","b":"` + blob + `","n":70}`
	if marker {
		flavors += `,{"t":"com.apple.is-remote-clipboard","b":"` + strings.Repeat("e", 64) + `","n":0}`
	}
	return `,"described":true,"items":[[` + flavors + `]]`
}

// Two Macs: mac-a copies, Universal Clipboard hands each copy to mac-b, which records it too.
func writeRelayedPairs(t *testing.T, dir string) {
	t.Helper()
	image, other := strings.Repeat("1d", 32), strings.Repeat("77", 32)
	const relayed = `,"relayed":true`
	writeLog(t, dir, "mac-a",
		relayedPut("TEXT", 10, "mac-a", "shared words", 1000, ""),
		relayedPut("IMAGE", 20, "mac-a", "[image]", 2000, pngItems(image, false)),
		relayedPut("OLD", 30, "mac-a", "[image]", 3000, pngItems(other, false)))
	writeLog(t, dir, "mac-b",
		relayedPut("TEXT-COPY", 11, "mac-b", "\ufeffshared words", 1002, relayed),
		relayedPut("IMAGE-COPY", 21, "mac-b", "[image]", 2003, pngItems(image, true)+relayed),
		relayedPut("OLD-COPY", 31, "mac-b", "[image]", 3003, pngItems(other, true)), // before 1.9.8.7: the flavor only
		relayedPut("PHONE", 40, "mac-b", "from an iPhone", 4000, relayed),
		relayedPut("LATER", 50, "mac-b", "shared words", 1003+relayedCopySeconds+1, relayed),
		relayedPut("TYPED", 60, "mac-b", "shared words too", 1003, "")) // copied on mac-b itself
	writeLog(t, dir, "mac-c", relayedPut("PHONE-COPY", 41, "mac-c", "from an iPhone", 4001, relayed))
}

// Copies chained by less than relayedCopySeconds each must not reach further than that from the clipping shown.
func TestLookalikesOfHiddenCopiesStay(t *testing.T) {
	ts, dir := newTestServer(t)
	image := strings.Repeat("1d", 32)
	const relayed = `,"relayed":true`
	writeLog(t, dir, "mac-a", relayedPut("IMAGE", 10, "mac-a", "[image]", 1000, pngItems(image, false)),
		relayedPut("TEXT", 20, "mac-a", "shared words", 1000, ""))
	lookalikes := relayedPut("LATER", 12, "mac-b", "[image]", 1301, pngItems(image, true)+relayed) + "\n" +
		relayedPut("TYPED", 22, "mac-b", "shared words", 1301, relayed)
	writeLog(t, dir, "mac-b", relayedPut("IMAGE-COPY", 11, "mac-b", "[image]", 1003, pngItems(image, true)+relayed),
		relayedPut("TEXT-COPY", 21, "mac-b", "shared words", 1003, relayed), lookalikes)
	b := &browser{t: t, ts: ts}
	b.admit()
	if got := ids(webList(t, b, "list=0")); got != "TEXT,IMAGE,LATER,TYPED" {
		t.Fatalf("list: %s", got)
	}
	if _, body := b.do("POST", "/web/api/purge", `{"clippings":[{"list":0,"id":"IMAGE"},{"list":0,"id":"TEXT"}]}`, page); body != `{"purged":4}`+"\n" {
		t.Fatalf("purge: %s", body)
	}
	if left := readLog(t, dir, "mac-b"); left != lookalikes+"\n" {
		t.Fatalf("only the lookalikes stay, unchanged: %s", left)
	}
}

func ids(items map[string]webListItem) string {
	var out []string
	for _, id := range []string{"TEXT", "TEXT-COPY", "IMAGE", "IMAGE-COPY", "OLD", "OLD-COPY", "PHONE", "PHONE-COPY", "LATER", "TYPED"} {
		if _, ok := items[id]; ok {
			out = append(out, id)
		}
	}
	return strings.Join(out, ",")
}

func readLog(t *testing.T, dir, machine string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, machine+".jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestRelayedCopiesShownOnce(t *testing.T) {
	ts, dir := newTestServer(t)
	writeRelayedPairs(t, dir)
	before := readLog(t, dir, "mac-a") + readLog(t, dir, "mac-b") + readLog(t, dir, "mac-c")
	b := &browser{t: t, ts: ts}
	b.admit()
	if got := ids(webList(t, b, "list=0")); got != "TEXT,IMAGE,OLD,PHONE,LATER,TYPED" {
		t.Fatalf("list: %s", got)
	}
	if got := ids(webList(t, b, "list=0&q=shared")); got != "TEXT,LATER,TYPED" {
		t.Fatalf("search: %s", got)
	}
	get := func(path string) (*http.Response, string) { return do(t, ts, "GET", path, "", nil) }
	if got := eventIDs(t, archiveSearch(t, get, "q=shared")); strings.Contains(got, "TEXT-COPY") || !strings.Contains(got, "TEXT") {
		t.Fatalf("archive search: %s", got)
	}
	// The page isn't offered the hidden copy, which it covers anyway; a client, which may still list it, is.
	decode := relatedDecoder(t)
	if r := decode(b.do("POST", "/web/api/related", `{"list":0,"id":"PHONE"}`, page)); r.Equal.Count != 0 {
		t.Fatalf("web related: %+v", r.Equal)
	}
	if r := decode(do(t, ts, "POST", "/v1/archive/related", `{"list":0,"id":"PHONE"}`, nil)); r.Equal.Count != 1 {
		t.Fatalf("client related: %+v", r.Equal)
	}
	if after := readLog(t, dir, "mac-a") + readLog(t, dir, "mac-b") + readLog(t, dir, "mac-c"); after != before {
		t.Fatal("showing the history changed a log")
	}
}

func TestRelayedCopiesSwitch(t *testing.T) {
	dir := t.TempDir()
	writeRelayedPairs(t, dir)
	ts := httptest.NewServer(&server{dir: dir, token: []byte(testToken), showRelayedCopies: true})
	defer ts.Close()
	b := &browser{t: t, ts: ts}
	b.admit()
	if got := len(webList(t, b, "list=0")); got != 10 {
		t.Fatalf("with merging off every copy is listed: %d", got)
	}
	b.do("POST", "/web/api/purge", `{"clippings":[{"list":0,"id":"IMAGE"}]}`, page)
	if !strings.Contains(readLog(t, dir, "mac-b"), "IMAGE-COPY") {
		t.Fatal("removing one of two listed entries took the other")
	}
}

func TestRemovingCoversHiddenCopies(t *testing.T) {
	ts, dir := newTestServer(t)
	writeRelayedPairs(t, dir)
	b := &browser{t: t, ts: ts}
	b.admit()
	if resp, body := b.do("POST", "/web/api/purge", `{"clippings":[{"list":0,"id":"IMAGE"},{"list":0,"id":"TEXT"}]}`, page); resp.StatusCode != 200 {
		t.Fatalf("purge: %d %s", resp.StatusCode, body)
	}
	if got := ids(webList(t, b, "list=0")); got != "OLD,PHONE,LATER,TYPED" {
		t.Fatalf("after removing: %s", got)
	}
	if left := readLog(t, dir, "mac-b"); strings.Contains(left, "IMAGE-COPY") || strings.Contains(left, "TEXT-COPY") || !strings.Contains(left, "OLD-COPY") {
		t.Fatalf("mac-b's log after removing: %s", left)
	}
}

func TestClassifyingCoversHiddenCopies(t *testing.T) {
	ts, dir := newTestServer(t)
	writeRelayedPairs(t, dir)
	b := &browser{t: t, ts: ts}
	b.admit()
	s := newSealer(testToken)
	cid, copyCID := s.cid("shared words"), s.cid("\ufeffshared words")
	if cid == copyCID {
		t.Fatal("the byte order mark is part of the content id")
	}
	if resp, body := b.do("POST", "/web/api/classify", `{"cids":["`+cid+`"],"cls":"credential"}`, page); resp.StatusCode != 200 || body != `{"classified":2}`+"\n" {
		t.Fatalf("classify: %d %s", resp.StatusCode, body)
	}
	if web := readLog(t, dir, webMachine); !strings.Contains(web, cid) || !strings.Contains(web, copyCID) {
		t.Fatalf("both texts are classified: %s", web)
	}
}
