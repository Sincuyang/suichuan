package relay

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const protocolVersion = 1

type Config struct {
	DataFile        string
	MaxMessageBytes int64
}

type Server struct {
	dataFile        string
	maxMessageBytes int64

	mu          sync.RWMutex
	credentials map[string]string
	clients     map[string]*clientConn
}

type clientConn struct {
	server *Server
	conn   *websocket.Conn

	writeMu sync.Mutex

	id               string
	name             string
	platform         string
	pairingSession   string
	pairingPublicKey string
	pairingExpiresAt int64
}

type credentialFile struct {
	Version int               `json:"version"`
	Devices map[string]string `json:"devices"`
}

type inboundMessage struct {
	Type             string          `json:"type"`
	DeviceID         string          `json:"deviceId,omitempty"`
	AuthKey          string          `json:"authKey,omitempty"`
	Name             string          `json:"name,omitempty"`
	Platform         string          `json:"platform,omitempty"`
	PairingSession   string          `json:"pairingSession,omitempty"`
	PairingPublicKey string          `json:"pairingPublicKey,omitempty"`
	PairingExpiresAt int64           `json:"pairingExpiresAt,omitempty"`
	To               string          `json:"to,omitempty"`
	Message          json.RawMessage `json:"message,omitempty"`
}

type presenceDevice struct {
	ID               string `json:"id"`
	Name             string `json:"name"`
	Platform         string `json:"platform"`
	PairingSession   string `json:"pairingSession,omitempty"`
	PairingPublicKey string `json:"pairingPublicKey,omitempty"`
	PairingExpiresAt int64  `json:"pairingExpiresAt,omitempty"`
}

func New(config Config) (*Server, error) {
	if config.MaxMessageBytes <= 0 {
		config.MaxMessageBytes = 1024 * 1024
	}
	server := &Server{
		dataFile:        config.DataFile,
		maxMessageBytes: config.MaxMessageBytes,
		credentials:     make(map[string]string),
		clients:         make(map[string]*clientConn),
	}
	if err := server.loadCredentials(); err != nil {
		return nil, err
	}
	return server, nil
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", s.handleHealth)
	mux.HandleFunc("/ws", s.handleWebSocket)
	return mux
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	s.mu.RLock()
	online := len(s.clients)
	s.mu.RUnlock()
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"ok":      true,
		"service": "suichuan-relay",
		"version": protocolVersion,
		"online":  online,
	})
}

func (s *Server) handleWebSocket(w http.ResponseWriter, r *http.Request) {
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		OriginPatterns:  []string{"*"},
		CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		return
	}
	conn.SetReadLimit(s.maxMessageBytes)
	client := &clientConn{server: s, conn: conn}
	defer func() {
		s.unregister(client)
		_ = conn.Close(websocket.StatusNormalClosure, "")
	}()
	if err := client.readLoop(r.Context()); err != nil &&
		websocket.CloseStatus(err) == -1 {
		// Network errors are expected when a mobile device changes networks.
	}
}

func (c *clientConn) readLoop(ctx context.Context) error {
	registered := false
	for {
		messageType, data, err := c.conn.Read(ctx)
		if err != nil {
			return err
		}
		if messageType == websocket.MessageBinary {
			if !registered {
				return c.reject("register_first", "设备尚未注册")
			}
			// Binary framing v1: version, sender(16), recipient(16),
			// upload id(16), ack id(16), chunk index(4), MAC(16), ciphertext.
			if len(data) < 1+16+16+16+16+4+16 || data[0] != protocolVersion {
				continue
			}
			sender := hex.EncodeToString(data[1:17])
			if sender != c.id {
				continue
			}
			recipient := hex.EncodeToString(data[17:33])
			target := c.server.client(recipient)
			if target == nil {
				_ = c.sendText(map[string]any{
					"type": "binary_undeliverable",
					"from": c.id,
					"to":   recipient,
				})
				continue
			}
			if err := target.sendBinary(data); err != nil {
				_ = c.sendText(map[string]any{
					"type": "binary_undeliverable",
					"from": c.id,
					"to":   recipient,
				})
			}
			continue
		}
		if messageType != websocket.MessageText {
			continue
		}
		var message inboundMessage
		if err := json.Unmarshal(data, &message); err != nil {
			continue
		}
		switch message.Type {
		case "register":
			if registered {
				continue
			}
			if err := c.server.register(c, message); err != nil {
				return c.reject("registration_rejected", err.Error())
			}
			registered = true
			c.server.broadcastPresence()
		case "presence_update":
			if !registered {
				continue
			}
			c.server.updatePresence(c, message)
		case "relay":
			if !registered || message.To == "" || len(message.Message) == 0 {
				continue
			}
			target := c.server.client(message.To)
			if target == nil {
				_ = c.sendText(map[string]any{
					"type": "undeliverable",
					"from": c.id,
					"to":   message.To,
				})
				continue
			}
			if err := target.sendText(map[string]any{
				"type":    "relay",
				"from":    c.id,
				"message": message.Message,
			}); err != nil {
				_ = c.sendText(map[string]any{
					"type": "undeliverable",
					"from": c.id,
					"to":   message.To,
				})
			}
		}
	}
}

