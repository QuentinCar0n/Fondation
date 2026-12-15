// Command account runs the Fondation account service: account API and relay.
package main

import (
	"context"
	"errors"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"fondation-ultra/services/account/internal/app"
	"fondation-ultra/services/account/internal/config"
	"fondation-ultra/services/account/internal/db"
	"fondation-ultra/services/account/internal/logging"
	"fondation-ultra/services/account/internal/mail"
)

func main() {
	cfg, cfgErr := config.Load()
	logging.Init(logging.Options{Service: "fondation-account", Version: cfg.Version, Env: cfg.Env})
	log := logging.Module("main")
	if cfgErr != nil {
		log.Fatal().Err(cfgErr).Msg("config_invalid")
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	pool, err := db.Open(ctx, cfg.DatabaseURL)
	if err != nil {
		log.Fatal().Err(err).Msg("database_unreachable")
	}
	defer pool.Close()
	applied, err := db.Migrate(ctx, pool)
	if err != nil {
		log.Fatal().Err(err).Msg("migration_failed")
	}

	var sender mail.Sender
	mode := "none"
	switch {
	case cfg.MailDir != "":
		sender, mode = mail.FileSender{Dir: cfg.MailDir, From: cfg.MailFrom}, "file"
	case cfg.ACSConnection != "":
		endpoint, key, err := mail.ParseACSConnectionString(cfg.ACSConnection)
		if err != nil {
			log.Fatal().Err(err).Msg("mail_config_invalid")
		}
		sender, mode = mail.ACSSender{Endpoint: endpoint, Key: key, From: cfg.MailFrom}, "acs"
	default:
		log.Fatal().Msg("mail_not_configured")
	}

	srv, err := app.New(cfg, pool, logging.Module("api"), sender)
	if err != nil {
		log.Fatal().Err(err).Msg("server_init_failed")
	}
	httpSrv := &http.Server{
		Addr:              cfg.Addr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	log.Info().Str("addr", cfg.Addr).Int("migrations_applied", applied).Str("mail_mode", mode).
		Bool("github_configured", cfg.GitHubEnabled()).Bool("mail_test_mode", cfg.MailTestEnabled()).Str("webauthn_rp_id", cfg.WebAuthnRPID).Msg("service_starting")
	go func() {
		<-ctx.Done()
		// Relay sockets are hijacked: Shutdown does not see them. Close them with "going
		// away" first so every host and device reconnects to the next revision at once.
		srv.Relay().Shutdown()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(shutdownCtx)
	}()
	if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Error().Err(err).Msg("server_failed")
		os.Exit(1)
	}
	log.Info().Msg("service_stopped")
}
