package executor

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	kiroauth "github.com/router-for-me/CLIProxyAPI/v7/internal/auth/kiro"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/kiro"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/runtime/executor/helps"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/thinking"
	cliproxyauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	cliproxyexecutor "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/executor"
	"github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/usage"
	sdktranslator "github.com/router-for-me/CLIProxyAPI/v7/sdk/translator"
	"github.com/tidwall/gjson"
	"github.com/tidwall/sjson"
)

const (
	kiroAttempts      = 4
	kiroRefreshMargin = 2 * time.Minute
)

// kiroHoldLimit is how long a stream may stay unopened. Until it opens, a failure can still move
// to another account; after it, clients would give up on the silent connection.
var kiroHoldLimit = 25 * time.Second

// KiroExecutor serves Kiro subscriptions through the CodeWhisperer API.
type KiroExecutor struct {
	cfg      *config.Config
	endpoint func(region string) string
	client   func(proxyURL string) *kiroauth.Client
}

func NewKiroExecutor(cfg *config.Config) *KiroExecutor {
	return &KiroExecutor{
		cfg:      cfg,
		endpoint: func(region string) string { return "https://codewhisperer." + region + ".amazonaws.com" },
		client:   func(proxyURL string) *kiroauth.Client { return kiroauth.NewClient(cfg, proxyURL) },
	}
}

func (e *KiroExecutor) Identifier() string { return "kiro" }

func (e *KiroExecutor) HttpRequest(ctx context.Context, auth *cliproxyauth.Auth, req *http.Request) (*http.Response, error) {
	if req == nil || auth == nil {
		return nil, errors.New("kiro executor: request or account is missing")
	}
	outgoing := req.WithContext(ctx)
	outgoing.Header.Set("Authorization", "Bearer "+kiroauth.Value(auth.Metadata, "access_token", "accessToken"))
	return helps.NewProxyAwareHTTPClient(ctx, e.cfg, auth, 0).Do(outgoing)
}

type kiroCall struct {
	auth       *cliproxyauth.Auth
	model      string
	body       []byte
	request    *kiro.Request
	estimate   int
	region     string
	reporter   *helps.UsageReporter
	source     sdktranslator.Format
	fromClaude bool
}

func (e *KiroExecutor) translate(req cliproxyexecutor.Request, opts cliproxyexecutor.Options) (string, []byte, *kiro.Request, error) {
	suffix := thinking.ParseSuffix(req.Model)
	upstream, ok := kiro.UpstreamModel(suffix.ModelName)
	if !ok {
		return "", nil, nil, statusErr{code: http.StatusBadRequest, msg: kiro.InvalidRequest("unknown Kiro model " + suffix.ModelName)}
	}
	claude := sdktranslator.FromString("claude")
	body := bytes.Clone(req.Payload)
	if opts.SourceFormat != claude {
		body = sdktranslator.TranslateRequest(opts.SourceFormat, claude, suffix.ModelName, body, true)
		effort := gjson.GetBytes(req.Payload, "reasoning_effort").String()
		if effort == "" {
			effort = gjson.GetBytes(req.Payload, "reasoning.effort").String()
		}
		if effort != "" {
			body, _ = sjson.SetBytes(body, "output_config.effort", effort)
		}
	}
	if suffix.HasSuffix && suffix.RawSuffix != "" {
		body, _ = sjson.SetBytes(body, "output_config.effort", suffix.RawSuffix)
	}
	request, err := kiro.Translate(body, upstream)
	if err != nil {
		return "", nil, nil, statusErr{code: http.StatusBadRequest, msg: kiro.InvalidRequest(err.Error())}
	}
	return suffix.ModelName, body, request, nil
}

func (e *KiroExecutor) prepare(ctx context.Context, auth *cliproxyauth.Auth, req cliproxyexecutor.Request, opts cliproxyexecutor.Options) (*kiroCall, error) {
	if auth == nil {
		return nil, statusErr{code: http.StatusUnauthorized, msg: "No Kiro account is signed in."}
	}
	model, body, request, err := e.translate(req, opts)
	if err != nil {
		return nil, err
	}
	region, err := kiroauth.Region(auth.Metadata)
	if err != nil {
		return nil, err
	}
	request.Payload.ProfileArn = kiroauth.Value(auth.Metadata, "profile_arn", "profileArn")
	return &kiroCall{
		auth: auth, model: model, body: body, request: request, estimate: request.EstimatedInputTokens(), region: region,
		reporter: helps.NewUsageReporter(ctx, e.Identifier(), model, auth),
		source:   opts.SourceFormat, fromClaude: opts.SourceFormat == sdktranslator.FromString("claude"),
	}, nil
}

