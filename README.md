# Lince — headhunter pessoal e curador de vagas (custo zero)

Uso pessoal para 3 a 5 pessoas. Backend = Supabase (plano gratuito) + GitHub Actions. Fontes = **só** feeds RSS/Atom e APIs públicas.

```
 App Flutter ──login + RLS──►  Supabase (Postgres · Auth · Storage · Realtime)
     │                              │
     │ marca "pendente"             │ trigger + pg_net
     │ (currículo, cover letter,    ▼
     │  "executar agora")      GitHub repository_dispatch
     │                              │  (+ cron 4x/dia como garantia)
     ▼                              ▼
 Realtime  ◄── grava resultado ◄── GitHub Actions: python -m motor
```

**Consequência importante:** currículo e cover letter são processados pelo Python no Actions. O app não espera uma resposta síncrona: ele marca `pendente`, mostra "gerando…" e recebe o resultado pelo Realtime. Espere de ~30 s a poucos minutos (a fila do Actions não é instantânea).

## Estrutura

```
supabase/001_schema.sql        Etapa 1: tabelas, anti-duplicação, RLS, fila, skill gap
supabase/002_onboarding_pessoa.sql   cadastro de cada pessoa (por e-mail) + conferência
motor/                         Etapa 2: motor Python (roda no Actions)
  curriculo.py                   PDF → texto → perfil (habilidades, anos, senioridade)
  texto.py                       limpeza de HTML/Markdown + resumo "anti-enrolação"
  taxonomia.py                   habilidades, senioridade, modalidade, categoria, restrição geográfica
  match.py                       % de match + skill gap por vaga
  fontes.py                      coleta (GitHub issues, Remote OK, RSS/Atom)
  ia.py                          cover letter (Gemini → Groq)
  orquestrador.py                fila, tarefas, filtros, blacklist, anti-duplicação, notificações
  banco.py                       única camada que fala com o Supabase
app/                           Etapa 3: Flutter (tema, logo, card do Kanban)
tests/test_motor.py            43 testes offline:  python -m unittest -v
.github/workflows/motor.yml    cron + repository_dispatch + execução manual
```

## Colocando para rodar

**Uma vez só (infraestrutura)**

1. **Supabase**: projeto novo → *SQL Editor* → rode `supabase/001_schema.sql`.
2. **Chaves**: *Settings → API Keys*. Copie a URL do projeto e a chave **secreta** (`sb_secret_...`; se só aparecerem as chaves antigas, crie as novas). A chave secreta ignora a RLS: ela só existe nos Secrets do GitHub, nunca no app. Teste de 10 segundos:
   `curl -i "https://<ref>.supabase.co/rest/v1/usuarios?select=id&limit=1" -H "apikey: sb_secret_..."` deve devolver 200.
3. **Authentication**: desative o cadastro aberto de novos usuários (as pessoas são criadas por você).
4. **GitHub**: suba este repositório → *Settings → Secrets and variables → Actions*. Secrets: `SUPABASE_URL`, `SUPABASE_SERVICE_KEY` (valor = a chave secreta), `GEMINI_API_KEY`; opcionais `GROQ_API_KEY` e `TELEGRAM_BOT_TOKEN`. Aba *Variables* (opcionais): `GEMINI_MODELOS`, `GROQ_MODELO`.
5. **Fila instantânea (recomendada)**: crie um token fine-grained do GitHub restrito a este repositório (permissões *Contents: read & write*, exigida pelo `repository_dispatch`) e guarde no Vault:
   ```sql
   select vault.create_secret('github_pat_XXXX',   'github_dispatch_token');
   select vault.create_secret('SEU_USUARIO/lince', 'github_repo');
   ```
   Sem isso nada quebra, mas currículo e cartas só são processados na próxima rodada do cron (até 6 h); você pode forçar em *Actions → Lince · motor → Run workflow*.
6. **Teste de saúde**: *Actions → Lince · motor → Run workflow*. Sem tarefas, o log deve terminar com "nenhuma tarefa vencida".

**Para cada pessoa** (a primeira é você): *Authentication → Users → Add user → Create new user* (e-mail, senha, "Auto Confirm User") e depois `supabase/002_onboarding_pessoa.sql`, um bloco por vez: nome, PDF do currículo, tarefas, Telegram, conferência. Nenhuma chave, segredo ou workflow novo é necessário por pessoa.

Local: `pip install -r requirements.txt && python -m unittest -v`.

## Decisões de arquitetura

- **Anti-duplicação no banco, não no código.** Três `UNIQUE` por usuário em `vagas` (ID da fonte, URL canônica, impressão digital de empresa+título+local) e uma função SQL que insere com `on conflict do nothing` e devolve só o que entrou. Duas execuções simultâneas não duplicam. Notificação usa `UPDATE … RETURNING` com `skip locked`: no máximo uma vez por vaga.
- **Kanban com dois estados a mais**: `nova` (caixa de entrada do robô) e `descartada`. Os cinco pedidos (Salva, Currículo Enviado, Entrevista, Rejeitado, Oferta) continuam como colunas.
- **Match explicável** (`match.py`): peso 3 se a habilidade está no título, 2 na seção de requisitos, 1 no resto; `match = peso do que você tem / peso total da vaga`, com piso no denominador (vaga com 1 habilidade não vira 100%) e −15 pontos por nível de senioridade acima do seu. Tudo em `config.py`.
- **Skill gap** em dois tempos: o motor grava `habilidades_faltantes` em cada vaga; a função `skill_gap_mercado(50, 70)` agrega as vagas de match mediano. No app: `supabase.rpc('skill_gap_mercado', params: {'p_min': 50, 'p_max': 70})`.
- **Privacidade da IA**: o texto do currículo que vai ao provedor sai sem e-mail, telefone, CPF e CEP; o texto da vaga entra no prompt como *dado* (defesa básica contra prompt injection em descrições de vagas).
- **Chaves**: a chave secreta do Supabase e as de IA só existem no Actions. O app usa a chave pública + login, e RLS garante que cada pessoa vê só as próprias linhas.

