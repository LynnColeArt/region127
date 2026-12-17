//! CloudWatch Metrics. Supports the Query (XML) and Granite JSON protocols
//! with the operation set regular Floci exposes.
const std = @import("std");
const c = @import("core.zig");
const dates = @import("dates.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Store = c.Store;
const Response = c.Response;
const eq = c.eq;
const fmt = c.fmt;

pub const prefix = "GraniteServiceVersion20100801.";
const ns = "http://monitoring.amazonaws.com/doc/2010-08-01/";
const account = "000000000000";

const Dimension = struct { name: S, value: S };
const Tag = struct { key: S, value: S };
const Datum = struct {
    namespace: S,
    metric: S,
    dimensions: []const Dimension = &.{},
    timestamp: i64,
    value: f64 = 0,
    sample_count: f64 = 0,
    sum: f64 = 0,
    minimum: f64 = 0,
    maximum: f64 = 0,
    unit: S = "",
};
const Index = struct {
    namespace: S,
    metric: S,
    dimensions: []const Dimension = &.{},
};
const Alarm = struct {
    name: S,
    arn: S,
    description: S = "",
    actions_enabled: bool = true,
    ok_actions: []const S = &.{},
    alarm_actions: []const S = &.{},
    insufficient_data_actions: []const S = &.{},
    state_value: S = "INSUFFICIENT_DATA",
    state_reason: S = "Unchecked",
    state_reason_data: S = "",
    state_updated: i64,
    config_updated: i64,
    metric: S = "",
    namespace: S = "",
    statistic: S = "",
    dimensions: []const Dimension = &.{},
    period: i64 = 60,
    unit: S = "",
    evaluation_periods: i64 = 1,
    datapoints_to_alarm: i64 = 1,
    threshold: f64 = 0,
    comparison_operator: S = "",
    treat_missing_data: S = "missing",
    tags: []const Tag = &.{},
};
const Bucket = struct { ts: i64, sample_count: f64, sum: f64, minimum: f64, maximum: f64, unit: S };

fn jsonFault(a: A, code: S, message: S) !Response {
    var response = try c.fault(a, code, message);
    response.mime = c.json11;
    return response;
}
fn queryFault(a: A, io: c.Io, code: S, message: S) !Response {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.print("<ErrorResponse xmlns=\"{s}\"><Error><Type>Sender</Type><Code>{s}</Code><Message>{s}</Message></Error><RequestId>{s}</RequestId></ErrorResponse>", .{ ns, try c.xml(a, code), try c.xml(a, message), try c.uuid(a, io) });
    return .{ .status = .bad_request, .body = out.written(), .mime = "application/xml" };
}
pub fn invalid(a: A, message: S) !Response {
    return jsonFault(a, "InvalidParameterValue", message);
}

fn hex(a: A, s: S) !S {
    const out = try a.alloc(u8, s.len * 2);
    const chars = "0123456789abcdef";
    for (s, 0..) |b, i| {
        out[i * 2] = chars[b >> 4];
        out[i * 2 + 1] = chars[b & 15];
    }
    return out;
}
fn dimKey(a: A, dimensions: []const Dimension) !S {
    if (dimensions.len == 0) return "";
    const sorted = try a.dupe(Dimension, dimensions);
    std.mem.sort(Dimension, sorted, {}, struct {
        fn less(_: void, x: Dimension, y: Dimension) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    var out: std.Io.Writer.Allocating = .init(a);
    for (sorted, 0..) |dim, i| {
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.print("{s}={s}", .{ dim.name, dim.value });
    }
    return out.written();
}
fn indexKey(a: A, namespace: S, metric: S, dimensions: []const Dimension) !S {
    return std.mem.concat(a, u8, &.{ "metrics/index/", try hex(a, namespace), "/", try hex(a, metric), "/", try hex(a, try dimKey(a, dimensions)) });
}
fn datumPrefix(a: A, namespace: S, metric: S, dimensions: []const Dimension) !S {
    return std.mem.concat(a, u8, &.{ "metrics/datum/", try hex(a, namespace), "/", try hex(a, metric), "/", try hex(a, try dimKey(a, dimensions)), "/" });
}
fn datumKey(a: A, namespace: S, metric: S, dimensions: []const Dimension, timestamp: i64, id: S) !S {
    return fmt(a, "{s}{d:0>13}/{s}", .{ try datumPrefix(a, namespace, metric, dimensions), timestamp, id });
}
fn alarmKey(a: A, name: S) !S {
    return std.mem.concat(a, u8, &.{ "metrics/alarm/", try hex(a, name) });
}

fn findDatum(db: *Store, a: A, key: S) !?Datum {
    const raw = db.get(key) orelse return null;
    return try std.json.parseFromSliceLeaky(Datum, a, raw, .{ .allocate = .alloc_always });
}
fn findIndex(db: *Store, a: A, key: S) !?Index {
    const raw = db.get(key) orelse return null;
    return try std.json.parseFromSliceLeaky(Index, a, raw, .{ .allocate = .alloc_always });
}
fn findAlarm(db: *Store, a: A, name: S) !?Alarm {
    const raw = db.get(try alarmKey(a, name)) orelse return null;
    return try std.json.parseFromSliceLeaky(Alarm, a, raw, .{ .allocate = .alloc_always });
}
fn parseAlarmRaw(a: A, raw: S) !Alarm {
    return std.json.parseFromSliceLeaky(Alarm, a, raw, .{ .allocate = .alloc_always });
}
fn saveAlarm(db: *Store, a: A, alarm: Alarm) !void {
    try db.saveDocument(try alarmKey(a, alarm.name), try c.encode(a, alarm));
}

fn real(v: f64) bool {
    return std.math.isFinite(v);
}
fn numText(a: A, v: f64) !S {
    if (v == @trunc(v) and v > -9.2e18 and v < 9.2e18) return fmt(a, "{d}.0", .{@as(i64, @intFromFloat(v))});
    return fmt(a, "{d}", .{v});
}
fn number(v: V) !f64 {
    const x = try c.asFloat(v);
    if (!real(x)) return error.InvalidNumber;
    return x;
}
fn integer(v: V) !i64 {
    return switch (v) {
        .integer => v.integer,
        .float => blk: {
            if (!real(v.float) or v.float < -0x1p63 or v.float >= 0x1p63) return error.InvalidNumber;
            break :blk @intFromFloat(v.float);
        },
        else => error.InvalidNumber,
    };
}
fn timestampValue(v: V) !i64 {
    return switch (v) {
        .integer => v.integer,
        .float => blk: {
            if (!real(v.float) or v.float < 0 or v.float >= 0x1p63) return error.InvalidNumber;
            break :blk @intFromFloat(v.float);
        },
        .string => parseTimestamp(v.string),
        else => error.InvalidNumber,
    };
}
fn parseTimestamp(raw: S) !i64 {
    if (raw.len == 0) return error.InvalidNumber;
    var digits = raw;
    var negative = false;
    if (digits[0] == '-') {
        negative = true;
        digits = digits[1..];
    }
    if (digits.len != 0) {
        var all_digits = true;
        for (digits) |ch| if (!std.ascii.isDigit(ch)) {
            all_digits = false;
        };
        if (all_digits) {
            const value = std.fmt.parseInt(i64, digits, 10) catch return error.InvalidNumber;
            return if (negative) -value else value;
        }
    }
    const ms = dates.parseIso(raw) catch return error.InvalidNumber;
    return @divTrunc(ms, 1000);
}

fn jsonDimensions(a: A, value: ?V) ![]Dimension {
    const node = value orelse return &.{};
    if (node != .array) return error.InvalidDimensions;
    const out = try a.alloc(Dimension, node.array.items.len);
    for (node.array.items, out) |item, *dim| {
        if (item != .object) return error.InvalidDimensions;
        dim.* = .{ .name = c.text(item, "Name"), .value = c.text(item, "Value") };
    }
    return out;
}
fn jsonTags(a: A, value: ?V) ![]Tag {
    const node = value orelse return &.{};
    if (node != .array) return error.InvalidTags;
    const out = try a.alloc(Tag, node.array.items.len);
    for (node.array.items, out) |item, *tag| {
        if (item != .object) return error.InvalidTags;
        tag.* = .{ .key = c.text(item, "Key"), .value = c.text(item, "Value") };
    }
    return out;
}
fn jsonStrings(a: A, value: ?V) ![]S {
    const node = value orelse return &.{};
    if (node != .array) return error.InvalidList;
    const out = try a.alloc(S, node.array.items.len);
    for (node.array.items, out) |item, *text| {
        if (item != .string) return error.InvalidList;
        text.* = item.string;
    }
    return out;
}

fn putDatum(db: *Store, a: A, io: c.Io, datum_in: Datum) !void {
    var datum = datum_in;
    if (datum.timestamp < 0) return error.InvalidNumber;
    if (datum.timestamp == 0) datum.timestamp = c.Io.Timestamp.now(io, .real).toSeconds();
    if (datum.sample_count == 0 and datum.sum == 0) {
        datum.sample_count = 1;
        datum.sum = datum.value;
        datum.minimum = datum.value;
        datum.maximum = datum.value;
    }
    if (!real(datum.value) or !real(datum.sample_count) or !real(datum.sum) or !real(datum.minimum) or !real(datum.maximum)) return error.InvalidNumber;
    const key = try indexKey(a, datum.namespace, datum.metric, datum.dimensions);
    if (db.get(key) == null) try db.saveDocument(key, try c.encode(a, Index{ .namespace = datum.namespace, .metric = datum.metric, .dimensions = datum.dimensions }));
    try db.saveDocument(try datumKey(a, datum.namespace, datum.metric, datum.dimensions, datum.timestamp, try c.uuid(a, io)), try c.encode(a, datum));
}

fn putJson(db: *Store, a: A, io: c.Io, req: V) !Response {
    const namespace = c.text(req, "Namespace");
    const data = c.array(req, "MetricData") catch return jsonFault(a, "InvalidParameterValue", "MetricData is required.");
    if (data.len == 0) return jsonFault(a, "InvalidParameterValue", "MetricData must contain at least one entry.");
    for (data) |item| {
        if (item != .object) return jsonFault(a, "InvalidParameterValue", "MetricData entries must be objects.");
        var datum = Datum{
            .namespace = namespace,
            .metric = c.text(item, "MetricName"),
            .dimensions = jsonDimensions(a, item.object.get("Dimensions")) catch return jsonFault(a, "InvalidParameterValue", "Invalid Dimensions."),
            .timestamp = if (item.object.get("Timestamp")) |value| timestampValue(value) catch return jsonFault(a, "InvalidParameterValue", "Invalid Timestamp.") else 0,
            .value = if (item.object.get("Value")) |value| number(value) catch return jsonFault(a, "InvalidParameterValue", "Invalid Value.") else 0,
            .unit = c.text(item, "Unit"),
        };
        if (item.object.get("StatisticValues")) |stats| {
            datum.sample_count = number(c.get(stats, "SampleCount")) catch 0;
            datum.sum = number(c.get(stats, "Sum")) catch 0;
            datum.minimum = number(c.get(stats, "Minimum")) catch 0;
            datum.maximum = number(c.get(stats, "Maximum")) catch 0;
        }
        putDatum(db, a, io, datum) catch return jsonFault(a, "InvalidParameterValue", "Invalid metric datum.");
    }
    var response = c.empty();
    response.mime = c.json11;
    return response;
}

fn putQuery(db: *Store, a: A, io: c.Io, body: S, legacy: bool) !Response {
    const namespace = try c.param(a, body, "Namespace");
    var i: usize = 1;
    while (true) : (i += 1) {
        const base = try fmt(a, "MetricData.member.{d}.", .{i});
        const name = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "MetricName" }));
        if (name.len == 0) break;
        var dims: std.ArrayList(Dimension) = .empty;
        var j: usize = 1;
        while (true) : (j += 1) {
            const dbase = try fmt(a, "{s}Dimensions.member.{d}.", .{ base, j });
            const dim_name = try c.param(a, body, try std.mem.concat(a, u8, &.{ dbase, "Name" }));
            if (dim_name.len == 0) break;
            try dims.append(a, .{ .name = dim_name, .value = try c.param(a, body, try std.mem.concat(a, u8, &.{ dbase, "Value" })) });
        }
        var datum = Datum{
            .namespace = namespace,
            .metric = name,
            .dimensions = dims.items,
            .timestamp = 0,
            .value = 0,
            .unit = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Unit" })),
        };
        const value = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Value" }));
        if (value.len != 0) datum.value = std.fmt.parseFloat(f64, value) catch return queryFault(a, io, "InvalidParameterValue", "Invalid Value.");
        const stamp = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Timestamp" }));
        if (stamp.len != 0) datum.timestamp = parseTimestamp(stamp) catch return queryFault(a, io, "InvalidParameterValue", "Invalid Timestamp.");
        const stats = try fmt(a, "{s}StatisticValues.", .{base});
        const sample = try c.param(a, body, try std.mem.concat(a, u8, &.{ stats, "SampleCount" }));
        if (sample.len != 0) {
            datum.sample_count = std.fmt.parseFloat(f64, sample) catch 0;
            datum.sum = std.fmt.parseFloat(f64, try c.param(a, body, try std.mem.concat(a, u8, &.{ stats, "Sum" }))) catch 0;
            datum.minimum = std.fmt.parseFloat(f64, try c.param(a, body, try std.mem.concat(a, u8, &.{ stats, "Minimum" }))) catch 0;
            datum.maximum = std.fmt.parseFloat(f64, try c.param(a, body, try std.mem.concat(a, u8, &.{ stats, "Maximum" }))) catch 0;
        }
        putDatum(db, a, io, datum) catch return queryFault(a, io, "InvalidParameterValue", "Invalid metric datum.");
    }
    return queryEnvelope(a, io, "PutMetricData", null, legacy);
}

