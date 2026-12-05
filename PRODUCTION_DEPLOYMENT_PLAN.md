# Plano de Implantação em Produção e Desacoplamento de Provedores de IA

**Projeto:** Sistema de Bazar — Luz da Esperança (Parnaíba/PI)
**Documento:** planejamento técnico — **nenhuma alteração foi implementada** (somente auditoria e leitura).
**Base da auditoria:** branch `develop`, commit `74d3edd` (igual a `main` e à tag `1.0`, árvore limpa, 221 arquivos versionados), auditado em 04/12/2026.
**Uso:** este plano é o roteiro de implementação. Pela regra do humano (`CLAUDE.md`, regra 1), **nada abaixo deve ser executado sem ordem explícita** para cada tarefa.
**Decisão confirmada pelo humano (04/12/2026):** a exposição do projeto em produção será via **Cloudflare Tunnel (`cloudflared`)** — sem portas de entrada na VM, sem A record público e sem certbot; TLS na borda do Cloudflare. As seções 2, 3, 5, 7 e 8 deste plano já refletem essa decisão.

---

## 1. Diagnóstico atual

### 1.1 O que é o sistema

Monolito web de gestão de bazar beneficente: PDV, entrada/doações com aprovação, estoque duplo (Bazar ⇄ Doações), caixa por terminal, financeiro (contas a pagar/receber, fiado), relatórios/prestação de contas, auditoria e LGPD. Fase: protótipo validado (Sprints 0–6 concluídas; Sprint 7 = documentação oficial, pendente em `docs/PLANO-DE-SPRINTS.md:298`).

### 1.2 Arquitetura e tecnologias (comprovadas no código)

| Camada | Tecnologia | Evidência |
|---|---|---|
| Front | React 19 + TypeScript + Vite 7, React Router 7 (`BrowserRouter`) | `apps/web/package.json:12-19`, `apps/web/src/app/App.tsx:2` |
| API | Fastify 5 + TypeScript (ESM, `NodeNext`), Node ≥ 20.19 | `apps/api/package.json:30-47`, `apps/api/tsconfig.json:3-7` |
| ORM | Prisma 7.10 com adapter `pg` (`PrismaPg`) | `apps/api/src/shared/prisma.ts:5-7` |
| Banco | PostgreSQL (docs divergem: 16 recomendado; testado em 16 e 18.6) | `README.md:62`, `memoria.md:65` |
| Auth | JWT HS256 (15 min) + refresh opaco em cookie `HttpOnly; Secure; SameSite=Strict; Path=/api/v1/auth`; argon2id | `apps/api/src/shared/tokens.ts:14-47`, `apps/api/src/modules/acesso/auth.routes.ts:46-50` |
| Segurança | helmet, CORS por lista, rate limit, Zod (lista branca), erros RFC 9457 | `apps/api/src/app.ts:68-126` |
| Relatórios | pdfkit, exceljs, CSV próprio | `apps/api/package.json:39-47` |
| Upload | `@fastify/multipart` + `file-type` (magic bytes), 10 MB teto | `apps/api/src/app.ts:32,92`, `apps/api/src/modules/entradas/lotes.routes.ts:406-446` |
| Monorepo | npm workspaces (`apps/web`, `apps/api`) | `package.json:9-12` |

**Não existe:** WebSocket/SSE (busca em `apps/` = 0), Docker/CI (`.github/`, `Dockerfile*` = 0), chamadas de rede externa na API (só fala com PostgreSQL e disco), servidor estático na API (o front não é servido pela API).

### 1.3 Como funciona hoje (somente desenvolvimento)

- Front em dev: Vite na 5173 com proxy `/api` → `127.0.0.1:3000` (`apps/web/vite.config.ts:21`).
- API em dev: `tsx watch src/server.ts` na porta 3000 (`apps/api/package.json:10`).
- Produção: `npm run build` gera `apps/api/dist` (`node dist/server.js`, `apps/api/package.json:12`) e `apps/web/dist` (estáticos). **A API não serve o front** — quem hospedar precisa de um servidor estático com fallback SPA (deep links como `/estoque/itens/:id`; hoje a API devolve 404 JSON em `apps/api/src/app.ts:100-104`).
- Em produção o front usa caminho relativo `VITE_API_BASE=/api/v1` (`apps/web/src/shared/api/http.ts:15`) — portanto **API e front precisam estar na mesma origem** (proxy reverso), o que também faz o cookie `SameSite=Strict` funcionar.
- Deploy documentado hoje: manual (`README.md:236-247`): `npm install`, `npm run db:deploy`, `psql database/03_seguranca_papeis.sql`, reinício. Sem automação.

### 1.4 Banco de dados e persistência

- **35 tabelas / 18 enums**, 17 migrações (`0001_inicial` … `0017_troco_no_fiado`) em `apps/api/prisma/migrations/`.
- Regras crítivas no **banco**: gatilhos de saldo (`fn_valida_movimentacao`), imutabilidade contábil (`fn_bloqueia_alteracao/exclusao` em ~20 tabelas), preço efetivo (`fn_preco_efetivo`), fechamento de caixa (0016). Papel `bazar_api` **sem DELETE** e sem escrita em `saldo_estoque` (`database/03_seguranca_papeis.sql:40-49`).
- Migrações 0001–0003 **não podem ser editadas** (checksum). Produção usa `prisma migrate deploy` (`apps/api/package.json:16`) e depois **reaplica** `03_seguranca_papeis.sql` (idempotente; `apps/api/README.md:159`).
- Manutenção: `database/07_manutencao_rotina.sql` (limpeza de sessões/idempotência/CPF do mês anterior, conferência de saldo, `ANALYZE`) — o próprio script manda rodar **diariamente, fora do horário do bazar, por agendador do servidor** (`database/07_manutencao_rotina.sql:2`). Não há `pg_cron`.
- **Backup/restauração: NÃO EXISTE no repositório** (única menção é "uploads em volume com backup", `docs/README_MVP.md:363`). Lacuna crítica.
- Seed é idempotente (só cria admin se não existir; `apps/api/prisma/seed.ts:21-34`); roda só na primeira instalação.

### 1.5 Segurança existente (resumo — detalhe na seção 5)

Controles maduros: toda rota declara `config.acesso` e sem isso a API não sobe (`apps/api/src/plugins/auth.ts:78-87`); sessão conferida a cada request; rate limit global 300/min + 10/min em `/auth/*` (`apps/api/src/app.ts:91`, `auth.routes.ts:75`); bloqueio de login 5 erros/10 min **em memória** (`apps/api/src/modules/acesso/tentativas.service.ts:7-9`); logs com `redact` LGPD; uploads com nome aleatório e `0600`.

### 1.6 Estado do repositório

- Remoto: `git@github.com:Zidan-09/bazar.git`; branches `main` = `develop` = tag `1.0` (último commit `74d3edd`, 17/11/2026 "release(1.0): preparing app to production").
- O commit `ab6dc3b` **removeu** a API simulada (`src/mocks/`) e todos os testes de tela (`tests-ui/`, 10 arquivos) — hoje o front só consome a API real e não há testes de UI (`CLAUDE.md:42`).
- Testes da API: smoke, concorrência, reteste, perfis, cpf, produto, sprint3–6 + baterias SQL (`04`…`16`). Exigem banco de **teste** e ~65 s entre baterias (limite de login de 10/min).
- `npm audit` em 04/12/2026: **17 vulnerabilidades (1 crítica, 6 altas)** — ver seção 5.

### 1.7 Achado central: onde está a dependência de "Claude"/IA

- **Na aplicação: nenhuma.** Buscas literais por `anthropic|openai|gemini|claude|ollama|llm|gpt` em `apps/api/src` e `apps/web/src` = **0 ocorrências**. Nenhum SDK de IA nos `package.json`. A API não faz nenhuma chamada de rede externa. **Não existe camada de IA a desacoplar dentro do código.**
- **No fluxo de trabalho: forte.** As instruções dos agentes estão em `CLAUDE.md` (nomeadas para Claude), `AGENTS.md` (aponta para o `CLAUDE.md`), `docs/equipe/` (QA, revisão, lições) e `memoria.md` — todos citam Claude/agy/Sonnet como ferramentas. É daí que vem a pergunta "qual modelo do Claude usar": é o **agente de desenvolvimento** (Claude Code/OpenCode) pedindo escolha de modelo, não a aplicação.
- **Conclusão:** o "desacoplamento" pedido tem duas partes distintas, tratadas na seção 4: (A) neutralizar o processo/documentação de trabalho para que qualquer agente (e qualquer modelo) opere sem depender de nomes da Anthropic; (B) se o produto quiser recursos de IA no futuro, criar agora a camada de abstração de provedores antes de qualquer integração — hoje ela não tem onde ser plugada, porque não existe integração nenhuma.

---

## 2. Arquitetura de produção proposta

### 2.1 Diagrama — arquitetura atual

```mermaid
flowchart TB
    subgraph DEV["Ambiente de desenvolvimento (máquina local)"]
        N["Navegador<br/>localhost:5173"]
        V["Vite dev server<br/>(proxy /api)"]
        A["Fastify API<br/>:3000"]
        P[("PostgreSQL<br/>:5432")]
        N --> V --> A --> P
    end
    subgraph WORK["Fluxo de trabalho com IA (fora do código)"]
        AG["Agente de código<br/>(Claude Code / OpenCode)"]
        DOC["CLAUDE.md · AGENTS.md<br/>docs/equipe · memoria.md"]
        AG --> DOC
    end
    AG -.->|"edita"| DEV
    PROD["Produção: <b>não existe</b><br/>(P-03 aberta, sem CI, sem backup)"]
```

### 2.2 Diagrama — arquitetura de produção proposta

```mermaid
flowchart TB
    subgraph INT["Internet"]
        U["Usuário (PDV / backoffice)<br/>navegador em https://"]
        CF["Cloudflare (borda)<br/>DNS CNAME → túnel, TLS, WAF, cache"]
    end
    subgraph VM["VM — nenhum porto de entrada aberto"]
        TUN["cloudflared (systemd)<br/>conexão de SAÍDA ao Cloudflare<br/>túnel nomeado"]
        NG["Nginx 127.0.0.1:8080 (só local)<br/>- serve apps/web/dist (SPA)<br/>- proxy /api e /health → API<br/>- headers de segurança, HSTS"]
        API["systemd: bazar-api.service<br/>node apps/api/dist/server.js<br/>(somente 127.0.0.1:3000)"]
        UP[("UPLOAD_DIR<br/>/opt/bazar/uploads")]
        subgraph PGW["PostgreSQL (127.0.0.1:5432)"]
            DB[("banco bazar<br/>migrações 0001–0017<br/>papéis bazar_owner / bazar_api")]
        end
        BK["cron: pg_dump + tar uploads<br/>+ 07_manutencao_rotina.sql"]
    end
    U --> CF
    CF -- "túnel de saída (7844/udp ou 443/tcp)" --> TUN --> NG
    NG -->|"/api/v1"| API
    NG -->|"GET / (estáticos)"| API
    API --> DB
    API --> UP
    BK --> DB
    BK --> UP
```

