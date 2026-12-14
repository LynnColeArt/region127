# Original six-round JVM comparison

December 13, 2026 on Linux x86-64, AMD Ryzen 5 5600X, six cores and twelve hardware threads.

This first series used [Flocigo](https://github.com/LynnColeArt/flocigo) at [local revision `2eb62ee`](../README.md#compare-with-flocigo), [Floci `27d72f1`](https://github.com/floci-io/floci/tree/27d72f119c377bf716e0bcae5c0bdf304236737d) and the pre-rename build of Region 127 at `b4d7d22296764ebf1d6c92a4d26738bb2b39a574`. It predates the additional native Java comparison in the [main report](../BENCHMARKS.md).

**Zig led Go in 26 of 26 median throughput comparisons and Java in 23 of 24.** The eight-client DynamoDB query was the exception. Java delivered 15,254 operations/s and Zig 14,737. The rankings varied across rounds. Zig led Go in all six rounds for nine cases and Java in all six for 22. A difference of a few percent is a weak signal on this shared host.

| Build | Bytes | MiB | First successful request | Initial RSS | Final RSS | Peak RSS | Host busy range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Zig | 1,432,360 | 1.37 | 2.17 ms | 2.17 MiB | 6.18 MiB | 6.32 MiB | 66.51–94.56% |
| Go | 9,945,250 | 9.48 | 3.25 ms | 9.35 MiB | 69.89 MiB | 89.21 MiB | 63.98–93.97% |
| Java JVM | 86,537,789 | 82.53 | 2,567.24 ms | 295.78 MiB | 600.58 MiB | 639.64 MiB | 69.96–95.51% |

| Compared with | Higher median throughput | Led every round | Faster paired runs | Lower p50 | Lower p95 | Lower p99 | Throughput ratio range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Go | 26/26 | 9/26 | 137/156 | 26/26 | 26/26 | 26/26 | 1.18–5.06× |
| Java JVM | 23/24 | 22/24 | 141/144 | 24/24 | 23/24 | 23/24 | 0.97–4.08× |

The JVM package count excludes the JVM. Each resident memory value is the median of the six corresponding process readings. The medians for throughput and latency are also computed separately. The figures include periods with high background CPU load.

![Throughput ratios and ranges from six rounds](jvm.svg)

## Results

The [456 raw measurements](results-jvm.csv) cover 5,472,000 timed operations across 6,336,000 timed HTTP requests. Each cell shows median operations per second followed by median p50 and p95 latency in microseconds. The table uses a ratio of throughput medians. The graphic also shows the range of individual round ratios.

| Operation | Clients | Zig | Go | Java JVM | Zig / Go | Zig / Java JVM |
|---|---:|---:|---:|---:|---:|---:|
| S3.GET-1KiB | 1 | 13,923 (67.13 / 100.65) | 9,576 (96.45 / 154.97) | 5,044 (172.57 / 466.39) | 1.45× | 2.76× |
| S3.GET-1KiB | 8 | 50,639 (103.36 / 412.57) | 36,043 (177.60 / 549.24) | 12,401 (417.24 / 1,998.46) | 1.40× | 4.08× |
| S3.PUT-1KiB | 1 | 13,959 (67.22 / 99.01) | 9,311 (98.24 / 154.11) | 4,193 (202.39 / 404.64) | 1.50× | 3.33× |
| S3.PUT-1KiB | 8 | 47,027 (120.42 / 522.71) | 27,104 (206.26 / 743.05) | 13,215 (436.54 / 1,551.24) | 1.74× | 3.56× |
| S3.GET-64KiB | 1 | 9,480 (100.38 / 148.62) | 8,035 (114.53 / 184.25) | 4,983 (181.51 / 278.28) | 1.18× | 1.90× |
| S3.GET-64KiB | 8 | 30,954 (169.68 / 662.58) | 23,259 (246.76 / 890.04) | 15,185 (350.00 / 1,384.18) | 1.33× | 2.04× |
| DDB.GetItem-hot | 1 | 11,944 (76.69 / 115.79) | 7,856 (112.94 / 182.28) | 5,138 (173.21 / 285.65) | 1.52× | 2.32× |
| DDB.GetItem-hot | 8 | 54,542 (107.88 / 323.78) | 30,923 (200.47 / 567.35) | 21,315 (307.01 / 749.05) | 1.76× | 2.56× |
| DDB.GetItem-128 | 1 | 12,005 (78.68 / 113.20) | 8,447 (110.28 / 162.30) | 4,657 (187.60 / 311.40) | 1.42× | 2.58× |
| DDB.GetItem-128 | 8 | 46,921 (114.20 / 413.75) | 30,299 (198.88 / 617.31) | 16,441 (360.31 / 1,107.07) | 1.55× | 2.85× |
| DDB.PutItem-128 | 1 | 12,612 (75.73 / 109.19) | 8,187 (112.83 / 168.41) | 5,493 (169.17 / 242.35) | 1.54× | 2.30× |
| DDB.PutItem-128 | 8 | 45,282 (132.62 / 408.28) | 30,921 (198.57 / 594.14) | 17,522 (352.66 / 1,116.62) | 1.46× | 2.58× |
| DDB.Query-8 | 1 | 4,857 (196.28 / 274.03) | 1,903 (516.81 / 766.68) | 4,544 (200.62 / 303.95) | 2.55× | 1.07× |
| DDB.Query-8 | 8 | 14,737 (369.88 / 1,409.93) | 2,953 (2,525.24 / 3,987.65) | 15,254 (391.02 / 1,194.67) | 4.99× | 0.97× |
| Events.Pattern | 1 | 10,487 (86.63 / 132.68) | 7,379 (123.44 / 193.10) | 5,113 (179.02 / 272.09) | 1.42× | 2.05× |
| Events.Pattern | 8 | 34,091 (144.86 / 725.30) | 21,060 (270.66 / 1,028.10) | 17,585 (346.31 / 1,013.62) | 1.62× | 1.94× |
| Kinesis.Describe | 1 | 12,231 (77.59 / 112.50) | 7,734 (117.32 / 184.98) | 3,896 (220.44 / 663.86) | 1.58× | 3.14× |
| Kinesis.Describe | 8 | 46,279 (119.32 / 444.89) | 29,233 (210.60 / 665.40) | 12,456 (500.53 / 1,929.57) | 1.58× | 3.72× |
| States.Describe | 1 | 10,502 (88.08 / 126.80) | 2,225 (281.65 / 1,038.70) | 3,686 (219.80 / 564.69) | 4.72× | 2.85× |
| States.Describe | 8 | 40,027 (132.18 / 518.54) | 7,905 (777.17 / 2,492.71) | 10,845 (491.57 / 2,333.73) | 5.06× | 3.69× |
| Lambda.GetFunction | 1 | 12,291 (77.03 / 112.10) | 8,874 (103.50 / 158.17) | 4,529 (192.88 / 437.10) | 1.39× | 2.71× |
| Lambda.GetFunction | 8 | 51,194 (115.89 / 354.24) | 33,585 (186.82 / 556.07) | 13,847 (511.26 / 2,226.89) | 1.52× | 3.70× |
| SQS.Cycle | 1 | 3,304 (286.84 / 420.68) | 2,556 (362.26 / 545.05) | 1,087 (708.19 / 3,595.58) | 1.29× | 3.04× |
| SQS.Cycle | 8 | 9,577 (681.24 / 1,790.84) | 6,446 (978.39 / 2,847.23) | 3,880 (1,579.66 / 5,944.73) | 1.49× | 2.47× |
| Vectors.Search-64 | 1 | 10,093 (93.95 / 131.61) | 6,723 (135.64 / 206.32) | — | 1.50× | — |
| Vectors.Search-64 | 8 | 35,835 (151.89 / 574.11) | 24,553 (255.55 / 723.62) | — | 1.46× | — |

## Method and data checks

Each round launched all three servers one at a time, rotating the first server between Zig, Go and Java. Each server ran each workload with 24,000 untimed operations, followed by 12,000 timed operations for each client count. The client-count order alternated each round. Each server went first twice. See [the main methodology](../BENCHMARKS.md#what-the-workloads-measure) for the fixtures and environment.

The timing driver finished all 18 processes. An edit to the enclosing shell script interrupted its final export. The file written by the running Python driver was preserved in full. Both the original and the updated validation scripts accepted those same 456 records. No rows were reconstructed or removed.

From the repository root, verify these data and regenerate the chart with the following commands.

```sh
python3 bench/summary.py bench/results-jvm.csv 6
python3 bench/chart.py bench/results-jvm.csv 6 > /tmp/region127-jvm.svg
```
