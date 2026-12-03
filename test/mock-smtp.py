"""Mock SMTP server standing in for the tenant's MX behind an Exchange inbound
connector, for the smoke test. Usage: mock-smtp.py <port> <certdir> <statedir>

Offers STARTTLS with <certdir>/cert.pem and key.pem. Every accepted message is
written to <statedir>/messages/<n>.eml, preceded by X-Mock-Mail-From,
X-Mock-Rcpt-To and X-Mock-TLS lines. A recipient whose local part starts with
"reject" is refused with 550, as Exchange refuses an unknown recipient.
"""
import os
import socketserver
import ssl
import sys
import threading

PORT, CERTDIR, STATEDIR = int(sys.argv[1]), sys.argv[2], sys.argv[3]
MESSAGES = os.path.join(STATEDIR, "messages")
os.makedirs(MESSAGES, exist_ok=True)
CONTEXT = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
CONTEXT.load_cert_chain(os.path.join(CERTDIR, "cert.pem"), os.path.join(CERTDIR, "key.pem"))
LOCK = threading.Lock()


class Session(socketserver.StreamRequestHandler):
    def reply(self, line):
        self.wfile.write((line + "\r\n").encode())
        self.wfile.flush()

    def handle(self):
        tls, sender, rcpts = "none", None, []
        self.reply("220 mocksmtp ESMTP")
        while True:
            raw = self.rfile.readline()
            if not raw:
                return
            line = raw.decode("utf-8", "replace").rstrip("\r\n")
            verb = line[:4].upper()
            if verb in ("EHLO", "HELO"):
                lines = ["mocksmtp"] + ([] if tls != "none" else ["STARTTLS"]) + ["8BITMIME"]
                for item in lines[:-1]:
                    self.wfile.write(("250-" + item + "\r\n").encode())
                self.reply("250 " + lines[-1])
            elif line.upper() == "STARTTLS" and tls == "none":
                self.reply("220 2.0.0 ready")
                conn = CONTEXT.wrap_socket(self.request, server_side=True)
                self.request = conn
                self.rfile = conn.makefile("rb")
                self.wfile = conn.makefile("wb")
                tls = conn.version()
            elif line.upper().startswith("MAIL FROM:"):
                sender, rcpts = line[10:].strip().strip("<>").split(">")[0], []
                self.reply("250 2.1.0 ok")
            elif line.upper().startswith("RCPT TO:"):
                rcpt = line[8:].strip().strip("<>").split(">")[0]
                if rcpt.lower().startswith("reject"):
                    self.reply("550 5.1.1 " + rcpt + ": recipient not found")
                else:
                    rcpts.append(rcpt)
                    self.reply("250 2.1.5 ok")
            elif verb == "DATA":
                if not rcpts:
                    self.reply("503 5.5.1 no valid recipients")
                    continue
                self.reply("354 go ahead")
                body = []
                while True:
                    data = self.rfile.readline()
                    if not data or data.rstrip(b"\r\n") == b".":
                        break
                    body.append(data[1:] if data.startswith(b"..") else data)
                with LOCK:
                    n = len(os.listdir(MESSAGES)) + 1
                    with open(os.path.join(MESSAGES, "%d.eml" % n), "wb") as f:
                        f.write(("X-Mock-Mail-From: %s\r\nX-Mock-Rcpt-To: %s\r\nX-Mock-TLS: %s\r\n"
                                 % (sender, " ".join(rcpts), tls)).encode())
                        f.writelines(body)
                self.reply("250 2.0.0 queued as %d" % n)
            elif verb == "RSET":
                sender, rcpts = None, []
                self.reply("250 2.0.0 ok")
            elif verb == "NOOP":
                self.reply("250 2.0.0 ok")
            elif verb == "QUIT":
                self.reply("221 2.0.0 bye")
                return
            else:
                self.reply("502 5.5.2 not implemented")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


Server(("0.0.0.0", PORT), Session).serve_forever()
