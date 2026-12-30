#!/usr/bin/env bash
set -euo pipefail
# shellcheck disable=SC1091 # tests/lib.sh is linted as a file of its own.
source "${ROOT}/tests/lib.sh"

script="${ROOT}/bump/bump.sh"
export RUNNER_TEMP="${SCRATCH}/tmp" GITHUB_REPOSITORY=o/r GH_TAGS="${SCRATCH}/tags"
mkdir -p "${RUNNER_TEMP}"
: >"${GH_TAGS}"
install_fake_gh
export PM_LOG="${SCRATCH}/pm.log"
install_fake_pm

# Writes a fresh fixture repository at SCRATCH/repo and moves into it.
fixture() {
  cd "${SCRATCH}"
  rm -rf repo
  mkdir -p repo/_extensions/demo
  cd repo
  cat >CITATION.cff <<'EOF'
cff-version: 1.2.0
title: demo
version: 1.4.2
date-released: "2026-01-02"
EOF
  cat >typst.toml <<'EOF'
[package]
name = "demo"
version = "1.4.2"
EOF
  cat >README.md <<'EOF'
#import "@preview/demo:1.4.2": *
Use `@preview/demo:1.4.2`.
EOF
  cat >_extensions/demo/_extension.yml <<'EOF'
title: Demo
version: 1.4.2
EOF
  cat >CHANGELOG.md <<'EOF'
# Changelog

## Unreleased

- feat: Next thing. (#7)

## 1.4.2 (2026-01-02)

- fix: Old thing.
EOF
}

# Turns the fixture into a git repository with one empty commit.
git_fixture() {
  git init -q
  git config user.name test
  git config user.email test@example.com
  git config commit.gpgSign false
  git config tag.gpgSign false
  git commit -q --allow-empty -m init
}

# Runs bump.sh with the VAR=value arguments. Sets STATUS and ERR, and OUT to
# the path of the GITHUB_OUTPUT file.
run_bump() {
  OUT="${SCRATCH}/out"
  : >"${OUT}"
  STATUS=0
  ERR="$(env GITHUB_OUTPUT="${OUT}" RELEASE_DATE=2026-10-15 "$@" "${script}" 2>&1 >/dev/null)" || STATUS=$?
}

tree_sum() {
  find . -type f -not -path './.git/*' -exec cksum {} + | LC_ALL=C sort
}

TARGETS_ALL="$(
  cat <<'EOF'
- file: CITATION.cff
  pattern: '^version: {version}$'
- file: CITATION.cff
  pattern: '^date-released: "{date}"$'
- file: typst.toml
  pattern: '^version = "{version}"$'
  source: true
- file: README.md
  pattern: '@preview/demo:{version}'
- file: _extensions/*/_extension.yml
  pattern: '^version: {version}$'
EOF
)"

# Full minor bump.
fixture
run_bump BUMP=minor TARGETS="${TARGETS_ALL}"
assert_status 0 "${STATUS}" "minor bump: ${ERR}"
assert_eq "1.5.0" "$(output_value version "${OUT}")" "version"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "previous"
assert_eq "1" "$(output_value major "${OUT}")" "major"
assert_eq "1.5" "$(output_value minor "${OUT}")" "minor"
assert_eq "2026-10-15" "$(output_value date "${OUT}")" "date"
assert_eq "cff-version: 1.2.0" "$(sed -n 1p CITATION.cff)" "cff-version untouched"
assert_eq "version: 1.5.0" "$(sed -n 3p CITATION.cff)" "citation version"
assert_eq 'date-released: "2026-10-15"' "$(sed -n 4p CITATION.cff)" "citation date"
assert_eq 'version = "1.5.0"' "$(sed -n 3p typst.toml)" "typst.toml"
assert_eq 2 "$(grep -c '@preview/demo:1.5.0' README.md)" "both README pins"
assert_eq "version: 1.5.0" "$(sed -n 2p _extensions/demo/_extension.yml)" "glob target"
expected=$'# Changelog\n\n## Unreleased\n\n## 1.5.0 (2026-10-15)\n\n- feat: Next thing. (#7)\n\n## 1.4.2 (2026-01-02)\n\n- fix: Old thing.'
assert_eq "${expected}" "$(cat CHANGELOG.md)" "changelog roll"
assert_eq "- feat: Next thing. (#7)" "$(cat "$(output_value notes-file "${OUT}")")" "notes file"
assert_eq $'CHANGELOG.md\nCITATION.cff\nREADME.md\n_extensions/demo/_extension.yml\ntypst.toml' \
  "$(multiline_output files "${OUT}")" "files output"

# Other bumps.
fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
assert_eq "1.4.3" "$(output_value version "${OUT}")" "patch"
fixture
run_bump BUMP=major TARGETS="${TARGETS_ALL}"
assert_eq "2.0.0" "$(output_value version "${OUT}")" "major bump"
assert_eq "2" "$(output_value major "${OUT}")" "major output"
fixture
run_bump BUMP=3.1.4 TARGETS="${TARGETS_ALL}"
assert_eq "3.1.4" "$(output_value version "${OUT}")" "explicit"
fixture
run_bump BUMP=1.4.2 TARGETS="${TARGETS_ALL}"
refuses "already the current version" "explicit equal to current"

# CalVer.
calver_targets="$(
  cat <<'EOF'
- file: CITATION.cff
  pattern: '^version: {version}$'
EOF
)"
fixture
sed -i.bak 's/^version: 1.4.2$/version: 2026.10.15/' CITATION.cff && rm CITATION.cff.bak
run_bump BUMP=calver TARGETS="${calver_targets}"
assert_eq "2026.10.15-2" "$(output_value version "${OUT}")" "calver same day"
assert_eq "version: 2026.10.15-2" "$(sed -n 3p CITATION.cff)" "calver written"
assert_eq "2026" "$(output_value major "${OUT}")" "calver major"

# Source selection: default is the first {version} target, after a {date} one.
default_source="$(
  cat <<'EOF'
- file: CITATION.cff
  pattern: '^date-released: "{date}"$'
- file: _extensions/*/_extension.yml
  pattern: '^version: {version}$'
- file: typst.toml
  pattern: '^version = "{version}"$'
EOF
)"
fixture
sed -i.bak 's/^version: 1.4.2$/version: 3.0.0/' _extensions/demo/_extension.yml && rm _extensions/demo/_extension.yml.bak
run_bump BUMP=patch TARGETS="${default_source}"
assert_eq "3.0.0" "$(output_value previous "${OUT}")" "first {version} target is the source"