### 2.3 Fluxo de comunicação (usuário → aplicação → banco; IA opcional)

```mermaid
sequenceDiagram
    participant U as Usuário
    participant CF as Cloudflare (borda TLS)
    participant T as cloudflared (túnel)
    participant NG as Nginx (127.0.0.1:8080)
    participant API as API Fastify
    participant DB as PostgreSQL
    participant IA as Provedor de IA (opcional, futuro)

    U->>CF: GET / (HTTPS na borda)
    CF->>T: pelo túnel de saída (nenhum porto aberto na VM)
    T->>NG: http://127.0.0.1:8080
    NG-->>T: index.html + assets (CSP 'self')
    T-->>CF: resposta
    CF-->>U: resposta HTTPS
    U->>CF: POST /api/v1/auth/login
    CF->>T: túnel
    T->>NG: proxy local
    NG->>API: X-Forwarded-For = CF-Connecting-IP
    API->>DB: valida senha (argon2id), cria sessão
    API-->>U: accessToken (memória) + cookie bz_rt (HttpOnly) [via CF/túnel]
    loop Operações (venda, caixa, relatórios)
        U->>CF: /api/v1/... com Bearer
        CF->>T: túnel
        T->>NG: proxy local
        NG->>API: proxy
        API->>DB: regra de negócio + gatilhos
        DB-->>API: resultado
        API-->>U: RFC 9457 / JSON [via CF/túnel]
    end
    Note over API,IA: Só se houver feature de IA no futuro:<br/>chamada pela camada de provedores (seção 4.4),<br/>nunca direto dos módulos de negócio
```

### 2.4 Componentes e responsabilidades

| Componente | Responsabilidade | Justificativa (com base no código) |
|---|---|---|
| **cloudflared (túnel)** | Único ponto de entrada do site: conexão de **saída** do Cloudflare até a VM; entrega as requisições ao Nginx local | **Decisão do humano confirmada neste plano:** expor o projeto via Cloudflare Tunnel — a VM não abre nenhum porto para a internet |
| **Nginx (somente local)** | Escuta em `127.0.0.1:8080` (atrás do cloudflared): serve `apps/web/dist` com fallback SPA; proxy de `/api/*` e `/health` para `127.0.0.1:3000`; headers (CSP, HSTS) | A API não serve estáticos (`app.ts:100-104`); o front usa caminho relativo `/api/v1` (`http.ts:15`) e o cookie exige mesma origem |
| **API (systemd)** | Fastify em `127.0.0.1:3000` (não exposta), graceful shutdown já implementado (`server.ts:7-14`) | `HOST=0.0.0.0` é o default (`env.ts:16`) — em produção **tem de ser `127.0.0.1`** para não fugir do proxy |
| **PostgreSQL local** | Banco na própria VM, `listen_addresses='127.0.0.1'` | Sem dependência externa; regras críticas vivem no banco (gatilhos) |
| **Cloudflare** | DNS (CNAME do túnel), TLS na borda, WAF/bot, cache de estáticos, esconder o IP da VM | Recursos já disponíveis (domínio + DNS na Cloudflare); o túnel dispensa A record público |
| **cron/systemd timers** | Backup diário, `07_manutencao_rotina.sql` diário | O próprio script prevê agendador externo (`07:2`) |
| **GitHub Actions** | Build + testes + deploy por SSH (seção 6) | Hoje não há CI; o repo já está no GitHub |

### 2.5 Decisões técnicas principais

1. **Sem Docker (por ora).** O projeto já tem caminho de produção documentado com npm + systemd (`README.md`, `apps/api/README.md:132-133`), é um monolito single-instance e a VM é única. Docker adicionaria uma camada de manutenção sem benefício claro. Se no futuro houver staging/produção paralelos, reconsiderar com `docker-compose`.
2. **Um único host, tudo na VM.** Banco, API e estáticos na mesma máquina; **nenhum porto de entrada aberto para a internet** — a única entrada de tráfego web é o túnel de saída do cloudflared (decisão do humano confirmada nesta seção); SSH exclusivamente via WireGuard (3.4).
3. **Exposição via Cloudflare Tunnel (cloudflared).** Em vez de Nginx público + A record + certbot, um túnel nomeado conecta a VM ao Cloudflare por conexão de saída. Ganha: sem portos 80/443 abertos, sem certificado de origem para manter, IP da VM não é alvo de scan direto. Custo: o site depende do Cloudflare para responder (queda da borda = site fora do ar, API continua acessível internamente) — aceitável para este projeto.
4. **Mesma origem (não dois domínios).** Evita problemas de cookie cross-origin com `SameSite=Strict` (`auth.routes.ts:46-50`) e simplifica CORS (`CORS_ORIGINS` = só o próprio domínio).
5. **Node 22 LTS na VM** (`.nvmrc` = 22; `engines` ≥ 20.19). Não usar 24/26 (o `memoria.md:65` avisa de atritos com Prisma em versões novas).
6. **PostgreSQL 16** (recomendado por `README.md:62`); os docs divergem quanto ao mínimo (11+/14+) — usar 16, que é o testado.

---

## 3. Infraestrutura

### 3.1 Requisitos da VM

| Item | Mínimo | Recomendado | Por quê |
|---|---|---|---|
| SO | Ubuntu 22.04/24.04 LTS ou Debian 12 | Ubuntu 24.04 LTS | pacotes de Node/PostgreSQL atualizados, suporte longo |
| CPU | 1 vCPU | 2 vCPU | testes de volume: 13 consultas < 150 ms em escala 1 (`docs/README_MVP.md:334`); carga real de bazar é pequena |
| RAM | 2 GB | 4 GB | PostgreSQL + API Node + Nginx |
| Disco | 20 GB | 40 GB SSD | banco + uploads + backups locais |
| Runtime | Node 22 (`.nvmrc`), npm ≥ 10 | via nvm ou NodeSource | `package.json:6-8` exige ≥ 20.19; Prisma 7 recusa Node antigo |
| Banco | PostgreSQL 16 | 16 | `README.md:62` |
| Servidor web | Nginx | Nginx | proxy reverso local (127.0.0.1:8080) + estáticos — TLS fica na borda do Cloudflare |

**Usuário e permissões:**
- Usuário de sistema `bazar` (sem sudo) roda a API; dono dos arquivos em `/opt/bazar`.
- `nginx` (www-data) só lê `apps/web/dist`.
- Dono do banco `bazar_owner` (migrações) e papel `bazar_api` (runtime, sem DELETE) — criados por `database/03_seguranca_papeis.sql:10-12`.
- Estrutura de diretórios proposta:

```
/opt/bazar/
├── app/                  clone do repositório (branch main, dono bazar)
│   ├── apps/web/dist/    build do front (gerado no deploy)
│   └── apps/api/dist/    build da API (gerado no deploy)
├── uploads/              UPLOAD_DIR (fora do app; sobrevive a deploy)
├── backups/              pg_dump + tar de uploads (retention)
└── .env                  segredos (chown bazar, chmod 600)
```

### 3.2 Variáveis de ambiente e segredos

Todas as variáveis já são validadas na subida por `apps/api/src/config/env.ts:13-28` (fail secure: mostra só os **nomes** das inválidas). Em produção:

| Variável | Valor de produção | Origem/observação |
|---|---|---|
| `NODE_ENV` | `production` | |
| `HOST` | `127.0.0.1` | **mudar do default `0.0.0.0`** (`env.ts:16`) — expõe só atrás do Nginx local, que o cloudflared alcança |
| `PORT` | `3000` | |
| `DATABASE_URL` | `postgresql://bazar_api:…@127.0.0.1:5432/bazar` | papel sem DELETE |
| `MIGRATION_DATABASE_URL` | `postgresql://bazar_owner:…@127.0.0.1:5432/bazar` | usada por `prisma migrate deploy` e seed (`prisma.config.ts:14`) |
| `JWT_SECRET` | ≥ 32 bytes aleatórios (`openssl rand -base64 48`) | geração única; trocar invalida sessões |
| `CORS_ORIGINS` | `https://<subdominio>` (exato, sem `*`) | `env.ts:41-44` recusa `*` |
| `COOKIE_SECURE` | `true` | obrigatório em produção (`env.ts:45-48`) |
| `TRUST_PROXY` | `true` | **necessário** atrás do Nginx local/cloudflared senão o rate limit vê o IP do proxy e bloqueia todo mundo junto (`app.ts:47,91`) |
| `UPLOAD_DIR` | `/opt/bazar/uploads` | caminho absoluto (o default `./uploads` depende do CWD) |
| `LOG_LEVEL` | `info` | stdout → journald |
| `ADMIN_INITIAL_PASSWORD` | só na 1ª instalação | seed idempotente; depois remover do `.env` |

**Gerenciamento de segredos:** arquivo `/opt/bazar/.env` com `chmod 600`, dono `bazar`, lido pelo `dotenv` (`env.ts:6`) — nunca no Git (`.gitignore:11-14`), nunca em logs (o `redact` já cobre, `app.ts:54-61`). O `docs/README_MVP.md:295` sugere Azure Key Vault/Google Secret Manager; numa VM única, arquivo `600` + backup do `.env` fora do servidor é o padrão aceitável (decisão a registrar). **O `.env` de produção NÃO pode ser o `.env.example` sem alterações** (`JWT_SECRET=` vazio em `.env.example:9`).

### 3.3 Firewall e portas

| Porta | Acesso | Motivo |
|---|---|---|
| 22/tcp (SSH) | **só VPN/Cloudflare Access ou IP da equipe** | hardening básico; ver WireGuard abaixo |
| 80/tcp, 443/tcp | **FECHADOS (0 entradas)** | o site entra e sai pelo túnel cloudflared — nenhuma porta de entrada na VM |
| 7844/udp (ou 443/tcp) | **saída** para os datacenters do Cloudflare | protocolo do próprio cloudflared (QUIC com fallback HTTP/2) |
| 3000/tcp | **127.0.0.1 apenas** | API atrás do Nginx local |
| 5432/tcp | **127.0.0.1 apenas** | `listen_addresses = '127.0.0.1'` no postgresql.conf |
| 8080/tcp | **127.0.0.1 apenas** | Nginx local (alvo do cloudflared) |
| WireGuard UDP | conforme config | só se o túnel for usado para administração |