// run sends the request, shrinking or simplifying it when Kiro asks for that. It never
// repeats an attempt once text or a tool call has arrived.
func (e *KiroExecutor) run(ctx context.Context, call *kiroCall, onText func(string) error) (*kiro.Reply, error) {
	payload := kiro.Trim(call.request.Payload, call.request.SystemPrompt, kiro.MaxRequestBytes)
	for attempt := 1; ; attempt++ {
		bytesNow := payload.Size()
		if bytesNow > kiro.MaxRequestBytes {
			return nil, &kiro.Error{Status: http.StatusBadRequest, Message: "CONTENT_LENGTH_EXCEEDS_THRESHOLD"}
		}
		delivered := false
		reply, err := e.attempt(ctx, call, payload, &delivered, onText)
		var refused *kiro.Error
		if err == nil || delivered || attempt == kiroAttempts || !errors.As(err, &refused) {
			return reply, err
		}
		switch {
		case refused.RefusesModelFields() && payload.ModelFields != nil:
			payload.ModelFields = nil
		case refused.TooLong():
			smaller := kiro.Trim(payload, call.request.SystemPrompt, max(80_000, bytesNow*7/10))
			if smaller.Size() >= bytesNow {
				return nil, err
			}
			payload = smaller
		default:
			return nil, err
		}
	}
}

func (e *KiroExecutor) attempt(ctx context.Context, call *kiroCall, payload kiro.Payload, delivered *bool, onText func(string) error) (*kiro.Reply, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	data, err := kiro.Marshal(payload)
	if err != nil {
		return nil, err
	}
	target := e.endpoint(call.region) + "/generateAssistantResponse"
	outgoing, err := http.NewRequestWithContext(ctx, http.MethodPost, target, bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	outgoing.Header.Set("Content-Type", "application/x-amz-json-1.0")
	outgoing.Header.Set("User-Agent", "aws-sdk-rust/kiro")
	authType, authValue := call.auth.AccountInfo()
	helps.RecordAPIRequest(ctx, e.cfg, helps.UpstreamRequestLog{
		URL: target, Method: http.MethodPost, Headers: outgoing.Header.Clone(), Body: data, Provider: e.Identifier(),
		AuthID: call.auth.ID, AuthLabel: call.auth.Label, AuthType: authType, AuthValue: authValue,
	})
	response, err := e.HttpRequest(ctx, call.auth, outgoing)
	if err != nil {
		helps.RecordAPIResponseError(ctx, e.cfg, err)
		return nil, err
	}
	defer func() { _ = response.Body.Close() }()
	helps.RecordAPIResponseMetadata(ctx, e.cfg, response.StatusCode, response.Header.Clone())
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		details, _ := io.ReadAll(io.LimitReader(response.Body, 64_000))
		helps.AppendAPIResponseChunk(ctx, e.cfg, details)
		return nil, &kiro.Error{Status: response.StatusCode, Message: string(details)}
	}

	reply := kiro.NewReply(call.request, call.estimate)
	reader := bufio.NewReader(response.Body)
	for !reply.LimitReached() {
		frame, errRead := kiro.ReadFrame(reader)
		if errors.Is(errRead, io.EOF) {
			break
		}
		if errRead != nil {
			return nil, errRead
		}
		if frame.Event == "toolUseEvent" {
			*delivered = true
		}
		visible, errAdd := reply.Add(frame)
		if errAdd != nil {
			return nil, errAdd
		}
		if visible != "" {
			*delivered = true
			if err = onText(visible); err != nil {
				return nil, err
			}
		}
	}
	rest, err := reply.Finish()
	if err != nil {
		return nil, err
	}
	if rest != "" {
		*delivered = true
		if err = onText(rest); err != nil {
			return nil, err
		}
	}
	return reply, nil
}

