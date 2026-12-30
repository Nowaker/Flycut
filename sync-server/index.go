package main

// The index: every log merged the way the clients merge them, for the web history and the archive search.
//
// It is never out of date. Every request asks for the current index, and currentIndex first applies whatever
// was written since, so nothing removed or masked is ever answered from an older one. What each log says is
// kept in memory: an appended line costs reading that line, a replaced log costs reading that log, and only
// the merge runs again. All of it happens under indexMu. Writing a log takes server.mu alone, so syncing
// never waits for the index.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"unicode/utf8"
)

// How much of a log's end is remembered to recognize that it has only grown since.
const logTailBytes = 4096

type logEvent struct {
	V         int                `json:"v"`
	Op        string             `json:"op"`
	List      int                `json:"list"`
	ID        string             `json:"id"`
	At        int64              `json:"at"`
	M         string             `json:"m"`
	Rank      float64            `json:"rank"`
	Contents  *string            `json:"contents"`
	Enc       string             `json:"enc"`
	Type      string             `json:"type"`
	App       string             `json:"app"`
	Ts        int64              `json:"ts"`
	Items     [][]representation `json:"items"`
	Described bool               `json:"described"`
	Cls       string             `json:"cls"`
	CID       string             `json:"cid"`
	Relayed   bool               `json:"relayed"`

	RecognizedText bool   `json:"recognizedText"`
	ItemsLabel     string `json:"itemsLabel"`
}

// What a put event says of a clipping, and what follows from that alone. Indexes share it, so it doesn't
// change. Sealed clippings have Enc.
type clipContent struct {
	ID, Machine, App, Type, Enc string
	List                        int
	At, Ts                      int64
	Rank                        float64
	Described                   bool
	Items                       [][]representation
	Relayed                     bool            // a copy Universal Clipboard brought from another device (relayed.go)
	Label                       string          // what the items are, when the text was read from them (heading.go)
	event                       json.RawMessage // the put event as stored in its log
	text, trimmed               string          // opened if sealed; trimmed of White_Space
	length                      int
	cid, fingerprint            string // a text clipping's content id; its pasteboard data's addresses
	unreadable                  bool   // sealed with another token: no client can read it either

	// Worked out when first needed. Only the holder of indexMu reads or writes these.
	maskedText string
	ocrRead    bool
	recognized *recognizedText // what its image says, unless that is sensitive (ocr.go)
}

// A clipping as one index shows it.
type webClipping struct {
	*clipContent
	cls    string         // its text's classification, if any
	masked string         // shown in place of a credential's text (credentials.go)
	hidden bool           // a relayed copy of a clipping shown instead (relayed.go)
	copies []*webClipping // the relayed copies this clipping is shown for
	ocr    atomic.Pointer[ocrSearchText]
}

func (c *clipContent) sealed() bool { return c.Enc != "" }

// A classification wins; without one, the machine's own detector decided when it sealed the clipping.
func (c *webClipping) credential() bool {
	if c.cls != "" {
		return c.cls == classCredential
	}
	return c.sealed()
}

const (
	classCredential = "credential"
	classPlain      = "plain"
)

type webIndex struct {
	signature string
	lists     [2][]*webClipping // the clippings to show
	hidden    [2][]*webClipping // relayed copies of them; byKey and byCID hold these too
	byKey     map[string]*webClipping
	byCID     map[string][]*webClipping
	classes   map[string]string
	sealer    *sealer
	mask      func(text string) string
}

func clipKey(list int, id string) string { return strconv.Itoa(list) + "/" + id }

// Whether a change made at (at, machine) beats one made at (otherAt, otherMachine), as in FlycutFolderSync.
func newer(at int64, machine string, otherAt int64, otherMachine string) bool {
	if at != otherAt {
		return at > otherAt
	}
	return machine > otherMachine
}

type clipState struct {
	at      int64
	machine string
	clip    *clipContent // nil: deleted
}

