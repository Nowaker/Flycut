package main

// Universal Clipboard hands a copy made on one device to the Macs nearby, and a Mac that records it writes it to
// its own log as another clipping. The web history and the archive search show such a pair once, by the rule the
// Macs use (FlycutEngine/FlycutStore.h, FlycutMergeRelayedCopies): a relayed copy is left out when the same list
// holds the same copy from the machine that made it, or the same relayed copy recorded first. Only what is shown
// changes, never a log; removing or reclassifying the shown clipping in the web history covers its hidden copies.
//
// Macs before 1.9.8.7 didn't mark relayed copies, but stored Universal Clipboard's marker flavor with them.

import (
	"sort"
	"strings"
)

const (
	universalClipboardMarker = "com.apple.is-remote-clipboard"
	relayedCopySeconds       = 300
)

func (c *webClipping) relayed() bool {
	if c.Relayed {
		return true
	}
	for _, item := range c.Items {
		for _, r := range item {
			if r.T == universalClipboardMarker {
				return true
			}
		}
	}
	return false
}

func (c *webClipping) dataFingerprint() string {
	var fingerprint strings.Builder
	for _, item := range c.Items {
		fingerprint.WriteByte('|')
		for _, r := range item {
			if r.T != universalClipboardMarker {
				fingerprint.WriteString(r.T + "=" + r.B + ";")
			}
		}
	}
	return fingerprint.String()
}

func sameCopy(a, b *webClipping) bool {
	if a.Ts-b.Ts > relayedCopySeconds || b.Ts-a.Ts > relayedCopySeconds {
		return false
	}
	// FlyCut 1.9.8.7 kept the byte order mark Universal Clipboard puts in front of some text.
	const byteOrderMark = "\ufeff"
	if !a.Described && !b.Described && strings.TrimPrefix(a.text, byteOrderMark) == strings.TrimPrefix(b.text, byteOrderMark) {
		return true
	}
	fingerprint := a.dataFingerprint()
	return strings.Trim(fingerprint, "|") != "" && fingerprint == b.dataFingerprint()
}

// Of two relayed copies the earlier stays, by copy time then id, so everyone keeps the same one.
func (c *webClipping) yieldsTo(other *webClipping) bool {
	if c == other || !c.relayed() || !sameCopy(c, other) {
		return false
	}
	if !other.relayed() {
		return true
	}
	if other.Ts != c.Ts {
		return other.Ts < c.Ts
	}
	return other.ID < c.ID
}

// hideRelayedCopies splits one list into the clippings to show, in order, and the relayed copies of them, each
// of which is noted on the clipping shown for it. A copy is hidden only for a clipping that is shown: one that
// yields to a hidden copy may have been copied too long after what is shown to be the same copy.
func hideRelayedCopies(clips []*webClipping) (shown, hidden []*webClipping) {
	near := map[int64][]*webClipping{} // the clippings shown, by time, so a copy is compared only with those around it
	show := func(c *webClipping) {
		near[c.Ts/relayedCopySeconds] = append(near[c.Ts/relayedCopySeconds], c)
	}
	var relayed []*webClipping
	for _, c := range clips {
		if c.relayed() {
			relayed = append(relayed, c)
		} else {
			show(c)
		}
	}
	// Earliest first, so whether a relayed copy is shown is settled before a later one could yield to it.
	sort.Slice(relayed, func(i, j int) bool {
		if relayed[i].Ts != relayed[j].Ts {
			return relayed[i].Ts < relayed[j].Ts
		}
		return relayed[i].ID < relayed[j].ID
	})
	for _, c := range relayed {
		var kept *webClipping
		for slot := c.Ts/relayedCopySeconds - 1; slot <= c.Ts/relayedCopySeconds+1 && kept == nil; slot++ {
			for _, other := range near[slot] {
				if c.yieldsTo(other) {
					kept = other
					break
				}
			}
		}
		if kept == nil {
			show(c)
			continue
		}
		c.hidden = true
		kept.copies = append(kept.copies, c)
		hidden = append(hidden, c)
	}
	for _, c := range clips {
		if !c.hidden {
			shown = append(shown, c)
		}
	}
	return shown, hidden
}
