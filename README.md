# Shell Helpers

[![test](https://github.com/jindrichskupa/helpers/actions/workflows/test.yml/badge.svg)](https://github.com/jindrichskupa/helpers/actions/workflows/test.yml)

Kolekce modulárních `bash`/`zsh` helper funkcí načítaných přes jediný entrypoint [init.sh](init.sh).

## Instalace

### Varianta A — přes Homebrew (doporučeno pro více strojů)

```sh
brew install jindrichskupa/tap/helpers
```

Update na novou verzi:

```sh
brew upgrade helpers
```

Poté přidej do `~/.zshrc` nebo `~/.bashrc`:

```sh
source "$(brew --prefix helpers)/init.sh"
```

### Varianta B — přímo z git repa

```sh
git clone https://github.com/jindrichskupa/helpers.git ~/.local/share/helpers
```

A do `~/.zshrc` nebo `~/.bashrc` přidej:

```sh
source "$HOME/.local/share/helpers/init.sh"
```

---

## Lokální konfigurace (bez osobních dat v repu)

Všechny cesty (`HELPERS_SRC_DIR`, `HELPERS_WORK_DIR`, `HELPERS_SRC_OLD_DIR`), výchozí editor, AWS IAM uživatele (`HELPERS_AWSPSQL_USERS`), AWS region i chráněné git větve se nastavují v lokálním souboru `~/.config/helpers/config.sh` (dle `XDG_CONFIG_HOME`, mimo repo i mimo Homebrew Cellar):

```sh
helpers config init   # vytvoří ~/.config/helpers/config.sh ze šablony config.example.sh
helpers config        # otevře konfiguraci v $EDITOR
helpers config show   # vypíše aktivní hodnoty
helpers doctor        # zkontroluje konfiguraci, adresáře a nainstalované nástroje
helpers reload        # znovu načte konfiguraci i moduly
```

Vlastní soukromé nebo firemní funkce můžeš ukládat do `~/.config/helpers/modules/*.sh` — automaticky se načtou i při instalaci přes Homebrew a objeví se v přehledu příkazu `helpers` (pod `[user:<modul>]`).

Kompletní přehled všech dostupných funkcí vypíše příkaz `helpers` (případně `helpers <filtr>`).

## Struktura repozitáře

```text
.
├── .github/workflows/
│   ├── test.yml             # CI na ubuntu + macOS (syntax, shellcheck, bash + zsh testy)
│   └── release.yml          # Tag release + auto-update Formula/helpers.rb v jindrichskupa/homebrew-tap
├── packaging/homebrew/
│   └── helpers.rb           # Zdroj pravdy pro Homebrew formuli
├── completions/             # Zsh tab-completions (_helpers, _gl_token, _gl_mr, _gl_ci, _aws*, _gwt, _k*)
├── init.sh                  # Entrypoint (načte config, lib/*.sh, modules/*.sh, completions a user modules)
├── config.example.sh        # Šablona uživatelské konfigurace pro `helpers config init`
├── lib/
│   ├── common.sh            # Logování, kontrola příkazů, portabilní UTC datum
│   └── envfile.sh           # Bezpečný upsert/append do .env / .envrc (chmod 600, bez úniku v ps)
├── modules/
│   ├── aws.sh               # `awspsql`, `awstunnel`, `awsp`, `creds_login`
│   ├── dev.sh               # `jwt_decode`, `tls_cert`, `ports`
│   ├── git.sh               # `clone`, `precommit`, `git_clean_branches`, `git_clean_worktrees`, `git_release`, `gwt`
│   ├── gitlab.sh            # `gl_token`, `gitlab2envs` (`gl_vars`), `gl_mr`, `gl_ci`
│   ├── k8s.sh               # `ksecret`, `klogs`, `kexec`, `kctx`, `kns`, `kpf`, `kevents`
│   ├── projects.sh          # `prj`, `prjcode`, `work`, `workcode`, `prjold`, `prjcodeold`
│   └── terraform.sh         # `tf`, `otf`, `tf_gl_init`, `tf_state`, `tf_clean`
└── tests/
    └── run_all.sh           # shellcheck + kompletní testy pod bash i zsh
```

---

## Moduly

### `modules/gitlab.sh` — `gl_token`, `gitlab2envs` (`gl_vars`), `gl_mr`, `gl_ci`

#### `gl_token` — krátkodobé osobní GitLab tokeny přes `glab`
- **Režimy (`--mode`):**
  - `auto` *(výchozí)*: na instanci kde jsi admin vytvoří PAT s expirací zítřejší půlnoc UTC (`0–24 h`); na ne-admin instancích automaticky obnoví a vytáhne ~2h OAuth2 token z `glab`.
  - `pat` / `oauth`: vynutí konkrétní zdroj.
- **Sady cílových proměnných (`--for <preset>`, přehled přes `gl_token presets`):**
  - `gitlab` *(výchozí)* → `GITLAB_TOKEN`
  - `tf-state` (`--tf`, `tf`, `state`) → `TF_HTTP_USERNAME`, `TF_HTTP_PASSWORD` *(nenastavuje `GITLAB_TOKEN`)*
  - `tf-provider` (`provider`) → `GITLAB_TOKEN`, `GITLAB_BASE_URL`
  - `tf-all` (`terraform`) → `TF_HTTP_USERNAME`, `TF_HTTP_PASSWORD`, `GITLAB_TOKEN`, `GITLAB_BASE_URL`
  - `tf-var` (`tfvar`) → `TF_VAR_gitlab_token`
- **Vlastní proměnné:** `--var TF_PASSWORD`, `--user-var TF_USERNAME`, `--url-var <NAME>` (lze opakovat i kombinovat s `--for`).

```sh
gl_token --for tf-state                                   # jen TF_HTTP_USERNAME + TF_HTTP_PASSWORD
gl_token --var TF_PASSWORD --user-var TF_USERNAME --env .env.gitlab
gl_token --for tf-all --envrc --direnv-allow
gl_token exec --for tf-state -- terraform init            # auto-revokuje PAT hned po skončení
gl_token revoke / gl_token revoke --all-helpers / gl_token unset
```

#### `gitlab2envs` (`gl_vars`) — export GitLab CI/CD proměnných
Načte proměnné z `glab var export` pro scope `*` + zvolený scope (konkrétní scope má přednost před `*`), bezpečně je escapuje přes `jq @sh`, uloží do `.env.gitlab` (`chmod 600`) a vyexportuje do shellu.

```sh
gitlab2envs                   # použije $TERRAFORM_STATE nebo `default`
gitlab2envs prod              # scope `prod` (+ `*`)
gitlab2envs --pick            # výběr scope přes fzf
gitlab2envs prod --no-file    # jen export do shellu
```

#### `gl_mr` & `gl_ci` — Merge Requesty a CI pipelines
- **`gl_mr [checkout|view|web|new|ls]`** — vybere otevřený MR přes `fzf` (filtry `--mine`, `--review`, `--all`) a checkoutne ho, otevře v prohlížeči (`-w`) nebo založí nový (`gl_mr new`).
- **`gl_ci [trace|status|retry|view]`** — najde poslední pipeline pro aktuální větev (seřadí failnuté joby nahoru); `gl_ci -f` rovnou pustí `glab ci trace` na failnutý job, `gl_ci retry -f` ho zopakuje.

---

### `modules/git.sh` — `clone`, `precommit`, `git_clean_branches`, `git_clean_worktrees`, `git_release`, `gwt`

- **`clone <url> [git-clone-args...]`** — naklonuje libovolné Git URL do `~/Src/<domena>/<skupiny...>/<repo>` a přepne se do něj (`--no-cd`, `--dry-run`, `--dir`).
  - Podporuje GitLab (vnořené skupiny), GitHub, vlastní SSH porty i Azure DevOps (`dev.azure.com` a `*.visualstudio.com`, HTTPS i SSH do shodné cesty, včetně dekódování `%20`).
  - Pokud repo už existuje, nepadá chybou — jen se do něj přepne.
- **`precommit`** — spustí `.git/hooks/pre-commit` z rootu aktuálního repa (funguje i z podadresářů).
- **`git_clean_branches`** — interaktivní (`fzf -m`) smazání lokálních mergnutých / `[gone]` větví (s `--all` zobrazí i nemergnuté). Pokud je větev checkoutnutá v linked worktree, **nejdřív odstraní její worktree** a pak smaže větev (`-f/--force` pro dirty/locked worktrees, `-n/--dry-run` pro náhled).
- **`git_clean_worktrees` (`gwt_clean`)** — interaktivní úklid linked worktrees (včetně detached HEAD, nikdy nesahá na hlavní worktree ani na ten, ve kterém právě stojíš):
  - `git_clean_worktrees` — uklidí worktrees v aktuálním repu (nejdřív spustí `git worktree prune`).
  - `git_clean_worktrees --all` — proskenuje **všechna repa v `~/Src`** a ukáže všechny linked worktrees v jednom `fzf -m` výběru s preview (`git status` + `git log`).
  - `-b / --with-branch` — spolu s worktree smaže i jeho lokální větev (mimo `main`/`master`/`develop`).
  - `-f / --force` — odemkne a odstraní i dirty/locked worktrees.
  - `--prune-only` — jen pročistí mrtvá metadata (`git worktree prune`).
- **`gwt`** — správce worktrees v aktuálním repu: `gwt` (přepnutí přes `fzf`), `gwt ls`, `gwt add <branch> [base]`, `gwt clean` / `gwt rm`.
- **`git_release [patch|minor|major|vX.Y.Z]`** — zkontroluje čistý strom na `main`/`master`, vypíše commity od posledního tagu, spočítá další semver a po potvrzení vytvoří annotated tag a pushne ho (`--dry-run`, `--no-push`, `-y`).

---

### `modules/dev.sh` — `jwt_decode`, `tls_cert`, `ports`

- **`jwt_decode [token]`** (nebo ze `stdin`) — dekóduje JWT header + payload (stripne případný prefix `Bearer `) a vypíše čitelné UTC časy a zbývající platnost pro `exp`/`iat`/`nbf` (`--raw` pro čistý JSON).
- **`tls_cert <host[:port]|url>`** — vypíše subject, issuer, SAN domény a expiraci TLS certifikátu (`--full` pro celý výstup).
- **`ports [filter] [-k/--kill]`** — přehled naslouchajících TCP portů (s `-k` interaktivní zabití procesu přes `fzf`).

---

### `modules/projects.sh` — `prj`, `prjcode`, `work`, `workcode`

- **`prj [query]` / `prjcode [query]`** — najde všechna git repa v `~/Src` (bez limitu hloubky, přeskakuje `node_modules`/`.terraform`/`.git`), zobrazí relativní cesty v `fzf` s git preview a přepne do vybraného repa nebo ho otevře v `code` (`$HELPERS_EDITOR`). Po `Esc` zůstane v aktuálním adresáři.
- **`work [query]` / `workcode [query]`** — interaktivní přepínání / otevírání adresářů v `~/Work` (`HELPERS_WORK_DIR`, `HELPERS_WORK_DEPTH`).
- **`prjold` / `prjcodeold`** — zpětná kompatibilita pro `~/SrcOld`.

---

### `modules/aws.sh` — `awspsql`, `awstunnel`, `awsp`, `creds_login`

- **`awspsql`** — sjednocené připojení k AWS RDS instancím i Aurora clusterům (PostgreSQL) přes krátkodobý IAM auth token:
  - Načte instance i Aurora clustery (writer + reader) včetně reálného portu, filtruje na PostgreSQL enginy (`--all-engines` pro vše).
  - Detekuje region z AWS profilu (`-r/--region` přepíše).
  - Předává heslo bezpečně přes `PGPASSWORD` env (nikdy v argumentech `psql`).
  - Podporuje tunel přes `--local [port]` i `--token-only` (např. `awspsql -p prod --token-only | pbcopy` pro DataGrip/DBeaver) a `--sso` pro automatický `aws sso login`.
- **`awstunnel` (`aws_ssm_tunnel`)** — přes `fzf` vybere AWS profil → SSM-online EC2 bastion (vč. `Name` tagu) → cílový RDS/Aurora endpoint (nebo vlastní `host:port`) a spustí `AWS-StartPortForwardingSessionToRemoteHost` na `localhost:<port>`. Přímý parťák k `awspsql --local`.
- **`awsp [profile] [--sso]` (`aws_profile`)** — rychlé přepnutí `AWS_PROFILE` (+ `AWS_REGION`) přes `fzf`.
- **`creds_login [options] [name]`** — nad `creds list --format json` vybere přes `fzf` `credsd` credential (expirované řadí nahoru) a spustí `creds login` (`--all-expired`, `--ls`, `--tag`).

---

### `modules/k8s.sh` — `ksecret`, `klogs`, `kexec`, `kctx`, `kns`, `kpf`, `kevents`

- **`ksecret [options] [name]`** — vybere Secret přes `fzf` (`-n <ns>` / `-A`) a vypíše všechny klíče base64-dekódované (`--key <k>` jen hodnotu jednoho klíče, `--keys`, `--json`).
- **`klogs [options] [query]`** — vybere Pod (a případně kontejner) přes `fzf` a pustí `kubectl logs -f --tail=100` (`-p/--previous`, `--no-follow`, `-n`, `-A`).
- **`kexec [options] [query] [-- <cmd>]`** — vybere Pod (+ kontejner) přes `fzf` a otevře `bash` (s fallbackem na `sh`) nebo vlastní příkaz.
- **`kctx [context|-]` / `kns [ns|-]`** — rychlé přepínání kontextu / namespace přes `fzf` s podporou `-` pro návrat na předchozí.
- **`kpf [options] [query]`** — interaktivní `kubectl port-forward` přes `fzf` (Service i Pod porty; privilegované porty `<1024` automaticky mapuje na `10000 + port`).
- **`kevents [options]`** — chronologicky seřazené události v namespace (`-W/--warnings`, `-w/--watch`, `--tail N`, `-A`).

---

### `modules/terraform.sh` — `tf`, `otf`, `tf_gl_init`, `tf_state`, `tf_clean`

- **`tf` / `otf`** — zkratky na `terraform` / `tofu`.
- **`tf_gl_init [options] [-- <init-args...>]`** — spustí `terraform init` (`--tofu` pro `tofu`) proti GitLab HTTP state backendu: automaticky zjistí project ID přes `glab`, vygeneruje krátkodobý token přes `gl_token exec --for tf-state` a doplní všechny `-backend-config` parametry.
- **`tf_state [show|rm|mv|print] [--tofu]`** — interaktivní `fzf` nad `terraform state list` s živým `state show` preview a podporou `rm` (s potvrzením) / `mv`.
- **`tf_clean [-r] [-n] [-y] [dir]`** — bezpečné smazání lokálních cache (`.terraform`, `.terragrunt-cache`, `.infracost`, `*.tfplan`, `crash.log`) se zobrazením velikostí a potvrzením.

---

## Releases & publikace do `jindrichskupa/homebrew-tap`

Verze jsou git tagy (`vX.Y.Z`). Pushnutí tagu spustí [.github/workflows/release.yml](.github/workflows/release.yml), které:
1. Spustí celou testovací sadu (`shellcheck`, `bash`, `zsh`) na `ubuntu-latest` i `macos-latest`.
2. Pokud projde, vytvoří GitHub Release s automaticky vygenerovanými release notes.
3. Pokud je v repozitáři nastavený secret `HOMEBREW_TAP_TOKEN` (PAT s právem `contents: write` na `jindrichskupa/homebrew-tap`), spočítá `sha256` tarballu a aktualizuje `Formula/helpers.rb` v `jindrichskupa/homebrew-tap`.

```sh
git tag -a v0.1.0 -m 'v0.1.0'
git push origin v0.1.0
```

## Testy

```sh
./tests/run_all.sh
```