fixture
sed -i.bak 's/^version: 1.4.2$/version: 3.0.0/' _extensions/demo/_extension.yml && rm _extensions/demo/_extension.yml.bak
run_bump BUMP=patch TARGETS="${default_source}
  source: true"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "source: true wins"

two_sources="$(
  cat <<'EOF'
- file: typst.toml
  pattern: '^version = "{version}"$'
  source: true
- file: CITATION.cff
  pattern: '^version: {version}$'
  source: true
EOF
)"
fixture
run_bump BUMP=patch TARGETS="${two_sources}"
refuses "both set source: true" "two sources"

fixture
run_bump BUMP=patch TARGETS="- file: CITATION.cff
  pattern: 'version: {version}'"
refuses "matches 2 times" "unanchored source hits cff-version"

fixture
run_bump BUMP=patch TARGETS="- file: CITATION.cff
  pattern: '^date-released: \"{date}\"\$'"
refuses "set version-source: tag" "no {version} target"

# Tag source.
fixture
git_fixture
for tag in v1.2.0 v1.10.0 v1.9.0 other 2.0.0; do git tag "${tag}"; done
run_bump BUMP=minor VERSION_SOURCE=tag TAG_PREFIX=v
assert_status 0 "${STATUS}" "tag source: ${ERR}"
assert_eq "1.10.0" "$(output_value previous "${OUT}")" "latest v tag, numeric order"
assert_eq "1.11.0" "$(output_value version "${OUT}")" "tag source bump"

fixture
git_fixture
for tag in 2026.10.14 2026.10.15 2026.10.15-2; do git tag "${tag}"; done
run_bump BUMP=calver VERSION_SOURCE=tag CHANGELOG=
assert_eq "2026.10.15-2" "$(output_value previous "${OUT}")" "calver tag order"
assert_eq "2026.10.15-3" "$(output_value version "${OUT}")" "calver from tags"

fixture
git init -q
run_bump BUMP=major VERSION_SOURCE=tag TAG_PREFIX=v
assert_eq "0.0.0" "$(output_value previous "${OUT}")" "no tags"
assert_eq "1.0.0" "$(output_value version "${OUT}")" "first release"

