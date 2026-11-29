package main

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

var page = map[string]string{"X-Flycut": "1"}

func writeLog(t *testing.T, dir, machine string, events ...string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, machine+".jsonl"), []byte(strings.Join(events, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
}

func put(list int, id string, at int64, machine, contents string, ts int64) string {
	raw, _ := json.Marshal(contents)
	return fmt.Sprintf(`{"v":1,"op":"put","list":%d,"id":%q,"at":%d,"m":%q,"rank":%d,"contents":%s,"ts":%d}`, list, id, at, machine, at, raw, ts)
}

func class(cid, cls string, at int64, machine string) string {
	return fmt.Sprintf(`{"v":1,"op":"class","cid":%q,"cls":%q,"at":%d,"m":%q}`, cid, cls, at, machine)
}

func purge(list int, id string, at int64, machine string) string {
	return fmt.Sprintf(`{"v":1,"op":"purge","list":%d,"id":%q,"at":%d,"m":%q}`, list, id, at, machine)
}

func webList(t *testing.T, b *browser, query string) map[string]webListItem {
	t.Helper()
	_, body := b.do("GET", "/web/api/clippings?"+query, "", nil)
	var data struct{ Clippings []webListItem }
	if err := json.Unmarshal([]byte(body), &data); err != nil {
		t.Fatalf("%s: %v", body, err)
	}
	items := map[string]webListItem{}
	for _, c := range data.Clippings {
		items[c.ID] = c
	}
	return items
}

func TestClassPrecedence(t *testing.T) {
	ts, dir := newTestServer(t)
	s := newSealer(testToken)
	nonce := make([]byte, 16)
	rand.Read(nonce)
	plainText, sealedText := "plain text that is a password", webSecret
	plainCID, sealedCID := s.cid(plainText), s.cid(sealedText)
	sealedPut := `{"v":1,"op":"put","list":0,"id":"S","at":2,"m":"mac-a","rank":2,"enc":"` + s.seal(sealedText, nonce) + `","ts":0}`
	writeLog(t, dir, "mac-a", put(0, "P", 1, "mac-a", "  "+plainText+"\n", 0), sealedPut,
		class(plainCID, "plain", 10, "mac-a"),
		class(sealedCID, "credential", 10, "mac-a"),
		class("NOT-A-CID", "credential", 99, "mac-a"),
		class(plainCID, "secret", 99, "mac-a"))
	writeLog(t, dir, "pc-b",
		put(1, "PF", 3, "pc-b", plainText, 0),
		class(plainCID, "credential", 10, "pc-b"),   // same time, greater machine: wins over mac-a's plain
		class(sealedCID, "plain", 11, "pc-b"),       // newer: the sealed one reads as plain
		class(sealedCID, "credential", 9, "zz-old")) // older, whatever the machine
	b := &browser{t: t, ts: ts}
	b.admit()

	items := webList(t, b, "list=0")
	if p := items["P"]; !p.Credential || p.Title != "" || p.CID != plainCID {
		t.Fatalf("classified credential: %+v", p)
	}
	if fav := webList(t, b, "list=1")["PF"]; !fav.Credential {
		t.Fatalf("a class is not list-specific: %+v", fav)
	}
	if sc := items["S"]; sc.Credential || sc.Title != webSecret {
		t.Fatalf("classified plain: %+v", sc)
	}
	if _, body := b.do("GET", "/web/api/clipping?list=0&id=P", "", nil); strings.Contains(body, "password") {
		t.Fatalf("credential detail carries text: %s", body)
	}
	if _, body := b.do("GET", "/web/api/clippings?list=0&q=password", "", nil); strings.Contains(body, `"P"`) {
		t.Fatal("search looks inside a classified credential")
	}
	if _, body := b.do("GET", "/web/api/clippings?list=0&q=Q7xLm2", "", nil); !strings.Contains(body, `"id":"S"`) {
		t.Fatal("a plain-classified sealed clipping is searchable")
	}
	if _, body := b.do("POST", "/web/api/reveal", `{"list":0,"id":"P"}`, page); body != `{"text":"  `+plainText+`\n"}`+"\n" {
		t.Fatalf("reveal of a classified credential: %s", body)
	}

	get := func(path string) (*http.Response, string) { return do(t, ts, "GET", path, "", nil) }
	if got := eventIDs(t, archiveSearch(t, get, "q=password")); got != "" {
		t.Fatalf("archive searched a classified credential: %s", got)
	}
	if got := eventIDs(t, archiveSearch(t, get, "q="+url.QueryEscape("Q7xLm2"))); got != "S" {
		t.Fatalf("archive search of a plain-classified sealed clipping: %s", got)
	}
}

func TestPurgeInIndex(t *testing.T) {
	ts, dir := newTestServer(t)
	writeLog(t, dir, "mac-a",
		put(0, "X", 100, "mac-a", "purged one", 0),
		put(0, "Y", 100, "mac-a", "same time as its purge", 0),
		put(0, "Z", 100, "mac-a", "copied again after the purge", 0),
		put(1, "X", 100, "mac-a", "the favorite with that id stays", 0))
	writeLog(t, dir, "aaa-b", // sorts before mac-a: a purge at the same time still wins
		purge(0, "X", 200, "aaa-b"), purge(0, "Y", 100, "aaa-b"), purge(0, "Z", 50, "aaa-b"))
	b := &browser{t: t, ts: ts}
	b.admit()
	items := webList(t, b, "list=0")
	if _, ok := items["X"]; ok || len(items) != 1 || items["Z"].ID != "Z" {
		t.Fatalf("purges: %v", items)
	}
	if _, ok := webList(t, b, "list=1")["X"]; !ok {
		t.Fatal("a purge names its list")
	}
	get := func(path string) (*http.Response, string) { return do(t, ts, "GET", path, "", nil) }
	if got := eventIDs(t, archiveSearch(t, get, "")); got != "Z" {
		t.Fatalf("archive: %s", got)
	}
}

func blobExists(dir, machine, address string) bool {
	_, err := os.Stat(filepath.Join(dir, "blobs", machine, address))
	return err == nil
}

func TestScrubOnWrite(t *testing.T) {
	ts, dir := newTestServer(t)
	shared, only, fresh := []byte("shared blob"), []byte("only the purged clipping"), []byte("uploaded for a line on its way")
	os.MkdirAll(filepath.Join(dir, "blobs", "linux-b"), 0o700)
	for _, data := range [][]byte{shared, only, fresh} {
		os.WriteFile(filepath.Join(dir, "blobs", "linux-b", address(string(data))), data, 0o600)
	}
	withItems := func(line string, blobs ...[]byte) string {
		var reps []string
		for _, b := range blobs {
			reps = append(reps, fmt.Sprintf(`[{"t":"public.png","b":"%s","n":%d}]`, address(string(b)), len(b)))
		}
		return strings.TrimSuffix(line, "}") + `,"items":[` + strings.Join(reps, ",") + `]}`
	}
	other := []string{
		withItems(put(0, "X", 100, "linux-b", "to purge", 0), shared, only),
		`{"v":1,"op":"del","list":0,"id":"X","at":150,"m":"linux-b"}`,
		withItems(put(0, "KEEP", 120, "linux-b", "stays", 0), shared),
		put(0, "X", 900, "linux-b", "copied again later", 0),
		put(1, "X", 100, "linux-b", "other list", 0),
		purge(0, "OLD", 10, "linux-b"),
	}
	writeLog(t, dir, "linux-b", other...)
	own := put(0, "X", 100, "mac-a", "the purger's own copy", 0)
	writeLog(t, dir, "mac-a", own)
	purgeLine := purge(0, "X", 200, "mac-a") + "\n"
	size := fmt.Sprint(len(own) + 1)
	if resp, _ := do(t, ts, "POST", "/v1/logs/mac-a", purgeLine, map[string]string{"X-Log-Offset": size}); resp.StatusCode != http.StatusNoContent {
		t.Fatalf("append: %d", resp.StatusCode)
	}
	got, _ := os.ReadFile(filepath.Join(dir, "linux-b.jsonl"))
	want := strings.Join([]string{other[2], other[3], other[4], other[5]}, "\n") + "\n"
	if string(got) != want {
		t.Fatalf("scrubbed log:\n%s\nwant:\n%s", got, want)
	}
	if ownLog, _ := os.ReadFile(filepath.Join(dir, "mac-a.jsonl")); string(ownLog) != own+"\n"+purgeLine {
		t.Fatalf("the writer's own log is its own business: %s", ownLog)
	}
	if !blobExists(dir, "linux-b", address(string(shared))) || blobExists(dir, "linux-b", address(string(only))) ||
		!blobExists(dir, "linux-b", address(string(fresh))) {
		t.Fatal("blobs: only what the purged lines alone referred to goes, at once")
	}
	if info, _ := os.Stat(filepath.Join(dir, "linux-b.jsonl")); info.Mode().Perm() != 0o600 {
		t.Fatalf("mode %o", info.Mode().Perm())
	}

	// A replaced log brings its purges too; purge lines themselves are never scrubbed.
	writeLog(t, dir, "linux-b", put(0, "KEEP", 120, "linux-b", "stays", 0), purge(0, "KEEP", 5, "linux-b"))
	if resp, _ := do(t, ts, "PUT", "/v1/logs/mac-a", purge(0, "KEEP", 500, "mac-a")+"\n", nil); resp.StatusCode != http.StatusNoContent {
		t.Fatalf("replace: %d", resp.StatusCode)
	}
	if got, _ := os.ReadFile(filepath.Join(dir, "linux-b.jsonl")); string(got) != purge(0, "KEEP", 5, "linux-b")+"\n" {
		t.Fatalf("after a replace with a purge: %s", got)
	}
}

type relatedResult struct {
	Target struct {
		CID        string
		Length     int
		Credential bool
	}
	Equal struct {
		Count       int
		First, Last int64
		Clippings   []equalClipping
	}
	Containing []struct {
		CID         string
		Text        *string
		Length      int
		Credential  bool
		Count       int
		First, Last int64
		Clippings   []clipRef
	}
}

func relatedDecoder(t *testing.T) func(*http.Response, string) relatedResult {
	return func(resp *http.Response, body string) relatedResult {
		t.Helper()
		return decodeRelated(t, resp, body)
	}
}

func decodeRelated(t *testing.T, resp *http.Response, body string) relatedResult {
	t.Helper()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("related: %d %s", resp.StatusCode, body)
	}
	var r relatedResult
	if err := json.Unmarshal([]byte(body), &r); err != nil {
		t.Fatal(err)
	}
	return r
}

