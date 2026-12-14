// These integration tests use a private loopback server started by go_sdk.py.
package contract

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	ddbtypes "github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/aws/aws-sdk-go-v2/service/eventbridge"
	"github.com/aws/aws-sdk-go-v2/service/kinesis"
	"github.com/aws/aws-sdk-go-v2/service/lambda"
	lambdatypes "github.com/aws/aws-sdk-go-v2/service/lambda/types"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3vectors"
	vectypes "github.com/aws/aws-sdk-go-v2/service/s3vectors/types"
	"github.com/aws/aws-sdk-go-v2/service/sfn"
	"github.com/aws/aws-sdk-go-v2/service/sqs"
)

func require(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func config(t *testing.T, route string) aws.Config {
	t.Helper()
	addr := os.Getenv("REGION127_TEST_ADDRESS")
	host, _, err := net.SplitHostPort(addr)
	if err != nil || host != "127.0.0.1" {
		t.Fatal("run with python3 tests/go_sdk.py")
	}
	transport := &http.Transport{DialContext: func(ctx context.Context, network, target string) (net.Conn, error) {
		if target != addr {
			return nil, fmt.Errorf("non-fixture address %s", target)
		}
		return new(net.Dialer).DialContext(ctx, network, target)
	}}
	t.Cleanup(transport.CloseIdleConnections)
	return aws.Config{
		BaseEndpoint: aws.String("http://" + addr + route),
		Region:       "us-east-1", RetryMaxAttempts: 1,
		HTTPClient: &http.Client{Transport: transport, Timeout: 5 * time.Second},
		Credentials: aws.CredentialsProviderFunc(func(context.Context) (aws.Credentials, error) {
			return aws.Credentials{AccessKeyID: "fixture", SecretAccessKey: "fixture"}, nil
		}),
	}
}

func TestS3(t *testing.T) {
	api := s3.NewFromConfig(config(t, ""), func(o *s3.Options) { o.UsePathStyle = true })
	ctx := t.Context()
	bucket, key := aws.String("sdk-go"), aws.String("hello + 雪/data.bin")
	payload := []byte{0, 8, 255, 12, 2}
	_, err := api.CreateBucket(ctx, &s3.CreateBucketInput{Bucket: bucket})
	require(t, err)
	_, err = api.PutObject(ctx, &s3.PutObjectInput{Bucket: bucket, Key: key, Body: bytes.NewReader(payload), Metadata: map[string]string{"tag": "fixture"}})
	require(t, err)
	res, err := api.GetObject(ctx, &s3.GetObjectInput{Bucket: bucket, Key: key})
	require(t, err)
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	require(t, err)
	if !bytes.Equal(data, payload) || res.Metadata["tag"] != "fixture" || aws.ToInt64(res.ContentLength) != int64(len(payload)) {
		t.Fatal("object bytes or metadata changed")
	}
}

func TestDynamoDB(t *testing.T) {
	api := dynamodb.NewFromConfig(config(t, ""))
	ctx := t.Context()
	table, pk := aws.String("records"), aws.String("pk")
	_, err := api.CreateTable(ctx, &dynamodb.CreateTableInput{TableName: table, BillingMode: "PAY_PER_REQUEST",
		AttributeDefinitions: []ddbtypes.AttributeDefinition{{AttributeName: pk, AttributeType: "S"}},
		KeySchema:            []ddbtypes.KeySchemaElement{{AttributeName: pk, KeyType: "HASH"}}})
	require(t, err)
	key := map[string]ddbtypes.AttributeValue{"pk": &ddbtypes.AttributeValueMemberS{Value: "one"}}
	_, err = api.UpdateItem(ctx, &dynamodb.UpdateItemInput{TableName: table, Key: key,
		UpdateExpression:          aws.String("SET title = :t"),
		ExpressionAttributeValues: map[string]ddbtypes.AttributeValue{":t": &ddbtypes.AttributeValueMemberS{Value: "book"}}})
	require(t, err)
	got, err := api.TransactGetItems(ctx, &dynamodb.TransactGetItemsInput{TransactItems: []ddbtypes.TransactGetItem{
		{Get: &ddbtypes.Get{TableName: table, Key: key}},
	}})
	require(t, err)
	if len(got.Responses) != 1 {
		t.Fatal("transaction result missing")
	}
	title, ok := got.Responses[0].Item["title"].(*ddbtypes.AttributeValueMemberS)
	if !ok || title.Value != "book" {
		t.Fatal("transaction result has wrong shape")
	}
}

func TestSQS(t *testing.T) {
	api := sqs.NewFromConfig(config(t, ""))
	ctx := t.Context()
	q, err := api.CreateQueue(ctx, &sqs.CreateQueueInput{QueueName: aws.String("jobs")})
	require(t, err)
	sent, err := api.SendMessage(ctx, &sqs.SendMessageInput{QueueUrl: q.QueueUrl, MessageBody: aws.String("hello")})
	require(t, err)
	received, err := api.ReceiveMessage(ctx, &sqs.ReceiveMessageInput{QueueUrl: q.QueueUrl})
	require(t, err)
	if len(received.Messages) != 1 {
		t.Fatal("message missing")
	}
	m := received.Messages[0]
	if aws.ToString(m.MessageId) != aws.ToString(sent.MessageId) || aws.ToString(m.Body) != "hello" {
		t.Fatal("message mismatch")
	}
	_, err = api.DeleteMessage(ctx, &sqs.DeleteMessageInput{QueueUrl: q.QueueUrl, ReceiptHandle: m.ReceiptHandle})
	require(t, err)
}

func TestKinesis(t *testing.T) {
	api := kinesis.NewFromConfig(config(t, ""))
	ctx := t.Context()
	stream := aws.String("feed")
	_, err := api.CreateStream(ctx, &kinesis.CreateStreamInput{StreamName: stream, ShardCount: aws.Int32(2)})
	require(t, err)
	data := []byte{0, 1, 2, 0xff}
	written, err := api.PutRecord(ctx, &kinesis.PutRecordInput{StreamName: stream, PartitionKey: aws.String("key"), Data: data})
	require(t, err)
	cursor, err := api.GetShardIterator(ctx, &kinesis.GetShardIteratorInput{StreamName: stream, ShardId: written.ShardId, ShardIteratorType: "TRIM_HORIZON"})
	require(t, err)
	records, err := api.GetRecords(ctx, &kinesis.GetRecordsInput{ShardIterator: cursor.ShardIterator})
	require(t, err)
	if records.NextShardIterator == nil || len(records.Records) != 1 || !bytes.Equal(records.Records[0].Data, data) {
		t.Fatal("record mismatch")
	}
}

func TestEventBridge(t *testing.T) {
	api := eventbridge.NewFromConfig(config(t, ""))
	result, err := api.TestEventPattern(t.Context(), &eventbridge.TestEventPatternInput{
		EventPattern: aws.String(`{"source":["books"]}`), Event: aws.String(`{"source":"books"}`),
	})
	require(t, err)
	if !result.Result {
		t.Fatal("event did not match")
	}
}

func TestLambda(t *testing.T) {
	api := lambda.NewFromConfig(config(t, ""))
	ctx := t.Context()
	var buf bytes.Buffer
	zipFile := zip.NewWriter(&buf)
	f, err := zipFile.Create("README")
	require(t, err)
	_, err = f.Write([]byte("in-process echo"))
	require(t, err)
	require(t, zipFile.Close())
	fn := aws.String("echo")
	_, err = api.CreateFunction(ctx, &lambda.CreateFunctionInput{FunctionName: fn,
		Runtime: "floci/echo", Role: aws.String("arn:aws:iam::000000000000:role/demo"),
		Handler: aws.String("main"), Code: &lambdatypes.FunctionCode{ZipFile: buf.Bytes()}})
	require(t, err)
	payload := []byte(`{"hello":42}`)
	reply, err := api.Invoke(ctx, &lambda.InvokeInput{FunctionName: fn, Payload: payload})
	require(t, err)
	if !bytes.Equal(reply.Payload, payload) || reply.FunctionError != nil {
		t.Fatal("echo mismatch")
	}
}

func TestStates(t *testing.T) {
	api := sfn.NewFromConfig(config(t, ""))
	ctx := t.Context()
	machine, err := api.CreateStateMachine(ctx, &sfn.CreateStateMachineInput{Name: aws.String("machine"),
		RoleArn:    aws.String("arn:aws:iam::000000000000:role/demo"),
		Definition: aws.String(`{"StartAt":"ok","States":{"ok":{"Type":"Succeed"}}}`)})
	require(t, err)
	run, err := api.StartExecution(ctx, &sfn.StartExecutionInput{StateMachineArn: machine.StateMachineArn, Input: aws.String(`{"input":"hello"}`)})
	require(t, err)
	result, err := api.DescribeExecution(ctx, &sfn.DescribeExecutionInput{ExecutionArn: run.ExecutionArn})
	require(t, err)
	var output map[string]string
	require(t, json.Unmarshal([]byte(aws.ToString(result.Output)), &output))
	if result.Status != "SUCCEEDED" || result.StopDate == nil || output["input"] != "hello" {
		t.Fatal("execution mismatch")
	}
}

func TestS3Vectors(t *testing.T) {
	api := s3vectors.NewFromConfig(config(t, "/s3vectors"))
	ctx := t.Context()
	bucket, index := aws.String("sample"), aws.String("vectors")
	_, err := api.CreateVectorBucket(ctx, &s3vectors.CreateVectorBucketInput{VectorBucketName: bucket})
	require(t, err)
	_, err = api.CreateIndex(ctx, &s3vectors.CreateIndexInput{VectorBucketName: bucket, IndexName: index, Dimension: aws.Int32(2), DistanceMetric: "cosine", DataType: "float32"})
	require(t, err)
	v := &vectypes.VectorDataMemberFloat32{Value: []float32{0, 1}}
	_, err = api.PutVectors(ctx, &s3vectors.PutVectorsInput{VectorBucketName: bucket, IndexName: index, Vectors: []vectypes.PutInputVector{{Key: aws.String("v"), Data: v}}})
	require(t, err)
	result, err := api.QueryVectors(ctx, &s3vectors.QueryVectorsInput{VectorBucketName: bucket, IndexName: index, QueryVector: v, TopK: aws.Int32(1), ReturnDistance: true})
	require(t, err)
	if len(result.Vectors) != 1 || aws.ToString(result.Vectors[0].Key) != "v" || result.Vectors[0].Distance == nil || *result.Vectors[0].Distance != 0 {
		t.Fatal("vector mismatch")
	}
}