fixture
run_bump BUMP=patch VERSION_SOURCE=branch
refuses "Use target or tag" "bad version-source"

# Targets validation.
fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}
- file: docs/*.qmd
  pattern: 'demo@{version}'"
refuses "no file matches 'docs/*.qmd'" "glob with no file"

fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}
- file: docs/*.qmd
  pattern: 'demo@{version}'
  required: false
- file: typst.toml
  pattern: 'absent@{version}'
  required: false"
assert_status 0 "${STATUS}" "optional targets: ${ERR}"

fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}
- file: typst.toml
  pattern: 'absent@{version}'"
refuses "typst.toml: no line matches 'absent@{version}'. Add a line such as 'absent@X.Y.Z', or set required: false" "required target with no match"

fixture
sed -i.bak 's/^version: 1.4.2$/version: "1.4.2"/' CITATION.cff
rm -f CITATION.cff.bak
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
refuses "CITATION.cff: no line matches '^version: {version}\$'. Add a line such as 'version: X.Y.Z', or set required: false" "quoted version line"

fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}
- file: typst.toml
  pattern: '^released = {date} for v{major}\$'"
refuses "Add a line such as 'released = YYYY-MM-DD for vX'" "date and major in the expected line"

fixture
run_bump BUMP=patch TARGETS="- file: typst.toml
  pattern: '^version = \"{version}\"\$'
  sauce: true"
refuses "unknown key 'sauce'" "unknown key"

fixture
run_bump BUMP=patch TARGETS="- file: typst.toml"
refuses "needs file and pattern" "missing pattern"

fixture
run_bump BUMP=patch TARGETS="file: typst.toml"
refuses "targets is not a YAML list" "not a list"

fixture
run_bump BUMP=patch TARGETS="- file: typst.toml
  pattern: '^version = \"{version}\"\$'
  source: yes please"
refuses "source must be true or false" "source not a boolean"

fixture
run_bump BUMP=patch TARGETS="- file: typst.toml
  pattern: 'version'"
refuses "has no {version}, {date} or {major} placeholder" "pattern without placeholder"

# Changelog variants.
fixture
printf '# Changelog\n\n## [Unreleased]\n\n- fix: Bracket.\n\n## [1.4.2] - 2026-01-02\n' >CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}" CHANGELOG_HEADING='## [{version}] - {date}'
assert_status 0 "${STATUS}" "bracket changelog: ${ERR}"
assert_eq $'# Changelog\n\n## [Unreleased]\n\n## [1.4.3] - 2026-10-15\n\n- fix: Bracket.\n\n## [1.4.2] - 2026-01-02' \
  "$(cat CHANGELOG.md)" "bracket roll"

fixture
printf '# Changelog\n\n## Unreleased\n\n## 1.4.2 (2026-01-02)\n' >CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
refuses "Unreleased section of CHANGELOG.md is empty" "empty section"

fixture
printf '# Changelog\n\n## Unreleased\n\n## 1.4.2 (2026-01-02)\n' >CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}" ALLOW_EMPTY=true
assert_status 0 "${STATUS}" "allow-empty: ${ERR}"
assert_eq "" "$(cat "$(output_value notes-file "${OUT}")")" "empty notes file"

fixture
printf '# Changelog\n\n## 1.4.2 (2026-01-02)\n' >CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
refuses "has no '## Unreleased' or '## [Unreleased]' heading" "no Unreleased heading"

fixture
printf '## Unreleased\n\n- a\n\n## Unreleased\n\n- b\n' >CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
refuses "more than one Unreleased heading" "two Unreleased headings"

fixture
printf '# Changelog\n\n## Unreleased\n\n- feat: X.\n\n## 1.4.3 (2026-10-15)\n' >CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
refuses "already has the heading '## 1.4.3 (2026-10-15)'" "heading exists"

fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}" CHANGELOG_HEADING='## Release'
refuses "has no {version} placeholder" "heading without version"

fixture
printf '## Unreleased  \r\n\r\n- feat: X.\r\n' >CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
assert_status 0 "${STATUS}" "CRLF changelog: ${ERR}"
assert_contains "$(cat CHANGELOG.md)" $'## Unreleased\r\n\r\n## 1.4.3 (2026-10-15)\r\n' "CRLF roll keeps CRLF"

fixture
rm CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}" CHANGELOG=
assert_status 0 "${STATUS}" "no changelog: ${ERR}"
assert_eq "" "$(cat "$(output_value notes-file "${OUT}")")" "no changelog, empty notes"

fixture
rm CHANGELOG.md
run_bump BUMP=patch TARGETS="${TARGETS_ALL}"
refuses "CHANGELOG.md does not exist" "missing changelog"

# Inputs.
fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}" CHANGELOG_HEADING='## {version} ({daet})'
refuses "changelog-heading has unknown placeholders: {daet}" "heading typo"

fixture
run_bump BUMP= TARGETS="${TARGETS_ALL}"
refuses "bump is empty" "empty bump"

fixture
run_bump BUMP=patch TARGETS="${TARGETS_ALL}" RELEASE_DATE=2026/10/15
refuses "Use YYYY-MM-DD" "bad date"

# Nothing is written when a check fails.
fixture
before="$(tree_sum)"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}
- file: missing.txt
  pattern: 'x{version}'"
assert_status 1 "${STATUS}" "late failure"
assert_eq "${before}" "$(tree_sum)" "tree unchanged after a failure"

# An existing tag or release stops the bump before any write.
fixture
before="$(tree_sum)"
printf 'v1.5.0\n' >"${GH_TAGS}"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" TAG_PREFIX=v
refuses "tag v1.5.0 already exists" "existing tag"
assert_eq "${before}" "$(tree_sum)" "tree unchanged after an existing tag"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}"
assert_status 0 "${STATUS}" "the tag check uses tag-prefix: ${ERR}"
: >"${GH_TAGS}"
fixture
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" GH_RELEASE_EXISTS=1
refuses "a release named 1.5.0 already exists" "existing release"
assert_eq "${before}" "$(tree_sum)" "tree unchanged after an existing release"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" GH_DOWN=1
refuses "could not check for the tag 1.5.0" "unreachable API"
assert_eq "${before}" "$(tree_sum)" "tree unchanged after an API error"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" GITHUB_REPOSITORY=
refuses "GITHUB_REPOSITORY is not set" "no repository"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" TAG_PREFIX=a/b
refuses "tag-prefix is 'a/b'" "bad tag-prefix"

# A bump that landed with no release stops the next one (target source; the
# tags come from the API, since a checkout holds no tags by default).
fixture
before="$(tree_sum)"
printf '1.4.1\n' >"${GH_TAGS}"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}"
refuses "typst.toml holds 1.4.2, which has no release" "unreleased bump"
assert_contains "${ERR}" "Create release 1.4.2 on the commit that bumped it" "unreleased bump hint"
assert_eq "${before}" "$(tree_sum)" "tree unchanged after an unreleased bump"
printf 'v1.4.1\n' >"${GH_TAGS}"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" TAG_PREFIX=v
refuses "holds 1.4.2, which has no release" "unreleased bump with a prefix"
assert_contains "${ERR}" "Create release v1.4.2" "hint names the tag"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}"
assert_status 0 "${STATUS}" "tags of another prefix only: ${ERR}"
fixture
printf '1.4.2\n' >"${GH_TAGS}"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}"
assert_status 0 "${STATUS}" "current version released: ${ERR}"
fixture
: >"${GH_TAGS}"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}"
assert_status 0 "${STATUS}" "first release: ${ERR}"

# With the tag source, a second run works out the same version again.
fixture
git_fixture
git tag 1.4.2
run_bump BUMP=minor VERSION_SOURCE=tag TARGETS="${TARGETS_ALL}"
assert_status 0 "${STATUS}" "tag source first run: ${ERR}"
run_bump BUMP=minor VERSION_SOURCE=tag TARGETS="${TARGETS_ALL}"
refuses "already has the heading '## 1.5.0 (2026-10-15)'" "tag source second run"
assert_contains "${ERR}" "revert that commit with a pull request" "tag source second run hint"

# after-bump runs after the writes, and its files join the files output.
fixture
git_fixture
printf '{"version": "1.4.2"}\n' >package-lock.json
git add -A
git commit -q -m files
# shellcheck disable=SC2016 # after-bump expands the variables, not this shell.
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" \
  AFTER_BUMP='sed -i.bak "s/1.4.2/${VERSION}/" package-lock.json && rm package-lock.json.bak && printf "%s %s %s\n" "${VERSION}" "${DATE}" "${MAJOR}" >new.txt'
assert_status 0 "${STATUS}" "after-bump: ${ERR}"
assert_eq "1.5.0 2026-10-15 1" "$(cat new.txt)" "after-bump environment"
assert_eq '{"version": "1.5.0"}' "$(cat package-lock.json)" "after-bump ran after the writes"
assert_eq $'CHANGELOG.md\nCITATION.cff\nREADME.md\n_extensions/demo/_extension.yml\nnew.txt\npackage-lock.json\ntypst.toml' \
  "$(multiline_output files "${OUT}")" "after-bump files"
fixture
git_fixture
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" AFTER_BUMP='echo boom >&2; exit 3'
refuses "after-bump failed: echo boom >&2; exit 3" "failing after-bump"

# after-bump adds only what the command changed, not earlier changes, and
# counts what the command staged.
fixture
git_fixture
printf 'clean\n' >dirty.txt
git add -A
git commit -q -m files
printf 'changed before bump\n' >dirty.txt
printf 'left by a build\n' >junk.txt
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" AFTER_BUMP='printf "x\n" >staged.txt && git add staged.txt'
assert_status 0 "${STATUS}" "after-bump with earlier changes: ${ERR}"
assert_eq $'CHANGELOG.md\nCITATION.cff\nREADME.md\n_extensions/demo/_extension.yml\nstaged.txt\ntypst.toml' \
  "$(multiline_output files "${OUT}")" "after-bump files leave earlier changes out"

# A missing tool is named before the date check needs perl.
fixture
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" PATH="$(path_without perl)"
refuses "perl is not on PATH" "missing perl"

# Paths outside ASCII reach the files output unquoted.
fixture
git_fixture
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" AFTER_BUMP='printf "x\n" >café.txt'
assert_status 0 "${STATUS}" "after-bump with a non-ASCII path: ${ERR}"
assert_contains "$(multiline_output files "${OUT}")" "café.txt" "unquoted non-ASCII path"

# after-bump needs a git checkout, and says so before any write.
fixture
before="$(tree_sum)"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" AFTER_BUMP='true'
refuses "after-bump needs a git checkout with a commit" "after-bump outside git"
assert_eq "${before}" "$(tree_sum)" "tree unchanged when after-bump has no git checkout"

# Paths where one is a prefix of another and a space: "a" sorts after "a b"
# once its hash is appended, when that hash starts above "b".
fixture
git_fixture
n=0
until printf '%s\n' "${n}" >a && [[ "$(git hash-object a)" == [c-f]* ]]; do n=$((n + 1)); done
printf 'left alone\n' >"a b"
run_bump BUMP=minor TARGETS="${TARGETS_ALL}" AFTER_BUMP='rm a'
assert_status 0 "${STATUS}" "prefix paths: ${ERR}"
assert_eq $'CHANGELOG.md\nCITATION.cff\nREADME.md\n_extensions/demo/_extension.yml\ntypst.toml' \
  "$(multiline_output files "${OUT}")" "prefix paths keep only what after-bump changed"

# Ecosystem presets expand into targets before the caller's targets.
fixture
sed -i.bak 's/^version: 1.4.2$/version: "1.4.2"/' CITATION.cff && rm CITATION.cff.bak
run_bump BUMP=patch ECOSYSTEMS=citation
assert_status 0 "${STATUS}" "quoted citation preset: ${ERR}"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "citation alone is the source"
assert_eq 'version: "1.4.3"' "$(sed -n 3p CITATION.cff)" "quoted version kept quoted"
assert_eq 'date-released: "2026-10-15"' "$(sed -n 4p CITATION.cff)" "quoted date kept quoted"
assert_eq $'CHANGELOG.md\nCITATION.cff' "$(multiline_output files "${OUT}")" "citation preset files"

fixture
sed -i.bak 's/^date-released: "2026-01-02"$/date-released: 2026-01-02/' CITATION.cff && rm CITATION.cff.bak
run_bump BUMP=patch ECOSYSTEMS=citation
assert_status 0 "${STATUS}" "unquoted citation preset: ${ERR}"
assert_eq 'version: 1.4.3' "$(sed -n 3p CITATION.cff)" "unquoted version kept unquoted"
assert_eq 'date-released: 2026-10-15' "$(sed -n 4p CITATION.cff)" "unquoted date kept unquoted"

fixture
sed -i.bak 's/^version: 1.4.2$/version: 1.4.0/' CITATION.cff && rm CITATION.cff.bak
run_bump BUMP=patch ECOSYSTEMS=$'typst,\n citation'
assert_status 0 "${STATUS}" "typst and citation presets: ${ERR}"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "typst.toml is the source"
assert_eq 'version = "1.4.3"' "$(sed -n 3p typst.toml)" "typst.toml written"
assert_eq 'version: 1.4.3' "$(sed -n 3p CITATION.cff)" "CITATION.cff written"
assert_eq $'CHANGELOG.md\nCITATION.cff\ntypst.toml' "$(multiline_output files "${OUT}")" "typst and citation files"

fixture
sed -i.bak 's/^version: 1.4.2$/version: 1.4.0/' CITATION.cff && rm CITATION.cff.bak
run_bump BUMP=patch ECOSYSTEMS="citation" TARGETS="- file: typst.toml
  pattern: '^version = \"{version}\"\$'
  source: true"
assert_status 0 "${STATUS}" "caller source over citation: ${ERR}"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "caller source: true wins over the presets"

fixture
mkdir -p _extensions/acme/dep
printf 'title: Dep\nversion: 9.9.9\n' >_extensions/acme/dep/_extension.yml
run_bump BUMP=minor ECOSYSTEMS=quarto-extension TARGETS="- file: README.md
  pattern: '@preview/demo:{version}'"
assert_status 0 "${STATUS}" "quarto-extension preset: ${ERR}"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "own manifest is the source"
assert_eq "version: 1.5.0" "$(sed -n 2p _extensions/demo/_extension.yml)" "own manifest written"
assert_eq "version: 9.9.9" "$(sed -n 2p _extensions/acme/dep/_extension.yml)" "vendored manifest untouched"
assert_eq 2 "$(grep -c '@preview/demo:1.5.0' README.md)" "caller target written after the preset"

fixture
mkdir -p _extensions/other
printf 'version: 1.4.2\n' >_extensions/other/_extension.yml
run_bump BUMP=patch ECOSYSTEMS=quarto-extension
refuses "_extensions/demo/_extension.yml and _extensions/other/_extension.yml" "two extension manifests"
rm -r _extensions
run_bump BUMP=patch ECOSYSTEMS=quarto-extension
refuses "no file matches '_extensions/*/_extension.yml'" "no extension manifest"

