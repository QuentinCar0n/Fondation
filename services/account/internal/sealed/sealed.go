// Package sealed encrypts a message to a host's Noise static key, so the relay can keep it
// (webhook requests held while the machine is offline) without being able to read it.
//
// Construction: one Noise_N_25519_AESGCM_SHA256 handshake message with an empty payload
// (48 bytes: ephemeral key and tag), then the plaintext in transport messages of at most
// Chunk bytes, each prefixed with its length (u32 big endian). The daemon opens it with
// `snow` and the X25519 key it already uses for Fondation Connect. Standard library only.
package sealed

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
)

// Protocol is the Noise protocol name (27 bytes, so h starts as the name padded to 32).
const Protocol = "Noise_N_25519_AESGCM_SHA256"

// Chunk is the largest plaintext of one transport message (Noise caps a message at 65535).
const Chunk = 60000

// Prologue binds a sealed webhook to its host.
func Prologue(hostID string) []byte { return []byte("fondation-webhook/1\n" + hostID) }

type symmetric struct {
	ck, h [32]byte
	k     []byte
	n     uint64
}

func hmacSum(key, data []byte) []byte {
	m := hmac.New(sha256.New, key)
	m.Write(data)
	return m.Sum(nil)
}

func hkdf2(ck, ikm []byte) ([]byte, []byte) {
	temp := hmacSum(ck, ikm)
	o1 := hmacSum(temp, []byte{1})
	o2 := hmacSum(temp, append(append([]byte{}, o1...), 2))
	return o1, o2
}

func (s *symmetric) mixHash(data []byte) {
	h := sha256.New()
	h.Write(s.h[:])
	h.Write(data)
	copy(s.h[:], h.Sum(nil))
}

func (s *symmetric) mixKey(ikm []byte) {
	ck, k := hkdf2(s.ck[:], ikm)
	copy(s.ck[:], ck)
	s.k, s.n = k, 0
}

func seal(k []byte, n uint64, ad, plaintext []byte) ([]byte, error) {
	block, err := aes.NewCipher(k)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, 12)
	binary.BigEndian.PutUint64(nonce[4:], n)
	return gcm.Seal(nil, nonce, plaintext, ad), nil
}

// Seal encrypts plaintext to the X25519 public key remote, bound to prologue.
func Seal(remote, prologue, plaintext []byte) ([]byte, error) {
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	return sealWith(eph, remote, prologue, plaintext)
}

func sealWith(eph *ecdh.PrivateKey, remote, prologue, plaintext []byte) ([]byte, error) {
	rs, err := ecdh.X25519().NewPublicKey(remote)
	if err != nil {
		return nil, errors.New("sealed: bad recipient key")
	}
	var s symmetric
	copy(s.h[:], Protocol)
	s.ck = s.h
	s.mixHash(prologue)
	s.mixHash(remote) // pre-message: <- s
	e := eph.PublicKey().Bytes()
	s.mixHash(e)
	dh, err := eph.ECDH(rs)
	if err != nil {
		return nil, err
	}
	s.mixKey(dh)
	tag, err := seal(s.k, s.n, s.h[:], nil) // empty payload
	if err != nil {
		return nil, err
	}
	s.mixHash(tag)
	k1, _ := hkdf2(s.ck[:], nil) // Split: initiator to responder
	out := make([]byte, 0, len(e)+len(tag)+len(plaintext)+(len(plaintext)/Chunk+1)*20)
	out = append(out, e...)
	out = append(out, tag...)
	var n uint64
	for off := 0; off < len(plaintext) || off == 0; off += Chunk {
		end := min(off+Chunk, len(plaintext))
		ct, err := seal(k1, n, nil, plaintext[off:end])
		if err != nil {
			return nil, err
		}
		n++
		out = binary.BigEndian.AppendUint32(out, uint32(len(ct)))
		out = append(out, ct...)
		if end == len(plaintext) {
			break
		}
	}
	return out, nil
}

// ErrOpen is returned for any message that does not decrypt.
var ErrOpen = errors.New("sealed: cannot open")

// Open is the inverse of Seal (tests, and a reference for the daemon side).
func Open(private, prologue, msg []byte) ([]byte, error) {
	priv, err := ecdh.X25519().NewPrivateKey(private)
	if err != nil || len(msg) < 48 {
		return nil, ErrOpen
	}
	var s symmetric
	copy(s.h[:], Protocol)
	s.ck = s.h
	s.mixHash(prologue)
	s.mixHash(priv.PublicKey().Bytes())
	e, tag := msg[:32], msg[32:48]
	s.mixHash(e)
	epub, err := ecdh.X25519().NewPublicKey(e)
	if err != nil {
		return nil, ErrOpen
	}
	dh, err := priv.ECDH(epub)
	if err != nil {
		return nil, ErrOpen
	}
	s.mixKey(dh)
	if _, err := open(s.k, s.n, s.h[:], tag); err != nil {
		return nil, ErrOpen
	}
	s.mixHash(tag)
	k1, _ := hkdf2(s.ck[:], nil)
	rest := msg[48:]
	var out []byte
	var n uint64
	for len(rest) > 0 {
		if len(rest) < 4 {
			return nil, ErrOpen
		}
		l := int(binary.BigEndian.Uint32(rest))
		if l > len(rest)-4 {
			return nil, ErrOpen
		}
		pt, err := open(k1, n, nil, rest[4:4+l])
		if err != nil {
			return nil, ErrOpen
		}
		n++
		out = append(out, pt...)
		rest = rest[4+l:]
	}
	return out, nil
}

func open(k []byte, n uint64, ad, ct []byte) ([]byte, error) {
	block, err := aes.NewCipher(k)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, 12)
	binary.BigEndian.PutUint64(nonce[4:], n)
	return gcm.Open(nil, nonce, ct, ad)
}
