package main

import (
	"archive/zip"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"encoding/xml"
	"fmt"
	"net/url"
	"strconv"
)

func events() task {
	pattern := `{"source":["bench"],"detail":{"status":["ready"]}}`
	var cases [2]request
	for i, status := range []string{"ready", "waiting"} {
		event := fmt.Sprintf(`{"id":"1","source":"bench","version":"0","region":"us-east-1","account":"000000000000","time":"2025-01-01T00:00:00Z","detail-type":"job","resources":[],"detail":{"status":"%s"}}`, status)
		cases[i] = api("eventbridge", "AWSEvents.TestEventPattern", jsonBody(map[string]string{"EventPattern": pattern, "Event": event}))
	}
	return task{"Events.Pattern", func(w *worker, i int) {
		var result struct{ Result, Event *bool }
		must(json.Unmarshal(cases[i%2].send(w), &result))
		matched := result.Event
		if server == "java" {
			matched = result.Result
		}
		check(matched != nil && *matched == (i%2 == 0), "pattern mismatch")
	}, nil}
}

func kinesis(setup *worker) task {
	api("kinesis", "Kinesis_20131202.CreateStream", []byte(`{"StreamName":"records","ShardCount":1}`)).send(setup)
	describe := api("kinesis", "Kinesis_20131202.DescribeStream", []byte(`{"StreamName":"records"}`))
	return task{"Kinesis.Describe", func(w *worker, _ int) {
		var result struct {
			StreamDescription struct {
				StreamName, StreamStatus string
				Shards                   []struct{ ShardId string }
			}
		}
		must(json.Unmarshal(describe.send(w), &result))
		d := result.StreamDescription
		check(d.StreamName == "records" && d.StreamStatus == "ACTIVE" && len(d.Shards) == 1 && d.Shards[0].ShardId != "", "stream mismatch")
	}, nil}
}

func states(setup *worker) task {
	const definition = `{"StartAt":"ok","States":{"ok":{"Type":"Succeed"}}}`
	create := api("sfn", "AWSStepFunctions.CreateStateMachine", jsonBody(map[string]string{
		"name": "bench", "roleArn": "arn:aws:iam::000000000000:role/Bench", "definition": definition}))
	var machine struct{ StateMachineArn string }
	must(json.Unmarshal(create.send(setup), &machine))
	check(machine.StateMachineArn != "", "state machine was not created")
	describe := api("sfn", "AWSStepFunctions.DescribeStateMachine", jsonBody(map[string]string{"stateMachineArn": machine.StateMachineArn}))
	return task{"States.Describe", func(w *worker, _ int) {
		var data struct {
			Name, StateMachineArn string
			Definition            json.RawMessage
		}
		must(json.Unmarshal(describe.send(w), &data))
		check(data.Name == "bench" && data.StateMachineArn == machine.StateMachineArn && len(data.Definition) > 0, "state machine mismatch")
		raw := data.Definition
		if raw[0] == '"' {
			var s string
			must(json.Unmarshal(raw, &s))
			raw = []byte(s)
		}
		var doc struct {
			StartAt string
			States  map[string]struct{ Type string }
		}
		must(json.Unmarshal(raw, &doc))
		check(doc.StartAt == "ok" && doc.States["ok"].Type == "Succeed", "state definition mismatch")
	}, nil}
}

const functions = "/2015-03-31/functions"

func lambda(setup *worker) task {
	// Compare metadata retrieval only. No runtime or Docker is needed.
	var pkg bytes.Buffer
	z := zip.NewWriter(&pkg)
	file, err := z.Create("main.py")
	must(err)
	_, err = file.Write([]byte("def handler(event, context):\n    return event\n"))
	must(err)
	must(z.Close())
	body := jsonBody(map[string]any{"FunctionName": "bench", "Runtime": "python3.12", "Handler": "main.handler",
		"Role": "arn:aws:iam::000000000000:role/Bench", "Code": map[string]string{"ZipFile": base64.StdEncoding.EncodeToString(pkg.Bytes())}})
	request{"POST", functions, "application/json", "", body}.send(setup)
	get := request{"GET", functions + "/bench", "application/json", "", nil}
	return task{"Lambda.GetFunction", func(w *worker, _ int) {
		var result struct {
			Configuration struct{ FunctionName, Runtime, Handler string }
		}
		must(json.Unmarshal(get.send(w), &result))
		fn := result.Configuration
		check(fn.FunctionName == "bench" && fn.Runtime == "python3.12" && fn.Handler == "main.handler", "function mismatch")
	}, nil}
}

