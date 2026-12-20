package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"math"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

type ocrBackfillOptions struct {
	cfg                         ocrBackfillConfig
	classifier, rules, wordList string
	maxLoad, minDiskGiB         float64
}

func addOCRBackfillFlags(flags *flag.FlagSet) *ocrBackfillOptions {
	o := &ocrBackfillOptions{cfg: defaultOCRBackfillConfig()}
	o.cfg.BatchSize = 16
	o.cfg.ItemTimeout = 60 * time.Second
	o.cfg.Video = ocrVideoSampler{InputBytes: 64 << 20, OutputBytes: 32 << 20, Pixels: 16_777_216, Frames: 12, ScanDuration: 20 * time.Second, Timeout: 20 * time.Second}
	flags.BoolVar(&o.cfg.Enabled, "ocr-backfill", false, "process existing media locally on macOS")
	flags.StringVar(&o.cfg.Video.FFmpeg, "ocr-video-ffmpeg", "", "absolute path to FFmpeg; enables inline MOV/MP4 backfill")
	flags.DurationVar(&o.cfg.Video.ScanDuration, "ocr-video-scan-duration", o.cfg.Video.ScanDuration, "maximum video timeline to scan")
	flags.IntVar(&o.cfg.Video.Frames, "ocr-video-max-frames", o.cfg.Video.Frames, "maximum video frames sampled before deduplication")
	flags.StringVar(&o.cfg.Revision, "ocr-revision", "", "completion namespace; change when helper or classifier inputs change")
	flags.StringVar(&o.cfg.Helper, "ocr-vision", "", "absolute path to FlycutVisionWorker")
	flags.StringVar(&o.classifier, "ocr-classifier", "", "absolute path to FlycutOCRClassification")
	flags.StringVar(&o.rules, "ocr-classifier-rules", "", "absolute path to FlyCut credential rules")
	flags.StringVar(&o.wordList, "ocr-classifier-words", "", "absolute path to FlyCut credential word list")
	flags.IntVar(&o.cfg.BatchSize, "ocr-batch-size", o.cfg.BatchSize, "maximum revisions between resource checks")
	flags.DurationVar(&o.cfg.ItemInterval, "ocr-item-interval", o.cfg.ItemInterval, "minimum time between recognition jobs")
	flags.Float64Var(&o.maxLoad, "ocr-max-load", 4, "pause backfill at or above this one-minute load average")
	flags.Float64Var(&o.minDiskGiB, "ocr-min-free-gib", 50, "pause backfill below this free disk space")
	return o
}

func (o *ocrBackfillOptions) prepare(s *server) (func(), error) {
	if !o.cfg.Enabled {
		return func() {}, nil
	}
	if runtime.GOOS != "darwin" || o.cfg.Revision == "" || o.cfg.BatchSize <= 0 || o.cfg.ItemInterval <= 0 ||
		!positiveFinite(o.maxLoad) || !positiveFinite(o.minDiskGiB) {
		return nil, errors.New("OCR backfill requires macOS, a revision, and positive batch, rate and resource limits")
	}
	for _, path := range []string{o.cfg.Helper, o.classifier, o.rules, o.wordList} {
		if !filepath.IsAbs(path) || !regularFile(path) {
			return nil, errors.New("OCR backfill requires existing absolute paths for both helpers and both classifier files")
		}
	}
	if video := o.cfg.Video; video.FFmpeg != "" {
		if _, err := exec.LookPath(video.FFmpeg); !video.valid() || err != nil {
			return nil, errors.New("video OCR requires an absolute FFmpeg executable and valid sampling limits")
		}
	}
	// Lower only the OCR child priority, not the HTTP server's.
	o.cfg.HelperArgs = []string{"-n", "19", o.cfg.Helper, "--level", "accurate", "--languages", "pl-PL,en-US"}
	o.cfg.Helper = "/usr/bin/nice"
	return func() {
		go func() {
			counts := map[ocrBackfillStatus]int{}
			err := s.runOCRBackfill(context.Background(), o.cfg, ocrBackfillHooks{
				LoadOK:   func(ctx context.Context) (bool, error) { return o.resourcesOK(ctx, s.dir) },
				Classify: o.classify,
				Report:   func(outcome ocrBackfillOutcome) { counts[outcome.Status]++ },
			})
			if err != nil {
				log.Printf("OCR backfill stopped: %v", err)
			}
			log.Printf("OCR backfill outcomes: %v", counts)
		}()
	}, nil
}

func positiveFinite(value float64) bool {
	return value > 0 && !math.IsInf(value, 0)
}

func (o *ocrBackfillOptions) classify(ctx context.Context, text string) (bool, error) {
	cmd := exec.CommandContext(ctx, "/usr/bin/nice", "-n", "19", o.classifier, o.rules, o.wordList)
	cmd.Stdin = strings.NewReader(text)
	output, err := cmd.Output()
	if err == nil {
		switch string(output) {
		case "plain\n":
			return false, nil
		case "credential\n":
			return true, nil
		}
	}
	return false, errors.New("OCR text classification failed")
}

func (o *ocrBackfillOptions) resourcesOK(ctx context.Context, dir string) (bool, error) {
	loadOutput, err := exec.CommandContext(ctx, "/usr/sbin/sysctl", "-n", "vm.loadavg").Output()
	if err != nil {
		return false, err
	}
	load := strings.Fields(strings.Trim(strings.TrimSpace(string(loadOutput)), "{}"))
	if len(load) != 3 {
		return false, errors.New("unexpected load average output")
	}
	minute, err := strconv.ParseFloat(load[0], 64)
	if err != nil || math.IsNaN(minute) || math.IsInf(minute, 0) || minute < 0 {
		return false, errors.New("invalid load average")
	}
	if minute >= o.maxLoad {
		return false, nil
	}
	disk, err := exec.CommandContext(ctx, "/bin/df", "-Pk", dir).Output()
	if err != nil {
		return false, err
	}
	lines := strings.Split(strings.TrimSpace(string(disk)), "\n")
	fields := strings.Fields(lines[len(lines)-1])
	if len(lines) < 2 || len(fields) < 6 {
		return false, errors.New("unexpected disk-space output")
	}
	freeKiB, err := strconv.ParseUint(fields[3], 10, 64)
	return err == nil && float64(freeKiB) >= o.minDiskGiB*1024*1024, err
}
