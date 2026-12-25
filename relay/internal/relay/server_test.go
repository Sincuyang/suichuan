package relay

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestRelayRoutesControlAndBinaryAndProtectsIdentity(t *testing.T) {
	server, err := New(Config{
		DataFile:        filepath.Join(t.TempDir(), "devices.json"),
		MaxMessageBytes: 1024 * 1024,
	})
	if err != nil {
		t.Fatal(err)
	}
	httpServer := httptest.NewServer(server.Handler())
	defer httpServer.Close()
	wsURL := strings.Replace(httpServer.URL, "http://", "ws://", 1) + "/ws"

	alice := dialRelay(t, wsURL)
	defer alice.Close(websocket.StatusNormalClosure, "")
	bob := dialRelay(t, wsURL)
	defer bob.Close(websocket.StatusNormalClosure, "")
	aliceID := "11111111111111111111111111111111"
	bobID := "22222222222222222222222222222222"
	credential := "abcdefghijklmnopqrstuvwxyz0123456789ABCDEF"
	registerRelay(t, alice, aliceID, "Alice Phone", credential)
	registerRelay(t, bob, bobID, "Bob PC", credential)
	readUntilType(t, alice, "presence")

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := alice.Write(ctx, websocket.MessageText, []byte(`{
		"type":"relay",
		"to":"`+bobID+`",
		"message":{"m":"request","id":"request-1","kind":"text"}
	}`)); err != nil {
		t.Fatal(err)
	}
	forwarded := readUntilType(t, bob, "relay")
	if forwarded["from"] != aliceID {
		t.Fatalf("unexpected sender: %#v", forwarded["from"])
	}

	frame := make([]byte, 96)
	frame[0] = 1
	aliceRaw, _ := hex.DecodeString(aliceID)
	bobRaw, _ := hex.DecodeString(bobID)
	copy(frame[1:17], aliceRaw)
	copy(frame[17:33], bobRaw)
	for index := 33; index < len(frame); index++ {
		frame[index] = byte(index)
	}
	if err := alice.Write(ctx, websocket.MessageBinary, frame); err != nil {
		t.Fatal(err)
	}
	messageType, received, err := bob.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if messageType != websocket.MessageBinary || string(received) != string(frame) {
		t.Fatal("binary relay frame changed during forwarding")
	}

	impostor := dialRelay(t, wsURL)
	defer impostor.Close(websocket.StatusNormalClosure, "")
	if err := impostor.Write(ctx, websocket.MessageText, []byte(`{
		"type":"register",
		"deviceId":"`+aliceID+`",
		"authKey":"wrong-credential-that-is-long-enough",
		"name":"Impostor",
		"platform":"android"
	}`)); err != nil {
		t.Fatal(err)
	}
	rejected := readUntilType(t, impostor, "error")
	if rejected["code"] != "registration_rejected" {
		t.Fatalf("unexpected rejection: %#v", rejected)
	}
}

func dialRelay(t *testing.T, url string) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	return conn
}

func registerRelay(
	t *testing.T,
	conn *websocket.Conn,
	id string,
	name string,
	authKey string,
) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	message, _ := json.Marshal(map[string]any{
		"type":     "register",
		"deviceId": id,
		"authKey":  authKey,
		"name":     name,
		"platform": "windows",
	})
	if err := conn.Write(ctx, websocket.MessageText, message); err != nil {
		t.Fatal(err)
	}
	registered := readUntilType(t, conn, "registered")
	if registered["deviceId"] != id {
		t.Fatalf("unexpected registered device: %#v", registered)
	}
}

func readUntilType(t *testing.T, conn *websocket.Conn, wanted string) map[string]any {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for {
		messageType, data, err := conn.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if messageType != websocket.MessageText {
			continue
		}
		var decoded map[string]any
		if err := json.Unmarshal(data, &decoded); err != nil {
			t.Fatal(err)
		}
		if decoded["type"] == wanted {
			return decoded
		}
	}
}