func (e *KiroExecutor) failure(ctx context.Context, err error) error {
	helps.RecordAPIResponseError(ctx, e.cfg, err)
	var refused *kiro.Error
	if errors.As(err, &refused) {
		status, message := refused.Public()
		helps.LogWithRequestID(ctx).Debugf("kiro request failed with status %d", refused.Status)
		return statusErr{code: status, msg: message}
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return statusErr{code: http.StatusBadGateway, msg: "Kiro could not be reached: " + err.Error()}
}

func (c *kiroCall) publish(ctx context.Context, reply *kiro.Reply) {
	input, output := int64(reply.Usage.Input), int64(reply.Usage.Output)
	reads, writes := int64(reply.Usage.CacheRead), int64(reply.Usage.CacheWrite)
	c.reporter.Publish(ctx, usage.Detail{
		InputTokens: input, OutputTokens: output, CachedTokens: reads, CacheReadTokens: reads,
		CacheCreationTokens: writes, TotalTokens: input + output + reads + writes,
	})
}

func (e *KiroExecutor) Execute(ctx context.Context, auth *cliproxyauth.Auth, req cliproxyexecutor.Request, opts cliproxyexecutor.Options) (resp cliproxyexecutor.Response, err error) {
	call, err := e.prepare(ctx, auth, req, opts)
	if err != nil {
		return resp, err
	}
	defer call.reporter.TrackFailure(ctx, &err)
	reply, err := e.run(ctx, call, func(string) error { return nil })
	if err != nil {
		return resp, e.failure(ctx, err)
	}
	call.publish(ctx, reply)
	writer := kiro.NewWriter(req.Model, reply.Usage.Input)
	if call.fromClaude {
		return cliproxyexecutor.Response{Payload: writer.Message(reply)}, nil
	}
	events := append(writer.Text(reply.Text), writer.Close(reply)...)
	var state any
	payload := sdktranslator.TranslateNonStream(ctx, sdktranslator.FromString("claude"), call.source, req.Model, opts.OriginalRequest, call.body, bytes.Join(events, nil), &state)
	return cliproxyexecutor.Response{Payload: payload}, nil
}

func (e *KiroExecutor) ExecuteStream(ctx context.Context, auth *cliproxyauth.Auth, req cliproxyexecutor.Request, opts cliproxyexecutor.Options) (*cliproxyexecutor.StreamResult, error) {
	call, err := e.prepare(ctx, auth, req, opts)
	if err != nil {
		return nil, err
	}
	out := make(chan cliproxyexecutor.StreamChunk)
	send := func(chunk cliproxyexecutor.StreamChunk) error {
		select {
		case out <- chunk:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	var state any
	emit := func(events [][]byte) error {
		for _, event := range events {
			if call.fromClaude {
				if errSend := send(cliproxyexecutor.StreamChunk{Payload: event}); errSend != nil {
					return errSend
				}
				continue
			}
			for _, line := range bytes.Split(bytes.TrimSpace(event), []byte("\n")) {
				for _, chunk := range sdktranslator.TranslateStream(ctx, sdktranslator.FromString("claude"), call.source, req.Model, opts.OriginalRequest, call.body, line, &state) {
					if errSend := send(cliproxyexecutor.StreamChunk{Payload: chunk}); errSend != nil {
						return errSend
					}
				}
			}
		}
		return nil
	}

	type outcome struct {
		reply *kiro.Reply
		err   error
	}
	texts, done := make(chan string), make(chan outcome, 1)
	go func() {
		reply, errRun := e.run(ctx, call, func(value string) error {
			select {
			case texts <- value:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		})
		done <- outcome{reply, errRun}
	}()
	go func() {
		defer close(out)
		writer := kiro.NewWriter(req.Model, call.estimate)
		hold := time.NewTimer(kiroHoldLimit)
		defer hold.Stop()
		for {
			var errEmit error
			select {
			case <-ctx.Done():
				call.reporter.PublishFailure(ctx, ctx.Err())
				return
			case <-hold.C:
				errEmit = emit(writer.Open())
			case value := <-texts:
				errEmit = emit(writer.Text(value))
			case result := <-done:
				if result.err != nil {
					failure := e.failure(ctx, result.err)
					call.reporter.PublishFailure(ctx, failure)
					_ = send(cliproxyexecutor.StreamChunk{Err: failure})
					return
				}
				call.publish(ctx, result.reply)
				_ = emit(writer.Close(result.reply))
				return
			}
			if errEmit != nil {
				call.reporter.PublishFailure(ctx, errEmit)
				return
			}
		}
	}()
	return &cliproxyexecutor.StreamResult{Headers: http.Header{}, Chunks: out}, nil
}

func (e *KiroExecutor) CountTokens(ctx context.Context, _ *cliproxyauth.Auth, req cliproxyexecutor.Request, opts cliproxyexecutor.Options) (cliproxyexecutor.Response, error) {
	_, _, request, err := e.translate(req, opts)
	if err != nil {
		return cliproxyexecutor.Response{}, err
	}
	count := request.EstimatedInputTokens()
	payload := fmt.Appendf(nil, `{"input_tokens":%d}`, count)
	return cliproxyexecutor.Response{Payload: sdktranslator.TranslateTokenCount(ctx, sdktranslator.FromString("claude"), opts.SourceFormat, int64(count), payload)}, nil
}

func (e *KiroExecutor) Refresh(ctx context.Context, auth *cliproxyauth.Auth) (*cliproxyauth.Auth, error) {
	if refreshed, handled, err := helps.RefreshAuthViaHome(ctx, e.cfg, auth); handled {
		return refreshed, err
	}
	if auth == nil {
		return nil, errors.New("kiro executor: account is missing")
	}
	fields, err := e.client(auth.ProxyURL).Refresh(ctx, auth.Metadata)
	if err != nil {
		return nil, err
	}
	for key, value := range fields {
		auth.Metadata[key] = value
	}
	auth.Metadata["type"] = e.Identifier()
	return auth, nil
}

// ShouldPrepareRequestAuth renews a session that expired while the server was off or asleep.
func (e *KiroExecutor) ShouldPrepareRequestAuth(auth *cliproxyauth.Auth) bool {
	if auth == nil || strings.TrimSpace(kiroauth.Value(auth.Metadata, "refresh_token", "refreshToken")) == "" {
		return false
	}
	expires, known := auth.ExpirationTime()
	return known && time.Until(expires) < kiroRefreshMargin
}

func (e *KiroExecutor) PrepareRequestAuth(ctx context.Context, auth *cliproxyauth.Auth) (*cliproxyauth.Auth, error) {
	return e.Refresh(ctx, auth)
}
