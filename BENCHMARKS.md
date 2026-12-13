# Flocizig benchmark results

December 13, 2026 · Linux x86-64 · AMD Ryzen 5 5600X · 6 cores, 12 hardware threads

On this machine, Flocizig served **1.38–1.65×** as many requests per second as Flocigo and **2.24–3.26×** as many as Floci across six measured cases. Zig had the lowest median p95 latency in all six. Its biggest throughput lead came on DynamoDB GetItem with eight clients.

These are measurements of three specific builds and three hot-key operations. Flocizig implements fewer behaviors than Flocigo. Java Floci includes many additional AWS services and runs on Quarkus. The results cannot isolate a language effect or predict performance under full feature parity.

## Artifact sizes

| Build | Measured artifact | Bytes | Relative to Zig |
|---|---|---:|---:|
| Flocizig `24a0429` | Stripped static executable, Zig 0.16.0 ReleaseSafe | 626,776 | 1× |
| Flocigo `2eb62ee` | Stripped static executable, Go 1.26.4, CGO disabled | 9,945,250 | 15.87× |
| Floci 1.5.18 `27d72f1` | Quarkus application and dependency files, Temurin 26.0.2.1 | 86,537,777 | 138.07× |

The Java size sums regular files under `target/quarkus-app`, including the application JAR (3,116,591 bytes), launcher and libraries. It excludes the required JVM. No GraalVM native build was tested. The sizes measure file lengths on disk. They do not measure process memory.

## Throughput and latency

Each cell gives **requests/second (p50 / p95 in microseconds)**. Each statistic is the median of three trials. Ratios use unrounded throughput medians.

| Operation | Clients | Zig | Go | Java | Zig / Go | Zig / Java |
|---|---:|---:|---:|---:|---:|---:|
| GET | 1 | 13,377 (69.2 / 102.0) | 8,780 (102.9 / 164.1) | 5,726 (152.9 / 253.0) | 1.52× | 2.34× |
| GET | 8 | 43,310 (108.4 / 538.0) | 29,832 (192.2 / 697.1) | 18,077 (303.9 / 1122.2) | 1.45× | 2.40× |
| PUT | 1 | 11,424 (78.5 / 120.8) | 8,253 (107.8 / 180.6) | 5,102 (179.4 / 271.6) | 1.38× | 2.24× |
| PUT | 8 | 46,334 (113.9 / 451.8) | 30,783 (195.4 / 586.8) | 16,243 (374.4 / 1101.1) | 1.51× | 2.85× |
| GetItem | 1 | 11,374 (80.9 / 115.9) | 8,051 (115.0 / 170.7) | 4,920 (181.7 / 279.4) | 1.41× | 2.31× |
| GetItem | 8 | 45,895 (124.6 / 433.4) | 27,738 (224.6 / 683.3) | 14,086 (405.7 / 1381.0) | 1.65× | 3.26× |

[All 54 measurements](bench/results.csv) include request counts and each trial's observed latency percentiles. The shared machine had other activity. For example, Go's eight-client GetItem varied between 19,429 and 33,066 requests/s. Three repetitions provide a preliminary comparison.

## Method

- Each trial launches one fresh server at a time on a random loopback port. The order rotates from Zig, Go, Java to Go, Java, Zig and then Java, Zig, Go. No data directory is supplied. Java uses its default in-memory storage.
- The same Go client issues HTTP/1.1 requests over persistent connections. Each worker waits for its previous response. The client and server share the machine. Timings include connection setup at worker start, request construction, body reads and response validation. Startup is excluded.
- Each operation receives 24,000 untimed warmup requests with eight workers. Then one worker and eight workers each issue 12,000 timed requests in total. Across three builds and three trials this gives 648,000 timed requests plus 648,000 warmups.
- GET reads the same 1,024-byte S3 object and checks all bytes. PUT repeatedly overwrites that object with the same payload. The client checks each status and verifies the object after the phase. GetItem reads one preloaded DynamoDB item and checks both string fields. Java receives DynamoDB requests at `/` and the two ports at `/ddb/`.
- These tests exclude cold starts, multi-key scaling, durability, network latency beyond loopback, large objects, authentication and other services. The client and the single Zig store mutex may limit throughput.

## Reproduce

Use the matching sibling revisions in `../flocigo` and `../floci`, or set `FLOCIGO` and `FLOCI` to their repository paths. The comparison script builds clean archives of their committed HEADs, uses the Java project's Maven wrapper, and removes the temporary build directory on exit. Run from the Flocizig root.

```sh
bench/compare.sh > /tmp/flocizig-results.csv
python3 bench/summary.py /tmp/flocizig-results.csv
```

To check the harness quickly, set `COUNT=80 ROUNDS=1` for the first command and pass `1` as the second argument to the summary script. To regenerate the committed table, run `python3 bench/summary.py`.

## Compatibility checks

All four Zig unit tests, fourteen HTTP tests and four safety tests passed on Flocizig. Thirteen of the fourteen shared HTTP tests passed on Flocigo. Go rejected the UpdateItem expression described in the [README](README.md). The three-way load driver exercised the measured operations against Java. The full Flocigo-specific HTTP suite was only run against the two ports.
