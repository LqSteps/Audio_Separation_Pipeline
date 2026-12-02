#!/usr/bin/env bash

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$LIB_DIR")"
SCRIPT_DIR="$BASE_DIR/scripts"
LOG_DIR="$BASE_DIR/logs"
MEDIA_DIR="$BASE_DIR/Media"
INPUT_DIR="${INPUT_DIR:-$MEDIA_DIR/Filmes_Entrada}" # No servidor 1 vem do docker-compose.servidor1.yml (Drive em /mnt/drive).
OUTPUT_DIR="$MEDIA_DIR/Filmes_Saida"
SERVICE_DIR="$BASE_DIR/services"
CONFIG_DIR="$BASE_DIR/config"

help=$(echo -e "\$BASE_DIR = Diretório Raiz.\ 
	\n\$SCRIPT_DIR = Diretório de Scripts. \ 
	\n\$LIB_DIR = Diretório de Bibliotecas. \ 
	\n\$LOG_DIR = Diretório de Logs. \ 
        \n\$MEDIA_DIR = Diretório com subdiretórios de I/O de Mídia. \ 
	\n\$INPUT_DIR = Diretório de Entrada de Vídeos. \ 
	\n\$OUTPUT_DIR = Diretório de Saída de Vídeos. \ 
	\n\$SERVICE_DIR = Diretório de Serviços do Systemd \ 
	\n\$CONFIG_DIR = Diretório de configurações.") 
