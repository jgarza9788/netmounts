"""A throwaway SMB server for tests/smb.sh: user "jo", password "s3cret pw", shares "media" and "My Files",
in DIR/files.   smb-server.py DIR PORT"""
import sys

from impacket import smbserver
from impacket.ntlm import compute_lmhash, compute_nthash

base, port = sys.argv[1], int(sys.argv[2])
server = smbserver.SimpleSMBServer("127.0.0.1", port)
for share in ("media", "My Files"):
    server.addShare(share.upper(), f"{base}/files/{share}", "")
server.setSMB2Support(True)
server.addCredential("jo", 0, compute_lmhash("s3cret pw"), compute_nthash("s3cret pw"))
server.setLogFile(f"{base}/smb.log")
server.start()
