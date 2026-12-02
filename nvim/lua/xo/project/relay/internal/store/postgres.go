// Package store keeps subscriptions, events and their delivery attempts in
// Postgres. Deliveries are claimed with SKIP LOCKED so workers never collide.
package store

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

var (
	ErrNotFound  = errors.New("store: not found")
	ErrDuplicate = errors.New("store: duplicate")
)

type Options struct {
	MaxConns         int32
	StatementTimeout time.Duration
}

type Store struct {
	pool *pgxpool.Pool
}

type Subscription struct {
	ID          string            `json:"id"`
	URL         string            `json:"url"`
	EventTypes  []string          `json:"event_types"`
	Headers     map[string]string `json:"headers,omitempty"`
	Description string            `json:"description,omitempty"`
	RateLimit   int               `json:"rate_limit_per_minute,omitempty"`
	CreatedAt   time.Time         `json:"created_at"`
}

type Event struct {
	ID         string          `json:"id"`
	Type       string          `json:"type"`
	Payload    json.RawMessage `json:"payload"`
	ReceivedAt time.Time       `json:"received_at"`
}

type Delivery struct {
	ID             int64
	EventID        string
	SubscriptionID string
	URL            string
	Headers        map[string]string
	Payload        json.RawMessage
	Attempt        int
}

func Open(ctx context.Context, dsn string, opts Options) (*Store, error) {
	cfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, fmt.Errorf("parse dsn: %w", err)
	}
	cfg.MaxConns = opts.MaxConns
	cfg.ConnConfig.RuntimeParams["statement_timeout"] = fmt.Sprint(opts.StatementTimeout.Milliseconds())
	cfg.ConnConfig.RuntimeParams["application_name"] = "relayd"
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, fmt.Errorf("connect: %w", err)
	}
	return &Store{pool: pool}, nil
}

func (s *Store) Close()                         { s.pool.Close() }
func (s *Store) Ping(ctx context.Context) error { return s.pool.Ping(ctx) }

func (s *Store) CreateSubscription(ctx context.Context, sub Subscription) (Subscription, error) {
	headers, err := json.Marshal(sub.Headers)
	if err != nil {
		return Subscription{}, fmt.Errorf("encode headers: %w", err)
	}
	err = s.pool.QueryRow(ctx, `
		INSERT INTO subscriptions (url, event_types, headers, description, rate_limit, created_at)
		VALUES ($1, $2, $3, $4, $5, $6)
		RETURNING id`, sub.URL, sub.EventTypes, headers, sub.Description, sub.RateLimit, sub.CreatedAt,
	).Scan(&sub.ID)
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) && pgErr.Code == "23505" {
		return Subscription{}, ErrDuplicate
	}
	return sub, err
}

func (s *Store) DeleteSubscription(ctx context.Context, id string) error {
	tag, err := s.pool.Exec(ctx, `UPDATE subscriptions SET deleted_at = now() WHERE id = $1 AND deleted_at IS NULL`, id)
	if err != nil {
		return fmt.Errorf("delete subscription %s: %w", id, err)
	}
	if tag.RowsAffected() == 0 {
		return ErrNotFound
	}
	_, err = s.pool.Exec(ctx, `UPDATE deliveries SET state = 'cancelled' WHERE subscription_id = $1 AND state = 'pending'`, id)
	return err
}

type Queued struct {
	ID         string `json:"id"`
	Deliveries int    `json:"deliveries"`
}

func (s *Store) Enqueue(ctx context.Context, ev Event) (Queued, error) {
	var out Queued
	err := pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `INSERT INTO events (type, payload, received_at) VALUES ($1, $2, $3) RETURNING id`,
			ev.Type, ev.Payload, ev.ReceivedAt).Scan(&out.ID); err != nil {
			return fmt.Errorf("insert event: %w", err)
		}
		tag, err := tx.Exec(ctx, `
			INSERT INTO deliveries (event_id, subscription_id, state, attempt, next_attempt_at)
			SELECT $1, s.id, 'pending', 0, now()
			FROM subscriptions s
			WHERE s.deleted_at IS NULL AND $2 = ANY (s.event_types)`, out.ID, ev.Type)
		if err != nil {
			return fmt.Errorf("fan out event %s: %w", out.ID, err)
		}
		out.Deliveries = int(tag.RowsAffected())
		return nil
	})
	return out, err
}

func (s *Store) Claim(ctx context.Context, limit int, lease time.Duration) ([]Delivery, error) {
	rows, err := s.pool.Query(ctx, `
		WITH claimed AS (
			SELECT d.id FROM deliveries d
			WHERE d.state = 'pending' AND d.next_attempt_at <= now()
			ORDER BY d.next_attempt_at
			LIMIT $1
			FOR UPDATE SKIP LOCKED
		)
		UPDATE deliveries d
		SET state = 'in_flight', attempt = d.attempt + 1, lease_until = now() + $2::interval
		FROM claimed, events e, subscriptions s
		WHERE d.id = claimed.id AND e.id = d.event_id AND s.id = d.subscription_id
		RETURNING d.id, d.event_id, d.subscription_id, s.url, s.headers, e.payload, d.attempt`, limit, lease.String())
	if err != nil {
		return nil, fmt.Errorf("claim deliveries: %w", err)
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Delivery, error) {
		var d Delivery
		var headers []byte
		err := row.Scan(&d.ID, &d.EventID, &d.SubscriptionID, &d.URL, &headers, &d.Payload, &d.Attempt)
		if err == nil && len(headers) > 0 {
			err = json.Unmarshal(headers, &d.Headers)
		}
		return d, err
	})
}

func (s *Store) Complete(ctx context.Context, id int64, status int, took time.Duration) error {
	_, err := s.pool.Exec(ctx, `UPDATE deliveries SET state = 'delivered', last_status = $2, last_duration_ms = $3, lease_until = NULL WHERE id = $1`,
		id, status, took.Milliseconds())
	return err
}

func (s *Store) Retry(ctx context.Context, id int64, status int, cause string, at time.Time, park bool) error {
	state := "pending"
	if park {
		state = "parked"
	}
	_, err := s.pool.Exec(ctx, `UPDATE deliveries SET state = $2, last_status = $3, last_error = $4, next_attempt_at = $5, lease_until = NULL WHERE id = $1`,
		id, state, status, cause, at)
	return err
}

func (s *Store) Requeue(ctx context.Context, eventID string) (int, error) {
	tag, err := s.pool.Exec(ctx, `UPDATE deliveries SET state = 'pending', attempt = 0, next_attempt_at = now() WHERE event_id = $1 AND state IN ('parked', 'delivered')`, eventID)
	if err != nil {
		return 0, fmt.Errorf("requeue event %s: %w", eventID, err)
	}
	if tag.RowsAffected() == 0 {
		return 0, ErrNotFound
	}
	return int(tag.RowsAffected()), nil
}
