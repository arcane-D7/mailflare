# Revisao de seguranca e qualidade: upstream PR #541 (IMAP e submissao SMTP para Docker/Node)

Data: 2026-12-04. Revisor: agente arcane. Escopo: revisao de seguranca do diff completo e tentativa de merge na nossa copia (fork arcane-D7/mailflare, commit base df2bcf41).

## 1. Ficha do PR

| Campo | Valor |
|---|---|
| PR | hieunc229/mailflare #541, "IMAP and SMTP submission for Docker/Node (combines #391-#399)" |
| Estado no upstream | OPEN, nao e draft; revisao do mantenedor hieunc229: **CHANGES_REQUESTED** |
| Head | `f7f5c9bf` (43 commits entre df2bcf41 e f7f5c9bf) |
| Dimensao | 115 ficheiros, +18462/-123 linhas |
| Componentes | servidor IMAP em `server/imap/` (leitura, escrita, CONDSTORE/QRESYNC), submissao SMTP em `server/submission.ts`, 6 migracoes novas, ~7600 linhas de testes |
| Checks no upstream | Vercel: fail (falha de autorizacao de deploy, infraestrutura; nenhum check de codigo) |

O PR esta desligado por omissao: so arranca com `IMAP_ENABLED=1` / `SUBMISSION_ENABLED=1` no runtime Node (`server/index.ts`, linhas ~150-210; `src/lib/imap/config.ts` linhas 49, 104). Instalacoes em Workers nao recebem nada.

## 2. Sinais do mantenedor

O mantenedor hieunc229 pediu alteracoes (CHANGES_REQUESTED): a versao esta retida porque os numeros de migracao ja estao usados no main (main ja usa 0103 `private_templates`, 0104 `primary_domain`, 0105 `domain_provider_states`; o PR quer 0103-0105 para IMAP) e o codigo entra em conflito com o codigo actual de app passwords e backups no main. Pediu rebase e renumeracao.

Este sinal, sozinho, impede um veredicto SAFE_TO_MERGE pela regra "ninguem marcou como nao pronto".

## 3. Veredicto final: NOT_MERGEABLE (com NOT_SAFE potencial apos rebase)

A tentativa de merge (`git merge --no-ff pr-541` no ramo `arcane/pr-541`) teve **19 ficheiros em conflito** nao triviais e foi abortada com `git merge --abort` (verificada: arvore limpa de volta em df2bcf41). Os conflitos exigem decisoes do autor, nao resolucao mecanica:

- `package.json` / `package-lock.json`: o PR **desce a versao do mailauth de ^8.2.0 (main) para ^4.13.3** e adiciona `imap-handler` e `imapflow`; `smtp-server` sobe de ^3.19.12 (main) para ^3.21.7 (este em si nao e conflito de conteudo, mas exige atualizacao do lockfile). Um merge directo rebaixaria uma dependencia de seguranca (DKIM/assinatura) no nosso main.
- Journals de migracoes (`drizzle/migrations*/meta/_journal.json` x3): numeros 0103-0105 (SQLite) e 0027-0029 (PG/MySQL) ja ocupados no main; exigem renumeracao de ficheiros, journal e bundles (`src/lib/migrations/bundle*.json`, tambem em conflito).
- `scripts/db-smoke.ts`, `src/lib/backups/export.ts` (4 blocos), `src/lib/backups/table-groups.ts`, `src/lib/backups/types.d.ts`, `server/runtime/realtime.ts`, `src/lib/mailboxes/types.d.ts`, rotas de autenticacao/attachments, `.env.docker.example`, `tests/private-draft-backfill.test.mjs` e `docs/self-hosting.md` (apagado no nosso main, modificado no PR: conflito modify/delete).

Conclusao: rebase e renumeracao pelo autor sao obrigatorios antes de qualquer novo merge.

## 4. Checklist de seguranca (evidencia de ficheiro:linha no diff do PR)

