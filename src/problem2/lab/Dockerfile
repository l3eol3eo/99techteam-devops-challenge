FROM ubuntu:24.04

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nginx logrotate lsof curl apache2-utils \
    && rm -rf /var/lib/apt/lists/* \
    && head -c 4194304 /dev/urandom > /srv/large.bin

COPY nginx.conf /etc/nginx/nginx.conf
COPY logrotate.conf /etc/logrotate.d/nginx-lab
COPY lab.sh /usr/local/bin/lab

ENTRYPOINT ["/usr/local/bin/lab"]
