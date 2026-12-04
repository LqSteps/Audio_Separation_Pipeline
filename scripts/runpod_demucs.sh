#!/usr/bin/env bash
# Roda o Demucs de UMA dublagem num pod da RunPod e espera terminar, como o demucs local.
# Uso: runpod_demucs.sh <arquivo.wav>
#      runpod_demucs.sh --limpa   (só apaga pods e jobs que sobraram de uma volta interrompida)
# Saída: 0 = stems em <pasta do wav>/Stems/$MODEL/<nome>/; 1 = o Demucs falhou neste arquivo (vai para
# Falhas_Demucs); 2 = falha da RunPod (sem GPU, pod caiu, sem chave): o arquivo fica para o próximo ciclo.
# A saída do Demucs (ou o motivo da falha) fica em tmp/demucs_saida.txt, como no modo local.
# Várias ao mesmo tempo (RUNPOD_PARALELO no demucs_split.sh): cada uma recebe RUNPOD_SLOT, os próprios
# RUNPOD_PROGRESSO e RUNPOD_SAIDA, e RUNPOD_LIMPEZA=0, porque a limpeza apagaria os pods das outras.
# Ver docs/runpod.md.

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/libs/pathing.sh"
source "$ROOT_DIR/libs/color_output.sh"
source "$ROOT_DIR/config/demucs_config" >/dev/null
source "$ROOT_DIR/config/runpod_config"

PREFIXO="demucs-s1-" # Nome dos pods deste orquestrador. Pod com esse nome e sem job é órfão e é apagado.
current_progress="${RUNPOD_PROGRESSO:-$BASE_DIR/tmp/current_progress_demucs.txt}"
demucs_saida="${RUNPOD_SAIDA:-$BASE_DIR/tmp/demucs_saida.txt}"

aviso() { echo -e "${BoldIntenseYellow}[RUNPOD] $*${ResetColor}"; }
info() { echo -e "${BoldIntenseCyan}[RUNPOD] $*${ResetColor}"; }

# api MÉTODO CAMINHO [JSON]: define HTTP (000 se não conectou) e RESPOSTA.
api() {
	local args=(-sS -m 60 -X "$1" -H "Authorization: Bearer $API_KEY" -H "Content-Type: application/json"
		-w $'\n%{http_code}')
	[ -n "${3:-}" ] && args+=(--data "$3")
	local saida
	if ! saida="$(curl "${args[@]}" "$RUNPOD_API$2" 2>&1)"; then
		HTTP=000
		RESPOSTA="$saida"
		return 1
	fi
	HTTP="${saida##*$'\n'}"
	RESPOSTA="${saida%$'\n'*}"
}

encerra_pod() {
	local n
	for n in 1 2 3 4 5; do
		api POST "/pods/$1/action" '{"action":"terminate"}'
		case "$HTTP" in
		2??|404) info "Pod $1 apagado."; return 0 ;;
		esac
		sleep $((n * 10))
	done
	echo -e "${BoldIntenseRed}[RUNPOD] Não consegui apagar o pod $1 (HTTP $HTTP: $RESPOSTA). Apague no painel da RunPod, ele cobra por hora.${ResetColor}"
	return 1
}

# Pods com o prefixo que sobraram de uma volta interrompida (container reiniciado no meio de um job).
limpa_orfaos() {
	api GET "/pods" || return 0
	[[ "$HTTP" == 2?? ]] || { aviso "Não consegui listar os pods (HTTP $HTTP)."; return 0; }
	local id
	for id in $(jq -r --arg p "$PREFIXO" '(.pods? // .data? // .) | if type == "array" then .[] else empty end
			| select((.name // "") | startswith($p)) | select(.status != "TERMINATED") | .id' <<< "$RESPOSTA"); do
		aviso "Pod órfão $id, apagando."
		encerra_pod "$id"
	done
}

# Estado do pod: PROVISIONING, STARTING, RUNNING, EXITED, ERROR, TERMINATED; SUMIU se 404.
estado_pod() {
	api GET "/pods/$1" || { echo DESCONHECIDO; return; }
	case "$HTTP" in
	404) echo SUMIU ;;
	2??) jq -r '.status // "DESCONHECIDO"' <<< "$RESPOSTA" ;;
	*) echo DESCONHECIDO ;;
	esac
}

