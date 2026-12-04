# Kit de operacoes do Mailflare (VM Oracle Cloud)

Scripts de operacao para a instalacao do Mailflare no VM Ubuntu arm64 (Docker 29,
volume `mailflare-data`, tunel Cloudflare, endereco publico `https://mail.mfreitas.dev`).
Todos os scripts sao silenciosos (sem perguntas interativas), registam uma linha de
log por passo, aceitam `--help` e, onde faz sentido, `--dry-run`.

## O que corre no servidor

| Ficheiro | O que faz |
| --- | --- |
| `rescue-raws.sh` | Copia, para `/srv/mailflare/rescue/<data-UTC>/`, todos os ficheiros em `blobs/inbound/` com mais de 12 h (mtime), mantendo o nome da chave, antes da varredura das 02:00 UTC apagar orfaos. Apaga pastas de rescue com mais de 14 dias. |
| `orphan-check.sh` | Tira uma copia consistente da base de dados SQLite (WAL: nunca copia ficheiro cru) e, com python3, conta: ficheiros em `blobs/inbound/` cuja chave nao tem linha em `messages.rawR2Key`, e linhas de `outbound_jobs` com estado `queued` e `scheduled_at` no passado. Com `--fail-on-orphans` sai com codigo 1 quando algum contador e maior que zero (para alertas no cron). `--json` para saida maquina. |
| `backup-restic.sh` | Backup diario com restic (imagem `restic/restic` em docker, ou binario no PATH) do snapshot SQLite consistente, do diretorio `blobs` do volume, e de `docker-compose.yml` e `.env.docker` (o repositorio restic e cifrado, por isso o ficheiro de ambiente pode ser incluido). Exclui a pasta `rescue`. Depois `restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6`. `--check` corre `restic check`. `--dry-run` nao escreve nada. |
| `update.sh IMAGE_REF` | Atualizacao segura da imagem: pre-verificacoes (orphan-check, mais de 5 GB livres, contentor saudavel), backup restic, registo da imagem atual em `/srv/mailflare/previous-image.txt`, reescrita da linha `image:` no compose (com copia de seguranca), `docker compose pull` e `up -d`, espera de ate 180 s por `health=healthy` e por HTTP 200 em `https://mail.mfreitas.dev/api/setup/status`, e resumo final. |
| `install.sh` | Instalacao idempotente: copia os scripts para `/srv/mailflare/bin/`, cria `rescue/`, `backup/` e `logs/`, escreve `/etc/cron.d/mailflare` com os horarios, e cria `backup.env` (modelo com placeholders) e `backup-password` (`openssl rand -base64 48`) se nao existirem, ambos com chmod 600. |

Precedencia dos scripts: `backup-restic.sh` e `update.sh` tiram o proprio snapshot
SQLite consistente com a imagem da aplicacao (`better-sqlite3`, API `backup`), com
recurso a copia por `sudo` mais `sqlite3`/python3 como fallback. O `orphan-check.sh`
e executado pelo `update.sh` nas pre-verificacoes.

## Ficheiros de ambiente e permissoes

- `/srv/mailflare/.env.docker`: ambiente da aplicacao, criado antes do primeiro arranque, chmod 600.
- `/srv/mailflare/backup.env`: configuracao do restic (`RESTIC_REPOSITORY`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `RESTIC_PASSWORD_FILE`), criado pelo `install.sh` com placeholders, chmod 600. Preencher todos os placeholders antes do primeiro backup.
- `/srv/mailflare/backup-password`: palavra-passe do repositorio restic, gerada pelo `install.sh`, chmod 600. Guardar uma copia fora do VM: sem ela o repositorio e ilegivel.
- `/srv/mailflare/previous-image.txt`: referencia da imagem anterior a cada atualizacao, chmod 600, usada pelo `update.sh --rollback`.

Nunca imprimir nem guardar segredos em ficheiros de log; os scripts leem os valores
por caminho de ficheiro.

## Horarios do cron (`/etc/cron.d/mailflare`)

O ficheiro define `SHELL`, `PATH` e `MAILTO` vazio, e os horarios estao no fuso do
anfitriao (o `install.sh` regista o fuso no log, via `timedatectl`).

