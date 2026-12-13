from support import Case


class Vectors(Case):
    service = "s3vectors"
    bucket = {"vectorBucketName": "sample-bucket"}
    index = dict(bucket, indexName="main")

    def prepare(self, metric="cosine"):
        self.call("CreateVectorBucket", **self.bucket)
        self.call("CreateVectorIndex", dimension=2, distanceMetric=metric, **self.index)
        self.call("PutVectors", vectors=[
            dict(key="z", data=[1, 0], metadata={"tag": "cat", "n": 1}),
            dict(key="a", data={"float32": [1, 0]}, metadata={"tag": "cat", "n": 3}),
            dict(key="b", data=[0, 1], metadata={"tag": "dog", "n": 2}),
            dict(key="zero", data=[0, 0])], **self.index)

    def test_lifecycle(self):
        self.fault("CreateVectorBucket", "ValidationException", vectorBucketName="-oops")
        self.fault("CreateVectorBucket", "ValidationException", encryptionConfiguration={"sseAlgorithm": "other"}, **self.bucket)
        arn = "arn:aws:s3vectors:us-east-1:123456789012:bucket/sample-bucket"
        created = self.call("CreateVectorBucket", encryptionConfiguration={"sseAlgorithm": "AES256"}, **self.bucket)
        self.assertEqual(created["vectorBucketArn"], arn)
        bucket = self.call("GetVectorBucket", **self.bucket)["vectorBucket"]
        self.assertEqual(bucket["encryptionConfiguration"], {"sseAlgorithm": "AES256"})
        self.assertEqual(self.call("ListVectorBuckets", prefix="sam")["vectorBuckets"][0]["region"], "us-east-1")
        self.fault("CreateVectorBucket", "ConflictException", 409, **self.bucket)
        self.fault("CreateVectorIndex", "ValidationException", dimension=4097, **self.index)
        created = self.call("CreateVectorIndex", dimension=3, nonfilterableMetadataKeys=["source"], **self.index)
        self.assertEqual(created["indexArn"], arn + "/index/main")
        index = self.call("GetVectorIndex", **self.index)["index"]
        self.assertEqual(index["nonfilterableMetadataKeys"], ["source"])
        self.assertEqual(index["distanceMetric"], "cosine")
        self.assertEqual(index["dataType"], "float32")
        self.assertEqual(self.call("ListVectorIndexes", **self.bucket)["vectorIndexes"], [index])
        self.fault("DeleteVectorBucket", "ConflictException", 409, **self.bucket)
        self.call("DeleteVectorIndex", **self.index)
        self.fault("GetVectorIndex", "ResourceNotFoundException", 404, **self.index)
        self.call("DeleteVectorBucket", **self.bucket)
        self.fault("GetVectorBucket", "ResourceNotFoundException", 404, **self.bucket)

    def test_validation_order(self):
        # Missing bucket or index must not mask an invalid create or search.
        for kwargs in ({"indexName": "-bad", "dimension": 2}, {"dataType": "double", "dimension": 2},
                       {"distanceMetric": "bad", "dimension": 2}, {}):
            self.fault("CreateVectorIndex", "ValidationException", **{**self.index, **kwargs})
        self.fault("SearchVectors", "ValidationException", queryVector=[1, 2], topK=0, **self.index)
        self.prepare()
        self.fault("CreateVectorIndex", "ConflictException", 409, dimension=2, **self.index)
        self.fault("CreateVectorBucket", "ValidationException", encryptionConfiguration={"sseAlgorithm": "other"}, **self.bucket)
        self.fault("GetVectorIndex", "ResourceNotFoundException", 404, **self.bucket)
        self.fault("PutVectors", "ValidationException", vectors=[dict(key="", data=[1, 0])], **self.index)
        self.fault("PutVectors", "ValidationException", vectors=[dict(key="v", data=[])], **self.index)
        for params in ({"segmentCount": 0}, {"segmentCount": 33}, {"segmentCount": 2}):
            self.fault("ListVectors", "ValidationException", **self.index, **params)

    def test_projection_and_batch_rollback(self):
        self.prepare()
        self.fault("PutVectors", "ValidationException", vectors=[dict(key="a", data=[2, 3]),
                                                                dict(key="invalid", data=[9])], **self.index)
        res = self.call("GetVectors", keys=["a", "absent"], returnData=True, returnMetadata=False, **self.index)
        self.assertEqual(res["vectors"], [{"key": "a", "data": {"float32": [1, 0]}}])
        res = self.call("GetVectors", keys=["a"], **self.index)
        self.assertEqual(res["vectors"], [dict(key="a", metadata={"tag": "cat", "n": 3})])
        self.call("DeleteVectors", keys=["a", "absent"], **self.index)
        self.assertEqual(self.call("ListVectors", **self.index)["vectors"],
                         [dict(key=k) for k in ("b", "z", "zero")])
        segments = [self.call("ListVectors", segmentIndex=i, segmentCount=3, **self.index)["vectors"]
                    for i in range(3)]
        self.assertEqual(sorted(item["key"] for group in segments for item in group), ["b", "z", "zero"])
        self.fault("ListVectors", "ValidationException", segmentCount=3, segmentIndex=3, **self.index)

    def test_filter_and_rank(self):
        self.prepare()
        def search(**fields):
            return self.call("SearchVectors", queryVector=[1, 0], **self.index, **fields)
        self.assertEqual(search()["distances"], [0, 0, 1, 1])
        self.assertEqual(search(topK=2, returnMetadata=False, returnDistance=False),
                         {"vectors": [dict(key="a"), dict(key="z")]})
        result = search(filter={"bool": {"must": [{"prefix": {"tag": "ca"}}, {"exists": {"field": "n"}}],
                                         "filter": {"terms": {"n": [1, 2, 3]}},
                                         "should": [{"match": {"tag": "cat"}}, {"term": {"tag": "unknown"}}],
                                         "must_not": {"range": {"n": {"gt": 2}}}}})
        self.assertEqual(result, {"distances": [0], "vectors": [dict(key="z", metadata={"tag": "cat", "n": 1})]})
        self.assertEqual(search(filter={"tag": "missing"}), {"distances": [], "vectors": []})
        self.fault("SearchVectors", "ValidationException", queryVector=[0], **self.index)

    def test_decode_before_lookup_and_rollback(self):
        for op, fields in [
            ("CreateVectorBucket", {"vectorBucketName": 3}),
            ("CreateVectorBucket", {"tags": {"color": 7}}),
            ("CreateVectorBucket", {"encryptionConfiguration": {"sseAlgorithm": 123}}),
            ("CreateVectorIndex", {"dimension": 2.5}),
            ("GetVectors", {"keys": [1]}), ("ListVectors", {"maxResults": "2"}),
            ("GetVectors", {"returnData": 1}), ("SearchVectors", {"topK": 2.5}),
            ("QueryVectors", {"topK": "2"}), ("PutVectors", {"vectors": [3]}),
            ("PutVectors", {"vectors": [{"key": "bad", "metadata": []}]}),
        ]:
            err = self.fault(op, "ValidationException", **fields)
            self.assertIn("cannot unmarshal", err["message"])
        self.prepare()
        args = dict(self.index, queryVector={"float32": [1, 0]}, returnDistance=True)
        result = self.call("QueryVectors", **args, topK=None)
        self.assertEqual(len(result["distances"]), 4)
        self.assertNotIn("distance", result["vectors"][0])
        for wrong in ({"wrong": [0, 0]}, [0, "not a coordinate"], [1e100, 1]):
            self.fault("PutVectors", "ValidationException", vectors=[
                dict(key="b", data=[2, 2]), dict(key="other", data=wrong)], **self.index)
            self.fault("SearchVectors", "ValidationException", queryVector=wrong, **self.index)
        result = self.call("GetVectors", keys=["b", "other"], returnData=True, **self.index)
        self.assertEqual([item["data"] for item in result["vectors"]], [{"float32": [0, 1]}])

    def test_euclidean_alias(self):
        self.prepare("euclidean")
        result = self.call("QueryVectors", queryVector={"float32": [3, 4]}, topK=4, **self.index)
        self.assertAlmostEqual(result["distances"][-1], 5)
        self.assertEqual(result["vectors"][0]["key"], "b")

    def test_ranked_selection_with_ties_and_replacements(self):
        import math
        import random
        rng = random.Random(131)
        self.call("CreateVectorBucket", **self.bucket)
        self.call("CreateVectorIndex", dimension=2, distanceMetric="euclidean", **self.index)
        points = {f"item-{n:02d}": [rng.randrange(-3, 4), rng.randrange(-3, 4)] for n in range(64)}

        def put(names):
            vectors = [dict(key=name, data=points[name], metadata={"group": int(name[-1]) % 2})
                       for name in names]
            self.call("PutVectors", vectors=vectors, **self.index)

        put(points)
        points["item-04"] = [2, -3]
        put(["item-04"])
        del points["item-32"]
        self.call("DeleteVectors", keys=["item-32"], **self.index)
        for k in (1, 5, 16, 80):
            for group in (None, 0):
                rows = sorted((math.dist([2, -3], point), key) for key, point in points.items()
                              if group is None or int(key[-1]) % 2 == group)[:k]
                opts = {} if group is None else {"filter": {"term": {"group": group}}}
                result = self.call("SearchVectors", queryVector=[2, -3], topK=k, **self.index, **opts)
                self.assertEqual([v["key"] for v in result["vectors"]], [key for _, key in rows])
                self.assertEqual(len(result["distances"]), len(rows))
                for (expected, _), got in zip(rows, result["distances"]):
                    self.assertAlmostEqual(expected, got, places=5)