# preco_acima PREÇO: verdadeiro se passa de RUNPOD_PRECO_MAX (vazio = sem teto).
preco_acima() {
	[ -n "$RUNPOD_PRECO_MAX" ] && [ -n "$1" ] && jq -en --argjson p "$1" --argjson m "$RUNPOD_PRECO_MAX" '$p > $m' >/dev/null
}

# Tenta todas as GPUs na primeira cloud, depois todas na seguinte, até um pod ser aceito. Com
# RUNPOD_CLOUDS="COMMUNITY SECURE" a secure só é usada quando nenhuma GPU da lista tem vaga na community.
# GPU acima de RUNPOD_PRECO_MAX naquela cloud é pulada (preço do catálogo). Define POD e GPU.
cria_pod() {
	local gpu cloud corpo catalogo preco custo
	local IFS_ORIGINAL="$IFS"
	IFS=';' read -r -a gpus <<< "$RUNPOD_GPUS"
	IFS="$IFS_ORIGINAL"
	# O catálogo traz o preço da secure e da community de cada GPU.
	catalogo=""
	if [ -n "$RUNPOD_PRECO_MAX" ] && api GET "/catalog/gpus" && [[ "$HTTP" == 2?? ]]; then
		catalogo="$RESPOSTA"
	fi
	for cloud in $RUNPOD_CLOUDS; do
		for gpu in "${gpus[@]}"; do
			preco="$(jq -r --arg id "$gpu" --arg c "${cloud,,}" '(.gpus? // .)[]? | select(.id == $id) | .price[$c] // empty' <<< "$catalogo" 2>/dev/null)"
			if preco_acima "$preco"; then
				continue
			fi
			corpo="$(jq -n \
				--arg name "$job" --arg image "$RUNPOD_IMAGEM" --arg gpu "$gpu" --arg cloud "$cloud" \
				--argjson disk "$RUNPOD_DISCO_GB" --arg registry "$RUNPOD_REGISTRY" \
				--argjson env "$env_pod" --arg dcs "$RUNPOD_DATACENTERS" --argjson ram "$ram_gb" \
				'{name: $name, image: $image, gpu: {id: $gpu, count: 1, minCudaVersion: "12.4", minRamPerGpu: $ram},
				  cloud: $cloud, disk: $disk, env: $env}
				 + (if $dcs != "" then {dataCenterIds: ($dcs | split(" "))} else {} end)
				 + (if $registry != "" then {registry: $registry} else {} end)')"
			api POST "/pods" "$corpo"
			if [[ "$HTTP" == 2?? ]] && POD="$(jq -er '.id' <<< "$RESPOSTA")"; then
				custo="$(jq -r '.cost // empty' <<< "$RESPOSTA")"
				# Sem catálogo (API fora) a conferência é aqui: pod mais caro que o teto é apagado na hora.
				if preco_acima "$custo"; then
					aviso "$gpu/$cloud saiu por US\$ $custo/h, acima do teto de US\$ $RUNPOD_PRECO_MAX. Apagando."
					encerra_pod "$POD"
					POD=""
					continue
				fi
				GPU="$gpu ($cloud, US\$ ${custo:-?}/h, $(jq -r '.gpu.memory // .memoryInGb // "?"' <<< "$RESPOSTA") GB de RAM)"
				info "Pod $POD criado: $GPU."
				return 0
			fi
			aviso "$gpu/$cloud recusado (HTTP $HTTP): $(jq -r '.detail // .' <<< "$RESPOSTA" 2>/dev/null | head -c 300)"
		done
	done
	return 1
}

fim() {
	local codigo=$?
	trap - EXIT
	[ -n "$POD" ] && encerra_pod "$POD"
	[ -s "$jobdir/saida.txt" ] && cp "$jobdir/saida.txt" "$demucs_saida"
	[ -n "$motivo" ] && echo "[RUNPOD] $motivo" >> "$demucs_saida"
	[ -n "$jobdir" ] && rm -rf "${jobdir:?}"
	exit "$codigo"
}

