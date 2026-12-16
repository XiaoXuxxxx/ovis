// homepeer is a stand-in for the WireGuard server at home, for trying the app's peer in the simulator: it makes a key
// pair for itself and one for the phone, writes the phone's wg-quick config, and relays 10.9.0.1:<port> to a real
// host:port, which the simulator can then reach only through WireGuard.
//
//	go run ./cmd/homepeer -phone phone.conf -relay 22=192.168.1.60:22
package main

import (
	"crypto/rand"
	"encoding/base64"
	"flag"
	"fmt"
	"log"
	"net/netip"
	"os"
	"os/signal"
	"strconv"
	"strings"

	"golang.org/x/crypto/curve25519"
	"ovis.sh/wireguard/tunnel"
)

func keyPair() (string, string) {
	raw := make([]byte, 32)
	rand.Read(raw)
	raw[0] &= 248
	raw[31] = (raw[31] & 127) | 64
	pub, _ := curve25519.X25519(raw, curve25519.Basepoint)
	return base64.StdEncoding.EncodeToString(raw), base64.StdEncoding.EncodeToString(pub)
}

func main() {
	phonePath := flag.String("phone", "phone.conf", "where to write the phone's config")
	listen := flag.Int("port", 51820, "UDP port")
	endpoint := flag.String("endpoint", "127.0.0.1", "the address the phone reaches this peer at")
	var relays []string
	flag.Func("relay", "port=host:port to serve at 10.9.0.1 (repeatable)", func(v string) error { relays = append(relays, v); return nil })
	flag.Parse()

	homePrivate, homePublic := keyPair()
	phonePrivate, phonePublic := keyPair()
	home, err := tunnel.Start(fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.9.0.1/24\nListenPort = %d\n\n[Peer]\nPublicKey = %s\nAllowedIPs = 10.9.0.2/32\n",
		homePrivate, *listen, phonePublic))
	if err != nil {
		log.Fatal(err)
	}
	defer home.Close()
	for _, relay := range relays {
		port, target, ok := strings.Cut(relay, "=")
		number, err := strconv.Atoi(port)
		if !ok || err != nil {
			log.Fatalf("relay %q: want port=host:port", relay)
		}
		if err := home.Relay(netip.AddrPortFrom(netip.MustParseAddr("10.9.0.1"), uint16(number)), target); err != nil {
			log.Fatal(err)
		}
		log.Printf("10.9.0.1:%d -> %s", number, target)
	}
	phone := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.9.0.2/32\n\n[Peer]\nPublicKey = %s\nEndpoint = %s:%d\nAllowedIPs = 10.9.0.0/24\n",
		phonePrivate, homePublic, *endpoint, *listen)
	if err := os.WriteFile(*phonePath, []byte(phone), 0o600); err != nil {
		log.Fatal(err)
	}
	log.Printf("listening on UDP %d; the phone's config is in %s", *listen, *phonePath)
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt)
	<-stop
}
