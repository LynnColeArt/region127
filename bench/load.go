// Closed-loop HTTP driver. Timings include client parsing and validation.
// Each goroutine has a dedicated transport, connection and response buffer.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"sort"
	"strconv"
	"sync"
	"time"
)

var base, server string

type worker struct {
	id     int
	client http.Client
	buf    bytes.Buffer
}

func newWorker(id int) *worker {
	return &worker{id: id, client: http.Client{
		Timeout:       15 * time.Second,
		Transport:     &http.Transport{DisableCompression: true, MaxConnsPerHost: 1},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

type request struct {
	method, path, mime, target string
	body                       []byte
}

// The result is borrowed until the next call on this worker.
func (r request) send(w *worker) []byte {
	req, err := http.NewRequest(r.method, base+r.path, bytes.NewReader(r.body))
	must(err)
	req.Header.Set("Content-Type", r.mime)
	if r.target != "" {
		req.Header.Set("X-Amz-Target", r.target)
	}
	resp, err := w.client.Do(req)
	must(err)
	w.buf.Reset()
	_, err = w.buf.ReadFrom(resp.Body)
	resp.Body.Close()
	must(err)
	expected := 200
	if r.method == "POST" && r.path == functions {
		expected = 201
	}
	if resp.StatusCode != expected {
		panic(fmt.Sprintf("%s %s %s %d %.500s", r.method, r.path, r.target, resp.StatusCode, w.buf.Bytes()))
	}
	return w.buf.Bytes()
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func check(ok bool, description string) {
	if !ok {
		panic(description)
	}
}

func jsonBody(data any) []byte {
	v, err := json.Marshal(data)
	must(err)
	return v
}

func route(service string) string {
	if server == "java" {
		return "/"
	}
	return "/" + service + "/"
}

func api(service, op string, body []byte) request {
	mime := "application/x-amz-json-1.0"
	if service == "kinesis" || service == "eventbridge" {
		mime = "application/x-amz-json-1.1"
	}
	return request{"POST", route(service), mime, op, body}
}

type task struct {
	name   string
	run    func(*worker, int)
	verify func(int)
}

func (t task) measure(clients, count int, warmup bool) {
	var ready, done sync.WaitGroup
	samples := make([]int64, count)
	begin := make(chan struct{})
	ready.Add(clients)
	done.Add(clients)
	for i := 0; i < clients; i++ {
		go func(i int) {
			w := newWorker(i)
			defer w.client.CloseIdleConnections()
			t.run(w, i) // prepare connection and validate fixture outside the timer
			ready.Done()
			<-begin
			// Each worker writes a contiguous block to avoid false sharing.
			offset := i * (count / clients)
			for j := 0; j < count/clients; j++ {
				start := time.Now()
				t.run(w, j*clients+i)
				samples[offset+j] = time.Since(start).Nanoseconds()
			}
			done.Done()
		}(i)
	}
	ready.Wait()
	start := time.Now()
	close(begin)
	done.Wait()
	elapsed := time.Since(start)
	if t.verify != nil {
		t.verify(count)
	}
	if warmup {
		return
	}
	sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
	pct := func(p int) float64 { return float64(samples[(count*p+99)/100-1]) / 1e3 }
	requests := count
	if t.name == "SQS.Cycle" {
		requests *= 3
	}
	fmt.Printf("%s,%d,%d,%d,%.2f,%.2f,%.2f,%.2f\n", t.name, clients, count, requests,
		float64(count)/elapsed.Seconds(), pct(50), pct(95), pct(99))
}

func main() {
	if len(os.Args) != 5 {
		panic("usage: load 127.0.0.1:PORT COUNT zig|go|java ROUND")
	}
	host, _, err := net.SplitHostPort(os.Args[1])
	must(err)
	check(host == "127.0.0.1", "only loopback is supported")
	base = "http://" + os.Args[1]
	count, err := strconv.Atoi(os.Args[2])
	must(err)
	server = os.Args[3]
	round, err := strconv.Atoi(os.Args[4])
	must(err)
	check(server == "go" || server == "zig" || server == "java", "unknown implementation")
	check(count >= 8 && count%8 == 0 && round >= 1, "invalid count or round")
	setup := newWorker(0)
	defer setup.client.CloseIdleConnections()
	tasks := append(s3(setup), dynamo(setup)...)
	tasks = append(tasks, events(), kinesis(setup), states(setup), lambda(setup), sqs(setup))
	run := func(t task) {
		t.measure(8, 2*count, true)
		for _, clients := range []int{1, 8} {
			if round%2 == 0 {
				clients = 9 - clients
			}
			t.measure(clients, count, false)
		}
	}
	// Rotate the first fixture across rounds, identically on all servers.
	for i := range tasks {
		run(tasks[(i+4*(round-1))%len(tasks)])
	}
	if server != "java" {
		run(vectors(setup))
	}
}