# --- início ---
wav="$1"
nome="$(basename -- "${wav%.*}")" # "--": no modo --limpa o argumento não é um arquivo
POD=""
GPU=""
jobdir=""
motivo=""
mkdir -p "$BASE_DIR/tmp"
: > "$demucs_saida"

if [ ! -s "$RUNPOD_API_KEY_ARQUIVO" ] || [ ! -s "$RUNPOD_HOST_KEY_ARQUIVO" ] || { [ -z "$RUNPOD_CHAVE_SECRET" ] && [ ! -s "$RUNPOD_CHAVE_ARQUIVO" ]; }; then
	echo "[RUNPOD] Falta a chave da API, a chave do worker ou a host key (ver docs/runpod.md)." > "$demucs_saida"
	aviso "Falta a chave da API, a chave do worker ou a host key (ver docs/runpod.md)."
	exit 2
fi
API_KEY="$(tr -d '[:space:]' < "$RUNPOD_API_KEY_ARQUIVO")"

# Pods e jobs de voltas interrompidas. Só pode rodar quando nenhum job desta pipeline está em andamento.
if [ "$wav" == "--limpa" ] || [ "${RUNPOD_LIMPEZA:-1}" == 1 ]; then
	limpa_orfaos
	rm -rf "${RUNPOD_JOBS_DIR:?}/${PREFIXO:?}"*
fi
[ "$wav" == "--limpa" ] && exit 0

job="$PREFIXO$(date +%Y%m%d-%H%M%S)-${RUNPOD_SLOT:-1}"
jobdir="$RUNPOD_JOBS_DIR/$job"
trap fim EXIT
trap 'motivo="Interrompido."; exit 2' INT TERM HUP

mkdir -p "$jobdir/entrada"
if ! cp "$wav" "$jobdir/entrada/"; then
	motivo="Não consegui copiar $wav para $jobdir."
	exit 2
fi
chmod -R a+rwX "$jobdir" # O pod entra como o usuário "runpod" (rrsync) e grava out/, status e progresso.

if [ -n "$RUNPOD_CHAVE_SECRET" ]; then
	chave="$RUNPOD_CHAVE_SECRET"
else
	chave="$(base64 -w0 < "$RUNPOD_CHAVE_ARQUIVO")"
fi
env_pod="$(jq -n --arg job "$job" --arg servidor "$RUNPOD_SERVIDOR" --arg porta "$RUNPOD_PORTA" \
	--arg usuario "$RUNPOD_USUARIO" --arg chave "$chave" \
	--arg known "[$RUNPOD_SERVIDOR]:$RUNPOD_PORTA $(cut -d ' ' -f 1,2 "$RUNPOD_HOST_KEY_ARQUIVO")" \
	--arg model "$MODEL" --arg shifts "$SHIFTS" --arg segment "$SEGMENT" \
	'{JOB: $job, SERVIDOR: $servidor, PORTA: $porta, USUARIO: $usuario, CHAVE_B64: $chave,
	  KNOWN_HOSTS: $known, MODEL: $model, SHIFTS: $shifts, SEGMENT: $segment}')"

# RAM mínima da máquina do pod. O Demucs guarda o áudio inteiro na RAM: medido em 04/12/2026, ~16 GB por hora
# de áudio, mais o modelo e o CUDA. Uma parte de 45 min morreu (código 137) numa máquina da community com pouca RAM.
duracao="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$wav" 2>/dev/null | cut -d. -f1)"
ram_gb=$(( RUNPOD_RAM_BASE_GB + ( ${duracao:-3600} * RUNPOD_RAM_GB_POR_HORA + 3599 ) / 3600 ))
[ "$ram_gb" -lt "$RUNPOD_RAM_MIN_GB" ] && ram_gb=$RUNPOD_RAM_MIN_GB