fixture
before="$(tree_sum)"
run_bump BUMP=patch ECOSYSTEMS=typst TARGETS="- file: typst.toml
  pattern: '^version = \"{version}\"\$'"
refuses "listed twice. Remove it from targets, since a preset" "caller target duplicates a preset target"
assert_eq "${before}" "$(tree_sum)" "tree unchanged after a duplicate target"

fixture
rm typst.toml
run_bump BUMP=patch ECOSYSTEMS="citation, typst"
refuses "no file matches 'typst.toml'" "typst preset with no typst.toml"

fixture
run_bump BUMP=patch ECOSYSTEMS="typst, foo"
refuses "unknown ecosystem 'foo'" "unknown ecosystem"

fixture
run_bump BUMP=patch ECOSYSTEMS="typst, typst"
refuses "ecosystems lists typst twice. Keep one." "preset listed twice"

fixture
before="$(tree_sum)"
run_bump BUMP=patch ECOSYSTEMS=quarto-extension TARGETS="- file: _extensions/demo/_extension.yml
  pattern: '^version: {version}\$'"
refuses "listed twice. Remove it from targets, since a preset" "caller path duplicates the quarto-extension glob"
assert_eq "${before}" "$(tree_sum)" "tree unchanged after a duplicate path"

# npm preset: top-level version only, then one lock refresh.
npm_fixture() {
  fixture
  git_fixture
  cat >package.json <<'EOF'
{
  "name": "demo",
  "version": "1.4.2",
  "dependencies": {
    "left-pad": {
      "version": "1.0.0",
      "other": 1
    }
  }
}
EOF
  printf '{"lockfileVersion": 3}\n' >package-lock.json
  git add -A
  git commit -q -m files
  : >"${PM_LOG}"
}

