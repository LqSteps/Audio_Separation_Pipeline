# Demucs na RunPod

Com `DEMUCS_BACKEND=runpod`, a pipeline roda inteira no **servidor 1** (sem GPU) e só o Demucs vai para a
RunPod: cada dublagem vira um pod com GPU, que é apagado quando termina. Paga-se só pelas horas de Demucs.
O resto (reencode, layouts, extração, logs, Hub, Falhas_Demucs) não muda.

```text
servidor 1 (container audio_separation_pipeline-pipeline-1, docker-compose.servidor1.yml)
  backup → reencode 480p (libx264) → divisão → layouts → mono/estéreo → 6 canais
  → demucs_split.sh: pega até RUNPOD_PARALELO dublagens prontas e roda um runpod_demucs.sh para cada,
    ao mesmo tempo, cada um com a sua pasta tmp/demucs_slots/<n>/ (arquivo, progresso, saída do Demucs)
    └─> scripts/runpod_demucs.sh (um por dublagem)
        1. copia o .wav para /mnt/16tb/runpod_jobs/<job>/entrada/
        2. cria o pod (POST /v2/pods) com a imagem ghcr.io/lqsteps/demucs-runpod
        3. a cada 20 s copia o progresso do pod para tmp/current_progress_demucs.txt (o Hub lê daí)
        4. status "ok": move out/ para <pasta do wav>/Stems/mdx_extra/<nome>/ e apaga o pod
  → transfer_files.sh (cópia local para /mnt/16tb/Audio_Separation_Pipeline) → clean_output.sh

pod da RunPod (Dockerfile.runpod, runpod/worker.sh)
  rsync do .wav ← servidor 1 (usuário "runpod", rrsync preso em /mnt/16tb/runpod_jobs)
  demucs mdx_extra --shifts 10 --segment 30 (o mesmo torch/demucs do servidor 2)
  rsync de out/, progresso e status → servidor 1
```

O pod só faz conexões de saída (ssh para o servidor 1, porta 31754). Ele não abre porta e não recebe nada.

## Várias dublagens ao mesmo tempo

Com `RUNPOD_PARALELO=4`, cada volta do `start_pipeline.sh` manda até 4 dublagens para o Demucs, uma por pod,
na mesma ordem de layouts do modo local (mono, estéreo, 5.1...). A volta espera as 4 terminarem e só então
envia, limpa e começa a próxima, como fazia com uma dublagem só. O custo é o mesmo (pods × horas); a fila anda
até 4 vezes mais rápido. Uma dublagem curta no lote deixa o pod dela apagado enquanto as outras terminam.

- A limpeza de pods órfãos (`runpod_demucs.sh --limpa`) roda uma vez, antes do lote. Cada job do lote roda com
  `RUNPOD_LIMPEZA=0`, senão um apagaria os pods dos outros.
- Os jobs se chamam `demucs-s1-<data>-<slot>`.
- O Hub e o `run_info/progress.sh` continuam lendo `tmp/current_*_demucs.txt`, que mostra a primeira dublagem
  do lote ainda rodando. O Hub também lê `tmp/demucs_slots/` e mostra o lote inteiro.
- Com várias de uma vez, as GPUs baratas podem acabar na secure. `RUNPOD_PRECO_MAX` (US$/h por pod, padrão 0.30)
  pula as GPUs mais caras que isso, pelo preço do catálogo; se mesmo assim o pod sair mais caro, ele é apagado na
  hora. Sem vaga abaixo do teto, a dublagem fica para a próxima volta.

## Segurança e custo

- **O pod nunca fica ligado esquecido.** O orquestrador apaga o pod quando o job termina, quando falha e em
  qualquer saída do script. A cada dublagem, ele também apaga os pods `demucs-s1-*` que sobraram de uma volta
  interrompida, por exemplo um container reiniciado. O worker tenta se apagar no fim.
- **Limites de cada job:**
  - 30 min sem progresso: troca de pod (`RUNPOD_BOOT_MIN`).
  - 8 h no total: o arquivo vai para Falhas_Demucs (`RUNPOD_MAX_HORAS`).
  - 3 pods caídos: o arquivo fica para a próxima volta (`RUNPOD_TENTATIVAS`).
- **Na RunPod:** coloque um limite de gasto e só o crédito que pretende usar. Sem saldo, ela para os pods.
- **Falha da RunPod não é falha do arquivo.** Sem GPU disponível, ou com o pod caindo, o
  `runpod_demucs.sh` sai com código 2. O wav fica onde está e é tentado na próxima volta, com uma linha em
  `logs/demucs_erros.log`. Só um erro do próprio Demucs, ou o limite de 8 h, manda o arquivo para
  Falhas_Demucs.
