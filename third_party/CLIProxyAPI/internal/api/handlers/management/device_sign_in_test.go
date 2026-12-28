package management

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	sdkAuth "github.com/router-for-me/CLIProxyAPI/v7/sdk/auth"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

type fakeProvider func(r *http.Request, body string) (int, string)

func (f fakeProvider) RoundTrip(r *http.Request) (*http.Response, error) {
	if err := r.Context().Err(); err != nil {
		return nil, err
	}
	var body []byte
	if r.Body != nil {
		body, _ = io.ReadAll(r.Body)
	}
	status, answer := f(r, string(body))
	if status == 0 {
		return nil, errors.New("no connection")
	}
	return &http.Response{StatusCode: status, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(answer)), Request: r}, nil
}

// useProvider answers every request of the sign-in clients, so nothing leaves this computer.
func useProvider(t *testing.T, f fakeProvider) {
	t.Helper()
	real := http.DefaultTransport
	http.DefaultTransport = f
	t.Cleanup(func() { http.DefaultTransport = real })
}

func signInHandler(t *testing.T) *Handler {
	t.Helper()
	t.Setenv("WRITABLE_PATH", t.TempDir())
	return &Handler{cfg: &config.Config{AuthDir: t.TempDir()}, tokenStore: sdkAuth.NewFileTokenStore(),
		accounts: accountConsole{transport: func(*coreauth.Auth) http.RoundTripper { return http.DefaultTransport }}}
}

func decode(t *testing.T, raw []byte) map[string]any {
	t.Helper()
	out := map[string]any{}
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("%v in %s", err, raw)
	}
	return out
}

func progress(t *testing.T, h *Handler, state any) map[string]any {
	t.Helper()
	return decode(t, call(t, h.GetAuthStatus, http.MethodGet, fmt.Sprintf("?state=%v", state), "").Body.Bytes())
}

func testIDToken(email, workspace string) string {
	payload, _ := json.Marshal(map[string]any{"email": email, "https://api.openai.com/auth": map[string]any{
		"chatgpt_account_id": workspace, "chatgpt_plan_type": "plus",
	}})
	return "e30." + base64.RawURLEncoding.EncodeToString(payload) + ".c2ln"
}

func TestCodexCodeSurvivesFourteenMinutesAndNamesTheAccount(t *testing.T) {
	var approved atomic.Bool
	var polls atomic.Int32
	useProvider(t, func(r *http.Request, body string) (int, string) {
		switch r.URL.Path {
		case "/api/accounts/deviceauth/usercode":
			return 200, `{"device_auth_id":"secret-device-id","user_code":"WDJB-MJHT","interval":"5"}`
		case "/api/accounts/deviceauth/token":
			if n := polls.Add(1); n == 3 {
				return 0, "" // one lost connection must not end the sign-in
			}
			if !approved.Load() {
				return 403, `{}`
			}
			return 200, `{"authorization_code":"c","code_verifier":"v","code_challenge":"ch"}`
		case "/oauth/token":
			return 200, fmt.Sprintf(`{"access_token":"secret-access","refresh_token":"secret-refresh","id_token":%q,"expires_in":3600}`, testIDToken("new@example.com", "ws_1"))
		}
		t.Errorf("unexpected request to %s%s", r.URL.Host, r.URL.Path)
		return 500, ""
	})
	h := signInHandler(t)
	synctest.Test(t, func(t *testing.T) {
		started := time.Now()
		rec := call(t, h.PostDeviceSignIn, http.MethodPost, "", `{"provider":"codex"}`)
		answer := decode(t, rec.Body.Bytes())
		if rec.Code != 200 || answer["user_code"] != "WDJB-MJHT" || answer["url"] != "https://auth.openai.com/codex/device" || answer["url_has_code"] != false ||
			answer["expires_at"] != started.Add(15*time.Minute).UTC().Format(time.RFC3339) {
			t.Fatalf("%d %v", rec.Code, answer)
		}
		if strings.Contains(rec.Body.String(), "secret") {
			t.Fatal("the device code was returned")
		}
		time.Sleep(14 * time.Minute)
		if got := progress(t, h, answer["state"]); got["status"] != "wait" || got["expires_at"] != answer["expires_at"] {
			t.Fatalf("after 14 minutes: %v", got)
		}
		approved.Store(true)
		time.Sleep(10 * time.Second)
		synctest.Wait()
		got := progress(t, h, answer["state"])
		account, _ := got["account"].(map[string]any)
		name, _ := account["name"].(string)
		if got["status"] != "ok" || account["provider"] != "codex" || account["label"] != "new@example.com" || name == "" {
			t.Fatalf("%v", got)
		}

		// A nickname given to the account stays when its owner signs in again.
		path := filepath.Join(h.cfg.AuthDir, name)
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		file := decode(t, data)
		file["nickname"] = "Billing"
		data, _ = json.Marshal(file)
		if err = os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		again := decode(t, call(t, h.PostDeviceSignIn, http.MethodPost, "", `{"provider":"codex"}`).Body.Bytes())
		time.Sleep(10 * time.Second)
		synctest.Wait()
		if got = progress(t, h, again["state"]); got["status"] != "ok" {
			t.Fatalf("%v", got)
		}
		data, _ = os.ReadFile(path)
		if file = decode(t, data); file["nickname"] != "Billing" || file["access_token"] != "secret-access" {
			t.Fatal("signing in again lost the nickname")
		}
	})
}

