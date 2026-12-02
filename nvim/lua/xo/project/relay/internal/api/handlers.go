// Package api exposes subscription management and event ingestion over HTTP.
package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/northwind/relay/internal/delivery"
	"github.com/northwind/relay/internal/store"
)

type Options struct {
	AdminToken     string
	MaxBodyBytes   int64
	AllowedOrigins []string
	Logger         *slog.Logger
}

type Server struct {
	store  *store.Store
	pool   *delivery.Pool
	opts   Options
	mux    *http.ServeMux
	logger *slog.Logger
}

func NewServer(st *store.Store, pool *delivery.Pool, opts Options) http.Handler {
	s := &Server{store: st, pool: pool, opts: opts, mux: http.NewServeMux(), logger: opts.Logger}
	s.mux.HandleFunc("GET /healthz", s.health)
	s.mux.HandleFunc("POST /v1/subscriptions", s.admin(s.createSubscription))
	s.mux.HandleFunc("GET /v1/subscriptions", s.admin(s.listSubscriptions))
	s.mux.HandleFunc("DELETE /v1/subscriptions/{id}", s.admin(s.deleteSubscription))
	s.mux.HandleFunc("POST /v1/events", s.admin(s.publishEvent))
	s.mux.HandleFunc("POST /v1/events/{id}/replay", s.admin(s.replayEvent))
	return chain(s.mux, requestID, s.recoverPanics, s.accessLog, s.cors)
}

type subscriptionRequest struct {
	URL         string            `json:"url"`
	EventTypes  []string          `json:"event_types"`
	Headers     map[string]string `json:"headers,omitempty"`
	Description string            `json:"description,omitempty"`
	RateLimit   int               `json:"rate_limit_per_minute,omitempty"`
}

func (s *Server) createSubscription(w http.ResponseWriter, r *http.Request) {
	var req subscriptionRequest
	if err := s.decode(w, r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	target, err := url.Parse(strings.TrimSpace(req.URL))
	if err != nil || target.Host == "" || (target.Scheme != "https" && target.Scheme != "http") {
		writeError(w, http.StatusUnprocessableEntity, "url must be an absolute http or https address")
		return
	}
	if len(req.EventTypes) == 0 {
		writeError(w, http.StatusUnprocessableEntity, "at least one event type is required")
		return
	}
	for name := range req.Headers {
		if strings.EqualFold(name, "Authorization") || strings.HasPrefix(strings.ToLower(name), "x-relay-") {
			writeError(w, http.StatusUnprocessableEntity, fmt.Sprintf("header %q is reserved", name))
			return
		}
	}
	sub, err := s.store.CreateSubscription(r.Context(), store.Subscription{
		URL:         target.String(),
		EventTypes:  dedupe(req.EventTypes),
		Headers:     req.Headers,
		Description: strings.TrimSpace(req.Description),
		RateLimit:   max(req.RateLimit, 0),
		CreatedAt:   time.Now().UTC(),
	})
	if errors.Is(err, store.ErrDuplicate) {
		writeError(w, http.StatusConflict, "a subscription for this url and event types already exists")
		return
	}
	if err != nil {
		s.fail(w, r, "create subscription", err)
		return
	}
	writeJSON(w, http.StatusCreated, sub)
}

func (s *Server) listSubscriptions(w http.ResponseWriter, r *http.Request) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	page, err := s.store.ListSubscriptions(r.Context(), store.Page{Cursor: r.URL.Query().Get("cursor"), Limit: min(max(limit, 1), 200)})
	if err != nil {
		s.fail(w, r, "list subscriptions", err)
		return
	}
	writeJSON(w, http.StatusOK, page)
}

func (s *Server) deleteSubscription(w http.ResponseWriter, r *http.Request) {
	err := s.store.DeleteSubscription(r.Context(), r.PathValue("id"))
	switch {
	case errors.Is(err, store.ErrNotFound):
		writeError(w, http.StatusNotFound, "subscription not found")
	case err != nil:
		s.fail(w, r, "delete subscription", err)
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}

func (s *Server) publishEvent(w http.ResponseWriter, r *http.Request) {
	var event store.Event
	if err := s.decode(w, r, &event); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if event.Type == "" || len(event.Payload) == 0 {
		writeError(w, http.StatusUnprocessableEntity, "event type and payload are required")
		return
	}
	event.ReceivedAt = time.Now().UTC()
	queued, err := s.store.Enqueue(r.Context(), event)
	if err != nil {
		s.fail(w, r, "enqueue event", err)
		return
	}
	s.pool.Wake()
	writeJSON(w, http.StatusAccepted, map[string]any{"id": queued.ID, "deliveries": queued.Deliveries})
}

func (s *Server) replayEvent(w http.ResponseWriter, r *http.Request) {
	n, err := s.store.Requeue(r.Context(), r.PathValue("id"))
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "event not found")
		return
	}
	if err != nil {
		s.fail(w, r, "replay event", err)
		return
	}
	s.pool.Wake()
	writeJSON(w, http.StatusAccepted, map[string]int{"requeued": n})
}

func (s *Server) health(w http.ResponseWriter, r *http.Request) {
	if err := s.store.Ping(r.Context()); err != nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"status": "ok", "queue_depth": s.pool.Depth()})
}

func (s *Server) decode(w http.ResponseWriter, r *http.Request, dst any) error {
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, s.opts.MaxBodyBytes))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("invalid request body: %w", err)
	}
	return nil
}

func (s *Server) fail(w http.ResponseWriter, r *http.Request, op string, err error) {
	s.logger.ErrorContext(r.Context(), op+" failed", "err", err, "request_id", r.Header.Get(headerRequestID))
	writeError(w, http.StatusInternalServerError, "internal error")
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

func dedupe(values []string) []string {
	seen := make(map[string]struct{}, len(values))
	out := values[:0]
	for _, v := range values {
		if _, ok := seen[v]; !ok && v != "" {
			seen[v] = struct{}{}
			out = append(out, v)
		}
	}
	return out
}
