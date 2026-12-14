// Copied into internal/sigv4 in a temporary archive. No network is used.
package sigv4

import (
	"encoding/json"
	"net/http"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"
)

type fixtureHeader struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

type requestTemplate struct {
	Method, Service, Path, Query, Body string
}

func TestRegion127Signatures(t *testing.T) {
	out, err := os.Create(os.Getenv("REGION127_SIGNATURE_CASES"))
	if err != nil {
		t.Fatal(err)
	}
	enc := json.NewEncoder(out)
	now := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	const host = "127.0.0.1:9000"
	for _, req := range []requestTemplate{
		{"PUT", "s3", "books", "", ""},
		{"PUT", "s3", "books/古本//a+b %?#", "", "title\x00café"},
		{"GET", "s3", "books", "z&prefix=a%2Fb&prefix=a%20b&prefix=+&limit=2", ""},
		{"DELETE", "s3", "books/a-_.~", "versionId=first%3Dlast", ""},
		{"HEAD", "s3", "books/space here", "tagging&k=a%26b&k=", ""},
		{"POST", "dynamodb", "ddb/", "", `{"TableName":"books"}`},
		{"POST", "sqs", "sqs/books", "", "Action=ReceiveMessage"},
		{"POST", "kinesis", "kinesis/", "", `{"StreamName":"books"}`},
	} {
		for _, region := range []string{"us-east-1", "eu-west-2"} {
			creds := Credentials{AccessKeyID: "fixture", SecretAccessKey: "local-test", Region: region, Service: req.Service}
			for _, headers := range [][]fixtureHeader{
				nil,
				{{"Content-Type", ""}, {"X-Amz-Meta-Empty", "  "}},
				{{"Content-Type", "application/octet-stream"}, {"Accept", "*/*"}},
				{{"Content-Type", "text/plain"}, {"X-Amz-Meta-a", " one   two "}, {"x-amz-meta-A", "three"}, {"X-Amz-Meta-z", "last"}},
			} {
				for _, unsigned := range []bool{false, true} {
					r, err := http.NewRequest(req.Method, "http://"+host, strings.NewReader(req.Body))
					if err != nil {
						t.Fatal(err)
					}
					r.URL = &url.URL{Scheme: "http", Host: host, Path: "/" + req.Path, RawQuery: req.Query}
					input := append([]fixtureHeader{{"Host", host}}, headers...)
					if unsigned {
						input = append(input, fixtureHeader{"X-Amz-Content-Sha256", "UNSIGNED-PAYLOAD"})
					}
					for _, h := range input[1:] {
						r.Header.Add(h.Name, h.Value)
					}
					if err = SignRequest(r, creds, now); err != nil {
						t.Fatal(err)
					}
					if err = Verify(r, creds); err != nil {
						t.Fatal(err)
					}
					c, err := Build(r, r.Header.Get("X-Amz-Content-Sha256"), DefaultSignedHeaderNames(r))
					if err != nil {
						t.Fatal(err)
					}
					err = enc.Encode(struct {
						requestTemplate
						Headers                                            []fixtureHeader
						Region, Date, Payload, Signed, Text, Authorization string
					}{req, input, region, r.Header.Get("X-Amz-Date"), c.Payload, c.Signed, c.Text, r.Header.Get("Authorization")})
					if err != nil {
						t.Fatal(err)
					}
				}
			}
		}
	}
	if err = out.Close(); err != nil {
		t.Fatal(err)
	}
}
