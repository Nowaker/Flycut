package main

import (
	"context"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func syntheticBackfillConfig(t *testing.T, script string) ocrBackfillConfig {
	t.Helper()
	cfg := defaultOCRBackfillConfig()
	cfg.Enabled, cfg.Revision = true, "synthetic-v1"
	cfg.ItemInterval = time.Nanosecond
	cfg.Helper = filepath.Join(t.TempDir(), "vision-helper")
	body := "#!/bin/sh\n[ \"$(/bin/cat)\" = 'synthetic image bytes' ] || exit 2\n" + script + "\n"
	if err := os.WriteFile(cfg.Helper, []byte(body), 0o700); err != nil {
		t.Fatal(err)
	}
	return cfg
}

func syntheticBackfillHooks() ocrBackfillHooks {
	return ocrBackfillHooks{
		LoadOK:   func(context.Context) (bool, error) { return true, nil },
		Classify: func(_ context.Context, text string) (bool, error) { return text == "test-credential", nil },
	}
}

func TestOCRBackfillDeduplicatesAndResumesEmptyResults(t *testing.T) {
	s, source, _, _ := ocrFixture(t)
	t.Setenv("OCR_TEST_MARKER", filepath.Join(t.TempDir(), "invocations"))
	cfg := syntheticBackfillConfig(t, `printf x >> "$OCR_TEST_MARKER"; printf ' \n'`)
	hooks := syntheticBackfillHooks()
	if err := s.runOCRBackfill(context.Background(), cfg, hooks); err != nil {
		t.Fatal(err)
	}
	s = &server{dir: s.dir, token: s.token}
	if err := s.runOCRBackfill(context.Background(), cfg, hooks); err != nil {
		t.Fatal(err)
	}
	invocations, err := os.ReadFile(os.Getenv("OCR_TEST_MARKER"))
	if err != nil || string(invocations) != "x" {
		t.Fatalf("helper invocations = %d, want one across two revisions and restart; error = %v", len(invocations), err)
	}
	index, err := s.web().currentIndex()
	if err != nil {
		t.Fatal(err)
	}
	for _, revision := range []ocrSource{source, index.byKey["1/IMG"].ocrSource()} {
		records, err := s.readOCR(revision)
		if err != nil || len(records) != 1 || records[0].Config != cfg.Revision || records[0].Enc != "" {
			t.Fatalf("list %d did not checkpoint successful no-text OCR; error = %v", revision.List, err)
		}
	}
}

func TestOCRBackfillPublishesOnlyClassifiedResults(t *testing.T) {
	for _, tc := range []struct {
		name, text string
		classError bool
		status     ocrBackfillStatus
		matches    int
	}{
		{"plain", "test-plain", false, ocrPublished, 2},
		{"credential", "test-credential", false, ocrPublished, 0},
		{"detector unavailable", "test-plain", true, ocrClassifyFailed, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, source, _, _ := ocrFixture(t)
			cfg := syntheticBackfillConfig(t, "printf '%s\\n' '"+tc.text+"'")
			hooks := syntheticBackfillHooks()
			if tc.classError {
				hooks.Classify = func(context.Context, string) (bool, error) { return false, errors.New("offline") }
			}
			var statuses []ocrBackfillStatus
			hooks.Report = func(outcome ocrBackfillOutcome) { statuses = append(statuses, outcome.Status) }
			if err := s.runOCRBackfill(context.Background(), cfg, hooks); err != nil {
				t.Fatal(err)
			}
			if len(statuses) != 2 || statuses[0] != tc.status || statuses[1] != tc.status {
				t.Fatalf("statuses = %v, want two %q outcomes", statuses, tc.status)
			}
			if tc.classError && regularFile(s.ocrPath(source)) {
				t.Fatal("detector failure checkpointed a result")
			}
			if got := ocrSearch(t, s, "q="+tc.text+"&list=0").Matched + ocrSearch(t, s, "q="+tc.text+"&list=1").Matched; got != tc.matches {
				t.Fatalf("search matches = %d, want %d", got, tc.matches)
			}
		})
	}
}

func TestOCRBackfillKeepsSealedRepresentationUnsearchable(t *testing.T) {
	s, _, blob, put := ocrFixture(t)
	data := s.web().sealer.sealData([]byte("synthetic image bytes"))
	sealedAddress := address(string(data))
	if err := os.WriteFile(filepath.Join(s.blobDir("mac-a"), sealedAddress), data, 0o600); err != nil {
		t.Fatal(err)
	}
	sealed := strings.Replace(put, `"t":"public.png"`, `"s":true,"t":"public.png"`, 1)
	sealed = strings.Replace(sealed, blob, sealedAddress, 1)
	ocrRequest(t, s, http.MethodPut, "/v1/logs/mac-a", sealed+"\n", http.StatusNoContent)
	cfg := syntheticBackfillConfig(t, `printf 'hidden derivative'`)
	hooks := syntheticBackfillHooks()
	var status ocrBackfillStatus
	hooks.Report = func(outcome ocrBackfillOutcome) { status = outcome.Status }
	if err := s.runOCRBackfill(context.Background(), cfg, hooks); err != nil {
		t.Fatal(err)
	}
	if status != ocrPublished {
		t.Fatalf("outcome = %q, want published", status)
	}
	if ocrSearch(t, s, "q=derivative").Matched != 0 {
		t.Fatal("OCR from a sealed representation was searchable")
	}
}

func TestOCRBackfillCancelsWhileLoadGateIsClosed(t *testing.T) {
	s, _, _, _ := ocrFixture(t)
	cfg := syntheticBackfillConfig(t, `printf 'should not run'`)
	hooks := syntheticBackfillHooks()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	hooks.LoadOK = func(context.Context) (bool, error) { cancel(); return false, nil }
	hooks.Report = func(outcome ocrBackfillOutcome) { t.Errorf("unexpected outcome: %v", outcome.Status) }
	if err := s.runOCRBackfill(ctx, cfg, hooks); !errors.Is(err, context.Canceled) {
		t.Fatalf("backfill error = %v, want canceled", err)
	}
}

func TestOCRBackfillRejectsBadHelperOutput(t *testing.T) {
	for _, tc := range []struct{ name, script string }{
		{"overflow", `/bin/dd if=/dev/zero bs=1024 count=257 2>/dev/null`},
		{"invalid UTF-8", `printf '\377'`},
		{"helper failure", `printf 'partial'; exit 1`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := syntheticBackfillConfig(t, tc.script)
			if _, err := recognizeOCRBackfill(context.Background(), cfg, []byte("synthetic image bytes")); err == nil {
				t.Fatal("recognized malformed or incomplete helper output")
			}
		})
	}
}

func TestOCRBackfillDoesNotCheckpointTimedOutHelper(t *testing.T) {
	s, source, _, _ := ocrFixture(t)
	cfg := syntheticBackfillConfig(t, `exec /bin/sleep 60`)
	cfg.ItemTimeout = 40 * time.Millisecond
	hooks := syntheticBackfillHooks()
	var statuses []ocrBackfillStatus
	hooks.Report = func(outcome ocrBackfillOutcome) { statuses = append(statuses, outcome.Status) }
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.runOCRBackfill(ctx, cfg, hooks); err != nil {
		t.Fatal(err)
	}
	if len(statuses) != 2 || statuses[0] != ocrTimedOut || statuses[1] != ocrTimedOut || regularFile(s.ocrPath(source)) {
		t.Fatalf("timed-out jobs must remain retryable; outcomes = %v", statuses)
	}
}
