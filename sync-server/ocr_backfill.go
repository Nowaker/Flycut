package main

import (
	"context"
	"errors"
	"path/filepath"
	"sort"
	"sync/atomic"
	"time"
)

var ocrBackfillRunning atomic.Bool

type ocrBackfillConfig struct {
	Video        ocrVideoSampler
	Enabled      bool
	Revision     string // Change when helper settings, implementation or detector rules change.
	Helper       string
	HelperArgs   []string
	BatchSize    int
	ItemInterval time.Duration
	LoadRetry    time.Duration
	ItemTimeout  time.Duration
}

func defaultOCRBackfillConfig() ocrBackfillConfig {
	return ocrBackfillConfig{BatchSize: 4, ItemInterval: time.Second, LoadRetry: 30 * time.Second, ItemTimeout: 20 * time.Second}
}

type ocrBackfillHooks struct {
	// LoadOK must return false under load and an error if it cannot measure load.
	LoadOK func(context.Context) (bool, error)
	// Classify must use the Flycut credential rules on trimmed recognized text.
	// An error prevents publication; implementations must honor cancellation.
	Classify func(context.Context, string) (sensitive bool, err error)
	Report   func(ocrBackfillOutcome) // Optional; receives metadata only.
}

type ocrBackfillStatus string

const (
	ocrDeferredVideo   ocrBackfillStatus = "deferred: sealed video"
	ocrPublished       ocrBackfillStatus = "published"
	ocrComplete        ocrBackfillStatus = "already complete"
	ocrStale           ocrBackfillStatus = "source changed"
	ocrReadFailed      ocrBackfillStatus = "image read failed"
	ocrRecognizeFailed ocrBackfillStatus = "recognition failed"
	ocrClassifyFailed  ocrBackfillStatus = "classification failed"
	ocrPublishFailed   ocrBackfillStatus = "publication failed"
	ocrStateFailed     ocrBackfillStatus = "annotation read failed"
	ocrTimedOut        ocrBackfillStatus = "timed out"
	ocrCanceled        ocrBackfillStatus = "canceled"
)

type ocrBackfillOutcome struct {
	Source ocrSource
	Status ocrBackfillStatus
}

type ocrBackfillJob struct {
	source ocrSource
	image  representation
}

