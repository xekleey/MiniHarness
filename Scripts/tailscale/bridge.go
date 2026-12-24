package main

/*
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>

typedef void (*mh_ts_state_cb)(void *ctx, uint64_t handle);

static inline void mh_ts_invoke_state_cb(mh_ts_state_cb cb, void *ctx, uint64_t handle) {
	if (cb != NULL) {
		cb(ctx, handle);
	}
}
*/
import "C"

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"runtime/debug"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

func init() {
	// Keep Go heap tight inside iOS app memory budget.
	debug.SetGCPercent(25)
	debug.SetMemoryLimit(40 << 20)
}

// MARK: - Status JSON Wire Schema

type statusPeerJSON struct {
	ID               string   `json:"id"`
	HostName         string   `json:"hostName"`
	DNSName          string   `json:"dnsName"`
	TailscaleIPs     []string `json:"tailscaleIPs"`
	OS               string   `json:"os"`
	Online           bool     `json:"online"`
	Active           bool     `json:"active"`
	ExitNode         bool     `json:"exitNode"`
	ExitNodeOption   bool     `json:"exitNodeOption"`
	Tags             []string `json:"tags,omitempty"`
	PrimaryRoutes    []string `json:"primaryRoutes,omitempty"`
	HasTailscaleSSH  bool     `json:"hasTailscaleSSH"`
}

type statusSnapshotJSON struct {
	BackendState        string           `json:"backendState"`
	SelfID              string           `json:"selfID,omitempty"`
	SelfHostName        string           `json:"selfHostName,omitempty"`
	SelfDNSName         string           `json:"selfDNSName,omitempty"`
	SelfIPv4            string           `json:"selfIPv4,omitempty"`
	SelfIPv6            string           `json:"selfIPv6,omitempty"`
	MagicDNSSuffix      string           `json:"magicDNSSuffix,omitempty"`
	BrowseToURL         string           `json:"browseToURL,omitempty"`
	ActiveExitNodeID    string           `json:"activeExitNodeID,omitempty"`
	AdvertisedSubnets   []string         `json:"advertisedSubnets,omitempty"`
	Peers               []statusPeerJSON `json:"peers"`
	SocksPort           uint16           `json:"socksPort"`
	DNSPort             uint16           `json:"dnsPort"`
	LastError           string           `json:"lastError,omitempty"`
}

// MARK: - Node Handle Registry

type dnsPeerRecord struct {
	ipv4 netip.Addr
	ipv6 netip.Addr
}

type nodeInstance struct {
	id         uint64
	stateDir   string
	hostname   string
	controlURL string
	authKey    string
	stateCB    C.mh_ts_state_cb
	cbCtx      unsafe.Pointer

	mu             sync.Mutex
	started        bool
	closed         bool
	srv            *tsnet.Server
	lc             *local.Client
	cancel         context.CancelFunc
	socksLn        net.Listener
	dnsConn        *net.UDPConn
	socksPort      uint16
	dnsPort        uint16
	proxyUser      string
	proxyPass      string
	snapshot       statusSnapshotJSON
	magicDNSSuffix string
	dnsLookup      map[string]dnsPeerRecord // lowercased fqdn / shortname -> record
}

var (
	registryMu sync.Mutex
	nextHandle atomic.Uint64
	registry   = map[uint64]*nodeInstance{}
)

func lookupNode(handle uint64) *nodeInstance {
	registryMu.Lock()
	defer registryMu.Unlock()
	return registry[handle]
}

func writeErrBuf(errBuf *C.char, errCap C.size_t, msg string) {
	if errBuf == nil || errCap == 0 {
		return
	}
	maxBytes := int(errCap) - 1
	if len(msg) > maxBytes {
		msg = msg[:maxBytes]
	}
	dst := unsafe.Slice((*byte)(unsafe.Pointer(errBuf)), int(errCap))
	copy(dst, msg)
	dst[len(msg)] = 0
}

