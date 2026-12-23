#!/usr/bin/env python3
"""Live view of module 12, started by ./12-spire.sh gui.

Runs on the Mac and only listens on 127.0.0.1. Every few seconds it makes real login
attempts from the pods in your lab with "kubectl exec", and the buttons run the same
07-policy.sh and 12-spire.sh commands you would type. Standard library only.
"""
import json, os, re, secrets, ssl, subprocess, sys, tempfile, threading, time, webbrowser
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
LAB = os.path.dirname(HERE)
PORT = int(os.environ.get("GUI_PORT", "8095"))
TOKEN = secrets.token_urlsafe(24)     # stops other web pages from pressing the buttons
NS = "demo"

SQL = ("select 'OK', current_user, coalesce(version,''), coalesce(client_dn,''), "
       "coalesce(client_serial::text,'') from pg_stat_ssl where pid=pg_backend_pid()")
PY = ("import os,psycopg\n"
      "try:\n"
      " with psycopg.connect(os.environ['DSN']) as c: print('|'.join(c.execute(\"\"\"" + SQL + "\"\"\").fetchone()))\n"
      "except Exception as e: print(e)")
BASE = "host=db user=app dbname=appdb connect_timeout=3"
CERT = BASE + " sslmode=verify-full sslrootcert=/certs/ca.crt sslcert=/certs/tls.crt sslkey=/certs/tls.key"
PW = ["env", "PGPASSWORD=apppass", "psql", BASE, "-tAc", SQL]

# target pod, label Cilium sees, how it logs in
CALLERS = {
    "dbstatus":   dict(exec=["deploy/dbstatus", "-c", "app"], app="dbstatus", cert=True,
                       cmd=["python", "-c", PY], how="its SPIRE certificate"),
    "stranger":   dict(exec=["stranger", "-c", "psql"], app="stranger", cert=True,
                       cmd=["psql", CERT, "-tAc", SQL], how="its SPIRE certificate"),
    "intruder":   dict(exec=["intruder"], app="intruder", cert=False, cmd=PW, how="the password apppass"),
    "web-client": dict(exec=["web-client"], app="web", cert=False, cmd=PW, how="the password apppass"),
}
ACTIONS = {
    "policy-off":   ["bash", "07-policy.sh", "off"],
    "policy-on":    ["bash", "07-policy.sh", "on"],
    "policy-allow": ["bash", "07-policy.sh", "allow"],
    "lock":         ["bash", "12-spire.sh", "lock"],
    "unlock":       ["bash", "12-spire.sh", "unlock"],
}

lock = threading.Lock()
state = {"callers": {}, "policy": None, "mode": None, "spire": {}, "error": None, "checked": None}
job = {"name": None, "running": False, "log": [], "code": None}
last_view = 0.0


def run(args, timeout=15):
    """Return (exit code, stdout, stderr). Never raises for a failing command."""
    try:
        p = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout.strip(), p.stderr.strip()
    except subprocess.TimeoutExpired:
        return 124, "", "no answer from kubectl within %d s" % timeout


def judge(out):
    """Turn what the login attempt printed into three gates: network, proof, name."""
    if out.startswith("OK|"):
        return "in", ["yes", "yes", "yes"]
    if "certificate authentication failed" in out:
        return "unlisted", ["yes", "yes", "no"]
    if "valid client certificate" in out or "no pg_hba.conf entry" in out:
        return "noproof", ["yes", "no", "skip"]
    if "timeout expired" in out:
        return "timeout", ["no", "skip", "skip"]
    return "error", ["wait", "skip", "skip"]


def read_cert(target):
    code, pem, _ = run(["kubectl", "-n", NS, "exec"] + target + ["--", "cat", "/certs/tls.crt"])
    if code or "BEGIN CERTIFICATE" not in pem:
        return None
    first = pem[: pem.index("-----END CERTIFICATE-----")] + "-----END CERTIFICATE-----\n"
    with tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False) as f:
        f.write(first)
    try:
        c = ssl._ssl._test_decode_cert(f.name)
    finally:
        os.unlink(f.name)
    names = dict(c.get("subjectAltName", ()))
    return {"id": names.get("URI"), "cn": dict(x[0] for x in c["subject"]).get("commonName"),
            "serial": c["serialNumber"], "from": ssl.cert_time_to_seconds(c["notBefore"]),
            "to": ssl.cert_time_to_seconds(c["notAfter"])}