Exemplo com ufw (a implementar):

```bash
ufw default deny incoming
ufw default allow outgoing          # inclui 7844/udp p/ Cloudflare, DNS, NTP, apt, GitHub
ufw allow 22/tcp                    # restringir depois para IP fixo ou túnel
# ufw allow 80/tcp  e  ufw allow 443/tcp  NÃO existem neste modelo
ufw enable
```

**Estratégia de exposição mínima:** a API, o banco e o próprio Nginx nunca escutam em interface pública; o único processo que fala com a internet é o cloudflared (conexão de saída autenticada). O IP da VM não precisa nem ser conhecido publicamente. Não há WebSocket para configurar (confirmado: 0 ocorrências) — o proxy precisa apenas de `proxy_http_version 1.1` para keep-alive.

### 3.4 O arquivo `luz-esperanca.conf`

**Fonte autoritativa (informada pelo humano em 04/12/2026):** `C:\Users\zidan\Downloads\luz-esperanca.conf.txt` (a extensão `.txt` foi adicionada pelo download/WhatsApp ao salvar — o conteúdo é WireGuard puro). Uma cópia anterior existia sincronizada em `C:\Users\zidan\CrossDevice\Galaxy A12\...\WhatsApp Documents\luz-esperanca-1.conf`; o conteúdo das duas cópias foi conferido e é **idêntico**. **Conteúdo literal inspecionado:**

```ini
[Interface]
PrivateKey = <chave privada — segredo, não transcrever>
Address = 10.254.254.3/32
MTU = 1420

[Peer]
PublicKey = XooCatXPTagWEs2nFzWEm0CkN0avVtmv8G/jW8iQUW4=
AllowedIPs = 192.168.10.16/24,10.254.254.0/24
Endpoint = tunel.amsolution.com.br:60000
PersistentKeepalive = 21
```

**Identificação:** é uma configuração de cliente **WireGuard**. Este é o `luz-esperanca.conf` que se encaixa na infraestrutura como **canal de acesso administrativo**: com ele, a máquina local passa a alcançar as redes `192.168.10.16/24` e `10.254.254.0/24` através do túnel `tunel.amsolution.com.br:60000` — é o caminho provável para chegar à VM sem expor SSH na internet (a VM deve estar numa dessas redes ou alcançável por elas). **Não invento mais nada:** confirmar com o humano (1) se a VM está em uma dessas redes, (2) se o SSH vai pelo túnel, (3) se a porta UDP 60000 precisa ficar liberada na VM ou no roteador. **Alerta de segurança:** o arquivo contém chave privada; deve ficar fora do repositório (não versionar) e ser tratado como segredo, como os `.env`.

### 3.5 Cloudflare Tunnel (cloudflared) e DNS

**Decisão confirmada pelo humano:** expor o projeto via **Cloudflare Tunnel** — a VM não abre portas de entrada; o `cloudflared` mantém uma conexão de saída autenticada com a borda do Cloudflare.

1. Criar o túnel nomeado na VM (repositório oficial da Cloudflare, pacote `.deb`):
   ```bash
   cloudflared tunnel login                # abre URL; autoriza a zona no Zero Trust
   cloudflared tunnel create bazar         # gera UUID + credentials-file (segredo!)
   cloudflared tunnel route dns bazar bazar.exemplo.com.br   # cria o CNAME na zona
   ```
2. Config `/etc/cloudflared/config.yml`:
   ```yaml
   tunnel: <UUID>
   credentials-file: /etc/cloudflared/<UUID>.json
   ingress:
     - hostname: bazar.exemplo.com.br
       service: http://127.0.0.1:8080      # Nginx local (3.6)
     - service: http_status:404            # regra obrigatória no fim
   ```
3. `cloudflared service install` → unit `cloudflared.service` (systemd, `enable --now`). O DNS fica um **CNAME** `<subdomínio> → <UUID>.cfargotunnel.com` (proxy laranja ligado) — **não há A record com IP da VM**.
4. SSL/TLS mode: **Full (strict)** — com túnel, o tráfego borda→origem já é criptografado e autenticado pelo próprio túnel; nenhum certificado de origem é necessário no Nginx (troca a antiga "Opção A/B" da seção 3.7).
5. "Always Use HTTPS": ligado (a borda redireciona 80 → 443; não há Nginx público para redirecionar).
6. HSTS: ativar na borda após confirmar HTTPS em tudo (o helmet da API já manda HSTS nas respostas da API, `app.ts:78`; o front recebe o header pelo Nginx, 3.6).
7. Cache: permitir cache dos assets com hash (`/assets/*`) e **nunca** cachear `/api/*` (a API já manda `Cache-Control: no-store`, `app.ts:96-98`; no Nginx: `proxy_cache off` em `/api/`).
8. Rate limiting/bot fight da Cloudflare é camada extra — não substitui o rate limit da API.
9. **IP real da VM:** com o túnel, o registro DNS não expõe o IP; o firewall (3.3) mantém 80/443 fechados mesmo assim. Manter o IP fora do DNS e de qualquer arquivo público.

**Custo/dependência a registrar:** o site passa a depender do Cloudflare (queda da borda ou bloqueio de conta = site fora do ar; a API no servidor continua de pé para quem estiver na rede local/WireGuard). Backup do `config.yml` + credentials do túnel junto com os demais segredos (o credentials-file permite recriar o túnel em outra VM).

### 3.6 Nginx (apenas local, atrás do cloudflared)

Nginx **não tem TLS e não escuta em público** — só `127.0.0.1:8080`, alcançável pelo cloudflared. Arquivo `/etc/nginx/sites-available/bazar` (a criar):

```nginx
server {
    listen 127.0.0.1:8080;
    server_name bazar.exemplo.com.br;   # Host original repassado pela borda

    root /opt/bazar/app/apps/web/dist;
    index index.html;

    # Segurança (front)
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy no-referrer always;
    add_header X-Frame-Options DENY always;
    add_header Permissions-Policy "camera=(self), microphone=(), geolocation=()" always;
    add_header Content-Security-Policy "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'" always;
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    # API
    location /api/ {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        # IP real do visitante vem da borda (CF-Connecting-Cloud-IP) e é
        # repassado pelo cloudflared em X-Forwarded-For — preservar, não sobrescrever
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;   # a borda encerra o TLS
        proxy_read_timeout 75s;          # relatórios/PDF podem demorar
        client_max_body_size 12m;        # acima do teto de 10 MB da API
        proxy_cache off;
    }

    location = /health {
        proxy_pass http://127.0.0.1:3000/health;
        access_log off;
    }

    # Fallback SPA (deep links como /estoque/itens/:id)
    location / {
        try_files $uri $uri/ /index.html;
    }

    # Assets com hash do Vite: cache longo
    location /assets/ {
        expires 1y;
        add_header Cache-Control "public, immutable";
    }
}
```

Notas:
- **CSP do front:** a sugestão oficial está em `apps/web/README.md:113-115`. Validar em tela antes de travar: fontes são locais (`@fontsource`, `img-src 'self' data:` cobre SVG inline). Se algum estilo inline do React quebrar, usar `style-src 'self' 'unsafe-inline'` **somente** depois de testar (o QA já recusou CSP não testada — `memoria.md:44`).
- **Câmera (PDV):** `navigator.mediaDevices` exige contexto seguro — HTTPS resolve (era a pendência P-03); a borda do Cloudflare já serve em HTTPS. O header `Permissions-Policy` acima libera `camera=(self)`; sem ele o botão pode não aparecer.
- **WebSockets:** não aplicável (não existem no projeto).
- `TRUST_PROXY=true` na API + `X-Forwarded-For` repassado faz o rate limit e os logs usarem o IP real do usuário (borda → cloudflared → Nginx → API), não o do proxy local.
- **Header `X-Forwarded-Proto https`:** fixo, porque todo acesso real passa pela borda em HTTPS; não usar `$scheme` (seria `http` na conexão local e invalidaria qualquer checagem de protocolo futuro).

### 3.7 HTTPS e certificados

- **Com o Cloudflare Tunnel (decisão confirmada), não há certificado no servidor:** o TLS termina na borda do Cloudflare (certificado universal, renovação automática deles) e o trecho borda→cloudflared já é criptografado pelo próprio túnel. **Nada de `certbot`, nem Origin Certificate, nem porta 80/443** — as seções 3.3/3.5 refletem isso.
- A borda fica em **Full (strict)** e "Always Use HTTPS" ligado (3.5).
- O front recebe HSTS pelo Nginx local (3.6) e a API mantém `COOKIE_SECURE=true` (obrigatório, `env.ts:45-48`) — o cookie só trafega em HTTPS desde a borda.
- **Guarda-chaves:** se um dia o túnel cair, o acesso de emergência é pela rede local/WireGuard (3.4), não por porta aberta — nenhum porto de entrada existe para "abrir rapidinho".

### 3.8 Banco de dados em produção

**Instalação e papéis (uma vez):**
1. Instalar PostgreSQL 16; `listen_addresses = '127.0.0.1'`; autenticação `scram-sha-256` no `pg_hba.conf` para 127.0.0.1.
2. `CREATE ROLE bazar_owner …; CREATE DATABASE bazar OWNER bazar_owner;` (README passo 4.1).
3. `npm run db:deploy` (aplica 0001–0017 com `MIGRATION_DATABASE_URL`).
4. `psql -d bazar -v senha_api="$SENHA_API" -f database/03_seguranca_papeis.sql` — **sempre conferir `[ -n "$SENHA_API" ]` antes** (armadilha registrada em `memoria.md:57`: senha vazia troca a do `bazar_api`).
5. `npm run db:seed` (só na 1ª vez; idempotente).
6. Depois de **cada** deploy: repetir passos 3 e 4 (`apps/api/README.md:159`).

**Persistência:** banco em volume do disco da VM; `UPLOAD_DIR` em `/opt/bazar/uploads` (os anexos de lote têm dados pessoais possíveis — `apps/api/README.md:133`).