func query(action, fields string) request {
	return request{"POST", route("sqs"), "application/x-www-form-urlencoded", "", []byte("Version=2012-11-05&Action=" + action + "&" + fields)}
}

func sqs(setup *worker) task {
	// One queue per worker makes it possible to verify the exact message
	// ID and body on every receive even when 8 clients are active.
	var sends, receives [8]request
	var fields [8]string
	for i := range sends {
		var created struct {
			URL string `xml:"CreateQueueResult>QueueUrl"`
		}
		must(xml.Unmarshal(query("CreateQueue", "QueueName=bench-"+strconv.Itoa(i)).send(setup), &created))
		check(created.URL != "", "missing queue URL")
		fields[i] = "QueueUrl=" + url.QueryEscape(created.URL)
		sends[i] = query("SendMessage", fields[i]+"&MessageBody=payload")
		receives[i] = query("ReceiveMessage", fields[i]+"&WaitTimeSeconds=0")
	}
	return task{"SQS.Cycle", func(w *worker, _ int) {
		var sent struct {
			ID string `xml:"SendMessageResult>MessageId"`
		}
		var received struct {
			Messages []struct{ MessageId, Body, ReceiptHandle string } `xml:"ReceiveMessageResult>Message"`
		}
		must(xml.Unmarshal(sends[w.id].send(w), &sent))
		must(xml.Unmarshal(receives[w.id].send(w), &received))
		check(sent.ID != "" && len(received.Messages) == 1, "missing queue message")
		message := received.Messages[0]
		check(sent.ID == message.MessageId && message.ReceiptHandle != "" && message.Body == "payload", "wrong queue message")
		deleted := query("DeleteMessage", fields[w.id]+"&ReceiptHandle="+url.QueryEscape(message.ReceiptHandle)).send(w)
		check(bytes.Contains(deleted, []byte("DeleteMessageResponse")), "missing delete acknowledgement")
	}, nil}
}

func vectors(setup *worker) task {
	api("s3vectors", "S3Vectors.CreateVectorBucket", []byte(`{"vectorBucketName":"samples"}`)).send(setup)
	api("s3vectors", "S3Vectors.CreateVectorIndex", []byte(`{"vectorBucketName":"samples","indexName":"bench","dimension":16,"distanceMetric":"euclidean"}`)).send(setup)
	type row struct {
		Key  string  `json:"key"`
		Data [16]int `json:"data"`
	}
	rows := make([]row, 64)
	for i := range rows {
		rows[i].Key = strconv.Itoa(i)
		rows[i].Data[0] = i
	}
	api("s3vectors", "S3Vectors.PutVectors", jsonBody(map[string]any{"vectorBucketName": "samples", "indexName": "bench", "vectors": rows})).send(setup)
	search := api("s3vectors", "S3Vectors.SearchVectors", jsonBody(map[string]any{"vectorBucketName": "samples", "indexName": "bench", "queryVector": [16]int{}, "topK": 5}))
	return task{"Vectors.Search-64", func(w *worker, _ int) {
		var result struct {
			Vectors   []struct{ Key string }
			Distances []float64
		}
		must(json.Unmarshal(search.send(w), &result))
		check(len(result.Vectors) == 5 && len(result.Distances) == 5, "missing vectors")
		for i, row := range result.Vectors {
			check(row.Key == strconv.Itoa(i) && result.Distances[i] == float64(i), "vector rank mismatch")
		}
	}, nil}
}