def probe(name):
    c = CALLERS[name]
    code, out, err = run(["kubectl", "-n", NS, "exec"] + c["exec"] + ["--"] + c["cmd"])
    text = out if out else re.sub(r"\n?command terminated with exit code \d+", "", err)
    result, gates = judge(text)
    return {"result": result, "gates": gates, "raw": text[:600], "how": c["how"], "app": c["app"],
            "cert": read_cert(c["exec"]) if c["cert"] else None}


def read_policy():
    code, out, err = run(["kubectl", "-n", NS, "get", "cnp", "-o", "name"])
    if code:
        return None, err
    if "db-only-from-web" not in out:
        return "off", None
    return ("allow" if "db-allow-dbstatus" in out else "on"), None


def read_spire():
    base = ["kubectl", "-n", "spire-system", "exec", "spire-server-0", "-c", "spire-server", "--", "spire-server"]
    path = lambda i: "spiffe://%s%s" % (i.get("trust_domain", ""), i.get("path", ""))
    try:
        agents = json.loads(run(base + ["agent", "list", "-output", "json"])[1]).get("agents", [])
        entries = json.loads(run(base + ["entry", "show", "-output", "json"])[1]).get("entries", [])
    except ValueError:
        return None
    return {"agents": [{"id": path(a["id"]), "type": a.get("attestation_type"),
                        "to": int(a.get("x509svid_expires_at") or 0)} for a in agents],
            "entries": [{"id": path(e["spiffe_id"]), "dns": e.get("dns_names") or [],
                         "sel": ["%s:%s" % (s["type"], s["value"]) for s in e.get("selectors") or []]} for e in entries]}


def poll():
    spire_at = 0.0
    with ThreadPoolExecutor(8) as pool:
        while True:
            if time.time() - last_view > 20:      # nobody is looking: leave the cluster alone
                time.sleep(0.5)
                continue
            policy_f = pool.submit(read_policy)
            probes = {n: pool.submit(probe, n) for n in CALLERS}
            if time.time() - spire_at > 20:
                got = read_spire()
                if got:
                    with lock:
                        state["spire"] = got
                spire_at = time.time()
            callers = {n: f.result() for n, f in probes.items()}
            policy, error = policy_f.result()
            # web-client is always let through by the policy, so its login shows the DB's mode.
            web = callers["web-client"]["result"]
            mode = {"in": "mixed", "noproof": "strict"}.get(web)
            with lock:
                state.update(callers=callers, policy=policy, error=error, mode=mode, checked=time.time())
            time.sleep(2)


def start_job(name):
    with lock:
        if job["running"]:
            return False
        job.update(name=name, running=True, log=["$ ./" + " ".join(ACTIONS[name][1:])], code=None)

    def work():
        code = 1
        try:
            p = subprocess.Popen(ACTIONS[name], cwd=LAB, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True)
            for line in p.stdout:
                with lock:
                    job["log"].append(line.rstrip()[:300])
            code = p.wait()
        except OSError as e:
            with lock:
                job["log"].append(str(e))
        with lock:
            job.update(running=False, code=code)
    threading.Thread(target=work, daemon=True).start()
    return True


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def local(self):
        ok = self.headers.get("Host") in ("127.0.0.1:%d" % PORT, "localhost:%d" % PORT)
        if not ok:
            self.reply(403, {"error": "local use only"})
        return ok

    def do_GET(self):
        global last_view
        if not self.local():
            return
        if self.path == "/":
            with open(os.path.join(HERE, "gui.html"), encoding="utf-8") as f:
                self.reply(200, f.read().replace("__TOKEN__", TOKEN).encode(), "text/html; charset=utf-8")
        elif self.path == "/api/state":
            last_view = time.time()
            with lock:
                self.reply(200, dict(state, job=dict(job, log=job["log"][-14:]), now=time.time()))
        else:
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        if not self.local():
            return
        name = self.path.rsplit("/", 1)[-1]
        if self.headers.get("X-Token") != TOKEN or name not in ACTIONS:
            self.reply(403, {"error": "refused"})
        elif start_job(name):
            self.reply(200, {"ok": True})
        else:
            self.reply(409, {"error": "another command is still running"})


if __name__ == "__main__":
    try:
        server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    except OSError as e:
        sys.exit("Port %d is not free (%s). Try: GUI_PORT=8096 ./12-spire.sh gui" % (PORT, e))
    threading.Thread(target=poll, daemon=True).start()
    url = "http://localhost:%d" % PORT
    print("Live demo at %s   (Ctrl+C stops it, your lab stays as it is)" % url, flush=True)
    if not os.environ.get("GUI_NO_OPEN"):
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print()