**Migrações:** sempre `prisma migrate deploy` (nunca `migrate dev` em produção). Atenção conhecida: na primeira execução o binário do Prisma precisa alcançar `binaries.prisma.sh` (`apps/api/README.md:160`) — permitir acesso na instalação inicial.

**Backup automático (a criar — não existe hoje):**

```bash
#!/usr/bin/env bash
# /opt/bazar/scripts/backup.sh — diário às 02:00 (fora do horário do bazar)
set -euo pipefail
TS=$(date +%Y%m%d-%H%M)
DEST=/opt/bazar/backups
sudo -u postgres pg_dump -Fc -f "$DEST/bazar-$TS.dump" bazar
tar czf "$DEST/uploads-$TS.tar.gz" -C /opt/bazar uploads
find "$DEST" -mtime +14 -name '*.dump' -delete
find "$DEST" -mtime +14 -name '*.tar.gz' -delete
# (opcional, recomendado) enviar para fora da VM: rclone/scp para bucket ou outro host
```

- **Frequência:** diária (dados de bazar; perda máxima aceitável = 1 dia) + antes de cada deploy com migração.
- **Restauração (procedimento a documentar e testar):** `pg_restore -d bazar --clean --if-exists bazar-XXXX.dump` em banco vazio de teste primeiro; depois em produção com API parada (`systemctl stop bazar-api`), restaurar uploads do `.tar.gz`, conferir com `database/07_manutencao_rotina.sql` (tem de dar 0 divergência).
- **Teste de restauração:** agendar mensal — backup não testado não é backup.

**Manutenção diária (cron):**

```bash
0 3 * * * psql -v ON_ERROR_STOP=1 -d bazar -f /opt/bazar/app/database/07_manutencao_rotina.sql >> /var/log/bazar-manutencao.log 2>&1
```

### 3.9 Execução e manutenção

**Serviço systemd** `/etc/systemd/system/bazar-api.service` (a criar):

```ini
[Unit]
Description=Bazar Luz da Esperanca API
After=network.target postgresql.service

[Service]
Type=simple
User=bazar
WorkingDirectory=/opt/bazar/app/apps/api
EnvironmentFile=/opt/bazar/.env
ExecStart=/usr/bin/node /opt/bazar/app/apps/api/dist/server.js
Restart=always
RestartSec=5
# graceful shutdown já existe no código (server.ts:7-14, trata SIGTERM)
KillSignal=SIGTERM
TimeoutStopSec=20
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
```

- **Boot automático:** `systemctl enable bazar-api nginx postgresql cloudflared`.
- **Logs:** a API loga só pino em stdout (`app.ts:51-66`) → journald (`journalctl -u bazar-api -f`); retenção padrão do journald (limitar com `SystemMaxUse=` se o disco apertar). **Não há arquivo de log no código** — nada a configurar ali.
- **Reinício automático em falha:** `Restart=always` + health check externo (abaixo).
- **Monitoramento de disponibilidade:** cron a cada 5 min: `curl -fsS https://<sub>/health || alerta` (a rota `/health` já faz `SELECT 1`, `app.ts:128-131`). Alternativa: Uptime Kuma/Healthchecks.io (serviço externo) ou Uptime no provedor da VM. Alerta por e-mail/Telegram do provedor.
- **Atualização de versão:** ver fluxo na seção 6.
- **Rollback:** manter o deploy anterior (seção 6.4).

---

## 4. Desacoplamento de IA

### 4.1 Diagnóstico da dependência de Claude/Anthropic

Auditoria literal em todo o repositório (`anthropic|openai|gemini|claude|ollama|llm|gpt|langchain|litellm`):

| Onde | Resultado | Evidência |
|---|---|---|
| `apps/api/src` (código) | **0 ocorrências** | busca literal sem matches |
| `apps/web/src` (código) | **0 ocorrências** | idem |
| `package.json` (API e web) | **nenhum SDK de IA** | dependências listadas em `apps/api/package.json:30-47` e `apps/web/package.json:12-19` |
| Chamadas de rede da API | **nenhuma saída** (só PostgreSQL e disco) | únicos `https://` são namespace XML (`nfe.ts:152`) e URI RFC 9457 (`app.ts:110`) |
| `CLAUDE.md` | nome "Claude" no título e regras | `CLAUDE.md:1,9,63` |
| `AGENTS.md` | aponta para o `CLAUDE.md` | `AGENTS.md:3` |
| `docs/equipe/`, `memoria.md`, `docs/PLANO-DE-SPRINTS.md` | citam Claude/agy/Sonnet como ferramentas de QA | ex.: `memoria.md:7,10`, `docs/equipe/README.md:3` |
| Instruções/prompts que pressupõem Claude | **sim, nas instruções dos agentes** (não no produto) | `CLAUDE.md` inteiro; nenhuma instrução de runtime |

**Seleção de modelos hoje:** inexistente na aplicação (não há tela, parâmetro ou variável de modelo — a lista de parâmetros é `TIPOS_PARAM` em `apps/api/src/modules/admin/admin.routes.ts:16-28` e não tem nada de IA). No **fluxo de trabalho**, quem pergunta "qual modelo do Claude" é o agente de desenvolvimento — comportamento do Claude Code/OpenCode, não do sistema.

**Componentes acoplados ao provedor:** apenas documentação e processo (`CLAUDE.md`, `docs/equipe/`). **Nenhum agente, ferramenta ou workflow de produção** depende da Anthropic — porque não há IA em produção.

### 4.2 Interpretação do pedido (importante para não implementar errado)

O pedido cobre dois objetos distintos:

1. **Desacoplar o processo de trabalho** (a pergunta incômoda "qual modelo do Claude"): está no **agente de código**, fora do repositório do sistema. Resolução: configuração padrão de modelo no OpenCode/CLI + neutralizar `CLAUDE.md`/`AGENTS.md`. Não mexe na aplicação.
2. **Arquitetura independente de fornecedor de IA para o produto**: hoje **não há nada para desacoplar** dentro do código. O valor desta seção é desenhar a camada **antes** que a primeira feature de IA seja escrita, para que ela nasça desacoplada — e decidir se alguma feature de IA é desejada (o produto é um PDV/estoque; nenhuma funcionalidade atual usa IA).

As duas partes estão descritas abaixo; **nenhuma deve ser implementada sem ordem explícita** e, para a parte 2, sem antes o humano definir **quais** funcionalidades de IA o produto terá (senão é arquitetura especulativa).

### 4.3 Parte 1 — Neutralizar o processo de trabalho (baixo risco, sem tocar no produto)

| Tarefa | O que | Por quê | Arquivos prováveis | Riscos | Validação |
|---|---|---|---|---|---|
| P1.1 | Configurar **modelo padrão** no OpenCode (arquivo de config do projeto/usuário, ex. `opencode.json` na raiz ou config global) para que o agente **não pergunte** modelo a cada tarefa | Elimina a pergunta "qual modelo do Claude usar" no dia a dia | `opencode.json` (novo, se o humano autorizar versionar) | Config versionada pode conflitar com preferência individual de cada membro | Abrir sessão e pedir uma tarefa simples: não pode haver pergunta de modelo |
| P1.2 | Renomear/titular `CLAUDE.md` como instruções **agnósticas de agente** (título "Instruções do projeto", manter regras intactas) e fazer `AGENTS.md` ser o arquivo canônico apontado por todos | Qualquer agente (Codex, Gemini CLI, Qwen, Copilot) segue as mesmas regras sem "ler como se fosse o Claude" | `CLAUDE.md`, `AGENTS.md` | Quebrar referências (o `AGENTS.md:3` já aponta para o `CLAUDE.md`; ajustar apontamento) | `AGENTS.md` lido por outro agente entende as regras; links internos funcionam |
| P1.3 | Substituir menções "Claude/QA do agente X" por **papéis** ("agente de QA", "revisor") em `docs/equipe/` e no texto normativo, preservando o histórico factual da `memoria.md` | Documentação de processo não deve presumir provedor | `docs/equipe/README.md`, `checklist-revisao.md`, `testar-e-corrigir.md`, `licoes.md` | Perda de contexto histórico se reescrever demais — **não alterar anotações de memória** | Revisão humana do diff; regras de negócio intactas |
| P1.4 | Registrar em `memoria.md`/plano que a escolha de provedor do **agente** é configuração do ambiente, não do repositório | Evita que o próximo agente repita a confusão | `memoria.md`, `docs/PLANO-DE-SPRINTS.md` | — | Texto presente |

**Fora do escopo do repositório (informar ao humano):** no próprio OpenCode, definir `model` padrão na config para parar as perguntas — é configuração local (`C:\Users\zidan\.config\opencode\opencode.json`), não do projeto. **Alerta:** esse arquivo contém uma API key em texto plano; não copiar valores para o repositório (regra `.env*` do `CLAUDE.md:33`).

### 4.4 Parte 2 — Camada de abstração de provedores de IA (para o produto, quando houver decisão de produto)

**Pré-condição (bloqueia tudo):** o humano define quais funcionalidades de IA o sistema terá (ex.: resumo de vendas em linguagem natural, busca semântica, sugestão de descrição de produto). Sem isso, não escrever código.

**Arquitetura proposta** — módulo `apps/api/src/modules/ia/` com três peças, espelhando o padrão existente (`<recurso>.routes.ts` / `<recurso>.service.ts`):

```
apps/api/src/modules/ia/
├── provedores.ts      # registro/fábrica: mapeia "openai" | "anthropic" | "google" | "ollama" | "compat" → adapter
├── modelos.ts         # mapa funcionalidade → modelo padrão (ex.: resumo → "openai/gpt-5-mini")
├── erros.ts           # erros padronizados no padrão RFC 9457 do projeto (AppError com code de negócio)
└── <feature>.service.ts  # regra de negócio; fala SÓ com a interface interna
```

**Interface interna (a contratar):**

```ts
// Contrato interno — única forma dos módulos de negócio falarem com IA
export interface MotorIA {
  gerar(req: {
    funcionalidade: string;        // chave do mapa de modelos
    mensagens: Msg[];
    schema?: ZodType;              // saída estruturada (o projeto já usa Zod)
    sinal?: AbortSignal;           // timeout (o front já usa 15 s; aqui, limite por feature)
  }): Promise<{ texto: string; modelo: string; provedor: string }>;
}
```

**Decisão de biblioteca (avaliação pedida):**

