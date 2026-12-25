package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"sync"
	"time"

	gitlab "gitlab.com/gitlab-org/api/client-go"
)

/* Ask for a new token slightly before the old one expires, so that it cannot expire in flight */
const credentialExpiryMargin = 30 * time.Second

/* credentialResponse is the JSON printed by a credential helper such as "glab auth credential-helper" */
type credentialResponse struct {
	Type        string `json:"type"`
	Message     string `json:"message"`
	InstanceURL string `json:"instance_url"`
	Token       struct {
		Type            string    `json:"type"`
		Token           string    `json:"token"`
		ExpiryTimestamp time.Time `json:"expiry_timestamp"`
	} `json:"token"`
}

/*
credentialHelperAuthSource gets the token from an external command. The command is run again
when the token expires, so that short-lived OAuth tokens keep working in long reviews.
*/
type credentialHelperAuthSource struct {
	command   []string
	gitlabUrl string
	run       func(ctx context.Context, command []string) ([]byte, error)

	mu     sync.Mutex
	key    string
	value  string
	expiry time.Time
}

func newCredentialHelperAuthSource(command []string, gitlabUrl string) *credentialHelperAuthSource {
	return &credentialHelperAuthSource{command: command, gitlabUrl: gitlabUrl, run: runCredentialHelper}
}

func (s *credentialHelperAuthSource) Init(context.Context, *gitlab.Client) error {
	return nil
}

func (s *credentialHelperAuthSource) Header(ctx context.Context) (string, string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.value != "" && (s.expiry.IsZero() || time.Now().Before(s.expiry.Add(-credentialExpiryMargin))) {
		return s.key, s.value, nil
	}

	output, err := s.run(ctx, s.command)
	if err != nil {
		return "", "", fmt.Errorf("credential helper failed: %w", err)
	}

	var response credentialResponse
	if err := json.Unmarshal(output, &response); err != nil {
		return "", "", errors.New("credential helper did not return valid JSON")
	}
	if response.Type != "success" {
		return "", "", fmt.Errorf("credential helper returned an error: %s", response.Message)
	}
	if response.Token.Token == "" {
		return "", "", errors.New("credential helper returned an empty token")
	}
	// Never send a token to an instance it was not issued for
	if !strings.EqualFold(strings.TrimRight(response.InstanceURL, "/"), strings.TrimRight(s.gitlabUrl, "/")) {
		return "", "", fmt.Errorf("credential helper returned a token for %s, but gitlab_url is %s", response.InstanceURL, s.gitlabUrl)
	}

	switch response.Token.Type {
	case "oauth2":
		s.key, s.value = "Authorization", "Bearer "+response.Token.Token
	case "pat":
		s.key, s.value = gitlab.AccessTokenHeaderName, response.Token.Token
	default:
		return "", "", fmt.Errorf("credential helper returned an unsupported token type: %q", response.Token.Type)
	}
	s.expiry = response.Token.ExpiryTimestamp

	return s.key, s.value, nil
}

func runCredentialHelper(ctx context.Context, command []string) ([]byte, error) {
	return exec.CommandContext(ctx, command[0], command[1:]...).Output()
}
