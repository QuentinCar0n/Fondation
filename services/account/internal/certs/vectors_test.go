package certs

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"os"
	"testing"
)

// The same file is read by crates/fondation-remote/src/cloud_certs.rs and the FondationKit tests.
type codeVectors struct {
	Versions []struct {
		Version    int `json:"version"`
		Characters int `json:"characters"`
		Vectors    []struct {
			Name     string `json:"name"`
			SignHex  string `json:"sign_pub_hex"`
			NoiseHex string `json:"noise_pub_hex"`
			SignB64  string `json:"sign_pub_b64url"`
			NoiseB64 string `json:"noise_pub_b64url"`
			DeviceID string `json:"device_id"`
			Code     string `json:"code"`
		} `json:"vectors"`
	} `json:"versions"`
}

func TestApprovalCodesMatchTheSharedVectors(t *testing.T) {
	raw, err := os.ReadFile("testdata/approval_code_vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var f codeVectors
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	codes := map[int]func(sign, noise []byte) string{1: ApprovalCode, 2: ApprovalCodeV2}
	n := 0
	for _, version := range f.Versions {
		for _, v := range version.Vectors {
			n++
			sign, _ := hex.DecodeString(v.SignHex)
			noise, _ := hex.DecodeString(v.NoiseHex)
			if got := codes[version.Version](sign, noise); got != v.Code {
				t.Errorf("version %d %s: code %s, want %s", version.Version, v.Name, got, v.Code)
			}
			if DeviceID(sign) != v.DeviceID || B64(sign) != v.SignB64 || B64(noise) != v.NoiseB64 {
				t.Errorf("version %d %s: id or key encoding differs", version.Version, v.Name)
			}
		}
	}
	if n != 14 {
		t.Fatalf("%d vectors read, want 14", n)
	}
}

func TestParseCodeAcceptsBothForms(t *testing.T) {
	for raw, want := range map[string]string{
		"783A-MRRV-TGP8-1":   "783A-MRRV-TGP8-1",
		"783amrrvtgp81":      "783A-MRRV-TGP8-1",
		" 783a mrrv–tgp8 1 ": "783A-MRRV-TGP8-1",
		"qybe bvnm":          "QYBE-BVNM",
		"QYBE-BVNM":          "QYBE-BVNM",
		"QYBE-BVN":           "", // too short
		"783A-MRRV-TGP8":     "", // between the two lengths
		"783A-MRRV-TGP8-11":  "", // too long
		"O83A-MRRV-TGP8-1":   "", // O is not a character of a code
		"QYBE-BVNU":          "",
		"":                   "",
	} {
		if got := ParseCode(raw); got != want {
			t.Errorf("ParseCode(%q) = %q, want %q", raw, got, want)
		}
	}
}

func TestCodeKeyIsTheStartOfTheHash(t *testing.T) {
	sign, noise := bytes.Repeat([]byte{0xab}, 32), bytes.Repeat([]byte{0xcd}, 32)
	sum := codeHash("fondation-code/2", sign, noise)
	key, ok := CodeKey(ApprovalCodeV2(sign, noise))
	if !ok || !bytes.Equal(key, sum[:8]) {
		t.Fatalf("key %x (%v), want %x", key, ok, sum[:8])
	}
	if _, ok := CodeKey(ApprovalCode(sign, noise)); ok {
		t.Fatal("an 8-character code has no key")
	}
}