| Opção | Prós | Contras | Veredito |
|---|---|---|---|
| **Vercel AI SDK (`ai` + `@ai-sdk/openai`, `@ai-sdk/anthropic`, `@ai-sdk/google`, `@ai-sdk/openai-compatible`)** | TypeScript, já padroniza tools/function-calling, streaming, saída estruturada; `openai-compatible` cobre **Ollama e qualquer endpoint compatível** com uma linha de config; mantido ativamente | Adiciona ~dependências novas | **Recomendada** — cobre 100% dos provedores pedidos com uma só interface |
| LiteLLM (proxy Python) | Troca de provedor por YAML, roteamento/fallback no proxy | Serviço extra para manter; Python fora da stack; overkill para uma feature | Descartada por ora |
| SDKs oficiais um a um (anthropic-sdk, openai, google-genai) | Controle total | N provedores = N tratamentos de erro/tools — exatamente o acoplamento a evitar | Só como adapter interno do AI SDK |
| OpenAI SDK apontando para URLs compatíveis | Simples | Sem tools nativas de Anthropic/Gemini; modelos locais sem chat completions completo | Não |

**Como cada requisito é atendido:**

1. **Trocar provedor por configuração:** variáveis novas validadas no `env.ts` (padrão existente de fail secure): `IA_PROVEDOR_PADRAO`, `IA_MODELO_<FUNCIONALIDADE>`, `IA_TIMEOUT_MS`, `IA_OPENAI_API_KEY`, `IA_ANTHROPIC_API_KEY`, `IA_GOOGLE_API_KEY`, `IA_OLLAMA_BASE_URL`. Nenhum segredo em código (regra do projeto).
2. **Trocar modelo sem tocar na negócio:** `modelos.ts` (ou melhor: **parâmetros no banco**, reaproveitando o mecanismo `TIPOS_PARAM`/`PUT /parametros` de `admin.routes.ts:75-96` — o Admin já tem tela para isso). Modelo por funcionalidade = "definir um modelo padrão para cada funcionalidade" sem deploy.
3. **API keys independentes:** por variável de ambiente (item 1); Ollama local não tem key.
4. **Novo provedor sem reescrever agentes/serviços:** registrar adapter em `provedores.ts` + variáveis; os serviços não mudam.
5–7. **Padrões por funcionalidade + local/remoto:** `modelos.ts`/parâmetros com entrada `provedor/modelo` (ex.: `ollama/llama3.1`, `openai/gpt-5-mini`) — mesmo campo aceita remoto ou local.
8. **Indisponibilidade:** timeout + retry limitado (1×) + **fallback configurado por funcionalidade** (ex.: principal → `ollama/…` local, se houver) + erro de negócio `IA_INDISPONIVEL` (503, RFC 9457) que a interface traduz amigavelmente. **Fallback só entre modelos com o mesmo contrato** (ver 4.6).
9. **Padronizar erros/respostas/tools:** tudo passa pelo `MotorIA`; erros viram `AppError` com `code` (padrão do projeto, `shared/errors.ts`); saída estruturada validada por Zod (o projeto já usa Zod em toda entrada).

**Integração com o restante:** rota (`config.acesso` com permissão nova `ia.usar`, criada em migração nova seguindo `permissoes.ts`) → serviço `ia` → `MotorIA`. **Proteção de abuso:** rate limit próprio por rota (padrão `app.ts:91` e `relatorios.routes.ts:415`), limite de tokens por chamada via parâmetro, e custo auditado (a auditoria já existe — `shared/audit.ts`).

**LGPD:** qualquer feature de IA que envie dado de cliente/venda para provedor externo precisa de decisão do humano e registro (consentimento/legal basis) — o projeto tem CPF, telefone e valores. **Recomendação padrão:** enviar o mínimo (agregados, sem CPF), e tratar isso como requisito na ficha da feature.

### 4.5 Seleção de modelos — comportamento desejado

- **Aplicação:** modelo vem da configuração/parâmetros; **nunca** é escolhido pelo usuário em operações comuns; escolha manual (se existir) fica num campo opcional de Admin, com default do sistema.
- **Agente de desenvolvimento:** modelo padrão na configuração do OpenCode (P1.1) — elimina a pergunta.
- **Fallback (regra segura):** só é permitido entre modelos que suportam **as mesmas capacidades** usadas pela funcionalidade (ex.: se a feature usa tool-calling ou saída estruturada por Zod, o modelo de fallback também precisa suportá-las; caso contrário, melhor falhar com `IA_INDISPONIVEL` do que degradar silenciosamente o comportamento). Nunca trocar o modelo no meio de uma sessão com contexto parcial sem revalidar a saída estruturada.

---

## 5. Segurança

### 5.1 O que já está forte (não refazer)

- AuthN/AuthZ centralizadas; rota sem `config.acesso` derruba a API (`plugins/auth.ts:78-87`); sessão conferida a cada request (`auth.ts:50-66`).
- JWT com alg fixado, refresh rotação com detecção de reuso, cookie `HttpOnly; Secure; SameSite=Strict; Path=/api/v1/auth` (`tokens.ts:14-47`, `auth.routes.ts:46-50`).
- Rate limit global 300/min + 10/min em auth + por-rota (auditado: `app.ts:91`, `auth.routes.ts:75`, 11 rotas com limite próprio).
- Uploads: magic bytes, nome aleatório, `0600`, anti path-traversal (`lotes.routes.ts:406-446`).
- Logs `redact` + `semDadoPessoal`; auditoria sem PII (`shared/audit.ts`); banco com papel sem DELETE.
- `npm audit` já tratado em sprints anteriores (Vite fixado por overrides, `package.json:33-38`).

### 5.2 Problemas identificados — CRÍTICOS (bloquear publicação)

| # | Problema | Evidência | Risco | Ação |
|---|---|---|---|---|
| C1 | **Sem backup do banco e dos uploads** | busca `pg_dump/backup` no repo = só menção a "uploads com backup" (`docs/README_MVP.md:363`) | Perda total de dados (vendas, caixa, LGPD) em falha de disco | Criar `backup.sh` (3.8) + teste de restauração **antes** de go-live |
| C2 | **17 vulnerabilidades no `npm audit` (1 crítica, 6 altas)** — `cross-spawn` 7.0.0–7.1.0 (command injection), `react-router` ≤7.18.4 (DoS), `zod` <4.6.6 (memória), `prisma/@prisma/config`, `effect` | `npm audit` 04/12/2026 neste clone | Exploração em dependências transitivas; `zod` e `fast-xml-parser` (ReDoS, usado na NF-e) são de runtime | `npm audit fix` (sem `--force`) + `typecheck` + bateria completa; upgrade de `react-router-dom`/`zod` para versão corrigida. **`fast-xml-parser`** (`nfe.ts`) merece upgrade atencioso (parse de XML de terceiro) |
| C3 | **`TRUST_PROXY` precisa ser `true` atrás do Nginx** | default `false` (`env.ts:25`); rate limit usa `req.ip` (`app.ts:47,91`) | Se esquecer: todos os usuários pelo mesmo IP do proxy → rate limit compartilhado (300/min para **todos**) → bloqueio em massa ou, pior, login 10/min inutilizável | Variável de produção obrigatória (3.2); validar com teste de 2 IPs distintos |
| C4 | **`HOST=127.0.0.1` obrigatório** | default `0.0.0.0` (`env.ts:16`) | API exposta direto, contornando Nginx/CORS/Helmet do proxy | Fixar no `.env` de produção; conferir com `ss -ltnp` que só 127.0.0.1:3000 escuta |
| C5 | **SSH aberto + arquivo WireGuard com chave privada solta** | `luz-esperanca-1.conf` em pasta de WhatsApp (3.4) | Comprometimento da VM = banco e dados LGPD | Restringir SSH (IP fixo ou só pelo túnel); tirar o `.conf` de pastas sincronizadas; não versionar |
| C6 | **`CORS_ORIGINS` e `COOKIE_SECURE` em produção** | validação existe (`env.ts:41-48`) mas depende do `.env` real | Origin errado = login/refresh falhando ou cookie inseguro | Checklist do `.env` (3.2) + smoke de login via domínio público |
| C7 | **Nenhum teste de restauração / sem retenção de backup** | 3.8 | Backup corrompido descoberto tarde demais | Teste mensal documentado |

### 5.3 Problemas identificados — ALTOS (resolver no primeiro ciclo pós go-live)

| # | Problema | Evidência | Ação |
|---|---|---|---|
| A1 | Bloqueio de login **em memória** (5 erros/10 min) — perde efeito com restart e não vale com múltiplas instâncias | `tentativas.service.ts:7-9`, conhecido em `apps/api/README.md:150` | Aceitável com instância única (documentar); se escalar, Redis |
| A2 | CSP do front **não testada** em produção (recusada antes por falta de hospedagem) | `apps/web/README.md:113-115`, `memoria.md:44` | Ativar no Nginx e **varrer todas as telas** antes de fechar |
| A3 | Sem security.txt, sem cabeçalhos no `index.html` | `apps/web/index.html:4-9` | Nginx cobre os headers (3.6); `security.txt` opcional |
| A4 | Logs só em journald, sem rotação externa | `app.ts:51-66` | Configurar `SystemMaxUse` do journald; se precisar de histórico longo, pino→arquivo com logrotate |
| A5 | `npm audit` monitorado por sprints, não por CI | sem `.github/` | Colocar `npm run audit` no CI (seção 6) |
| A6 | Secret do agente (API key do OpenCode) em texto plano no profile do usuário | config do OpenIDE fora do repo | Não copiar para o repo; rotacionar se o arquivo foi compartilhado |

### 5.4 Baixos / pós go-live

- B1: `security.txt` e página de erro amigável no Nginx para 404/500 do proxy.
- B2: backup offsite (rclone para bucket) — depois do backup local funcionar.
- B3: WAF custom rules da Cloudflare (bloquear `/.env`, `/.git`).
- B4: Dependências dev com CVE moderado (`archiver`, `rimraf`, `glob` — só via `exceljs`/`prisma`): acompanhar `npm audit` mensal.
- B5: `docs/README_MVP.md:295` cita Azure Key Vault/GCP Secret Manager — avaliar só se a VM crescer para várias instâncias.

### 5.5 Configurações de desenvolvimento que NÃO podem ir para produção

