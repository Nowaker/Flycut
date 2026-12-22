package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

var errOCRSourceChanged = errors.New("OCR source revision or image no longer available")

type ocrSource struct {
	List        int    `json:"list"`
	ID          string `json:"id"`
	Machine     string `json:"m"`
	At          int64  `json:"at"`
	Fingerprint string `json:"fingerprint"`
}

func (c *clipContent) ocrSource() ocrSource {
	return ocrSource{c.List, c.ID, c.Machine, c.At, fmt.Sprintf("%x", sha256.Sum256(c.event))}
}

type ocrResult struct {
	Blob, Config, Text string
	Sensitive          bool
}

type ocrRecord struct {
	Blob      string `json:"blob"`
	Config    string `json:"config"`
	Enc       string `json:"enc,omitempty"` // absent means successfully processed, no text
	Sensitive bool   `json:"sensitive,omitempty"`
}

type ocrAnnotation struct {
	Source  ocrSource   `json:"source"`
	Results []ocrRecord `json:"results"` // newest newly processed configuration is used for search
}

type ocrSearchText struct{ text, path string }

func (ocr *ocrSearchText) available() bool { return regularFile(ocr.path) }

func regularFile(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.Mode().IsRegular()
}

func (c *clipContent) findOCRMedia(videoEnabled bool) (representation, bool) {
	var video representation
	for _, item := range c.Items {
		for _, rep := range item {
			if !blobName.MatchString(rep.B) {
				continue
			}
			if isImageType(rep.T) {
				return rep, true
			}
			if videoEnabled && video.B == "" && isOCRVideoType(rep.T) {
				video = rep
			}
		}
	}
	return video, video.B != ""
}

func (c *clipContent) hasOCRMedia() bool {
	_, ok := c.findOCRMedia(true)
	return ok && machineName.MatchString(c.Machine)
}

func (s *server) ocrPath(source ocrSource) string {
	return filepath.Join(s.dir, "ocr-v1", source.Fingerprint+".json")
}

func (s *server) readOCR(source ocrSource) ([]ocrRecord, error) {
	data, err := os.ReadFile(s.ocrPath(source))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var annotation ocrAnnotation
	if err := json.Unmarshal(data, &annotation); err != nil || annotation.Source != source {
		return nil, errors.New("invalid OCR annotation")
	}
	return annotation.Results, nil
}

type recognizedText struct{ text, cid, path string }

// readRecognizedText reads a clipping's annotation, once: only publishOCR writes one. Called with indexMu held.
func (a *webApp) readRecognizedText(c *clipContent) {
	if c.ocrRead {
		return
	}
	records, err := a.s.readOCR(c.ocrSource())
	if err == nil {
		a.noteRecognizedText(c, records)
	}
	c.ocrRead = true
}

func (a *webApp) noteRecognizedText(c *clipContent, records []ocrRecord) {
	c.recognized = nil
	if len(records) == 0 || c.sealed() {
		return
	}
	r := records[len(records)-1]
	rep, found := c.findOCRMedia(true)
	if !found || rep.B != r.Blob || rep.S || r.Sensitive || r.Enc == "" {
		return
	}
	if text, err := a.sealer.open(r.Enc); err == nil {
		c.recognized = &recognizedText{strings.ToLower(text), a.sealer.cid(text), filepath.Join(a.s.blobDir(c.Machine), rep.B)}
	}
}

// projectOCR lets searches see the text recognized in a clipping's image, unless either is a credential.
func (index *webIndex) projectOCR(c *webClipping) {
	var projection *ocrSearchText
	if r := c.recognized; r != nil && !c.credential() && index.classes[r.cid] != classCredential {
		projection = &ocrSearchText{r.text, r.path}
	}
	c.ocr.Store(projection)
}

// publishOCR stores one completed result for the exact winning put and configuration.
// The caller classifies recognized text before calling. Empty (or whitespace-only) text is a completed result.
func (s *server) publishOCR(source ocrSource, result ocrResult) (bool, error) {
	if result.Config == "" || !blobName.MatchString(result.Blob) {
		return false, errors.New("OCR result requires a configuration and image address")
	}
	a := s.web()
	a.indexMu.Lock()
	defer a.indexMu.Unlock()
	index, err := a.currentIndexHoldingLogs()
	if err != nil {
		return false, err
	}
	defer s.mu.Unlock()
	c := index.byKey[clipKey(source.List, source.ID)]
	if c == nil || !machineName.MatchString(c.Machine) || c.ocrSource() != source {
		return false, errOCRSourceChanged
	}
	rep, found := c.findOCRMedia(true)
	if !found || rep.B != result.Blob || !regularFile(filepath.Join(s.blobDir(c.Machine), rep.B)) {
		return false, errOCRSourceChanged
	}
	records, err := s.readOCR(source)
	if err != nil {
		return false, err
	}
	for _, old := range records {
		if old.Config == result.Config {
			return false, nil
		}
	}
	r := ocrRecord{Blob: rep.B, Config: result.Config, Sensitive: result.Sensitive || c.credential() || c.sealed() || rep.S}
	if text := trimWhiteSpace(result.Text); text != "" {
		nonce := make([]byte, 16)
		if _, err := rand.Read(nonce); err != nil {
			return false, err
		}
		r.Enc = a.sealer.seal(text, nonce)
	}
	records = append(records, r)
	if err := writeOCR(s.ocrPath(source), ocrAnnotation{source, records}); err != nil {
		return false, err
	}
	a.noteRecognizedText(c.clipContent, records)
	index.projectOCR(c)
	return true, nil
}

func writeOCR(path string, annotation ocrAnnotation) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".annotation-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	err = json.NewEncoder(tmp).Encode(annotation)
	if err == nil {
		err = tmp.Sync()
	}
	if err = errors.Join(err, tmp.Close()); err != nil {
		return err
	}
	if err := os.Rename(tmp.Name(), path); err != nil {
		return err
	}
	directory, err := os.Open(dir)
	if err != nil {
		return err
	}
	return errors.Join(directory.Sync(), directory.Close())
}
