// Package delivery drains the delivery queue: workers claim batches, POST each
// payload with an HMAC signature, and reschedule failures with backoff.
package delivery

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/northwind/relay/internal/store"
	"github.com/northwind/relay/pkg/backoff"
)

type Options struct {
	Workers        int
	BatchSize      int
	RequestTimeout time.Duration
	MaxAttempts    int
	SigningKey     []byte
	Logger         *slog.Logger
}

type Pool struct {
	store    *store.Store
	opts     Options
	client   *http.Client
	policy   backoff.Policy
	wake     chan struct{}
	inflight sync.WaitGroup
	depth    atomic.Int64
}

func NewPool(st *store.Store, opts Options) *Pool {
	return &Pool{
		store:  st,
		opts:   opts,
		wake:   make(chan struct{}, 1),
		policy: backoff.Policy{Base: 2 * time.Second, Max: 30 * time.Minute, Factor: 2, Jitter: 0.2},
		client: &http.Client{
			Timeout: opts.RequestTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}
}

func (p *Pool) Wake() {
	select {
	case p.wake <- struct{}{}:
	default:
	}
}

func (p *Pool) Depth() int64 { return p.depth.Load() }

func (p *Pool) Run(ctx context.Context) error {
	var wg sync.WaitGroup
	for i := range p.opts.Workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			p.work(ctx, p.opts.Logger.With("worker", i))
		}()
	}
	wg.Wait()
	return nil
}

func (p *Pool) Drain(ctx context.Context) error {
	done := make(chan struct{})
	go func() { p.inflight.Wait(); close(done) }()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("drain deliveries: %w", ctx.Err())
	}
}

func (p *Pool) work(ctx context.Context, logger *slog.Logger) {
	idle := time.NewTimer(0)
	defer idle.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-p.wake:
		case <-idle.C:
		}
		batch, err := p.store.Claim(ctx, p.opts.BatchSize, 2*p.opts.RequestTimeout)
		if err != nil && !errors.Is(err, context.Canceled) {
			logger.Error("claim failed", "err", err)
		}
		p.depth.Store(int64(len(batch)))
		for _, d := range batch {
			p.inflight.Add(1)
			p.deliver(context.WithoutCancel(ctx), logger, d)
			p.inflight.Done()
		}
		wait := time.Second
		if len(batch) == p.opts.BatchSize {
			wait = 0
		}
		idle.Reset(wait)
	}
}

func (p *Pool) deliver(ctx context.Context, logger *slog.Logger, d store.Delivery) {
	start := time.Now()
	status, err := p.post(ctx, d)
	took := time.Since(start)
	log := logger.With("delivery", d.ID, "event", d.EventID, "subscription", d.SubscriptionID, "attempt", d.Attempt, "status", status)
	if err == nil && status >= 200 && status < 300 {
		if err := p.store.Complete(ctx, d.ID, status, took); err != nil {
			log.Error("mark delivered failed", "err", err)
		}
		log.Debug("delivered", "duration_ms", took.Milliseconds())
		return
	}
	cause := fmt.Sprintf("unexpected status %d", status)
	if err != nil {
		cause = err.Error()
	}
	park := d.Attempt >= p.opts.MaxAttempts || status == http.StatusGone
	next := time.Now().Add(p.policy.Delay(d.Attempt))
	if err := p.store.Retry(ctx, d.ID, status, cause, next, park); err != nil {
		log.Error("reschedule failed", "err", err)
	}
	log.Warn("delivery failed", "cause", cause, "parked", park, "next_attempt", next.Format(time.RFC3339))
}

func (p *Pool) post(ctx context.Context, d store.Delivery) (int, error) {
	ctx, cancel := context.WithTimeout(ctx, p.opts.RequestTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, d.URL, bytes.NewReader(d.Payload))
	if err != nil {
		return 0, fmt.Errorf("build request: %w", err)
	}
	timestamp := strconv.FormatInt(time.Now().Unix(), 10)
	mac := hmac.New(sha256.New, p.opts.SigningKey)
	mac.Write([]byte(timestamp + "." + d.EventID + "."))
	mac.Write(d.Payload)
	for name, value := range d.Headers {
		req.Header.Set(name, value)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "relayd/1 (+https://northwind.dev/relay)")
	req.Header.Set("X-Relay-Event", d.EventID)
	req.Header.Set("X-Relay-Attempt", strconv.Itoa(d.Attempt))
	req.Header.Set("X-Relay-Timestamp", timestamp)
	req.Header.Set("X-Relay-Signature", "v1="+hex.EncodeToString(mac.Sum(nil)))
	resp, err := p.client.Do(req)
	if err != nil {
		return 0, fmt.Errorf("post to subscriber: %w", err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.StatusCode, nil
}
