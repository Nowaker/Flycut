package main

import (
	"context"
	"errors"
	"strings"
	"time"
	"unicode/utf8"
)

type ocrVideoTextCallbacks struct {
	Recognize func(context.Context, []byte) (string, error)
	Classify  func(context.Context, string) (bool, error)
}

type ocrVideoText struct {
	Text      string
	Sensitive bool
}

type ocrVideoLine struct {
	text        string
	first, last time.Duration
}

var (
	errVideoTextInput     = errors.New("invalid video recognition input")
	errVideoTextRecognize = errors.New("video frame recognition failed")
	errVideoTextEncoding  = errors.New("video recognition returned invalid UTF-8")
	errVideoTextClassify  = errors.New("video text classification failed")
	errVideoTextLimit     = errors.New("video recognition text exceeds limit")
)

// recognizeVideoText marks the first and last observations, not the time the
// text actually appeared or disappeared. Callbacks must honor ctx.
func recognizeVideoText(ctx context.Context, frames []ocrVideoFrame, callbacks ocrVideoTextCallbacks) (ocrVideoText, error) {
	if callbacks.Recognize == nil || callbacks.Classify == nil || len(frames) > 128 {
		return ocrVideoText{}, errVideoTextInput
	}
	remainingPNG := ocrBackfillMaxImageBytes
	previousTime := -time.Nanosecond
	for _, frame := range frames {
		if frame.At <= previousTime || len(frame.PNG) == 0 || len(frame.PNG) > remainingPNG {
			return ocrVideoText{}, errVideoTextInput
		}
		previousTime = frame.At
		remainingPNG -= len(frame.PNG)
	}
	var result ocrVideoText
	classify := func(raw string) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		sensitive, err := callbacks.Classify(ctx, raw)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err != nil {
			return errVideoTextClassify
		}
		result.Sensitive = result.Sensitive || sensitive
		return nil
	}
	remainingText := ocrBackfillMaxTextBytes
	remainingLines := 4096
	var lines []ocrVideoLine
	var previous map[string][]int
	for _, frame := range frames {
		if err := ctx.Err(); err != nil {
			return ocrVideoText{}, err
		}
		raw, err := callbacks.Recognize(ctx, frame.PNG)
		if ctx.Err() != nil {
			return ocrVideoText{}, ctx.Err()
		}
		if err != nil {
			return ocrVideoText{}, errVideoTextRecognize
		}
		if len(raw) > remainingText {
			return ocrVideoText{}, errVideoTextLimit
		}
		remainingText -= len(raw)
		if !utf8.ValidString(raw) {
			return ocrVideoText{}, errVideoTextEncoding
		}
		if err := classify(raw); err != nil {
			return ocrVideoText{}, err
		}
		current := make(map[string][]int)
		for _, rawLine := range strings.Split(raw, "\n") {
			line := trimWhiteSpace(rawLine)
			if line == "" {
				continue
			}
			if remainingLines == 0 {
				return ocrVideoText{}, errVideoTextLimit
			}
			remainingLines--
			if rawLine != raw {
				if err := classify(rawLine); err != nil {
					return ocrVideoText{}, err
				}
			}
			prev := previous[line]
			occurrence := len(current[line])
			if occurrence < len(prev) {
				index := prev[occurrence]
				lines[index].last = frame.At
				current[line] = append(current[line], index)
			} else {
				current[line] = append(current[line], len(lines))
				lines = append(lines, ocrVideoLine{text: line, first: frame.At, last: frame.At})
			}
		}
		previous = current
	}
	var text strings.Builder
	for _, line := range lines {
		stamp := line.first.String()
		if line.last != line.first {
			stamp += "-" + line.last.String()
		}
		marker := "[" + stamp + "] "
		if text.Len() > 0 {
			marker = "\n" + marker
		}
		if text.Len()+len(marker)+len(line.text) > ocrBackfillMaxTextBytes {
			return ocrVideoText{}, errVideoTextLimit
		}
		text.WriteString(marker)
		text.WriteString(line.text)
	}
	if err := ctx.Err(); err != nil {
		return ocrVideoText{}, err
	}
	result.Text = text.String()
	return result, nil
}