fn hasRequired(actual: []const Dimension, required: []const Dimension) bool {
    for (required) |need| {
        var found = false;
        for (actual) |have| if (eq(have.name, need.name) and eq(have.value, need.value)) {
            found = true;
            break;
        };
        if (!found) return false;
    }
    return true;
}

const Identity = struct { namespace: S, metric: S, dimensions: []const Dimension, key: S };

fn listMetrics(db: *Store, a: A, namespace: S, metric: S, dimensions: []const Dimension) ![]Identity {
    var out: std.ArrayList(Identity) = .empty;
    for (try db.keys(a, "metrics/index/")) |key| {
        const index = findIndex(db, a, key) catch continue orelse continue;
        if (namespace.len != 0 and !eq(index.namespace, namespace)) continue;
        if (metric.len != 0 and !eq(index.metric, metric)) continue;
        if (dimensions.len != 0 and !hasRequired(index.dimensions, dimensions)) continue;
        try out.append(a, .{ .namespace = index.namespace, .metric = index.metric, .dimensions = index.dimensions, .key = try dimKey(a, index.dimensions) });
    }
    std.mem.sort(Identity, out.items, {}, struct {
        fn less(_: void, x: Identity, y: Identity) bool {
            const order = std.mem.order(u8, x.namespace, y.namespace);
            if (order != .eq) return order == .lt;
            const name_order = std.mem.order(u8, x.metric, y.metric);
            if (name_order != .eq) return name_order == .lt;
            return std.mem.lessThan(u8, x.key, y.key);
        }
    }.less);
    return out.items;
}

