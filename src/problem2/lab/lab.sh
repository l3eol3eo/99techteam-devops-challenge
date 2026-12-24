#!/usr/bin/env bash
set -u

DISK=/disk
LB=http://127.0.0.1:8080
USAGE="df -h --output=size,used,avail,pcent $DISK"
sent=0

section() { printf '\n## %s\n' "$1"; }
show() {
  printf '$ %s\n' "$1"
  bash -c "$1" 2>&1 | sed 's/^/  /'
}
free_kb() { df -k --output=avail "$DISK" | tail -n 1 | tr -d ' '; }

start_nginx() {
  local deadline=$((SECONDS + 10))
  mkdir -p "$DISK/log" "$DISK/tmp"
  nginx || exit 1
  until curl -s -o /dev/null "$LB/small"; do
    [ "$SECONDS" -lt "$deadline" ] || { echo "nginx did not answer within 10 s" >&2; exit 1; }
    sleep 0.2
  done
}

clients() {
  local small upload download
  small=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$LB/small")
  upload=$(head -c 1048576 /dev/zero |
    curl -s -o /dev/null -w '%{http_code}' --max-time 20 -H 'Expect:' --data-binary @- "$LB/upload")
  download=$(curl -s -o /dev/null -w '%{http_code} with %{size_download} of 4194304 bytes' --limit-rate 1m --max-time 30 "$LB/large")
  printf 'clients: small GET -> %s | 1 MB upload -> %s | 4 MB download -> %s\n' "$small" "$upload" "$download"
}

fill_with_logs() {
  local agent rounds=0
  agent=$(head -c 3000 /dev/zero | tr '\0' 'x')
  while [ "$(free_kb)" -gt 64 ] && [ "$rounds" -lt 40 ]; do
    ab -q -n 2000 -c 20 -H "User-Agent: $agent" "$LB/small" >/dev/null 2>&1
    sent=$((sent + 2000))
    rounds=$((rounds + 1))
  done
}

baseline() {
  section "Baseline: an empty disk"
  show "grep PRETTY_NAME /etc/os-release; nginx -v"
  start_nginx
  show "$USAGE"
  clients
  section "The log rotation policy that Ubuntu's nginx package installs"
  show "cat /etc/logrotate.d/nginx"
}

logs() {
  section "Cause 1: access logs fill the disk"
  start_nginx
  fill_with_logs
  show "$USAGE"
  echo "requests sent: $sent, lines in access.log: $(wc -l <"$DISK/log/access.log")"
  clients
  show "wc -c $DISK/log/error.log"

  section "Find it"
  show "du -xsh $DISK/* | sort -h"
  show "ls -lhS $DISK/log | head -n 3"

  section "A forced rotation does not free anything"
  show "logrotate -f /etc/logrotate.d/nginx-lab; echo \"exit code \$?\""
  show "ls -lh $DISK/log"
  show "$USAGE"

  section "Recovery when the log must be kept: copy the rotated file to another volume, then delete it"
  show "gzip -c $DISK/log/access.log.1 >/tmp/access.log.1.gz && rm $DISK/log/access.log.1 && ls -lh /tmp/access.log.1.gz"
  show "$USAGE"
  clients

  section "Recovery when the log is expendable: truncate it in place"
  fill_with_logs
  show "$USAGE"
  show "truncate -s 0 $DISK/log/access.log; $USAGE"
  sleep 2
  clients
  echo "lines written to access.log since the truncate: $(wc -l <"$DISK/log/access.log")"
}

deleted() {
  section "Cause 2: the log was deleted while nginx still holds it open"
  start_nginx
  fill_with_logs
  show "rm $DISK/log/access.log"
  show "$USAGE"
  show "du -sh $DISK"
  clients

  section "Find it"
  show "lsof -nP +L1 | awk 'NR == 1 || /disk/' | cut -c1-150"

  section "Recovery: tell nginx to reopen its logs"
  show "nginx -s reopen; sleep 1; $USAGE"
  clients
}

inodes() {
  local count=0
  section "Cause 3: the disk runs out of inodes, not of space"
  start_nginx
  mkdir -p "$DISK/sessions"
  while : 2>/dev/null >"$DISK/sessions/s$count"; do count=$((count + 1)); done
  echo "created $count empty files before the first failure"
  show "$USAGE"
  show "df -i $DISK"
  clients

  section "Find it"
  show "find $DISK -xdev -type f | sed 's|/[^/]*\$||' | sort | uniq -c | sort -n | tail -n 3"

  section "Recovery: delete the files that should not exist"
  show "find $DISK/sessions -type f -delete; df -i $DISK"
  clients
}

case "${1:-}" in
  baseline | logs | deleted | inodes) "$1" ;;
  *)
    echo "usage: lab baseline|logs|deleted|inodes" >&2
    exit 2
    ;;
esac
