package main

import (
	"fmt"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"
)

func newIndexedServer(t *testing.T, dir string) (*server, *browser) {
	t.Helper()
	s := &server{dir: dir, token: []byte(testToken)}
	ts := httptest.NewServer(s)
	t.Cleanup(ts.Close)
	b := &browser{t: t, ts: ts}
	b.admit()
	return s, b
}

// Every way the merged history is answered, but for the version, which names the state and not its content.
func answers(t *testing.T, b *browser) string {
	t.Helper()
	version := regexp.MustCompile(`"version":"[^"]*"`)
	var all strings.Builder
	for _, path := range []string{"/web/api/clippings?list=0", "/web/api/clippings?list=1", "/web/api/clippings?list=0&q=text"} {
		_, body := b.do("GET", path, "", nil)
		all.WriteString(version.ReplaceAllString(body, ""))
	}
	for _, path := range []string{"/v1/archive/search?limit=200", "/v1/archive/search?q=text&limit=200"} {
		_, body := do(t, b.ts, "GET", path, "", nil)
		all.WriteString(body)
	}
	return all.String()
}

// A server that has followed every change answers as one that has just read the logs.
func TestIndexFollowsEveryChange(t *testing.T) {
	random := rand.New(rand.NewSource(1989))
	dir := t.TempDir()
	keys := newSealer(testToken)
	_, b := newIndexedServer(t, dir)
	machines := []string{"mac-a", "mac-b", "pc-c"}
	at := int64(1000)
	event := func(machine string) string {
		at++
		id := fmt.Sprintf("ID%d", random.Intn(40))
		text := fmt.Sprintf("text %d", random.Intn(25))
		list := random.Intn(5) / 4
		when := at - int64(random.Intn(3))*200 // some events arrive late
		when = when*10 + int64(strings.Index("abc", machine[len(machine)-1:]))
		switch n := random.Intn(20); {
		case n < 10:
			extra := ""
			if random.Intn(3) == 0 {
				extra = `,"relayed":true`
			}
			line := put(list, id, when, machine, text, int64(random.Intn(2000)))
			return line[:len(line)-1] + extra + "}"
		case n < 12:
			return fmt.Sprintf(`{"v":1,"op":"put","list":%d,"id":%q,"at":%d,"m":%q,"rank":%d,"enc":%q,"ts":5}`, list, id, when, machine, when, keys.seal(text, make([]byte, 16)))
		case n < 14:
			return fmt.Sprintf(`{"v":1,"op":"del","list":%d,"id":%q,"at":%d,"m":%q}`, list, id, when, machine)
		case n < 16:
			return purge(list, id, when, machine)
		case n < 19:
			return class(keys.cid(text), []string{classCredential, classPlain}[random.Intn(2)], when, machine)
		default:
			return fmt.Sprintf(`{"v":1,"op":"clear","list":1,"at":%d,"m":%q}`, when-3000, machine)
		}
	}
	for step := 0; step < 250; step++ {
		machine := machines[random.Intn(len(machines))]
		path := filepath.Join(dir, machine+".jsonl")
		var change string
		switch n := random.Intn(12); {
		case n < 8:
			change = "append"
			do(t, b.ts, "POST", "/v1/logs/"+machine, event(machine)+"\n"+event(machine)+"\n", nil)
		case n < 10: // a client compacts or rewrites its log
			change = "replace"
			lines := strings.SplitAfter(readOptionalLog(path), "\n")
			random.Shuffle(len(lines), func(i, j int) { lines[i], lines[j] = lines[j], lines[i] })
			do(t, b.ts, "PUT", "/v1/logs/"+machine, strings.Join(lines[:len(lines)*2/3], "")+event(machine)+"\n", nil)
		case n < 11: // behind the server's back, in place: other lines, and more of them
			change = "overwrite"
			grown := readOptionalLog(path)
			os.WriteFile(path, []byte(event(machine)+"\n"+grown[:strings.LastIndex(grown, "\n")+1]+event(machine)+"\n"), 0o600)
		default:
			change = "unfinished line"
			f, _ := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
			line := event(machine)
			f.WriteString(line[:len(line)/2])
			answers(t, b)
			f.WriteString(line[len(line)/2:] + "\n")
			f.Close()
		}
		_, fresh := newIndexedServer(t, dir)
		if got, want := answers(t, b), answers(t, fresh); got != want {
			t.Fatalf("step %d, %s of %s:\n%s\nwant\n%s", step, change, machine, got, want)
		}
	}
}

func readOptionalLog(path string) string {
	data, _ := os.ReadFile(path)
	return string(data)
}

// While an index is being built, however long that takes, every sync request goes through.
func TestSyncDoesNotWaitForTheIndex(t *testing.T) {
	dir := t.TempDir()
	writeLog(t, dir, "mac-a", put(0, "FIRST", 1, "mac-a", "first", 1), put(0, "GONE", 2, "mac-a", "to be removed", 2))
	s, b := newIndexedServer(t, dir)
	client := &http.Client{Timeout: 20 * time.Second}
	request := func(method, path, body string, want int) {
		t.Helper()
		req, _ := http.NewRequest(method, b.ts.URL+path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+testToken)
		resp, err := client.Do(req)
		if err != nil {
			t.Fatalf("%s %s waited for the index: %v", method, path, err)
		}
		resp.Body.Close()
		if resp.StatusCode != want {
			t.Fatalf("%s %s: %d", method, path, resp.StatusCode)
		}
	}
	s.web().indexMu.Lock()
	finishIndex := sync.OnceFunc(s.web().indexMu.Unlock)
	t.Cleanup(finishIndex) // a failure must not leave the server waiting
	page := make(chan string, 1)
	go func() {
		_, body := b.do("GET", "/web/api/clippings?list=0", "", nil)
		page <- body
	}()
	request("POST", "/v1/logs/mac-a", put(0, "SECOND", 3, "mac-a", "second", 3)+"\n", http.StatusNoContent)
	request("PUT", "/v1/logs/mac-b", put(0, "THIRD", 4, "mac-b", "third", 4)+"\n", http.StatusNoContent)
	request("POST", "/v1/logs/mac-b", purge(0, "GONE", 5, "mac-b")+"\n", http.StatusNoContent)
	request("GET", "/v1/logs", "", http.StatusOK)
	request("GET", "/v1/logs/mac-a", "", http.StatusOK)
	finishIndex()
	body := <-page
	for _, id := range []string{"FIRST", "SECOND", "THIRD"} {
		if !strings.Contains(body, `"id":"`+id+`"`) {
			t.Errorf("the page that waited lacks %s: %s", id, body)
		}
	}
	if strings.Contains(body, "to be removed") {
		t.Error("the page that waited shows what was removed meanwhile")
	}
}

