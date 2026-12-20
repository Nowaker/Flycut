package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"os/exec"
	"time"
	"unicode/utf8"
)

const (
	ocrBackfillMaxImageBytes = 64 << 20
	ocrBackfillMaxTextBytes  = 256 << 10
)

func readOCRBackfillImage(path, address string) ([]byte, error) {
	if !regularFile(path) {
		return nil, errors.New("OCR image is not a regular file")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() > ocrBackfillMaxImageBytes {
		return nil, errors.New("OCR image is not a bounded regular file")
	}
	data, err := io.ReadAll(io.LimitReader(f, ocrBackfillMaxImageBytes+1))
	if err != nil {
		return nil, err
	}
	if len(data) > ocrBackfillMaxImageBytes {
		return nil, errors.New("OCR image exceeds input limit")
	}
	digest := sha256.Sum256(data)
	if hex.EncodeToString(digest[:]) != address {
		return nil, errors.New("OCR image does not match its address")
	}
	return data, nil
}

type ocrHelperOutput struct {
	buffer bytes.Buffer
}

func (out *ocrHelperOutput) Write(p []byte) (int, error) {
	if len(p) > ocrBackfillMaxTextBytes-out.buffer.Len() {
		return 0, errors.New("OCR helper output exceeds limit")
	}
	return out.buffer.Write(p)
}

func recognizeOCRBackfill(ctx context.Context, cfg ocrBackfillConfig, image []byte) (string, error) {
	cmd := exec.CommandContext(ctx, cfg.Helper, cfg.HelperArgs...)
	cmd.WaitDelay = time.Second
	cmd.Stdin = bytes.NewReader(image)
	var out ocrHelperOutput
	cmd.Stdout = &out
	if err := cmd.Run(); err != nil {
		return "", errors.New("OCR helper failed")
	}
	if !utf8.Valid(out.buffer.Bytes()) {
		return "", errors.New("OCR helper returned invalid UTF-8")
	}
	return out.buffer.String(), nil
}
