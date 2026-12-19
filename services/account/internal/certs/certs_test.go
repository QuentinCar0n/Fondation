package certs

import (
	"crypto/ed25519"
	"crypto/rand"
	"testing"
)

type testDevice struct {
	pub   ed25519.PublicKey
	priv  ed25519.PrivateKey
	noise []byte
}

func newTestDevice(t *testing.T) testDevice {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	noise := make([]byte, 32)
	_, _ = rand.Read(noise)
	return testDevice{pub, priv, noise}
}

func TestChainVerifiesAndRejectsForgery(t *testing.T) {
	root := newTestDevice(t)
	child := newTestDevice(t)
	rogue := newTestDevice(t)
	rootID, childID, rogueID := DeviceID(root.pub), DeviceID(child.pub), DeviceID(rogue.pub)

	devs := map[string]ChainDevice{
		rootID:  {rootID, root.noise, root.pub, rootID, ed25519.Sign(root.priv, DeviceCert(rootID, root.noise, root.pub, rootID))},
		childID: {childID, child.noise, child.pub, rootID, ed25519.Sign(root.priv, DeviceCert(childID, child.noise, child.pub, rootID))},
		// The rogue device signs itself and claims the root as issuer.
		rogueID: {rogueID, rogue.noise, rogue.pub, rootID, ed25519.Sign(rogue.priv, DeviceCert(rogueID, rogue.noise, rogue.pub, rootID))},
	}
	if err := VerifyChain(devs, childID, rootID); err != nil {
		t.Fatalf("child chain: %v", err)
	}
	if err := VerifyChain(devs, rootID, rootID); err != nil {
		t.Fatalf("root chain: %v", err)
	}
	if err := VerifyChain(devs, rogueID, rootID); err == nil {
		t.Fatal("rogue device verified")
	}
	// A swapped noise key breaks the signature.
	c := devs[childID]
	c.NoisePub = rogue.noise
	devs[childID] = c
	if err := VerifyChain(devs, childID, rootID); err == nil {
		t.Fatal("swapped noise key verified")
	}
}

func TestApprovalCodeStableAndSixDigits(t *testing.T) {
	sign := make([]byte, 32)
	noise := make([]byte, 32)
	for i := range sign {
		sign[i] = byte(i)
		noise[i] = byte(255 - i)
	}
	code := ApprovalCode(sign, noise)
	if len(code) != 9 || code[4] != '-' || code != ApprovalCode(sign, noise) {
		t.Fatalf("code %q", code)
	}
	// Cross-language vector: the Rust and Swift tests assert the same value.
	if code != ApprovalCodeVector {
		t.Fatalf("vector drift: got %s want %s", code, ApprovalCodeVector)
	}
	if DeviceID(sign) != DeviceIDVector {
		t.Fatalf("device id drift: got %s", DeviceID(sign))
	}
}