| Item | Estado | Em produção |
|---|---|---|
| `NODE_ENV` | `development` default | `production` |
| Proxy do Vite / `VITE_API_PROXY` | só dev (`vite.config.ts:21`) | não existe — Nginx faz o papel |
| `VITE_HTTPS_CERT/KEY` (HTTPS autoassinado de teste) | só dev (`vite.config.ts:8-11`) | TLS na borda do Cloudflare (3.5/3.7) — nada no Nginx |
| Portas 5173/5174 (demonstração) | dev | não expor |
| `ADMIN_INITIAL_PASSWORD` | 1ª instalação | remover do `.env` depois do seed |
| `LOG_LEVEL=debug` | dev | `info` |
| Testes (`apps/api/tests/*`) | rodam em banco de **teste** | **nunca** apontar `API_URL` para produção (a suíte altera senha do admin e cria usuários — `memoria.md:84`) |
| `.env*` | gitignorados (`.gitignore:11-14`) | só o `.env` da VM, `chmod 600` |

---

## 6. CI/CD

### 6.1 Estratégia

**Um pipeline, dois gatilhos:** CI em todo push/PR; CD em tag `v*` (ou manual `workflow_dispatch`) para a VM. Build **na VM** (mais simples para monorepo npm com `prisma generate` e `tsx`) ou como artefato — decisão: **build na VM a partir do Git**, porque o `postinstall` do Prisma e os binários nativos (`argon2`, `esbuild`) tornam artefato entre máquinas frágil. A VM clona/puxa em `/opt/bazar/app` e roda `npm ci`.

### 6.2 CI (GitHub Actions — adequado: o repo já está no GitHub)

`.github/workflows/ci.yml` (a criar):

```yaml
name: CI
on:
  push: { branches: [main, develop] }
  pull_request:
jobs:
  verifica:
    runs-on: ubuntu-latest
    services:
      postgres:
        image: postgres:16
        env: { POSTGRES_PASSWORD: test }
        ports: ['5432:5432']
        options: >-
          --health-cmd pg_isready --health-interval 5s --health-timeout 5s --health-retries 10
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with: { node-version-file: '.nvmrc', cache: npm }
      - run: npm ci
      - run: npm run typecheck
      - run: npm run build
      - run: npm audit --audit-level=high
      # testes ponta a ponta em banco de TESTE criado no job:
      - run: |
          npx prisma migrate deploy
          psql ... -f database/03_seguranca_papeis.sql
          npm run db:seed
          npm run dev:api &   # ou node dist/server.js
          npm run test:smoke
          sleep 65            # limite de login 10/min (memoria.md:85)
          npm run test:concorrencia && npm run test:reteste && npm run test:perfis
```

- **Por que GitHub Actions:** repositório já é GitHub, sem infra própria, integra secrets (SSH key) e protege branch. Adequado.
- Bateria completa (smoke→sprint6 + SQL 04–16) pode ficar num job separado noturno para não travar cada PR — decisão do humano.
- **Critério de qualidade do plano:** CI verde = `typecheck` + `build` + `audit` + smoke/concorrência/reteste/perfis.

### 6.3 CD — publicação na VM

`.github/workflows/deploy.yml` (a criar), fluxo:

```mermaid
flowchart LR
    A["git push / tag v*"] --> B["GitHub Actions:<br/>typecheck, build, audit, testes"]
    B -->|verde| C["SSH na VM (chave em secrets)"]
    C --> D["cd /opt/bazar/app && git fetch && git checkout v*"]
    D --> E["npm ci"]
    E --> F["npm run build"]
    F --> G["pg_dump pré-deploy<br/>(backup de segurança)"]
    G --> H["npx prisma migrate deploy"]
    H --> I["psql 03_seguranca_papeis.sql<br/>(senha via secret, nunca no log)"]
    I --> J["systemctl restart bazar-api"]
    J --> K{"curl /health<br/>200?"}
    K -->|sim| L["OK — registrar versão em<br/>/opt/bazar/RELEASE"]
    K -->|não| M["ROLLBACK:<br/>git checkout versão anterior<br/>+ migrate reversível só se nova"]
    M --> J
```

Passos concretos (para a implementação futura):

1. **Pré-deploy:** `pg_dump` (mesmo script do backup) — sempre antes de migração.
2. **Atualizar código:** `git fetch --tags && git checkout <tag>` em `/opt/bazar/app` (dono `bazar`; deploy por `deploy` user com chave dedicada).
3. **Dependências:** `npm ci` (reprodutível pelo lockfile).
4. **Build:** `npm run build` (API + web).
5. **Migrações:** `npx prisma migrate deploy` + `03_seguranca_papeis.sql` com `-v senha_api` vindo do `.env` (nunca echo).
6. **Restart:** `systemctl restart bazar-api`.
7. **Health check:** `curl -fsS http://127.0.0.1:3000/health` com retries (~30 s).
8. **Verificação pós:** login manual ou script `test:smoke` apontado para staging/banco de teste (nunca produção).

### 6.4 Rollback

- **Código:** `git checkout <tag anterior>` → `npm ci` → `npm run build` → `systemctl restart`. Manter as 2 últimas releases na VM.
- **Migrações:** as 0001–0013 são estruturais; **não há script reverso** documentado. Por isso: (a) backup obrigatório antes de cada deploy com migração (C1); (b) migrações em produção só depois de `migrate deploy` em banco de teste idêntico; (c) se a nova migração quebrar, restaurar do dump e voltar o código.
- **Indisponibilidade durante atualização:** janela de segundos (restart do Node) — aceitável para bazar (fora do horário de uso, como o `07` já sugere). Zero-downtime (blue-green) só se o uso justificar: exigiria 2 instâncias + IP virtual, e o bloqueio de login em memória (A1) complicaria. **Recomendação: janela curta agendada.**

### 6.5 Atualização resumida (para o runbook)

```bash
# na VM (ou via Actions)
cd /opt/bazar/app
sudo -u postgres pg_dump -Fc -f /opt/bazar/backups/pre-deploy-$(date +%F-%H%M).dump bazar
git fetch --tags && git checkout <nova-tag>
npm ci && npm run build
npx prisma migrate deploy
psql -d bazar -v senha_api="$SENHA_API" -f database/03_seguranca_papeis.sql
sudo systemctl restart bazar-api
curl -fsS http://127.0.0.1:3000/health
```

---

## 7. Plano de implementação por fases

Cada fase é independente no sentido de que pode ser revisada e ajustada antes de começar. As tarefas dentro de uma fase seguem ordem. **Nada aqui foi executado** — este plano é a base para a execução futura.

### Fase 0 — Preparação (sem tocar em produção)

#### Tarefa 0.1 — Definir o repositório canônico e sincronizar
- **Objetivo:** eliminar a confusão entre `github.com/Zidan-09/bazar` (Git nativo) e `gitlab.com/CrazyPumpkin/bazar` (clone usado pela OpenClaw/instalação da VM).
- **Por que:** o deploy automático por CI precisa de **um** remoto de origem; hoje o clone de produção pode estar em divergência silenciosa com o GitHub.
- **O que fazer:** decidir qual remoto é fonte da verdade (ver Pendências §9), garantir que `develop` e `main` do canônico estejam no commit atual, e atualizar/remover o remoto obsoleto no clone da VM.
- **Arquivos/locais afetados:** `.git/config` (locais), possivelmente `docs/PLANO-DE-SPRINTS.md` se citar remoto antigo.
- **Dependências:** decisão do humano (Pendência 9.1).
- **Riscos:** baixo; risco médio se os dois remotes tiverem commits distintos (verificar com `git log` nos dois antes de decidir).
- **Validação:** `git remote -v` em cada clone mostra só o remoto canônico; `git status` limpo nos dois.

#### Tarefa 0.2 — Atualizar `npm audit` para baseline
- **Objetivo:** congelar a lista de vulnerabilidades conhecidas antes de qualquer mudança (baseline da Fase 5).
- **O que fazer:** rodar `npm audit` e `npm audit --json` na raiz (workspaces), salvar a saída como artefato de referência (ex.: anexar ao issue/PR de hardening — **não** commitar arquivo novo sem ordem).
- **Validação:** relatório com 17 vulnerabilidades (1 crítica, 6 altas) registrado.

### Fase 1 — Segurança imediata (antes de qualquer exposição)

#### Tarefa 1.1 — Completar a base `03_seguranca_papeis.sql`
- **Objetivo:** as funções `app_public`, `app_financeiro`, `app_admin` e as *grants* por tabela (linhas 194–271 do SQL) **não estão aplicadas** em nenhum banco (nem produção, nem o `bazar_teste` que existe na máquina de dev — os dois bancos estão idênticos e sem as roles).
- **Por que:** sem as roles, qualquer *bug* que vaze SQL bruto acessa tudo com as credenciais da aplicação.
- **O que fazer:** aplicar as linhas 194–271 do script no banco de produção (e depois em `bazar_teste`) **depois** que as roles criadas forem usadas no login — ver Tarefa 1.2.
- **Arquivos:** `database/03_seguranca_papeis.sql` (leitura/referência; possível ajuste de seção duplicada — §6 aparece duas vezes no arquivo, linhas 14 e 222).
- **Dependências:** Tarefa 1.2 (o login precisa usar as roles antes de restringir grants, senão a app quebra).
- **Riscos:** **alto** se aplicado fora de ordem — revogar `SELECT` em tabelas que a aplicação lê derruba telas inteiras. Aplicar primeiro em `bazar_teste` e testar login+fluxo completo.
- **Validação:** com a app rodando, login, listagem de clientes/lotes/vendas e login admin funcionam; tentativa de leitura direta com credencial errada falha.

#### Tarefa 1.2 — Usar as roles no login da aplicação
- **Objetivo:** a conexão da aplicação deve ser `app_public` (ou `app_financeiro` para rotas financeiras), não `postgres`.
- **O que fazer:** auditar como o Prisma conecta hoje (`apps/api/.env`, `prisma/schema.prisma` — sem `directUrl` aparente) e definir usuário de conexão da app como membro das roles criadas em `03_...sql`. Se o schema Prisma exigir DDL, reservar um usuário separado para *migrations* (`migrator`) distinto do usuário de runtime.
- **Arquivos afetados:** `apps/api/.env`/`.env.example` (adicionar usuário de conexão), possivelmente `prisma/schema.prisma`.
- **Dependências:** Tarefa 1.1.
- **Riscos:** médio/alto — Prisma às vezes precisa de permissões extras (`USAGE` em schemas, sequências). Testar em `bazar_teste` antes.
- **Validação:** `npm run dev` no API sobe e faz login; `npx prisma migrate deploy` continua funcionando com o usuário de migrations.

