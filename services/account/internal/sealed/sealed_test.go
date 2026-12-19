package sealed

import (
	"bytes"
	"crypto/ecdh"
	"encoding/hex"
	"encoding/json"
	"os"
	"testing"
)

func fixedKey(b byte) *ecdh.PrivateKey {
	k, _ := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{b}, 32))
	return k
}

func TestSealOpenRoundTrip(t *testing.T) {
	host := fixedKey(7)
	pro := Prologue("host_abc")
	for _, size := range []int{0, 1, Chunk - 1, Chunk, Chunk + 1, 3*Chunk + 17} {
		msg := bytes.Repeat([]byte{'x'}, size)
		ct, err := Seal(host.PublicKey().Bytes(), pro, msg)
		if err != nil {
			t.Fatal(err)
		}
		got, err := Open(host.Bytes(), pro, ct)
		if err != nil || !bytes.Equal(got, msg) {
			t.Fatalf("size %d: %v", size, err)
		}
		if _, err := Open(host.Bytes(), Prologue("host_other"), ct); err == nil {
			t.Fatal("opened with another host prologue")
		}
		ct[len(ct)-1] ^= 1
		if _, err := Open(host.Bytes(), pro, ct); err == nil {
			t.Fatal("tampered message opened")
		}
	}
}

// The vector is opened by the daemon test (crates/fondation-remote, cloud_webhooks), so both
// sides agree on the exact bytes.
func TestCrossLanguageVector(t *testing.T) {
	host, eph := fixedKey(7), fixedKey(9)
	plain := []byte(`{"v":1,"token":"whk_test","body":"aGVsbG8="}`)
	ct, err := sealWith(eph, host.PublicKey().Bytes(), Prologue("host_vector"), plain)
	if err != nil {
		t.Fatal(err)
	}
	v := map[string]string{
		"host_private": hex.EncodeToString(host.Bytes()),
		"host_id":      "host_vector",
		"plaintext":    string(plain),
		"sealed":       hex.EncodeToString(ct),
	}
	b, _ := json.MarshalIndent(v, "", "  ")
	b = append(b, '\n')
	if os.Getenv("UPDATE_VECTORS") == "1" {
		_ = os.WriteFile("testdata/webhook_vector.json", b, 0o644)
	}
	want, err := os.ReadFile("testdata/webhook_vector.json")
	if err != nil || !bytes.Equal(want, b) {
		t.Fatalf("vector changed (UPDATE_VECTORS=1 to rewrite): %v", err)
	}
}