type classState struct {
	at           int64
	machine, cls string
}

type clearState struct {
	at      int64
	machine string
}

// history is what some events come to, whatever their order: per clipping the put or del with the greatest
// (at, m), per clipping the newest purge, per content id the newest class, per list the newest clear.
type history struct {
	clips   map[string]clipState
	purges  map[string]int64
	classes map[string]classState
	clears  [2]clearState
}

func newHistory() *history {
	return &history{clips: map[string]clipState{}, purges: map[string]int64{}, classes: map[string]classState{}}
}

func (h *history) addClip(key string, s clipState) {
	if old, known := h.clips[key]; !known || newer(s.at, s.machine, old.at, old.machine) {
		h.clips[key] = s
	}
}

func (h *history) addPurge(key string, at int64) {
	if old, known := h.purges[key]; !known || at > old {
		h.purges[key] = at
	}
}

func (h *history) addClass(cid string, c classState) {
	if old, known := h.classes[cid]; !known || newer(c.at, c.machine, old.at, old.machine) {
		h.classes[cid] = c
	}
}

func (h *history) addClear(list int, c clearState) {
	if newer(c.at, c.machine, h.clears[list].at, h.clears[list].machine) {
		h.clears[list] = c
	}
}

func (h *history) add(other *history) {
	for key, s := range other.clips {
		h.addClip(key, s)
	}
	for key, at := range other.purges {
		h.addPurge(key, at)
	}
	for cid, c := range other.classes {
		h.addClass(cid, c)
	}
	for list, c := range other.clears {
		h.addClear(list, c)
	}
}

// addLine applies one line of a log. A clipping the previous history of that log holds from the same line keeps
// its content, so replacing a log doesn't open, mask or look up again what stayed.
func (h *history) addLine(line []byte, s *sealer, previous *history) {
	var e logEvent
	if json.Unmarshal(line, &e) != nil || e.V != 1 {
		return
	}
	if e.Op == "class" {
		if cidName.MatchString(e.CID) && (e.Cls == classCredential || e.Cls == classPlain) {
			h.addClass(e.CID, classState{e.At, e.M, e.Cls})
		}
		return
	}
	if e.List != 0 && e.List != 1 {
		return
	}
	if e.Op == "clear" {
		h.addClear(e.List, clearState{e.At, e.M})
		return
	}
	if e.ID == "" {
		return
	}
	key := clipKey(e.List, e.ID)
	switch e.Op {
	case "purge":
		h.addPurge(key, e.At)
	case "del":
		h.addClip(key, clipState{e.At, e.M, nil})
	case "put":
		state := clipState{e.At, e.M, nil}
		if old, known := h.clips[key]; known && !newer(e.At, e.M, old.at, old.machine) {
			return
		}
		if e.Contents != nil || e.Enc != "" {
			if previous != nil {
				state.clip = previous.clips[key].clip
			}
			if state.clip == nil || !bytes.Equal(state.clip.event, line) {
				state.clip = newClipContent(&e, line, s)
			}
		}
		h.addClip(key, state)
	}
}

func newClipContent(e *logEvent, line []byte, s *sealer) *clipContent {
	c := &clipContent{ID: e.ID, Machine: e.M, App: e.App, Type: e.Type, Enc: e.Enc, List: e.List, At: e.At, Ts: e.Ts,
		Rank: e.Rank, Described: e.Described, Items: e.Items, event: bytes.Clone(line)}
	c.Relayed = e.Relayed || c.hasUniversalClipboardMarker()
	c.fingerprint = c.dataFingerprint()
	if e.Contents != nil {
		c.text = *e.Contents
	}
	if c.sealed() {
		opened, err := s.open(c.Enc)
		if err != nil {
			c.unreadable = true
			return c
		}
		c.text = opened
	}
	if e.RecognizedText || c.Relayed && c.hasImage() {
		c.Label = e.ItemsLabel
		c.removeRecognizedTextHeading(e.RecognizedText)
	}
	c.length = utf8.RuneCountInString(c.text)
	c.trimmed = trimWhiteSpace(c.text)
	if !c.Described {
		c.cid = s.cid(c.text)
	}
	return c
}