| Hora (fuso do anfitriao) | Comando |
| --- | --- |
| 01:30 diario | `rescue-raws.sh`, log em `logs/rescue.log` |
| 01:45 diario | `orphan-check.sh --fail-on-orphans`, log em `logs/orphan.log` |
| 03:10 diario | `backup-restic.sh`, log em `logs/backup.log` |
| domingo 04:00 | `backup-restic.sh --check`, log em `logs/backup-check.log` |

Os horarios foram escolhidos em volta da varredura da aplicacao das 02:00 UTC
(o rescue corre antes, o backup depois, no periodo mais calmo do dia). Se o fuso
do anfitriao nao for UTC, ajustar as horas em conformidade.

## Fluxo de atualizacao semanal

1. **Pre-backup**: correr `backup-restic.sh` (ou deixar o cron) e confirmar que o snapshot e recente.
2. **Pre-verificacoes**: `orphan-check.sh` sem orfaos, mais de 5 GB livres, contentor saudavel. O `update.sh` faz isto sozinho.
3. **Fixar a imagem**: escolher a referencia nova por digest ou tag `sha-` e correr `update.sh <ref>`. O script grava a imagem anterior em `previous-image.txt`, reescreve a linha `image:` do compose (com copia `.bak`), faz `docker compose pull` e `up -d`.
4. **Saude**: o script espera ate 180 s por `docker inspect` `health=healthy` e por HTTP 200 em `/api/setup/status`.
5. **Teste funcional**: receber uma mensagem real (enviar para um endereco do dominio e confirmar que entra) e enviar uma mensagem de resposta; so depois considerar a atualizacao concluida.
6. **Rollback**: se algo falhar, `update.sh --rollback` repoe a referencia anterior do `previous-image.txt` e volta a subir a pilha. As migracoes so avancam: para voltar atras nos dados e preciso restaurar o backup (ver abaixo). O `--rollback` nao restaura dados automaticamente; imprime as instrucoes de restauracao.

## Procedimento de rescue de um raw orfao

Um raw orfao e um ficheiro em `blobs/inbound/` cuja chave nao aparece em
`messages.rawR2Key`; a varredura noturna das 02:00 UTC apaga-o quando tem mais de
24 h. O `rescue-raws.sh` copia para `/srv/mailflare/rescue/<data-UTC>/` tudo o que
tem mais de 12 h, mantendo o nome da chave, e a rotina de arranque de recuperacao
(quando presente no fork) volta a inseri-los na base de dados no boot.

Para recuperar a mao:

1. Encontrar o ficheiro: `orphan-check.sh` lista as chaves orfas (em modo texto ou `--json`, campo `orphans_sample`); a pasta de rescue tem o mesmo nome de chave em `/srv/mailflare/rescue/<data>/`.
2. Confirmar que o contentor apagou o original: dentro do volume, `docker run --rm -v mailflare-data:/data alpine ls /data/blobs/inbound/`.
3. Re-inserir por mao so faz sentido com a mensagem intacta: copiar o ficheiro de volta para `/data/blobs/inbound/` com a chave original e criar a linha correspondente em `messages` (id, `raw_r2_key`, `from_addr`, `to_addr`, direcao `inbound`, timestamps) via SQL dentro do container, com a base de dados parada (`docker compose stop mailflare`) para respeitar o modo WAL. O caminho preferivel e a rotina de recuperacao no arranque, quando o fork a tiver.
4. O backup da aplicacao em `/data/blobs/backups/database/` (dentro do volume) tambem pode conter copias diarias anteriores; preferir essa rota quando o objetivo e recuperar varias mensagens de uma vez.

## Requisitos no VM

- Docker 29 (docker compose v2), python3 no anfitriao.
- Imagens em cache na primeira utilizacao: `alpine` (listagem de ficheiros), `busybox` (fallback do rescue), `restic/restic` (backup). Puxadas uma unica vez, nunca em cada corrida.
- `restic` binario no PATH dispensa a imagem, mas nesse caso os blobs do volume so entram se o ponto de montagem do volume for legivel.
- Shellcheck nao esta disponivel no VM; a validacao local e `bash -n` e os dry-runs.
