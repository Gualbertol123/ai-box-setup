#!/usr/bin/env bash
# wake-ai-box.sh — send a Wake-on-LAN magic packet to ai-box.
#
# WHERE TO RUN THIS: on an ALWAYS-ON device on the SAME LAN as ai-box (a
# Raspberry Pi, a NAS, your router's script host, or any machine you leave on)
# that is ALSO signed in to your tailnet. From anywhere in the world you then:
#     ssh <that-device-over-tailscale>  'wake-ai-box.sh <MAC> <LAN-broadcast>'
#
# Why not just run it from your laptop over Tailscale? A magic packet is a local
# broadcast — it can't travel across the internet, and ai-box's own Tailscale is
# offline while ai-box is off. The always-on helper sends the packet locally.
#
# Needs only python3 (preinstalled on Linux/macOS). No extra packages.

set -euo pipefail

MAC="${1:-AA:BB:CC:DD:EE:FF}"        # ai-box's wired MAC (the setup script prints it)
BROADCAST="${2:-255.255.255.255}"    # better: your LAN broadcast, e.g. 192.168.1.255

python3 - "$MAC" "$BROADCAST" <<'PY'
import socket, sys
mac = sys.argv[1].replace(":", "").replace("-", "")
if len(mac) != 12:
    sys.exit("MAC must be 12 hex digits, e.g. AA:BB:CC:DD:EE:FF")
packet = b"\xff" * 6 + bytes.fromhex(mac) * 16
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
for port in (9, 7):                  # common WoL ports
    s.sendto(packet, (sys.argv[2], port))
print(f"Magic packet sent to {sys.argv[1]} via {sys.argv[2]} (udp 9 and 7)")
PY

echo "If it doesn't wake: check BIOS 'Wake on LAN' is on, use Ethernet not Wi-Fi,"
echo "and pass your real LAN broadcast as the 2nd argument (e.g. 192.168.1.255)."
