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

// ApprovalCode is the code both sides show before an approval, in T3's format
// (first 40 bits of a SHA-256, Crockford base32, "XXXX-XXXX"). A cloud that swaps a key
// changes the code, so the person sees a mismatch.
func ApprovalCode(signPub, noisePub []byte) string {
	h := sha256.New()
	h.Write([]byte("fondation-code/1"))
	h.Write(signPub)
	h.Write(noisePub)
	sum := h.Sum(nil)
	const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	v := uint64(sum[0])<<32 | uint64(binary.BigEndian.Uint32(sum[1:5]))
	out := make([]byte, 0, 9)
	for i := 7; i >= 0; i-- {
		out = append(out, alphabet[(v>>(uint(i)*5))&31])
		if i == 4 {
			out = append(out, '-')
		}
	}
	return string(out)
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
