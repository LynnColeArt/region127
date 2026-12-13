package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strconv"
)

func s3(setup *worker) []task {
	const bucket = "/bench-bucket"
	const mime = "application/octet-stream"
	request{"PUT", bucket, mime, "", nil}.send(setup)
	var tasks []task
	for _, size := range []int{1, 64} {
		body := bytes.Repeat([]byte("abcd"), size*256)
		path := fmt.Sprintf("%s/blob-%d", bucket, size)
		put := request{"PUT", path, mime, "", body}
		get := request{"GET", path, mime, "", nil}
		put.send(setup)
		read := func(w *worker, _ int) { check(bytes.Equal(get.send(w), body), "S3 object mismatch") }
		read(setup, 0)
		tasks = append(tasks, task{fmt.Sprintf("S3.GET-%dKiB", size), read, nil})
		if size == 1 {
			tasks = append(tasks, task{"S3.PUT-1KiB", func(w *worker, _ int) { put.send(w) }, func(int) { read(setup, 0) }})
		}
	}
	return tasks
}

func ddb(op, body string) request {
	return api("ddb", "DynamoDB_20120810."+op, []byte(body))
}

type item struct {
	PK, V       struct{ S string }
	SK, Version struct{ N string }
}

func getItem(w *worker, r request, key string) item {
	var data struct{ Item item }
	must(json.Unmarshal(r.send(w), &data))
	check(data.Item.PK.S == key && data.Item.V.S == "sample", "DynamoDB item mismatch")
	return data.Item
}

func dynamo(setup *worker) []task {
	ddb("CreateTable", `{"TableName":"bench","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"}],"BillingMode":"PAY_PER_REQUEST"}`).send(setup)
	const keys = 128
	var reads [keys]request
	var writes [2 * keys]request
	var names [keys]string
	for i := range names {
		names[i] = fmt.Sprintf("row-%03d", i)
		reads[i] = ddb("GetItem", fmt.Sprintf(`{"TableName":"bench","Key":{"pk":{"S":"%s"}}}`, names[i]))
		for j := 0; j < 2; j++ {
			writes[j*keys+i] = ddb("PutItem", fmt.Sprintf(`{"TableName":"bench","Item":{"pk":{"S":"%s"},"v":{"S":"sample"},"version":{"N":"%d"}}}`, names[i], j))
		}
		writes[i].send(setup)
	}
	hot := func(w *worker, _ int) { getItem(w, reads[0], names[0]) }
	read := func(w *worker, i int) { getItem(w, reads[i%keys], names[i%keys]) }
	write := func(w *worker, i int) { writes[i%len(writes)].send(w) }
	verify := func(count int) {
		for i := 0; i < keys && i < count; i++ {
			expected := (count - 1 - i) / keys % 2
			got := getItem(setup, reads[i], names[i])
			check(got.Version.N == strconv.Itoa(expected), "DynamoDB overwrite mismatch")
		}
	}
	ddb("CreateTable", `{"TableName":"pages","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],"AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"N"}],"BillingMode":"PAY_PER_REQUEST"}`).send(setup)
	for i := 31; i >= 0; i-- {
		ddb("PutItem", fmt.Sprintf(`{"TableName":"pages","Item":{"pk":{"S":"page"},"sk":{"N":"%d"},"v":{"S":"sample"}}}`, i)).send(setup)
	}
	query := ddb("Query", `{"TableName":"pages","Limit":8,"KeyConditions":{"pk":{"ComparisonOperator":"EQ","AttributeValueList":[{"S":"page"}]}}}`)
	page := func(w *worker, _ int) {
		var result struct {
			Items []item
			Count int
		}
		must(json.Unmarshal(query.send(w), &result))
		check(result.Count == 8 && len(result.Items) == 8, "Query page size mismatch")
		for i, row := range result.Items {
			check(row.PK.S == "page" && row.SK.N == strconv.Itoa(i) && row.V.S == "sample", "Query page mismatch")
		}
	}
	return []task{{"DDB.GetItem-hot", hot, nil}, {"DDB.GetItem-128", read, nil},
		{"DDB.PutItem-128", write, verify}, {"DDB.Query-8", page, nil}}
}
