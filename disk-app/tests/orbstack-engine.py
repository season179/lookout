# A small Docker engine for tests/orbstack.sh. It keeps its items in engine.json, in the folder where it starts.
# rules.json changes some answers: [{"match": REGEX, "skip": N, "times": N, ...}]. `match` sees "METHOD /path".
#   "edit": {ID: {field: value}} changes items first. "hang": seconds. "drop": true closes without a reply, after the work.
#   "status": code answers without the work. "body": text replaces the answer.
import datetime, http.server, json, os, re, socketserver, threading, time, urllib.parse

lock, seen, rules_time = threading.RLock(), {}, None

def load(): return json.load(open("engine.json"))
def save(engine):
    with open("engine.new", "w") as f: json.dump(engine, f)
    os.replace("engine.new", "engine.json")

def rule(line):
    """The first rule that applies to this request now."""
    global rules_time
    if not os.path.exists("rules.json"): return {}
    changed = os.stat("rules.json").st_mtime_ns
    if changed != rules_time: rules_time = changed; seen.clear()
    for index, one in enumerate(json.load(open("rules.json"))):
        if re.search(one["match"], line):
            seen[index] = seen.get(index, 0) + 1
            if one.get("skip", 0) < seen[index] <= one.get("skip", 0) + one.get("times", 1): return one
    return {}

def mounts(box):
    return [{"Type": "volume", "Name": v, "Source": f"/var/lib/docker/volumes/{v}/_data"} for v in box.get("volumes", [])] + \
           [{"Type": "bind", "Source": s} for s in box.get("binds", [])]
def row(box):
    return {"Id": box["id"], "Names": ["/" + box["name"]], "ImageID": box["image"], "State": box["state"], "Created": 1767225600,
            "Labels": box["labels"], "Mounts": mounts(box), "HostConfig": {"NetworkMode": "bridge"}, "Command": "secret"}
def detail(box):
    up = box["state"] == "running"
    return {"Id": box["id"], "Name": "/" + box["name"], "Created": "2026-01-01T00:00:00Z", "Image": box["image"], "SizeRw": 120000000,
            "Config": {"Labels": box["labels"], "Env": ["TOKEN=secret"]}, "ExecIDs": None,
            "HostConfig": {"AutoRemove": False, "RestartPolicy": {"Name": "no"}, "NetworkMode": "bridge", "PidMode": box.get("pid", ""), "IpcMode": "private",
                           "VolumesFrom": None, "Links": None},
            "State": {"Status": box["state"], "Running": up, "Paused": False, "Restarting": False, "Dead": False, "Pid": 7 if up else 0,
                      "StartedAt": box["started"], "FinishedAt": box["finished"]}}
def volume(one, boxes, usage):
    value = {"Name": one["name"], "Driver": "local", "Scope": "local", "Mountpoint": f"/var/lib/docker/volumes/{one['name']}/_data",
             "CreatedAt": one["created"], "Labels": one["labels"], "Options": None}
    if usage: value["UsageData"] = {"Size": 30000000, "RefCount": sum(one["name"] in b.get("volumes", []) for b in boxes)}
    return value

def answer(method, path, query):
    engine = load()
    boxes, volumes = engine["containers"], engine["volumes"]
    box = next((b for b in boxes if len(path) > 1 and path[1] in (b["id"], b["name"])), None)
    one = next((v for v in volumes if len(path) > 1 and path[1] == v["name"]), None)
    if method == "DELETE" and path[0] == "containers":
        if not box: return 404, {}
        if box["state"] == "running": return 409, {}
        save({**engine, "containers": [b for b in boxes if b is not box]})
        return 204, None
    if method == "DELETE" and path[0] == "volumes":
        if not one: return 404, {}
        if any(one["name"] in b.get("volumes", []) for b in boxes): return 409, {}
        save({**engine, "volumes": [v for v in volumes if v is not one]})
        return 204, None
    if path == ["info"]:
        now = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).isoformat()
        return 200, {"ID": "7d5f3c1e-0000-4000-8000-000000000001", "Name": "orbstack", "OperatingSystem": "OrbStack", "SystemTime": now,
                     "ServerVersion": "29.0.0", "DockerRootDir": "/var/lib/docker", "Containers": len(boxes), "Swarm": {"LocalNodeState": "inactive"}, **engine.get("info", {})}
    if path == ["containers", "json"] and query.get("all") == ["1"]: return 200, [row(b) for b in boxes]
    if len(path) == 3 and path[0] == "containers" and path[2] == "json": return (200, detail(box)) if box else (404, {})
    if len(path) == 3 and path[0] == "images": return 200, {"Id": path[1], "Config": {"Labels": engine["images"][path[1]]} if path[1] in engine["images"] else {}}
    if path == ["images", "json"]:
        if query != {"filters": ['{"label":["local.lookout.image=disposable-test"]}']}: return 500, {}
        return 200, engine.get("marked", [])
    if path == ["system", "df"] and query.get("type") == ["volume"]:
        return 200, {"VolumeUsage": {"TotalCount": len(volumes), "Items": [volume(v, boxes, True) for v in volumes]} if volumes else {}}
    if path == ["system", "df"] and query.get("type") == ["build-cache"]:
        return 200, {"BuildCacheUsage": {"TotalCount": 2, "Items": [{"Size": 16 * 10**9, "Shared": False, "InUse": True}, {"Size": 10**9, "Shared": True, "InUse": False}]}}
    if path == ["volumes"]:
        if query not in ({}, {"filters": ['{"dangling":["true"]}']}): return 500, {}
        return 200, {"Volumes": [volume(v, boxes, False) for v in volumes if not query or not any(v["name"] in b.get("volumes", []) for b in boxes)], "Warnings": None}
    if len(path) == 2 and path[0] == "volumes": return (200, volume(one, boxes, False)) if one else (404, {})
    return 500, {}

class Api(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def address_string(self): return "test"
    def log_message(self, *args): pass
    def serve(self):
        self.close_connection = True
        with lock:
            with open("api.log", "a") as f: f.write(f"{self.command} {self.path}\n")
            one = rule(f"{self.command} {self.path}")
            if "edit" in one:
                engine = load()
                for box in engine["containers"]: box.update(one["edit"].get(box["id"], {}))
                save(engine)
            if "status" in one: status, body = one["status"], {}
            else:
                url = urllib.parse.urlsplit(self.path)
                path = [p for p in url.path.split("/") if p]
                # The daily check always names its API version. The disk report does not.
                status, body = answer(self.command, path[1:], urllib.parse.parse_qs(url.query)) if path[0] == "v1.52" else (500, {})
        time.sleep(one.get("hang", 0))
        with open("api.log", "a") as f: f.write(f"DONE {self.command} {self.path}\n")
        if one.get("drop"): return
        text = b"" if body is None else one.get("body", json.dumps(body)).encode()
        try:
            self.send_response(status)
            if status != 204: self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close"); self.end_headers()
            if status != 204: self.wfile.write((b"%x\r\n%s\r\n" % (len(text), text) if text else b"") + b"0\r\n\r\n")
        except OSError: pass
    do_GET = do_DELETE = do_POST = do_PUT = do_HEAD = serve

class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
Server(".orbstack/run/docker.sock", Api).serve_forever()
