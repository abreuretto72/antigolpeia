# Auditoria técnica — AntiGolpeia

> Auditoria de especialista do código em `claude/auexpert-0BlyM`.
> Data: 2026-06-05 · Versão auditada: 1.0.2+3
> Escopo: app Flutter (`lib/`), Edge Functions (`supabase/functions/`), schema/RLS (`supabase/`), segurança e build.

Esta auditoria foi feita por leitura de código (não há SDK Flutter/Dart neste ambiente
para rodar `flutter analyze` / `flutter test`). Os achados de compilação foram validados
manualmente contra o código atual — o arquivo `analysis_report.txt` versionado está
**desatualizado** (descreve erros de `gmail_service`, `result_page` e imports que já
foram corrigidos no código atual; ver §5).

---

## 1. Resumo executivo

O projeto está bem estruturado para um app de estágio beta: separação clara por
`pages/`/`services/`/`features/`, sanitização de PII em duas camadas (cliente e Edge
Function), RLS habilitado em todas as tabelas, e segredos mantidos fora do versionamento.

Há, porém, **um bug de produção confirmado** que quebra o salvamento de toda análise de
SMS/WhatsApp/e-mail (§3.1), e **dois riscos de abuso/custo** relevantes na camada Supabase
(§2.1 e §2.2) que devem ser resolvidos antes de abrir o paywall ou crescer a base.

| Sev. | # | Achado | Área |
|------|---|--------|------|
| 🔴 Alto | 3.1 | `analyses.input_type` rejeita `sms`/`whatsapp`/`email` → erro ao usuário e histórico não salvo | Bug / Schema |
| 🔴 Alto | 2.1 | `analyze` sem rate-limit/paywall → custo Anthropic ilimitado por usuário anônimo | Custo / Abuso |
| 🟠 Médio | 2.2 | Política de INSERT em `community_fraud_patterns` aberta a qualquer `authenticated` → poisoning do dataset | Integridade |
| 🟠 Médio | 3.2 | `delete-account` não remove `public.users`/`usage_limits`/`referrals`/`subscriptions` e FK sem `ON DELETE CASCADE` → exclusão pode falhar (LGPD) | Correção / LGPD |
| 🟡 Baixo | 2.3 | CORS `*` em `analyze`/`check-sim-swap` (inconsistente com `delete-account`) | Segurança |
| 🟡 Baixo | 3.3 | `result` (jsonb) salvo sem sanitizar — pode ecoar PII vinda do modelo | Privacidade |
| 🟡 Baixo | 4.x | Lints/depreciações e ajustes de qualidade | Qualidade |
| ⚪ Info | 6 | README diz "Claude Sonnet"; código usa `claude-haiku-4-5` | Doc |

**Correção aplicada nesta branch:** §3.1 (migração `20260605_fix_analyses_input_type.sql` +
ajuste em `schema.sql`). Os demais achados estão documentados com a correção recomendada,
mas **não** foram aplicados automaticamente por tocarem em RLS/FK de produção — peça e eu aplico.

---

## 2. Segurança e privacidade

### 2.1 🔴 `analyze` sem limite de uso → custo Anthropic ilimitado
`supabase/functions/analyze/index.ts` autentica o usuário, mas o bloco de paywall é só um
`TODO` (linhas 106-118) e a tabela `usage_limits` (criada em `schema.sql`) **nunca é lida
nem escrita**. Como o app habilita **login anônimo** (`signInAnonymously` em
`main.dart:184`), qualquer pessoa obtém um JWT válido e pode chamar `analyze` em loop,
gerando chamadas ilimitadas à API da Anthropic por conta do dono do projeto.

**Recomendação:** implementar contagem diária por `user_id` (incrementar/checar
`usage_limits` com `last_reset`) antes do `fetch` à Anthropic e retornar `PAYWALL_TRIGGER`
ao exceder o limite free — o app já trata esse caso (`api_service.dart:86`). Adicionar
também um teto absoluto por janela de tempo como proteção de custo.

