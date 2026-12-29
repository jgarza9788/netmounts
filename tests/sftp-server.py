"""A throwaway SSH/SFTP server for tests/sftp.sh: user "jo", password "s3cret pw", files in DIR/files,
home (for ~/.ssh/authorized_keys) in DIR/home.   sftp-server.py DIR PORT"""
import asyncio
import os
import subprocess
import sys

import asyncssh

base, port = sys.argv[1], int(sys.argv[2])
home = os.path.join(base, "home")


class Server(asyncssh.SSHServer):
    def connection_requested(self, dest_host, dest_port, orig_host, orig_port):
        return True  # also a jump host

    def begin_auth(self, username):
        return True

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        ok = username == "jo" and password == "s3cret pw"
        print("password", "ok" if ok else "wrong", flush=True)
        return ok

    def public_key_auth_supported(self):
        return True

    def validate_public_key(self, username, key):
        try:
            with open(os.path.join(home, ".ssh", "authorized_keys")) as f:
                known = [asyncssh.import_public_key(line).public_data for line in f if line.strip()]
        except FileNotFoundError:
            known = []
        return username == "jo" and key.public_data in known


async def command(process):
    data = await process.stdin.read() if "read -r k" in (process.command or "") else b""
    done = await asyncio.to_thread(subprocess.run, ["sh", "-c", process.command or "true"], input=data, capture_output=True,
                                   env={"HOME": home, "PATH": os.environ["PATH"], "SHELL": "/bin/sh"}, cwd=home)
    process.stdout.write(done.stdout)
    process.stderr.write(done.stderr)
    process.exit(done.returncode)


async def main():
    key = os.path.join(base, "hostkey")
    if not os.path.exists(key):
        asyncssh.generate_private_key("ssh-ed25519").write_private_key(key)
    await asyncssh.create_server(Server, "127.0.0.1", port, server_host_keys=[key], process_factory=command, encoding=None,
                                 sftp_factory=lambda chan: asyncssh.SFTPServer(chan, chroot=os.path.join(base, "files")))
    await asyncio.Event().wait()

asyncio.run(main())
