===============================================================================
 ai-box — private multi-user AI platform for a GTX 1080 PC
===============================================================================

WHAT YOU GET
  A home server that runs open AI models on your own GPU and serves them to
  you, your friends and your agents — only over Tailscale, nothing open to
  the internet:
    - a strong local model (Qwen4-35B-A3B) for chat, Claude Code and agents
    - a small fast model for agents that fire often (if you have the RAM)
    - Open WebUI (multi-user chat), n8n (workflows), Portainer (containers)
    - one OpenAI-compatible gateway (LiteLLM) with a key per agent/project
    - Cockpit web console, nightly backups, health checks, safe updates

OPERATING SYSTEM
  Ubuntu Server 24.04 LTS (Noble), 64-bit. Server edition, NOT Desktop,
  NOT 26.04 or a 25.x release. Pascal cards (GTX 10xx) need NVIDIA driver 580
  and CUDA 12.9, which are packaged for 24.04.

HARDWARE / WHAT RUNS WHERE
  The setup picks the model size from your RAM (override: MODEL_PROFILE):
    RAM      big model                         fast model
    16-29    Qwen3.5-9B, fully on the GPU      —
    32       Qwen4-35B-A3B  IQ3_XXS (29 GB)    —
    48       Qwen4-35B-A3B  IQ4_XS  (32 GB)    Qwen3.5-9B on CPU
    64+      Qwen4-35B-A3B  Q4_K_XL (36 GB)    Qwen3.5-9B on CPU
  The GPU holds as much of the big model as fits; the rest stays in RAM.
  A second NVIDIA card (e.g. a GTX 1050) is used for the fast model.
  Disks (all set up in phase 1, after you confirm the plan):
    system SSD   the OS; its root volume is grown into the space Ubuntu's
                 installer leaves unused (it gives root only 100 GB)
    2nd SSD      mounted at /opt: models, llama.cpp, app stack, Docker
    big HDD      /srv/data storage pool (SSD+HDD, see below)
  With only one disk everything goes on it (needs ~70 GB free).
  Preview disks + models without changing anything:  sudo bash setup-server.sh check

FILES IN THIS ZIP
  START-HERE.txt        The exact commands, step by step. Read this first.
  setup-server.sh       Installer. Run it twice (reboot in between).
  ai-box                The everyday command (installed to /usr/local/sbin).
  ai-box.conf.example   All settings, documented. Optional.
  docker-compose.yml    App stack: LiteLLM + Postgres + Open WebUI + n8n + Portainer.
  litellm-config.yaml   Gateway model routing (template; setup fills it in).
  stack.env.example     Documents the stack secrets (setup generates real ones).
  setup-storage.sh      SSD+HDD storage pool (phase 1 runs it; also usable alone).
  claude-local.sh/.ps1  Run Claude Code on your laptop against the server.
  wake-ai-box.sh        Wake the server remotely (runs on an always-on LAN device).

