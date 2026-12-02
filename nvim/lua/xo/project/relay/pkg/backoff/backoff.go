// Package backoff computes retry delays: exponential growth from a base delay,
// capped at a maximum, with proportional jitter so retries do not synchronise.
package backoff

import (
	"context"
	"errors"
	"math"
	"math/rand/v2"
	"time"
)

type Policy struct {
	Base   time.Duration
	Max    time.Duration
	Factor float64
	Jitter float64
}

var ErrExhausted = errors.New("backoff: attempts exhausted")

// Delay returns how long to wait before the given attempt, counting from one.
func (p Policy) Delay(attempt int) time.Duration {
	if attempt < 1 {
		attempt = 1
	}
	factor := p.Factor
	if factor < 1 {
		factor = 2
	}
	raw := float64(p.Base) * math.Pow(factor, float64(attempt-1))
	if p.Max > 0 && (raw > float64(p.Max) || math.IsInf(raw, 1)) {
		raw = float64(p.Max)
	}
	if p.Jitter > 0 {
		spread := raw * math.Min(p.Jitter, 1)
		raw += spread * (2*rand.Float64() - 1)
	}
	return time.Duration(math.Max(raw, 0))
}

// Retry calls fn until it succeeds, the context ends, or attempts run out.
// Errors wrapped with Permanent stop the loop immediately.
func (p Policy) Retry(ctx context.Context, attempts int, fn func(context.Context) error) error {
	var last error
	for attempt := 1; attempts <= 0 || attempt <= attempts; attempt++ {
		err := fn(ctx)
		if err == nil {
			return nil
		}
		var perm permanent
		if errors.As(err, &perm) {
			return perm.err
		}
		last = err
		timer := time.NewTimer(p.Delay(attempt))
		select {
		case <-ctx.Done():
			timer.Stop()
			return errors.Join(ctx.Err(), last)
		case <-timer.C:
		}
	}
	return errors.Join(ErrExhausted, last)
}

type permanent struct{ err error }

func (p permanent) Error() string { return p.err.Error() }
func (p permanent) Unwrap() error { return p.err }

// Permanent marks an error as not worth retrying.
func Permanent(err error) error {
	if err == nil {
		return nil
	}
	return permanent{err: err}
}
