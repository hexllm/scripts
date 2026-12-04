# scripts

Personal VPS bootstrap and operations scripts.

## firstboot.sh

First-boot setup for a fresh Debian/Ubuntu VPS:

- `apt` update and full upgrade
- common command-line tools
- BBR + `fq`
- NextTrace
- full output logged to `/var/log/firstboot.log`
- reboots only when the system actually needs it

Run as root (the script takes no arguments):

```bash
bash firstboot.sh
```

Review the script before running it on a production machine.
