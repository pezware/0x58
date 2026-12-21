#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DOTFILES="$SCRIPT_DIR/dotfiles"
LINUX_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/linux"
BIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/bin"
# The repo-root dotfiles/ is the CROSS-PLATFORM half (mise config, python
# packages). $DOTFILES above is macos/dotfiles, which is macOS-only.
SHARED_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/dotfiles"

# --- Detect platform ---
OS="$(uname -s)"
case "$OS" in
    Darwin) PLATFORM="macos" ;;
    Linux)  PLATFORM="linux" ;;
    *)      echo "Unsupported OS: $OS"; exit 1 ;;
esac
echo "==> Platform: $PLATFORM"

# --- Phase 1: Packages ---
install_packages() {
    if [[ "$PLATFORM" == "macos" ]]; then
        if ! command -v brew &>/dev/null; then
            echo "==> Installing Homebrew"
            /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
            eval "$(/opt/homebrew/bin/brew shellenv)"
        fi
        echo "==> Installing packages from Brewfile"
        # No --no-lock: Homebrew dropped the Brewfile lock-file concept, and 6.x
        # exits 1 with `invalid option: --no-lock`. Under `set -e` that aborted
        # the entire run at the first phase -- no dotfiles, no keymaster, no PAM,
        # no defaults -- while looking like a package-install problem.
        HOMEBREW_NO_AUTO_UPDATE=1 brew bundle install --file="$SCRIPT_DIR/Brewfile"
    else
        # apt owns only the base system; dev tools come from mise
        # (dotfiles/mise/config.toml, already cross-platform). Keeping the two
        # lists disjoint is why the package set lives in a file rather than
        # inline here — see the header of linux/packages.txt.
        if [[ ! -f "$LINUX_DIR/packages.txt" ]]; then
            echo "ERROR: missing $LINUX_DIR/packages.txt" >&2
            exit 1
        fi
        echo "==> Installing packages (apt) from linux/packages.txt"
        local pkgs
        pkgs=$(grep -vE '^[[:space:]]*(#|$)' "$LINUX_DIR/packages.txt" | awk '{print $1}')
        sudo apt update
        # shellcheck disable=SC2086  # word splitting is intended: one package per line
        sudo apt install -y $pkgs

        # Compose provider — deliberately NOT in packages.txt, because it is the
        # one package that must not bring its Recommends. docker-compose
        # recommends docker-cli, which would put a real /usr/bin/docker on PATH
        # that talks to /var/run/docker.sock (absent on this rootless box) and
        # shadows ~/.local/share/kind-shims/docker, installed further down this
        # file. Two confusing failures for the price of one convenience.
        #
        # That shim only wins while kind-shims/env.sh has been sourced, which
        # puts it first on PATH; a shell that has not sourced it would get the
        # real docker-cli and fail against a socket that is not there. So the
        # reasoning holds either way -- keep the Recommends off.
        #
        # docker-compose over podman-compose: podman prefers it when both are
        # present, and it is the reference Compose-spec implementation, so an
        # existing docker-compose.yml runs unmodified. --no-install-recommends
        # keeps it to a single static binary depending only on libc6.
        if ! command -v docker-compose &>/dev/null; then
            echo "==> Installing compose provider (docker-compose, no recommends)"
            sudo apt install -y --no-install-recommends docker-compose
        fi

        # mise
        if ! command -v mise &>/dev/null; then
            curl https://mise.run | sh
        fi
    fi
}

# Section headings of a CLAUDE.md, normalised for comparison.
#
# `|| true` is load-bearing under `set -euo pipefail`: a grep that matches
# nothing fails the pipeline, and "this file has no sections" is a legitimate
# answer rather than an error. Without it, restore.sh would abort here.
_claude_md_sections() {
    grep -E '^#{2,3} ' "$1" 2>/dev/null | sed 's/^#\{2,3\} //' | sort || true
}

# Name the sections that differ between the tracked CLAUDE.md and the live one.
#
# The tracked copy is deliberately sanitized (the iden2-com ticket runbook is
# stripped, because this repository is public), so the two files are EXPECTED to
# differ and restore.sh must never overwrite the live one. The problem is that a
# byte count cannot tell "sanitized on purpose" from "we forgot to propagate" —
# and the second stays invisible: the OrbStack recipe sat in the local copy only,
# unnoticed, until the two were diffed by hand on 2026-08-13.
#
# So: report, never write. Naming the sections turns an invisible divergence into
# a decision someone can make.
report_claude_md_drift() {
    local tracked="$1" live="$2" only_live="" only_tracked=""
    [[ -f "$tracked" && -f "$live" ]] || return 0
    cmp -s "$tracked" "$live" && return 0

    only_live=$(comm -13 <(_claude_md_sections "$tracked") <(_claude_md_sections "$live")) || true
    only_tracked=$(comm -23 <(_claude_md_sections "$tracked") <(_claude_md_sections "$live")) || true

    local section
    if [[ -n "$only_live" ]]; then
        echo "            $(wc -l <<<"$only_live" | tr -d ' ') section(s) live-only, absent from the tracked copy:"
        while IFS= read -r section; do echo "              - $section"; done <<<"$only_live"
        echo "            sanitized on purpose, or never propagated? the tracked copy is public."
    fi
    if [[ -n "$only_tracked" ]]; then
        echo "            $(wc -l <<<"$only_tracked" | tr -d ' ') section(s) tracked but missing locally — restore.sh will NOT add them:"
        while IFS= read -r section; do echo "              - $section"; done <<<"$only_tracked"
    fi
}

# Codex config; auth lands in the macOS Keychain via cli_auth_credentials_store="auto".
# macOS only: on Linux the hardening step in place_dotfiles writes this file. Copy only
# when absent, because Codex writes its own tables (plugins, hooks, marketplaces) into the
# live file, and inventory.sh syncs live to tracked, never back.
place_codex_config() {
    local platform="$1" repo_config="$2"
    [[ "$platform" == "macos" && -f "$repo_config" ]] || return 0
    if [[ ! -e ~/.config/mise/conf.d/codex.toml ]]; then
        echo "    codex: not opted in — skipped (see dotfiles/mise/conf.d/codex.toml)"
    elif [[ ! -f ~/.codex/config.toml ]]; then
        mkdir -p ~/.codex
        cp -v "$repo_config" ~/.codex/config.toml
    elif ! cmp -s "$repo_config" ~/.codex/config.toml; then
        echo "    codex: kept the live ~/.codex/config.toml (it differs from the repo copy)"
    fi
}

