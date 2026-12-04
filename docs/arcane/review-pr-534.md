# Revisão do PR upstream #534: CalDAV e CardDAV

Revisão de segurança e qualidade do PR hieunc229/mailflare#534 "CalDAV and CardDAV sync: calendar, contacts, connection panel", com fusão de ensaio no ramo `arcane/pr-534` do nosso fork. Data: 2026-12-04.

## Resumo

| Campo | Valor |
|---|---|
| SHA da cabeça do PR | `dc7c9f0816dde3ae7866c6b8909a7cc60391e249` |
| Commits | 24 |
| Ficheiros alterados | 134 (+9315 / -219) |
| Base do PR | um `main` mais antigo, terminado em `0102_contact_details` |
| Estado | OPEN, não é rascunho, sem revisões |
| Fusão de ensaio | CONFLITOS NÃO TRIVIAIS, `git merge --abort` executado |
| Veredito final | **NOT_MERGEABLE** |

## Sinais do mantenedor e do upstream

- O PR está aberto e não é rascunho; ninguém o marcou como não pronto.
- Sem revisões nem decisão de revisão. O único comentário é do bot da Vercel (pedido de autorização de deploy para a equipa do autor), sem conteúdo técnico.
- `gh pr checks`: um único check, "Vercel", falha porque falta autorizar o deploy; não é um erro de testes nem de compilação. Não há CI de testes no upstream.

## Checklist de segurança

| Ponto | Veredito | Evidência |
|---|---|---|
| Autenticação em todos os métodos DAV | OK | `src/lib/dav/handler.ts:188-192`: `authenticateAppPasswordRequest` corre antes de ler qualquer corpo; 401 sem chave, 429 por tentativas. Só chaves `kind = app` com o âmbito `dav` passam (`src/lib/auth/app-passwords.ts:43-51`, verificação do âmbito em `src/lib/api/key-auth.ts:29`). OPTIONS sem credenciais é aceitável (RFC 4918); o `.well-known` sem credenciais responde 301 (`handler.ts:181-185`). |
| DAV desligado por omissão e interruptor de administrador | OK | `handler.ts:176` responde 404 a tudo enquanto `isDavEnabled` for falso; âmbito `dav` só é emitido com DAV ligado (`app-passwords.ts:32-34`, validação na criação em `src/app/api/app-passwords/route.ts:66-67`). Calendário desligado por conta responde 403 (`handler.ts:197`). |
| HTTPS obrigatório, HTTP 403 | OK | `app-passwords.ts:66-74` (`isSecureAppPasswordTransport`) corre antes de qualquer consulta à base de dados; `handler.ts:189` responde 403 com explicação sobre `TRUST_PROXY`. Bearer é recusado (`app-passwords.ts:81-94`). |
| XML seguro | OK | `src/lib/dav/body.ts:2` e `9-25`: 256 KiB contados no fluxo antes de analisar. `src/lib/dav/xml.ts:37-38`: DOCTYPE e instruções de processamento recusados; saxes só conhece as cinco entidades predefinidas, pelo que não há expansão de entidades; limites de profundidade 32, 20000 elementos e 64 KiB de texto (`xml.ts:9-11`); tipo de conteúdo restrito a XML (`src/lib/dav/common.ts:77`). Testes: `tests/dav-xml.test.mjs` (bomba de entidade, DOCTYPE, PI, limites). |
| Travessia de caminhos e enumeração de objectos | OK | `handler.ts:40-59` (`locate`): o terceiro segmento tem de ser igual ao `userId` autenticado, o nome da colecção tem de ser `default` e o membro valida `MEMBER_NAME` e a extensão `.ics`/`.vcf`; qualquer outra coisa é 404. Nos relatórios, `src/lib/dav/reports.ts:26-45` (`memberNameFromHref`) exige o mesmo anfitrião e a base do próprio utilizador. Teste "another user's paths are 404, not 403" em `tests/dav-handler.test.mjs:207`. Não há colecções partilhadas nesta versão, pelo que a questão do `mailbox_access` não se aplica; apenas a colecção `default` do próprio utilizador é servida. |
| Escrita segura (PUT, DELETE) | OK | `src/lib/dav/writes.ts:20-25`: tipo aceite (415) e 1 MiB contados no fluxo (413) antes de analisar; forma validada por `calendar-parse.ts` (máx. 40 VEVENTs, 1000 EXDATEs, 100 participantes, recorte de texto) e `card-parse.ts`; limites de armazenamento 50 MB de calendário, 20 MB e 5000 cartões (`writes.ts:10-11`, `card-store.ts` MAX_CARDS) com 507; guarda de concorrência por lote atómico (`writes.ts:60-73`, mapeada para 412); só escreve na base de dados, não há escrita de ficheiros. |
| Limitação de pedidos | OK, com nota | `server/runtime/env.ts` (Node): `DAV_RATE_LIMIT` = `openRateLimiter(600, 60)`, e ainda `DAV_WRITE_RATE_LIMIT` = 120/60 como bónus; `wrangler.jsonc` acrescenta o binding DAV_WRITE_RATE_LIMIT 120/60 (o de 600/60 já existia). `handler.ts:192` e `221` respondem 503 com `Retry-After`. Nota: os limitadores falham abertos quando o binding falta ou o limitador lança (`handler.ts:113-131`), igual aos restantes limitadores da casa e documentado em `docs/security.md`. |
| Injecção em iCalendar e vCard servidos a clientes | OK | `src/lib/calendar/ics.ts:14-21` (`escapeIcsText`): controlos removidos e CR, LF e CRLF viram `\n`, pelo que o texto do evento não abre uma linha nova; `src/lib/dav/card-edit.ts:55-62` (`escapeText`) para vCard; os cartões recebidos por PUT são servidos byte a byte (armazenados tal e qual); o XML das respostas é escapado (`xml-writer.ts`, `collections.ts:65-84`). |
| Segredos em registos | OK | `git grep "console\."` nos módulos DAV: só avisos sobre limitadores, semente do livro de endereços e falhas de base de dados, nunca a chave ou o cabeçalho de autorização. |