-------------------------------------------------------------------------------
INSTALL (at the server's own keyboard)
-------------------------------------------------------------------------------
  0. BIOS: "Restore on AC power loss" = Power On. "Wake on LAN" = on (and
     ErP / deep sleep off) if you want remote wake. Secure Boot: on or off
     both work. Plug the monitor into the motherboard's video output if it
     has one, otherwise into the GTX 1080. Use Ethernet.
  1. Install Ubuntu Server 24.04. Hostname: ai-box. Tick "Install OpenSSH
     server". Do NOT tick "third-party drivers" — the script installs them.
  2. Get this kit onto the server:
       git clone https://github.com/Gualbertol123/ai-box-setup.git
     Optional: copy ai-box.conf.example to ai-box.conf and edit it.
     Optional: make a Tailscale auth key and put it in TS_AUTHKEY (then
     nothing at all needs you after the start).
     Preview:  sudo bash setup-server.sh check     (disk plan + model plan)
  3. sudo bash setup-server.sh
     It lists every disk except the system disk. Disks that aren't empty can
     be wiped (type ERASE); the SSD becomes /opt, the HDD the storage pool,
     each with a GPT table and one aligned partition. Then type "yes".
  4. From there it runs by itself, rebooting as needed:
       phase 1  disks, system, NVIDIA driver (proved ready before rebooting)
       phase 2  llama.cpp, models, apps, Tailscale, firewall, backups
       phase 3  a test reboot, then final checks
                -> /root/ai-box-setup-report.txt
     ai-box-setup.service resumes it after every boot and prints to the
     screen; the login screen shows the current state. A failed step is
     retried twice, then it stops (no reboot loop).
     Tailscale: a sign-in link + QR code appears on screen in phase 2. If
     nobody signs in within TS_WAIT_MIN minutes, setup finishes without it
     and completes Tailscale by itself once you sign in.
     Follow along:  sudo ai-box setup-log   ·   sudo ai-box setup-status
  5. In the Tailscale admin console:
       - DNS: enable MagicDNS and HTTPS Certificates (needed for the https URLs)
       - Machines → ai-box → Disable key expiry
     then:  sudo ai-box reconfigure   (if the report warned about HTTPS)
  6. sudo ai-box doctor   — everything should be ✓.

  Every step is safe to re-run. A failed run tells you the line and the log
  (/var/log/ai-box-setup.log); fix the cause and run  sudo bash
  setup-server.sh  again: it carries on where it stopped.

-------------------------------------------------------------------------------
USING IT
-------------------------------------------------------------------------------
  Friends   https://ai-box.<tailnet>.ts.net
            Open WebUI. The FIRST account created is the admin (make it yours,
            right away). Later signups wait as "pending" until you approve
            them in Admin Panel → Users. Friends need to be on your tailnet:
            invite them in the Tailscale admin console (or share the machine).

  You       https://ai-box.<tailnet>.ts.net:9090      Cockpit (log in as your
            Ubuntu user): services, logs, terminal, updates, reboot.
            Admin UIs through an SSH tunnel over Tailscale:
              ssh -L 4000:localhost:4000 -L 5678:localhost:5678 -L 9443:localhost:9443 you@ai-box.<tailnet>.ts.net
              http://localhost:4000/ui   LiteLLM admin UI, if your LiteLLM version
                                         serves it (user admin, password = master
                                         key). `sudo ai-box key ...` does the same.
              http://localhost:5678      n8n
              https://localhost:9443     Portainer

  Agents    https://ai-box.<tailnet>.ts.net:8443/v1   (OpenAI-compatible)
            Give every agent / project its own key:
              sudo ai-box key add my-agent --rpm 30 --parallel 2
              sudo ai-box key list
              sudo ai-box key revoke my-agent
            Model names: local-big and local-fast. They keep working if you
            change models later. Inside the stack (n8n) use http://litellm:4000/v1

  Claude Code (on your laptop):
            Install Tailscale + Claude Code there. Put AI_BOX_URL, AI_BOX_KEY,
            MODEL and CONTEXT from `sudo ai-box info` in
            ~/.config/ai-box/claude.env (or at the top of claude-local.sh),
            then run ./claude-local.sh in your project folder. Windows:
            claude-local.ps1. Plain `claude` still uses Anthropic as normal.
            CONTEXT tells Claude Code how big the model's window is, so it
            summarises long sessions before the server runs out of room.
            Note: Anthropic doesn't support Claude Code on non-Claude models.
            Most things work, but some features may not.