func TestRelated(t *testing.T) {
	ts, dir := newTestServer(t)
	s := newSealer(testToken)
	nonce := make([]byte, 16)
	rand.Read(nonce)
	key := "hunter2-key"
	writeLog(t, dir, "mac-a",
		put(0, "T", 10, "mac-a", key, 1000),
		put(0, "E1", 11, "mac-a", "  "+key+"\n", 1100),
		put(1, "E2", 12, "mac-a", key, 900),
		put(0, "C1", 13, "mac-a", "export KEY="+key, 1200),
		put(0, "C2", 14, "mac-a", "export KEY="+key+"  ", 1300), // same trimmed text: same group
		`{"v":1,"op":"put","list":0,"id":"C3","at":15,"m":"mac-a","rank":15,"enc":"`+s.seal("token "+key+" sealed", nonce)+`","ts":1500}`,
		put(0, "C4", 16, "mac-a", "Hunter2-KEY uppercase is another text", 1600),
		`{"v":1,"op":"put","list":0,"id":"D","at":17,"m":"mac-a","rank":17,"contents":"[image `+key+`]","described":true,"ts":1700}`,
		put(0, "GONE", 18, "mac-a", key, 1800),
		purge(0, "GONE", 18, "mac-a"))
	writeLog(t, dir, "linux-b", put(0, "E3", 20, "linux-b", key, 800), put(0, "C5", 21, "linux-b", "a "+key+" b", 2100))
	b := &browser{t: t, ts: ts}
	b.admit()
	decode := relatedDecoder(t)

	r := decode(do(t, ts, "POST", "/v1/archive/related", `{"list":0,"id":"T"}`, nil))
	if r.Target.CID != s.cid(key) || r.Target.Length != len(key) || r.Target.Credential {
		t.Fatalf("target: %+v", r.Target)
	}
	var equal []string
	for _, c := range r.Equal.Clippings {
		equal = append(equal, fmt.Sprintf("%d/%s@%s", c.List, c.ID, c.M))
	}
	if strings.Join(equal, ",") != "0/E1@mac-a,1/E2@mac-a,0/E3@linux-b" || r.Equal.Count != 3 || r.Equal.First != 800 || r.Equal.Last != 1100 {
		t.Fatalf("equal: %v %+v", equal, r.Equal)
	}
	var groups []string
	for _, g := range r.Containing {
		groups = append(groups, fmt.Sprintf("%s:%d:%d-%d", *g.Text, g.Count, g.First, g.Last))
	}
	if strings.Join(groups, "|") != "a "+key+" b:1:2100-2100|token "+key+" sealed:1:1500-1500|export KEY="+key+":2:1200-1300" {
		t.Fatalf("containing, newest first, one group per trimmed text: %v", groups)
	}
	if !r.Containing[1].Credential || r.Containing[2].Credential || r.Containing[2].CID != s.cid("export KEY="+key) {
		t.Fatalf("groups: %+v", r.Containing)
	}

	// The web answer leaves the credential's text out and gives its length.
	webR := decode(b.do("POST", "/web/api/related", `{"list":0,"id":"T"}`, page))
	if webR.Containing[1].Text != nil || webR.Containing[1].Length != len("token "+key+" sealed") || webR.Containing[0].Text == nil {
		t.Fatalf("web groups: %+v", webR.Containing)
	}
	if _, body := b.do("POST", "/web/api/related", `{"list":0,"id":"T"}`, page); strings.Contains(body, "sealed") {
		t.Fatal("the web answer carries a credential")
	}

	// By text; short texts get no containing groups.
	byText := decode(do(t, ts, "POST", "/v1/archive/related", `{"text":" `+key+` "}`, nil))
	if byText.Equal.Count != 4 || len(byText.Containing) != 3 {
		t.Fatalf("by text: %+v", byText)
	}
	short := decode(do(t, ts, "POST", "/v1/archive/related", `{"text":"KEY="}`, nil))
	if short.Equal.Count != 0 || len(short.Containing) != 0 {
		t.Fatalf("short: %+v", short)
	}
	described := decode(do(t, ts, "POST", "/v1/archive/related", `{"list":0,"id":"D"}`, nil))
	if described.Target.CID != "" || described.Equal.Count != 0 || len(described.Containing) != 0 {
		t.Fatalf("described: %+v", described)
	}
	for body, status := range map[string]int{`{"list":0,"id":"NOPE"}`: 404, `{"list":0,"id":"GONE"}`: 404, `{}`: 400, `nope`: 400} {
		if resp, _ := do(t, ts, "POST", "/v1/archive/related", body, nil); resp.StatusCode != status {
			t.Errorf("%s: %d", body, resp.StatusCode)
		}
	}

	// At most 200 groups, the newest.
	f, _ := os.OpenFile(filepath.Join(dir, "linux-b.jsonl"), os.O_APPEND|os.O_WRONLY, 0)
	for i := 0; i < 250; i++ {
		f.WriteString(put(0, fmt.Sprintf("V%d", i), int64(100+i), "linux-b", fmt.Sprintf("%s variant %d", key, i), int64(10000+i)) + "\n")
	}
	f.Close()
	many := decode(do(t, ts, "POST", "/v1/archive/related", `{"list":0,"id":"T"}`, nil))
	if len(many.Containing) != relatedMaxGroups || *many.Containing[0].Text != key+" variant 249" {
		t.Fatalf("cap: %d", len(many.Containing))
	}
}

