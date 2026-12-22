// flycut-sync-server keeps Flycut clipboard history logs for a user's machines.
//
// It stores exactly what the folder sync stores in a shared folder: one append-only
// <machine>.jsonl per machine, each line one JSON event. Merging happens in the clients; the
// server only checks that each line is a JSON object, and scrubs purged clippings from every
// log when a purge arrives (manage.go).
//
//	GET  /v1/logs                    [{"machine":"m4max-1a2b3c4d","size":1234}, ...]
//	GET  /v1/logs/<machine>?from=N   the log's bytes from offset N; X-Log-Size has the full size
//	POST /v1/logs/<machine>          append complete lines; 409 with X-Log-Size if X-Log-Offset isn't the current size
//	PUT  /v1/logs/<machine>          replace the log (after a client compacts it)
//	/v1/blobs/<machine>/...          pasteboard data the logs refer to (blobs.go)
//	GET  /v1/archive/search?q=...    search the merged history of every machine (archive.go)
//	POST /v1/archive/related         a clipping's equal copies and the texts containing it (manage.go)
//	/v1/web/...                      web history sign-in settings (webauth.go)
//	/web/                            the web history, for a browser (web.go)
//
// Clients seal credential clippings in their logs (seal.go); `flycut-sync-server reveal` reads them back.
//
// Every /v1 request needs "Authorization: Bearer <token>", the token read from -token-file; /web/ has its own sign-in.
package main

