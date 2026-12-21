#!/usr/bin/env bash
# Builds the filtered tree that is published to the public release mirror.
#
# Usage: build-mirror-snapshot.sh <tag> <out-dir>
#
# Used both by .github/workflows/publish-mirror.yml and for the local gitleaks
# baseline, so both always see exactly the same files.
#
# Steps:
#   1. git archive <tag> into <out-dir> (must not exist yet)
#   2. drop paths that must never be published (at any depth):
#      .github/, .vscode/, .conductor/, .claude/, .env* except .env.example,
#      CLAUDE*.md and AGENTS*.md (case-insensitive)
#   3. refuse symlinks (nothing in the repo uses them; a link could point
#      outside the snapshot) and any .gitleaks* file (gitleaks always honours
#      a .gitleaksignore in the scanned tree)
#   4. require EUPL-1.2 in every root LICENSE* file (at least one must exist)
#   5. inject .github/ISSUE_TEMPLATE.md and a README footer
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <tag> <out-dir>" >&2
  exit 2
fi

tag="$1"
out="$2"

if [[ ! "$tag" =~ ^prod[0-9A-Za-z._-]+$ ]]; then
  echo "::error::Refusing tag '$tag': must match ^prod[0-9A-Za-z._-]+\$" >&2
  exit 1
fi

if ! git rev-parse -q --verify "refs/tags/${tag}^{commit}" >/dev/null; then
  echo "::error::Tag '$tag' does not exist in this clone" >&2
  exit 1
fi

if [[ -e "$out" ]]; then
  echo "::error::Output directory '$out' already exists" >&2
  exit 1
fi

mkdir -p "$out"
git archive --format=tar "refs/tags/${tag}^{tree}" | tar -x -C "$out"

# 2. Exclusions (any depth).
find "$out" -depth \
  \( -name .github -o -name .vscode -o -name .conductor -o -name .claude \
     -o -iname 'CLAUDE*.md' -o -iname 'AGENTS*.md' \
     -o \( -name '.env*' ! -name .env.example \) \) \
  -exec rm -rf {} +

# 3. No symlinks, and no in-tree gitleaks files: gitleaks always honours a
#    .gitleaksignore in the scanned tree, which would let release content
#    switch off findings. Only the publisher's own config may allow anything.
if [[ -n "$(find "$out" -type l -print -quit)" ]]; then
  echo "::error::Snapshot contains symlinks, refusing to publish:" >&2
  find "$out" -type l >&2
  exit 1
fi
if [[ -n "$(find "$out" -iname '.gitleaks*' -print -quit)" ]]; then
  echo "::error::Snapshot contains gitleaks files, refusing to publish:" >&2
  find "$out" -iname '.gitleaks*' >&2
  exit 1
fi

# 4. Licence check.
shopt -s nullglob
licences=("$out"/LICENSE*)
shopt -u nullglob
if [[ ${#licences[@]} -eq 0 ]]; then
  echo "::error::No LICENSE* file in the snapshot root" >&2
  exit 1
fi
for f in "${licences[@]}"; do
  if ! grep -q 'EUROPEAN UNION PUBLIC LICENCE v\. 1\.2' "$f"; then
    echo "::error::$(basename "$f") is not EUPL-1.2" >&2
    exit 1
  fi
done

# 5. Mirror-only files. This is the only .github content on the mirror.
mkdir -p "$out/.github"
cat >"$out/.github/ISSUE_TEMPLATE.md" <<'EOF'
<!--
SK: Toto je verejné zrkadlo. Všetko, čo sem napíšete, je verejné.
EN: This is a public mirror. Everything written here is public.
-->

⚠️ **Toto je verejné zrkadlo** interného repozitára. Všetko, čo sem napíšete, je verejné.

**Pracujete pre Hlavné mesto Bratislava?** Sem nepíšte. Použite interný repozitár alebo zvyčajný tracker vášho tímu.

**Ste verejnosť?** Ste na správnom mieste. Problém popíšte nižšie. Prosíme, neuvádzajte osobné údaje.

---

⚠️ **This is a public mirror** of an internal repository. Everything written here is public.

**Do you work for the City of Bratislava?** Don't file here. Use the internal repository / your team's usual tracker instead.

**Are you a member of the public?** This is the right place. Describe the problem below. Please don't include personal data.

---

### Popis problému / Problem description

EOF

readme="$out/README.md"
if [[ -s "$readme" ]] && [[ -n "$(tail -c 1 "$readme")" ]]; then
  echo >>"$readme"
fi
cat >>"$readme" <<EOF

---

## Verejné zrkadlo / Public mirror

**SK:** Toto je verejné zrkadlo vydaní (len na čítanie), verzia \`${tag}\`. Zdrojový kód sa spravuje interne a každé produkčné vydanie sem pribudne ako jeden commit. Pull requesty sa tu nespracúvajú. Hlásenia chýb (issues) sú vítané, neuvádzajte v nich však osobné údaje.

**EN:** This is a read-only public release mirror, version \`${tag}\`. The source is maintained internally and each production release is added here as a single commit. Pull requests are not processed here. Issues are welcome, but please don't include personal data.
EOF

echo "Snapshot of ${tag} written to ${out}"
