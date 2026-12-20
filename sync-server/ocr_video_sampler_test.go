package main

import (
	"bytes"
	"context"
	"errors"
	"image/png"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestOCRVideoSampler(t *testing.T) {
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("synthetic sampler test requires FFmpeg with seekable fd input and libx264")
	}
	ffmpeg, err = filepath.Abs(ffmpeg)
	if err != nil {
		t.Fatal(err)
	}
	settings := ocrVideoSampler{
		FFmpeg: ffmpeg, InputBytes: 1 << 20, OutputBytes: 1 << 20,
		Pixels: 128 * 128, Frames: 8, ScanDuration: 8 * time.Second, Timeout: 10 * time.Second,
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	path := filepath.Join(t.TempDir(), "synthetic.mp4")
	fixture := exec.CommandContext(ctx, ffmpeg, "-v", "error", "-nostdin",
		"-f", "lavfi", "-i", "color=black:s=128x96:r=10:d=3.4",
		"-f", "lavfi", "-i", "color=white:s=128x96:r=10:d=4.5",
		"-filter_complex", `[1:v]drawbox=x=16:y=16:w=2:h=12:c=black:t=fill,drawbox=x=18:y=26:w=5:h=2:c=black:t=fill:enable='gte(t,0.6)'[text];[0:v][text]concat=n=2:v=1:a=0`,
		"-c:v", "libx264", "-qp", "0", path)
	if output, err := fixture.CombinedOutput(); err != nil {
		t.Fatalf("generate synthetic MP4: %v: %s", err, output)
	}
	source, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { source.Close() })

	t.Run("scene floor and small glyph change", func(t *testing.T) {
		frames, err := settings.sample(ctx, source)
		if err != nil {
			t.Fatal(err)
		}
		want := []time.Duration{0, 3400 * time.Millisecond, 5400 * time.Millisecond}
		if len(frames) != len(want) {
			t.Fatalf("got %d frames; want %d", len(frames), len(want))
		}
		for i, frame := range frames {
			if frame.At != want[i] {
				t.Errorf("frame %d at %v; want %v", i, frame.At, want[i])
			}
			img, err := png.Decode(bytes.NewReader(frame.PNG))
			if err != nil {
				t.Fatal(err)
			}
			red, _, _, _ := img.At(20, 26).RGBA()
			if (red > 32767) != (i == 1) {
				t.Errorf("frame %d has wrong tone at the changed glyph stroke", i)
			}
		}
	})

	t.Run("bounded decoder and output", func(t *testing.T) {
		lowPixels := settings
		lowPixels.Pixels = 128 * 95
		if frames, err := lowPixels.sample(ctx, source); !errors.Is(err, errVideoSampleDecode) || frames != nil {
			t.Fatalf("pixel limit returned %d frames, %v", len(frames), err)
		}
		lowBytes := settings
		lowBytes.OutputBytes = 32
		if frames, err := lowBytes.sample(ctx, source); !errors.Is(err, errVideoSampleLimit) || frames != nil {
			t.Fatalf("output limit returned %d frames, %v", len(frames), err)
		}
	})

	t.Run("malformed media", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "invalid.mp4")
		if err := os.WriteFile(path, []byte("synthetic invalid video"), 0o600); err != nil {
			t.Fatal(err)
		}
		bad, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		defer bad.Close()
		if frames, err := settings.sample(ctx, bad); !errors.Is(err, errVideoSampleDecode) || frames != nil {
			t.Fatalf("malformed media returned %d frames, %v", len(frames), err)
		}
	})
}