fn requestArn(req: V) S {
    var arn = c.text(req, "ResourceARN");
    if (arn.len == 0) arn = c.text(req, "ResourceArn");
    if (arn.len == 0) arn = c.text(req, "resourceArn");
    return arn;
}

fn listJson(db: *Store, a: A, req: V) !Response {
    const dimensions = jsonDimensions(a, req.object.get("Dimensions")) catch return jsonFault(a, "InvalidParameterValue", "Invalid Dimensions.");
    const identities = try listMetrics(db, a, c.text(req, "Namespace"), c.text(req, "MetricName"), dimensions);
    var metrics = V{ .array = .init(a) };
    for (identities) |identity| {
        var node = try c.from(a, .{ .Namespace = identity.namespace, .MetricName = identity.metric, .Dimensions = V{ .array = .init(a) } });
        for (identity.dimensions) |dim| try node.object.getPtr("Dimensions").?.array.append(try c.from(a, .{ .Name = dim.name, .Value = dim.value }));
        try metrics.array.append(node);
    }
    var response = try c.toJson(a, .{ .Metrics = metrics });
    response.mime = c.json11;
    return response;
}
fn listQuery(db: *Store, a: A, io: c.Io, body: S, legacy: bool) !Response {
    var dims: std.ArrayList(Dimension) = .empty;
    var i: usize = 1;
    while (true) : (i += 1) {
        const base = try fmt(a, "Dimensions.member.{d}.", .{i});
        const name = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Name" }));
        if (name.len == 0) break;
        try dims.append(a, .{ .name = name, .value = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Value" })) });
    }
    const identities = try listMetrics(db, a, try c.param(a, body, "Namespace"), try c.param(a, body, "MetricName"), dims.items);
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("<Metrics>");
    for (identities) |identity| {
        try out.writer.print("<member><Namespace>{s}</Namespace><MetricName>{s}</MetricName><Dimensions>", .{ try c.xml(a, identity.namespace), try c.xml(a, identity.metric) });
        for (identity.dimensions) |dim| try out.writer.print("<member><Name>{s}</Name><Value>{s}</Value></member>", .{ try c.xml(a, dim.name), try c.xml(a, dim.value) });
        try out.writer.writeAll("</Dimensions></member>");
    }
    try out.writer.writeAll("</Metrics>");
    return queryEnvelope(a, io, "ListMetrics", out.written(), legacy);
}

fn collect(db: *Store, a: A, namespace: S, metric: S, dimensions: []const Dimension, start: i64, end: i64, period: i64, unit: S) ![]Bucket {
    if (period <= 0) return error.InvalidNumber;
    const prefix_key = try datumPrefix(a, namespace, metric, dimensions);
    var buckets = std.AutoHashMap(i64, usize).init(a);
    var items: std.ArrayList(Bucket) = .empty;
    for (try db.keys(a, prefix_key)) |key| {
        const datum = findDatum(db, a, key) catch continue orelse continue;
        if (datum.timestamp < start or datum.timestamp > end) continue;
        if (unit.len != 0 and !eq(unit, "None") and !eq(datum.unit, unit)) continue;
        const bucket_ts = @divFloor(datum.timestamp, period) * period;
        if (buckets.get(bucket_ts)) |position| {
            var bucket = &items.items[position];
            bucket.sample_count += datum.sample_count;
            bucket.sum += datum.sum;
            bucket.minimum = @min(bucket.minimum, datum.minimum);
            bucket.maximum = @max(bucket.maximum, datum.maximum);
            if (bucket.unit.len == 0 and datum.unit.len != 0) bucket.unit = datum.unit;
        } else {
            try buckets.put(bucket_ts, items.items.len);
            try items.append(a, .{ .ts = bucket_ts, .sample_count = datum.sample_count, .sum = datum.sum, .minimum = datum.minimum, .maximum = datum.maximum, .unit = datum.unit });
        }
    }
    std.mem.sort(Bucket, items.items, {}, struct {
        fn less(_: void, x: Bucket, y: Bucket) bool {
            return x.ts < y.ts;
        }
    }.less);
    return items.items;
}

fn statValue(bucket: Bucket, stat: S) f64 {
    if (eq(stat, "Sum")) return bucket.sum;
    if (eq(stat, "Minimum")) return bucket.minimum;
    if (eq(stat, "Maximum")) return bucket.maximum;
    if (eq(stat, "SampleCount")) return bucket.sample_count;
    if (std.mem.startsWith(u8, stat, "p")) return bucket.maximum;
    return if (bucket.sample_count > 0) bucket.sum / bucket.sample_count else 0;
}

fn statisticsJson(db: *Store, a: A, req: V) !Response {
    const namespace = c.text(req, "Namespace");
    const metric = c.text(req, "MetricName");
    const dimensions = jsonDimensions(a, req.object.get("Dimensions")) catch return jsonFault(a, "InvalidParameterValue", "Invalid Dimensions.");
    const period = if (req.object.get("Period")) |value| integer(value) catch 60 else 60;
    const start: i64 = if (req.object.get("StartTime")) |value| timestampValue(value) catch 0 else 0;
    const end: i64 = if (req.object.get("EndTime")) |value| timestampValue(value) catch std.math.maxInt(i64) else std.math.maxInt(i64);
    const unit = c.text(req, "Unit");
    const statistics = jsonStrings(a, req.object.get("Statistics")) catch return jsonFault(a, "InvalidParameterValue", "Invalid Statistics.");
    const buckets = collect(db, a, namespace, metric, dimensions, start, end, period, unit) catch return jsonFault(a, "InvalidParameterValue", "Invalid query.");
    var points = V{ .array = .init(a) };
    for (buckets) |bucket| {
        var node = try c.from(a, .{ .Timestamp = bucket.ts });
        for (statistics) |stat| try node.object.put(a, stat, .{ .float = statValue(bucket, stat) });
        try node.object.put(a, "Unit", c.string(if (bucket.unit.len == 0) "None" else bucket.unit));
        try points.array.append(node);
    }
    var response = try c.toJson(a, .{ .Label = metric, .Datapoints = points });
    response.mime = c.json11;
    return response;
}
fn statisticsQuery(db: *Store, a: A, io: c.Io, body: S, legacy: bool) !Response {
    const namespace = try c.param(a, body, "Namespace");
    const metric = try c.param(a, body, "MetricName");
    var dims: std.ArrayList(Dimension) = .empty;
    var i: usize = 1;
    while (true) : (i += 1) {
        const base = try fmt(a, "Dimensions.member.{d}.", .{i});
        const name = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Name" }));
        if (name.len == 0) break;
        try dims.append(a, .{ .name = name, .value = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Value" })) });
    }
    const period = std.fmt.parseInt(i64, try c.param(a, body, "Period"), 10) catch 60;
    const start = parseTimestamp(try c.param(a, body, "StartTime")) catch 0;
    const end = parseTimestamp(try c.param(a, body, "EndTime")) catch std.math.maxInt(i64);
    const unit = try c.param(a, body, "Unit");
    var stats: std.ArrayList(S) = .empty;
    i = 1;
    while (true) : (i += 1) {
        const stat = try c.param(a, body, try fmt(a, "Statistics.member.{d}", .{i}));
        if (stat.len == 0) break;
        try stats.append(a, stat);
    }
    const buckets = collect(db, a, namespace, metric, dims.items, start, end, period, unit) catch return queryFault(a, io, "InvalidParameterValue", "Invalid query.");
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.print("<Label>{s}</Label><Datapoints>", .{try c.xml(a, metric)});
    for (buckets) |bucket| {
        try out.writer.print("<member><Timestamp>{s}</Timestamp>", .{try dates.format(a, bucket.ts * 1000, .iso)});
        for (stats.items) |stat| try out.writer.print("<{s}>{s}</{s}>", .{ stat, try numText(a, statValue(bucket, stat)), stat });
        try out.writer.print("<Unit>{s}</Unit></member>", .{try c.xml(a, if (bucket.unit.len == 0) "None" else bucket.unit)});
    }
    try out.writer.writeAll("</Datapoints>");
    return queryEnvelope(a, io, "GetMetricStatistics", out.written(), legacy);
}

const Query = struct { id: S, namespace: S, metric: S, dimensions: []const Dimension, period: i64, stat: S, unit: S, label: S, return_data: bool };

fn metricDataJson(db: *Store, a: A, req: V) !Response {
    const start: i64 = if (req.object.get("StartTime")) |value| timestampValue(value) catch 0 else 0;
    const end: i64 = if (req.object.get("EndTime")) |value| timestampValue(value) catch std.math.maxInt(i64) else std.math.maxInt(i64);
    const queries = c.array(req, "MetricDataQueries") catch return jsonFault(a, "InvalidParameterValue", "MetricDataQueries is required.");
    var results = V{ .array = .init(a) };
    for (queries) |query| {
        if (query != .object) return jsonFault(a, "InvalidParameterValue", "Invalid MetricDataQueries entry.");
        if (!c.boolean(query, "ReturnData")) {
            if (query.object.get("ReturnData") != null) continue;
        }
        const stat_node = query.object.get("MetricStat") orelse continue;
        const metric_node = c.get(stat_node, "Metric");
        const namespace = c.text(metric_node, "Namespace");
        const metric = c.text(metric_node, "MetricName");
        const dimensions = jsonDimensions(a, metric_node.object.get("Dimensions")) catch return jsonFault(a, "InvalidParameterValue", "Invalid Dimensions.");
        const period = if (stat_node.object.get("Period")) |value| integer(value) catch 60 else 60;
        const stat = c.text(stat_node, "Stat");
        const unit = c.text(stat_node, "Unit");
        const buckets = collect(db, a, namespace, metric, dimensions, start, end, period, unit) catch return jsonFault(a, "InvalidParameterValue", "Invalid query.");
        var node = try c.from(a, .{ .Id = c.text(query, "Id"), .Label = if (c.text(query, "Label").len != 0) c.text(query, "Label") else metric, .StatusCode = "Complete", .Timestamps = V{ .array = .init(a) }, .Values = V{ .array = .init(a) } });
        for (buckets) |bucket| {
            try node.object.getPtr("Timestamps").?.array.append(.{ .integer = bucket.ts });
            try node.object.getPtr("Values").?.array.append(.{ .float = statValue(bucket, stat) });
        }
        try results.array.append(node);
    }
    var response = try c.toJson(a, .{ .MetricDataResults = results });
    response.mime = c.json11;
    return response;
}
fn metricDataQuery(db: *Store, a: A, io: c.Io, body: S, legacy: bool) !Response {
    const start = parseTimestamp(try c.param(a, body, "StartTime")) catch 0;
    const end = parseTimestamp(try c.param(a, body, "EndTime")) catch std.math.maxInt(i64);
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("<MetricDataResults>");
    var i: usize = 1;
    while (true) : (i += 1) {
        const base = try fmt(a, "MetricDataQueries.member.{d}.", .{i});
        const id = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Id" }));
        if (id.len == 0) break;
        const return_data = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "ReturnData" }));
        if (eq(return_data, "false")) continue;
        const ns_name = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "MetricStat.Metric.Namespace" }));
        if (ns_name.len == 0) continue;
        const metric = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "MetricStat.Metric.MetricName" }));
        var dims: std.ArrayList(Dimension) = .empty;
        var j: usize = 1;
        while (true) : (j += 1) {
            const dbase = try fmt(a, "{s}MetricStat.Metric.Dimensions.member.{d}.", .{ base, j });
            const name = try c.param(a, body, try std.mem.concat(a, u8, &.{ dbase, "Name" }));
            if (name.len == 0) break;
            try dims.append(a, .{ .name = name, .value = try c.param(a, body, try std.mem.concat(a, u8, &.{ dbase, "Value" })) });
        }
        const period = std.fmt.parseInt(i64, try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "MetricStat.Period" })), 10) catch 60;
        const stat = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "MetricStat.Stat" }));
        const unit = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "MetricStat.Unit" }));
        const label = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Label" }));
        const buckets = collect(db, a, ns_name, metric, dims.items, start, end, period, unit) catch return queryFault(a, io, "InvalidParameterValue", "Invalid query.");
        try out.writer.print("<member><Id>{s}</Id><Label>{s}</Label><StatusCode>Complete</StatusCode><Timestamps>", .{ try c.xml(a, id), try c.xml(a, if (label.len == 0) metric else label) });
        for (buckets) |bucket| try out.writer.print("<member>{s}</member>", .{try dates.format(a, bucket.ts * 1000, .iso)});
        try out.writer.writeAll("</Timestamps><Values>");
        for (buckets) |bucket| try out.writer.print("<member>{s}</member>", .{try numText(a, statValue(bucket, stat))});
        try out.writer.writeAll("</Values></member>");
    }
    try out.writer.writeAll("</MetricDataResults>");
    return queryEnvelope(a, io, "GetMetricData", out.written(), legacy);
}

