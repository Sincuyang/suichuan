package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/Sincuyang/suichuan/relay/internal/relay"
)

func main() {
	listen := flag.String("listen", ":8080", "address for the plain HTTP/WebSocket listener behind a TLS reverse proxy")
	dataFile := flag.String("data", "./data/devices.json", "file used to persist device registration hashes")
	maxMessage := flag.Int("max-message-bytes", 1024*1024, "maximum WebSocket message size")
	flag.Parse()

	server, err := relay.New(relay.Config{
		DataFile:        *dataFile,
		MaxMessageBytes: int64(*maxMessage),
	})
	if err != nil {
		log.Fatalf("initialize relay: %v", err)
	}

	httpServer := &http.Server{
		Addr:              *listen,
		Handler:           server.Handler(),
		ReadHeaderTimeout: 8 * time.Second,
		IdleTimeout:       90 * time.Second,
	}
	ctx, stop := signal.NotifyContext(
		context.Background(),
		os.Interrupt,
		syscall.SIGTERM,
	)
	defer stop()

	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		_ = httpServer.Shutdown(shutdownCtx)
	}()

	log.Printf("Suichuan relay listening on %s; health endpoint /healthz", *listen)
	if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("relay stopped: %v", err)
	}
}
