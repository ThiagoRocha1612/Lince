-- =====================================================================================
-- LINCE · ETAPA 1 · Banco de dados (Supabase / PostgreSQL)
--
-- Como rodar: Supabase → SQL Editor → cole o arquivo inteiro → Run.
-- Pensado para um projeto novo (não é idempotente). Depois, siga os passos do fim do arquivo.
-- =====================================================================================

-- ------------------------------------------------------------------------------ tipos
-- Kanban do app: salva → enviada ("Currículo Enviado") → entrevista → rejeitada | oferta.
-- 'nova' é a caixa de entrada do robô e 'descartada' esconde a vaga. Sem elas, tudo o que
-- o motor encontrasse cairia direto na coluna "Salva" e o quadro viraria lixeira.
create type public.status_candidatura as enum
  ('nova', 'salva', 'enviada', 'entrevista', 'rejeitada', 'oferta', 'descartada');

create type public.modalidade_vaga      as enum ('remoto', 'hibrido', 'presencial', 'indefinida');
create type public.status_processamento as enum ('nenhum', 'pendente', 'pronto', 'erro');
create type public.tipo_blacklist       as enum ('empresa', 'dominio', 'link', 'palavra');

-- ------------------------------------------------------------------------------ usuarios
-- Um registro por pessoa autenticada (Supabase Auth). O currículo (PDF) fica no Storage;
-- o motor extrai o perfil e grava aqui.
create table public.usuarios (
  id                   uuid primary key references auth.users (id) on delete cascade,
  nome                 text not null default '',
  telegram_chat_id     text,                                     -- notificações (opcional)
  curriculo_path       text,                                     -- storage: curriculos/<uid>/curriculo.pdf
  curriculo_status     public.status_processamento not null default 'nenhum',
  curriculo_erro       text,
  curriculo_texto      text,                                     -- texto extraído, SEM e-mail/telefone/CPF
  perfil               jsonb not null default '{}'::jsonb,       -- {habilidades[], anos_experiencia, senioridade, resumo}
  perfil_atualizado_em timestamptz,
  criado_em            timestamptz not null default now()
);

-- cria o registro em `usuarios` automaticamente quando alguém é convidado/cadastrado
create function public.criar_usuario_ao_cadastrar()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.usuarios (id, nome)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'nome', ''));
  return new;
end;
$$;

create trigger ao_cadastrar
  after insert on auth.users
  for each row execute function public.criar_usuario_ao_cadastrar();

-- ------------------------------------------------------------------------------ tarefas_de_busca
create table public.tarefas_de_busca (
  id                 uuid primary key default gen_random_uuid(),
  usuario_id         uuid not null references public.usuarios (id) on delete cascade,
  nome               text not null,

  -- o que procurar
  palavras_chave     text[] not null default '{}',     -- vazio = qualquer vaga das fontes
  palavras_excluir   text[] not null default '{}',     -- vale só para o TÍTULO da vaga
  fontes             text[] not null default '{}',     -- 'github:backend-br/vagas', 'remoteok'
  feeds_rss          text[] not null default '{}',     -- URLs https de feeds RSS/Atom

  -- multi-filtro (vazio = não filtra)
  modalidades        public.modalidade_vaga[] not null default '{}',
  senioridades       text[] not null default '{}',
  categorias         text[] not null default '{}',
  match_minimo       smallint not null default 0 check (match_minimo between 0 and 100),

  -- quando rodar
  intervalo_horas    integer not null default 24 check (intervalo_horas between 1 and 720),  -- 24=diário, 168=semanal
  ativa              boolean not null default true,
  executar_agora     boolean not null default false,   -- o app liga; o motor desliga ao terminar
  ultima_execucao_em timestamptz,
  ultimo_status      text,                             -- "3 novas · 42 lidas · 5 já conhecidas"
  criado_em          timestamptz not null default now(),

  constraint tarefa_tem_fonte   check (cardinality(fontes) + cardinality(feeds_rss) > 0),
  constraint tarefa_senioridade check (senioridades <@ array['estagio', 'junior', 'pleno', 'senior'])
);

