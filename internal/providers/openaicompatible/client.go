package openaicompatible

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"example.org/auguard/internal/providers"
)

const (
	maxRespBodyBytes = 1 << 20
	maxAttempts      = 2
	defaultBackoff   = 100 * time.Millisecond
)

// Config задаёт параметры адаптера. В тесте допускается внедрённый
// Transport и http-эндпоинт; в продакшене — только https и разрешённые хосты.
type Config struct {
	Endpoint   string
	Model      string
	APIKey     string // в продакшене лучше через файл/переменную
	APIKeyFile string
	AllowHosts []string
	Transport  http.RoundTripper // тестовый шов
	Timeout    time.Duration
	Backoff    time.Duration
}

type Client struct {
	hc       *http.Client
	endpoint string
	model    string
	apiKey   string
	backoff  time.Duration
}

func NewClient(cfg Config) (*Client, error) {
	if cfg.Endpoint == "" {
		return nil, errors.New("endpoint is required")
	}
	u, err := url.Parse(cfg.Endpoint)
	if err != nil {
		return nil, fmt.Errorf("parse endpoint: %w", err)
	}
	if cfg.Transport == nil {
		if u.Scheme != "https" {
			return nil, errors.New("endpoint must use https")
		}
		if len(cfg.AllowHosts) > 0 {
			ok := false
			for _, h := range cfg.AllowHosts {
				if u.Host == h {
					ok = true
					break
				}
			}
			if !ok {
				return nil, fmt.Errorf("host %q is not allowed", u.Host)
			}
		}
	}
	timeout := cfg.Timeout
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	backoff := cfg.Backoff
	if backoff <= 0 {
		backoff = defaultBackoff
	}
	apiKey := cfg.APIKey
	if apiKey == "" {
		apiKey = os.Getenv("AU_GUARD_API_KEY")
	}
	if apiKey == "" && cfg.APIKeyFile != "" {
		data, err := os.ReadFile(cfg.APIKeyFile)
		if err != nil {
			return nil, fmt.Errorf("read api key file: %w", err)
		}
		apiKey = strings.TrimSpace(string(data))
	}
	transport := cfg.Transport
	if transport == nil {
		transport = http.DefaultTransport
	}
	hc := &http.Client{
		Timeout:   timeout,
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return errors.New("redirects are not allowed")
		},
	}
	return &Client{
		hc:       hc,
		endpoint: cfg.Endpoint,
		model:    cfg.Model,
		apiKey:   apiKey,
		backoff:  backoff,
	}, nil
}

func (c *Client) Complete(ctx context.Context, req providers.Request) (providers.Response, error) {
	wr, err := toWireRequest(c.model, req)
	if err != nil {
		return providers.Response{}, err
	}
	body, err := json.Marshal(wr)
	if err != nil {
		return providers.Response{}, err
	}
	respBody, err := c.doWithRetry(ctx, body)
	if err != nil {
		return providers.Response{}, err
	}
	wresp, err := decodeWireResponse(respBody)
	if err != nil {
		return providers.Response{}, fmt.Errorf("decode wire response: %w", err)
	}
	resp, err := fromWireResponse(wresp)
	if err != nil {
		return providers.Response{}, err
	}
	if err := providers.ValidateResponse(resp); err != nil {
		return providers.Response{}, err
	}
	return resp, nil
}

func (c *Client) doWithRetry(ctx context.Context, body []byte) ([]byte, error) {
	var lastErr error
	for attempt := 0; attempt < maxAttempts; attempt++ {
		if attempt > 0 {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(c.backoff):
			}
		}
		respBody, retryable, err := c.doOnce(ctx, body)
		if err == nil {
			return respBody, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if !retryable {
			return nil, err
		}
	}
	return nil, lastErr
}

func (c *Client) doOnce(ctx context.Context, body []byte) ([]byte, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, false, err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.apiKey != "" {
		req.Header.Set("Authorization", "Bearer "+c.apiKey)
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, false, ctx.Err()
		}
		return nil, isTemporaryNet(err), err
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxRespBodyBytes))
		return nil, true, fmt.Errorf("http status %d", resp.StatusCode)
	}
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxRespBodyBytes))
		return nil, false, fmt.Errorf("http status %d", resp.StatusCode)
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxRespBodyBytes+1))
	if err != nil {
		return nil, false, err
	}
	if len(raw) > maxRespBodyBytes {
		return nil, false, errors.New("response body too large")
	}
	return raw, false, nil
}

func isTemporaryNet(err error) bool {
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		return true
	}
	return false
}
