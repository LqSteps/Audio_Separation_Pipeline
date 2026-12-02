#!/usr/bin/env bash
# Entrypoint do pod da RunPod (Dockerfile.runpod). Processa UMA dublagem:
#   1. baixa <job>/entrada/*.wav do servidor 1;
#   2. roda o Demucs com o MODEL/SHIFTS/SEGMENT que o orquestrador mandou;
#   3. envia o progresso a cada 20 s (mesmo formato do current_progress_demucs.txt que o Hub lê);
#   4. envia <job>/out/ e por último <job>/status ("ok", "erro <código>" ou "erro_infra <motivo>").
# Depois tenta apagar o próprio pod e fica parado: quem garante o fim do pod é o orquestrador.
#
# Env (preenchido pelo scripts/runpod_demucs.sh): JOB, SERVIDOR, PORTA, USUARIO, CHAVE_B64, KNOWN_HOSTS,
# MODEL, SHIFTS, SEGMENT. A RunPod define RUNPOD_POD_ID e RUNPOD_API_KEY.

set -u

parar() {
	if [ -n "${RUNPOD_POD_ID:-}" ] && [ -n "${RUNPOD_API_KEY:-}" ]; then
		curl -s -m 30 -X POST -H "Authorization: Bearer $RUNPOD_API_KEY" -H "Content-Type: application/json" \
			-d '{"action":"terminate"}' "https://api.runpod.io/v2/pods/$RUNPOD_POD_ID/action" >/dev/null
	fi
	# Se o processo principal sair, o pod pode reiniciar o container e repetir o trabalho.
	exec sleep infinity
}

for var in JOB SERVIDOR CHAVE_B64 KNOWN_HOSTS MODEL SHIFTS SEGMENT; do
	if [ -z "${!var:-}" ]; then
		echo "[ERRO] Falta a variável $var."
		parar
	fi
done
PORTA="${PORTA:-31754}"
USUARIO="${USUARIO:-runpod}"

mkdir -p /root/.ssh /job/entrada /job/out
echo "$CHAVE_B64" | base64 -d > /root/.ssh/job
chmod 600 /root/.ssh/job
printf '%s\n' "$KNOWN_HOSTS" > /root/.ssh/known_hosts
SSH="ssh -p $PORTA -i /root/.ssh/job -o UserKnownHostsFile=/root/.ssh/known_hosts -o StrictHostKeyChecking=yes -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=4"
REMOTO="$USUARIO@$SERVIDOR:$JOB"

# rsync com 3 tentativas. Os caminhos remotos são relativos a /mnt/16tb/runpod_jobs (rrsync no servidor 1).
envia() {
	local n
	for n in 1 2 3; do
		rsync -rt --timeout=600 -e "$SSH" "$@" && return 0
		sleep $((n * 20))
	done
	return 1
}

status() {
	printf '%s\n' "$1" > /job/status
	envia /job/status "$REMOTO/status"
}

# Container reiniciado depois de terminar: não refaz.
if rsync -q --list-only -e "$SSH" "$REMOTO/status" >/dev/null 2>&1; then
	echo "[INFO] $JOB já tem status, nada a fazer."
	parar
fi

if ! /app/.venv/bin/python -c "import torch, sys; sys.exit(0 if torch.cuda.is_available() else 1)"; then
	status "erro_infra sem GPU no pod"
	parar
fi

if ! envia "$REMOTO/entrada/" /job/entrada/; then
	echo "[ERRO] Não consegui baixar a entrada de $REMOTO."
	parar # Sem conexão não dá para mandar status; o orquestrador troca de pod no limite de boot.
fi
wav="$(find /job/entrada -maxdepth 1 -type f -iname "*.wav" | head -1)"
if [ -z "$wav" ]; then
	status "erro_infra entrada vazia"
	parar
fi
nome="$(basename "${wav%.*}")"

echo "[INFO] $JOB: Demucs $MODEL shifts $SHIFTS segment $SEGMENT em $wav ($(nvidia-smi --query-gpu=name --format=csv,noheader))"

# Envia progresso e saída do Demucs enquanto ele roda.
: > /job/progresso.txt
: > /job/saida.txt
(
	while sleep 20; do
		rsync -rt --timeout=60 -e "$SSH" /job/progresso.txt /job/saida.txt "$REMOTO/" >/dev/null 2>&1
	done
) &
envio_progresso=$!

# Mesmo contador do scripts/demucs_split.sh: cada passada do Demucs chega a 100% e o contador sobe.
total=$((SHIFTS * 4))
PYTHONWARNINGS="ignore" /app/.venv/bin/demucs -n "$MODEL" --overlap 0.1 --shifts "$SHIFTS" --segment "$SEGMENT" \
	-o /job/out "$wav" >/dev/null 2> >(tee /job/saida.txt | (counter=1; prev=""; while IFS= read -r -d $'\r' line; do [[ "$prev" == *"100%"* && "$line" != *"100%"* ]] && ((counter++)); echo -e "$counter/$total|$line" > /job/progresso.txt; prev="$line"; done))
codigo=$?
sleep 2 # Dá tempo do tee terminar de gravar.

kill "$envio_progresso" 2>/dev/null
envia /job/progresso.txt /job/saida.txt "$REMOTO/"

if [ "$codigo" == 0 ] && [ -s "/job/out/$MODEL/$nome/vocals.wav" ]; then
	if envia /job/out/ "$REMOTO/out/"; then
		status "ok"
	else
		echo "[ERRO] Falha ao enviar os stems."
	fi
else
	[ "$codigo" == 0 ] && codigo=1 # Saiu 0 sem gerar o vocals.wav.
	status "erro $codigo"
fi

parar
