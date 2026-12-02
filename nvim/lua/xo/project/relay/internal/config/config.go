// Package config reads relayd settings from flags and the environment, with
// flags taking precedence so a deployment can override a single value.
package config

import (
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"time"
)

type Config struct {
	ListenAddr      string
	DatabaseURL     string
	AdminToken      string
	SigningKey      []byte
	AllowedOrigins  []string
	LogLevel        slog.Level
	Workers         int
	BatchSize       int
	MaxAttempts     int
	MaxDBConns      int32
	MaxBodyBytes    int64
	QueryTimeout    time.Duration
	DeliveryTimeout time.Duration
	ReadTimeout     time.Duration
	WriteTimeout    time.Duration
	ShutdownGrace   time.Duration
}

func Load(args []string, getenv func(string) string) (Config, error) {
	env := func(key, fallback string) string {
		if v := strings.TrimSpace(getenv("RELAY_" + key)); v != "" {
			return v
		}
		return fallback
	}
	fs := flag.NewFlagSet("relayd", flag.ContinueOnError)
	listen := fs.String("listen", env("LISTEN_ADDR", ":8080"), "address the HTTP API listens on")
	dsn := fs.String("database-url", env("DATABASE_URL", ""), "postgres connection string for the event store")
	admin := fs.String("admin-token", env("ADMIN_TOKEN", ""), "bearer token required for subscription management")
	key := fs.String("signing-key", env("SIGNING_KEY", ""), "hex encoded HMAC key used to sign deliveries")
	origins := fs.String("allowed-origins", env("ALLOWED_ORIGINS", ""), "comma separated list of CORS origins")
	level := fs.String("log-level", env("LOG_LEVEL", "info"), "minimum log level: debug, info, warn or error")
	workers := fs.Int("workers", envInt(env, "WORKERS", 8), "number of concurrent delivery workers")
	batch := fs.Int("batch-size", envInt(env, "BATCH_SIZE", 50), "events claimed from the queue per worker poll")
	attempts := fs.Int("max-attempts", envInt(env, "MAX_ATTEMPTS", 12), "deliveries attempted before an event is parked")
	conns := fs.Int("max-db-conns", envInt(env, "MAX_DB_CONNS", 16), "upper bound on pooled database connections")
	body := fs.Int64("max-body-bytes", int64(envInt(env, "MAX_BODY_BYTES", 1<<20)), "largest accepted request body")
	query := fs.Duration("query-timeout", envDuration(env, "QUERY_TIMEOUT", 5*time.Second), "statement timeout for store queries")
	deliver := fs.Duration("delivery-timeout", envDuration(env, "DELIVERY_TIMEOUT", 10*time.Second), "timeout for one delivery request")
	read := fs.Duration("read-timeout", envDuration(env, "READ_TIMEOUT", 15*time.Second), "HTTP server read timeout")
	write := fs.Duration("write-timeout", envDuration(env, "WRITE_TIMEOUT", 30*time.Second), "HTTP server write timeout")
	grace := fs.Duration("shutdown-grace", envDuration(env, "SHUTDOWN_GRACE", 20*time.Second), "time allowed for in-flight work on exit")
	if err := fs.Parse(args); err != nil {
		return Config{}, err
	}
	cfg := Config{
		ListenAddr: *listen, DatabaseURL: *dsn, AdminToken: *admin, Workers: *workers, BatchSize: *batch,
		MaxAttempts: *attempts, MaxDBConns: int32(*conns), MaxBodyBytes: *body, QueryTimeout: *query,
		DeliveryTimeout: *deliver, ReadTimeout: *read, WriteTimeout: *write, ShutdownGrace: *grace,
	}
	if err := cfg.LogLevel.UnmarshalText([]byte(*level)); err != nil {
		return Config{}, fmt.Errorf("log level %q: %w", *level, err)
	}
	for _, origin := range strings.Split(*origins, ",") {
		if origin = strings.TrimSpace(origin); origin != "" {
			cfg.AllowedOrigins = append(cfg.AllowedOrigins, strings.TrimSuffix(origin, "/"))
		}
	}
	if *key != "" {
		decoded, err := hex.DecodeString(*key)
		if err != nil {
			return Config{}, fmt.Errorf("signing key is not valid hex: %w", err)
		}
		cfg.SigningKey = decoded
	}
	return cfg, cfg.validate()
}

func (c Config) validate() error {
	var errs []error
	if c.DatabaseURL == "" {
		errs = append(errs, errors.New("database url is required (RELAY_DATABASE_URL or -database-url)"))
	}
	if len(c.AdminToken) < 24 {
		errs = append(errs, errors.New("admin token must be at least 24 characters long"))
	}
	if len(c.SigningKey) < 32 {
		errs = append(errs, errors.New("signing key must decode to at least 32 bytes"))
	}
	if c.Workers < 1 || c.Workers > 256 {
		errs = append(errs, fmt.Errorf("workers must be between 1 and 256, got %d", c.Workers))
	}
	if c.BatchSize < 1 || c.BatchSize > 1000 {
		errs = append(errs, fmt.Errorf("batch size must be between 1 and 1000, got %d", c.BatchSize))
	}
	if c.MaxAttempts < 1 {
		errs = append(errs, fmt.Errorf("max attempts must be positive, got %d", c.MaxAttempts))
	}
	if c.ShutdownGrace < c.DeliveryTimeout {
		errs = append(errs, fmt.Errorf("shutdown grace %s is shorter than the delivery timeout %s", c.ShutdownGrace, c.DeliveryTimeout))
	}
	return errors.Join(errs...)
}

func envInt(env func(string, string) string, key string, fallback int) int {
	n, err := strconv.Atoi(env(key, strconv.Itoa(fallback)))
	if err != nil {
		return fallback
	}
	return n
}

func envDuration(env func(string, string) string, key string, fallback time.Duration) time.Duration {
	d, err := time.ParseDuration(env(key, fallback.String()))
	if err != nil {
		return fallback
	}
	return d
}
