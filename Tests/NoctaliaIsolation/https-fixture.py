"""Exercise the installed distribution's libcurl and certificate store on loopback."""

import http.server
import json
import os
import pathlib
import ssl
import subprocess
import sys
import tempfile
import threading
import time


class FixtureServer(http.server.ThreadingHTTPServer):
    followed: bool = False
    events: pathlib.Path
    first_wallet: str | None = None


class Fixture(http.server.BaseHTTPRequestHandler):
    def handle(self) -> None:
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError):
            pass

    def do_GET(self) -> None:
        assert isinstance(self.server, FixtureServer)
        token = self.headers.get("Authorization", "")
        if token.startswith("Bearer fixture-private-") or self.path.startswith(
            "/api/v1/"
        ):
            with self.server.events.open("a") as log:
                print(self.path.split("?")[0], file=log)
            if self.path == "/api/oauth/profile":
                self.fixture_reply(
                    {
                        "account": {"uuid": "first", "email": "first@example.invalid"},
                        "organization": {"uuid": "lab"},
                    }
                )
            elif self.path.startswith("/api/oauth/usage"):
                if (self.server.events.parent / "hold-claude").exists():
                    self.fixture_reply({}, 429)
                else:
                    self.fixture_reply(
                        {
                            "cedar_ember": {
                                "eligible": True,
                                "grants": [
                                    {
                                        "resets_left": 2,
                                        "type": "weekly",
                                        "paused": False,
                                    }
                                ],
                            }
                        }
                    )
            elif self.path == "/api/v1/credits" and token.startswith("Bearer "):
                if self.server.first_wallet is None:
                    self.server.first_wallet = token
                self.fixture_reply(
                    {
                        "data": {
                            "total_credits": 37
                            if token == self.server.first_wallet
                            else 81,
                            "total_usage": 0,
                        }
                    }
                )
            elif self.path == "/api/v1/key":
                self.fixture_reply({}, 429)
            else:
                self.send_error(404)
        elif self.path == "/api/oauth/profile?redirect":
            self.send_response(302)
            self.send_header(
                "Location", "https://api.anthropic.com/api/oauth/profile?followed"
            )
            self.send_header("Retry-After", "120")
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif self.path == "/api/oauth/profile?oversized":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"x" * (4 * 1024 * 1024 + 1))
        elif self.path == "/api/oauth/profile?slow":
            self.send_response(200)
            self.end_headers()
            time.sleep(14)
        elif self.path == "/api/oauth/profile":
            self.send_response(200)
            self.send_header("Content-Length", "8")
            self.end_headers()
            self.wfile.write(b"verified")
        else:
            self.server.followed = True
            self.send_error(404)

    def fixture_reply(self, body: dict, status: int = 200) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        if status == 429:
            self.send_header("Retry-After", "3600")
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, format: str, *args: object) -> None:
        pass


def run_client(directory: pathlib.Path, helper: str | None) -> None:
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(directory / "ca.pem", directory / "key.pem")
    with FixtureServer(("127.0.0.1", 443), Fixture) as server:
        server.events = directory / "requests"
        server.events.touch()
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            probe = subprocess.check_output(
                [
                    "curl",
                    "--fail",
                    "--silent",
                    "--show-error",
                    "--max-time",
                    "3",
                    "https://api.anthropic.com/api/oauth/profile",
                ]
            )
            if probe != b"verified":
                raise RuntimeError(
                    "The local fixture endpoint did not return its marker."
                )
            result = subprocess.run(
                ["swift", "test", "--skip-build", "--filter", "isolatedHTTPS"],
                check=False,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=50,
                env={**os.environ, "PROMPTFUEL_LOOPBACK_TLS": "1"},
            )
            print(result.stdout, end="")
            result.check_returncode()
            if "1 test in 1 suite passed" not in result.stdout:
                raise RuntimeError("The loopback HTTPS check did not execute.")
            if helper:
                subprocess.run(
                    [
                        "setpriv",
                        "--no-new-privs",
                        "--ambient-caps=-all",
                        "--inh-caps=-all",
                        "Tests/NoctaliaIsolation/secret-service.sh",
                        helper,
                        str(directory),
                    ],
                    check=True,
                    timeout=120,
                )
        finally:
            server.shutdown()
            thread.join()
    if server.followed:
        raise RuntimeError("Authenticated transport followed a redirect.")


def main() -> None:
    if sys.argv[1:2] == ["--inside"]:
        if len(sys.argv) not in (3, 4):
            raise SystemExit("usage: https-fixture.py --inside DIRECTORY [HELPER]")
        run_client(
            pathlib.Path(sys.argv[2]), sys.argv[3] if len(sys.argv) == 4 else None
        )
        return
    if len(sys.argv) > 2:
        raise SystemExit("usage: https-fixture.py [HELPER]")
    helper = (
        str(pathlib.Path(sys.argv[1]).resolve(strict=True))
        if len(sys.argv) == 2
        else None
    )
    with tempfile.TemporaryDirectory() as temporary:
        directory = pathlib.Path(temporary)
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-days",
                "1",
                "-keyout",
                str(directory / "key.pem"),
                "-out",
                str(directory / "ca.pem"),
                "-subj",
                "/CN=api.anthropic.com",
                "-addext",
                "subjectAltName=DNS:api.anthropic.com,DNS:openrouter.ai",
            ],
            check=True,
            stderr=subprocess.DEVNULL,
        )
        (directory / "hosts").write_text(
            "127.0.0.1 localhost api.anthropic.com api.openai.com openrouter.ai\n"
        )
        dialog = directory / "zenity"
        dialog.write_text(
            '#!/bin/sh\n[ "$#" = 2 ] && [ "$1" = --password ] || exit 1\nexec cat /proc/sys/kernel/random/uuid\n'
        )
        dialog.chmod(0o700)
        ca_bundle = subprocess.check_output(["curl-config", "--ca"], text=True).strip()
        subprocess.run(
            [
                "bwrap",
                "--die-with-parent",
                "--unshare-user",
                "--unshare-net",
                "--cap-add",
                "CAP_NET_BIND_SERVICE",
                "--dev-bind",
                "/",
                "/",
                "--ro-bind",
                str(directory / "hosts"),
                "/etc/hosts",
                "--ro-bind",
                str(directory / "ca.pem"),
                os.path.realpath(ca_bundle),
                "--ro-bind",
                str(dialog),
                "/usr/bin/zenity",
                "--",
                sys.executable,
                __file__,
                "--inside",
                temporary,
                *([helper] if helper else []),
            ],
            check=True,
            timeout=150,
            env={
                k: v
                for k, v in os.environ.items()
                if k.lower() not in {"https_proxy", "all_proxy", "http_proxy"}
            },
        )


if __name__ == "__main__":
    main()