- **Chave do worker:** ela só dá rsync dentro de `/mnt/16tb/runpod_jobs` (`rrsync` + `restrict` no
  `authorized_keys`). Não dá shell nem acesso ao resto do servidor 1. Ela vai no env do pod. Para não
  aparecer no painel, crie um secret na RunPod com a chave em base64 e use
  `RUNPOD_CHAVE_SECRET="{{ RUNPOD_SECRET_<nome> }}"`.
- **Cloud:** o padrão é `COMMUNITY` primeiro e `SECURE` (datacenter da RunPod) como reserva. A community sai
  mais barata, mas a máquina é de terceiros e o áudio das dublagens passa por ela.

## Configuração (config/runpod_config)

| Variável | Padrão | O que é |
|---|---|---|
| `RUNPOD_GPUS` | A5000; A4000; A4500; 4000 Ada; 3090; A40 | GPUs tentadas em ordem, separadas por `;`. Os ids exatos saem do `tools/runpod_gpus.sh` |
| `RUNPOD_CLOUDS` | `COMMUNITY SECURE` | Todas as GPUs na community primeiro; a secure é a reserva |
| `RUNPOD_IMAGEM` | `ghcr.io/lqsteps/demucs-runpod:2` | Imagem do worker. Use uma tag fixa em produção. A 2 tem 3,3 GB de download (a 1 tinha 6,7 GB) |
| `RUNPOD_REGISTRY` | vazio | Id da credencial de registry na RunPod, se a imagem for privada |
| `RUNPOD_DATACENTERS` | vazio | Ex.: `"EU-RO-1 EU-SE-1"` |
| `RUNPOD_PARALELO` | `4` | Dublagens ao mesmo tempo, um pod cada |
| `RUNPOD_PRECO_MAX` | `0.30` | Teto em US$/h por pod. Vazio = sem teto |
| `RUNPOD_RAM_BASE_GB`, `RUNPOD_RAM_GB_POR_HORA`, `RUNPOD_RAM_MIN_GB` | `8`, `17`, `16` | RAM mínima da máquina do pod pela duração da dublagem (o Demucs usa ~16 GB por hora de áudio). Código 137 (sem RAM) troca de pod pedindo 50% a mais |

O docker-compose.servidor1.yml monta os arquivos secretos. Eles ficam no `/root` do servidor 1 e nunca no
repositório:

- `/root/runpod-api-key`: chave da API da RunPod. Precisa de escopo para criar e apagar pods.
- `/root/runpod-worker-key`: chave ssh do worker, criada pelo `tools/runpod_setup_servidor1.sh`.
- `/etc/ssh/ssh_host_ed25519_key.pub`: o pod confere a identidade do servidor 1 com ela.

## Migração do servidor 2 para o servidor 1

1. **Imagem do worker:** `docker build -f Dockerfile.runpod -t ghcr.io/lqsteps/demucs-runpod:<versão> .` e depois
   `docker push`. O push precisa de login no GHCR com escopo `write:packages`.
2. **Servidor 1:** rodar `tools/runpod_setup_servidor1.sh`, que cria o usuário `runpod`, a chave e o
   `/mnt/16tb/runpod_jobs`. Depois gravar a chave da API em `/root/runpod-api-key` (`chmod 600`).
3. **Teste isolado:** rodar `scripts/runpod_demucs.sh <um wav de teste>` no container e conferir:
   - que os stems batem com os do servidor 2;
   - o tempo e o custo;
   - que o pod sumiu do painel no final.
4. **Clone e configuração no servidor 1:**
   - clonar o repo em `/root/Audio_Separation_Pipeline`;
   - criar `.env` com `COMPOSE_FILE=docker-compose.servidor1.yml`;
   - copiar o `tmp/` e o `logs/` do servidor 2 (fila, histórico do Hub).
5. **Troca:**
   - parar o container no servidor 2 e só depois subir o do servidor 1. Os dois leem e apagam o mesmo
     `Filmes_Entrada`, então nunca podem rodar juntos;
   - no Hub, mudar o `"servidor"` da audio-pipeline para o servidor 1.
6. **Voltar atrás:** parar o container do servidor 1 e subir de novo o do servidor 2, enquanto ele existir.

## Ferramentas

- `tools/runpod_gpus.sh`: lista as GPUs de pod com id, memória e preço.
- `tools/runpod_setup_servidor1.sh`: prepara o usuário `runpod` no servidor 1.

Referências: [API v2](https://docs.runpod.io/api-reference-v2/overview),
[criar pod](https://docs.runpod.io/api-reference-v2/pods/create-a-pod),
[preços](https://www.runpod.io/pricing).
