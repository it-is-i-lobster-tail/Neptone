package main

import (
	"bytes"
	"crypto/mldsa"
	"crypto/rand"
	"crypto/x509"
	"encoding/asn1"
	"encoding/pem"
	"flag"
	"os"
	"testing"
)

// Golden CSR vectors shared with the Swift tests (NeptoneTests/CSRTests.swift).
//
// They are generated here with an encoder that mirrors NeptoneD's
// internal/enroll BuildCSR (encoding/asn1), from a fixed seed, and checked in.
// The Swift CSR builder must produce a byte-identical certificationRequestInfo
// for the same key and code, and these files must pass the server's checks
// (x509.ParseCertificateRequest, ML-DSA-65, CheckSignature, empty subject, and
// exactly one challengePassword UTF8String or no attributes).
//
//	go test ./mobile/neptonetls -run TestGoldenCSR -update   # regenerate

var update = flag.Bool("update", false, "rewrite golden CSR files")

var (
	goldenSeed = []byte{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31}
	goldenCode = "abcdefgh234567abcdefgh234567abcdef"

	oidChallengePassword = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 7}
	oidMLDSA65           = asn1.ObjectIdentifier{2, 16, 840, 1, 101, 3, 4, 3, 18}
)

func buildGoldenCSR(t *testing.T, key *mldsa.PrivateKey, challenge string) []byte {
	spki, err := x509.MarshalPKIXPublicKey(key.Public())
	if err != nil {
		t.Fatal(err)
	}
	var attrs []byte
	if challenge != "" {
		val, _ := asn1.MarshalWithParams(challenge, "utf8")
		set, _ := asn1.Marshal(asn1.RawValue{Class: asn1.ClassUniversal, Tag: asn1.TagSet, IsCompound: true, Bytes: val})
		oid, _ := asn1.Marshal(oidChallengePassword)
		attrs, _ = asn1.Marshal(asn1.RawValue{Class: asn1.ClassUniversal, Tag: asn1.TagSequence, IsCompound: true, Bytes: append(oid, set...)})
	}
	version, _ := asn1.Marshal(0)
	subject, _ := asn1.Marshal(asn1.RawValue{Class: asn1.ClassUniversal, Tag: asn1.TagSequence, IsCompound: true})
	attrField, _ := asn1.Marshal(asn1.RawValue{Class: asn1.ClassContextSpecific, Tag: 0, IsCompound: true, Bytes: attrs})
	body := append(append(append(version, subject...), spki...), attrField...)
	tbs, _ := asn1.Marshal(asn1.RawValue{Class: asn1.ClassUniversal, Tag: asn1.TagSequence, IsCompound: true, Bytes: body})
	sig, err := key.Sign(rand.Reader, tbs, &mldsa.Options{})
	if err != nil {
		t.Fatal(err)
	}
	algID, _ := asn1.Marshal(struct{ Algorithm asn1.ObjectIdentifier }{oidMLDSA65})
	bits, _ := asn1.Marshal(asn1.BitString{Bytes: sig, BitLength: len(sig) * 8})
	der, _ := asn1.Marshal(asn1.RawValue{Class: asn1.ClassUniversal, Tag: asn1.TagSequence, IsCompound: true, Bytes: append(append(tbs, algID...), bits...)})
	return der
}

