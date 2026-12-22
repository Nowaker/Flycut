package main

// Managing clippings across machines: classifying texts, purging clippings everywhere, and finding the
// entries related to one, which the Reclassify and Remove dialogs of every client offer along with it.
//
//	{"v":1,"op":"class","cid":"<hex>","cls":"credential"|"plain","at":<ms>,"m":"<machine>"}
//	{"v":1,"op":"purge","list":<n>,"id":"<clip id>","at":<ms>,"m":"<machine>"}
//
// A class event names a text by its content id (cid.go), whatever list or machine holds it; per cid the
// newest one wins. A purge is a tombstone: every put or del of that (list, id) made at or before it is
// void. When a write brings purge lines, the server scrubs every other machine's log of the lines they
// void and deletes the blobs only those lines referred to, at once: purged data doesn't wait out the
// grace a log replacement gives blobs. The owner of a scrubbed log notices at its next upload (the size
// no longer matches) and sends its own copy again, by then with the purge applied.
//
//	POST /v1/archive/related   (token)            {"list":0,"id":"..."} or {"text":"..."}
//	POST /web/api/related      (web session)      same; credential variants come without their text
//	POST /web/api/classify     (web session)      {"cids":[...],"cls":"credential"|"plain"}
//	POST /web/api/purge        (web session)      {"clippings":[{"list":0,"id":"..."}]}
//
// The web history writes its classify and purge events into a log of its own, flycut-web.jsonl, which
// the clients read like any machine's.

import (
	"bufio"
	"bytes"
	"encoding/json"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	webMachine        = "flycut-web"
	relatedMinRunes   = 6
	relatedMaxGroups  = 200
	maxManagedPerCall = 10000
)

// writeLogFile replaces a machine's log atomically. Called with s.mu held.
func (s *server) writeLogFile(machine string, data []byte) error {
	tmp, err := os.CreateTemp(s.dir, "."+machine+".*.tmp")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if s.replaced == nil {
		s.replaced = map[string]int64{}
	}
	s.replaced[machine]++
	return os.Rename(tmp.Name(), s.path(machine))
}

