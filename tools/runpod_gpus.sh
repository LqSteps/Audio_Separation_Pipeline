#!/usr/bin/env bash
# Lista as GPUs de pod da RunPod com id exato (para o RUNPOD_GPUS), memória e preço por hora.
# Uso: tools/runpod_gpus.sh [arquivo da chave]   (padrão /root/runpod-api-key)
chave="$(tr -d '[:space:]' < "${1:-/root/runpod-api-key}")"
curl -sS -m 60 -H "Authorization: Bearer $chave" \
	"https://api.runpod.io/v2/catalog/gpus?include=AVAILABILITY&product=POD" |
	jq -r '(.gpus? // .data? // .) | if type == "array" then .[] else empty end
		| select((.memory // 0) >= 20)
		| [.id, "\(.memory) GB", "secure \(.price.secure // "-")", "community \(.price.community // "-")"] | @tsv' |
	sort -t $'\t' -k3 | column -t -s $'\t'