// checkServerCSR applies the checks NeptoneD's enroll.ParseCSRDER applies.
func checkServerCSR(t *testing.T, der []byte, wantChallenge string) {
	t.Helper()
	req, err := x509.ParseCertificateRequest(der)
	if err != nil {
		t.Fatalf("ParseCertificateRequest: %v", err)
	}
	if req.Version != 0 || req.SignatureAlgorithm != x509.MLDSA65 {
		t.Fatalf("version %d alg %v", req.Version, req.SignatureAlgorithm)
	}
	if pub, ok := req.PublicKey.(*mldsa.PublicKey); !ok || pub.Parameters() != mldsa.MLDSA65() {
		t.Fatal("not an ML-DSA-65 key")
	}
	if err := req.CheckSignature(); err != nil {
		t.Fatalf("CheckSignature: %v", err)
	}
	if len(req.Subject.Names) != 0 || len(req.Extensions) != 0 || len(req.DNSNames)+len(req.URIs)+len(req.EmailAddresses)+len(req.IPAddresses) != 0 {
		t.Fatal("subject, extensions or SANs present")
	}
	// Walk certificationRequestInfo ourselves (Go drops unknown attributes).
	var info struct {
		Version int
		Subject asn1.RawValue
		SPKI    asn1.RawValue
		Attrs   asn1.RawValue `asn1:"tag:0"`
	}
	if rest, err := asn1.Unmarshal(req.RawTBSCertificateRequest, &info); err != nil || len(rest) != 0 {
		t.Fatalf("info: %v", err)
	}
	if !bytes.Equal(info.Subject.FullBytes, []byte{0x30, 0x00}) {
		t.Fatalf("subject not empty: %x", info.Subject.FullBytes)
	}
	var spkiAlg struct {
		Alg struct {
			Algorithm asn1.ObjectIdentifier
			Params    asn1.RawValue `asn1:"optional"`
		}
		Key asn1.BitString
	}
	if _, err := asn1.Unmarshal(info.SPKI.FullBytes, &spkiAlg); err != nil || !spkiAlg.Alg.Algorithm.Equal(oidMLDSA65) || len(spkiAlg.Alg.Params.FullBytes) != 0 {
		t.Fatal("SPKI algorithm must be id-ml-dsa-65 without parameters")
	}
	attrs := info.Attrs.Bytes
	if wantChallenge == "" {
		if len(attrs) != 0 {
			t.Fatalf("renewal CSR carries attributes: %x", attrs)
		}
		return
	}
	var attr struct {
		Type   asn1.ObjectIdentifier
		Values []asn1.RawValue `asn1:"set"`
	}
	rest, err := asn1.Unmarshal(attrs, &attr)
	if err != nil || len(rest) != 0 || !attr.Type.Equal(oidChallengePassword) || len(attr.Values) != 1 {
		t.Fatalf("want exactly one challengePassword attribute: %v", err)
	}
	if attr.Values[0].Tag != asn1.TagUTF8String || string(attr.Values[0].Bytes) != wantChallenge {
		t.Fatalf("challenge tag %d value %q", attr.Values[0].Tag, attr.Values[0].Bytes)
	}
}

func TestGoldenCSR(t *testing.T) {
	key, err := mldsa.NewPrivateKey(mldsa.MLDSA65(), goldenSeed)
	if err != nil {
		t.Fatal(err)
	}
	for name, challenge := range map[string]string{"csr-enroll.pem": goldenCode, "csr-renew.pem": ""} {
		path := "testdata/" + name
		if *update {
			der := buildGoldenCSR(t, key, challenge)
			if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE REQUEST", Bytes: der}), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		blk, _ := pem.Decode(b)
		if blk == nil || blk.Type != "CERTIFICATE REQUEST" {
			t.Fatalf("%s: not a CSR PEM", name)
		}
		checkServerCSR(t, blk.Bytes, challenge)
		req, _ := x509.ParseCertificateRequest(blk.Bytes)
		if !req.PublicKey.(*mldsa.PublicKey).Equal(key.PublicKey()) {
			t.Fatalf("%s: not the golden key", name)
		}
	}
}

// Swift writes CSRs it built to testdata/swift-*.pem when run with
// NEPTONE_WRITE_SWIFT_CSR=1 (see CSRTests.swift); check them if present.
func TestSwiftBuiltCSRs(t *testing.T) {
	for name, challenge := range map[string]string{"swift-enroll.pem": goldenCode, "swift-renew.pem": ""} {
		b, err := os.ReadFile("testdata/" + name)
		if os.IsNotExist(err) {
			t.Skipf("%s not generated", name)
		}
		blk, _ := pem.Decode(b)
		if blk == nil {
			t.Fatalf("%s: bad PEM", name)
		}
		checkServerCSR(t, blk.Bytes, challenge)
	}
}
