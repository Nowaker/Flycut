package main

// `flycut-sync-server seed` rebuilds a server's data directory from the copies the clients keep, for when the
// server's own files are lost. Every client mirrors every machine's log into
// ~/Library/Application Support/<bundle id>/ServerSync/<server>/ (blobs under blobs/<machine>/), and its own
// log there is the authority for its machine, so those folders hold everything the server held.
//
// Per machine the longest copy is taken, and every other copy must be a byte prefix of it: logs only grow
// between compactions, so copies that disagree mean one of them was rewritten, and picking either would lose
// lines. That stops the seed rather than guess. An existing log is never shrunk or replaced by one it isn't a
// prefix of. Only blobs the chosen log refers to are copied, each checked against its name, so data a purge
// removed from the server doesn't come back from a client that still has it. Lines are copied byte for byte:
// sealed clippings stay sealed and no token is needed. Purges in the seeded logs are then applied to the other
// logs, as if the lines had arrived through the API.
//
// Run it with the server stopped, before clients connect: a client whose copy of a log is longer than the
// server's replaces its copy with the server's.

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

type logCopy struct {
	source string
	data   []byte
}

type seedMachine struct {
	machine  string
	source   string // replica the log comes from, or "" when the data directory already holds all of it
	data     []byte // the log after seeding
	existing int    // bytes already in the data directory
	trimmed  int    // bytes of an incomplete last line left out of the chosen copy
	blobs    map[string]string
	present  int // referenced blobs already in the data directory
	missing  int // referenced blobs no replica has with matching contents
}

// planSeed reads the replicas and the data directory and decides what to write, writing nothing.
func planSeed(dataDir string, replicas []string) ([]*seedMachine, error) {
	copies := map[string][]logCopy{}
	trimmed := map[string]map[string]int{}
	for _, replica := range replicas {
		paths, err := filepath.Glob(filepath.Join(replica, "*.jsonl"))
		if err != nil {
			return nil, err
		}
		if len(paths) == 0 {
			return nil, fmt.Errorf("%s holds no logs", replica)
		}
		for _, path := range paths {
			machine := strings.TrimSuffix(filepath.Base(path), ".jsonl")
			if !machineName.MatchString(machine) {
				continue
			}
			data, err := os.ReadFile(path)
			if err != nil {
				return nil, err
			}
			complete := bytes.LastIndexByte(data, '\n') + 1
			if err := validLines(data[:complete]); err != nil {
				return nil, fmt.Errorf("%s: %w", path, err)
			}
			copies[machine] = append(copies[machine], logCopy{replica, data[:complete]})
			if trimmed[machine] == nil {
				trimmed[machine] = map[string]int{}
			}
			trimmed[machine][replica] = len(data) - complete
		}
	}

	s := &server{dir: dataDir}
	var plan []*seedMachine
	for machine, list := range copies {
		sort.SliceStable(list, func(i, j int) bool { return len(list[i].data) > len(list[j].data) })
		best := list[0]
		for _, other := range list[1:] {
			if !bytes.HasPrefix(best.data, other.data) {
				return nil, fmt.Errorf("%s: the copies in %s and %s disagree; neither is a prefix of the other", machine, best.source, other.source)
			}
		}
		m := &seedMachine{machine: machine, source: best.source, data: best.data, trimmed: trimmed[machine][best.source], blobs: map[string]string{}}
		existing, err := os.ReadFile(s.path(machine))
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		m.existing = len(existing)
		switch {
		case bytes.HasPrefix(existing, best.data):
			m.source, m.data = "", existing
		case !bytes.HasPrefix(best.data, existing):
			return nil, fmt.Errorf("%s: the data directory's log and the copy in %s disagree", machine, best.source)
		}
		for address := range blobAddresses(m.data) {
			if blobMatches(filepath.Join(s.blobDir(machine), address), address) {
				m.present++
				continue
			}
			found := false
			for _, replica := range replicas {
				path := filepath.Join(replica, "blobs", machine, address)
				if blobMatches(path, address) {
					m.blobs[address], found = path, true
					break
				}
			}
			if !found {
				m.missing++
			}
		}
		plan = append(plan, m)
	}
	sort.Slice(plan, func(i, j int) bool { return plan[i].machine < plan[j].machine })
	return plan, nil
}

func blobMatches(path, address string) bool {
	data, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:]) == address
}

// applySeed writes the planned logs and blobs, then applies their purges to the other logs.
func applySeed(dataDir string, plan []*seedMachine) error {
	s := &server{dir: dataDir}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}
	for _, m := range plan {
		if len(m.blobs) > 0 {
			if err := os.MkdirAll(s.blobDir(m.machine), 0o700); err != nil {
				return err
			}
		}
		for address, path := range m.blobs {
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			tmp := filepath.Join(s.blobDir(m.machine), "."+address+".seed.tmp")
			if err := os.WriteFile(tmp, data, 0o600); err != nil {
				return err
			}
			if err := os.Rename(tmp, filepath.Join(s.blobDir(m.machine), address)); err != nil {
				return err
			}
		}
		if m.source != "" {
			if err := s.writeLogFile(m.machine, m.data); err != nil {
				return err
			}
		}
	}
	for _, m := range plan {
		s.scrubPurged(m.machine, purgesIn(m.data))
	}
	return nil
}

func seedReport(m *seedMachine) string {
	ops := map[string]int{}
	sealed := 0
	for _, line := range bytes.Split(bytes.TrimSuffix(m.data, []byte("\n")), []byte("\n")) {
		for _, op := range []string{"put", "del", "purge", "class"} {
			if bytes.Contains(line, []byte(`"op":"`+op+`"`)) {
				ops[op]++
			}
		}
		if bytes.Contains(line, []byte(`"enc":`)) {
			sealed++
		}
	}
	source := m.source
	if source == "" {
		source = "(already in the data directory)"
	}
	return fmt.Sprintf("%s: %d bytes from %s (had %d, left out an incomplete last line of %d bytes); put %d, del %d, purge %d, class %d, sealed %d; blobs: copy %d, present %d, missing %d",
		m.machine, len(m.data), source, m.existing, m.trimmed, ops["put"], ops["del"], ops["purge"], ops["class"], sealed, len(m.blobs), m.present, m.missing)
}

func seed(args []string) error {
	flags := flag.NewFlagSet("seed", flag.ExitOnError)
	dataDir := flags.String("data", "", "the server's data directory (-data of the server), with the server stopped")
	dryRun := flags.Bool("dry-run", false, "report what would be written, and write nothing")
	flags.Usage = func() {
		fmt.Fprintln(flags.Output(), "usage: flycut-sync-server seed -data DIR [-dry-run] REPLICA...")
		fmt.Fprintln(flags.Output(), "REPLICA is a client's mirror folder, ~/Library/Application Support/<bundle id>/ServerSync/<server>")
		flags.PrintDefaults()
	}
	flags.Parse(args)
	if *dataDir == "" || flags.NArg() == 0 {
		flags.Usage()
		os.Exit(2)
	}
	plan, err := planSeed(*dataDir, flags.Args())
	if err != nil {
		return err
	}
	for _, m := range plan {
		fmt.Println(seedReport(m))
	}
	if *dryRun {
		fmt.Println("dry run: nothing written")
		return nil
	}
	return applySeed(*dataDir, plan)
}
