package config_test

import (
	"testing"
	"time"

	"github.com/agharium/geo-api/internal/config"
)

func TestLoadDefaults(t *testing.T) {
	t.Setenv("PORT", "8080")
	t.Setenv("GEO_HOST", "")
	t.Setenv("GEO_BASE_PATH", "")
	t.Setenv("GEO_ENV", "")
	t.Setenv("GEO_DATABASE_PATH", "./data/geo.db")
	t.Setenv("LOG_LEVEL", "info")
	t.Setenv("HTTP_READ_TIMEOUT", "")
	t.Setenv("HTTP_READ_HEADER_TIMEOUT", "")
	t.Setenv("HTTP_WRITE_TIMEOUT", "")
	t.Setenv("HTTP_IDLE_TIMEOUT", "")
	t.Setenv("HTTP_SHUTDOWN_TIMEOUT", "")
	for _, k := range []string{
		"GEO_PUBLIC_RATE_LIMIT_PER_MINUTE", "GEO_PUBLIC_RATE_LIMIT_BURST",
		"GEO_TRUSTED_RATE_LIMIT_PER_MINUTE", "GEO_TRUSTED_RATE_LIMIT_BURST",
		"GEO_INTERNAL_RATE_LIMIT_PER_MINUTE", "GEO_INTERNAL_RATE_LIMIT_BURST",
		"GEO_INTERNAL_API_KEY", "GEO_TRUSTED_API_KEYS",
		"GEO_ACCESS_CLIENT_TTL", "GEO_ACCESS_CLEANUP_INTERVAL", "GEO_TRUST_PROXY_HEADERS",
	} {
		t.Setenv(k, "")
	}

	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Port != "8080" || cfg.DatabasePath != "./data/geo.db" {
		t.Fatalf("%+v", cfg)
	}
	if cfg.Env != "development" {
		t.Fatalf("env=%q", cfg.Env)
	}
	if cfg.Host != "127.0.0.1" || cfg.BasePath != "" {
		t.Fatalf("host=%q base=%q", cfg.Host, cfg.BasePath)
	}
	if cfg.ReadTimeout != 5*time.Second {
		t.Fatalf("read timeout=%v", cfg.ReadTimeout)
	}
	if cfg.ReadHeaderTimeout != 5*time.Second {
		t.Fatalf("read header timeout=%v", cfg.ReadHeaderTimeout)
	}
	if cfg.Access.Public.RequestsPerMinute != 60 {
		t.Fatalf("access defaults=%+v", cfg.Access.Public)
	}
}

func TestLoadInvalidLogLevel(t *testing.T) {
	t.Setenv("PORT", "8080")
	t.Setenv("GEO_DATABASE_PATH", "./data/geo.db")
	t.Setenv("LOG_LEVEL", "verbose")
	_, err := config.Load()
	if err == nil {
		t.Fatal("expected error")
	}
}

func TestLoadInvalidEnv(t *testing.T) {
	t.Setenv("PORT", "8080")
	t.Setenv("GEO_DATABASE_PATH", "./data/geo.db")
	t.Setenv("LOG_LEVEL", "info")
	t.Setenv("GEO_ENV", "prod")
	_, err := config.Load()
	if err == nil {
		t.Fatal("expected error")
	}
}

func TestLoadHostAndBasePath(t *testing.T) {
	t.Setenv("GEO_HOST", "127.0.0.1")
	t.Setenv("PORT", "8080")
	t.Setenv("GEO_BASE_PATH", "//geo//")
	t.Setenv("GEO_ENV", "development")
	t.Setenv("GEO_DATABASE_PATH", "./data/geo.db")
	t.Setenv("LOG_LEVEL", "info")

	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Host != "127.0.0.1" {
		t.Fatalf("host=%q", cfg.Host)
	}
	if cfg.BasePath != "/geo" {
		t.Fatalf("base path=%q", cfg.BasePath)
	}
}

func TestLoadProductionRequiresRealInternalKey(t *testing.T) {
	t.Setenv("GEO_HOST", "127.0.0.1")
	t.Setenv("PORT", "8080")
	t.Setenv("GEO_BASE_PATH", "/geo")
	t.Setenv("GEO_ENV", "production")
	t.Setenv("GEO_DATABASE_PATH", "/opt/geo-api/current/geo.db")
	t.Setenv("LOG_LEVEL", "info")
	t.Setenv("GEO_INTERNAL_API_KEY", "change-me-local-development-key")

	if _, err := config.Load(); err == nil {
		t.Fatal("expected placeholder internal key to be rejected")
	}
}
