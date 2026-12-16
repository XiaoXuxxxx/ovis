// libwg is the tunnel package as C functions, built into OvisWireGuard.xcframework (build.sh) for Swift to call.
package main

// #include <stdlib.h>
import "C"

import (
	"encoding/json"
	"sync"

	"ovis.sh/wireguard/tunnel"
)

var (
	mu      sync.Mutex
	tunnels = map[int32]*tunnel.Tunnel{}
	next    int32 = 1
	failure string
)

func fail(err error) C.int {
	mu.Lock()
	failure = err.Error()
	mu.Unlock()
	return -1
}

func find(handle C.int) *tunnel.Tunnel {
	mu.Lock()
	defer mu.Unlock()
	return tunnels[int32(handle)]
}

// ovis_wg_start brings up a peer from a wg-quick config: a handle above 0, or -1 (ovis_wg_error says why).
//
//export ovis_wg_start
func ovis_wg_start(config *C.char) C.int {
	t, err := tunnel.Start(C.GoString(config))
	if err != nil {
		return fail(err)
	}
	mu.Lock()
	defer mu.Unlock()
	handle := next
	next++
	tunnels[handle] = t
	return C.int(handle)
}

// ovis_wg_forward answers a 127.0.0.1 port that carries connections to host:port through the tunnel, or -1.
//
//export ovis_wg_forward
func ovis_wg_forward(handle C.int, host *C.char, port C.int) C.int {
	t := find(handle)
	if t == nil {
		return -1
	}
	local, err := t.Forward(C.GoString(host), int(port))
	if err != nil {
		return fail(err)
	}
	return C.int(local)
}

// ovis_wg_covers: 1 when the address is in the tunnel's AllowedIPs.
//
//export ovis_wg_covers
func ovis_wg_covers(handle C.int, host *C.char) C.int {
	if t := find(handle); t != nil && t.Covers(C.GoString(host)) {
		return 1
	}
	return 0
}

//export ovis_wg_stop
func ovis_wg_stop(handle C.int) {
	mu.Lock()
	t := tunnels[int32(handle)]
	delete(tunnels, int32(handle))
	mu.Unlock()
	if t != nil {
		t.Close()
	}
}

// ovis_wg_rebind moves the peer to the phone's new network: 1, or 0 with ovis_wg_error.
//
//export ovis_wg_rebind
func ovis_wg_rebind(handle C.int) C.int {
	t := find(handle)
	if t == nil {
		return 0
	}
	if err := t.Rebind(); err != nil {
		fail(err)
		return 0
	}
	return 1
}

// ovis_wg_status is the peer's Status as JSON, or NULL; the caller frees it.
//
//export ovis_wg_status
func ovis_wg_status(handle C.int) *C.char {
	t := find(handle)
	if t == nil {
		return nil
	}
	status, err := t.Status()
	if err != nil {
		fail(err)
		return nil
	}
	text, _ := json.Marshal(status)
	return C.CString(string(text))
}

// ovis_wg_error is the last failure's words; the caller frees them.
//
//export ovis_wg_error
func ovis_wg_error() *C.char {
	mu.Lock()
	defer mu.Unlock()
	return C.CString(failure)
}

func main() {}