// appendLines appends whole lines to a machine's log and syncs them. Called with s.mu held.
func (s *server) appendLines(machine string, lines []byte) error {
	f, err := os.OpenFile(s.path(machine), os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	if _, err := f.Write(lines); err != nil {
		return err
	}
	return f.Sync()
}

type clipChange struct {
	Op   string `json:"op"`
	List int    `json:"list"`
	ID   string `json:"id"`
	At   int64  `json:"at"`
}

// purgesIn returns, per (list, id), the newest purge among the lines.
func purgesIn(lines []byte) map[string]int64 {
	purges := map[string]int64{}
	if !bytes.Contains(lines, []byte(`"purge"`)) {
		return purges
	}
	scanner := bufio.NewScanner(bytes.NewReader(lines))
	scanner.Buffer(make([]byte, 1<<20), maxBody)
	for scanner.Scan() {
		var e clipChange
		if !bytes.Contains(scanner.Bytes(), []byte(`"purge"`)) || json.Unmarshal(scanner.Bytes(), &e) != nil ||
			e.Op != "purge" || e.ID == "" {
			continue
		}
		key := clipKey(e.List, e.ID)
		if at, known := purges[key]; !known || e.At > at {
			purges[key] = e.At
		}
	}
	return purges
}

// scrubLines drops the put and del lines the purges void, returning what is kept and what was dropped.
func scrubLines(data []byte, purges map[string]int64) (kept, dropped []byte) {
	for len(data) > 0 {
		end := bytes.IndexByte(data, '\n') + 1
		if end == 0 {
			end = len(data)
		}
		line := data[:end]
		data = data[end:]
		var e clipChange
		if bytes.Contains(line, []byte(`"id"`)) && json.Unmarshal(line, &e) == nil && (e.Op == "put" || e.Op == "del") {
			if at, purged := purges[clipKey(e.List, e.ID)]; purged && e.At <= at {
				dropped = append(dropped, line...)
				continue
			}
		}
		kept = append(kept, line...)
	}
	return kept, dropped
}

// scrubPurged removes what the purges void from every log but the writer's, and the blobs only the removed
// lines referred to. Called with s.mu held, after the writer's lines are stored.
func (s *server) scrubPurged(writer string, purges map[string]int64) {
	if len(purges) == 0 {
		return
	}
	paths, err := filepath.Glob(filepath.Join(s.dir, "*.jsonl"))
	if err != nil {
		return
	}
	for _, path := range paths {
		machine := strings.TrimSuffix(filepath.Base(path), ".jsonl")
		if machine == writer || !machineName.MatchString(machine) {
			continue
		}
		data, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		kept, dropped := scrubLines(data, purges)
		if len(dropped) == 0 {
			continue
		}
		if err := s.writeLogFile(machine, kept); err != nil {
			log.Printf("scrub: cannot rewrite %s's log: %v", machine, err)
			continue
		}
		still := blobAddresses(kept)
		removedBlobs := 0
		for address := range blobAddresses(dropped) {
			if !still[address] && os.Remove(filepath.Join(s.blobDir(machine), address)) == nil {
				removedBlobs++
			}
		}
		log.Printf("scrub: removed %d bytes of purged clippings and %d blobs from %s's log", len(dropped), removedBlobs, machine)
	}
}

type equalClipping struct {
	ID   string `json:"id"`
	List int    `json:"list"`
	M    string `json:"m"`
	Ts   int64  `json:"ts"`
	App  string `json:"app,omitempty"`
}

type clipRef struct {
	ID   string `json:"id"`
	List int    `json:"list"`
}

type relatedTarget struct {
	CID        string `json:"cid"`
	Length     int    `json:"length"`
	Credential bool   `json:"credential"`
}

type relatedEqual struct {
	Count     int             `json:"count"`
	First     int64           `json:"first"`
	Last      int64           `json:"last"`
	Clippings []equalClipping `json:"clippings"`
}

type relatedGroup struct {
	CID        string    `json:"cid"`
	Text       string    `json:"text,omitempty"`
	Length     int       `json:"length"`
	Credential bool      `json:"credential"`
	Masked     string    `json:"masked,omitempty"`
	Count      int       `json:"count"`
	First      int64     `json:"first"`
	Last       int64     `json:"last"`
	Clippings  []clipRef `json:"clippings"`
	trimmed    string
}

type relatedAnswer struct {
	Target     relatedTarget  `json:"target"`
	Equal      relatedEqual   `json:"equal"`
	Containing []relatedGroup `json:"containing"`
}

type relatedRequest struct {
	List int     `json:"list"`
	ID   string  `json:"id"`
	Text *string `json:"text"`
}

func (e *relatedEqual) add(c *webClipping) {
	if e.Count == 0 || c.Ts < e.First {
		e.First = c.Ts
	}
	e.Last = max(e.Last, c.Ts)
	e.Count++
	e.Clippings = append(e.Clippings, equalClipping{ID: c.ID, List: c.List, M: c.Machine, Ts: c.Ts, App: c.App})
}

// related finds the live clippings equal to the target (same content id, other than the target itself) and
// the text clippings containing it, one group per text. With texts false, credential groups come without text.
// The clients (texts true) also hear of hidden relayed copies, which they may still list; the page covers them
// itself when it removes or reclassifies the clipping shown.
func (index *webIndex) related(target *webClipping, text string, texts bool) relatedAnswer {
	answer := relatedAnswer{Equal: relatedEqual{Clippings: []equalClipping{}}, Containing: []relatedGroup{}}
	trimmed := trimWhiteSpace(text)
	if target != nil {
		answer.Target = relatedTarget{CID: target.cid, Length: target.length, Credential: target.credential()}
		trimmed = target.trimmed
		if target.Described {
			return answer
		}
	} else {
		cid := index.sealer.cid(text)
		answer.Target = relatedTarget{CID: cid, Length: utf8.RuneCountInString(text), Credential: index.classes[cid] == classCredential}
	}
	cid := answer.Target.CID
	for _, c := range index.byCID[cid] {
		if (texts || !c.hidden) && (target == nil || c.List != target.List || c.ID != target.ID) {
			answer.Equal.add(c)
		}
	}
	sort.Slice(answer.Equal.Clippings, func(i, j int) bool { return answer.Equal.Clippings[i].Ts > answer.Equal.Clippings[j].Ts })

	if utf8.RuneCountInString(trimmed) < relatedMinRunes {
		return answer
	}
	groups := map[string]*relatedGroup{}
	lists := index.lists[:]
	if texts {
		lists = append(append([][]*webClipping{}, lists...), index.hidden[:]...)
	}
	for _, list := range lists {
		for _, c := range list {
			if c.Described || c.cid == cid || !strings.Contains(c.trimmed, trimmed) {
				continue
			}
			g := groups[c.trimmed]
			if g == nil {
				g = &relatedGroup{CID: c.cid, Length: utf8.RuneCountInString(c.trimmed), First: c.Ts, Clippings: []clipRef{}, trimmed: c.trimmed}
				groups[c.trimmed] = g
			}
			g.Credential = g.Credential || c.credential()
			g.First, g.Last = min(g.First, c.Ts), max(g.Last, c.Ts)
			g.Count++
			g.Clippings = append(g.Clippings, clipRef{ID: c.ID, List: c.List})
		}
	}
	for _, g := range groups {
		if texts || !g.Credential {
			g.Text = g.trimmed
		}
		if g.Credential {
			g.Masked = index.mask(g.trimmed)
		}
		answer.Containing = append(answer.Containing, *g)
	}
	sort.Slice(answer.Containing, func(i, j int) bool {
		a, b := answer.Containing[i], answer.Containing[j]
		if a.Last != b.Last {
			return a.Last > b.Last
		}
		return a.CID < b.CID
	})
	if len(answer.Containing) > relatedMaxGroups {
		answer.Containing = answer.Containing[:relatedMaxGroups]
	}
	return answer
}

// relatedFor reads a related request and answers it.
func relatedFor(w http.ResponseWriter, r *http.Request, index *webIndex, texts bool) {
	var body relatedRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxBody)).Decode(&body); err != nil || (body.ID == "" && body.Text == nil) {
		http.Error(w, `send {"list": 0, "id": "..."} or {"text": "..."}`, http.StatusBadRequest)
		return
	}
	if body.Text != nil {
		writeJSON(w, index.related(nil, *body.Text, texts))
		return
	}
	c := index.byKey[clipKey(body.List, body.ID)]
	if c == nil {
		http.Error(w, "no such clipping", http.StatusNotFound)
		return
	}
	writeJSON(w, index.related(c, "", texts))
}