# --- Phase 2: Dotfiles ---
place_dotfiles() {
    echo "==> Placing dotfiles"

    # bash
    cp -v "$DOTFILES/bash_profile" ~/.bash_profile
    cp -v "$DOTFILES/bashrc" ~/.bashrc
    mkdir -p ~/.bash
    cp -v "$DOTFILES"/bash/*.bash ~/.bash/

    # vim
    cp -v "$DOTFILES/vimrc" ~/.vimrc
    mkdir -p ~/.vim/autoload ~/.vim/colors
    cp -v "$DOTFILES/vim/autoload/plug.vim" ~/.vim/autoload/
    cp -v "$DOTFILES/vim/colors/solarized.vim" ~/.vim/colors/

    # nvim — macOS only as of 2026-08-05. The devbox uses apt's vim, so shipping
    # a lazy.nvim tree there placed ~40 KB of config for an editor that is no
    # longer installed, and every `vim` on that box now resolves to /usr/bin/vim.
    if [[ "$PLATFORM" == "macos" ]]; then
        mkdir -p ~/.config/nvim
        rsync -a "$DOTFILES/config-nvim/" ~/.config/nvim/
    fi

    # tmux (cross-platform — config has no OS-hardcoded paths)
    if [[ -d "$DOTFILES/config-tmux" ]]; then
        mkdir -p ~/.config/tmux
        cp -v "$DOTFILES/config-tmux/tmux.conf" ~/.config/tmux/tmux.conf
        # alert-bell hook posts a desktop notification via this script; the
        # hook references it by path, so it must land next to the config.
        if [[ -f "$DOTFILES/config-tmux/notify-bell.sh" ]]; then
            cp -v "$DOTFILES/config-tmux/notify-bell.sh" ~/.config/tmux/notify-bell.sh
            chmod +x ~/.config/tmux/notify-bell.sh
        fi
        # `prefix + C` capture binding writes to ~/tmp — make sure it exists.
        # mkdir -p is a no-op when it already exists. Note it is a plain
        # directory now: it used to be a symlink onto the external drive, which
        # left it dangling the moment that drive was unplugged.
        mkdir -p ~/tmp
    fi

    # kitty (macOS only — kitty on Linux uses different config paths sometimes)
    if [[ "$PLATFORM" == "macos" ]] && [[ -d "$DOTFILES/config-kitty" ]]; then
        mkdir -p ~/.config/kitty
        cp -v "$DOTFILES"/config-kitty/* ~/.config/kitty/
    fi

    # git
    mkdir -p ~/.config/git
    cp -v "$DOTFILES/config-git/ignore" ~/.config/git/
    # allowed_signers is machine-specific (Secretive key) — copy as reference,
    # but it needs regeneration on new machines (see setup-guide.md)
    [[ -f "$DOTFILES/config-git/allowed_signers" ]] && cp -v "$DOTFILES/config-git/allowed_signers" ~/.config/git/

    # npm / pnpm supply-chain cooldown.
    #
    # Two files because the two tools disagree on both the key and the unit, and
    # because only one of them is readable by a sandboxed agent: ~/.npmrc is on
    # the credentials deny list (it is where npm auth lands), while pnpm 11 keeps
    # non-auth settings in ~/.config/pnpm/config.yaml, which is not denied. See
    # the headers in both files before changing either.
    cp -v "$DOTFILES/npmrc" ~/.npmrc
    mkdir -p ~/.config/pnpm
    cp -v "$DOTFILES/pnpm/config.yaml" ~/.config/pnpm/config.yaml

    # w3m
    mkdir -p ~/.w3m
    cp -v "$DOTFILES/w3m/config" ~/.w3m/
    cp -v "$DOTFILES/w3m/keymap" ~/.w3m/

    place_codex_config "$PLATFORM" "$DOTFILES/codex/config.toml"

    # ssh config fragment for tailnet nodes (macOS side — this is the client).
    #
    # Placed as an Include fragment so ~/.ssh/config keeps its private hosts and
    # stays out of git, while the reproducible devbox/k8s entries are versioned.
    # The Include line is prepended, because ssh takes the FIRST value it finds
    # for each keyword — appending it after an existing `Host *` block would let
    # those catch-all settings win over ours.
    if [[ "$PLATFORM" == "macos" ]] && [[ -f "$DOTFILES/ssh/config.d/0x58-devbox" ]]; then
        mkdir -p ~/.ssh/config.d && chmod 700 ~/.ssh
        cp -v "$DOTFILES/ssh/config.d/0x58-devbox" ~/.ssh/config.d/0x58-devbox
        chmod 600 ~/.ssh/config.d/0x58-devbox
        touch ~/.ssh/config && chmod 600 ~/.ssh/config
        if ! grep -qE '^\s*Include\s+~?/?\.?ssh/config\.d/\*|^\s*Include\s+config\.d/\*' ~/.ssh/config; then
            echo "    adding Include line to ~/.ssh/config (backup: config.bak-0x58)"
            cp ~/.ssh/config ~/.ssh/config.bak-0x58
            printf 'Include ~/.ssh/config.d/*\n\n%s' "$(cat ~/.ssh/config)" > ~/.ssh/config.tmp
            mv ~/.ssh/config.tmp ~/.ssh/config
            chmod 600 ~/.ssh/config
        fi
    fi

    # Agent instructions on the Mac: report drift, never write.
    #
    # ~/.claude is a symlink to ~/src/claude here and IS the source of truth, so
    # the tracked copy is DOWNSTREAM of this file — flowing the other way would
    # overwrite live content with a sanitized snapshot. But downstream is exactly
    # where propagation gets forgotten, and this is the only machine where anyone
    # would notice, so the drift is worth naming on every run.
    if [[ "$PLATFORM" == "macos" ]] && [[ -f "$DOTFILES/claude/CLAUDE.md" ]] && [[ -f ~/.claude/CLAUDE.md ]]; then
        if ! cmp -s "$DOTFILES/claude/CLAUDE.md" ~/.claude/CLAUDE.md; then
            echo "    claude: ~/.claude/CLAUDE.md is the source of truth here — not written"
            report_claude_md_drift "$DOTFILES/claude/CLAUDE.md" ~/.claude/CLAUDE.md
        fi
    fi

    # Agent sandbox hardening — Linux only.
    #
    # On the Mac, Claude Code uses seatbelt and credentials live in the Keychain.
    # On a remote box both subscription refresh tokens sit in plaintext files, so
    # the sandbox is what stands between an injected agent and those tokens.
    # See linux/sandbox.md for the posture and its deliberate trade-offs.
    if [[ "$PLATFORM" == "linux" ]]; then
        # Agent instructions. Without these, Claude on a remote box runs generic —
        # no worktree rule, no commit conventions, none of the Operations Runbook.
        #
        # Linux only, and deliberately so: on the Mac ~/.claude is a symlink to
        # ~/src/claude and IS the source of truth, so writing this copy there
        # would overwrite live content with a repo snapshot.
        #
        # NOTE: the tracked copy is SANITIZED — the iden2-com ticket runbook is
        # stripped because this repository is public. Push the full version to a
        # node separately (see dev/nodes/README.md → "Private agent instructions").
        if [[ -f "$DOTFILES/claude/CLAUDE.md" ]]; then
            mkdir -p ~/.claude
            # Never clobber a fuller local copy. The tracked file is sanitized, so
            # a plain cp on a box that already received the full version silently
            # DOWNGRADES it -- the agent quietly loses the ticket runbook and only
            # a byte count would show it. Copy when absent; otherwise leave it be.
            if [[ ! -f ~/.claude/CLAUDE.md ]]; then
                cp -v "$DOTFILES/claude/CLAUDE.md" ~/.claude/CLAUDE.md
            elif ! cmp -s "$DOTFILES/claude/CLAUDE.md" ~/.claude/CLAUDE.md; then
                echo "    claude: kept existing CLAUDE.md ($(wc -c < ~/.claude/CLAUDE.md) bytes) — tracked copy is sanitized"
                report_claude_md_drift "$DOTFILES/claude/CLAUDE.md" ~/.claude/CLAUDE.md
            fi
            # Codex reads AGENTS.md where Claude reads CLAUDE.md. Symlink rather
            # than copy so the two can never drift apart on the same machine.
            mkdir -p ~/.codex
            ln -sfn ~/.claude/CLAUDE.md ~/.codex/AGENTS.md
            echo "    linked ~/.codex/AGENTS.md -> ~/.claude/CLAUDE.md"
        fi

        # Skills, slash commands and the knowledge book are tracked here and were
        # simply never placed -- a rebuilt box came back with CLAUDE.md but no
        # skills at all, which degrades quietly: the agent just never offers them.
        # ~/.claude/agents is deliberately absent; inventory.sh does not capture it
        # yet, so there is nothing to restore from (see dev/nodes/README.md).
        for _d in skills commands knowledge hooks; do
            if [[ -d "$DOTFILES/claude/$_d" ]]; then
                mkdir -p ~/.claude/"$_d"
                rsync -a "$DOTFILES/claude/$_d/" ~/.claude/"$_d"/
                echo "    claude: $_d ($(find "$DOTFILES/claude/$_d" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ') entries)"
            fi
        done
        unset _d

        # Settings: MERGE the keys this repo owns, rather than staging a copy and
        # hoping someone merges it.
        #
        # This used to land settings.0x58-sandbox.json beside the live file and
        # print a NOTE. The guard was right — a blind overwrite would drop hooks
        # and permissions Claude Code writes itself — but the consequence was that
        # settings changes NEVER applied. It swallowed a credential change on
        # 2026-08-04 and a SessionStart hook plus an allowlist removal on
        # 2026-08-05, each time silently, each time discovered only when an agent
        # hit the behaviour the change was meant to fix. A guard whose failure mode
        # is "nothing happened and nobody was told" is worse than the clobber it
        # prevents.
        #
        # So merge narrowly instead. `sandbox` and `autoMode` are wholly owned by
        # this repo and are replaced. Under `permissions` only `defaultMode` is
        # ours; under `hooks`, only OUR SessionStart entry is replaced -- matched
        # by its command path -- so hand-added hooks and every other event
        # survive. Anything else in the file is untouched by construction.
        #
        # The merge is an ALLOWLIST of keys, which means a key this repo starts
        # owning later is silently dropped until it is added here too. That is the
        # same "nothing happened and nobody was told" failure the staged copy had.
        # If you add a key to claude-settings.json, add it below in the same commit.
        if [[ -f "$LINUX_DIR/claude-settings.json" ]]; then
            mkdir -p ~/.claude
            if [[ ! -f ~/.claude/settings.json ]]; then
                cp -v "$LINUX_DIR/claude-settings.json" ~/.claude/settings.json
            else
                SETTINGS_SRC="$LINUX_DIR/claude-settings.json" python3 - <<'PY'
import json, os, shutil, sys

live_p = os.path.expanduser('~/.claude/settings.json')
repo = json.load(open(os.environ['SETTINGS_SRC']))
try:
    live = json.load(open(live_p))
except Exception as e:
    print(f"    claude: settings.json is not valid JSON ({e}) — left alone", file=sys.stderr)
    sys.exit(0)

before = json.dumps(live, sort_keys=True)
shutil.copy2(live_p, live_p + '.bak-restore')

changed = []
if live.get('sandbox') != repo.get('sandbox'):
    live['sandbox'] = repo['sandbox']
    changed.append('sandbox')

# `env` is owned here, and it exists to carry PATH. A Claude Code Bash call gets
# a non-login shell, so ~/.bashrc never runs and PATH arrives as the system
# default: /usr/local/bin:/usr/bin:/bin plus the games dirs. Neither the mise
# shims nor ~/.local/bin are in it.
#
# Measured 2026-09-14: `codex` was installed (codex-cli 0.147.0) and signed in
# (~/.codex/auth.json written minutes earlier), and every agent shell still said
# "codex: command not found". kubectl failed the same way in the same session.
# The symptom points at auth or at the install; the cause is neither, which is
# what makes this worth a tracked key rather than a note.
#
# A full replacement PATH, not a prefix: Claude Code sets these verbatim, so the
# system entries have to be spelled out or they are lost.
if repo.get('env') is not None and live.get('env') != repo['env']:
    live['env'] = repo['env']
    changed.append('env')

# `autoMode` is wholly owned by this repo, like `sandbox`, so it is replaced
# rather than merged. Claude Code never writes this key itself.
if repo.get('autoMode') is not None and live.get('autoMode') != repo['autoMode']:
    live['autoMode'] = repo['autoMode']
    changed.append('autoMode')

# `remoteControlAtStartup` is owned here and replaced. This box runs agents
# unattended and the human steers them from a phone, so a session that starts
# without Remote Control is unreachable until somebody opens a terminal.
#
# Claude Code writes this key itself when you toggle Remote Control in /config.
# The replace is deliberate: turning it off for one session still works, and the
# devbox answer goes back to on at the next restore. It was never in this file
# before, so no restore run ever put it back, and new sessions started detached.
if repo.get('remoteControlAtStartup') is not None and \
        live.get('remoteControlAtStartup') != repo['remoteControlAtStartup']:
    live['remoteControlAtStartup'] = repo['remoteControlAtStartup']
    changed.append('remoteControlAtStartup')

# Under `pluginConfigs` we own ONLY the entries this file names. `/plugin` writes
# sibling entries for other plugins, so replacing the block wholesale would
# discard them -- the same class of bug as `permissions.defaultMode` below.
#
# `claude-md-and-agents-md` loads a repo's AGENTS.md alongside its CLAUDE.md.
# Measured 2026-09-19: the default reads AGENTS.md only when no CLAUDE.md sits at
# or above the working directory, so a repo carrying both left its AGENTS.md
# unread. A user-level ~/.claude/AGENTS.md is never read, at any setting.
for plugin, cfg in repo.get('pluginConfigs', {}).items():
    if live.get('pluginConfigs', {}).get(plugin) != cfg:
        live.setdefault('pluginConfigs', {})[plugin] = cfg
        changed.append(f'pluginConfigs.{plugin}')

# Under `permissions` we own ONLY defaultMode. `allow`/`deny`/`ask` accumulate
# entries Claude Code writes as the human answers prompts, and replacing the
# block wholesale would silently discard them -- the same class of bug the
# staged-copy approach had, one level down.
repo_mode = repo.get('permissions', {}).get('defaultMode')
if repo_mode and live.get('permissions', {}).get('defaultMode') != repo_mode:
    live.setdefault('permissions', {})['defaultMode'] = repo_mode
    changed.append('permissions.defaultMode')

# Replace only the entries whose commands we install; leave every other hook
# alone. Iterates EVERY event the repo declares rather than SessionStart alone:
# the old form was hardcoded to SessionStart, so adding a PostToolUse hook to
# claude-settings.json would have been read from the repo and silently dropped
# here -- a fresh instance of the exact bug this merge was written to fix.
for event, repo_entries in repo.get('hooks', {}).items():
    ours = {h['hooks'][0]['command'] for h in repo_entries if h.get('hooks')}
    if not ours:
        continue
    kept = [h for h in live.get('hooks', {}).get(event, [])
            if not (h.get('hooks') and h['hooks'][0].get('command') in ours)]
    merged = kept + repo_entries
    if live.get('hooks', {}).get(event) != merged:
        live.setdefault('hooks', {})[event] = merged
        changed.append(f'hooks.{event}')

if json.dumps(live, sort_keys=True) == before:
    print('    claude: settings already in sync')
else:
    with open(live_p, 'w') as fh:
        json.dump(live, fh, indent=2)
        fh.write('\n')
    print(f"    claude: settings merged ({', '.join(changed)}) — backup at settings.json.bak-restore")
PY
            fi
        fi
        # Codex hardening goes into the REAL config, not a profile. A profile has
        # to be selected (`-p devbox`), which we did via a shell alias — and
        # aliases exist only in interactive shells, so Claude Code's Bash tool
        # and any script got the unhardened defaults while the config looked
        # hardened. Defaults belong in the config file.
        #
        # Prepended: the shared config ends in [projects."..."] tables, and bare
        # keys after a table header belong to that table.
        #
        # Three cases, because restore.sh must be safely RE-runnable. Codex writes
        # its own tables into this file — marketplaces, memories, plugins, hooks —
        # so regenerating it from the repo copy on a live box would destroy them.
        if [[ -f "$LINUX_DIR/codex-hardening.toml" ]]; then
            mkdir -p ~/.codex
            if [[ ! -f ~/.codex/config.toml ]]; then
                # Fresh node: hardening + the shared config from the repo.
                cat "$LINUX_DIR/codex-hardening.toml" "$DOTFILES/codex/config.toml" > ~/.codex/config.toml
                echo "    codex: hardened config written (sandbox_mode + network_access=false)"
            elif grep -q '^sandbox_mode' ~/.codex/config.toml; then
                echo "    codex: config already hardened — left alone"
            else
                # Re-run on a live box: prepend to what is actually on disk, so
                # everything Codex wrote for itself survives.
                cp ~/.codex/config.toml ~/.codex/config.toml.bak-0x58
                cat "$LINUX_DIR/codex-hardening.toml" ~/.codex/config.toml.bak-0x58 > ~/.codex/config.toml
                echo "    codex: hardening prepended to existing config (backup: config.toml.bak-0x58)"
            fi
        fi

        # Git identity comes from the directory, on both machines: see
        # setup_git_identity. There is no global email on purpose.
        #
        # commit.gpgsign is deliberately NOT enabled. Signing needs the forwarded
        # SSH agent, and the agent socket is AF_UNIX — which Claude Code's sandbox
        # refuses at socket(). Forcing it would make every agent commit fail hard
        # rather than merely be unsigned. Sign from your own shell with `git -S`.
        git config --global --get user.name  >/dev/null 2>&1 || git config --global user.name  "arbeitandy"

        # SSH-based commit signing through the FORWARDED agent, so the private key
        # never reaches this machine. All three repos enforce required_signatures
        # via rulesets, so unsigned commits simply cannot land on main.
        #
        # A devbox-local signing key was considered and rejected: ~/.ssh and
        # ~/.gnupg are in the sandbox's denyRead, so an agent could not read it
        # anyway — and putting one somewhere readable would let any agent-run
        # command exfiltrate it, which destroys the only thing a signature proves.
        # On Linux the shared value is not merely wrong, it is unusable. The Mac
        # stores `key::<pubkey>`, which names a key held by an AGENT — correct
        # there, because Secretive keeps it in the Secure Enclave and there is no
        # file to point at. The devbox is the mirror image: a key on disk and no
        # agent. Given `key::` it fails with "Couldn't find key in agent?" no
        # matter which key is named, so it must point at a PATH instead.
        #
        # This supersedes the rejection above: the box now has its own signing
        # key, registered on GitHub, so it signs without the Mac. ~/.ssh stays in
        # the sandbox's denyRead, which is what kept the original objection --
        # that any agent-run command could exfiltrate it -- from applying.
        #
        # Since the sealed agent (linux/ssh-agent), the box holds only the PUBLIC
        # halves. user.signingkey names a .pub file, which makes ssh-keygen sign
        # through the agent, and gpg.ssh.program points ssh-keygen at the agent's
        # socket, because agent shells here export no SSH_AUTH_SOCK.
        if [[ "$PLATFORM" == "linux" && -f ~/.ssh/devbox_agent.pub ]]; then
            # TWO keys, one per GitHub account, and pairing them wrong is silent.
            # GitHub resolves a signature by commit email -> account -> THAT
            # account's signing keys, so the key must belong to the account that
            # owns the email, not merely to you:
            #
            #   global default  andy@pezware.com -> achtungandy -> devbox_agent_personal
            #   ~/src/iden2/    andy@iden2.com   -> arbeitandy  -> devbox_agent   (below)
            #
            # This line named devbox_agent until 2026-08-04, which signed every
            # public-repo commit with the WORK account's key. Nothing failed: the
            # push succeeded, `git log %G?` said G, and GitHub alone reported
            # `unknown_key` on the PR. Falls back to devbox_agent when the personal
            # key is absent, which is worse but still signs.
            if [[ -f ~/.ssh/devbox_agent_personal.pub ]]; then
                git config --global user.signingkey ~/.ssh/devbox_agent_personal.pub
                echo "    git: signing with the PERSONAL devbox key (achtungandy owns andy@pezware.com)"
            else
                git config --global user.signingkey ~/.ssh/devbox_agent.pub
                echo "    git: signing with the work devbox key (no personal key present)"
            fi
            git config --global gpg.ssh.program ~/.local/bin/devbox-ssh-keygen

            # ssh only offers DEFAULT identity names (id_ed25519, id_rsa, ...).
            # devbox_agent is not one, so without this GitHub answers "Permission
            # denied (publickey)" while the key is present, valid and registered --
            # and `git push` fails for something that looks like a key problem but
            # is really a name problem. IdentitiesOnly stops ssh walking every key
            # first and tripping MaxAuthTries. IdentityFile names the .pub, and
            # IdentityAgent the sealed agent, so ssh signs the auth challenge
            # through the socket. Signing does NOT need this block; only auth does.
            if grep -qsx "    IdentityFile ~/.ssh/devbox_agent" ~/.ssh/config; then
                # A block from before the sealed agent names the private key file,
                # which linux/ssh-agent/install deletes. Re-point it in place.
                sed -i 's#^    IdentityFile ~/.ssh/devbox_agent$#    IdentityFile ~/.ssh/devbox_agent.pub\n    IdentityAgent /run/ssh-agent-%u/agent.sock#' ~/.ssh/config
                echo "    ssh: github.com re-pointed at the sealed agent"
            elif ! grep -qs "IdentityFile ~/.ssh/devbox_agent.pub" ~/.ssh/config; then
                umask 077
                cat >> ~/.ssh/config <<'SSHCFG'

Host github.com
    User git
    IdentityFile ~/.ssh/devbox_agent.pub
    IdentityAgent /run/ssh-agent-%u/agent.sock
    IdentitiesOnly yes
SSHCFG
                chmod 600 ~/.ssh/config
                echo "    ssh: github.com pinned to the devbox key in the sealed agent"
            fi

            # gh reads config.yml from this directory. The sandbox masks hosts.yml
            # inside it, and masking a file under a MISSING parent leaves the parent
            # as a FILE -- after which every gh call dies with "not a directory",
            # which reads like a corrupt install rather than a sandbox artifact.
            mkdir -p ~/.config/gh
        elif [[ -f "$DOTFILES/config-git/personal" ]]; then
            git config --global user.signingkey "$(sed -n 's/^[[:space:]]*signingkey = //p' "$DOTFILES/config-git/personal")"
        fi
        git config --global gpg.format ssh
        git config --global gpg.ssh.allowedSignersFile ~/.config/git/allowed_signers

        # allowed_signers governs LOCAL verification only, independently of what
        # GitHub accepts. sign-push refuses to push unless `git log %G?` reports
        # G, so a correct signing key with a stale signers file still blocks the
        # workflow -- and the copied file lists only the Mac's keys.
        # Map each key to the ONE email whose account owns it. This used to add
        # devbox_agent under both addresses, which is why the crossed-key bug above
        # survived: a cross-mapped signers file makes `%G?` report G for a signature
        # GitHub will reject, so the local check agreed with nothing. Over-permissive
        # here does not merely fail to catch the error, it manufactures confidence.
        if [[ "$PLATFORM" == "linux" ]]; then
            mkdir -p ~/.config/git
            _add_signer() {   # $1 = email, $2 = pubkey path
                [[ -f "$2" ]] || return 0
                local _k; _k=$(awk '{print $2}' "$2")
                grep -qF "$1 " <(grep -F "$_k" ~/.config/git/allowed_signers 2>/dev/null) && return 0
                printf '%s %s\n' "$1" "$(cat "$2")" >> ~/.config/git/allowed_signers
                echo "    git: allowed_signers += $1 -> $(basename "$2")"
            }
            _add_signer andy@pezware.com ~/.ssh/devbox_agent_personal.pub
            _add_signer andy@iden2.com   ~/.ssh/devbox_agent.pub
            # Pre-2026-08-04 files cross-map devbox_agent onto andy@pezware.com.
            # Leave it: removing a signer can only turn a G into an N, and the
            # authoritative check is GitHub's, asserted in devbox-smoketest.
            unset -f _add_signer
        fi
        # gh wrapper: selects the fine-grained PAT matching the repo's owner.
        # Installed as ~/.local/bin/gh, which is ahead of the mise shim on PATH.
        # It reads ~/.config/0x58/credentials.env, which agents can read too. An
        # earlier version of this comment claimed excludedCommands let gh escape
        # the sandbox and read a file agents could not -- measured false: the
        # credentials deny applied anyway and gh could not run at all. Access is
        # granted explicitly now, and scoping is what bounds the damage.
        if [[ -f "$LINUX_DIR/gh-token-wrapper" ]]; then
            mkdir -p ~/.local/bin
            install -m 755 "$LINUX_DIR/gh-token-wrapper" ~/.local/bin/gh
            echo "    gh: token-selecting wrapper installed to ~/.local/bin/gh"
        fi

        # SessionStart hook: states the box's divergences before an agent can be
        # wrong about them. Wired in claude-settings.json, which names this
        # absolute path -- settings.json does not expand ~ in hook commands.
        #
        # This exists because the devbox-workflow skill was present, current, and
        # still did not fire on 2026-08-05: an agent read gh's own "run gh auth
        # login" and believed it. Skills are elected by the model; a hook is run
        # by the harness, which is the difference that matters for facts needed
        # before the model knows it needs them.
        if [[ -f "$LINUX_DIR/devbox-session-context" ]]; then
            mkdir -p ~/.local/bin
            install -m 755 "$LINUX_DIR/devbox-session-context" ~/.local/bin/devbox-session-context
            echo "    claude: SessionStart context hook installed"
        fi

        # Environment drift tooling.
        #
        # The repo is declarative -- apt in packages.txt, runtimes in mise's
        # config, agent config in claude-settings.json -- but none of those
        # cover a config edited IN PLACE to get unblocked. On 2026-08-07 that
        # was ~/.config/containers/registries.conf: one line, load-bearing, on
        # one disk, in no repo, for hours. A rebuild in that window would have
        # resurrected a problem whose error text points at credentials.
        #
        # devbox-drift reports what no longer matches the repo; devbox-capture
        # makes recording a fix cheap enough to do mid-incident, which is the
        # only moment the reason is still known.
        for _s in devbox-drift devbox-capture devbox-record-install devbox-inbox devbox-inbox-hook devbox-worktree-rm; do
            if [[ -f "$LINUX_DIR/$_s" ]]; then
                mkdir -p ~/.local/bin
                install -m 755 "$LINUX_DIR/$_s" ~/.local/bin/"$_s"
            fi
        done
        unset _s
        echo "    devbox: drift/capture tooling installed (run devbox-drift)"

        # kind shims. Until now these existed only as something an agent rebuilt
        # by hand in $TMPDIR every session, which meant a reboot deleted the
        # ability to drive kind at all -- and the comment further up this file,
        # about not shadowing "the podman shim agents are told to use", was
        # load-bearing documentation for a file nothing created.
        #
        # `docker` is a SYMLINK to `podman`, not a second copy: both names need
        # identical forwarding, and two files that must stay in sync eventually
        # do not. ~/.local/share, not ~/.cache: these cannot be deleted without
        # loss, which is the distinction that cost three sessions a rediscovery.
        if [[ -d "$LINUX_DIR/kind-shims" ]]; then
            mkdir -p ~/.local/share/kind-shims
            install -m 755 "$LINUX_DIR/kind-shims/podman" ~/.local/share/kind-shims/podman
            ln -sf podman ~/.local/share/kind-shims/docker
            install -m 644 "$LINUX_DIR/kind-shims/env.sh" ~/.local/share/kind-shims/env.sh
            echo "    devbox: kind shims installed (. ~/.local/share/kind-shims/env.sh)"
        fi

        # Rootless podman registry search path. Without it podman cannot resolve
        # a short image name, and the failure reads as a credentials error --
        # see the header of the file itself for the full story.
        if [[ -f "$LINUX_DIR/containers-registries.conf" ]]; then
            mkdir -p ~/.config/containers
            cp -v "$LINUX_DIR/containers-registries.conf" ~/.config/containers/registries.conf
        fi

        # Go toolchain defaults. `go` reads this file itself on every run, and
        # that is the whole reason it lives here rather than in ~/.bashrc: agent
        # Bash calls source a shell snapshot that exports PATH and nothing else,
        # so a shell export cannot reach them. Without the -buildvcs=false it
        # carries, `go build` fails in every worktree under ~/src -- see the
        # header of the file for the mechanism.
        if [[ -f "$LINUX_DIR/go-env" ]]; then
            mkdir -p ~/.config/go
            cp -v "$LINUX_DIR/go-env" ~/.config/go/env
        fi

        # Stamp the apt baseline once, so drift reports packages someone chose
        # rather than the several hundred a Debian base install ships with.
        if [[ ! -f ~/.config/0x58/apt-baseline ]] && command -v apt-mark >/dev/null 2>&1; then
            mkdir -p ~/.config/0x58
            apt-mark showmanual 2>/dev/null | sort -u > ~/.config/0x58/apt-baseline
            echo "    devbox: apt baseline stamped ($(wc -l < ~/.config/0x58/apt-baseline) packages)"
        fi

        # systemd user unit for the Codex broker.
        #
        # Installed but NOT enabled: which workspaces get a broker is a per-machine
        # choice, and enabling an instance for a repo that is not cloned would just
        # fail on every boot. See dev/nodes/README.md for the enable step, which
        # also needs lingering.
        if [[ -f "$LINUX_DIR/codex-broker@.service" ]]; then
            mkdir -p ~/.config/systemd/user
            cp -v "$LINUX_DIR/codex-broker@.service" ~/.config/systemd/user/
            systemctl --user daemon-reload 2>/dev/null || true
        fi

        # Rootless podman's Docker-compatible API socket, for testcontainers.
        #
        # Enabled here, unlike the broker above, because it is not per-repo: it is
        # either wanted on this box or podman is not installed. Ships with podman,
        # so no unit file of ours to copy.
        #
        # --now needs a user bus, which a non-login shell does not have; the
        # XDG_RUNTIME_DIR fallback in bash/linux.bash is what makes this work when restore.sh
        # runs from the per-boot tmux session. Lingering must already be on or the
        # socket dies at logout and tests fail only when nobody is attached — see
        # dev/nodes/README.md.
        # Lingering first, and enabled rather than merely warned about. It lives in
        # /var/lib/systemd/linger on the ROOT disk, so every rebuild loses it while
        # ~/src survives on the volume -- the box looks fully restored and the user
        # manager still exits at logout. Everything user-scoped then dies with it:
        # podman.socket, and the per-boot tmux session. The symptom is horrible to
        # chase, because it only appears once nobody is attached.
        if ! loginctl show-user "$USER" -p Linger --value 2>/dev/null | grep -q yes; then
            if sudo -n true 2>/dev/null || [[ -t 0 ]]; then
                sudo loginctl enable-linger "$USER" && echo "    systemd: lingering enabled (user units survive logout)"
            else
                echo "    systemd: WARNING lingering off and no sudo — run 'sudo loginctl enable-linger $USER'" >&2
            fi
        fi

        if command -v podman >/dev/null 2>&1; then
            if systemctl --user enable --now podman.socket 2>/dev/null; then
                echo "    podman: API socket enabled for testcontainers (humans/CI only)"
            else
                echo "    podman: socket NOT enabled — no user bus; run 'systemctl --user enable --now podman.socket' from a login shell" >&2
            fi
        fi
    fi

    # kube (README + exec-based GKE/EKS configs; kind regenerated via kube-setup-* commands)
    if [[ -d "$DOTFILES/kube" ]]; then
        mkdir -p ~/.kube/configs
        [[ -f "$DOTFILES/kube/README.md" ]] && cp -v "$DOTFILES/kube/README.md" ~/.kube/README.md
        # macOS only. Everything tracked here authenticates through an exec
        # plugin -- gke-gcloud-auth-plugin for GKE, `aws eks get-token` for EKS --
        # and neither plugin is installed on the devbox, nor meant to be: that
        # box reaches Kubernetes through kind, locally. Copying these there
        # produced contexts that could not work in principle. Not "needs a
        # login", which at least tells you what to do, but "no such binary",
        # discovered only when you finally run a command against a cluster the
        # prompt has been claiming for weeks. See sync_kind_contexts for what
        # the devbox gets instead.
        if [[ "$PLATFORM" == "macos" && -d "$DOTFILES/kube/configs" ]]; then
            for d in "$DOTFILES/kube/configs"/*/; do
                [[ -d "$d" ]] || continue
                name=$(basename "$d")
                mkdir -p ~/.kube/configs/"$name"
                cp -v "$d/config" ~/.kube/configs/"$name/config"
            done
        fi
    fi
}