-- ------------------------------------------------------------------------------ vagas
create table public.vagas (
  id         uuid primary key default gen_random_uuid(),
  usuario_id uuid not null references public.usuarios (id) on delete cascade,
  tarefa_id  uuid references public.tarefas_de_busca (id) on delete set null,

  -- identidade (anti-duplicação): três travas independentes, todas por usuário
  fonte             text not null,
  id_externo        text,
  url               text not null,
  url_canonica      text not null check (length(url_canonica) <= 1000),
  chave_dedupe      text not null,          -- 'fonte:id' (ou hash da URL quando a fonte não tem ID)
  impressao_digital text not null,          -- hash(empresa|título|local): pega a mesma vaga vinda de outra fonte

  -- conteúdo curado pelo motor
  titulo          text not null,
  empresa         text not null default '',
  localidade      text not null default '',
  modalidade      public.modalidade_vaga not null default 'indefinida',
  senioridade     text,
  categoria       text not null default 'outros',
  resumo          text not null default '',           -- "anti-enrolação": o que faz, o que pede, quanto paga
  requisitos      text[] not null default '{}',
  descricao_limpa text not null default '',           -- truncada pelo motor; alimenta a cover letter
  publicada_em    timestamptz,
  capturada_em    timestamptz not null default now(),

  -- match e skill gap
  habilidades_vaga      jsonb not null default '{}'::jsonb,   -- {"python": 3, "sql": 2}: peso por habilidade
  habilidades_em_comum  text[] not null default '{}',
  habilidades_faltantes text[] not null default '{}',
  match_percent         smallint check (match_percent between 0 and 100),   -- null = não deu para medir

  -- kanban
  status               public.status_candidatura not null default 'nova',
  status_atualizado_em timestamptz not null default now(),
  notas                text not null default '',

  -- notificação e cover letter
  notificada_em       timestamptz,
  cover_letter        text,
  cover_letter_status public.status_processamento not null default 'nenhum',
  cover_letter_modelo text,
  cover_letter_erro   text,

  constraint vagas_chave_unica  unique (usuario_id, chave_dedupe),
  constraint vagas_url_unica    unique (usuario_id, url_canonica),
  constraint vagas_digital_unica unique (usuario_id, impressao_digital)
);

create index vagas_kanban_idx    on public.vagas (usuario_id, status, status_atualizado_em desc);
create index vagas_match_idx     on public.vagas (usuario_id, match_percent desc nulls last);
create index vagas_pendentes_idx on public.vagas (cover_letter_status) where cover_letter_status = 'pendente';
create index tarefas_ativas_idx  on public.tarefas_de_busca (ativa) where ativa;

-- carimba a data quando a vaga muda de coluna no Kanban
create function public.vagas_carimbar_status()
returns trigger
language plpgsql
as $$
begin
  if new.status is distinct from old.status then
    new.status_atualizado_em := now();
  end if;
  return new;
end;
$$;

create trigger vagas_carimbar_status
  before update on public.vagas
  for each row execute function public.vagas_carimbar_status();

-- ------------------------------------------------------------------------------ filtros_blacklist
create table public.filtros_blacklist (
  id         uuid primary key default gen_random_uuid(),
  usuario_id uuid not null references public.usuarios (id) on delete cascade,
  tipo       public.tipo_blacklist not null,     -- empresa | dominio | link | palavra
  valor      text not null check (length(trim(valor)) > 0),
  motivo     text,
  criado_em  timestamptz not null default now()
);

create unique index filtros_blacklist_unico
  on public.filtros_blacklist (usuario_id, tipo, lower(trim(valor)));

-- ------------------------------------------------------------------------------ segurança (RLS)
-- O app usa a chave pública + login: cada pessoa enxerga SÓ as próprias linhas.
-- O motor usa a chave de serviço (ignora RLS) e vive nos Secrets do GitHub, nunca no app.
alter table public.usuarios          enable row level security;
alter table public.tarefas_de_busca  enable row level security;
alter table public.vagas             enable row level security;
alter table public.filtros_blacklist enable row level security;

create policy usuarios_dono on public.usuarios
  for all to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

create policy tarefas_dono on public.tarefas_de_busca
  for all to authenticated
  using (usuario_id = (select auth.uid())) with check (usuario_id = (select auth.uid()));

create policy vagas_dono on public.vagas
  for all to authenticated
  using (usuario_id = (select auth.uid())) with check (usuario_id = (select auth.uid()));

