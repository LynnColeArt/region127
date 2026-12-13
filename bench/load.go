// Closed-loop HTTP load generator. One persistent connection per worker.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strconv"
	"sync"
	"time"
)

var base = os.Args[1]
var item = `{"pk":{"S":"alpha"},"v":{"S":"sample"}}`

type op struct {
	method, path, target string
	data, want           []byte
}

func (o op) run(c *http.Client) {
	r, err := http.NewRequest(o.method, base+o.path, bytes.NewReader(o.data))
	if err != nil {
		panic(err)
	}
	if o.target != "" {
		r.Header.Set("X-Amz-Target", "DynamoDB_20120810."+o.target)
		r.Header.Set("Content-Type", "application/x-amz-json-1.0")
	} else {
		r.Header.Set("Content-Type", "application/octet-stream")
	}
	resp, err := c.Do(r)
	if err != nil {
		panic(err)
	}
	b, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != 200 {
		panic(fmt.Sprintf("%s %s %s %d %.300s %v", o.method, o.path, o.target, resp.StatusCode, b, err))
	}
	if o.target == "GetItem" {
		var v struct{ Item map[string]map[string]string }
		if json.Unmarshal(b, &v) != nil || v.Item["pk"]["S"] != "alpha" || v.Item["v"]["S"] != "sample" {
			panic(string(b))
		}
	} else if o.want != nil && !bytes.Equal(b, o.want) {
		panic("object mismatch")
	}
}
func measure(name string, o op, n, count int) {
	var wg sync.WaitGroup
	samples := make([]int64, count*n)
	start := time.Now()
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			c := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{DisableCompression: true}}
			defer c.CloseIdleConnections()
			for j := 0; j < count; j++ {
				t := time.Now()
				o.run(c)
				samples[i*count+j] = time.Since(t).Nanoseconds()
			}
		}(i)
	}
	wg.Wait()
	elapsed := time.Since(start)
	sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
	fmt.Printf("%s,%d,%d,%.1f,%.2f,%.2f\n", name, n, len(samples), float64(len(samples))/elapsed.Seconds(), float64(samples[len(samples)/2])/1e3, float64(samples[len(samples)*95/100])/1e3)
}
func main() {
	count, _ := strconv.Atoi(os.Args[2])
	c := &http.Client{Timeout: 10 * time.Second}
	op{"PUT", "/bench-bucket", "", nil, nil}.run(c)
	body := bytes.Repeat([]byte("abcd"), 256)
	path := "/bench-bucket/blob"
	put := op{"PUT", path, "", body, nil}
	put.run(c)
	get := op{"GET", path, "", nil, body}
	get.run(c)
	ddb := func(target, data string) op { return op{"POST", os.Args[3], target, []byte(data), nil} }
	ddb("CreateTable", `{"TableName":"bench","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"}],"BillingMode":"PAY_PER_REQUEST"}`).run(c)
	ddb("PutItem", `{"TableName":"bench","Item":`+item+`}`).run(c)
	read := ddb("GetItem", `{"TableName":"bench","Key":{"pk":{"S":"alpha"}}}`)
	read.run(c)
	for _, v := range []struct {
		name string
		o    op
	}{{"GET", get}, {"PUT", put}, {"GetItem", read}} {
		measure("warmup", v.o, 8, count/4)
		for _, n := range []int{1, 8} {
			measure(v.name, v.o, n, count/n)
		}
		get.run(c)
	}
}