func (s *Server) register(client *clientConn, message inboundMessage) error {
	if len(message.DeviceID) != 32 {
		return errors.New("invalid device id")
	}
	rawID, err := hex.DecodeString(message.DeviceID)
	if err != nil || len(rawID) != 16 {
		return errors.New("invalid device id")
	}
	if len(message.AuthKey) < 32 {
		return errors.New("invalid device credential")
	}
	if len(message.Name) > 80 || len(message.Platform) > 32 {
		return errors.New("device profile is too large")
	}
	if err := s.claimDevice(message.DeviceID, message.AuthKey); err != nil {
		return err
	}

	s.mu.Lock()
	previous := s.clients[message.DeviceID]
	client.id = message.DeviceID
	client.name = message.Name
	client.platform = message.Platform
	s.clients[client.id] = client
	s.mu.Unlock()
	if previous != nil && previous != client {
		_ = previous.conn.Close(websocket.StatusPolicyViolation, "replaced by a newer session")
	}
	return client.sendText(map[string]any{
		"type":     "registered",
		"deviceId": client.id,
	})
}

func (s *Server) updatePresence(client *clientConn, message inboundMessage) {
	s.mu.Lock()
	if s.clients[client.id] != client {
		s.mu.Unlock()
		return
	}
	if len(message.Name) > 80 || len(message.Platform) > 32 {
		s.mu.Unlock()
		return
	}
	if message.Name != "" {
		client.name = message.Name
	}
	if message.Platform != "" {
		client.platform = message.Platform
	}
	client.pairingSession = message.PairingSession
	client.pairingPublicKey = message.PairingPublicKey
	client.pairingExpiresAt = message.PairingExpiresAt
	s.mu.Unlock()
	s.broadcastPresence()
}

func (s *Server) unregister(client *clientConn) {
	if client.id == "" {
		return
	}
	s.mu.Lock()
	removed := false
	if s.clients[client.id] == client {
		delete(s.clients, client.id)
		removed = true
	}
	s.mu.Unlock()
	if removed {
		s.broadcastPresence()
	}
}

func (s *Server) client(id string) *clientConn {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.clients[id]
}

func (s *Server) broadcastPresence() {
	s.mu.RLock()
	devices := make([]presenceDevice, 0, len(s.clients))
	targets := make([]*clientConn, 0, len(s.clients))
	for _, client := range s.clients {
		devices = append(devices, presenceDevice{
			ID:               client.id,
			Name:             client.name,
			Platform:         client.platform,
			PairingSession:   client.pairingSession,
			PairingPublicKey: client.pairingPublicKey,
			PairingExpiresAt: client.pairingExpiresAt,
		})
		targets = append(targets, client)
	}
	s.mu.RUnlock()
	message := map[string]any{"type": "presence", "devices": devices}
	for _, target := range targets {
		_ = target.sendText(message)
	}
}

func (c *clientConn) reject(code, reason string) error {
	_ = c.sendText(map[string]any{
		"type":   "error",
		"code":   code,
		"reason": reason,
	})
	return c.conn.Close(websocket.StatusPolicyViolation, code)
}

func (c *clientConn) sendText(value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	return c.conn.Write(ctx, websocket.MessageText, data)
}

func (c *clientConn) sendBinary(data []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	return c.conn.Write(ctx, websocket.MessageBinary, data)
}

func (s *Server) claimDevice(id, authKey string) error {
	sum := sha256.Sum256([]byte(authKey))
	candidate := hex.EncodeToString(sum[:])

	s.mu.Lock()
	defer s.mu.Unlock()
	existing, found := s.credentials[id]
	if found {
		if subtle.ConstantTimeCompare([]byte(existing), []byte(candidate)) != 1 {
			return errors.New("device credential does not match")
		}
		return nil
	}
	s.credentials[id] = candidate
	if err := s.saveCredentialsLocked(); err != nil {
		delete(s.credentials, id)
		return fmt.Errorf("persist device credential: %w", err)
	}
	return nil
}

func (s *Server) loadCredentials() error {
	if s.dataFile == "" {
		return nil
	}
	data, err := os.ReadFile(s.dataFile)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var stored credentialFile
	if err := json.Unmarshal(data, &stored); err != nil {
		return fmt.Errorf("decode credential file: %w", err)
	}
	if stored.Devices != nil {
		s.credentials = stored.Devices
	}
	return nil
}

func (s *Server) saveCredentialsLocked() error {
	if s.dataFile == "" {
		return nil
	}
	directory := filepath.Dir(s.dataFile)
	if err := os.MkdirAll(directory, 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(credentialFile{
		Version: protocolVersion,
		Devices: s.credentials,
	}, "", "  ")
	if err != nil {
		return err
	}
	temp := s.dataFile + ".tmp"
	if err := os.WriteFile(temp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(temp, s.dataFile)
}