# --- Phase 3e: the devbox's own clusters ---
# Its clusters are the ones kind creates on it; nothing else is reachable from
# there. Until now restore.sh installed the Mac's GKE configs on it and imported
# nothing, so `kube-list` offered two clusters it cannot authenticate to and
# omitted the one real cluster -- iden2-dev -- that had been running all along.
#
# Re-running is also the repair for a rebuilt cluster: `kind export kubeconfig`
# rewrites the CA and the port, which is exactly what goes stale after a
# delete/create cycle and produces "TLS verify failed" out of nowhere.
sync_kind_contexts() {
    if [[ "$PLATFORM" != "linux" ]]; then return; fi
    [[ -f "$DOTFILES/bash/kubectl-context.bash" ]] || return

    echo "==> Importing local kind clusters"
    (
        # The module is written for an interactive shell, not for `set -euo`.
        # Blanking both pane variables keeps this converge step from creating or
        # rewriting the overlay of whatever pane restore.sh happens to run in --
        # a sweep should not silently change the context under the operator.
        set +eu
        # shellcheck disable=SC2034  # both are read by the module sourced below
        KITTY_WINDOW_ID="" TMUX_PANE=""
        # shellcheck disable=SC1090
        source "$DOTFILES/bash/kubectl-context.bash" >/dev/null 2>&1

        # kind writes "using podman due to KIND_EXPERIMENTAL_PROVIDER" to stderr,
        # so stdout is just the cluster names.
        clusters=$(_kube_kind get clusters 2>/dev/null)
        if [[ -z "$clusters" ]]; then
            echo "    no kind clusters found (is podman running? systemctl --user status podman.socket)"
            exit 0
        fi
        for c in $clusters; do
            if kube-setup-kind "$c" >/dev/null 2>&1; then
                echo "    imported: kind-$c"
            else
                echo "    WARNING could not import kind cluster '$c'" >&2
            fi
        done
    )
}

