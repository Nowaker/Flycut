package main

import (
	"strings"
	"testing"
)

func TestCredentialMask(t *testing.T) {
	rules, err := loadCredentialRules()
	if err != nil {
		t.Fatal(err)
	}
	gitlab := "glpat-" + "Ab3dE5gH7jK9mN1pQ3sT"
	cases := map[string]string{
		gitlab:                            "glpat-•••••••• GitLab token, 26 characters",
		"  export TOKEN=" + gitlab + "\n": "glpat-•••••••• GitLab token, 42 characters",
		"sk-proj-" + strings.Repeat("Ab3dE5gH7j", 3):  "sk-proj-•••••••• OpenAI API key, 38 characters",
		"lin_api_" + strings.Repeat("Ab3dE5gH7j", 4):  "lin_api_•••••••• Linear API Token, 48 characters",
		"https://deploy:Hunter2xyz@git.example.com/r": "H•••••••• password in URL, 43 characters",
		"abcDEF-123ghi-jkl456":                        "a•••••••• password, 20 characters",
		"Tr0ub4dor&3xyz":                              "T•••••••• credential, 14 characters",
		"🔑 hunter2":                                   "🔑•••••••• credential, 9 characters",
	}
	for text, want := range cases {
		if got := rules.mask(text, true); got != want {
			t.Errorf("mask: got %q, want %q", got, want)
		}
	}
	if got := rules.mask(gitlab, false); got != "•••••••• GitLab token, 26 characters" {
		t.Errorf("without the start: %q", got)
	}
	if got := rules.mask("abcdef-ghijkl-mnopqr", true); !strings.Contains(got, " credential,") {
		t.Errorf("requireSecret: an Apple-style password needs an upper and a digit: %q", got)
	}
}

func TestCredentialRulesCompile(t *testing.T) {
	rules, err := loadCredentialRules()
	if err != nil || len(rules.rules) < 200 {
		t.Fatalf("%d rules, %v", len(rules.rules), err)
	}
}