npm_fixture
run_bump BUMP=minor ECOSYSTEMS="npm, citation" PM_TOUCH=package-lock.json
assert_status 0 "${STATUS}" "npm preset: ${ERR}"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "package.json is the source"
assert_eq '  "version": "1.5.0",' "$(sed -n 3p package.json)" "package.json version written"
assert_eq '      "version": "1.0.0",' "$(sed -n 6p package.json)" "nested version untouched"
assert_eq "npm install --package-lock-only --ignore-scripts --no-audit --no-fund --offline" "$(cat "${PM_LOG}")" "one npm call"
assert_eq 'version: 1.5.0' "$(grep '^version:' CITATION.cff)" "CITATION.cff version written"
assert_eq $'CHANGELOG.md\nCITATION.cff\npackage-lock.json\npackage.json' "$(multiline_output files "${OUT}")" "npm files"

npm_fixture
git rm -q package-lock.json
git commit -q -m nolock
run_bump BUMP=minor ECOSYSTEMS=npm PM_TOUCH=package-lock.json
assert_status 0 "${STATUS}" "npm preset without a lock file: ${ERR}"
assert_eq "" "$(cat "${PM_LOG}")" "no npm call without package-lock.json"
assert_eq $'CHANGELOG.md\npackage.json' "$(multiline_output files "${OUT}")" "npm files without a lock file"