#### Tarefa 1.3 — Variáveis de ambiente obrigatórias
- **O que fazer:** preencher em produção (seção 3.2): `NODE_ENV=production`, `HOST=127.0.0.1`, `TRUST_PROXY=true`, `COOKIE_SECURE=true`, `COOKIE_SAMESITE=strict`, `CORS_ORIGINS=https://<domínio>`, `API_SECRET` forte e único, `LOG_LEVEL` decidido.
- **Arquivos:** `apps/api/.env` (produção), `.env.example` (atualizar instruções se necessário).
- **Riscos:** `TRUST_PROXY` errado (false) ⇒ rate limit inútil (IPs errados); `COOKIE_SECURE=true` **exigido** — sem HTTPS os logins falham silenciosamente (validação em `auth.ts:94`).
- **Validação:** login via https://funciona; o log mostra o IP real do cliente no rate limit; tentar login sem TLS não funciona (esperado).

#### Tarefa 1.4 — Credenciais e segredos
- **O que fazer:** (a) **rotacionar** a API key do OpenRouter que está em texto claro em `C:\Users\zidan\.config\opencode\opencode.json` (fora do repo, mas em disco desta máquina); (b) gerar `API_SECRET` novo para produção; (c) confirmar que nenhum `.env` está versionado (verificado: `.gitignore` cobre `.env*` e a árvore está limpa).
- **Riscos:** baixo para o repo; a rotação da chave externa é obrigatória porque ela pode ter sido exposta.
- **Validação:** `git log --all --diff-filter=A --name-only | grep -i env` sem resultados de `.env` real; chave nova testada no OpenRouter.

#### Tarefa 1.5 — Firewall da VM
- **O que fazer:** modelo da seção 3.3 — `ufw default deny incoming`, `default allow outgoing` (inclui `7844/udp`/`443/tcp` de **saída** para a borda do Cloudflare, `51820/udp` do WireGuard, DNS/NTP/repo mirrors em 80/443 de saída), `22/tcp` **somente pela rede WireGuard ou IP específico**; **não abrir 80/443** — com o túnel elas ficam fechadas por padrão.
- **Dependências:** Tarefa 2.1 (WireGuard ativo antes de restringir SSH).
- **Riscos:** **alto** — bloquear SSH por engano sem túnel ativo = perda de acesso (mitigação: console do provedor como saída de emergência); bloquear saída 7844/udp = site fora do ar sem erro visível no servidor.
- **Validação:** de uma rede externa, SSH direto falha; SSH via WireGuard funciona; `curl -I http://<IP-VM>` **falha** (porta fechada — é o esperado); `curl -I https://<domínio>` responde pela borda.

### Fase 2 — Infraestrutura da VM

#### Tarefa 2.1 — WireGuard
- **O que fazer:** instalar `wireguard`/`wireguard-tools`, montar `/etc/wireguard/wg0.conf` **como cliente** (o arquivo `luz-esperanca-1.conf` é de cliente: `Address = 10.254.254.3/32` — segredo, **não commitar**), `chmod 600`, `systemctl enable --now wg-quick@wg0`, confirmar handshake com `tunel.amsolution.com.br:60000` e alcance das redes `192.168.10.16/24`/`10.254.254.0/24` (o IP exato da VM nessas redes é Pendência 9.3 — o plano não afirma).
- **Riscos:** chave privada em trânsito (enviar por canal seguro); firewall bloqueando a saída UDP para o endpoint.
- **Validação:** `wg show` com `latest handshake` recente; ping/SSH até a VM pela rede do túnel.

#### Tarefa 2.2 — Nginx e pacotes base
- **O que fazer:** instalar Nginx via gerenciador de pacotes (`apt install nginx`) — **instalação nativa, sem Docker** (decisão 2.5.1); instalar também o pacote `cloudflared` do repositório oficial da Cloudflare (usado na Tarefa 2.4). Primeira execução com firewall já configurado (Tarefa 1.5) — ver risco de saída §3.3.
- **Validação:** `nginx -v` e `cloudflared --version` respondem; `ss -ltnp` mostra Nginx (ainda no default) e nenhum outro serviço novo escutando em interface pública.

#### Tarefa 2.3 — Banco PostgreSQL (instalação nativa)
- **O que fazer:** instalar PostgreSQL 16 pelo pacote do sistema (sem Docker — alinha com 2.5.1 e 3.8), `listen_addresses = '127.0.0.1'`, `scram-sha-256` no `pg_hba.conf`, criar papel `bazar_owner`/`bazar_api` + banco (`03_seguranca_papeis.sql`), aplicar `prisma migrate deploy` + `07_manutencao_rotina.sql`.
- **Arquivos/locais afetados:** `/etc/postgresql/16/main/postgresql.conf`, `pg_hba.conf`; nenhum arquivo do repositório muda.
- **Dependências:** Tarefa 2.2 (para saída liberada no firewall); Pendência 9.6 (confirmação do modelo nativo).
- **Riscos:** perda de dados sem backup (mitigação: Tarefa 4.1 **antes** do primeiro dado real); senha vazia na execução do `03_...sql` (armadilha `memoria.md:57`).
- **Validação:** `psql` conecta via `127.0.0.1`; 17 migrações aplicadas (`prisma migrate status`); roles presentes; `ss -ltnp` confirma 5432 só em localhost.

#### Tarefa 2.4 — Nginx local + Cloudflare Tunnel (cloudflared)
- **O que fazer:** (a) criar `deploy/nginx.conf` com `listen 127.0.0.1:8080` (conteúdo da seção 3.6 — sem bloco TLS); (b) instalar `cloudflared`, `tunnel login`, `tunnel create bazar`, `tunnel route dns`, `config.yml` com ingress → `http://127.0.0.1:8080` e regra final `http_status:404`, `cloudflared service install` (seção 3.5); (c) no painel: SSL Full (strict), Always Use HTTPS, HSTS, regras de cache (3.5).
- **Dependências:** domínio no Cloudflare (Pendência 9.2), conta Cloudflare/Zero Trust com permissão de criar túnel, Nginx instalado (Fase 2).
- **Riscos:** credentials-file do túnel é segredo (perder = recriar o túnel; vazou = remover do painel); sem A record a validação antiga por IP não vale mais — erro de ingress (`404` do cloudflared) sinaliza config errada; SPA fallback errado quebra rotas com query string (o config da seção 3.6 trata isso — manter).
- **Validação:** `cloudflared tunnel info bazar` mostra conexão ativa; `curl -I https://<domínio>` → 200/301; `https://<domínio>/login` renderiza o React; `https://<domínio>/rota-inexistente` cai no `index.html` (SPA); porta 80/443 da VM continua fechada (`curl -m 3 http://<IP-VM>` não conecta); IP da VM não aparece em `dig <domínio>`.

#### Tarefa 2.5 — Serviço da API (systemd)
- **O que fazer:** unit `bazar-api.service` (seção 3.9) com usuário sem privilégio, `WorkingDirectory=/opt/bazar`, `.env` `chmod 600` dono `bazar-api`, healthcheck via `/api/health`.
- **Validação:** `systemctl status bazar-api` ativo após reboot (`systemctl reboot` de teste); `curl localhost:3000/api/health` → ok.

### Fase 3 — Deploy do MVP (código)

#### Tarefa 3.1 — CI de build/teste (GitHub Actions)
- **O que fazer:** criar `.github/workflows/ci.yml` (seção 6.2). Hoje **não existe** `.github/` no repo.
- **Riscos:** low; cuidado com Node 22 (declarado em `engines`) vs. tooling.
- **Validação:** workflow roda verde em PR; `tsc --noEmit` pega o erro tipográfico existente `apps/web/src/features/lance/components/LoteCliqueCard.tsx:72` (`'sobrescrito'` — falta `r`), que **precisa ser corrigido** para o CI passar.

#### Tarefa 3.2 — Primeiro deploy manual (sem CI de deploy ainda)
- **O que fazer:** no clone canônico da VM: `git pull`, `npm ci`, `npm run build -w apps/web`, `npm ci --omit=dev && npm run build -w apps/api` (produção), `npx prisma migrate deploy` no diretório `apps/api`, reiniciar `bazar-api.service`, upload do `dist` do web para `/opt/bazar/apps/web/dist` (servido pelo Nginx).
- **Riscos:** build do web precisa das variáveis do Vite (`VITE_API_BASE_URL=/api`) no momento do build — definir no ambiente do CI/deploy.
- **Validação:** checklist da seção 8 passa ponta a ponta (login, lance, venda, admin).

### Fase 4 — Backups e operação

#### Tarefa 4.1 — Backup diário
- **O que fazer:** cron na VM (seção 3.8): `pg_dump` 00h → retenção 7 dias + semanal 30 dias, para `/var/backups/bazar` **e** storage externo. **Não há nenhum mecanismo de backup hoje** — é o item de risco nº 1.
- **Riscos:** backup só local morre junto com a VM; testar restore (Tarefa 4.2) é parte obrigatória.
- **Validação:** rodar o script manualmente; arquivo gerado; `gunzip -t` ok.

#### Tarefa 4.2 — Rotina de restore (testada!)
- **O que fazer:** restaurar o dump em banco descartável e conferir contagens de tabelas principais.
- **Validação:** script de restore documentado em `deploy/README.md` (criar) e executado uma vez com sucesso.

#### Tarefa 4.3 — Manutenção programada do banco
- **O que fazer:** cron diário para `database/07_manutencao_rotina.sql` (`maintenance_daily` com `ANALYZE`, `VACUUM` conforme §3.9).
- **Validação:** função existe no banco; execução diária sem erro no log.

#### Tarefa 4.4 — Logs e monitoramento
- **O que fazer:** journal do systemd retido (seção 3.9), alerta mínimo: `systemctl is-failed bazar-api` + checagem diária de `/api/health` (pode ser um cron com curl e notificação — escolha na Pendência 9.8).
- **Validação:** matar a API gera detecção em < 24h (teste controlado).

### Fase 5 — Hardening e dependências

#### Tarefa 5.1 — Atualizar vulneráveis
- **O que fazer:** atualizar conforme audit — prioridade: `cross-spawn` (crítica), `react-router`, `zod`, `prisma`/`@prisma/config`, `cookie` (moderada — afeta sessão!). Testar: `npm run build` + suíte E2E.
- **Riscos:** `prisma`/migrações podem mudar comportamento; `react-router` pode quebrar rotas (checar `appRoutes.tsx`).
- **Validação:** `npm audit` sem críticas/altas; E2E verde; smoke test manual.