// Damage before the end of a log would show if appending made the server read the log again.
func TestAppendReadsOnlyWhatIsNew(t *testing.T) {
	dir := t.TempDir()
	filler := []string{put(0, "EARLY", 1, "mac-a", "early text", 1)}
	for i := 0; i < 100; i++ {
		filler = append(filler, put(0, fmt.Sprintf("F%d", i), int64(10+i), "mac-a", strings.Repeat("x", 100), 1))
	}
	writeLog(t, dir, "mac-a", filler...)
	s, b := newIndexedServer(t, dir)
	before, err := s.web().currentIndex()
	if err != nil {
		t.Fatal(err)
	}
	f, _ := os.OpenFile(filepath.Join(dir, "mac-a.jsonl"), os.O_WRONLY, 0)
	f.WriteAt([]byte("#"), 0)
	f.Close()
	do(t, b.ts, "POST", "/v1/logs/mac-a", put(0, "NEW", 500, "mac-a", "new text", 2)+"\n", nil)
	after, err := s.web().currentIndex()
	if err != nil {
		t.Fatal(err)
	}
	if after.byKey["0/NEW"] == nil || after.byKey["0/EARLY"] == nil || len(after.lists[0]) != len(before.lists[0])+1 {
		t.Fatalf("after an append: %d clippings, before %d", len(after.lists[0]), len(before.lists[0]))
	}
	if after.byKey["0/EARLY"].clipContent != before.byKey["0/EARLY"].clipContent {
		t.Fatal("a clipping no event touched was worked out again")
	}
}

// Once a removal or a classification is answered, no later request shows the text, with readers at it all along.
func TestRemovedAndMaskedTextNeverShowsAgain(t *testing.T) {
	dir := t.TempDir()
	keys := newSealer(testToken)
	const count = 40
	var lines []string
	for i := 0; i < count; i++ {
		lines = append(lines, put(0, fmt.Sprintf("C%d", i), int64(i+1), "mac-a", fmt.Sprintf("private words %d.", i), int64(i)))
	}
	writeLog(t, dir, "mac-a", lines...)
	_, b := newIndexedServer(t, dir)
	paths := []string{"/web/api/clippings?list=0", "/web/api/clippings?list=0&q=private", "/v1/archive/search?q=private&limit=200"}

	var mu sync.Mutex
	settled := map[string]bool{} // texts that must not be answered to a request that starts now
	stop := make(chan struct{})
	var readers sync.WaitGroup
	for _, path := range paths {
		readers.Add(1)
		go func() {
			defer readers.Done()
			for {
				select {
				case <-stop:
					return
				default:
				}
				mu.Lock()
				var gone []string
				for text := range settled {
					gone = append(gone, text)
				}
				mu.Unlock()
				req, _ := http.NewRequest("GET", b.ts.URL+path, nil)
				req.Header.Set("Authorization", "Bearer "+testToken)
				req.Header.Set("Cookie", sessionCookie+"="+b.cookie)
				recorder := httptest.NewRecorder()
				b.ts.Config.Handler.ServeHTTP(recorder, req)
				for _, text := range gone {
					if strings.Contains(recorder.Body.String(), text) {
						t.Errorf("%s shows %q after it was removed or masked", path, text)
						return
					}
				}
			}
		}()
	}
	for i := 0; i < count; i++ {
		text := fmt.Sprintf("private words %d.", i)
		var status int
		switch i % 4 {
		case 0:
			resp, _ := b.do("POST", "/web/api/purge", fmt.Sprintf(`{"clippings":[{"list":0,"id":"C%d"}]}`, i), page)
			status = resp.StatusCode
		case 1:
			resp, _ := b.do("POST", "/web/api/classify", fmt.Sprintf(`{"cids":[%q],"cls":"credential"}`, keys.cid(text)), page)
			status = resp.StatusCode
		case 2:
			resp, _ := do(t, b.ts, "POST", "/v1/logs/mac-b", purge(0, fmt.Sprintf("C%d", i), 1000, "mac-b")+"\n", nil)
			status = resp.StatusCode
		case 3:
			resp, _ := do(t, b.ts, "POST", "/v1/logs/mac-b", class(keys.cid(text), classCredential, 1000, "mac-b")+"\n", nil)
			status = resp.StatusCode
		}
		if status != http.StatusOK && status != http.StatusNoContent {
			t.Fatalf("change %d: %d", i, status)
		}
		mu.Lock()
		settled[text] = true
		mu.Unlock()
	}
	close(stop)
	readers.Wait()
	if _, body := b.do("GET", paths[0], "", nil); strings.Contains(body, "private words") || strings.Count(body, `"credential":true`) != count/2 {
		t.Fatalf("at the end: %s", body)
	}
}
