# Troubleshooting

Common failure modes and what to do about them. For background on how each piece is supposed to work, see [architecture.md](architecture.md) and [mig-persistence.md](mig-persistence.md).

This repo handles only the MIG layer. Driver problems (building, swapping, surviving updates) belong to [nvidia-driver-support](https://github.com/truenas-community-sysexts/nvidia-driver-support).

## `No release is approved for TrueNAS train <train> yet`

`get.sh` (and `install-mig-sysext.sh` run without `--release`) only installs a release that a hardware test approved for this box's TrueNAS train: the train is the major version from 26 on (every 27.x, RCs included) and major.minor before that (25.10). No release is approved for this train yet, so it stopped rather than install something untested. The message lists the newest releases still waiting and links the open hardware-test issues; each issue title names its train. Testing one on this train and closing it as completed approves that release here. To install a specific release anyway, pin it (at your own risk):

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-mig-support/main/get.sh \
  | sudo bash -s -- --release=vN
```

## GPU/MIG apps are `CRASHED` after every reboot (`failed to get device handle from UUID: Not Found`)

**Symptom:** after a reboot, non-GPU apps come back fine but every app assigned a MIG device is `CRASHED`. `docker inspect` on the container shows:

```text
err=failed to create task for container: ... failed to create the automatic CDI modifier:
    failed to generate CDI spec for mode "auto": failed to construct device spec generators:
    failed to get device handle from UUID: Not Found: unknown
```

The MIG UUIDs in `nvidia-smi -L` match the apps' saved assignments exactly, so this is **not** a stale-UUID problem.

**Cause:** a boot race. MIG instances don't survive a reboot; `nvidia-mig-setup` recreates them each boot. TrueNAS apps default to `restart=unless-stopped`, so dockerd restarts the GPU containers the moment it starts. If `docker.service` comes up before `nvidia-mig-setup` has created the instances, the container's MIG device doesn't exist yet and it crashes at task creation. Because the instances are gone on every boot, this hits **every** reboot, not just driver swaps.

**Fix:** `nvidia-mig-setup.service` declares `Before=docker.service` (the same convention the sibling hailo/coral sysexts use), so dockerd waits for MIG instance creation before restarting the GPU containers. If you're crashing on boot, your installed `nvidia-mig.raw` predates this fix. Update and re-run the install:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-mig-support/main/get.sh | sudo bash
```

Verify the ordering is in effect (should list `nvidia-mig-setup.service`):

```bash
systemctl show docker.service -p After | tr ' ' '\n' | grep nvidia-mig-setup
```

`install … --check` also reports this as a pass/fail line. To recover already-crashed apps without rebooting: `sudo midclt call -j app.redeploy <app>` once the instances exist (`nvidia-smi -L` shows them).

## `Failed to initialize NVML: Driver/library version mismatch`

```text
$ nvidia-smi
Failed to initialize NVML: Driver/library version mismatch
NVML library version: 570.172
```

**Cause:** A driver was just swapped (e.g. you installed one via nvidia-driver-support). The new userspace libraries are live (sysext merged), but the previous driver's kernel modules are still loaded in kernel memory. This is not a MIG problem.

**Fix:** Reboot. On next boot, kernel modules load fresh at the matching version and the mismatch is gone.

```bash
sudo reboot
```

## MIG service is `enabled` but `inactive (dead)` after reboot, with no journal entries

```text
$ systemctl status nvidia-mig-setup.service
○ nvidia-mig-setup.service - NVIDIA MIG Instance Setup
     Loaded: loaded (...; enabled; preset: disabled)
     Active: inactive (dead)
$ journalctl -u nvidia-mig-setup.service -b 0
-- No entries --
```

**Cause:** Sysext-shipped systemd units don't activate reliably via `WantedBy=multi-user.target` on TrueNAS. The unit needs to be triggered by a TrueNAS PREINIT entry instead. The install script registers this for you; if it's missing, you'll see the symptom above.

**Fix:** Re-run the install. It will (re-)create the PREINIT entry:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-mig-support/main/get.sh | sudo bash
```

Verify the PREINIT registration directly:

```bash
sudo midclt call initshutdownscript.query | python3 -c "
import sys, json
for s in json.load(sys.stdin):
    cmd = (s.get('command') or '') + ' ' + (s.get('script') or '')
    if 'nvidia-mig-preinit' in cmd:
        print(s)
"
```

The entry runs `/mnt/<pool>/.config/nvidia-gpu/nvidia-mig-preinit.sh`. Each boot it re-creates the `/etc/extensions/nvidia-mig.raw` symlink and re-merges the sysext if a TrueNAS upgrade wiped them, then starts the MIG service. Its log for the current boot:

```bash
sudo journalctl -b -t nvidia-mig-preinit
```

## `displaymodeselector: Permission denied` (or won't run)

```text
$ sudo ./displaymodeselector --gpumode compute
sudo: ./displaymodeselector: Permission denied
```

**Cause:** TrueNAS mounts `/home`, `/tmp`, and `/data` with `noexec`. Wherever you scp'd the binary, the filesystem is refusing to execute it.

**Fix:** Move the binary to a location that allows execution (e.g. `/root`), then run from there:

```bash
sudo mv /tmp/displaymodeselector /root/
sudo chmod +x /root/displaymodeselector
sudo /root/displaymodeselector --gpumode compute
sudo reboot
```

Alternative if you really need to run it from a `noexec` path: invoke via the dynamic linker, which doesn't trigger the `noexec` check:

```bash
/lib64/ld-linux-x86-64.so.2 /tmp/displaymodeselector --gpumode compute
```

This is a one-time, per-physical-card step. The compute-mode setting is stored in GPU firmware and survives reboots, driver swaps, and OS reinstalls.

## `midclt … Failed connection handshake` during install or reboot

```text
$ sudo midclt call docker.update '{"nvidia": false}'
truenas_api_client.exc.ClientException: Failed connection handshake
```

**Cause:** TrueNAS middleware is transitionally restarting. This happens when `systemd-sysext unmerge`/`merge` flaps the nvidia sysext: the middleware re-evaluates Docker's GPU state asynchronously and briefly disconnects clients. Also common in the first ~30 s after a fresh boot, before middleware has finished starting.

**Fix (usually nothing):** The MIG service doesn't call the middleware, so boot is not affected. For interactive `midclt` calls, wait 30-60 s and retry, or run:

```bash
sudo midclt call system.ready
# should return: True
```

If `system.ready` returns `True` and `midclt` calls still fail, that's a genuine middleware bug. Restart it: `sudo systemctl restart middlewared`.

## MIG instances don't come back after reboot

**Cause:** Either (a) the MIG service didn't run at boot (see "MIG service is `enabled` but `inactive (dead)`" above), or (b) `mig.conf` is missing/empty/malformed.

**Fix:** Inspect `mig.conf` first:

```bash
sudo cat /mnt/*/.config/nvidia-gpu/mig.conf
# should contain a "# Written by configure-mig.sh" comment and MIG_PROFILES="14,14,14,14"
# (or your chosen profile string)
```

If missing or wrong, run `configure-mig`:

```bash
sudo configure-mig                          # interactive
sudo configure-mig --mig=14,14,14,14        # non-interactive
```

If `mig.conf` looks fine but the service still didn't run, see the PREINIT troubleshooting section above.

## Catalog app shows the full card, or runs on the CPU

**Symptom:** A catalog app was assigned a MIG device, but its settings show the full GPU (`GPU-...`), and it runs on the CPU or reports no CUDA device. It often starts after editing or updating the app.

**Cause:** TrueNAS 25.10.8 and later, and 27, replace the UUID with the full card's every time a catalog app is saved. The full card can't run CUDA while MIG is on. Running `configure-mig` again does not help.

**Fix:** Run it as a custom app with the MIG UUID in its compose file. See [custom-apps.md](custom-apps.md).

## App lost its MIG UUID assignment

**Symptom:** A TrueNAS app that was previously running on a MIG device now has no GPU assigned, or the assignment shows a UUID that doesn't exist in `nvidia-smi -L`.

**Cause:** You changed the MIG layout (e.g. went from `14,14,14,14` to `47,47,14,14`) and the old MIG UUIDs no longer exist. Nothing moves the apps for you.

**Fix:** For a custom app, put the new UUID in its compose file. For a catalog app on TrueNAS 25.10.7 or earlier, re-run `configure-mig` (without `--skip-app-mapping`) so it walks through interactive app assignment:

```bash
sudo configure-mig
```

On later versions, see the section above.

## Install refuses with `driver X.Y.Z is below the MIG-supported minimum 570.x`

**Cause:** Your host's NVIDIA driver is older than 570.x. MIG support on Blackwell starts at 570.x (the driver shipped in the latest TrueNAS 25). The install script refuses by default to avoid a silent failure later.

**Fix:** Install a newer driver first with [nvidia-driver-support](https://github.com/truenas-community-sysexts/nvidia-driver-support), then re-run the MIG install on top of it. Recent TrueNAS 25.10.x patches already ship 570.172.08, so an older detected version usually means an out-of-date TrueNAS, and upgrading TrueNAS is the simplest fix.

If you genuinely want to try MIG on an older driver, bypass the gate:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-mig-support/main/get.sh | sudo bash -s -- --force
```

## An app is down after a reboot: `no such file or directory`

`sudo docker inspect <container> --format '{{.State.Error}}'` names a file under `/usr`, often
one of NVIDIA's. The container started while a boot script was merging a sysext, which takes the
files of all merged sysexts away for a moment. Start it again from the Apps UI or with
`sudo docker start <container>`.

Current releases make Docker wait for the boot scripts, for at most 60 seconds. Every installed
sysext from this org does this for all of them, so one up-to-date sysext is enough, as long as
its boot script runs before Docker starts. To see whether Docker waited on this boot:

```bash
systemctl show docker.service -p ExecStartPre   # names ix-preinit.service
```
