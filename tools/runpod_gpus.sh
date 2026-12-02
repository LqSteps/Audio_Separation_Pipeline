#!/usr/bin/env bash
# Lista as GPUs de pod da RunPod com id exato (para o RUNPOD_GPUS), memória e preço por hora.
# Uso: tools/runpod_gpus.sh [arquivo da chave]   (padrão /root/runpod-api-key)
chave="$(tr -d '[:space:]' < "${1:-/root/runpod-api-key}")"
curl -sS -m 60 -H "Authorization: Bearer $chave" \
	"https://api.runpod.io/v2/catalog/gpus?include=AVAILABILITY&product=POD" |
	jq -r '.gpus | map(select((.memory // 0) >= 16 and (.price.secure // 0) > 0)) | sort_by(.price.secure) | .[]
		| [.id, "\(.memory) GB", "secure \(.price.secure)", "community \(.price.community // "-")", .availability] | @tsv' |
	column -t -s $'\t'