npm_fixture
run_bump BUMP=minor ECOSYSTEMS=npm PM_FAIL=all
refuses "the command of the npm preset failed: npm install" "failing npm"

# cargo preset: [package] version only, offline first, then online.
cargo_fixture() {
  fixture
  git_fixture
  cat >Cargo.toml <<'EOF'
[package]
name = "demo"
version = "1.4.2"
edition = "2021"

[dependencies]
version = "9.9.9"
EOF
  printf '# lock\n' >Cargo.lock
  git add -A
  git commit -q -m files
  : >"${PM_LOG}"
}

cargo_fixture
run_bump BUMP=minor ECOSYSTEMS="cargo, citation" PM_TOUCH=Cargo.lock
assert_status 0 "${STATUS}" "cargo preset: ${ERR}"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "Cargo.toml is the source"
assert_eq 'version = "1.5.0"' "$(sed -n 3p Cargo.toml)" "[package] version written"
assert_eq 'version = "9.9.9"' "$(sed -n 7p Cargo.toml)" "[dependencies] version untouched"
assert_eq "cargo update --workspace --offline" "$(cat "${PM_LOG}")" "cargo offline call"
assert_eq $'CHANGELOG.md\nCITATION.cff\nCargo.lock\nCargo.toml' "$(multiline_output files "${OUT}")" "cargo files"

