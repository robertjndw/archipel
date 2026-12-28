FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
    openssh-server python3 procps vim less iproute2 ca-certificates curl git htop \
    && mkdir -p /run/sshd && useradd -m -s /bin/bash dev && passwd -d dev && rm -f /etc/ssh/ssh_host_*
# Stock limits on purpose: MaxSessions stays at 10.
RUN printf 'PasswordAuthentication no\nPermitRootLogin no\nUsePAM no\n' > /etc/ssh/sshd_config.d/proto.conf
# A chatty startup file, as real machines have, to prove the handshake copes.
RUN sed -i '1i echo "Welcome to the test machine"' /home/dev/.bashrc
EXPOSE 22
# rig.sh copies the throwaway keys to /keys before the first start.
CMD ["bash", "-c", "install -m 600 /keys/hostkey /etc/ssh/ssh_host_ed25519_key && install -d -m 700 -o dev /home/dev/.ssh && install -m 600 -o dev /keys/id.pub /home/dev/.ssh/authorized_keys && exec /usr/sbin/sshd -D -e"]
