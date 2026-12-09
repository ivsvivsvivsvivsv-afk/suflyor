#!/usr/bin/env python3
"""Тестовый приёмник, повторяющий правила настоящего сервера завода:
PUT / MKCOL / PROPFIND, базовая авторизация, второй PUT с тем же именем -> 412.
Для проверки обрывов: имя с «drop-mid» — на первой попытке рвёт связь на 30% файла;
имя с «drop-after» — принимает файл целиком, но рвёт связь до ответа."""
import base64, hashlib, json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

ROOT = sys.argv[1]
PORT = int(sys.argv[2])
LOGIN, PASSWORD = "test", "test"
LOG = os.path.join(ROOT, "_server_log.jsonl")
os.makedirs(os.path.join(ROOT, "vhod"), exist_ok=True)
lock = threading.Lock()
dropped = set()


def log(**kw):
    kw["t"] = round(time.time(), 2)
    with lock:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps(kw, ensure_ascii=False) + "\n")


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def authed(self):
        h = self.headers.get("Authorization", "")
        if not h.startswith("Basic "):
            return False
        try:
            u, p = base64.b64decode(h[6:]).decode("utf-8").split(":", 1)
        except Exception:
            return False
        return u == LOGIN and p == PASSWORD

    def reply(self, code, body=b"", ctype="text/plain"):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", ctype)
        self.end_headers()
        self.wfile.write(body)

    def path_on_disk(self):
        rel = unquote(self.path.split("?")[0])
        return rel, os.path.normpath(os.path.join(ROOT, rel.lstrip("/")))

    def do_PUT(self):
        if not self.authed():
            log(ev="put", code=401); return self.reply(401)
        rel, disk = self.path_on_disk()
        if not disk.startswith(os.path.join(ROOT, "vhod")):
            return self.reply(403)
        length = int(self.headers.get("Content-Length", "0"))
        name = os.path.basename(rel)
        if os.path.exists(disk):
            # прочитать и выбросить тело, чтобы не рвать соединение
            left = length
            while left > 0:
                chunk = self.rfile.read(min(1 << 20, left))
                if not chunk: break
                left -= len(chunk)
            log(ev="put", name=name, code=412)
            return self.reply(412)
        tmp = disk + ".part"
        got, h = 0, hashlib.sha256()
        first_drop_mid = "drop-mid" in name and name not in dropped
        with open(tmp, "wb") as f:
            while got < length:
                chunk = self.rfile.read(min(1 << 20, length - got))
                if not chunk: break
                f.write(chunk); h.update(chunk); got += len(chunk)
                if first_drop_mid and got >= length * 0.3:
                    break
        if first_drop_mid and got < length:
            dropped.add(name)
            os.remove(tmp)
            log(ev="put", name=name, code="dropped-mid", got=got, of=length)
            self.close_connection = True
            self.connection.close()
            return
        if got != length:
            os.remove(tmp)
            log(ev="put", name=name, code="incomplete", got=got, of=length)
            self.close_connection = True
            return
        os.rename(tmp, disk)
        if "drop-after" in name and name not in dropped:
            dropped.add(name)
            log(ev="put", name=name, code="stored-dropped", size=got, sha256=h.hexdigest())
            self.close_connection = True
            self.connection.close()
            return
        log(ev="put", name=name, code=201, size=got, sha256=h.hexdigest())
        self.reply(201)

    def do_PROPFIND(self):
        if not self.authed():
            return self.reply(401)
        rel, disk = self.path_on_disk()
        if os.path.isfile(disk):
            size = os.path.getsize(disk)
            body = f'<?xml version="1.0"?><D:multistatus xmlns:D="DAV:"><D:response><D:href>{rel}</D:href><D:propstat><D:prop><D:getcontentlength>{size}</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>'
        elif os.path.isdir(disk):
            body = f'<?xml version="1.0"?><D:multistatus xmlns:D="DAV:"><D:response><D:href>{rel}</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>'
        else:
            return self.reply(404)
        n = int(self.headers.get("Content-Length", "0"))
        if n: self.rfile.read(n)
        log(ev="propfind", name=os.path.basename(rel))
        self.reply(207, body.encode("utf-8"), "application/xml; charset=utf-8")

    def do_MKCOL(self):
        if not self.authed(): return self.reply(401)
        rel, disk = self.path_on_disk()
        os.makedirs(disk, exist_ok=True)
        self.reply(201)

    def _no(self):
        self.reply(405)
    do_GET = do_DELETE = do_MOVE = do_COPY = do_POST = do_HEAD = _no


ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
