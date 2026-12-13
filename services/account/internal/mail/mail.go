// Package mail sends the magic-link e-mails. In development it writes .eml files to a
// directory and never sends anything; in production it uses the Azure Communication
// Services Email REST API.
package mail

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Message is one outgoing e-mail.
type Message struct {
	To      string
	Subject string
	Text    string
}

// Sender delivers a message.
type Sender interface {
	Send(ctx context.Context, m Message) error
}

// FileSender writes each message as an .eml file. Development and tests only.
type FileSender struct {
	Dir  string
	From string
}

// Send writes the message to Dir.
func (f FileSender) Send(_ context.Context, m Message) error {
	if err := os.MkdirAll(f.Dir, 0o700); err != nil {
		return fmt.Errorf("mail dir: %w", err)
	}
	b := make([]byte, 4)
	_, _ = rand.Read(b)
	name := fmt.Sprintf("%d-%s.eml", time.Now().UnixNano(), hex.EncodeToString(b))
	return os.WriteFile(filepath.Join(f.Dir, name), []byte(render(f.From, m)), 0o600)
}

// ACSSender sends through the Azure Communication Services Email REST API, signed with
// the resource access key (HMAC-SHA256). The key comes from Key Vault.
type ACSSender struct {
	Endpoint string // https://<resource>.communication.azure.com
	Key      []byte // decoded access key
	From     string // DoNotReply@<verified domain>
	Client   *http.Client
}

// ParseACSConnectionString reads "endpoint=https://...;accesskey=...".
func ParseACSConnectionString(cs string) (endpoint string, key []byte, err error) {
	for _, part := range strings.Split(cs, ";") {
		k, v, ok := strings.Cut(part, "=")
		if !ok {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "endpoint":
			endpoint = strings.TrimRight(strings.TrimSpace(v), "/")
		case "accesskey":
			key, err = base64.StdEncoding.DecodeString(strings.TrimSpace(v))
			if err != nil {
				return "", nil, fmt.Errorf("acs access key: %w", err)
			}
		}
	}
	if endpoint == "" || len(key) == 0 {
		return "", nil, fmt.Errorf("acs connection string needs endpoint and accesskey")
	}
	return endpoint, key, nil
}

// Send delivers the message.
func (a ACSSender) Send(ctx context.Context, m Message) error {
	body, err := json.Marshal(map[string]any{
		"senderAddress": a.From,
		"recipients":    map[string]any{"to": []map[string]string{{"address": m.To}}},
		"content":       map[string]string{"subject": m.Subject, "plainText": m.Text},
	})
	if err != nil {
		return err
	}
	u, err := url.Parse(a.Endpoint + "/emails:send?api-version=2023-03-31")
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, u.String(), bytes.NewReader(body))
	if err != nil {
		return err
	}
	sum := sha256.Sum256(body)
	contentHash := base64.StdEncoding.EncodeToString(sum[:])
	date := time.Now().UTC().Format(http.TimeFormat)
	toSign := "POST\n" + u.RequestURI() + "\n" + date + ";" + u.Host + ";" + contentHash
	mac := hmac.New(sha256.New, a.Key)
	mac.Write([]byte(toSign))
	sig := base64.StdEncoding.EncodeToString(mac.Sum(nil))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("x-ms-date", date)
	req.Header.Set("x-ms-content-sha256", contentHash)
	req.Header.Set("Authorization", "HMAC-SHA256 SignedHeaders=x-ms-date;host;x-ms-content-sha256&Signature="+sig)
	client := a.Client
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second}
	}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("acs send: %w", err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != http.StatusAccepted && resp.StatusCode != http.StatusOK {
		return fmt.Errorf("acs send: status %d", resp.StatusCode)
	}
	return nil
}

func render(from string, m Message) string {
	var b strings.Builder
	b.WriteString("From: " + from + "\r\n")
	b.WriteString("To: " + m.To + "\r\n")
	b.WriteString("Subject: " + m.Subject + "\r\n")
	b.WriteString("Date: " + time.Now().UTC().Format(time.RFC1123Z) + "\r\n")
	b.WriteString("MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n")
	b.WriteString(strings.ReplaceAll(m.Text, "\n", "\r\n"))
	return b.String()
}