func randomHex(nBytes int) string {
	b := make([]byte, nBytes)
	if _, err := rand.Read(b); err != nil {
		return fmt.Sprintf("mh%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(b)
}

func (n *nodeInstance) notifyStateChanged() {
	n.mu.Lock()
	cb := n.stateCB
	ctx := n.cbCtx
	id := n.id
	closed := n.closed
	n.mu.Unlock()
	if !closed && cb != nil {
		C.mh_ts_invoke_state_cb(cb, ctx, C.uint64_t(id))
	}
}

// MARK: - Lifecycle Exports

//export mh_ts_create
func mh_ts_create(
	stateDir *C.char,
	hostname *C.char,
	controlURL *C.char,
	authKey *C.char,
	stateCB C.mh_ts_state_cb,
	cbCtx unsafe.Pointer,
) C.uint64_t {
	if stateDir == nil {
		return 0
	}
	dir := strings.TrimSpace(C.GoString(stateDir))
	if dir == "" {
		return 0
	}
	host := "miniharness"
	if hostname != nil {
		if h := strings.TrimSpace(C.GoString(hostname)); h != "" {
			host = h
		}
	}
	var ctrl string
	if controlURL != nil {
		ctrl = strings.TrimSpace(C.GoString(controlURL))
	}
	var key string
	if authKey != nil {
		key = strings.TrimSpace(C.GoString(authKey))
	}

	id := nextHandle.Add(1)
	inst := &nodeInstance{
		id:         id,
		stateDir:   dir,
		hostname:   host,
		controlURL: ctrl,
		authKey:    key,
		stateCB:    stateCB,
		cbCtx:      cbCtx,
		proxyUser:  "mh",
		proxyPass:  randomHex(16),
		snapshot: statusSnapshotJSON{
			BackendState: "Stopped",
			Peers:        []statusPeerJSON{},
		},
		dnsLookup: map[string]dnsPeerRecord{},
	}

	registryMu.Lock()
	registry[id] = inst
	registryMu.Unlock()
	return C.uint64_t(id)
}

//export mh_ts_start
func mh_ts_start(handle C.uint64_t, errBuf *C.char, errCap C.size_t) C.int32_t {
	n := lookupNode(uint64(handle))
	if n == nil {
		writeErrBuf(errBuf, errCap, "invalid Tailscale handle")
		return -1
	}

	n.mu.Lock()
	if n.closed {
		n.mu.Unlock()
		writeErrBuf(errBuf, errCap, "Tailscale handle already destroyed")
		return -1
	}
	if n.started {
		n.mu.Unlock()
		return 0
	}

	if err := os.MkdirAll(n.stateDir, 0o700); err != nil {
		n.mu.Unlock()
		writeErrBuf(errBuf, errCap, "failed to create state dir: "+err.Error())
		return -1
	}

	srv := &tsnet.Server{
		Dir:        n.stateDir,
		Hostname:   n.hostname,
		ControlURL: n.controlURL,
		AuthKey:    n.authKey,
		Logf:       func(string, ...any) {},
		UserLogf:   func(string, ...any) {},
	}

	if err := srv.Start(); err != nil {
		n.mu.Unlock()
		writeErrBuf(errBuf, errCap, "tsnet start failed: "+err.Error())
		return -1
	}

	lc, err := srv.LocalClient()
	if err != nil {
		_ = srv.Close()
		n.mu.Unlock()
		writeErrBuf(errBuf, errCap, "tsnet LocalClient failed: "+err.Error())
		return -1
	}

	ctx, cancel := context.WithCancel(context.Background())
	n.srv = srv
	n.lc = lc
	n.cancel = cancel
	n.started = true
	n.snapshot.BackendState = "Starting"
	n.snapshot.LastError = ""

	if err := n.rebindListenersLocked(ctx); err != nil {
		cancel()
		_ = srv.Close()
		n.srv = nil
		n.lc = nil
		n.cancel = nil
		n.started = false
		n.mu.Unlock()
		writeErrBuf(errBuf, errCap, "loopback listener bind failed: "+err.Error())
		return -1
	}
	n.mu.Unlock()

	go n.watchIPNLoop(ctx, lc)
	n.notifyStateChanged()
	return 0
}

//export mh_ts_start_login_interactive
func mh_ts_start_login_interactive(handle C.uint64_t, errBuf *C.char, errCap C.size_t) C.int32_t {
	n := lookupNode(uint64(handle))
	if n == nil {
		writeErrBuf(errBuf, errCap, "invalid Tailscale handle")
		return -1
	}
	n.mu.Lock()
	lc := n.lc
	n.mu.Unlock()
	if lc == nil {
		writeErrBuf(errBuf, errCap, "Tailscale node is not started")
		return -1
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := lc.StartLoginInteractive(ctx); err != nil {
		writeErrBuf(errBuf, errCap, err.Error())
		return -1
	}
	return 0
}

//export mh_ts_logout
func mh_ts_logout(handle C.uint64_t, errBuf *C.char, errCap C.size_t) C.int32_t {
	n := lookupNode(uint64(handle))
	if n == nil {
		writeErrBuf(errBuf, errCap, "invalid Tailscale handle")
		return -1
	}
	n.mu.Lock()
	lc := n.lc
	n.mu.Unlock()
	if lc == nil {
		return 0
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := lc.Logout(ctx); err != nil {
		writeErrBuf(errBuf, errCap, err.Error())
		return -1
	}
	n.mu.Lock()
	n.snapshot.BrowseToURL = ""
	n.mu.Unlock()
	n.refreshStatusFromLocalClient(lc)
	return 0
}

//export mh_ts_set_exit_node
func mh_ts_set_exit_node(handle C.uint64_t, nodeID *C.char, errBuf *C.char, errCap C.size_t) C.int32_t {
	n := lookupNode(uint64(handle))
	if n == nil {
		writeErrBuf(errBuf, errCap, "invalid Tailscale handle")
		return -1
	}
	n.mu.Lock()
	lc := n.lc
	n.mu.Unlock()
	if lc == nil {
		writeErrBuf(errBuf, errCap, "Tailscale node is not started")
		return -1
	}
	var target tailcfg.StableNodeID
	if nodeID != nil {
		target = tailcfg.StableNodeID(strings.TrimSpace(C.GoString(nodeID)))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_, err := lc.EditPrefs(ctx, &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			ExitNodeID: target,
		},
		ExitNodeIDSet: true,
	})
	if err != nil {
		writeErrBuf(errBuf, errCap, err.Error())
		return -1
	}
	n.refreshStatusFromLocalClient(lc)
	return 0
}

//export mh_ts_rebind
func mh_ts_rebind(handle C.uint64_t) C.int32_t {
	n := lookupNode(uint64(handle))
	if n == nil {
		return -1
	}
	n.mu.Lock()
	if !n.started || n.closed {
		n.mu.Unlock()
		return -1
	}
	lc := n.lc
	// Recreate loopback SOCKS5 + MagicDNS UDP listeners cleanly so iOS background suspension
	// can never leave a dead/reclaimed loopback listener behind.
	ctx := context.Background()
	if err := n.rebindListenersLocked(ctx); err != nil {
		n.mu.Unlock()
		return -1
	}
	n.mu.Unlock()

	if lc != nil {
		go n.refreshStatusFromLocalClient(lc)
	}
	n.notifyStateChanged()
	return 0
}

//export mh_ts_get_endpoints
func mh_ts_get_endpoints(
	handle C.uint64_t,
	socksPortOut *C.uint16_t,
	dnsPortOut *C.uint16_t,
	userOut *C.char,
	userCap C.size_t,
	passOut *C.char,
	passCap C.size_t,
) C.int32_t {
	n := lookupNode(uint64(handle))
	if n == nil {
		return -1
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if !n.started || n.closed {
		return -1
	}
	if socksPortOut != nil {
		*socksPortOut = C.uint16_t(n.socksPort)
	}
	if dnsPortOut != nil {
		*dnsPortOut = C.uint16_t(n.dnsPort)
	}
	writeErrBuf(userOut, userCap, n.proxyUser)
	writeErrBuf(passOut, passCap, n.proxyPass)
	return 0
}

//export mh_ts_copy_status_json
func mh_ts_copy_status_json(handle C.uint64_t) *C.char {
	n := lookupNode(uint64(handle))
	if n == nil {
		return nil
	}
	n.mu.Lock()
	snap := n.snapshot
	snap.SocksPort = n.socksPort
	snap.DNSPort = n.dnsPort
	n.mu.Unlock()

	raw, err := json.Marshal(snap)
	if err != nil {
		return nil
	}
	return C.CString(string(raw))
}

//export mh_ts_free_string
func mh_ts_free_string(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

//export mh_ts_stop
func mh_ts_stop(handle C.uint64_t) {
	n := lookupNode(uint64(handle))
	if n == nil {
		return
	}
	n.stopInternal(false)
}

//export mh_ts_destroy
func mh_ts_destroy(handle C.uint64_t) {
	registryMu.Lock()
	n := registry[uint64(handle)]
	delete(registry, uint64(handle))
	registryMu.Unlock()
	if n != nil {
		n.stopInternal(true)
	}
}

func (n *nodeInstance) stopInternal(destroy bool) {
	n.mu.Lock()
	if destroy {
		n.closed = true
	}
	cancel := n.cancel
	srv := n.srv
	socksLn := n.socksLn
	dnsConn := n.dnsConn
	n.cancel = nil
	n.srv = nil
	n.lc = nil
	n.socksLn = nil
	n.dnsConn = nil
	n.socksPort = 0
	n.dnsPort = 0
	n.started = false
	n.snapshot = statusSnapshotJSON{
		BackendState: "Stopped",
		Peers:        []statusPeerJSON{},
	}
	n.dnsLookup = map[string]dnsPeerRecord{}
	n.magicDNSSuffix = ""
	n.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if socksLn != nil {
		_ = socksLn.Close()
	}
	if dnsConn != nil {
		_ = dnsConn.Close()
	}
	if srv != nil {
		_ = srv.Close()
	}
	if !destroy {
		n.notifyStateChanged()
	}
}

// MARK: - IPN Bus Watcher & In-Memory Status

func (n *nodeInstance) watchIPNLoop(ctx context.Context, lc *local.Client) {
	for {
		if ctx.Err() != nil {
			return
		}
		watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState|ipn.NotifyInitialStatus)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			n.mu.Lock()
			n.snapshot.LastError = err.Error()
			n.mu.Unlock()
			n.notifyStateChanged()
			time.Sleep(1 * time.Second)
			continue
		}

		n.refreshStatusFromLocalClient(lc)

		for {
			notify, err := watcher.Next()
			if err != nil {
				_ = watcher.Close()
				break
			}
			if notify.InitialStatus != nil {
				n.applyStatus(notify.InitialStatus)
				n.notifyStateChanged()
			}
			changed := false
			n.mu.Lock()
			if notify.BrowseToURL != nil {
				n.snapshot.BrowseToURL = *notify.BrowseToURL
				changed = true
			}
			if notify.State != nil {
				n.snapshot.BackendState = notify.State.String()
				if *notify.State == ipn.Running {
					n.snapshot.BrowseToURL = ""
				}
				changed = true
			}
			if notify.ErrMessage != nil && *notify.ErrMessage != "" {
				n.snapshot.LastError = *notify.ErrMessage
				changed = true
			}
			n.mu.Unlock()

			if notify.State != nil || notify.SelfChange != nil || notify.Prefs != nil || notify.LoginFinished != nil {
				n.refreshStatusFromLocalClient(lc)
			} else if changed {
				n.notifyStateChanged()
			}
		}
	}
}

func (n *nodeInstance) refreshStatusFromLocalClient(lc *local.Client) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	st, err := lc.Status(ctx)
	if err != nil || st == nil {
		return
	}
	n.applyStatus(st)
	n.notifyStateChanged()
}

func (n *nodeInstance) applyStatus(st *ipnstate.Status) {
	n.mu.Lock()
	defer n.mu.Unlock()

	if st.BackendState != "" {
		n.snapshot.BackendState = st.BackendState
		if st.BackendState == "Running" {
			n.snapshot.BrowseToURL = ""
			n.snapshot.LastError = ""
		}
	}

	suffix := ""
	if st.CurrentTailnet != nil {
		suffix = strings.TrimSuffix(strings.ToLower(strings.TrimSpace(st.CurrentTailnet.MagicDNSSuffix)), ".")
	}
	n.magicDNSSuffix = suffix
	n.snapshot.MagicDNSSuffix = suffix

	lookup := make(map[string]dnsPeerRecord)
	subnetSet := make(map[string]struct{})

	registerDNS := func(hostName, dnsName string, ips []netip.Addr) {
		var rec dnsPeerRecord
		for _, ip := range ips {
			if ip.Is4() && !rec.ipv4.IsValid() {
				rec.ipv4 = ip
			} else if ip.Is6() && !rec.ipv6.IsValid() {
				rec.ipv6 = ip
			}
		}
		if !rec.ipv4.IsValid() && !rec.ipv6.IsValid() {
			return
		}
		if fqdn := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(dnsName)), "."); fqdn != "" {
			lookup[fqdn] = rec
			if dot := strings.IndexByte(fqdn, '.'); dot > 0 {
				short := fqdn[:dot]
				if _, exists := lookup[short]; !exists {
					lookup[short] = rec
				}
			}
		}
		if h := strings.ToLower(strings.TrimSpace(hostName)); h != "" {
			if _, exists := lookup[h]; !exists {
				lookup[h] = rec
			}
		}
	}

	n.snapshot.SelfID = ""
	n.snapshot.SelfHostName = ""
	n.snapshot.SelfDNSName = ""
	n.snapshot.SelfIPv4 = ""
	n.snapshot.SelfIPv6 = ""
	if st.Self != nil {
		n.snapshot.SelfID = string(st.Self.ID)
		n.snapshot.SelfHostName = st.Self.HostName
		n.snapshot.SelfDNSName = strings.TrimSuffix(st.Self.DNSName, ".")
		for _, ip := range st.Self.TailscaleIPs {
			if ip.Is4() && n.snapshot.SelfIPv4 == "" {
				n.snapshot.SelfIPv4 = ip.String()
			} else if ip.Is6() && n.snapshot.SelfIPv6 == "" {
				n.snapshot.SelfIPv6 = ip.String()
			}
		}
		registerDNS(st.Self.HostName, st.Self.DNSName, st.Self.TailscaleIPs)
	}

	n.snapshot.ActiveExitNodeID = ""
	if st.ExitNodeStatus != nil {
		n.snapshot.ActiveExitNodeID = string(st.ExitNodeStatus.ID)
	}

	peers := make([]statusPeerJSON, 0, len(st.Peer))
	for _, p := range st.Peer {
		if p == nil {
			continue
		}
		ips := make([]string, 0, len(p.TailscaleIPs))
		for _, ip := range p.TailscaleIPs {
			ips = append(ips, ip.String())
		}
		var tags []string
		if p.Tags != nil {
			for i := 0; i < p.Tags.Len(); i++ {
				tags = append(tags, p.Tags.At(i))
			}
		}
		var routes []string
		if p.PrimaryRoutes != nil {
			for i := 0; i < p.PrimaryRoutes.Len(); i++ {
				pfx := p.PrimaryRoutes.At(i)
				if pfx.Bits() > 0 {
					s := pfx.String()
					routes = append(routes, s)
					subnetSet[s] = struct{}{}
				}
			}
		}
		cleanDNS := strings.TrimSuffix(p.DNSName, ".")
		peers = append(peers, statusPeerJSON{
			ID:              string(p.ID),
			HostName:        p.HostName,
			DNSName:         cleanDNS,
			TailscaleIPs:    ips,
			OS:              p.OS,
			Online:          p.Online,
			Active:          p.Active,
			ExitNode:        p.ExitNode,
			ExitNodeOption:  p.ExitNodeOption,
			Tags:            tags,
			PrimaryRoutes:   routes,
			HasTailscaleSSH: len(p.SSH_HostKeys) > 0,
		})
		registerDNS(p.HostName, p.DNSName, p.TailscaleIPs)
	}

	sort.Slice(peers, func(i, j int) bool {
		if peers[i].Online != peers[j].Online {
			return peers[i].Online
		}
		return strings.ToLower(peers[i].HostName) < strings.ToLower(peers[j].HostName)
	})

	subnets := make([]string, 0, len(subnetSet))
	for s := range subnetSet {
		subnets = append(subnets, s)
	}
	sort.Strings(subnets)

	n.snapshot.Peers = peers
	n.snapshot.AdvertisedSubnets = subnets
	n.dnsLookup = lookup
}

