package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image/png"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"time"
)

type ocrVideoSampler struct {
	FFmpeg       string
	InputBytes   int64
	OutputBytes  int
	Pixels       int
	Frames       int
	ScanDuration time.Duration
	Timeout      time.Duration
}

type ocrVideoFrame struct {
	At  time.Duration
	PNG []byte
}

var (
	errVideoSampleInput  = errors.New("invalid video sampler settings or source")
	errVideoSampleLimit  = errors.New("video sampler output exceeds limit")
	errVideoSampleDecode = errors.New("video sampling failed")
	videoFrameStamp      = regexp.MustCompile(`(?m)^\[Parsed_showinfo_[0-9]+ @ 0x[[:xdigit:]]+\] \[info\] n:\s*([0-9]+)\s+pts:\s*([0-9]+)\s+pts_time:`)
)

// sample reads a verified, immutable MOV/MP4 from offset zero. The caller keeps
// ownership of source and must not use its shared file offset until we return.
func (s ocrVideoSampler) sample(ctx context.Context, source *os.File) ([]ocrVideoFrame, error) {
	if source == nil || !s.valid() {
		return nil, errVideoSampleInput
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	info, err := source.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > s.InputBytes {
		return nil, errVideoSampleInput
	}
	if _, err := source.Seek(0, io.SeekStart); err != nil {
		return nil, errVideoSampleInput
	}
	ctx, cancel := context.WithTimeout(ctx, s.Timeout)
	defer cancel()
	filter := fmt.Sprintf(`setpts=PTS-STARTPTS,trim=end=%.6f,select=isnan(prev_selected_t)+gte(t-prev_selected_t\,2)+gt(scene\,0.30)*gte(t-prev_selected_t\,0.25),format=rgb24,settb=1/1000000,showinfo=checksum=0`, s.ScanDuration.Seconds())
	cmd := exec.CommandContext(ctx, "/usr/bin/nice", "-n", "19", s.FFmpeg,
		"-hide_banner", "-nostats", "-nostdin", "-loglevel", "level+info", "-xerror",
		"-max_alloc", "134217728", "-filter_threads", "1", "-threads", "1",
		"-protocol_whitelist", "fd", "-format_whitelist", "mov", "-f", "mov",
		"-enable_drefs", "0", "-use_absolute_path", "0", "-max_pixels", strconv.Itoa(s.Pixels),
		"-fd", "3", "-i", "fd:", "-map", "0:V:0", "-an", "-sn", "-dn",
		"-vf", filter, "-frames:v", strconv.Itoa(s.Frames), "-fps_mode", "passthrough",
		"-enc_time_base", "filter", "-c:v", "png", "-threads", "1", "-f", "image2pipe", "pipe:1")
	cmd.WaitDelay = time.Second
	cmd.ExtraFiles = []*os.File{source}
	// FFmpeg diagnostics may contain source metadata. Bound them in memory;
	// return only generic errors and the numeric timestamps we expect.
	stdout := videoSampleBuffer{limit: s.OutputBytes}
	stderr := videoSampleBuffer{limit: 256 << 10}
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err = cmd.Run()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if stdout.exceeded || stderr.exceeded {
		return nil, errVideoSampleLimit
	}
	if err != nil {
		return nil, errVideoSampleDecode
	}
	return s.pairFrames(ctx, stdout.buffer.Bytes(), stderr.buffer.Bytes())
}

func (s ocrVideoSampler) valid() bool {
	return filepath.IsAbs(s.FFmpeg) && s.InputBytes > 0 && s.InputBytes <= 64<<20 &&
		s.OutputBytes > 0 && s.OutputBytes <= 64<<20 && s.Pixels > 0 && s.Pixels <= 16_777_216 &&
		s.Frames > 0 && s.Frames <= 128 && s.ScanDuration >= time.Microsecond && s.ScanDuration <= time.Minute &&
		s.Timeout > 0 && s.Timeout <= time.Minute
}

type videoSampleBuffer struct {
	buffer   bytes.Buffer
	limit    int
	exceeded bool
}

func (b *videoSampleBuffer) Write(p []byte) (int, error) {
	if len(p) > b.limit-b.buffer.Len() {
		b.exceeded = true
		return 0, errVideoSampleLimit
	}
	return b.buffer.Write(p)
}

func (s ocrVideoSampler) pairFrames(ctx context.Context, payload, diagnostics []byte) ([]ocrVideoFrame, error) {
	stamps := videoFrameStamp.FindAllSubmatch(diagnostics, s.Frames+1)
	if len(stamps) == 0 || len(stamps) > s.Frames {
		return nil, errVideoSampleDecode
	}
	reader := bytes.NewReader(payload)
	frames := make([]ocrVideoFrame, 0, len(stamps))
	var previousMicros int64 = -1
	for i, stamp := range stamps {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		index, indexErr := strconv.Atoi(string(stamp[1]))
		micros, timeErr := strconv.ParseInt(string(stamp[2]), 10, 64)
		if indexErr != nil || index != i || timeErr != nil || micros <= previousMicros || micros >= s.ScanDuration.Microseconds() {
			return nil, errVideoSampleDecode
		}
		previousMicros = micros
		start := len(payload) - reader.Len()
		config, err := png.DecodeConfig(bytes.NewReader(payload[start:]))
		if err != nil || config.Width <= 0 || config.Height <= 0 || config.Width > s.Pixels/config.Height {
			return nil, errVideoSampleDecode
		}
		if _, err := png.Decode(reader); err != nil {
			return nil, errVideoSampleDecode
		}
		frame := payload[start : len(payload)-reader.Len()]
		// Exact PNG equality is conservative: don't lose a small text change by
		// treating a perceptually similar frame as identical.
		if len(frames) == 0 || !bytes.Equal(frame, frames[len(frames)-1].PNG) {
			frames = append(frames, ocrVideoFrame{At: time.Duration(micros) * time.Microsecond, PNG: bytes.Clone(frame)})
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if reader.Len() != 0 {
		return nil, errVideoSampleDecode
	}
	return frames, nil
}
