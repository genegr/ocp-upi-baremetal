"""No environment values in tracked files. Run in the toolbox:  python3 tests/no_env_values.py [path ...]

The repository is public: real addresses, MACs, host and domain names live only in gitignored files (clusters/*,
jumpboxes/*, .state/, .sync.env). This fails on, in the files git tracks (or the given paths):
  - IPv4 addresses outside RFC 5737 (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24) and ALLOWED_NETS;
  - MAC addresses outside the documented example ranges (ALLOWED_MAC);
  - host names under private top-level labels (.lab, .local except vsphere.local, .corp, .internal, ...);
  - binary files (a committed OpenTofu plan holds real values, for one).
Dotted versions (image tags, pins) are told apart from addresses by what precedes them (":", "=", "v", "-").
Without a .git directory (the jump box copy), the tree is walked minus the .gitignore'd paths below.
"""
import ipaddress
import os
import re
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
ALLOWED_NETS = [ipaddress.ip_network(n) for n in (
    "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24",  # RFC 5737 documentation ranges
    "10.128.0.0/14", "172.30.0.0/16",                     # OpenShift's default cluster and service networks
    "172.17.0.0/16",                                      # docker0's default bridge (CLAUDE.md "Docker DNS")
    "127.0.0.0/8", "0.0.0.0/32", "255.0.0.0/8",           # loopback, any, netmasks
    "1.1.1.1/32", "8.8.8.8/32",                           # public resolvers in examples
)]
# Release numbers that read like addresses (Portworx 3.7.1.1).
VERSIONS = {"3.7.1.1"}
# Example MACs: vSphere manual range (low part), test values, RFC 7042 documentation range (00:00:5e:00:53:xx, for
# real NICs: bare-metal nodes).
ALLOWED_MAC = re.compile(
    r"^(00:50:56:0[0-9a-f]:..:..|00:00:5e:00:53:..|00:50:56:3f:ff:ff|01:50:56:..:..:..|52:54:00:01:00:..|aa:bb:cc:dd:ee:ff)$")
PRIVATE_TLDS = {"lab", "local", "corp", "internal", "lan", "intra", "home", "localdomain"}
ALLOWED_NAMES = {"vsphere.local", "kvdb.internal"}  # vCenter's SSO domain; a Portworx spec field
IGNORED = re.compile(r"^(\.git/|.*__pycache__/|\.state/|\.sync\.env$|cluster\.yaml$|cluster\.htpasswd\.yml$|"
                     r"clusters/(?!README\.md$|vault\.yml\.example$|htpasswd\.example\.yml$)|"
                     r"jumpboxes/(?!example\.yaml$)|.*/\.terraform/|.*\.tfstate)")

IPV4 = re.compile(r"(?<![\w.:=@-])((?:\d{1,3}\.){3}\d{1,3})(?![\w.-])")
MAC = re.compile(r"(?<![\w:])((?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2})(?![\w:])")
HOST = re.compile(r"(?<![\w.-])((?:[A-Za-z0-9-]+\.)+([A-Za-z]{2,}))(?![\w-])")


def tracked_files():
    try:
        out = subprocess.run(["git", "-C", ROOT, "ls-files", "-z"], capture_output=True, check=True).stdout
        return [p for p in out.decode().split("\0") if p]
    except (OSError, subprocess.CalledProcessError):
        found = []
        for dirpath, _, names in os.walk(ROOT):
            for n in names:
                rel = os.path.relpath(os.path.join(dirpath, n), ROOT).replace(os.sep, "/")
                if not IGNORED.match(rel):
                    found.append(rel)
        return found


def problems(rel):
    path = os.path.join(ROOT, rel)
    with open(path, "rb") as fh:
        data = fh.read()
    if b"\0" in data[:8192]:
        return [f"{rel}: binary file"]
    text = data.decode("utf-8", errors="replace")
    found = []
    for lineno, line in enumerate(text.splitlines(), 1):
        for m in IPV4.finditer(line):
            try:
                addr = ipaddress.ip_address(m.group(1))
            except ValueError:
                continue  # 300.1.2.3: not an address
            if str(addr) not in VERSIONS and not any(addr in n for n in ALLOWED_NETS):
                found.append(f"{rel}:{lineno}: address {addr}")
        for m in MAC.finditer(line):
            if not ALLOWED_MAC.match(m.group(1).lower()):
                found.append(f"{rel}:{lineno}: MAC {m.group(1)}")
        for m in HOST.finditer(line):
            name, tld = m.group(1).lower(), m.group(2).lower()
            if tld in PRIVATE_TLDS and name not in ALLOWED_NAMES:
                found.append(f"{rel}:{lineno}: host name {m.group(1)}")
    return found


def main(paths):
    files = paths or tracked_files()
    found = [p for rel in files if os.path.isfile(os.path.join(ROOT, rel)) for p in problems(rel)]
    for p in found:
        print("FAIL " + p)
    print(f"{len(files)} files checked: " + (f"{len(found)} environment value(s) found" if found else "clean"))
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