#### Tarefa 5.2 — Uploads (Fase P1 do backlog — `memoria.md`)
- **O que fazer:** implementar armazenamento real de imagens hoje inexistente (`uploadLance()`/`uploadImagemLote()` são *stubs* — verificado na auditoria). Definir destino (disco da VM com volume dedicado vs. storage externo — Pendência 9.7).
- **Arquivos:** `apps/api/src/modules/lot-images/*.ts`, `apps/api/src/modules/lance/services.ts`, `apps/web/src/lib/images.ts`.
- **Riscos:** médio — se for disco local, entra no plano de backup; validação de tipo/tamanho (recomendado) ainda não existe.
- **Validação:** upload de foto no lote aparece na listagem e sobrevive a restart da API.

#### Tarefa 5.3 — Revisar configurações de segurança residuais
- **O que fazer:** confirmar em produção: sem `cors_origins` `*`; `helmet` ativo (já é); rate limit ativo com IP real (Tarefa 1.3); `COOKIE_SAMESITE=strict`.
- **Validação:** teste manual: request com Origin de outro domínio → bloqueado.

### Fase 6 — Desacoplar IA (Fase 1 do §4)

#### Tarefa 6.1 — Reescrever os docs de workflow
- **O que fazer:** tirar as menções obrigatórias a Claude dos arquivos de processo (tabela §4.1), substituindo por "agente de IA genérico". Manter `CLAUDE.md` como **histórico** (§4.1, decisão registrada).
- **Arquivos:** `AGENTS.md`, `docs/equipe/*.md` (5 arquivos), `memoria.md` (parcial — manter estado), referências em `docs/PLANO-DE-SPRINTS.md`.
- **Riscos:** nenhum técnico; cuidado para não apagar lições úteias junto com as menções.
- **Validação:** `grep -ri "claude"` nos arquivos de processo → só `CLAUDE.md` (histórico) e menções factuais.

#### Tarefa 6.2 — (Condicional, bloqueada) Camada de abstração de IA
- **Bloqueada até:** o humano definir **que** features de IA o produto quer e com **qual** provedor (Pendência 9.5).
- **Quando liberada:** seguir o roteiro da §4.2 (Vercel AI SDK), com contratos e testes da §4.3, entregues em um PR dedicado, sem tocar no MVP.

### Fase 7 — Otimizações (backlog `memoria.md` + P3 da sprint)

- **Tarefa 7.1 — `VITE_API_BASE_URL`:** hoje hardcoded como `''` (`apps/web/src/lib/api.ts:1`) com proxy em dev; manter `''` + Nginx `/api` em produção é **válido e já previsto** (§2.2); só mudar se algum dia o front for servido de outro host.
- **Tarefa 7.2 — compressão gzip:** ativa só se `compression` for adicionado ao `package.json` do API (hoje não está) **ou** via Nginx `gzip on` no server block — este é o caminho mais barato: adicionar `gzip on; gzip_types ...;` ao `deploy/nginx.conf` da Tarefa 2.4. **Sem isso, 279 kB de JS vão sem compressão.**
- **Tarefa 7.3 — `useMemo` no `DashboardAdmin.tsx` (P3):** opcional, baixa prioridade, só com ordem do humano.
- **Validação de 7.2:** `curl -I -H "Accept-Encoding: gzip" https://<domínio>/assets/index-*.js` → `Content-Encoding: gzip`.

### Ordem recomendada de execução

```mermaid
flowchart LR
    F0[Fase 0<br/>repositório + baseline] --> F1[Fase 1<br/>segurança imediata]
    F1 --> F2[Fase 2<br/>VM: WG, DB, Nginx,<br/>túnel cloudflared, systemd]
    F2 --> F3[Fase 3<br/>CI + 1º deploy]
    F3 --> F4[Fase 4<br/>backup + restore testado]
    F4 --> F5[Fase 5<br/>hardening + uploads]
    F5 --> F6[Fase 6<br/>docs de IA neutros]
    F6 --> F7[Fase 7<br/>gzip + otimizações]
```

> **Regra de ouro:** a Tarefa 4.1 (backup) e a Tarefa 4.2 (restore testado) precisam estar prontas **antes** de qualquer dado real de usuário entrar no banco em produção. Não adianta ter deploy sem backup.

---

## 8. Checklist de produção

Marcar cada item antes de considerar o deploy concluído.

### Segurança
- [ ] `API_SECRET` forte, novo, só na VM (`chmod 600`, dono usuário do serviço)
- [ ] `NODE_ENV=production`, `HOST=127.0.0.1`, `TRUST_PROXY=true`, `COOKIE_SECURE=true`, `COOKIE_SAMESITE=strict`, `CORS_ORIGINS` restrito
- [ ] Roles do banco (`03_seguranca_papeis.sql`) aplicadas e app conectando com usuário restrito (Tarefas 1.1–1.2)
- [ ] Firewall: `default deny incoming`; **80/443 fechadas** (tudo via túnel); 22/tcp só via WireGuard/IP fixo; saída liberada para Cloudflare (7844/udp), WireGuard e repos
- [ ] cloudflared ativo no boot (`systemctl enable cloudflared`), conexão visível em `cloudflared tunnel info`; credentials-file do túnel fora do Git e com backup de segredos
- [ ] DNS: CNAME `<sub> → <UUID>.cfargotunnel.com` (sem A record com IP); IP da VM não resolve em `dig`
- [ ] Nginx escutando **apenas** em `127.0.0.1:8080` (conferir com `ss -ltnp`); `curl -m 3 http://<IP-VM>` externo não conecta
- [ ] WireGuard ativo na VM; nenhuma chave privada em repositório
- [ ] Nenhum `.env` no git (`git log --all` verificado); credenciais rotacionadas (OpenRouter, `API_SECRET`)

### Infraestrutura
- [ ] VM com specs mínimas (2 vCPU/4 GB/40 GB+), usuário sem privilégio para o serviço
- [ ] TLS válido **na borda** (Cloudflare): `https://<domínio>` com certificado válido, Always Use HTTPS e HSTS conforme política decidida (sem certbot — não há TLS no servidor)
- [ ] PostgreSQL com volume persistente, backup diário configurado
- [ ] `bazar-api.service` habilitado no boot; healthcheck respondendo

### Aplicação
- [ ] `npm ci` + build web + build API no servidor, sem erros de tipo (`tsc` limpo)
- [ ] 17 migrações aplicadas (`prisma migrate status` = nenhum pendente)
- [ ] Login comum e admin testados via https
- [ ] Rate limit funcionando com IP real do cliente
- [ ] SPA: rotas como `/login` e `/admin/...` abrem direto no refresh
- [ ] Upload de lote/foto testado (mesmo que com armazenamento provisório — Tarefa 5.2)

### Operação
- [ ] Backup diário rodou pelo menos uma vez e **restore testado** (Tarefa 4.2)
- [ ] Retenção de backups definida (7d diário / 30d semanal) + cópia fora da VM
- [ ] `07_manutencao_rotina.sql` no cron diário
- [ ] Logs do systemd retidos; método de alerta definido e testado
- [ ] Rollback conhecido: como reverter deploy e como restaurar banco (escrito em `deploy/README.md`)

### Código e processo
- [ ] CI verde no canônico (build + typecheck + testes)
- [ ] `npm audit` sem críticas/altas (ou exceções justificadas registradas)
- [ ] Docs de workflow neutros quanto a provedor de IA (Fase 6)
- [ ] Pendências da seção 9 respondidas e refletidas no plano

---

## 9. Pendências e informações necessárias

Nada abaixo pode ser inferido do código — **precisa de resposta humana** antes (ou durante) a execução:

1. **Repositório canônico (Tarefa 0.1):** o clone usado para instalar a VM veio do GitLab (`gitlab.com/CrazyPumpkin/bazar`) e o Git aponta para o GitHub (`github.com/Zidan-09/bazar`). Qual é a fonte da verdade? Os dois estão no mesmo commit hoje?
2. **Domínio e DNS (Tarefa 2.4):** qual domínio exato (ex.: `bazar.exemplo.com.br`)? A zona está no Cloudflare (conta com permissão para criar túnel no Zero Trust)? Quem executa `cloudflared tunnel login` — é preciso autorizar a zona no painel.
3. **WireGuard:** o arquivo `luz-esperanca-1.conf` é de **cliente** (`10.254.254.3/32`, endpoint `tunel.amsolution.com.br:60000`) — esse é o IP da máquina local, não da VM. Qual é o IP da VM dentro das redes `192.168.10.16/24`/`10.254.254.0/24`? A intenção é manter SSH exclusivamente por ele (Tarefa 1.5)?
4. **IP público e provedor da VM (§3.1):** IP fixo? Console de emergência disponível se o firewall bloquear o SSH? (Com o túnel, o IP público passa a ser irrelevante para o site — só importa para SSH/WireGuard.)
5. **Features de IA (Tarefa 6.2):** quais funcionalidades de IA o produto deve ter e com qual provedor? Enquanto não houver resposta, a Fase 6.2 fica bloqueada e o desacoplamento se resume aos docs (Fase 6.1).
6. **Instalação do PostgreSQL (Tarefa 2.3):** o plano fixa instalação **nativa** (pacote do sistema, systemd, `127.0.0.1`) por consistência com a decisão 2.5.1 (sem Docker) e a seção 3.8 — confirmar que esse modelo está aceitável para quem executar.
7. **Armazenamento de uploads (Tarefa 5.2):** disco da VM (com backup dedicado) ou storage externo? Há orçamento/limite?
8. **Notificações de falha (Tarefa 4.4):** qual canal (e-mail, Telegram, WhatsApp) para alertas de API caída ou backup falho?
9. **Retenção e local do backup:** confirmação de 7/30 dias e qual storage externo será usado.
10. **Cloudflare Free (túnel):** o plano Free comporta Cloudflare Tunnel (sim, túneis nomeados são gratuitos) — confirmar que a conta tem/aceitar o Zero Trust gratuito para criar e gerenciar o túnel, e que não há regra de WAF/cache no plano que limite o uso pretendido.
11. **Janela de manutenção:** quando pode ser feito o primeiro deploy (e o corte de firewall da Tarefa 1.5)?
12. **Quem executa:** este plano será executado por outra sessão OpenCode ou manualmente? Se por agente, vale registrar em `memoria.md` que o `PRODUCTION_DEPLOYMENT_PLAN.md` é a fonte das tarefas.

---

*Documento gerado a partir da auditoria da árvore de trabalho em 04/12/2026 (branch `develop`, commit `74d3edd`). Nenhum comando executou alterações: o estado do repositório e do ambiente permanece o mesmo da auditoria.*
