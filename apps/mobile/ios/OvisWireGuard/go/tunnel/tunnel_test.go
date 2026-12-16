package tunnel

import (
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.org/x/crypto/curve25519"
)

func keyPair(t *testing.T) (private, public string) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		t.Fatal(err)
	}
	raw[0] &= 248
	raw[31] = (raw[31] & 127) | 64
	pub, err := curve25519.X25519(raw, curve25519.Basepoint)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(raw), base64.StdEncoding.EncodeToString(pub)
}

// Two peers on this machine's loopback: the "home" one serves TCP on its tunnel address, the phone's reaches it
// through Forward, as SSH to a PC behind the home peer would.
func TestForwardReachesTheFarPeer(t *testing.T) {
	homePrivate, homePublic := keyPair(t)
	phonePrivate, phonePublic := keyPair(t)
	home, err := Start(fmt.Sprintf(`
[Interface]
PrivateKey = %s
Address = 10.9.0.1/24
ListenPort = 51999

[Peer]
PublicKey = %s
AllowedIPs = 10.9.0.2/32
`, homePrivate, phonePublic))
	if err != nil {
		t.Fatal(err)
	}
	defer home.Close()
	server, err := home.net.ListenTCPAddrPort(netip.MustParseAddrPort("10.9.0.1:2222"))
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			c, err := server.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); io.Copy(c, c) }()
		}
	}()

	phone, err := Start(fmt.Sprintf(`
[Interface]
PrivateKey = %s
Address = 10.9.0.2/32 # the phone

[Peer]
PublicKey = %s
Endpoint = localhost:51999
AllowedIPs = 10.9.0.0/24, 192.168.1.0/24
`, phonePrivate, homePublic))
	if err != nil {
		t.Fatal(err)
	}
	defer phone.Close()
	if !phone.Covers("10.9.0.1") || !phone.Covers("192.168.1.60") || phone.Covers("8.8.8.8") || phone.Covers("xxlegion") {
		t.Fatal("Covers is wrong")
	}

	port, err := phone.Forward("10.9.0.1", 2222)
	if err != nil {
		t.Fatal(err)
	}
	c, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Write([]byte("hello through wireguard")); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, 23)
	if _, err := io.ReadFull(c, got); err != nil {
		t.Fatal(err)
	}
	if string(got) != "hello through wireguard" {
		t.Fatalf("got %q", got)
	}
	status, err := phone.Status()
	if err != nil || status.Handshake == 0 || status.Sent == 0 || status.Received == 0 || status.Endpoint == "" {
		t.Fatalf("status after a round trip: %+v %v", status, err)
	}

	// a new network: the socket is opened afresh and the connection carried through it goes on
	if err := phone.Rebind(); err != nil {
		t.Fatal(err)
	}
	c.Write([]byte("roamed"))
	got = make([]byte, 6)
	if _, err := io.ReadFull(c, got); err != nil || string(got) != "roamed" {
		t.Fatalf("after a rebind: %q %v", got, err)
	}

	// what the app does after a long sleep: the old peer goes, and a connection made through it ends (an error, not
	// a hang), so its owner dials again; a new one from the same config handshakes again and carries a new forward
	phone.Close()
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := c.Read(make([]byte, 1)); err == nil {
		t.Fatal("a connection through a closed peer still reads")
	} else if e, ok := err.(net.Error); ok && e.Timeout() {
		t.Fatal("a connection through a closed peer hangs instead of ending")
	}
	again, err := Start(fmt.Sprintf(`
[Interface]
PrivateKey = %s
Address = 10.9.0.2/32

[Peer]
PublicKey = %s
Endpoint = localhost:51999
AllowedIPs = 10.9.0.0/24
`, phonePrivate, homePublic))
	if err != nil {
		t.Fatal(err)
	}
	defer again.Close()
	port, err = again.Forward("10.9.0.1", 2222)
	if err != nil {
		t.Fatal(err)
	}
	c2, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		t.Fatal(err)
	}
	defer c2.Close()
	c2.Write([]byte("again"))
	got = make([]byte, 5)
	if _, err := io.ReadFull(c2, got); err != nil || string(got) != "again" {
		t.Fatalf("after a restart: %q %v", got, err)
	}
}

func TestParseRefusesAnIncompleteConfig(t *testing.T) {
	if _, err := Parse("[Interface]\nAddress = 10.0.0.2/32\n"); err == nil {
		t.Fatal("no key and no peer, but parsed")
	}
}
