package main

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeReplica(t *testing.T, dir string, logs map[string]string, blobs map[string][]string) {
	t.Helper()
	for machine, log := range logs {
		if err := os.WriteFile(filepath.Join(dir, machine+".jsonl"), []byte(log), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for machine, list := range blobs {
		os.MkdirAll(filepath.Join(dir, "blobs", machine), 0o700)
		for _, data := range list {
			os.WriteFile(filepath.Join(dir, "blobs", machine, addressOf(data)), []byte(data), 0o600)
		}
	}
	os.WriteFile(filepath.Join(dir, ".upload-state.json"), []byte(`{"sent":1}`), 0o600)
}

func addressOf(data string) string {
	sum := sha256.Sum256([]byte(data))
	return hex.EncodeToString(sum[:])
}

func putWithBlob(id, data string) string {
	return `{"v":1,"op":"put","list":0,"id":"` + id + `","at":1,"items":[[{"t":"public.png","b":"` + addressOf(data) + `","n":3}]]}` + "\n"
}

func readFile(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestSeedTakesTheLongestCopyAndItsBlobs(t *testing.T) {
	data, a, b := t.TempDir(), t.TempDir(), t.TempDir()
	sealed := `{"v":1,"op":"put","list":0,"id":"s","at":2,"enc":"v1:c2VhbGVk"}` + "\n"
	early := putWithBlob("p", "png") + sealed
	// The owner's own copy grew since the other client last downloaded it; it also ends in a half-written line.
	writeReplica(t, a, map[string]string{"mac-a": early + `{"v":1,"op":"put","list":0,"id":"q","at":3}` + "\n" + `{"v":1,"op":"pu`},
		map[string][]string{"mac-a": {"png", "unreferenced"}})
	writeReplica(t, b, map[string]string{"mac-a": early, "dead-mac": `{"v":1,"op":"put","list":0,"id":"d","at":1}` + "\n"}, nil)

	plan, err := planSeed(data, []string{b, a})
	if err != nil {
		t.Fatal(err)
	}
	if len(plan) != 2 || plan[0].machine != "dead-mac" || plan[1].source != a || plan[1].trimmed != len(`{"v":1,"op":"pu`) || plan[1].missing != 0 {
		t.Fatalf("plan: %+v", plan[1])
	}
	if err := applySeed(data, plan); err != nil {
		t.Fatal(err)
	}
	if got := readFile(t, filepath.Join(data, "mac-a.jsonl")); got != early+`{"v":1,"op":"put","list":0,"id":"q","at":3}`+"\n" {
		t.Fatalf("mac-a log: %q", got)
	}
	if !strings.Contains(readFile(t, filepath.Join(data, "mac-a.jsonl")), sealed) {
		t.Fatal("sealed line changed")
	}
	if readFile(t, filepath.Join(data, "dead-mac.jsonl")) == "" {
		t.Fatal("a machine only another client knows is seeded too")
	}
	if readFile(t, filepath.Join(data, "blobs", "mac-a", addressOf("png"))) != "png" {
		t.Fatal("referenced blob not copied")
	}
	if _, err := os.Stat(filepath.Join(data, "blobs", "mac-a", addressOf("unreferenced"))); !os.IsNotExist(err) {
		t.Fatal("a blob no log refers to (purged data, say) must not come back")
	}
	if logs, _ := filepath.Glob(filepath.Join(data, "*")); len(logs) != 3 {
		t.Fatalf("only the two logs and blobs/ belong in the data directory: %v", logs)
	}
}

func TestSeedRefusesCopiesThatDisagree(t *testing.T) {
	data, a, b := t.TempDir(), t.TempDir(), t.TempDir()
	writeReplica(t, a, map[string]string{"mac-a": `{"v":1,"op":"put","list":0,"id":"x","at":1}` + "\n"}, nil)
	writeReplica(t, b, map[string]string{"mac-a": `{"v":1,"op":"put","list":0,"id":"y","at":1}` + "\n" + `{"v":1,"op":"del","list":0,"id":"y","at":2}` + "\n"}, nil)
	if _, err := planSeed(data, []string{a, b}); err == nil || !strings.Contains(err.Error(), "disagree") {
		t.Fatalf("diverged copies: %v", err)
	}
	if entries, _ := os.ReadDir(data); len(entries) != 0 {
		t.Fatal("planning wrote something")
	}
}

func TestSeedNeverShrinksAnExistingLog(t *testing.T) {
	data, a := t.TempDir(), t.TempDir()
	line := `{"v":1,"op":"put","list":0,"id":"x","at":1}` + "\n"
	more := line + `{"v":1,"op":"put","list":0,"id":"z","at":2}` + "\n"
	os.WriteFile(filepath.Join(data, "mac-a.jsonl"), []byte(more), 0o600)
	writeReplica(t, a, map[string]string{"mac-a": line}, nil)
	plan, err := planSeed(data, []string{a})
	if err != nil {
		t.Fatal(err)
	}
	if err := applySeed(data, plan); err != nil {
		t.Fatal(err)
	}
	if readFile(t, filepath.Join(data, "mac-a.jsonl")) != more || plan[0].source != "" {
		t.Fatal("a longer existing log was replaced")
	}

	os.WriteFile(filepath.Join(data, "mac-a.jsonl"), []byte(`{"v":1,"op":"put","list":0,"id":"other","at":1}`+"\n"), 0o600)
	if _, err := planSeed(data, []string{a}); err == nil {
		t.Fatal("an existing log the copies don't extend must stop the seed")
	}
}

func TestSeedSkipsBlobsWhoseContentsDontMatch(t *testing.T) {
	data, a := t.TempDir(), t.TempDir()
	writeReplica(t, a, map[string]string{"mac-a": putWithBlob("p", "png")}, nil)
	os.MkdirAll(filepath.Join(a, "blobs", "mac-a"), 0o700)
	os.WriteFile(filepath.Join(a, "blobs", "mac-a", addressOf("png")), []byte("corrupt"), 0o600)
	plan, err := planSeed(data, []string{a})
	if err != nil {
		t.Fatal(err)
	}
	if plan[0].missing != 1 || len(plan[0].blobs) != 0 {
		t.Fatalf("corrupt blob: %+v", plan[0])
	}
}

func TestSeedAppliesPurgesToTheOtherLogs(t *testing.T) {
	data, a := t.TempDir(), t.TempDir()
	victim := putWithBlob("p", "png")
	writeReplica(t, a, map[string]string{
		"mac-a": victim + `{"v":1,"op":"put","list":0,"id":"keep","at":1}` + "\n",
		"mac-b": `{"v":1,"op":"purge","list":0,"id":"p","at":5}` + "\n",
	}, map[string][]string{"mac-a": {"png"}})
	plan, err := planSeed(data, []string{a})
	if err != nil {
		t.Fatal(err)
	}
	if err := applySeed(data, plan); err != nil {
		t.Fatal(err)
	}
	if got := readFile(t, filepath.Join(data, "mac-a.jsonl")); strings.Contains(got, `"id":"p"`) || !strings.Contains(got, `"keep"`) {
		t.Fatalf("purge not applied: %q", got)
	}
	if _, err := os.Stat(filepath.Join(data, "blobs", "mac-a", addressOf("png"))); !os.IsNotExist(err) {
		t.Fatal("purged clipping's blob kept")
	}
}

func TestSeedRefusesAnInvalidLog(t *testing.T) {
	data, a := t.TempDir(), t.TempDir()
	writeReplica(t, a, map[string]string{"mac-a": "not json\n"}, nil)
	if _, err := planSeed(data, []string{a}); err == nil {
		t.Fatal("a log with a line that isn't JSON must stop the seed")
	}
}
