package quota

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	requestTimeout = 30 * time.Second
	maxReply       = 4 << 20
)

// Errors a check can end with. Their texts are for a person; none of them carries anything a
// provider sent.
var (
	errSlowDown    = errors.New("the provider asked for fewer checks")
	errUnreachable = errors.New("The provider could not be reached. VibeRouter will try again.")
)

// refusedError means the provider did not accept the token.
type refusedError struct{ status int }

func (e refusedError) Error() string {
	return fmt.Sprintf("the provider refused the token (HTTP %d)", e.status)
}

func noAnswer(name string) error {
	return fmt.Errorf("%s did not answer the limits check. VibeRouter will try again.", name)
}

// check is one look at one account's limits. After a provider asks to slow down, the rest of
// the check leaves that host alone.
type check struct {
	ctx     context.Context
	account Account
	token   string
	client  *http.Client
	now     time.Time
	details *details

	mu         sync.Mutex
	slowHost   string
	retryAfter string
}

type reply struct {
	status int
	header http.Header
	body   []byte
}

func (r reply) ok() bool { return r.status >= 200 && r.status < 300 }
func (r reply) refused() bool {
	return r.status == http.StatusUnauthorized || r.status == http.StatusForbidden
}

// object returns the reply as a JSON object, or nil when it is something else.
func (r reply) object() object {
	if !r.ok() {
		return nil
	}
	var out object
	if json.Unmarshal(r.body, &out) != nil {
		return nil
	}
	return out
}

func newHTTPClient(transport http.RoundTripper) *http.Client {
	return &http.Client{
		Timeout:   requestTimeout,
		Transport: transport,
		// A redirect could take the token to another host.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func (c *check) get(address string, headers map[string]string) (reply, error) {
	return c.send(http.MethodGet, address, nil, headers)
}

// send is one request of a check. When the provider asks to slow down, the check leaves it alone.
func (c *check) send(method, address string, body []byte, headers map[string]string) (reply, error) {
	target, err := url.Parse(address)
	if err != nil {
		return reply{}, errUnreachable
	}
	c.mu.Lock()
	slow := c.slowHost == target.Host
	c.mu.Unlock()
	if slow {
		return reply{}, errSlowDown
	}
	answer, err := c.do(method, address, body, headers)
	if err != nil {
		return reply{}, err
	}
	after := answer.header.Get("Retry-After")
	if answer.status == http.StatusTooManyRequests || (answer.status == http.StatusServiceUnavailable && after != "") {
		c.mu.Lock()
		if c.slowHost == "" {
			c.slowHost, c.retryAfter = target.Host, after
		}
		c.mu.Unlock()
		return reply{}, errSlowDown
	}
	return answer, nil
}

// do sends one request with the account's token and returns whatever the provider answers.
func (c *check) do(method, address string, body []byte, headers map[string]string) (reply, error) {
	req, err := http.NewRequestWithContext(c.ctx, method, address, bytes.NewReader(body))
	if err != nil {
		return reply{}, errUnreachable
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Authorization", "Bearer "+c.token)
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	resp, err := c.client.Do(req)
	if err != nil {
		return reply{}, errUnreachable
	}
	defer func() { _ = resp.Body.Close() }()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxReply))
	if err != nil {
		return reply{}, errUnreachable
	}
	return reply{status: resp.StatusCode, header: resp.Header, body: data}, nil
}

// slowedDown reports whether any request of the check was told to slow down.
func (c *check) slowedDown() (retryAfter string, asked bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.retryAfter, c.slowHost != ""
}

// maxRetryAfter keeps a broken header from switching the checks off for good.
const maxRetryAfter = 7 * 24 * time.Hour

// retryDelay reads a Retry-After header, given in seconds or as a date.
func retryDelay(header string, now time.Time) time.Duration {
	header = strings.TrimSpace(header)
	if seconds, err := strconv.ParseFloat(header, 64); err == nil && !math.IsNaN(seconds) {
		return time.Duration(min(max(0, seconds), maxRetryAfter.Seconds()) * float64(time.Second))
	}
	at, err := http.ParseTime(header)
	if err != nil {
		return 0
	}
	return min(max(0, at.Sub(now)), maxRetryAfter)
}

const (
	detailLifetime = time.Hour
	detailRetry    = 10 * time.Minute
)

// details keeps an account's values that change rarely and cost requests from the same budget:
// saved resets, plan and workspace names. Only the account's own check uses it.
type details struct{ entries map[string]detail }

type detail struct {
	value   any
	expires time.Time
}

// hourly returns a value read at most once an hour. A failed read keeps the previous value and
// is tried again sooner.
func hourly[T any](c *check, key string, fetch func() (T, bool)) (T, bool) {
	entry, seen := c.details.entries[key]
	if !seen || !c.now.Before(entry.expires) {
		if fresh, ok := fetch(); ok {
			entry = detail{value: fresh, expires: c.now.Add(detailLifetime)}
		} else {
			entry.expires = c.now.Add(detailRetry)
		}
		if c.details.entries == nil {
			c.details.entries = map[string]detail{}
		}
		c.details.entries[key] = entry
	}
	value, ok := entry.value.(T)
	return value, ok
}