fn alarmArn(a: A, db: *Store, name: S) !S {
    return fmt(a, "arn:aws:cloudwatch:{s}:{s}:alarm:{s}", .{ db.s3_region, account, name });
}
fn putAlarm(db: *Store, a: A, io: c.Io, alarm_in: Alarm) !void {
    var alarm = alarm_in;
    if (alarm.name.len == 0) return error.InvalidAlarm;
    alarm.arn = try alarmArn(a, db, alarm.name);
    const now = c.Io.Timestamp.now(io, .real).toSeconds();
    alarm.config_updated = now;
    if (findAlarm(db, a, alarm.name) catch null) |old| {
        alarm.state_value = old.state_value;
        alarm.state_reason = old.state_reason;
        alarm.state_reason_data = old.state_reason_data;
        alarm.state_updated = old.state_updated;
    } else {
        alarm.state_updated = now;
    }
    try saveAlarm(db, a, alarm);
}
fn parseAlarmJson(a: A, req: V) !Alarm {
    const name = c.text(req, "AlarmName");
    if (name.len == 0) return error.InvalidAlarm;
    const eval = if (req.object.get("EvaluationPeriods")) |value| integer(value) catch 1 else 1;
    return .{
        .name = name,
        .arn = "",
        .description = c.text(req, "AlarmDescription"),
        .actions_enabled = if (req.object.get("ActionsEnabled")) |value| (value == .bool and value.bool) else true,
        .ok_actions = jsonStrings(a, req.object.get("OKActions")) catch &.{},
        .alarm_actions = jsonStrings(a, req.object.get("AlarmActions")) catch &.{},
        .insufficient_data_actions = jsonStrings(a, req.object.get("InsufficientDataActions")) catch &.{},
        .state_value = "INSUFFICIENT_DATA",
        .state_reason = "Unchecked",
        .state_updated = 0,
        .config_updated = 0,
        .metric = c.text(req, "MetricName"),
        .namespace = c.text(req, "Namespace"),
        .statistic = c.text(req, "Statistic"),
        .dimensions = jsonDimensions(a, req.object.get("Dimensions")) catch &.{},
        .period = if (req.object.get("Period")) |value| integer(value) catch 60 else 60,
        .unit = c.text(req, "Unit"),
        .evaluation_periods = eval,
        .datapoints_to_alarm = if (req.object.get("DatapointsToAlarm")) |value| integer(value) catch eval else eval,
        .threshold = if (req.object.get("Threshold")) |value| number(value) catch 0 else 0,
        .comparison_operator = c.text(req, "ComparisonOperator"),
        .treat_missing_data = if (c.text(req, "TreatMissingData").len != 0) c.text(req, "TreatMissingData") else "missing",
        .tags = jsonTags(a, req.object.get("Tags")) catch &.{},
    };
}
fn putAlarmJson(db: *Store, a: A, io: c.Io, req: V) !Response {
    const alarm = parseAlarmJson(a, req) catch return jsonFault(a, "InvalidParameterValue", "AlarmName is required.");
    putAlarm(db, a, io, alarm) catch return jsonFault(a, "InvalidParameterValue", "Invalid alarm.");
    var response = c.empty();
    response.mime = c.json11;
    return response;
}
fn queryDimensions(a: A, body: S, prefix_in: S) ![]Dimension {
    var dims: std.ArrayList(Dimension) = .empty;
    var i: usize = 1;
    while (true) : (i += 1) {
        const base = try fmt(a, "{s}Dimensions.member.{d}.", .{ prefix_in, i });
        const name = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Name" }));
        if (name.len == 0) break;
        try dims.append(a, .{ .name = name, .value = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Value" })) });
    }
    return dims.items;
}
fn queryStrings(a: A, body: S, prefix_in: S) ![]S {
    var out: std.ArrayList(S) = .empty;
    var i: usize = 1;
    while (true) : (i += 1) {
        const value = try c.param(a, body, try fmt(a, "{s}member.{d}", .{ prefix_in, i }));
        if (value.len == 0) break;
        try out.append(a, value);
    }
    return out.items;
}
fn queryTags(a: A, body: S) ![]Tag {
    var tags: std.ArrayList(Tag) = .empty;
    var i: usize = 1;
    while (true) : (i += 1) {
        const base = try fmt(a, "Tags.member.{d}.", .{i});
        const key = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Key" }));
        if (key.len == 0) break;
        try tags.append(a, .{ .key = key, .value = try c.param(a, body, try std.mem.concat(a, u8, &.{ base, "Value" })) });
    }
    return tags.items;
}
fn putAlarmQuery(db: *Store, a: A, io: c.Io, body: S, legacy: bool) !Response {
    const name = try c.param(a, body, "AlarmName");
    if (name.len == 0) return queryFault(a, io, "InvalidParameterValue", "AlarmName is required.");
    const eval = std.fmt.parseInt(i64, try c.param(a, body, "EvaluationPeriods"), 10) catch 1;
    const alarm = Alarm{
        .name = name,
        .arn = "",
        .description = try c.param(a, body, "AlarmDescription"),
        .actions_enabled = blk: {
            const value = try c.param(a, body, "ActionsEnabled");
            if (value.len != 0) break :blk eq(value, "true");
            break :blk !legacy;
        },
        .ok_actions = try queryStrings(a, body, "OKActions."),
        .alarm_actions = try queryStrings(a, body, "AlarmActions."),
        .insufficient_data_actions = try queryStrings(a, body, "InsufficientDataActions."),
        .state_value = "INSUFFICIENT_DATA",
        .state_reason = "Unchecked",
        .state_updated = 0,
        .config_updated = 0,
        .metric = try c.param(a, body, "MetricName"),
        .namespace = try c.param(a, body, "Namespace"),
        .statistic = try c.param(a, body, "Statistic"),
        .dimensions = try queryDimensions(a, body, ""),
        .period = std.fmt.parseInt(i64, try c.param(a, body, "Period"), 10) catch 60,
        .unit = try c.param(a, body, "Unit"),
        .evaluation_periods = eval,
        .datapoints_to_alarm = std.fmt.parseInt(i64, try c.param(a, body, "DatapointsToAlarm"), 10) catch eval,
        .threshold = std.fmt.parseFloat(f64, try c.param(a, body, "Threshold")) catch 0,
        .comparison_operator = try c.param(a, body, "ComparisonOperator"),
        .treat_missing_data = if ((try c.param(a, body, "TreatMissingData")).len != 0) try c.param(a, body, "TreatMissingData") else "missing",
        .tags = try queryTags(a, body),
    };
    putAlarm(db, a, io, alarm) catch return queryFault(a, io, "InvalidParameterValue", "Invalid alarm.");
    return queryEnvelope(a, io, "PutMetricAlarm", null, legacy);
}

fn alarmJsonNode(a: A, alarm: Alarm) !V {
    var node = c.object();
    try node.object.put(a, "AlarmName", c.string(alarm.name));
    try node.object.put(a, "AlarmArn", c.string(alarm.arn));
    if (alarm.description.len != 0) try node.object.put(a, "AlarmDescription", c.string(alarm.description));
    try node.object.put(a, "AlarmConfigurationUpdatedTimestamp", .{ .integer = alarm.config_updated });
    try node.object.put(a, "ActionsEnabled", .{ .bool = alarm.actions_enabled });
    try node.object.put(a, "StateValue", c.string(alarm.state_value));
    try node.object.put(a, "StateReason", c.string(alarm.state_reason));
    if (alarm.state_reason_data.len != 0) try node.object.put(a, "StateReasonData", c.string(alarm.state_reason_data));
    try node.object.put(a, "StateUpdatedTimestamp", .{ .integer = alarm.state_updated });
    if (alarm.metric.len != 0) try node.object.put(a, "MetricName", c.string(alarm.metric));
    if (alarm.namespace.len != 0) try node.object.put(a, "Namespace", c.string(alarm.namespace));
    if (alarm.statistic.len != 0) try node.object.put(a, "Statistic", c.string(alarm.statistic));
    var dims = V{ .array = .init(a) };
    for (alarm.dimensions) |dim| try dims.array.append(try c.from(a, .{ .Name = dim.name, .Value = dim.value }));
    try node.object.put(a, "Dimensions", dims);
    try node.object.put(a, "Period", .{ .integer = alarm.period });
    if (alarm.unit.len != 0) try node.object.put(a, "Unit", c.string(alarm.unit));
    try node.object.put(a, "EvaluationPeriods", .{ .integer = alarm.evaluation_periods });
    try node.object.put(a, "DatapointsToAlarm", .{ .integer = alarm.datapoints_to_alarm });
    try node.object.put(a, "Threshold", .{ .float = alarm.threshold });
    if (alarm.comparison_operator.len != 0) try node.object.put(a, "ComparisonOperator", c.string(alarm.comparison_operator));
    try node.object.put(a, "TreatMissingData", c.string(alarm.treat_missing_data));
    inline for (.{ .{ "OKActions", alarm.ok_actions }, .{ "AlarmActions", alarm.alarm_actions }, .{ "InsufficientDataActions", alarm.insufficient_data_actions } }) |pair| {
        var list = V{ .array = .init(a) };
        for (pair[1]) |item| try list.array.append(c.string(item));
        try node.object.put(a, pair[0], list);
    }
    return node;
}
fn describeAlarms(db: *Store, a: A, names: []const S, name_prefix: S) ![]Alarm {
    var out: std.ArrayList(Alarm) = .empty;
    for (try db.keys(a, "metrics/alarm/")) |key| {
        const alarm = parseAlarmRaw(a, db.get(key) orelse continue) catch continue;
        if (names.len != 0) {
            var found = false;
            for (names) |name| if (eq(name, alarm.name)) {
                found = true;
                break;
            };
            if (!found) continue;
        }
        if (name_prefix.len != 0 and !c.starts(alarm.name, name_prefix)) continue;
        try out.append(a, alarm);
    }
    std.mem.sort(Alarm, out.items, {}, struct {
        fn less(_: void, x: Alarm, y: Alarm) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    return out.items;
}
fn describeJson(db: *Store, a: A, req: V) !Response {
    const names = jsonStrings(a, req.object.get("AlarmNames")) catch &.{};
    const alarms = try describeAlarms(db, a, names, c.text(req, "AlarmNamePrefix"));
    var list = V{ .array = .init(a) };
    for (alarms) |alarm| try list.array.append(try alarmJsonNode(a, alarm));
    var response = try c.toJson(a, .{ .MetricAlarms = list });
    response.mime = c.json11;
    return response;
}
fn describeQuery(db: *Store, a: A, io: c.Io, body: S, legacy: bool) !Response {
    const names = try queryStrings(a, body, "AlarmNames.");
    const alarms = try describeAlarms(db, a, names, try c.param(a, body, "AlarmNamePrefix"));
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("<MetricAlarms>");
    for (alarms) |alarm| {
        try out.writer.print("<member><AlarmName>{s}</AlarmName><AlarmArn>{s}</AlarmArn>", .{ try c.xml(a, alarm.name), try c.xml(a, alarm.arn) });
        if (alarm.description.len != 0) try out.writer.print("<AlarmDescription>{s}</AlarmDescription>", .{try c.xml(a, alarm.description)});
        try out.writer.print("<AlarmConfigurationUpdatedTimestamp>{s}</AlarmConfigurationUpdatedTimestamp><ActionsEnabled>{}</ActionsEnabled><StateValue>{s}</StateValue><StateReason>{s}</StateReason>", .{ try dates.format(a, alarm.config_updated * 1000, .iso), alarm.actions_enabled, try c.xml(a, alarm.state_value), try c.xml(a, alarm.state_reason) });
        if (alarm.state_reason_data.len != 0) try out.writer.print("<StateReasonData>{s}</StateReasonData>", .{try c.xml(a, alarm.state_reason_data)});
        try out.writer.print("<StateUpdatedTimestamp>{s}</StateUpdatedTimestamp>", .{try dates.format(a, alarm.state_updated * 1000, .iso)});
        if (alarm.metric.len != 0) try out.writer.print("<MetricName>{s}</MetricName>", .{try c.xml(a, alarm.metric)});
        if (alarm.namespace.len != 0) try out.writer.print("<Namespace>{s}</Namespace>", .{try c.xml(a, alarm.namespace)});
        if (alarm.statistic.len != 0) try out.writer.print("<Statistic>{s}</Statistic>", .{try c.xml(a, alarm.statistic)});
        if (alarm.dimensions.len != 0) {
            try out.writer.writeAll("<Dimensions>");
            for (alarm.dimensions) |dim| try out.writer.print("<member><Name>{s}</Name><Value>{s}</Value></member>", .{ try c.xml(a, dim.name), try c.xml(a, dim.value) });
            try out.writer.writeAll("</Dimensions>");
        }
        try out.writer.print("<Period>{d}</Period>", .{alarm.period});
        if (alarm.unit.len != 0) try out.writer.print("<Unit>{s}</Unit>", .{try c.xml(a, alarm.unit)});
        try out.writer.print("<EvaluationPeriods>{d}</EvaluationPeriods><DatapointsToAlarm>{d}</DatapointsToAlarm><Threshold>{s}</Threshold>", .{ alarm.evaluation_periods, alarm.datapoints_to_alarm, try numText(a, alarm.threshold) });
        if (alarm.comparison_operator.len != 0) try out.writer.print("<ComparisonOperator>{s}</ComparisonOperator>", .{try c.xml(a, alarm.comparison_operator)});
        if (!legacy or !eq(alarm.treat_missing_data, "missing")) try out.writer.print("<TreatMissingData>{s}</TreatMissingData>", .{try c.xml(a, alarm.treat_missing_data)});
        inline for (.{ .{ "OKActions", alarm.ok_actions }, .{ "AlarmActions", alarm.alarm_actions }, .{ "InsufficientDataActions", alarm.insufficient_data_actions } }) |pair| {
            if (pair[1].len != 0) {
                try out.writer.print("<{s}>", .{pair[0]});
                for (pair[1]) |item| try out.writer.print("<member>{s}</member>", .{try c.xml(a, item)});
                try out.writer.print("</{s}>", .{pair[0]});
            }
        }
        try out.writer.writeAll("</member>");
    }
    try out.writer.writeAll("</MetricAlarms>");
    return queryEnvelope(a, io, "DescribeAlarms", out.written(), legacy);
}

fn deleteAlarms(db: *Store, a: A, names: []const S) !void {
    for (names) |name| try db.remove(try alarmKey(a, name));
}
fn setAlarmState(db: *Store, a: A, io: c.Io, name: S, state: S, reason: S, reason_data: S) !void {
    var alarm = (try findAlarm(db, a, name)) orelse return error.AlarmNotFound;
    alarm.state_value = state;
    alarm.state_reason = reason;
    alarm.state_reason_data = reason_data;
    alarm.state_updated = c.Io.Timestamp.now(io, .real).toSeconds();
    try saveAlarm(db, a, alarm);
}
fn findAlarmByArn(db: *Store, a: A, arn: S) !?Alarm {
    for (try db.keys(a, "metrics/alarm/")) |key| {
        const alarm = parseAlarmRaw(a, db.get(key) orelse continue) catch continue;
        if (eq(alarm.arn, arn)) return alarm;
    }
    return null;
}
fn tagsJson(a: A, tags: []const Tag) !V {
    var list = V{ .array = .init(a) };
    for (tags) |tag| try list.array.append(try c.from(a, .{ .Key = tag.key, .Value = tag.value }));
    return list;
}
fn tagsXml(a: A, tags: []const Tag) !S {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("<Tags>");
    for (tags) |tag| try out.writer.print("<member><Key>{s}</Key><Value>{s}</Value></member>", .{ try c.xml(a, tag.key), try c.xml(a, tag.value) });
    try out.writer.writeAll("</Tags>");
    return out.written();
}
fn tagAlarm(db: *Store, a: A, io: c.Io, arn: S, add: []const Tag, remove: []const S) !void {
    var alarm = (try findAlarmByArn(db, a, arn)) orelse return;
    var tags: std.ArrayList(Tag) = .empty;
    for (alarm.tags) |tag| {
        var keep = true;
        for (remove) |key| {
            if (eq(key, tag.key)) keep = false;
        }
        if (keep) try tags.append(a, tag);
    }
    for (add) |tag| {
        var replaced = false;
        for (tags.items) |*existing| if (eq(existing.key, tag.key)) {
            existing.value = tag.value;
            replaced = true;
            break;
        };
        if (!replaced) try tags.append(a, tag);
    }
    alarm.tags = tags.items;
    alarm.config_updated = c.Io.Timestamp.now(io, .real).toSeconds();
    try saveAlarm(db, a, alarm);
}

fn queryEnvelope(a: A, io: c.Io, action: S, result: ?S, legacy: bool) !Response {
    var out: std.Io.Writer.Allocating = .init(a);
    if (result) |fragment| {
        if (legacy) {
            try out.writer.print("<{s}Response><{s}Result>{s}</{s}Result><ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></{s}Response>", .{ action, action, fragment, action, try c.uuid(a, io), action });
        } else {
            try out.writer.print("<{s}Response xmlns=\"{s}\"><{s}Result>{s}</{s}Result><ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></{s}Response>", .{ action, ns, action, fragment, action, try c.uuid(a, io), action });
        }
    } else {
        if (legacy) {
            try out.writer.print("<{s}Response><ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></{s}Response>", .{ action, try c.uuid(a, io), action });
        } else {
            try out.writer.print("<{s}Response xmlns=\"{s}\"><ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></{s}Response>", .{ action, ns, try c.uuid(a, io), action });
        }
    }
    return .{ .body = out.written(), .mime = "application/xml" };
}

fn handleJson(db: *Store, a: A, io: c.Io, op: S, r: c.Request) !Response {
    const req = c.requestObject(a, r.body) catch return jsonFault(a, "SerializationException", "Failed to parse the request body.");
    if (eq(op, "PutMetricData")) return putJson(db, a, io, req);
    if (eq(op, "ListMetrics")) return listJson(db, a, req);
    if (eq(op, "GetMetricStatistics")) return statisticsJson(db, a, req);
    if (eq(op, "GetMetricData")) return metricDataJson(db, a, req);
    if (eq(op, "PutMetricAlarm")) return putAlarmJson(db, a, io, req);
    if (eq(op, "DescribeAlarms")) return describeJson(db, a, req);
    if (eq(op, "DeleteAlarms")) {
        try deleteAlarms(db, a, jsonStrings(a, req.object.get("AlarmNames")) catch &.{});
        var response = c.empty();
        response.mime = c.json11;
        return response;
    }
    if (eq(op, "SetAlarmState")) {
        setAlarmState(db, a, io, c.text(req, "AlarmName"), c.text(req, "StateValue"), c.text(req, "StateReason"), c.text(req, "StateReasonData")) catch return jsonFault(a, "ResourceNotFoundException", "Alarm not found.");
        var response = c.empty();
        response.mime = c.json11;
        return response;
    }
    if (eq(op, "ListTagsForResource")) {
        const alarm = (try findAlarmByArn(db, a, requestArn(req))) orelse null;
        var response = try c.toJson(a, .{ .Tags = if (alarm) |value| try tagsJson(a, value.tags) else V{ .array = .init(a) } });
        response.mime = c.json11;
        return response;
    }
    if (eq(op, "TagResource")) {
        try tagAlarm(db, a, io, requestArn(req), jsonTags(a, req.object.get("Tags")) catch &.{}, &.{});
        var response = c.empty();
        response.mime = c.json11;
        return response;
    }
    if (eq(op, "UntagResource")) {
        try tagAlarm(db, a, io, requestArn(req), &.{}, jsonStrings(a, req.object.get("TagKeys")) catch &.{});
        var response = c.empty();
        response.mime = c.json11;
        return response;
    }
    return jsonFault(a, "UnknownOperationException", try fmt(a, "Operation {s} is not supported by CloudWatch.", .{op}));
}

fn handleQuery(db: *Store, a: A, io: c.Io, action: S, r: c.Request, legacy: bool) !Response {
    if (eq(action, "PutMetricData")) return putQuery(db, a, io, r.body, legacy);
    if (eq(action, "ListMetrics")) return listQuery(db, a, io, r.body, legacy);
    if (eq(action, "GetMetricStatistics")) return statisticsQuery(db, a, io, r.body, legacy);
    if (eq(action, "GetMetricData")) return metricDataQuery(db, a, io, r.body, legacy);
    if (eq(action, "PutMetricAlarm")) return putAlarmQuery(db, a, io, r.body, legacy);
    if (eq(action, "DescribeAlarms")) return describeQuery(db, a, io, r.body, legacy);
    if (eq(action, "DeleteAlarms")) {
        try deleteAlarms(db, a, try queryStrings(a, r.body, "AlarmNames."));
        return queryEnvelope(a, io, "DeleteAlarms", null, legacy);
    }
    if (eq(action, "SetAlarmState")) {
        setAlarmState(db, a, io, try c.param(a, r.body, "AlarmName"), try c.param(a, r.body, "StateValue"), try c.param(a, r.body, "StateReason"), try c.param(a, r.body, "StateReasonData")) catch return queryFault(a, io, "ResourceNotFoundException", "Alarm not found.");
        return queryEnvelope(a, io, "SetAlarmState", null, legacy);
    }
    if (eq(action, "ListTagsForResource")) {
        const arn = try c.param(a, r.body, "ResourceARN");
        const alarm = (try findAlarmByArn(db, a, arn)) orelse null;
        return queryEnvelope(a, io, "ListTagsForResource", try tagsXml(a, if (alarm) |value| value.tags else &.{}), legacy);
    }
    if (eq(action, "TagResource")) {
        try tagAlarm(db, a, io, try c.param(a, r.body, "ResourceARN"), try queryTags(a, r.body), &.{});
        return queryEnvelope(a, io, "TagResource", null, legacy);
    }
    if (eq(action, "UntagResource")) {
        const keys = try queryStrings(a, r.body, "TagKeys.");
        try tagAlarm(db, a, io, try c.param(a, r.body, "ResourceARN"), &.{}, keys);
        return queryEnvelope(a, io, "UntagResource", null, legacy);
    }
    return queryFault(a, io, "UnsupportedOperation", try fmt(a, "Operation {s} is not supported by CloudWatch Query.", .{action}));
}

pub fn handle(db: *Store, a: A, io: c.Io, op: S, r: c.Request, legacy: bool) !Response {
    if (op.len != 0) return handleJson(db, a, io, op, r);
    const action = try c.param(a, r.body, "Action");
    if (action.len == 0) return jsonFault(a, "MissingAction", "Action is required.");
    return handleQuery(db, a, io, action, r, legacy);
}

test "metric datapoints aggregate by period and alarms round trip" {
    const t = std.testing;
    var store = Store{ .io = t.io };
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const put = try handle(&store, a, t.io, "PutMetricData", .{ .method = .POST, .path = "metrics", .query = "", .body =
        \\{"Namespace":"App","MetricData":[{"MetricName":"Latency","Value":2,"Unit":"Count","Dimensions":[{"Name":"Env","Value":"test"}]},{"MetricName":"Latency","Value":4,"Unit":"Count","Dimensions":[{"Name":"Env","Value":"test"}]}]}
    }, false);
    try t.expect(put.status.class() == .success);
    const stats = try handle(&store, a, t.io, "GetMetricStatistics", .{ .method = .POST, .path = "metrics", .query = "", .body =
        \\{"Namespace":"App","MetricName":"Latency","Dimensions":[{"Name":"Env","Value":"test"}],"Period":60,"Statistics":["Average","Sum"]}
    }, false);
    try t.expect(std.mem.find(u8, stats.body, "Average") != null);
    try t.expect(std.mem.find(u8, stats.body, "3") != null);
    const alarm = try handle(&store, a, t.io, "PutMetricAlarm", .{ .method = .POST, .path = "metrics", .query = "", .body =
        \\{"AlarmName":"high","MetricName":"Latency","Namespace":"App","Statistic":"Average","Period":60,"EvaluationPeriods":1,"Threshold":3,"ComparisonOperator":"GreaterThanThreshold"}
    }, false);
    try t.expect(alarm.status.class() == .success);
    const described = try handle(&store, a, t.io, "DescribeAlarms", .{ .method = .POST, .path = "metrics", .query = "", .body = "{}" }, false);
    try t.expect(std.mem.find(u8, described.body, "high") != null);
}