func readEvents(t *testing.T, path string) []map[string]any {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var events []map[string]any
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		var e map[string]any
		json.Unmarshal(scanner.Bytes(), &e)
		events = append(events, e)
	}
	return events
}

func TestWebClassifyAndPurge(t *testing.T) {
	ts, dir := newTestServer(t)
	s := newSealer(testToken)
	future := time.Now().Add(time.Hour).UnixMilli()
	writeLog(t, dir, "mac-a", put(0, "A", 1, "mac-a", "first text", 0), put(0, "B", future, "mac-a", "ahead of the clock", 0),
		put(0, "C", 3, "mac-a", "stays", 0))
	b := &browser{t: t, ts: ts}
	b.admit()

	cid := s.cid("first text")
	if resp, body := b.do("POST", "/web/api/classify", `{"cids":["`+cid+`","`+cid+`"],"cls":"credential"}`, page); resp.StatusCode != 200 || body != `{"classified":1}`+"\n" {
		t.Fatalf("classify: %d %s", resp.StatusCode, body)
	}
	if !webList(t, b, "list=0")["A"].Credential {
		t.Fatal("classified from the web")
	}
	events := readEvents(t, filepath.Join(dir, webMachine+".jsonl"))
	if len(events) != 1 || events[0]["op"] != "class" || events[0]["cid"] != cid || events[0]["m"] != webMachine || events[0]["cls"] != "credential" {
		t.Fatalf("web log: %v", events)
	}
	for _, body := range []string{`{"cids":["xyz"],"cls":"credential"}`, `{"cids":["` + cid + `"],"cls":"secret"}`, `{"cids":[],"cls":"plain"}`} {
		if resp, _ := b.do("POST", "/web/api/classify", body, page); resp.StatusCode != http.StatusBadRequest {
			t.Errorf("%s: %d", body, resp.StatusCode)
		}
	}

	if resp, body := b.do("POST", "/web/api/purge", `{"clippings":[{"list":0,"id":"A"},{"list":0,"id":"B"}]}`, page); resp.StatusCode != 200 || body != `{"purged":2}`+"\n" {
		t.Fatalf("purge: %d %s", resp.StatusCode, body)
	}
	if items := webList(t, b, "list=0"); len(items) != 1 || items["C"].ID != "C" {
		t.Fatalf("after the purge: %v", items)
	}
	if got, _ := os.ReadFile(filepath.Join(dir, "mac-a.jsonl")); string(got) != put(0, "C", 3, "mac-a", "stays", 0)+"\n" {
		t.Fatalf("scrubbed by the web purge: %s", got)
	}
	events = readEvents(t, filepath.Join(dir, webMachine+".jsonl"))
	if len(events) != 3 || events[2]["op"] != "purge" || events[2]["id"] != "B" || int64(events[2]["at"].(float64)) < future {
		t.Fatalf("purge events: %v", events)
	}
	if resp, _ := b.do("POST", "/web/api/purge", `{"clippings":[{"list":3,"id":"A"}]}`, page); resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("bad list: %d", resp.StatusCode)
	}
}

