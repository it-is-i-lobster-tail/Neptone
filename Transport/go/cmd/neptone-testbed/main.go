// Command neptone-testbed supports Transport/run-integration.sh: it runs enrollment
// listeners that break the trust rules in one way each, and a plain-HTTP control endpoint
// the simulator tests use to drive operator actions on the real NeptoneD server.
//
// It is test tooling only. It is never linked into the app.
package main

import (
	"bytes"
	"crypto/mldsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"neptone/internal/transport"
)

type weak struct {
	Name string `json:"name"`
	Addr string `json:"addr"`
	QR   string `json:"qr"`
}

var (
	mu   sync.Mutex
	hits = map[string]int{}
)

func main() {
	weakBase := flag.Int("weak-base", 0, "first port for the weak enrollment listeners (0: any free loopback ports)")
	control := flag.String("control", "127.0.0.1:28449", "control listener (plain HTTP, loopback only)")
	serverCA := flag.String("server-ca", "", "the real server root PEM (pinned by the wrong-root case)")
	api := flag.String("api", "127.0.0.1:28440", "real API address")
	player := flag.String("player", "", "neptone-player binary")
	operator := flag.String("operator-tls", "", "operator credential directory")
	account := flag.String("account", "listener", "account the enrollments are for")
	flag.Parse()
	if *serverCA == "" || *player == "" || *operator == "" {
		log.Fatal("-server-ca, -player and -operator-tls are required")
	}
	realRoot := mustRoot(*serverCA)

	cases := []struct {
		name  string
		build func() (*tls.Config, *x509.Certificate)
	}{
		// Chains to a root other than the one the QR pins.
		{"wrong-root", func() (*tls.Config, *x509.Certificate) {
			cfg, _ := mldsaServer("localhost", 0)
			return cfg, realRoot
		}},
		// Pinned root, but the leaf names another server.
		{"name-mismatch", func() (*tls.Config, *x509.Certificate) { return mldsaServer("evil.example", 0) }},
		// Classical ECDSA P-384 chain (the pin matches its root).
		{"classical-chain", classicalServer},
		// Correct chain, classical key exchange only.
		{"classical-kex", func() (*tls.Config, *x509.Certificate) {
			cfg, root := mldsaServer("localhost", 0)
			cfg.CurvePreferences = []tls.CurveID{tls.X25519}
			return cfg, root
		}},
		// Correct leaf, but the root is not sent, so the pin cannot be checked.
		{"root-not-sent", func() (*tls.Config, *x509.Certificate) { return mldsaServer("localhost", -1) }},
		// Five certificates (more than the allowed four).
		{"too-many-certs", func() (*tls.Config, *x509.Certificate) { return mldsaServer("localhost", 3) }},
	}
	var out []weak
	for i, c := range cases {
		cfg, pinned := c.build()
		addr := "127.0.0.1:0"
		if *weakBase > 0 {
			addr = fmt.Sprintf("127.0.0.1:%d", *weakBase+i)
		}
		name := c.name
		ln, err := tls.Listen("tcp", addr, cfg)
		if err != nil {
			log.Fatalf("%s: %v", name, err)
		}
		addr = ln.Addr().String()
		go http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			mu.Lock()
			hits[name]++
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(403)
			w.Write([]byte(`{"code":"enrollment_refused","request_id":"weak"}`))
		}))
		out = append(out, weak{name, addr, qr(addr, *api, pinned)})
	}

	ctl := func(method, path string, body []byte) ([]byte, error) {
		cmd := exec.Command(*player, "-tls", *operator, "-name", "localhost", "-endpoint", *api, strings.ToLower(method), path)
		cmd.Stdin = bytes.NewReader(body)
		var stderr bytes.Buffer
		cmd.Stderr = &stderr
		b, err := cmd.Output()
		if err != nil {
			return b, fmt.Errorf("%s %s: %v: %s %s", method, path, err, b, stderr.String())
		}
		return b, nil
	}
	reply := func(w http.ResponseWriter, b []byte, err error) {
		if err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write(b)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /weak", func(w http.ResponseWriter, r *http.Request) {
		b, _ := json.Marshal(out)
		reply(w, b, nil)
	})
	mux.HandleFunc("GET /hits", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		b, _ := json.Marshal(hits)
		mu.Unlock()
		reply(w, b, nil)
	})
	mux.HandleFunc("POST /enrollments", func(w http.ResponseWriter, r *http.Request) {
		label := r.URL.Query().Get("label")
		if label == "" {
			label = fmt.Sprintf("sim-%d", time.Now().UnixNano())
		}
		body, _ := json.Marshal(map[string]string{"account_id": *account, "device_label": label})
		b, err := ctl("POST", "/v1/admin/enrollments", body)
		reply(w, b, err)
	})
	mux.HandleFunc("GET /devices", func(w http.ResponseWriter, r *http.Request) {
		b, err := ctl("GET", "/v1/admin/devices?account_id="+*account, nil)
		reply(w, b, err)
	})
	mux.HandleFunc("DELETE /devices/{id}", func(w http.ResponseWriter, r *http.Request) {
		b, err := ctl("DELETE", "/v1/admin/devices/"+r.PathValue("id"), nil)
		reply(w, b, err)
	})
	ln, err := net.Listen("tcp", *control)
	if err != nil {
		log.Fatal(err)
	}
	fmt.Fprintf(os.Stderr, "testbed: control on %s, %d weak listeners\n", *control, len(out))
	log.Fatal(http.Serve(ln, mux))
}