// runOCRBackfill processes a snapshot of winning revisions. A later run picks
// up new revisions and retries failures; only annotations checkpoint success.
func (s *server) runOCRBackfill(ctx context.Context, cfg ocrBackfillConfig, hooks ocrBackfillHooks) error {
	if !cfg.Enabled {
		return nil
	}
	if cfg.Revision == "" || !filepath.IsAbs(cfg.Helper) || cfg.BatchSize <= 0 || cfg.ItemInterval <= 0 ||
		cfg.LoadRetry <= 0 || cfg.ItemTimeout <= 0 || hooks.LoadOK == nil || hooks.Classify == nil {
		return errors.New("OCR backfill requires a revision, absolute helper path, positive limits, load gate and credential classifier")
	}
	if cfg.Video.FFmpeg != "" && !cfg.Video.valid() {
		return errors.New("invalid video OCR sampler settings")
	}
	if !ocrBackfillRunning.CompareAndSwap(false, true) {
		return errors.New("OCR backfill is already running")
	}
	defer ocrBackfillRunning.Store(false)

	awaitLoad := func() error {
		for ctx.Err() == nil {
			probeCtx, cancel := context.WithTimeout(ctx, cfg.ItemTimeout)
			ok, err := hooks.LoadOK(probeCtx)
			probeErr := probeCtx.Err()
			cancel()
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if err != nil || probeErr != nil {
				return errors.New("OCR backfill load check failed")
			}
			if ok {
				return nil
			}
			if err := waitOCRBackfill(ctx, cfg.LoadRetry); err != nil {
				return err
			}
		}
		return ctx.Err()
	}
	if err := awaitLoad(); err != nil {
		return err
	}
	index, err := s.web().currentIndex()
	if err != nil {
		return errors.New("OCR backfill could not load the history index")
	}
	jobs := make([]ocrBackfillJob, 0)
	for _, c := range index.byKey {
		if err := ctx.Err(); err != nil {
			return err
		}
		if media, found := c.findOCRMedia(cfg.Video.FFmpeg != ""); found && machineName.MatchString(c.Machine) {
			if isOCRVideoType(media.T) && c.sealed() {
				media.S = true
			}
			jobs = append(jobs, ocrBackfillJob{c.ocrSource(), media})
		}
	}
	// Group identical blobs with only one transient OCR result in memory.
	sort.Slice(jobs, func(i, j int) bool {
		if jobs[i].image.B != jobs[j].image.B {
			return jobs[i].image.B < jobs[j].image.B
		}
		if jobs[i].image.S != jobs[j].image.S {
			return !jobs[i].image.S
		}
		return jobs[i].source.Fingerprint < jobs[j].source.Fingerprint
	})
	run := ocrBackfillRun{cfg: cfg, classify: hooks.Classify}
	for i, job := range jobs {
		if i%cfg.BatchSize == 0 {
			if err := awaitLoad(); err != nil {
				return err
			}
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if isOCRVideoType(job.image.T) || run.cached.Config != cfg.Revision || run.cached.Blob != job.image.B || run.cachedSealed != job.image.S {
			run.cached = ocrResult{}
		}
		status := s.processOCRBackfillJob(ctx, job, &run)
		if hooks.Report != nil {
			hooks.Report(ocrBackfillOutcome{job.source, status})
		}
	}
	return ctx.Err()
}

type ocrBackfillRun struct {
	cfg          ocrBackfillConfig
	classify     func(context.Context, string) (bool, error)
	cached       ocrResult
	cachedSealed bool
	nextItem     time.Time
}

func (s *server) processOCRBackfillJob(ctx context.Context, job ocrBackfillJob, run *ocrBackfillRun) (status ocrBackfillStatus) {
	revision := run.cfg.Revision
	video := isOCRVideoType(job.image.T)
	if video {
		if job.image.S {
			return ocrDeferredVideo
		}
		revision = run.cfg.videoRevision()
	}
	records, err := s.readOCR(job.source)
	if err != nil {
		return ocrStateFailed
	}
	for _, record := range records {
		if record.Blob == job.image.B && record.Config == revision {
			return ocrComplete
		}
	}
	if err := waitOCRBackfill(ctx, time.Until(run.nextItem)); err != nil {
		return ocrCanceled
	}
	run.nextItem = time.Now().Add(run.cfg.ItemInterval)
	itemCtx, cancel := context.WithTimeout(ctx, run.cfg.ItemTimeout)
	defer cancel()
	defer func() {
		if status != ocrPublished && status != ocrComplete {
			switch itemCtx.Err() {
			case context.Canceled:
				status = ocrCanceled
			case context.DeadlineExceeded:
				status = ocrTimedOut
			}
		}
	}()
	if video {
		result, failure := s.recognizeBackfillVideo(itemCtx, job, run)
		if failure != "" {
			return failure
		}
		run.cached = ocrResult{Blob: job.image.B, Config: revision, Text: result.Text, Sensitive: result.Sensitive}
	} else if run.cached.Blob == "" {
		image, err := readOCRBackfillImage(filepath.Join(s.blobDir(job.source.Machine), job.image.B), job.image.B)
		if err != nil {
			return ocrReadFailed
		}
		if job.image.S {
			image, err = s.web().sealer.openData(image)
			if err != nil {
				return ocrReadFailed
			}
		}
		text, err := recognizeOCRBackfill(itemCtx, run.cfg, image)
		if err != nil {
			return ocrRecognizeFailed
		}
		text = trimWhiteSpace(text)
		sensitive, err := run.classify(itemCtx, text)
		if err != nil || itemCtx.Err() != nil {
			return ocrClassifyFailed
		}
		run.cached = ocrResult{Blob: job.image.B, Config: run.cfg.Revision, Text: text, Sensitive: sensitive}
		run.cachedSealed = job.image.S
	}
	if itemCtx.Err() != nil {
		return ocrCanceled
	}
	wrote, err := s.publishOCR(job.source, run.cached)
	switch {
	case errors.Is(err, errOCRSourceChanged):
		return ocrStale
	case err != nil:
		return ocrPublishFailed
	case wrote:
		return ocrPublished
	default:
		return ocrComplete
	}
}

func waitOCRBackfill(ctx context.Context, delay time.Duration) error {
	if delay <= 0 {
		return ctx.Err()
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return ctx.Err()
	}
}