| Item | Veredicto | Evidencia |
|---|---|---|
| Autenticacao em todos os caminhos de leitura/escrita de mail | PASS | Login IMAP e AUTH SMTP passam sempre por app password com scope `imap`/`submission` (`src/lib/imap/auth.ts` linhas 94-107); `authOptional: false` na submissao (`server/submission.ts` linha 165); sessao revalidada contra a BD primaria a cada comando de escrita e por minuto (`server/submission.ts` linhas 336-353; `server/imap/connection.ts` linha 771) |
| Nunca a palavra-passe da conta | PASS | So chaves `kind=app` com o scope do protocolo (`src/lib/auth/app-passwords.ts` `authenticateAppPassword`); teste dedicado `tests/imap-auth.test.mjs` "the account password is not accepted" e `tests/submission-logic.test.mjs` (scope errado falha) |
| Comparacao segura a tempo | PASS | Chaves resolvidas por SHA-256 + `timingSafeEqualText` (`src/lib/api/find-api-key.ts` linhas 60-92, `src/lib/api-keys.ts` linhas 22-28); bcrypt so para chaves antigas, tudo igual ao main |
| Limites de forca bruta | PASS | Orcamento de tentativas partilhado por /64 de IP entre DAV, JMAP, IMAP e submissao, gasto antes da lookup (`src/lib/auth/app-passwords.ts` `allowAppPasswordGuessFrom`; `src/lib/imap/auth.ts` linha 95); atraso de 1 s e desligamento apos 5 falhas (IMAP, `server/imap/connection.ts` linhas 61, 744-756) ou 3 (SMTP, `server/submission.ts` MAX_FAILED_LOGINS=3) |
| Limites de ligacao | PASS | IMAP: 500 por processo, 30 por IP (/64), 20 por utilizador, 100 cmd/s, budget de bytes de FETCH, budget de memoria de APPEND (`server/imap/server.ts` linhas 61-64, 110-135). SMTP: 100 por processo, 10 por IP, 60 transaccoes/min, orcamento de DATA de 256 MiB no processo, 512 KiB de output pendente (`server/submission.ts` linhas 68-71, 143-160, 208, 342-351) |
| Limites de tamanho e timeouts | PASS | Framer IMAP com limites de linha, literal e comando pre/post login, 1000 linhas em fila, rejeicao antes de ler bytes (`server/imap/framing.ts` linhas 32-57, 220-288); idle 60 s pre-auth / 30 min auth, deadline de login 120 s, AUTH SMTP 30 s, handshake TLS 10 s, APPENDLIMIT anunciado |
| Esgotamento de memoria/CPU | PASS | APPEND cobrado x fator contra budget global (`server/imap/server.ts` reserveAppend); DATA da submissao largado acima do limite ou do orcamento e devolve 552/452 (`server/submission.ts` linhas 380-407); parser MIME vendido com limites de aninhamento/partes (NOTICE em `server/imap/vendor/imapkit/`) |
| Separacao de privilegios / caixas partilhadas | PASS | Namespace so lista caixas dentro do scope da chave (`src/lib/imap/namespace.ts` loadNamespace); caixas de outros ficam sob `Shared/<endereco>/`; acesso re-verificado por comando (`canStillSee`, linha 88); permissoes de escrita respeitadas (`mayAddTo`, linhas 38-41); caixas read-only ficam READ-ONLY no SELECT (`server/imap/commands/mailbox.ts` linha 72) |
| Rascunhos privados visiveis so ao autor | PASS | Marca `imap_uids.private_user_id` e filtros em todos os caminhos (`src/lib/imap/visibility.ts` linhas 9-12; `src/lib/imap/sync.ts` linhas 205-246); 27 testes em `tests/imap-draft-privacy.test.mjs` |
| Injecao de cabecalhos / spoofing de remetente | PASS | Mensagem re-composta pelo caminho `sendEmail` (nao e relay); From e MAIL FROM tem de ser enderecos do proprio login na mesma caixa, com `canSendOnBehalf` (`src/lib/imap/submission.ts` linhas 248-256); destinatarios decididos pelo envelope, headers insolitos largados, Bcc correcto (linhas 258-271); quebras de linha achatadas (linha 79-80, testado em `tests/submission-logic.test.mjs` linha 237); normalizacao estrita de enderecos com punycode (linhas 56-74) |
| TLS / plaintext | PASS | Desligado por omissao e o servidor nem arranca sem certificado (`server/index.ts`); LOGIN/AUTH recusados fora de TLS (`server/imap/connection.ts` linha 304 `loginAllowed`, LOGINDISABLED no CAPABILITY); plaintext exige flag + bind em loopback (IMAP: `server/imap/server.ts` linhas 76-77; SMTP: `server/submission.ts` linhas 152-153); AUTH escondido do EHLO antes de TLS (linhas 106-125); TLS 1.2 minimo |
| Registo de segredos ou corpos de mensagens | PASS | Linhas de falha de login so com IP (/64), razao e utilizador truncado a 64 chars imprimiveis, nunca a password (`server/imap/connection.ts` linhas 735-741; `server/submission.ts` linhas 292-295); nenhum log de corpo de mensagem encontrado em `server/imap` ou `server/submission.ts` |
| Vazamento de stack traces | PASS | Erros internos viram 451/554 genericos; detalhes do provider fora da resposta (testado em `tests/submission-logic.test.mjs` linhas 293-329) |
| Traversal em nomes de caixas | PASS | Nomes vêm sempre do namespace do acesso, nunca do cliente (LIST casado contra `namespace.folders`, `server/imap/commands/mailbox.ts` linhas 221-290); nomes de utilizador com prefixo `Shared/` renomeados para colidir (`clearOfSharedName`, `src/lib/imap/namespace.ts` linha 52); UTF-7 modificado com codec estrito |