cargo_fixture
run_bump BUMP=minor ECOSYSTEMS=cargo PM_TOUCH=Cargo.lock PM_FAIL=offline
assert_status 0 "${STATUS}" "cargo falls back online: ${ERR}"
assert_eq $'cargo update --workspace --offline\ncargo update --workspace' "$(cat "${PM_LOG}")" "cargo online fallback"
assert_contains "$(multiline_output files "${OUT}")" "Cargo.lock" "lock joins files after the fallback"

cargo_fixture
run_bump BUMP=minor ECOSYSTEMS=cargo PM_FAIL=all
refuses "the command of the cargo preset failed: cargo update" "failing cargo"

# The preset commands run before after-bump, with the same environment.
cargo_fixture
# shellcheck disable=SC2016 # after-bump expands the variables, not this shell.
run_bump BUMP=minor ECOSYSTEMS=cargo PM_TOUCH=Cargo.lock AFTER_BUMP='cat Cargo.lock >seen.txt'
assert_status 0 "${STATUS}" "cargo with after-bump: ${ERR}"
assert_eq "refreshed 1.5.0" "$(cat seen.txt)" "commands ran before after-bump with VERSION set"

# Neither after-bump nor a preset command gets the GitHub token of the step.
cargo_fixture
# shellcheck disable=SC2016 # after-bump expands the variables, not this shell.
run_bump BUMP=minor ECOSYSTEMS=cargo GH_TOKEN=secret GITHUB_TOKEN=secret PM_TOKENS="${SCRATCH}/pm.tokens" \
  AFTER_BUMP='printf "%s:%s %s\n" "${GH_TOKEN:-none}" "${GITHUB_TOKEN:-none}" "${VERSION}" >seen.txt'
assert_status 0 "${STATUS}" "commands without a token: ${ERR}"
assert_eq "none:none" "$(cat "${SCRATCH}/pm.tokens")" "preset command tokens"
assert_eq "none:none 1.5.0" "$(cat seen.txt)" "after-bump tokens and VERSION"