// POST /v1/archive/related: clients hold the token, so every group comes with its text.
func (s *server) serveArchiveRelated(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	index, err := s.web().currentIndex()
	if err != nil {
		http.Error(w, "cannot read the logs", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	relatedFor(w, r, index, true)
}

func (a *webApp) serveWebRelated(w http.ResponseWriter, r *http.Request) {
	if !scriptRequest(r) {
		http.Error(w, "ask from the page", http.StatusForbidden)
		return
	}
	index, err := a.currentIndex()
	if err != nil {
		http.Error(w, "cannot read the logs", http.StatusInternalServerError)
		return
	}
	relatedFor(w, r, index, false)
}

// writeWebEvents stores the web history's own events and scrubs what its purges void.
func (s *server) writeWebEvents(events []map[string]any) error {
	var lines []byte
	for _, e := range events {
		line, err := json.Marshal(e)
		if err != nil {
			return err
		}
		lines = append(append(lines, line...), '\n')
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.appendLines(webMachine, lines); err != nil {
		return err
	}
	s.scrubPurged(webMachine, purgesIn(lines))
	return nil
}

func decodeManaged(w http.ResponseWriter, r *http.Request, into any) bool {
	if !scriptRequest(r) {
		http.Error(w, "send it from the page", http.StatusForbidden)
		return false
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(into); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return false
	}
	return true
}

func (a *webApp) serveClassify(w http.ResponseWriter, r *http.Request) {
	var body struct {
		CIDs []string `json:"cids"`
		Cls  string   `json:"cls"`
	}
	if !decodeManaged(w, r, &body) {
		return
	}
	if (body.Cls != classCredential && body.Cls != classPlain) || len(body.CIDs) == 0 || len(body.CIDs) > maxManagedPerCall {
		http.Error(w, `send {"cids": [...], "cls": "credential" or "plain"}`, http.StatusBadRequest)
		return
	}
	index, err := a.currentIndex()
	if err != nil {
		http.Error(w, "cannot read the logs", http.StatusInternalServerError)
		return
	}
	at := time.Now().UnixMilli()
	events := []map[string]any{}
	seen := map[string]bool{}
	cids := body.CIDs
	for _, cid := range body.CIDs {
		if !cidName.MatchString(cid) {
			http.Error(w, "bad content id", http.StatusBadRequest)
			return
		}
		// A hidden copy's text can differ: a byte order mark, or an image read a little differently.
		for _, c := range index.byCID[cid] {
			for _, copied := range c.copies {
				if copied.cid != "" {
					cids = append(cids, copied.cid)
				}
			}
		}
	}
	for _, cid := range cids {
		if !seen[cid] {
			seen[cid] = true
			events = append(events, map[string]any{"v": 1, "op": "class", "cid": cid, "cls": body.Cls, "at": at, "m": webMachine})
		}
	}
	if err := a.s.writeWebEvents(events); err != nil {
		http.Error(w, "cannot write the log", http.StatusInternalServerError)
		return
	}
	log.Printf("web: classified %d texts as %s for %s", len(events), body.Cls, remoteOf(r))
	writeJSON(w, map[string]int{"classified": len(events)})
}

func (a *webApp) servePurge(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Clippings []clipRef `json:"clippings"`
	}
	if !decodeManaged(w, r, &body) {
		return
	}
	if len(body.Clippings) == 0 || len(body.Clippings) > maxManagedPerCall {
		http.Error(w, `send {"clippings": [{"list": 0, "id": "..."}]}`, http.StatusBadRequest)
		return
	}
	index, err := a.currentIndex()
	if err != nil {
		http.Error(w, "cannot read the logs", http.StatusInternalServerError)
		return
	}
	now := time.Now().UnixMilli()
	events := []map[string]any{}
	var ids []string
	seen := map[string]bool{}
	refs := body.Clippings
	for _, ref := range body.Clippings {
		if c := index.byKey[clipKey(ref.List, ref.ID)]; c != nil {
			for _, copied := range c.copies {
				refs = append(refs, clipRef{ID: copied.ID, List: copied.List})
			}
		}
	}
	for _, ref := range refs {
		key := clipKey(ref.List, ref.ID)
		if ref.ID == "" || (ref.List != 0 && ref.List != 1) {
			http.Error(w, "bad clipping", http.StatusBadRequest)
			return
		}
		if seen[key] {
			continue
		}
		seen[key] = true
		// At or after the change it voids, even when that machine's clock is ahead of this one.
		at := now
		if c := index.byKey[key]; c != nil {
			at = max(at, c.At)
		}
		events = append(events, map[string]any{"v": 1, "op": "purge", "list": ref.List, "id": ref.ID, "at": at, "m": webMachine})
		ids = append(ids, key)
	}
	if err := a.s.writeWebEvents(events); err != nil {
		http.Error(w, "cannot write the log", http.StatusInternalServerError)
		return
	}
	log.Printf("web: purged %d clippings (%s) for %s", len(events), strings.Join(ids, " "), remoteOf(r))
	writeJSON(w, map[string]int{"purged": len(events)})
}