total=$((SHIFTS * 4))
inicio=$(date +%s)
tentativa=0
falha="" # "sem_ram" quando o último pod foi trocado por falta de RAM
volta=0
while true; do
	agora=$(date +%s)

	if [ -z "$POD" ]; then
		tentativa=$((tentativa + 1))
		if [ "$tentativa" -gt "$RUNPOD_TENTATIVAS" ]; then
			motivo="Desisti depois de $RUNPOD_TENTATIVAS pods; o arquivo fica para o próximo ciclo."
			# Sem RAM em nenhuma das tentativas: aí sim é o arquivo (a pipeline manda para Falhas_Demucs).
			if [ "$falha" == "sem_ram" ]; then
				motivo="Faltou RAM em $RUNPOD_TENTATIVAS pods (o último pedido foi de $ram_gb GB)."
				exit 1
			fi
			aviso "$motivo"
			exit 2
		fi
		if ! cria_pod; then
			motivo="Nenhuma GPU disponível até US\$ ${RUNPOD_PRECO_MAX:-∞}/h com $ram_gb GB de RAM ($RUNPOD_GPUS / $RUNPOD_CLOUDS); o arquivo fica para o próximo ciclo."
			aviso "$motivo"
			exit 2
		fi
		criado=$agora
		rm -f "$jobdir/status" "$jobdir/progresso.txt"
	fi

	sleep "$RUNPOD_INTERVALO"
	agora=$(date +%s)
	volta=$((volta + 1))

	if [ -s "$jobdir/status" ]; then
		status="$(head -1 "$jobdir/status")"
		case "$status" in
		ok)
			origem="$jobdir/out/$MODEL/$nome"
			if [ ! -s "$origem/vocals.wav" ]; then
				motivo="O pod disse ok mas não entregou $origem/vocals.wav."
				exit 1
			fi
			destino="$(dirname "$wav")/Stems/$MODEL"
			mkdir -p "$destino"
			rm -rf "${destino:?}/$nome"
			if ! mv "$origem" "$destino/$nome"; then
				motivo="Não consegui mover os stems para $destino/$nome."
				exit 2
			fi
			info "Stems em $destino/$nome ($(( (agora - inicio) / 60 )) min, $GPU)."
			exit 0
			;;
		erro_infra*)
			aviso "Pod $POD: $status. Trocando de pod."
			encerra_pod "$POD"
			POD=""; falha=""
			continue
			;;
		"erro 137")
			# 137 = o sistema matou o Demucs por falta de RAM: é a máquina, não o arquivo. Tenta outra com 50% a mais.
			ram_gb=$(( ram_gb * 3 / 2 ))
			aviso "Pod $POD sem RAM para o Demucs ($GPU). Trocando por um com pelo menos $ram_gb GB."
			encerra_pod "$POD"
			POD=""; falha="sem_ram"
			continue
			;;
		*)
			motivo="Demucs falhou no pod ($status, $GPU)."
			exit 1
			;;
		esac
	fi

	# O Hub considera o Demucs ativo se este arquivo mudou no último minuto.
	if [ -s "$jobdir/progresso.txt" ]; then
		cp "$jobdir/progresso.txt" "$current_progress"
	else
		echo -e "0/$total|Aguardando o pod $POD ($GPU) $(( (agora - criado) / 60 )) min" > "$current_progress"
		if [ $((agora - criado)) -gt $((RUNPOD_BOOT_MIN * 60)) ]; then
			aviso "Pod $POD sem progresso em $RUNPOD_BOOT_MIN min. Trocando de pod."
			encerra_pod "$POD"
			POD=""; falha=""
			continue
		fi
	fi

	# A cada minuto confere se o pod ainda existe (sem crédito a RunPod para o pod; manutenção derruba).
	if [ $((volta % 3)) == 0 ]; then
		estado="$(estado_pod "$POD")"
		case "$estado" in
		SUMIU|TERMINATED|ERROR|EXITED)
			aviso "Pod $POD está $estado antes de terminar. Trocando de pod."
			[ "$estado" != SUMIU ] && encerra_pod "$POD"
			POD=""; falha=""
			continue
			;;
		esac
	fi

	if [ $((agora - inicio)) -gt $((RUNPOD_MAX_HORAS * 3600)) ]; then
		motivo="Passou de $RUNPOD_MAX_HORAS h ($GPU)."
		exit 1
	fi
done
