package chriscord

// netwatch.go — staying connected on a phone, whose network comes and goes.
//
// A desktop's network hardly changes. A phone's does all the time: Wi-Fi to
// mobile data walking out of the house, a dead spot in a lift, Wi-Fi Assist
// flipping between the two. Every TCP connection and every UDP socket made
// on the old network is bound to an address the phone may not have any more,
// and nothing tells the connection so — it just goes quiet until a timeout
// notices, which for an idle pooled HTTP connection with no timeout of its
// own (what attachments used) was never.
//
// So Swift watches the network (NWPathMonitor, NetworkMonitor.swift) and
// calls NetworkChanged whenever the way out changes. Here that:
//
//   - drops the idle connections in every HTTP pool (they were made on the
//     old network: reusing one hangs instead of failing);
//   - wakes anything waiting to retry a download, so it tries now rather
//     than at the end of its back-off;
//   - checks the server connection with a ping. If nothing comes back in a
//     few seconds it's closed at once, and the app reconnects straight
//     away (Resume) instead of after the 15 s the heartbeat takes;
//   - if the server connection survived but a call's audio was going out
//     through an address the phone no longer has, tells the app to rebuild
//     the call's connection now ("voice_restart") rather than waiting ~10 s
//     for ICE to give up.
//
// Every HTTP request also has proper timeouts now, so a connection that
// dies some other way (a bad signal rather than a switch) fails and is
// retried rather than hanging forever.

import (
	"log"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

// How long a ping after a network change gets to come back before the
// server connection's taken for dead.
const networkProbeWait = 3 * time.Second

// newTransport is an HTTP transport that gives up on a dead connection.
// headerWait limits how long the server may take to start answering once
// the request is sent (0: no limit, for uploads, which the server has to
// finish storing before it answers).
func newTransport(headerWait time.Duration) *http.Transport {
	return &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{
			Timeout:   8 * time.Second,
			KeepAlive: 15 * time.Second,
		}).DialContext,
		ForceAttemptHTTP2:     true,
		TLSHandshakeTimeout:   10 * time.Second,
		ResponseHeaderTimeout: headerWait,
		ExpectContinueTimeout: time.Second,
		// Short: a connection left idle is the one most likely to be on a
		// network the phone has since left.
		IdleConnTimeout:     30 * time.Second,
		MaxIdleConnsPerHost: 8,
	}
}

var (
	apiTransport      = newTransport(20 * time.Second)
	downloadTransport = newTransport(15 * time.Second)
	uploadTransport   = newTransport(0)
)

// The network changing wakes anything waiting to retry (stream.go).
var netWake = struct {
	sync.Mutex
	ch chan struct{}
}{ch: make(chan struct{})}

// networkWoke is closed the next time the network changes.
func networkWoke() <-chan struct{} {
	netWake.Lock()
	defer netWake.Unlock()
	return netWake.ch
}

func wakeNetworkWaiters() {
	netWake.Lock()
	close(netWake.ch)
	netWake.ch = make(chan struct{})
	netWake.Unlock()
}

// NetworkChanged: the phone's way out changed. iface is what it is now:
// "wifi", "cellular", "wired", "other", or "none" (no network at all).
// Swift calls it from NWPathMonitor, only when the interface in use or the
// set of interfaces changes (not for every path update).
func (c *Client) NetworkChanged(iface string) {
	log.Printf("network: now %s", iface)
	for _, t := range []*http.Transport{apiTransport, downloadTransport, uploadTransport} {
		t.CloseIdleConnections()
	}
	wakeNetworkWaiters()
	if iface == "" || iface == "none" {
		return // nothing to check with; the heartbeat ends the socket, and the app waits for the network
	}
	go c.checkAfterNetworkChange()
}

// checkAfterNetworkChange pings the server connections — the one on screen
// and, with a call on another server, the call's (calllink.go): one that's
// still alive stays, one that isn't is closed now. Then the call is checked.
func (c *Client) checkAfterNetworkChange() {
	if !c.probing.CompareAndSwap(false, true) {
		return
	}
	defer c.probing.Store(false)

	c.mu.Lock()
	conn := c.ws
	l := c.link
	var lconn *websocket.Conn
	if l != nil {
		lconn = l.ws
	}
	c.mu.Unlock()
	if conn == nil && lconn == nil {
		return // not connected: the app's reconnecting already
	}
	// Both pinged at once, then both waited for together.
	ping := func(cn *websocket.Conn) bool {
		if cn == nil {
			return false
		}
		c.writeMu.Lock()
		err := cn.WriteControl(websocket.PingMessage, nil, time.Now().Add(2*time.Second))
		c.writeMu.Unlock()
		return err == nil
	}
	var linkBefore int64
	if l != nil {
		linkBefore = l.seen.Load()
	}
	before := c.wsSeen.Load()
	mainSent, linkSent := ping(conn), ping(lconn)
	mainAlive, linkAlive := false, false
	for end := time.Now().Add(networkProbeWait); time.Now().Before(end); {
		time.Sleep(100 * time.Millisecond)
		if mainSent && c.wsSeen.Load() != before {
			mainAlive = true
		}
		if linkSent && l.seen.Load() != linkBefore {
			linkAlive = true
		}
		if (conn == nil || mainAlive) && (lconn == nil || linkAlive) {
			break
		}
	}

	c.mu.Lock()
	mainStill := conn != nil && c.ws == conn
	linkStill := lconn != nil && c.link == l && l.ws == lconn
	c.mu.Unlock()
	if mainStill && !mainAlive {
		log.Printf("network: the server connection didn't survive the change — reconnecting now")
		conn.Close() // the reader ends and says "disconnected"; the app resumes at once
	}
	if linkStill && !linkAlive {
		log.Printf("network: the call's server connection didn't survive the change — reconnecting it")
		lconn.Close() // the reader ends; linkDropped gets it and the call back
	}
	// The call, if its connection made it through.
	callOK := (lconn == nil && mainStill && mainAlive) || (linkStill && linkAlive)
	if callOK && c.voicePathGone() {
		log.Printf("network: the call was going out on the old network — rebuilding it")
		c.emit("voice_restart", struct{}{})
	}
}
