#!/usr/bin/env python3
"""Generates the three provisioned Grafana dashboards (JSON is committed; this keeps it reviewable).

Usage: python3 monitoring/grafana/generate_dashboards.py
"""
import json
import pathlib

OUT = pathlib.Path(__file__).parent / "dashboards"
PROM = {"type": "prometheus", "uid": "prometheus"}
LOKI = {"type": "loki", "uid": "loki"}


class Board:
    def __init__(self, uid, title, tags, variables=None):
        self.d = {
            "uid": uid, "title": title, "tags": tags, "schemaVersion": 39, "version": 1,
            "editable": False, "graphTooltip": 1, "refresh": "10s",
            "time": {"from": "now-30m", "to": "now"},
            "templating": {"list": variables or []},
            "annotations": {"list": []}, "panels": [],
        }
        self._id = 0

    def add(self, panel, x, y, w, h):
        self._id += 1
        panel.update(id=self._id, gridPos={"x": x, "y": y, "w": w, "h": h})
        self.d["panels"].append(panel)

    def save(self, name):
        (OUT / name).write_text(json.dumps(self.d, indent=2) + "\n")


def target(expr, legend="", ds=PROM, ref="A", **kw):
    return {"datasource": ds, "expr": expr, "legendFormat": legend, "refId": ref, **kw}


def ts(title, targets, unit="short", desc="", stack=False, minv=None, maxv=None, thresholds=None):
    custom = {"lineWidth": 1, "fillOpacity": 15, "showPoints": "never"}
    if stack:
        custom["stacking"] = {"mode": "normal"}
    defaults = {"unit": unit, "custom": custom}
    if minv is not None:
        defaults["min"] = minv
    if maxv is not None:
        defaults["max"] = maxv
    if thresholds:
        defaults["thresholds"] = {"mode": "absolute", "steps": thresholds}
        custom["thresholdsStyle"] = {"mode": "line"}
    return {"type": "timeseries", "title": title, "description": desc, "datasource": PROM,
            "targets": targets, "fieldConfig": {"defaults": defaults, "overrides": []},
            "options": {"legend": {"displayMode": "table", "placement": "bottom", "calcs": ["lastNotNull", "max"]},
                        "tooltip": {"mode": "multi", "sort": "desc"}}}


def stat(title, expr, unit="short", steps=None, desc=""):
    steps = steps or [{"color": "green", "value": None}]
    return {"type": "stat", "title": title, "description": desc, "datasource": PROM,
            "targets": [target(expr)],
            "fieldConfig": {"defaults": {"unit": unit, "thresholds": {"mode": "absolute", "steps": steps}}, "overrides": []},
            "options": {"colorMode": "value", "graphMode": "area", "reduceOptions": {"calcs": ["lastNotNull"]}}}


def bargauge(title, expr, legend, unit="percentunit", desc=""):
    return {"type": "bargauge", "title": title, "description": desc, "datasource": PROM,
            "targets": [target(expr, legend, instant=True)],
            "fieldConfig": {"defaults": {"unit": unit, "min": 0, "max": 1, "thresholds": {"mode": "absolute", "steps": [
                {"color": "green", "value": None}, {"color": "orange", "value": 0.75}, {"color": "red", "value": 0.9}]}},
                "overrides": []},
            "options": {"displayMode": "gradient", "orientation": "horizontal", "reduceOptions": {"calcs": ["lastNotNull"]}}}


def logs(title, expr, desc=""):
    return {"type": "logs", "title": title, "description": desc, "datasource": LOKI,
            "targets": [{"datasource": LOKI, "expr": expr, "refId": "A", "queryType": "range"}],
            "options": {"showTime": True, "wrapLogMessage": True, "enableLogDetails": True,
                        "sortOrder": "Descending", "dedupStrategy": "none", "prettifyLogMessage": False}}


RED_AT = lambda v: [{"color": "green", "value": None}, {"color": "red", "value": v}]  # noqa: E731

