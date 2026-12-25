// Package certs holds the signed statements shared by the account service, fondationd
// and the Apple apps. The byte layout is fixed: Rust (crates/fondation-remote/src/cloud_certs.rs)
// and Swift (FondationKit AccountCrypto.swift) build exactly the same bytes.
//
// A device certificate binds a device id to its two public keys (X25519 for Noise,
// Ed25519 for signatures) and names the approved device that vouched for it. The first
// device of an account signs its own certificate and becomes the account root.
package certs

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"regexp"
	"strings"
)

var b64 = base64.RawURLEncoding

// B64 encodes bytes the way every certificate field does (base64url, no padding).
func B64(b []byte) string { return b64.EncodeToString(b) }

// UnB64 decodes a base64url field.
func UnB64(s string) ([]byte, error) { return b64.DecodeString(s) }

// DeviceID derives the stable id of a device from its Ed25519 public key.
func DeviceID(signPub []byte) string { return "dev_" + idHash(signPub) }

// HostID derives the stable id of a host from its Ed25519 public key.
func HostID(signPub []byte) string { return "host_" + idHash(signPub) }

func idHash(pub []byte) string {
	h := sha256.Sum256(pub)
	return hex.EncodeToString(h[:12])
}

// RootFingerprint is what a join command carries so a new machine knows which account
// root to trust without asking the cloud.
func RootFingerprint(rootSignPub []byte) string {
	h := sha256.Sum256(rootSignPub)
	return hex.EncodeToString(h[:8])
}

// DeviceCert is the canonical text signed by the issuer.
func DeviceCert(deviceID string, noisePub, signPub []byte, issuerID string) []byte {
	return []byte(strings.Join([]string{
		"fondation-device-cert/1",
		"device:" + deviceID,
		"noise:" + B64(noisePub),
		"sign:" + B64(signPub),
		"issuer:" + issuerID,
	}, "\n"))
}

// HostCert is the canonical text an approved device signs when it adds a machine.
func HostCert(hostID string, noisePub, signPub []byte, issuerID string) []byte {
	return []byte(strings.Join([]string{
		"fondation-host-cert/1",
		"host:" + hostID,
		"noise:" + B64(noisePub),
		"sign:" + B64(signPub),
		"issuer:" + issuerID,
	}, "\n"))
}

// Revocation is the canonical text an approved device signs to revoke a device or a host.
func Revocation(targetID, issuerID string, atUnix int64) []byte {
	return []byte(strings.Join([]string{
		"fondation-revoke/1",
		"target:" + targetID,
		"issuer:" + issuerID,
		fmt.Sprintf("at:%d", atUnix),
	}, "\n"))
}

// ProofOfPossession is signed by a key holder at sign-in or at relay login.
func ProofOfPossession(purpose, id string, nonce []byte) []byte {
	return []byte("fondation-pop/1\n" + purpose + "\n" + id + "\n" + B64(nonce))
}

const codeAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

// Characters of the two approval codes, without dashes.
const (
	codeChars   = 8
	codeV2Chars = 13
)

func codeHash(label string, signPub, noisePub []byte) []byte {
	h := sha256.New()
	h.Write([]byte(label))
	h.Write(signPub)
	h.Write(noisePub)
	return h.Sum(nil)
}

// crockford writes the first n groups of 5 bits of sum, with a dash every 4 characters.
func crockford(sum []byte, n int) string {
	out := make([]byte, 0, n+n/4)
	for i := range n {
		if i > 0 && i%4 == 0 {
			out = append(out, '-')
		}
		bit := i * 5
		w := binary.BigEndian.Uint16(sum[bit/8:])
		out = append(out, codeAlphabet[(w>>(11-bit%8))&31])
	}
	return string(out)
}

// ApprovalCode is the 8-character code "XXXX-XXXX" (first 40 bits of a SHA-256, Crockford
// base32) that apps before the 13-character code read in `code` and `approval_code`.
func ApprovalCode(signPub, noisePub []byte) string {
	return crockford(codeHash("fondation-code/1", signPub, noisePub), codeChars)
}

// ApprovalCodeV2 is the code a person compares before an approval: 13 characters
// "XXXX-XXXX-XXXX-X", the first 65 bits of a SHA-256 over both public keys.
func ApprovalCodeV2(signPub, noisePub []byte) string {
	return crockford(codeHash("fondation-code/2", signPub, noisePub), codeV2Chars)
}

var notCode = regexp.MustCompile(`[^0-9A-Z]`)

// ParseCode reads a typed code in either form ("783a mrrv tgp8 1", "QYBE-BVNM") and returns it
// as printed, or "" when it is not a code.
func ParseCode(raw string) string {
	c := notCode.ReplaceAllString(strings.ToUpper(raw), "")
	if len(c) != codeChars && len(c) != codeV2Chars {
		return ""
	}
	out := make([]byte, 0, len(c)+len(c)/4)
	for i := range len(c) {
		if strings.IndexByte(codeAlphabet, c[i]) < 0 {
			return ""
		}
		if i > 0 && i%4 == 0 {
			out = append(out, '-')
		}
		out = append(out, c[i])
	}
	return string(out)
}

// CodeKey is the first 64 bits of the hash behind a 13-character code, the key its machine is
// stored under (`host_links.code_key`). ok is false for any other code.
func CodeKey(code string) (key []byte, ok bool) {
	c := strings.ReplaceAll(ParseCode(code), "-", "")
	if len(c) != codeV2Chars {
		return nil, false
	}
	var v uint64
	for i := range codeV2Chars - 1 {
		v = v<<5 | uint64(strings.IndexByte(codeAlphabet, c[i]))
	}
	v = v<<4 | uint64(strings.IndexByte(codeAlphabet, c[codeV2Chars-1]))>>1
	return binary.BigEndian.AppendUint64(nil, v), true
}

// ErrBadSignature is returned for any signature or key that does not verify.
var ErrBadSignature = errors.New("certs: bad signature")

// Verify checks an Ed25519 signature over msg.
func Verify(signPub, msg, sig []byte) error {
	if len(signPub) != ed25519.PublicKeySize || len(sig) != ed25519.SignatureSize {
		return ErrBadSignature
	}
	if !ed25519.Verify(ed25519.PublicKey(signPub), msg, sig) {
		return ErrBadSignature
	}
	return nil
}

// ChainDevice is the minimum a verifier needs about each device of an account.
type ChainDevice struct {
	ID       string
	NoisePub []byte
	SignPub  []byte
	Issuer   string
	CertSig  []byte
}

// VerifyChain checks that the device with id walks back to the root through valid
// signatures. Revocation of an issuer does not break certificates it issued earlier;
// callers check the status of the target device separately.
func VerifyChain(devices map[string]ChainDevice, id, rootID string) error {
	seen := map[string]bool{}
	cur := id
	for i := 0; i < 64; i++ {
		d, ok := devices[cur]
		if !ok || seen[cur] {
			return ErrBadSignature
		}
		seen[cur] = true
		if DeviceID(d.SignPub) != d.ID {
			return ErrBadSignature
		}
		issuer, ok := devices[d.Issuer]
		if !ok {
			return ErrBadSignature
		}
		if err := Verify(issuer.SignPub, DeviceCert(d.ID, d.NoisePub, d.SignPub, d.Issuer), d.CertSig); err != nil {
			return err
		}
		if cur == rootID {
			if d.Issuer != rootID {
				return ErrBadSignature
			}
			return nil
		}
		if d.Issuer == cur {
			return ErrBadSignature // a self-signed device that is not the root
		}
		cur = d.Issuer
	}
	return ErrBadSignature
}