### 2.2 🟠 Poisoning do dataset comunitário
Em `20260405_community_fraud_patterns.sql` a política de INSERT é
`with check (auth.role() = 'authenticated')`. Usuários anônimos recebem o papel
`authenticated` no Supabase, então **qualquer cliente** pode inserir/forjar padrões
diretamente na tabela — marcando golpes reais como "seguro" ou poluindo a base com lixo.
O próprio comentário no arquivo reconhece isso ("Para produção, substitua por
`service_role`"). A escrita legítima deveria passar só pela RPC `upsert_fraud_pattern`
(que faz a agregação ponderada) ou pela Edge Function com `service_role`.

**Recomendação:** trocar a política de INSERT/UPDATE para `using (auth.role() =
'service_role')` e fazer o app submeter exclusivamente via RPC `upsert_fraud_pattern`
(que já é `security definer` e tem `grant execute` para `anon`/`authenticated`).

### 2.3 🟡 CORS amplo e inconsistente
`analyze` e `check-sim-swap` usam `Access-Control-Allow-Origin: '*'`, enquanto
`delete-account` usa `SUPABASE_URL`. Para um app mobile o `*` é tolerável (não há
cookies/origem de navegador), mas convém padronizar e restringir.

### 2.4 ✅ Pontos positivos de segurança
- `.env` versionado está **vazio** (sem segredos); `.gitignore` cobre keystore, `key.properties`,
  `google-services.json`, chaves `.p8` e `.env.*` sensíveis (validado via `git ls-files`).
- Credenciais Twilio/Anthropic e `service_role` ficam **só no servidor** (Edge Functions).
- Sanitização de PII (CPF, telefone, e-mail, nome) antes de persistir em `analyses`
  (`analyze/index.ts:47`) e antes de qualquer upload no cliente (`ai_dataset_service.dart:65`).
- RLS habilitado em todas as tabelas, com policies por `auth.uid()`.
- `delete-account` exige autenticação e usa `service_role` para apagar dados (apesar do §3.2).

---

## 3. Correção / bugs

### 3.1 🔴 (CORRIGIDO) `analyses.input_type` rejeita os tipos reais
`schema.sql:48` define `check (input_type in ('text', 'image'))`. Mas o app envia:

| Origem | `input_type` enviado |
|--------|----------------------|
| `gmail_service.dart:63` | `'email'` |
| `sms_monitor_service.dart:148` | `'sms'` |
| `notification_service.dart:110` | `'whatsapp'` ou `'email'` |
| `home_page.dart` / `share_extension_handler.dart` | `'text'` |

Quando `skip_save` é falso, o `INSERT` em `analyze/index.ts:146` **viola o CHECK** para
SMS/WhatsApp/e-mail → a função cai no `catch` e retorna **400** → o `functions.invoke` do
app lança exceção e o usuário vê *"Não foi possível analisar"* **mesmo com a análise da IA
tendo funcionado**, e nada é salvo no histórico. Ou seja, todo o monitoramento automático
(o principal diferencial do app) falha ao persistir.

**Correção aplicada:** migração `supabase/migrations/20260605_fix_analyses_input_type.sql`
e atualização de `schema.sql` para `check (input_type in ('text','image','sms','whatsapp','email'))`,
alinhando com o CHECK já usado em `community_fraud_patterns`. **Ação necessária:** aplicar a
migração no projeto Supabase (`supabase db push` ou SQL Editor).

### 3.2 🟠 `delete-account` incompleto + FK sem cascade (LGPD)
`delete-account/index.ts` apaga `analyses`, `authority_reports` e `backups`, depois chama
`auth.admin.deleteUser`. Mas:
- **Não** apaga `public.users`, `usage_limits`, `referrals` nem `subscriptions`.
- Em `schema.sql`, `public.users.id references auth.users` **sem `ON DELETE CASCADE`**, e
  `usage_limits`/`referrals`/`subscriptions` referenciam `public.users` também sem cascade.

Resultado provável: o `deleteUser` falha por violação de FK (linha do `public.users` ainda
referencia o `auth.users`), e a exclusão de conta — uma exigência de LGPD que o app
expõe na tela "Minha conta" — não completa.

**Recomendação:** adicionar `on delete cascade` às FKs que apontam para `auth.users`
(`public.users`) e para `public.users` (demais tabelas), **ou** apagar explicitamente todas
as tabelas dependentes na função antes do `deleteUser`. Migração sugerida em §7.

### 3.3 🟡 `result` jsonb salvo sem sanitização
`analyze/index.ts:152` salva `result` (a resposta completa do modelo). O campo `content` é
sanitizado, mas `result.explicacao`/`tipo_golpe` podem reproduzir trechos com PII vindos do
texto original. Baixo risco (o modelo costuma generalizar), mas para rigor LGPD vale
sanitizar os campos de texto do `result` antes do `INSERT`.

### 3.4 🟡 `_extractBody` do Gmail ignora `multipart/alternative` aninhado
`gmail_service.dart:71` percorre só `payload.parts` de primeiro nível buscando
`text/plain`. E-mails `multipart/alternative` dentro de `multipart/mixed` (comuns) têm o
corpo aninhado e retornariam `""`. Considerar recursão nas partes.

---

## 4. Qualidade de código e lints

- `lib/main.dart:34` — `runZonedGuarded(_bootstrap, ...)` chama `WidgetsFlutterBinding
  .ensureInitialized()` **dentro** da zona. O correto é chamar `ensureInitialized()` na
  **mesma zona** do `runApp`; aqui ambos estão na zona guardada, então está coerente — só
  garantir que nenhuma inicialização de binding ocorra fora dela.
- `gmail_service.dart` / `ai_dataset_service.dart` — duas implementações distintas de
  `sanitize`/regex de PII. Centralizar numa única utilidade evita divergência (a do
  `analyze/index.ts` é uma terceira cópia, em TS — aceitável por ser server-side).
- Vários `debugPrint`/`print` com conteúdo de análise — confirmar que não vazam mensagem do
  usuário em release (ex.: `gmail_service.dart:65`, `api_service.dart:24`). `debugPrint` é
  no-op fora de debug, ok; evitar `print` cru.
- `analysis_options.yaml` usa `flutter_lints: ^3.0.0` enquanto o SDK é Dart `^3.11.4`.
  Atualizar para `flutter_lints` ^5 traria lints mais recentes (e explicaria parte das
  depreciações `withOpacity` → `withValues`).

---

## 5. Sobre `analysis_report.txt` (desatualizado — recomendo remover/regerar)
O relatório versionado aponta erros que **não existem mais** no código atual:
- `gmail_service.dart` — já migrado para a API `google_sign_in` 7.x
  (`GoogleSignIn.instance.authenticate()` / `attemptLightweightAuthentication`).
- `result_page.dart` — já usa `SharePlus.instance.share(...)`; a variável `title` apontada
  não existe mais.
- `main.dart:4` "unused import login_page" — `LoginPage` É usada em `main.dart:197`.

Recomendo **regerar** com `flutter analyze > analysis_report.txt` num ambiente com SDK e
versionar o resultado real, ou removê-lo para não induzir a erro. Mesma observação para
`build_error.txt` (vazio) e `build_verbose.txt` (67 KB de log de build) — não deveriam ir
para o repositório.

---

## 6. Documentação
- `README.md:40` diz "IA: **Claude Sonnet**", mas a Edge Function usa
  `claude-haiku-4-5-20251001` por padrão (`analyze/index.ts:77`). Alinhar o README (ou tornar
  o modelo configurável via `app_settings.ai_model`, que a função já lê).
- README cita `minSdk: 21, target: 34`; confirmar contra `android/app/build.gradle.kts`.

---

## 7. Migração recomendada para §3.2 (não aplicada)

```sql
-- supabase/migrations/20260605_account_deletion_cascade.sql
alter table public.users          drop constraint users_id_fkey,
  add constraint users_id_fkey foreign key (id) references auth.users (id) on delete cascade;
alter table public.usage_limits   drop constraint usage_limits_user_id_fkey,
  add constraint usage_limits_user_id_fkey foreign key (user_id) references public.users (id) on delete cascade;
alter table public.referrals      drop constraint referrals_user_id_fkey,
  add constraint referrals_user_id_fkey foreign key (user_id) references public.users (id) on delete cascade;
alter table public.subscriptions  drop constraint subscriptions_user_id_fkey,
  add constraint subscriptions_user_id_fkey foreign key (user_id) references public.users (id) on delete cascade;
-- (nomes de constraint podem variar; confirmar com \d public.users no projeto)
```

---

## 8. Próximos passos sugeridos (prioridade)
1. Aplicar a migração de `input_type` (§3.1) — desbloqueia o histórico de SMS/WhatsApp/e-mail.
2. Implementar limite diário/paywall em `analyze` (§2.1) — protege custo antes de escalar.
3. Fechar a policy de INSERT de `community_fraud_patterns` para `service_role` (§2.2).
4. Corrigir exclusão de conta + cascade (§3.2) — conformidade LGPD.
5. Regerar/remover artefatos de análise versionados (§5) e alinhar README (§6).
