#!/usr/bin/env bash
# Prepara o servidor 1 para os pods da RunPod (rodar uma vez, como root, no servidor 1). Idempotente.
#   - usuário "runpod" que só consegue rsync dentro de /mnt/16tb/runpod_jobs (rrsync + restrict);
#   - chave do worker em /root/runpod-worker-key (a privada vai para o pod, a pública para o authorized_keys).
# A chave da API da RunPod é criada à mão: echo "<chave>" > /root/runpod-api-key && chmod 600 /root/runpod-api-key
set -euo pipefail

JOBS=/mnt/16tb/runpod_jobs
CHAVE=/root/runpod-worker-key

command -v rrsync >/dev/null || { echo "Falta o rrsync (pacote rsync)."; exit 1; }

id runpod >/dev/null 2>&1 || useradd --create-home --shell /bin/sh runpod
mkdir -p "$JOBS"
chmod 755 "$JOBS"

[ -f "$CHAVE" ] || ssh-keygen -q -t ed25519 -N "" -C "runpod-worker" -f "$CHAVE"
chmod 600 "$CHAVE"

install -d -m 700 -o runpod -g runpod /home/runpod/.ssh
echo "command=\"/usr/bin/rrsync $JOBS\",restrict $(cat "$CHAVE.pub")" > /home/runpod/.ssh/authorized_keys
chown runpod:runpod /home/runpod/.ssh/authorized_keys
chmod 600 /home/runpod/.ssh/authorized_keys

echo "Pronto. Teste: ssh -p 31754 -i $CHAVE runpod@localhost  (deve recusar shell)"
echo "e: rsync -e 'ssh -p 31754 -i $CHAVE' --list-only runpod@localhost:./"