func TestCancellingStopsAskingAndACodeExpires(t *testing.T) {
	var polls atomic.Int32
	useProvider(t, func(r *http.Request, _ string) (int, string) {
		if r.URL.Path == "/api/accounts/deviceauth/usercode" {
			return 200, `{"device_auth_id":"d","user_code":"AAAA-BBBB"}`
		}
		polls.Add(1)
		return 404, ""
	})
	h := signInHandler(t)
	synctest.Test(t, func(t *testing.T) {
		state := decode(t, call(t, h.PostDeviceSignIn, http.MethodPost, "", `{"provider":"codex"}`).Body.Bytes())["state"]
		time.Sleep(time.Minute)
		if rec := call(t, h.DeleteOAuthSession, http.MethodDelete, fmt.Sprintf("?state=%v", state), ""); rec.Code != 200 {
			t.Fatalf("cancel: %d", rec.Code)
		}
		synctest.Wait()
		before := polls.Load()
		time.Sleep(time.Minute)
		if before == 0 || polls.Load() != before {
			t.Fatalf("%d polls before and %d after cancelling", before, polls.Load())
		}
		state = decode(t, call(t, h.PostDeviceSignIn, http.MethodPost, "", `{"provider":"codex"}`).Body.Bytes())["state"]
		time.Sleep(15*time.Minute + 10*time.Second)
		if got := progress(t, h, state); got["status"] != "error" || got["error"] != signInCodeExpiredMessage {
			t.Fatalf("%v", got)
		}
	})
	if files, _ := os.ReadDir(h.cfg.AuthDir); len(files) != 0 {
		t.Fatalf("%d files were saved", len(files))
	}
}