// MARK: - Unified Rebuildable Loopback Listeners (SOCKS5 + MagicDNS UDP)

func (n *nodeInstance) rebindListenersLocked(_ context.Context) error {
	oldSocks := n.socksLn
	oldDNS := n.dnsConn

	socksLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	dnsConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		_ = socksLn.Close()
		return err
	}

	socksPort := uint16(socksLn.Addr().(*net.TCPAddr).Port)
	dnsPort := uint16(dnsConn.LocalAddr().(*net.UDPAddr).Port)

	n.socksLn = socksLn
	n.dnsConn = dnsConn
	n.socksPort = socksPort
	n.dnsPort = dnsPort
	n.snapshot.SocksPort = socksPort
	n.snapshot.DNSPort = dnsPort

	if oldSocks != nil {
		_ = oldSocks.Close()
	}
	if oldDNS != nil {
		_ = oldDNS.Close()
	}

	go n.serveSOCKS5(socksLn)
	go n.serveMagicDNSUDP(dnsConn)
	return nil
}

// MARK: - Shared RFC 1035 MagicDNS Resolver

func parseDNSQuestion(pkt []byte) (qname string, qtype uint16, qclass uint16, qend int, ok bool) {
	if len(pkt) < 12 {
		return "", 0, 0, 0, false
	}
	qdcount := binary.BigEndian.Uint16(pkt[4:6])
	if qdcount < 1 {
		return "", 0, 0, 0, false
	}
	pos := 12
	var labels []string
	for {
		if pos >= len(pkt) {
			return "", 0, 0, 0, false
		}
		l := int(pkt[pos])
		pos++
		if l == 0 {
			break
		}
		if (l & 0xC0) != 0 {
			return "", 0, 0, 0, false
		}
		if pos+l > len(pkt) {
			return "", 0, 0, 0, false
		}
		labels = append(labels, strings.ToLower(string(pkt[pos:pos+l])))
		pos += l
	}
	if pos+4 > len(pkt) {
		return "", 0, 0, 0, false
	}
	qtype = binary.BigEndian.Uint16(pkt[pos : pos+2])
	qclass = binary.BigEndian.Uint16(pkt[pos+2 : pos+4])
	qend = pos + 4
	return strings.Join(labels, "."), qtype, qclass, qend, true
}

