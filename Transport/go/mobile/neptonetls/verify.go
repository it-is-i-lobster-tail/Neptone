package main

import (
	"bytes"
	"crypto/mldsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"strings"
	"time"

	"neptone/internal/transport"
)

// Certificate checks shared by enrollment (trust order step 5), renewal and
// engine start. They use the verbatim NeptoneD helpers (IsMLDSA65, IsDevice)
// so the app and the server agree on what an ML-DSA-65 device chain is.

var errVerify = errors.New("verify")

type verifyError struct{ msg string }

func (e *verifyError) Error() string { return e.msg }
func (e *verifyError) Unwrap() error { return errVerify }

func bad(format string, a ...any) error { return &verifyError{fmt.Sprintf(format, a...)} }

// parsePEMCerts decodes a sequence of CERTIFICATE blocks and nothing else.
func parsePEMCerts(text string) ([]*x509.Certificate, error) {
	var out []*x509.Certificate
	rest := []byte(text)
	for len(bytes.TrimSpace(rest)) > 0 {
		var b *pem.Block
		b, rest = pem.Decode(rest)
		if b == nil || b.Type != "CERTIFICATE" || len(b.Headers) != 0 {
			return nil, bad("malformed certificate PEM")
		}
		c, err := x509.ParseCertificate(b.Bytes)
		if err != nil {
			return nil, bad("unparseable certificate: %v", err)
		}
		out = append(out, c)
	}
	return out, nil
}

// parsePinnedRoot accepts exactly one self-signed ML-DSA-65 CA with keyCertSign
// whose self-signature verifies. If wantSHA256 is non-nil the DER must hash to it.
func parsePinnedRoot(text string, wantSHA256 *[32]byte) (*x509.Certificate, error) {
	certs, err := parsePEMCerts(text)
	if err != nil {
		return nil, err
	}
	if len(certs) != 1 {
		return nil, bad("server root must be exactly one certificate, got %d", len(certs))
	}
	r := certs[0]
	if wantSHA256 != nil && sha256.Sum256(r.Raw) != *wantSHA256 {
		return nil, bad("server root does not match the pinned SHA-256")
	}
	if !transport.IsMLDSA65(r) || !r.IsCA || r.KeyUsage&x509.KeyUsageCertSign == 0 ||
		!bytes.Equal(r.RawIssuer, r.RawSubject) || r.CheckSignatureFrom(r) != nil {
		return nil, bad("server root is not a self-signed ML-DSA-65 CA")
	}
	return r, nil
}

// issued is a verified device credential: leaf + issuing intermediate.
type issued struct {
	chain    []*x509.Certificate
	notAfter time.Time
}

// verifyIssuedChain checks a device chain the server returned (redeem or renewal):
// exactly two ML-DSA-65 certificates, a leaf and its issuing intermediate; the
// leaf holds pub, has exactly one URI SAN equal to deviceURI (a device identity)
// and no other SANs, only the clientAuth EKU, digitalSignature, is not a CA, is
// signed by the intermediate and expires exactly at notAfter (if notAfter != 0).
// The intermediate must be an ML-DSA-65 CA. Validity is checked against now.
func verifyIssuedChain(chainPEM string, pub *mldsa.PublicKey, deviceURI string, notAfter int64, now time.Time) (*issued, error) {
	chain, err := parsePEMCerts(chainPEM)
	if err != nil {
		return nil, err
	}
	if len(chain) != 2 {
		return nil, bad("certificate chain must be leaf and issuing intermediate, got %d certificates", len(chain))
	}
	leaf, inter := chain[0], chain[1]
	for _, c := range chain {
		if !transport.IsMLDSA65(c) {
			return nil, bad("certificate chain is not ML-DSA-65")
		}
		if now.Before(c.NotBefore) || !now.Before(c.NotAfter) {
			return nil, bad("certificate chain is outside its validity period")
		}
	}
	if !inter.IsCA || inter.KeyUsage&x509.KeyUsageCertSign == 0 {
		return nil, bad("issuing certificate is not a CA")
	}
	lp, ok := leaf.PublicKey.(*mldsa.PublicKey)
	if !ok || !lp.Equal(pub) {
		return nil, bad("certificate does not hold this device's key")
	}
	if !transport.IsDevice(deviceURI) || len(leaf.URIs) != 1 || leaf.URIs[0].String() != deviceURI ||
		len(leaf.DNSNames)+len(leaf.IPAddresses)+len(leaf.EmailAddresses) != 0 {
		return nil, bad("certificate identity does not match device_uri")
	}
	if leaf.IsCA || len(leaf.ExtKeyUsage) != 1 || leaf.ExtKeyUsage[0] != x509.ExtKeyUsageClientAuth ||
		len(leaf.UnknownExtKeyUsage) != 0 || leaf.KeyUsage&x509.KeyUsageDigitalSignature == 0 {
		return nil, bad("certificate is not a clientAuth device leaf")
	}
	if !bytes.Equal(leaf.RawIssuer, inter.RawSubject) || leaf.CheckSignatureFrom(inter) != nil {
		return nil, bad("certificate is not signed by the issuing intermediate")
	}
	if notAfter != 0 && leaf.NotAfter.Unix() != notAfter {
		return nil, bad("certificate notAfter %d differs from not_after %d", leaf.NotAfter.Unix(), notAfter)
	}
	return &issued{chain: chain, notAfter: leaf.NotAfter}, nil
}

func pemOf(certs []*x509.Certificate) string {
	var b strings.Builder
	for _, c := range certs {
		b.Write(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.Raw}))
	}
	return b.String()
}

func newPublicKey(raw []byte) (*mldsa.PublicKey, error) {
	pub, err := mldsa.NewPublicKey(mldsa.MLDSA65(), raw)
	if err != nil {
		return nil, bad("device public key is not ML-DSA-65: %v", err)
	}
	return pub, nil
}

func verifyIssued(rq verifyIssuedRequest, now time.Time) *failure {
	pinned, err := parsePinnedRoot(rq.PinnedRootPEM, nil)
	if err != nil {
		return fail("invalid_input", "pinned root: "+err.Error())
	}
	got, err := parsePinnedRoot(rq.ServerCAPEM, nil)
	if err != nil || !bytes.Equal(got.Raw, pinned.Raw) {
		return fail("verify", "server_ca_pem is not the pinned server root")
	}
	pubRaw, err := base64.StdEncoding.DecodeString(rq.PublicKey)
	if err != nil {
		return fail("invalid_input", "public_key is not base64")
	}
	pub, err := newPublicKey(pubRaw)
	if err != nil {
		return fail("invalid_input", err.Error())
	}
	if _, err := verifyIssuedChain(rq.ChainPEM, pub, rq.DeviceURI, rq.NotAfter, now); err != nil {
		return fail("verify", err.Error())
	}
	return nil
}