# ---------------------------------------------------------------- Application
b = Board("app-overview", "Application", ["app", "red"])
b.add(stat("Instances up", 'sum(up{job="app"})', steps=[{"color": "red", "value": None}, {"color": "green", "value": 1}]), 0, 0, 4, 4)
b.add(stat("Request rate", 'sum(rate(http_requests_total[1m]))', "reqps"), 4, 0, 5, 4)
b.add(stat("Error ratio (5xx)", 'sum(rate(http_request_errors_total[5m])) / sum(rate(http_requests_total[5m]))',
           "percentunit", [{"color": "green", "value": None}, {"color": "orange", "value": 0.01}, {"color": "red", "value": 0.05}],
           "Red at 5% = the AppHighErrorRate alert threshold."), 9, 0, 5, 4)
b.add(stat("p95 latency", 'histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket[5m])))', "s",
           [{"color": "green", "value": None}, {"color": "red", "value": 0.5}], "Red at 500ms = AppHighLatencyP95 threshold."), 14, 0, 5, 4)
b.add(stat("Logged errors (last 5m)", 'sum(count_over_time({service="app", level="error"}[5m]))', "short",
           [{"color": "green", "value": None}, {"color": "red", "value": 1}]) | {"datasource": LOKI, "targets": [
               {"datasource": LOKI, "expr": 'sum(count_over_time({service="app", level="error"}[5m]))', "refId": "A", "queryType": "instant"}]},
      19, 0, 5, 4)
b.add(ts("Request rate by status", [target('sum by (status) (rate(http_requests_total[1m]))', "{{status}}")], "reqps", stack=True), 0, 4, 12, 8)
b.add(ts("Error rate (5xx)", [target('sum by (path) (rate(http_request_errors_total[1m]))', "{{path}}"),
                              target('sum(rate(http_request_errors_total[1m])) / sum(rate(http_requests_total[1m]))', "ratio", ref="B")],
         "short", "Errors per second by route template; 'ratio' is the overall 5xx share (0-1)."), 12, 4, 12, 8)
b.add(ts("Latency p50 / p95 / p99", [
    target(f'histogram_quantile({q}, sum by (le) (rate(http_request_duration_seconds_bucket[1m])))', f"p{int(q*100)}", ref=r)
    for q, r in ((0.5, "A"), (0.95, "B"), (0.99, "C"))], "s"), 0, 12, 12, 8)
b.add(ts("Log volume by level (Loki)", [target('sum by (level) (count_over_time({service="app"}[1m]))', "{{level}}", LOKI, queryType="range")],
         "short", "Same time axis as the metric panels: an error spike shows up here too.", stack=True) | {"datasource": LOKI}, 12, 12, 12, 8)
b.add(logs("Error logs (level=error)", '{service="app", level="error"}',
           "Click a log line > fields to see path, status, method (structured metadata)."), 0, 20, 12, 10)
b.add(logs("All app logs", '{service="app"} | json | path != "/health"', "Health-check noise filtered out."), 12, 20, 12, 10)
b.save("application.json")

# ---------------------------------------------------------------- Host
FS = 'fstype!~"tmpfs|overlay|squashfs|ramfs"'
b = Board("host-overview", "Host (Node Exporter)", ["host", "node"])
b.add(stat("CPU usage", '100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[1m])))', "percent",
           [{"color": "green", "value": None}, {"color": "orange", "value": 70}, {"color": "red", "value": 90}]), 0, 0, 6, 4)
b.add(stat("Memory usage", '100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)', "percent",
           [{"color": "green", "value": None}, {"color": "orange", "value": 75}, {"color": "red", "value": 90}]), 6, 0, 6, 4)
b.add(stat("Load (1m)", 'node_load1', "short"), 12, 0, 6, 4)
b.add(stat("Uptime", 'time() - node_boot_time_seconds', "s"), 18, 0, 6, 4)
b.add(ts("CPU usage by mode", [target('100 * sum by (mode) (rate(node_cpu_seconds_total{mode!="idle"}[1m])) / count(count by (cpu) (node_cpu_seconds_total))', "{{mode}}")],
         "percent", stack=True, maxv=100, minv=0), 0, 4, 12, 8)