func buildDNSReply(query []byte, qend int, qtype uint16, rcode byte, ip netip.Addr) []byte {
	resp := make([]byte, 0, qend+32)
	resp = append(resp, query[:qend]...)
	// Flags: QR=1, AA=1, copy RD, RA=1, rcode
	resp[2] = 0x84 | (query[2] & 0x01)
	resp[3] = 0x80 | (rcode & 0x0F)
	// QDCOUNT=1, ANCOUNT=0/1, NSCOUNT=0, ARCOUNT=0
	binary.BigEndian.PutUint16(resp[4:6], 1)
	binary.BigEndian.PutUint16(resp[6:8], 0)
	binary.BigEndian.PutUint16(resp[8:10], 0)
	binary.BigEndian.PutUint16(resp[10:12], 0)

	if rcode == 0 && ip.IsValid() {
		binary.BigEndian.PutUint16(resp[6:8], 1)
		// Name pointer to offset 12 (0xC00C)
		resp = append(resp, 0xC0, 0x0C)
		var rrType uint16
		var rdata []byte
		if qtype == 1 && ip.Is4() {
			rrType = 1
			a4 := ip.As4()
			rdata = a4[:]
		} else if qtype == 28 && ip.Is6() {
			rrType = 28
			a16 := ip.As16()
			rdata = a16[:]
		}
		if rrType != 0 {
			var hdr [10]byte
			binary.BigEndian.PutUint16(hdr[0:2], rrType)
			binary.BigEndian.PutUint16(hdr[2:4], 1) // IN
			binary.BigEndian.PutUint32(hdr[4:8], 60)
			binary.BigEndian.PutUint16(hdr[8:10], uint16(len(rdata)))
			resp = append(resp, hdr[:]...)
			resp = append(resp, rdata...)
		} else {
			binary.BigEndian.PutUint16(resp[6:8], 0)
		}
	}
	return resp
}

