# Using a MIG device in a custom app

On TrueNAS 25.10.8 and later, and on every 27 release including 27.0.0-RC.1, a MIG device can only be used by a **custom app**. Catalog apps can only be given the full card, and the full card can't run CUDA while MIG is on, so a catalog app falls back to the CPU or fails to find a GPU.

## Why catalog apps can't use one

TrueNAS stores an app's NVIDIA GPU as a PCI slot plus a UUID. Since 25.10.8 it refreshes that UUID from the card in the slot every time the app is saved, updated or redeployed ([NAS-142006](https://github.com/truenas/middleware/pull/19499)). That fixes apps that would not start after a card was replaced. TrueNAS has no notion of MIG devices, so a MIG UUID is replaced with the full card's UUID too, and the save still reports success.

| TrueNAS | Catalog apps | Custom apps |
| --- | --- | --- |
| 25.10.0 to 25.10.7, 26 betas | Yes, assigned by `configure-mig` | Yes |
| 25.10.8 and later | No | Yes |
| 27 (RC.1 and later) | No | Yes |

A catalog app that was assigned a MIG device before the upgrade keeps it until the next time it is saved, updated or redeployed.

## Set up a custom app

1. Create the MIG devices with `sudo configure-mig`. It lists each device and prints these settings with a real UUID. `nvidia-smi -L` also lists the UUIDs.
2. Create the app with Apps > Discover Apps > menu > Install via YAML, or with Portainer or another compose tool.
3. Give the service one MIG device:

```yaml
services:
  myapp:
    image: example/image
    environment:
      CUDA_VISIBLE_DEVICES: MIG-xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              device_ids: ["MIG-xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"]
              capabilities: [gpu]
```

`device_ids` selects the device. `CUDA_VISIBLE_DEVICES` matters when the container is privileged: it then sees every MIG device, and CUDA would otherwise use the first one.

Check it from inside the container; it should list one MIG device:

```bash
sudo docker exec <container> nvidia-smi -L
```

## When the UUID changes

MIG UUIDs stay the same across reboots and driver changes. They change when you change the MIG layout. After that, put the new UUID in the compose file: nothing updates custom apps for you.

## Before uninstalling

`uninstall-nvidia-mig` stops catalog apps that use a MIG device, but not custom apps. Stop those first, and remove the MIG UUID from their compose files: the device no longer exists once MIG is off.