-------------------------------------------------------------------------------
EVERYDAY COMMANDS  (on the server, or in Cockpit's terminal)
-------------------------------------------------------------------------------
  sudo ai-box status            one-screen overview (GPU, models, stack, backups)
  sudo ai-box doctor            checks everything; each ✗ comes with the fix
  sudo ai-box info              URLs, keys, Claude Code settings
  sudo ai-box logs big          also: fast, litellm, webui, n8n, portainer, db, setup
  sudo ai-box restart models    also: all, stack, big, fast, <container>
  sudo ai-box update system     OS + kernel + NVIDIA driver, checked before reboot
  sudo ai-box update stack      backup, then newer app images
  sudo ai-box update llama      newer llama.cpp; rolls back by itself if it fails
  sudo ai-box backup            (also runs nightly)
  sudo ai-box restore <dir>
  sudo ai-box models            what's running; `models prune` frees old downloads

  Change settings (model size, context, gateway exposure, backups...):
    sudo nano /etc/ai-box/ai-box.conf
    sudo ai-box reconfigure

-------------------------------------------------------------------------------
UPDATES — HOW THEY'RE KEPT SAFE
-------------------------------------------------------------------------------
  - Security updates install automatically every day (unattended-upgrades).
  - The kernel and NVIDIA driver are deliberately NOT auto-updated: they must
    move together. `sudo ai-box update system` updates them and then checks
    that the kernel the box will boot next has the driver. It only says
    "safe to reboot" if so. (A first version of this kit could boot into a
    black, frozen console; this is the fix.)
  - The driver uses Ubuntu's pre-built, signed modules. NVIDIA's own repo
    is locked out of driver packages: its newer drivers drop Pascal.
  - App images: `ai-box update stack` backs up first. To pin versions, set
    e.g. N8N_IMAGE=docker.n8n.io/n8nio/n8n:1.123.108 in /opt/ai-box/stack.env.
  - Firmware: sudo fwupdmgr update (or Cockpit → Software updates).

-------------------------------------------------------------------------------
BACKUPS
-------------------------------------------------------------------------------
  Nightly at 03:00, last 7 kept, in /var/backups/ai-box (or /srv/data/backups
  once the storage pool exists). Each backup holds: Open WebUI (users, chats),
  n8n (workflows, credentials), Portainer, LiteLLM's database (keys, spend),
  and all config + secrets. Not the models: they re-download.
  The backups hold your secrets and live on the same machine. Copy them off
  the box regularly, e.g. from your laptop:
    rsync -a you@ai-box.<tailnet>.ts.net:/var/backups/ai-box/ ./ai-box-backups/
  (needs sudo access on the server side, or have root copy them to your home.)
  Restore on a fresh install: run setup (both phases), copy a backup folder
  back, then:  sudo ai-box restore /path/to/ai-box-YYYYMMDD-HHMMSS

-------------------------------------------------------------------------------
SECURITY MODEL
-------------------------------------------------------------------------------
  - No ports open on your router. Tailscale is the only way in.
  - UFW: inbound allowed only on the Tailscale interface, plus the Docker
    stack's own subnet to the model ports (so the gateway can reach them).
    SSH from the LAN is closed unless you ran setup over a LAN SSH session or
    set ALLOW_LAN_SSH=yes.
  - Every Docker port binds to 127.0.0.1 (Docker bypasses UFW otherwise).
  - The model ports (8080/8081) and the gateway need a key.
  - SSH: no root login; fail2ban (your tailnet is trusted).
  - Secrets: /etc/ai-box, /opt/ai-box/stack.env, /etc/llama-server-*.env,
    /root/ai-box-access.txt — all root-only.
  - Open WebUI signups wait for your approval.

-------------------------------------------------------------------------------
IF SOMETHING GOES WRONG
-------------------------------------------------------------------------------
  First:  sudo ai-box doctor
  Box doesn't come back after a reboot / screen looks frozen:
    - The GRUB menu shows for 5 s at every boot: "Advanced options" → an
      older kernel, or "(recovery mode)".
    - The console stays on the basic framebuffer, so the screen should not go
      black. If it does, the system may still be up: try SSH over Tailscale.
    - Once booted:  journalctl -b -1 -k | grep -iE 'nvidia|nvrm'
  Model won't load / keeps restarting:  sudo ai-box logs big
    Usually not enough RAM or VRAM: set a smaller MODEL_PROFILE (or
    FAST_ENABLE=no) in /etc/ai-box/ai-box.conf, then sudo ai-box reconfigure.
  Chat works but agents get errors through the gateway:  sudo ai-box doctor
    (checks the gateway → model path through the firewall).
  Out-of-band access when the OS won't boot at all needs extra hardware
  (a PiKVM, or motherboard IPMI). Not covered here.

-------------------------------------------------------------------------------
DYNAMIC STORAGE (SSD + HDD)
-------------------------------------------------------------------------------
  Phase 1 builds this on an empty HDD it finds (POOL_DISK in ai-box.conf).
  To add it later by hand:  sudo bash setup-storage.sh /dev/sdX   (your HDD)
  It formats the HDD (asks you to type ERASE first; a disk it already set up
  is re-used, never re-formatted) and builds a pool:
    - Pinned to SSD (never tiered): OS, /opt/models, databases, Docker.
    - /srv/data : SSD+HDD pool (mergerfs). New files land on the SSD; a
      nightly mover ages files untouched for 7 days down to the HDD, oldest
      first, once the SSD passes 80% full. Reads are transparent.
      Tune with TIER_DAYS / TIER_FULL_PCT.
  Put bulk data (photos, datasets, n8n files, archives) under /srv/data.
  Backups move to /srv/data/backups automatically.
  Bind it into a container:  volumes: ["/srv/data:/data"]

-------------------------------------------------------------------------------
WAKE IT REMOTELY (Wake-on-LAN)
-------------------------------------------------------------------------------
  Setup arms WoL on the wired NIC and prints the MAC + LAN broadcast address
  (sudo ai-box info). Enable "Wake on LAN" in the BIOS too.
  A magic packet can't cross the internet, and the box's own Tailscale is off
  while it's off. So keep one ALWAYS-ON device on the same LAN that is also on
  your tailnet (a Raspberry Pi, a NAS, a router with WoL). From anywhere:
     ssh <that-device> 'wake-ai-box.sh <MAC> <broadcast>'
  UpSnap, or a router's built-in WoL page, do the same job.
===============================================================================