func (n *nodeInstance) isTailnetDomainLocked(qname string) bool {
	if qname == "" {
		return false
	}
	if _, ok := n.dnsLookup[qname]; ok {
		return true
	}
	if n.magicDNSSuffix != "" && (qname == n.magicDNSSuffix || strings.HasSuffix(qname, "."+n.magicDNSSuffix)) {
		return true
	}
	if strings.HasSuffix(qname, ".ts.net") {
		return true
	}
	return false
}

// resolveTailnetDNS answers Tailnet DNS queries from the live in-memory NetMap.
// When `upstreamAddr` is non-empty (e.g. from `ish_xnet` DNS UDP ASSOCIATE),
// non-Tailnet queries are forwarded directly to that original resolver over host UDP.
func (n *nodeInstance) resolveTailnetDNS(query []byte, upstreamAddr string, ipv4Only bool) []byte {
	qname, qtype, qclass, qend, ok := parseDNSQuestion(query)
	if !ok || qclass != 1 {
		return nil
	}

	n.mu.Lock()
	isTailnet := n.isTailnetDomainLocked(qname)
	rec, found := n.dnsLookup[qname]
	n.mu.Unlock()

	if isTailnet {
		if !found {
			return buildDNSReply(query, qend, qtype, 3 /* NXDOMAIN */, netip.Addr{})
		}
		switch qtype {
		case 1: // A
			if rec.ipv4.IsValid() {
				return buildDNSReply(query, qend, 1, 0, rec.ipv4)
			}
			return buildDNSReply(query, qend, 1, 0, netip.Addr{})
		case 28: // AAAA
			if !ipv4Only && rec.ipv6.IsValid() {
				return buildDNSReply(query, qend, 28, 0, rec.ipv6)
			}
			return buildDNSReply(query, qend, 28, 0, netip.Addr{})
		default:
			return buildDNSReply(query, qend, qtype, 0, netip.Addr{})
		}
	}

	if upstreamAddr != "" {
		conn, err := net.DialTimeout("udp", upstreamAddr, 3*time.Second)
		if err != nil {
			return buildDNSReply(query, qend, qtype, 2 /* SERVFAIL */, netip.Addr{})
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err := conn.Write(query); err != nil {
			return buildDNSReply(query, qend, qtype, 2, netip.Addr{})
		}
		buf := make([]byte, 4096)
		m, err := conn.Read(buf)
		if err != nil || m < 12 {
			return buildDNSReply(query, qend, qtype, 2, netip.Addr{})
		}
		return buf[:m]
	}

	return buildDNSReply(query, qend, qtype, 5 /* REFUSED */, netip.Addr{})
}

func (n *nodeInstance) serveMagicDNSUDP(conn *net.UDPConn) {
	buf := make([]byte, 4096)
	for {
		m, raddr, err := conn.ReadFromUDP(buf)
		if err != nil {
			return
		}
		if m < 12 {
			continue
		}
		pkt := append([]byte(nil), buf[:m]...)
		go func() {
			if reply := n.resolveTailnetDNS(pkt, "", true); len(reply) > 0 {
				_, _ = conn.WriteToUDP(reply, raddr)
			}
		}()
	}
}

// MARK: - Loopback SOCKS5 Server (RFC 1928 + RFC 1929: TCP CONNECT + DNS UDP ASSOCIATE)

func (n *nodeInstance) serveSOCKS5(ln net.Listener) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go n.handleSOCKS5Conn(c)
	}
}