func qr(enroll, api string, root *x509.Certificate) string {
	sum := sha256.Sum256(root.Raw)
	b := make([]byte, 34)
	rand.Read(b)
	const alphabet = "abcdefghijklmnopqrstuvwxyz234567"
	for i := range b {
		b[i] = alphabet[int(b[i])%32]
	}
	return fmt.Sprintf("neptone://enroll?v=1&n=localhost&e=%s&a=%s&ca=%s&c=%s&x=%d",
		enroll, api, base64.RawURLEncoding.EncodeToString(sum[:]), b, time.Now().Add(time.Hour).Unix())
}

// mldsaServer makes an enrollment listener with its own ML-DSA root and a leaf for name.
// extra < 0 leaves the root out of the chain; extra > 0 adds that many copies of an
// intermediate-looking certificate before the root.
func mldsaServer(name string, extra int) (*tls.Config, *x509.Certificate) {
	root, rootKey, err := transport.NewRoot(transport.RootCN("server"), 1, 365*24*time.Hour)
	check(err)
	leafKey, err := mldsa.GenerateKey(mldsa.MLDSA65())
	check(err)
	leaf, err := transport.SignLeaf(root, rootKey, leafKey.Public(), true, name, 30*24*time.Hour)
	check(err)
	chain := [][]byte{leaf.Raw}
	for i := 0; i < extra; i++ {
		chain = append(chain, root.Raw)
	}
	if extra >= 0 {
		chain = append(chain, root.Raw)
	}
	return transport.EnrollServerConfig(tls.Certificate{Certificate: chain, PrivateKey: leafKey, Leaf: leaf}), root
}

func classicalServer() (*tls.Config, *x509.Certificate) {
	root, rootKey, err := transport.NewP384Root("classical root", 365*24*time.Hour)
	check(err)
	leaf, leafKey, err := transport.NewP384Server(root, rootKey, "localhost", 30*24*time.Hour)
	check(err)
	return &tls.Config{
		MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{tls.X25519MLKEM768, tls.X25519},
		Certificates: []tls.Certificate{{Certificate: [][]byte{leaf.Raw, root.Raw}, PrivateKey: leafKey, Leaf: leaf}},
	}, root
}

func mustRoot(path string) *x509.Certificate {
	b, err := os.ReadFile(path)
	check(err)
	blk, _ := pem.Decode(b)
	if blk == nil {
		check(errors.New("no certificate in " + path))
	}
	c, err := x509.ParseCertificate(blk.Bytes)
	check(err)
	return c
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
