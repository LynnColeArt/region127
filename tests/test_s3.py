"""Exercise S3 through the executable rather than the alternate Go router."""
import base64
import hashlib
from urllib.parse import quote
from xml.etree import ElementTree as ET
from support import Case


class S3(Case):
    def setUp(self):
        super().setUp()
        self.created, _ = self.request("PUT", "/samples")

    def doc(self, method, path, body=None, headers=None, status=200):
        _, data = self.request(method, path, body, headers, status)
        doc = ET.fromstring(data)
        for el in doc.iter():
            el.tag = el.tag.split("}")[-1]
        return doc

    def error(self, method, path, code, status=400, **opts):
        result = self.doc(method, path, status=status, **opts)
        self.assertEqual(result.findtext("Code"), code)
        self.assertTrue(result.findtext("RequestId"))
        self.assertTrue(result.findtext("Message"))
        self.assertTrue(result.findtext("Resource").startswith("/"))

    def test_region_configuration(self):
        for env, expected in (({"FLOCI_REGION": "us-west-2", "AWS_REGION": "eu-west-2"}, "us-west-2"),
                              ({"AWS_REGION": "eu-central-1"}, "eu-central-1")):
            with self.subTest(environment=env):
                # Each restart reuses the data directory, so durable buckets
                # from the previous region get their own name.
                region = env.get("FLOCI_REGION") or env.get("AWS_REGION")
                self.server.stop()
                self.server.env = env
                self.server.start()
                self.request("PUT", f"/regional-{region}")
                head, _ = self.request("HEAD", f"/regional-{region}")
                self.assertEqual(head.getheader("x-amz-bucket-region"), expected)
                self.assertEqual(self.doc("GET", f"/regional-{region}?location").text, expected)

    def test_bucket_subresources(self):
        self.assertEqual(self.created.getheader("location"), "/samples")
        head, _ = self.request("HEAD", "/samples")
        self.assertEqual(head.getheader("x-amz-bucket-region"), "us-east-1")
        self.error("PUT", "/samples", "BucketAlreadyExists", 409)
        for name in ("a", "bad.Name", "bad..name", "1.2.3.4", "bad-name-", "-name", "x" * 64):
            self.error("PUT", "/" + name, "InvalidBucketName")
        self.assertEqual(self.doc("GET", "/samples?location").tag, "LocationConstraint")
        self.assertEqual(self.doc("GET", "/samples?acl").findtext(".//Permission"), "FULL_CONTROL")
        for sub, code in (("cors", "NoSuchCORSConfiguration"), ("policy", "NoSuchBucketPolicy"),
                          ("lifecycle", "NoSuchLifecycleConfiguration"), ("website", "NoSuchWebsiteConfiguration"),
                          ("encryption", "ServerSideEncryptionConfigurationNotFoundError")):
            self.request("PUT", "/samples?" + sub, b"<Configuration/>")
            self.error("GET", "/samples?" + sub, code, 404)
            self.request("DELETE", "/samples?" + sub, status=204)
            self.request("HEAD", "/samples")
        self.error("PUT", "/samples?versioning", "MalformedXML", body=b"<broken>")
        self.request("PUT", "/samples?versioning", b"<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>")
        self.assertEqual(self.doc("GET", "/samples?versioning").findtext("Status"), "Enabled")

    def test_acknowledged_bucket_writes_do_not_replace_or_remove_the_bucket(self):
        self.request("PUT", "/samples/original", b"kept")
        for sub in ("logging", "replication", "requestPayment", "accelerate", "notification",
                    "analytics", "inventory", "metrics", "ownershipControls", "publicAccessBlock",
                    "intelligent-tiering", "object-lock"):
            with self.subTest(subresource=sub):
                self.error("PUT", "/missing?" + sub, "NoSuchBucket", 404)
                self.request("PUT", "/samples?" + sub, b"<Configuration/>")
                self.request("DELETE", "/samples?" + sub, status=204)
                self.assertEqual(self.request("GET", "/samples/original")[1], b"kept")

    def test_object_deletion_and_bucket_access(self):
        self.request("PUT", "/samples?acl", b"<AccessControlPolicy/>")
        self.request("PUT", "/samples/hello", b"bye")
        self.request("DELETE", "/samples/hello", status=204)
        self.request("DELETE", "/samples/hello", status=204)
        self.error("GET", "/samples/hello", "NoSuchKey", 404)
        self.request("DELETE", "/samples", status=204)
        self.request("HEAD", "/samples", status=404)
        self.error("GET", "/samples/hello", "NoSuchBucket", 404)

    def test_listing_pagination(self):
        for k in ("a&b", "b/x", "b/y", "c c", "d/e", "e"):
            self.request("PUT", "/samples/" + quote(k), k.encode(), {"x-amz-storage-class": "STANDARD_IA"})
        p = "/samples?list-type=2&delimiter=/&max-keys=2&fetch-owner=true"
        doc = self.doc("GET", p)
        self.assertEqual(doc.findtext("KeyCount"), "2")
        self.assertEqual(doc.findtext("Contents/Key"), "a&b")
        self.assertEqual(doc.findtext("Contents/StorageClass"), "STANDARD_IA")
        self.assertTrue(doc.findtext("Contents/LastModified").endswith("Z"))
        self.assertEqual(doc.findtext("Contents/Owner/ID"), "floci")
        self.assertEqual(doc.findtext("CommonPrefixes/Prefix"), "b/")
        self.assertEqual(doc.findtext("IsTruncated"), "true")
        token = doc.findtext("NextContinuationToken")
        self.assertTrue(token)
        doc = self.doc("GET", p + "&encoding-type=url&continuation-token=" + quote(token))
        self.assertEqual(doc.findtext("Contents/Key"), "c%20c")
        self.assertEqual(doc.findtext("CommonPrefixes/Prefix"), "d%2F")
        final = self.doc("GET", p + "&start-after=d%2F")
        self.assertEqual(final.findtext("IsTruncated"), "false")
        self.assertEqual(final.findtext("Contents/Key"), "e")
        v1 = self.doc("GET", "/samples?prefix=b&max-keys=1")
        self.assertEqual(v1.findtext("NextMarker"), "b/x")
        nxt = self.doc("GET", "/samples?prefix=b&marker=b/x")
        self.assertEqual(nxt.findtext("Contents/Key"), "b/y")
        self.assertEqual(self.doc("GET", "/samples?list-type=2&max-keys=0").findtext("KeyCount"), "0")
        self.error("GET", "/samples?max-keys=-1", "InvalidArgument")

    def test_conditional_reads_and_metadata(self):
        path = "/samples/read"
        data = b"hello world"
        h = {"Content-Type": "text/plain", "Content-Language": "en", "Cache-Control": "private",
             "Content-Disposition": "inline", "x-amz-meta-Title": "Book", "x-amz-storage-class": "STANDARD_IA",
             "Content-MD5": base64.b64encode(hashlib.md5(data).digest()).decode()}
        put, _ = self.request("PUT", path, data, h)
        etag = put.getheader("ETag")
        self.assertEqual(etag, '"' + hashlib.md5(data).hexdigest() + '"')
        self.error("PUT", path, "BadDigest", body=b"changed", headers=h)
        head, body = self.request("HEAD", path)
        self.assertFalse(body)
        for k, v in h.items():
            if k != "Content-MD5":
                self.assertEqual(head.getheader(k), v, k)
        self.assertEqual(head.getheader("Content-Length"), str(len(data)))
        self.assertEqual(head.getheader("Accept-Ranges"), "bytes")
        self.assertTrue(head.getheader("Last-Modified").endswith("GMT"))
        override, result = self.request("GET", path + "?response-content-type=text%2Fcsv&response-cache-control=no-cache")
        self.assertEqual(result, data)
        self.assertEqual(override.getheader("Content-Type"), "text/csv")
        self.assertEqual(override.getheader("Cache-Control"), "no-cache")
        self.request("GET", path, headers={"If-Match": '"bad", ' + etag})
        self.request("GET", path, headers={"If-None-Match": '"bad", ' + etag}, status=304)
        self.error("GET", path, "PreconditionFailed", 412, headers={"If-Match": '"bad"'})
        self.error("GET", path, "PreconditionFailed", 412,
                   headers={"If-Unmodified-Since": "Thu, 01 Jan 1970 00:00:00 GMT"})
        self.request("GET", path, headers={"If-Modified-Since": "Sat, 01 Jan 2050 00:00:00 GMT"}, status=304)
        for spec, expected in [("bytes=0-2", b"hel"), ("bytes=-5", b"world"), ("bytes=3-", b"lo world"),
                               ("bytes=2-100", b"llo world")]:
            res, body = self.request("GET", path, headers={"Range": spec}, status=206)
            self.assertEqual(body, expected)
            self.assertTrue(res.getheader("content-range").endswith("/11"))
        self.assertEqual(self.request("GET", path, headers={"Range": "bytes=0-2,8-10"})[1], data)
        self.error("GET", path, "InvalidRange", 416, headers={"Range": "bytes=11-"})

    def test_empty_overrides_range_bounds_and_copy_source(self):
        source, dst = "/samples/one", "/samples/two"
        self.request("PUT", source, b"hello", {"Cache-Control": "max-age=50", "X-Amz-Tagging": "note=keep"})
        response, data = self.request("GET", source + "?response-cache-control=")
        self.assertEqual(response.getheader("Cache-Control"), "max-age=50")
        self.assertEqual(data, b"hello")
        for spec in ("bytes=1-9999999999999999999", "bytes=1_0-", "bytes=-1_0"):
            self.assertEqual(self.request("GET", source, headers={"Range": spec})[1], b"hello")
        for path in ("bucket-only", "samples/", "//samples/one"):
            self.error("PUT", dst, "InvalidArgument", headers={"X-Amz-Copy-Source": path})
        self.error("GET", dst, "NoSuchKey", 404)
        self.request("PUT", dst, headers={"X-Amz-Copy-Source": source, "X-Amz-Tagging-Directive": "REPLACE"})
        self.assertEqual(self.doc("GET", dst + "?tagging").findtext(".//Value"), "keep")

    def test_acl_copy_and_tags(self):
        src = "/samples/a%20b"
        dst = "/samples/copy"
        self.request("PUT", src, b"text", {"X-Amz-Tagging": "b=fish%26chips&a=a+b", "X-Amz-Meta-Data": "yes"})
        self.request("PUT", src + "?acl", b"<AccessControlPolicy/>")
        self.assertEqual(self.doc("GET", src + "?acl").findtext(".//Permission"), "FULL_CONTROL")
        headers = {"X-Amz-Copy-Source": src + "?versionId=1"}
        self.error("PUT", src, "InvalidRequest", headers=headers)
        self.error("PUT", dst, "InvalidArgument", headers=dict(headers, **{"x-amz-metadata-directive": "bad"}))
        self.assertEqual(self.doc("PUT", dst, headers=headers).tag, "CopyObjectResult")
        self.assertEqual(self.request("HEAD", dst)[0].getheader("x-amz-meta-data"), "yes")
        tags = self.doc("GET", dst + "?tagging")
        self.assertEqual([t.text for t in tags.findall(".//Value")], ["a b", "fish&chips"])
        headers.update({"x-amz-metadata-directive": "REPLACE", "Content-Type": "text/html"})
        self.request("PUT", dst, headers=headers)
        head, data = self.request("GET", dst)
        self.assertEqual(data, b"text")
        self.assertEqual(head.getheader("Content-Type"), "text/html")
        self.assertIsNone(head.getheader("x-amz-meta-data"))
        for p in ("/samples?tagging", dst + "?tagging"):
            self.request("PUT", p, b"<Tagging><TagSet><Tag><Key>a</Key><Value>&lt;text&gt;</Value></Tag></TagSet></Tagging>")
            self.assertEqual(self.doc("GET", p).findtext(".//Value"), "<text>")
            self.request("DELETE", p, status=204)
            self.error("GET", p, "NoSuchTagSet", 404)

    def test_streaming_and_bulk_delete(self):
        payload = b"5;chunk-signature=fake\r\nhello\r\n3\r\n123\r\n0\r\n\r\n"
        self.request("PUT", "/samples/a%26b", payload, {"Content-Encoding": "aws-chunked", "x-amz-decoded-content-length": "8"})
        res, body = self.request("GET", "/samples/a%26b")
        self.assertEqual(body, b"hello123")
        self.assertIsNone(res.getheader("Content-Encoding"))
        self.request("PUT", "/samples/a", b"x")
        self.error("DELETE", "/samples", "BucketNotEmpty", 409)
        self.error("POST", "/samples?delete", "MalformedXML", body=b"<Delete/>")
        result = self.doc("POST", "/samples?delete", b"<Delete><Object><Key>a&amp;b</Key></Object>"
                          b"<Object><Key>missing</Key></Object></Delete>")
        self.assertEqual([k.text for k in result.findall("Deleted/Key")], ["a&b", "missing"])
        self.error("GET", "/samples/a%26b", "NoSuchKey", 404)
        result = self.doc("POST", "/samples?delete", b"<Delete><Object><Key>a</Key></Object><Quiet>true</Quiet></Delete>")
        self.assertIsNone(result.find("Deleted"))
        self.request("DELETE", "/samples", status=204)

    def start_upload(self, name, **headers):
        path = "/samples/" + name
        doc = self.doc("POST", path + "?uploads", b"", headers)
        self.assertEqual(doc.findtext("Key"), name)
        self.assertEqual(doc.findtext("Bucket"), "samples")
        return path + "?uploadId=" + quote(doc.findtext("UploadId"))

    def test_multipart_retries_and_part_selection(self):
        self.request("PUT", "/samples/source", b"0123456789")
        path = self.start_upload("file", **{"Content-Type": "text/plain", "x-amz-meta-note": "test"})
        self.error("PUT", path, "InvalidArgument", body=b"ignored")
        self.error("PUT", path + "&partNumber=10001", "InvalidArgument", body=b"ignored")
        part, _ = self.request("PUT", path + "&partNumber=1", b"abc")
        etag1 = part.getheader("etag")
        copy_headers = {"X-Amz-Copy-Source": "/samples/source", "x-amz-copy-source-range": "bytes=1-4"}
        for spec in ("bytes=11-", "p=1-3", "bytes=1-3,4-5"):
            self.error("PUT", path + "&partNumber=2", "InvalidRange",
                       headers={**copy_headers, "x-amz-copy-source-range": spec})
        self.assertEqual([x.findtext("PartNumber") for x in self.doc("GET", path).findall("Part")], ["1"])
        cp = self.doc("PUT", path + "&partNumber=2", headers=copy_headers)
        self.assertEqual(cp.tag, "CopyPartResult")
        etag2 = cp.findtext("ETag")
        one = self.doc("GET", path + "&max-parts=1")
        self.assertEqual(one.findtext("IsTruncated"), "true")
        self.assertEqual(one.findtext("NextPartNumberMarker"), "1")
        self.assertEqual(one.findtext("Part/ETag"), etag1)
        two = self.doc("GET", path + "&part-number-marker=1")
        self.assertEqual(two.findtext("Part/ETag"), etag2)
        self.assertEqual(two.findtext("Part/Size"), "4")

        def complete(*parts):
            return ("<CompleteMultipartUpload>" + "".join(
                f"<Part><PartNumber>{n}</PartNumber><ETag>{e}</ETag></Part>" for n, e in parts
            ) + "</CompleteMultipartUpload>").encode()
        self.error("POST", path, "MalformedXML", body=complete())
        self.error("POST", path, "InvalidPart", body=complete((1, "wrong")))
        self.error("POST", path, "InvalidPartOrder", body=complete((2, etag2), (1, etag1)))
        self.error("GET", "/samples/file", "NoSuchKey", 404)
        done = self.doc("POST", path, body=complete((1, etag1), (2, etag2)))
        digests = hashlib.md5(b"abc").digest() + hashlib.md5(b"1234").digest()
        expected = '"' + hashlib.md5(digests).hexdigest() + '-2"'
        self.assertEqual(done.findtext("ETag"), expected)
        self.assertEqual(done.findtext("Key"), "file")
        self.assertTrue(done.findtext("Location").endswith("/samples/file"))
        self.error("GET", path, "NoSuchUpload", 404)
        h, data = self.request("GET", "/samples/file")
        self.assertEqual(data, b"abc1234")
        self.assertEqual(h.getheader("content-type"), "text/plain")
        self.assertEqual(h.getheader("x-amz-meta-note"), "test")
        self.assertEqual(h.getheader("ETag"), expected)
        h, data = self.request("GET", "/samples/file?partNumber=2", status=206)
        self.assertEqual(data, b"1234")
        self.assertEqual(h.getheader("x-amz-mp-parts-count"), "2")
        self.assertEqual(h.getheader("content-range"), "bytes 3-6/7")
        self.error("GET", "/samples/file?partNumber=3", "InvalidPartNumber", 416)
        self.assertEqual(self.request("GET", "/samples/file?partNumber=")[1], b"abc1234")
        self.request("PUT", "/samples/flat", headers={"X-Amz-Copy-Source": "/samples/file"})
        self.assertEqual(self.request("GET", "/samples/flat?partNumber=1")[1], b"abc1234")

    def test_upload_pagination_and_abort(self):
        empty = self.doc("GET", "/samples?uploads")
        self.assertEqual(empty.findtext("NextKeyMarker"), "")
        self.assertEqual(empty.findtext("NextUploadIdMarker"), "")
        self.assertIsNone(empty.find("Prefix"))
        uploads = [self.start_upload(k) for k in ("a", "a", "b", "c/d")]
        self.error("DELETE", "/samples", "BucketNotEmpty", 409)
        path = "/samples?uploads&max-uploads=1&delimiter=/"
        ids = []
        for _ in range(3):
            doc = self.doc("GET", path)
            self.assertEqual(doc.findtext("IsTruncated"), "true")
            ids.append(doc.findtext("Upload/UploadId"))
            path = ("/samples?uploads&max-uploads=1&delimiter=/&key-marker=" + quote(doc.findtext("NextKeyMarker"))
                    + "&upload-id-marker=" + quote(doc.findtext("NextUploadIdMarker")))
        self.assertEqual(len(set(ids)), 3)
        last = self.doc("GET", path)
        self.assertEqual(last.findtext("CommonPrefixes/Prefix"), "c/")
        self.assertEqual(last.findtext("IsTruncated"), "false")
        for url in uploads:
            self.request("DELETE", url, status=204)
        self.request("DELETE", "/samples", status=204)