func (n *nodeInstance) checkSOCKS5Creds(user, pass string) bool {
	// Strip optional ish_xnet routing suffix ("<user>~x1f" / "<user>~x1f~dns" / "<user>~dns").
	baseUser := user
	if idx := strings.IndexByte(baseUser, '~'); idx >= 0 {
		baseUser = baseUser[:idx]
	}
	n.mu.Lock()
	expectedUser := n.proxyUser
	expectedPass := n.proxyPass
	n.mu.Unlock()
	uOK := subtle.ConstantTimeCompare([]byte(baseUser), []byte(expectedUser)) == 1
	pOK := subtle.ConstantTimeCompare([]byte(pass), []byte(expectedPass)) == 1
	return uOK && pOK
}

func writeSOCKS5Reply(w io.Writer, rep byte, bindIP net.IP, bindPort uint16) {
	ip4 := bindIP.To4()
	if ip4 == nil {
		ip4 = net.IPv4(127, 0, 0, 1)
	}
	reply := []byte{
		0x05, rep, 0x00, 0x01,
		ip4[0], ip4[1], ip4[2], ip4[3],
		byte(bindPort >> 8), byte(bindPort & 0xFF),
	}
	_, _ = w.Write(reply)
}

func (n *nodeInstance) handleSOCKS5Conn(c net.Conn) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(15 * time.Second))

	var hdr [2]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil || hdr[0] != 0x05 {
		return
	}
	methods := make([]byte, int(hdr[1]))
	if _, err := io.ReadFull(c, methods); err != nil {
		return
	}
	hasUserPass := false
	for _, m := range methods {
		if m == 0x02 {
			hasUserPass = true
			break
		}
	}
	if !hasUserPass {
		_, _ = c.Write([]byte{0x05, 0xFF})
		return
	}
	if _, err := c.Write([]byte{0x05, 0x02}); err != nil {
		return
	}

	// RFC 1929 Username/Password sub-negotiation
	var authHdr [2]byte
	if _, err := io.ReadFull(c, authHdr[:]); err != nil || authHdr[0] != 0x01 {
		return
	}
	uBuf := make([]byte, int(authHdr[1]))
	if _, err := io.ReadFull(c, uBuf); err != nil {
		return
	}
	var pLen [1]byte
	if _, err := io.ReadFull(c, pLen[:]); err != nil {
		return
	}
	pBuf := make([]byte, int(pLen[0]))
	if _, err := io.ReadFull(c, pBuf); err != nil {
		return
	}
	if !n.checkSOCKS5Creds(string(uBuf), string(pBuf)) {
		_, _ = c.Write([]byte{0x01, 0x01})
		return
	}
	if _, err := c.Write([]byte{0x01, 0x00}); err != nil {
		return
	}

	// Request header: VER CMD RSV ATYP
	var req [4]byte
	if _, err := io.ReadFull(c, req[:]); err != nil || req[0] != 0x05 {
		return
	}
	cmd := req[1]
	host, port, err := readSOCKS5Addr(c, req[3])
	if err != nil {
		writeSOCKS5Reply(c, 0x08, nil, 0)
		return
	}

	_ = c.SetDeadline(time.Time{})

	switch cmd {
	case 0x01: // TCP CONNECT
		n.mu.Lock()
		srv := n.srv
		n.mu.Unlock()
		if srv == nil {
			writeSOCKS5Reply(c, 0x01, nil, 0)
			return
		}
		dialCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		remote, err := srv.Dial(dialCtx, "tcp", net.JoinHostPort(host, strconv.Itoa(int(port))))
		cancel()
		if err != nil {
			writeSOCKS5Reply(c, socks5ErrorCode(err), nil, 0)
			return
		}
		defer remote.Close()
		writeSOCKS5Reply(c, 0x00, net.IPv4(127, 0, 0, 1), 0)
		proxyBidirectional(c, remote)

	case 0x03: // UDP ASSOCIATE (used by ish_xnet dns_intercept)
		n.handleSOCKS5UDPAssociate(c)

	default:
		writeSOCKS5Reply(c, 0x07, nil, 0)
	}
}

