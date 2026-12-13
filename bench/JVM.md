# Original six-round JVM comparison

December 13, 2026 on Linux x86-64, AMD Ryzen 5 5600X, six cores and twelve hardware threads.

This first series used [Flocigo `2eb62ee`](https://github.com/LynnColeArt/flocigo/tree/2eb62ee5a431f1f70d9e396943ccca71ad84b13b), [Floci `27d72f1`](https://github.com/floci-io/floci/tree/27d72f119c377bf716e0bcae5c0bdf304236737d) and Flocizig `b4d7d22296764ebf1d6c92a4d26738bb2b39a574`. It predates the additional native Java comparison in the [main report](../BENCHMARKS.md).

**Zig led Go in 26 of 26 median throughput comparisons and Java in 23 of 24.** The eight-client DynamoDB query was the exception. Java delivered 15,254 operations/s and Zig 14,737. The rankings varied across rounds. Zig led Go in all six rounds for nine cases and Java in all six for 22. A difference of a few percent is a weak signal on this shared host.

| Build | Artifact bytes | Median startup | Initial RSS | Final RSS | Peak RSS | Host busy range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Zig ReleaseSafe | 1,432,360 | 2.17 ms | 2.17 MiB | 6.18 MiB | 6.32 MiB | 66.51–94.56% |
| Go, stripped | 9,945,250 | 3.25 ms | 9.35 MiB | 69.89 MiB | 89.21 MiB | 63.98–93.97% |
| Java JVM, Quarkus package | 86,537,789 | 2,567.24 ms | 295.78 MiB | 600.58 MiB | 639.64 MiB | 69.96–95.51% |

The JVM package count excludes the JVM. Each resident memory value is the median of the six corresponding process readings. The medians for throughput and latency are also computed separately. The figures include periods with high background CPU load.

![Throughput ratios and ranges from six rounds](jvm.svg)

## Results

The [456 raw measurements](results-jvm.csv) cover 5,472,000 timed operations across 6,336,000 timed HTTP requests. Each cell shows median operations per second followed by median p50 and p95 latency in microseconds. The table uses a ratio of throughput medians. The graphic also shows the range of individual round ratios.

| Operation | Clients | Zig | Go | Java JVM | Zig / Go | Zig / Java JVM |
|---|---:|---:|---:|---:|---:|---:|
| S3.GET-1KiB | 1 | 13,923 (67.1 / 100.7) | 9,576 (96.4 / 155.0) | 5,044 (172.6 / 466.4) | 1.45× | 2.76× |
| S3.GET-1KiB | 8 | 50,639 (103.4 / 412.6) | 36,043 (177.6 / 549.2) | 12,401 (417.2 / 1998.5) | 1.40× | 4.08× |
| S3.PUT-1KiB | 1 | 13,959 (67.2 / 99.0) | 9,311 (98.2 / 154.1) | 4,193 (202.4 / 404.6) | 1.50× | 3.33× |
| S3.PUT-1KiB | 8 | 47,027 (120.4 / 522.7) | 27,104 (206.3 / 743.0) | 13,215 (436.5 / 1551.2) | 1.74× | 3.56× |
| S3.GET-64KiB | 1 | 9,480 (100.4 / 148.6) | 8,035 (114.5 / 184.2) | 4,983 (181.5 / 278.3) | 1.18× | 1.90× |
| S3.GET-64KiB | 8 | 30,954 (169.7 / 662.6) | 23,259 (246.8 / 890.0) | 15,185 (350.0 / 1384.2) | 1.33× | 2.04× |
| DDB.GetItem-hot | 1 | 11,944 (76.7 / 115.8) | 7,856 (112.9 / 182.3) | 5,138 (173.2 / 285.6) | 1.52× | 2.32× |
| DDB.GetItem-hot | 8 | 54,542 (107.9 / 323.8) | 30,923 (200.5 / 567.3) | 21,315 (307.0 / 749.0) | 1.76× | 2.56× |
| DDB.GetItem-128 | 1 | 12,005 (78.7 / 113.2) | 8,447 (110.3 / 162.3) | 4,657 (187.6 / 311.4) | 1.42× | 2.58× |
| DDB.GetItem-128 | 8 | 46,921 (114.2 / 413.8) | 30,299 (198.9 / 617.3) | 16,441 (360.3 / 1107.1) | 1.55× | 2.85× |
| DDB.PutItem-128 | 1 | 12,612 (75.7 / 109.2) | 8,187 (112.8 / 168.4) | 5,493 (169.2 / 242.3) | 1.54× | 2.30× |
| DDB.PutItem-128 | 8 | 45,282 (132.6 / 408.3) | 30,921 (198.6 / 594.1) | 17,522 (352.7 / 1116.6) | 1.46× | 2.58× |
| DDB.Query-8 | 1 | 4,857 (196.3 / 274.0) | 1,903 (516.8 / 766.7) | 4,544 (200.6 / 303.9) | 2.55× | 1.07× |
| DDB.Query-8 | 8 | 14,737 (369.9 / 1409.9) | 2,953 (2525.2 / 3987.7) | 15,254 (391.0 / 1194.7) | 4.99× | 0.97× |
| Events.Pattern | 1 | 10,487 (86.6 / 132.7) | 7,379 (123.4 / 193.1) | 5,113 (179.0 / 272.1) | 1.42× | 2.05× |
| Events.Pattern | 8 | 34,091 (144.9 / 725.3) | 21,060 (270.7 / 1028.1) | 17,585 (346.3 / 1013.6) | 1.62× | 1.94× |
| Kinesis.Describe | 1 | 12,231 (77.6 / 112.5) | 7,734 (117.3 / 185.0) | 3,896 (220.4 / 663.9) | 1.58× | 3.14× |
| Kinesis.Describe | 8 | 46,279 (119.3 / 444.9) | 29,233 (210.6 / 665.4) | 12,456 (500.5 / 1929.6) | 1.58× | 3.72× |
| States.Describe | 1 | 10,502 (88.1 / 126.8) | 2,225 (281.6 / 1038.7) | 3,686 (219.8 / 564.7) | 4.72× | 2.85× |
| States.Describe | 8 | 40,027 (132.2 / 518.5) | 7,905 (777.2 / 2492.7) | 10,845 (491.6 / 2333.7) | 5.06× | 3.69× |
| Lambda.GetFunction | 1 | 12,291 (77.0 / 112.1) | 8,874 (103.5 / 158.2) | 4,529 (192.9 / 437.1) | 1.39× | 2.71× |
| Lambda.GetFunction | 8 | 51,194 (115.9 / 354.2) | 33,585 (186.8 / 556.1) | 13,847 (511.3 / 2226.9) | 1.52× | 3.70× |
| SQS.Cycle | 1 | 3,304 (286.8 / 420.7) | 2,556 (362.3 / 545.0) | 1,087 (708.2 / 3595.6) | 1.29× | 3.04× |
| SQS.Cycle | 8 | 9,577 (681.2 / 1790.8) | 6,446 (978.4 / 2847.2) | 3,880 (1579.7 / 5944.7) | 1.49× | 2.47× |
| Vectors.Search-64 | 1 | 10,093 (93.9 / 131.6) | 6,723 (135.6 / 206.3) | — | 1.50× | — |
| Vectors.Search-64 | 8 | 35,835 (151.9 / 574.1) | 24,553 (255.6 / 723.6) | — | 1.46× | — |

## Method and data checks

Each round launched all three servers one at a time, rotating the first server between Zig, Go and Java. Each server ran each workload with 24,000 untimed operations, followed by 12,000 timed operations for each client count. The client-count order alternated each round. Each server went first twice. See [the main methodology](../BENCHMARKS.md#what-the-workloads-measure) for the fixtures and environment.

The timing driver finished all 18 processes. An edit to the enclosing shell script interrupted its final export. The file written by the running Python driver was preserved in full. Both the original and the updated validation scripts accepted those same 456 records. No rows were reconstructed or removed.

From the repository root, verify these data and regenerate the chart with the following commands.

```sh
python3 bench/summary.py bench/results-jvm.csv 6
python3 bench/chart.py bench/results-jvm.csv 6 > /tmp/flocizig-jvm.svg
```
