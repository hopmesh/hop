// The acceptance executable runs each endpoint in a separate process.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math/big"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	hop "github.com/hopmesh/hop-sdk-go"
)

type ready struct {
	Address string
	Code    string
	Routing []byte
	URL     string
}

// base58 writes a 32-byte address the way the SDK prints it.
func base58(addr []byte) string {
	const alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
	n, radix, digit := new(big.Int).SetBytes(addr), big.NewInt(58), new(big.Int)
	var out []byte
	for n.Sign() > 0 {
		n.DivMod(n, radix, digit)
		out = append([]byte{alphabet[digit.Int64()]}, out...)
	}
	for _, b := range addr {
		if b != 0 {
			break
		}
		out = append([]byte{alphabet[0]}, out...)
	}
	return string(out)
}

func main() {
	role := flag.String("role", "run", "run, server, or client")
	work := flag.String("work", "", "temporary working directory")
	relay := flag.String("relay", "", "relay WebSocket URL")
	relayBin := flag.String("relay-bin", "", "hop-relayd executable")
	mode := flag.String("mode", "relay", "relay or name")
	flag.Parse()
	var err error
	switch *role {
	case "run":
		err = run(*work, *relayBin)
	case "server":
		err = serve(*work, *relay, *mode)
	case "client":
		err = client(*work, *relay, *mode)
	default:
		err = fmt.Errorf("unknown role %q", *role)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func endpoint(work string, persistent bool) (*hop.Endpoint, error) {
	if !persistent {
		return hop.New()
	}
	keyPath := filepath.Join(work, "identity")
	key, err := os.ReadFile(keyPath)
	if errors.Is(err, os.ErrNotExist) {
		key = make([]byte, 32)
		if _, err = rand.Read(key); err != nil {
			return nil, err
		}
		if err = os.WriteFile(keyPath, key, 0o600); err != nil {
			return nil, err
		}
	} else if err != nil {
		return nil, err
	}
	return hop.New(hop.WithKey(key), hop.WithDBPath(filepath.Join(work, "endpoint.db")))
}

func serve(work, relay, mode string) error {
	e, err := endpoint(work, mode == "relay")
	if err != nil {
		return err
	}
	defer e.Close()
	e.On("acceptance", func(req *hop.Request, reply hop.Reply) { reply(200, req.Args) })
	code, err := e.ContactCode()
	if err != nil {
		return err
	}
	state := ready{Address: e.Address(), Code: code, Routing: e.LegacyAddress()}
	if mode == "relay" {
		if err := hop.DialRelay(e, relay); err != nil {
			return err
		}
	} else {
		cert, err := selfSigned()
		if err != nil {
			return err
		}
		listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12})
		if err != nil {
			return err
		}
		state.URL = "https://" + listener.Addr().String()
		server := hop.NewHTTPServer("", nil)
		if err := e.Attach(server, "wss://"+listener.Addr().String()+"/_hop"); err != nil {
			return err
		}
		go func() {
			if err := server.Serve(listener); err != nil {
				fmt.Fprintln(os.Stderr, "HTTPS server:", err)
				os.Exit(1)
			}
		}()
	}
	data, err := json.Marshal(state)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(work, "ready"), data, 0o600); err != nil {
		return err
	}
	select {}
}

func client(work, relay, mode string) error {
	data, err := os.ReadFile(filepath.Join(work, "ready"))
	if err != nil {
		return err
	}
	var state ready
	if err := json.Unmarshal(data, &state); err != nil {
		return err
	}
	e, err := endpoint(work, false)
	if err != nil {
		return err
	}
	defer e.Close()
	address := state.Address
	if mode == "relay" {
		// Over a relay the client knows the server only by the code it shared.
		if _, err = e.LearnContactCode(state.Code); err != nil {
			return err
		}
		err = hop.DialRelay(e, relay)
	} else {
		address, err = e.DialByName(state.URL, true)
		// The certificate here is self-signed, so discovery yields the routing key: the
		// post-quantum address is trusted only from verified TLS.
		if err == nil && address != base58(state.Routing) {
			return fmt.Errorf("discovery returned a different address")
		}
	}
	if err != nil {
		return err
	}
	status, body, err := e.RequestTimeout(address, "acceptance", "echo", []byte("acceptance"), 30*time.Second)
	if err != nil {
		return err
	}
	if status != 200 || string(body) != "acceptance" {
		return fmt.Errorf("unexpected response: status %d, body %q", status, body)
	}
	return nil
}

func selfSigned() (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(time.Hour), IPAddresses: []net.IP{net.ParseIP("127.0.0.1")}, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, err
}

func command(args ...string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], args...)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	return cmd
}

func run(work, relayBin string) error {
	if work == "" || relayBin == "" {
		return errors.New("work and relay-bin are required")
	}
	// New checks the native ABI before any acceptance result is reported.
	probe, err := hop.New()
	if err != nil {
		return err
	}
	probe.Close()
	fmt.Println("PASS install")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	address := ln.Addr().String()
	ln.Close()
	relay := exec.Command(relayBin, "--ws", address, "--db", filepath.Join(work, "relay.db"))
	relay.Stdout, relay.Stderr = os.Stderr, os.Stderr
	if err := relay.Start(); err != nil {
		return err
	}
	defer func() { _ = relay.Process.Kill(); _ = relay.Wait() }()
	deadline := time.Now().Add(30 * time.Second)
	for {
		conn, err := net.DialTimeout("tcp", address, time.Second)
		if err == nil {
			conn.Close()
			break
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("relay did not start: %w", err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	relayURL := "ws://" + address + "/"
	var previous string
	for _, mode := range []string{"relay", "relay", "name"} {
		_ = os.Remove(filepath.Join(work, "ready"))
		server := command("-role", "server", "-work", work, "-relay", relayURL, "-mode", mode)
		if err := server.Start(); err != nil {
			return err
		}
		err := runClient(work, relayURL, mode, &previous)
		_ = server.Process.Kill()
		_ = server.Wait()
		if err != nil {
			return err
		}
	}
	return nil
}

func runClient(work, relay, mode string, previous *string) error {
	deadline := time.Now().Add(30 * time.Second)
	var state ready
	for {
		data, err := os.ReadFile(filepath.Join(work, "ready"))
		if err == nil {
			if err := json.Unmarshal(data, &state); err == nil {
				break
			}
		}
		if time.Now().After(deadline) {
			return errors.New("server did not become ready")
		}
		time.Sleep(100 * time.Millisecond)
	}
	if mode == "relay" && *previous != "" && state.Address != *previous {
		return errors.New("server address changed after restart")
	}
	if err := command("-role", "client", "-work", work, "-relay", relay, "-mode", mode).Run(); err != nil {
		return err
	}
	if mode == "name" {
		fmt.Println("PASS by-name")
	} else if *previous == "" {
		*previous = state.Address
		fmt.Println("PASS relay")
	} else {
		fmt.Println("PASS restart")
	}
	return nil
}