# --- Phase 3: Dev tools ---
# Extensions that failed to install, collected here so the end of the run can
# name them. File scope, and initialised, because `set -u` makes an unset
# variable fatal the first time setup_dev_tools appends to it.
GH_EXT_FAILED=""

setup_dev_tools() {
    echo "==> Setting up dev tools"

    # Source bashrc to get mise, PATH, etc.
    set +u  # bashrc may reference unset vars
    source ~/.bashrc 2>/dev/null || true
    set -u

    # mise trust state lives under ~/.local/state on the ROOT disk, so a rebuild
    # loses it while the repos themselves survive on the volume. Every mise tool in
    # an untrusted repo then fails -- not one tool, all of them -- and mise reports
    # it as "error parsing config file", with the real reason on the NEXT line. The
    # headline blames TOML syntax for what is actually a trust prompt, which sends
    # you debugging a file that is perfectly valid.
    if command -v mise &>/dev/null; then
        for _cfg in ~/.config/mise/config.toml ~/src/*/*/.mise.toml ~/src/*/*/mise.toml; do
            [[ -f "$_cfg" ]] && mise trust "$_cfg" &>/dev/null && echo "    mise: trusted ${_cfg/#$HOME/\~}"
        done
        unset _cfg
    fi

    # mkcert root CA into the SYSTEM trust store — Linux only.
    #
    # Without it, anything on this box speaking HTTPS to *.dev.iden2.app fails
    # with `x509: certificate signed by unknown authority`. That cost three
    # separate investigations on 2026-08-07: an e2e run where 24 tests failed on
    # a single https hop, a TNAS CrashLoop, and a chart missing its CA volume.
    # The message names TLS while the cause is trust, so it reads as a service
    # fault every time.
    #
    # This is a ROOT CA, installed once -- not a per-run cert. `task
    # certs:generate` and CI both mint fresh LEAF certs on every round, and
    # every one of them chains to this same root, so they are trusted without
    # further action. Measured on the devbox: root serial CE2B0827 dated
    # 2026-08-04, leaf serial 48A34BCD regenerated 2026-08-06, `openssl verify
    # -CAfile root leaf` => OK. mkcert only mints a NEW root when CAROOT is
    # empty; otherwise it reuses. CI reinstalls every run purely because a
    # runner starts with an empty trust store.
    #
    # `mkcert -install` without sudo reaches only the NSS (browser) store, which
    # no Go binary consults. Go on Linux reads /etc/ssl/certs/ca-certificates.crt,
    # and writing there needs root. The Claude Code sandbox denies sudo to
    # AGENTS; it does not deny it to this script, which the human runs and which
    # already sudo-installs docker-compose above.
    #
    # SSL_CERT_FILE is the per-process workaround and deliberately not the fix:
    # it must be remembered at every call site, and it makes the box diverge
    # from CI -- the exact class of difference behind all three hunts above.
    # ci-tests-kind.yml does what follows, naming "Go test binaries" as the
    # beneficiary.
    #
    # Two gotchas, both inherited from that CI step:
    #   - CAROOT must be passed EXPLICITLY. Under sudo HOME=/root, so mkcert
    #     would mint a SECOND root there and install THAT one, leaving the certs
    #     actually in use untrusted -- with no error.
    #   - `mise which mkcert`, not the shim: sudo resets PATH.
    if [[ "$PLATFORM" == "linux" ]] && command -v mkcert &>/dev/null; then
        _caroot="$(mkcert -CAROOT)"
        if [[ -f "$_caroot/rootCA.pem" ]]; then
            # Compare FINGERPRINTS, not mere presence. If CAROOT is ever wiped
            # (rebuild, or someone clearing ~/.local/share/mkcert) mkcert mints a
            # new root, and because it names the installed file by serial the
            # stale one would sit trusted beside it forever while new leaves went
            # untrusted. Existence alone cannot see that.
            _want="$(openssl x509 -in "$_caroot/rootCA.pem" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)"
            _have=""
            for _c in /usr/local/share/ca-certificates/mkcert_development_CA_*.crt; do
                [[ -f "$_c" ]] || continue
                _fp="$(openssl x509 -in "$_c" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)"
                [[ "$_fp" == "$_want" ]] && _have="$_c"
            done
            if [[ -n "$_have" ]]; then
                echo "    mkcert: root CA already trusted system-wide"
            else
                _mkcert="$(mise which mkcert 2>/dev/null || command -v mkcert)"
                echo "==> Installing mkcert root CA into the system trust store (sudo)"
                if sudo CAROOT="$_caroot" "$_mkcert" -install; then
                    echo "    mkcert: system trust store updated from $_caroot"
                else
                    echo "    WARNING: mkcert -install failed — HTTPS to *.dev.iden2.app will keep" >&2
                    echo "             failing with x509 'unknown authority' until it succeeds." >&2
                fi
                unset _mkcert
            fi
            unset _want _have _c _fp
        fi
        unset _caroot
    fi

    # /tmp off tmpfs — Linux only.
    #
    # Debian 13 mounts /tmp as tmpfs at 50% of RAM (measured here: 2007984k on a
    # 3.9 GB box). tmpfs is RAM, so every byte written to /tmp is a byte the
    # workload cannot have -- on a 2 vCPU / 3.9 GB machine already running kind,
    # that is the scarcest resource on the box.
    #
    # It is not theoretical: on 2026-08-07 an agent building a 1688 MB image
    # bundle filled /tmp and died with ENOSPC, and Claude Code's own scratchpad
    # lives at /tmp/claude-<uid>, so ordinary agent work competes for the same
    # 2 GB. Root has 35 G free; this trades RAM pressure for disk that is idle.
    #
    # Masking rather than resizing: growing the tmpfs makes the RAM problem
    # worse, and shrinking it makes ENOSPC arrive sooner. CLAUDE_CODE_TMPDIR was
    # considered and rejected -- it is not a documented setting, so it would be
    # a guess dressed as a fix.
    #
    # Deliberately does NOT unmount /tmp live. Processes hold open files there
    # (agent sockets, the scratchpad), and pulling it out from under them trades
    # a slow leak for an immediate outage. The mask takes effect on next boot.
    if [[ "$PLATFORM" == "linux" ]]; then
        if [[ "$(findmnt -no FSTYPE /tmp 2>/dev/null)" == "tmpfs" ]]; then
            if systemctl is-enabled tmp.mount 2>/dev/null | grep -q masked; then
                echo "    /tmp: tmp.mount already masked — reboot to move /tmp onto disk"
            else
                echo "==> Masking tmp.mount so /tmp lands on disk, not RAM (sudo)"
                if sudo systemctl mask tmp.mount; then
                    echo "    /tmp: masked. REBOOT REQUIRED — until then /tmp is still a"
                    echo "          $(df -h /tmp | awk 'NR==2{print $2}') tmpfs and large writes still cost RAM."
                else
                    echo "    WARNING: could not mask tmp.mount; /tmp stays RAM-backed" >&2
                fi
            fi
        else
            echo "    /tmp: on disk already ($(findmnt -no FSTYPE /tmp 2>/dev/null))"
        fi
    fi

    # Cap the journal. Same class of problem as tmp.mount above -- a default
    # sized by the disk rather than by what this box needs -- and the reason it
    # lives here rather than in a cleanup timer is in the drop-in's header.
    #
    # `sudo -n true || [[ -t 0 ]]` mirrors the lingering check above: an
    # unattended restore must not block on a password prompt nobody can answer.
    # Skipping prints the command instead, so the box reports the gap.
    if [[ "$PLATFORM" == "linux" && -f "$LINUX_DIR/journald-devbox.conf" ]]; then
        local _jd=/etc/systemd/journald.conf.d/10-devbox.conf
        if sudo -n true 2>/dev/null || [[ -t 0 ]]; then
            if sudo install -D -m 644 "$LINUX_DIR/journald-devbox.conf" "$_jd"; then
                # Restart, not daemon-reload: journald re-reads its config only
                # on restart, and the running journal keeps its old cap until
                # then. Safe live -- clients block on the socket and drain after.
                sudo systemctl restart systemd-journald 2>/dev/null || true
                echo "    journald: capped at $(awk -F= '/^SystemMaxUse/{print $2}' "$LINUX_DIR/journald-devbox.conf") (now $(journalctl --disk-usage 2>/dev/null | grep -o '[0-9.]*[MG] ' | head -1))"
            else
                echo "    WARNING: could not write $_jd; journal stays uncapped" >&2
            fi
        else
            echo "    journald: NOT capped — no sudo. Run:" >&2
            echo "             sudo install -D -m 644 $LINUX_DIR/journald-devbox.conf $_jd" >&2
            echo "             sudo systemctl restart systemd-journald" >&2
        fi
    fi

    # nvim plugins (lazy.nvim auto-bootstraps on first launch). macOS only —
    # printing this on the devbox would advertise an editor that is not there.
    if [[ "$PLATFORM" == "macos" ]]; then
        echo "    nvim: run 'nvim' once to install plugins via lazy.nvim"
    fi

    # tmux: clone tpm so resurrect/continuum (and any future plugins) can be installed.
    # Config lives at ~/.config/tmux/tmux.conf, so TPM installs plugins to
    # ~/.config/tmux/plugins/ — keep tpm itself there too (the `run` line in
    # tmux.conf points at this path). Cloning to ~/.tmux/plugins splits the
    # plugin dir and silently breaks loading.
    # User installs the plugins from inside tmux via  prefix + I.
    if [[ ! -d ~/.config/tmux/plugins/tpm ]]; then
        echo "    tmux: cloning tpm (run 'prefix + I' inside tmux to install plugins)"
        git clone --depth 1 https://github.com/tmux-plugins/tpm ~/.config/tmux/plugins/tpm
    fi

    # vim plugins
    if command -v vim &>/dev/null && [[ -f ~/.vim/autoload/plug.vim ]]; then
        echo "    vim: installing plugins"
        # --sync and </dev/null are both load-bearing:
        #   --sync      vim-plug installs ASYNCHRONOUSLY by default, so a bare
        #               +qall fires while jobs are still running and vim asks
        #               "Press ENTER" rather than exiting.
        #   </dev/null  with a TTY attached vim renders its UI and waits for a
        #               keypress. Detaching stdin is what stops restore.sh
        #               needing a manual `q` every single run.
        # Measured 2026-08-07: neither form hangs headless (both return in <25s
        # with all 5 plugins installed), so the annoyance was purely the TTY
        # path -- which is the only path a human ever runs restore.sh on.
        vim +'PlugInstall --sync' +qa </dev/null >/dev/null 2>&1 || true
    fi

    # npm globals
    if [[ -f "$SCRIPT_DIR/npm-globals.txt" ]] && command -v npm &>/dev/null; then
        echo "    npm: installing globals"
        xargs npm install -g < "$SCRIPT_DIR/npm-globals.txt" 2>/dev/null || true
    fi

    # gh extensions
    #
    # mise owns the gh BINARY; gh owns its EXTENSIONS, in the user data directory
    # (~/.local/share/gh/extensions/). Nothing bridged the two, so a rebuilt box
    # came back with gh and no extensions -- and it degrades quietly, exactly like
    # the missing skills did: `gh stack` simply reports an unknown command.
    #
    # The subshell cd is load-bearing on the devbox. `gh extension install` has no
    # --repo flag, so ~/.local/bin/gh picks its token from the origin remote of the
    # WORKING DIRECTORY. Run from $HOME it selects none, and gh then advises
    # `gh auth login` -- advice that is wrong on that box and that the wrapper does
    # not correct, because `extension` sits in its quiet list. Run from this
    # checkout the owner resolves to pezware and a token is handed over.
    if [[ -f "$SCRIPT_DIR/gh-extensions.txt" ]] && command -v gh &>/dev/null; then
        # Ask once. One API call per extension would rate-limit for no gain.
        _gh_have=$(gh extension list 2>/dev/null | awk -F'\t' '{print $2}') || true
        while read -r _ext || [[ -n "$_ext" ]]; do
            [[ -z "$_ext" || "$_ext" == \#* ]] && continue
            if grep -Fxq "$_ext" <<<"$_gh_have"; then
                echo "    gh: $_ext present"
                continue
            fi
            # Warn and continue -- neither abort nor swallow.
            #
            # `set -e` would abort here and strand every phase below (PAM, kube
            # contexts, keymaster) over one unreachable download, on a script that
            # is re-run on WORKING machines. A bare `|| true` is the other extreme,
            # and that is exactly how the missing skills stayed invisible: the run
            # looked clean. So a failure is named twice -- here, and again at the
            # end of the run, where a human is still reading.
            if ! (cd "$SCRIPT_DIR" && gh extension install "$_ext"); then
                echo "    gh: FAILED $_ext" >&2
                GH_EXT_FAILED+="$_ext "
            fi
        done < "$SCRIPT_DIR/gh-extensions.txt"
        unset _ext _gh_have
    fi
}

# --- Phase 3c: keymaster (Touch ID-gated keychain CLI) ---
# Compiled from source rather than shipped as a binary: it is a credential tool,
# so the thing on PATH should be reproducible from what is in this repo. See
# macos/keymaster/README.md.
setup_keymaster() {
    if [[ "$PLATFORM" != "macos" ]]; then return; fi
    local src="$SCRIPT_DIR/keymaster/keymaster.swift"
    [[ -f "$src" ]] || return
    if ! command -v swiftc &>/dev/null; then
        echo "==> keymaster: skipped (no swiftc — run: xcode-select --install)"
        return
    fi
    mkdir -p ~/.local/bin
    # Build to a temp path in the same directory, then rename. Compiling straight
    # to the destination would risk clobbering a working keymaster if the link
    # step dies partway (disk full, interrupt) -- and this is the tool that reads
    # your credentials, so "no binary" is a worse outcome than "old binary".
    local tmp=~/.local/bin/.keymaster.$$
    if swiftc -O "$src" -o "$tmp" 2>/dev/null; then
        mv -f "$tmp" ~/.local/bin/keymaster
        echo "    keymaster: built and installed to ~/.local/bin/keymaster"
    else
        rm -f "$tmp"
        echo "    keymaster: BUILD FAILED (existing binary left untouched)"
    fi
}

# --- Phase 3d: remove state left by retired setups ---
# restore.sh is re-run on working machines, so it has to converge them onto the
# current design, not just add to it. A machine provisioned before 2026-08-09
# still has the external-drive mounter, which is not removed by simply not
# installing it any more.
prune_retired_state() {
    # Runs on BOTH platforms now. It used to return early on Linux while
    # place_dotfiles installed kube configs on both -- so the devbox sat inside
    # the blast radius of every install and outside the blast radius of every
    # cleanup. That asymmetry is the whole reason it accumulated two unusable
    # GKE contexts and 23 overlays pinned to `orbstack`, a context retired
    # before that box had ever run a container. Cleanup narrower than the
    # install it corrects will always leave orphans somewhere.
    #
    # Every path below is spelled "$HOME/..." rather than ~/..., and that is not
    # a style preference. Bash binds a literal ~ when the script text is PARSED,
    # so reassigning HOME later does not redirect it -- `HOME=/sandbox` followed
    # by `rm -rf ~/.kube/configs/gke-*` deletes out of the REAL home while
    # `"${d/#$HOME/~}"` in the very next line reports the sandbox. That is not a
    # hypothetical: it ate two live kubeconfigs while this function was being
    # tested on 2026-08-10. This is the only rm -rf in restore.sh, so it is also
    # the one function that has to be safe to exercise against a throwaway HOME.
    local d

    if [[ "$PLATFORM" == "macos" ]]; then
        # Login Item + script for the retired external-drive auto-mount. The Login
        # Item lives in the BTM database, not in LaunchAgents -- see macos/login-items.md.
        if [[ -f "$HOME/bin/external-drives-mount.sh" ]]; then
            rm -f "$HOME/bin/external-drives-mount.sh"
            echo "    pruned: ~/bin/external-drives-mount.sh (external drive retired)"
        fi
        if sfltool dumpbtm 2>/dev/null | grep -q "external-drives-mount"; then
            osascript -e 'tell application "System Events" to delete login item "external-drives-mount.sh"' 2>/dev/null \
                && echo "    pruned: external-drives-mount Login Item" \
                || echo "    NOTE: remove the external-drives-mount Login Item in System Settings"
        fi
    fi

    if [[ "$PLATFORM" == "linux" ]]; then
        # The cloud configs this script used to install here. Gating the install
        # in place_dotfiles does nothing for a box that already has them --
        # "stop installing X" and "remove the X you installed" are two changes,
        # and only shipping the first is how retired state becomes permanent.
        for d in "$HOME"/.kube/configs/gke-* "$HOME"/.kube/configs/eks-*; do
            [[ -d "$d" ]] || continue
            rm -rf "$d"
            echo "    pruned: ${d/#$HOME/\~} (exec-plugin cloud contexts are macOS-only)"
        done
    fi

    # Both platforms: window overlays pinning a context nothing defines.
    #
    # Generalised from the old `grep -rl orbstack`. Naming the retired cluster
    # meant a new special case at every retirement, and it could only ever catch
    # the one name somebody remembered to add -- the next dead context would sit
    # there just as long. The question that actually matters, "does anything
    # still define this?", is the same one the shell now asks at startup, so ask
    # it with the same code instead of keeping a second copy to drift.
    if [[ -f "$DOTFILES/bash/kubectl-context.bash" ]]; then
        (
            # Written for an interactive shell, not for `set -euo`. Both pane
            # variables are blanked so a converge step cannot create or rewrite
            # the overlay of whatever pane restore.sh happens to be running in.
            set +eu
            # shellcheck disable=SC2034  # both are read by the module sourced below
            KITTY_WINDOW_ID="" TMUX_PANE=""
            # shellcheck disable=SC1090
            source "$DOTFILES/bash/kubectl-context.bash" >/dev/null 2>&1
            kube-prune-overlays
        ) | sed 's/^/    /'
    fi
}

# --- Phase 4a: PAM (Touch ID for sudo, including inside tmux) ---
# pam-reattach (from Brewfile) is inert until wired into the PAM stack.
# Without it, Touch ID works for sudo in a fresh terminal but silently
# falls back to password inside tmux. We write to /etc/pam.d/sudo_local
# (already included by /etc/pam.d/sudo) so the recipe survives macOS
# major-version upgrades — unlike editing /etc/pam.d/sudo directly.
setup_pam_touchid() {
    if [[ "$PLATFORM" != "macos" ]]; then return; fi
    if [[ ! -f /opt/homebrew/lib/pam/pam_reattach.so ]]; then return; fi
    # idempotent: skip if already wired in either file
    if grep -qs pam_reattach /etc/pam.d/sudo /etc/pam.d/sudo_local 2>/dev/null; then
        echo "==> PAM Touch-ID: already configured (pam_reattach present)"
        return
    fi
    echo "==> PAM Touch-ID: writing /etc/pam.d/sudo_local (sudo prompt incoming)"
    sudo tee /etc/pam.d/sudo_local >/dev/null <<'PAM'
auth       optional       /opt/homebrew/lib/pam/pam_reattach.so
auth       sufficient     pam_tid.so
PAM
}

# --- Phase 4: macOS preferences ---
apply_macos_defaults() {
    if [[ "$PLATFORM" != "macos" ]]; then return; fi
    if [[ ! -f "$SCRIPT_DIR/defaults-dump.sh" ]]; then return; fi

    echo "==> Applying macOS defaults"
    bash "$SCRIPT_DIR/defaults-dump.sh"
}

# --- Phase 4b: Keyboard shortcuts (Mission Control Space switching) ---
# Lives in a separate script because com.apple.symbolichotkeys is a nest of
# dicts that defaults-dump.sh can't represent, and the numbered "Switch to
# Desktop N" shortcuts ship disabled by default.
apply_keyboard_shortcuts() {
    if [[ "$PLATFORM" != "macos" ]]; then return; fi
    if [[ ! -f "$SCRIPT_DIR/keyboard-shortcuts.sh" ]]; then return; fi

    bash "$SCRIPT_DIR/keyboard-shortcuts.sh"
}

# --- Phase 4b (cont.): Time Machine off ---
# A refused sudo prompt must not stop the rest of the restore.
disable_timemachine() {
    if [[ "$PLATFORM" != "macos" ]]; then return; fi
    if [[ ! -f "$SCRIPT_DIR/timemachine.sh" ]]; then return; fi

    bash "$SCRIPT_DIR/timemachine.sh" ||
        echo "WARNING: Time Machine is not disabled. Run: sudo tmutil disable" >&2
}

# --- Phase 4c: Linux headless server (laptop-as-server) ---
# Lid-close suspend and permanent-AC battery swelling are the two failure modes
# that end a laptop-server project. Both need root, so this is opt-in via
# HEADLESS=1 rather than running on every Linux box (VMs and containers have
# neither a lid nor a battery).
setup_linux_server() {
    if [[ "$PLATFORM" != "linux" ]]; then return; fi
    if [[ "${HEADLESS:-0}" != "1" ]]; then
        echo "==> Headless server config: skipped (re-run with HEADLESS=1 to enable)"
        return
    fi
    if [[ ! -x "$LINUX_DIR/setup-server.sh" ]]; then
        echo "ERROR: $LINUX_DIR/setup-server.sh missing or not executable" >&2
        exit 1
    fi
    bash "$LINUX_DIR/setup-server.sh"
}

# --- Phase 5: Manual steps reminder ---
# --- Phase 3b: keeping ~/src current ---
setup_src_sync() {
    echo "==> src-sync (keep ~/src fast-forwarded)"

    mkdir -p ~/.local/bin
    local s
    for s in src-sync src-sync-remind; do
        [[ -f "$BIN_DIR/$s" ]] && install -m 755 "$BIN_DIR/$s" ~/.local/bin/"$s"
    done
    echo "    installed: ~/.local/bin/src-sync, ~/.local/bin/src-sync-remind"

    if [[ "$PLATFORM" == "linux" ]]; then
        # Automatic here, deliberately. There is no SSH agent on the devbox --
        # ~/.ssh/config pins an on-disk key -- so an unattended fetch cannot
        # produce a prompt, which is the one thing that would make a timer
        # obnoxious. Enabled, unlike the codex broker above, because it is not a
        # per-repo choice: it either applies to this machine's ~/src or to nothing.
        if [[ -f "$LINUX_DIR/src-sync.service" && -f "$LINUX_DIR/src-sync.timer" ]]; then
            mkdir -p ~/.config/systemd/user
            cp "$LINUX_DIR/src-sync.service" "$LINUX_DIR/src-sync.timer" ~/.config/systemd/user/
            systemctl --user daemon-reload 2>/dev/null || true
            if systemctl --user enable --now src-sync.timer 2>/dev/null; then
                echo "    systemd: src-sync.timer enabled (hourly, catches up after downtime)"
            else
                echo "    systemd: src-sync.timer NOT enabled — no user bus; run" >&2
                echo "             'systemctl --user enable --now src-sync.timer' from a login shell" >&2
            fi
        fi
    else
        # The Mac gets a REMINDER, not a sync, and the reason is the Secure
        # Enclave. Whether a git fetch costs a fingerprint is a per-key Secretive
        # setting that can change without touching this repo. Measured 2026-08-05
        # it is off, so an hourly sync WOULD work today -- and would start
        # throwing a biometric prompt every hour the moment it flips. An
        # unattended job that prompts trains you to dismiss it. The reminder needs
        # no key and no network, so it survives that setting either way.
        local src="$DOTFILES/launchd/com.0x58.src-sync-remind.plist"
        local plist=~/Library/LaunchAgents/com.0x58.src-sync-remind.plist
        if [[ -f "$src" ]]; then
            mkdir -p ~/Library/LaunchAgents ~/Library/Logs
            sed -e "s#SRC_SYNC_REMIND_PATH#$HOME/.local/bin/src-sync-remind#" \
                -e "s#SRC_SYNC_LOG#$HOME/Library/Logs/src-sync.log#" \
                "$src" > "$plist"
            # bootout before bootstrap: launchd refuses to bootstrap a label that
            # is already registered and reports it as a generic input/output
            # error, which reads like a malformed plist rather than "already
            # loaded". Doing this unconditionally makes re-running restore safe.
            launchctl bootout "gui/$UID/com.0x58.src-sync-remind" 2>/dev/null || true
            if launchctl bootstrap "gui/$UID" "$plist" 2>/dev/null; then
                echo "    launchd: src-sync-remind loaded (every 6h, silent unless something is stale)"
            else
                echo "    launchd: src-sync-remind NOT loaded — run" >&2
                echo "             launchctl bootstrap gui/$UID $plist" >&2
            fi
        fi
    fi
}

# --- Phase 3g: Go build cache on the external SSD ---
# The cache regrew 30 GiB in 9 days on the internal disk. bin/gocache-switch
# moves it to the encrypted SSD while that is mounted; the reasons live there.
setup_gocache_switch() {
    if [[ "$PLATFORM" != "macos" ]]; then return; fi
    echo "==> gocache-switch (Go build cache follows the external SSD)"

    mkdir -p ~/.local/bin ~/Library/LaunchAgents ~/Library/Logs
    install -m 755 "$BIN_DIR/gocache-switch" ~/.local/bin/gocache-switch
    # Stops the VMs that run from the SSD, then ejects it: macos/external-ssd.md.
    install -m 755 "$BIN_DIR/pourquoimoi-eject" ~/.local/bin/pourquoimoi-eject

    local src="$DOTFILES/launchd/com.0x58.gocache-switch.plist"
    local plist=~/Library/LaunchAgents/com.0x58.gocache-switch.plist
    sed -e "s#GOCACHE_SWITCH_PATH#$HOME/.local/bin/gocache-switch#" \
        -e "s#MISE_SHIMS_DIR#$HOME/.local/share/mise/shims#" \
        -e "s#GOCACHE_SWITCH_LOG#$HOME/Library/Logs/gocache-switch.log#" \
        "$src" > "$plist"
    # bootout first: launchd refuses to bootstrap a label it already holds.
    launchctl bootout "gui/$UID/com.0x58.gocache-switch" 2>/dev/null || true
    if launchctl bootstrap "gui/$UID" "$plist" 2>/dev/null; then
        echo "    launchd: gocache-switch loaded (at login and on every /Volumes change)"
    else
        echo "    launchd: gocache-switch NOT loaded — run" >&2
        echo "             launchctl bootstrap gui/$UID $plist" >&2
    fi
}

# --- Phase 3h: size cap for the internal build caches ---
# Without the SSD, Go writes to the internal cache again, and Go has no size
# limit of its own. bin/cache-cap trims it daily, oldest files first.
setup_cache_cap() {
    if [[ "$PLATFORM" != "macos" ]]; then return; fi
    echo "==> cache-cap (internal build caches stay under 20 GiB)"

    mkdir -p ~/.local/bin ~/Library/LaunchAgents ~/Library/Logs
    install -m 755 "$BIN_DIR/cache-cap" ~/.local/bin/cache-cap

    local src="$DOTFILES/launchd/com.0x58.cache-cap.plist"
    local plist=~/Library/LaunchAgents/com.0x58.cache-cap.plist
    sed -e "s#CACHE_CAP_PATH#$HOME/.local/bin/cache-cap#" \
        -e "s#HOME_DIR#$HOME#g" \
        -e "s#CACHE_CAP_LOG#$HOME/Library/Logs/cache-cap.log#" \
        "$src" > "$plist"
    launchctl bootout "gui/$UID/com.0x58.cache-cap" 2>/dev/null || true
    if launchctl bootstrap "gui/$UID" "$plist" 2>/dev/null; then
        echo "    launchd: cache-cap loaded (daily at 12:00, or at the next wake)"
    else
        echo "    launchd: cache-cap NOT loaded — run" >&2
        echo "             launchctl bootstrap gui/$UID $plist" >&2
    fi
}

# --- Phase 3f: agent context goes to the ticket ---
#
# Both machines, deliberately. The devbox agent and the Mac session work the same
# tickets, so a command that exists on one of them is a rule that holds half the
# time.
#
# What it fixes: an agent writes its plan, its measurements and its post-merge
# gaps into ~/.claude memory, which no reviewer and no later agent can read. The
# instruction to post them to the PR instead already lived in two CLAUDE.md files
# and in a per-project memory note, and the go-monorepo memory directory still
# reached 121 files -- one of them carrying a merge-order hazard between two open
# PRs, labelled "not in either PR" by its own author.
#
# Python libraries an agent needs from the default `python3`, on both platforms.
#
# Runs AFTER setup_dev_tools, which is what puts mise and its python on PATH.
# The declaration and the reasoning live in dotfiles/python-packages.txt; this
# only executes it.
install_python_packages() {
    local req="$SHARED_DIR/python-packages.txt"
    echo "==> Python packages (uv -> mise's python)"

    if [[ ! -f "$req" ]]; then
        echo "    python-packages.txt: MISSING from $SHARED_DIR — skipped" >&2
        return
    fi

    # `mise which`, never the shim and never a bare `python3`: sudo and
    # non-interactive shells reset PATH, and uv's own managed python would
    # otherwise win. Installing into the wrong interpreter SUCCEEDS and leaves
    # `import bcrypt` failing, which is the confusing half of this.
    local py uv_bin
    if ! command -v mise &>/dev/null; then
        echo "    mise not on PATH — skipped (re-run after setup_dev_tools)" >&2
        return
    fi
    py=$(mise which python3 2>/dev/null || true)
    uv_bin=$(mise which uv 2>/dev/null || command -v uv 2>/dev/null || true)
    if [[ -z "$py" || -z "$uv_bin" ]]; then
        echo "    need both python3 and uv from mise — skipped" >&2
        return
    fi

    # uv reads pip requirements syntax, comments included, so the file goes in
    # whole rather than being pre-stripped.
    if "$uv_bin" pip install --quiet --python "$py" -r "$req"; then
        local n
        n=$(grep -cvE '^[[:space:]]*(#|$)' "$req")
        echo "    installed: $n package(s) into ${py/#$HOME/\~}"
    else
        echo "    uv pip install FAILED for $req" >&2
    fi
}

# A prose rule loses to friction. This makes the right thing one command, and
# idempotent, so re-posting edits one comment instead of stacking a ninth.
setup_git_identity() {
    echo ""
    echo "==> git identity by directory"
    # The directory decides who a commit is from, what signs it and which key
    # pushes it, on both machines:
    #
    #   ~/src/iden2/          work      arbeitandy
    #   ~/src/phenix-id/      work      arbeitandy
    #   ~/src/iden2/.claude/  personal  achtungandy  (pezware-claude on the devbox)
    #   ~/src/public/         personal  achtungandy
    #   ~/src/private/        personal  achtungandy
    #   anywhere else         refuses to commit (user.useConfigOnly)
    #
    # Each include sets user.email, user.signingkey and core.sshCommand. All three
    # are single-valued, so the last matching include wins for all of them alike.
    # A per-account url.insteadOf would not: on a tie git takes the FIRST rewrite,
    # so ~/src/iden2/.claude/ would commit as achtungandy and push as arbeitandy.
    local cfg="$HOME/.config/git" d
    mkdir -p "$cfg"
    cp "$DOTFILES/config-git/personal" "$DOTFILES/config-git/work" "$cfg/"

    # The tracked files name the Mac's Secretive keys. The devbox signs and
    # pushes through its sealed agent (linux/ssh-agent) with the .pub files.
    if [[ "$PLATFORM" == "linux" ]]; then
        _devbox_identity() {   # $1 include file   $2 key name
            git config --file "$cfg/$1" user.signingkey "$HOME/.ssh/$2.pub"
            git config --file "$cfg/$1" core.sshCommand \
                "ssh -F /dev/null -o IdentitiesOnly=yes -o IdentityAgent=/run/ssh-agent-%u/agent.sock -o IdentityFile=$HOME/.ssh/$2.pub"
        }
        _devbox_identity personal devbox_agent_personal
        _devbox_identity work devbox_agent
        unset -f _devbox_identity
    else
        # ssh reads the push key's .pub to pick it from the agent. Secretive's own
        # copy sits in its app container, and reading that makes macOS ask for
        # kitty on every push. Write each copy from the include's signingkey.
        # The private key never leaves the Secure Enclave.
        local id key
        for id in personal work; do
            key=$(sed -n 's/^[[:space:]]*signingkey = key:://p' "$cfg/$id")
            if [[ -z "$key" ]]; then
                echo "    ERROR: no key:: signingkey in $cfg/$id" >&2
                return 1
            fi
            mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
            printf '%s\n' "$key" > "$HOME/.ssh/secretive_$id.pub"
            chmod 644 "$HOME/.ssh/secretive_$id.pub"
            echo "    ~/.ssh/secretive_$id.pub <- $id signingkey"
        done
    fi

    # Removed and re-added so the order is fixed: the narrower .claude rule
    # must follow the iden2 rule, or iden2 wins inside it.
    # shellcheck disable=SC2088  # the ~ is for git: gitdir: patterns expand it
    for d in "~/src/iden2/" "~/src/iden2/.claude/" "~/src/phenix-id/" "~/src/public/" "~/src/private/"; do
        git config --global --remove-section "includeIf.gitdir:$d" 2>/dev/null || true
    done
    git config --global includeIf."gitdir:~/src/iden2/".path "$cfg/work"
    git config --global includeIf."gitdir:~/src/iden2/.claude/".path "$cfg/personal"
    git config --global includeIf."gitdir:~/src/phenix-id/".path "$cfg/work"
    git config --global includeIf."gitdir:~/src/public/".path "$cfg/personal"
    git config --global includeIf."gitdir:~/src/private/".path "$cfg/personal"

    # No fallback identity. A commit outside the trees above stops with
    # "Author identity unknown" instead of guessing an account. Tools that set
    # GIT_AUTHOR_EMAIL themselves (Codex's memory repo) still work.
    git config --global --unset user.email 2>/dev/null || true
    git config --global user.useConfigOnly true

    if [[ -f "$BIN_DIR/git-identity-check" ]]; then
        mkdir -p ~/.local/bin
        install -m 755 "$BIN_DIR/git-identity-check" ~/.local/bin/git-identity-check
    fi
    echo "    git: identity by directory; verify with git-identity-check"
}

setup_gh_context() {
    echo "==> gh-context (agent context lands on the PR, not in memory)"

    if [[ ! -f "$BIN_DIR/gh-context" ]]; then
        echo "    gh-context: MISSING from $BIN_DIR — skipped" >&2
        return
    fi
    mkdir -p ~/.local/bin
    install -m 755 "$BIN_DIR/gh-context" ~/.local/bin/gh-context
    echo "    installed: ~/.local/bin/gh-context (--read, --kind, --scan-only, --long)"

    # worktree-guard and worktree-sweep answer the same class of problem for the
    # OTHER rule this repo keeps restating: work in a worktree, and clean it up.
    #
    # The rule is in three CLAUDE.md files, in the strongest terms any of them
    # use, and it names its own failure -- an edit on main makes src-sync skip
    # the repo, silently, hourly. It was skipped again on 2026-08-23: commit
    # 2d7815d put 117 lines on main in the devbox .claude checkout, with a
    # Claude-Session trailer on it. Claude Code gates this for BACKGROUND
    # sessions only (worktree.bgIsolation); the devbox agent is interactive.
    local _h
    for _h in worktree-guard worktree-sweep; do
        if [[ -f "$BIN_DIR/$_h" ]]; then
            install -m 755 "$BIN_DIR/$_h" ~/.local/bin/"$_h"
        else
            echo "    $_h: MISSING from $BIN_DIR — skipped" >&2
        fi
    done
    unset _h
    echo "    installed: ~/.local/bin/worktree-guard (PreToolUse gate), worktree-sweep"

    # agents-md-context answers a third gap prose cannot close: a repo's
    # AGENTS.md has to reach the agent. Claude Code reads AGENTS.md directly only
    # where a per-machine feature flag is on. On this Mac it is not -- /config
    # shows no "Project instructions" row -- so in a repo carrying AGENTS.md and
    # no CLAUDE.md a session starts with NO repository instructions at all.
    # go-monorepo is one, and it gitignores CLAUDE.md on purpose, so the fix
    # cannot live in the repo.
    #
    # It points at the file rather than injecting it. Measured 2026-09-20: a
    # 10,072 B AGENTS.md passed through `additionalContext` was cut to the first
    # 2 KB by the harness, while a 5,753 B one arrived whole. A truncated
    # instruction file reads exactly like a complete one, which is the failure
    # worth avoiding.
    if [[ -f "$BIN_DIR/agents-md-context" ]]; then
        install -m 755 "$BIN_DIR/agents-md-context" ~/.local/bin/agents-md-context
        echo "    installed: ~/.local/bin/agents-md-context (SessionStart AGENTS.md pointer)"
    else
        echo "    agents-md-context: MISSING from $BIN_DIR — skipped" >&2
    fi

    # Linux gets the hooks from claude-settings.json, which this script merges.
    # macOS keeps its ~/.claude/settings.json outside this repo -- ~/.claude is a
    # symlink to ~/src/claude there and is the source of truth -- so say what is
    # missing rather than writing into it.
    if [[ "$PLATFORM" == "macos" ]]; then
        local _s=~/.claude/settings.json
        grep -q 'gh-context --session-json' "$_s" 2>/dev/null \
            && echo "    hook: SessionStart context read-back wired" \
            || echo "    hook: MISSING SessionStart -> \$HOME/.local/bin/gh-context --session-json" >&2
        grep -q 'worktree-guard' "$_s" 2>/dev/null \
            && echo "    hook: PreToolUse worktree gate wired" \
            || echo "    hook: MISSING PreToolUse(Edit|Write) -> \$HOME/.local/bin/worktree-guard" >&2
        grep -q 'agents-md-context' "$_s" 2>/dev/null \
            && echo "    hook: SessionStart AGENTS.md pointer wired" \
            || echo "    hook: MISSING SessionStart -> \$HOME/.local/bin/agents-md-context --session-json" >&2
        grep -q 'worktree-sweep --session-json' "$_s" 2>/dev/null \
            && echo "    hook: SessionStart worktree sweep wired" \
            || echo "    hook: MISSING SessionStart -> \$HOME/.local/bin/worktree-sweep --session-json" >&2
    fi
}

# external-review sends one diff to a reviewer on another model (agy, then
# codex, then claude) and writes the report to a file. The skill of the same
# name drives it and verifies the findings.
setup_external_review() {
    echo "==> external-review (a second-opinion review from another model)"

    if [[ ! -f "$BIN_DIR/external-review" ]]; then
        echo "    external-review: MISSING from $BIN_DIR — skipped" >&2
        return
    fi
    mkdir -p ~/.local/bin
    install -m 755 "$BIN_DIR/external-review" ~/.local/bin/external-review
    echo "    installed: ~/.local/bin/external-review (--pr, --base, --backends, --dry-run)"
    # Each backend is optional and checked at run time. Name the absent ones now,
    # so a rebuilt box does not find out in the middle of a review.
    local b
    for b in agy codex claude; do
        command -v "$b" >/dev/null || echo "    external-review: $b is not on PATH, so that backend is skipped"
    done
}

print_manual_steps() {
    # Repeat the gh failures here. Phase 3 of twelve scrolls away long before the
    # run ends, and an extension that never installed is silent afterwards --
    # `gh stack` just reports an unknown command.
    if [[ -n "${GH_EXT_FAILED:-}" ]]; then
        echo ""
        echo "  !! gh extensions NOT installed: ${GH_EXT_FAILED% }"
        echo "     Installing one needs network, and on the devbox a token that"
        echo "     the wrapper picks from the checkout's origin owner. Retry with:"
        echo "         cd $SCRIPT_DIR && gh extension install <slug>"
    fi

    echo ""
    echo "=========================================="
    echo "  Manual steps remaining"
    echo "=========================================="
    echo ""

    if [[ "$PLATFORM" == "macos" ]]; then
        cat <<'MANUAL'
  1. Secretive: Open app → creates Secure Enclave key
     - Add public key to GitHub as AUTH key (Settings → SSH keys)
     - Add public key to GitHub as SIGNING key (same page, different type)
     - Add to remote servers (pezware-uno, pezware-dos)
     - Verify: ssh -T git@github.com

  2. Commit signing (SSH via Secretive):
     git config --global gpg.format ssh
     git config --global user.signingkey "key::$(ssh-add -L)"
     git config --global commit.gpgsign true
     echo "$(git config user.email) $(ssh-add -L)" > ~/.config/git/allowed_signers
     git config --global gpg.ssh.allowedSignersFile ~/.config/git/allowed_signers

  3. Auth:
     gh auth login
     gcloud init && gcloud auth login

  4. Kubernetes clusters (TLS-cred configs are NOT tracked):
     kube-setup-kind-remote pezware-k8s dev   # cluster on the k8s node
     kube-setup-kind iden2-dev                # only if kind runs locally
     kube-refresh                             # rebuilds merged KUBECONFIG

  5. macOS Settings (cannot be scripted):
     - Caps Lock → Control (Keyboard → Keyboard Shortcuts → Modifier Keys)
     - Display scaling (Displays → choose scaling)

  6. Tailscale: Sign in (client-only)

  7. Claude: symlink ~/.claude → ~/src/claude (real dir is ~/src/claude)
     # only link when ~/.claude is absent — never onto an existing symlink (nested
     # link) and never make ~/src/claude itself a symlink (loop)
     [ -e ~/.claude ] || [ -L ~/.claude ] || ln -s ~/src/claude ~/.claude
MANUAL
    else
        cat <<'MANUAL'
  1. Auth:
     gh auth login
     gcloud init && gcloud auth login (if needed)

  2. GPG (if needed):
     gpg --import /path/to/gpg-private.asc

  3. Claude (native installer):
     curl -fsSL https://claude.ai/install.sh | bash

  4. mise tools (config is symlinked from the 0x58 repo):
     ln -sf ~/src/public/0x58/dotfiles/mise/config.toml ~/.config/mise/config.toml
     mise trust ~/.config/mise/config.toml && mise install
     Codex is optional: the header of dotfiles/mise/conf.d/codex.toml opts in.

  5. SSH access from the Mac (Secretive key stays on the Mac — only the
     PUBLIC half comes here, so the Secure Enclave key is never transferred):
     mkdir -p ~/.ssh && chmod 700 ~/.ssh
     # on the Mac:  ssh-add -L | pbcopy    then paste into:
     vim ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys

  6. Tailscale (reach the box without port-forwarding):
     curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up --ssh

  7. Headless server config (laptop-as-server only — lid + battery):
     HEADLESS=1 ./macos/restore.sh     # or: bash linux/setup-server.sh
     See linux/setup-guide.md for the install-time choices that can't be scripted.
MANUAL
    fi

    echo ""
    echo "==> Done. Open a new terminal to pick up changes."
}

# --- Main ---
echo ""
echo "0x58 restore — $PLATFORM"
echo ""

install_packages
place_dotfiles
setup_dev_tools
# After setup_dev_tools: it is what sources bashrc and puts mise on PATH.
install_python_packages
setup_src_sync
setup_gocache_switch
setup_cache_cap
setup_gh_context
setup_external_review
setup_git_identity
setup_keymaster
# Import before pruning: the prune asks "is this context defined anywhere?", so
# the kind configs have to be in place first or it would delete the overlays
# that legitimately point at them.
sync_kind_contexts
prune_retired_state
setup_pam_touchid
setup_linux_server
apply_macos_defaults
apply_keyboard_shortcuts
disable_timemachine
print_manual_steps