## Achados

1. MÉDIO, de integração: colisão de numeração de migrações. O PR acrescenta `0103_calendar_event_rrule`, `0104_dav_change_names` e `0105_contacts_dav_card` (SQLite) e 0027 a 0029 (PostgreSQL e MySQL) sobre um `main` antigo. O `main` actual já usa esses números para outras migrações: `0103_private_templates` a `0110_backup_restore_state` (`drizzle/migrations/meta/_journal.json`, entradas idx 95 a 102). Resolver exige renumerar as migrações do PR nos três dialetos, os três `meta/_journal.json`, os três bundles (`src/lib/migrations/bundle*.json`) e as referências na documentação (por exemplo, o parágrafo "Migration 0103" em `CLAUDE.md`). Este é o conflito que bloqueia a fusão.
2. BAIXO, de qualidade: o PR introduz um erro novo de lint num ficheiro que toca: `src/app/api/calendar/events/[eventId]/route.ts:48` (`prefer-const`, `inviteErrors` nunca reatribuído). O `npm run lint` no upstream já falha no `main` (10 erros preexistentes, entre eles `tests/vercel-runtime.test.mjs:9`), pelo que o portão de lint falha nos dois lados, mas este erro é novo e do PR.
3. OBSERVAÇÃO: `buildCard` escreve a linha `EMAIL` sem escapar (`card-edit.ts:92`). Risco residual baixo: os endereços provêm de contactos criados via API, que passam por `parseAddress` (`src/app/api/contacts/route.ts:91-95`), e a ficha é do próprio utilizador. Escapar aqui seria defesa em profundidade.

## Cobertura de testes do PR

Doze ficheiros de testes novos ou alterados, todos a correr no corredor `node --test` do repositório e todos a passar:

- `tests/dav-handler.test.mjs`: credenciais (nenhuma, errada, âmbito errado, tipo errado: 401), HTTP simples: 403, tentativas: 429, caminhos de outro utilizador: 404, DAV desligado: 404, calendário desligado: 403, MKCALENDAR/MKCOL: 403.
- `tests/dav-xml.test.mjs`: DOCTYPE recusado, bomba de expansão de entidade recusada, instruções de processamento recusadas, limites de profundidade e de texto, escaping do escritor.
- `tests/dav-writes.test.mjs` e `tests/dav-reports.test.mjs`: precondições (If-Match fraco: 412), conflito de UID, tamanho, tipo e forma recusados, 507 nos limites de armazenamento, orçamento de escritas, consultas e multiget com cortes e 507.
- `tests/dav-contacts.test.mjs`, `tests/dav-card-edit.test.mjs`, `tests/dav-calendar-parse.test.mjs`, `tests/dav-change-log.test.mjs`, `tests/dav-apple-profile.test.mjs`, `tests/dav-sync-panel.test.mjs`, `tests/calendar-rrule.test.mjs`, `tests/app-password-route.test.mjs` (o âmbito `dav` só existe com DAV ligado).

A cobertura pedida (autenticação, limites, recusa de XML, travessia) está presente e a correr no corredor oficial.

## Fusão de ensaio e portões

- `git merge --no-ff pr-534`: 15 ficheiros em conflito (documentos, três `_journal.json`, três `bundle*.json`, `src/app/api/app-passwords/route.ts`, o painel de definições, `docs/self-hosting.md`). Os conflitos de código exigem combinar alterações independentes (por exemplo, `jmapSessionUrl` do `main` com o novo objecto `dav` do PR) e os de migração exigem a renumeração do achado 1, o que não é trivial. `git merge --abort` executado.
- Portões, medidos na árvore completa do PR (`git archive pr-534`), não na fusão:
  - `npx tsc --noEmit`: sai 0, sem erros.
  - `npm run lint`: sai 1. No PR: 3 erros (1 novo do PR, ver achado 2; 2 preexistentes no `main`). No `main`: sai 1 com 10 erros preexistentes, pelo que o portão já falha no ponto de partida.
  - `node --test tests/*.test.mjs`: sai 1. 2344 testes: 2319 passam, 23 falham (em 9 ficheiros), 2 saltados. Os 9 ficheiros que falham (`tests/domain-force-delete-route.test.mjs`, `tests/message-selection-navigation.test.mjs`, `tests/message-undo-toast-store.test.mjs`, `tests/message-undo-toast-ui.test.mjs`, `tests/promotions-intake.test.mjs`, `tests/remote-images-reader.test.mjs`, `tests/search-negation-null-columns.test.mjs`, `tests/send-view-status.test.mjs`, `tests/workers-ai-stream.test.mjs`) falham de forma idêntica no `main` neste ambiente (dependência opcional `@asamuzakjp/css-color` em falta para o jsdom, desacerto de mock no esbuild e caminhos de ambiente) e nenhum é tocado pelo PR. Todos os testes DAV, CalDAV e CardDAV do PR passam.

## Veredito final

**NOT_MERGEABLE.** Motivo exacto: conflito não trivial de numeração de migrações entre o PR e o `main` actual (`drizzle/migrations/meta/_journal.json`: o PR acrescenta idx 85 a 87 com as etiquetas `0103_calendar_event_rrule`, `0104_dav_change_names` e `0105_contacts_dav_card`, mas o `main` já tem idx 95 a 102 com `0103_private_templates` a `0110_backup_restore_state`), mais 15 ficheiros em conflito que exigem renumeração em três dialetos, bundles e documentação. A fusão foi abortada conforme instruído.

Em segurança, o conteúdo do PR não tem achado crítico nem alto: cada caminho DAV exige uma app password com o âmbito `dav` por HTTPS, os limites de tamanho (256 KiB em XML, 1 MiB em PUT) e de pedidos (600 por minuto com 503 e `Retry-After`) existem e têm testes, e não há travessia de caminhos nem injecção em iCalendar ou vCard. Se a renumeração for feita e o `prefer-const` de `src/app/api/calendar/events/[eventId]/route.ts:48` corrigido, o PR ficará em condições de fusão do ponto de vista de segurança; o portão de lint continuará a falhar por erros preexistentes no `main`, que o PR não piora além do achado 2.
