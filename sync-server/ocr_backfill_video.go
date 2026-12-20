package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

func isOCRVideoType(t string) bool {
	switch t {
	case "com.apple.quicktime-movie", "public.mpeg-4", "video/quicktime", "video/mp4":
		return true
	default:
		return false
	}
}

func (cfg ocrBackfillConfig) videoRevision() string {
	return fmt.Sprintf("video-v1:%d:%d:%d:%d:%d:%d:%s", cfg.Video.ScanDuration, cfg.Video.Frames,
		cfg.Video.InputBytes, cfg.Video.OutputBytes, cfg.Video.Pixels, cfg.Video.Timeout, cfg.Revision)
}

func (s *server) recognizeBackfillVideo(ctx context.Context, job ocrBackfillJob, run *ocrBackfillRun) (ocrVideoText, ocrBackfillStatus) {
	path := filepath.Join(s.blobDir(job.source.Machine), job.image.B)
	if !regularFile(path) {
		return ocrVideoText{}, ocrReadFailed
	}
	f, err := os.Open(path)
	if err != nil {
		return ocrVideoText{}, ocrReadFailed
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > run.cfg.Video.InputBytes {
		return ocrVideoText{}, ocrReadFailed
	}
	digest := sha256.New()
	n, err := io.Copy(digest, io.LimitReader(f, run.cfg.Video.InputBytes+1))
	if err != nil || n != info.Size() || hex.EncodeToString(digest.Sum(nil)) != job.image.B {
		return ocrVideoText{}, ocrReadFailed
	}
	frames, err := run.cfg.Video.sample(ctx, f)
	if err != nil {
		return ocrVideoText{}, ocrRecognizeFailed
	}
	text, err := recognizeVideoText(ctx, frames, ocrVideoTextCallbacks{
		Recognize: func(ctx context.Context, png []byte) (string, error) {
			return recognizeOCRBackfill(ctx, run.cfg, png)
		},
		Classify: run.classify,
	})
	switch {
	case errors.Is(err, errVideoTextClassify):
		return ocrVideoText{}, ocrClassifyFailed
	case err != nil:
		return ocrVideoText{}, ocrRecognizeFailed
	default:
		return text, ""
	}
}