// newIndex lists what a history leaves: a del leaves a clipping removed, a purge removes every change made at or
// before it (a tombstone, as the scrub in manage.go treats it), and a clear removes what was last changed before
// it. Equal clippings are all kept: clients hide duplicates for display, but each copy is its own clipping, with
// its own id, machine and time. Only with mergeRelayed are relayed copies set apart (relayed.go).
func newIndex(h *history, s *sealer, mask func(text string) string, mergeRelayed bool) *webIndex {
	index := &webIndex{byKey: make(map[string]*webClipping, len(h.clips)), byCID: map[string][]*webClipping{},
		classes: map[string]string{}, sealer: s, mask: mask}
	for cid, c := range h.classes {
		index.classes[cid] = c.cls
	}
	for key, state := range h.clips {
		content := state.clip
		if content == nil || content.unreadable ||
			!newer(state.at, state.machine, h.clears[content.List].at, h.clears[content.List].machine) {
			continue
		}
		if at, purged := h.purges[key]; purged && state.at <= at {
			continue
		}
		c := &webClipping{clipContent: content}
		if !c.Described {
			c.cls = index.classes[c.cid]
		}
		if c.credential() {
			if content.maskedText == "" {
				content.maskedText = mask(content.text)
			}
			c.masked = content.maskedText
		}
		index.byKey[key] = c
		index.lists[c.List] = append(index.lists[c.List], c)
	}
	for list, clips := range index.lists {
		sort.Slice(clips, func(i, j int) bool {
			if clips[i].Rank != clips[j].Rank {
				return clips[i].Rank > clips[j].Rank
			}
			return clips[i].ID > clips[j].ID
		})
		for _, c := range clips {
			if !c.Described {
				index.byCID[c.cid] = append(index.byCID[c.cid], c)
			}
		}
		if mergeRelayed {
			index.lists[list], index.hidden[list] = hideRelayedCopies(clips)
		}
	}
	return index
}

// A log as far as it was read.
type knownLog struct {
	info     os.FileInfo
	replaced int64  // server.replaced when it was read
	offset   int64  // after the last whole line read
	tail     []byte // what is right before offset
	history  *history
}

type logFile struct {
	machine  string
	info     os.FileInfo
	replaced int64
	file     *os.File // open if it changed since it was read
}

// changedLogs looks at every log, and opens those that changed since they were read. It holds server.mu for no
// longer than that, and the open files keep what they said at that moment.
func (s *server) changedLogs(read map[string]*knownLog) (logs []logFile, signature string, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	logs, signature, err = s.statLogs()
	for i := range logs {
		l := &logs[i]
		if old := read[l.machine]; old != nil && old.replaced == l.replaced && os.SameFile(old.info, l.info) &&
			old.info.Size() == l.info.Size() && old.info.ModTime().Equal(l.info.ModTime()) {
			continue
		}
		if l.file, err = os.Open(s.path(l.machine)); err != nil {
			closeLogs(logs)
			return nil, "", err
		}
	}
	return logs, signature, err
}

func closeLogs(logs []logFile) {
	for _, l := range logs {
		if l.file != nil {
			l.file.Close()
		}
	}
}

// statLogs lists the logs by name; the signature changes with any of them. Called with s.mu held.
func (s *server) statLogs() ([]logFile, string, error) {
	paths, err := filepath.Glob(filepath.Join(s.dir, "*.jsonl"))
	if err != nil {
		return nil, "", err
	}
	sort.Strings(paths)
	var signature strings.Builder
	var logs []logFile
	for _, path := range paths {
		machine := strings.TrimSuffix(filepath.Base(path), ".jsonl")
		if !machineName.MatchString(machine) {
			continue
		}
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		fmt.Fprintf(&signature, "%s:%d:%d:%d;", machine, info.Size(), info.ModTime().UnixNano(), s.replaced[machine])
		logs = append(logs, logFile{machine: machine, info: info, replaced: s.replaced[machine]})
	}
	return logs, signature.String(), nil
}

