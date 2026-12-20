package main

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

func TestRecognizeVideoTextMergesOnlyConsecutiveObservations(t *testing.T) {
	frames := []ocrVideoFrame{
		{0, []byte("header\nalpha\n")},
		{2 * time.Second, []byte("header\nbeta\n")},
		{4 * time.Second, []byte("header\nalpha\n")},
		{6 * time.Second, []byte(" \n")},
		{8 * time.Second, []byte("header\nalpha\n")},
	}
	for _, sensitiveRaw := range []string{"header\nbeta\n", "beta"} {
		result, err := recognizeVideoText(context.Background(), frames, ocrVideoTextCallbacks{
			Recognize: func(_ context.Context, fixture []byte) (string, error) { return string(fixture), nil },
			Classify:  func(_ context.Context, raw string) (bool, error) { return raw == sensitiveRaw, nil },
		})
		const want = "[0s-4s] header\n[0s] alpha\n[2s] beta\n[4s] alpha\n[8s] header\n[8s] alpha"
		if err != nil || result.Text != want || !result.Sensitive {
			t.Fatalf("got %#v, %v; want %q marked sensitive", result, err, want)
		}
	}
}

func TestRecognizeVideoTextReturnsNoPartialOutput(t *testing.T) {
	callbackFailure := errors.New("private synthetic callback details")
	for _, tc := range []struct {
		name, secondText string
		recognizeError   error
		classifyError    error
		want             error
	}{
		{name: "recognizer", secondText: "second", recognizeError: callbackFailure, want: errVideoTextRecognize},
		{name: "classifier", secondText: "second", classifyError: callbackFailure, want: errVideoTextClassify},
		{name: "encoding", secondText: "\xff", want: errVideoTextEncoding},
		{name: "aggregate raw budget", secondText: strings.Repeat("x", ocrBackfillMaxTextBytes), want: errVideoTextLimit},
		{name: "annotation budget", secondText: strings.Repeat("x", ocrBackfillMaxTextBytes-5), want: errVideoTextLimit},
	} {
		t.Run(tc.name, func(t *testing.T) {
			frames := []ocrVideoFrame{{0, []byte("first")}, {time.Second, []byte(tc.secondText)}}
			result, err := recognizeVideoText(context.Background(), frames, ocrVideoTextCallbacks{
				Recognize: func(_ context.Context, fixture []byte) (string, error) {
					if string(fixture) == "first" {
						return "first", nil
					}
					return string(fixture), tc.recognizeError
				},
				Classify: func(_ context.Context, raw string) (bool, error) {
					if raw == "first" {
						return true, nil
					}
					return false, tc.classifyError
				},
			})
			if err != tc.want || result != (ocrVideoText{}) {
				t.Fatalf("want no partial result and %v; got text length %d, sensitive %t, error %v", tc.want, len(result.Text), result.Sensitive, err)
			}
		})
	}
}

func TestRecognizeVideoTextDoesNotClassifyAfterCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	result, err := recognizeVideoText(ctx, []ocrVideoFrame{{0, []byte("synthetic")}}, ocrVideoTextCallbacks{
		Recognize: func(context.Context, []byte) (string, error) {
			cancel()
			return "synthetic", nil
		},
		Classify: func(context.Context, string) (bool, error) {
			t.Fatal("classifier called after cancellation")
			return false, nil
		},
	})
	if !errors.Is(err, context.Canceled) || result != (ocrVideoText{}) {
		t.Fatal("expected cancellation without a result")
	}
}
