package server

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sync"
	"time"

	"github.com/OhRats-Technologies/rc/pkg/protocol"
)

type eventSubscriber struct {
	userID string
	dev    bool
}

type EventHub struct {
	mu              sync.Mutex
	clients         map[chan []byte]eventSubscriber
	authorize       func(userID, workspaceID string) bool
	deviceWorkspace func(deviceID string) string
}

func NewEventHub() *EventHub {
	return &EventHub{
		clients: make(map[chan []byte]eventSubscriber),
	}
}

func (h *EventHub) Publish(eventType string, data any) {
	payload, ok := data.(map[string]any)
	if !ok {
		payload = map[string]any{"value": data}
	}
	payload["kind"] = eventType
	raw, err := json.Marshal(payload)
	if err != nil {
		return
	}
	msg := []byte("data: " + string(raw) + "\n\n")

	workspaceID := h.eventWorkspace(payload)
	authorize := h.authorize

	h.mu.Lock()
	targets := make([]struct {
		ch  chan []byte
		sub eventSubscriber
	}, 0, len(h.clients))
	for ch, sub := range h.clients {
		targets = append(targets, struct {
			ch  chan []byte
			sub eventSubscriber
		}{ch: ch, sub: sub})
	}
	h.mu.Unlock()

	allowed := make(map[string]bool)
	deliver := make([]chan []byte, 0, len(targets))
	for _, target := range targets {
		if target.sub.dev || authorize == nil {
			deliver = append(deliver, target.ch)
			continue
		}
		if workspaceID == "" || target.sub.userID == "" {
			continue
		}
		ok, cached := allowed[target.sub.userID]
		if !cached {
			ok = authorize(target.sub.userID, workspaceID)
			allowed[target.sub.userID] = ok
		}
		if ok {
			deliver = append(deliver, target.ch)
		}
	}

	h.mu.Lock()
	defer h.mu.Unlock()
	for _, ch := range deliver {
		if _, exists := h.clients[ch]; !exists {
			continue
		}
		select {
		case ch <- msg:
		default:
		}
	}
}

func (h *EventHub) eventWorkspace(payload map[string]any) string {
	if workspaceID, ok := payload["workspaceId"].(string); ok && workspaceID != "" {
		return workspaceID
	}
	if deviceID, ok := payload["deviceId"].(string); ok && deviceID != "" && h.deviceWorkspace != nil {
		return h.deviceWorkspace(deviceID)
	}
	return ""
}

func (h *EventHub) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "Streaming unsupported", http.StatusInternalServerError)
		return
	}

	userID, _ := requestUserID(r)
	sub := eventSubscriber{
		userID: userID,
		dev:    developmentAccessFrom(r),
	}

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")

	ch := make(chan []byte, 16)
	h.mu.Lock()
	h.clients[ch] = sub
	h.mu.Unlock()

	defer func() {
		h.mu.Lock()
		delete(h.clients, ch)
		h.mu.Unlock()
		close(ch)
	}()

	// Clear the server WriteTimeout for long-lived SSE streams.
	_ = http.NewResponseController(w).SetWriteDeadline(time.Time{})

	// Send initial ping
	if _, err := fmt.Fprintf(w, ": ping\n\n"); err != nil {
		return
	}
	flusher.Flush()

	ping := time.NewTicker(protocol.KeepaliveInterval)
	defer ping.Stop()

	for {
		select {
		case <-r.Context().Done():
			return
		case <-ping.C:
			if _, err := fmt.Fprintf(w, ": ping\n\n"); err != nil {
				return
			}
			flusher.Flush()
		case msg, ok := <-ch:
			if !ok {
				return
			}
			if _, err := w.Write(msg); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}
