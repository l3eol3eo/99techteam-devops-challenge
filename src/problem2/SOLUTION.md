# Problem 2: the NGINX load balancer VM at 99% storage

> The challenge asks about two production issues but describes one. This answer covers the one described.

## Summary

A full disk on a load balancer is a partial, quiet outage. In my lab, small requests kept returning 200 while 1 MB uploads failed with 500 and large downloads were cut short with status 200. NGINX's error log stayed empty, because it sits on the same disk. So I would not trust the load balancer's own view, and I would treat 99% as an incident already in progress.

My order of work: confirm what the number means, protect traffic, find what is using the space, recover by cause, then fix why nobody was warned earlier. The most likely cause on a VM that runs only NGINX is NGINX's own logs.

## Assumptions

- "Storage" is the root filesystem, ext4 on one cloud disk, with no separate volume for `/var`.
- NGINX is the Ubuntu package: logs in `/var/log/nginx`, temporary files in `/var/lib/nginx`, workers running as `www-data`.
- I have shell access with sudo. I do not know whether a second load balancer exists, so step 1 asks.
- "Consistently at 99%" reads as a plateau, not a climb. I check that first, because the two call for different urgency.

## What users see on a full disk

Measured in the lab, with the disk at 100%:

| Request through the load balancer | Empty disk | Full disk |
|---|---|---|
| Small GET | 200 | 200 |
| 1 MB upload | 200 | 500 |
| 4 MB download to a slow client | complete | status 200, about two thirds of the body |

Two more findings from the same runs:

- **The logs lie by omission.** About 200 of 22,000 requests left no access-log line, and the error log held 0 bytes. NGINX 1.24 skips a log for one second after a no-space error and reports a failed log write at most once a minute, and here it had nowhere to report it.
- **The same symptoms appear when inodes run out**, with the disk 1% full.

A health check that sends a small GET will therefore report this load balancer as healthy.

## Troubleshooting steps

**Step 1: confirm and scope (5 minutes).**

```bash
df -hT /
df -i /
```

- Which filesystem is full, and is it blocks or inodes?
- Is it climbing? Two readings a minute apart, or the monitoring graph, tell me how long I have.
- Is traffic already failing? I check upstream and client-side error rates, not this VM's logs.
- Is there a second load balancer? If so, I take this one out of rotation before touching it.

**Step 2: buy time if the disk is at 100% or about to be.** I use the least destructive lever that works:

```bash
sudo journalctl --vacuum-size=200M
sudo apt-get clean
```

If that is not enough, I grow the cloud disk online and extend the filesystem with `growpart` and `resize2fs`. I never delete a log that NGINX has open (cause 2).

**Step 3: find what is using the space.**

```bash
sudo du -xh --max-depth=2 / 2>/dev/null | sort -h | tail -n 15
sudo lsof -nP +L1
sudo find / -xdev -type f -size +500M -exec ls -lh {} +
```

For inodes, I count files per directory:

```bash
sudo find / -xdev -type f | sed 's|/[^/]*$||' | sort | uniq -c | sort -n | tail
```

If `du` adds up to far less than `df` reports, the space is held by deleted files that a process still has open, or by files hidden under a mount point.

**Step 4: recover by cause** (next section), then confirm with `df` and with a real upload and a large download through the load balancer.

**Step 5: prevent** (last section).

## Causes, most likely first