func TestManageAuth(t *testing.T) {
	ts, dir := newTestServer(t)
	writeLog(t, dir, "mac-a", put(0, "A", 1, "mac-a", "some text here", 0))
	before, _ := os.ReadFile(filepath.Join(dir, "mac-a.jsonl"))
	bodies := map[string]string{
		"/web/api/related":  `{"list":0,"id":"A"}`,
		"/web/api/classify": `{"cids":["` + newSealer(testToken).cid("some text here") + `"],"cls":"credential"}`,
		"/web/api/purge":    `{"clippings":[{"list":0,"id":"A"}]}`,
	}
	b := &browser{t: t, ts: ts}
	b.admit()
	for path, body := range bodies {
		if resp, _ := (&browser{t: t, ts: ts}).do("POST", path, body, page); resp.StatusCode != http.StatusUnauthorized {
			t.Errorf("%s signed out: %d", path, resp.StatusCode)
		}
		if resp, _ := do(t, ts, "POST", path, body, page); resp.StatusCode != http.StatusUnauthorized {
			t.Errorf("%s with the token only: %d", path, resp.StatusCode)
		}
		if resp, _ := b.do("POST", path, body, nil); resp.StatusCode != http.StatusForbidden {
			t.Errorf("%s without the page's header: %d", path, resp.StatusCode)
		}
		if resp, _ := b.do("POST", path, body, map[string]string{"X-Flycut": "1", "Origin": "https://evil.example"}); resp.StatusCode != http.StatusForbidden {
			t.Errorf("%s cross-site: %d", path, resp.StatusCode)
		}
		if resp, _ := b.do("GET", path+"?list=0&id=A", "", page); resp.StatusCode != http.StatusForbidden {
			t.Errorf("%s by GET: %d", path, resp.StatusCode)
		}
	}
	if _, err := os.Stat(filepath.Join(dir, webMachine+".jsonl")); err == nil {
		t.Fatal("a refused request wrote events")
	}
	if after, _ := os.ReadFile(filepath.Join(dir, "mac-a.jsonl")); string(after) != string(before) {
		t.Fatal("a refused purge scrubbed")
	}
	for _, auth := range []string{"", "Bearer wrong-token-0123456789"} {
		req, _ := http.NewRequest("POST", ts.URL+"/v1/archive/related", strings.NewReader(`{"list":0,"id":"A"}`))
		if auth != "" {
			req.Header.Set("Authorization", auth)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusUnauthorized {
			t.Errorf("related with %q: %d", auth, resp.StatusCode)
		}
	}
	if resp, _ := b.do("POST", "/v1/archive/related", `{"list":0,"id":"A"}`, page); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("related with a web session: %d", resp.StatusCode)
	}
	if resp, _ := do(t, ts, "GET", "/v1/archive/related", "", nil); resp.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("related by GET: %d", resp.StatusCode)
	}
}