// read brings what is known of a log up to date with its open file: from where the last read ended if the log
// has only grown since, else from the start.
func (l *logFile) read(old *knownLog, s *sealer) (*knownLog, error) {
	size := l.info.Size()
	next := &knownLog{info: l.info, replaced: l.replaced}
	var previous *history
	if old != nil {
		previous = old.history
		if old.replaced == l.replaced && os.SameFile(old.info, l.info) && size > old.info.Size() {
			tail := make([]byte, len(old.tail))
			if _, err := l.file.ReadAt(tail, old.offset-int64(len(tail))); err != nil {
				return nil, err
			}
			if bytes.Equal(tail, old.tail) {
				next.history, next.offset, next.tail = old.history, old.offset, old.tail
			}
		}
	}
	if next.history == nil {
		next.history = newHistory()
	}
	added := make([]byte, size-next.offset)
	if _, err := io.ReadFull(io.NewSectionReader(l.file, next.offset, size-next.offset), added); err != nil {
		return nil, err
	}
	for start := 0; start < len(added); {
		end := bytes.IndexByte(added[start:], '\n')
		if end < 0 {
			// Unfinished, or a log that doesn't end its last line; read again once there is more.
			next.history.addLine(added[start:], s, previous)
			break
		}
		next.history.addLine(added[start:start+end], s, previous)
		start += end + 1
		next.offset += int64(end + 1)
	}
	if whole := added[:bytes.LastIndexByte(added, '\n')+1]; len(whole) > 0 {
		next.tail = bytes.Clone(whole[max(0, len(whole)-logTailBytes):])
	}
	return next, nil
}

func (a *webApp) currentIndex() (*webIndex, error) {
	a.indexMu.Lock()
	defer a.indexMu.Unlock()
	return a.currentIndexLocked()
}

// Called with indexMu held.
func (a *webApp) currentIndexLocked() (*webIndex, error) {
	logs, signature, err := a.s.changedLogs(a.logs)
	if err != nil {
		return nil, err
	}
	defer closeLogs(logs)
	if a.index != nil && a.index.signature == signature {
		return a.index, nil
	}
	rules, err := loadCredentialRules()
	if err != nil {
		return nil, err
	}
	read := make(map[string]*knownLog, len(logs))
	merged := newHistory()
	for i := range logs {
		l := &logs[i]
		read[l.machine] = a.logs[l.machine]
		if l.file != nil {
			if read[l.machine], err = l.read(a.logs[l.machine], a.sealer); err != nil {
				return nil, fmt.Errorf("%s: %w", l.machine, err)
			}
		}
		merged.add(read[l.machine].history)
	}
	index := newIndex(merged, a.sealer, func(text string) string { return rules.mask(text, !a.s.hideCredentialStart) },
		!a.s.showRelayedCopies)
	index.signature = signature
	for _, c := range index.byKey {
		if c.hasOCRMedia() {
			a.readRecognizedText(c.clipContent)
			index.projectOCR(c)
		}
	}
	a.logs, a.index = read, index
	return index, nil
}

// currentIndexHoldingLogs returns the current index with server.mu held, so no log changes before the caller
// releases it. Called with indexMu held.
func (a *webApp) currentIndexHoldingLogs() (*webIndex, error) {
	for {
		index, err := a.currentIndexLocked()
		if err != nil {
			return nil, err
		}
		a.s.mu.Lock()
		if _, signature, err := a.s.statLogs(); err == nil && signature == index.signature {
			return index, nil
		}
		a.s.mu.Unlock()
	}
}
