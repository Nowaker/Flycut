package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func ocrFixture(t *testing.T) (*server, ocrSource, string, string) {
	t.Helper()
	s := &server{dir: t.TempDir(), token: []byte(testToken)}
	image := []byte("synthetic image bytes")
	address := fmt.Sprintf("%x", sha256.Sum256(image))
	if err := os.MkdirAll(s.blobDir("mac-a"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.blobDir("mac-a"), address), image, 0o600); err != nil {
		t.Fatal(err)
	}
	put := fmt.Sprintf(`{"v":1,"op":"put","list":0,"id":"IMG","at":10,"m":"mac-a","contents":"image","described":true,"items":[[{"t":"public.png","b":%q}]]}`, address)
	if err := os.WriteFile(s.path("mac-a"), []byte(put+"\n"+strings.Replace(put, `"list":0`, `"list":1`, 1)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	index, err := s.web().currentIndex()
	if err != nil {
		t.Fatal(err)
	}
	return s, index.byKey["0/IMG"].ocrSource(), address, put
}

func ocrRequest(t *testing.T, s *server, method, path, body string, status int) string {
	t.Helper()
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+testToken)
	w := httptest.NewRecorder()
	s.ServeHTTP(w, req)
	if w.Code != status {
		t.Fatalf("%s: HTTP %d, want %d", path, w.Code, status)
	}
	return w.Body.String()
}

func ocrSearch(t *testing.T, s *server, query string) archivePage {
	t.Helper()
	var page archivePage
	if err := json.Unmarshal([]byte(ocrRequest(t, s, "GET", "/v1/archive/search?"+query, "", 200)), &page); err != nil {
		t.Fatal(err)
	}
	return page
}

func TestOCRAnnotationStorageAndVisibility(t *testing.T) {
	s, source, blob, put := ocrFixture(t)
	logBefore := ocrRequest(t, s, "GET", "/v1/logs/mac-a", "", 200)
	logsBefore := ocrRequest(t, s, "GET", "/v1/logs", "", 200)
	publish := func(config, text string, sensitive, want bool) {
		t.Helper()
		if wrote, err := s.publishOCR(source, ocrResult{blob, config, text, sensitive}); wrote != want || err != nil {
			t.Fatalf("publish %s: wrote=%v err=%v", config, wrote, err)
		}
	}
	publish("plain", "Recognizable receipt", false, true)
	page := ocrSearch(t, s, "q=RECOGNIZABLE+mac-a")
	if page.Matched != 1 || len(page.Clippings) != 1 || string(page.Clippings[0]) != put {
		t.Fatal("OCR search must return only the original winning put")
	}
	if ocrSearch(t, s, "q=recognizable&list=1").Matched != 0 {
		t.Fatal("OCR leaked into a different list")
	}
	publish("classified", "synthetic confidential derivative", true, true)
	if ocrSearch(t, s, "q=confidential").Matched+ocrSearch(t, s, "q=recognizable").Matched != 0 {
		t.Fatal("sensitive or superseded result is searchable")
	}
	data, err := os.ReadFile(s.ocrPath(source))
	if err != nil || strings.Contains(string(data), "confidential") || strings.Contains(string(data), "Recognizable") {
		t.Fatal("OCR storage must not contain plaintext")
	}
	publish("empty", " \n", false, true)
	s = &server{dir: s.dir, token: s.token}
	publish("empty", "must not replace terminal result", false, false)
	publish("plain", "must not reactivate older result", false, false)
	if ocrSearch(t, s, "q=recognizable").Matched != 0 || ocrSearch(t, s, "q=terminal").Matched != 0 {
		t.Fatal("no-text completion failed to survive restart and retry")
	}
	if ocrRequest(t, s, "GET", "/v1/logs/mac-a", "", 200) != logBefore || ocrRequest(t, s, "GET", "/v1/logs", "", 200) != logsBefore {
		t.Fatal("OCR changed client-visible logs")
	}
}

func TestInvalidOCRAnnotationDoesNotHideOriginalHistory(t *testing.T) {
	s, source, blob, put := ocrFixture(t)
	if _, err := s.publishOCR(source, ocrResult{blob, "first", "recognizable", false}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(s.ocrPath(source), []byte("truncated record"), 0o600); err != nil {
		t.Fatal(err)
	}
	s = &server{dir: s.dir, token: s.token}
	page := ocrSearch(t, s, "q=image")
	if page.Matched != 1 || len(page.Clippings) != 1 || string(page.Clippings[0]) != put {
		t.Fatal("invalid annotation made the original archive entry unavailable")
	}
	if ocrSearch(t, s, "q=recognizable").Matched != 0 {
		t.Fatal("invalid annotation remained searchable after restart")
	}
}

func TestOCRRejectsStaleSource(t *testing.T) {
	for _, change := range []string{"same-clock rewrite", "new owner", "del", "clear", "purge", "missing blob"} {
		t.Run(change, func(t *testing.T) {
			s, source, blob, put := ocrFixture(t)
			if wrote, err := s.publishOCR(source, ocrResult{blob, "first", "recognizable", false}); !wrote || err != nil {
				t.Fatalf("initial publish: %v %v", wrote, err)
			}
			switch change {
			case "same-clock rewrite":
				ocrRequest(t, s, "PUT", "/v1/logs/mac-a", strings.Replace(put, `"image"`, `"other"`, 1)+"\n", 204)
			case "new owner":
				ocrRequest(t, s, "PUT", "/v1/logs/mac-z", strings.Replace(put, `"mac-a"`, `"mac-z"`, 1)+"\n", 204)
			case "missing blob":
				if err := os.Remove(filepath.Join(s.blobDir("mac-a"), blob)); err != nil {
					t.Fatal(err)
				}
			case "del", "clear", "purge":
				event := fmt.Sprintf(`{"v":1,"op":%q,"list":0,"id":"IMG","at":11,"m":"mac-z"}`, change)
				ocrRequest(t, s, "POST", "/v1/logs/mac-z", event+"\n", 204)
			}
			if wrote, err := s.publishOCR(source, ocrResult{blob, "retry", "recognizable", false}); wrote || !errors.Is(err, errOCRSourceChanged) {
				t.Fatalf("stale publish: %v %v", wrote, err)
			}
			if ocrSearch(t, s, "q=recognizable").Matched != 0 {
				t.Fatal("stale annotation still searchable")
			}
		})
	}
}