Nenhum achado critico ou alto foi encontrado no codigo do PR em si. Pontos menores (baixos): (1) `availableAppPasswordProtocols` le `process.env` directamente em vez do `env` passado (`src/lib/auth/app-passwords.ts`), aceitavel no runtime Node mas importa confirmar no rebase; (2) o downgrade do mailauth para 4.x precisa de justificacao de seguranca se sobreviver ao rebase.

## 5. Cobertura de testes

Boa e no formato do repositorio (`node --test tests/*.test.mjs`): auth e revogacao (`imap-auth`, `submission-logic`), limites do framer (`imap-framing`), injecao e spoofing (`submission-logic` linhas 171-246), limites horarios (`submission-logic` linhas 347-380), privacidade de rascunhos (27 testes), protocolo, escritas, CONDSTORE, MIME. Clientes reais (imapflow, nodemailer) em `tests/helpers/`.

## 6. Resultados dos gates (executados por nos)

A tentativa de merge falhou, pelo que os gates oficiais nao correm sobre arvore mista. Corremos o que foi possivel no codigo do PR em worktree separado (`C:/Projects/mailflare-wt/pr-541-gates`, detached em f7f5c9bf) contra o node_modules do nosso main:

- `npx tsc --noEmit`: **FALHA** com 10 erros, todos TS2307 "Cannot find module 'imap-handler'/'mailauth'": o PR exige dependencias que o nosso main nao tem. Nenhum erro de codigo real. (O autor reporta tsc limpo com as dependencias dele.) Veredicto: bloqueado pela divergencia de dependencias.
- `npm run lint`: os unicos erros fora dos TS2307 sao pre-existentes no main (`tests/vercel-runtime.test.mjs` no-assign-module-variable). Ficheiros do PR limpos.
- `node --test`: `submission-logic` + `imap-framing` + `imap-auth` = **63 pass, 0 fail**; `submission.test.mjs` pass; `imap-draft-privacy.test.mjs` nao corre (falta `imapflow`, devDependency que so o PR traz). Suite completa: nao executavel sem instalar as dependencias do PR (proibido no ambiente).

## 7. Tarefa de merge

- `git fetch upstream pull/541/head:pr-541` e `git fetch upstream main`: ok. Head do PR: f7f5c9bf.
- `git merge --no-ff pr-541`: 19 conflitos nao triviais; **abortado** (`git merge --abort`), arvore verificada limpa em df2bcf41. Veredicto: **NOT_MERGEABLE**.
- Gates: ver sec. 6. Nenhum servidor arrancado; nenhum npm ci/install; main intocado.

## 8. Veredicto final

**NOT_MERGEABLE** (e, com o sinal do mantenedor, tampouco SAFE_TO_MERGE). Racional: (1) o mantenedor pediu alteracoes e retive o PR; (2) 19 conflitos nao triviais, incluindo conflito de numeros de migracao ja usados no nosso main e um downgrade do mailauth; (3) os gates nao podem passar numa arvore mista. O codigo em si nao apresentou achados criticos ou altos de seguranca no diff: se o autor fizer rebase com renumeracao de migracoes, sem rebaixar o mailauth, e com as dependencias novas, o PR passa a candidato a SAFE_TO_MERGE sujeito a re-revisao das zonas de conflito (backups, db-smoke, app passwords).