func TestKiroSignInWithEachMethod(t *testing.T) {
	var hosts atomic.Value
	useProvider(t, func(r *http.Request, body string) (int, string) {
		hosts.Store(r.URL.Host)
		switch r.URL.Path {
		case "/oauth/device/authorization":
			if !strings.Contains(body, `"loginProvider":"Google"`) && !strings.Contains(body, `"loginProvider":"Github"`) {
				t.Errorf("social sign-in body: %s", body)
			}
			return 200, `{"deviceCode":"secret-device","userCode":"KIRO-CODE","verificationUriComplete":"https://app.kiro.dev/device?code=KIRO-CODE","expiresInMilliseconds":300000,"intervalInMilliseconds":1000}`
		case "/client/register":
			return 200, `{"clientId":"client","clientSecret":"secret-client"}`
		case "/device_authorization":
			return 200, `{"deviceCode":"secret-device","userCode":"AWSC-ODE1","verificationUri":"https://device.sso.aws/","expiresIn":600,"interval":1}`
		case "/oauth/device/poll", "/token":
			return 200, `{"accessToken":"secret-access","refreshToken":"secret-refresh","expiresIn":3600}`
		case "/":
			if r.Header.Get("X-Amz-Target") == "AmazonCodeWhispererService.GetUsageLimits" {
				return 200, `{"userInfo":{"userId":"user-a","email":"member@example.test"}}`
			}
			return 200, `{"profiles":[]}`
		}
		t.Errorf("unexpected request to %s", r.URL)
		return 500, ""
	})
	h := signInHandler(t)
	names := map[string]bool{}
	for body, want := range map[string]struct {
		code string
		has  bool
		life time.Duration
	}{
		`{"provider":"kiro","method":"google"}`: {"KIRO-CODE", true, 5 * time.Minute},
		`{"provider":"kiro","method":"github"}`: {"KIRO-CODE", true, 5 * time.Minute},
		`{"provider":"kiro","method":"aws"}`:    {"AWSC-ODE1", false, 10 * time.Minute},
		`{"provider":"kiro","method":"organization","start_url":"https://acme.awsapps.com/start","region":"eu-west-1"}`: {"AWSC-ODE1", false, 10 * time.Minute},
	} {
		synctest.Test(t, func(t *testing.T) {
			started := time.Now()
			rec := call(t, h.PostDeviceSignIn, http.MethodPost, "", body)
			answer := decode(t, rec.Body.Bytes())
			if rec.Code != 200 || answer["user_code"] != want.code || answer["url_has_code"] != want.has || answer["expires_at"] != started.Add(want.life).UTC().Format(time.RFC3339) {
				t.Fatalf("%s: %d %v", body, rec.Code, answer)
			}
			if strings.Contains(rec.Body.String(), "secret") {
				t.Fatalf("%s: a secret was returned", body)
			}
			if strings.Contains(body, "eu-west-1") && hosts.Load() != "oidc.eu-west-1.amazonaws.com" {
				t.Fatalf("asked %v", hosts.Load())
			}
			time.Sleep(5 * time.Second)
			synctest.Wait()
			got := progress(t, h, answer["state"])
			account, _ := got["account"].(map[string]any)
			if got["status"] != "ok" || account["provider"] != "kiro" || account["label"] != "member@example.test" {
				t.Fatalf("%s: %v", body, got)
			}
			names[account["name"].(string)] = true
		})
	}
	if len(names) != 1 {
		t.Fatalf("one person's sign-ins became %d accounts", len(names))
	}
}

func TestDeviceSignInRefusals(t *testing.T) {
	useProvider(t, func(r *http.Request, _ string) (int, string) { return 500, `{"error":"upstream-text"}` })
	h := signInHandler(t)
	for body, want := range map[string]struct {
		status  int
		message string
	}{
		`{`:                                     {400, invalidBodyMessage},
		`{"provider":"claude"}`:                 {400, "This provider does not sign in with a code."},
		`{"provider":"kiro"}`:                   {400, "Choose Google, GitHub, AWS Builder ID or your organization."},
		`{"provider":"codex"}`:                  {502, "Codex could not start the sign-in. Try again."},
		`{"provider":"kiro","method":"google"}`: {502, "Kiro could not start the sign-in. Try again."},
		`{"provider":"kiro","method":"organization","region":"us-east-1"}`:                                                     {400, "Enter a valid https start URL."},
		`{"provider":"kiro","method":"organization","start_url":"http://acme.awsapps.com/start"}`:                              {400, "Enter a valid https start URL."},
		`{"provider":"kiro","method":"organization","start_url":"https://acme.awsapps.com/start","region":"us-east-1.evil.x"}`: {400, "Enter the AWS region of your Identity Center directory, for example us-east-1."},
	} {
		rec := call(t, h.PostDeviceSignIn, http.MethodPost, "", body)
		if got := decode(t, rec.Body.Bytes()); rec.Code != want.status || got["error"] != want.message {
			t.Errorf("%s: %d %v", body, rec.Code, got)
		}
	}
}

func TestKimiAnswersWithItsCode(t *testing.T) {
	useProvider(t, func(r *http.Request, body string) (int, string) {
		if strings.Contains(body, "device_code=") {
			return 200, `{"error":"authorization_pending"}`
		}
		return 200, `{"device_code":"secret-device","user_code":"KIMI-1234","verification_uri_complete":"https://www.kimi.com/x?user_code=KIMI-1234","expires_in":600,"interval":5}`
	})
	h := signInHandler(t)
	synctest.Test(t, func(t *testing.T) {
		started := time.Now()
		rec := call(t, h.RequestKimiToken, http.MethodGet, "", "")
		answer := decode(t, rec.Body.Bytes())
		if answer["user_code"] != "KIMI-1234" || answer["expires_at"] != started.Add(10*time.Minute).UTC().Format(time.RFC3339) || strings.Contains(rec.Body.String(), "secret") {
			t.Fatalf("%v", answer)
		}
		oauthSessions.cancel(answer["state"].(string))
		synctest.Wait()
	})
}
