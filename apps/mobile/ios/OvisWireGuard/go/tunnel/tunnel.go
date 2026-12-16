// Package tunnel is a WireGuard peer that lives inside the app: wireguard-go over gVisor's netstack, so no system
// VPN (and no Network Extension entitlement) is needed. Only what the app sends through Forward goes through it.
package tunnel

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

type Tunnel struct {
	dev     *device.Device
	net     *netstack.Net
	allowed []netip.Prefix

	mu        sync.Mutex
	listeners []net.Listener
}

// Config is a wg-quick file's [Interface] and its [Peer]s, as far as a userspace peer uses them.
type Config struct {
	PrivateKey string
	Addresses  []netip.Addr
	DNS        []netip.Addr
	MTU        int
	ListenPort int
	Peers      []Peer
}

type Peer struct {
	PublicKey    string
	PresharedKey string
	Endpoint     string
	AllowedIPs   []netip.Prefix
	Keepalive    int
}

// Parse reads a wg-quick config (the file the WireGuard app exports, or its QR code's text).
func Parse(text string) (*Config, error) {
	config := &Config{MTU: 1420}
	var peer *Peer
	section := ""
	scan := bufio.NewScanner(strings.NewReader(text))
	for line := 1; scan.Scan(); line++ {
		row := strings.TrimSpace(scan.Text())
		if i := strings.IndexAny(row, "#;"); i >= 0 {
			row = strings.TrimSpace(row[:i])
		}
		if row == "" {
			continue
		}
		if strings.HasPrefix(row, "[") {
			section = strings.ToLower(strings.Trim(row, "[]"))
			if section == "peer" {
				config.Peers = append(config.Peers, Peer{})
				peer = &config.Peers[len(config.Peers)-1]
			}
			continue
		}
		key, value, ok := strings.Cut(row, "=")
		if !ok {
			return nil, fmt.Errorf("line %d: no '='", line)
		}
		key, value = strings.ToLower(strings.TrimSpace(key)), strings.TrimSpace(value)
		var err error
		switch {
		case section == "interface" && key == "privatekey":
			config.PrivateKey = value
		case section == "interface" && key == "address":
			for _, one := range list(value) {
				prefix, perr := netip.ParsePrefix(one)
				if perr != nil {
					addr, aerr := netip.ParseAddr(one)
					if aerr != nil {
						return nil, fmt.Errorf("line %d: address %q", line, one)
					}
					prefix = netip.PrefixFrom(addr, addr.BitLen())
				}
				config.Addresses = append(config.Addresses, prefix.Addr())
			}
		case section == "interface" && key == "dns":
			for _, one := range list(value) {
				if addr, aerr := netip.ParseAddr(one); aerr == nil {
					config.DNS = append(config.DNS, addr)
				}
			}
		case section == "interface" && key == "mtu":
			config.MTU, err = strconv.Atoi(value)
		case section == "interface" && key == "listenport":
			config.ListenPort, err = strconv.Atoi(value)
		case section == "peer" && key == "publickey":
			peer.PublicKey = value
		case section == "peer" && key == "presharedkey":
			peer.PresharedKey = value
		case section == "peer" && key == "endpoint":
			peer.Endpoint = value
		case section == "peer" && key == "allowedips":
			for _, one := range list(value) {
				prefix, perr := netip.ParsePrefix(one)
				if perr != nil {
					return nil, fmt.Errorf("line %d: allowed IP %q", line, one)
				}
				peer.AllowedIPs = append(peer.AllowedIPs, prefix.Masked())
			}
		case section == "peer" && key == "persistentkeepalive":
			peer.Keepalive, err = strconv.Atoi(value)
		}
		if err != nil {
			return nil, fmt.Errorf("line %d: %v", line, err)
		}
	}
	if config.PrivateKey == "" || len(config.Addresses) == 0 || len(config.Peers) == 0 {
		return nil, fmt.Errorf("the config needs a PrivateKey, an Address and a [Peer]")
	}
	return config, nil
}

func list(value string) []string {
	var out []string
	for _, one := range strings.Split(value, ",") {
		if one = strings.TrimSpace(one); one != "" {
			out = append(out, one)
		}
	}
	return out
}

func hexKey(b64 string) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || len(raw) != 32 {
		return "", fmt.Errorf("a key is not 32 bytes of Base64")
	}
	return hex.EncodeToString(raw), nil
}