import (
	"bytes"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const maxBody = 64 << 20

var machineName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`)

type server struct {
	dir   string
	token []byte
	mu    sync.Mutex // serializes writes; reads go through the filesystem
	// How many times each log was replaced since the start, so the index doesn't take a new one for the old one grown.
	replaced map[string]int64

	webOnce  sync.Once
	webState *webApp

	// The web history shows nothing of a credential, not even its static start ("glpat-").
	hideCredentialStart bool
	// The web history and the archive search show a Universal Clipboard copy beside its original (relayed.go).
	showRelayedCopies bool
}

func (s *server) path(machine string) string {
	return filepath.Join(s.dir, machine+".jsonl")
}

func (s *server) authorized(r *http.Request) bool {
	given, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	return ok && subtle.ConstantTimeCompare([]byte(given), s.token) == 1
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/" || r.URL.Path == "/web" || strings.HasPrefix(r.URL.Path, "/web/") {
		s.serveWeb(w, r)
		return
	}
	if !s.authorized(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if rest, ok := strings.CutPrefix(r.URL.Path, "/v1/web/"); ok {
		s.serveWebSettings(w, r, rest)
		return
	}
	if rest, ok := strings.CutPrefix(r.URL.Path, "/v1/blobs/"); ok {
		s.serveBlobs(w, r, rest)
		return
	}
	if rest, ok := strings.CutPrefix(r.URL.Path, "/v1/archive/"); ok {
		s.serveArchive(w, r, rest)
		return
	}
	rest, ok := strings.CutPrefix(r.URL.Path, "/v1/logs")
	switch {
	case !ok:
		http.NotFound(w, r)
	case rest == "" || rest == "/":
		if r.Method != http.MethodGet {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		s.list(w)
	default:
		machine := strings.TrimPrefix(rest, "/")
		if !machineName.MatchString(machine) {
			http.Error(w, "bad machine name", http.StatusBadRequest)
			return
		}
		switch r.Method {
		case http.MethodGet:
			s.read(w, r, machine)
		case http.MethodPost:
			s.append(w, r, machine)
		case http.MethodPut:
			s.replace(w, r, machine)
		default:
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		}
	}
}

type logInfo struct {
	Machine string `json:"machine"`
	Size    int64  `json:"size"`
}

func (s *server) list(w http.ResponseWriter) {
	entries, err := os.ReadDir(s.dir)
	if err != nil {
		http.Error(w, "cannot list logs", http.StatusInternalServerError)
		return
	}
	logs := []logInfo{}
	for _, e := range entries {
		machine, ok := strings.CutSuffix(e.Name(), ".jsonl")
		if !ok || !e.Type().IsRegular() || !machineName.MatchString(machine) {
			continue
		}
		if info, err := e.Info(); err == nil {
			logs = append(logs, logInfo{machine, info.Size()})
		}
	}
	sort.Slice(logs, func(i, j int) bool { return logs[i].Machine < logs[j].Machine })
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(logs)
}

func (s *server) read(w http.ResponseWriter, r *http.Request, machine string) {
	from, _ := strconv.ParseInt(r.URL.Query().Get("from"), 10, 64)
	f, err := os.Open(s.path(machine))
	if errors.Is(err, os.ErrNotExist) {
		http.NotFound(w, r)
		return
	} else if err != nil {
		http.Error(w, "cannot read log", http.StatusInternalServerError)
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		http.Error(w, "cannot read log", http.StatusInternalServerError)
		return
	}
	if from < 0 || from > info.Size() {
		from = 0
	}
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("X-Log-Size", strconv.FormatInt(info.Size(), 10))
	f.Seek(from, io.SeekStart)
	io.CopyN(w, f, info.Size()-from)
}

// Only whole lines that are JSON objects are stored, so a reader never gets half an event.
func validLines(body []byte) error {
	if len(body) == 0 {
		return nil
	}
	if body[len(body)-1] != '\n' {
		return errors.New("body must end with a newline")
	}
	for i, line := range bytes.Split(body[:len(body)-1], []byte("\n")) {
		var event map[string]any
		if err := json.Unmarshal(line, &event); err != nil {
			return fmt.Errorf("line %d is not a JSON object", i+1)
		}
	}
	return nil
}

func readBody(w http.ResponseWriter, r *http.Request) ([]byte, bool) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		http.Error(w, "body too large or unreadable", http.StatusRequestEntityTooLarge)
		return nil, false
	}
	if err := validLines(body); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return nil, false
	}
	return body, true
}

// Appends are conditional on the client's idea of the current size, so a retried request
// can't store the same lines twice and a client whose copy was replaced finds out.
func (s *server) append(w http.ResponseWriter, r *http.Request, machine string) {
	body, ok := readBody(w, r)
	if !ok {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	f, err := os.OpenFile(s.path(machine), os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		http.Error(w, "cannot write log", http.StatusInternalServerError)
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		http.Error(w, "cannot write log", http.StatusInternalServerError)
		return
	}
	size := info.Size()
	if expected := r.Header.Get("X-Log-Offset"); expected != "" && expected != strconv.FormatInt(size, 10) {
		w.Header().Set("X-Log-Size", strconv.FormatInt(size, 10))
		http.Error(w, "offset mismatch", http.StatusConflict)
		return
	}
	if _, err := f.Write(body); err != nil {
		http.Error(w, "cannot write log", http.StatusInternalServerError)
		return
	}
	if err := f.Sync(); err != nil {
		http.Error(w, "cannot write log", http.StatusInternalServerError)
		return
	}
	s.scrubPurged(machine, purgesIn(body))
	w.Header().Set("X-Log-Size", strconv.FormatInt(size+int64(len(body)), 10))
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) replace(w http.ResponseWriter, r *http.Request, machine string) {
	body, ok := readBody(w, r)
	if !ok {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.writeLogFile(machine, body); err != nil {
		http.Error(w, "cannot write log", http.StatusInternalServerError)
		return
	}
	s.removeUnreferencedBlobs(machine, body)
	s.scrubPurged(machine, purgesIn(body))
	w.Header().Set("X-Log-Size", strconv.Itoa(len(body)))
	w.WriteHeader(http.StatusNoContent)
}

// listenAddresses turns -listen, a comma-separated list of host:port, into the addresses to bind: an
// IP as given, or every address a host name resolves to, so a Tailscale name covers both its IPv4 and
// IPv6 address. Clipboard history is private, so none of them may be the address that means every interface.
func listenAddresses(list string) ([]string, error) {
	var addrs []string
	for _, addr := range strings.Split(list, ",") {
		resolved, err := resolveListenAddress(strings.TrimSpace(addr))
		if err != nil {
			return nil, err
		}
		addrs = append(addrs, resolved...)
	}
	return addrs, nil
}

func resolveListenAddress(addr string) ([]string, error) {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	if host == "" {
		return nil, fmt.Errorf("refusing to listen on all interfaces (%q); give a loopback or Tailscale address or name", addr)
	}
	ips := []string{host}
	if net.ParseIP(host) == nil {
		if ips, err = net.LookupHost(host); err != nil {
			return nil, fmt.Errorf("cannot resolve %s: %w", host, err)
		}
	}
	addrs := make([]string, 0, len(ips))
	for _, ip := range ips {
		if parsed := net.ParseIP(ip); parsed == nil || parsed.IsUnspecified() {
			return nil, fmt.Errorf("refusing to listen on all interfaces (%q); give a loopback or Tailscale address or name", addr)
		}
		addrs = append(addrs, net.JoinHostPort(ip, port))
	}
	return addrs, nil
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "reveal" {
		if err := reveal(os.Args[2:]); err != nil {
			log.Fatal(err)
		}
		return
	}
	if len(os.Args) > 1 && os.Args[1] == "seed" {
		if err := seed(os.Args[2:]); err != nil {
			log.Fatal(err)
		}
		return
	}
	listen := flag.String("listen", "127.0.0.1:8742", "comma-separated host:port to listen on: loopback or Tailscale addresses, or names resolving only to such")
	dataDir := flag.String("data", "", "directory holding the logs")
	tokenFile := flag.String("token-file", "", "file containing the bearer token clients must send")
	credentialStart := flag.Bool("web-credential-start", true, "show a masked credential's static start in the web history (\"glpat-\" of a GitLab token, a password's first character)")
	mergeRelayed := flag.Bool("merge-universal-clipboard", true, "show a copy Universal Clipboard handed to another Mac once, as the entry of the machine it was made on")
	ocr := addOCRBackfillFlags(flag.CommandLine)
	flag.Parse()

	if *dataDir == "" || *tokenFile == "" {
		log.Fatal("-data and -token-file are required")
	}
	addrs, err := listenAddresses(*listen)
	if err != nil {
		log.Fatal(err)
	}
	raw, err := os.ReadFile(*tokenFile)
	if err != nil {
		log.Fatalf("cannot read token: %v", err)
	}
	token := bytes.TrimSpace(raw)
	if len(token) < 16 {
		log.Fatal("token must be at least 16 characters")
	}
	if err := os.MkdirAll(*dataDir, 0o700); err != nil {
		log.Fatal(err)
	}

	store := &server{dir: *dataDir, token: token, hideCredentialStart: !*credentialStart, showRelayedCopies: !*mergeRelayed}
	startOCR, err := ocr.prepare(store)
	if err != nil {
		log.Fatal(err)
	}
	srv := &http.Server{
		Handler:           store,
		ReadHeaderTimeout: 10 * time.Second,
	}
	failed := make(chan error)
	for _, addr := range addrs {
		listener, err := net.Listen("tcp", addr)
		if err != nil {
			log.Fatal(err)
		}
		go func() { failed <- srv.Serve(listener) }()
	}
	log.Printf("flycut-sync-server listening on %s, logs in %s", strings.Join(addrs, ", "), *dataDir)
	go store.web().currentIndex() // so the first page doesn't wait for every log to be read
	startOCR()
	log.Fatal(<-failed)
}
