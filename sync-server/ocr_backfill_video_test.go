package main

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestOCRBackfillVideoProjectsOnlySafeTextWithoutChangingSource(t *testing.T) {
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("synthetic video integration requires FFmpeg with seekable fd input and libx264")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	fixture := filepath.Join(t.TempDir(), "synthetic.mp4")
	if out, err := exec.CommandContext(ctx, ffmpeg, "-v", "error", "-f", "lavfi", "-i",
		"color=white:s=128x96:r=10:d=1", "-c:v", "libx264", fixture).CombinedOutput(); err != nil {
		t.Fatalf("generate synthetic movie: %v: %s", err, out)
	}
	movie, err := os.ReadFile(fixture)
	if err != nil {
		t.Fatal(err)
	}
	for _, sensitive := range []bool{false, true} {
		t.Run(fmt.Sprintf("sensitive=%t", sensitive), func(t *testing.T) {
			s, _, imageAddress, imagePut := ocrFixture(t)
			movieAddress := address(string(movie))
			blob := filepath.Join(s.blobDir("mac-a"), movieAddress)
			if err := os.WriteFile(blob, movie, 0o600); err != nil {
				t.Fatal(err)
			}
			put := fmt.Sprintf(`{"v":1,"op":"put","list":0,"id":"MOV","at":11,"m":"mac-a","contents":"movie","described":true,"items":[[{"t":"video/mp4","b":%q}]]}`, movieAddress)
			mixed := strings.Replace(imagePut, `{"t":"public.png"`, fmt.Sprintf(`{"t":"video/mp4","b":%q},{"t":"public.png"`, movieAddress), 1)
			ocrRequest(t, s, http.MethodPut, "/v1/logs/mac-a", mixed+"\n"+put+"\n", http.StatusNoContent)
			before := ocrRequest(t, s, http.MethodGet, "/v1/logs/mac-a", "", http.StatusOK)
			cfg := syntheticBackfillConfig(t, `printf 'imageonly'`)
			hooks := syntheticBackfillHooks()
			if err := s.runOCRBackfill(ctx, cfg, hooks); err != nil {
				t.Fatal(err)
			}
			if got := ocrSearch(t, s, "q=imageonly"); got.Matched != 1 || !strings.Contains(string(got.Clippings[0]), imageAddress) {
				t.Fatal("mixed clipping did not use its image with video disabled")
			}
			cfg.Video = ocrVideoSampler{FFmpeg: ffmpeg, InputBytes: 1 << 20, OutputBytes: 1 << 20,
				Pixels: 128 * 128, Frames: 4, ScanDuration: time.Second, Timeout: 5 * time.Second}
			if err := os.WriteFile(cfg.Helper, []byte("#!/bin/sh\n[ \"$(od -An -tx1 -N4 | tr -d ' \\n')\" = 89504e47 ] || exit 2\n/bin/cat >/dev/null\nprintf 'videoword\\nrestrictedword\\n'\n"), 0o700); err != nil {
				t.Fatal(err)
			}
			hooks.Classify = func(_ context.Context, raw string) (bool, error) { return sensitive && raw == "restrictedword", nil }
			var movieStatus ocrBackfillStatus
			hooks.Report = func(outcome ocrBackfillOutcome) {
				if outcome.Source.ID == "MOV" {
					movieStatus = outcome.Status
				}
			}
			if err := s.runOCRBackfill(ctx, cfg, hooks); err != nil {
				t.Fatal(err)
			}
			if movieStatus != ocrPublished {
				t.Fatalf("movie was not annotated: %s", movieStatus)
			}
			if got := ocrSearch(t, s, "q=videoword"); (got.Matched == 1) != !sensitive || got.Matched > 1 {
				t.Fatalf("video search matches = %d for sensitive=%t", got.Matched, sensitive)
			}
			if got := ocrSearch(t, s, "q=imageonly").Matched; got != 1 {
				t.Fatalf("image checkpoint lost after enabling video: matches = %d", got)
			}
			stored, err := os.ReadFile(blob)
			if err != nil || !bytes.Equal(stored, movie) || ocrRequest(t, s, http.MethodGet, "/v1/logs/mac-a", "", http.StatusOK) != before {
				t.Fatal("backfill changed the original blob or log")
			}
		})
	}
}