// uapi is the config in wireguard-go's own set format; an endpoint's name is looked up here, as wg-quick does.
func (c *Config) uapi() (string, error) {
	var b strings.Builder
	key, err := hexKey(c.PrivateKey)
	if err != nil {
		return "", err
	}
	fmt.Fprintf(&b, "private_key=%s\n", key)
	if c.ListenPort > 0 {
		fmt.Fprintf(&b, "listen_port=%d\n", c.ListenPort)
	}
	for _, p := range c.Peers {
		public, err := hexKey(p.PublicKey)
		if err != nil {
			return "", err
		}
		fmt.Fprintf(&b, "public_key=%s\n", public)
		if p.PresharedKey != "" {
			shared, err := hexKey(p.PresharedKey)
			if err != nil {
				return "", err
			}
			fmt.Fprintf(&b, "preshared_key=%s\n", shared)
		}
		if p.Endpoint != "" {
			host, port, err := net.SplitHostPort(p.Endpoint)
			if err != nil {
				return "", fmt.Errorf("endpoint %q: %v", p.Endpoint, err)
			}
			ips, err := net.LookupIP(host)
			if err != nil || len(ips) == 0 {
				return "", fmt.Errorf("endpoint %q: %v", host, err)
			}
			fmt.Fprintf(&b, "endpoint=%s\n", net.JoinHostPort(ips[0].String(), port))
		}
		if p.Keepalive > 0 {
			fmt.Fprintf(&b, "persistent_keepalive_interval=%d\n", p.Keepalive)
		}
		for _, prefix := range p.AllowedIPs {
			fmt.Fprintf(&b, "allowed_ip=%s\n", prefix)
		}
	}
	return b.String(), nil
}

// Start brings the peer up. Nothing is sent until something dials through it (or a keepalive is set).
func Start(text string) (*Tunnel, error) {
	config, err := Parse(text)
	if err != nil {
		return nil, err
	}
	set, err := config.uapi()
	if err != nil {
		return nil, err
	}
	tun, tnet, err := netstack.CreateNetTUN(config.Addresses, config.DNS, config.MTU)
	if err != nil {
		return nil, err
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelError, "wireguard: "))
	if err := dev.IpcSet(set); err != nil {
		dev.Close()
		return nil, err
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return nil, err
	}
	t := &Tunnel{dev: dev, net: tnet}
	for _, p := range config.Peers {
		t.allowed = append(t.allowed, p.AllowedIPs...)
	}
	return t, nil
}

// Covers says whether an address goes through the tunnel (a name is not looked up: false).
func (t *Tunnel) Covers(host string) bool {
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return false
	}
	for _, prefix := range t.allowed {
		if prefix.Contains(addr.Unmap()) {
			return true
		}
	}
	return false
}

// Forward listens on a free 127.0.0.1 port and carries each connection made to it to host:port through the tunnel:
// what lets code that only speaks to sockets (SwiftNIO) reach the far side. It answers the port.
func (t *Tunnel) Forward(host string, port int) (int, error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	t.mu.Lock()
	t.listeners = append(t.listeners, listener)
	t.mu.Unlock()
	target := net.JoinHostPort(host, strconv.Itoa(port))
	go func() {
		for {
			local, err := listener.Accept()
			if err != nil {
				return
			}
			go t.carry(local, target)
		}
	}()
	return listener.Addr().(*net.TCPAddr).Port, nil
}

func (t *Tunnel) carry(local net.Conn, target string) {
	defer local.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	remote, err := t.net.DialContext(ctx, "tcp", target)
	cancel()
	if err != nil {
		return
	}
	defer remote.Close()
	done := make(chan struct{}, 2)
	go func() { io.Copy(remote, local); done <- struct{}{} }()
	go func() { io.Copy(local, remote); done <- struct{}{} }()
	<-done
}

// Status is how the peer stands, from the device's own counters: the last handshake (Unix seconds, 0 before the first),
// bytes each way, and the endpoint it sends to.
type Status struct {
	Handshake int64  `json:"handshake"`
	Received  int64  `json:"received"`
	Sent      int64  `json:"sent"`
	Endpoint  string `json:"endpoint"`
}

func (t *Tunnel) Status() (Status, error) {
	var s Status
	text, err := t.dev.IpcGet()
	if err != nil {
		return s, err
	}
	for _, line := range strings.Split(text, "\n") {
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		n, _ := strconv.ParseInt(value, 10, 64)
		switch key {
		case "last_handshake_time_sec":
			s.Handshake = max(s.Handshake, n)
		case "rx_bytes":
			s.Received += n
		case "tx_bytes":
			s.Sent += n
		case "endpoint":
			s.Endpoint = value
		}
	}
	return s, nil
}

// Rebind opens the peer's UDP socket afresh on whatever network the phone now has (Wi-Fi to cellular): connections
// carried through it stay up, as WireGuard roams.
func (t *Tunnel) Rebind() error {
	return t.dev.BindUpdate()
}

func (t *Tunnel) Close() {
	t.mu.Lock()
	for _, listener := range t.listeners {
		listener.Close()
	}
	t.listeners = nil
	t.mu.Unlock()
	t.dev.Close()
}

// Relay serves addr on the tunnel's own side and carries each connection to target off it: what a peer at home does
// for a test (cmd/homepeer), where a real one is the home router's WireGuard and its LAN.
func (t *Tunnel) Relay(addr netip.AddrPort, target string) error {
	listener, err := t.net.ListenTCPAddrPort(addr)
	if err != nil {
		return err
	}
	t.mu.Lock()
	t.listeners = append(t.listeners, listener)
	t.mu.Unlock()
	go func() {
		for {
			in, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer in.Close()
				out, err := net.DialTimeout("tcp", target, 10*time.Second)
				if err != nil {
					return
				}
				defer out.Close()
				done := make(chan struct{}, 2)
				go func() { io.Copy(out, in); done <- struct{}{} }()
				go func() { io.Copy(in, out); done <- struct{}{} }()
				<-done
			}()
		}
	}()
	return nil
}