func readSOCKS5Addr(r io.Reader, atyp byte) (string, uint16, error) {
	var host string
	switch atyp {
	case 0x01:
		var ip [4]byte
		if _, err := io.ReadFull(r, ip[:]); err != nil {
			return "", 0, err
		}
		host = net.IP(ip[:]).String()
	case 0x03:
		var l [1]byte
		if _, err := io.ReadFull(r, l[:]); err != nil {
			return "", 0, err
		}
		b := make([]byte, int(l[0]))
		if _, err := io.ReadFull(r, b); err != nil {
			return "", 0, err
		}
		host = string(b)
	case 0x04:
		var ip [16]byte
		if _, err := io.ReadFull(r, ip[:]); err != nil {
			return "", 0, err
		}
		host = net.IP(ip[:]).String()
	default:
		return "", 0, errors.New("unsupported atyp")
	}
	var p [2]byte
	if _, err := io.ReadFull(r, p[:]); err != nil {
		return "", 0, err
	}
	return host, binary.BigEndian.Uint16(p[:]), nil
}

func (n *nodeInstance) handleSOCKS5UDPAssociate(ctrlConn net.Conn) {
	relay, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		writeSOCKS5Reply(ctrlConn, 0x01, nil, 0)
		return
	}
	defer relay.Close()

	relayPort := uint16(relay.LocalAddr().(*net.UDPAddr).Port)
	writeSOCKS5Reply(ctrlConn, 0x00, net.IPv4(127, 0, 0, 1), relayPort)

	go func() {
		buf := make([]byte, 4096)
		for {
			m, clientAddr, err := relay.ReadFromUDP(buf)
			if err != nil {
				return
			}
			if m < 10 || buf[0] != 0 || buf[1] != 0 || buf[2] != 0 {
				continue
			}
			atyp := buf[3]
			var hdrLen int
			var dstHost string
			switch atyp {
			case 0x01:
				if m < 10 {
					continue
				}
				dstHost = net.IP(buf[4:8]).String()
				hdrLen = 10
			case 0x04:
				if m < 22 {
					continue
				}
				dstHost = net.IP(buf[4:20]).String()
				hdrLen = 22
			default:
				continue
			}
			dstPort := binary.BigEndian.Uint16(buf[hdrLen-2 : hdrLen])
			udpHeader := append([]byte(nil), buf[:hdrLen]...)
			payload := append([]byte(nil), buf[hdrLen:m]...)

			go func() {
				var replyPayload []byte
				if dstPort == 53 {
					upstream := net.JoinHostPort(dstHost, "53")
					replyPayload = n.resolveTailnetDNS(payload, upstream, false)
				}
				if len(replyPayload) == 0 {
					return
				}
				out := make([]byte, 0, len(udpHeader)+len(replyPayload))
				out = append(out, udpHeader...)
				out = append(out, replyPayload...)
				_, _ = relay.WriteToUDP(out, clientAddr)
			}()
		}
	}()

	// Keep relay alive until the TCP control connection closes.
	_, _ = io.Copy(io.Discard, ctrlConn)
}