create policy blacklist_dono on public.filtros_blacklist
  for all to authenticated
  using (usuario_id = (select auth.uid())) with check (usuario_id = (select auth.uid()));

revoke all on all tables in schema public from anon;      -- sem login, nada

-- Storage: bucket privado; cada pessoa só mexe na própria pasta (<uid>/curriculo.pdf)
insert into storage.buckets (id, name, public) values ('curriculos', 'curriculos', false)
on conflict (id) do nothing;

create policy curriculos_dono on storage.objects
  for all to authenticated
  using      (bucket_id = 'curriculos' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'curriculos' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- Realtime: o app recebe as mudanças (vaga nova, cover letter pronta, currículo processado)
alter publication supabase_realtime add table public.vagas, public.tarefas_de_busca, public.usuarios;

-- ------------------------------------------------------------------------------ ANTI-DUPLICAÇÃO
-- Três UNIQUE por usuário na tabela `vagas` (ID da fonte, URL canônica e impressão digital).
-- O motor grava SEMPRE por esta função: `on conflict do nothing` (sem alvo) ignora violação de
-- qualquer uma das três travas, inclusive duplicata dentro do mesmo lote, e `returning` devolve
-- só as linhas realmente inseridas. Resultado: uma vaga nunca é salva, e portanto nunca é
-- notificada, duas vezes, mesmo com duas execuções simultâneas.
create function public.inserir_vagas_novas(p_usuario_id uuid, p_tarefa_id uuid, p_vagas jsonb)
returns setof public.vagas
language sql
as $$
  insert into public.vagas (
    usuario_id, tarefa_id, fonte, id_externo, url, url_canonica, chave_dedupe, impressao_digital,
    titulo, empresa, localidade, modalidade, senioridade, categoria,
    resumo, requisitos, descricao_limpa, publicada_em,
    habilidades_vaga, habilidades_em_comum, habilidades_faltantes, match_percent
  )
  select
    p_usuario_id, p_tarefa_id, x.fonte, x.id_externo, x.url, x.url_canonica, x.chave_dedupe, x.impressao_digital,
    x.titulo, x.empresa, x.localidade, x.modalidade, x.senioridade, x.categoria,
    x.resumo, x.requisitos, x.descricao_limpa, x.publicada_em,
    x.habilidades_vaga, x.habilidades_em_comum, x.habilidades_faltantes, x.match_percent
  from jsonb_populate_recordset(null::public.vagas, p_vagas) as x
  on conflict do nothing
  returning *;
$$;

-- Notificação no máximo uma vez: marca e devolve na MESMA instrução (skip locked evita corrida)
create function public.reivindicar_notificacoes(p_usuario_id uuid, p_limite int default 15)
returns setof public.vagas
language sql
as $$
  update public.vagas v
     set notificada_em = now()
   where v.id in (
     select id from public.vagas
      where usuario_id = p_usuario_id
        and notificada_em is null
        and status = 'nova'
        and capturada_em > now() - interval '2 days'   -- ligar o Telegram depois não gera enxurrada
      order by match_percent desc nulls last, capturada_em desc
      limit p_limite
      for update skip locked
   )
  returning v.*;
$$;

-- Recalcula matches em lote (usada quando o currículo muda)
create function public.atualizar_matches(p_dados jsonb)
returns void
language sql
as $$
  update public.vagas v
     set match_percent         = x.match_percent,
         habilidades_em_comum  = x.em_comum,
         habilidades_faltantes = x.faltantes
    from jsonb_to_recordset(p_dados)
           as x(id uuid, match_percent smallint, em_comum text[], faltantes text[])
   where v.id = x.id;
$$;

-- só o motor (chave de serviço) executa estas três
revoke execute on function public.inserir_vagas_novas(uuid, uuid, jsonb)  from public, anon, authenticated;
revoke execute on function public.reivindicar_notificacoes(uuid, int)     from public, anon, authenticated;
revoke execute on function public.atualizar_matches(jsonb)                from public, anon, authenticated;
grant  execute on function public.inserir_vagas_novas(uuid, uuid, jsonb)  to service_role;
grant  execute on function public.reivindicar_notificacoes(uuid, int)     to service_role;
grant  execute on function public.atualizar_matches(jsonb)                to service_role;

-- ------------------------------------------------------------------------------ SKILL GAP
-- Relatório do app: das vagas com match "mediano" (padrão 50–70%), quais habilidades o mercado
-- pede e o seu perfil não tem. Roda como o usuário logado (RLS aplicada via auth.uid()).
create function public.skill_gap_mercado(p_min int default 50, p_max int default 70)
returns table (habilidade text, vagas_que_pedem bigint, percentual numeric, total_vagas bigint)
language sql
stable
as $$
  with faixa as (
    select v.habilidades_faltantes
      from public.vagas v
     where v.usuario_id = (select auth.uid())
       and v.status <> 'descartada'
       and v.match_percent between p_min and p_max
  ),
  total as (select count(*) as n from faixa)
  select f.h,
         count(*),
         round(100.0 * count(*) / nullif(t.n, 0), 1),
         t.n
    from faixa
   cross join total t
   cross join lateral unnest(faixa.habilidades_faltantes) as f(h)
   group by f.h, t.n
   order by count(*) desc, f.h;
$$;

revoke execute on function public.skill_gap_mercado(int, int) from public, anon;
grant  execute on function public.skill_gap_mercado(int, int) to authenticated;

-- ------------------------------------------------------------------------------ FILA ASSÍNCRONA
-- O app nunca chama o Python direto. Ele só marca uma linha como 'pendente' (currículo enviado,
-- cover letter pedida, "executar agora") e o banco acorda o motor no GitHub Actions via
-- repository_dispatch. Os segredos ficam no Vault, fora do app.
-- Se o token não estiver configurado, nada quebra: o cron do workflow processa a fila na rodada seguinte.
create extension if not exists pg_net;

create function public.disparar_motor()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_token text;
  v_repo  text;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'github_dispatch_token';
  select decrypted_secret into v_repo  from vault.decrypted_secrets where name = 'github_repo';

  if v_token is not null and v_repo is not null then
    perform net.http_post(
      url     := 'https://api.github.com/repos/' || v_repo || '/dispatches',
      headers := jsonb_build_object(
        'Authorization',        'Bearer ' || v_token,
        'Accept',               'application/vnd.github+json',
        'X-GitHub-Api-Version', '2022-11-28',
        'Content-Type',         'application/json',
        'User-Agent',           'lince-supabase'
      ),
      body    := jsonb_build_object('event_type', 'lince-fila'),
      timeout_milliseconds := 5000          -- o padrão do pg_net é 1 s
    );
  end if;
  return new;
end;
$$;

revoke execute on function public.disparar_motor() from public, anon, authenticated;

create trigger fila_curriculo
  after update of curriculo_status on public.usuarios
  for each row
  when (new.curriculo_status = 'pendente' and old.curriculo_status is distinct from 'pendente')
  execute function public.disparar_motor();

create trigger fila_cover_letter
  after update of cover_letter_status on public.vagas
  for each row
  when (new.cover_letter_status = 'pendente' and old.cover_letter_status is distinct from 'pendente')
  execute function public.disparar_motor();

create trigger fila_tarefa_agora
  after update of executar_agora on public.tarefas_de_busca
  for each row
  when (new.executar_agora and not old.executar_agora)
  execute function public.disparar_motor();

create trigger fila_tarefa_nova
  after insert on public.tarefas_de_busca
  for each row
  when (new.executar_agora)
  execute function public.disparar_motor();

-- ------------------------------------------------------------------------------ PASSOS MANUAIS
-- 1) Authentication → desative o cadastro aberto de novos usuários e convide as 3–5 pessoas
--    (a chave pública do app é pública: sem isso, qualquer um poderia criar conta).
-- 2) Crie um token do GitHub restrito a ESTE repositório (fine-grained, permissão "Contents: write",
--    que é a exigida pelo repository_dispatch) e guarde no Vault:
--      select vault.create_secret('github_pat_XXXX',       'github_dispatch_token');
--      select vault.create_secret('SEU_USUARIO/lince',     'github_repo');
-- 3) O Supabase gratuito pausa projetos com pouca atividade; o próprio cron do motor lê o banco
--    várias vezes por dia, o que mantém o projeto ativo (veja o README).