## Fontes de vagas

Campo `fontes` das tarefas (e `feeds_rss` para URLs de RSS/Atom):

| Fonte | Observação |
|---|---|
| `github:<dono>/<repo>` | Issues abertas de repositórios de vagas da comunidade brasileira, como `backend-br/vagas` e `frontendbr/vagas`. As *labels* (nível, contrato) viram pistas de senioridade e modalidade. |
| `remoteok` | API pública. Exige citar a fonte e linkar a vaga original: o card já mostra a fonte e o app deve abrir `url`. |
| `feeds_rss` | Qualquer feed RSS/Atom `https`. |

Para adicionar uma API nova, escreva um método `_nome` em `Coletor` que devolva `list[VagaBruta]` e registre-o no dicionário de `coletar()`. Cada fonte é lida **uma vez por execução**, com pausa entre requisições, retry com backoff e User-Agent identificado. Ajuste o `USER_AGENT` em `config.py` com o seu repositório.

## Limites e cuidados (confira de novo antes de depender)

- **Supabase gratuito pausa projetos com pouca atividade.** As leituras do motor (4x/dia) mantêm o projeto ativo, mas isso depende de o cron continuar rodando.
- **GitHub desativa workflows agendados** de repositório *público* após 60 dias sem atividade no repositório. Faça um commit de vez em quando ou reative em *Actions*. Em repositório público os logs também são públicos (o motor só registra contagens); repositório privado consome a cota mensal de minutos do plano.
- **Gemini gratuito**: limites valem por projeto, não por chave, e o conteúdo enviado no plano gratuito pode ser usado pelo Google para melhorar produtos. Por isso o currículo é redigido antes do envio, mas o restante do texto segue. Os IDs de modelo gratuitos mudam: confirme no AI Studio e use `GEMINI_MODELOS` / `GROQ_MODELO` sem mexer no código.
- **Groq gratuito**: limite por organização (as 3–5 pessoas dividem) e o gargalo costuma ser tokens por minuto, não requisições.
- **Heurísticas têm erro.** Taxonomia de habilidades, senioridade, modalidade e restrição geográfica são regras, não IA: revise os descartes no log e acrescente termos em `taxonomia.py`.
- **PDF escaneado (imagem) não é lido**: o app deve avisar para exportar um PDF com texto. OCR ficou de fora por custo.

## App (Etapa 3)

- **Framework: Flutter.** Um código para Android, Windows, macOS e Linux (e iOS, se você aceitar o custo da conta de desenvolvedor da Apple); drag-and-drop nativo; renderização idêntica em todas as plataformas, o que garante a paleta. Alternativa se preferir stack web: Tauri 2 + React.
- **Dependências**: `supabase_flutter`, `flutter_riverpod`, `file_picker`, `flutter_svg`. Flutter ≥ 3.22. Declare a fonte *Archivo* e `assets/lince_logo.svg` no `pubspec.yaml`.
- **Casca adaptativa**: `NavigationRail` a partir de ~840 px, `NavigationBar` abaixo; ambos em azul escuro. Destinos: Quadro, Tarefas, Perfil, Ajustes.

| Tela | Dados | Pontos-chave |
|---|---|---|
| **Quadro (Kanban)** | consulta em `vagas` (`status <> 'descartada'`) + Realtime | Caixa de entrada + 5 colunas. Desktop: colunas lado a lado com arrastar-e-soltar. Celular: uma coluna por página; mover por toque longo (arrastar) ou menu "Mover para…". Soltar = `UPDATE vagas SET status`. Filtros por tarefa, match e modalidade. |
| **Tarefas** | `tarefas_de_busca` | Lista com chip de frequência, chave ativa, `ultimo_status` e **Executar agora** (`executar_agora = true`). Formulário: palavras-chave/excluir (chips), fontes, filtros, match mínimo, frequência (diária, semanal, horas). |
| **Detalhes da vaga** | linha de `vagas` + Realtime | Selo de match, habilidades em comum (azul claro) e faltantes (contorno azul escuro), resumo, requisitos, notas, status. Botão vermelho **Gerar cover letter**: grava `cover_letter_status = 'pendente'`, mostra "gerando…" e exibe o texto editável com Copiar e Gerar de novo. "Abrir vaga original" sempre visível. |
| **Perfil** | `usuarios` + Storage + `skill_gap_mercado` | Upload do PDF em `curriculos/<uid>/curriculo.pdf` e `curriculo_status = 'pendente'`; habilidades extraídas (removíveis); relatório de skill gap em barras. |
| **Ajustes** | `filtros_blacklist`, `usuarios` | Blacklist (empresa, domínio, link, palavra), Telegram, sair. |

Cores: use só `LinceCores` (`lince_tema.dart`). Vermelho = CTA, alerta de match alto e logo. Azul claro nunca como cor de texto (contraste 2,7:1 sobre creme); em campos de formulário use contorno azul escuro.
