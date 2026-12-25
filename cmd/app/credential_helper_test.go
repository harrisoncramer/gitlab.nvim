package app

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const testInstance = "https://gitlab.com"

func helperJSON(tokenType string, token string, expiry time.Time) string {
	return fmt.Sprintf(
		`{"type":"success","instance_url":"%s","token":{"type":"%s","token":"%s","expiry_timestamp":"%s"}}`,
		testInstance, tokenType, token, expiry.UTC().Format(time.RFC3339),
	)
}

func newTestAuthSource(calls *int, output string, err error) *credentialHelperAuthSource {
	s := newCredentialHelperAuthSource([]string{"helper"}, testInstance)
	s.run = func(context.Context, []string) ([]byte, error) {
		*calls++
		return []byte(output), err
	}
	return s
}

func TestCredentialHelperHeader(t *testing.T) {
	later := time.Now().Add(time.Hour)

	valid := []struct{ name, output, key, value string }{
		{"OAuth token", helperJSON("oauth2", "abc", later), "Authorization", "Bearer abc"},
		{"Personal access token", helperJSON("pat", "abc", later), "Private-Token", "abc"},
		{"Token without expiry", `{"type":"success","instance_url":"https://gitlab.com/","token":{"type":"pat","token":"abc"}}`, "Private-Token", "abc"},
	}
	for _, tt := range valid {
		t.Run(tt.name+" is sent and cached", func(t *testing.T) {
			calls := 0
			s := newTestAuthSource(&calls, tt.output, nil)
			for range 2 {
				key, value, err := s.Header(context.Background())
				if err != nil {
					t.Fatal(err)
				}
				if !strings.EqualFold(key, tt.key) || value != tt.value {
					t.Errorf("got %s: %s", key, value)
				}
			}
			if calls != 1 {
				t.Errorf("expected 1 helper call, got %d", calls)
			}
		})
	}

	t.Run("Runs the helper again when the token is about to expire", func(t *testing.T) {
		calls := 0
		s := newTestAuthSource(&calls, helperJSON("oauth2", "abc", time.Now().Add(credentialExpiryMargin/2)), nil)
		for range 2 {
			if _, _, err := s.Header(context.Background()); err != nil {
				t.Fatal(err)
			}
		}
		if calls != 2 {
			t.Errorf("expected 2 helper calls, got %d", calls)
		}
	})

	invalid := []struct {
		name, output string
		err          error
		want         string
	}{
		{"Command failure", "", errors.New("not found"), "not found"},
		{"Invalid JSON", "secret-token", nil, "valid JSON"},
		{"Error response", `{"type":"error","message":"glab is not authenticated"}`, nil, "glab is not authenticated"},
		{"Empty token", helperJSON("oauth2", "", later), nil, "empty token"},
		{"Unknown token type", helperJSON("other", "secret-token", later), nil, "unsupported token type"},
		{"Token for another instance", strings.Replace(helperJSON("oauth2", "secret-token", later), testInstance, "https://other.example", 1), nil, "https://other.example"},
	}
	for _, tt := range invalid {
		t.Run(tt.name+" is reported", func(t *testing.T) {
			calls := 0
			_, _, err := newTestAuthSource(&calls, tt.output, tt.err).Header(context.Background())
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("expected error with %q, got %v", tt.want, err)
			}
			if strings.Contains(err.Error(), "secret-token") {
				t.Error("error contains the token")
			}
		})
	}
}

func TestClientUsesCredentialHelper(t *testing.T) {
	var got string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = r.Header.Get("Authorization")
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"id":1}`))
	}))
	defer server.Close()

	previous := pluginOptions
	defer SetPluginOptions(previous)

	logPath := filepath.Join(t.TempDir(), "test.log")
	options := PluginOptions{GitlabUrl: server.URL, LogPath: logPath}
	options.Debug.GitlabRequest = true
	options.ConnectionSettings.CredentialHelper = []string{
		"echo", strings.Replace(helperJSON("oauth2", "secret-token", time.Now().Add(time.Hour)), testInstance, server.URL, 1),
	}
	SetPluginOptions(options)

	client, err := NewClient()
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := client.CurrentUser(); err != nil {
		t.Fatal(err)
	}
	if got != "Bearer secret-token" {
		t.Errorf("unexpected Authorization header: %q", got)
	}

	logs, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(logs), "secret-token") {
		t.Error("the token was written to the log")
	}
}