func socks5ErrorCode(err error) byte {
	if errors.Is(err, syscall.ECONNREFUSED) {
		return 0x05
	}
	if errors.Is(err, syscall.ENETUNREACH) {
		return 0x03
	}
	if errors.Is(err, syscall.EHOSTUNREACH) {
		return 0x04
	}
	return 0x01
}

type closeWriter interface {
	CloseWrite() error
}

func proxyBidirectional(a, b net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	pump := func(dst, src net.Conn) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if cw, ok := dst.(closeWriter); ok {
			_ = cw.CloseWrite()
		}
	}
	go pump(a, b)
	go pump(b, a)
	wg.Wait()
}

// MARK: - Direct Non-Blocking Socketpair TCP Dialer (for Microterm LibLwIPNet)

//export mh_ts_dial_tcp_fd
func mh_ts_dial_tcp_fd(
	handle C.uint64_t,
	ipStr *C.char,
	port C.uint16_t,
	timeoutMs C.int32_t,
) C.int32_t {
	n := lookupNode(uint64(handle))
	if n == nil || ipStr == nil || port == 0 {
		return -1
	}
	n.mu.Lock()
	srv := n.srv
	started := n.started && !n.closed
	n.mu.Unlock()
	if !started || srv == nil {
		return -1
	}

	target := net.JoinHostPort(C.GoString(ipStr), strconv.Itoa(int(port)))
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return -1
	}
	guestFD := fds[0]
	goFD := fds[1]

	if err := syscall.SetNonblock(guestFD, true); err != nil {
		_ = syscall.Close(guestFD)
		_ = syscall.Close(goFD)
		return -1
	}
	_ = syscall.SetsockoptInt(guestFD, syscall.SOL_SOCKET, syscall.SO_NOSIGPIPE, 1)
	_ = syscall.SetsockoptInt(goFD, syscall.SOL_SOCKET, syscall.SO_NOSIGPIPE, 1)

	timeout := 15 * time.Second
	if timeoutMs > 0 {
		timeout = time.Duration(timeoutMs) * time.Millisecond
	}

	go func() {
		f := os.NewFile(uintptr(goFD), "mh-ts-pair")
		if f == nil {
			_ = syscall.Close(goFD)
			return
		}
		defer f.Close()

		dialCtx, cancel := context.WithTimeout(context.Background(), timeout)
		remote, dialErr := srv.Dial(dialCtx, "tcp", target)
		cancel()

		if dialErr != nil {
			code := byte(syscall.EHOSTUNREACH)
			switch {
			case errors.Is(dialErr, syscall.ECONNREFUSED):
				code = byte(syscall.ECONNREFUSED)
			case errors.Is(dialErr, context.DeadlineExceeded), errors.Is(dialErr, syscall.ETIMEDOUT):
				code = byte(syscall.ETIMEDOUT)
			case errors.Is(dialErr, syscall.ENETUNREACH):
				code = byte(syscall.ENETUNREACH)
			}
			_, _ = f.Write([]byte{code})
			return
		}
		defer remote.Close()

		if _, err := f.Write([]byte{0x00}); err != nil {
			return
		}

		// FileConn dups f's FD into a Go netpoller-managed conn; f.Close() closes the original FD cleanly.
		localConn, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			return
		}
		defer localConn.Close()
		proxyBidirectional(localConn, remote)
	}()

	return C.int32_t(guestFD)
}

func main() {}
