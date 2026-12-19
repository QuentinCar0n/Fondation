package relay

// Sizing load test (docs/release/relay-operations.md). Off by default:
//
//	RELAY_LOADTEST_HOSTS=500 RELAY_LOADTEST_DEVICES=2 go test -run TestRelayLoad -v ./internal/relay/
//
// The relay runs in this process; the clients run in a child process (this test binary again),
// so the memory and goroutines measured here are the relay's only.

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/rs/zerolog"
)

func loadEnv(name string, def int) int {
	if v, err := strconv.Atoi(os.Getenv(name)); err == nil && v > 0 {
		return v
	}
	return def
}

func memNow() (heap, sys uint64, goroutines int) {
	runtime.GC()
	runtime.GC()
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	return ms.HeapInuse, ms.Sys, runtime.NumGoroutine()
}

func TestRelayLoad(t *testing.T) {
	if os.Getenv("RELAY_LOADTEST_CHILD") != "" {
		relayLoadClients(t)
		return
	}
	if os.Getenv("RELAY_LOADTEST_HOSTS") == "" {
		t.Skip("set RELAY_LOADTEST_HOSTS to run the relay load test")
	}
	hosts := loadEnv("RELAY_LOADTEST_HOSTS", 100)
	devices := loadEnv("RELAY_LOADTEST_DEVICES", 2)

	h := NewHub(fakeAuth{}, zerolog.Nop())
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/relay/host", h.ServeHost)
	mux.HandleFunc("GET /v1/relay/connect", h.ServeDevice)
	srv := httptest.NewServer(mux)
	defer srv.Close()
	heap0, sys0, g0 := memNow()

	cmd := exec.Command(os.Args[0], "-test.run=^TestRelayLoad$", "-test.timeout=10m")
	cmd.Env = append(os.Environ(), "RELAY_LOADTEST_CHILD=1", "RELAY_LOADTEST_URL="+srv.URL,
		fmt.Sprintf("RELAY_LOADTEST_HOSTS=%d", hosts), fmt.Sprintf("RELAY_LOADTEST_DEVICES=%d", devices))
	stdin, _ := cmd.StdinPipe()
	stdout, _ := cmd.StdoutPipe()
	cmd.Stderr = os.Stderr
	start := time.Now()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	sc := bufio.NewScanner(stdout)
	var report string
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "LOAD_READY") {
			report = line
			break
		}
	}
	if report == "" {
		t.Fatal("clients never got ready")
	}
	connected := time.Since(start)
	heap1, sys1, g1 := memNow()
	st := h.Stats()
	sockets := st.HostsOnline + st.DevicesOnline
	_ = stdin.Close() // the child closes its sockets and exits
	_ = cmd.Wait()
	if st.HostsOnline != hosts || st.DevicesOnline != hosts*devices {
		t.Fatalf("online %d hosts, %d devices; want %d, %d", st.HostsOnline, st.DevicesOnline, hosts, hosts*devices)
	}
	perSocket := float64(heap1-heap0) / float64(sockets)
	t.Logf("RELAY_LOAD hosts=%d devices=%d sockets=%d connect_ms=%d heap_inuse_mib=%.1f sys_mib=%.1f heap_per_socket_kib=%.1f sys_per_socket_kib=%.1f goroutines_per_socket=%.2f bytes_relayed=%d %s",
		hosts, hosts*devices, sockets, connected.Milliseconds(),
		float64(heap1)/(1<<20), float64(sys1)/(1<<20), perSocket/1024,
		float64(sys1-sys0)/float64(sockets)/1024, float64(g1-g0)/float64(sockets),
		st.BytesHostToDevice+st.BytesDeviceToHost, strings.TrimPrefix(report, "LOAD_READY "))
}

// relayLoadClients runs in the child: every host logs in, every device opens a channel, each
// device gets 20 frames of 4 KiB and sends 20 back; then it holds the sockets until stdin closes.
func relayLoadClients(t *testing.T) {
	base := "ws" + strings.TrimPrefix(os.Getenv("RELAY_LOADTEST_URL"), "http")
	hosts := loadEnv("RELAY_LOADTEST_HOSTS", 100)
	devices := loadEnv("RELAY_LOADTEST_DEVICES", 2)
	login := func(path, token string) *websocket.Conn {
		ws, _, err := websocket.DefaultDialer.Dial(base+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		_, _, _ = ws.ReadMessage()
		auth, _ := json.Marshal(map[string]string{"type": "auth", "token": token, "sig": base64.RawURLEncoding.EncodeToString([]byte("sig"))})
		_ = ws.WriteMessage(websocket.TextMessage, auth)
		if _, msg, err := ws.ReadMessage(); err != nil || !strings.Contains(string(msg), `"ready"`) {
			t.Fatalf("login %s: %s %v", token, msg, err)
		}
		return ws
	}
	var all []*websocket.Conn
	var mu sync.Mutex
	var wg sync.WaitGroup
	sem := make(chan struct{}, 64)
	frame := make([]byte, 4096)
	rtt := make([]time.Duration, 0, hosts*devices)
	for i := 0; i < hosts; i++ {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int) {
			defer wg.Done()
			defer func() { <-sem }()
			host := login("/v1/relay/host", fmt.Sprintf("host_%d", i))
			conns := []*websocket.Conn{host}
			for j := 0; j < devices; j++ {
				dev := login(fmt.Sprintf("/v1/relay/connect?host=host_%d", i), fmt.Sprintf("dev_%d_%d", i, j))
				ch := openChannel(t, host)
				t0 := time.Now()
				for k := 0; k < 20; k++ {
					_ = host.WriteMessage(websocket.BinaryMessage, append(append([]byte{}, ch...), frame...))
					_ = dev.WriteMessage(websocket.BinaryMessage, frame)
				}
				for k := 0; k < 20; k++ {
					_ = dev.SetReadDeadline(time.Now().Add(10 * time.Second))
					if _, _, err := dev.ReadMessage(); err != nil {
						t.Errorf("device read: %v", err)
						break
					}
				}
				for k := 0; k < 20; k++ {
					_ = host.SetReadDeadline(time.Now().Add(10 * time.Second))
					if _, _, err := host.ReadMessage(); err != nil {
						t.Errorf("host read: %v", err)
						break
					}
				}
				d := time.Since(t0)
				_ = host.SetReadDeadline(time.Time{})
				_ = dev.SetReadDeadline(time.Time{})
				conns = append(conns, dev)
				mu.Lock()
				rtt = append(rtt, d)
				mu.Unlock()
			}
			mu.Lock()
			all = append(all, conns...)
			mu.Unlock()
		}(i)
	}
	wg.Wait()
	var worst, total time.Duration
	for _, d := range rtt {
		total += d
		if d > worst {
			worst = d
		}
	}
	avg := time.Duration(0)
	if len(rtt) > 0 {
		avg = total / time.Duration(len(rtt))
	}
	fmt.Printf("LOAD_READY exchange_40x4KiB_avg_ms=%.2f worst_ms=%.2f\n", float64(avg.Microseconds())/1000, float64(worst.Microseconds())/1000)
	_, _ = bufio.NewReader(os.Stdin).ReadString('\n')
	for _, c := range all {
		_ = c.Close()
	}
}