# A preset target that finds no line names the preset and the section.
fixture
git_fixture
printf '[workspace.package]\nversion = "1.4.2"\n' >Cargo.toml
git add -A
git commit -q -m files
run_bump BUMP=minor ECOSYSTEMS=cargo
refuses "the cargo preset found no line that matches" "cargo without [package]"
assert_contains "${ERR}" "under [package]" "cargo message names the section"
case "${ERR}" in
*"required: false"*)
  echo "  cargo message: [${ERR}] mentions required: false" >&2
  exit 1
  ;;
esac

# The tool of a preset command is checked before the first write.
cargo_fixture
before="$(tree_sum)"
run_bump BUMP=minor ECOSYSTEMS=cargo PATH="$(path_without cargo)"
refuses "cargo is not on PATH" "missing cargo"
assert_eq "${before}" "$(tree_sum)" "tree unchanged without cargo"

# A tab-indented package.json: the top-level version only.
fixture
git_fixture
printf '{\n\t"name": "demo",\n\t"version": "1.4.2",\n\t"dependencies": {\n\t\t"left-pad": {\n\t\t\t"version": "1.0.0"\n\t\t}\n\t}\n}\n' >package.json
git add -A
git commit -q -m files
run_bump BUMP=minor ECOSYSTEMS="npm, citation"
assert_status 0 "${STATUS}" "tab-indented package.json: ${ERR}"
assert_eq "1.4.2" "$(output_value previous "${OUT}")" "package.json is the source"
assert_eq $'\t"version": "1.5.0",' "$(sed -n 3p package.json)" "tab-indented version written"
assert_eq $'\t\t\t"version": "1.0.0"' "$(sed -n 6p package.json)" "deeper version untouched"

# A preset with a missing file names the preset and offers no required: false.
fixture
rm CITATION.cff
run_bump BUMP=minor ECOSYSTEMS=citation
refuses "the citation preset needs" "citation without CITATION.cff"
case "${ERR}" in
*"required: false"*)
  echo "  missing file message: [${ERR}] mentions required: false" >&2
  exit 1
  ;;
esac

# A package.json whose top-level version is the last key.
fixture
git_fixture
printf '{\n  "name": "demo",\n  "version": "1.4.2"\n}\n' >package.json
git add -A
git commit -q -m files
run_bump BUMP=minor ECOSYSTEMS=npm
assert_status 0 "${STATUS}" "version as the last key: ${ERR}"
assert_eq '  "version": "1.5.0"' "$(sed -n 3p package.json)" "version without a comma written"

# Only a nested version: refused, nothing written.
fixture
git_fixture
printf '{\n  "dependencies": {\n    "x": {\n      "version": "1.0.0"\n    }\n  }\n}\n' >package.json
git add -A
git commit -q -m files
before="$(tree_sum)"
run_bump BUMP=minor ECOSYSTEMS=npm
refuses "the npm preset" "npm with a nested version only"
assert_eq "${before}" "$(tree_sum)" "tree unchanged with a nested version only"

# A long top-level version beside a short nested one: the top-level line is written.
fixture
git_fixture
printf '{\n  "version": "1.4.2-beta.1",\n  "dependencies": {\n    "x": {\n      "version": "1.0.0"\n    }\n  }\n}\n' >package.json
git add -A
git commit -q -m files
run_bump BUMP=minor ECOSYSTEMS=npm
assert_status 0 "${STATUS}" "long top-level version: ${ERR}"
assert_eq '  "version": "1.5.0",' "$(sed -n 2p package.json)" "top-level version written"
assert_eq '      "version": "1.0.0"' "$(sed -n 5p package.json)" "nested version untouched"

# No Cargo.lock: no cargo call, and cargo need not be installed.
cargo_fixture
git rm -q Cargo.lock
git commit -q -m nolock
run_bump BUMP=minor ECOSYSTEMS=cargo PATH="$(path_without cargo)"
assert_status 0 "${STATUS}" "cargo without Cargo.lock: ${ERR}"
assert_eq 'version = "1.5.0"' "$(sed -n 3p Cargo.toml)" "Cargo.toml written without a lock file"
assert_eq "" "$(cat "${PM_LOG}")" "no cargo call without Cargo.lock"
