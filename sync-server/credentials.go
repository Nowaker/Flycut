package main

// How the web history shows a credential in place of its text: "glpat-•••••••• GitLab token, 26 characters",
// as the clients do. The server only knows that a clipping is a credential (classified, or sealed by its
// machine), so it runs the credential rules on the opened text to name its kind and find its static start.
// credential-rules.json is FlycutEngine/rules-source/generate.py's copy of FlycutEngine/credential-rules.json.
// Only the rules are applied, not the clients' checks for a lone random word, which have no static start:
// anything no rule names is a "credential" showing its first character.

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"math"
	"regexp"
	"sort"
	"strings"
	"sync"
	"unicode/utf8"
)

//go:embed credential-rules.json
var credentialRulesJSON []byte

type credentialRule struct {
	title                      string
	regex                      *regexp.Regexp
	keywords                   []string
	secretGroup                int
	entropy                    float64
	allowSecret, requireSecret []*regexp.Regexp
	visible                    []string // longest first
}

type credentialRules struct {
	rules     []credentialRule
	scanLimit int
}

var loadCredentialRules = sync.OnceValues(func() (*credentialRules, error) {
	return parseCredentialRules(credentialRulesJSON)
})

func parseCredentialRules(data []byte) (*credentialRules, error) {
	var config struct {
		ScanLimit int `json:"scanLimit"`
		Rules     []struct {
			ID, Title, Regex           string
			Keywords                   []string
			SecretGroup                int
			Entropy                    float64
			AllowSecret, RequireSecret []string
			Visible                    []string
		}
	}
	if err := json.Unmarshal(data, &config); err != nil {
		return nil, err
	}
	compileAll := func(patterns []string) ([]*regexp.Regexp, error) {
		var compiled []*regexp.Regexp
		for _, p := range patterns {
			re, err := regexp.Compile(p)
			if err != nil {
				return nil, err
			}
			compiled = append(compiled, re)
		}
		return compiled, nil
	}
	rules := &credentialRules{scanLimit: config.ScanLimit}
	if rules.scanLimit == 0 {
		rules.scanLimit = 65536
	}
	for _, r := range config.Rules {
		regex, err := regexp.Compile(r.Regex)
		if err != nil {
			return nil, fmt.Errorf("rule %s: %w", r.ID, err)
		}
		allow, err := compileAll(r.AllowSecret)
		if err != nil {
			return nil, fmt.Errorf("rule %s: %w", r.ID, err)
		}
		require, err := compileAll(r.RequireSecret)
		if err != nil {
			return nil, fmt.Errorf("rule %s: %w", r.ID, err)
		}
		visible := append([]string(nil), r.Visible...)
		sort.SliceStable(visible, func(i, j int) bool { return len(visible[i]) > len(visible[j]) })
		rules.rules = append(rules.rules, credentialRule{title: r.Title, regex: regex, keywords: r.Keywords,
			secretGroup: r.SecretGroup, entropy: r.Entropy, allowSecret: allow, requireSecret: require, visible: visible})
	}
	return rules, nil
}

func shannonEntropy(text string) float64 {
	counts := map[rune]int{}
	n := 0
	for _, r := range text {
		counts[r]++
		n++
	}
	entropy := 0.0
	for _, c := range counts {
		p := float64(c) / float64(n)
		entropy -= p * math.Log2(p)
	}
	return entropy
}

// secretIn is the secret the rule finds in the text, if any: capture group secretGroup, else the first
// non-empty capture group (as gitleaks takes it), else the whole match.
func (r *credentialRule) secretIn(text, lowercase string) (string, bool) {
	if len(r.keywords) > 0 {
		found := false
		for _, k := range r.keywords {
			if strings.Contains(lowercase, k) {
				found = true
				break
			}
		}
		if !found {
			return "", false
		}
	}
	for _, m := range r.regex.FindAllStringSubmatchIndex(text, -1) {
		start, end := m[0], m[1]
		if r.secretGroup > 0 {
			if 2*r.secretGroup+1 >= len(m) || m[2*r.secretGroup] < 0 {
				continue
			}
			start, end = m[2*r.secretGroup], m[2*r.secretGroup+1]
		} else {
			for g := 1; 2*g+1 < len(m); g++ {
				if m[2*g] >= 0 && m[2*g+1] > m[2*g] {
					start, end = m[2*g], m[2*g+1]
					break
				}
			}
		}
		secret := text[start:end]
		if r.entropy > 0 && shannonEntropy(secret) < r.entropy {
			continue
		}
		allowed, required := false, true
		for _, a := range r.allowSecret {
			allowed = allowed || a.MatchString(secret)
		}
		for _, q := range r.requireSecret {
			required = required && q.MatchString(secret)
		}
		if !allowed && required {
			return secret, true
		}
	}
	return "", false
}

func firstCharacter(text string) string {
	_, size := utf8.DecodeRuneInString(text)
	return text[:size]
}

// visibleStart is what a masked credential shows of its secret: the longest visible prefix it starts with
// (the secret's own characters), else its first character.
func (r *credentialRule) visibleStart(secret string) string {
	for _, prefix := range r.visible {
		if len(secret) > len(prefix) && strings.EqualFold(secret[:len(prefix)], prefix) {
			return secret[:len(prefix)]
		}
	}
	return firstCharacter(secret)
}

// mask is the text shown in place of a credential; with showStart false it shows nothing of it.
func (rules *credentialRules) mask(text string, showStart bool) string {
	scanned := text
	if utf8.RuneCountInString(scanned) > rules.scanLimit {
		scanned = string([]rune(scanned)[:rules.scanLimit])
	}
	scanned = trimWhiteSpace(scanned)
	title, start := "credential", firstCharacter(scanned)
	lowercase := strings.ToLower(scanned)
	for i := range rules.rules {
		if secret, ok := rules.rules[i].secretIn(scanned, lowercase); ok {
			title, start = rules.rules[i].title, rules.rules[i].visibleStart(secret)
			break
		}
	}
	if !showStart {
		start = ""
	}
	return fmt.Sprintf("%s•••••••• %s, %d characters", start, title, utf8.RuneCountInString(text))
}
