package kiro

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
)

func fakeClient(t *testing.T, handler func(path string, body map[string]any) (int, string)) *Client {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		status, answer := handler(r.URL.Path, body)
		w.WriteHeader(status)
		_, _ = w.Write([]byte(answer))
	}))
	t.Cleanup(server.Close)
	client := NewClient(nil, "")
	base := func(string) string { return server.URL }
	client.OIDCBase, client.APIBase, client.SocialBase = base, base, base
	return client
}

func TestRefreshAWS(t *testing.T) {
	client := fakeClient(t, func(path string, body map[string]any) (int, string) {
		if path == "/" {
			return 200, `{"profiles":[{"arn":"arn:aws:codewhisperer:us-east-1:1:profile/A"},{"arn":"arn:aws:codewhisperer:eu-west-1:1:profile/B"}]}`
		}
		if path != "/token" || body["clientId"] != "id" || body["refreshToken"] != "old" || body["grantType"] != "refresh_token" {
			t.Errorf("unexpected request %s", path)
		}
		return 200, `{"accessToken":"new","refreshToken":"rotated","expiresIn":3600}`
	})
	fields, err := client.Refresh(context.Background(), map[string]any{"client_id": "id", "client_secret": "s", "refresh_token": "old", "region": "eu-west-1"})
	if err != nil || fields["access_token"] != "new" || fields["accessToken"] != "new" || fields["refreshToken"] != "rotated" || fields["profile_arn"] != "arn:aws:codewhisperer:eu-west-1:1:profile/B" {
		t.Fatalf("%v %v", err, fields)
	}
}

func TestRefreshSocialKeepsTokenWhenNotRotated(t *testing.T) {
	client := fakeClient(t, func(path string, _ map[string]any) (int, string) {
		if path != "/refreshToken" {
			t.Errorf("unexpected path %s", path)
		}
		return 200, `{"accessToken":"new"}`
	})
	fields, err := client.Refresh(context.Background(), map[string]any{"auth_method": "social", "refresh_token": "old"})
	if err != nil || fields["refresh_token"] != "old" {
		t.Fatalf("%v %v", err, fields)
	}
}

func TestRefusedRefreshAsksForSignIn(t *testing.T) {
	client := fakeClient(t, func(string, map[string]any) (int, string) { return 400, `{"error":"invalid_grant"}` })
	_, err := client.Refresh(context.Background(), map[string]any{"auth_method": "social", "refresh_token": "old"})
	var refused *Error
	if !errors.As(err, &refused) || refused.Status != 401 {
		t.Fatalf("%v", err)
	}
}

func TestRegionCannotRedirectTokens(t *testing.T) {
	for _, region := range []string{"evil.example/", "us-east-1.evil.example", "us-east-1#"} {
		if _, err := Region(map[string]any{"region": region}); err == nil {
			t.Errorf("accepted %q", region)
		}
	}
}

func TestDeviceLogin(t *testing.T) {
	polls := 0
	client := fakeClient(t, func(path string, _ map[string]any) (int, string) {
		switch path {
		case "/client/register":
			return 200, `{"clientId":"id","clientSecret":"s","clientSecretExpiresAt":1900000000}`
		case "/device_authorization":
			return 200, `{"deviceCode":"d","userCode":"ABCD","verificationUriComplete":"https://example.com/x","interval":1,"expiresIn":30}`
		case "/token":
			if polls++; polls == 1 {
				return 400, `{"error":"authorization_pending"}`
			}
			return 200, `{"accessToken":"a","refreshToken":"r","expiresIn":60}`
		}
		return 200, `{}`
	})
	login, err := client.StartAWS(context.Background(), "", "")
	if err != nil {
		t.Fatal(err)
	}
	login.interval = 1
	record, err := client.Wait(context.Background(), login)
	if err != nil || record["type"] != "kiro" || record["access_token"] != "a" || record["client_id"] != "id" || polls != 2 {
		t.Fatalf("%v %v", err, polls)
	}
}