b.add(ts("Memory", [target('node_memory_MemTotal_bytes', "total"),
                    target('node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes', "used", ref="B"),
                    target('node_memory_Cached_bytes', "page cache", ref="C")], "bytes"), 12, 4, 12, 8)
b.add(ts("Disk usage by mountpoint", [target(f'100 * (1 - node_filesystem_avail_bytes{{{FS}}} / node_filesystem_size_bytes{{{FS}}})', "{{mountpoint}}")],
         "percent", "Line at 80% = HostDiskUsageHigh alert threshold.", minv=0, maxv=100,
         thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 80}]), 0, 12, 12, 8)
b.add(ts("Disk I/O", [target('sum(rate(node_disk_read_bytes_total[1m]))', "read"),
                      target('sum(rate(node_disk_written_bytes_total[1m]))', "write", ref="B")], "Bps"), 12, 12, 12, 8)
NET = 'device!~"lo|veth.*|docker.*|br-.*"'
b.add(ts("Network throughput", [target(f'sum by (device) (rate(node_network_receive_bytes_total{{{NET}}}[1m]))', "rx {{device}}"),
                                target(f'-sum by (device) (rate(node_network_transmit_bytes_total{{{NET}}}[1m]))', "tx {{device}}", ref="B")], "Bps",
         "Receive positive, transmit negative. Note: node-exporter runs in a bridge network namespace (see README)."), 0, 20, 12, 8)
b.add(ts("Load average", [target('node_load1', "1m"), target('node_load5', "5m", ref="B"), target('node_load15', "15m", ref="C")]), 12, 20, 12, 8)
b.save("host.json")

# ---------------------------------------------------------------- Containers
var = {"name": "container", "label": "Container", "type": "query", "datasource": PROM, "multi": True, "includeAll": True,
       "allValue": ".+", "refresh": 2, "sort": 1, "current": {"selected": True, "text": "All", "value": "$__all"},
       "query": {"query": 'label_values(container_memory_working_set_bytes{name!=""}, name)', "refId": "v"}}
C = 'name=~"$container", name!=""'
b = Board("containers-overview", "Containers (cAdvisor)", ["containers", "cadvisor"], [var])
b.add(bargauge("Memory usage vs limit", f'container_memory_working_set_bytes{{{C}}} / (container_spec_memory_limit_bytes{{{C}}} > 0)', "{{name}}",
               desc="Working set / configured limit. Containers without a limit are omitted. Red at 90% = ContainerMemoryNearLimit."), 0, 0, 24, 5)
b.add(ts("CPU usage per container (cores)", [target(f'sum by (name) (rate(container_cpu_usage_seconds_total{{{C}}}[1m]))', "{{name}}")], "short"), 0, 5, 12, 8)
b.add(ts("Memory working set per container", [target(f'container_memory_working_set_bytes{{{C}}}', "{{name}}"),
                                              target(f'container_spec_memory_limit_bytes{{{C}}} > 0', "limit {{name}}", ref="B")], "bytes",
         "Dashed-style comparison: usage next to the configured limit."), 12, 5, 12, 8)
b.add(ts("Memory % of limit", [target(f'100 * container_memory_working_set_bytes{{{C}}} / (container_spec_memory_limit_bytes{{{C}}} > 0)', "{{name}}")],
         "percent", minv=0, maxv=100, thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 90}]), 0, 13, 12, 8)
b.add(ts("Network I/O per container", [target(f'sum by (name) (rate(container_network_receive_bytes_total{{{C}}}[1m]))', "rx {{name}}"),
                                       target(f'-sum by (name) (rate(container_network_transmit_bytes_total{{{C}}}[1m]))', "tx {{name}}", ref="B")], "Bps"), 12, 13, 12, 8)
b.add(logs("Container logs (selected containers)", '{container=~"$container"}'), 0, 21, 24, 10)
b.save("containers.json")
print("dashboards written to", OUT)
