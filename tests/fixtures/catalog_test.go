// This test is copied into internal/errmap in a temporary archive of Flocigo.
// Its output is consumed by the Zig library tests, never the HTTP server.
package errmap

import (
	"encoding/json"
	"os"
	"testing"
)

func TestRegion127Catalog(t *testing.T) {
	file, err := os.Create(os.Getenv("REGION127_ERROR_CASES"))
	if err != nil {
		t.Fatal(err)
	}
	enc := json.NewEncoder(file)
	for _, def := range append(catalog[:len(catalog):len(catalog)], Def{Code: "CustomFault"}, Def{Code: "vendor#Fault"}) {
		for _, custom := range []bool{false, true} {
			e := New(def.Code, "")
			if custom {
				e.Status = 502
				e.Message = "operand <A&B> \"test\"\nnext"
				e.Extra = []byte("{\"CancellationReasons\":[{\"Code\":\"None\"}]}")
				e.With("Condition", "Match").With("BucketName", "bucket").With("Key", "x&y")
			}
			for _, item := range []struct {
				family string
				out    Out
			}{
				{"s3", S3(e, "request", "host")}, {"ddb", DDB(e, "request")}, {"sqs", SQS(e, "request")},
			} {
				family, out := item.family, item.out
				err := enc.Encode(map[string]any{"code": def.Code, "family": family, "custom": custom,
					"status": out.Status, "body": string(out.Body), "headers": out.Header})
				if err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
}