| # | Cause | How I confirm it | Impact | Recovery |
|---|---|---|---|---|
| 1 | NGINX access or error logs outgrow rotation: traffic growth, an upstream error storm, a debug log level, scanner traffic | `/var/log/nginx` dominates `du`; `ls -lhS /var/log/nginx` | The table above. It returns, because the cause is ongoing | Copy rotated logs to another volume, then delete them. If the log is expendable, `truncate -s 0` on the live file. Then fix rotation |
| 2 | A log was deleted while NGINX holds it open, or rotated without the reopen signal | `df` full but `du` small; `lsof +L1` shows `(deleted)` | Same, and it misleads whoever looks with `du` | `sudo nginx -s reopen`. No restart needed |
| 3 | Rotation runs but frees nothing in time: Ubuntu's default is daily, 14 files, `delaycompress` | `cat /etc/logrotate.d/nginx`; `/var/lib/logrotate/status` | Same. A forced rotation only renames the file | As cause 1, then size-based rotation |
| 4 | NGINX cache or temporary files: `proxy_cache_path` without `max_size`, or sized close to the disk | `sudo nginx -T \| grep -E 'proxy_cache_path\|temp_path'`; `du` on those paths | A plateau near full, then the table above | Lower `max_size` and reload; the cache manager evicts |
| 5 | System logs: the journal, or `auth.log` and `btmp` under SSH brute force | `journalctl --disk-usage`; `ls -lhS /var/log` | Slow growth; also a sign the VM is exposed | Vacuum the journal, rotate, close SSH to the internet |
| 6 | Operating system leftovers: old kernels, package cache, snap revisions, crash dumps | `du` on `/usr/lib/modules`, `/var/cache/apt`, `/var/lib/snapd`, `/var/crash` | Slow, steady growth | `apt-get autoremove --purge`, `apt-get clean`, remove old snap revisions |
| 7 | Files someone left behind: packet captures, backups, dumps | The `find -size +500M` above, in `/root`, `/home`, `/tmp` | A one-off jump | Move them off the VM with the owner's agreement |
| 8 | Inodes exhausted by many small files | `df -i` at 100% while `df -h` is not | The table above, with free space showing | Find the directory with the file count above, delete what should not exist |
| 9 | The number itself is misleading: the alert watches a read-only snap mount, or the disk was grown but the filesystem was not | `df -hT`; `lsblk` | None, apart from a wasted night | Fix the alert, or extend the filesystem |
| 10 | Compromise: unknown binaries or data, the VM used as a proxy or staging area | Unknown large files or processes; `ss -tlnp`; recent logins | A security incident first, a disk problem second | Isolate, snapshot the disk for evidence, rebuild from a clean image. Do not clean up in place |

Causes 1, 2, 3 and 8 are reproduced in the lab. The others are from experience and are not reproduced here.

On the plateau: a disk that stays at 99% is being held there by something bounded, such as a cache with a size limit close to the disk, or a rotation policy that keeps just as much history as fits. A disk that climbs to 99% is cause 1 until proven otherwise.

## Prevention

- **Alert on time to full, not only on a threshold.** "Will fill within 4 hours at the current rate" pages; 80% opens a ticket; an inode alert sits next to it. A page at 99% is too late, so the first review question is why nothing fired at 80%.
- **Probe what breaks.** An external check that uploads 1 MB and downloads a large object, because small GETs keep passing.
- **Bound the logs.** Size-based rotation that runs hourly, immediate compression, and only as many rotations as fit in half the disk. Ship logs off the VM and keep a short local history.
- **Separate the consumers.** A dedicated volume for `/var/log`, so a log flood cannot take the space NGINX needs for request bodies.
- **Bound NGINX itself.** `max_size` with headroom on every cache, and a limit on temporary file size.
- **Make the VM replaceable.** At least two load balancers built from one image, so the answer to a sick one is to replace it.

## Lab

[`lab/`](lab/) builds Ubuntu 24.04 with the packaged NGINX 1.24 as a load balancer in front of a local upstream, and gives it a 64 MB filesystem with 4,096 inodes in place of the 64 GB disk. It runs a baseline and three causes, and records what clients get before and after each recovery.

```bash
./lab/run.sh
```

The transcript of my run is [`evidence/lab.txt`](evidence/lab.txt).

Limits: the stand-in filesystem is tmpfs, not ext4, so the 5% that ext4 reserves for root does not appear. The container has no systemd, so journal behavior is not shown. The online resize is not tested, since there is no cloud account.

## Sources

- NGINX 1.24.0, `src/http/modules/ngx_http_log_module.c`, for the two logging behaviors.
- Ubuntu's packaged `/etc/logrotate.d/nginx`, printed in the lab transcript.
